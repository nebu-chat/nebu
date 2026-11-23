# Audit: test-flake-hardening-ets

## Summary
- New shared helper: `Nebu.Test.Ets.delete_if_present/1` in `server/test/nebu/test_hygiene/ets_test_support.exs`
  (`:ets.delete/1` in `rescue ArgumentError`, returns `:ok`; no sleep, no retry; guard `is_atom or is_reference`; the rescue re-raises when the table
  still exists and belongs to another LIVE process, i.e. a protected/private table the caller cannot delete; absent / own / dead-owner tables are
  tolerated). The file has its own suffix `ets_test_support.exs` in `test_ignore_filters` of `server/mix.exs` (code-review cycle 1: it first rode the
  unrelated `oauth_test_support.exs` suffix).
  It is `Code.require_file`d FIRST in `server/test/test_helper.exs` (before every other support file, so support files that call it compile without an
  undefined-module warning).
- Existing test files changed: 65 (+ `test_helper.exs` = 66 modified, + 1 new helper file). No change in `server/lib`, no migration.
- Occurrences replaced: 150 pin-detected check-then-delete forms (more than the 132/53 of the brief, which counted only `:ets.info(..) != :undefined`;
  the `:ets.whereis(..)` variants are included) + 2 further by hand (see below). After the change the pin logic (re-implemented 1:1 in a script) finds 0.
  Forms: 95 multi-line `if ... do :ets.delete(t) end` (3 lines -> 1), 53 single-line `if ..., do: :ets.delete(t)`,
  1 `on_exit(fn -> if ... end)` one-liner (sync_test.exs), 1 `for tab <- [...], do: if(...)` (space_edit_audit_test.exs, now `do: Nebu.Test.Ets.delete_if_present(tab)`).
- Hand-fixed forms the pin does not see (a form with `do:` on the next line):
  - `matrix/session/session_supervisor_test.exs` on_exit: `if :ets.whereis(:supervisor_pg_test) != :undefined,\n do: :ets.delete(...)` -> helper.
  - `matrix/event_dispatcher/archive_room_test.exs` (AC5 double-archive): the local `try ... rescue ArgumentError` copy in on_exit replaced by the helper
    (do not copy-paste the rescue); the setup-time check-then-delete was replaced like all others.

## Deliberately left
- Unguarded `:ets.delete(@table)` as a direct test ACTION (not a cleanup): `oauth/oauth_dcr_rate_limit_cors_test.exs:157`,
  `web/rate_limit_sweeper_test.exs:58`, `test_hygiene/rate_limit_isolation_helper_test.exs:182,220` (right after a presence assertion / owned by the test
  or a long-lived owner process; the test needs the table gone and asserts on it; these are not a check-then-delete).
- `:ets.delete(t, key)` (arity 2: deletes a key, not the table) and `with true <- :ets.whereis(..) != :undefined, [...] <- :ets.lookup(..)` reads:
  not a table delete.
- `rate_limit_isolation_helper_test.exs` l.50/58 (named in the brief): were whereis-guarded deletes, replaced by the helper.

## Residual (known, not fixed here)
- `if :ets.whereis(t) != :undefined, do: :ets.delete_all_objects(t)` (and the `:ets.info` variant) IS the same check-then-act class (TOCTOU) as the
  pattern fixed here: `:ets.delete_all_objects/1` raises `ArgumentError` when the table of a dead owner is freed between the check and the call. That
  it does not free the table is irrelevant (the first version of this audit said so wrongly). About 100 such sites remain, among them tables that are
  created lazily and can therefore be owned by a test process, e.g. `:nebu_http_rate_limit_buckets` in `on_exit` (`media_upload_verb_test.exs:186`),
  the table that test-flake-hardening-fu showed can be owned by a test process. Risk: a rare `ArgumentError` in `on_exit` of those tests. The pin
  ignores this form. Recorded as an OPEN follow-up in `docs/stories/secrets-module/follow-ups.md` (a sibling `Nebu.Test.Ets.clear_if_present/1`).
- Pin blind spots (listed in the moduledoc of `ets_cleanup_guard_test.exs`): `unless` / `case` / `== :undefined` shapes, nested `end` in a block,
  `#` in sigils / charlists treated as a comment start, lines containing a heredoc delimiter. The `if check,` + `do:` on the next line shape is covered
  since code-review cycle 1.

## Observed during the full run of this story (not caused by it)
- `AdminCreateRoomTest` AC3 fails when run alone on HEAD (order-dependent: `server_name` is `test.local` vs `localhost`; it passes in the full suite).
  OPEN, not touched.
- The full run showed 2 load flakes in modules this story did not touch: `AdminSecretAadTest` AC3 (the `on_mount` gate halted) and `PersonalRoomTest` AC2
  ("`set_personal_room_id` must NOT be called"). Both pass alone (17/17). OPEN, cause not analysed.

## Not verified here
No docker/mix in this environment: the orchestrator verifies in the container. Done locally: `Code.string_to_quoted` syntax check of all 67 touched
files (all parse), the helper executed standalone (absent -> :ok, present -> deleted + :ok).
