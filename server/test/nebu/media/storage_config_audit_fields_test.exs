defmodule Nebu.Media.StorageConfigAuditFieldsTest do
  @moduledoc """
  The `media_storage_config_updated` audit entry of `Nebu.Media.StorageConfig.upsert/2` (story
  `media-storage-uses-admin-config`, reworked by `media-storage-consumes-secrets`).

  * `metadata.changed_fields` names (atoms, never values) only the fields that REALLY changed: a submitted field that equals the
    value of the freshly read row is not named; with no stored row every submitted field is a change.
  * The audit names no credential any more (credential changes are audited by `Nebu.Secrets`): a credential in `fields` is
    `{:error, :use_secrets_module}` and writes neither a column nor an audit row.
  """
  use ExUnit.Case, async: false

  Code.require_file("storage_admin_target_support.exs", __DIR__)

  alias Nebu.Media.StorageAdminTargetSupport, as: T
  alias Nebu.Media.StorageConfig

  defmodule FakeAuditRepo do
    @moduledoc "In-process fake for Nebu.Repo used by AuditWriter: reports every insert to the test process."
    def transaction(fun) when is_function(fun, 0), do: {:ok, fun.()}

    def insert(struct, _opts \\ []) do
      if pid = Application.get_env(:compliance, :__test_audit_fields_pid__), do: send(pid, {:audit_insert, struct})
      {:ok, struct}
    end

    def insert!(struct, opts \\ []), do: elem(insert(struct, opts), 1)
  end

  @stored_endpoint "93.184.216.34:9000"
  @other_endpoint "93.184.216.35:9000"

  setup do
    T.isolate!()
    test_pid = self()
    T.put_env_scoped(:compliance, :repo, FakeAuditRepo)
    T.put_env_scoped(:compliance, :__test_audit_fields_pid__, test_pid)

    T.put_env_scoped(:nebu_http, :media_storage_config_writer, fn columns, _set_at ->
      send(test_pid, {:written, columns})
      :ok
    end)

    T.install_env(%{})
    :ok
  end

  defp install_stored do
    T.install_row(T.saved_row(%{endpoint: @stored_endpoint, use_ssl: false, bucket: "stored-bucket", region: "stored-region"}))
  end

  defp changed_fields do
    assert_received {:audit_insert, entry}
    refute Map.has_key?(entry.metadata, :old_value)
    refute Map.has_key?(entry.metadata, :new_value)

    printed = inspect(entry.metadata)

    for value <- [@stored_endpoint, @other_endpoint, "NEWAKID1501", "new-secret-1501", "stored-bucket", "renamed-bucket"] do
      refute printed =~ value, "a value (#{value}) is in the audit metadata: #{printed}"
    end

    Enum.sort(entry.metadata.changed_fields)
  end

  describe "X - only the fields that really changed are named" do
    test "a save that carries the stored endpoint and Use SSL again names neither" do
      install_stored()
      assert :ok = StorageConfig.upsert(%{endpoint: @stored_endpoint, use_ssl: false, region: "other-region"})
      assert changed_fields() == [:region]
    end

    test "a changed endpoint names the endpoint (and the change time column is written, not named)" do
      install_stored()
      assert :ok = StorageConfig.upsert(%{endpoint: @other_endpoint, use_ssl: false})
      assert changed_fields() == [:endpoint]
      assert_received {:written, %{"target_changed_at" => %DateTime{}}}
    end

    test "a Use SSL toggle names use_ssl" do
      install_stored()
      assert :ok = StorageConfig.upsert(%{endpoint: @stored_endpoint, use_ssl: true})
      assert changed_fields() == [:use_ssl]
    end

    test "a bucket-only change names the bucket only, also when unchanged fields are submitted along" do
      install_stored()
      assert :ok = StorageConfig.upsert(%{endpoint: @stored_endpoint, use_ssl: false, region: "stored-region", bucket: "renamed-bucket"})
      assert changed_fields() == [:bucket]
    end

    test "with no stored row every submitted field is a change (the first save)" do
      T.install_row(nil)
      assert :ok = StorageConfig.upsert(%{endpoint: @stored_endpoint, use_ssl: false, bucket: "renamed-bucket"})
      assert changed_fields() == [:bucket, :endpoint, :use_ssl]
    end
  end

  describe "Z - credentials are not part of a save and are never audited here" do
    for {label, keys} <- [
          {"both keys", %{access_key: "NEWAKID1501", secret_key: "new-secret-1501"}},
          {"both blank strings", %{access_key: "", secret_key: ""}},
          {"both nil", %{access_key: nil, secret_key: nil}},
          {"exactly one key", %{access_key: "NEWAKID1501"}}
        ] do
      test "#{label}: {:error, :use_secrets_module}, no column written, no audit row" do
        install_stored()

        assert {:error, :use_secrets_module} = StorageConfig.upsert(Map.put(unquote(Macro.escape(keys)), :bucket, "renamed-bucket"))

        refute_received {:written, _}
        refute_received {:audit_insert, _}
      end
    end

    test "the columns of a normal save never name a credential column" do
      install_stored()
      assert :ok = StorageConfig.upsert(%{bucket: "renamed-bucket"})
      assert_received {:written, columns}
      refute Map.has_key?(columns, "access_key_encrypted")
      refute Map.has_key?(columns, "secret_key_encrypted")
    end
  end
end
