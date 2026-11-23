# Old tests that encode behaviour this story removes (media-storage-consumes-secrets)

Written by the ATDD agent (TEA mode). The old tests are NOT edited here: the dev removes or rewrites them. Counts are the
number of matching lines found by grep, so they are a hint for the size of the change, not a spec.

What goes away (the triggers of this list):

* `StorageConfig.upsert/2` accepting `access_key` / `secret_key`, the errors `:secret_required` and `:key_pair_required`,
  `without_blank_keys/1`, the `access_key_encrypted` / `secret_key_encrypted` columns as a credential source or sink;
* the env credential reader (`NEBU_MEDIA_STORAGE_ACCESS_KEY[_FILE]`, `NEBU_MEDIA_STORAGE_SECRET_KEY[_FILE]`) in
  `runtime.exs`, `StorageConfig.default_env_reader/0`, `env_credentials/1`, `resolve_env_secret/3`;
* `get_for_connection/0` / `request_target/0` / `test_connection/1` resolving credentials from the row or the env reader;
* the two key inputs of the storage form and the "Currently configured" / `:secret_required` re-render messages;
* the "stored credentials of the stored endpoint" rule of `test_connection/1` that answers `:secret_required`.

How the replacement tests provide credentials: `Nebu.Media.StorageSecretsSupport` (`server/test/nebu/media/storage_secrets_support.exs`):
`env_secrets!/1` (ENV store behind `:secrets_env_reader`), `FakeDbStore` + `fake_db!/1` (DB-like versions with `created_at`),
`saved_row/1` (row without credentials, with `target_changed_at`). The row loader seam (`T.install_row/1`) and env reader seam
(`T.install_env/1`) keep their meaning for the NON-secret fields.

## server/test/nebu/media

