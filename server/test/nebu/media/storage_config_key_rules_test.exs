defmodule Nebu.Media.StorageConfigKeyRulesTest do
  @moduledoc """
  The credential rules of `Nebu.Media.StorageConfig` on the save path and in Test Connection (story
  `media-storage-uses-admin-config`, rewritten for `media-storage-consumes-secrets`; the controller side is
  `Nebu.Admin.MediaSettingsFreshSaveTest` and `Nebu.Admin.MediaSettingsSecretsStatusTest`).

  * `upsert/2` accepts no credential: `{:error, :use_secrets_module}` (nothing written or audited); the rule that a changed
    endpoint needs both keys is gone (credentials are bound to the target by the target change time instead).
  * Test Connection attaches the credentials of the STORED target (Nebu.Secrets, bound to it) to a candidate that IS the
    stored target and to no other one (`{:error, :target_credentials_required}`, the test function is never called). The
    stored target's unusable credentials answer `:storage_credentials_missing`.
  * The save-time target check compares with a strict, fresh read of the row that is being written, never with the cached
    snapshot: a stale cache can neither miss a target change nor invent one; when the row cannot be read a save that
    touches the target fails closed with `{:error, :storage_config_unavailable}` and the writer is not called.
  """
  use ExUnit.Case, async: false

  Code.require_file("storage_admin_target_support.exs", __DIR__)
  Code.require_file("storage_secrets_support.exs", __DIR__)

  alias Nebu.Media.StorageAdminTargetSupport, as: T
  alias Nebu.Media.StorageConfig
  alias Nebu.Media.StorageSecretsSupport, as: SS

  defmodule FakeAuditRepo do
    @moduledoc "In-process fake for Nebu.Repo used by AuditWriter: reports every insert to the test process."
    def transaction(fun) when is_function(fun, 0), do: {:ok, fun.()}

    def insert(struct, _opts \\ []) do
      if pid = Application.get_env(:compliance, :__test_key_rules_pid__), do: send(pid, {:audit_insert, struct})
      {:ok, struct}
    end

    def insert!(struct, opts \\ []), do: elem(insert(struct, opts), 1)
  end

  @env_endpoint "93.184.216.34:9000"
  @other_endpoint "93.184.216.35:9000"

  setup do
    T.isolate!()
    test_pid = self()
    T.put_env_scoped(:compliance, :repo, FakeAuditRepo)
    T.put_env_scoped(:compliance, :__test_key_rules_pid__, test_pid)

    T.put_env_scoped(:nebu_http, :media_storage_config_writer, fn columns, _set_at ->
      send(test_pid, {:written, columns})
      :ok
    end)

    T.put_env_scoped(:nebu_http, :media_storage_test_connection_fun, fn candidate ->
      send(test_pid, {:tested, candidate})
      :ok
    end)

    T.install_env(%{"NEBU_MEDIA_STORAGE_ENDPOINT" => @env_endpoint, "NEBU_MEDIA_STORAGE_USE_SSL" => "false"})
    :ok
  end

  defp row(extra), do: T.saved_row(Map.merge(%{use_ssl: false, bucket: "stored-bucket", region: "r"}, extra))

  defp candidate(endpoint, extra \\ %{}) do
    Map.merge(%{endpoint: endpoint, bucket: "b", region: "r", use_ssl: false}, extra)
  end

  defp assert_nothing_persisted do
    refute_received {:written, _}
    refute_received {:audit_insert, _}
  end

  describe "upsert: no credential is ever saved" do
    setup do
      T.install_row(row(%{endpoint: @env_endpoint}))
      :ok
    end

    test "one or both keys (also blank or nil), with or without a changed endpoint: {:error, :use_secrets_module}, nothing written or audited" do
      for keys <- [%{access_key: "NEWAKID0801"}, %{secret_key: "new-secret-0801"}, %{access_key: "NEWAKID0801", secret_key: ""}, %{access_key: "", secret_key: nil}] do
        assert {:error, :use_secrets_module} = StorageConfig.upsert(Map.put(keys, :bucket, "renamed-bucket")), inspect(keys)
        assert {:error, :use_secrets_module} = StorageConfig.upsert(Map.put(keys, :endpoint, @other_endpoint)), inspect(keys)
      end

      assert_nothing_persisted()
    end

    test "a changed endpoint without any key is saved (no :secret_required) and records the target change" do
      assert :ok = StorageConfig.upsert(%{endpoint: @other_endpoint})
      assert_received {:written, %{"endpoint" => @other_endpoint, "target_changed_at" => %DateTime{}}}
    end
  end

  describe "Test Connection: the credentials of the stored target, and only for the stored target" do
    test "another endpoint than the stored one: :target_credentials_required, the test function is never called" do
      SS.env_secrets!(%{akid: "ENVAKIDKEYRULES0801", secret: "env-secret-keyrules-0801"})
      T.install_row(row(%{endpoint: @env_endpoint}))
      assert {:error, :target_credentials_required} = StorageConfig.test_connection(candidate(@other_endpoint))
      refute_received {:tested, _}
    end

    test "the stored target is another one than the environment's, only ENV credentials set: :storage_credentials_missing, no request" do
      SS.env_secrets!(%{akid: "ENVAKIDKEYRULES0801", secret: "env-secret-keyrules-0801"})
      T.install_row(row(%{endpoint: @other_endpoint}))
      assert {:error, :storage_credentials_missing} = StorageConfig.test_connection(candidate(@other_endpoint))
      refute_received {:tested, _}
    end

    test "an undecryptable stored version: :storage_credentials_unreadable" do
      T.install_row(row(%{endpoint: @other_endpoint}))
      SS.chain!([SS.fake_db_store()])

      SS.fake_db!(%{
        SS.akid_name() => SS.db_version(1, :undecryptable, SS.at(-1)),
        SS.secret_name() => SS.db_version(1, "stored-secret-0801", SS.at(-1))
      })

      assert {:error, :storage_credentials_unreadable} = StorageConfig.test_connection(candidate(@other_endpoint))
      refute_received {:tested, _}
    end

    test "a half stored pair: :storage_credentials_missing" do
      T.install_row(row(%{endpoint: @other_endpoint}))
      SS.chain!([SS.fake_db_store()])
      SS.fake_db!(%{SS.akid_name() => SS.db_version(1, "STOREDAKID0801", SS.at(-1))})
      assert {:error, :storage_credentials_missing} = StorageConfig.test_connection(candidate(@other_endpoint))
      refute_received {:tested, _}
    end

    test "the row's endpoint equals the environment's own target: the environment credentials are used" do
      SS.env_secrets!(%{akid: "ENVAKIDKEYRULES0801", secret: "env-secret-keyrules-0801"})
      T.install_row(row(%{endpoint: @env_endpoint}))
      assert :ok = StorageConfig.test_connection(candidate(@env_endpoint))
      assert_received {:tested, tested}
      assert SS.plain(tested.access_key) == "ENVAKIDKEYRULES0801"
      assert SS.plain(tested.secret_key) == "env-secret-keyrules-0801"
    end

    test "no row at all, the environment's endpoint: the environment credentials (unchanged)" do
      SS.env_secrets!(%{akid: "ENVAKIDKEYRULES0801", secret: "env-secret-keyrules-0801"})
      T.install_row(nil)
      assert :ok = StorageConfig.test_connection(candidate(@env_endpoint))
      assert_received {:tested, tested}
      assert SS.plain(tested.access_key) == "ENVAKIDKEYRULES0801"
    end

    test "database credentials of the stored target are used" do
      T.install_row(row(%{endpoint: @other_endpoint}))
      SS.db_credentials!("STOREDAKID0801", "stored-secret-0801")
      assert :ok = StorageConfig.test_connection(candidate(@other_endpoint))
      assert_received {:tested, tested}
      assert SS.plain(tested.access_key) == "STOREDAKID0801"
      assert SS.plain(tested.secret_key) == "stored-secret-0801"
    end

    test "typed keys in the candidate are dropped: the form carries none, the stored credentials are used" do
      T.install_row(row(%{endpoint: @other_endpoint}))
      SS.db_credentials!("STOREDAKID0801", "stored-secret-0801")
      assert :ok = StorageConfig.test_connection(candidate(@other_endpoint, %{access_key: "TYPEDAKID0801", secret_key: "typed-secret-0801"}))
      assert_received {:tested, tested}
      assert SS.plain(tested.access_key) == "STOREDAKID0801"
    end
  end

  describe "the save-time target check reads the row being written, strictly and fresh" do
    defp start_loader(initial) do
      {:ok, agent} = Agent.start_link(fn -> initial end)

      T.put_env_scoped(:nebu_http, :media_storage_config_loader, fn ->
        case Agent.get(agent, & &1) do
          {:ok, row} -> row
          :error_tuple -> {:error, :db_down}
          :raise -> raise "db down"
        end
      end)

      agent
    end

    defp start_cache do
      case StorageConfig.start_link() do
        {:ok, pid} -> pid
        {:error, {:already_started, pid}} -> pid
      end
    end

    defp stored_row(endpoint), do: row(%{endpoint: endpoint})

    test "the cache says A, the database row says B: a save of A is a target change (B -> A) and records it" do
      agent = start_loader({:ok, stored_row(@env_endpoint)})
      start_cache()
      assert StorageConfig.get().endpoint == @env_endpoint

      Agent.update(agent, fn _ -> {:ok, stored_row(@other_endpoint)} end)
      assert StorageConfig.get().endpoint == @env_endpoint, "the cache is stale on purpose"

      assert :ok = StorageConfig.upsert(%{endpoint: @env_endpoint})
      assert_received {:written, %{"target_changed_at" => %DateTime{}}}
    end

    test "the cache says B, the database row says A: a save of A (unchanged) records no target change" do
      agent = start_loader({:ok, stored_row(@other_endpoint)})
      start_cache()
      Agent.update(agent, fn _ -> {:ok, stored_row(@env_endpoint)} end)

      assert :ok = StorageConfig.upsert(%{endpoint: @env_endpoint, bucket: "renamed-bucket"})
      assert_received {:written, columns}
      refute Map.has_key?(columns, "target_changed_at")
    end

    for mode <- [:error_tuple, :raise] do
      test "the row cannot be read (loader #{mode}) although the cache is healthy: an endpoint / use_ssl save fails closed" do
        agent = start_loader({:ok, stored_row(@env_endpoint)})
        start_cache()
        Agent.update(agent, fn _ -> unquote(mode) end)

        assert {:error, :storage_config_unavailable} = StorageConfig.upsert(%{endpoint: @env_endpoint})
        assert {:error, :storage_config_unavailable} = StorageConfig.upsert(%{use_ssl: true})
        assert_nothing_persisted()
      end
    end

    test "no cache at all and an unreadable row: the same" do
      start_loader(:error_tuple)
      assert {:error, :storage_config_unavailable} = StorageConfig.upsert(%{endpoint: @env_endpoint})
      assert_nothing_persisted()
    end
  end
end
