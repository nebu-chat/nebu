# test-flake-hardening-perf - audit

## Classification (ATDD step, by reading the 7 files; paths relative to server/test/nebu/matrix/)

P = the result depends on the planner's choice or on measured row counts / timings -> `@tag :perf` on that test only (not the module), assert hard limits (PerfLimits).
F = static / structural / SQL-text / functional check that cannot depend on the planner -> stays in every default run.
Only tests that measure rows or read an EXPLAIN plan are listed as P; every other test of the 7 files is a functional / structural test (F) and is not listed individually
(exceptions listed below because they sit next to a P test or touch a plan/statement).

The deterministic plan-shape pins (rolled-back transaction, `enable_seqscan` off) are tagged P as well: the brief says "when in doubt tag them P" (they flaked under load in
two experiments) and both read the plan of a statement whose shape depends on the statistics of the table.

| file | test name | P/F | reason |
|---|---|---|---|
| room/sync_rejoin_range_scan_bound_db_test.exs | N = 600 hidden events read at most 300 rows, as N = 20 does: the limit does not grow with the number of hidden events, all four planner regimes | P | measured rows of `events` (pg_stat_xact), 4 regimes with stale / fresh ANALYZE; the old `big - small <= 10` / `big < 300` were exact comparisons of planner output (now two-level limits) |
| room/sync_rejoin_range_scan_bound_db_test.exs | guard: the plain range read touches at least N rows | P | measured rows (`rows >= 600`): lower bound of a planner-chosen walk, the partner of the test above |
| room/sync_rejoin_range_scan_bound_db_test.exs | plan shape: without the timestamp index the position index serves at most TWO scans | P | reads the EXPLAIN plan of the captured statement with the index dropped; which scans the planner emits depends on statistics (pin, rolled back, but it flaked under load: tagged in doubt) |
| room/sync_rejoin_range_scan_bound_db_test.exs | plan shape: the OFFSET 0 fence keeps the floor probe a position-range scan ... (fresh statistics) | P | runs `ANALYZE events` then reads the EXPLAIN plan: the planner's choice under fresh statistics IS the subject |
| room/sync_rejoin_range_scan_bound_db_test.exs | the probe is deterministic: the same call twice counts the same rows | P | compares two measured row counts (equality of planner output); meaningless without the probes it guards |
| room/sync_rejoin_range_scan_bound_db_test.exs | many NEW visible events: the walk stops after limit + 1 rows: 600 read at most 300 rows (index plans, all four regimes) | P | measured rows, 4 regimes (bitmap off), `big - small <= 10`, `big < 300` |
| room/sync_rejoin_range_scan_bound_db_test.exs | the time floor keeps the walk off the delivered history: 600 delivered events read at most 300 rows, all four planner regimes | P | measured rows, 4 regimes |
| room/sync_rejoin_range_scan_bound_db_test.exs | an empty floor window (:deleted / :unstamped) keeps the floor: ... (generated pair) | P | measured rows, 4 regimes (the functional `seg == plain` assertion inside is covered by the F tests below) |
| room/sync_rejoin_range_scan_bound_db_test.exs | an empty floor window above a hidden stretch: 70 and 600 hidden events above the base read at most 300 rows each (four planner regimes) | P | measured rows, 4 regimes |
| room/sync_rejoin_range_scan_bound_db_test.exs | an empty floor window: the fallback floor is the oldest of the next 64 events ...; ... no event above the base ...; both floor ranges empty by gaps ...; ... does not depend on the heap order (bitmap scans, rows moved) | F | functional: compare the returned events with the plain read / expected ids; `SET LOCAL enable_*` only forces plans, no row count or plan is asserted |
| room/sync_rejoin_range_scan_bound_db_test.exs | every other test (function contract, D2 bounds, D10 differential, D2 (iv) floor, skew fixture, isolation / residuals) | F | return values only |
| room/history_visibility_db_test.exs | (b)(c) EXPLAIN of the real page statement: both story indexes, no seq scan, and a bounded read with 5 000 hidden events | P | EXPLAIN ANALYZE after `ANALYZE events`: index names, `read <= (segments + 1) * (limit + 1) + 20` (rows read), plus a 1 500 ms timing bound |
| room/history_visibility_db_test.exs | (b) EXPLAIN of the single-event and the search statements: no Seq Scan and a BOUNDED read of events | P | EXPLAIN ANALYZE rows read (`<= 20`, `<= 40` after ANALYZE with 300 more rows) |
| room/history_visibility_db_test.exs | (a)(d) history_visibility_sql/0 ...; (a) every visibility-filtered statement carries the marker ... | F | SQL-text / source checks (marker, bound parameters, module attributes), no plan |
| room/history_visibility_db_test.exs | all other tests (AC5-AC7, shapes, model, AC22) | F | functional |
| sync_rejoin_range_scan_bound_http_test.exs | scenario 1: the read of the re-joined room reads at most 150 rows whatever the number of hidden events (20 or 400) | P | RowSpy measures rows of `events` per call after `ANALYZE`; `big - small <= 10`, `big < 300` |
| sync_rejoin_range_scan_bound_http_test.exs | scenario 2 / D6: the replay's room read reads at most 150 rows whatever the number of hidden events (20 or 400) | P | same measurement (the known failure: 426 rows for 400 hidden events) |
| sync_rejoin_range_scan_bound_http_test.exs | scenario 4: cursor = join, leave and re-join without a sync: the room read reads at most 150 rows whatever the number of hidden events (20 or 400) | P | same measurement (the known failure: 436 vs 32) |
| sync_rejoin_range_scan_bound_http_test.exs | scenario 2 / D6: the replay runs the same statements for 20 and for 400 hidden events, with ONE visibility read | F | counts and compares statement TEXTS, no plan, no rows |
| sync_rejoin_range_scan_bound_http_test.exs | all other scenarios (1, 2, 3, 4, 5, 6) functional tests and the log test | F | functional (delivered events, tokens), no measurement |
| room/sync_rejoin_floor_bound_db_test.exs | the floor reads at most 64 rows with stale statistics (and at most 250 with fresh ones, never the whole room of 500), in both plan modes and three planner regimes | P | its only test: pg_stat_xact rows in 12 regimes; the fresh-statistics branch is the documented planner residual (now a RED above 250 rows, see the limits table); in a loaded run it flaked |
| room/membership_partition_db_test.exs | D2 - with sequential scans disabled no Seq Scan survives in any of the four reads | P | `events_rows_read` (EXPLAIN ANALYZE rows, `<= 40`) after `ANALYZE events`; the Seq-Scan checks in the same test are tagged along (one test) |
| room/membership_partition_db_test.exs | the newest event of each (room, user) pair in ONE statement ... (contains `seq_scans_on(plan_nodes(...), "events") == []`) | F | functional; the only plan check is "no Seq Scan with `enable_seqscan = off`", which can only fail when NO index can serve the predicate (structural, independent of statistics) |
| room/membership_partition_db_test.exs | 300 candidate rooms / 300 pairs answered by ONE statement | F | statement counts |
| room/membership_partition_db_test.exs | all other tests | F | functional |
| room/state_predecessors_db_test.exs | AC1 (h) - the statement for 300 slots has no Seq Scan on events even with enable_seqscan off | P | reads `EXPLAIN (ANALYZE, BUFFERS)` text and asserts WHICH index serves the read (`events_room_state_idx` or `events_room_id_ts_idx`): the planner's choice after churn (same family as `StatePredecessorsPlanMatcherTest`) |
| room/state_predecessors_db_test.exs | 300 slots run exactly ONE statement; the marker comment | F | statement count / text |
| room/state_predecessors_db_test.exs | all other tests | F | functional |
| history_visibility_security_cycle1_test.exs | HIGH #1 (c) - page, since, single event and search stay far below the 2 s timeout | P | wall-clock bounds (`< 1 500 ms`, `exec_ms < 1 000`) and an EXPLAIN ANALYZE of the page after `ANALYZE events` (no Seq Scan with loops > 1): hardware / planner dependent |
| history_visibility_security_cycle1_test.exs | MINOR-1 - EXPLAIN ANALYZE of an empty delta: no events row is read beyond the one existence probe | P | EXPLAIN ANALYZE rows read (`read == 0`): an exact comparison of planner output |
| history_visibility_security_cycle1_test.exs | all other tests (cap, moderation tier, statement timeout, NUL ids, read markers, enum values) | F | functional |

