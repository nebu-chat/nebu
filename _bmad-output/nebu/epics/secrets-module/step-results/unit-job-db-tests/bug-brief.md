# Bug run: unit-job-db-tests

MR !97 pipeline (commit 9c5e9e17, 2026-11-23): `test-unit-elixir 1/4` failed. It is NOT a flake: three tests added by the run test-flake-hardening-bc (commit 27c2aab6) call `Nebu.OAuth.TestSupport.without_bootstrap_row!/0`, which opens a privileged DB connection (`with_privileged_conn/1`: raises "NEBU_DB_URL_MIGRATE (or NEBU_DB_URL) is not set"). The CI unit job runs `mix test --warnings-as-errors --partitions 4` WITHOUT a database and excludes `:integration` and `:perf`; these three tests are not tagged, so they run there and fail (which shard depends on the file hash). All local runs used `--include integration` with a DB, so it was never seen.

Red baseline (orchestrator, locally, no DB env, `mix test --warnings-as-errors`, `step-results/unit-job-db-tests/unit-nodb-baseline.log`): exactly these three fail, nothing else:
1. `server/test/nebu/admin/admin_secret_aad_test.exs:279` ("the own-sub mount stays alive when no bootstrap_completed row is stored", calls `T.without_bootstrap_row!()` at ~line 282)
2. `server/test/nebu/admin/logs_live/trace_map_zoom_pan_test.exs:146` (describe "bootstrap gate independence", ~line 149)
3. `server/test/nebu/admin/admin_token_refresh_test.exs` ("an open Dashboard LiveView stays mounted when no bootstrap_completed row is stored", ~line 526)

## Required
- Tag exactly those three TESTS (not their modules: the rest of each module is DB-free and must keep running in the unit job) with `@tag :integration` so the default exclusion applies. Check the convention in the neighbouring tests (`@tag :integration` directly above `test`, or `@describetag` if the describe contains only that test; keep other `@tag ac:` lines). The tests still run in the integration job, where the DB exists.
- Add a small guard so this cannot recur silently: a hygiene test (follow `server/test/nebu/test_hygiene/perf_chunk_guard_test.exs`, same style, source scan, no DB) asserting that every test file that calls `without_bootstrap_row!` has the test containing the call tagged `:integration` (tag line, `@describetag`, or `@moduletag`). Make it check the three files above by scanning ALL files under server/test for the call and failing with the file:line list. It must be RED on the current tree (before the tags) and green after.
- Do NOT change `oauth_test_support.exs`, the product code, or the assertions of the three tests.

## Verification (orchestrator, docker, NO DB): `mix test --warnings-as-errors` over the whole suite as the CI unit job does, and the three tests with `--include integration` against a DB stack.
