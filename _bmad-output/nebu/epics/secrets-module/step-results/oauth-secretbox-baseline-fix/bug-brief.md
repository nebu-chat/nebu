# Bug run: oauth-secretbox-baseline-fix

Two tests were carried as "pre-existing baseline failures" in all secrets-module runs. Diagnosis (orchestrator, read from code + `git diff main`) shows they are consequences of this epic (SecretBox v2), not baseline.

## 1. OAuthIdpDelegationTest AC6/D19 — REAL REGRESSION (server/lib change)
Test: `test/nebu/oauth/oauth_idp_delegation_test.exs` "SecretBox without an internal secret => server_error redirect, no row, never a 500 (AC6, Trap 9)".
- Test support stubs `oidc_client_secret` with the non-hex string `"not-hex-client-secret"` (oauth_test_support.exs:820).
- On `main`: `BootstrapLive.decrypt_secret/1` hex-decoded first -> `""` for a non-hex blob, never touched the key -> IdP step went on, `encrypt/1` in `Nebu.OAuth.Authorize` raised and was rescued -> `server_error` redirect.
- On this branch: `decrypt_secret/1` -> `SecretBox.decrypt/2` -> `keyring!` -> `root_secret!` raises "SecretBox key unavailable" BEFORE parsing (documented fail-closed contract of SecretBox v2). The raise escapes `Nebu.Matrix.idp_authorize_location/2` (via `SsoLogin.oidc_config/0` -> `resolve_client_credentials/0`) out of the `with {:idp, ...}` step in `Nebu.OAuth.Authorize` (authorize.ex ~line 236) -> HTTP 500.
- Required behaviour (existing test, owner contract "never a 500", Trap 9): no internal secret => 302 `server_error` redirect with the request's state, no `oauth_authz_requests` row.
- Fix location: the OAuth authorize module (rescue the raise of the IdP-resolution step and map it to `server_error`, the way `encrypt/2` and `decrypt_verifier/2` already do). Do NOT weaken SecretBox fail-closed, do NOT make `SsoLogin.resolve_client_credentials/0` swallow the raise (that would send an empty client secret to the IdP). Check the callback path (`idp_complete_login` via `request_consent`) for the same escape and cover it if it is the same class (never a 500 from a missing key inside the OAuth endpoints); keep the change minimal.

## 2. OAuthSigningKeysTest AC13/T18 — STALE TEST (test-only)
Test: `test/nebu/oauth/oauth_signing_keys_test.exs:133` asserts `enc =~ ~r/\A[0-9a-f]+\z/` ("hex SecretBox blob"). SecretBox v2 (story secretbox-v2) writes `"v2." <> kid <> "." <> lower_hex(...)`. Same test already decrypts with the AAD, so the rest is current.
- Fix: assert the real v2 format (`~r/\Av2\.[0-9a-f]{8}\.[0-9a-f]+\z/`), keep the intent (a SecretBox blob, not plaintext).

## Scope
server/lib (authorize.ex only, unless the callback path needs the same) + the signing-keys test. No SecretBox change. After the fix both tests must be green in the container; docker is run by the orchestrator, not by the agents.
