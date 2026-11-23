defmodule Nebu.Admin.SecretsLiveTest do
  @moduledoc """
  RED-phase ATDD tests for story `secrets-admin-ui` (epic `secrets-module`, ADR-033 section 4).

  Story: docs/stories/secrets-module/03-secrets-admin-ui.md

  Covers the LiveView page `GET /admin/secrets` and `GET /admin/secrets/:name/history`
  (`Nebu.Admin.SecretsLive`): AC1 (list), AC2 (form markup), AC3 (ENV-locked state), AC4 (history,
  revoke, no delete), AC5 (roles, enforced in the event handlers), AC6 (reveal), AC7 (explicit revoke
  confirm), AC8 (markup that does not rely on colour / labels), AC9 (socket assigns).
  The POST that SETS a value (`Nebu.Admin.SecretsController`) is in `secrets_controller_test.exs`.

  ## Contract chosen by these tests (the story leaves it open; ADR-018: SQL stays in `Nebu.Secrets`)

    * Routes (inside the admin router, behind `Nebu.Admin.Auth`):
      `live "/secrets", SecretsLive, :index`, `live "/secrets/:name/history", SecretsLive, :history`,
      `post "/secrets/:name", SecretsController, :put`. There is NO delete route and NO plain HTTP route
      for revoke / reveal.
    * Set is a plain HTTP POST (form field `secret[value]`, `_csrf_token`), NOT a LiveView event, so a
      submitted value never travels in LiveView event params / websocket frames / LiveView telemetry.
      Revoke and reveal are LiveView events. A value is NEVER put into the LiveView at all, except the
      one reveal render.
    * Roles: the admin session map `current_user` carries `"role"` = `"admin"` | `"compliance"` | other.
      An `admin` session has `"admin" => true` (the existing admin-group gate); a `compliance` session is
      what the compliance officer gets from the IdP (`"admin" => false`, `"role" => "compliance"`): the
      secrets routes must accept it (they are not behind the plain `:require_admin` plug), every OTHER
      session (role not admin/compliance) gets `403`, an unauthenticated one the usual login redirect.
      The audit actor is `current_user["matrix_user_id"]` (+ `role` for reveal).
    * Markup hooks (like the other admin pages): `[data-page="secrets"]`; one row per secret
      `[data-role="secret-row"][data-secret-name=NAME]` with cells `[data-field=label|source|version|
      fingerprint|required|not-after|status-text]`; the set form `form[action="/admin/secrets/NAME"]
      [method=post]` with `input[name="secret[value]"]`; history rows
      `[data-role="secret-version-row"][data-version=N]` with `[data-field=version|created-by|created-at|
      state]`; revoke starts at `phx-click="request_revoke"` (`phx-value-name`, `phx-value-version`), the
      confirm dialog is `[data-role="revoke-confirm"][role="dialog"]` with the button
      `phx-click="confirm_revoke"` and a cancel `phx-click="cancel_revoke"`; reveal is
      `phx-click="reveal"` (`phx-value-name`), the revealed value is rendered once.
    * Event names: `request_revoke`, `confirm_revoke`, `cancel_revoke`, `reveal`.

  ## Re-runnable on a dirty database

  `secrets` / `secret_versions` rows are immutable and never deleted: every test asserts RELATIVE
  versions (reads the current state first). Registered names come from `config/test.exs`.

  Needs `make test-integration` (live Nebu.Repo, NEBU_DB_URL); excluded from unit runs.
  """

  use ExUnit.Case, async: false

  @moduletag :integration

  import Phoenix.LiveViewTest
  import Phoenix.ConnTest
  import Nebu.Secrets.TestSupport

  alias Nebu.Secrets

  @endpoint Nebu.Admin.Endpoint
  @skb String.duplicate("nebu-secrets-live-test-key", 3)

  @plain "test.alpha.plain_key"
  @required "test.alpha.required_key"
  @env_name "test.beta.ui_env"

  setup do
    ensure_repo!()
    isolate!()
    Nebu.Release.migrate()
    Nebu.Admin.DB.upsert_server_config(%{"bootstrap_completed" => "true"})
    set_flags!(allow_read: false)
    :ok
  end

  # ── helpers ───────────────────────────────────────────────────────────────

  defp set_flags!(opts) do
    config!(
      stores: [db_store()],
      allow_env_overwrite: false,
      allow_read: Keyword.get(opts, :allow_read, false),
      posture: "normal"
    )
  end

  defp user_for(:admin), do: %{"admin" => true, "role" => "admin", "sub" => "sub-admin", "matrix_user_id" => "@admin:test.local"}

  # A compliance session as normal_callback/4 writes it: session_exp and refresh_grace_exp are always present (the on_mount
  # compliance branch refuses a session without an integer session_exp).
  defp user_for(:compliance) do
    now = System.system_time(:second)

    %{
      "admin" => false,
      "role" => "compliance",
      "sub" => "sub-auditor",
      "matrix_user_id" => "@auditor:test.local",
      "session_exp" => now + 3600,
      "refresh_grace_exp" => now + 3780
    }
  end

  defp user_for(:other), do: %{"admin" => false, "role" => "user", "sub" => "sub-user", "matrix_user_id" => "@user:test.local"}

  defp session_conn(path, role) do
    conn = %{Plug.Test.conn(:get, path) | secret_key_base: @skb} |> Nebu.Admin.Endpoint.admin_session([]) |> Plug.Conn.fetch_session()
    if role == :none, do: conn, else: Plug.Conn.put_session(conn, "current_user", user_for(role))
  end

  defp sent(path, role), do: path |> session_conn(role) |> @endpoint.call(@endpoint.init([]))

  defp mount(path, role) do
    # same pattern as media_live_test.exs: dispatch the signed-session request first, then connect the LiveView to the SENT conn
    conn = sent(path, role)
    assert conn.status == 200, "GET #{path} as #{role} answered #{conn.status}"
    {:ok, view, html} = live(conn)
    {view, html}
  end

  defp history_path(name), do: "/admin/secrets/#{name}/history"

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  defp put!(name) do
    value = unique_value("ui")
    assert {:ok, %{version: version, fingerprint: fp}} = Secrets.put(name, value, admin_actor())
    %{version: version, fingerprint: fp, value: value}
  end

  defp parse!(html) do
    {:ok, doc} = Floki.parse_document(html)
    doc
  end

  defp row!(html, name) do
    case html |> parse!() |> Floki.find(~s([data-role="secret-row"][data-secret-name="#{name}"])) do
      [row | _] -> row
      [] -> flunk("no [data-role=secret-row][data-secret-name=#{name}] in the page")
    end
  end

  defp version_row!(html, version) do
    case html |> parse!() |> Floki.find(~s([data-role="secret-version-row"][data-version="#{version}"])) do
      [row | _] -> row
      [] -> flunk("no [data-role=secret-version-row][data-version=#{version}] in the history page")
    end
  end

  defp field(node, name), do: node |> Floki.find(~s([data-field="#{name}"])) |> Floki.text() |> String.trim()

  defp count_audit(action, name), do: length(audit_db_rows(action, name))

  # Leaves exactly ONE non-revoked version (the newest) so the "last version of a required secret" case is real.
  defp reduce_to_single_version!(name) do
    %{version: newest} = put!(name)

    for %{version: v, revoked_at: nil} <- versions(name), v != newest do
      assert {:ok, _} = Secrets.revoke(name, v, compliance_actor())
    end

    newest
  end

  defp request_and_confirm_revoke(view, name, version) do
    params = %{"name" => name, "version" => Integer.to_string(version)}
    render_hook(view, "request_revoke", params)
    render_hook(view, "confirm_revoke", params)
  end

  # ══════════════════════════════════════════════════════════════════════════
  # AC1: list
  # ══════════════════════════════════════════════════════════════════════════

  describe "AC1: list at /admin/secrets" do
    test "lists EVERY registered secret with its label, grouped by module.function" do
      {_view, html} = mount("/admin/secrets", :admin)

      assert html =~ ~s(data-page="secrets")

      for entry <- Secrets.list() do
        row = row!(html, entry.name)
        assert field(row, "label") =~ entry.label
      end

      # grouped by "module.function" (first two name parts): both test groups appear as group headings
      assert html =~ "test.alpha"
      assert html =~ "test.beta"
    end

    test "a database-sourced secret shows source, active version, fingerprint and the required badge" do
      %{version: v, fingerprint: fp} = put!(@required)
      {_view, html} = mount("/admin/secrets", :admin)

      row = row!(html, @required)
      assert field(row, "source") =~ ~r/database/i
      assert field(row, "version") =~ Integer.to_string(v)
      assert field(row, "fingerprint") =~ fp
      assert field(row, "required") =~ ~r/required/i

      optional = row!(html, "test.beta.small")
      refute field(optional, "required") =~ ~r/required/i
    end

    test "a secret nobody provided is shown as unset (text, not only colour)" do
      config!(stores: [env_store()])
      {_view, html} = mount("/admin/secrets", :admin)

      row = row!(html, @plain)
      assert field(row, "source") =~ ~r/unset/i
      assert field(row, "fingerprint") == ""
    end

    test "the not_after cell is absent while no expiry is known" do
      put!(@plain)
      {_view, html} = mount("/admin/secrets", :admin)
      assert row!(html, @plain) |> Floki.find(~s([data-field="not-after"])) == []
    end

    test "NEGATIVE: a stored value, its ciphertext and the ENV value are never rendered" do
      %{value: value} = put!(@plain)
      ciphertexts = for %{ciphertext: c} <- versions(@plain), is_binary(c), do: c

      config!(stores: [env_store(), db_store()])
      env_value = unique_value("env")
      set_env!(%{env_var(@env_name) => env_value})

      {_view, html} = mount("/admin/secrets", :compliance)

      refute html =~ value
      refute html =~ env_value
      refute html =~ Base.encode64(value)
      refute html =~ Base.encode16(value, case: :lower)

      for c <- ciphertexts do
        refute html =~ c
      end
    end
  end

  # ══════════════════════════════════════════════════════════════════════════
  # AC2: set form markup (the POST itself: secrets_controller_test.exs)
  # ══════════════════════════════════════════════════════════════════════════

  describe "AC2: the set control (admin)" do
    test "a write-only password field, never pre-filled, autocomplete=new-password, with a label" do
      %{value: value} = put!(@plain)
      {_view, html} = mount("/admin/secrets", :admin)

      row = row!(html, @plain)
      [form | _] = Floki.find(row, ~s(form[action="/admin/secrets/#{@plain}"]))
      assert Floki.attribute(form, "method") |> List.first() |> String.downcase() == "post"

      [input | _] = Floki.find(form, ~s(input[name="secret[value]"]))
      assert Floki.attribute(input, "type") == ["password"]
      assert Floki.attribute(input, "autocomplete") == ["new-password"]
      assert Floki.attribute(input, "value") in [[], [""]]
      refute html =~ value

      # a visible label bound to the input (WCAG 1.3.1 / 3.3.2): the input has an id and a <label for=id>
      [id] = Floki.attribute(input, "id")
      assert [_ | _] = Floki.find(form, ~s(label[for="#{id}"]))

      # the form is protected by the CSRF token Phoenix puts into every POST form
      assert Floki.find(form, ~s(input[name="_csrf_token"])) != []
    end

    test "the page carries the CSRF meta tag the LiveView socket needs" do
      {_view, html} = mount("/admin/secrets", :admin)
      assert html =~ ~s(name="csrf-token")
    end

    test "after a successful set the field is empty again and the page shows the new version + fingerprint" do
      %{version: v, fingerprint: fp, value: value} = put!(@plain)
      {_view, html} = mount("/admin/secrets", :admin)

      row = row!(html, @plain)
      assert field(row, "version") =~ Integer.to_string(v)
      assert field(row, "fingerprint") =~ fp
      [input | _] = Floki.find(row, ~s(input[name="secret[value]"]))
      assert Floki.attribute(input, "value") in [[], [""]]
      refute html =~ value
    end

    test "compliance sees no set control (the control is not just disabled, there is no form)" do
      {_view, html} = mount("/admin/secrets", :compliance)
      assert row!(html, @plain) |> Floki.find(~s(input[name="secret[value]"])) == []
    end
  end

  # ══════════════════════════════════════════════════════════════════════════
  # AC3: ENV-authoritative
  # ══════════════════════════════════════════════════════════════════════════

  describe "AC3: ENV-authoritative secret (SECRETS_ALLOW_ENV_OVERWRITE=false)" do
    setup do
      config!(stores: [env_store(), db_store()], allow_env_overwrite: false, allow_read: false, posture: "normal")
      env_value = unique_value("envlock")
      set_env!(%{env_var(@env_name) => env_value})
      %{env_value: env_value}
    end

    test "is shown as 'set by environment - read-only' with the set control disabled", %{env_value: env_value} do
      {_view, html} = mount("/admin/secrets", :admin)

      row = row!(html, @env_name)
      assert field(row, "source") =~ ~r/environment/i
      assert Floki.text(row) =~ ~r/set by environment/i
      assert Floki.text(row) =~ ~r/read-only/i

      # every set control of the row is disabled (an absent form is acceptable too, an enabled one is not)
      inputs = Floki.find(row, ~s(input[name="secret[value]"]))
      buttons = Floki.find(row, ~s(form[action="/admin/secrets/#{@env_name}"] button[type="submit"]))

      assert Enum.all?(inputs, &(Floki.attribute(&1, "disabled") != []))
      assert Enum.all?(buttons, &(Floki.attribute(&1, "disabled") != []))

      refute html =~ env_value
    end

    test "NEGATIVE: the read-only state is stated in text, not only by colour or by the disabled attribute" do
      {_view, html} = mount("/admin/secrets", :admin)
      assert field(row!(html, @env_name), "status-text") =~ ~r/set by environment/i
    end

    test "another secret without an ENV value stays writable (only the ENV-provided one is locked)" do
      {_view, html} = mount("/admin/secrets", :admin)
      [input | _] = Floki.find(row!(html, @plain), ~s(input[name="secret[value]"]))
      assert Floki.attribute(input, "disabled") == []
    end

    test "an ENV-only installation WITHOUT a root secret renders the ENV secret: nil fingerprint, no crash, no 'nil' text", %{env_value: env_value} do
      no_root_secret!()

      {_view, html} = mount("/admin/secrets", :admin)

      row = row!(html, @env_name)
      assert field(row, "source") =~ ~r/environment/i
      assert field(row, "fingerprint") == ""
      assert Floki.text(row) =~ ~r/set by environment/i
      refute field(row, "fingerprint") =~ "nil"
      refute field(row, "version") =~ "nil"
      refute html =~ env_value
    end

    test "revoke stays possible on a locked secret's DB ledger (history is reachable for compliance)" do
      %{version: _} = bypass_put_for_ledger!(@env_name)
      {_view, html} = mount(history_path(@env_name), :compliance)
      assert html =~ ~s(data-page="secrets")
    end
  end

  # put through a temporary DB-first chain: the ledger of an ENV-locked secret can still hold versions
  defp bypass_put_for_ledger!(name) do
    saved = Application.get_env(:nebu, :secrets)
    config!(stores: [db_store()])
    result = put!(name)
    Application.put_env(:nebu, :secrets, saved)
    reset_cache!()
    result
  end

  # ══════════════════════════════════════════════════════════════════════════
  # AC4: history + revoke
  # ══════════════════════════════════════════════════════════════════════════

  describe "AC4: history" do
    test "lists versions with creator, timestamp and revoked state, never a value or ciphertext" do
      %{version: v1} = put!(@plain)
      %{version: v2, value: value2} = put!(@plain)
      assert {:ok, _} = Secrets.revoke(@plain, v2, compliance_actor())
      ciphertexts = for %{ciphertext: c} <- versions(@plain), is_binary(c), do: c

      {_view, html} = mount(history_path(@plain), :compliance)

      row1 = version_row!(html, v1)
      assert field(row1, "created-by") =~ "@admin:test.local"
      assert field(row1, "created-at") != ""
      assert field(row1, "state") =~ ~r/active|current|valid/i

      row2 = version_row!(html, v2)
      # revoked state in words, not only a colour
      assert field(row2, "state") =~ ~r/revoked/i

      refute html =~ value2

      for c <- ciphertexts do
        refute html =~ c
      end
    end

    test "NEGATIVE: there is no delete / purge / remove control anywhere" do
      put!(@plain)

      for {path, role} <- [{"/admin/secrets", :admin}, {"/admin/secrets", :compliance}, {history_path(@plain), :compliance}] do
        {_view, html} = mount(path, role)
        doc = parse!(html)

        refute html =~ ~r/phx-click="[a-z_]*(delete|purge|remove|destroy)[a-z_]*"/i
        controls = Floki.find(doc, "button, a, input[type=submit]") |> Enum.map(&Floki.text/1)
        refute Enum.any?(controls, &(&1 =~ ~r/\b(delete|purge|remove|destroy)\b/i)), "a delete-like control on #{path} for #{role}"
      end
    end
  end

  describe "AC4: revoke (compliance), AC7: explicit confirm step" do
    test "revoking the active version re-activates the predecessor, after an explicit confirm" do
      %{version: v1} = put!(@plain)
      %{version: v2} = put!(@plain)
      before_audit = count_audit("secret_revoked", @plain)
      {view, _html} = mount(history_path(@plain), :compliance)
      params = %{"name" => @plain, "version" => Integer.to_string(v2)}

      # step 1: request -> a confirm dialog, NOTHING is revoked yet
      dialog_html = render_hook(view, "request_revoke", params)
      assert active_version(@plain) == v2
      assert version_row(@plain, v2).revoked_at == nil

      [dialog | _] = Floki.find(parse!(dialog_html), ~s([data-role="revoke-confirm"]))
      assert Floki.attribute(dialog, "role") == ["dialog"]
      assert Floki.attribute(dialog, "aria-modal") == ["true"]
      assert Floki.text(dialog) =~ Integer.to_string(v2)
      assert Floki.find(dialog, ~s([phx-click="confirm_revoke"])) != []
      assert Floki.find(dialog, ~s([phx-click="cancel_revoke"])) != []

      # step 2: confirm -> revoked, predecessor active, audited
      html = render_hook(view, "confirm_revoke", params)
      assert active_version(@plain) == v1
      assert version_row(@plain, v2).revoked_at != nil
      assert version_row(@plain, v2).revoked_by == "@auditor:test.local"
      assert count_audit("secret_revoked", @plain) == before_audit + 1
      assert field(version_row!(html, v2), "state") =~ ~r/revoked/i
    end

    test "NEGATIVE (AC7): a direct confirm_revoke without the request step revokes nothing" do
      %{version: _v1} = put!(@plain)
      %{version: v2} = put!(@plain)
      before_audit = count_audit("secret_revoked", @plain)
      {view, _} = mount(history_path(@plain), :compliance)

      render_hook(view, "confirm_revoke", %{"name" => @plain, "version" => Integer.to_string(v2)})

      assert active_version(@plain) == v2
      assert version_row(@plain, v2).revoked_at == nil
      assert count_audit("secret_revoked", @plain) == before_audit
    end

    test "NEGATIVE (AC7): cancelling the dialog drops the pending revoke; a later confirm does nothing" do
      %{version: _} = put!(@plain)
      %{version: v2} = put!(@plain)
      params = %{"name" => @plain, "version" => Integer.to_string(v2)}
      {view, _} = mount(history_path(@plain), :compliance)

      render_hook(view, "request_revoke", params)
      html = render_hook(view, "cancel_revoke", %{})
      assert Floki.find(parse!(html), ~s([data-role="revoke-confirm"])) == []

      render_hook(view, "confirm_revoke", params)
      assert active_version(@plain) == v2
    end

    test "NEGATIVE (AC7): a confirm for a DIFFERENT version than the one requested revokes nothing" do
      %{version: v1} = put!(@plain)
      %{version: v2} = put!(@plain)
      {view, _} = mount(history_path(@plain), :compliance)

      render_hook(view, "request_revoke", %{"name" => @plain, "version" => Integer.to_string(v2)})
      render_hook(view, "confirm_revoke", %{"name" => @plain, "version" => Integer.to_string(v1)})

      assert active_version(@plain) == v2
      assert version_row(@plain, v1).revoked_at == nil
    end

    test "revoking the LAST version of a required secret is blocked with an explanation, state unchanged" do
      only = reduce_to_single_version!(@required)
      before_audit = count_audit("secret_revoked", @required)
      {view, _} = mount(history_path(@required), :compliance)

      html = request_and_confirm_revoke(view, @required, only)

      assert active_version(@required) == only
      assert version_row(@required, only).revoked_at == nil
      assert count_audit("secret_revoked", @required) == before_audit
      assert Floki.text(parse!(html)) =~ ~r/last version|required/i
    end

    test "NEGATIVE: an unknown version / unregistered name changes nothing and does not crash the page" do
      %{version: v} = put!(@plain)
      {view, _} = mount(history_path(@plain), :compliance)

      render_hook(view, "request_revoke", %{"name" => @plain, "version" => "2147483000"})
      render_hook(view, "confirm_revoke", %{"name" => @plain, "version" => "2147483000"})
      render_hook(view, "request_revoke", %{"name" => "no.such.secret", "version" => "1"})
      render_hook(view, "confirm_revoke", %{"name" => "no.such.secret", "version" => "1"})
      render_hook(view, "request_revoke", %{"name" => @plain, "version" => "not-a-number"})

      assert Process.alive?(view.pid)
      assert active_version(@plain) == v
    end
  end

  # ══════════════════════════════════════════════════════════════════════════
  # AC5: roles, enforced in the event handlers
  # ══════════════════════════════════════════════════════════════════════════

  describe "AC5: roles (page level)" do
    test "admin and compliance may open the list; compliance may open the history" do
      for role <- [:admin, :compliance] do
        conn = sent("/admin/secrets", role)
        assert conn.status == 200
      end

      assert sent(history_path(@plain), :compliance).status == 200
    end

    test "any other session gets the standard 403 on the list and the history, with no secret rows" do
      for path <- ["/admin/secrets", history_path(@plain)] do
        conn = sent(path, :other)
        assert conn.status == 403
        refute conn.resp_body =~ "secret-row"
        refute conn.resp_body =~ "Test plain key"
      end
    end

    test "an unauthenticated request is sent to the login, never rendered" do
      conn = sent("/admin/secrets", :none)
      assert conn.status in [302, 303]
      assert [location] = Plug.Conn.get_resp_header(conn, "location")
      assert location =~ "/admin/login"
    end
  end

  describe "AC5: roles (event handlers, not only hidden buttons)" do
    test "an admin session sees no revoke control and its revoke events are rejected server-side" do
      %{version: _} = put!(@plain)
      %{version: v2} = put!(@plain)
      before_audit = count_audit("secret_revoked", @plain)
      {view, html} = mount("/admin/secrets", :admin)

      refute html =~ ~s(phx-click="request_revoke")
      refute html =~ ~s(phx-click="confirm_revoke")

      request_and_confirm_revoke(view, @plain, v2)

      assert active_version(@plain) == v2
      assert version_row(@plain, v2).revoked_at == nil
      assert count_audit("secret_revoked", @plain) == before_audit
    end

    test "the history page is not opened by an admin-only session" do
      conn = sent(history_path(@plain), :admin)
      assert conn.status in [302, 303, 403]
      refute conn.resp_body =~ ~s(data-role="secret-version-row")
    end

    test "the history live_session on_mount itself refuses an admin session (not only the HTTP plug)" do
      socket = %Phoenix.LiveView.Socket{}
      session = fn user -> %{"current_user" => user} end

      assert {:halt, halted} =
               Nebu.Admin.SecretsAccess.on_mount(:require_compliance, %{}, session.(user_for(:admin)), socket)

      assert {:redirect, _} = halted.redirected

      assert {:halt, _} = Nebu.Admin.SecretsAccess.on_mount(:require_compliance, %{}, session.(user_for(:other)), socket)
      assert {:halt, _} = Nebu.Admin.SecretsAccess.on_mount(:require_compliance, %{}, %{}, socket)

      expired = Map.put(user_for(:compliance), "session_exp", System.system_time(:second) - 10)
      assert {:halt, _} = Nebu.Admin.SecretsAccess.on_mount(:require_compliance, %{}, session.(expired), socket)

      # a compliance session without an integer session_exp is refused (follow-ups LOW #4)
      no_exp = Map.delete(user_for(:compliance), "session_exp")
      assert {:halt, _} = Nebu.Admin.SecretsAccess.on_mount(:require_compliance, %{}, session.(no_exp), socket)

      assert {:cont, _socket} = Nebu.Admin.SecretsAccess.on_mount(:require_compliance, %{}, session.(user_for(:compliance)), socket)
    end

    test "the router mounts the history route with the compliance on_mount hook" do
      route =
        Phoenix.Router.routes(Nebu.Admin.Router)
        |> Enum.find(&(&1.path == "/admin/secrets/:name/history"))

      assert route
      {_, _, _, live_session} = route.metadata.phoenix_live_view
      assert live_session.extra.on_mount |> Enum.any?(&(&1.id == {Nebu.Admin.SecretsAccess, :require_compliance}))
    end

    test "HTTP plug and LiveView on_mount classify the same sessions as admin" do
      socket = %Phoenix.LiveView.Socket{}
      role_only = %{"admin" => false, "role" => "admin", "sub" => "sub-ra", "matrix_user_id" => "@ra:test.local"}

      # the plug gate refuses a "role" => "admin" session without the admin flag ...
      conn =
        %{Plug.Test.conn(:get, "/admin/secrets") | secret_key_base: @skb}
        |> Nebu.Admin.Endpoint.admin_session([])
        |> Plug.Conn.fetch_session()
        |> Plug.Conn.put_session("current_user", role_only)
        |> @endpoint.call(@endpoint.init([]))

      assert conn.status == 403

      # ... and so does the LiveView hook (it must not let it through either)
      refute Nebu.Admin.SecretsAccess.admin?(role_only)
      assert {:halt, _} = Nebu.Admin.SecretsAccess.on_mount(:require_secrets_role, %{}, %{"current_user" => role_only}, socket)
    end

    test "compliance sees the revoke control in the history" do
      %{version: _} = put!(@plain)
      %{version: _} = put!(@plain)
      {_view, html} = mount(history_path(@plain), :compliance)
      assert html =~ ~s(phx-click="request_revoke")
    end
  end

  # ══════════════════════════════════════════════════════════════════════════
  # AC6: reveal
  # ══════════════════════════════════════════════════════════════════════════

  describe "AC6: reveal enabled (compliance + SECRETS_ALLOW_READ=true)" do
    setup do
      set_flags!(allow_read: true)
      :ok
    end

    test "the control is present for compliance, the value is shown once and is not kept in the assigns" do
      %{value: value, version: v, fingerprint: fp} = put!(@plain)
      before_audit = count_audit("secret_revealed", @plain)
      {view, html} = mount("/admin/secrets", :compliance)

      assert html =~ ~s(phx-click="reveal")
      refute html =~ value

      revealed = render_hook(view, "reveal", %{"name" => @plain})
      assert revealed =~ value

      # not stored in the LiveView assigns beyond the render
      refute contains?(assigns(view), value)

      # shown ONCE: the next render does not show it again
      refute render(view) =~ value

      # audited with name + version + fingerprint, never the value
      assert [row] = Enum.drop(audit_db_rows("secret_revealed", @plain), before_audit)
      assert row.actor_user_id == "@auditor:test.local"
      assert meta(row.metadata, :version) == v
      assert meta(row.metadata, :fingerprint) == fp
      refute contains?(row, value)
    end

    test "NEGATIVE: the control is absent for an admin session and the event handler rejects it" do
      %{value: value} = put!(@plain)
      before_audit = count_audit("secret_revealed", @plain)
      {view, html} = mount("/admin/secrets", :admin)

      refute html =~ ~s(phx-click="reveal")

      result = render_hook(view, "reveal", %{"name" => @plain})
      refute result =~ value
      refute contains?(assigns(view), value)
      assert count_audit("secret_revealed", @plain) == before_audit
    end
  end

  # Bug reveal-non-utf8: a value that is not valid UTF-8 (reachable through the ENV store, secret files or a DB version written by code inside the server; the admin form is UTF-8 checked by Plug.Parsers) must never reach
  # the LiveView assigns / diff (Jason.EncodeError would put the plaintext into the crash log). The unit half is
  # server/test/nebu/secrets/reveal_non_utf8_test.exs.
  describe "reveal of a non-UTF-8 value (bug reveal-non-utf8)" do
    @bad_value <<0xFF, 0xFE, "hunter2">>
    @multibyte_value "hünter2-日本語-🔑"
    @not_displayable_notice "This value is not valid UTF-8 and cannot be shown in the browser."

    setup do
      config!(stores: [env_store()], allow_env_overwrite: false, allow_read: true, posture: "normal")
      :ok
    end

    @tag ac: "reveal-non-utf8-liveview-notice"
    test "the notice names the rule, never the value; revealed stays nil; no audit row; the view survives" do
      set_env!(%{env_var(@plain) => @bad_value})
      before_audit = count_audit("secret_revealed", @plain)
      {view, html} = mount("/admin/secrets", :compliance)

      assert html =~ ~s(phx-click="reveal")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          send(self(), {:html, render_hook(view, "reveal", %{"name" => @plain})})
        end)

      assert_received {:html, result}

      assert result =~ @not_displayable_notice
      refute result =~ "hunter2"
      refute log =~ "hunter2"
      refute log =~ "Jason.EncodeError"

      assert Process.alive?(view.pid)
      assert assigns(view).revealed == nil
      refute contains?(assigns(view), "hunter2")
      refute render(view) =~ "hunter2"

      assert count_audit("secret_revealed", @plain) == before_audit
    end

    @tag ac: "reveal-non-utf8-liveview-regression"
    test "a valid multi-byte UTF-8 value is still shown once and audited" do
      set_env!(%{env_var(@plain) => @multibyte_value})
      before_audit = count_audit("secret_revealed", @plain)
      {view, _html} = mount("/admin/secrets", :compliance)

      revealed = render_hook(view, "reveal", %{"name" => @plain})
      assert revealed =~ @multibyte_value
      refute revealed =~ @not_displayable_notice

      refute contains?(assigns(view), @multibyte_value)
      refute render(view) =~ @multibyte_value

      assert [_row] = Enum.drop(audit_db_rows("secret_revealed", @plain), before_audit)
    end
  end

  describe "AC6: reveal disabled (SECRETS_ALLOW_READ=false)" do
    test "NEGATIVE: the control is absent for compliance and the event handler rejects" do
      %{value: value} = put!(@plain)
      before_audit = count_audit("secret_revealed", @plain)
      {view, html} = mount("/admin/secrets", :compliance)

      refute html =~ ~s(phx-click="reveal")

      result = render_hook(view, "reveal", %{"name" => @plain})
      refute result =~ value
      refute contains?(assigns(view), value)
      assert count_audit("secret_revealed", @plain) == before_audit
    end

    test "NEGATIVE: the history page has no reveal control either" do
      put!(@plain)
      {_view, html} = mount(history_path(@plain), :compliance)
      refute html =~ ~s(phx-click="reveal")
    end
  end

  # ══════════════════════════════════════════════════════════════════════════
  # AC8: markup that does not rely on colour only (the Playwright scenario covers the rest)
  # ══════════════════════════════════════════════════════════════════════════

  describe "AC8: accessibility markup" do
    test "every status cell carries words (source and state), the page has a main landmark and a heading" do
      put!(@plain)
      {_view, html} = mount("/admin/secrets", :admin)
      doc = parse!(html)

      row = row!(html, @plain)
      assert field(row, "source") != ""
      assert Floki.find(doc, "h1") != []
      # the revoke / set controls are real buttons (keyboard operable), not click handlers on a div / span
      assert Floki.find(doc, ~s(div[phx-click], span[phx-click])) == []
    end

    test "the confirm dialog is labelled and carries a focus target" do
      %{version: _} = put!(@plain)
      %{version: v2} = put!(@plain)
      {view, _} = mount(history_path(@plain), :compliance)

      html = render_hook(view, "request_revoke", %{"name" => @plain, "version" => Integer.to_string(v2)})
      [dialog | _] = Floki.find(parse!(html), ~s([data-role="revoke-confirm"]))

      assert Floki.attribute(dialog, "aria-labelledby") != [] or Floki.attribute(dialog, "aria-label") != []
      # focus management: the dialog moves focus to its safe default (the cancel button) via autofocus / phx-mounted
      assert Floki.find(dialog, "[autofocus]") != [] or Floki.attribute(dialog, "phx-mounted") != [] or
               Floki.find(dialog, "[phx-mounted]") != []
    end
  end

  describe "AC8: modal revoke dialog, focus return, labelled controls (UX gate)" do
    test "the revoke dialog is a real modal: hooked focus trap, overlay, inert background, trigger for the focus return" do
      %{version: _} = put!(@plain)
      %{version: v2} = put!(@plain)
      {view, html_before} = mount(history_path(@plain), :compliance)

      # closed: the background is reachable
      assert Floki.attribute(parse!(html_before) |> Floki.find("#secrets-background"), "inert") == []

      html = render_hook(view, "request_revoke", %{"name" => @plain, "version" => Integer.to_string(v2)})
      doc = parse!(html)

      [dialog | _] = Floki.find(doc, ~s([data-role="revoke-confirm"]))
      assert Floki.attribute(dialog, "phx-hook") == ["SecretRevokeModal"]
      assert Floki.attribute(dialog, "id") != []
      # focus returns to the Revoke button that opened the dialog
      assert Floki.attribute(dialog, "data-trigger-id") == ["revoke-version-#{v2}"]
      assert Floki.find(doc, "#revoke-version-#{v2}") != []
      # an overlay container around the dialog, the page behind it inert and hidden from assistive technology
      assert Floki.find(doc, "#revoke-confirm-overlay [data-role=\"revoke-confirm\"]") != []
      [background | _] = Floki.find(doc, "#secrets-background")
      assert Floki.attribute(background, "inert") != []
      assert Floki.attribute(background, "aria-hidden") == ["true"]
      # focus fallbacks exist
      assert Floki.find(doc, "#secrets-heading[tabindex]") != []

      # cancelled: the background is reachable again
      closed = render_hook(view, "cancel_revoke", %{})
      assert Floki.attribute(parse!(closed) |> Floki.find("#secrets-background"), "inert") == []
    end

    test "the destructive confirm uses the error button style, the row buttons name their version" do
      %{version: _} = put!(@plain)
      %{version: v2} = put!(@plain)
      {view, html} = mount(history_path(@plain), :compliance)

      [btn | _] = Floki.find(parse!(html), "#revoke-version-#{v2}")
      assert Floki.attribute(btn, "class") |> List.first() =~ "btn-error"
      assert Floki.attribute(btn, "aria-label") |> List.first() =~ "version #{v2}"

      dialog_html = render_hook(view, "request_revoke", %{"name" => @plain, "version" => Integer.to_string(v2)})
      [confirm | _] = Floki.find(parse!(dialog_html), ~s(#revoke-confirm-dialog [phx-click="confirm_revoke"]))
      assert Floki.attribute(confirm, "class") |> List.first() =~ "btn-error"
    end

    test "the deactivate button is an outline variant with a contrast-safe text colour, the confirm stays solid" do
      %{version: _} = put!(@plain)
      %{version: v2} = put!(@plain)
      {view, _html} = mount(history_path(@plain), :compliance)

      dialog_html = render_hook(view, "request_revoke", %{"name" => @plain, "version" => Integer.to_string(v2)})
      doc = parse!(dialog_html)

      [confirm | _] = Floki.find(doc, "#revoke-confirm-confirm")
      confirm_class = Floki.attribute(confirm, "class") |> List.first()
      assert confirm_class =~ "btn-error"
      refute confirm_class =~ "btn-outline"

      [deactivate | _] = Floki.find(doc, "#revoke-confirm-deactivate")
      class = Floki.attribute(deactivate, "class") |> List.first()
      # outline, not a second solid red fill; #fca5a5 on the dialog's #1f2937 is 7.7:1 (plain error red is 3.9:1 and fails WCAG 1.4.3)
      assert class =~ "btn-outline"
      assert class =~ "border-error"
      assert class =~ "text-status-error-text"
      # btn-error would win the specificity fight (.btn-outline.btn-error) and bring the failing 3.9:1 red text back
      refute class =~ "btn-error"
      # hover fills with the error colour and keeps black text on it (5.6:1)
      assert class =~ "hover:bg-error"
      assert class =~ "hover:text-error-content"
    end

    test "every set button names its secret, required is a badge with text, an unset secret has a dash and a screen reader text" do
      config!(stores: [env_store()])
      {_view, html} = mount("/admin/secrets", :admin)

      row = row!(html, @plain)
      [button | _] = Floki.find(row, ~s(form button[type="submit"]))
      assert Floki.attribute(button, "aria-label") |> List.first() =~ "Test plain key"

      [required_badge | _] = Floki.find(row!(html, @required), ~s([data-field="required"]))
      assert Floki.attribute(required_badge, "class") |> List.first() =~ "badge"
      assert Floki.text(required_badge) =~ "required"

      # unset: the Version / Fingerprint cells carry an em dash for the eye and "none" for a screen reader (the data-field stays empty)
      assert field(row, "version") == ""
      cells = Floki.find(row, "td") |> Enum.map(&Floki.raw_html/1)
      assert Enum.count(cells, &(&1 =~ "sr-only" and &1 =~ "none")) >= 2
    end
  end

  # ══════════════════════════════════════════════════════════════════════════
  # AC9: no leakage into assigns / flash
  # ══════════════════════════════════════════════════════════════════════════

  describe "AC9: no secret value in the socket assigns or flash" do
    test "after a set, the mounted page's assigns hold no plaintext, no ciphertext" do
      %{value: value} = put!(@plain)
      ciphertexts = for %{ciphertext: c} <- versions(@plain), is_binary(c), do: c
      {view, _html} = mount("/admin/secrets", :admin)

      state = assigns(view)
      refute contains?(state, value)

      for c <- ciphertexts do
        refute contains?(state, c)
      end
    end

    test "after revoke events the compliance view's assigns hold no plaintext" do
      %{value: v1_value} = put!(@plain)
      %{version: v2, value: v2_value} = put!(@plain)
      {view, _} = mount(history_path(@plain), :compliance)

      request_and_confirm_revoke(view, @plain, v2)

      state = assigns(view)
      refute contains?(state, v1_value)
      refute contains?(state, v2_value)
    end

    test "the ENV value of a locked secret is not in the assigns" do
      config!(stores: [env_store(), db_store()])
      env_value = unique_value("envassign")
      set_env!(%{env_var(@env_name) => env_value})
      {view, html} = mount("/admin/secrets", :admin)

      refute html =~ env_value
      refute contains?(assigns(view), env_value)
    end
  end
end
