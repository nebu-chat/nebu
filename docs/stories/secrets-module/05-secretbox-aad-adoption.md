---
story_id: secretbox-aad-adoption
title: "Bind existing SecretBox call sites to their storage location via AAD"
epic: secrets-module
status: done
security_review: required
matrix: false
ui: false
created: 2026-10-16
---

# SecretBox AAD adoption

Story 5 (zero-based index 4) of the `secrets-module` epic (ADR-033 §7.0 follow-up). Runs **last**, after
`media-storage-consumes-secrets`. Created from the Kassandra review of `secretbox-v2`
(`docs/stories/secrets-module/security-reports/secretbox-v2-security-review-2026-10-16.md`,
MEDIUM #1 plus LOW #2-#6 and INFO #9): `SecretBox` supports AAD, but no legacy call site passes
it, so every blob is still location-independent and can be copied between rows by anyone with DB
write access (confused deputy).

## Story

**As** an operator,
**I want** every SecretBox ciphertext outside the new `secrets` table to be cryptographically
bound to the row/session it belongs to,
**so that** a ciphertext copied into another location (another user's session, another config
row) is rejected instead of being decrypted and used.

### Background / current state

After `secretbox-v2`, `Nebu.Web.SecretBox.encrypt/1` writes v2 blobs with empty AAD. Call sites:

| Location | Code | AAD context available at write time |
|---|---|---|
| Matrix session OIDC refresh token (`matrix_sessions.oidc_refresh_token`) | `Nebu.Matrix.HttpPublic` (login insert, refresh rotation), `Nebu.Matrix.Session.RefreshWorker` (`extend/3`) | `user_id` + `device_id` (stable across token rotation; the access token is not) |
| Admin session-cookie OIDC refresh token | `Nebu.Admin.Auth` (`put_session(@oidc_rt_session_key, …)`, `refresh_admin_session`) | admin subject (`sub`) from the session |
| OIDC client secret (`server_config.oidc_client_secret`) | `Nebu.Admin.BootstrapLive.encrypt_secret/1` / `decrypt_secret/1` | fixed key `oidc_client_secret` |

`media_storage_config.*_encrypted` and `secrets`/`secret_versions` are covered by story 02 (foundation)
and story 04 (media credentials move into `Nebu.Secrets`, bound there with the secret name + version),
not here.
`SecretBox.rewrap/2` on a v1 blob ignores `from_aad` (Kassandra INFO #9).

## Acceptance Criteria

**AC1: Structured AAD owned by SecretBox.** `SecretBox` gains `aad_for(domain, parts)` (or an
equivalent `aad: {domain, parts}` option) that builds the AAD bytes itself with an unambiguous,
length-prefixed canonical encoding (`domain` and every part, so `("a","bc")` and `("ab","c")`
differ). Call sites never concatenate AAD by hand. An empty `domain`, an empty part list, or the
raw `aad: ""` on a call that asks for binding is rejected with `ArgumentError` (Kassandra #2; amendment 2026-11-16: `aad: ""` / the default stay accepted as "no AAD" because existing callers and tests rely on it; binding is only expressed through `aad_for/2`, which rejects empty input);
plain `encrypt/1`/`decrypt/1` without AAD keep working for explicit location-independent uses
(none remain in `server/lib` after this story except the four OAuth modules `oauth/authorize.ex`, `oauth/account.ex`, `oauth/signing_key_store.ex` and `matrix/oauth_session.ex`, which are an owner-approved exception handled in a follow-up story; a test asserts that and allowlists exactly those files).

**AC2: Matrix session refresh tokens.** `matrix_sessions.oidc_refresh_token` is written with
AAD = `aad_for("matrix_sessions.oidc_refresh_token", [user_id, device_id])` on login, refresh
rotation and `RefreshWorker.extend`, and read (`HttpPublic.revalidate_with_idp/1`, `/refresh`)
with the same AAD. A blob copied to a row with a different `user_id` or `device_id` fails to
decrypt, and that is treated like any other decrypt failure (confirmed failure -> 401 on
`/refresh`; no IdP call is made with it).

**AC3: Admin cookie refresh token.** The admin session refresh token blob is bound to
`aad_for("admin.session.oidc_refresh_token", [sub])`. A blob taken from another admin's cookie
fails closed (clean redirect to login, not a 500).

**AC4: OIDC client secret.** `BootstrapLive.encrypt_secret/1` / `decrypt_secret/1` bind to
`aad_for("server_config.oidc_client_secret", [])`-style fixed context (a fixed non-empty part is
used so AC1's non-empty rule holds). `decrypt_secret/1` still maps errors to `""` as before.

**AC5: Lazy migration, read-compat, no bulk job.** Existing v1 blobs and v2 no-AAD blobs still
decrypt at their location (read-compat: the read path tries AAD-bound first, then falls back to
the legacy no-AAD open for that one location, and on success returns the plaintext together with
a "needs rewrap" signal). The value is rewritten with AAD on the next natural write (refresh
rotation, worker extend, cookie refresh, bootstrap re-save); no bulk migration, no new startup
task. The fallback is a per-location function so it can be deleted in a later release. A test per
location proves: legacy blob decrypts, is re-written AAD-bound, and the re-written blob no longer
decrypts at another location.

**AC6: `rewrap` v1 caveat (INFO #9).** `SecretBox.rewrap/2` documents and enforces that a v1
blob is only rewrapped in the row it was read from: it requires an explicit `legacy: true` option
(or equivalent) to accept a v1 blob under a non-empty target AAD, otherwise it returns
`{:error, :decrypt_failed}`; the lazy-migration code paths above are the only callers that pass
it. v2 blobs rewrapped with a wrong `from_aad` still fail.

**AC7: Source normalization (LOW #3).** One function normalizes every root/previous secret source
(env and `_FILE`, current and previous): trim leading/trailing whitespace and newlines; reject
(at boot, see AC8) a current secret that contains a comma or newline; document the PREVIOUS list
separators (`,` / newline for BOTH env and `_FILE`; owner decision 2026-11-16 after code review: `_FILE` keeps splitting on commas so no existing PREVIOUS configuration breaks, and ADR-033 and the CHANGELOG say so). Existing PREVIOUS configurations
that worked keep working.

**AC8: Boot-time keyring validation and minimum length (LOW #4, #5).** `Nebu.Application` start
(or `runtime.exs`) validates the whole keyring once: unreadable `…_FILE`, comma/newline in the
current secret, empty entries (ignored as today), and a minimum of 32 bytes for the current secret
and every PREVIOUS entry. A violation refuses to boot with an error naming only the variable and
the rule (never the value or file path). Dev/test configurations that use shorter secrets are
updated (`.secrets/` generation already yields 64 hex chars). `StorageConfig`'s silent fallback to
env/default credentials is replaced by a loud log + `:telemetry`-style signal naming only the
variable; the fallback itself stays so as not to widen scope.

**AC9: Compromise-rotation runbook (LOW #6).** ADR-033 §7 states explicitly that rotation does
not cover the compromise case (a leaked key kept in PREVIOUS can still forge accepted blobs) and
adds the compromise procedure: remove the key from the keyring and force re-entry (re-save
storage/secrets, re-run bootstrap, invalidate sessions). CHANGELOG notes the AAD change and that
old v1/no-AAD blobs are read-compatible only for one release.

**AC10: Rollout note.** CHANGELOG / ADR-033 §7 repeat the already accepted risk: nodes of the
previous version cannot read AAD-bound blobs written after this release (no rolling
downgrade); per-location recovery steps (users log in again, re-run bootstrap wizard).

**AC11: No leakage.** No log line, error tuple or exception message contains plaintext, key
material, blob bytes or AAD parts that are user identifiers beyond what the existing logs already
carry; a test asserts this for the new error paths (extends the `secretbox-v2` AC7 test).

## Out of scope

Bulk migration/rewrap tooling or a kid inventory, dropping the legacy read fallback (follow-up
release), `secrets`/`secret_versions` (own AAD, stories 02 and 04), KMS/Vault.
