# Audit: test-flake-hardening-ets2

Scope: TEST-ONLY (server/test) + docs. No change in server/lib, no migration, no sleep/retry. Written without the ability to run mix: the orchestrator verifies in the container.

## Counts
- Pin sites listed before: 116 check-then-`:ets.delete_all_objects` (all `:ets.whereis(X) != :undefined`; no `:ets.info` variant existed) in 63 files.
- Sites replaced by `Nebu.Test.Ets.clear_if_present(X)`: 116 (scripted, regex-anchored on the SAME table expression; forms: 35 single-line `if ..., do:` (incl. 5 `defp clear_cache, do: if(..., do: ...)`), 79 multi-line `if ... do / delete_all_objects / end`, 2 `if check,` + `do:` on the next line).
- Local mirror of the pin (python port of `offenders/2`, same regexes) after the change: 0 sites for `:delete_all_objects`, 0 for `:delete`.
- `git diff` of the replaced files contains ONLY removed `if`/`do:`/`end`/`delete_all_objects` lines and added `clear_if_present` lines (verified by a uniq-count of the diff lines).

## Helper
`server/test/nebu/test_hygiene/ets_test_support.exs`: `Nebu.Test.Ets.clear_if_present/1` added next to `delete_if_present/1`; both delegate to one private `apply_if_present/2` (the :ets function is passed in), so guard (`is_atom or is_reference`), rescue, live-foreign-owner re-raise and `:ok` return are shared. Moduledoc and @doc/@spec updated.

