# Bug run: test-flake-hardening-rw (epic secrets-module) - the mid-test 401 M_UNKNOWN_TOKEN is the RefreshWorker deleting test sessions

Scope: TEST-ONLY (server/test). NO change in server/lib, no migration. The production behaviour of the worker is correct and must stay as it is.

## Root cause (reproduced 2026-11-19, evidence in step-results/test-flake-hardening/exp-refresh-worker-{control,100ms}.log)
`Nebu.Matrix.Session.RefreshWorker` (server/lib/nebu/matrix/session/refresh_worker.ex) is started by `Nebu.Application` in the test VM too. Every 5 min (`:nebu_http, :matrix_refresh_worker_interval_ms`,
env NEBU_MATRIX_REFRESH_WORKER_INTERVAL_MS) its `candidates/0` selects every row `revoked_at IS NULL AND auth_api = 'legacy' AND expires_at <= NOW() + lookahead` (lookahead default 3600 s,
`:matrix_refresh_worker_lookahead_seconds`) that is not at the absolute cap. For such a row `redeem/1` -> `HttpPublic.revalidate_and_migrate/1` -> without a stored `oidc_refresh_token` -> `{:error, :no_oidc_refresh_token}`;
`RefreshErrors.transient?/1` is false for it -> the worker logs "confirmed upstream rejection, hard-invalidating session" and runs `Store.delete_by_access_token_hash/1`.
`Nebu.OAuth.TestSupport.legacy_session!/3` (server/test/nebu/oauth/oauth_test_support.exs ~l.1916) creates its session with `expires_at: now + 3600 s` and no `oidc_refresh_token` by DEFAULT, i.e. exactly at the lookahead
boundary: every such session is a worker candidate from its first second. A test that is running when a cycle fires gets 401 M_UNKNOWN_TOKEN on its next request (RoomKeysBudgetHttpTest, MembershipWriteLimits AC3(d),
RoomKeysLimits REAL cap = long tests that use `RK.user!` -> `legacy_session!`). Every full run log has 400-680 worker deletions; only a test in flight notices.

Reproduction: the three test files alone with NEBU_MATRIX_REFRESH_WORKER_INTERVAL_MS=100: 54/72 pass, 18 fail with M_UNKNOWN_TOKEN, 207 worker deletions; default interval: 72/72, 0 deletions.

## Required
1. RED first: a test in server/test/nebu/test_hygiene/ that creates a session through the helper the tests use (`legacy_session!` with default opts), makes the worker run one cycle deterministically
   (`send(Nebu.Matrix.Session.RefreshWorker, :refresh)` + `:sys.get_state(Nebu.Matrix.Session.RefreshWorker)` as the sync barrier; no sleeps, no interval changes), and asserts the session still resolves
   (`MatrixSessionStore.get_by_access_token/1` -> `{:ok, _}`). It must fail today.
2. FIX in the TEST support: default `expires_at` of `legacy_session!` lies safely beyond the worker lookahead (read the lookahead from the same app env / default the worker uses; do not hard-code a magic number
   without a comment that names the lookahead; the session TTL ceiling must stay respected: expires_at must not exceed the absolute cap created_at + `SessionConfig.matrix_session_ttl_seconds()`).
   Explicit `expires_at:` opts of callers stay untouched (the RefreshWorker tests and expiry tests need near-expiry rows on purpose).
3. AUDIT every other path of the test suite that creates a legacy session or inserts into matrix_sessions with the DEFAULT/short expiry and then keeps using the token for a long time (grep `MatrixSessionStore.create(`,
   `legacy_session!`, `INSERT INTO matrix_sessions` in server/test). Fix the ones that are not near-expiry on purpose the same way (through the shared helper, not copy-paste). List the ones left as they are with the reason.
   Tests that exist to test the worker or expiry (refresh_worker tests, session expiry tests) keep their explicit near-expiry rows and must keep passing.
4. A contract/pin test (same file) that fails if the default of `legacy_session!` falls back into the worker's candidate window (computed from the worker's real lookahead), so the flake cannot come back.
5. No change of server/lib, no sleep, no retry, no disabling of the worker in the whole suite (the RefreshWorker's own tests need the real process).

## Gate
Targeted, in the private stack `nebu_flake` (see memory recipe, override file + run script in the scratchpad), with `--include integration`:
- the new test file (red before the fix, green after),
- the 3 affected files (room_keys_budget_http_test, membership_write_limits_cycle1_http_test, room_keys_limits_http_test) with NEBU_MATRIX_REFRESH_WORKER_INTERVAL_MS=100: must be 72/72 (was 54/72),
- the refresh worker tests and every file touched by the audit, also with the 100 ms interval.
Then ONE full integration run on a fresh DB volume by the orchestrator (expected: only the 2 pre-existing failures OAuthSigningKeys, OAuthIdpDelegation + the known TraceMapTest war-room victim, no M_UNKNOWN_TOKEN failure).

## Item 6 (added after the full run of this story, log ci-integration-full.log): MatrixClientCompatTest is a new victim of the shared per-IP rate-limit bucket
Full run (seed 978673, fresh volume): 14480/14491, failures = the 2 pre-existing + 9 in Nebu.Web.MatrixClientCompatTest, all `GET /_matrix/client/v3/sync` -> 429 instead of 200 within one second (14:26:18), e.g. matrix_client_compat_test.exs:2357, :2818,
and the "unsigned.replaces_state", "state.events carry real event_id" and "timeout behaviour and initial snapshot" groups. The module alone: 68/68. No M_UNKNOWN_TOKEN failure any more.
Cause: `/sync` is limited per IP (`@sync_rate_limit` in server/lib/nebu/web/router/protected.ex:74, burst 100, 600/min, tier "sync"); every Plug.Test conn of this module comes from the same IP (127.0.0.1) as every other
suite, the bucket table is global, and the module never calls `Nebu.OAuth.TestSupport.isolate_rate_limits!/0`. The polluter that drained/stamped the bucket is NOT identified (same family as the already fixed RoomTags / OidcPlug victims).
Required: (a) RED first: add `matrix_client_compat_test.exs` to the victim list pinned by server/test/nebu/test_hygiene/victim_isolation_contract_test.exs (read how it pins the other victims; it must fail today),
(b) fix: adopt `isolate_rate_limits!/0` in the module so that every test of it (all describe blocks with their own `setup`) starts with an empty bucket table and restores it (call it FIRST in the setup, like the other adopters; use the guarded
cleanup pattern of the helper, the table may die with the test process), no sleeps, no limit changes. (c) Do not touch other modules for this item; if you see other `call(:get, ".../sync")` modules without isolation, only LIST them in audit.md.
