# Audit: test-flake-hardening-aad (listing only, nothing below was changed except the AC3 describe of admin_secret_aad_test.exs)

Gate being audited: `Nebu.Admin.Auth.on_mount(:require_admin, ...)` (and `SecretsAccess.on_mount`, `bootstrap_gate/2`, `LoginController.index`) read
`bootstrap_completed?/0`. With no `:admin_bootstrap_store` seam it reads `server_config.bootstrap_completed`; no row = false = every admin LiveView mount halts to /admin/bootstrap.

## (1) Which test of admin_secret_aad_test.exs writes / leaks the `bootstrap_completed = 'true'` row

MEASURED by the orchestrator (the dev step could only read code): on a PRISTINE DB volume (stack just started, no test run) the FIRST run of admin_secret_aad_test.exs leaves 10 `server_config` rows behind:
`bootstrap_completed=true` plus `bootstrap_active, oidc_directory_enabled, oidc_directory_endpoint, oidc_displayname_claim, oidc_email_claim, oidc_user_id_claim, scim_base_url, scim_bearer_token, scim_enabled`.
Not written by: the stack start (3 minutes watched, nothing), the server container, an unrelated test file run (ets_cleanup_guard_test: nothing). A re-run after deleting ONLY the bootstrap row does not re-create it, and
`--only ac:AC3 | AC4 | AC5` on such a DB writes nothing: the writer is CONDITIONAL on a pristine config (it is skipped once the oidc/scim keys exist), so it is reached by some statement of this file's run (candidate:
a login/callback path that completes the bootstrap through `Auth.do_complete_bootstrap/3`, auth.ex ~l.2330, or `OidcTestSupport.configure/2`); it is not pinned down further (not needed for the fix).
Consequence for the flake: AC3 passes only when that writer ran BEFORE it in the same run (random order) or an earlier run left the row; on a pristine DB, AC3 first = fail. Fixed here by the seam, independent of all of it.
The test "another admin's sub halts and redirects to /admin/login" does not depend on the row: its user has `"admin" => true` with an expired session and a blob bound to another sub, so `Auth.on_mount/4` takes the `%{"admin" => true}` branch and redirects to /admin/login before `mount_admin`/`completed` is evaluated (the `/admin/bootstrap` redirect is only in the unauthenticated branch).
The red regression test DELETEs the row and restores the prior row in `on_exit` (it never leaves a `true` behind unless one was there).
The rows that the full run leaves behind come from the other files that call `Nebu.Admin.DB.upsert_server_config(%{"bootstrap_completed" => "true"})` without cleanup:
media_attention_badge_test:57, secrets_controller_test:49, media_health_live_test:49, compliance_admin_login_test:682, layouts_war_room_indicator_test:237,
logs_live_test:1068/1268/1320/1767, media_live_test:71, compliance_hardening_test:151, secrets_live_test:69, admin_oidc_login_test:449, logs_live/war_room_test:128,
logs_live/trace_map_node_controls_test:143, media_live/detail_test:57 (all under server/test/nebu/admin) and matrix/event_dispatcher/admin_ops_test:1348/1438 (insert_config).
None of them restores the prior value.

## (2) Candidates for the same fresh-DB flake (reach the gate without the seam and without writing the row)

Method: every test file under server/test that mentions Nebu.Admin.Endpoint / live( / live_isolated / SecretsAccess / `bootstrap_completed?` / `Auth.on_mount`, minus the files that
contain `admin_bootstrap_store` or `bootstrap_completed`; then narrowed to the ones that actually pass the on_mount gate (`live_isolated` does NOT run router `on_mount` hooks, so it is safe).

- server/test/nebu/admin/admin_token_refresh_test.exs:482 (assert `{:cont, _}` at ~l.505) : calls `Auth.on_mount(:require_admin, ...)` directly, no seam, no row; on a fresh DB it halts to /admin/bootstrap.
- server/test/nebu/admin/admin_token_refresh_test.exs:623 (assert `{:halt, _}` + `redirected == /admin/login` at ~l.632-639) : same call; on a fresh DB it halts, but to /admin/bootstrap, so the redirect assertion fails the same way.
- server/test/nebu/admin/logs_live/trace_map_zoom_pan_test.exs:129 and :374 (`mount_trace_map/0`, `live(sent_conn)` after `@endpoint.call` on /admin/logs/trace-map) : goes through the router `live_session :admin` on_mount gate, no seam, no row; a fresh DB redirects to /admin/bootstrap instead of mounting.

Reviewed and NOT candidates (listed so nobody re-checks them): auth_bootstrap_gate_test, compliance_admin_login_test (seam), admin_oidc_login_test:449 (writes the row itself, but leaks it),
secrets_live_test:69, media_live_test, logs_live_test, war_room_test, trace_map_node_controls_test (write the row), logs_live/trace_map_retirement_test, logs_live/war_room_panel_retirement_test,
logs_controller_test:758 (`live_isolated`, no on_mount), `render_component` tests (trace_map_tree/bubble/bubble_readonly_mode: no mount). The ~40 other files that call `Nebu.Admin.Endpoint` for
HTTP controllers (config_*, media_settings_*, users_index_link, device_management, oauth_admin*, ...) only read the flag to render the layout (`assign(:bootstrap_completed, ...)`) and are not gated by it; the
only controller redirects on it are `bootstrap_gate/2` (BootstrapController tests, which use the seam) and `LoginController.index` (/admin/login, not covered by a file without seam found here; check on the next failure).
Secondary note: all the row writers in (1) leak `true` for the rest of the run, which is what hid these candidates in the full suite.

## (3) Follow-up row

Added to docs/stories/secrets-module/follow-ups.md ("Follow-ups from test-flake-hardening-aad").
