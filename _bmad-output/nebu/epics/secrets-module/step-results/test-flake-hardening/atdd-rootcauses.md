# test-flake-hardening: root causes found by the ATDD step (for the dev agent)

Method: reading each test + its support module + the lib seam it drives, the CI logs of earlier runs
(`step-results/*/ci-*.log`, `baseline-integration.log`), and one real unit run of the new tests.
No integration run was possible in the ATDD sandbox, so every statement about a full run is "from reading / from the logs", not re-measured.

New failing tests (all unit level, no DB, `server/test/nebu/test_hygiene/`): 12 tests, 9 red, 3 green premises (verified with
`make test-unit-elixir TEST_ARGS="test/nebu/test_hygiene"`, 9 red = 8 contract/helper tests failing on their assertion + 1 undefined helper; 3 passed).
Ran in the docker build container (outside the sandbox).

## 1. MemberSliceGateTest FIFO order (`member_slice_gate_test.exs:168-196`)
Load-timing defect, NO deterministic reproduction constructed. Two races:
(a) the arrival order at the gate is "enforced" with `Process.sleep(5)` between `spawn`s (`:178-181`): under load reader i+1 can reach
`GenServer.call` before reader i;
(b) with limit 2, readers 1 and 2 are granted in the same instant (`MemberSliceGate.admit_waiters/1`, `lib/.../member_slice_gate.ex`),
each then runs in its own process and sends `{:order, i}` itself, so 1 and 2 (and later 3/4, 5/6) can overtake each other. The gate is FIFO (it grants in queue order);
the TEST measures the order in which two schedulers get around to `send`. Fix direction: wait for the queue to hold i waiters
(`:sys.get_state(Gate).queue |> :queue.len()`) instead of sleeping, and record the ORDER OF GRANTS (e.g. a start message sent from inside `fun`
sequenced by a limit-1 gate, or compare only the grant order via the queue contents), not the scheduler order of two simultaneous readers.

## 2. StatePredecessorsDbTest AC1(h) EXPLAIN (`state_predecessors_db_test.exs:535`)
Deterministic matcher defect. The regex says `(Index (Only )?Scan( Backward)?|Bitmap Index Scan) using events_(room_state|room_id_ts)_idx`; PostgreSQL prints
`Bitmap Index Scan on events_room_id_ts_idx` (`on`, not `using`). The Bitmap alternative can never match. The failing CI plan
(`oauth-modules-aad-binding/ci-final.log:1014-1044`) is a correct plan: Bitmap Heap Scan + Bitmap Index Scan on events_room_id_ts_idx, no Seq Scan.
Which path the planner takes depends on the table statistics left by earlier tests, so alone it is `Index Scan using ...`, after churn the bitmap plan.
Pinned by `state_predecessors_plan_matcher_test.exs` (2 red, 2 green). Fix: `(Index (Only )?Scan( Backward)? using|Bitmap Index Scan on) events_(room_state|room_id_ts)_idx`
(keep the regex a `~r/.../` literal; the pin reads it from the file). Do NOT loosen the `refute Seq Scan on events`.

## 3. RateLimitTakeAllTest (13/13 alone) and MembershipWriteLimitsCycle1HttpTest (11/11 alone)
No victim-specific defect found by reading. Both clear the table and the seams in their own setup (`rate_limit_take_all_test.exs:34-56`, `T.reset_rate_limits/0`
in `membership_write_limits_cycle1_http_test.exs:29`), they use unique keys / users, and their clock is a frozen constant or an Agent, so they are insensitive to
leftover rows. What remains is the shared seam state (see 9) plus load: cycle1 drives 8-way `Task.async_stream` invites (`:147-149`) and 16 createRoom calls against a
10-connection pool next to the member-slice gate (3 slots); a 5xx/timeout under load makes `ok == 3` fail. No deterministic reproduction; record as
load-timing. If the dev wants hardening: assert on `ok + refused == 16` first and print the unexpected statuses, and read the failure of the next flaky run
before changing anything (the baseline log of THIS run contains neither test).

