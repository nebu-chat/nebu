defmodule Nebu.Media.StorageSecretsSavePathTest do
  @moduledoc """
  ATDD for story `secrets-module/media-storage-consumes-secrets`, AC3 (save path), AC8 (audit / log hygiene) and the write
  side of AC9.1.

    * AC3: `StorageConfig.upsert/2` no longer accepts credentials: a map that contains `:access_key` or `:secret_key`
      (any value, also `nil` or blank, alone or together, with or without other fields) is
      `{:error, :use_secrets_module}`, NOTHING written, NOTHING audited. `:secret_required` and `:key_pair_required` do not
      exist any more: a changed endpoint / Use SSL is saved without keys. The other fields behave as before (endpoint
      validation, SSRF guard, key prefix template).
    * AC8: the `media_storage_config_updated` audit row names only non-credential fields; the log lines of the save never
      carry a credential. Credential changes are audited by `Nebu.Secrets` (see `StorageSecretsIntegrationTest`).
    * AC9.1: a save that changes `endpoint` or `use_ssl` versus the effective value writes `"target_changed_at"` (a
      `DateTime`, UTC, about now) in the same column set; a save that does not change them never writes it.

  DB-free (loader / writer / env seams, fake audit repo). Endpoints are IP literals (no DNS).
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  Code.require_file("storage_admin_target_support.exs", __DIR__)
  Code.require_file("storage_secrets_support.exs", __DIR__)

  alias Nebu.Media.StorageAdminTargetSupport, as: T
  alias Nebu.Media.StorageConfig
  alias Nebu.Media.StorageSecretsSupport, as: SS

  defmodule FakeAuditRepo do
    @moduledoc "In-process fake for Nebu.Repo used by AuditWriter: reports every insert to the test process."
    def transaction(fun) when is_function(fun, 0), do: {:ok, fun.()}

    def insert(struct, _opts \\ []) do
      if pid = Application.get_env(:compliance, :__test_secrets_save_pid__), do: send(pid, {:audit_insert, struct})
      {:ok, struct}
    end

    def insert!(struct, opts \\ []), do: elem(insert(struct, opts), 1)
  end

  @env_endpoint "93.184.216.34:9000"
  @other_endpoint "93.184.216.35:9000"

  setup do
    SS.isolate!(%{"NEBU_MEDIA_STORAGE_ENDPOINT" => @env_endpoint})
    test_pid = self()
    T.put_env_scoped(:compliance, :repo, FakeAuditRepo)
    T.put_env_scoped(:compliance, :__test_secrets_save_pid__, test_pid)

    T.put_env_scoped(:nebu_http, :media_storage_config_writer, fn columns, _set_at ->
      send(test_pid, {:written, columns})
      :ok
    end)

    level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: level) end)
    :ok
  end

  defp stored_row, do: T.install_row(SS.saved_row(%{endpoint: @env_endpoint, use_ssl: false, bucket: "stored-bucket", region: "stored-region"}))

  defp assert_nothing_persisted do
    refute_received {:written, _}
    refute_received {:audit_insert, _}
  end

  describe "AC3: credentials are not accepted by upsert/2" do
    @tag ac: "ac3-use-secrets-module"
    test "access_key and/or secret_key: {:error, :use_secrets_module}, nothing written, nothing audited" do
      stored_row()

      credential_maps = [
        %{access_key: "NEWAKID0701"},
        %{secret_key: "new-secret-0701"},
        %{access_key: "NEWAKID0701", secret_key: "new-secret-0701"},
        %{access_key: nil, secret_key: nil},
        %{access_key: "", secret_key: ""},
        %{access_key: nil},
        %{access_key: "NEWAKID0701", secret_key: "new-secret-0701", bucket: "renamed-bucket"},
        %{access_key: "NEWAKID0701", secret_key: "new-secret-0701", endpoint: @other_endpoint, use_ssl: true}
      ]

      for fields <- credential_maps do
        assert StorageConfig.upsert(fields) == {:error, :use_secrets_module}, inspect(Map.keys(fields))
      end

      assert_nothing_persisted()
    end

    @tag ac: "ac3-use-secrets-module"
    test "no credential value reaches the log or the returned error" do
      stored_row()

      log =
        capture_log([level: :debug], fn ->
          send(self(), {:result, StorageConfig.upsert(%{access_key: "LOGCANARYAKID0702", secret_key: "log-canary-secret-0702"})})
        end)

      assert_received {:result, {:error, :use_secrets_module} = result}
      refute inspect(result) =~ "LOGCANARYAKID0702"
      refute log =~ "LOGCANARYAKID0702"
      refute log =~ "log-canary-secret-0702"
      assert_nothing_persisted()
    end

    @tag ac: "ac3-no-secret-required-no-key-pair-required"
    test "a changed endpoint / Use SSL is saved WITHOUT keys (no :secret_required) and a lone key is :use_secrets_module (no :key_pair_required)" do
      stored_row()

      assert :ok = StorageConfig.upsert(%{endpoint: @other_endpoint})
      assert_received {:written, %{"endpoint" => @other_endpoint}}

      assert :ok = StorageConfig.upsert(%{use_ssl: true})
      assert_received {:written, %{"use_ssl" => true}}

      assert {:error, :use_secrets_module} = StorageConfig.upsert(%{access_key: "ONLYAKID0703", bucket: "b"})
      assert {:error, :use_secrets_module} = StorageConfig.upsert(%{secret_key: "only-secret-0703", bucket: "b"})
    end

    @tag ac: "ac3-no-secret-required-no-key-pair-required"
    test "the atoms :secret_required and :key_pair_required are gone from StorageConfig and the settings controller" do
      for file <- ["server/lib/nebu/media/storage_config.ex", "server/lib/nebu/admin/media_settings_controller.ex"] do
        code = SS.read_code!(file)
        refute code =~ ":secret_required", "#{file} still mentions :secret_required"
        refute code =~ ":key_pair_required", "#{file} still mentions :key_pair_required"
      end
    end

    @tag ac: "ac3-no-credential-columns"
    test "the *_encrypted columns are neither written nor read by StorageConfig (code scan)" do
      code = SS.read_code!("server/lib/nebu/media/storage_config.ex")

      refute code =~ "access_key_encrypted"
      refute code =~ "secret_key_encrypted"

      stored_row()
      assert :ok = StorageConfig.upsert(%{bucket: "renamed-bucket"})
      assert_received {:written, columns}
      refute Map.has_key?(columns, "access_key_encrypted")
      refute Map.has_key?(columns, "secret_key_encrypted")
    end

    @tag ac: "ac3-non-secret-fields-behave-as-before"
    test "endpoint validation, the SSRF guard and the key prefix template still refuse bad input; nothing is written" do
      stored_row()
      # the first save must work without keys (it did not before this story)
      assert :ok = StorageConfig.upsert(%{endpoint: @other_endpoint, bucket: "renamed-bucket", region: "r2"})
      assert_received {:written, %{"bucket" => "renamed-bucket", "region" => "r2"}}
      assert_received {:audit_insert, _}

      assert {:error, :invalid_endpoint} = StorageConfig.upsert(%{endpoint: "https://store.example.test"})
      assert {:error, :invalid_endpoint} = StorageConfig.upsert(%{endpoint: "user@93.184.216.34:9000"})
      assert {:error, :invalid_endpoint} = StorageConfig.upsert(%{endpoint: "169.254.169.254:80"})
      assert {:error, :invalid_endpoint} = StorageConfig.upsert(%{endpoint: "127.0.0.1:9000"})
      assert {:error, :invalid_key_prefix_template} = StorageConfig.upsert(%{s3_key_prefix_template: "no-media-id-placeholder"})

      assert_nothing_persisted()
    end
  end

  describe "AC8: audit and log hygiene of the save" do
    @tag ac: "ac8-audit-row-names-no-credentials"
    test "media_storage_config_updated names only the changed non-credential fields and never a credential" do
      stored_row()

      assert :ok = StorageConfig.upsert(%{endpoint: @other_endpoint, bucket: "renamed-bucket", use_ssl: false}, "@admin:test.local")

      assert_received {:audit_insert, entry}
      assert entry.action == "media_storage_config_updated"
      assert entry.actor_user_id == "@admin:test.local"
      # the new target_changed_at column is not a credential; the audit may or may not name it
      assert entry.metadata.changed_fields |> Enum.reject(&(&1 == :target_changed_at)) |> Enum.sort() == [:bucket, :endpoint]

      printed = inspect(entry.metadata)
      refute printed =~ "access_key"
      refute printed =~ "secret_key"
      refute printed =~ "credential"
      refute printed =~ "renamed-bucket", "metadata names fields, never values"
    end

    @tag ac: "ac8-audit-row-names-no-credentials"
    test "a rejected credential save writes no audit row of its own (the Secrets module audits credential changes)" do
      stored_row()
      assert :ok = StorageConfig.upsert(%{bucket: "renamed-bucket"})
      assert_received {:audit_insert, _}

      assert {:error, :use_secrets_module} = StorageConfig.upsert(%{access_key: "AKID0801", secret_key: "secret-0801"})

      refute_received {:audit_insert, _}
    end

    @tag ac: "ac8-log-lines-keep-no-secrets-guarantee"
    test "request_target/0, get/0 and upsert/2 log no credential value while the credentials are in use" do
      SS.env_secrets!(%{akid: "LOGAKIDCANARY0802", secret: "log-secret-canary-0802"})
      stored_row()

      log =
        capture_log([level: :debug], fn ->
          send(self(), {:target, StorageConfig.request_target()})
          send(self(), {:view, StorageConfig.get()})
          send(self(), {:saved, StorageConfig.upsert(%{bucket: "renamed-bucket"})})
        end)

      assert_received {:target, {:ok, target}}
      assert target.overrides[:access_key_id] == "LOGAKIDCANARY0802"
      assert_received {:saved, :ok}
      assert_received {:view, view}

      for text <- [log, inspect(view)], value <- ["LOGAKIDCANARY0802", "log-secret-canary-0802"] do
        refute text =~ value
      end
    end
  end

  describe "AC9.1: upsert/2 records the time the target (endpoint or Use SSL) changed" do
    @tag ac: "ac9-1-target-changed-at-endpoint"
    test "a changed endpoint writes target_changed_at (UTC DateTime, about now) in the same write" do
      stored_row()
      before = DateTime.utc_now()

      assert :ok = StorageConfig.upsert(%{endpoint: @other_endpoint})

      assert_received {:written, %{"target_changed_at" => changed_at} = columns}
      assert %DateTime{time_zone: "Etc/UTC"} = changed_at
      assert DateTime.diff(changed_at, before, :millisecond) >= -1_000
      assert DateTime.diff(changed_at, DateTime.utc_now(), :millisecond) <= 1_000
      assert columns["endpoint"] == @other_endpoint
    end

    @tag ac: "ac9-1-target-changed-at-use-ssl"
    test "a changed Use SSL writes target_changed_at" do
      stored_row()

      assert :ok = StorageConfig.upsert(%{use_ssl: true})

      assert_received {:written, %{"target_changed_at" => %DateTime{}}}
    end

    @tag ac: "ac9-1-target-changed-at-only-on-change"
    test "target_changed_at is written exactly when the effective endpoint / Use SSL changes" do
      stored_row()

      # a change first: the column is written (this is what is missing today)
      assert :ok = StorageConfig.upsert(%{endpoint: @other_endpoint, use_ssl: false})
      assert_received {:written, %{"target_changed_at" => %DateTime{}}}

      # no change versus the effective value: never written
      assert :ok = StorageConfig.upsert(%{bucket: "renamed-bucket"})
      assert_received {:written, columns}
      refute Map.has_key?(columns, "target_changed_at")

      assert :ok = StorageConfig.upsert(%{endpoint: @env_endpoint, use_ssl: false, region: "r3"})
      assert_received {:written, columns}
      refute Map.has_key?(columns, "target_changed_at"), "the saved endpoint and Use SSL are submitted again unchanged"

      assert :ok = StorageConfig.upsert(%{s3_key_prefix_template: "{year}/{media_id}", archive_bucket: "arch"})
      assert_received {:written, columns}
      refute Map.has_key?(columns, "target_changed_at")
    end

    @tag ac: "ac9-1-target-changed-at-effective-value"
    test "the comparison is with the EFFECTIVE value: on a fresh config the environment's own target is not a change" do
      T.install_row(nil)

      assert :ok = StorageConfig.upsert(%{endpoint: @env_endpoint, use_ssl: false, bucket: "first-bucket"})
      assert_received {:written, columns}
      refute Map.has_key?(columns, "target_changed_at")

      assert :ok = StorageConfig.upsert(%{endpoint: @other_endpoint})
      assert_received {:written, %{"target_changed_at" => %DateTime{}}}
    end

    @tag ac: "ac9-1-target-changed-at-effective-value"
    test "the endpoint comparison ignores the case like the rest of the module (the same target is no change)" do
      stored_row()

      assert :ok = StorageConfig.upsert(%{endpoint: @other_endpoint})
      assert_received {:written, %{"target_changed_at" => %DateTime{}}}

      T.install_row(SS.saved_row(%{endpoint: "Store.Example.TEST:9000", use_ssl: false}))
      T.put_env_scoped(:nebu_http, :media_ssrf_resolver, fn _host -> {:ok, [{93, 184, 216, 34}]} end)

      assert :ok = StorageConfig.upsert(%{endpoint: "STORE.example.test:9000"})
      assert_received {:written, columns}
      refute Map.has_key?(columns, "target_changed_at")
    end
  end
end
