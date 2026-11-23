defmodule Nebu.Media.StorageSecretsFailClosedTest do
  @moduledoc """
  ATDD for story `secrets-module/media-storage-consumes-secrets`, AC7 (fail closed).

  When a credential is unset or unreadable at connection time every operation of `Nebu.Media.Storage` returns the same
  failure class as today's missing credentials and sends NOTHING (no fallback to the boot-time `:ex_aws` config either):

    * `Nebu.Secrets.fetch/1` -> `{:error, :not_set}`                                   => `{:error, :storage_credentials_missing}`
    * `{:error, :store_unavailable}` / `{:error, :decrypt_failed}` / an unreadable
      `_FILE` / no root secret configured (fetch raises)                               => `{:error, :storage_credentials_unreadable}`

  (that mapping is pinned here; the story only fixes the two atoms). The routes stay up: a download answers the existing
  502 "Media storage unavailable", an upload the existing 500 "Failed to store media file". No error term, log line or
  response body names or echoes a credential value or a secret file path, and no log line points an operator at the removed
  `NEBU_MEDIA_STORAGE_*_FILE` variables. `Storage.archive_bucket/0` needs no credential and stays usable.

  DB-free: ENV store behind its seam, the fake DB store for "store unavailable" / "undecryptable". Real stubs record that
  nothing is sent (the decoy sits at the boot-time endpoint).
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  Code.require_file("storage_admin_target_support.exs", __DIR__)
  Code.require_file("storage_secrets_support.exs", __DIR__)

  alias Nebu.Media.Storage
  alias Nebu.Media.StorageAdminTargetSupport, as: T
  alias Nebu.Media.StorageConfig
  alias Nebu.Media.StorageSecretsSupport, as: SS
  alias Nebu.Secrets.TestSupport, as: S

  @akid "FAILCLOSEDAKIDCANARY0501"
  @secret "failclosed-secret-canary-0501"
  @path_canary "/run/secrets/failclosed-path-canary-0501"

  setup do
    decoy = T.start_stub(tag: :decoy)
    env_stub = T.start_stub(tag: :env_stub)
    SS.isolate!(%{"NEBU_MEDIA_STORAGE_ENDPOINT" => T.endpoint(env_stub)})
    T.decoy_boot_env!(decoy)

    level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: level) end)
    :ok
  end

  defp assert_nothing_sent do
    for tag <- [:decoy, :env_stub] do
      refute_receive {:s3_accepted, ^tag}, 30
      refute_receive {:s3_request, ^tag, _}, 30
    end
  end

  # An exception is a failure of the test: the result is data, never a raise.
  defp run_ops do
    for {name, fun, _expect} <- T.operations() do
      result =
        try do
          fun.()
        rescue
          e -> flunk("#{name} raised #{inspect(e.__struct__)} instead of returning an error tuple")
        end

      {name, result}
    end
  end

  defp assert_all(results, expected) do
    for {name, result} <- results do
      assert result == {:error, expected}, "#{name}: #{inspect(result)}"
    end
  end

  describe "AC7: a credential that is not set" do
    @tag ac: "ac7-unset-fails-closed"
    test "neither credential set: all five operations return :storage_credentials_missing, nothing is sent" do
      assert StorageConfig.request_target() == {:error, :storage_credentials_missing}
      assert_all(run_ops(), :storage_credentials_missing)
      assert_nothing_sent()
    end

    @tag ac: "ac7-unset-fails-closed"
    test "only the access key id set: :storage_credentials_missing, the value is not echoed" do
      SS.env_secrets!(%{akid: @akid})

      results = run_ops()
      assert_all(results, :storage_credentials_missing)
      refute inspect(results) =~ @akid
      assert_nothing_sent()
    end

    @tag ac: "ac7-unset-fails-closed"
    test "only the secret access key set: :storage_credentials_missing, the value is not echoed" do
      SS.env_secrets!(%{secret: @secret})

      results = run_ops()
      assert_all(results, :storage_credentials_missing)
      refute inspect(results) =~ @secret
      assert_nothing_sent()
    end

    @tag ac: "ac7-unset-fails-closed"
    test "the warning names the new SECRETS_VAL_* variables and /admin/secrets (no value, no path) for an operator who upgraded" do
      log = capture_log([level: :debug], fn -> send(self(), {:result, Nebu.Media.Storage.get("obj-upgrade")}) end)

      assert_received {:result, {:error, :storage_credentials_missing}}
      assert log =~ "SECRETS_VAL_MEDIA_STORAGE_ACCESS_KEY_ID"
      assert log =~ "SECRETS_VAL_MEDIA_STORAGE_SECRET_ACCESS_KEY"
      assert log =~ "/admin/secrets"
      refute log =~ @path_canary
    end

    @tag ac: "ac7-unset-fails-closed"
    test "a credential set to the empty string counts as unset" do
      SS.env_secrets!(%{akid: "", secret: ""})

      assert_all(run_ops(), :storage_credentials_missing)
      assert_nothing_sent()
    end
  end

  describe "AC7: a credential that cannot be read" do
    @tag ac: "ac7-unreadable-fails-closed"
    test "an unreadable _FILE: all five operations return :storage_credentials_unreadable, no path in the result or the log" do
      S.set_files!(%{@path_canary => {:error, :eacces}})
      SS.env_secrets!(%{akid_file: @path_canary, secret: @secret})

      log = capture_log([level: :debug], fn -> send(self(), {:results, run_ops()}) end)
      assert_receive {:results, results}

      assert_all(results, :storage_credentials_unreadable)
      refute inspect(results) =~ @path_canary
      refute inspect(results) =~ @secret
      refute log =~ @path_canary, "the secret file path must not be logged"
      refute log =~ @secret
      refute log =~ ~r/NEBU_MEDIA_STORAGE_\*_FILE|NEBU_MEDIA_STORAGE_(ACCESS|SECRET)_KEY/, "no log line may point at the removed variables: #{log}"
      assert_nothing_sent()

      # the bucket names need no credential: archive_bucket/0 stays usable and quiet
      quiet = capture_log([level: :debug], fn -> send(self(), {:bucket, Storage.archive_bucket()}) end)
      assert_receive {:bucket, "nebu-media-archive"}
      refute quiet =~ ~r/\[(warning|error)\]/
    end

    @tag ac: "ac7-unreadable-fails-closed"
    test "the secrets store cannot be read: :storage_credentials_unreadable" do
      SS.chain!([SS.fake_db_store()])
      SS.fake_db_unavailable!()

      assert StorageConfig.request_target() == {:error, :storage_credentials_unreadable}
      assert_all(run_ops(), :storage_credentials_unreadable)
      assert_nothing_sent()
    end

    @tag ac: "ac7-unreadable-fails-closed"
    test "a stored version that cannot be decrypted: :storage_credentials_unreadable" do
      SS.chain!([SS.fake_db_store()])

      SS.fake_db!(%{
        SS.akid_name() => SS.db_version(1, :undecryptable, SS.at(1)),
        SS.secret_name() => SS.db_version(1, @secret, SS.at(1))
      })

      results = run_ops()
      assert_all(results, :storage_credentials_unreadable)
      refute inspect(results) =~ @secret
      assert_nothing_sent()
    end

    @tag ac: "ac7-unreadable-fails-closed"
    test "no root secret configured and the credentials live in the DB store (Nebu.Secrets.fetch/1 raises): an error tuple, never a raise" do
      # An ENV value needs no keyring (bug run secrets-followups-hardening, item 3): only the DB store is unreadable without one.
      S.config!(stores: [S.db_store()])
      S.set_env!(%{})
      S.no_root_secret!()

      assert StorageConfig.request_target() == {:error, :storage_credentials_unreadable}
      assert_all(run_ops(), :storage_credentials_unreadable)
      assert_nothing_sent()
    end

    @tag ac: "ac7-unreadable-fails-closed"
    test "credentials_status/0: ENV credentials without a root secret are :set, an unreadable _FILE stays :unreadable" do
      SS.env_secrets!(%{akid: @akid, secret_file: @path_canary})
      S.set_files!(%{@path_canary => {:error, :eacces}})
      S.no_root_secret!()

      assert [%{state: :set, source: :env}, %{state: :unreadable, source: :env}] = StorageConfig.credentials_status()
      refute inspect(StorageConfig.credentials_status()) =~ @akid
    end

    @tag ac: "ac7-unreadable-fails-closed"
    test "StorageConfig.get/0 and get_for_connection/0 answer a map without raising while the credentials are unusable" do
      S.set_files!(%{@path_canary => {:error, :eacces}})
      SS.env_secrets!(%{akid_file: @path_canary, secret_file: @path_canary})

      assert {:error, :storage_credentials_unreadable} = StorageConfig.request_target()

      log =
        capture_log([level: :debug], fn ->
          assert is_map(StorageConfig.get())
          assert is_map(StorageConfig.get_for_connection())
        end)

      refute log =~ @path_canary
    end
  end

  describe "AC7: the routes stay up" do
    @tag ac: "ac7-download-route"
    test "a download with unset credentials answers the existing 502 M_UNKNOWN \"Media storage unavailable\"" do
      ctx = T.download_setup!()

      conn = T.get_download(ctx)

      assert conn.status == 502
      body = Jason.decode!(conn.resp_body)
      assert body["errcode"] == "M_UNKNOWN"
      assert body["error"] == "Media storage unavailable"
      assert_nothing_sent()
    end

    @tag ac: "ac7-upload-route"
    test "an upload with an unreadable credential answers the existing 500 \"Failed to store media file\", no value in the body" do
      S.set_files!(%{@path_canary => {:error, :eacces}})
      SS.env_secrets!(%{akid_file: @path_canary, secret: @secret})
      token = T.upload_setup!()

      conn = T.post_upload(token)

      assert conn.status == 500
      body = Jason.decode!(conn.resp_body)
      assert body["errcode"] == "M_UNKNOWN"
      assert body["error"] == "Failed to store media file"
      refute conn.resp_body =~ @path_canary
      refute conn.resp_body =~ @secret
      assert_nothing_sent()
    end
  end
end