## 4. RoomTagsTest /sync 429 x10 (`room_tags_test.exs:938+`, baseline log lines 14420-14725) and RoomKeysBudgetHttpTest (1)
RoomTagsTest: ROOT CAUSE found (reading + limiter code). The test runner container has no `NEBU_RATE_LIMIT_DISABLED` (the Makefile sets it only for the SERVER
container: `Makefile:192`), so the limiter is ENABLED in-process. `call/4` (`:80-90`) builds `Plug.Test` conns, all with peer 127.0.0.1, and `/sync`
(`protected.ex:74`, 600/min, burst 100) is IP keyed: ONE shared bucket `"127.0.0.1"` for the whole run (also shared with the login tiers). AC5 has no
rate-limit setup at all (only AC2 has `enable_rate_limit/0`, AC3 has `disable_rate_limit/0`). Frozen-clock suites stamp rows with a constant (`1_000_000`, `5_000_000`);
`System.monotonic_time(:millisecond)` is an arbitrary, normally hugely negative value, so such a row lies in the future of the real clock and `max(0, now - last)`
(`rate_limit.ex:232`) never refills it. Suites that wire the seams themselves restore the two app keys but do NOT empty the table
(`room_tags_test.exs:185-195`, `room_account_data_hardening_test.exs:283-293`, `matrix_mutual_rooms_test.exs:392-417`, `url_preview_test.exs:149-172`):
a drained 127.0.0.1 row survives, and every later AC5 test answers 429 (10 in a row, 85/85 alone on a fresh table). Pins: the shared-helper test (item 9) and
`victim_isolation_contract_test.exs` ("item 4", red). Fix: `setup` in RoomTagsTest (AC5 or module level) calls the shared `isolate_rate_limits!/0` (or `disable_rate_limit()` as AC3).

RoomKeysBudgetHttpTest "DEFAULT cap is 1000 rows" (`room_keys_budget_http_test.exs:392-400`, baseline line 25062): `RK.delete_version` answered 401 inside the 2000-request
loop. NO root cause established: the session is `T.legacy_session!` with `expires_at = now + 3600 s`, the loop is `@tag timeout: 600_000`, the file is sync. 401 means the
opaque-token lookup found no live row. Candidates to check with ONE instrumented run (print status/body/elapsed of the first 401): a session ttl cap
(`SessionConfig.matrix_session_ttl_seconds/0` is read through the per-node `Nebu.OAuth.Config` cache; a session-lifetime suite that leaves a short saved value in
`server_config` plus a cache refill mid-loop would age the row out), or a global session/device revoke by a detached task. No deterministic reproduction. Do not
change the test blindly; the cheapest robust fix is to create the session inside the loop's first request window or to re-login on 401 ONLY after the cause is known.

## 5. WarRoomExclusiveScopeTest (`war_room_exclusive_scope_test.exs:60-123`)
Root cause: every `insert_session/1` inserts an ACTIVE row (`ended_at` NULL) and `war_room_sessions_single_active_idx` (migration 000019:31) allows exactly one active row
node-wide. The setup never ends a session that another file left active; its `on_exit` deletes only `started_by LIKE 'distinctive-wr-excl-test-%'`. The same defect was already
fixed for `log_store_test.exs:400-408` ("bugfix integration-test-flakes-fix (F)") and `war_room_manager_test` (`end_all_active!/0`), not for this file. Pin: `victim_isolation_contract_test.exs`
("item 5", red). Fix: in `setup`, first `UPDATE war_room_sessions SET ended_at = now(), ended_reason = 'manual_stop' WHERE ended_at IS NULL` (before `start_supervised!`/inserts).

## 6. OidcPlugTest "token denylist (F-1)" (`oidc_plug_test.exs:586-629`)
Root cause (NOT visible in a DB-less unit run: `make test-unit-elixir TEST_ARGS=test/nebu/web/oidc_plug_test.exs` is 16/16 green; it fails in integration mode where `Nebu.Repo` runs).
The tests use the FIXED jti `"tok-1"` / `"tok-2"` and `TokenDenylist.revoke/3` also writes `jti:tok-1` into the DATABASE table `invalidated_tokens`
(`token_denylist.ex:50-72`, `expires_at = exp`, one hour, `ON CONFLICT DO NOTHING`). The setup empties only the ETS table (`:590-597`). On the second run within an hour (or when
another file used the same jti) the "control" step `refute ok_conn.halted` finds the jti revoked through the DB fallback (`revoked?/2`, `:178-186`) and fails, alone or not.
Pin: `victim_isolation_contract_test.exs` ("item 6", red). Fix: unique jti per test (`"tok-#{System.unique_integer([:positive])}"`), or delete `jti:tok-%` rows in setup/on_exit when `Nebu.Repo` is up.