## Pin consumers
- `victim_isolation_contract_test.exs` l.169: regex `direct` now `(delete_all_objects|clear_if_present)\(\s*(:nebu_http_rate_limit_buckets|@[a-z_]*(table|buckets?))\s*\)` - same table forms, same strictness (a module emptying an unrelated table still fails). Victim files that emptied the bucket table through a replaced site (`@bucket_table`, `@rate_limit_table`, `@rl_table`, `:nebu_http_rate_limit_buckets`) now match through `clear_if_present`.
- `rate_limit_isolation_helper_test.exs` l.223: comment about `delete_all_objects` on an absent table in the helper under test (`T.isolate_rate_limits!`); not a source pin, nothing to change.
- Other greps for `delete_all_objects` in comments only (`manager_test.exs:21`, `ets_store_test.exs:20`, `token_denylist_integration_test.exs:214`): prose, untouched. docs/stories/mvp/* mention it historically: untouched.

## Direct delete_all_objects ACTIONS left (no presence check: not cleanups, out of the pin by contract)
Unguarded actions on a table the setup/test just created or ensured (e.g. `RateLimit.init_table()` right before), an app-owned table, or a deliberate mid-test reset:
- web/rate_limit_sweeper_test.exs:23, matrix/device_key_directory_claim_budget_test.exs:24 (after `init_table()` in setup)
- matrix/room/nebu_room_test.exs:182, matrix/room/power_level_enforcement_test.exs:137 (`:NebuTxnDedup`, app-boot table)
- matrix/room/room_server_clustering_test.exs:122 (`:cluster_fake_db` created in the same module)
- matrix/presence/manager_test.exs:30, matrix/session/ets_store_test.exs:29, session_supervisor_test.exs:81, pg_store_test.exs:101 (right after the table is created if absent, in the same setup)
- matrix/event_dispatcher/create_room_presets_test.exs:457, create_room_invites_test.exs:1218 (`@ets`, deliberate mid-test reset of the module's own fake DB)
- matrix/event_dispatcher/validate_token_test.exs:134,167 (`:validate_token_spy`, deliberate mid-test reset)
- `reset/0` of the in-file fake modules: sync_rejoin_range_scan_bound_http_test.exs:71, sync_rejoin_range_scan_bound_dispatcher_test.exs:70, sync_stream_position_dispatcher_test.exs:46, sync_token_per_device_dispatcher_test.exs:40 (reset action of a module-owned fake)
- Residual note: matrix/event_dispatcher/invalidate_all_admin_sessions_test.exs:65 empties `:NebuSessions` in `on_exit` WITHOUT any presence check. Not a check-then-act (not in the pin); if that table can be owned by a dead test process (cf. session_supervisor_test.exs creating it when absent) it is a separate, unguarded cleanup and could use `clear_if_present/1` in a later run.

## Files changed by the replacement (sites per file)
| file (under server/test) | sites |
|---|---|
| `nebu/admin/admin_create_room_test.exs` | 2 |
| `nebu/admin/admin_member_management_test.exs` | 2 |
| `nebu/matrix/event_dispatcher/admin_force_add_member_test.exs` | 2 |
| `nebu/matrix/event_dispatcher/archive_room_test.exs` | 2 |
| `nebu/matrix/event_dispatcher/audit_archive_ops_test.exs` | 2 |
| `nebu/matrix/event_dispatcher/audit_member_ops_test.exs` | 2 |
| `nebu/matrix/event_dispatcher/audit_room_ops_test.exs` | 2 |
| `nebu/matrix/event_dispatcher/create_room_canonical_alias_test.exs` | 2 |
| `nebu/matrix/event_dispatcher/create_room_creator_provisioning_test.exs` | 2 |
| `nebu/matrix/event_dispatcher/create_room_initial_state_test.exs` | 2 |
| `nebu/matrix/event_dispatcher/create_room_input_validation_test.exs` | 2 |
| `nebu/matrix/event_dispatcher/create_room_invites_test.exs` | 2 |
| `nebu/matrix/event_dispatcher/create_room_presets_test.exs` | 2 |
| `nebu/matrix/event_dispatcher/create_room_test.exs` | 2 |
| `nebu/matrix/event_dispatcher/get_event_test.exs` | 2 |
| `nebu/matrix/event_dispatcher/get_messages_test.exs` | 2 |
| `nebu/matrix/event_dispatcher/get_room_state_lazy_restart_test.exs` | 2 |
| `nebu/matrix/event_dispatcher/handler_test.exs` | 2 |
| `nebu/matrix/event_dispatcher/invite_caps_test.exs` | 2 |
| `nebu/matrix/event_dispatcher/invite_user_test.exs` | 1 |
| `nebu/matrix/event_dispatcher/join_room_test.exs` | 2 |
| `nebu/matrix/event_dispatcher/leave_room_test.exs` | 2 |
| `nebu/matrix/event_dispatcher/send_event_test.exs` | 2 |
| `nebu/matrix/event_dispatcher/server_dedup_test.exs` | 2 |
| `nebu/matrix/event_dispatcher/server_get_room_state_system_test.exs` | 2 |
| `nebu/matrix/event_dispatcher/server_moderation_metadata_test.exs` | 2 |
| `nebu/matrix/event_dispatcher/server_receipts_test.exs` | 2 |
| `nebu/matrix/event_dispatcher/server_set_typing_test.exs` | 2 |
| `nebu/matrix/event_dispatcher/spaces_create_room_test.exs` | 2 |
| `nebu/matrix/event_dispatcher/sync_membership_partition_test.exs` | 1 |
| `nebu/matrix/event_dispatcher/sync_test.exs` | 2 |
| `nebu/matrix/event_dispatcher/update_room_settings_test.exs` | 2 |
| `nebu/matrix/event_dispatcher/update_room_settings_visibility_test.exs` | 2 |
| `nebu/matrix/event_dispatcher/upgrade_room_error_handling_test.exs` | 2 |
| `nebu/matrix/event_dispatcher/upgrade_room_test.exs` | 2 |
| `nebu/matrix/matrix_mutual_rooms_test.exs` | 2 |
| `nebu/matrix/matrix_router_test.exs` | 3 |
| `nebu/matrix/presence/manager_test.exs` | 1 |
| `nebu/matrix/room/nebu_room_test.exs` | 1 |
| `nebu/matrix/room/power_level_enforcement_test.exs` | 1 |
| `nebu/matrix/room/send_event_archived_room_test.exs` | 2 |
| `nebu/matrix/room/server_set_typing_test.exs` | 2 |
| `nebu/matrix/session/ets_store_test.exs` | 1 |
| `nebu/matrix/session/pg_store_test.exs` | 1 |
| `nebu/matrix/session/session_supervisor_test.exs` | 1 |
| `nebu/matrix/sync_wakeups_cluster_test.exs` | 2 |
| `nebu/media/media_upload_verb_test.exs` | 2 |
| `nebu/media/url_preview_test.exs` | 2 |
| `nebu/oauth/oauth_config_cache_test.exs` | 1 |
| `nebu/oauth/oauth_hygiene_test.exs` | 1 |
| `nebu/oauth/oauth_signing_key_rotation_test.exs` | 1 |
| `nebu/oauth/oauth_switch_store_db_test.exs` | 1 |
| `nebu/oauth/oauth_test_support.exs` | 1 |
| `nebu/oauth/session_lifetime_cache_test.exs` | 1 |
| `nebu/oauth/session_lifetime_last_good_test.exs` | 1 |
| `nebu/oauth/session_lifetime_stale_refill_test.exs` | 1 |
| `nebu/web/oidc_plug_test.exs` | 6 |
| `nebu/web/rate_limit_sweeper_test.exs` | 1 |
| `nebu/web/rate_limit_take_all_concurrency_test.exs` | 2 |
| `nebu/web/rate_limit_take_all_test.exs` | 2 |
| `nebu/web/rate_limit_test.exs` | 2 |
| `nebu/web/token_denylist_integration_test.exs` | 4 |
| `nebu/web/token_denylist_test.exs` | 2 |
