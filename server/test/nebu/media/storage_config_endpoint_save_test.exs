defmodule Nebu.Media.StorageConfigEndpointSaveTest do
  @moduledoc """
  Story `media-storage-uses-admin-config`, fixes B and D at the `Nebu.Media.StorageConfig`
  level (the controller level is `Nebu.Admin.MediaSettingsStorageSaveTest`).

  ## B (reworked by `media-storage-consumes-secrets`, AC3 / AC9.1): a changed target is saved without keys

  `upsert/2` takes no credentials (`{:error, :use_secrets_module}`, see `StorageSecretsSavePathTest`), so a save that changes
  `endpoint` or `use_ssl` versus the stored / effective values is saved WITHOUT keys (the `:secret_required` rule is gone) and
  records `target_changed_at` in the same write (same `same_target?` comparison: trimmed, ASCII-downcased endpoint,
  `use_ssl == true`); the credentials from database versions created before it are then no longer used for the new target.
  An unchanged endpoint / `use_ssl`, or a save without either field, never writes it.

  ## D (code review MINOR-1/5): one endpoint parser for save, Test Connection and the operational path

  `upsert/2` and `test_connection/1` reject what the operational parser rejects: a path (`host:9000/`, `host:9000/x`), a
  bracketed IPv6 literal, port 0, port above 65535, a non-numeric port: `{:error, :invalid_endpoint}` (Test Connection
  never reaches its request function and never raises). Valid `host`, `host:9000` and an uppercase host are accepted.
  """
  use ExUnit.Case, async: false

  Code.require_file("storage_admin_target_support.exs", __DIR__)

  alias Nebu.Media.StorageAdminTargetSupport, as: T
  alias Nebu.Media.StorageConfig

  defmodule FakeAuditRepo do
    @moduledoc "In-process fake for Nebu.Repo used by AuditWriter: reports every insert to the test process."
    def transaction(fun) when is_function(fun, 0), do: {:ok, fun.()}

    def insert(struct, _opts \\ []) do
      if pid = Application.get_env(:compliance, :__test_storage_save_pid__), do: send(pid, {:audit_insert, struct})
      {:ok, struct}
    end

    def insert!(struct, opts \\ []), do: elem(insert(struct, opts), 1)
  end

  @stored_endpoint "93.184.216.34:9000"
  @other_endpoint "93.184.216.35:9000"
  @invalid_endpoints [
    "93.184.216.34:9000/",
    "93.184.216.34:9000/path",
    "[2001:db8::1]:9000",
    "93.184.216.34:0",
    "93.184.216.34:65536",
    "93.184.216.34:abc"
  ]

  setup do
    T.isolate!()
    test_pid = self()
    T.put_env_scoped(:compliance, :repo, FakeAuditRepo)
    T.put_env_scoped(:compliance, :__test_storage_save_pid__, test_pid)
    T.put_env_scoped(:nebu_http, :media_ssrf_resolver, fn _host -> {:ok, [{93, 184, 216, 34}]} end)
    T.put_env_scoped(:nebu_http, :media_storage_config_writer, fn columns, _set_at -> send(test_pid, {:written, columns}); :ok end)
    T.install_env(%{})
    :ok
  end

  defp install_stored(extra \\ %{}) do
    T.install_row(T.saved_row(Map.merge(%{endpoint: @stored_endpoint, use_ssl: false, region: "r", bucket: "stored-bucket"}, extra)))
  end

  defp assert_nothing_persisted do
    refute_received {:written, _}
    refute_received {:audit_insert, _}
  end

  describe "B - a changed endpoint or use_ssl is saved without keys and records the target change" do
    test "changed endpoint, no keys: saved, target_changed_at written, audited" do
      install_stored()
      assert :ok = StorageConfig.upsert(%{endpoint: @other_endpoint})

      assert_received {:written, columns}
      assert columns["endpoint"] == @other_endpoint
      assert %DateTime{} = columns["target_changed_at"]
      refute Map.has_key?(columns, "access_key_encrypted")
      assert_received {:audit_insert, _}
    end

    test "changed use_ssl, no keys: saved, target_changed_at written" do
      install_stored()
      assert :ok = StorageConfig.upsert(%{use_ssl: true})
      assert_received {:written, %{"use_ssl" => true, "target_changed_at" => %DateTime{}}}
    end

    test "changed endpoint together with a changed bucket: one write, target_changed_at in it" do
      install_stored()
      assert :ok = StorageConfig.upsert(%{endpoint: @other_endpoint, bucket: "other-bucket"})
      assert_received {:written, %{"bucket" => "other-bucket", "target_changed_at" => %DateTime{}}}
    end

    test "a credential in the same save: {:error, :use_secrets_module}, nothing written or audited" do
      install_stored()

      for keys <- [%{access_key: "NEWAKID0501"}, %{secret_key: "new-secret-0501"}, %{access_key: "NEWAKID0501", secret_key: "new-secret-0501"}, %{access_key: nil, secret_key: nil}] do
        assert {:error, :use_secrets_module} = StorageConfig.upsert(Map.put(keys, :endpoint, @other_endpoint)), inspect(keys)
      end

      assert_nothing_persisted()
    end

    test "unchanged endpoint and use_ssl, changed bucket: saved, no target change time, no credential column" do
      install_stored()
      assert :ok = StorageConfig.upsert(%{endpoint: @stored_endpoint, use_ssl: false, bucket: "renamed-bucket"})

      assert_received {:written, columns}
      assert columns["bucket"] == "renamed-bucket"
      refute Map.has_key?(columns, "target_changed_at")
      refute Map.has_key?(columns, "access_key_encrypted")
      refute Map.has_key?(columns, "secret_key_encrypted")
    end

    test "the endpoint comparison ignores case (the Test Connection rule): not a change" do
      install_stored(%{endpoint: "Storage.Example.Test:9000"})
      assert :ok = StorageConfig.upsert(%{endpoint: "storage.example.test:9000", bucket: "renamed-bucket"})
      assert_received {:written, columns}
      refute Map.has_key?(columns, "target_changed_at")
    end

    test "a save without endpoint and use_ssl (bucket only) records no target change" do
      install_stored()
      assert :ok = StorageConfig.upsert(%{bucket: "renamed-bucket"})
      assert_received {:written, columns}
      refute Map.has_key?(columns, "target_changed_at")
    end

    test "fresh config (no row): the effective endpoint is the environment's, so another endpoint is a change" do
      T.install_row(nil)
      T.install_env(%{"NEBU_MEDIA_STORAGE_ENDPOINT" => @stored_endpoint})

      assert :ok = StorageConfig.upsert(%{endpoint: @other_endpoint})
      assert_received {:written, %{"target_changed_at" => %DateTime{}}}
    end

    test "fresh config: the environment's own endpoint and use_ssl: saved, not a change" do
      T.install_row(nil)
      T.install_env(%{"NEBU_MEDIA_STORAGE_ENDPOINT" => @stored_endpoint, "NEBU_MEDIA_STORAGE_USE_SSL" => "false"})

      assert :ok = StorageConfig.upsert(%{endpoint: @stored_endpoint, use_ssl: false, bucket: "first-bucket"})
      assert_received {:written, columns}
      refute Map.has_key?(columns, "target_changed_at")
    end
  end

  describe "D - save and Test Connection use the operational endpoint parser" do
    for endpoint <- @invalid_endpoints do
      test "upsert rejects #{endpoint}: {:error, :invalid_endpoint}, nothing written" do
        T.install_row(nil)

        assert {:error, :invalid_endpoint} =
                 StorageConfig.upsert(%{endpoint: unquote(endpoint)})

        assert_nothing_persisted()
      end

      test "test_connection rejects #{endpoint}: {:error, :invalid_endpoint}, the request function is never called and nothing raises" do
        T.install_row(nil)
        test_pid = self()
        T.put_env_scoped(:nebu_http, :media_storage_test_connection_fun, fn candidate -> send(test_pid, {:tested, candidate}); :ok end)

        candidate = %{endpoint: unquote(endpoint), bucket: "b", region: "r", use_ssl: false}
        assert {:error, :invalid_endpoint} = StorageConfig.test_connection(candidate)
        refute_received {:tested, _}
      end
    end

    for endpoint <- ["93.184.216.34", "93.184.216.34:9000", "STORAGE.Example.TEST", "Storage.Example.Test:9000"] do
      test "upsert accepts the valid endpoint #{endpoint}" do
        T.install_row(nil)

        assert :ok = StorageConfig.upsert(%{endpoint: unquote(endpoint)})
        assert_received {:written, %{"endpoint" => unquote(endpoint)}}
      end

      test "test_connection accepts the valid endpoint #{endpoint} (it is the stored target here, so it gets the credentials)" do
        T.install_row(nil)
        T.install_env(%{"NEBU_MEDIA_STORAGE_ENDPOINT" => unquote(endpoint)})
        T.credentials!("NEWAKID0502", "new-secret-0502")
        test_pid = self()
        T.put_env_scoped(:nebu_http, :media_storage_test_connection_fun, fn candidate -> send(test_pid, {:tested, candidate.endpoint}); :ok end)

        candidate = %{endpoint: unquote(endpoint), bucket: "b", region: "r", use_ssl: false}
        assert :ok = StorageConfig.test_connection(candidate)
        assert_received {:tested, unquote(endpoint)}
      end
    end
  end
end
