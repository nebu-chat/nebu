defmodule Nebu.Admin.MediaSettingsFreshSaveTest do
  @moduledoc """
  The storage settings form (`POST /admin/media/settings/storage`, `.../storage/test-connection`, `GET
  /admin/media/settings`) together with the operational calls (story `media-storage-uses-admin-config`, reworked by
  `media-storage-consumes-secrets`: the form has no key fields, the credentials come from `Nebu.Secrets`):

  * A FIRST save on a fresh config that keeps the environment's own endpoint and Use SSL and only changes the bucket,
    region or key prefix template must not break the media: the next `Nebu.Media.Storage` calls succeed, signed with the
    environment credentials (the row's endpoint is the environment's own target).
  * Credential params posted by an old client are ignored: never written, never echoed.
  * The re-render for an invalid endpoint keeps the TYPED non-secret values (endpoint, bucket, region, Use SSL, template).
  * Test Connection for a saved endpoint without usable credentials never calls the test function.

  Seams as in `Nebu.Admin.MediaSettingsStorageSaveTest`; the written row is kept in an Agent so the saved config is read back.
  """
  use ExUnit.Case, async: false

  import Plug.Test
  import Plug.Conn

  alias Nebu.Media.Storage
  alias Nebu.Media.StorageAdminTargetSupport, as: S
  alias Nebu.OAuth.TestSupport, as: T

  Code.require_file("../media/storage_admin_target_support.exs", __DIR__)

  @endpoint Nebu.Admin.Endpoint
  @secret_key_base String.duplicate("nebu-media-fresh-save-test-key-base", 2)
  @page "/admin/media/settings"
  @save "/admin/media/settings/storage"
  @test_connection "/admin/media/settings/storage/test-connection"

  @env_endpoint "storage.example.test:9000"
  @env_akid "ENVAKIDFRESH1201"
  @env_secret "env-secret-fresh-1201"

  defmodule FakeAuditRepo do
    @moduledoc false
    def transaction(fun) when is_function(fun, 0), do: {:ok, fun.()}

    def insert(struct, _opts \\ []) do
      if pid = Application.get_env(:compliance, :__test_fresh_save_pid__), do: send(pid, {:audit_insert, struct})
      {:ok, struct}
    end

    def insert!(struct, opts \\ []), do: elem(insert(struct, opts), 1)
  end

  setup do
    S.isolate!()
    test_pid = self()
    S.put_env_scoped(:nebu_http, :admin_csrf_bypass, true)
    S.put_env_scoped(:compliance, :repo, FakeAuditRepo)
    S.put_env_scoped(:compliance, :__test_fresh_save_pid__, test_pid)
    S.put_env_scoped(:nebu_http, :media_config_source, fn -> %{} end)
    S.put_env_scoped(:nebu_http, :media_files_storage_key_count_fun, fn -> 0 end)
    S.put_env_scoped(:nebu_http, :media_ssrf_resolver, fn _host -> {:ok, [{93, 184, 216, 34}]} end)

    {:ok, store} = Agent.start_link(fn -> nil end)

    S.put_env_scoped(:nebu_http, :media_storage_config_loader, fn -> Agent.get(store, & &1) end)

    S.put_env_scoped(:nebu_http, :media_storage_config_writer, fn columns, _set_at ->
      Agent.update(store, fn
        nil -> columns
        row -> Map.merge(row, columns)
      end)

      send(test_pid, {:storage_written, columns})
      :ok
    end)

    S.put_env_scoped(:nebu_http, :media_storage_test_connection_fun, fn candidate ->
      send(test_pid, {:tested, candidate})
      :ok
    end)

    S.install_env(%{
      "NEBU_MEDIA_STORAGE_ENDPOINT" => @env_endpoint,
      "NEBU_MEDIA_STORAGE_USE_SSL" => "false",
      "NEBU_S3_REGION" => "env-region-1"
    })

    S.credentials!(@env_akid, @env_secret)

    {:ok, store: store}
  end

  defp stored(store, attrs), do: Agent.update(store, fn _ -> S.saved_row(attrs) end)

  defp form(overrides \\ %{}) do
    Map.merge(
      %{
        "endpoint" => @env_endpoint,
        "bucket" => "fresh-bucket",
        "region" => "fresh-region",
        "use_ssl" => "false",
        "s3_key_prefix_template" => "{media_id}",
        "archive_bucket" => "",
        "iam_endpoint" => "",
        "sts_endpoint" => ""
      },
      overrides
    )
  end

  defp admin_conn(method, path, params) do
    %{conn(method, path) | secret_key_base: @secret_key_base}
    |> @endpoint.admin_session([])
    |> fetch_session()
    |> put_session("current_user", %{"admin" => true, "sub" => "admin-1", "matrix_user_id" => "@admin:test.local"})
    |> Map.put(:body_params, params)
    |> Map.put(:params, params)
    |> T.put_strict_fetch_headers()
  end

  defp with_marker(conn), do: put_session(conn, "admin_reauth", T.fresh_marker("admin-1", 0, "auth_time", @page))
  defp call(conn), do: @endpoint.call(conn, @endpoint.init([]))
  defp marker_kept?(conn), do: conn.private.plug_session["admin_reauth"] != nil
  defp save(params), do: admin_conn(:post, @save, params) |> with_marker() |> call()
  defp saved?(conn), do: conn.status in [302, 303]

  defp assert_nothing_persisted do
    refute_received {:storage_written, _}
    refute_received {:audit_insert, _}
  end

  defp doc(conn) do
    {:ok, doc} = Floki.parse_document(conn.resp_body)
    doc
  end

  defp akid(headers) do
    auth = Enum.find_value(headers, fn {k, v} -> if String.downcase(k) == "authorization", do: v end) || ""

    case Regex.run(~r/Credential=([^\/]+)\/[^\/]+\/([^\/]+)\//, auth) do
      [_, id, region] -> {id, region}
      _ -> nil
    end
  end

  describe "a first save on a fresh config that keeps the environment's own target" do
    test "bucket, region and template changed, blank keys: saved, and the next storage calls work with the environment credentials" do
      S.use_recording_client!()

      conn = save(form(%{"s3_key_prefix_template" => "{year}/{media_id}"}))

      assert saved?(conn), "status #{conn.status}: #{conn.resp_body}"
      assert_received {:storage_written, columns}
      assert columns["endpoint"] == @env_endpoint
      refute Map.has_key?(columns, "access_key_encrypted")

      assert :ok = Storage.put("obj", "x")
      assert_receive {:http_request, :put, url, headers, _}, 1_000
      assert URI.parse(url).host == "storage.example.test"
      assert URI.parse(url).path == "/fresh-bucket/obj"
      assert akid(headers) == {@env_akid, "fresh-region"}

      assert {:ok, _} = Storage.get("obj")
      assert_receive {:http_request, :get, _, headers, _}, 1_000
      assert akid(headers) == {@env_akid, "fresh-region"}
    end
  end

  describe "credential params posted by an old client" do
    test "are ignored: no credential column is written, nothing is echoed, the save works", %{store: store} do
      stored(store, %{endpoint: @env_endpoint, use_ssl: false, bucket: "stored-bucket", region: "r"})

      conn = save(form(%{"bucket" => "renamed-bucket", "access_key" => "TYPEDAKID1201", "secret_key" => "typed-secret-1201"}))

      assert saved?(conn)
      assert_received {:storage_written, columns}
      refute Map.has_key?(columns, "access_key_encrypted")
      refute Map.has_key?(columns, "secret_key_encrypted")
      refute conn.resp_body =~ "TYPEDAKID1201"
      refute conn.resp_body =~ "typed-secret-1201"
    end

    test "a save without any key is a normal save (the marker is consumed)", %{store: store} do
      stored(store, %{endpoint: @env_endpoint, use_ssl: false, bucket: "stored-bucket", region: "r"})
      conn = save(form(%{"bucket" => "renamed-bucket"}))
      assert saved?(conn)
      refute marker_kept?(conn)
    end
  end

  describe "the re-render keeps the typed non-secret values" do
    setup %{store: store} do
      stored(store, %{endpoint: @env_endpoint, use_ssl: false, bucket: "stored-bucket", region: "stored-region"})
      :ok
    end

    defp assert_typed_values_kept(conn, endpoint) do
      assert conn.status == 200
      doc = doc(conn)
      assert Floki.attribute(doc, ~s(input[name="endpoint"]), "value") == [endpoint]
      assert Floki.attribute(doc, ~s(input[name="bucket"]), "value") == ["typed-bucket"]
      assert Floki.attribute(doc, ~s(input[name="region"]), "value") == ["typed-region"]
      assert Floki.attribute(doc, ~s(input[name="s3_key_prefix_template"]), "value") == ["{year}/{media_id}"]
      assert Floki.attribute(doc, ~s(input[name="use_ssl"]), "checked") != []
      refute conn.resp_body =~ "TYPEDKEYCANARY1201"
      refute conn.resp_body =~ "typed-secret-canary-1201"
    end

    @typed %{"bucket" => "typed-bucket", "region" => "typed-region", "use_ssl" => "true", "s3_key_prefix_template" => "{year}/{media_id}"}

    test "an invalid endpoint (with credential params of an old client)" do
      conn = save(form(Map.merge(@typed, %{"endpoint" => "93.184.216.35:9000/path", "access_key" => "TYPEDKEYCANARY1201", "secret_key" => "typed-secret-canary-1201"})))
      assert conn.resp_body =~ ~s(role="alert")
      assert_typed_values_kept(conn, "93.184.216.35:9000/path")
      assert_nothing_persisted()
    end
  end

  describe "Test Connection" do
    test "a saved endpoint that is not the environment's and has no credentials of its own: an alert, the test function is never called", %{store: store} do
      stored(store, %{endpoint: "93.184.216.35:9000", use_ssl: false, bucket: "b", region: "r"})

      conn = admin_conn(:post, @test_connection, form(%{"endpoint" => "93.184.216.35:9000"})) |> call()

      assert conn.status == 200
      assert conn.resp_body =~ ~s(role="alert")
      refute_received {:tested, _}
    end

    test "the environment's own endpoint: the test runs with the environment credentials", %{store: store} do
      stored(store, %{endpoint: @env_endpoint, use_ssl: false, bucket: "b", region: "r"})

      conn = admin_conn(:post, @test_connection, form()) |> call()

      assert conn.status == 200
      assert_received {:tested, tested}
      assert Nebu.Secrets.Secret.expose(tested.access_key) == @env_akid
      assert Nebu.Secrets.Secret.expose(tested.secret_key) == @env_secret
    end
  end
end
