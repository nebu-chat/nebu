defmodule Nebu.TestHygiene.RateLimitIsolationHelperTest do
  @moduledoc """
  Bugfix `test-flake-hardening`, items 3 / 4 / 9 (RoomTagsTest /sync 429, RateLimitTakeAllTest, MembershipWriteLimitsCycle1HttpTest and the
  room_keys / to_device / power_levels / event_size / membership limits / create_room family): the COMMON shared state is the node-global
  rate limiter, i.e. the ETS table `:nebu_http_rate_limit_buckets` and the application / OS environment that steers it.

  ROOT CAUSE (see atdd-rootcauses.md): the suites freeze the limiter clock with a constant (`fn -> 1_000_000 end`, `fn -> 5_000_000 end`)
  and every request stamps the bucket row it touched with that constant (`{key, tokens, last_ms}`). `System.monotonic_time(:millisecond)`
  (the clock of the limiter once the seam is removed) is an arbitrary, usually hugely NEGATIVE value, so such a row lies in the FUTURE of
  the real clock: the refill `max(0, now - last) * rate` is 0 and the bucket NEVER refills again. The only thing that heals it is somebody
  emptying the table. `T.reset_rate_limits/0` + `T.restore_rate_limits/0` do empty it, but every suite that wires the seams itself
  (`room_tags_test.exs`, `room_account_data_hardening_test.exs`, `matrix_mutual_rooms_test.exs`, `url_preview_test.exs`, ...) restores only
  the two application keys and leaves its rows behind. The next in-process test that goes through an IP keyed tier (`/sync`, `/login`:
  one shared bucket `"127.0.0.1"` for every `Plug.Test` conn) finds a bucket that only ever drains: after `burst` requests every test gets
  429 M_LIMIT_EXCEEDED, ten tests in a row, while the same tests pass alone (fresh table).

  The fix the dev is asked for is a SHARED helper (not 15 local patches): `Nebu.OAuth.TestSupport.isolate_rate_limits!/0`, to be called
  first in a `setup`. Its contract is pinned here:

    * on entry the bucket table is EMPTY (rows left by a suite that does not clean up are gone);
    * it snapshots and, in `on_exit`, restores EXACTLY: `:nebu_http` `:rate_limit_disabled`, `:rate_limit_clock_fn`, every
      `:rate_limit_*_per_min` / `:rate_limit_*_burst` tier key, `:rate_limit_sweep_interval_ms`, and the OS variable
      `NEBU_RATE_LIMIT_DISABLED`, whatever the test did to them in between (also by direct `Application.put_env`);
    * on exit the bucket table is EMPTY again (a frozen-clock row never outlives its test).

  The limiter itself is not under test, so no lib change is needed or wanted.
  """
  use ExUnit.Case, async: false

  alias Nebu.OAuth.TestSupport, as: T
  alias Nebu.Web.Plugs.RateLimit

  @table :nebu_http_rate_limit_buckets
  @os_env "NEBU_RATE_LIMIT_DISABLED"
  # `RateLimit.ensure_table/0` creates the named table LAZILY and the creating process owns it. Whoever deletes the table (the sweeper
  # test) makes the next take/insert create it in a TEST process, and that table dies with the test process BEFORE `on_exit` runs (on_exit
  # runs in a separate process). So the table is dropped here, deterministically, and re-created by the test process: every test of this
  # module runs in the worst case (table owned by the test process, absent in its on_exit). Every cleanup below must therefore tolerate an
  # absent table (`drop/1`, `rows/1`); the helper under test must as well.
  #
  # The node-global table must not stay absent for the modules that run after this one (the boot-time owner of application.ex is lost
  # as soon as the table is deleted below): `setup_all` registers an `on_exit` that runs once after the LAST test of this module and
  # hands the table to a process that outlives every test (`ensure_long_lived_owner/0`).
  setup_all do
    on_exit(&ensure_long_lived_owner/0)
    :ok
  end

  setup do
    Nebu.Test.Ets.delete_if_present(@table)
    RateLimit.init_table()
    assert :ets.info(@table, :owner) == self(), "the test process must own the bucket table (reproduces the full-run order)"
    :ok
  end

  # cleanup / lookup that survive an absent bucket table (the owner, a test process, is already gone when on_exit runs)
  defp drop(key) do
    if :ets.whereis(@table) != :undefined, do: :ets.delete(@table, key)
    :ok
  rescue
    ArgumentError -> :ok
  end

  # no rescue: a lookup that races a vanishing table must fail an assertion, not turn into a passing `== []`
  defp rows(key) do
    if :ets.whereis(@table) != :undefined, do: :ets.lookup(@table, key), else: []
  end

  # A process that creates the named table and lives until told to stop (`stop_owner/1`), i.e. a long-lived owner like the boot-time one.
  defp start_owner do
    parent = self()

    pid =
      spawn(fn ->
        RateLimit.init_table()
        send(parent, {:owner_ready, self()})

        receive do
          :stop -> :ok
        end
      end)

    receive do
      {:owner_ready, ^pid} -> pid
    after
      5_000 -> raise "table owner did not start"
    end
  end

  # stops the owner and waits until it (and with it its table) is gone, so the next `setup` never races a dying table
  defp stop_owner(pid) do
    ref = Process.monitor(pid)
    send(pid, :stop)

    receive do
      {:DOWN, ^ref, :process, ^pid, _} -> :ok
    after
      5_000 -> raise "table owner did not stop"
    end
  end

  # restores the long-lived owner for later modules, unless some long-lived process already owns the table
  defp ensure_long_lived_owner do
    case :ets.whereis(@table) do
      :undefined ->
        # never stopped: this is the owner the rest of the run (and the next modules) rely on
        _owner = start_owner()
        :ok

      _ref ->
        :ok
    end
  end

  # called through apply/3: a missing helper fails the TEST (right reason), it never aborts the compile under --warnings-as-errors
  defp isolate!, do: apply(T, :isolate_rate_limits!, [])

  # EVERY :rate_limit_* key of the :nebu_http env (discovered, not a fixed list: a helper with a hard-coded key list must not pass)
  defp snapshot do
    env =
      :nebu_http
      |> Application.get_all_env()
      |> Enum.filter(fn {key, _} -> String.starts_with?(Atom.to_string(key), "rate_limit_") end)
      |> Map.new()

    %{env: env, os: System.get_env(@os_env)}
  end

  defp restore!(%{env: env, os: os}) do
    for {key, _} <- snapshot().env, not Map.has_key?(env, key), do: Application.delete_env(:nebu_http, key)
    for {key, value} <- env, do: Application.put_env(:nebu_http, key, value)

    if os, do: System.put_env(@os_env, os), else: System.delete_env(@os_env)
  end

  # a time that lies in the future of the real clock, like the constants of the suites do
  defp future, do: System.monotonic_time(:millisecond) + 3_600_000

  test "PREMISE (documents the root cause, green): a bucket stamped by a frozen clock never refills under the real clock" do
    prior = snapshot()
    key = {:hygiene_premise, System.unique_integer([:positive])}

    on_exit(fn ->
      restore!(prior)
      drop(key)
    end)

    System.delete_env(@os_env)
    Application.delete_env(:nebu_http, :rate_limit_disabled)
    frozen = future()
    Application.put_env(:nebu_http, :rate_limit_clock_fn, fn -> frozen end)

    for _ <- 1..3, do: assert(RateLimit.take(key, 60, 3) == :ok)
    assert {:deny, _} = RateLimit.take(key, 60, 3), "burst 3 is used up"

    # the seam is removed again (what every suite does in its on_exit): the REAL clock reads, the row lies in its future
    Application.delete_env(:nebu_http, :rate_limit_clock_fn)
    assert System.monotonic_time(:millisecond) < frozen

    assert {:deny, _} = RateLimit.take(key, 60, 3),
           "a row stamped in the future of the real clock does not refill: only emptying the table heals it"
  end

  test "on entry the helper empties the bucket table: a row a frozen-clock suite left behind is gone" do
    stale = "127.0.0.1"
    on_exit(fn -> drop(stale) end)

    :ets.insert(@table, {stale, 0.0, future()})
    isolate!()

    assert rows(stale) == [], "the drained, never refilling IP bucket of a previous suite must not reach the next test"
  end

  test "on exit the helper puts every limiter seam back exactly as found and leaves the bucket table empty, whatever the test did" do
    before = snapshot()
    leak_key = {:hygiene_leak, System.unique_integer([:positive])}
    tier = :"rate_limit_zz_#{System.unique_integer([:positive])}"

    # A LONG-LIVED process owns the table in this test (like the boot-time owner), so it still exists when the on_exit of the helper
    # under test and the check below run: the row checks are real. Without it the owner (the test process) is gone by then and the
    # checks would be vacuous (removing `clear_buckets()` from the helper's on_exit would stay green).
    :ets.delete(@table)
    owner = start_owner()

    # registered FIRST, so it runs LAST (on_exit is LIFO): it sees the state after the cleanup of the helper under test.
    # The seams are restored in `after` even when an assertion fails, so a red helper can not poison the rest of the run.
    on_exit(fn ->
      try do
        assert snapshot() == before, "a limiter seam leaked out of the test (application env / OS env)"
        assert :ets.whereis(@table) != :undefined, "the table must still exist (long-lived owner): the row checks below are not vacuous"
        assert rows(leak_key) == [], "a bucket row leaked out of the test"
        assert rows("127.0.0.1") == [], "the shared IP bucket leaked out of the test"
      after
        restore!(before)
        drop(leak_key)
        drop("127.0.0.1")
        stop_owner(owner)
      end
    end)

    isolate!()

    # what the suites do to the seams in a test body, directly and without any cleanup of their own
    Application.put_env(:nebu_http, :rate_limit_clock_fn, fn -> 5_000_000 end)
    Application.put_env(:nebu_http, :rate_limit_disabled, true)
    Application.put_env(:nebu_http, :rate_limit_moderation_per_min, 1)
    Application.put_env(:nebu_http, :rate_limit_moderation_burst, 2)
    Application.put_env(:nebu_http, :rate_limit_sweep_interval_ms, 5)
    # tier keys the helper can not know in advance: a fixed key list would leak this one
    Application.put_env(:nebu_http, tier, 7)
    System.put_env(@os_env, "false")
    :ets.insert(@table, {leak_key, 0.0, 5_000_000})
    :ets.insert(@table, {"127.0.0.1", 0.0, 5_000_000})
  end

  test "the helper is safe with an ABSENT bucket table, on entry and in its on_exit (the owner of the lazily created table is gone)" do
    before = snapshot()
    on_exit(fn -> restore!(before) end)

    :ets.delete(@table)
    assert :ets.whereis(@table) == :undefined

    # entry: delete_all_objects on an absent table must not raise; its own on_exit then runs against the table that no longer exists
    # (this test process owned it and has exited) and a raise there fails THIS test
    assert isolate!() == :ok
    assert :ets.whereis(@table) == :undefined, "the helper must not create the table as a side effect"
  end

  test "the helper is safe with a bucket table owned by the calling test process (it dies before the helper's on_exit runs)" do
    before = snapshot()
    on_exit(fn -> restore!(before) end)

    assert :ets.info(@table, :owner) == self()
    :ets.insert(@table, {"127.0.0.1", 0.0, future()})

    assert isolate!() == :ok
    assert :ets.lookup(@table, "127.0.0.1") == []
  end
end