P tests: 19 (9 + 2 + 3 + 1 + 1 + 1 + 2), pinned by `server/test/nebu/test_hygiene/perf_chunk_guard_test.exs` (hard-coded list, source-text scan: the two lines `@tag skip: Nebu.Test.PerfLimits.skip_unless_perf_run()` and `@tag :perf`, in that order, directly above the `test` line).

## Notes

- CI does not run `:perf` (excluded from every default run by `test/test_helper.exs`), so these checks run only on demand (`make test-perf`). That IS the decision (owner, 2026-11-21);
  the deterministic F checks stay in every run.
- Limits for the 400-hidden-events worlds (HTTP file): target 60, hard limit 150 (healthy read ~23-35 per measurement-50call.md, a figure that holds for the HTTP worlds only; 426 / 436 must be RED).
  Other tests: see the limits table below (targets from the values measured in the isolated perf runs where measured, see "Cycle 1 corrections").

## Dev step: decisions (2026-11-21, TEST-ONLY, no change under server/lib; not run in the dev sandbox: the orchestrator measures)

### What was built
- `Nebu.Test.PerfLimits` in `server/test/nebu/test_hygiene/perf_limits_test_support.exs` (required from `test/test_helper.exs` after the ets support file, suffix `perf_limits_test_support.exs` added to `test_ignore_filters` in `mix.exs`):
  `check_rows/2` (`:ok` | `{:warn, msg}` | `{:error, msg}`), `assert_rows!/3` (prints the warning with `IO.puts`, raises `ExUnit.AssertionError` with measured / target / limit / hidden / label), and `skip_unless_perf_run/0` (see below).
