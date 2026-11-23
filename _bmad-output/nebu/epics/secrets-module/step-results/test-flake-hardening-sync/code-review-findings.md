# code-review — cycle 1
PRESCAN | - | no MAJOR/MINOR/HINT lines in review-prescan.md | -
INFO | server/test/nebu/matrix/sync_concurrent_test.exs:63-65 | Cycle-0 MINOR FIXED: `:ok = take(...)` + row lookup + `true = tokens == 9.0` (first touch of an empty bucket = burst 10.0 - cost 1 = 9.0, insert_new path rate_limit.ex:242); a disabled limiter now fails setup_all with a MatchError (measured by dev), file alone 2x green | -
INFO | server/test/nebu/matrix/sync_concurrent_test.exs:53 | Cycle-0 INFO wording applied ("min(its burst, refilled tokens) - cost"); comment line now exceeds ~130 chars | optional re-wrap
INFO | audit.md:35-41 | Cycle-0 INFO on async-module residual applied; RED-voiced moduledoc recorded as deliberate follow-up | -
INFO | server/test/nebu/matrix/sync_concurrent_test.exs:64-65 | `true = tokens == 9.0` gives a bare MatchError with no value in the message; acceptable since the comment explains it | optional: `assert tokens == 9.0`