| File | What must change |
|---|---|
| `storage_admin_target_support.exs` | `saved_row/1` encrypts `:access_key` / `:secret_key` into `*_encrypted` and the docs name the env credentials: drop the credential attrs (keep the helper for the migration tests only), `operations/0` callers must install Secrets credentials first (add `T.isolate!` + Secrets isolation or use `StorageSecretsSupport.isolate!/1`). |
| `storage_config_test.exs` | AT1 / AT2 (masked env keys), AT3 (`_FILE` precedence of the env key), AT4 / AT5 / AT6 / AT12 (upsert with keys, ciphertext, `get_for_connection` decrypt, SecretBox raise), AT10 (broadcast test that upserts keys), "secretbox-v2 M1" (previous-key file during `get/0`), the whole `describe "admin-forms-gate-sweep D4: stored credentials only for the stored endpoint"` (`:secret_required`, typed keys) and every `access_key:` / `secret_key:` in loader rows (13 `*_encrypted`, 12 env, 27 `get_for_connection` mentions) and the moduledoc seam contract: rewrite onto Secrets (credentials) and `:use_secrets_module`; keep the non-secret tests (endpoint, bucket, template, iam/sts, SSRF, DB-override). |
| `storage_config_key_rules_test.exs` | Delete `describe "upsert: exactly one key is never saved"` (`:key_pair_required` / `:secret_required`, now `:use_secrets_module`); rewrite `describe "Test Connection: blank form keys use the stored credentials..."` (now `{:error, :target_credentials_required}` for another target, operational class for the stored target, candidate without keys); the `describe "the save-time key check reads the row being written..."` only survives as far as `upsert/2` still reads the fresh row to decide `target_changed_at` (`:storage_config_unavailable` semantics: dev decides, then adapt). |
| `storage_config_one_key_test.exs` | Whole file is about half a key pair (`:key_pair_required` x5, `*_encrypted` x3): delete (covered by `StorageSecretsSavePathTest`). |
| `storage_config_audit_fields_test.exs` | `changed_fields` expectations name `:access_key` / `:secret_key` (6 `*_encrypted`, `:key_pair_required` x3, blank-key semantics of `without_blank_keys/1`): the audit names no credential any more, a credential in `fields` is `:use_secrets_module` and writes nothing. |
| `storage_config_endpoint_save_test.exs` | `:secret_required` x9 and saved keys (`*_encrypted` x4): an endpoint / use_ssl change is saved without keys and writes `target_changed_at`; remove the key-pair expectations. |
| `storage_config_default_loader_test.exs` | The env seam still lists `NEBU_MEDIA_STORAGE_ACCESS_KEY` / `_SECRET_KEY` (harmless, drop them); the default loader's SELECT list loses the `*_encrypted` columns and gains `target_changed_at`. |
| `media_storage_credential_binding_test.exs` | Whole file: credentials from the saved row (`access_key:` / `secret_key:` in `saved_row`, NULL / corrupt row credentials fail closed, env credentials for a row without endpoint, "decrypt failure logged once"). Replaced by `StorageSecretsBindingTest` (AC9) and `StorageSecretsFailClosedTest` (AC7); keep only the "at most one warning per operation, no secret in the log" idea, now driven by an unreadable Secrets `_FILE`. |
| `media_storage_env_equal_credentials_test.exs` | Whole file: `NEBU_MEDIA_STORAGE_ACCESS_KEY` / `_SECRET_KEY` as env credentials of the environment's own target, saved keys winning, `get/0` showing masked env / saved keys. The env-target rule survives as AC9.3 with `SECRETS_VAL_MEDIA_STORAGE_*` (see `StorageSecretsBindingTest`); the `get/0 reports the credentials the operational path would use` describe is obsolete (status instead, AC4). |
| `media_storage_unreadable_credentials_test.exs` | `NEBU_MEDIA_STORAGE_*_FILE` unreadable files and "at-rest key file for saved credentials" describes: move to `SECRETS_VAL_MEDIA_STORAGE_*_FILE` (the new `StorageSecretsFailClosedTest` covers it); `archive_bucket/0` credential-free tests (`*_encrypted` corrupt rows) lose the corrupt-row setup. |
| `media_storage_secrets_not_logged_test.exs` | Canaries are env / row credentials (`NEBU_MEDIA_STORAGE_ACCESS_KEY`, `saved_row` keys): re-point the canaries at `SECRETS_VAL_MEDIA_STORAGE_*`. |
| `media_storage_upload_credentials_test.exs` | Env and saved-row credentials sign the uploads (`*_encrypted` x2, env x4): provide credentials through `StorageSecretsSupport.env_secrets!/1`. |
| `media_storage_admin_target_test.exs` | The five operations are driven with `NEBU_MEDIA_STORAGE_ACCESS_KEY` (x9) env credentials and `saved_row` keys: install the credentials in the Secrets ENV store; a saved endpoint != env target now needs DB-version credentials (`FakeDbStore`) or none. |
| `media_storage_refresh_resilience_test.exs` | `get_for_connection/0` x2 and env credentials (x2) in the refresh / TTL tests: credentials come from Secrets (not cached by `StorageConfig`), the "last good snapshot" assertions stay. |
| `media_storage_blank_endpoint_test.exs`, `media_storage_error_shapes_test.exs`, `media_storage_error_bodies_test.exs`, `media_storage_router_errors_test.exs` | Make storage callable with `saved_row(%{access_key: ..., secret_key: ...})` or `NEBU_MEDIA_STORAGE_ACCESS_KEY`: supply the credentials through the Secrets ENV store instead; assertions on error shapes stay. |
| `neutral_media_storage_env_names_test.exs` | Scenario 1 and 2 (credentials through the neutral names, `_FILE` precedence), scenario 5 (canary credentials via `NEBU_MEDIA_STORAGE_ACCESS_KEY`), `get_for_connection()` credential asserts and the CHANGELOG scenario (`@renames` expects `NEBU_MEDIA_STORAGE_ACCESS_KEY` etc. as REPLACEMENT names; they are removed again, the `NEBU_MINIO_*_KEY` rows now map to `SECRETS_VAL_MEDIA_STORAGE_*`; the release-note text of the first rename entry changes): rewrite those scenarios, keep endpoint / bucket / use_ssl / archive / iam / sts parts. |
| `storage_pinned_target_test.exs` | `test_connection` with stored credentials (`NEBU_MEDIA_STORAGE_ACCESS_KEY` env x4, `:secret_required` x2, blank candidate keys): stored credentials come from Secrets, a candidate that is not the stored target answers `{:error, :target_credentials_required}`, the candidate map has no key fields. |
| `storage_pinned_target_support.exs`, `storage_pinned_http_client_test.exs` | Only the candidate builders carry `access_key` / `secret_key`; check that the pinned-client tests still build the ExAws overrides (`access_key_id`, `secret_access_key`) directly (probably no change). |

## server/test/nebu/admin