- `@tag :perf` on the line directly above `test` in the 19 P tests (per test, no `@moduletag`; the generated `:deleted` / `:unstamped` pair has it once above the generated `test`).
- Makefile `test-perf` comment and the `test_helper.exs` comment name the new members.

### IMPORTANT, found by reading / experiment: `:perf` alone does NOT keep the P tests out of `--include integration` runs
The 7 files carry `@moduletag :integration`. In ExUnit an include filter wins over an exclude: `ExUnit.Filters.eval([:integration], [:integration, :perf], %{perf: true, integration: true}, [])` is `:ok` (checked with the installed Elixir 1.20.4
in a scratch script; `integration: false` / `nil` does not help either, the filter matches on the key). `RegressionSyncLoadTest` says the same in its comment and therefore is NOT tagged `:integration`; the 19 P tests cannot drop the module tag. Consequence without a guard:
the integration run, the repro recipe (`--include integration`) and CI would still run the P tests, and gate (2) would stay red.
`mix test --only perf` itself runs them (include `:perf` wins over the `:integration` exclusion; `Mix.Tasks.Test.do_run/3` reapplies the CLI options AFTER `test_helper.exs`, read from the compiled task: `ExUnit.configure(ex_unit_opts)`, require helper, `ExUnit.configure(Keyword.merge(merge_helper_opts(...), test_opts))`).
Fix: every P test carries a second tag above `@tag :perf`: `@tag skip: Nebu.Test.PerfLimits.skip_unless_perf_run()`. It is evaluated at compile time of the test file (the include list is final by then): `false` when `:perf` is in the include list of the run, a reason string otherwise.
Result: default unit run: excluded (as before, by `:integration` / `:perf`); `--include integration`: the 19 are reported as SKIPPED (not run, not failed); `--only perf` (= `make test-perf`): run. Verified in a scratch ExUnit script (module with `:integration` moduletag + the two tags): skipped with include `[:integration]`, passes with include `[:perf]`.
The orchestrator measures: (a) `--include integration` of the repro recipe shows the 19 as skipped, (b) `mix test --only perf` runs them. If (a) shows them RUNNING, the guard needs another look. Note: `--only perf` runs all `:perf` members in ONE run, so the P tests (and the existing RegressionSyncLoadTest) are predecessors of each other: the
measurement of gate (3) shows whether that churn keeps the limits green (the hard limits are ~2-4x the measured healthy values, see the limits table; the churn finding of cycle 1 below is why the target runs one file per invocation).

