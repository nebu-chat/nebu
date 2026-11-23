# Epic secrets-module Security Review — 2026-11-22 (SEC Gate 2 re-run)

## Scope
- Epic: secrets-module (ADR-033, Nebu.Secrets + SecretBox v2/AAD + compliance admin login)
- Base: 8bd34e1b79ed5fbd2a314b544d8a7039a632e071
- HEAD: 1db17b3c (branch feature/secrets-module)
- Stories covered: 01 secretbox-v2, 02 secrets-foundation, 03 secrets-admin-ui, bug reveal-non-utf8, 04 media-storage-consumes-secrets, 05 secretbox-aad-adoption, bug secret-fingerprint-hmac, bug secrets-followups-hardening, 06 oauth-modules-aad-binding, 07 compliance-admin-login (migration 000067), bug secrets-storage-boot-hardening, bug secrets-compliance-hardening, test-flake-hardening* (test-only, 8 runs), bug oauth-secretbox-baseline-fix (1df10196).
- Focus of this re-run (new since the 2026-11-16 report): `admin/auth.ex` (login_role, compliance session, cookie-RT AAD, refresh role re-derivation, role_tree_fingerprint / reauth_tree_check), `secrets_access.ex`, `secrets_live.ex` (revoke/deactivate/expected plan, reveal, periodic re-check), `role_mapping_controller.ex` update_compliance, `secrets/store/db.ex` revoke_version, migration 000067, OAuth AAD binding (authorize/account verifier, pending/session RT reseal, signing keys, token), storage_config target-change SQL + import null_copy, the `idp_location/2,3` rescue wrappers of 1df10196, deploy templates, app.js hooks.

## Verification of the 2026-11-16 findings

| # (11-16) | Severity | Status at HEAD | Evidence |
|---|---|---|---|
| 1 unkeyed fingerprint | MEDIUM | CLOSED | `secrets.ex:320` HMAC with `SecretBox.derive_current_key!("nebu.secrets.fingerprint.v1")`, verify over all keyring keys with `secure_compare` (`:344-348`); reserved SecretBox info prefix refused in `ensure_purpose_allowed!` (`secret_box.ex:445`) |
| 2 legacy credential copies | LOW | CLOSED for imported copies; residual tracked | `storage_credentials.ex` verified import then `UPDATE ... SET col = NULL WHERE id = 1 AND col = $1` in the same tx (`FOR SHARE` read); non-imported copies kept = follow-ups LOW (secrets-storage-boot-hardening) |
| 3 revoke = rollback | LOW | CLOSED (non-silent) with owner-decision residual | dialog names successor; `revoke_version(..., deactivate:, expected:)` compared under `FOR UPDATE` (`db.ex:164-196`); media.storage.* (required) cannot be deactivated = recorded owner decision |
| 4 compliance on_mount weaker | LOW | CLOSED | `secrets_access.ex:108-133` requires integer `session_exp` (`session_usable?/2`) + completed bootstrap; `:require_compliance` re-checks |
| 5 target-change race | LOW | CLOSED | decision moved into the upsert (`CASE ... THEN clock_timestamp()` against the stored row, `storage_config.ex target_changed_sql/2`); import reads under `FOR SHARE` |
| 6 OAuth blobs no-AAD | LOW | CLOSED for writers; legacy read fallbacks tracked | no remaining no-AAD `SecretBox.encrypt` writer in `lib/` (grep: every call passes `aad:`); readers use per-location `decrypt_legacy/2` with column log; removal condition in follow-ups |
| 7 ENV/UTF-8 LOWs | LOW | carried, tracked/accepted | unchanged |

## Findings

| # | Severity | Story | Location | Vulnerability | Status |
|---|----------|-------|----------|---------------|--------|
| 1 | LOW | secrets-compliance-hardening (03/07) | server/lib/nebu/admin/secrets_live.ex:216-217 | Revealed cleartext sits in the LiveView `revealed` assign for one render; a crash in that window prints it via `format_status`/crash report | Open, tracked (follow-ups "secrets-storage-boot-hardening" SEC LOW) |
| 2 | LOW | 07 | secrets_live.ex:107-116, 126-133; secrets_access.ex `session_still_usable?/2` | Open compliance socket: IdP-side revocation not seen in-socket (bounded by mount `session_exp` + 180 s grace, <= 8 h); `reveal`/`confirm_revoke` events rely on the 30 s re-check, not an event-time check | Accepted residual, tracked (07 LOW 1 FIXED with stated residual) |
| 3 | LOW | 07 | role_mapping_controller.ex:252-276 | Compliance-claim save checks only the saving admin's token; other admins holding the value are locked out (`both_claims`) at next login/refresh; path may name a user-editable claim | Accepted, warned on page + deployment doc |
| 4 | LOW | 02/04/07 | secrets/store/db.ex:198-235; secrets.ex revoke | media.storage.* (required) cannot be "revoked and deactivated": revoking the active version reinstates the rotated-away predecessor (now named in the dialog) | Owner decision, recorded in follow-ups — not re-litigated |
| 5 | LOW | 05/06 | admin/auth.ex:298, bootstrap_live.ex:306, http_public.ex:866, oauth_session_store.ex:282, authorize.ex:666, account.ex:1096, signing_key_store.ex:423 | Location-independent legacy no-AAD read fallbacks still present (read-compat window); signing-key fallback needs key rotation first | Tracked (removal condition: read-only count of zero no-AAD blobs; rotate signing key first) |
| 6 | LOW | 04 + boot-hardening | storage_credentials.ex | Legacy v1 credential copies that were NOT imported (ENV-provided, already versioned, target changed) remain in `media_storage_config` + heap residue until column drop | Tracked (column-drop follow-up, ADR-033 §7 heap note) |

