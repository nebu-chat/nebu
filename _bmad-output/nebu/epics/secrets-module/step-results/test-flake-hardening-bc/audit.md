# Audit: test-flake-hardening-bc (test-only; changed files are listed at the end)

## (1) Root cause and measurement

Gate: `Nebu.Admin.Auth.bootstrap_completed?/0` (read by `on_mount(:require_admin)`, `SecretsAccess`, `bootstrap_gate/2`, `LoginController.index` and by the admin controllers that
assign `@bootstrap_completed` for the layout). Without the `:admin_bootstrap_store` seam it reads `server_config.bootstrap_completed`; no row = false = admin LiveView mounts halt to
/admin/bootstrap and the layout hides the sidebar entries.

Measured on 2026-11-20 on the private stack: each of 65 grep candidate files ALONE with the row DELETED before the run
(evidence: `exp-65-candidate-files.txt`, `exp-65-files-row-deleted-summary.txt`):

| Result | Files |
|---|---|
| green with the row deleted | 60 of 65 |
| `admin_token_refresh_test.exs` | 11/12, [AC1] "an open Dashboard LiveView remains mounted..." expects `{:cont, _}` |
| `logs_live/trace_map_zoom_pan_test.exs` | 0/8, every `mount_trace_map()` redirects to /admin/bootstrap |
| `oauth/oauth_admin_clients_test.exs` | 58/59, AC6.1 "the sidebar has the two new OAuth entries" (NEW candidate) |
| `admin_create_room_test.exs` | 4/5, NOT this class (AC3 server_name `test.local` vs `localhost`, fails alone on HEAD with the row present): out of scope |
| `admin_token_refresh_test.exs:623` ({:halt, /admin/login}) | passed with the row deleted: not a candidate |

## (2) Verified per file that the seam is enough (read of lib)

Every read goes through `Nebu.Admin.Auth.bootstrap_completed?/0` -> `bootstrap_store(:bootstrap_completed?, [])`:
- admin_token_refresh_test [AC1]: `Auth.on_mount/4` -> `mount_admin` -> `bootstrap_completed?/0` (auth.ex ~l.1859); the Dashboard LiveView mount uses the same on_mount.
- trace_map_zoom_pan_test: `/admin/logs/trace-map` is `live_session :admin` (router.ex l.314, on_mount `Nebu.Admin.Auth, :require_admin`); `LogsLive.TraceMap` itself does not read the flag.
- oauth_admin_clients_test: the layout (`layouts.ex` l.118/130) only reads the assign `@bootstrap_completed` (default true); the OAuth controllers set it with
  `Nebu.Admin.Auth.bootstrap_completed?()` (oauth_clients_controller.ex:210, oauth_registrations_controller.ex:138/169/358), i.e. through the seam. Only the 403/notice pages
  (`oauth_admin_helpers.ex` l.137/151) hard-code `true`. So the seam is enough, no row write needed.

## (3) Fix

- New shared helper `Nebu.OAuth.TestSupport.install_bootstrap_completed!/0` (next to `without_bootstrap_row!/0`): seam `{:ok, true}` for `:bootstrap_completed?, []`, `:default` for every
  other op, PRIOR env value restored in `on_exit` (fetch_env before, put_env/delete_env after).
- admin_token_refresh_test: `setup` of the `[AC1]` describe. trace_map_zoom_pan_test: module `setup` (every test mounts). oauth_admin_clients_test: module `setup`
  (every test goes through the admin layout/plugs).
- admin_secret_aad_test: the AC3 on_mount describe and its regression test now use the two shared helpers instead of the inline copies (behaviour unchanged).

## (4) Files that already handle the flag (seam or row write), unchanged

