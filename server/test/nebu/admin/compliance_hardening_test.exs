defmodule Nebu.Admin.ComplianceHardeningTest do
  @moduledoc """
  ATDD for the bug run `secrets-compliance-hardening` (epic `secrets-module`): follow-ups of `compliance-admin-login` and `oauth-modules-aad-binding`.
  Brief: `_bmad-output/nebu/epics/secrets-module/step-results/secrets-compliance-hardening/bug-brief.md`. One tag per brief item: `@tag ac: "item-N"`.

  ## Contract chosen by these tests (the brief leaves it open)

    * Item 1 (socket re-check): the Secrets LiveView (`Nebu.Admin.SecretsLive`, list and history) re-checks its compliance session when it receives the
      message `:recheck_session` (the periodic tick sends it to itself; the interval is a module attribute, scheduled with `Process.send_after` or `:timer`).
      A session that is no longer usable (`Nebu.Admin.Auth.session_usable?/2`: `session_exp` elapsed and not refreshable) ends the socket with a redirect
      to `/admin/login`; a usable one stays, also one whose `session_exp` has passed but that is still refreshable (refresh token + `refresh_grace_exp` in the
      future). The socket holds a snapshot: an IdP-side revocation is only seen by the HTTP keepalive refresh, so it stays bounded by `refresh_grace_exp`.
      Admin sessions keep the admin gate's behaviour (not tested here).
    * Item 3 (revoke successor under the lock): `Nebu.Secrets.revoke/4` and `Nebu.Secrets.Store.Db.revoke_version/4` take the option
      `expected: %{active_version: pos_integer() | nil, successor: pos_integer() | nil}` (the active version of the secret and the version that becomes active,
      as the dialog named them; `successor` is nil when the revoked version is not the active one or no earlier version is live). It is compared under
      `FOR UPDATE` inside the transaction. A mismatch returns `{:error, :plan_changed}`: nothing changes, no audit row. Without the option nothing is compared.
      `Nebu.Admin.SecretsLive` passes the option and shows a message that tells the operator to reload.
    * Item 2 (warning): the compliance form has a warning that is referenced by `aria-describedby` (of the form, an input or the submit control of the compliance
      form) and names the effect (see the regexes below). The deployment guide gives the same advice.
    * Item 4: (a) the two stale-marker links have distinct accessible names, the compliance one says "compliance"; (b) a flash is rendered adjacent to its own
      form: the confirmation of a compliance save appears AFTER the compliance heading (not above the admin form), the admin one above it; (c) the secret name is
      visible in the revoke dialog; (d) the compliance h2 carries the h2 convention of the other admin pages (`text-heading font-semibold mb-2`; the look is visual only, not verifiable further here).
    * Item 5 are tests of behaviour that already exists (they may be green from the start).
    * Item 6: a CHANGELOG line for the rolling-upgrade gap; behavioural tests that a verifier blob copied onto another `state_hash` fails closed through the
      real authorize callback and through the real account-management callback.

  Unit tests need no database; the tests in the `integration` describes need a live `Nebu.Repo` (`--include integration`).
  """
  use ExUnit.Case, async: false

  import Plug.Test
  import Plug.Conn
  import Phoenix.LiveViewTest
  # `live/1` expands to a `get/2` call of this module
  import Phoenix.ConnTest, only: [get: 2]

  import Nebu.Secrets.TestSupport,
    only: [
      ensure_repo!: 0,
      isolate!: 0,
      config!: 1,
      unique_value: 1,
      versions: 1,
      max_version: 1,
      active_version: 1,
      version_row: 2,
      audit_db_rows: 2,
      compliance_actor: 0,
      db_store: 0
    ]

  alias Nebu.Admin.Auth
  alias Nebu.OAuth.TestSupport, as: T
  alias Nebu.Secrets
  alias Nebu.Web.SecretBox

  @endpoint Nebu.Admin.Endpoint
  @skb String.duplicate("nebu-compliance-login-test-key", 3)

  @root Path.expand("../../../..", __DIR__)
  @lib Path.expand("../../../lib", __DIR__)

  @issuer "https://dex.example.com/dex"
  @audience "nebu-admin"
  @client_id "nebu-admin"

  @role_page "/admin/config/role-mapping"
  @compliance_post "/admin/config/role-mapping/compliance"
  @compliance_value "compliance_officer"

  @plain "test.alpha.plain_key"

  defmodule CaptureAudit do
    @moduledoc false
    def log(actor, action, target_type, target_id, metadata, outcome, error_detail \\ nil) do
      send(Application.get_env(:nebu_http, :compliance_login_audit_sink), {:audit, actor, action, target_type, target_id, metadata, outcome, error_detail})
      :ok
    end
  end

  defmodule FakeValidator do
    @moduledoc false
    @behaviour Nebu.Matrix.Session.TokenValidator

    @impl true
    def validate(user_id, system_role, display_name, _email) do
      {:ok, %{user_id: user_id, system_role: system_role, display_name: display_name, is_active: true, is_new: true}}
    end
  end

  # ── shared setup (a function, not a module-wide `setup`: the OAuth describe installs its own IdP stubs) ──

  defp base_setup(csrf_bypass?) do
    test_pid = self()

    Nebu.Web.OidcTestSupport.configure(@issuer, @audience)
    Application.put_env(:nebu_http, :admin_secret_at_rest, "compliance-admin-login-test-key")
    Application.put_env(:nebu_http, :server_name, "localhost")
    Application.put_env(:nebu_http, :admin_session_secure, false)
    if csrf_bypass?, do: Application.put_env(:nebu_http, :admin_csrf_bypass, true), else: Application.delete_env(:nebu_http, :admin_csrf_bypass)

    Application.put_env(:nebu_http, :oidc_metadata_override, %{
      "issuer" => @issuer,
      "authorization_endpoint" => @issuer <> "/auth",
      "token_endpoint" => @issuer <> "/token"
    })

    T.put_env_scoped(:compliance_login_audit_sink, self())
    T.put_env_scoped(:audit_writer, CaptureAudit, :compliance)

    Application.put_env(:nebu_http, :admin_config_tx, fn changes, audit ->
      send(test_pid, {:tx, changes, audit != nil})

      case audit && audit.() do
        r when r in [nil, :ok] -> :ok
        {:error, reason} -> {:error, {:audit, reason}}
      end
    end)

    Application.put_env(:session_manager, :validator_module, FakeValidator)
    put_config(%{})

    on_exit(fn ->
      Nebu.Web.OidcTestSupport.clear()
      Application.delete_env(:session_manager, :validator_module)

      for k <- [
            :admin_secret_at_rest,
            :server_name,
            :admin_session_secure,
            :admin_csrf_bypass,
            :oidc_metadata_override,
            :admin_config_tx,
            :admin_oidc_config_reader,
            :admin_oidc_token_override,
            :admin_oidc_refresh_override,
            :admin_bootstrap_store
          ] do
        Application.delete_env(:nebu_http, k)
      end
    end)

    :ok
  end

  defp db_setup do
    ensure_repo!()
    isolate!()
    Nebu.Release.migrate()
    Nebu.Admin.DB.upsert_server_config(%{"bootstrap_completed" => "true"})
    config!(stores: [db_store()], allow_env_overwrite: false, allow_read: false, posture: "normal")
    :ok
  end

  # ── helpers: configuration, sessions, requests (the conventions of compliance_admin_login_test.exs) ──

  defp now, do: System.system_time(:second)

  defp put_config(extra) do
    cfg =
      Map.merge(
        %{
          "oidc_client_id" => @client_id,
          "oidc_client_secret" => Nebu.Admin.BootstrapLive.encrypt_secret("client-secret"),
          "admin_group_claim_path" => "groups"
        },
        extra
      )

    Application.put_env(:nebu_http, :admin_oidc_config_reader, fn key -> Map.get(cfg, key) end)
  end

  defp claims(sub, groups, extra),
    do: Map.merge(%{"sub" => sub, "email" => "#{sub}@example.com", "groups" => groups, "nonce" => "the-nonce", "exp" => now() + 3600}, extra)

  defp login(claims, state_extra) do
    Application.put_env(:nebu_http, :admin_oidc_token_override, fn -> {:ok, claims, "refresh-of-" <> claims["sub"]} end)

    state =
      Map.merge(
        %{"state" => "the-state", "verifier" => "the-verifier", "nonce" => "the-nonce", "exp" => now() + 600, "mode" => nil},
        state_extra
      )

    conn(:get, "/admin/callback")
    |> init_test_session(%{})
    |> Phoenix.Controller.fetch_flash([])
    |> put_session("admin_oidc_login", state)
    |> Auth.callback(%{"code" => "auth-code", "state" => "the-state"})
  end

  defp compliance_user(extra \\ %{}) do
    Map.merge(
      %{
        "sub" => "sub-auditor",
        "email" => "auditor@example.com",
        "admin" => false,
        "role" => "compliance",
        "matrix_user_id" => "@auditor:test.local",
        "session_exp" => now() + 3600,
        "refresh_grace_exp" => now() + 3780
      },
      extra
    )
  end

  defp admin_user,
    do: %{"sub" => "admin-1", "email" => "admin@example.com", "admin" => true, "role" => "admin", "matrix_user_id" => "@admin:test.local"}

  # a request through the admin endpoint with a signed session; `header_fun` may replace the (strict) fetch metadata headers
  defp http(method, path, user, params \\ %{}, extra_session \\ %{}, header_fun \\ &T.put_strict_fetch_headers/1) do
    conn =
      %{conn(method, path) | secret_key_base: @skb}
      |> @endpoint.admin_session([])
      |> fetch_session()
      |> put_session("current_user", user)

    conn =
      Enum.reduce(extra_session, conn, fn {k, v}, acc -> put_session(acc, k, v) end)
      |> Map.put(:body_params, params)
      |> Map.put(:params, params)
      |> header_fun.()

    @endpoint.call(conn, @endpoint.init([]))
  end

  # The session of an admin who has just signed in again for the role mapping page (the marker is written by the REAL callback in mode `reauth`).
  defp fresh_role_session(extra_claims \\ %{"groups" => ["instance_admin", "ops"]}) do
    put_config(%{})

    conn =
      login(
        Map.merge(claims("admin-1", [], %{"auth_time" => now()}), extra_claims),
        %{"mode" => "reauth", "return_to" => @role_page, "started_at" => now() - 5}
      )

    marker = get_session(conn, "admin_reauth")
    assert is_map(marker), "helper: the reauth callback must write the marker for #{@role_page} (status #{conn.status})"
    %{"admin_reauth" => marker}
  end

  defp post_compliance(session, path, value),
    do: http(:post, @compliance_post, admin_user(), %{"compliance_group_claim_path" => path, "compliance_group_claim" => value}, session)

  defp post_admin_claim(session, value), do: http(:post, @role_page, admin_user(), %{"admin_group_claim" => value}, session)

  defp get_role_page(extra_session \\ %{}), do: http(:get, @role_page, admin_user(), %{}, extra_session)

  defp refused(conn, field) do
    assert conn.status == 200, "a refusal re-renders the form inline (200), got #{conn.status}"
    {:ok, doc} = Floki.parse_document(conn.resp_body)
    assert [alert] = Floki.find(doc, ~s(p[role="alert"][data-field="#{field}"])), "no inline error bound to #{field}"
    assert [_alert_id] = Floki.attribute(alert, "id")
    assert conn.private.plug_session["admin_reauth"] != nil, "a refusal keeps the marker"
    refute_received {:tx, _, _}
    refute_received {:audit, _, _, _, _, _, _, _}
    doc
  end

  defp parse!(html) do
    {:ok, doc} = Floki.parse_document(html)
    doc
  end

  defp normalized_text(node), do: node |> Floki.text(sep: " ") |> String.replace(~r/\s+/, " ") |> String.trim()

  # ══════════════════════════════════════════════════════════════════════════
  # Item 1: the compliance LiveView socket is re-checked after mount
  # ══════════════════════════════════════════════════════════════════════════

  describe "item 1: the open compliance socket is re-checked (needs the live database)" do
    @describetag :integration

    setup do
      base_setup(true)
      db_setup()
    end

    @tag ac: "item-1"
    test "a mounted compliance socket whose session has expired is redirected to the login at the tick (list and history page)" do
      # usable at mount (a few seconds left), unusable at the tick: no refresh token, so the expired session is not refreshable
      user = compliance_user(%{"session_exp" => now() + 3, "refresh_grace_exp" => now() + 3})

      views = for path <- ["/admin/secrets", "/admin/secrets/#{@plain}/history"], do: mount_live(path, user)

      # the tick message of the contract, delivered after `session_exp` has passed (no sleep: a timer message and a bounded wait for the redirect)
      for view <- views, do: Process.send_after(view.pid, :recheck_session, 3_500)
      for view <- views, do: assert_redirect(view, "/admin/login", 6_000)
    end

    @tag ac: "item-1"
    test "a mounted compliance socket whose session is still usable stays after the tick" do
      user = compliance_user()

      for path <- ["/admin/secrets", "/admin/secrets/#{@plain}/history"] do
        view = mount_live(path, user)
        send(view.pid, :recheck_session)

        # `render/1` is a call to the view process: it runs after the tick message and fails if the socket went away
        assert render(view) =~ ~s(data-page="secrets")
        assert Process.alive?(view.pid)
      end
    end

    @tag ac: "item-1"
    test "a socket whose session_exp has passed but that is still refreshable (refresh token + grace in the future) stays after the tick" do
      # mounted with a comfortable lifetime (the HTTP gate would try a real refresh inside its 120 s window); the refresh token blob is in the session
      user = compliance_user()
      session = %{"admin_oidc_rt" => SecretBox.encrypt("refresh-of-" <> user["sub"])}

      for path <- ["/admin/secrets", "/admin/secrets/#{@plain}/history"] do
        view = mount_live(path, user, session)
        # the clock has moved on: `session_exp` is behind us, the refresh grace is not (no sleep: the socket's snapshot is aged directly)
        age_session!(view, %{"session_exp" => now() - 10, "refresh_grace_exp" => now() + 3600})

        send(view.pid, :recheck_session)
        assert render(view) =~ ~s(data-page="secrets"), "a still refreshable session must stay (healthy tabs are not logged out)"
        assert Process.alive?(view.pid)
      end
    end

    @tag ac: "item-1"
    test "a socket past session_exp whose refresh grace has also passed is redirected to the login at the tick, also with a refresh token" do
      user = compliance_user()
      session = %{"admin_oidc_rt" => SecretBox.encrypt("refresh-of-" <> user["sub"])}

      for path <- ["/admin/secrets", "/admin/secrets/#{@plain}/history"] do
        view = mount_live(path, user, session)
        age_session!(view, %{"session_exp" => now() - 10, "refresh_grace_exp" => now() - 5})

        send(view.pid, :recheck_session)
        assert_redirect(view, "/admin/login", 2_000)
      end
    end
  end

  describe "item 1: the encrypted refresh token is not kept in the socket (SEC Gate 1: crash reports print the socket state)" do
    @describetag :integration

    setup do
      base_setup(true)
      db_setup()
    end

    @tag ac: "item-1"
    test "the socket state of the LiveView process contains neither the admin_oidc_rt value nor its ciphertext" do
      user = compliance_user()
      blob = SecretBox.encrypt("refresh-of-" <> user["sub"])

      for path <- ["/admin/secrets", "/admin/secrets/#{@plain}/history"] do
        view = mount_live(path, user, %{"admin_oidc_rt" => blob})

        # the tick (healthy session) must not change that either
        send(view.pid, :recheck_session)
        assert render(view) =~ ~s(data-page="secrets")

        socket_state = :sys.get_state(view.pid).socket

        refute term_contains?(socket_state.assigns, blob), "the ciphertext is in the socket assigns of #{path}"
        refute inspect(socket_state, limit: :infinity, printable_limit: :infinity) =~ blob, "the ciphertext shows up in the printed socket of #{path}"
        refute term_contains?(socket_state.assigns, "admin_oidc_rt"), "the session key of the refresh token is in the socket assigns of #{path}"
      end
    end
  end

  describe "item 1: the re-check is periodic" do
    @tag ac: "item-1"
    test "the admin LiveViews schedule the tick message with a module attribute interval (any spelling, any file under lib/nebu/admin)" do
      source =
        Path.join(@lib, "nebu/admin/**/*.ex")
        |> Path.wildcard()
        |> Enum.map_join("\n", &File.read!/1)

      assert source =~ ":recheck_session"
      assert source =~ ~r/Process\.send_after\(\s*self\(\)\s*,\s*:recheck_session|:timer\.send_(after|interval)\(\s*[^,]+,\s*(self\(\)\s*,\s*)?:recheck_session/,
             "the tick must be scheduled to the socket process itself"

      assert source =~ ~r/@\w*(recheck|interval)\w*\s+\S/, "the interval is a module attribute"
    end
  end

  # ══════════════════════════════════════════════════════════════════════════
  # Item 2: the compliance claim form warns about the lock-out effect
  # ══════════════════════════════════════════════════════════════════════════

  describe "item 2: the compliance form names the lock-out effect" do
    setup do
      base_setup(true)
    end

    @tag ac: "item-2"
    test "the role mapping page renders a warning next to the compliance form that the form references by aria-describedby" do
      page = get_role_page()
      assert page.status == 200
      doc = parse!(page.resp_body)

      assert [form] = Floki.find(doc, ~s(form[action="#{@compliance_post}"]))

      described_ids =
        ([form | Floki.find(form, "input, button, a")])
        |> Enum.flat_map(&Floki.attribute(&1, "aria-describedby"))
        |> Enum.flat_map(&String.split(&1, " ", trim: true))
        |> Enum.uniq()

      referenced_text =
        described_ids
        |> Enum.flat_map(&Floki.find(doc, ~s([id="#{&1}"])))
        |> Enum.map_join(" ", &normalized_text/1)

      assert referenced_text =~ ~r/refused at the next sign-in/i, "the referenced text must name the effect (refused at the next sign-in), got: #{referenced_text}"
      assert referenced_text =~ ~r/admin value/i
      assert referenced_text =~ ~r/identity provider/i
      assert referenced_text =~ ~r/user-editable/i
    end

    @tag ac: "item-2"
    test "the deployment guide gives the same advice in the compliance login section" do
      guide = File.read!(Path.join(@root, "docs/architecture/07-deployment.md"))

      # the compliance login section: from its heading paragraph to the next bold-led paragraph or heading
      lines = String.split(guide, "\n")
      start = Enum.find_index(lines, &String.starts_with?(&1, "**Compliance login"))
      assert start, "helper: the compliance login section of the deployment guide was not found"

      rest = Enum.drop(lines, start + 1)
      stop = Enum.find_index(rest, &(String.starts_with?(&1, "**") or String.starts_with?(&1, "#")))
      section = Enum.join([Enum.at(lines, start) | if(stop, do: Enum.take(rest, stop), else: rest)], "\n")

      assert section =~ ~r/next sign-in/i, "the section must say that holders of both values are refused at the next sign-in"
      assert section =~ ~r/managed by your identity provider/i
      assert section =~ ~r/user-editable/i
    end
  end

  # ══════════════════════════════════════════════════════════════════════════
  # Item 3: the revoke successor is enforced inside the DB transaction
  # ══════════════════════════════════════════════════════════════════════════

  describe "item 3: a revoke with a stale expected successor changes nothing (needs the live database)" do
    @describetag :integration

    setup do
      base_setup(true)
      db_setup()
    end

    @tag ac: "item-3"
    test "Secrets.revoke/4: the successor named in the dialog went away meanwhile: {:error, :plan_changed}, no audit row, no change" do
      _v1 = put!(@plain)
      v2 = put!(@plain)
      v3 = put!(@plain)
      expected = %{active_version: v3, successor: v2}

      # a concurrent operator revokes version 2 (not the active one): the successor of version 3 is now version 1 or an older live one
      assert {:ok, %{active_version: ^v3}} = Secrets.revoke(@plain, v2, compliance_actor())
      before = audit_count(@plain)

      assert Secrets.revoke(@plain, v3, compliance_actor(), expected: expected) == {:error, :plan_changed}
      assert Secrets.revoke(@plain, v3, compliance_actor(), expected: expected, deactivate: true) == {:error, :plan_changed}

      assert active_version(@plain) == v3
      assert version_row(@plain, v3).revoked_at == nil
      assert audit_count(@plain) == before
    end

    @tag ac: "item-3"
    test "Secrets.revoke/4: a version became active meanwhile (the version in the dialog is no longer the active one): {:error, :plan_changed}" do
      v1 = put!(@plain)
      v2 = put!(@plain)
      expected = %{active_version: v2, successor: v1}
      v3 = put!(@plain)
      before = audit_count(@plain)

      assert Secrets.revoke(@plain, v2, compliance_actor(), expected: expected) == {:error, :plan_changed}

      assert active_version(@plain) == v3
      assert version_row(@plain, v2).revoked_at == nil
      assert audit_count(@plain) == before
    end

    @tag ac: "item-3"
    test "Secrets.revoke/4: an expectation that still holds revokes as before, and the result and the audit row are unchanged" do
      _v1 = put!(@plain)
      v2 = put!(@plain)
      v3 = put!(@plain)
      before = audit_count(@plain)

      assert {:ok, %{version: ^v3, active_version: ^v2, deactivated: false}} =
               Secrets.revoke(@plain, v3, compliance_actor(), expected: %{active_version: v3, successor: v2})

      assert active_version(@plain) == v2
      assert [row] = "secret_revoked" |> audit_db_rows(@plain) |> Enum.drop(before)
      assert row.metadata["active_version"] == v2

      # revoking a version that is not the active one: the active version is expected to stay, the successor is nil
      v4 = put!(@plain)

      assert {:ok, %{version: ^v2, active_version: ^v4}} =
               Secrets.revoke(@plain, v2, compliance_actor(), expected: %{active_version: v4, successor: nil})
    end

    @tag ac: "item-3"
    test "Db.revoke_version/4 compares the expectation under the lock: a mismatch rolls back with :plan_changed" do
      _v1 = put!(@plain)
      v2 = put!(@plain)
      v3 = put!(@plain)
      assert {:ok, entry} = Nebu.Secrets.Registry.lookup(@plain)

      assert Nebu.Secrets.Store.Db.revoke_version(entry, v3, "@auditor:test.local", expected: %{active_version: v3, successor: nil}) == {:error, :plan_changed}
      assert Nebu.Secrets.Store.Db.revoke_version(entry, v3, "@auditor:test.local", expected: %{active_version: v2, successor: v2}) == {:error, :plan_changed}
      assert active_version(@plain) == v3
      assert version_row(@plain, v3).revoked_at == nil

      assert {:ok, %{active_version: ^v2}} = Nebu.Secrets.Store.Db.revoke_version(entry, v3, "@auditor:test.local", expected: %{active_version: v3, successor: v2})
    end
  end

  describe "item 3: the dialog passes the expectation and tells the operator to reload" do
    @tag ac: "item-3"
    test "the :plan_changed notice tells the operator to reload, says nothing was revoked and differs from the 'history changed' notice" do
      text = Nebu.Admin.SecretsLive.revoke_message(:plan_changed)

      assert text =~ ~r/reload/i
      assert text =~ ~r/nothing was revoked/i
      refute text == Nebu.Admin.SecretsLive.revoke_message(:some_other_error)
    end

    @tag ac: "item-3"
    test "SecretsLive hands the expected plan to Secrets.revoke/4 (the revoke call passes `expected:`)" do
      source = File.read!(Path.join(@lib, "nebu/admin/secrets_live.ex"))

      assert source =~ ~r/Nebu\.Secrets\.revoke\([^)]*expected:\s/, "do_revoke must pass `expected:` to Nebu.Secrets.revoke/4"
    end
  end

  # ══════════════════════════════════════════════════════════════════════════
  # Item 4: UX advisories of the compliance-admin-login UX gate
  # ══════════════════════════════════════════════════════════════════════════

  describe "item 4 (a, b, d): the role mapping page" do
    setup do
      base_setup(true)
    end

    @tag ac: "item-4a"
    test "(a) the two stale-marker links have distinct accessible names, the compliance one names its form" do
      page = get_role_page()
      assert page.status == 200
      doc = parse!(page.resp_body)

      names =
        doc
        |> Floki.find("a")
        |> Enum.filter(fn a -> a |> Floki.attribute("href") |> Enum.any?(&String.starts_with?(&1, "/admin/login/start")) end)
        |> Enum.map(fn a ->
          case Floki.attribute(a, "aria-label") do
            [label | _] -> String.trim(label)
            [] -> normalized_text(a)
          end
        end)

      assert length(names) == 2, "the stale state has one sign-in link per form, got #{inspect(names)}"
      assert length(Enum.uniq(names)) == 2, "the two links must not have the same accessible name: #{inspect(names)}"
      assert Enum.count(names, &(&1 =~ ~r/compliance/i)) == 1, "exactly the compliance form's link says so: #{inspect(names)}"
    end

    @tag ac: "item-4d"
    test "(d) the compliance h2 uses the h2 convention of the other admin pages (visual only: the rendered look is a design check)" do
      doc = parse!(get_role_page().resp_body)

      assert [h2] = Floki.find(doc, "h2#compliance-claim-heading")
      [h2_class] = Floki.attribute(h2, "class")
      tokens = String.split(h2_class)

      # the sibling pages (config, media settings) use `text-heading font-semibold mb-2` for their h2
      for token <- ["text-heading", "font-semibold", "mb-2"], do: assert(token in tokens, "h2 class lacks #{token}: #{h2_class}")
      refute Enum.any?(tokens, &(&1 in ["text-2xl", "text-3xl", "font-bold"])), "the h2 must not use an h1 size or weight: #{h2_class}"
    end
  end

  describe "item 4 (b): the flash of a save sits next to its form (live database)" do
    @describetag :integration

    setup do
      base_setup(true)
      db_setup()
    end

    @tag ac: "item-4b"
    test "(b) the confirmation of a compliance save is rendered next to the compliance form, the admin one above the admin form" do
      session = fresh_role_session()
      saved = post_compliance(session, "groups", @compliance_value)
      assert saved.status in [302, 303]
      assert is_map(flash = saved.private.plug_session["phoenix_flash"]), "helper: the save puts its confirmation into the flash"

      page = get_role_page(%{"phoenix_flash" => flash})
      assert page.status == 200
      body = page.resp_body

      assert [{message_at, _}] = :binary.matches(body, "Compliance claim saved."), "the confirmation is shown exactly once"
      assert {heading_at, _} = :binary.match(body, ~s(id="compliance-claim-heading"))
      assert message_at > heading_at, "the compliance confirmation must follow the compliance heading, not sit above the admin form"
    end

    @tag ac: "item-4b"
    test "(b) the admin save keeps its confirmation above the compliance section (consistent placement; green from the start)" do
      session = fresh_role_session()
      saved = post_admin_claim(session, "ops")
      assert saved.status in [302, 303]
      assert is_map(flash = saved.private.plug_session["phoenix_flash"])

      body = get_role_page(%{"phoenix_flash" => flash}).resp_body

      assert [{message_at, _}] = :binary.matches(body, "Role mapping saved.")
      assert {heading_at, _} = :binary.match(body, ~s(id="compliance-claim-heading"))
      assert message_at < heading_at
    end
  end

  describe "item 4 (c): the revoke dialog (needs the live database)" do
    @describetag :integration

    setup do
      base_setup(true)
      db_setup()
    end

    @tag ac: "item-4c"
    test "(c) the dialog shows the secret name visibly, not only in an sr-only span" do
      _v1 = put!(@plain)
      v2 = put!(@plain)
      view = mount_live("/admin/secrets/#{@plain}/history", compliance_user())

      render_hook(view, "request_revoke", %{"name" => @plain, "version" => Integer.to_string(v2)})
      {:ok, doc} = view |> render() |> Floki.parse_document()
      assert [dialog | _] = Floki.find(doc, ~s([data-role="revoke-confirm"]))

      visible = dialog |> Floki.filter_out(".sr-only") |> normalized_text()
      assert visible =~ @plain, "the secret name must be visible inside the dialog, got: #{visible}"
    end
  end

  # ══════════════════════════════════════════════════════════════════════════
  # Item 5: open test MINORs of compliance-admin-login (behaviour that exists: green from the start)
  # ══════════════════════════════════════════════════════════════════════════

  describe "item 5: the configured issuer and client id are refused as compliance values (needs the live database)" do
    @describetag :integration

    setup do
      base_setup(true)
      db_setup()
    end

    @tag ac: "item-5"
    test "issuer, client id and audience stored in server_config are universal values of the compliance form" do
      issuer = "https://issuer.compliance-hardening.example/realm"
      client_id = "compliance-hardening-client"
      audience = "compliance-hardening-audience"

      T.restore_server_config_on_exit!(["oidc_issuer", "oidc_client_id", "oidc_audience"])
      stamp = System.system_time(:millisecond)

      for {key, value} <- [{"oidc_issuer", issuer}, {"oidc_client_id", client_id}, {"oidc_audience", audience}] do
        T.privileged_sql!(
          "INSERT INTO server_config (key, value, set_at) VALUES ($1, $2, $3) ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value, set_at = EXCLUDED.set_at",
          [key, value, stamp]
        )
      end

      session = fresh_role_session()

      for universal <- [issuer, client_id, audience, String.upcase(client_id)] do
        refused(post_compliance(session, "groups", universal), "compliance_group_claim")
      end

      # control: a value that is none of them passes this check (it is saved), so the refusals above are the universal-value rule
      assert post_compliance(session, "groups", "somebody-elses-group").status in [302, 303]
    end
  end

  describe "item 5: the compliance POST is gated by CSRF and fetch metadata (live database)" do
    @describetag :integration

    setup do
      base_setup(false)
      db_setup()
    end

    @tag ac: "item-5"
    test "without a CSRF token the POST is refused (the CSRF check runs first), also with cross-site fetch metadata; nothing is written" do
      session = fresh_role_session()
      cross_site = fn conn -> conn |> T.put_strict_fetch_headers() |> put_req_header("sec-fetch-site", "cross-site") end

      for header_fun <- [&T.put_strict_fetch_headers/1, cross_site] do
        assert_raise Plug.CSRFProtection.InvalidCSRFTokenError, fn ->
          http(:post, @compliance_post, admin_user(), %{"compliance_group_claim_path" => "groups", "compliance_group_claim" => @compliance_value}, session, header_fun)
        end
      end

      refute_received {:tx, _, _}
      refute_received {:audit, _, _, _, _, _, _, _}
    end

    @tag ac: "item-5"
    test "with the CSRF check out of the way, cross-site / cross-mode / absent fetch metadata are refused with 403 and nothing is written; the strict set saves" do
      Application.put_env(:nebu_http, :admin_csrf_bypass, true)
      params = %{"compliance_group_claim_path" => "groups", "compliance_group_claim" => @compliance_value}

      bad = [
        {"cross-site", fn c -> c |> T.put_strict_fetch_headers() |> put_req_header("sec-fetch-site", "cross-site") end},
        {"same-site", fn c -> c |> T.put_strict_fetch_headers() |> put_req_header("sec-fetch-site", "same-site") end},
        {"iframe", fn c -> c |> T.put_strict_fetch_headers() |> put_req_header("sec-fetch-dest", "iframe") end},
        {"absent", fn c -> c end}
      ]

      for {label, header_fun} <- bad do
        session = fresh_role_session()
        conn = http(:post, @compliance_post, admin_user(), params, session, header_fun)
        assert conn.status == 403, "#{label}: answered #{conn.status}"
        refute_received {:tx, _, _}
        refute_received {:audit, _, _, _, _, _, _, _}
      end

      assert http(:post, @compliance_post, admin_user(), params, fresh_role_session()).status in [302, 303]
      assert_received {:tx, %{"compliance_group_claim" => @compliance_value}, true}
    end
  end

  describe "item 5: POST /admin/secrets/:name and GET /admin/secrets as compliance (needs the live database)" do
    @describetag :integration

    setup do
      base_setup(true)
      db_setup()
    end

    @tag ac: "item-5"
    test "POST /admin/secrets/:name as compliance answers 403 and writes no secret version" do
      _seed = put!(@plain)
      versions_before = length(versions(@plain))
      max_before = max_version(@plain)
      active_before = active_version(@plain)
      value = unique_value("must-not-be-written")

      conn = http(:post, "/admin/secrets/#{@plain}", compliance_user(), %{"secret" => %{"value" => value}})

      assert conn.status == 403
      refute conn.resp_body =~ value
      assert length(versions(@plain)) == versions_before
      assert max_version(@plain) == max_before
      assert active_version(@plain) == active_before
    end

    @tag ac: "item-5"
    test "GET /admin/secrets as compliance answers 200 with the list, a History link and no set control" do
      _seed = put!(@plain)

      conn = http(:get, "/admin/secrets", compliance_user())

      assert conn.status == 200
      doc = parse!(conn.resp_body)
      assert [row | _] = Floki.find(doc, ~s([data-role="secret-row"][data-secret-name="#{@plain}"]))
      assert Floki.find(row, ~s(a[href="/admin/secrets/#{@plain}/history"])) != [], "the compliance session gets the History link"

      assert Floki.find(doc, ~s(input[name="secret[value]"])) == [], "no set control for a compliance session"
      assert Floki.find(doc, ~s(form[action^="/admin/secrets/"])) == []
    end
  end

  # ══════════════════════════════════════════════════════════════════════════
  # Item 6: rolling-upgrade note and behavioural fail-closed tests of the verifier blobs
  # ══════════════════════════════════════════════════════════════════════════

  describe "item 6: upgrade notes" do
    @tag ac: "item-6"
    test "CHANGELOG.md states the rolling-upgrade gap of the pending-bound refresh token" do
      lines = @root |> Path.join("CHANGELOG.md") |> File.read!() |> String.split("\n")

      assert Enum.any?(lines, fn line ->
               line =~ "idp_rt_enc" and line =~ "matrix_sessions" and line =~ ~r/rolling/i and line =~ ~r/first refresh/i and line =~ ~r/(drain|restart)/i
             end),
             "one CHANGELOG line must name idp_rt_enc, matrix_sessions, the rolling upgrade, the failing first refresh and 'restart or drain all nodes together'"
    end
  end

  describe "item 6: a copied verifier blob fails closed (live database)" do
    @describetag :integration

    @https "https://app.example.com/cb"

    setup do
      T.enable_oauth()
      T.reset_rate_limits()
      priv = T.setup_idp!()

      on_exit(fn ->
        T.clear_oauth_config()
        T.restore_rate_limits()
        Application.delete_env(:nebu_http, :oauth_repo)
      end)

      {:ok, priv: priv, cid: T.oauth_client!([@https])}
    end

    @tag ac: "item-6"
    test "authorize callback: the verifier blob of another request ends the flow in server_error before the IdP", %{priv: priv, cid: cid} do
      flow_a = T.start_flow(cid, @https)
      flow_b = T.start_flow(cid, @https)
      copy_blob!("oauth_authz_requests", "idp_code_verifier_enc", from: flow_b.state, to: flow_a.state)

      test_pid = self()
      id_token = T.sign_id_token(priv, %{"sub" => T.unique_sub(), "nonce" => flow_a.nonce})

      Application.put_env(:nebu_http, :matrix_sso_token_override, fn ->
        send(test_pid, :idp_contacted)
        {:ok, id_token, "idp-rt-" <> T.rand(10)}
      end)

      conn = T.callback([{"code", "idp-code-" <> T.rand()}, {"state", flow_a.state}], [flow_a.cookie])

      T.assert_error_redirect(conn, @https, "server_error", "fragment", T.param(flow_a.pairs, "state"))
      refute_received :idp_contacted, "the verifier is decrypted before the IdP exchange: a failed decrypt must stop the flow there"
      assert T.count_for("oauth_codes", cid) == 0
      assert T.rows_for("oauth_consent_requests", cid) == [], "no consent row for the tampered request"

      # control: the untouched request still completes (the failure above is the copied blob, not the setup)
      T.assert_consent_redirect(T.finish_flow(flow_b, priv))
    end

    @tag ac: "item-6"
    test "account flow: the verifier blob of another login request ends in server_error and creates no account session; the untampered flow completes", %{priv: priv} do
      flow_a = T.account_start!()
      flow_b = T.account_start!()
      copy_blob!("oauth_account_login_requests", "idp_verifier_enc", from: flow_b.state, to: flow_a.state)

      sub_a = T.unique_sub()
      sub_b = T.unique_sub()
      uid_a = T.provision_user!(sub_a)
      uid_b = T.provision_user!(sub_b)

      conn = T.account_finish(flow_a, priv, sub_a)

      assert conn.status == 500, "a tampered verifier must stop the sign-in with the server_error page (got #{conn.status})"
      refute conn.resp_body =~ "idp_verifier", "no column name in the page"
      assert T.account_cookie_from(conn) == nil
      assert T.account_session_count(uid_a) == 0

      # control: the untouched request completes (the failure above is the copied blob, not the setup)
      ok = T.account_finish(flow_b, priv, sub_b)
      assert ok.status == 303, "control: the untampered flow must complete, got #{ok.status}"
      assert T.account_cookie_from(ok) != nil
      assert T.account_session_count(uid_b) == 1
    end
  end

  defp copy_blob!(table, column, from: from_state, to: to_state) when table in ["oauth_authz_requests", "oauth_account_login_requests"] and column in ["idp_code_verifier_enc", "idp_verifier_enc"] do
    T.privileged_sql!(
      "UPDATE #{table} SET #{column} = (SELECT #{column} FROM #{table} WHERE state_hash = $1) WHERE state_hash = $2",
      [T.sha256_hex(from_state), T.sha256_hex(to_state)]
    )

    %{rows: [[same]]} =
      T.privileged_sql!("SELECT a.#{column} = b.#{column} FROM #{table} a, #{table} b WHERE a.state_hash = $1 AND b.state_hash = $2", [
        T.sha256_hex(from_state),
        T.sha256_hex(to_state)
      ])

    assert same, "helper: the blob was not copied"
  end

  # true when `needle` (a binary) is a term, a map key/value or a list/tuple member anywhere inside `term`
  defp term_contains?(needle, needle), do: true

  defp term_contains?(%_{} = struct, needle), do: struct |> Map.from_struct() |> term_contains?(needle)
  defp term_contains?(map, needle) when is_map(map), do: Enum.any?(map, fn {k, v} -> term_contains?(k, needle) or term_contains?(v, needle) end)
  defp term_contains?(list, needle) when is_list(list), do: Enum.any?(list, &term_contains?(&1, needle))
  defp term_contains?(tuple, needle) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> term_contains?(needle)
  defp term_contains?(bin, needle) when is_binary(bin) and is_binary(needle), do: String.contains?(bin, needle)
  defp term_contains?(_other, _needle), do: false

  # a compliance (or other) session mounted on the Secrets LiveView through a real, signed session
  # moves the clock of an open socket: merges `changes` into the `current_user` the socket holds (what `session_usable?/2` reads at the tick)
  defp age_session!(view, changes) do
    :sys.replace_state(view.pid, fn state ->
      %{state | socket: %{state.socket | assigns: Map.update!(state.socket.assigns, :current_user, &Map.merge(&1, changes))}}
    end)
  end

  defp mount_live(path, user, extra_session \\ %{}) do
    sent =
      %{conn(:get, path) | secret_key_base: @skb}
      |> @endpoint.admin_session([])
      |> fetch_session()
      |> put_session("current_user", user)
      |> then(fn c -> Enum.reduce(extra_session, c, fn {k, v}, acc -> put_session(acc, k, v) end) end)
      |> then(fn c -> @endpoint.call(c, @endpoint.init([])) end)

    assert sent.status == 200, "GET #{path} answered #{sent.status}"
    {:ok, view, _html} = live(sent)
    view
  end

  # ── helpers of the revoke tests ───────────────────────────────────────────

  defp put!(name) do
    assert {:ok, %{version: version}} = Secrets.put(name, unique_value("hard"), "@admin:test.local")
    version
  end

  defp audit_count(name), do: length(audit_db_rows("secret_revoked", name))
end
