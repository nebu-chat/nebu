# Bug run: test-flake-hardening-ets - check-then-delete of ETS tables in test setup/on_exit is a TOCTOU

Scope: TEST-ONLY (server/test). NO change in server/lib, no migration.

## Observed
Final full run of test-flake-hardening-rw (ci-integration-final.log): `SetRoomStateTest` AC9 "one invalid new alt alias fails the whole request" failed in its `on_exit` with
`ArgumentError: table identifier does not refer to an existing ETS table` at `:ets.delete(:set_room_state_reg)` (set_room_state_test.exs ~l.183-186):
```
for tab <- [:set_room_state_reg, :set_room_state_db] do
  if :ets.info(tab) != :undefined, do: :ets.delete(tab)
end
```
The tables are created in `setup` by the test process (named, public) and die with it. `on_exit` runs in ANOTHER process after the test process has exited; freeing a named table of a dead owner
is asynchronous, so `:ets.info/1` can still report the table while the delete already finds it gone (same family as the rate-limit helper test in test-flake-hardening-fu and MediaDownloadStallTest).
The desired end state is "table absent"; an absent table is not an error.

## Root cause is a pattern, not one file
`rtk grep -rn ":ets.info(.*) != :undefined" server/test` = 132 occurrences in 53 files (on_exit cleanups AND the "delete a leftover table" line at the start of setup), plus `:ets.whereis(tab) != :undefined, do: :ets.delete(tab)`
variants (e.g. test_hygiene/rate_limit_isolation_helper_test.exs l.50, l.58). Every one of them can flake the same way; SetRoomStateTest is only the one a full run happened to hit.

## Required
1. RED first: a pin test in server/test/nebu/test_hygiene/ that scans `server/test/**/*.{ex,exs}` and fails for every unguarded check-then-delete of an ETS table (an `:ets.info(..)`/`:ets.whereis(..)` presence check whose
   consequence is `:ets.delete(..)` of the SAME table, on one line or inside the `if` block), excluding the new helper itself and this pin file. It must fail today and list every offending file:line in the message.
   Also a behaviour test of the new helper (item 2): absent table -> :ok; present table -> deleted, :ok; table whose owner process has just died (spawn an owner, create the table, kill it with `Process.exit(pid, :kill)`,
   call the helper immediately in a loop of a few hundred iterations) -> never raises.
2. FIX: ONE shared helper (a small test-support module next to `Nebu.Test.ServerName` conventions, loaded for the whole suite - find where support modules are required in test_helper.exs; do not copy-paste the rescue)
   e.g. `Nebu.Test.Ets.delete_if_present(table)`: `:ets.delete(table)` inside `try ... rescue ArgumentError -> :ok`, returns `:ok`. Replace EVERY offending occurrence in the 53 files with a call of it (mechanical;
   keep each file's other logic untouched; for the setup-time "delete leftover then :ets.new" lines the same helper is correct). No behaviour change besides the guard. No sleep, no retry.
3. Audit file `audit.md` in this directory: the list of files touched (count), and any occurrence deliberately left (with the reason).
4. No change of server/lib, no sleep, no retry loops in production test code.

## Gate
Targeted in the private stack `nebu_flake` (see scratchpad run.sh / exp.sh), `--include integration`: the new pin/helper test file (red before, green after), SetRoomStateTest, and EVERY touched file (all 53 plus the new files
together, one `mix test --include integration <files>` call), then ONE full integration run on a fresh DB volume (expected: only the 2 pre-existing failures OAuthSigningKeys, OAuthIdpDelegation).

## Explicitly NOT in scope: the 4 plan-dependent rows-read tests (HistoryVisibilityDbTest AC10 (b), SyncRejoinRangeScanBoundHttpTest scenarios 1, 2/D6, 4)
Three experiments in the private stack (logs exp-four-files-*.log here) did NOT reproduce them: (1) after a full run on a fresh DB (events: 49 796 rows, 8 869 dead tuples, 10 autovacuums, 11 autoanalyzes, relallvisible 1767 of 2708 pages)
the four files alone: 42/42; (2) the same with autovacuum made aggressive (naptime 1 s, vacuum/analyze scale factor 0.0001, cost delay 0): 3 x 42/42; (3) an old snapshot held open: failures, but only lock waits/timeouts of the
`explain!` helper (DROP INDEX needs ACCESS EXCLUSIVE on events behind the open transaction), not the "read 127 rows" assertion = an artefact of the setup, not the observed failure. The full run of this analysis (14490/14492,
only the 2 pre-existing) did not show them either. The cause stays UNPROVEN and they stay OPEN in follow-ups.md; do not change those tests blind.
