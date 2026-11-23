# The "50-call" /sync modules and the shared bucket (2026-11-21, measurement only, no code change)

Question: are PowerLevelsConcurrencyTest, MembershipStateHttpTest, StateWriterRedactionConcurrencyTest (50 /sync calls each) and the other
heavy /sync modules exposed to a shared bucket clamped by a predecessor, like SyncConcurrentTest was?

1. The three 50-call modules are NOT exposed: each sets `Application.put_env(:nebu_http, :rate_limit_disabled, true)` itself
   (power_levels_concurrency_test.exs:41, state_writer_redaction_concurrency_test.exs:47, membership_state_http_test.exs:817).
   The probe still counted their calls because `RateLimit.call/2` is traced before the disabled check; a count from the probe is not a charge.
2. 22 modules with >= 10 IP-keyed calls in the probe run have no rate-limit isolation at all (exp-50call-candidates.txt, NOISO).
   Measured: temporary copies of exactly these 22 files, each with a `setup` that clamps the bucket of 127.0.0.1 to 9 tokens before EVERY
   test (worst case, stricter than a real predecessor window of ~10 s): 743/745 pass, 0 x 429.
   => no module besides SyncConcurrentTest needs `isolate_rate_limits!/0`. NO CODE CHANGE.
3. UNEXPECTED, unrelated to the bucket: the 2 failures of that run are SyncRejoinRangeScanBoundHttpTest scenario 2 / D6 (426 rows read
   for 400 hidden events, 23 for 20) and scenario 4 (436 vs 32): the OPEN plan-dependent rows-read tests. Control WITHOUT the clamp
   (the 22 ORIGINAL files, same seed 992355, fresh volume, `mix test --include integration <22 files> --seed 992355`) fails the same two
   tests, twice in a row (743/745 both times). The file alone passes 14/14, also on a used DB. So the planner flake REPRODUCES
   deterministically when the file runs after the other modules of this set on a fresh volume: the cause is DB state left by
   predecessors (events table written without fresh statistics), not load, not the rate limiter.
Files: exp-50call-candidates.txt (22 NOISO + 19 ISO modules), exp-50call-clamped-files.txt, exp-50call-summary.txt.
