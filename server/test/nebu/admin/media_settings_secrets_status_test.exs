defmodule Nebu.Admin.MediaSettingsSecretsStatusTest do
  @moduledoc """
  ATDD for story `secrets-module/media-storage-consumes-secrets`, AC4 (the storage form) and the form side of AC9.

  `GET /admin/media/settings`: instead of the two input fields (`access_key`, `secret_key`) the Storage Target section shows
  the STATUS of both credentials with a deep link to `/admin/secrets`. "Test Connection" uses the credentials the Secrets
  module resolves and its result never echoes them. Saving never carries a credential.

  ## Markup contract (shared with `e2e/features/admin/media-storage-secrets-status.feature`)

      [data-role="storage-credentials"]                        the status block (inside the Storage Target section)
        a[href="/admin/secrets"]                               deep link to the Secrets page
        [data-role="storage-credential"][data-secret-name=N]   one row per secret (N = media.storage.access_key_id |
                                                               media.storage.secret_access_key); its text names N
          [data-field="source"]   words: "environment" | "database" | "not set"
          [data-field="version"]  the active DB version number ("-" / "n/a" for ENV or unset)
          [data-field="state"]    words: "set" | "not set"
          [data-field="bound"]    words: "yes" | "no" (bound to the current target, AC9)
      when a DB version is older than the last target change the block says
      "Set the credentials again for the new target" (case-insensitive).

  Test Connection answers: a candidate that is not the stored target gets EITHER "Set credentials for this target first"
  (case-insensitive) without a request, OR only the stored target is tested (the story allows both); unusable credentials of
  the stored target give an alert that talks about "credentials".

  Seams as in `Nebu.Admin.MediaSettingsFreshSaveTest` (admin session, strict fetch headers, loader / writer Agent) plus the
  Secrets ENV store / fake DB store behind `Nebu.Secrets`.
  """
  use ExUnit.Case, async: false

  import Plug.Test
  import Plug.Conn

  Code.require_file("../media/storage_admin_target_support.exs", __DIR__)
  Code.require_file("../media/storage_secrets_support.exs", __DIR__)

  alias Nebu.Media.StorageAdminTargetSupport, as: T
  alias Nebu.Media.StorageSecretsSupport, as: SS
  alias Nebu.OAuth.TestSupport, as: OT

  @endpoint Nebu.Admin.Endpoint
  @secret_key_base String.duplicate("nebu-media-secrets-status-test-key-base", 2)
  @page "/admin/media/settings"
  @save "/admin/media/settings/storage"
  @test_connection "/admin/media/settings/storage/test-connection"
  @other_endpoint "93.184.216.35:9000"

  @akid "STATUSAKIDCANARY1101"
  @secret "status-secret-canary-1101"

  defmodule FakeAuditRepo do
    @moduledoc false
    def transaction(fun) when is_function(fun, 0), do: {:ok, fun.()}

    def insert(struct, _opts \\ []) do
      if pid = Application.get_env(:compliance, :__test_secrets_status_pid__), do: send(pid, {:audit_insert, struct})
      {:ok, struct}
    end

    def insert!(struct, opts \\ []), do: elem(insert(struct, opts), 1)
  end

  setup do
    SS.isolate!()
    test_pid = self()
    T.put_env_scoped(:nebu_http, :admin_csrf_bypass, true)
    T.put_env_scoped(:compliance, :repo, FakeAuditRepo)
    T.put_env_scoped(:compliance, :__test_secrets_status_pid__, test_pid)
    T.put_env_scoped(:nebu_http, :media_config_source, fn -> %{} end)
    T.put_env_scoped(:nebu_http, :media_files_storage_key_count_fun, fn -> 0 end)
    T.put_env_scoped(:nebu_http, :media_ssrf_resolver, fn _host -> {:ok, [{93, 184, 216, 34}]} end)

    {:ok, store} = Agent.start_link(fn -> nil end)
    T.put_env_scoped(:nebu_http, :media_storage_config_loader, fn -> Agent.get(store, & &1) end)

    T.put_env_scoped(:nebu_http, :media_storage_config_writer, fn columns, _set_at ->
      Agent.update(store, fn
        nil -> columns
        row -> Map.merge(row, columns)
      end)

      send(test_pid, {:storage_written, columns})
      :ok
    end)

    T.put_env_scoped(:nebu_http, :media_storage_test_connection_fun, fn candidate ->
      send(test_pid, {:tested, candidate})
      :ok
    end)

    {:ok, store: store}
  end

  # ── request helpers ─────────────────────────────────────────────────────────

  defp form(overrides \\ %{}) do
    Map.merge(
      %{
        "endpoint" => SS.env_endpoint(),
        "bucket" => "form-bucket",
        "region" => "form-region",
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
    |> OT.put_strict_fetch_headers()
  end

  defp call(conn), do: @endpoint.call(conn, @endpoint.init([]))
  defp page, do: admin_conn(:get, @page, %{}) |> call()
  defp save(params), do: admin_conn(:post, @save, params) |> put_session("admin_reauth", OT.fresh_marker("admin-1", 0, "auth_time", @page)) |> call()
  defp test_connection(params), do: admin_conn(:post, @test_connection, params) |> call()
  defp saved?(conn), do: conn.status in [302, 303]

  defp doc(conn) do
    {:ok, doc} = Floki.parse_document(conn.resp_body)
    doc
  end

  defp block(conn) do
    assert [block] = Floki.find(doc(conn), ~s([data-role="storage-credentials"])), "the page has no credentials status block"
    block
  end

  defp credential_row(conn, name) do
    case Floki.find(block(conn), ~s([data-role="storage-credential"][data-secret-name="#{name}"])) do
      [row] -> row
      other -> flunk("expected one status row for #{name}, got #{length(other)}")
    end
  end

  defp cell(row, field), do: row |> Floki.find(~s([data-field="#{field}"])) |> Floki.text() |> String.trim()

  defp tested_candidates do
    receive do
      {:tested, candidate} -> [candidate | tested_candidates()]
    after
      0 -> []
    end
  end

  defp written_columns do
    receive do
      {:storage_written, columns} -> [columns | written_columns()]
    after
      0 -> []
    end
  end

  defp db_credentials!(akid_at, secret_at) do
    SS.chain!([SS.fake_db_store()])

    SS.fake_db!(%{
      SS.akid_name() => SS.db_version(2, @akid, akid_at),
      SS.secret_name() => SS.db_version(4, @secret, secret_at)
    })
  end

  # ── AC4: status instead of input fields ─────────────────────────────────────

  describe "AC4: the storage form shows the status of both credentials" do
    @tag ac: "ac4-status-instead-of-input-fields"
    test "no access_key / secret_key input; a status block with a row per secret and a link to /admin/secrets" do
      SS.env_secrets!(%{akid: @akid, secret: @secret})

      conn = page()
      assert conn.status == 200

      doc = doc(conn)
      assert Floki.find(doc, ~s(input[name="access_key"])) == []
      assert Floki.find(doc, ~s(input[name="secret_key"])) == []
      assert Floki.find(doc, ~s(label[for="access_key"])) == []
      assert Floki.find(doc, ~s(label[for="secret_key"])) == []

      block = block(conn)
      rows = Floki.find(block, ~s([data-role="storage-credential"]))
      names = Enum.map(rows, &(&1 |> Floki.attribute("data-secret-name") |> hd()))
      assert Enum.sort(names) == Enum.sort(SS.names())

      assert Floki.find(block, ~s(a[href="/admin/secrets"])) != [], "the status links to /admin/secrets"
      assert Floki.find(doc, "h3") |> Enum.any?(&(Floki.text(&1) =~ ~r/credentials/i))
    end

    @tag ac: "ac4-status-from-environment"
    test "credentials from the environment: source \"environment\", state \"set\", bound \"yes\", written in words, no value anywhere" do
      SS.env_secrets!(%{akid: @akid, secret: @secret})

      conn = page()

      for name <- SS.names() do
        row = credential_row(conn, name)
        assert Floki.text(row) =~ name, "the row names the secret"
        assert cell(row, "source") =~ ~r/environment/i
        assert cell(row, "state") =~ ~r/\bset\b/i
        refute cell(row, "state") =~ ~r/not set/i
        assert cell(row, "bound") =~ ~r/\byes\b/i
      end

      refute conn.resp_body =~ @akid
      refute conn.resp_body =~ @secret
    end

    @tag ac: "ac4-status-unset"
    test "credentials that are not set: state \"not set\" for both (status is words, not colour)" do
      conn = page()

      for name <- SS.names() do
        row = credential_row(conn, name)
        assert cell(row, "state") =~ ~r/not set/i
        assert cell(row, "source") != ""
        assert cell(row, "bound") != ""
      end
    end

    @tag ac: "ac4-status-from-database"
    test "credentials from the database: source \"database\", the version numbers, bound \"yes\" for a target without a recorded change" do
      db_credentials!(SS.at(-30), SS.at(-20))

      conn = page()

      akid_row = credential_row(conn, SS.akid_name())
      secret_row = credential_row(conn, SS.secret_name())

      assert cell(akid_row, "source") =~ ~r/database/i
      assert cell(akid_row, "version") =~ "2"
      assert cell(secret_row, "version") =~ "4"
      assert cell(akid_row, "bound") =~ ~r/\byes\b/i
      assert cell(secret_row, "bound") =~ ~r/\byes\b/i
      refute conn.resp_body =~ @akid
      refute conn.resp_body =~ @secret
    end

    @tag ac: "ac4-status-bound-to-the-current-target"
    test "a DB version older than the last target change: bound \"no\" and the hint to set the credentials again", %{store: store} do
      db_credentials!(SS.at(1), SS.at(2))
      Agent.update(store, fn _ -> SS.saved_row(%{endpoint: @other_endpoint, target_changed_at: SS.at(3)}) end)

      conn = page()

      for name <- SS.names() do
        assert cell(credential_row(conn, name), "bound") =~ ~r/\bno\b/i
      end

      assert Floki.text(block(conn)) =~ ~r/set the credentials again for the new target/i
    end

    @tag ac: "ac4-status-bound-to-the-current-target"
    test "ENV credentials with a saved row that points to another target: bound \"no\"", %{store: store} do
      SS.env_secrets!(%{akid: @akid, secret: @secret})
      Agent.update(store, fn _ -> SS.saved_row(%{endpoint: @other_endpoint}) end)

      conn = page()

      for name <- SS.names() do
        assert cell(credential_row(conn, name), "bound") =~ ~r/\bno\b/i
      end
    end
  end

  # ── AC4 / AC9.4: Test Connection ────────────────────────────────────────────

  describe "AC4: Test Connection uses the resolved credentials and never echoes them" do
    @tag ac: "ac4-test-connection-button-stays"
    test "the form keeps a Test Connection button that posts to the test-connection route" do
      conn = page()

      assert Floki.find(doc(conn), ~s(button[formaction="#{@test_connection}"])) != []
    end

    @tag ac: "ac4-test-connection-uses-resolved-credentials"
    test "the stored target is tested with the Secrets credentials; the page shows the result and no credential" do
      SS.env_secrets!(%{akid: @akid, secret: @secret})

      conn = test_connection(form())

      assert conn.status == 200
      assert_received {:tested, tested}
      assert SS.plain(tested.access_key) == @akid
      assert SS.plain(tested.secret_key) == @secret
      assert conn.resp_body =~ "Connection succeeded."
      refute conn.resp_body =~ @akid
      refute conn.resp_body =~ @secret
    end

    @tag ac: "ac4-test-connection-never-echoes-credentials"
    test "a failing test shows the generic failure and no credential, no stored value in any form field" do
      SS.env_secrets!(%{akid: @akid, secret: @secret})
      test_pid = self()

      T.put_env_scoped(:nebu_http, :media_storage_test_connection_fun, fn candidate ->
        send(test_pid, {:tested, candidate})
        {:error, {:http_error, 403}}
      end)

      conn = test_connection(form())

      assert_received {:tested, tested}
      assert SS.plain(tested.access_key) == @akid, "the test ran with the resolved credentials"
      assert conn.status == 200
      assert Floki.find(doc(conn), ~s(p.alert[role="alert"])) != []
      refute conn.resp_body =~ @akid
      refute conn.resp_body =~ @secret
      refute Enum.any?(Floki.find(doc(conn), "input"), fn input -> Floki.attribute(input, "value") |> Enum.any?(&(&1 in [@akid, @secret])) end)
    end

    @tag ac: "ac9-4-form-test-connection-other-endpoint"
    test "a candidate endpoint that is not the stored target: a reason without a request, OR only the stored target is tested; never a request to the candidate" do
      SS.env_secrets!(%{akid: @akid, secret: @secret})

      conn = test_connection(form(%{"endpoint" => @other_endpoint}))

      assert conn.status == 200
      tested = tested_candidates()
      assert Enum.all?(tested, &(String.downcase(&1.endpoint) == SS.env_endpoint())), "the candidate endpoint must never be tested with the stored credentials"

      reason_without_request? =
        tested == [] and Floki.text(doc(conn)) =~ ~r/set (the )?credentials for this target first/i

      only_stored_target_tested? = tested != [] and conn.resp_body =~ "Connection succeeded."

      assert reason_without_request? or only_stored_target_tested?,
             "expected the reason \"Set credentials for this target first\" (no request) or a test of the stored target only"

      refute conn.resp_body =~ @akid
      refute conn.resp_body =~ @secret
    end

    @tag ac: "ac9-4-form-test-connection-unusable-credentials"
    test "unusable credentials of the stored target: an alert about the credentials, no request" do
      conn = test_connection(form())

      assert conn.status == 200
      refute_received {:tested, _}
      assert [alert] = Floki.find(doc(conn), ~s(p.alert[role="alert"]))
      assert Floki.text(alert) =~ ~r/credentials/i
    end
  end

  # ── AC3 / AC9.1 / AC9.2 through the form ────────────────────────────────────

  describe "the save never carries a credential and a changed target unbinds older DB credentials" do
    @tag ac: "ac3-form-save-carries-no-credential"
    test "credential fields posted by an old client are not written (no *_encrypted column) and not echoed" do
      conn = save(form(%{"access_key" => "TYPEDAKID1102", "secret_key" => "typed-secret-1102"}))

      for columns <- written_columns() do
        refute Map.has_key?(columns, "access_key_encrypted")
        refute Map.has_key?(columns, "secret_key_encrypted")
      end

      refute conn.resp_body =~ "TYPEDAKID1102"
      refute conn.resp_body =~ "typed-secret-1102"
    end

    @tag ac: "ac9-1-form-save-records-target-change"
    test "changing the endpoint without any key saves, records target_changed_at, and older DB credentials are then shown as unbound" do
      db_credentials!(SS.at(-5), SS.at(-5))
      assert cell(credential_row(page(), SS.akid_name()), "bound") =~ ~r/\byes\b/i

      conn = save(form(%{"endpoint" => @other_endpoint}))

      assert saved?(conn), "status #{conn.status}: #{conn.resp_body}"
      assert_received {:audit_insert, _}
      assert [%{"target_changed_at" => %DateTime{}} = columns] = written_columns()
      assert columns["endpoint"] == @other_endpoint

      after_save = page()

      for name <- SS.names() do
        assert cell(credential_row(after_save, name), "bound") =~ ~r/\bno\b/i
      end

      assert Floki.text(block(after_save)) =~ ~r/set the credentials again for the new target/i
    end

    @tag ac: "ac9-2-form-set-again-binds-the-credentials"
    test "credentials set again after the target change (newer versions) are shown as bound" do
      db_credentials!(SS.at(-5), SS.at(-5))
      assert saved?(save(form(%{"endpoint" => @other_endpoint})))

      later = DateTime.add(DateTime.utc_now(), 3_600, :second)
      db_credentials!(later, later)

      conn = page()

      for name <- SS.names() do
        assert cell(credential_row(conn, name), "bound") =~ ~r/\byes\b/i
      end

      refute Floki.text(block(conn)) =~ ~r/set the credentials again for the new target/i
    end
  end
end
