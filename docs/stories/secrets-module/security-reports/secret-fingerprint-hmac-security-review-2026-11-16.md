## Security Review — secret-fingerprint-hmac

**Diff scope:** `Nebu.Secrets.fingerprint/1` changed from unsalted truncated SHA-256 to a truncated HMAC-SHA256 under an HKDF-derived purpose key (`nebu.secrets.fingerprint.v1`); new `fingerprint_matches?/2` (all keyring keys, `secure_compare`) used by `Secrets.Boot.audit_conflicts/0`; new `SecretBox.derive_keys!/1` / `derive_current_key!/1` reusing the existing HKDF; doc/comment updates (ADR-033, 08-concepts, CHANGELOG, follow-ups, migration 000065 comment only); tests.
**Date:** 2026-11-16

Prescan candidates file: only a header line (path trigger `server/lib/nebu/web/secret_box.ex`), no concrete candidates to verify.

### Verification of the fix (SEC Gate 2 MEDIUM #1)

- Key separation: HKDF info `nebu.secrets.fingerprint.v1` vs encryption info `nebu.secretbox.v2:<kid>` — disjoint prefixes, same extract step (zero salt), so the fingerprint key is neither the root secret nor a SecretBox encryption key. Offline guessing of a low-entropy secret from a stored/displayed/audited fingerprint now requires the root secret, which already decrypts the ciphertext — no residual oracle beyond the existing admin set/reveal capability. Cross-installation linkability of identical values is gone.
- Determinism: `fingerprint/1` always uses the current key; ENV-vs-DB comparison goes through `fingerprint_matches?/2`, which tries current + previous keys and compares with `Plug.Crypto.secure_compare` (equal-length 16-hex values). Non-binary `stored` or a failing `read` thunk returns `false` (=> conflict audited, fail toward visibility).
- No leakage: new raise messages are static (rule/variable names only); derived keys are never returned outside `Nebu.Secrets`, never logged, never put in error terms; `Boot` rescue logs only `error.__struct__`. `derive_current_key!/1` does not read the previous keyring, so an unreadable PREVIOUS file cannot make ENV-backed `fetch/1`/`status/1` raise; `validate_keyring!/0` runs at boot before the conflict-audit task.
- No migration, no row rewrite, migration 000065 SQL unchanged (comment only).

### Findings

| # | Severity | Location | Vulnerability | Remediation |
|---|----------|----------|---------------|-------------|
| 1 | LOW | server/lib/nebu/web/secret_box.ex:391-406 | Public `derive_keys!/1` / `derive_current_key!/1` accept any non-empty purpose, including `"nebu.secretbox.v2:" <> kid`, which would return the SecretBox encryption key. The docstring says "never", but nothing enforces it. Only caller today passes a fixed constant. | Reject purposes starting with `@info_prefix` (ArgumentError, no value in message), or make the purpose an allowlisted atom. |
| 2 | LOW | server/lib/nebu/secrets/store/env.ex:175, server/lib/nebu/secrets.ex:293 | Availability: `fingerprint/1` now raises when no root secret is set. `Env.resolve/2` computes the fingerprint eagerly, so ENV-only installations without `NEBU_INTERNAL_SECRET` (allowed by `validate_keyring!/0` when current is empty) now get a RuntimeError from `fetch/1`/`status/1` where before it worked. Fail-closed, static message, no leak; deploy templates already require the secret. | Either require the root secret at boot once any secret is registered, or document the requirement in ADR-033 §7 and keep the static error. |
| 3 | LOW | server/lib/nebu/secrets/boot.ex:47-58 | After a key is dropped from the keyring, the documented "one conflict" is actually one `secret_env_conflict` per secret on EVERY boot (stored fingerprint is immutable, never re-keyed), as long as the DB version stays active. Recurring false conflicts teach operators to ignore the audit action that signals a real ENV/DB divergence. | Document as "every boot until a new version is put", or suppress when the env value decrypt-compares equal to the DB ciphertext (`read` both, `secure_compare`), recording a distinct `secret_fingerprint_stale` action instead. |

### Detail

**Finding #1 — Purpose label not enforced** [LOW]
`derive_keys!/1` is a public SecretBox API that runs the same HKDF as `v2_key/2` with caller-supplied `info`. A future caller passing a purpose with the `nebu.secretbox.v2:` prefix plus a kid obtains the at-rest encryption key as a plain binary. No exploit path today (single caller, constant). Hardening: refuse that prefix.

**Finding #2 — ENV-only fetch raises without root secret** [LOW]
Before, ENV-backed secrets did not depend on the keyring. Now every ENV resolution derives the fingerprint key. The resulting exception is static and fail-closed (no value, no key in message, no FunctionClauseError argument logging), so this is availability only.

**Finding #3 — Recurring stale-key conflict audit** [LOW]
Defense-in-depth/alert-fatigue weakness of the compromise procedure, not an exploit. Make the documentation precise or distinguish stale-key from real conflicts.

### Summary

CRITICAL: 0 — block commit
HIGH: 0 — block commit
MEDIUM: 0 — advisory, address before epic end
LOW: 3 — advisory

**Verdict:** APPROVED