Informational / owner decisions (no severity):
- 503 + Retry-After vs `server_error` at code issuance when the SecretBox key is missing (oauth-modules-aad-binding owner question): recorded, configuration fault, fails closed either way.
- 1df10196: `idp_location/2,3` rescue every exception and catch exits from `Nebu.Matrix.idp_authorize_location/2`. Verified safe: the call returns only `{location, verifier, nonce}` (no conn/cookie/DB side effect before the raise), nothing is persisted on the `:error` branch, the IdP is never contacted with an empty client secret, the log line carries only `inspect(e.__struct__)` (no message, no args) and the catch of `:exit` additionally prevents a caller-side `GenServer.call` exit from formatting its payload into the crash log. `client_id` in the log is the already-validated registered client. The redirect target for `server_error` is the redirect_uri validated before `delegate/5`. Asymmetry (authorize -> `server_error` redirect, account -> 503 page) is UX only.
- HTTP `POST /admin/secrets/:name` and `/admin/config/role-mapping/compliance` do not re-check `session_exp` beyond the `:browser` pipeline refresh — identical to every pre-existing admin form POST (carried INFO from 11-16).
- `secret_versions.created_by/revoked_by` hold actor ids in an append-only ledger (erasure inventory classified; INFO carried).

## Cross-Story Patterns
- **Second role on the admin session (07 over 03):** one function `login_role/1` drives callback, refresh and `put_current_user/2`; a compliance session is `"admin" => false, "role" => "compliance"`; every admin gate matches `%{"admin" => true}` (`require_admin` plug `auth.ex:119`, `on_mount(:require_admin)` `:1858`, reauth start `:500`); every admin controller plugs `:require_admin` (grep: only `LoginController` has no gate, by design); Secrets routes use the dedicated `SecretsAccess` gate with the same predicates in plug, on_mount and handlers. Both claims => refused at login AND at refresh with an allowlisted audit row (`admin_login_refused`); a compliance token cannot run the admin reauth flow; no Matrix identity is provisioned for compliance. Compliance claim is path-scoped with no any-key fallback and requires path + value (fail closed when unset). The 2x-accepted any-key admin-claim scan is not widened by this role.
- **Compliance session lifetime:** HTTP refresh runs for compliance sessions in `fetch_current_user` (`:browser` pipeline) and re-derives the role from refreshed claims; a lost claim drops the session. LiveView sockets keep only a boolean refresh snapshot (no ciphertext in assigns) and re-check every 30 s (#2 residual).
- **Revoke integrity (02/03/07):** server-side plan comparison under `FOR UPDATE`, deactivate only for the active version and never for required secrets, last-live-version guard for required secrets, immutable ledger trigger unchanged.
- **AAD adoption completed (01/05/06):** all writers bind (cookie RT `[sub]`, session RT `[user_id, device_id]`, pending RT `[user_id, device_id, client_id]` re-sealed inside the issuing tx with rollback on mismatch, verifier `[state_hash]`, signing key `[kid]` + thumbprint/public-key check, client secret, `secret_versions` `(name, version)`); `open_v1` refuses non-empty AAD; reserved HKDF info prefix enforced. Only the tracked legacy readers remain (#5).
- **Migration chain:** 000065 (ledger + immutability trigger, fingerprint column now holds keyed HMAC), 000066 (nullable `target_changed_at`), 000067 (re-creates `config_update_mutable` with the 000056 key list verbatim + `compliance_group_claim`, `compliance_group_claim_path`; verified by set diff, no other key added; down restores 000056; no new grant, no data). No FK added without index; no plaintext secret column.
- **Audit allowlist:** all seven new actions (`secret_*` x5, `admin_login_refused`, `compliance_group_claim_changed`) are in `AuditWriter` `@known_actions`.
- **Deploy:** tofu templates require a 32-char `internal_secret` and use the new `SECRETS_VAL_*_FILE` names; Helm documents `SECRETS_ALLOW_READ` refused unless posture `normal`. e2e demo registry entries compile in only with the build arg.

## Accepted Risks
None at CRITICAL/HIGH. LOW #2, #3 accepted per story reports; #4 is a recorded owner decision.

## Follow-up Stories Required
None blocking. Already tracked in `docs/stories/secrets-module/follow-ups.md`: #1 (revealed value out of assigns), #5 (legacy fallback removal story, rotate signing key first), #6 (column drop + non-imported copies), owner decisions (503 vs server_error; media.storage.* deactivation).

## Summary
CRITICAL: 0 | HIGH: 0 | MEDIUM: 0 | LOW: 6 (all tracked/accepted/owner decision; no new untracked finding)

**Epic security gate:** PASS
