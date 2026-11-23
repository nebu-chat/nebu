defmodule Nebu.Media.MediaStorageUnreadableCredentialsTest do
  @moduledoc """
  Story `media-storage-uses-admin-config`, fix E (code review MINOR-2), ported to `Nebu.Secrets` by story
  `media-storage-consumes-secrets`: the credentials are resolved on every call (`SECRETS_VAL_MEDIA_STORAGE_*_FILE` secret
  files, the at-rest key of `Nebu.Web.SecretBox`). A missing or unreadable file must not raise out of
  `Nebu.Media.Storage` (the download route has no rescue): every operation returns
  `{:error, :storage_credentials_unreadable}`, sends nothing, and logs only the variable name, never the file path or any
  credential, at most one warning / error line per operation. `Nebu.Media.Storage.archive_bucket/0` needs a bucket name
  only: it never touches credentials or files.

  The full fail-closed matrix (not set, store unavailable, undecryptable, no root secret) is
  `Nebu.Media.StorageSecretsFailClosedTest`.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  Code.require_file("storage_admin_target_support.exs", __DIR__)
  Code.require_file("storage_secrets_support.exs", __DIR__)

  alias Nebu.Media.Storage
  alias Nebu.Media.StorageAdminTargetSupport, as: T
  alias Nebu.Media.StorageSecretsSupport, as: SS

  @missing_path "/nonexistent-nebu-dir-0201/credential-file-path-canary"

  # `capture_log` collects the log of EVERY process of the node, also a detached task of an earlier test (post-login provisioning ->
  # `ensure_personal_room: DB error ...` is a `[warning]`). That one proven foreign line is dropped; every other warning / error line
  # of the node (SecretBox, any key path line, a new Nebu.Web.* line) still counts against the storage / credential path.
  defp own_problem_lines(log) do
    log
    |> String.split("\n")
    |> Enum.filter(fn line ->
      String.contains?(line, ["[warning]", "[error]"]) and not String.contains?(line, "ensure_personal_room:")
    end)
  end

  setup do
    T.isolate!()
    decoy = T.start_stub(tag: :decoy)
    T.decoy_boot_env!(decoy)
    env_stub = T.start_stub(tag: :env_stub)
    saved = T.start_stub(tag: :saved)

    logger_level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: logger_level) end)

    {:ok, env_stub: env_stub, saved: saved}
  end

  defp assert_nothing_sent do
    for tag <- [:decoy, :env_stub, :saved] do
      refute_receive {:s3_accepted, ^tag}, 30
      refute_receive {:s3_request, ^tag, _}, 30
    end
  end

  # Runs the five operations; an exception is reported as a failure of the test (the result is data, never a raise).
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

  defp assert_all_unreadable(results) do
    for {name, result} <- results do
      assert result == {:error, :storage_credentials_unreadable}, "#{name}: #{inspect(result)}"
    end
  end

  describe "an unreadable SECRETS_VAL_MEDIA_STORAGE_*_FILE credential file" do
    for which <- [:access_key_id, :secret_access_key] do
      test "a missing #{which} file: all five operations return an error tuple, nothing is sent, the path is not logged", %{env_stub: env_stub} do
        T.install_row(nil)
        T.install_env(%{"NEBU_MEDIA_STORAGE_ENDPOINT" => T.endpoint(env_stub)})

        {akid_var, secret_var} = T.credential_vars()
        good = T.write_secret_file!("file-credential-0201")

        env =
          case unquote(which) do
            :access_key_id -> %{(akid_var <> "_FILE") => @missing_path, (secret_var <> "_FILE") => good}
            :secret_access_key -> %{(akid_var <> "_FILE") => good, (secret_var <> "_FILE") => @missing_path}
          end

        T.secrets_env!(env)

        log = capture_log([level: :debug], fn -> send(self(), {:results, run_ops()}) end)
        assert_receive {:results, results}
        assert_all_unreadable(results)
        assert_nothing_sent()
        refute log =~ @missing_path, "the credential file path must not be logged (log the variable name only)"
      end
    end

    test "a credential 'file' that is a directory is an error tuple too", %{env_stub: env_stub} do
      T.install_row(nil)
      T.install_env(%{"NEBU_MEDIA_STORAGE_ENDPOINT" => T.endpoint(env_stub)})
      {akid_var, secret_var} = T.credential_vars()
      T.secrets_env!(%{(akid_var <> "_FILE") => System.tmp_dir!(), (secret_var <> "_FILE") => T.write_secret_file!("file-secret-0201")})

      assert_all_unreadable(run_ops())
      assert_nothing_sent()
    end

    test "at most one warning / error line per operation, no secret, path or ciphertext in it", %{env_stub: env_stub} do
      T.install_row(nil)
      T.install_env(%{"NEBU_MEDIA_STORAGE_ENDPOINT" => T.endpoint(env_stub)})
      {akid_var, secret_var} = T.credential_vars()
      T.secrets_env!(%{(akid_var <> "_FILE") => @missing_path, secret_var => "plain-secret-canary-0201"})

      for {name, fun, _expect} <- T.operations() do
        log = capture_log([level: :debug], fn -> assert fun.() == {:error, :storage_credentials_unreadable} end)

        lines = own_problem_lines(log)
        assert length(lines) <= 2, "#{name}: expected at most the Storage line and the Secrets line, got #{length(lines)}:\n#{log}"
        refute log =~ "plain-secret-canary-0201"
        refute log =~ @missing_path
      end
    end

    test "an unreadable file does not matter when the saved row has its own endpoint and its database credentials", %{saved: saved} do
      T.install_row(T.saved_row(%{endpoint: T.endpoint(saved), use_ssl: false, region: "r-2", bucket: "b-2"}))
      T.install_env(%{})
      SS.db_credentials!("ROWAKID0201", "row-secret-0201")

      assert :ok = Storage.put("obj", "x")
      assert T.credential_scope(T.next_request!(:saved)) == {"ROWAKID0201", "r-2"}
    end
  end

  describe "an unreadable at-rest key file (NEBU_INTERNAL_SECRET_FILE)" do
    test "all five operations return an error tuple, nothing is sent, no path in the log", %{saved: saved} do
      T.install_row(T.saved_row(%{endpoint: T.endpoint(saved), use_ssl: false, region: "r-2", bucket: "b-2"}))
      T.install_env(%{})
      SS.db_credentials!("ROWAKID0201", "row-secret-0201")

      # the at-rest key now has to come from a file that cannot be read
      T.delete_env_scoped(:nebu_http, :admin_secret_at_rest)
      T.put_os_env_scoped("NEBU_INTERNAL_SECRET", nil)
      T.put_os_env_scoped("NEBU_INTERNAL_SECRET_FILE", @missing_path)

      log = capture_log([level: :debug], fn -> send(self(), {:results, run_ops()}) end)
      assert_receive {:results, results}
      assert_all_unreadable(results)
      assert_nothing_sent()
      refute log =~ @missing_path
    end
  end

  describe "Storage.archive_bucket/0 does not touch credentials or files" do
    test "an unreadable credential file does not matter", %{env_stub: env_stub} do
      T.install_row(nil)
      T.install_env(%{"NEBU_MEDIA_STORAGE_ENDPOINT" => T.endpoint(env_stub)})
      {akid_var, secret_var} = T.credential_vars()
      T.secrets_env!(%{(akid_var <> "_FILE") => @missing_path, (secret_var <> "_FILE") => @missing_path})

      log = capture_log([level: :debug], fn -> send(self(), {:bucket, Storage.archive_bucket()}) end)

      assert_receive {:bucket, "nebu-media-archive"}
      assert own_problem_lines(log) == [], "archive_bucket/0 must not even try to read a credential: #{log}"
    end

    test "an unreadable at-rest key does not matter, the saved archive bucket is returned", %{saved: saved} do
      T.install_row(T.saved_row(%{endpoint: T.endpoint(saved), bucket: "b-2", archive_bucket: "saved-archive-bucket-0201"}))
      T.install_env(%{})

      log = capture_log([level: :debug], fn -> send(self(), {:bucket, Storage.archive_bucket()}) end)
      assert_receive {:bucket, "saved-archive-bucket-0201"}
      assert own_problem_lines(log) == [], "archive_bucket/0 must not read any credential: #{log}"

      T.delete_env_scoped(:nebu_http, :admin_secret_at_rest)
      T.put_os_env_scoped("NEBU_INTERNAL_SECRET", nil)
      T.put_os_env_scoped("NEBU_INTERNAL_SECRET_FILE", @missing_path)
      assert Storage.archive_bucket() == "saved-archive-bucket-0201"
    end
  end

  describe "the routes stay up" do
    test "a download with an unreadable credential file answers the existing 502 \"Media storage unavailable\"", %{env_stub: env_stub} do
      ctx = T.download_setup!()
      T.install_row(nil)
      T.install_env(%{"NEBU_MEDIA_STORAGE_ENDPOINT" => T.endpoint(env_stub)})
      {akid_var, _secret_var} = T.credential_vars()
      T.secrets_env!(%{(akid_var <> "_FILE") => @missing_path})

      conn = T.get_download(ctx)

      assert conn.status == 502
      assert Jason.decode!(conn.resp_body)["error"] == "Media storage unavailable"
      assert_nothing_sent()
    end
  end
end
