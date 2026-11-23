defmodule Nebu.Secrets.CacheTest do
  @moduledoc """
  RED-phase ATDD tests for story `secrets-foundation` (epic `secrets-module`, ADR-033 §5).

  Covers the DB-free half of AC9 (cache + cluster) and the supervision requirement:

    * `Nebu.Secrets.Cache` is a genuinely supervised, unconditionally started GenServer (same
      placement rule as `Nebu.Media.Config` / `Nebu.Media.StorageConfig`); a crash repopulates.
    * ETS table `:nebu_secrets_cache`: named, `:protected`, `read_concurrency: true`.
    * It joins the `:pg` group `"nebu_secrets"` and handles the `{:invalidate_secrets}` broadcast.
    * The cache holds raw store results only - for the ENV store the parsed
      name -> variable-name mapping, NEVER a value, a file content or a fingerprint - so even a
      process reading the (VM-globally readable) table sees no plaintext.
    * `Nebu.Secrets` keeps working when the table is absent (direct snapshot load), best-effort
      checked by killing the cache while fetching.

  The DB store's cache content (ciphertext of ACTIVE versions only) and the cluster-wide
  invalidation on `put`/`revoke` are in `secrets_precedence_integration_test.exs` and
  `secrets_put_revoke_integration_test.exs`.

  `Nebu.Application` starts in unit runs, so the supervised cache is already running here.
  """

  use ExUnit.Case, async: false

  import Nebu.Secrets.TestSupport

  alias Nebu.Secrets
  alias Nebu.Secrets.Cache

  @table :nebu_secrets_cache
  @name "test.alpha.plain_key"
  @var "SECRETS_VAL_TEST_ALPHA_PLAIN_KEY"

  setup do
    isolate!()
    :ok
  end

  defp dump, do: :ets.tab2list(@table)

  defp wait_for_new_pid(old, tries \\ 100) do
    case Process.whereis(Cache) do
      pid when is_pid(pid) and pid != old ->
        # init/1 (table + :pg join) may still be running right after the registration shows
        # the new pid: a synchronous call returns only once it has finished (restart race).
        _ = :sys.get_state(pid)
        pid

      _ when tries > 0 ->
        Process.sleep(20)
        wait_for_new_pid(old, tries - 1)

      _ ->
        flunk("Nebu.Secrets.Cache was not restarted by its supervisor")
    end
  end

  describe "AC9: supervision" do
    test "Nebu.Secrets.Cache is registered and alive" do
      pid = Process.whereis(Cache)
      assert is_pid(pid)
      assert Process.alive?(pid)
    end

    test "it runs under a supervisor (has a supervisor ancestor)" do
      pid = Process.whereis(Cache)
      {:dictionary, dict} = Process.info(pid, :dictionary)
      ancestors = Keyword.get(dict, :"$ancestors", [])
      assert ancestors != [], "Nebu.Secrets.Cache must be started by a supervisor, not bare"
    end

    test "a crash is repopulated by the supervisor (new pid, table recreated)" do
      old = Process.whereis(Cache)
      ref = Process.monitor(old)
      Process.exit(old, :kill)
      assert_receive {:DOWN, ^ref, :process, ^old, _}, 2_000

      new = wait_for_new_pid(old)
      assert Process.alive?(new)
      assert :ets.whereis(@table) != :undefined
      assert new in :pg.get_members("nebu_secrets")
    end

    test "fetch/1 keeps working while the cache is restarting (table absent -> direct snapshot load)" do
      value = unique_value("ac9-restart")
      set_env!(%{@var => value})

      old = Process.whereis(Cache)
      Process.exit(old, :kill)

      results =
        for _ <- 1..200 do
          Secrets.fetch(@name)
        end

      assert Enum.all?(results, &match?({:ok, _}, &1))
      assert Enum.all?(results, fn {:ok, s} -> Nebu.Secrets.Secret.expose(s) == value end)

      wait_for_new_pid(old)
    end
  end

  describe "cycle 1: generation is monotonic across restarts" do
    test "a snapshot loaded before a crash is rejected by the restarted cache" do
      [{:__generation__, old_generation}] = :ets.lookup(@table, :__generation__)
      old = Process.whereis(Cache)
      ref = Process.monitor(old)
      Process.exit(old, :kill)
      assert_receive {:DOWN, ^ref, :process, ^old, _}, 2_000
      new = wait_for_new_pid(old)

      [{:__generation__, new_generation}] = :ets.lookup(@table, :__generation__)
      assert new_generation > old_generation

      assert :ok = GenServer.call(new, {:put, :stale_store_for_test, old_generation, %{"stale" => "row"}})
      assert :ets.lookup(@table, :stale_store_for_test) == []

      # ...while a snapshot carrying the CURRENT generation is accepted
      assert :ok = GenServer.call(new, {:put, :fresh_store_for_test, new_generation, %{"fresh" => "row"}})
      assert [{:fresh_store_for_test, _}] = :ets.lookup(@table, :fresh_store_for_test)
    end

    test "an invalidation bumps the generation" do
      [{:__generation__, before}] = :ets.lookup(@table, :__generation__)
      send(Process.whereis(Cache), {:invalidate_secrets})
      _ = :sys.get_state(Process.whereis(Cache))
      [{:__generation__, after_}] = :ets.lookup(@table, :__generation__)
      assert after_ > before
    end
  end

  describe "AC9: ETS table" do
    test "is named, protected and read_concurrency" do
      assert :ets.whereis(@table) != :undefined
      info = :ets.info(@table)
      assert info[:named_table] == true
      assert info[:protection] == :protected
      assert info[:read_concurrency] == true
    end

    test "is owned by the cache process" do
      assert :ets.info(@table, :owner) == Process.whereis(Cache)
    end

    test "other processes cannot write to it (protected)" do
      assert :ets.whereis(@table) != :undefined
      assert_raise ArgumentError, fn -> :ets.insert(@table, {:intruder, "x"}) end
    end
  end

  describe "AC9: :pg group and invalidation message" do
    test "the cache is a member of the :pg group \"nebu_secrets\"" do
      assert Process.whereis(Cache) in :pg.get_members("nebu_secrets")
    end

    test "{:invalidate_secrets} is handled without crashing and clears stale data" do
      pid = Process.whereis(Cache)
      set_env!(%{@var => "first-value-ac9"})
      assert {:ok, _} = Secrets.fetch(@name)

      # change the source behind the cache's back, then invalidate
      Application.put_env(:nebu, :secrets_env_reader, fn -> %{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY_FILE" => "/run/secrets/c"} end)
      set_files!(%{"/run/secrets/c" => {:ok, "second-value-ac9\n"}})

      send(pid, {:invalidate_secrets})
      _ = :sys.get_state(pid)

      assert Process.whereis(Cache) == pid
      assert {:ok, secret} = Secrets.fetch(@name)
      assert Nebu.Secrets.Secret.expose(secret) == "second-value-ac9"
    end

    test "unknown messages are ignored" do
      pid = Process.whereis(Cache)
      send(pid, :some_unrelated_message)
      send(pid, {:unexpected, 1, 2})
      _ = :sys.get_state(pid)
      assert Process.whereis(Cache) == pid
    end
  end

  describe "AC9: the cache never holds plaintext" do
    test "after fetch/status of an ENV secret the table holds no value, fingerprint or file content" do
      value = unique_value("ac9-env-plain")
      set_env!(%{@var => value})

      assert {:ok, _} = Secrets.fetch(@name)
      fp = Secrets.status(@name).fingerprint

      refute contains?(dump(), value)
      refute contains?(dump(), fp)
    end

    test "for a _FILE secret neither the file content nor its fingerprint is cached" do
      content = unique_value("ac9-file-content")
      set_env!(%{@var <> "_FILE" => "/run/secrets/cache"})
      set_files!(%{"/run/secrets/cache" => {:ok, content <> "\n"}})

      assert {:ok, secret} = Secrets.fetch(@name)
      assert Nebu.Secrets.Secret.expose(secret) == content
      fp = Secrets.status(@name).fingerprint

      refute contains?(dump(), content)
      refute contains?(dump(), fp)
    end

    test "the ENV store caches the name -> variable-name mapping" do
      set_env!(%{@var => unique_value("ac9-mapping")})
      assert {:ok, _} = Secrets.fetch(@name)

      cached = dump()
      assert contains?(cached, @name) or contains?(cached, @var),
             "the cache should hold the parsed name -> variable mapping for the ENV store"
    end

    test "list/0 (all statuses) caches no plaintext either" do
      values = for n <- 1..3, do: unique_value("ac9-list-#{n}")

      set_env!(%{
        "SECRETS_VAL_TEST_ALPHA_PLAIN_KEY" => Enum.at(values, 0),
        "SECRETS_VAL_TEST_BETA_SMALL" => Enum.at(values, 1),
        "SECRETS_VAL_TEST_ALPHA_HYPHEN_KEY" => Enum.at(values, 2)
      })

      _ = Secrets.list()

      for v <- values do
        refute contains?(dump(), v)
        refute contains?(dump(), fingerprint(v))
      end
    end
  end
end
