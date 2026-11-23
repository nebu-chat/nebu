# Bug run: test-flake-hardening-fu (epic secrets-module) - regression of test-flake-hardening found by the 2nd full integration run

Run 2 of the full suite after 248f814d (log: step-results/test-flake-hardening/ci-integration-run2.log): 14477/14484, 7 failed = 2 pre-existing + 5 new.
Scope: TEST-ONLY (server/test). No server/lib, no migration.

## Item 1 (OWN REGRESSION, must fix): Nebu.TestHygiene.RateLimitIsolationHelperTest, 3 tests fail in on_exit
`** (ArgumentError) :ets.delete(:nebu_http_rate_limit_buckets, key)  - the table identifier does not refer to an existing ETS table`
(rate_limit_isolation_helper_test.exs ~l.70, ~l.91, ~l.113). Root cause: `Nebu.Web.Plugs.RateLimit.ensure_table/0` (lib/nebu/web/plugs/rate_limit.ex ~l.302) creates the named table LAZILY and the
creating process owns it. When no long-lived process owns the table (full run: rate_limit_sweeper_test.exs:58 deletes it; later the first take/insert creates it in a TEST process), the table dies when that test process
exits, BEFORE on_exit runs (on_exit runs in a separate process after the test process is gone), so `:ets.delete` in on_exit raises. Run alone the table is owned by a long-lived process and the tests pass (3 seeds).
Required: (a) first make it deterministic/red: a test (or setup) that deletes the table before the test body so the test process becomes the owner (e.g. `if :ets.whereis(@table) != :undefined, do: :ets.delete(@table)` in setup), proving the on_exit failure;
(b) fix: every on_exit/after cleanup of the new tests guards `:ets.whereis(@table) != :undefined` (or uses the helper), and check that `Nebu.OAuth.TestSupport.isolate_rate_limits!/0` itself (entry AND on_exit part) and `restore!/snapshot` are safe with an absent table and with a table owned by the calling test process (the entry delete_all_objects must not raise on an absent table);
(c) extend the item-9 adoption/contract tests if they pin an unguarded cleaner as correct.

## Item 2 (NOT ours, document only): MediaDownloadStallTest "stall robustness ... a failed wait still releases its slot (ceiling of 1 stays usable)", test/nebu/media/media_download_stall_test.exs:1358
`GenServer.stop(#PID<...>, :normal, :infinity)` in on_exit exits with "no process": the started server is already dead (teardown race). Not touched by this story. Only fix if the cause is obvious and local (e.g. stop guarded with Process.alive?/start_supervised!); otherwise follow-up entry.

## Item 3 (NOT ours, document only): MembershipWriteLimitsHttpTest AC3 (d) "createRoom is charged per invitee, all or nothing", test/nebu/matrix/membership_write_limits_http_test.exs:363
`invite after 50 invitees: expected 429, got 401 {"errcode":"M_UNKNOWN_TOKEN"}` - the access token became unknown in the middle of the test. This is the SECOND occurrence of an unexplained mid-test 401 (the first: RoomKeysBudgetHttpTest 2000-request loop, already in follow-ups.md "test-flake-hardening"). Add this occurrence to that follow-ups.md section and note the common hypothesis to instrument (token lookup/session expiry/denylist or an ETS table deleted by another test). No guess-fix.

## Gate
Targeted run in the container with `--include integration`: test/nebu/test_hygiene, test/nebu/web/rate_limit_sweeper_test.exs FIRST then the hygiene dir in ONE mix test invocation with `--seed 0` and `--max-cases 1` so the sweeper test's table deletion precedes the helper tests (reproduces the full-run order), plus the files that use the helper (room_tags_test, room_account_data_hardening_test). Then a 3rd full run by the orchestrator.
