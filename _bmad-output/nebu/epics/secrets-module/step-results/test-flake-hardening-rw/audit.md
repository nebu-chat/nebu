# Audit - legacy session creation in server/test (bug test-flake-hardening-rw, brief item 3)

Worker candidate window: `auth_api = 'legacy' AND revoked_at IS NULL AND expires_at <= NOW() + lookahead` (lookahead default 3600 s, app env
`:nebu_http, :matrix_refresh_worker_lookahead_seconds`), row not at the absolute cap. A candidate without `oidc_refresh_token` is hard-deleted.
`auth_api = 'oauth'` rows are never candidates.

Shared helper: `Nebu.OAuth.TestSupport.default_session_expires_at/0` (server/test/nebu/oauth/oauth_test_support.exs) = now + min(lookahead + 3600 s, matrix_session_ttl_seconds).

## Fixed (through the shared helper)
- `T.legacy_session!/3` default `expires_at` (was now + 3600 s = exactly the lookahead). Covers ~170 call sites incl. `RK.user!` (room_keys_oauth_test_support),
  the 3 affected files (room_keys_budget_http, membership_write_limits_cycle1_http, room_keys_limits_http), all oauth_* legacy fixtures.
- `moderation_test_support.exs` `session_expiry/0` (private copy of the same formula from an earlier fix) now delegates to the shared helper; all
  `expires_at: S.session_expiry()` callers (sync_*, redaction, to_device_purge, power_levels, moderation) therefore share ONE definition.
- `test/nebu/web/oidc_plug_lookup_failure_test.exs` `create_session/1` default (explicit expired row at l.417 stays).
- `test/nebu/matrix/device_keys_test.exs` whoami opaque-session fixture (HTTP request through the router).
- `test/nebu/matrix/session/matrix_session_store_test.exs` `create_session/1` default (explicit `:expires_at` opts stay).

## Left as is (reason)
- Explicit near-expiry on purpose: session_lifetime_last_good_test.exs l.158 (60 s), l.289 (600 s, with IdP RT), session_lifetime_legacy_follow_test.exs l.29 (60 s),
  oauth_resource_server_test.exs l.321 (60 s), refresh_worker_test.exs, refresh_semantics_test.exs (rotate_tokens `new_expires_at`), login_refresh_test.exs `rotate`/worker cases.
- `test/nebu/matrix/login_refresh_test.exs` l.1309 `Store.create` (3600 s, no IdP RT): the test asserts exactly the worker/refresh hard-invalidation of a
  session without IdP RT; single request, expects 401 anyway.
- `test/nebu/matrix/session/token_hashing_test.exs` (`store_session/1` l.255, duplicate-token rejections l.434/l.454, `rotate_tokens` params): the file drives
  the worker itself (`run_one_refresh_cycle/1`, lookahead 3600) and its rows are candidates on purpose; hashing/rotation unit checks, no long-lived token use.
- `test/nebu/matrix/session/session_refresh_token_aad_integration_test.exs` `insert_session/4` (default 600 s, always a worker/refresh case with an explicit IdP RT blob).
- Raw `INSERT INTO matrix_sessions` with `auth_api = 'oauth'` (oauth_account_test l.850, legacy_logout_per_device_test l.204 `take_over!`, oauth_revoke_semantics_test l.83,
  oauth_device_teardown_test l.82): OAuth rows, never worker candidates; `expires_at` = LEAST(now+900 s, session_expires_at) mirrors production OAuth rotation.
- legacy_logout_per_device_test.exs l.822 raw INSERT: copies `expires_at` of a `legacy_session!` row (now fixed by the helper default); the row is deleted within the same test (milliseconds).
- 000042_oauth_sessions_signing_keys_test.exs inserts (oauth rows and constraint-violation checks, no session use).
- token_hashing_migration_test.exs: throwaway database per test (no worker, no shared matrix_sessions table).

- Sessions minted by the HTTP legacy login (`http_public.ex` `respond_login`, e.g. tests that POST /login): `expires_at = min(claims exp, ttl)` and the fixtures sign `exp = now + 3600`, so they are worker candidates from their first second. They always carry an encrypted IdP refresh token, so the outcome depends on the exchange (transient error: kept; override seam: extended in place; issuer answering 4xx: hard delete). Left as is: the production path under test, not a fixture default.

## Item 6 - MatrixClientCompatTest (shared per-IP /sync bucket)
Fixed: `server/test/nebu/matrix/matrix_client_compat_test.exs` got ONE module-level `setup do Nebu.OAuth.TestSupport.isolate_rate_limits!() ... end` (before the first describe), so it runs
FIRST for every test of every describe. Describes covered: "auth gate on the client-compat endpoints" and "parse_timeout/1" (no setup of their own), and the describes with their own `setup`
(static contract responses l.~290, room_keys l.~478, account_data store l.~594, "GET /sync timeout behaviour and initial snapshot", "state.events carry real event_id", "unsigned.replaces_state",
"GET .../initialSync"). Pinned in `test_hygiene/victim_isolation_contract_test.exs` (item 6).

Listed only (NOT changed, other modules; they mention `/sync` paths and do not reference the limiter helper or any `rate_limit_` key; the subset that really issues HTTP `/sync`
requests through Plug.Test from the shared peer 127.0.0.1 is the candidate list for a later isolation pass): sync_stream_position_http_test, sync_stream_position_concurrency_test,
sync_token_per_device_http_test, sync_rejoin_range_scan_bound_http_test, sync_membership_partition_http_test, sync_concurrent_test, create_room_presets_http_test,
create_room_invites_http_test, member_prev_content_http_test, forget_room_membership_purge_test, read_markers_test, account_data_test, cross_signing_test,
spaces_foundation_integration_test, spaces_state_events_integration_test, device_keys_test, to_device_routes_test (all server/test/nebu/matrix/); web/oidc_plug_*_test and
web/log_store/* mention the path only for auth / logging checks. Many of these use `T.matrix_request` with a per-request peer address (see room_keys_oauth_test_support) and are not affected.

## Note (review INFO, cycle 0): sessions minted by the HTTP legacy login
`Nebu.Matrix.HttpPublic.respond_login` (http_public.ex ~l.536) gives its session `expires_at = min(claims exp, ttl)`; the test fixtures sign `exp = now + 3600`, so such a session is a RefreshWorker candidate from its
first second as well. It is left as is on purpose: it always carries an encrypted IdP refresh token, so the worker's redemption is an IdP exchange, not `:no_oidc_refresh_token` (outcome: transient failure = kept,
override seam = extended in place, an issuer that answers 4xx = hard delete). If a login-created token ever shows a mid-test 401, give the fixture an `exp` beyond `now + lookahead`.
