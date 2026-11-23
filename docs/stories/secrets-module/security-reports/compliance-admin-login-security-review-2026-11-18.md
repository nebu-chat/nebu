## Security Review — compliance-admin-login (epic secrets-module)

**Diff scope:** staged diff — compliance role at the admin OIDC callback / session refresh (`Nebu.Admin.Auth.login_role/1`, `compliance_claim?/1`, both-claims refusal + audit), whole-tree reauth fingerprint (`role_tree_fingerprint/1`, `reauth_tree_check/2`), new `POST /admin/config/role-mapping/compliance` (`RoleMappingController.update_compliance/2`), `SecretsAccess` compliance branch (`session_usable?/2`, bootstrap gate, `"admin" => false`), revoke-and-deactivate (`Nebu.Secrets.revoke/4`, `Store.Db.revoke_version/4`, SecretsLive dialog), migration 000067 (RLS mutable-key allowlist), CI e2e image split.
**Date:** 2026-11-18

### Prescan candidates

| Candidate | Decision |
|---|---|
| router.ex:281 new route `POST /config/role-mapping/compliance` | Dismissed. Controller-level `plug Nebu.Admin.Auth, :require_admin` (compliance session has `"admin" => false` -> redirect), Phoenix CSRF in `:browser`, `OAuthAdminHelpers.gate(:marker)` = strict fetch metadata + fresh re-auth marker bound to sub + page path, marker consumed after write, unframed via `unframed_path?/1`, body cap of the admin pipeline, output HEEx-escaped. |

### Verified (no finding)

- **Role derivation:** one function `login_role/1` drives callback, refresh and `put_current_user/2`; both claims -> `{:error, :both_claims}` (callback 403 fixed message, session keys deleted, audit row; refresh drops session). `put_current_user` maps both/neither to `"admin" => false`, no role (fail closed, unreachable anyway).
- **Compliance claim is path-scoped only** (`claim_at_path_matches?/3`, no any-key fallback); unset value OR path -> `nil` -> never matches.
- **Admin routes:** `require_admin` plug and the `:admin` live_session `on_mount` both match only `"admin" => true`; `SecretsController.put` keeps `:require_admin_role`; `SecretsAccess.compliance?/1` now requires `"admin" => false`.
- **Compliance re-auth** refused (`{:ok, "compliance"}` in reauth mode -> 403), no Matrix provisioning for compliance.
- **SecretsAccess (follow-up LOW #4 closed):** integer `session_exp` required, grace via the shared `refreshable?/2` (RT decrypts AND `refresh_grace_exp` integer and not passed), bootstrap required.
- **Revoke:** `deactivate` is a client param but is server-enforced: required secret -> `:cannot_deactivate_required` before I/O; non-active version -> `:not_active_version` rollback under `FOR UPDATE`. NULL pointer makes the active-secret JOIN return no row, so media.storage.* falls to ENV or fails closed, never the predecessor.
- **Logs / audit:** refusal log lines static and value-free; `admin_login_refused` and `compliance_group_claim_changed` added to `@known_actions`; audit-writer seam is set only in `config/test.exs`; audit failure keeps the refusal.
- **Migration 000067:** 000056 list verbatim + 2 keys, down restores verbatim; no grants change.
- **CI:** demo declarations only in `server-e2e:<sha>`; release / dev-* aliases still come from `build-server-image`.
- **Whole-tree fingerprint in the signed (not encrypted) session cookie:** unkeyed 48-bit hashes of the admin's own claim values; the cookie already carries `email` in clear and a cookie thief already holds the session. No new exposure worth a finding.

### Findings

| # | Severity | Location | Vulnerability | Remediation |
|---|----------|----------|---------------|-------------|
| 1 | LOW | server/lib/nebu/admin/secrets_access.ex:95 / secrets_live.ex:208 | Compliance LiveView socket not re-checked after mount (session_exp / IdP revocation) | Periodic in-socket `session_usable?` re-check or socket disconnect on session drop |
| 2 | LOW | server/lib/nebu/admin/role_mapping_controller.ex:110-133 | Compliance claim save checks only the SAVING admin's token; other admins holding the value are locked out (both_claims) at next login/refresh; path may be a user-editable claim | Show a warning naming the effect; document "choose an IdP-managed group claim" |
| 3 | LOW | server/lib/nebu/admin/secrets_live.ex:244-249 | Plan re-check (`revoke_plan` vs `pending`) runs outside the DB lock: a concurrent revoke between reload and `Db.revoke_version` makes the named successor differ from the actual one | Pass the expected successor / active version to `revoke_version` and compare under `FOR UPDATE` |

### Detail

**Finding #1 — Compliance socket outlives session expiry / IdP revocation** [LOW]
`on_mount` checks `session_usable?/2` once; `require_compliance/1` in event handlers only re-reads the role from `socket.assigns.current_user` (mount snapshot). A compliance socket left open keeps the ability to revoke (and revoke-and-deactivate, a media outage for media.storage.*) after `session_exp`/`refresh_grace_exp` lapse or after the IdP revokes the officer, until disconnect. This is the documented admin-side "websocket-only idle edge" MVP limit, now extended to a newly reachable role. Requires a stolen/unattended open tab. Remediation: a `Process.send_after` re-check of `session_usable?` against `session_exp` in SecretsLive (or `live_socket_id` + broadcast disconnect on session drop).

**Finding #2 — Compliance value can lock out other admins** [LOW]
`reauth_tree_check/2` refuses values held by the saving admin only. Any other admin whose token holds the value at the compliance path becomes a both-claims user and is refused at next callback/refresh (fail closed, audited, saving admin keeps access and can undo). The path is free (bounded dot-path), so an admin may pick a claim users can edit themselves (e.g. a self-service profile attribute), which would let users self-assign the compliance role. Admin-only, audited misconfiguration, no bypass. Remediation: page text warning (other admins / IdP-managed claims only); optionally refuse well-known user-editable OIDC standard claims (name, given_name, family_name, nickname, preferred_username, picture, website, locale, zoneinfo) as paths.

**Finding #3 — Successor shown in dialog not enforced in the DB transaction** [LOW]
`confirm/3` reloads the history and compares the plan, then calls `Nebu.Secrets.revoke/4` which locks and re-computes the predecessor independently. A second officer revoking between the two leaves a different (but still non-revoked, non-rotated-away) version active than the one named. The audit row records the real `active_version`, and no revoked version can be reinstated. Remediation: pass `expect_successor` to `revoke_version/4` and roll back on mismatch under the `FOR UPDATE` lock.

### Summary

CRITICAL: 0 — block commit
HIGH: 0 — block commit
MEDIUM: 0 — advisory, address before epic end
LOW: 3 — advisory

**Verdict:** APPROVED
