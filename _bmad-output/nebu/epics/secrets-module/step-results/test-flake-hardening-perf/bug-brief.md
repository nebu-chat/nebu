# Bug run: test-flake-hardening-perf - plan / rows-read tests belong in the :perf chunk, with hard limits instead of exact comparisons

Scope: TEST-ONLY (server/test, plus the Makefile help text if needed). NO change in server/lib.

## Measured root cause (2026-11-21, evidence: ../test-flake-hardening-sync-bucket/measurement-50call.md, exp-50call-summary.txt)
SyncRejoinRangeScanBoundHttpTest scenario 2 / D6 and scenario 4 (and the sibling plan tests listed below) assert the number of `events` rows a
read touches (pg_stat_xact seq_tup_read + idx_tup_fetch, or EXPLAIN ANALYZE). The result depends on the planner's choice, which depends on what
the OTHER modules left in the table (many small rooms + one big room skew the global room_pos statistics): then the planner picks a room-only
bitmap scan and reads the whole room (426 rows for 400 hidden events instead of ~23; 436 vs 32). This is the KNOWN RESIDUAL that the owner
accepted in `room/sync_rejoin_floor_bound_db_test.exs` (moduledoc). Reproduction: the 22 modules of
`_bmad-output/.../test-flake-hardening-sync-bucket/exp-50call-clamped-files.txt` (without the zz_clamp_ prefix) with `--seed 992355` on a FRESH volume:
2/2 runs fail the same two tests; any of 3 disjoint predecessor subsets (7 modules, 4 modules, 3 modules) + the file fails scenario 4; the file ALONE on a
fresh volume passes 14/14. So it is predecessor churn in the default run, not load, not stale statistics (the test runs ANALYZE before measuring).
IMPORTANT, direction of the numbers: 426 rows for 400 hidden events is the BAD value (the whole room was scanned); the healthy value is ~20-35.

## Decision (owner, 2026-11-21)
All "performance" tests that depend on the planner / measured row counts go into their own chunk (the existing `:perf` tag: excluded from every default
run by test/test_helper.exs `ExUnit.configure(exclude: [:integration, :perf])`, run on demand by `make test-perf` = `mix test --only perf` on an isolated DB, no
predecessor churn) and assert HARD LIMITS with a tolerance band instead of exact comparisons.

## Required
1. Inventory (audit.md): the 7 files with plan/row-count assertions: room/sync_rejoin_range_scan_bound_db_test.exs, room/history_visibility_db_test.exs (AC10 (b)(c)),
   sync_rejoin_range_scan_bound_http_test.exs (scenarios 1, 2/D6, 4), room/sync_rejoin_floor_bound_db_test.exs, room/membership_partition_db_test.exs,
   room/state_predecessors_db_test.exs (AC1 (h)), history_visibility_security_cycle1_test.exs. Classify EVERY test of these files that measures rows or reads an EXPLAIN plan:
   (P) result depends on the planner's choice / measured rows -> `@tag :perf` on that test only (NOT the module: the functional/static tests of the same file stay in the default run);
   (F) static / structural / SQL-text checks that cannot depend on the planner -> stay. Say per test why. The deterministic plan-shape pins that run in a rolled-back
   transaction with enable_seqscan off may stay IF they are proven stable (they flaked under load in two experiments: when in doubt tag them P).
2. A shared helper (new support file, suffix `_test_support.exs` is already ignored by mix.exs only for `ets_test_support.exs`: add the new suffix to `test_ignore_filters` like that one,
   and require it from test_helper.exs) `Nebu.Test.PerfLimits` with a two-level limit: `check_rows(measured, target:, limit:)` -> `:ok` when measured <= target,
   `{:warn, message}` when target < measured <= limit (test passes, the message is printed with IO.puts so the margin stays visible), `{:error, message}` above limit;
   plus `assert_rows!/3` that raises ExUnit.AssertionError with the numbers (measured, target, limit, hidden-event count) on `:error`.
   Limits for the 400-hidden-events worlds: target 60, hard limit 150 (a healthy read measures ~23-35; 426 / 436 must be RED). For other tests derive target/limit from
   the measured healthy values (measure in the perf-only run; hard limit = 4-5x the healthy value, always far below the value of a full scan), never a magic number without a comment naming the healthy value.
3. In each P test replace the exact / difference comparison (`big - small <= 10`, `big < 300`, ...) by `PerfLimits.assert_rows!` with the named limits. The scenario must still prove
   what it proved (rows independent of the hidden history): keep the 20 vs 400 comparison but as limits on `big`, not `big - small`.
4. RED first: a pin `server/test/nebu/test_hygiene/perf_chunk_guard_test.exs`: (a) behaviour tests of PerfLimits (426 with limit 150 is :error, 35 is :ok, 100 is :warn); (b) a scan that
   fails when a test file listed in the P classification of audit.md ... (keep it simple: a hard-coded list of {file, test name substring} that MUST carry `@tag :perf`, found by scanning the
   source text of the file for the tag on the line above the test) and fails today because no tag exists yet. Red before the tagging, green after.
5. test_helper.exs / Makefile: the `:perf` exclusion already exists; check that `mix test --only perf` really runs a test tagged `:perf` that also carries `:integration` (the existing
   RegressionSyncLoadTest does), and update the `test-perf` target comment so it names the new members. No new CI job (note in audit.md that CI does not run :perf, so these checks
   run only on demand: that IS the decision, plus the deterministic F checks stay in every run).
6. docs/stories/secrets-module/follow-ups.md: mark the four plan-dependent rows-read rows and SyncRejoinFloorBoundDbTest under load FIXED (moved to :perf with limits), say that the checks now run on demand only.
7. No change in server/lib, no sleep, no retry.

## Gate (orchestrator, private stack nebu_flake, exp.sh)
(1) pin red before / green after; (2) the repro recipe (22 files, --seed 992355, fresh volume, `--include integration`) after the change: green (the P tests are excluded);
(3) `mix test --only perf` on a FRESH volume, 3 times: every P test green; print the measured rows for the audit; (4) ONE full default integration run on a fresh volume: only the 2 pre-existing failures.
