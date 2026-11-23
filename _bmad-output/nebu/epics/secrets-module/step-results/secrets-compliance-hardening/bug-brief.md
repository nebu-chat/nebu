# Bug run: compliance-admin-login + oauth-modules-aad-binding hardening follow-ups (epic secrets-module)

Source: docs/stories/secrets-module/follow-ups.md, sections "Follow-ups from `compliance-admin-login`" and "Follow-ups from `oauth-modules-aad-binding`". Owner request 2026-11-18 ("restlichen follow ups").
NOT in scope (owner decision pending): "Revoke and deactivate" for required secrets (media.storage.*); 503 vs server_error when the SecretBox key is missing at OAuth code issuance; removal of the legacy no-AAD fallbacks.
This run changes admin UI (role mapping page, revoke dialog): the UX gate applies.

## Items

### 1. Compliance LiveView socket is not re-checked after mount (SEC LOW 1; `admin/secrets_access.ex` ~line 95, `admin/secrets_live.ex` ~line 208)
A compliance session that expires, or whose IdP grant is revoked, keeps working in an open socket until it drops. Required: a periodic in-socket re-check with `SecretsAccess.session_usable?` (or the existing admin-socket
mechanism if one exists: look for it first and reuse it) that disconnects/redirects to login when the session is no longer usable; the interval is a module attribute, tests drive it with a short override or by sending the tick message directly.
Failing test first: a mounted compliance socket whose session has expired is disconnected after the tick, one whose session is still usable stays.

### 2. Compliance claim save can lock out other admins (SEC LOW 2; `admin/role_mapping_controller.ex` ~lines 110-133)
The save checks only the SAVING admin's token; other admins who hold the value get `both_claims` at their next login/refresh. Required: the role mapping page shows a visible warning next to the compliance form naming the effect
("anyone whose sign-in token contains this value together with the admin value is refused at the next sign-in; choose a group claim managed by your identity provider, not a user-editable field"), associated with the form (aria-describedby),
plus the same advice in the deployment guide section on role mapping (docs/architecture/07-deployment.md). Test: the warning text is rendered and referenced by aria-describedby.

### 3. Revoke dialog successor is not enforced inside the DB transaction (SEC LOW 3; `admin/secrets_live.ex` ~lines 244-249)
The re-check of `revoke_plan` vs `pending` runs outside the DB lock: a concurrent revoke between the reload and `Db.revoke_version` can make the successor named in the dialog differ from the actual one. Required: pass the expected successor / active
version into `Secrets.revoke/4` -> `Db.revoke_version/4` and compare it under `FOR UPDATE` inside the transaction; on a mismatch nothing changes and the dialog tells the operator to reload (distinct error, no value in logs). Failing test first: a revoke whose
expected successor is stale returns the mismatch error, writes no audit row and changes no active version.

### 4. UX advisories of the compliance-admin-login UX gate (docs: _bmad-output/nebu/epics/secrets-module/step-results/compliance-admin-login/ux-findings.md, 4 ADVISORY lines)
(a) two links with the identical name "Sign in again to save" in the stale-marker state of the role mapping page: make the accessible names distinct (which form each belongs to); (b) the success/error flash renders above the admin form while the
compliance form is below the fold: render each form's flash/alert adjacent to its own form or move focus to it after a redirect (pick one, keep it consistent for both forms); (c) the revoke dialog shows the secret name only in an sr-only span: show it visibly again;
(d) the compliance h2 has the same visual class as the page h1: use the h2 style of the other admin pages. Tests where observable (accessible names, element presence); a short note for what is visual only.

### 5. Open test MINORs of compliance-admin-login (see follow-ups.md "MINOR (tests, from the test review)")
- issuer and client id values posted as universal values to the compliance form are refused;
- `POST /admin/config/role-mapping/compliance` without CSRF and with cross-site fetch metadata is refused (the test setup sets `admin_csrf_bypass`: use a test that does not);
- `POST /admin/secrets/:name` as compliance asserts 403 AND that no secret version was written;
- positive HTTP GET `/admin/secrets` as compliance returns 200 with the list and no set control.
No `media.storage.*` secret versions may be written by tests outside the existing isolation (append-only table, order-dependent suites).

### 6. Open items of oauth-modules-aad-binding (see follow-ups.md "Follow-ups from `oauth-modules-aad-binding`")
- CHANGELOG.md / upgrade notes: one line for the rolling-upgrade gap ("an old node that redeems a code written by a new node copies the pending-bound idp_rt_enc verbatim into matrix_sessions; that session's first refresh fails once and the user signs in again; restart or drain all nodes together for this release").
- Behavioural tests (where feasible without a live IdP): an authz-request verifier blob copied onto another state_hash fails closed through the real callback / account flow; if not feasible through the HTTP path, through the module function that decrypts it, and say so.

## Constraints
No secret values, ciphertexts or tokens in logs or error terms. Dev agents run only unit tests: run every integration-tagged file you touch in the container with `--include integration` against a FRESH private compose project (nebu_s05 with `ports: !reset []`,
`down -v` afterwards, docker only with the sandbox disabled) and report exact commands and counts; the orchestrator runs the full suite. Record what is done in follow-ups.md (mark the items FIXED 2026-11-18) and what stays open.

## Clarifications after the test review (orchestrator, binding for the dev step)
- Item 1: an open socket cannot see an IdP revocation (it holds a snapshot; the HTTP keepalive refresh is the only place that detects it). The re-check enforces only what the snapshot carries: `session_exp` and `refresh_grace_exp`, with the exact
  semantics of `session_usable?`: a session whose `session_exp` has passed but which is still refreshable (valid refresh token, grace in the future) MUST stay usable, otherwise healthy tabs get logged out. Revocation stays bounded by
  `refresh_grace_exp` (state this in the follow-ups entry, do not claim more). Add a test that pins the "past session_exp but still refreshable stays" case; the interval may be implemented any way (`Process.send_after`, `:timer`), fix the static
  source-scan test so it does not depend on one spelling or one file.
- Item 4d: match the h2 convention of the other admin pages exactly (they use `text-heading font-semibold mb-2`); the test that forbids `text-heading` contradicts that and must be corrected to pin the sibling convention. Visual-only: say so.
- Item 6 CHANGELOG: the word "rolling" is required in the line (the test is right, the brief's quote was loose).
- Test hygiene to fix while there: the account-flow fail-closed test must include a control that the untampered flow completes and assert a specific outcome (not `!= 303`); remove the unused `Phoenix.ConnTest` import warning; give the `:plan_changed` dialog text a small public function so its wording is testable without a multi-line regex.
