defmodule Nebu.Media.StorageSecretsReadPathTest do
  @moduledoc """
  ATDD for story `secrets-module/media-storage-consumes-secrets`, AC2 (read path).

  `StorageConfig.get_for_connection/0`, `request_target/0` and the credential part of `test_connection/1` obtain the
  credentials through `Nebu.Secrets.fetch/1` (`Secret.expose/1` only at the signing / connection call):

    * the credentials of a request are the ones `Nebu.Secrets` resolves for `media.storage.access_key_id` /
      `media.storage.secret_access_key` (ENV `SECRETS_VAL_MEDIA_STORAGE_*`, plain or `_FILE`);
    * the `*_encrypted` columns of the saved row and the `NEBU_MEDIA_STORAGE_ACCESS_KEY[_FILE]` /
      `..._SECRET_KEY[_FILE]` variables (the `:media_storage_env_reader` seam and the real OS environment) are no
      longer consulted;
    * `get/0` returns masked values only (never a cleartext), `get_for_connection/0` the pair `request_target/0` signs with;
    * the ETS cache of `StorageConfig` never holds a cleartext (neither a bare value nor a `%Nebu.Secrets.Secret{}`);
    * a change of a credential is in effect on the next call (no credential is cached by `StorageConfig`).

  The binding of the credentials to the target (AC9) is in `StorageSecretsBindingTest`, fail-closed (AC7) in
  `StorageSecretsFailClosedTest`. DB-free: the Secrets ENV store behind its `:secrets_env_reader` seam.
  """
  use ExUnit.Case, async: false

  Code.require_file("storage_admin_target_support.exs", __DIR__)
  Code.require_file("storage_secrets_support.exs", __DIR__)

  alias Nebu.Media.StorageAdminTargetSupport, as: T
  alias Nebu.Media.StorageConfig
  alias Nebu.Media.StorageSecretsSupport, as: SS
  alias Nebu.Secrets.TestSupport, as: S

  @akid "SECRETSAKIDCANARY0401"
  @secret "secrets-secret-canary-0401"
  @legacy_akid "LEGACYROWAKIDCANARY0402"
  @legacy_secret "legacy-row-secret-canary-0402"

  setup do
    SS.isolate!()
    :ok
  end

  describe "AC2: request_target/0 signs with the credentials Nebu.Secrets resolves" do
    @tag ac: "ac2-request-target-uses-secrets"
    test "ENV source: the SECRETS_VAL_MEDIA_STORAGE_* values sign the request to the environment's target" do
      SS.env_secrets!(%{akid: @akid, secret: @secret})

      assert {:ok, %{overrides: overrides, bucket: "env-bucket"}} = StorageConfig.request_target()
      assert overrides[:access_key_id] == @akid
      assert overrides[:secret_access_key] == @secret
      assert overrides[:host] == "storage.example.test"
      assert overrides[:port] == 9000
    end

    @tag ac: "ac2-request-target-uses-secrets"
    test "_FILE variables are read through Nebu.Secrets (trailing newline stripped)" do
      S.set_files!(%{"/run/secrets/s3_access_key" => {:ok, @akid <> "\n"}, "/run/secrets/s3_secret_key" => {:ok, @secret <> "\n"}})
      SS.env_secrets!(%{akid_file: "/run/secrets/s3_access_key", secret_file: "/run/secrets/s3_secret_key"})

      assert {@akid, @secret} = SS.credentials(StorageConfig.request_target())
    end

    @tag ac: "ac2-request-target-uses-secrets"
    test "database source (fake DB store behind Nebu.Secrets): the active versions sign the request" do
      SS.chain!([SS.fake_db_store()])

      SS.fake_db!(%{
        SS.akid_name() => SS.db_version(3, @akid, SS.at(1)),
        SS.secret_name() => SS.db_version(5, @secret, SS.at(1))
      })

      assert {@akid, @secret} = SS.credentials(StorageConfig.request_target())
    end

    @tag ac: "ac2-credentials-resolved-per-call"
    test "a changed credential is in effect on the next call (nothing is cached by StorageConfig)" do
      SS.env_secrets!(%{akid: @akid, secret: @secret})
      assert {@akid, @secret} = SS.credentials(StorageConfig.request_target())

      SS.env_secrets!(%{akid: "ROTATEDAKID0403", secret: "rotated-secret-0403"})
      assert {"ROTATEDAKID0403", "rotated-secret-0403"} = SS.credentials(StorageConfig.request_target())
    end
  end

  describe "AC2: get_for_connection/0 and get/0" do
    @tag ac: "ac2-get-for-connection-uses-secrets"
    test "get_for_connection/0 returns the pair request_target/0 signs with" do
      SS.env_secrets!(%{akid: @akid, secret: @secret})

      cfg = StorageConfig.get_for_connection()
      assert SS.plain(cfg.access_key) == @akid
      assert SS.plain(cfg.secret_key) == @secret
      assert cfg.endpoint == SS.env_endpoint()
    end

    @tag ac: "ac2-get-is-masked"
    test "get/0 never returns a cleartext credential while the operational path works" do
      SS.env_secrets!(%{akid: @akid, secret: @secret})
      assert {@akid, @secret} = SS.credentials(StorageConfig.request_target())

      cfg = StorageConfig.get()

      refute inspect(cfg) =~ @akid
      refute inspect(cfg) =~ @secret

      for key <- [:access_key, :secret_key], value = Map.get(cfg, key), is_binary(value) do
        assert String.starts_with?(value, "••••"), "#{key} must be masked, never a cleartext"
      end
    end
  end

  describe "AC2: the old credential sources are no longer consulted" do
    @tag ac: "ac2-encrypted-columns-not-consulted"
    test "a saved row with valid access_key_encrypted / secret_key_encrypted is ignored: no credential in Secrets means missing" do
      row =
        SS.saved_row(%{endpoint: SS.env_endpoint()})
        |> Map.put("access_key_encrypted", Nebu.Web.SecretBox.encrypt(@legacy_akid))
        |> Map.put("secret_key_encrypted", Nebu.Web.SecretBox.encrypt(@legacy_secret))

      T.install_row(row)

      assert StorageConfig.request_target() == {:error, :storage_credentials_missing}

      cfg = StorageConfig.get_for_connection()
      refute inspect(cfg) =~ @legacy_akid
      refute inspect(cfg) =~ @legacy_secret
    end

    @tag ac: "ac2-encrypted-columns-not-consulted"
    test "with credentials in Nebu.Secrets the legacy columns never win" do
      SS.env_secrets!(%{akid: @akid, secret: @secret})

      row =
        SS.saved_row(%{endpoint: SS.env_endpoint()})
        |> Map.put("access_key_encrypted", Nebu.Web.SecretBox.encrypt(@legacy_akid))
        |> Map.put("secret_key_encrypted", Nebu.Web.SecretBox.encrypt(@legacy_secret))

      T.install_row(row)

      assert {@akid, @secret} = SS.credentials(StorageConfig.request_target())
    end

    @tag ac: "ac2-legacy-env-not-consulted"
    test "NEBU_MEDIA_STORAGE_ACCESS_KEY[_FILE] / ..._SECRET_KEY[_FILE] in the env reader seam are ignored" do
      SS.install_env_target!(%{
        "NEBU_MEDIA_STORAGE_ACCESS_KEY" => @legacy_akid,
        "NEBU_MEDIA_STORAGE_SECRET_KEY" => @legacy_secret,
        "NEBU_MEDIA_STORAGE_ACCESS_KEY_FILE" => T.write_secret_file!(@legacy_akid),
        "NEBU_MEDIA_STORAGE_SECRET_KEY_FILE" => T.write_secret_file!(@legacy_secret)
      })

      assert StorageConfig.request_target() == {:error, :storage_credentials_missing}
      refute inspect(StorageConfig.get_for_connection()) =~ @legacy_akid
    end

    @tag ac: "ac2-legacy-env-not-consulted"
    test "the real OS environment variables NEBU_MEDIA_STORAGE_*_KEY are not read by the default env reader" do
      T.delete_env_scoped(:nebu_http, :media_storage_env_reader)
      T.put_os_env_scoped("NEBU_MEDIA_STORAGE_ENDPOINT", SS.env_endpoint())
      T.put_os_env_scoped("NEBU_MEDIA_STORAGE_USE_SSL", nil)
      T.put_os_env_scoped("NEBU_MEDIA_STORAGE_ACCESS_KEY", @legacy_akid)
      T.put_os_env_scoped("NEBU_MEDIA_STORAGE_SECRET_KEY", @legacy_secret)
      T.put_os_env_scoped("NEBU_MEDIA_STORAGE_ACCESS_KEY_FILE", nil)
      T.put_os_env_scoped("NEBU_MEDIA_STORAGE_SECRET_KEY_FILE", nil)

      assert StorageConfig.request_target() == {:error, :storage_credentials_missing}
    end
  end

  describe "AC2: the ETS cache never holds a decrypted value" do
    @tag ac: "ac2-ets-holds-no-cleartext"
    test "after reads of every kind the cache table holds neither a cleartext nor a Secret handle" do
      SS.env_secrets!(%{akid: @akid, secret: @secret})

      pid = start_cache()
      assert :ok = GenServer.call(pid, :refresh)

      assert {@akid, @secret} = SS.credentials(StorageConfig.request_target())
      _ = StorageConfig.get()
      _ = StorageConfig.get_for_connection()
      assert :ok = GenServer.call(pid, :refresh)

      table = :ets.tab2list(:nebu_media_storage_config)
      assert table != [], "the cache table is populated"

      refute S.contains?(table, @akid), "a cleartext access key id sits in the ETS table"
      refute S.contains?(table, @secret), "a cleartext secret access key sits in the ETS table"
      refute S.contains?(table, "Nebu.Secrets.Secret"), "a %Nebu.Secrets.Secret{} handle sits in the ETS table"
    end

    @tag ac: "ac2-ets-holds-no-cleartext"
    test "a credential rotated while the cache is running is picked up without a cache refresh" do
      SS.env_secrets!(%{akid: @akid, secret: @secret})
      _pid = start_cache()
      assert {@akid, @secret} = SS.credentials(StorageConfig.request_target())

      SS.env_secrets!(%{akid: "ROTATEDAKID0404", secret: "rotated-secret-0404"})

      assert {"ROTATEDAKID0404", "rotated-secret-0404"} = SS.credentials(StorageConfig.request_target())
      refute S.contains?(:ets.tab2list(:nebu_media_storage_config), "rotated-secret-0404")
    end
  end

  describe "AC2: the credential part of test_connection/1" do
    @tag ac: "ac2-test-connection-uses-secrets"
    test "a candidate that is the stored (environment) target is tested with the resolved credentials, which never come back" do
      SS.env_secrets!(%{akid: @akid, secret: @secret})
      test_pid = self()
      T.put_env_scoped(:nebu_http, :media_ssrf_resolver, fn _host -> {:ok, [{93, 184, 216, 34}]} end)

      T.put_env_scoped(:nebu_http, :media_storage_test_connection_fun, fn candidate ->
        send(test_pid, {:tested, candidate})
        :ok
      end)

      candidate = %{endpoint: SS.env_endpoint(), bucket: "env-bucket", region: "env-region-1", use_ssl: false}

      assert :ok = StorageConfig.test_connection(candidate)

      assert_received {:tested, tested}
      assert SS.plain(tested.access_key) == @akid
      assert SS.plain(tested.secret_key) == @secret
    end
  end

  defp start_cache do
    case StorageConfig.start_link() do
      {:ok, pid} -> pid
      {:error, {:already_started, pid}} -> pid
    end
  end
end