## 7. SyncRejoinFloorBoundDbTest and Migration000060 stamp test
SyncRejoinFloorBoundDbTest: planner-dependent by its own admission (moduledoc `:11-23`: "KNOWN RESIDUAL ... the planner can still pick a room-only bitmap scan"); the test already runs `VACUUM ANALYZE events`
after itself. No deterministic reproduction; the remaining sensitivity is the statistics state the run leaves. Out of this story unless a second failure message shows a different bound.
Migration000060 stamp test (`000060_device_list_changes_test.exs:197-209`): ROOT CAUSE found from the failing CI message (`secretbox-aad-adoption/ci-cycle0.log:397-402`, `assert is_integer(pos) and pos > before`):
`before` is `SELECT last_value FROM sync_global_pos_seq` (a plain sequence, no CACHE, migration 000052:25). On a sequence that was never called (fresh database, private compose project, this test running before the first
position writer) `last_value` is the START value 1 and `is_called` is false, so the first `nextval` returns the SAME 1: `pos > before` is false although the stamp is right. It passes alone on a long-lived dev database.
Pin: `victim_isolation_contract_test.exs` ("item 7", red). Fix: `before = SELECT CASE WHEN is_called THEN last_value ELSE last_value - 1 END FROM sync_global_pos_seq` (the same for `pos2 > pos` is fine, pos is already stamped).

## 8. MediaStorageUnreadableCredentialsTest (`media_storage_unreadable_credentials_test.exs:158,167`)
Root cause: `refute log =~ ~r/\[(warning|error)\]/` on a `capture_log` window. `ExUnit.CaptureLog` collects the log of every process of the node, and the file is `async: false` but detached work from earlier
tests is still running: `Nebu.Matrix.EventDispatcher.Server.run_post_login_provisioning/2` does `Task.start(fn -> ensure_personal_room(user_id) ... end)` (`server.ex:7035-7043`), whose failure path logs
`Logger.warning("ensure_personal_room: DB error for ...")`. Pin: `victim_isolation_contract_test.exs` ("item 8", red, refutes the blanket pattern). Fix: assert on the lines that belong to the call
(the variable names `NEBU_MEDIA_STORAGE_*`, `@missing_path`, the canary), e.g. `refute log =~ "storage"`-style needles, or filter the captured lines by the module/function that would log them; no `Process.sleep`.

## 9. The family of the 2026-11-16 run (room_keys / to_device / power_levels / event_size / membership limits / create_room / oauth_revoke_lock)
Common shared state = the node-global limiter (ETS `:nebu_http_rate_limit_buckets` + `:nebu_http` env + OS env `NEBU_RATE_LIMIT_DISABLED`). Mechanism: future-stamped frozen-clock rows never refill under the real clock
(item 4). Existing partial fixes: `T.reset_rate_limits/0` / `T.restore_rate_limits/0` (clear the table, but only restore two app keys and a "first wins" saved copy in app env `:oauth_test_prior_rate_limit_env`),
`RoomKeys/ToDevice.enable_rate_limit/0` (restore seams since fix B), while at least 5 suites keep local copies of the pattern that do not clear the table.
Not saved by any helper: the tier keys `:rate_limit_<tier>_per_min/_burst` (set directly in `moderation_routes_http_test.exs:303,321`, `membership_state_http_test.exs:730`, `power_levels_http_test.exs:82,130`; each file
restores its own today) and `:rate_limit_sweep_interval_ms`.
Shared helper contract (pinned, 2 red tests + 1 green premise in `rate_limit_isolation_helper_test.exs`): `Nebu.OAuth.TestSupport.isolate_rate_limits!/0` empties the table on entry, snapshots all of the above incl. the OS env,
restores them in `on_exit` whatever the body did, and empties the table again. Then migrate the local copies (RoomTags, RoomAccountDataHardening, MatrixMutualRooms, UrlPreview, RoomKeys/ToDevice helpers, T.reset/restore itself can delegate).
The load part of the family (e.g. oauth_revoke_lock timing) has no deterministic reproduction: report as load-timing.

## Summary of reproducibility
Deterministic and pinned: 2 (matcher), 4 (RoomTags isolation, contract + shared helper), 5, 6, 7 (stamp), 8, 9 (shared helper).
Load-timing only, no reproduction constructed: 1 (FIFO, two races described), 3, 4 (RoomKeysBudget 401, cause unknown), 7 (SyncRejoinFloorBound planner), the load part of 9.
