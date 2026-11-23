defmodule Nebu.TestHygiene.StatePredecessorsPlanMatcherTest do
  @moduledoc """
  Bugfix `test-flake-hardening`, item 2: `StatePredecessorsDbTest` "AC1 (h) - EXPLAIN" (passes alone 42/42, fails in a full run).

  ROOT CAUSE (a deterministic matcher defect, not a planner flake): the test accepts an index served slot read through

      ~r/(Index (Only )?Scan( Backward)?|Bitmap Index Scan) using events_(room_state|room_id_ts)_idx/

  but PostgreSQL prints a bitmap index scan as `Bitmap Index Scan on <index>` (the word is `on`, only `Index Scan` / `Index Only Scan`
  print `using <index>`). The Bitmap alternative of the regex can therefore NEVER match. Which access path the planner takes for the
  300 slot statement depends on the table statistics the run left behind (alone: `Index Scan using events_room_state_idx`; after a
  big churn: `Bitmap Index Scan on events_room_id_ts_idx` + `Bitmap Heap Scan`, exactly the plan in
  `_bmad-output/.../oauth-modules-aad-binding/ci-final.log`), so the SAME correct statement passes or fails by the state of the table.

  This file pins the matcher against the plan lines PostgreSQL really prints. It reads the regex literal(s) that mention an events index
  out of the victim file (no DB, no planner dependence), so it stays valid however the dev restructures the assertion, as long as the
  index regex remains a `~r/.../` literal in `state_predecessors_db_test.exs`.
  """
  use ExUnit.Case, async: true

  @victim Path.expand("../matrix/room/state_predecessors_db_test.exs", __DIR__)

  # plan lines as printed by PostgreSQL 16 (copied from the failing CI plan and from the passing plan of a fresh table)
  @bitmap_room_ts """
  Nested Loop Left Join  (cost=20.76..6233.29 rows=300 width=206) (actual time=0.098..3.716 rows=300 loops=1)
    ->  Function Scan on r0  (cost=0.01..3.01 rows=300 width=136) (actual time=0.080..0.119 rows=300 loops=1)
    ->  Limit  (cost=20.74..20.75 rows=1 width=186) (actual time=0.012..0.012 rows=0 loops=300)
          ->  Bitmap Heap Scan on events e2  (cost=4.30..12.28 rows=1 width=186) (actual time=0.009..0.009 rows=0 loops=300)
                Recheck Cond: ((room_id = r0.room_id) AND (origin_server_ts <= r0.origin_server_ts))
                ->  Bitmap Index Scan on events_room_id_ts_idx  (cost=0.00..4.30 rows=2 width=0) (actual time=0.004..0.004 rows=50 loops=300)
  """

  @bitmap_room_state """
  ->  Bitmap Heap Scan on events e2  (cost=4.30..12.28 rows=1 width=186) (actual time=0.009..0.009 rows=0 loops=300)
        ->  Bitmap Index Scan on events_room_state_idx  (cost=0.00..4.30 rows=2 width=0) (actual time=0.004..0.004 rows=50 loops=300)
  """

  @index_scan """
  ->  Index Scan using events_room_state_idx on events e2  (cost=0.42..8.45 rows=1 width=186) (actual time=0.010..0.010 rows=0 loops=300)
  """

  @index_only_backward """
  ->  Index Only Scan Backward using events_room_id_ts_idx on events e2  (cost=0.42..8.45 rows=1 width=186) (actual time=0.010..0.010 rows=0 loops=300)
  """

  # every `~r/.../flags` literal of the victim that names an events index (the Seq Scan refutation does not)
  defp index_matchers do
    src = File.read!(@victim)

    matchers =
      ~r{~r/[^/\n]+/[a-z]*}
      |> Regex.scan(src)
      |> Enum.map(&hd/1)
      |> Enum.filter(&(&1 =~ "events_" and &1 =~ "_idx" and &1 =~ "Scan"))
      |> Enum.map(fn literal -> literal |> Code.eval_string() |> elem(0) end)

    assert matchers != [],
           "no `~r/.../` literal naming an events index and `Scan` found in #{@victim}: keep the index assertion of AC1 (h) a regex literal " <>
             "(or update this pin together with it)"

    matchers
  end

  defp accepted?(plan), do: Enum.any?(index_matchers(), &Regex.match?(&1, plan))

  test "AC1 (h) accepts the plan `Bitmap Index Scan on events_room_id_ts_idx` (what the planner prints after a churned table)" do
    assert accepted?(@bitmap_room_ts),
           "PostgreSQL prints `Bitmap Index Scan on <index>` (never `using`): the index assertion of AC1 (h) can not match a bitmap plan"
  end

  test "AC1 (h) accepts the plan `Bitmap Index Scan on events_room_state_idx`" do
    assert accepted?(@bitmap_room_state),
           "PostgreSQL prints `Bitmap Index Scan on <index>` (never `using`): the index assertion of AC1 (h) can not match a bitmap plan"
  end

  test "AC1 (h) still accepts `Index Scan using events_room_state_idx` (the plan of a fresh table)" do
    assert accepted?(@index_scan)
  end

  test "AC1 (h) still accepts `Index Only Scan Backward using events_room_id_ts_idx`" do
    assert accepted?(@index_only_backward)
  end
end
