---
story_id: compliance-admin-login
title: "Compliance officers sign in to the admin UI, the compliance claim is configurable, and a revoke names the version that becomes active"
epic: secrets-module
status: done
security_review: required
matrix: false
ui: true
traceability_id: REQ-2026-002
created: 2026-11-18
---

## Story

**As** a compliance officer, **I want** to sign in to the admin UI with my own configurable claim, review the Secrets history and revoke a bad version, **so that** a revoke never silently reinstates a credential that was rotated away, and a compliance session can never write configuration or secret values.

## Acceptance Criteria

```gherkin
Feature: Compliance officers sign in to the admin UI, the compliance claim is configurable, and a revoke names the version that becomes active
  # Story compliance-admin-login (epic secrets-module; ADR-033 section 4; follow-ups "compliance-admin-login", "Must hold when the compliance-login
  # story lands", SEC Gate 2 LOW #3 and LOW #4). ATDD: every scenario is first a failing test (ExUnit for the server, Playwright for the UI).
  #
  # OWNER DECISIONS 2026-11-18 (binding):
  #   (1) A token that satisfies BOTH the admin claim and the compliance claim is REFUSED at login: fail closed, a non-leaking message, one audit
  #       row, no session (separation of duties).
  #   (2) The compliance claim mirrors the admin claim. New server_config keys, named after the admin keys (admin_group_claim and
  #       admin_group_claim_path, read by Nebu.Admin.Auth.admin_group_claim/0 and admin_group_claim_path/0):
  #         compliance_group_claim       the value the compliance check looks for
  #         compliance_group_claim_path  the dot-path the value is looked up at (e.g. "groups" or "realm_access.roles")
  #       Editable on the role mapping page with the same self-lockout and re-authentication protections as the admin claim. NOT in the bootstrap
  #       wizard. Unset (value OR path empty) = compliance login disabled. No NEBU_OIDC_* / NEBU_ADMIN_* / any env variable (ADR-022).
  #       Unlike the admin check there is NO any-key fallback: without a stored path the compliance claim never matches (fail closed).
  #
  # Hard constraints: ADR-018 (SQL inline in the handler, no repository or service layer); no secret value and no token claim value in any log
  # line, audit metadata or error term; WCAG 2.1 AA on the changed UI; a session with the compliance role never reaches an admin write route.
  #
  # Implementation pointers (verified in the code): Nebu.Admin.Auth.normal_callback/4 (check_admin/1 today refuses everything but the admin claim),
  # put_current_user/2 (writes "admin" and "session_exp"/"refresh_grace_exp" but no "role" today), refresh_admin_session/1 (re-checks only the
  # admin claim, so a compliance-only session is dropped there today), admin_claim?/1 and the claim readers. Nebu.Web.OidcClaims
  # .claim_at_path_matches?/3 and string_values_at/2 are the shared claim matchers. Nebu.Admin.SecretsAccess.on_mount/4 compliance branch accepts
  # a session without session_exp and does not check bootstrap (follow-ups LOW #4). Nebu.Admin.RoleMappingController (update/2, save/2, refusal/2)
  # and templates/role_mapping/index.html.heex hold the admin claim form. Nebu.Admin.SecretsLive (request_revoke, confirm_revoke, do_revoke) and
  # Nebu.Secrets.revoke/3 / Nebu.Secrets.Store.Db.revoke_version/3 hold the revoke path. Migration number: 000067 (000066 is the last one).
  #
  # Traceability: REQ-2026-002.

  # ── (a) sign-in and session ────────────────────────────────────────────────────────────────────────────────────────────────────────────

  Scenario: A compliance-only user signs in to the admin UI with a compliance session
    Given a user whose verified token satisfies the compliance claim (compliance_group_claim_path and compliance_group_claim) and not the admin claim
    When the user completes the OIDC login at /admin/callback
    Then the admin-UI session holds "admin" => false and "role" => "compliance", with "session_exp" and "refresh_grace_exp" always written, the user lands on /admin/secrets (not /admin/dashboard, which would redirect back to the login), no Matrix identity is provisioned for it, and a user with the admin claim keeps "admin" => true and "role" => "admin"
    # The HTTP session refresh (fetch_current_user/2 -> refresh_admin_session/1) re-derives the role from the REFRESHED token: a compliance-only token keeps
    # the session with "role" => "compliance" (today it is dropped); an admin token keeps "role" => "admin"; a token that satisfies both claims is refused
    # (scenario 2); a token that satisfies neither clears the session and redirects to /admin/login as today. One role function in Nebu.Admin.Auth is
    # used by normal_callback/4, refresh_admin_session/1 and put_current_user/2, so the three cannot disagree.

  # ── (owner decision 1) both claims ─────────────────────────────────────────────────────────────────────────────────────────────────────

  Scenario: A user whose token satisfies both claims is refused at login
    Given a user whose verified token satisfies the admin claim and the compliance claim
    When the user completes the OIDC login at /admin/callback
    Then the callback answers 403 with a fixed message that names neither a claim path nor a claim value, no admin or compliance session is created or kept, and exactly one audit row (action "admin_login_refused", reason "both_claims", actor = the subject, no claim value) records the refusal, and if that audit row cannot be written the login is still refused and one value-free error line is logged
    # The same refusal applies to a session refresh that finds both claims: the session is dropped and the user is sent to /admin/login with one audit row.
    # The bootstrap wizard (bootstrap_confirm_claim/2) is not changed: the compliance keys are unset until the role mapping page sets them.

  # ── (a)+(b) what a compliance session may reach ─────────────────────────────────────────────────────────────────────────────────────

  Scenario: A compliance session reaches only the secrets pages and no other admin route
    Given a signed-in compliance session (admin false, role compliance, session_exp in the future, refresh token decryptable, bootstrap completed)
    When the session requests every admin route outside the secrets pages (dashboard, audit log, users, rooms, spaces, config including the role mapping and the claim mapping (GET and POST), logs, media, compliance, OAuth registrations and OAuth clients (GET and POST), and the admin LiveViews) and POST /admin/secrets/:name
    Then each route family answers with a redirect to /admin/login through :require_admin (HTTP) or the on_mount gate of the admin live_session (LiveView), with no state changed, and POST /admin/secrets/:name answers 403 with no version written; one test per route family proves it
    # SecretsAccess.on_mount/4, compliance branch (LOW #4): refuses a session without an integer session_exp, halts with a redirect to /admin/login while
    # bootstrap is not completed, and accepts an expired session only inside the refresh grace bound: the same predicate Nebu.Admin.Auth uses for the
    # admin branch (one shared function, refresh_grace_exp not passed and the stored refresh token decrypts). SecretsAccess.compliance?/1 requires
    # "admin" => false, so a session that has both flags is never a compliance session. The HTTP secrets gate keeps admin and compliance sessions only.

  # ── (c) role mapping page ─────────────────────────────────────────────────────────────────────────────────────────────────────────────

  Scenario: The role mapping page sets, validates and disables the compliance claim
    Given an admin who has just signed in again for the role mapping page, so a fresh re-authentication marker bound to that page is present
    When the admin saves the compliance claim path and value, or saves an empty compliance value to disable compliance login
    Then a change is applied only when every rule holds and otherwise nothing is written: the path is a dot-path of non-empty segments of bounded length; the value is non-empty, is not a universal value of the admin form (openid, profile, email, offline_access, default-roles-*, everyone and the like, and the configured issuer and client ids), is not satisfied by the saving admin's own fresh sign-in (the same fingerprint check as the admin self-lockout guard, applied to the whole claims tree so the path can be chosen on the form; an undecidable check is a refusal), and does not make the compliance pair equal to the admin pair; the admin claim save is refused when its new value equals the stored compliance pair at the same path; an empty value disables compliance login and the page says so in words; the save needs the fresh marker and the marker is consumed after a successful write; each applied change writes exactly one audit row (action "compliance_group_claim_changed", metadata: the configured path and value as the admin row records its value, no token claim value beyond them, no secret), and every refusal is an inline error bound to its field (role="alert", aria-invalid, aria-describedby) with keyboard-only operation and no contrast or name-role-value failures (WCAG 2.1 AA)
    # The compliance POST is a route of its own, protected like the admin save (Nebu.Admin.OAuthAdminHelpers.gate/3 with the :marker level, strict fetch
    # metadata, CSRF, not framable). The page keeps the admin field and states the compliance state ("enabled: path ... value ..." or "disabled").
    # Inline SQL only (ADR-018), through Nebu.Admin.DB.save_config_audited/2 as the admin save does. No new env variable, no change to the bootstrap wizard.

  # ── (d) revoke names the successor (SEC Gate 2 LOW #3, prerequisite) ───────────────────────────────────────────────────────────────────

  Scenario: Revoking the active version names the version that becomes active and offers revoke and deactivate
    Given a compliance officer on the history page of a secret whose active version is 3 and whose version 2 is not revoked
    When the officer asks to revoke version 3 and then confirms the revoke
    Then the confirm dialog (role="dialog", aria-modal, focus inside, Cancel focused by default, Escape cancels) names version 2 as the version that becomes active and offers "Confirm revoke" (version 2 becomes active) and "Revoke and deactivate" (no version is active afterwards, which is refused for a required secret), and nothing else; with no earlier live version the dialog says that no version will be active and offers only "Revoke and deactivate" when the secret is not required; asking to revoke a version that is not the active one names that the active version stays unchanged and offers only "Confirm revoke"; a cancelled dialog changes nothing; each confirmed revoke writes one "secret_revoked" audit row with the name, version, fingerprint, the resulting active version and whether it was deactivated; and for media.storage.* a deactivated secret leaves the server without a database credential (fail closed, or the environment value where one is set), never the rotated-away predecessor
    # Deactivation is UPDATE secrets SET active_version = NULL in Nebu.Secrets.Store.Db (the column is nullable, the grants already allow it); no schema change.
    # Tests: ExUnit for Nebu.Secrets.revoke/3 (both options, required secret, media.storage.* fail-closed), the LiveView (dialog text, focus, cancel,
    # the successor named in the dialog equals the version that becomes active), and the markup contract of the dialog (data-role="revoke-confirm").

  # ── (e) end to end, deployment and CI (owner decision (e)) ─────────────────────────────────────────────────────────────────────────────
  # These are not Gherkin scenarios of this story; they are its Definition of Done for the e2e and build parts:
  #   * dev/dex/config.yaml ALREADY holds compliance@example.com (username compliance, userID ...0002, group compliance_officer) and
  #     compliance2@example.com (group compliance_officer). No Dex user is added or changed; verify the existing entry instead of duplicating it.
  #   * e2e/features/admin/secrets-admin-ui.feature: remove @pending-feature and its "pending story compliance-admin-login" comment from the two scenarios
  #     "A compliance officer revokes the active version after an explicit confirmation" and "A compliance officer cannot set a value". The step
  #     "the operator signs out and signs in as the compliance officer" already exists in e2e/step-definitions/admin/secrets-admin-ui.steps.ts.
  #   * The e2e stack needs the compliance claim configured before those scenarios run (value "compliance_officer", path "groups", the Dex flat claim).
  #     It is set by a precondition step through the role mapping page with a real fresh sign-in (the dev Dex already runs with
  #     NEBU_ADMIN_REAUTH_ALLOW_MISSING_AUTH_TIME). No seeding through an env variable and no bootstrap wizard field.
  #   * Reveal re-check end to end: a separate run with SECRETS_ALLOW_READ=true and NEBU_DEPLOYMENT_POSTURE=normal. The default compose env keeps
  #     SECRETS_ALLOW_READ unset. The reveal control is shown to the compliance session only, and the value is shown once.
  #   * CI build-server-image (.gitlab-ci.yml) passes --build-arg NEBU_E2E_SECRETS_DECLARATIONS=true ONLY for the image the e2e jobs run from
  #     (NEBU_E2E_PREBUILT=1 uses the build-server-image registry image on merge request and main pipelines). Main, release and dev-* images
  #     keep the argument unset: the attested dev images must not carry the e2e.secretsui.* demo declarations. Give the e2e image its own tag
  #     or its own job, and leave the release and dev-* destinations unchanged.
  #   * Migration 000067_config_compliance_claim_mutable.up.sql (and .down.sql): the config_update_mutable policy of 000056 (the latest one,
  #     it already lists matrix_session_ttl_seconds; 000049 is no longer the complete list) VERBATIM plus compliance_group_claim and
  #     compliance_group_claim_path. Rolling-deploy safe.
  #   * Deployment templates: deploy/ (Helm, OpenTofu), docker-compose.yml and the Helm values stay unchanged. No new environment variable.
  #     The deployment guide gets the role mapping page section for the compliance claim (the admin self-lockout section is the model).
```

## Definition of Done

- [ ] All Gherkin scenarios have failing tests (ATDD)
- [ ] All tests pass (green)
- [ ] Code review clean (0 MAJOR)
- [ ] Security review (if required) clean
