---
story_id: secretbox-v2
title: "SecretBox v2: key id, AAD binding and HKDF key derivation"
epic: secrets-module
status: done
security_review: required
matrix: false
ui: false
created: 2026-10-16
---

# SecretBox v2

Story 0 of the `secrets-module` epic (ADR-033 §2, §7). Deferred from the oauth-broker epic
("SecretBox key id/AAD/HKDF"); prerequisite for every other story in this epic.

## Story

**As** an operator,
**I want** `Nebu.Web.SecretBox` ciphertexts to carry a key id, be bound to their storage location
via AAD, and use a properly derived key,
**so that** the root secret can be rotated without a flag day and a ciphertext cannot be copied
into another secret's row.

### Background / current state

`Nebu.Web.SecretBox` (`server/lib/nebu/web/secret_box.ex`) encrypts with AES-256-GCM under
`SHA-256(NEBU_INTERNAL_SECRET)`; blob = `hex(nonce ‖ ciphertext ‖ tag)`. There is no key id (no
rotation), no AAD (ciphertexts are location-independent), and the key is a bare hash. Existing
call sites — `Nebu.Admin.Auth`, `Nebu.Matrix.HttpPublic`, `Nebu.Matrix.Session.RefreshWorker`,
`Nebu.Media.StorageConfig` — all store v1 blobs. `Nebu.Media.Crypto.encrypt/3` / `decrypt/3`
have no AAD parameter.

## Acceptance Criteria

**AC1: v2 envelope.** `SecretBox.encrypt/2` (`plaintext`, `opts`) produces a self-describing v2
blob that carries a key id and is distinguishable from a v1 blob (v1 is pure hex, so any
non-hex prefix such as `v2.<kid>.` is unambiguous). `encrypt/1` keeps its signature and also
writes v2.

**AC2: HKDF.** v2 keys are derived with HKDF-SHA256 from the root secret with a domain-separating
`info` that includes the key id; v1 keeps its `SHA-256` derivation for reading only.

**AC3: AAD binding.** `encrypt/2` and `decrypt/2` accept an optional `aad:` binary that is passed
to AES-GCM as additional authenticated data. Decrypting with a different `aad` returns
`{:error, :decrypt_failed}`. `Nebu.Media.Crypto` gains AAD-capable variants; the existing
3-arity functions stay untouched for their current callers.

**AC4: Rotation.** The keyring is the current root secret plus zero or more *previous* secrets
(`NEBU_INTERNAL_SECRET_PREVIOUS[_FILE]`, newline- or comma-separated). `decrypt/1,2` selects the
key by the blob's key id; `encrypt` always uses the current key. A blob whose key id is not in
the keyring returns `{:error, :decrypt_failed}` (no fallback guessing).

**AC5: v1 compatibility.** Every existing v1 blob still decrypts (read-compatibility). A
`SecretBox.rewrap/2` helper returns the v2 equivalent of any blob so later stories can migrate
lazily on write; no bulk migration of existing rows is part of this story.

**AC6: Fail closed.** No root secret configured → `encrypt`/`decrypt` raise before any crypto
work (unchanged). An empty entry in `…_PREVIOUS` is ignored, never used as a key.

**AC7: No leakage.** The module never logs plaintext, keys or blobs; a test asserts no secret
bytes appear in `inspect/1` of error tuples or raised messages.

## Out of scope

Migrating existing rows, changing any call site's semantics, KMS/Vault, secret storage tables
(next stories).

## Dev Notes (normative blob/key definitions, fixed by the ATDD tests)

- Root secret sources unchanged: `Application.get_env(:nebu_http, :admin_secret_at_rest)`, else
  `NEBU_INTERNAL_SECRET_FILE` (trimmed), else `NEBU_INTERNAL_SECRET`.
- Previous secrets: `NEBU_INTERNAL_SECRET_PREVIOUS_FILE` (wins) else `NEBU_INTERNAL_SECRET_PREVIOUS`;
  split on `\n`, `\r\n`, `,`; entries trimmed, empty entries dropped; keyring deduplicated.
- Key id: `kid(secret) = first 8 chars of lower-hex(SHA-256("nebu.secretbox.v2.kid:" <> secret))`.
- v2 key: HKDF-SHA256 (RFC 5869), `ikm = secret`, `salt = ""` (zero-filled), `info = "nebu.secretbox.v2:" <> kid`, `L = 32`.
- v2 blob: `"v2." <> kid <> "." <> lower_hex(nonce(12) <> ciphertext <> tag(16))`, AES-256-GCM, AAD = raw `aad:` binary (empty if absent).
- v1 blob: `hex(nonce || ct || tag)` under `SHA-256(secret)`, empty AAD, read-only. v1 has no key id, so v1 decrypt
  tries the current key, then each previous key.
- `rewrap(blob, opts)` -> `{:ok, v2_blob_under_current_kid} | {:error, :decrypt_failed}`; opts `aad:` (new blob) and
  `from_aad:` (old blob; v1 always empty, v2 defaults to `aad:`).
- Migration numbering note: the epic's migration was drafted as 000040 and renumbered to 000065 after the
  rebase onto main (000040-000064 taken by the oauth and e2ee branches).

## Dev Agent Record

### Decisions (from pre-dev test review)

