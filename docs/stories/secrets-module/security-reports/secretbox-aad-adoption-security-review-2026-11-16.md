## Security Review — secretbox-aad-adoption

**Diff scope:** staged diff, server/lib only: `Nebu.Web.SecretBox` (aad_for/2, decrypt_legacy/1, rewrap v1 `legacy:` gate, keyring normaliser + boot validation), `Nebu.Application` (validate_keyring! at boot), `Nebu.Admin.Auth` (admin cookie RT bound to sub, legacy fallback, grace path), `Nebu.Admin.BootstrapLive` (oidc_client_secret bound), `Nebu.Matrix.HttpPublic` + `RefreshWorker` (matrix_sessions RT bound to user_id+device_id, revalidate_and_migrate lazy rewrap), `SecretsAccess` (doc -> comment only). Tests reviewed for intent only.
**Date:** 2026-11-16

Prescan candidates file contained no candidates (header only).

### Findings

| # | Severity | Location | Vulnerability | Remediation |
|---|----------|----------|---------------|-------------|
| 1 | LOW | server/lib/nebu/matrix/http_public.ex:830 (redeem_stored_rt) via server/lib/nebu/matrix/oauth_session.ex:336/365 | Incomplete domain separation: OAuth sessions (`oauth_sessions.oidc_refresh_token`, still written no-AAD) are redeemed through `revalidate_with_idp/1`, i.e. under the `matrix_sessions.oidc_refresh_token` domain, and only succeed through the legacy no-AAD fallback. The "one release" read-compat window is therefore not time-bounded for this location, and every no-AAD blob still minted by the 4 allowlisted OAuth modules stays substitutable into the AAD-adopted locations by a DB-write attacker. Deleting the fallback later would also silently break OAuth refresh. | In the OAuth follow-up story: give oauth_sessions its own domain (`oauth_sessions.oidc_refresh_token`, [user_id, device_id]) and pass the AAD into the shared redeem path instead of hard-coding the matrix_sessions domain; make the legacy-fallback deletion depend on that story. |
| 2 | LOW | server/lib/nebu/web/secret_box.ex moduledoc ("Keyring sources and normalisation") | Doc/code mismatch: moduledoc says `NEBU_INTERNAL_SECRET_PREVIOUS_FILE` splits on newline only; code (and the AC7 owner decision) also splits on comma. An operator relying on the moduledoc for a compromise rotation could misjudge which keys remain in the keyring. | Align the moduledoc with the code/ADR-033 (comma or newline for both sources). |

### Detail

**Finding #1 — OAuth sessions ride the legacy fallback permanently** [LOW]
`oauth_session.ex` encrypts the IdP RT with plain `SecretBox.encrypt/1` (allowlisted exception, AC1) and redeems it via `HttpPublic.revalidate_with_idp/1`, which now tries AAD `aad_for("matrix_sessions.oidc_refresh_token", [user_id, device_id])` first and then `decrypt_legacy/1`. So OAuth refresh works only because of the fallback. Consequences: (a) a matrix_sessions AAD-bound blob for (U, D) also opens in an oauth_sessions row for (U, D) (same user/device, negligible impact); (b) no-AAD blobs keep being produced, so the attacker model this story targets (DB write, copy a ciphertext into another row) still has a source of location-independent blobs that open in matrix_sessions/admin/server_config through the fallback. Exploitation requires DB write access, and the exception is owner-approved; hence LOW, tracked so the follow-up does not delete the fallback before the OAuth modules adopt AAD.

**Finding #2 — PREVIOUS_FILE separator doc mismatch** [LOW]
Documentation-only; no exploit path. Fix the moduledoc text.

### Verified, no finding
- `aad_for/2`: length-prefixed, injective (domain, count, each part length-prefixed); rejects empty domain / empty list / non-binary parts with static messages (no part values). Stacktraces from `raise` in body carry arity, not args.
- AAD-bound blobs do not open via `decrypt_legacy/1` (empty AAD) -> cross-row copy of a NEW blob fails at the AAD attempt and at the fallback.
- Decrypt failure handling unchanged: `/refresh` non-transient -> delete + 401, no IdP call with a failed decrypt; admin refresh/grace -> fail closed to login; `decrypt_secret/1` -> "".
- `rewrap/2`: v1 under non-empty target AAD requires `legacy: true`; v2 `from_aad` not relaxed. No caller in this diff passes `legacy: true` outside migration paths.
- Lazy rewrap: legacy plaintext only flows into `encrypt_session_rt/3` / `encrypt_cookie_rt/2`; written only after a successful IdP exchange + still-active / check_admin, so the new ciphertext still evidences a real IdP success (race-guard pattern preserved). Rotation row keeps user_id/device_id, so AAD stays valid. `device_id` is NOT NULL.
- Admin cookie: decrypt AAD from session `current_user.sub`, re-encrypt with refreshed `claims["sub"]` which `put_current_user/2` writes into the session -> consistent; missing sub -> RT not stored / old blob kept (no 500).
- Keyring validation: boot errors name only variable + rule; unreadable `_FILE` rescued into variable-only message; comma/newline check runs after trim (intended, internal newlines still caught); 32-byte minimum for current and PREVIOUS.
- Normaliser now also trims the env/config current secret (previously untrimmed): availability-only side effect (a secret with surrounding whitespace derives a different key); no security impact.
- No new routes, no new logging of plaintext/blob/AAD parts (one new static Logger.warning in admin login).

### Summary

CRITICAL: 0 — block commit
HIGH: 0 — block commit
MEDIUM: 0 — advisory, address before epic end
LOW: 2 — advisory

**Verdict:** APPROVED
