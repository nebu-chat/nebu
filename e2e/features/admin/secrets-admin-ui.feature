@secrets-admin-ui
Feature: Admin UI — Secrets page (status, set, revoke, history)
  As an admin or compliance operator
  I want a Secrets page that shows every registered secret's status and lets me change or revert it
  So that I can rotate credentials without redeploying and prove who changed what

  # Story: secrets-module / secrets-admin-ui (AC1-AC8, ADR-033 section 4) — ATDD: written FIRST (Epic 3 retro), red until the
  # page exists. Runner: playwright-bdd (admin-ui project). Steps: e2e/step-definitions/admin/secrets-admin-ui.steps.ts.
  # Reused steps (NOT redefined): "the Nebu stack is running", "bootstrap has been completed", "the operator is logged in as admin",
  # "the operator navigates to {string}", "the page shows {string}" (admin/bootstrap.steps.ts),
  # "the page has no detectable accessibility violations" (oauth/oauth-account-management.steps.ts).
  #
  # Real flows only (no cookie forging): the operator signs in through the real OIDC login at Dex — kai@example.com
  # (group instance_admin -> role admin) and compliance@example.com (group compliance_officer -> role compliance).
  #
  # Preconditions the compose e2e stack must provide (dev-story: registry + compose env; the registry's production list is empty
  # and the test-only declarations of config/test.exs are not part of the release image):
  #   * two registered, OPTIONAL string secrets: `e2e.secretsui.demo_key` (label "E2E demo key") and `e2e.secretsui.env_key`
  #     (label "E2E environment key"), neither `required` — required ones cannot be revoked down to nothing (unit-tested instead)
  #   * the compose env sets SECRETS_VAL_E2E_SECRETSUI_ENV_KEY=e2e-secrets-ui-env-value-0001 (synthetic), SECRETS_ALLOW_ENV_OVERWRITE=false,
  #     and leaves SECRETS_ALLOW_READ unset (no reveal control in e2e)
  #   * the Dex compliance user (compliance@example.com, group compliance_officer) is accepted by the Secrets page with the role "compliance"
  #     (story compliance-admin-login): the scenarios that need it first configure the compliance claim ("compliance_officer" at the path
  #     "groups") through the role mapping page with a real fresh sign-in (step "the compliance claim is configured as ...")
  #
  # NOTE: the function part of a secret name is [a-z0-9]+ (Nebu.Secrets.Registry), hence `secretsui`, not `secrets_ui`.
  #
  # Markup contract (shared with server/test/nebu/admin/secrets_live_test.exs): [data-page="secrets"]; rows
  # [data-role="secret-row"][data-secret-name]; cells [data-field=label|source|version|fingerprint|required|status-text];
  # set form form[action="/admin/secrets/NAME"] with input[name="secret[value]"] + a submit button; history page
  # /admin/secrets/NAME/history with rows [data-role="secret-version-row"][data-version] and cells
  # [data-field=version|created-by|created-at|state]; revoke link/button [data-role="revoke-version"] opens the dialog
  # [data-role="revoke-confirm"][role="dialog"] with the buttons "Confirm revoke" and "Cancel".
  #
  # Hygiene: secret versions are immutable and cannot be deleted, so every scenario compares RELATIVE versions (it reads the active
  # version first). The synthetic values typed here are never real credentials.

  Background:
    Given the Nebu stack is running
    And bootstrap has been completed
    And the operator is logged in as admin

  @ac1 @ac8
  Scenario: The list shows every registered secret with its status and never a value
    When the operator navigates to "/admin/secrets"
    Then the Secrets page lists the secret "e2e.secretsui.demo_key" with the label "E2E demo key"
    And the Secrets page lists the secret "e2e.secretsui.env_key" with the label "E2E environment key"
    And the status of the secret "e2e.secretsui.demo_key" is written in words
    And the page has no detectable accessibility violations

  @ac2 @ac5
  Scenario: An admin sets a value, the status changes and the value is never shown
    When the operator navigates to "/admin/secrets"
    And the operator remembers the active version of the secret "e2e.secretsui.demo_key"
    Then the value field of the secret "e2e.secretsui.demo_key" is a labelled password field that is empty and not auto-completed
    When the operator sets the secret "e2e.secretsui.demo_key" to a new synthetic value
    Then the source of the secret "e2e.secretsui.demo_key" is "database"
    And the active version of the secret "e2e.secretsui.demo_key" is one higher than remembered
    And the secret "e2e.secretsui.demo_key" shows a fingerprint
    And the value field of the secret "e2e.secretsui.demo_key" is empty again
    And the page does not contain the typed secret value
    And the audit log has a "secret_put" entry for "e2e.secretsui.demo_key"

  @ac2 @ac8
  Scenario: The set form is operable with the keyboard only
    When the operator navigates to "/admin/secrets"
    And the operator remembers the active version of the secret "e2e.secretsui.demo_key"
    And the operator sets the secret "e2e.secretsui.demo_key" to a new synthetic value using only the keyboard
    Then the active version of the secret "e2e.secretsui.demo_key" is one higher than remembered
    And the page does not contain the typed secret value

  @ac3
  Scenario: A secret provided by the environment is read-only
    When the operator navigates to "/admin/secrets"
    Then the secret "e2e.secretsui.env_key" is shown as "set by environment" and read-only
    And the set control of the secret "e2e.secretsui.env_key" is disabled
    And the page does not contain the environment value of the secret "e2e.secretsui.env_key"

  @ac4
  Scenario: There is no delete control anywhere
    When the operator navigates to "/admin/secrets"
    Then the page has no delete, purge or remove control

  @ac4 @ac5 @ac7 @ac8
  Scenario: A compliance officer revokes the active version after an explicit confirmation
    # the compliance claim is configured by the admin (the Background session), two versions are written, then the compliance officer reverts
    Given the compliance claim is configured as "compliance_officer" at the claim path "groups"
    When the operator navigates to "/admin/secrets"
    And the operator sets the secret "e2e.secretsui.demo_key" to a new synthetic value
    And the operator sets the secret "e2e.secretsui.demo_key" to a new synthetic value
    And the operator signs out and signs in as the compliance officer
    And the operator navigates to "/admin/secrets/e2e.secretsui.demo_key/history"
    Then the history of "e2e.secretsui.demo_key" lists at least 2 versions with creator, time and state in words
    And the history page does not contain the typed secret value
    When the operator remembers the active version of the secret "e2e.secretsui.demo_key" in the history
    And the operator asks to revoke the active version of "e2e.secretsui.demo_key"
    Then a revoke confirmation dialog is shown with keyboard focus inside it
    And the page has no detectable accessibility violations
    When the operator cancels the revoke confirmation
    Then the active version of the secret "e2e.secretsui.demo_key" in the history is unchanged
    When the operator asks to revoke the active version of "e2e.secretsui.demo_key"
    And the operator confirms the revoke
    Then the remembered version of "e2e.secretsui.demo_key" is shown as revoked in words
    And the previous version of "e2e.secretsui.demo_key" is now the active one
    And the audit log has a "secret_revoked" entry for "e2e.secretsui.demo_key"
    And the page has no detectable accessibility violations

  @ac5
  Scenario: A compliance officer cannot set a value
    Given the compliance claim is configured as "compliance_officer" at the claim path "groups"
    When the operator signs out and signs in as the compliance officer
    And the operator navigates to "/admin/secrets"
    Then the Secrets page has no value field for the secret "e2e.secretsui.demo_key"
