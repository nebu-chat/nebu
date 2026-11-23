defmodule Nebu.Admin.MediaSettingsStorageErrorsTest do
  @moduledoc """
  How the storage settings form reports a refused save (story `media-storage-uses-admin-config`, reworked by
  `media-storage-consumes-secrets`: the form has no credential fields any more, so the `:secret_required` /
  `:key_pair_required` refusals, the key hints and the key-driven re-renders are gone; the credential status block is
  `Nebu.Admin.MediaSettingsSecretsStatusTest`; setup as `Nebu.Admin.MediaSettingsFreshSaveTest`):

  * The invalid-endpoint Save error is rendered INSIDE the Storage Target section, in the position of the Test Connection
    result and before the form, as `<p id="media-storage-error" role="alert" tabindex="-1" autofocus class="alert alert-error ...">`,
    and the field it is about (#endpoint) carries `aria-invalid="true"` and `aria-describedby="media-storage-error"`. A normal
    GET and a successful save show none of that.
  * The orphan-risk alert no longer talks about keys, and the confirmation (checkbox, ticked) survives the re-render of a
    refused save so that the next submit passes.
  * A save never writes a credential column and filters unchanged fields; a changed endpoint writes `target_changed_at`.
  """
  use ExUnit.Case, async: false

  import Plug.Test
  import Plug.Conn

  alias Nebu.Media.StorageAdminTargetSupport, as: S
  alias Nebu.Media.StorageConfig
  alias Nebu.OAuth.TestSupport, as: T

  Code.require_file("../media/storage_admin_target_support.exs", __DIR__)

  @endpoint Nebu.Admin.Endpoint
  @secret_key_base String.duplicate("nebu-media-storage-errors-test-key-base", 2)
  @page "/admin/media/settings"
  @save "/admin/media/settings/storage"
  @test_connection "/admin/media/settings/storage/test-connection"

  @env_endpoint "storage.example.test:9000"
  @other_endpoint "93.184.216.35:9000"

  defmodule FakeAuditRepo do
    @moduledoc false
    def transaction(fun) when is_function(fun, 0), do: {:ok, fun.()}

    def insert(struct, _opts \\ []) do
      if pid = Application.get_env(:compliance, :__test_storage_errors_pid__), do: send(pid, {:audit_insert, struct})
      {:ok, struct}
    end

    def insert!(struct, opts \\ []), do: elem(insert(struct, opts), 1)
  end

  setup do
    S.isolate!()
    test_pid = self()
    S.put_env_scoped(:nebu_http, :admin_csrf_bypass, true)
    S.put_env_scoped(:compliance, :repo, FakeAuditRepo)
    S.put_env_scoped(:compliance, :__test_storage_errors_pid__, test_pid)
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

    S.credentials!("ENVAKIDERRORS1301", "env-secret-errors-1301")

    {:ok, store: store}
  end

  defp stored(store, attrs), do: Agent.update(store, fn _ -> S.saved_row(attrs) end)

  defp keyed(endpoint), do: %{endpoint: endpoint, use_ssl: false, bucket: "stored-bucket", region: "stored-region"}

  defp form(overrides \\ %{}) do
    Map.merge(
      %{
        "endpoint" => @env_endpoint,
        "bucket" => "stored-bucket",
        "region" => "stored-region",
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
  defp save(params), do: admin_conn(:post, @save, params) |> with_marker() |> call()
  defp test_connection(params), do: admin_conn(:post, @test_connection, params) |> call()
  defp page, do: admin_conn(:get, @page, %{}) |> call()

  defp doc(conn) do
    {:ok, doc} = Floki.parse_document(conn.resp_body)
    doc
  end

  defp squish(text), do: text |> String.replace(~r/\s+/, " ") |> String.trim()
  defp text_of(nodes), do: nodes |> Floki.text() |> squish()
  defp error_nodes(doc), do: Floki.find(doc, "p#media-storage-error")
  defp alert_texts(doc), do: doc |> Floki.find("p[role=alert]") |> Enum.map(&text_of([&1]))

  defp attr(doc, selector, name), do: doc |> Floki.find(selector) |> Floki.attribute(name)

  defp assert_nothing_persisted do
    refute_received {:storage_written, _}
    refute_received {:audit_insert, _}
  end

  describe "Q - a refused save is reported inside the Storage Target section, with aria and focus hooks" do
    test "invalid endpoint: p#media-storage-error (role alert, tabindex -1, autofocus) before the form, aria-invalid on #endpoint", %{store: store} do
      stored(store, keyed(@env_endpoint))

      conn = save(form(%{"endpoint" => "93.184.216.35:9000/path"}))
      assert conn.status == 200
      doc = doc(conn)

      assert [error] = error_nodes(doc)
      assert Floki.attribute(error, "role") == ["alert"]
      assert Floki.attribute(error, "tabindex") == ["-1"]
      assert Floki.attribute([error], "autofocus") != []
      assert "alert-error" in (error |> Floki.attribute("class") |> List.first() |> String.split())
      assert text_of([error]) == StorageConfig.describe_invalid_endpoint("93.184.216.35:9000/path")

      # in the Storage Target section: after its heading, before the form (the position of the Test Connection result)
      body = conn.resp_body
      {h2, _} = :binary.match(body, "Storage Target")
      {p, _} = :binary.match(body, ~s(id="media-storage-error"))
      {form, _} = :binary.match(body, ~s(id="media-storage-form"))
      assert h2 < p and p < form

      assert attr(doc, "input#endpoint", "aria-invalid") == ["true"]
      assert attr(doc, "input#endpoint", "aria-describedby") == ["media-storage-error"]
      assert attr(doc, "input#bucket", "aria-invalid") == []

      assert_nothing_persisted()
    end

    test "a template that is invalid is refused by the save as before (nothing written)", %{store: store} do
      stored(store, keyed(@env_endpoint))

      conn = save(form(%{"s3_key_prefix_template" => "no-media-id-placeholder"}))
      assert conn.status == 200
      refute conn.resp_body =~ "Storage settings saved"
      assert_nothing_persisted()
    end

    test "a normal GET and a Test Connection result show none of it", %{store: store} do
      stored(store, keyed(@env_endpoint))

      for conn <- [page(), test_connection(form())] do
        doc = doc(conn)
        assert error_nodes(doc) == []
        assert Floki.find(doc, "[aria-invalid]") == []
        refute conn.resp_body =~ "media-storage-error"
      end
    end

    test "a successful save redirects and renders no error", %{store: store} do
      stored(store, keyed(@env_endpoint))
      conn = save(form(%{"bucket" => "renamed-bucket"}))
      assert conn.status in [302, 303]
      refute conn.resp_body =~ "media-storage-error"
    end
  end

  describe "T - the orphan-risk round trip" do
    setup %{store: store} do
      S.put_env_scoped(:nebu_http, :media_files_storage_key_count_fun, fn -> 5 end)
      stored(store, keyed(@env_endpoint))
      :ok
    end

    test "the orphan alert no longer asks for keys, the checkbox is not ticked" do
      conn = save(form(%{"endpoint" => @other_endpoint}))

      assert conn.status == 200
      doc = doc(conn)
      assert Enum.any?(alert_texts(doc), &String.contains?(&1, "5 existing file(s)")), inspect(alert_texts(doc))
      refute Enum.any?(alert_texts(doc), &String.contains?(&1, "access key")), inspect(alert_texts(doc))
      assert attr(doc, "input#confirm_orphan_risk", "checked") == []
      assert_nothing_persisted()
    end

    test "ticked with an invalid endpoint: the re-render keeps the confirmation (rendered and ticked); the corrected submit is saved" do
      conn = save(form(%{"endpoint" => "93.184.216.35:9000/path", "confirm_orphan_risk" => "true"}))

      assert conn.status == 200
      doc = doc(conn)
      assert [_error] = error_nodes(doc)
      assert attr(doc, "input#confirm_orphan_risk", "checked") != [], "the ticked confirmation must stay ticked"
      assert Enum.any?(alert_texts(doc), &String.contains?(&1, "5 existing file(s)")), "the orphan warning stays visible"
      assert_nothing_persisted()

      conn = save(form(%{"endpoint" => @other_endpoint, "confirm_orphan_risk" => "true"}))
      assert conn.status in [302, 303]
      assert_received {:storage_written, %{"endpoint" => @other_endpoint, "target_changed_at" => %DateTime{}} = columns}
      refute Map.has_key?(columns, "access_key_encrypted")
    end
  end

  describe "U - a save writes only what changed" do
    test "no keys: unchanged fields are filtered (only the changed bucket is written), no credential column", %{store: store} do
      stored(store, keyed(@env_endpoint))

      conn = save(form(%{"bucket" => "renamed-bucket"}))

      assert conn.status in [302, 303]
      assert_received {:storage_written, columns}
      assert columns["bucket"] == "renamed-bucket"
      refute Map.has_key?(columns, "endpoint")
      refute Map.has_key?(columns, "use_ssl")
      refute Map.has_key?(columns, "access_key_encrypted")
      refute Map.has_key?(columns, "target_changed_at")
    end

    test "a changed endpoint writes the endpoint and the target change time", %{store: store} do
      stored(store, keyed(@env_endpoint))

      conn = save(form(%{"endpoint" => @other_endpoint}))

      assert conn.status in [302, 303]
      assert_received {:storage_written, %{"endpoint" => @other_endpoint, "target_changed_at" => %DateTime{}}}
    end
  end
end