- M4: `rewrap(blob, aad: x, from_aad: y)`; v1 blobs are always opened with empty AAD (`from_aad` ignored); v2 `from_aad` defaults to `aad`; the new blob is bound to `aad`.
- M5: v1 decrypt tries the current key then each previous key; v2 selects strictly by kid.
- M2: keyring is deduplicated (by secret, then by kid).
- M6: no root secret raises before parsing for any binary input to `decrypt`/`rewrap`; non-binary input returns `{:error, :decrypt_failed}` without reading config. Unreadable `NEBU_INTERNAL_SECRET_PREVIOUS_FILE` raises a path-free `RuntimeError` (names only the variable) on `decrypt`/`rewrap` (`encrypt` never reads the previous list). An empty `…_PREVIOUS_FILE` variable counts as unset.
- v2 payload hex must be lower-case (canonical); v1 hex accepts either case. Non-binary `aad:`/`from_aad:` raises `ArgumentError`.

### File List

- `server/lib/nebu/web/secret_box.ex` (rewritten: v2 envelope, HKDF, keyring, rewrap)
- `server/lib/nebu/media/crypto.ex` (added `encrypt/4`, `decrypt/4`; 3-arity untouched)
- `server/test/nebu/web/secret_box_test.exs` (extended: M2/M4/M5/M6 + strictness tests)
- `server/test/nebu/media/crypto_aad_test.exs` (staged ATDD, unchanged)

Review cycle 1 additions:

- `server/lib/nebu/admin/bootstrap_live.ex` (`encrypt_secret/1` / `decrypt_secret/1` delegate to `SecretBox`; private v1 copy and `at_rest_key/0` removed)
- `server/lib/nebu/media/storage_config.ex` (comment only: stale `at_rest_key/0` reference, log-safety note)
- `server/test/nebu/admin/bootstrap_live_secret_rotation_test.exs` (new: OIDC client secret rotation + legacy v1 regression, 8 tests)
- `server/test/nebu/media/storage_config_test.exs` (+1 test: missing `…_PREVIOUS_FILE` does not crash, falls back; comment fixes)
- `CHANGELOG.md`, `docs/architecture/adr/ADR-033-secrets-module.md` (§7 rollout + rotation runbook), `deploy/helm/nebu/values.yaml`, `deploy/helm/nebu/templates/secrets.yaml`, `docker-compose.yml` (optional `…_PREVIOUS` documented)

### Change Log

- Cycle 0: SecretBox v2 envelope, HKDF, keyring, rewrap, `Crypto` AAD variants.
- Cycle 1 (code review, owner decisions):
  - MAJOR-1 (option a): the OIDC client secret path (`BootstrapLive.encrypt_secret/1` / `decrypt_secret/1`) delegates to `SecretBox`, so rotation (`NEBU_INTERNAL_SECRET_PREVIOUS`) and legacy v1 hex blobs keep working for admin OIDC login / Matrix SSO. `decrypt_secret("")` and non-binary input return `""` without touching config (as before); fail-closed raise without a root secret is kept.
  - MAJOR-2 (option b, accepted risk): AC1 unchanged (v2 written immediately, no write flag); release note in `CHANGELOG.md` and rollout/rotation section in ADR-033 §7 (no rolling upgrade/downgrade; re-save storage credentials after rollback).
  - M1: unreadable `NEBU_INTERNAL_SECRET_PREVIOUS_FILE` -> `RuntimeError` naming only the variable (`File.read` + explicit raise; no path, content or OS reason). `StorageConfig` already rescues `RuntimeError`; logged message is now path-free; test added.
  - M2: non-list `opts` raises `ArgumentError` (never `FunctionClauseError` carrying the plaintext) for `encrypt/2`, `decrypt/2`, `rewrap/2`; test added.
  - M3: tautological `assert is_binary(tmp)` removed.
  - M4: optional `NEBU_INTERNAL_SECRET_PREVIOUS[_FILE]` documented (helm values/secret template, compose comment); rotation runbook in ADR-033 §7.
  - M5: story status set to `done`; this record completed.
  - M6: stale `SecretBox.at_rest_key/0` comments fixed.
- Cycle 2 (docs only): CHANGELOG + ADR-033 §7 corrected per review m1-m4 (complete rollback consequences incl. admin cookie, Matrix `/refresh` 401 and bootstrap OIDC client secret; rotation step 0 pin `NEBU_ADMIN_SECRET_KEY_BASE`; append/prepend to existing `…_PREVIOUS` entries; migrate/retire marked as not yet supported by tooling). I4: `:ttl_tick` comment in the StorageConfig test corrected (comment only).
- Cycle 3 (docs only): CHANGELOG + ADR-033 §7 per review m5/I7-I9 (rotation step 2 and CHANGELOG name `NEBU_INTERNAL_SECRET[_FILE]` / `NEBU_INTERNAL_SECRET_PREVIOUS[_FILE]`; `_FILE` precedence sentence in runbook intro; old StorageConfig fallback worded as env/default credentials with only a log warning; step 0 notes a new random `NEBU_ADMIN_SECRET_KEY_BASE` invalidates sessions once and gives the derivation to avoid re-login; admin session-cookie refresh token added to the CHANGELOG at-rest list).

### Test Results

- Focused (docker, `mix test --warnings-as-errors` on secret_box_test, crypto_aad_test, bootstrap_live_secret_rotation_test, storage_config_test): 151 passed, 0 failed.
- Full `make test-unit-elixir` equivalent: 2361/2484 passed, 2 skipped, 123 failed. All 123 failures are environmental: `LazyHTML.NIF` fails to load (`Exec format error`, host-arch `server/_build/.../lazy_html` artifact) and affect only LiveView-rendering tests (Logs LiveView, bootstrap wizard LiveView). No failure outside that cause. To be confirmed by the CI gate on a clean build.