### Limits per test (healthy value named; hard limit = the old absolute bound where there was one, always far below a full scan)
| test | target (healthy) | hard limit | note |
|---|---|---|---|
| http scenarios 1, 2/D6, 4 (20 vs 400 hidden) | 60 (healthy read measures ~23-35, measurement-50call.md; these figures are for the HTTP worlds only) | 150 (~4x) | on `big` AND on `small`; 426 / 436 are RED; replaces `big - small <= 10` + `big < 300` |
| db range-scan: N = 600 hidden vs 20, all four regimes | 150 (measured 138 in the isolated perf run, exp-perf-summary.txt; cycle 1) | 300 (old `big < 300`, ~2x the measured value; a walk reads >= 600) | `big - small <= 10` dropped; both worlds within the limits |
| db range-scan: many NEW visible events (600 vs 100) | 150 (measured 134, cycle 1) | 300 (~2x the measured value) | same |
| db range-scan: time floor / empty floor window pair (600 vs 100 delivered) | 150 (measured 134, cycle 1) | 300 (~2x the measured value) | same |
| db range-scan: empty floor window above hidden stretch (70 vs 600) | 90 (measured 75, cycle 1) | 300 (~4x the measured value) | same |
| `SyncRejoinFloorBoundDbTest`, stale statistics | 16 (the 7 events of the window plus a few index probes) | 64 (old `rows <= 64`) | |
| `SyncRejoinFloorBoundDbTest`, fresh statistics (documented residual) | 64 (measured <= 64 in the isolated perf runs) | 250 (~4x the healthy value; was 500 = `@big_rows`, the whole room, until cycle 1) | a read between 64 and 250 passes with a printed warning; a full-room scan (500) is RED (owner decision 2026-11-21) |
| `HistoryVisibilityDbTest` (b)(c) page, range and head-bounded page | 66 = (segments + 1) x (limit + 1) | 86 = that + 20 (old bound) | hidden 5 000 |
| `HistoryVisibilityDbTest` (b) single, room of four rows | 8 (a handful of rows) | 20 (old, room scoped: absolute numbers hold) | |
| `HistoryVisibilityDbTest` (b) search, room of four rows | = row count of `events` (one pass over the table) | row count + 20 (cycle 1; was absolute 20) | relative to the table, `hidden: 0` stays; see "Gate finding: search" |
| `HistoryVisibilityDbTest` (b) single, 300 more rows | 20 | 40 (old) | |
| `MembershipPartitionDbTest` D2, `latest_member_events` | 12 (the 3 relevant events) | 40 (old) | |
| `HistoryVisibilitySecurityCycle1Test` MINOR-1 empty delta | 0 (an empty delta reads no hv / member row) | 10 (the room has 50 hv events) | was `read == 0` |
Every hard limit is far below the cost of a full scan (400-600 events, 5 000 hidden, 50 hv events). Correction (cycle 1): the limits are NOT all "4-5x the healthy value". Honest status: the HTTP worlds have target 60 / limit 150 (~4x of the ~23-35 estimate of measurement-50call.md); the db range-scan file has limit 300 = ~2x the measured value (138 / 134) or ~4x (75), the old absolute bound, still far below the 600-row full scan; the history-visibility / partition / cycle1 targets (8, 12, 20, 0, 16, 66) are estimates from the shape of the statement (no measured value in exp-perf-summary.txt confirms them) and the limits are the old absolute bounds. A read above target only prints, so a too-low estimate costs a warning line, not a red test.

