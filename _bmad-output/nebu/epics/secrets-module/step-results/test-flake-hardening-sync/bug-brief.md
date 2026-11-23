# Bug run: test-flake-hardening-sync - SyncConcurrentTest needs a full shared per-IP rate-limit bucket

Scope: TEST-ONLY (server/test). NO change in server/lib.

## Root cause (measured 2026-11-21, evidence: ../test-flake-hardening-sync-bucket/measurement.md)
`Nebu.Web.Plugs.RateLimit` buckets by client IP, ONE bucket shared by all tiers (login burst 10, refresh, sync burst 100, ...); every
tier writes back `min(its burst, tokens) - 1`. All Plug.Test requests come from 127.0.0.1. `Nebu.Web.SyncConcurrentTest` (async: false,
no `isolate_rate_limits!/0`) fires 100 /sync calls in ~1.2 s (50 baseline + 50 long-poll) = the whole sync burst (bucket 100 -> ~12), so
it needs ~88 tokens at its start. A predecessor that charged a smaller-burst tier (even 2 login calls leave 8.0 tokens) leaves it
depleted for up to ~10 s. Over a full run the bucket is < 88 for 4.2 % of the time. A full run (bc) failed on exactly this: 429 on /sync.

## Required
1. RED first (one deterministic regression pin in server/test/nebu/matrix/sync_concurrent_test.exs): simulate the predecessor with a
   module-level `setup_all` that charges the shared bucket of "127.0.0.1" through the public `Nebu.Web.Plugs.RateLimit.take/3`
   (login-tier parameters: `take("127.0.0.1", 30, 10)`, which clamps the bucket to <= 9 tokens) and restores/clears the buckets in its own
   `on_exit` (use `Nebu.Test.Ets.clear_if_present(:nebu_http_rate_limit_buckets)`). The existing single AC2 test must then FAIL today
   (429 on a baseline or long-poll /sync) and pass after the fix. Keep exactly one scenario test in the module (a second test would make
   the red proof order dependent: setup_all runs once).
2. FIX: `Nebu.OAuth.TestSupport.isolate_rate_limits!()` (alias like other files, e.g. `alias Nebu.OAuth.TestSupport, as: T`) as the FIRST
   call of the module `setup` (it clears the bucket and restores the rate-limit env + clears again on exit). No lib change, no sleep, no retry.
3. Explain in the comment above the setup_all pin why it exists (predecessor leakage, tier clamp) and that it must stay a single-scenario module.
4. audit.md: root cause + measurement summary, the other heavy /sync modules (SyncTokenPerDeviceHttpTest 437 calls,
   SyncMembershipPartitionHttpTest 138, MembershipStateConcurrencyTest 122, 50-call modules PowerLevelsConcurrencyTest,
   StateWriterRedactionConcurrencyTest, MembershipStateHttpTest) NOT changed (calls spread over time; exposure not measured) and why.
5. docs/stories/secrets-module/follow-ups.md: mark the 'SyncConcurrentTest' OPEN rows and the new section '/sync bucket measurement' FIXED;
   keep the rest of the /sync modules without isolation listed as OPEN (not measured).

## Gate
Private stack `nebu_flake` (scratchpad exp.sh), `--include integration`: the file alone on a fresh volume red before / green after (pin);
the file repeated 5x with different seeds; then ONE full integration run on a fresh volume (expected: only the 2 pre-existing failures).
