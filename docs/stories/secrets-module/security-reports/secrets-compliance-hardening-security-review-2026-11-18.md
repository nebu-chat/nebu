## Security Review — secrets-compliance-hardening (bug run, epic secrets-module)

**Diff scope:** staged diff: compliance LiveView socket re-check (`secrets_access.ex`, `secrets_live.ex`), `expected:` successor check under `FOR UPDATE` in `Nebu.Secrets.revoke/4` -> `Db.revoke_version/4`, role mapping page compliance flash keys + lock-out warning + distinct re-auth link name (`role_mapping_controller.ex`, `role_mapping/index.html.heex`), revoke dialog visible secret name, deployment guide paragraph, new test file `compliance_hardening_test.exs`.
**Date:** 2026-11-18

Prescan candidates: none (file lists only the path trigger `role_mapping_controller.ex`).

### Findings

| # | Severity | Location | Vulnerability | Remediation |
|---|----------|----------|---------------|-------------|
| 1 | LOW | server/lib/nebu/admin/secrets_live.ex:62, server/lib/nebu/admin/secrets_access.ex:75 | Encrypted OIDC refresh-token blob (`admin_oidc_rt`) is now held in the LiveView assigns for the whole socket lifetime; `Phoenix.LiveView.Channel.format_status(:terminate, ...)` returns the full state, so any crash of a Secrets LiveView prints the ciphertext into the GenServer crash report | Snapshot a value-free boolean at mount (`rt_decrypts?`, computed once via the same decrypt) and re-check `session_exp` / `refresh_grace_exp` against it, or keep the blob out of assigns |

### Detail

**Finding #1 — refresh-token ciphertext in LiveView assigns reaches crash reports** [LOW]
`mount/3` stores `SecretsAccess.session_snapshot(session)` = `%{"admin_oidc_rt" => blob}` in `socket.assigns.auth_snapshot`. The LiveView channel's `format_status(:terminate, [_, state])` returns the state unchanged, and the Elixir logger translator prints `State: ...` on an abnormal termination, so a crash in any handler of the Secrets LiveView (for example a DB match error in `load_history`) writes the AES-GCM ciphertext of the IdP refresh token to the server log. It is ciphertext under the server cookie key and AAD-bound to the subject, and the same blob already sits in the operator's own cookie, so there is no direct exploit path; it violates the run constraint "no ciphertexts in logs" and widens what a log reader plus a later key compromise can recover. The blob never changes inside the socket, so its decryptability is constant: compute it once at mount and store only the boolean (plus nothing else), then evaluate `session_live?(user) or (rt_ok? and now <= refresh_grace_exp)`. Note: `revealed` (plaintext secret value, pre-existing, cleared by `:clear_revealed`) has the same crash-report exposure; not introduced here, already tracked in the reveal follow-ups.

### Verified (no finding)

- **Compliance session cannot reach admin write routes:** the only controller change is the flash key (`:compliance_info` / `:compliance_error`); routes, pipelines (`require_admin` on role mapping, `SecretsAccess :gate`/`:compliance`) and the `admin?/compliance?` predicates are unchanged. Flash texts are static literals rendered with HEEx escaping. The new test file adds the 403-plus-no-version-written assertion for `POST /admin/secrets/:name` as compliance.
- **`expected:` cannot bypass the gate:** `expected` is built server-side (`expected_plan/2` from the freshly reloaded `socket.assigns.versions` and the server-held `pending_revoke`); no client parameter feeds it. `confirm_revoke` still runs `require_compliance/1` and pins `name`/`version` to `pending_revoke` first. The DB check can only add a refusal (`rollback(:plan_changed)`), never relax an existing one; it runs after `FOR UPDATE` on the `secrets` row and before the required-secret and deactivate checks; the audit row is written only after `{:ok, _}`. Callers without the option keep the old behaviour. The DB successor query (`MAX(version) ... revoked_at IS NULL AND version < $2`) matches the page's `revoke_plan/2`.
- **Socket re-check:** uses the same predicate as the mount gate (`Auth.session_usable?/2`); applies only to compliance sockets, one timer per socket (cancel before reschedule, so hand-sent ticks cannot fan out); on failure clears `pending_revoke`/`revealed` and redirects. A socket survives at most until the mount snapshot's `refresh_grace_exp` (IdP revocation is not visible to the socket; documented, matches the brief's clarification).
- **No secret value / ciphertext in error terms or logs from the new revoke path:** `:plan_changed` is an atom; the transaction helper logs op/name/exception class only; `revoke_message(:plan_changed)` is a fixed string.
- **Templates:** the lock-out warning and the visible secret name use HEEx interpolation (`{@pending_revoke.name}` escaped, and the name is a registry-validated secret name); no `raw/1`.
- **Docs:** the deployment guide paragraph contains no secret material.

### Summary

CRITICAL: 0 — block commit
HIGH: 0 — block commit
MEDIUM: 0 — advisory, address before epic end
LOW: 1 — advisory

**Verdict:** APPROVED
