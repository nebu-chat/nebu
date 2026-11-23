defmodule Nebu.TestHygiene.PerfChunkGuardTest do
  @moduledoc """
  Bugfix `test-flake-hardening-perf`: tests whose result depends on the PLANNER's choice or on measured row counts (rows of `events` read by a statement, EXPLAIN plans)
  belong in the `:perf` chunk (excluded from every default run by test/test_helper.exs, run on demand by `make test-perf`) and assert HARD LIMITS with a tolerance
  band instead of exact comparisons. Evidence: `_bmad-output/nebu/epics/secrets-module/step-results/test-flake-hardening-sync-bucket/measurement-50call.md` (426 rows for
  400 hidden events instead of ~23, caused by the statistics other modules left in the table).

  Pure unit test, no DB (no `:integration` tag). Two parts:

  (a) the CONTRACT of the shared helper `Nebu.Test.PerfLimits` (a support file, `*_test_support.exs`, required from test_helper.exs):

    * `check_rows(measured, target: t, limit: l)` -> `:ok` when `measured <= t`; `{:warn, message}` when `t < measured <= l`; `{:error, message}` when `measured > l`.
      The message names measured, target and limit.
    * `assert_rows!(measured, [target: t, limit: l, hidden: h], label)` -> `:ok` for `:ok` and for `:warn` (the warning message is printed with `IO.puts`, so the margin
      stays visible); raises `ExUnit.AssertionError` for `:error`, the message contains measured, target, limit, the hidden-event count `h` and the `label`
      (the planner regime / scenario the caller measured).

  (b) the classification of `audit.md` (section "Classification"): every test in `@must_carry_perf_tag` MUST carry `@tag :perf` on the line directly above its
  `test "..."` line AND the skip guard `@tag skip: Nebu.Test.PerfLimits.skip_unless_perf_run()` on the line directly above that, found by scanning the SOURCE TEXT of
  the file (the tags live on the test only, never on the module: the functional / static tests of the same file stay in the default run). Without the skip guard a
  :perf test of an :integration module RUNS under `--include integration` / CI (an include filter wins over an exclude).

  The helper is called through `apply/3` on purpose: with a plain remote call, the not-yet-existing module would be a compile warning (`--warnings-as-errors`)
  instead of a red test.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  @perf_limits Nebu.Test.PerfLimits
  @test_root Path.expand("../..", __DIR__)

  defp check_rows(measured, opts), do: apply(@perf_limits, :check_rows, [measured, opts])
  defp assert_rows!(measured, opts, label), do: apply(@perf_limits, :assert_rows!, [measured, opts, label])

  # the limits of the 400-hidden-events worlds: target 60, hard limit 150 (a healthy read measures ~23-35, a whole-room scan 426 / 436)
  @limits [target: 60, limit: 150]

  # ═══ (a) the contract of Nebu.Test.PerfLimits ═══════════════════════════════════════════════════════════════

  describe "Nebu.Test.PerfLimits.check_rows/2" do
    test "a healthy read (35 rows, target 60, limit 150) is :ok" do
      assert check_rows(35, @limits) == :ok
    end

    test "a read between target and limit (100 rows) is a warning that names the numbers" do
      assert {:warn, message} = check_rows(100, @limits)
      assert is_binary(message)
      for n <- ["100", "60", "150"], do: assert(message =~ n, "the warning names #{n}: #{message}")
    end

    test "a whole-room scan (426 rows for 400 hidden events) is an error that names the numbers" do
      assert {:error, message} = check_rows(426, @limits)
      assert is_binary(message)
      for n <- ["426", "60", "150"], do: assert(message =~ n, "the error names #{n}: #{message}")
      assert {:error, _} = check_rows(436, @limits)
    end

    test "the boundaries: target itself is :ok, limit itself is a warning, limit + 1 is an error" do
      assert check_rows(60, @limits) == :ok
      assert {:warn, _} = check_rows(61, @limits)
      assert {:warn, _} = check_rows(150, @limits)
      assert {:error, _} = check_rows(151, @limits)
      assert check_rows(0, @limits) == :ok
    end
  end

  describe "Nebu.Test.PerfLimits.assert_rows!/3" do
    test "raises ExUnit.AssertionError above the limit, the message has measured, target, limit, the hidden-event count and the label" do
      error =
        assert_raise ExUnit.AssertionError, fn ->
          assert_rows!(426, [target: 60, limit: 150, hidden: 400], "fresh statistics, force_custom_plan")
        end

      for needle <- ["426", "60", "150", "400", "fresh statistics, force_custom_plan"] do
        assert error.message =~ needle, "the failure message names #{needle}: #{error.message}"
      end
    end

    test "a healthy read returns :ok and prints nothing" do
      output = capture_io(fn -> assert assert_rows!(35, [target: 60, limit: 150, hidden: 400], "regime") == :ok end)
      assert output == ""
    end

    test "a read between target and limit passes (:ok) and prints the warning with the numbers, so the margin stays visible" do
      output = capture_io(fn -> assert assert_rows!(100, [target: 60, limit: 150, hidden: 400], "regime X") == :ok end)
      assert output =~ "100" and output =~ "60" and output =~ "150", "printed: #{inspect(output)}"
    end
  end

  # ═══ (b) the P tests of audit.md carry @tag :perf ═══════════════════════════════════════════════════════════

  # {file relative to server/test, a substring of the test name (unique in the file, and not interpolating)}: the P (planner / measured rows) tests of audit.md
  @must_carry_perf_tag [
    # nebu/matrix/room/sync_rejoin_range_scan_bound_db_test.exs (D7 (1) the row probe)
    {"nebu/matrix/room/sync_rejoin_range_scan_bound_db_test.exs", "N = 600 hidden events read at most 300 rows, as N = 20 does"},
    {"nebu/matrix/room/sync_rejoin_range_scan_bound_db_test.exs", "guard: the plain range read touches at least N rows"},
    {"nebu/matrix/room/sync_rejoin_range_scan_bound_db_test.exs", "plan shape: without the timestamp index the position index serves at most TWO scans"},
    {"nebu/matrix/room/sync_rejoin_range_scan_bound_db_test.exs", "plan shape: the OFFSET 0 fence keeps the floor probe"},
    {"nebu/matrix/room/sync_rejoin_range_scan_bound_db_test.exs", "the probe is deterministic: the same call twice counts the same rows"},
    {"nebu/matrix/room/sync_rejoin_range_scan_bound_db_test.exs", "many NEW visible events: the walk stops after limit + 1 rows"},
    {"nebu/matrix/room/sync_rejoin_range_scan_bound_db_test.exs", "the time floor keeps the walk off the delivered history"},
    # the generated pair (:deleted / :unstamped): the name interpolates `variant`, so the unique prefix up to the parenthesis
    {"nebu/matrix/room/sync_rejoin_range_scan_bound_db_test.exs", "an empty floor window ("},
    {"nebu/matrix/room/sync_rejoin_range_scan_bound_db_test.exs", "an empty floor window above a hidden stretch: 70 and 600 hidden events"},
    # nebu/matrix/room/history_visibility_db_test.exs (AC10 (b)(c))
    {"nebu/matrix/room/history_visibility_db_test.exs", "(b)(c) EXPLAIN of the real page statement"},
    {"nebu/matrix/room/history_visibility_db_test.exs", "(b) EXPLAIN of the single-event and the search statements"},
    # nebu/matrix/sync_rejoin_range_scan_bound_http_test.exs (scenarios 1, 2 / D6, 4)
    {"nebu/matrix/sync_rejoin_range_scan_bound_http_test.exs", "the read of the re-joined room reads at most 150 rows"},
    {"nebu/matrix/sync_rejoin_range_scan_bound_http_test.exs", "the replay's room read reads at most 150 rows"},
    {"nebu/matrix/sync_rejoin_range_scan_bound_http_test.exs", "cursor = join, leave and re-join without a sync: the room read reads at most 150 rows"},
    # nebu/matrix/room/sync_rejoin_floor_bound_db_test.exs
    {"nebu/matrix/room/sync_rejoin_floor_bound_db_test.exs", "the floor reads at most 64 rows with stale statistics"},
    # nebu/matrix/room/membership_partition_db_test.exs (D2)
    {"nebu/matrix/room/membership_partition_db_test.exs", "with sequential scans disabled no Seq Scan survives in any of the four reads"},
    # nebu/matrix/room/state_predecessors_db_test.exs (AC1 (h))
    {"nebu/matrix/room/state_predecessors_db_test.exs", "the statement for 300 slots has no Seq Scan on events even with enable_seqscan off"},
    # nebu/matrix/history_visibility_security_cycle1_test.exs
    {"nebu/matrix/history_visibility_security_cycle1_test.exs", "page, since, single event and search stay far below the 2 s timeout"},
    {"nebu/matrix/history_visibility_security_cycle1_test.exs", "EXPLAIN ANALYZE of an empty delta"}
  ]

  @perf_tag_line "@tag :perf"
  @skip_guard_line "@tag skip: Nebu.Test.PerfLimits.skip_unless_perf_run()"

  # `:ok` | `{:error, reason}`: the test line is found by substring (exactly one `test "` line must match); the line directly above it must be `@tag :perf` and the line
  # directly above that the skip guard `@tag skip: Nebu.Test.PerfLimits.skip_unless_perf_run()` (the two tag lines in that order, nothing between them or the test)
  defp perf_tag_status(file, name_part) do
    lines = @test_root |> Path.join(file) |> File.read!() |> String.split("\n")

    matches =
      for {line, index} <- Enum.with_index(lines),
          String.starts_with?(String.trim_leading(line), ~s(test ")),
          String.contains?(line, name_part),
          do: index

    case matches do
      [index] ->
        above = lines |> Enum.at(index - 1, "") |> String.trim()
        above2 = lines |> Enum.at(index - 2, "") |> String.trim()

        cond do
          above != @perf_tag_line ->
            {:error, "the line above `test \"...#{name_part}...\"` is #{inspect(above)}, not `#{@perf_tag_line}`"}

          above2 != @skip_guard_line ->
            {:error, "the line above `#{@perf_tag_line}` of `test \"...#{name_part}...\"` is #{inspect(above2)}, not the skip guard `#{@skip_guard_line}`"}

          true ->
            :ok
        end

      [] ->
        {:error, "no `test \"...\"` line containing #{inspect(name_part)} in #{file}"}

      many ->
        {:error, "#{length(many)} `test \"...\"` lines contain #{inspect(name_part)} in #{file}: the substring must be unique"}
    end
  end

  describe "the P tests of audit.md carry the skip guard and `@tag :perf` directly above their test line" do
    for {{file, name_part}, n} <- Enum.with_index(@must_carry_perf_tag, 1) do
      test "#{n}. #{file}: #{name_part}" do
        assert perf_tag_status(unquote(file), unquote(name_part)) == :ok
      end
    end

    test "the list names every file of the audit (7 files) and 19 tests" do
      files = @must_carry_perf_tag |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
      assert length(files) == 7
      assert length(@must_carry_perf_tag) == 19
    end
  end
end
