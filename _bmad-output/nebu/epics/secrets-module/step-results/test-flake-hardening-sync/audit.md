# Audit: test-flake-hardening-sync (TEST-ONLY, no change in server/lib)

## Root cause
`Nebu.Web.Plugs.RateLimit` keeps ONE bucket per client IP for ALL tiers (login 30/min burst 10, refresh, sync 600/min burst 100,
media_upload, mutual_rooms, ...). Every tier writes back `min(its burst, tokens) - 1`. All Plug.Test requests come from 127.0.0.1.
`Nebu.Web.SyncConcurrentTest` (async: false) fires ~100 /sync calls in ~1.2 s (50 baseline + 50 long-poll) = the whole sync burst,
so it needs ~88 of 100 tokens at its start. It had no `isolate_rate_limits!/0`; a predecessor that charged a smaller-burst tier
(even 2 login calls leave 8.0 tokens) left the bucket depleted for up to ~10 s, and the scenario failed with 429 on /sync (full run
of test-flake-hardening-bc).

## Measurement summary (../test-flake-hardening-sync-bucket/measurement.md)
- Full run on a fresh volume: 14515/14517, only the 2 pre-existing failures; SyncConcurrentTest passed (started with a full bucket).
- Over the run the bucket was below 88 tokens for 4.2 % of the time: 19 depleted windows (median 0.5 s, max 21 s); last charge
  before a window: login 10x, refresh 6x, mutual_rooms 1x, sync 2x. Biggest window: after RefreshSemanticsTest (71 login + 130 refresh).
- Failure chance per full run ~ the depleted-time share (~4 %), order is seeded random.

## Fix
- `Nebu.OAuth.TestSupport.isolate_rate_limits!()` as the FIRST call of the module `setup` in `sync_concurrent_test.exs` (clears the
  bucket, snapshots the `:rate_limit_*` env, restores it and clears again on exit). No lib change, no sleep, no retry.
- Regression pin: module-level `setup_all` simulates the predecessor via the public `RateLimit.take("127.0.0.1", 30, 10)` after
  emptying the table (bucket left at 9 tokens), restores by clearing in its `on_exit`. `setup_all` runs once, hence the module MUST stay
  a single-scenario module (documented in the comment above the pin). Red before the fix (429 on /sync), green after.

## Other heavy /sync modules: NOT changed
Not changed because their calls are spread over time (the bucket refills at 10 tokens/s) and their exposure was not measured; only
SyncConcurrentTest has a burst equal to the bucket. Changing them without a measured failure would be speculative.
- `SyncTokenPerDeviceHttpTest` (437 calls)
- `SyncMembershipPartitionHttpTest` (138)
- `MembershipStateConcurrencyTest` (122)
- 50-call modules: `PowerLevelsConcurrencyTest`, `StateWriterRedactionConcurrencyTest`, `MembershipStateHttpTest`
They stay listed as OPEN in `docs/stories/secrets-module/follow-ups.md`; adopt `isolate_rate_limits!/0` on the first one that shows a 429.

## Residual
`isolate_rate_limits!/0` only guarantees a full bucket at the START of each test. A module that needs more tokens within a short
window than the bucket holds (burst 100 + refill) is still exposed to a 429 by its own load, and the isolation does nothing against
a polluter charging 127.0.0.1 during the test. ExUnit runs async modules before sync ones, so only leaked background processes
(not concurrent async modules) could do that for this async: false module. SyncConcurrentTest uses ~88 of 100 tokens, margin ~12.

## Follow-up
The pre-existing moduledoc of `sync_concurrent_test.exs` is still RED-voiced ("RED-phase ATDD", "Why it MUST FAIL now") although the
scenario is GREEN; refresh it in a later hygiene pass (deliberately not touched in this run).
