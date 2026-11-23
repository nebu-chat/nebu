# Bug: Nebu.Secrets.fingerprint/1 is an unsalted truncated SHA-256 (SEC Gate 2 MEDIUM #1, epic secrets-module)

Source: docs/stories/secrets-module/follow-ups.md ("SEC Gate 2 ... MEDIUM #1") and
_bmad-output/implementation-artifacts/epic-secrets-module-security-review-2026-11-16.md. Owner decision 2026-11-16: fix with a keyed HMAC.

## Defect
`Nebu.Secrets.fingerprint/1` (server/lib/nebu/secrets.ex, ~line 286) is the first 64 bits of an unsalted SHA-256 of the cleartext. A low-entropy
secret can be guessed offline from a stored or displayed fingerprint. The fingerprint is stored in `secret_versions.fingerprint` (migration 000065,
NOT NULL, immutable by trigger), written into audit rows (`secret_put`, `secret_revoked`, `secret_revealed`, `secret_env_conflict` with
`env_fingerprint` + `db_fingerprint`) and shown in the flash message after a set, on /admin/secrets (status + history) and for the imported S3
credentials. Callers: Secrets.put/3, Secrets.Store.Env (server/lib/nebu/secrets/store/env.ex:175), Secrets.Boot (compares env vs db fingerprint,
boot.ex:50), Secrets.Migration.StorageCredentials (via put/3), the admin LiveView.

## Required behaviour
1. `fingerprint/1` becomes a keyed HMAC-SHA256 (truncated to the same displayable length as today, same hex format, so UI and column are unchanged)
   with a key DERIVED from the SecretBox keyring through HKDF with a dedicated purpose label (e.g. "nebu.secrets.fingerprint.v1"), never the raw root
   secret and never a key shared with the SecretBox encryption keys. Use the existing keyring/HKDF helpers of `Nebu.Web.SecretBox` (do not
   duplicate keyring parsing). Deterministic per installation: same key + same value = same fingerprint (so the env-vs-db comparison keeps working).
2. Root-secret rotation: after `NEBU_INTERNAL_SECRET` changes (old secret in `NEBU_INTERNAL_SECRET_PREVIOUS`), stored fingerprints were made with an
   older key. The env-vs-db comparison in `Secrets.Boot` must therefore compare through a new function (e.g. `fingerprint_matches?(value_or_env_resolution, stored)`)
   that tries the fingerprint under EVERY keyring key (current and previous) and only reports a conflict when none matches. `fingerprint/1` itself
   always uses the current key. A key that was removed from the keyring (compromise procedure) legitimately no longer matches: that one conflict
   audit per secret is acceptable and documented.
3. Existing stored fingerprints: the secrets module is NOT yet released (v0.4.0 has no migration 000065), so no production row carries a legacy
   SHA-256 fingerprint. Do not add a migration and do not rewrite rows (the trigger forbids it). Document in ADR-033 section 7 / CHANGELOG that the
   fingerprint is a keyed HMAC and that development databases with older fingerprints show a one-time `secret_env_conflict` (or are reset).
4. No leakage: neither the value, nor the derived key, nor any key material appears in a log line, error term or exception message of the new code
   (including when no keyring key is available: fail with a clear error that names the rule, never a value).
5. Update ADR-033 (the fingerprint paragraph: keyed HMAC, derivation, rotation behaviour), CHANGELOG ([Unreleased] Security), docs/stories/secrets-module/follow-ups.md
   (MEDIUM #1 marked FIXED with the date and the commit subject) and the docs strings in secrets.ex/store.ex/migration 000065 comments that still say "truncated SHA-256" (comments only; do not edit the migration's SQL).

## Test hints
- Failing regression tests first: (a) fingerprints of the same value under two different keyrings differ; (b) the fingerprint is NOT equal to the
  first 64 bits of the unkeyed SHA-256 of the value; (c) stable for same key + value, different for different values; (d) after a rotation (old
  secret moved to PREVIOUS) `fingerprint_matches?/2` still matches a fingerprint made under the old key, and a fingerprint under a key that is no
  longer in the keyring does not match; (e) no value / key material in `inspect` of results, captured logs or raised messages; (f) Secrets.Boot still
  raises exactly one `secret_env_conflict` for a real difference and none for an identical value, also across a rotation.
- Existing tests to extend/keep green: server/test/nebu/secrets/*_test.exs (grep for "fingerprint": expectations of the old 16-hex SHA-256 value
  must be updated to the new behaviour), server/test/nebu/admin/secrets_live_test.exs, the storage_credentials import tests, Secrets.TestSupport.isolate!
  must run FIRST in a setup. Test file to create: server/test/nebu/secrets/fingerprint_hmac_test.exs.
- Run the touched files in the container WITH `--include integration`.
