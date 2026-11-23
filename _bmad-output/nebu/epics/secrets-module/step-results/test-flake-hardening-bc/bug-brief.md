# Bug run: test-flake-hardening-bc - admin tests that only pass when a stored `server_config.bootstrap_completed = 'true'` row exists

Scope: TEST-ONLY (server/test). NO change in server/lib.

## Root cause (proven in test-flake-hardening-aad, measured here for the whole class)
`Nebu.Admin.Auth.on_mount/4` / `mount_admin/3` (and the admin layout) read `server_config.bootstrap_completed` through `bootstrap_completed?/0`; without the row an authenticated admin mount halts to /admin/bootstrap.
Tests that mount admin pages without the existing seam (`Application.put_env(:nebu_http, :admin_bootstrap_store, fn :bootstrap_completed?, [] -> {:ok, true}; _, _ -> :default end)`) and without writing the row
pass only on a DB where some earlier test/run left the row. The row is never cleaned up by the ~17 files that write it, so full runs on a fresh volume are order-dependent.

## Measurement (2026-11-20, private stack, each of 65 grep candidates ALONE with the row DELETED before the run; evidence: exp-65-files-row-deleted-summary.txt, exp-65-candidate-files.txt)
60 of 65 green. Failing:
- `test/nebu/admin/admin_token_refresh_test.exs`: 11/12, "[AC1] idle LiveView session survives id_token.exp when a valid RT is stored ... remains mounted" expects `{:cont, _}` (known candidate :482).
- `test/nebu/admin/logs_live/trace_map_zoom_pan_test.exs`: 0/8, every test, `mount_trace_map()` -> `{:error, {:redirect, %{to: "/admin/bootstrap"}}}` (known candidate :129/:374).
- `test/nebu/oauth/oauth_admin_clients_test.exs`: 58/59, "AC6.1 - GET /admin/oauth/clients the sidebar has the two new OAuth entries" finds no `a[data-navkey="oauth-approved-clients"]` (NEW candidate, the sidebar is not rendered without the completed flag; verify why).
- `test/nebu/admin/admin_create_room_test.exs` 4/5 is NOT this class (AC3 server_name test.local vs localhost, fails alone on HEAD with the row present): out of scope.
`admin_token_refresh_test.exs:623` ({:halt, /admin/login}) passed with the row deleted: not a candidate.

## Required
1. Shared helpers in the EXISTING `Nebu.OAuth.TestSupport` (server/test/nebu/oauth/oauth_test_support.exs, loaded for the whole suite; not a new support file): (a) `without_bootstrap_row!/0`: deletes the stored row (privileged SQL helpers
   already in that module) and restores it EXACTLY in `on_exit` (row present: value and set_at, DELETE+INSERT in one transaction via `with_privileged_conn`; row absent: stays absent); (b) `install_bootstrap_completed!/0`: installs the
   `:admin_bootstrap_store` seam (`{:ok, true}` for `:bootstrap_completed?, []`, `:default` for every other op) and restores the PRIOR env value in on_exit (fetch_env/put_env/delete_env, never a blind delete). Copy the proven code from
   admin_secret_aad_test.exs (AC3 describe setup and its regression test) instead of inventing a new shape.
2. RED first: in each of the 3 failing files ONE regression test that calls `T.without_bootstrap_row!()` and then runs the failing scenario of that file (trace_map: mount succeeds; admin_token_refresh: the [AC1] mount stays `{:cont, _}`; oauth_admin_clients:
   the sidebar entries exist). Each must fail today for the right reason. (For trace_map the existing 8 tests already fail with the row removed; the regression test is the one-test pin that keeps guarding.)
3. FIX: in each of the 3 files install the seam via `T.install_bootstrap_completed!()` in the setup of the affected describe(s) (or the module setup if all tests need it); verify per file that the seam is enough for that code path (for the
   sidebar/layout case check where the layout reads the flag; if it does not go through `bootstrap_store/2`, say so in audit.md and choose the minimal correct alternative, e.g. writing the row through `Nebu.Admin.DB.upsert_server_config` with an exact restore).
   Refactor admin_secret_aad_test.exs to use the two shared helpers instead of its inline copies (behaviour unchanged, its tests stay green).
4. audit.md: the measured table above (65 files, 60 green), the 25 files that already handle the flag (seam or row write), the ~17 files that write the row without restoring it (list only, not changed), anything left and why.
5. docs/stories/secrets-module/follow-ups.md: mark the OPEN rows of 'Follow-ups from test-flake-hardening-aad' (admin_token_refresh_test, trace_map_zoom_pan_test) FIXED; add the new candidate oauth_admin_clients_test as FIXED; keep the leaked-writers list as OPEN.
6. No change in server/lib, no sleep, no retry.

## Gate
Private stack `nebu_flake` (scratchpad exp.sh), `--include integration`: each of the 3 files plus admin_secret_aad_test.exs ALONE with the row deleted before the run (red before / green after) and once more on a PRISTINE volume;
then the same per-file loop over all 65 candidates with the row deleted (expected 64 green, only admin_create_room_test AC3 failing); then ONE full integration run on a fresh volume (expected: only the 2 pre-existing failures).
