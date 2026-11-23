# /sync bucket measurement (2026-11-21, measurement only, no code change)

Probe: bucket_probe.exs (ExUnit formatter + `:erlang.trace` on `Nebu.Web.Plugs.RateLimit.call/2` + 100 ms sampler of the
bucket row), run with exp2.sh; analysis analyze.py. Full run on a fresh volume (host load ~18): 14515/14517, only the 2
pre-existing failures; SyncConcurrentTest passed (it started with a full bucket).

Findings
1. The bucket key is the client IP, shared by ALL tiers of the plug (login 30/min burst 10, refresh, sync 600/min burst 100,
   media_upload, mutual_rooms, ...). Every Plug.Test request comes from 127.0.0.1. A call of a tier with a small burst WRITES
   `min(its burst, tokens) - 1` back: after AdminOidcLoginTest (2 login calls) the bucket stood at exactly 8.0 (10 - 2), not at ~100.
2. SyncConcurrentTest alone: 100 /sync calls in 1.2 s (50 baseline + 50 long-poll) = the whole burst; bucket 100 -> ~12. It needs
   about 88 tokens at its start. Margin ~12 tokens, no isolate_rate_limits!/0.
3. Over the full run the bucket was below 88 for 4.2 % of the time: 19 depleted windows (median 0.5 s, max 21 s); the last charge
   before a window was login in 10, refresh in 6, mutual_rooms in 1, sync in 2 cases. Biggest single window: after
   Nebu.Matrix.Session.RefreshSemanticsTest (71 login + 130 refresh calls).
4. The other heavy /sync modules (SyncTokenPerDeviceHttpTest 437 calls, SyncMembershipPartitionHttpTest 138,
   MembershipStateConcurrencyTest 122, ...) do not isolate either, but spread their calls over time; SyncConcurrentTest is the one
   with a burst equal to the bucket.
Conclusion: failure chance of SyncConcurrentTest per full run ~ the 4 % depleted-time share (order is seeded random).
Fix candidate (test only): `T.isolate_rate_limits!()` in SyncConcurrentTest's setup (clears the bucket, restores on exit).