Measured by grep (`admin_bootstrap_store`, `upsert_server_config(%{"bootstrap_completed"`, `insert_config("bootstrap_completed"`) over `server/test`: 36 files at HEAD before this run
(`git grep -lE ... HEAD -- server/test`), 37 in the working tree (the one extra file is this run's support module `oauth/oauth_test_support.exs`; the three test files this run changed
use the shared helper `install_bootstrap_completed!/0` and match none of the three patterns). 26 of the 37 files mention `admin_bootstrap_store`, 14 contain a row write (13 `upsert_server_config` files plus `admin_ops_test`, which writes the ETS fake).
The brief quoted 25 for the same class; that number was NOT reconciled against the brief's own list (it is not known which files the brief counted), so the difference to 36/37 is unexplained here (this list also contains the bootstrap wizard test files that fake the store):
- `server/test/nebu/admin/admin_bootstrap_groups_scope_test.exs`
- `server/test/nebu/admin/admin_bootstrap_live_test.exs`
- `server/test/nebu/admin/admin_http_controllers_test.exs`
- `server/test/nebu/admin/admin_oidc_login_test.exs`
- `server/test/nebu/admin/admin_scope_mode_test.exs`
- `server/test/nebu/admin/admin_secret_aad_test.exs`
- `server/test/nebu/admin/auth_bootstrap_gate_test.exs`
- `server/test/nebu/admin/bootstrap_admin_session_identity_test.exs`
- `server/test/nebu/admin/bootstrap_cache_refresh_test.exs`
- `server/test/nebu/admin/bootstrap_confirm_http_test.exs`
- `server/test/nebu/admin/bootstrap_controller_test.exs`
- `server/test/nebu/admin/bootstrap_jwks_uri_validation_test.exs`
- `server/test/nebu/admin/bootstrap_live_test.exs`
- `server/test/nebu/admin/bootstrap_oidc_audience_test.exs`
- `server/test/nebu/admin/bootstrap_oidc_flow_test.exs`
- `server/test/nebu/admin/bootstrap_refresh_mode_promotion_test.exs`
- `server/test/nebu/admin/bootstrap_scope_promotion_test.exs`
- `server/test/nebu/admin/compliance_admin_login_test.exs`
- `server/test/nebu/admin/compliance_hardening_test.exs`
- `server/test/nebu/admin/layouts_media_nav_grouping_test.exs`
- `server/test/nebu/admin/layouts_nested_nav_test.exs`
- `server/test/nebu/admin/layouts_war_room_indicator_test.exs`
- `server/test/nebu/admin/login_bootstrap_redirect_test.exs`
- `server/test/nebu/admin/logs_live_test.exs`
- `server/test/nebu/admin/logs_live/trace_map_leitstand_test.exs`
- `server/test/nebu/admin/logs_live/trace_map_node_controls_test.exs`
- `server/test/nebu/admin/logs_live/war_room_test.exs`
- `server/test/nebu/admin/media_attention_badge_test.exs`
- `server/test/nebu/admin/media_health_live_test.exs`
- `server/test/nebu/admin/media_live_test.exs`
- `server/test/nebu/admin/media_live/detail_test.exs`
- `server/test/nebu/admin/secrets_controller_test.exs`
- `server/test/nebu/admin/secrets_live_test.exs`
- `server/test/nebu/matrix/event_dispatcher/admin_ops_test.exs`
- `server/test/nebu/matrix/sso_scope_mode_test.exs`
- `server/test/nebu/oauth/oauth_test_support.exs`
- `server/test/nebu/web/oidc_bootstrap_only_test.exs`

## (5) Files that WRITE the row without restoring it (list only, NOT changed; the leak itself stays OPEN)

All under server/test/nebu/admin unless noted, via `Nebu.Admin.DB.upsert_server_config(%{"bootstrap_completed" => "true"})`:
media_attention_badge_test:57, secrets_controller_test:49, media_health_live_test:49, compliance_admin_login_test:682, layouts_war_room_indicator_test:237,
logs_live_test:1068/1268/1320/1767, media_live_test:71, compliance_hardening_test:151, secrets_live_test:69, admin_oidc_login_test:449, logs_live/war_room_test:128,
logs_live/trace_map_node_controls_test:143, media_live/detail_test:57 (13 files, 16 call sites).
`matrix/event_dispatcher/admin_ops_test:1348/1438` (`insert_config`) writes into the ETS fake `:admin_grpc_test_db`, NOT into the DB: it does not leak (the earlier audit counted it, "~17").
None of the 13 files restores a prior row value (none of them DELETEs / restores `bootstrap_completed`). Also reached conditionally by `admin_secret_aad_test` on a pristine DB
(see test-flake-hardening-aad audit). Fixing the leak would need every gate test to carry the seam; the leak hides this class of flake in full runs.

## (6) Left over and why

- `admin_create_room_test.exs` AC3 (server_name `test.local` vs `localhost`): different cause, out of scope.
- The leaking writers above: OPEN, kept in follow-ups.md.
- Not verified by the dev step (no docker/mix available): the container gate (3 files + aad alone with the row deleted, 65-file loop, full run) is run by the orchestrator.

## Changed files

server/test/nebu/oauth/oauth_test_support.exs (+`install_bootstrap_completed!/0`), server/test/nebu/admin/admin_token_refresh_test.exs, server/test/nebu/admin/logs_live/trace_map_zoom_pan_test.exs,
server/test/nebu/oauth/oauth_admin_clients_test.exs, server/test/nebu/admin/admin_secret_aad_test.exs (refactor), docs/stories/secrets-module/follow-ups.md.
