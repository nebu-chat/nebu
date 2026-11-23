defmodule Nebu.Media.MediaStorageUploadCredentialsTest do
  @moduledoc """
  An upload through the real router (`POST /_matrix/media/v3/upload`, real `Nebu.Media.Storage`) when the storage
  credentials cannot be used (story `media-storage-uses-admin-config`):

  * an unreadable `SECRETS_VAL_MEDIA_STORAGE_*_FILE` credential file, an unreadable at-rest key file or an undecryptable stored version answer
    the existing 500 M_UNKNOWN "Failed to store media file": no crash, nothing sent, no file path in the response or in a
    log line;
  * looking up the object key prefix template for an upload reads no secret: nothing is decrypted and no
    `Nebu.Media.StorageConfig` log line is written for it, and a saved template is honoured on a successful upload.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  Code.require_file("storage_admin_target_support.exs", __DIR__)
  Code.require_file("storage_secrets_support.exs", __DIR__)

  alias Nebu.Media.StorageAdminTargetSupport, as: T
  alias Nebu.Media.StorageSecretsSupport, as: SS

  @missing_path "/nonexistent-nebu-dir-1001/upload-credential-path-canary"

  setup do
    T.isolate!()
    decoy = T.start_stub(tag: :decoy)
    T.decoy_boot_env!(decoy)
    env_stub = T.start_stub(tag: :env_stub)

    logger_level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: logger_level) end)

    {:ok, env_stub: env_stub}
  end

  defp assert_nothing_sent do
    for tag <- [:decoy, :env_stub, :saved] do
      refute_receive {:s3_accepted, ^tag}, 30
      refute_receive {:s3_request, ^tag, _}, 30
    end
  end

  defp assert_upload_failed(conn, log) do
    assert conn.status == 500
    body = Jason.decode!(conn.resp_body)
    assert body["errcode"] == "M_UNKNOWN"
    assert body["error"] == "Failed to store media file"
    refute conn.resp_body =~ @missing_path
    refute log =~ @missing_path, "the file path must not be logged"
  end

  test "an unreadable SECRETS_VAL_MEDIA_STORAGE_*_FILE credential file: the existing 500, no crash", %{env_stub: env_stub} do
    T.install_row(nil)
    T.install_env(%{"NEBU_MEDIA_STORAGE_ENDPOINT" => T.endpoint(env_stub)})
    {akid_var, secret_var} = T.credential_vars()
    T.secrets_env!(%{(akid_var <> "_FILE") => @missing_path, (secret_var <> "_FILE") => T.write_secret_file!("file-secret-1001")})

    token = T.upload_setup!()
    log = capture_log([level: :debug], fn -> send(self(), {:conn, T.post_upload(token)}) end)

    assert_receive {:conn, conn}
    assert_upload_failed(conn, log)
    assert_nothing_sent()
  end

  test "a saved template with an unreadable credential file elsewhere: the same 500", %{env_stub: env_stub} do
    T.install_row(T.saved_row(%{s3_key_prefix_template: "{year}/{media_id}"}))
    T.install_env(%{"NEBU_MEDIA_STORAGE_ENDPOINT" => T.endpoint(env_stub)})
    {_akid_var, secret_var} = T.credential_vars()
    T.secrets_env!(%{(secret_var <> "_FILE") => @missing_path})

    token = T.upload_setup!()
    log = capture_log([level: :debug], fn -> send(self(), {:conn, T.post_upload(token)}) end)

    assert_receive {:conn, conn}
    assert_upload_failed(conn, log)
    assert_nothing_sent()
  end

  test "credentials set and an unreadable at-rest key file: the existing 500, no crash, no path in the log", %{env_stub: env_stub} do
    T.install_row(T.saved_row(%{s3_key_prefix_template: "{year}/{media_id}"}))
    T.install_env(%{"NEBU_MEDIA_STORAGE_ENDPOINT" => T.endpoint(env_stub)})
    T.credentials!("ROWAKID1001", "row-secret-1001")

    T.delete_env_scoped(:nebu_http, :admin_secret_at_rest)
    T.put_os_env_scoped("NEBU_INTERNAL_SECRET", nil)
    T.put_os_env_scoped("NEBU_INTERNAL_SECRET_FILE", @missing_path)

    token = T.upload_setup!()
    log = capture_log([level: :debug], fn -> send(self(), {:conn, T.post_upload(token)}) end)

    assert_receive {:conn, conn}
    assert_upload_failed(conn, log)
    assert_nothing_sent()
  end

  test "an undecryptable stored version: the existing 500; the template lookup reads no secret (no StorageConfig log line, no claimed fallback)", %{env_stub: env_stub} do
    T.install_row(T.saved_row(%{s3_key_prefix_template: "{year}/{media_id}"}))
    T.install_env(%{"NEBU_MEDIA_STORAGE_ENDPOINT" => T.endpoint(env_stub)})

    SS.chain!([SS.fake_db_store()])

    SS.fake_db!(%{
      SS.akid_name() => SS.db_version(1, :undecryptable, SS.at(-30)),
      SS.secret_name() => SS.db_version(1, "row-secret-1001", SS.at(-30))
    })

    token = T.upload_setup!()
    log = capture_log([level: :debug], fn -> send(self(), {:conn, T.post_upload(token)}) end)

    assert_receive {:conn, conn}
    assert_upload_failed(conn, log)
    refute log =~ "Nebu.Media.StorageConfig:", "the template lookup must not touch the secrets: #{log}"
    refute log =~ ~r/fall(ing)?\s?back/i
    assert_nothing_sent()
  end

  test "a saved template is honoured on a successful upload (the key is built from it)" do
    saved = T.start_stub(tag: :saved)

    T.install_row(
      T.saved_row(%{endpoint: T.endpoint(saved), use_ssl: false, region: "r-1", bucket: "tpl-bucket", s3_key_prefix_template: "{year}/{media_id}"})
    )

    SS.db_credentials!("ROWAKID1001", "row-secret-1001")
    T.install_env(%{})
    token = T.upload_setup!()

    conn = T.post_upload(token)

    assert conn.status == 200
    "mxc://" <> rest = Jason.decode!(conn.resp_body)["content_uri"]
    media_id = rest |> String.split("/") |> List.last()
    req = T.next_request!(:saved)
    assert req.target == "/tpl-bucket/#{Date.utc_today().year}/#{media_id}"
  end
end
