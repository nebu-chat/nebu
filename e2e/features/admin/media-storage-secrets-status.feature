@media-storage-secrets
Feature: Admin UI — the storage form shows the status of the storage credentials instead of input fields
  As an instance admin
  I want the media storage credentials managed as secrets and shown as a status on the storage form
  So that the keys are versioned, audited and revocable and never typed into (or echoed by) the storage form

  # Story: secrets-module / media-storage-consumes-secrets (AC4, AC9, ADR-033 section 7.3) — ATDD: written FIRST, red until the form shows
  # the status block. Runner: playwright-bdd (admin-ui project). Steps: e2e/step-definitions/admin/media-storage-secrets-status.steps.ts.
  # Reused steps (NOT redefined): "the Nebu stack is running", "bootstrap has been completed", "the operator is logged in as admin",
  # "the operator navigates to {string}" (admin/bootstrap.steps.ts), "the page has no detectable accessibility violations"
  # (oauth/oauth-account-management.steps.ts).
  #
  # Real flows only: the admin signs in through the real OIDC login at Dex. The page is READ (and "Test Connection" is a read-only
  # request, nothing is saved), so the scenarios leave no state behind.
  #
  # Precondition the compose e2e stack provides (dev-story, AC6): docker-compose.yml wires the object store credentials as
  # SECRETS_VAL_MEDIA_STORAGE_ACCESS_KEY_ID_FILE / SECRETS_VAL_MEDIA_STORAGE_SECRET_ACCESS_KEY_FILE (the files .secrets/media_storage_app_*_key
  # that `make setup` generates) and no row of media_storage_config points to another endpoint than NEBU_MEDIA_STORAGE_ENDPOINT, so both
  # credentials are "environment" / "set" / bound "yes".
  #
  # Markup contract (shared with server/test/nebu/admin/media_settings_secrets_status_test.exs): [data-role="storage-credentials"]
  # (inside the Storage Target section) with a[href="/admin/secrets"] and one [data-role="storage-credential"][data-secret-name=NAME] row
  # per secret; cells [data-field=source|version|state|bound] hold WORDS (environment | database | not set; set | not set; yes | no).
  # The result of Test Connection stays p.alert[role=status|alert].
  #
  # Hygiene: nothing is typed, nothing is saved. The credential values are read from the generated secret files only to prove that they
  # never reach the page.

  Background:
    Given the Nebu stack is running
    And bootstrap has been completed
    And the operator is logged in as admin

  @ac4-status-instead-of-fields
  Scenario: The storage form shows the status of both credentials and has no credential input
    When the operator navigates to "/admin/media/settings"
    Then the media settings page has no access key or secret key input
    And the media storage credential "media.storage.access_key_id" shows its status in words
    And the media storage credential "media.storage.secret_access_key" shows its status in words
    And the media storage credentials link to the Secrets page
    And the page has no detectable accessibility violations

  @ac4-ac9-credentials-bound-to-the-target
  Scenario: The credentials of the stack come from the environment and are bound to the current target
    When the operator navigates to "/admin/media/settings"
    Then the source of the media storage credential "media.storage.access_key_id" is "environment"
    And the source of the media storage credential "media.storage.secret_access_key" is "environment"
    And the media storage credential "media.storage.access_key_id" is bound to the current target
    And the media storage credential "media.storage.secret_access_key" is bound to the current target

  @ac4-test-connection-never-echoes
  Scenario: Test Connection shows a result and the page never contains the credentials
    When the operator navigates to "/admin/media/settings"
    And the operator tests the storage connection
    Then the storage connection test shows a result
    And the page does not contain the storage credentials
