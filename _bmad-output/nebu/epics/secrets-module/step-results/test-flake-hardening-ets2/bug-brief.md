# Bug run: test-flake-hardening-ets2 - `:ets.delete_all_objects` after a presence check is the same check-then-act TOCTOU as the table delete

Scope: TEST-ONLY (server/test, plus the one-line mix.exs filter only if a NEW support file is added; prefer extending the existing helper module). NO change in server/lib, no migration.

## Observed / why
Run test-flake-hardening-ets fixed `if :ets.info(t) != :undefined, do: :ets.delete(t)` (150 sites, helper `Nebu.Test.Ets.delete_if_present/1` in server/test/nebu/test_hygiene/ets_test_support.exs, pin
server/test/nebu/test_hygiene/ets_cleanup_guard_test.exs). Its review (code-review-findings.md of that run, finding 2) and audit.md "Residual" record the sibling class that was left:
`if :ets.whereis(t) != :undefined, do: :ets.delete_all_objects(t)` (and the `:ets.info` / multi-line `if ... do ... end` forms). `delete_all_objects/1` raises ArgumentError on a table that
is being freed after its owner died, exactly like `delete/1`. `rtk grep -rn delete_all_objects server/test` = 145 lines in 74 files (37 of them single-line check+delete_all_objects), including the lazily created
`:nebu_http_rate_limit_buckets` in on_exit (e.g. test/nebu/**/media_upload_verb_test.exs), the exact table test-flake-hardening-fu showed can be owned by a test process.

## Required
1. RED first: extend the pin (ets_cleanup_guard_test.exs) so it ALSO flags an unguarded check-then-`:ets.delete_all_objects(X)` of the SAME table X (same forms the pin already handles: single line, multi-line `if`, `if check,` + `do:` next line);
   a self-check case for each form; the moduledoc blind-spot list updated. Add behaviour tests of the new helper (item 2) in the same file: absent table -> :ok; present table -> emptied but NOT deleted, :ok; owner killed
   just before -> never raises (smoke loop, label it honestly as a smoke test); non-atom/non-reference -> FunctionClauseError; protected table of a LIVE foreign owner -> still raises (same contract as delete_if_present/1).
   The pin and the behaviour tests must be red today and list every offending file:line.
2. FIX: add `Nebu.Test.Ets.clear_if_present/1` to the EXISTING helper module (same file, same contract and doc style as `delete_if_present/1`: guard `is_atom or is_reference`, tolerate an absent / dead-owner table, re-raise for a live foreign owner,
   returns `:ok`). Replace EVERY check-then-delete_all_objects occurrence the pin lists by a call of it (mechanical, nothing else changed in those files; keep each file's other logic).
3. Careful with pins that match source text: server/test/nebu/test_hygiene/victim_isolation_contract_test.exs (l.165-168) accepts "a local delete_all_objects naming the bucket table" with the regex
   `delete_all_objects\(\s*(:nebu_http_rate_limit_buckets|@[a-z_]*(table|buckets?))\s*\)`. After the replacement the victim modules call `Nebu.Test.Ets.clear_if_present(<table>)`; extend that regex (and the pin's own
   self-checks) so a clear_if_present of the bucket table counts as emptying it, and keep that contract test green with the same strictness (it must still fail for a module that empties an unrelated table).
   Also check rate_limit_isolation_helper_test.exs l.223 (comment about delete_all_objects on an absent table) and any other test or doc that greps for `delete_all_objects`.
4. Direct delete_all_objects ACTIONS without a presence check (a test emptying a table it owns on purpose, e.g. in the middle of a test) are NOT cleanups: leave them, list them in audit.md with the reason.
5. audit.md in the run dir (counts, files, what is left and why). Update docs/stories/secrets-module/follow-ups.md: mark the OPEN `clear_if_present/1` row of 'Follow-ups from test-flake-hardening-ets' FIXED.
6. No sleep, no retry, no change in server/lib.

## Gate
Private stack `nebu_flake` (scratchpad exp.sh), `--include integration`: the extended pin/helper file (red before, green after), victim_isolation_contract_test.exs, EVERY touched file in ONE `mix test` call,
then ONE full integration run on a fresh DB volume (expected: only the 2 pre-existing failures OAuthSigningKeys, OAuthIdpDelegation + the load flakes recorded in follow-ups.md; any other failure must be run alone before it is judged).