| File | What must change |
|---|---|
| `media_settings_storage_errors_test.exs` | Whole file: `:secret_required` x10, `:key_pair_required` x4, `*_encrypted` x6, form `access_key` / `secret_key` x19 re-render messages and hints. The controller paths are gone: delete, keep only the invalid-endpoint / template re-render cases (move them next to `MediaSettingsSecretsStatusTest` or to the existing controller test). |
| `media_settings_fresh_save_test.exs` | "Key fields say Not currently configured / Currently configured" describe, the half-pair re-render, `:secret_required` x2, env credentials for the first save and `form/1` carrying `access_key` / `secret_key`: the keys are no form fields; keep the first-save-keeps-the-env-target scenario with Secrets credentials. |
| `media_settings_storage_save_test.exs` | Saves that carry keys (writer columns with `access_key_encrypted`, `*_encrypted` x6, 8 form key params): saves carry no keys, target change writes `target_changed_at`. |
| `media_settings_storage_audit_test.exs` | `changed_fields` containing `:access_key` / `:secret_key`, form keys x3: the audit never names credentials. |
| `media_settings_controller_test.exs` | Page pre-fill / masked display from a row with `access_key_encrypted` x5 and `get_for_connection`: the page shows the status block instead (AC4). |
| `admin_media_settings_gate_test.exs`, `admin_reauth_button_flow_media_test.exs` | Posts the storage form with `access_key` / `secret_key` (and one `*_encrypted` row): drop the key params from the form maps. |
| `admin_reauth_button_flow_request_logging_test.exs`, `admin_reauth_button_flow_cross_page_test.exs` | Form maps with `access_key` / `secret_key` (and the filter-parameter canary): the fields no longer exist; keep the log-filtering assertions on the remaining sensitive params. |
| `admin_reauth_button_flow_filter_parameters_test.exs` | Lists `access_key` / `secret_key` as storage-target filter params: keep (defence in depth for old clients), or drop the two names consciously; no behaviour of this story depends on it. |

## server/test/nebu (other)

| File | What must change |
|---|---|
| `runtime_storage_endpoint_test.exs` | Evaluates the real `runtime.exs` with `NEBU_MEDIA_STORAGE_ACCESS_KEY` / `_SECRET_KEY` (lines ~66 and ~76) and expects `:ex_aws` credentials / no leak of the canary: runtime.exs no longer reads them. |
| `secrets/fetch_status_test.exs` | `@status_keys` and the exact-map assertion `status == %{source: :unset, ...}` pin the key set of `status/1`: add `:created_at` (nil for ENV / unset). |
| `admin/secrets_live_test.exs` | Iterates `Secrets.list()` (now includes the two REQUIRED, unset production secrets `media.storage.*`): check the per-row assertions (set button names its secret, unset has a dash, required badge) still hold for them. |
| `secrets/registry_test.exs` | "shipped registry" tests are generic (unique, valid, `validate/1`); no change expected, but they now run against two production declarations. |
| `oauth/admin_forms_gate_sweep_docs_test.exs` | Reads a story doc that mentions `:secret_required`; unaffected unless that doc is rewritten. |
| `release_test.exs`, `web/secret_box_test.exs` | Mention `get_for_connection` / `media.storage.access_key` only in comments or as an AAD sample: no change. |

## Docs / config that the dev rewrites (and that the new scan tests pin)

`server/config/runtime.exs` (credential block and `:ex_aws` keys), `server/lib/nebu/media/storage_config.ex` (moduledoc and `@doc`
of `upsert/2`, `get_for_connection/0`, `request_target/0`, the env reader seam), `server/lib/nebu/media/storage.ex` (`problem/1` text names
`NEBU_MEDIA_STORAGE_*_FILE`), `server/lib/nebu/admin/media_settings_controller.ex` (`:secret_required` / `:key_pair_required` branches,
`candidate_from_params/1`, `changed_storage_keys/1`), `server/lib/nebu/admin/templates/media_settings/index.html.heex` (Credentials section),
`docker-compose.yml`, `deploy/tofu/examples/{stackit,upcloud}/cloud-init.tftpl`, `docs/architecture/07-deployment.md`, `CHANGELOG.md`.

## Boot task (design decision after test review)

The AC5 import is NOT run by `Nebu.Release.migrate/0` (no app, no Repo there). It is a `restart: :temporary` Task child started
right after `Nebu.Repo` in `Nebu.Application.repo_children/0` (next to `:secrets_audit_conflicts`), calls
`Nebu.Secrets.Migration.StorageCredentials.run/0` on every boot (idempotent) with bounded DB retries (`:nebu` app env
`:secrets_migration_db_attempts` / `:secrets_migration_db_retry_ms`). No existing test pins `Release.migrate/0` content for this
(`release_test.exs` is unaffected), but any test that counts the children of `Nebu.Application` / `repo_children/0` must learn the
new child (grep for `secrets_audit_conflicts`). Pinned by `Nebu.Secrets.StorageCredentialsWiringTest`.