### What stayed as it was in the P tests (and why)
- Plan-shape assertions (no Seq Scan, index names `events_room_state_idx` / `events_room_id_ts_idx`, ranges of the position index, the `OFFSET 0` fence text) are unchanged: they only moved to the chunk (they read the planner's output).
- `guard: the plain range read touches at least N rows` (`rows >= 600`, a lower bound of the unbounded walk) and `the probe is deterministic` (equality of two reads with pinned settings) are unchanged: neither is an upper-bound comparison of planner output that varies with churn.
- Wall-clock bounds (`< 1 500 ms`, `exec_ms < 1 000`) of `HistoryVisibilitySecurityCycle1Test` HIGH #1 (c) are unchanged (already a generous hard limit; it is in the chunk because of hardware / planner dependence). The 2 s statement-timeout is the real product bound.
- `StatePredecessorsDbTest` AC1 (h) has no row count, only the plan text: unchanged, moved.

### What stayed F (default run) and why
All tests marked F in the classification above stay untagged: functional comparisons of returned events (`seg == plain`, expected ids), statement counts and statement TEXT checks (`the replay runs the same statements for 20 and 400 hidden events, with ONE visibility read`), SQL-source checks (marker, bound parameters),
and the `membership_partition` `latest_member_events` Seq-Scan check (`enable_seqscan = off` with no index able to serve the predicate is structural, statistics do not change it).

### Consequence (owner decision, 2026-11-21)
CI does not run `:perf`, so the 19 checks run on demand only (`make test-perf`). A regression of the rejoin range-scan bound (the walk over the hidden stretch coming back) is therefore NO LONGER caught by the default suite or by CI. What still runs in every default run: the F tests (functional correctness of the
segmented read versus the plain read, D2/D10 differential, statement counts, SQL-text pins) and the SQL-shape tests that stayed. Recommendation (owner decision): a periodic `make test-perf` job on an isolated stack (nightly / before a release) so that the bound is checked at all.

## Cycle 1 corrections (2026-11-21, code-review findings; TEST-ONLY, not run in the dev sandbox)

- MAJOR, owner decision TIGHTEN: `SyncRejoinFloorBoundDbTest`, fresh-statistics branch: target 64, hard limit 250 (was the whole room, 500). Healthy value measured <= 64 in the isolated perf runs, 250 ~ 4x, a full-room scan (500) is RED. The documented residual (a churned table can read the room once, behaviour before migration 000063) is therefore now a RED in the perf chunk by the owner's decision of 2026-11-21 (it was an accepted pass up to the whole room).
- MINOR, targets of `SyncRejoinRangeScanBoundDbTest` from the MEASURED healthy values (exp-perf-summary.txt: 138 for N = 600, 134 for many NEW / time floor / empty window, 75 for above the hidden stretch): targets 150 / 150 / 90, hard limit stays 300. The earlier comment "healthy ~23-35" was wrong for this file (the figure holds for the HTTP worlds only) and is corrected; the limits are ~2x the measured value for the db file (300 vs 138 / 134; ~4x vs 75), not 4-5x: still far below the 600-row full scan. The earlier claim "targets that are my estimate are marked as such" and "limits chosen with 4-5x margin" is corrected in the dev-step text above.
- MINOR, titles: the tests whose titles stated dropped exact comparisons were renamed to the limit semantics (db: "read at most 300 rows"; http: "reads at most 150 rows whatever the number of hidden events (20 or 400)"); the substrings in `perf_chunk_guard_test.exs` follow.
- MINOR, `perf_chunk_guard_test.exs` now also pins the skip guard `@tag skip: Nebu.Test.PerfLimits.skip_unless_perf_run()` directly above `@tag :perf` for each of the 19 listed tests (without it a :perf test of an :integration module runs under `--include integration` / CI).
- INFO: `mix test file:LINE` of a P test without `--include perf` / `--only perf` is skipped silently (reason only with `--trace`): noted in the `PerfLimits` moduledoc and the Makefile `test-perf` comment.
- NEW (measured by the orchestrator, evidence exp-perf-summary.txt): all 7 perf files pass 20/20 when EACH file runs in its OWN `mix test --only perf <file>` invocation (one fresh volume), but in ONE invocation (7 files) 2 of 3 runs failed: the predecessor perf files in the same VM leave plan state in `events` (churn), and the stale-statistics regime read 752 / 699 rows instead of 75-138. Consequence: the Makefile target `test-perf` loops per test file (files found by `@tag :perf` / `@moduletag :perf` under server/test, so also RegressionSyncLoadTest and MemberSliceGateTest: 9 files), one `mix test --only perf --warnings-as-errors <file>` per file in the same container, continues through all files, prints the failing files at the end and exits non-zero if any failed.
- Gate finding (measured in the container elixir:1.20.5-otp-29-alpine = BusyBox grep): `grep --include` does not exist there (usage text, EMPTY file list, the loop would have run ZERO files and printed "all perf files green": a silent false green). The `test-perf` loop now finds the files with `grep -rlE "^[[:space:]]*@(module)?tag :perf" test | grep "_test[.]exs$" | sort` (only -r -l -E, all in BusyBox), prints the number of files found, and fails with `test-perf: no :perf test files found` (exit 1) when the list is empty.
- Gate finding: search (measured in the sequential 9-file run on one DB): `HistoryVisibilityDbTest` "(b) EXPLAIN of the single-event and the search statements" failed with `search (room of four rows): 251 rows read: above the hard limit 20 (target 8)`. The search statement is a GLOBAL full-text search filtered by membership AFTER the candidate read, so the rows read are the matching messages of the whole `events` table (251 = leftover of the predecessor perf files, e.g. the 200 clients of regression_sync_load, vs the 4 rows of the test room): data dependent by design, so the absolute limit 20 held only on an otherwise empty table (a test design flaw, not a search regression). Fix, `search` label only: the read is bounded RELATIVE to the table (`SELECT count(*)::bigint FROM events` right before measuring): target = that count, hard limit = count + 20 (one pass over the table is the by-design cost; a nested loop / repeated scan stays RED); the no-Seq-Scan refute stays, `hidden: 0` stays. The `single` assertions (room scoped) keep the old absolute numbers (target 8 / limit 20, and 20 / 40 with 300 more rows).
