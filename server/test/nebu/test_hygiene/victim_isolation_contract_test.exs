defmodule Nebu.TestHygiene.VictimIsolationContractTest do
  @moduledoc """
  Bugfix `test-flake-hardening`, items 4, 5, 6, 7 (stamp) and 8: the defect is a precondition a victim test does NOT set up for itself and
  that another file (or an earlier run on the same database) leaves in the wrong state. A pair reproduction needs the polluter and the
  victim in one BEAM with a fixed order, which ExUnit cannot express inside one test, so each defect is pinned as a CONTRACT on the victim
  source: the precondition must be set up by the victim. Each pin accepts every sensible fix (no particular helper name is imposed unless
  the shared helper of `rate_limit_isolation_helper_test.exs` is used).

  The root cause of every item is written down in `_bmad-output/nebu/epics/secrets-module/step-results/test-flake-hardening/atdd-rootcauses.md`.
  """
  use ExUnit.Case, async: true

  @nebu_test Path.expand("..", __DIR__)

  defp src(rel), do: File.read!(Path.join(@nebu_test, rel))

  # code only: a `# ...` comment line never counts as the fix
  defp code(text) do
    text |> String.split("\n") |> Enum.reject(&(String.trim_leading(&1) |> String.starts_with?("#"))) |> Enum.join("\n")
  end

  # the text from the first occurrence of `from` up to (excluding) the next `until` after it
  defp slice(text, from, until) do
    [_, rest] = String.split(text, from, parts: 2)
    hd(String.split(rest, until, parts: 2))
  end

  test "item 4: RoomTagsTest AC5 (/sync delivery) isolates the shared per-IP limiter bucket of 127.0.0.1 itself" do
    text = src("matrix/room_tags_test.exs")
    module_setup = text |> slice("  setup do", "\n  end\n") |> code()
    ac5 = text |> slice(~s(describe "AC5 /sync delivery"), ~s(describe "AC6 lifecycle")) |> code()

    isolating = ~r/isolate_rate_limits!|reset_rate_limits|disable_rate_limit\(\)|rate_limit_disabled/

    assert module_setup =~ isolating or ac5 =~ isolating,
           "AC5 syncs 20+ times from the shared Plug.Test peer 127.0.0.1 through the IP keyed sync tier with the limiter ENABLED (the test " <>
             "runner has no NEBU_RATE_LIMIT_DISABLED): a bucket a frozen-clock suite left behind never refills and answers 429. " <>
             "Call the shared isolate_rate_limits!/0 (or disable the limiter, as AC3 does) in a setup that covers AC5."
  end

  test "item 6 (test-flake-hardening-rw): MatrixClientCompatTest empties and restores the shared per-IP limiter bucket in a module-level setup" do
    # every Plug.Test conn of the module comes from 127.0.0.1 and /sync is limited per IP (tier "sync", burst 100); the bucket table is node-global,
    # so a row another suite left drained / future-stamped answers 429 for the module's /sync calls. A MODULE-level setup (indent 2, outside every
    # describe) runs before every describe-level setup and also covers the describes that have no setup of their own.
    text = src("matrix/matrix_client_compat_test.exs")

    module_setups =
      Regex.scan(~r/^  setup(?: _context)? do\n(.*?)^  end$/ms, code(text), capture: :all_but_first) |> List.flatten()

    assert module_setups != [],
           "matrix_client_compat_test.exs has no module-level `setup do ... end` (indent 2, outside the describes): every describe with /sync calls " <>
             "needs the isolation, put it in one module-level setup"

    isolating = ~r/Nebu\.OAuth\.TestSupport\.isolate_rate_limits!\(\)|T\.isolate_rate_limits!\(\)/

    assert Enum.any?(module_setups, &(&1 =~ isolating)),
           "the module-level setup of MatrixClientCompatTest must call Nebu.OAuth.TestSupport.isolate_rate_limits!/0 (empties the bucket table on " <>
             "entry, restores the :rate_limit_* env and empties it again on exit): GET /sync answered 429 in the full run (seed 978673)"

    first = module_setups |> Enum.find(&(&1 =~ isolating)) |> String.split("\n", trim: true) |> hd() |> String.trim()

    assert first =~ isolating, "isolate_rate_limits!/0 must be the FIRST statement of the module-level setup, got: #{first}"
  end

  test "item 5: WarRoomExclusiveScopeTest ends every foreign active war room session in its setup, before it inserts its own" do
    text = src("web/log_store/war_room_exclusive_scope_test.exs")
    setup_block = text |> slice("  setup do", "\n  end\n") |> code()

    ending = ~r/(UPDATE war_room_sessions SET ended_at|DELETE FROM war_room_sessions WHERE ended_at IS NULL)/

    # inline in setup, or through a local helper (defp ...) whose body does it
    helper_does_it? =
      ~r/\b([a-z_]+!?)\(/
      |> Regex.scan(setup_block, capture: :all_but_first)
      |> List.flatten()
      |> Enum.uniq()
      |> Enum.any?(fn name ->
        case Regex.run(~r/defp #{Regex.escape(name)}\(.*?\n  end\n/s, text) do
          [body] -> code(body) =~ ending
          _ -> false
        end
      end)

    assert setup_block =~ ending or helper_does_it?,
           "war_room_sessions_single_active_idx allows ONE active row: every insert_session/1 of this file is an active row, so a session left " <>
             "active by another file (or a crashed earlier run) is a unique_violation. End whatever is active IN SETUP (an on_exit alone runs " <>
             "after the pollution; log_store_test and war_room_manager_test's end_all_active!/0 do it in setup)."

    if setup_block =~ ending do
      before_insert = setup_block |> String.split(~r/start_supervised!|insert_session/, parts: 2) |> hd()
      assert before_insert =~ ending, "the foreign active sessions must be ended BEFORE start_supervised!/insert_session in setup"
    end
  end

  test "item 6: OidcPlugTest F-1 (token denylist) does not depend on invalidated_tokens rows of an earlier run" do
    text = src("web/oidc_plug_test.exs")
    block = text |> slice("describe \"token denylist (F-1)\"", "\n  end\nend") |> code()

    fixed_jti = block =~ ~r/"tok-[0-9]+"/
    cleans_db_in_setup = block =~ ~r/setup do.*?DELETE FROM invalidated_tokens/s

    assert cleans_db_in_setup or not fixed_jti,
           "TokenDenylist.revoke/3 writes `jti:tok-1` / `jti:tok-2` (expires_at = exp, one hour) into the DATABASE table invalidated_tokens, " <>
             "the test only empties the ETS table. With a database the same run (or an earlier run within the hour) already wrote those rows, the " <>
             "`control` step (token accepted BEFORE revocation) finds the jti revoked via the DB fallback and fails, in integration mode, " <>
             "also when the file runs alone. Use a unique jti per test or delete the rows in setup (an on_exit alone is not enough)."
  end

  test "item 7 (Migration000060 stamp test): `pos > before` does not break on a sequence that was never called" do
    text = src("migration/000060_device_list_changes_test.exs")

    block =
      case String.split(text, ~s(test "the stamp: pos is NULL inside the transaction), parts: 2) do
        [_, rest] -> rest |> String.split(~s(test "a row that is written WITH a position), parts: 2) |> hd() |> code()
        _ -> flunk("the stamp test was renamed: update this pin together with it")
      end

    assert block =~ "is_called" and block =~ "last_value - 1",
           "`before` is `SELECT last_value FROM sync_global_pos_seq`; on a sequence that was never called (a fresh database: the first test " <>
             "run of a private compose project) last_value is the START value 1 and the first nextval returns the SAME 1, so `pos > before` is " <>
             "false although the stamp works. Take is_called into account (before = last_value - 1 while not is_called)."

    refute block =~ ">= before", "weakening to `>= before` no longer proves that a NEW position was drawn"
    assert block =~ "pos > before", "the stamp must still prove a NEW position was drawn (`pos > before`)"
  end

  test "item 8: MediaStorageUnreadableCredentialsTest asserts on its own log lines, not on every warning of the node" do
    text = src("media/media_storage_unreadable_credentials_test.exs")

    level_only = Regex.scan(~r{~r/[^/\n]*(warning|error|warn)[^/\n]*/[a-z]*}, code(text))

    assert level_only == [],
           "capture_log/2 collects the log of EVERY process of the node; a detached Task of an earlier test (Nebu.Matrix.EventDispatcher.Server." <>
             "run_post_login_provisioning -> ensure_personal_room) logs `[warning] ensure_personal_room: ...` into the capture window of " <>
             "archive_bucket/0. Refute the storage / credential lines (module, variable name, path, canary), not a log level: #{inspect(level_only)}"

    # the filter helper: from `defp own_problem_lines` up to its closing `end`
    helper = text |> slice("defp own_problem_lines", "\n  end\n") |> code()
    outside = String.replace(code(text), helper, "")

    assert helper =~ ~r/ensure_personal_room|Nebu\.Media\.Storage|NEBU_MEDIA_STORAGE_/,
           "the filter helper (own_problem_lines) must name what separates the foreign line (ensure_personal_room) or what identifies " <>
             "a storage / credential line (module, variable name); a mention elsewhere in the file (moduledoc, test bodies) does not count"

    refute outside =~ ~r/\[(warning|error|warn)\]/,
           "a `[warning]` / `[error]` literal outside the filter helper (e.g. `String.contains?(log, \"[warning]\")`) asserts on every " <>
             "warning of the node again: go through own_problem_lines/1"
  end

  test "item 1: MemberSliceGateTest FIFO test fixes the arrival order by the gate queue, not by sleeping between spawns" do
    text = src("matrix/member_slice_gate_test.exs")

    fifo =
      case String.split(text, ~s(test "waiting readers are granted in FIFO), parts: 2) do
        [_, rest] -> rest |> String.split(~r/\n  test "/, parts: 2) |> hd() |> code()
        _ -> flunk("the FIFO test was renamed: update this pin together with it")
      end

    refute fifo =~ "Process.sleep", "`Process.sleep` between spawns does not fix the arrival order under load; wait for the gate queue instead"
    assert fifo =~ ~r/(:sys\.get_state|await_queued|queued\()/, "the test must observe the gate queue before it spawns the next reader"
  end

  test "item 9 adoption: every test file that puts a non-real limiter clock empties the bucket table in its own cleanup" do
    # a frozen-clock row is stamped with the fake time, lies in the future of the real clock and never refills: whoever replaces the clock
    # must also empty the table (shared helper, T.reset/restore_rate_limits, or a local delete_all_objects / Nebu.Test.Ets.clear_if_present of the bucket table)
    helpers = ~r/(isolate_rate_limits!|reset_rate_limits|restore_rate_limits|clear_buckets)/
    # a local delete_all_objects or `Nebu.Test.Ets.clear_if_present` (the race-free replacement of a check-then-delete_all_objects) counts only
    # when it names the bucket table (an unrelated ETS table does not)
    direct = ~r/(delete_all_objects|clear_if_present)\(\s*(:nebu_http_rate_limit_buckets|@[a-z_]*(table|buckets?))\s*\)/
    # ANY put of a clock fn that is not the real clock (literal constant, a variable like `ms` / `later`, an arithmetic expression, an Agent)
    freezes = ~r/rate_limit_clock_fn,\s*fn\s*->\s*(?!System\.)/
    # the files that DEFINE or test the helper / the limiter itself, they clean up through their own contract
    allow = ["test_hygiene/", "web/rate_limit_", "web/rate_limit_sweeper_test.exs"]

    offenders =
      @nebu_test
      |> Path.join("**/*.{exs,ex}")
      |> Path.wildcard()
      |> Enum.map(&Path.relative_to(&1, @nebu_test))
      |> Enum.reject(fn rel -> Enum.any?(allow, &String.contains?(rel, &1)) end)
      |> Enum.filter(fn rel ->
        body = rel |> src() |> code()
        body =~ freezes and not (body =~ helpers or body =~ direct)
      end)

    assert offenders == [],
           "these files replace the limiter clock but never empty the bucket table: #{inspect(offenders)}. " <>
             "Call Nebu.OAuth.TestSupport.isolate_rate_limits!/0 first in their setup."
  end
end
