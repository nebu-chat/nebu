defmodule Nebu.Admin.ComplianceAdminLoginTest do
  @moduledoc """
  ATDD for story `compliance-admin-login` (REQ-2026-002) — Compliance officers sign in to the admin UI, the compliance claim is configurable, and a revoke names the version that becomes active.

  One test per Gherkin scenario, tagged `@tag ac: "<scenario-slug>"` (the first test under each tag is the scenario test; further tests with the same tag
  pin one more rule of the same scenario). Red until the story is implemented.

  ## Contract chosen by these tests (the story leaves it open)

    * Compliance config keys are read like the admin path: through `Nebu.Admin.Auth`'s `:admin_oidc_config_reader` seam
      (`fn key -> value | nil`): `compliance_group_claim`, `compliance_group_claim_path`, next to `admin_group_claim_path`.
    * Login: a compliance-only token gets `"admin" => false, "role" => "compliance"` and lands on `/admin/secrets`; an admin token gets
      `"role" => "admin"`; both claims => `403` + audit row `admin_login_refused` (metadata `%{"reason" => "both_claims"}`, actor = the `sub`) through the
      `:compliance, :audit_writer` seam.
    * Role mapping page: the compliance pair is saved by `POST /admin/config/role-mapping/compliance` with the form fields `compliance_group_claim` and
      `compliance_group_claim_path`; refusals are inline (`p[role="alert"][data-field=<field>]`, the input has `aria-invalid="true"` and
      `aria-describedby=<alert id>`); the audit row is `compliance_group_claim_changed` (target `server_config`, metadata keys `compliance_group_claim` and
      `compliance_group_claim_path`). The transaction goes through `Nebu.Admin.DB.save_config_audited/2` (seam `:admin_config_tx`).
    * Revoke: `Nebu.Secrets.revoke/4` with the option `deactivate: true` (`revoke/3` stays the default); the result has `deactivated: boolean`; a required
      secret cannot be deactivated (`{:error, :cannot_deactivate_required}`, nothing changed); the audit row `secret_revoked` additionally carries
      `active_version` (the resulting one, nil for none) and `deactivated`. The LiveView dialog offers a `phx-click="confirm_revoke"` button "Confirm revoke"
      and a button "Revoke and deactivate" that sends `phx-value-deactivate="true"`.

  The e2e parts (real Dex sign-in, WCAG checks, keyboard-only operation) are the story's Playwright scenarios, not part of this file.
  """
  use ExUnit.Case, async: false

  import Plug.Test
  import Plug.Conn
  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import Phoenix.ConnTest, only: [get: 2]

  import Nebu.Secrets.TestSupport,
    only: [
      ensure_repo!: 0,
      isolate!: 0,
      config!: 1,
      set_env!: 1,
      env_var: 1,
      unique_value: 1,
      versions: 1,
      active_version: 1,
      version_row: 2,
      audit_db_rows: 2,
      compliance_actor: 0,
      db_store: 0,
      env_store: 0
    ]

  alias Nebu.Admin.Auth
  alias Nebu.OAuth.TestSupport, as: T
  alias Nebu.Secrets
  alias Nebu.Secrets.Secret
  alias Nebu.Web.SecretBox

  @endpoint Nebu.Admin.Endpoint
  @skb String.duplicate("nebu-compliance-login-test-key", 3)

  @issuer "https://dex.example.com/dex"
  @audience "nebu-admin"
  @client_id "nebu-admin"

  @role_page "/admin/config/role-mapping"
  @compliance_post "/admin/config/role-mapping/compliance"
  @compliance_value "compliance_officer"

  @plain "test.alpha.plain_key"
  @required "test.alpha.required_key"

  defmodule CaptureAudit do
    @moduledoc false
    def log(actor, action, target_type, target_id, metadata, outcome, error_detail \\ nil) do
      send(Application.get_env(:nebu_http, :compliance_login_audit_sink), {:audit, actor, action, target_type, target_id, metadata, outcome, error_detail})

      case Application.get_env(:nebu_http, :compliance_login_audit_result, :ok) do
        :raise -> raise "audit table down (synthetic)"
        result -> result
      end
    end
  end

  defmodule FakeValidator do
    @moduledoc false
    @behaviour Nebu.Matrix.Session.TokenValidator

    @impl true
    def validate(user_id, system_role, display_name, email) do
      send(:compliance_login_listener, {:validate_called, user_id, system_role, display_name, email})
      {:ok, %{user_id: user_id, system_role: system_role, display_name: display_name, is_active: true, is_new: true}}
    end
  end

  setup do
    test_pid = self()

    Nebu.Web.OidcTestSupport.configure(@issuer, @audience)
    Application.put_env(:nebu_http, :admin_secret_at_rest, "compliance-admin-login-test-key")
    Application.put_env(:nebu_http, :server_name, "localhost")
    Application.put_env(:nebu_http, :admin_session_secure, false)
    Application.put_env(:nebu_http, :admin_csrf_bypass, true)

    Application.put_env(:nebu_http, :oidc_metadata_override, %{
      "issuer" => @issuer,
      "authorization_endpoint" => @issuer <> "/auth",
      "token_endpoint" => @issuer <> "/token"
    })

    T.put_env_scoped(:compliance_login_audit_sink, self())
    T.put_env_scoped(:compliance_login_audit_result, :ok)
    T.put_env_scoped(:audit_writer, CaptureAudit, :compliance)

    Application.put_env(:nebu_http, :admin_config_tx, fn changes, audit ->
      send(test_pid, {:tx, changes, audit != nil})

      case audit && audit.() do
        r when r in [nil, :ok] -> :ok
        {:error, reason} -> {:error, {:audit, reason}}
      end
    end)

    Application.put_env(:session_manager, :validator_module, FakeValidator)
    Process.register(self(), :compliance_login_listener)
    put_config(%{})

    on_exit(fn ->
      Nebu.Web.OidcTestSupport.clear()
      Application.delete_env(:session_manager, :validator_module)

      if Process.whereis(:compliance_login_listener) == self(), do: Process.unregister(:compliance_login_listener)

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

  # ── helpers: configuration, sessions, requests ─────────────────────────────

  defp now, do: System.system_time(:second)

  # The server_config values the admin / compliance checks and the OIDC client read (the `:admin_oidc_config_reader` seam).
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

  defp compliance_cfg(path \\ "groups", value \\ @compliance_value),
    do: %{"compliance_group_claim_path" => path, "compliance_group_claim" => value}

  defp install_bootstrap_store(completed?) do
    Application.put_env(:nebu_http, :admin_bootstrap_store, fn
      :bootstrap_completed?, [] -> {:ok, completed?}
      _op, _args -> :default
    end)
  end

  defp claims(sub, groups, extra \\ %{}),
    do: Map.merge(%{"sub" => sub, "email" => "#{sub}@example.com", "groups" => groups, "nonce" => "the-nonce", "exp" => now() + 3600}, extra)

  # Runs `/admin/callback` with the token leg stubbed to `claims` (every other check of the callback still runs).
  defp login(claims, state_extra \\ %{}) do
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

  defp cookie_aad(sub), do: SecretBox.aad_for("admin.session.oidc_refresh_token", [sub])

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

  defp admin_user(extra),
    do: Map.merge(%{"sub" => "admin-1", "email" => "admin@example.com", "admin" => true, "role" => "admin", "matrix_user_id" => "@admin:test.local"}, extra)

  # a conn carrying a signed admin-UI session (the cookie-less Plug.Test way the other admin tests use)
  defp session_conn(user, rt) do
    conn = conn(:get, "/admin/secrets") |> init_test_session(%{}) |> put_session("current_user", user)

    case rt do
      nil -> conn
      rt -> put_session(conn, "admin_oidc_rt", SecretBox.encrypt(rt, aad: cookie_aad(user["sub"])))
    end
  end

  # a request through the admin endpoint with a signed session
  defp http(method, path, user, params \\ %{}, extra_session \\ %{}) do
    conn =
      %{conn(method, path) | secret_key_base: @skb}
      |> @endpoint.admin_session([])
      |> fetch_session()
      |> put_session("current_user", user)

    conn =
      Enum.reduce(extra_session, conn, fn {k, v}, acc -> put_session(acc, k, v) end)
      |> Map.put(:body_params, params)
      |> Map.put(:params, params)
      |> T.put_strict_fetch_headers()

    @endpoint.call(conn, @endpoint.init([]))
  end

  defp location(conn), do: conn |> get_resp_header("location") |> List.first()

  defp socket, do: %Phoenix.LiveView.Socket{}
  defp redirect_target(%Phoenix.LiveView.Socket{redirected: {:redirect, %{to: to}}}), do: to
  defp redirect_target(_), do: nil

  # ══════════════════════════════════════════════════════════════════════════
  # (a) sign-in and session
  # ══════════════════════════════════════════════════════════════════════════

  # Scenario: A compliance-only user signs in to the admin UI with a compliance session
  #   Given a user whose verified token satisfies the compliance claim (compliance_group_claim_path and compliance_group_claim) and not the admin claim
  #   When the user completes the OIDC login at /admin/callback
  #   Then the admin-UI session holds "admin" => false and "role" => "compliance", with "session_exp" and "refresh_grace_exp" always written, the user lands on /admin/secrets (not /admin/dashboard, which would redirect back to the login), no Matrix identity is provisioned for it, and a user with the admin claim keeps "admin" => true and "role" => "admin"
  @tag ac: "a-compliance-only-user-signs-in-to-the-admin-ui-with-a-compliance"
  test "Scenario: A compliance-only user signs in to the admin UI with a compliance session" do
    put_config(compliance_cfg())

    conn = login(claims("sub-auditor", [@compliance_value]))

    assert conn.halted
    assert conn.status == 302, "a compliance-only token must sign in, the callback answered #{conn.status}"
    assert get_resp_header(conn, "location") == ["/admin/secrets"], "not /admin/dashboard: that would redirect back to the login"

    user = get_session(conn, "current_user")
    assert user["admin"] == false
    assert user["role"] == "compliance"
    assert is_integer(user["session_exp"]) and is_integer(user["refresh_grace_exp"]), "session_exp and refresh_grace_exp are always written"
    assert user["refresh_grace_exp"] > user["session_exp"]
    assert is_binary(get_session(conn, "admin_oidc_rt")), "the refresh token is stored: the session is refreshable"
    refute_received {:validate_called, _, _, _, _}, "no Matrix identity is provisioned for a compliance session"

    # an admin token keeps admin => true and role => admin and is provisioned as before
    admin = login(claims("sub-admin", ["instance_admin"]))
    assert admin.status == 302
    assert get_resp_header(admin, "location") == ["/admin/dashboard"]
    admin_user = get_session(admin, "current_user")
    assert admin_user["admin"] == true
    assert admin_user["role"] == "admin"
    assert_received {:validate_called, _, _, _, _}

    # compliance login disabled: the value without a stored path never matches (no any-key fallback), and an empty value disables it
    put_config(%{"compliance_group_claim" => @compliance_value})
    nopath = login(claims("sub-auditor", [@compliance_value]))
    assert nopath.status == 403
    assert get_session(nopath, "current_user") == nil

    put_config(compliance_cfg("groups", ""))
    empty = login(claims("sub-auditor", [@compliance_value]))
    assert empty.status == 403
    assert get_session(empty, "current_user") == nil
  end

  @tag ac: "a-compliance-only-user-signs-in-to-the-admin-ui-with-a-compliance"
  test "put_current_user, the callback and the refresh derive the role with ONE function: the claims decide admin / compliance" do
    put_config(compliance_cfg())

    compliance = conn(:get, "/x") |> init_test_session(%{}) |> Auth.put_current_user(claims("sub-auditor", [@compliance_value]))
    assert %{"admin" => false, "role" => "compliance"} = get_session(compliance, "current_user")

    admin = conn(:get, "/x") |> init_test_session(%{}) |> Auth.put_current_user(claims("sub-admin", ["instance_admin"]))
    assert %{"admin" => true, "role" => "admin"} = get_session(admin, "current_user")
  end

  @tag ac: "a-compliance-only-user-signs-in-to-the-admin-ui-with-a-compliance"
  test "the HTTP session refresh re-derives the role from the refreshed token: compliance stays compliance, admin stays admin, neither clears the session" do
    put_config(compliance_cfg())
    sub = "sub-auditor"

    # compliance-only: the session is kept (today it is dropped) with role => compliance
    Application.put_env(:nebu_http, :admin_oidc_refresh_override, fn "old-rt" -> {:ok, claims(sub, [@compliance_value]), "rotated-rt"} end)
    out = Auth.fetch_current_user(session_conn(compliance_user(%{"session_exp" => now() + 30}), "old-rt"), [])

    refute out.halted, "a compliance-only token keeps the session on refresh"
    assert %{"admin" => false, "role" => "compliance"} = out.assigns.current_user
    assert out.assigns.current_user["session_exp"] > now() + 30
    assert {:ok, "rotated-rt"} = SecretBox.decrypt(get_session(out, "admin_oidc_rt"), aad: cookie_aad(sub))

    # admin: role stays admin
    Application.put_env(:nebu_http, :admin_oidc_refresh_override, fn _ -> {:ok, claims("sub-admin", ["instance_admin"]), nil} end)
    out = Auth.fetch_current_user(session_conn(admin_user(%{"sub" => "sub-admin", "session_exp" => now() + 30}), "old-rt-admin"), [])
    refute out.halted
    assert %{"admin" => true, "role" => "admin"} = out.assigns.current_user

    # neither claim: the session is cleared and the user is sent to the login
    Application.put_env(:nebu_http, :admin_oidc_refresh_override, fn _ -> {:ok, claims(sub, ["somebody-else"]), nil} end)
    out = Auth.fetch_current_user(session_conn(compliance_user(%{"session_exp" => now() + 30}), "old-rt"), [])
    assert out.halted
    assert location(out) == "/admin/login"
    assert get_session(out, "current_user") == nil
  end

  # ══════════════════════════════════════════════════════════════════════════
  # (owner decision 1) both claims
  # ══════════════════════════════════════════════════════════════════════════

  # Scenario: A user whose token satisfies both claims is refused at login
  #   Given a user whose verified token satisfies the admin claim and the compliance claim
  #   When the user completes the OIDC login at /admin/callback
  #   Then the callback answers 403 with a fixed message that names neither a claim path nor a claim value, no admin or compliance session is created or kept, and exactly one audit row (action "admin_login_refused", reason "both_claims", actor = the subject, no claim value) records the refusal, and if that audit row cannot be written the login is still refused and one value-free error line is logged
  @tag ac: "a-user-whose-token-satisfies-both-claims-is-refused-at-login"
  test "Scenario: A user whose token satisfies both claims is refused at login" do
    put_config(compliance_cfg())

    conn = login(claims("sub-both", ["instance_admin", @compliance_value]))

    assert conn.halted
    assert conn.status == 403
    refute conn.resp_body =~ "groups", "the message names no claim path"
    refute conn.resp_body =~ @compliance_value, "the message names no claim value"
    refute conn.resp_body =~ "instance_admin", "the message names no claim value"
    assert get_session(conn, "current_user") == nil, "no admin or compliance session is created"
    assert get_session(conn, "admin_oidc_rt") == nil
    refute_received {:validate_called, _, _, _, _}

    assert_received {:audit, "sub-both", "admin_login_refused", _target_type, _target_id, metadata, _outcome, _detail}
    assert metadata["reason"] == "both_claims"
    refute inspect(metadata) =~ @compliance_value
    refute inspect(metadata) =~ "instance_admin"
    refute_received {:audit, _, _, _, _, _, _, _}, "exactly one audit row"
  end

  @tag ac: "a-user-whose-token-satisfies-both-claims-is-refused-at-login"
  test "both claims: when the audit row cannot be written the login is still refused and exactly one value-free error line is logged" do
    put_config(compliance_cfg())

    for result <- [{:error, :audit_down}, :raise] do
      Application.put_env(:nebu_http, :compliance_login_audit_result, result)

      log =
        capture_log([level: :error], fn ->
          conn = login(claims("sub-both", ["instance_admin", @compliance_value]))
          assert conn.status == 403
          assert get_session(conn, "current_user") == nil
        end)

      assert length(String.split(log, "[error]")) - 1 == 1, "exactly one error line for #{inspect(result)}, got: #{log}"
      refute log =~ @compliance_value
      refute log =~ "sub-both"
      refute log =~ "instance_admin"
      # drain the one audit attempt of this round
      assert_received {:audit, _, "admin_login_refused", _, _, _, _, _}
    end
  end

  @tag ac: "a-user-whose-token-satisfies-both-claims-is-refused-at-login"
  test "both claims at a session refresh: the session is dropped, the user goes to /admin/login, one audit row" do
    put_config(compliance_cfg())

    Application.put_env(:nebu_http, :admin_oidc_refresh_override, fn _ -> {:ok, claims("sub-both", ["instance_admin", @compliance_value]), nil} end)
    out = Auth.fetch_current_user(session_conn(admin_user(%{"sub" => "sub-both", "session_exp" => now() + 30}), "old-rt"), [])

    assert out.halted
    assert location(out) == "/admin/login"
    assert get_session(out, "current_user") == nil
    assert_received {:audit, "sub-both", "admin_login_refused", _, _, %{"reason" => "both_claims"}, _, _}
    refute_received {:audit, _, _, _, _, _, _, _}
  end

  # ══════════════════════════════════════════════════════════════════════════
  # (a)+(b) what a compliance session may reach
  # ══════════════════════════════════════════════════════════════════════════

  # Scenario: A compliance session reaches only the secrets pages and no other admin route
  #   Given a signed-in compliance session (admin false, role compliance, session_exp in the future, refresh token decryptable, bootstrap completed)
  #   When the session requests every admin route outside the secrets pages (dashboard, audit log, users, rooms, spaces, config including the role mapping and the claim mapping (GET and POST), logs, media, compliance, OAuth registrations and OAuth clients (GET and POST), and the admin LiveViews) and POST /admin/secrets/:name
  #   Then each route family answers with a redirect to /admin/login through :require_admin (HTTP) or the on_mount gate of the admin live_session (LiveView), with no state changed, and POST /admin/secrets/:name answers 403 with no version written; one test per route family proves it
  @tag ac: "a-compliance-session-reaches-only-the-secrets-pages-and-no-other"
  test "Scenario: A compliance session reaches only the secrets pages and no other admin route" do
    put_config(compliance_cfg())
    install_bootstrap_store(true)

    families = [
      {"admin LiveViews", [get: "/admin/dashboard", get: "/admin/audit-log", get: "/admin/logs", get: "/admin/media", get: "/admin/media/health"]},
      {"users, rooms, spaces",
       [
         get: "/admin/users",
         get: "/admin/rooms",
         get: "/admin/rooms/new",
         post: "/admin/rooms",
         get: "/admin/spaces",
         post: "/admin/spaces",
         post: "/admin/users/u/devices/d/rename"
       ]},
      {"config incl. role mapping, compliance claim and claim mapping",
       [
         get: "/admin/config",
         get: @role_page,
         post: @role_page,
         post: @compliance_post,
         get: "/admin/config/claim-mapping",
         post: "/admin/config/claim-mapping",
         post: "/admin/config/refresh-mode",
         post: "/admin/config/session-lifetime"
       ]},
      {"logs and media settings", [get: "/admin/logs/config", post: "/admin/logs/config/retention", get: "/admin/media/settings", post: "/admin/media/settings"]},
      {"compliance and OAuth",
       [
         get: "/admin/compliance",
         get: "/admin/oauth/registrations",
         post: "/admin/oauth/registrations/c1/approve",
         get: "/admin/oauth/clients",
         post: "/admin/oauth/clients/c1/revoke"
       ]}
    ]

    for {family, routes} <- families, {method, path} <- routes do
      conn = http(method, path, compliance_user())
      assert conn.status == 302, "#{family}: #{method} #{path} answered #{conn.status}, expected the redirect to /admin/login"
      assert location(conn) == "/admin/login", "#{family}: #{method} #{path} redirected to #{inspect(location(conn))}"
    end

    refute_received {:tx, _, _}, "no state changed"
    refute_received {:audit, _, _, _, _, _, _, _}

    # POST /admin/secrets/:name answers 403 (the compliance session may not SET a value)
    forbidden = http(:post, "/admin/secrets/#{@plain}", compliance_user(), %{"secret" => %{"value" => "must-not-be-written"}})
    assert forbidden.status == 403
  end

  @tag ac: "a-compliance-session-reaches-only-the-secrets-pages-and-no-other"
  test "the secrets LiveViews refuse a compliance session without an integer session_exp (follow-up LOW #4)" do
    install_bootstrap_store(true)
    session = %{"current_user" => Map.delete(compliance_user(), "session_exp")}

    assert {:halt, sock} = Nebu.Admin.SecretsAccess.on_mount(:require_secrets_role, %{}, session, socket())
    assert redirect_target(sock) == "/admin/login"

    assert {:halt, sock} = Nebu.Admin.SecretsAccess.on_mount(:require_compliance, %{}, session, socket())
    assert redirect_target(sock) == "/admin/login"
  end

  @tag ac: "a-compliance-session-reaches-only-the-secrets-pages-and-no-other"
  test "the secrets LiveViews halt a compliance session to /admin/login while bootstrap is not completed (follow-up LOW #4)" do
    install_bootstrap_store(false)
    session = %{"current_user" => compliance_user()}

    assert {:halt, sock} = Nebu.Admin.SecretsAccess.on_mount(:require_secrets_role, %{}, session, socket())
    assert redirect_target(sock) == "/admin/login"
  end

  @tag ac: "a-compliance-session-reaches-only-the-secrets-pages-and-no-other"
  test "an expired compliance session is accepted only inside the refresh grace bound, like the admin branch (follow-up LOW #4)" do
    install_bootstrap_store(true)
    sub = "sub-auditor"
    enc_rt = SecretBox.encrypt("a-refresh-token", aad: cookie_aad(sub))
    expired = compliance_user(%{"session_exp" => now() - 10, "refresh_grace_exp" => now() + 100})

    # expired, grace not passed, refresh token decrypts: still refreshable, the mount proceeds
    assert {:cont, _} = Nebu.Admin.SecretsAccess.on_mount(:require_secrets_role, %{}, %{"current_user" => expired, "admin_oidc_rt" => enc_rt}, socket())

    # expired, grace passed: refused
    past_grace = Map.put(expired, "refresh_grace_exp", now() - 1)
    assert {:halt, sock} = Nebu.Admin.SecretsAccess.on_mount(:require_secrets_role, %{}, %{"current_user" => past_grace, "admin_oidc_rt" => enc_rt}, socket())
    assert redirect_target(sock) == "/admin/login"

    # expired, no refresh token (or one that does not decrypt): refused
    assert {:halt, _} = Nebu.Admin.SecretsAccess.on_mount(:require_secrets_role, %{}, %{"current_user" => expired}, socket())
    assert {:halt, _} = Nebu.Admin.SecretsAccess.on_mount(:require_secrets_role, %{}, %{"current_user" => expired, "admin_oidc_rt" => "garbage"}, socket())
  end

  @tag ac: "a-compliance-session-reaches-only-the-secrets-pages-and-no-other"
  test "compliance?/1 requires \"admin\" => false: a session with both flags is never a compliance session" do
    refute Nebu.Admin.SecretsAccess.compliance?(%{"admin" => true, "role" => "compliance"})
    assert Nebu.Admin.SecretsAccess.compliance?(%{"admin" => false, "role" => "compliance"})
    refute Nebu.Admin.SecretsAccess.compliance?(%{"role" => "compliance"}), "a session that does not say admin => false is not trusted"
  end

  # ══════════════════════════════════════════════════════════════════════════
  # (c) role mapping page
  # ══════════════════════════════════════════════════════════════════════════

  # The session of an admin who has just signed in again for the role mapping page: the marker is written by the REAL callback in mode `reauth`
  # (with the compliance claim not yet configured, so that the admin token itself is not a "both claims" token).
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
    do: http(:post, @compliance_post, admin_user(%{"sub" => "admin-1"}), %{"compliance_group_claim_path" => path, "compliance_group_claim" => value}, session)

  defp post_admin_claim(session, value),
    do: http(:post, @role_page, admin_user(%{"sub" => "admin-1"}), %{"admin_group_claim" => value}, session)

  defp refused(conn, field) do
    assert conn.status == 200, "a refusal re-renders the form inline (200), got #{conn.status}"
    {:ok, doc} = Floki.parse_document(conn.resp_body)
    assert [alert] = Floki.find(doc, ~s(p[role="alert"][data-field="#{field}"])), "no inline error bound to #{field}"
    assert [alert_id] = Floki.attribute(alert, "id")
    assert [input] = Floki.find(doc, ~s(input[name="#{field}"]))
    assert Floki.attribute(input, "aria-invalid") == ["true"]
    assert alert_id in (input |> Floki.attribute("aria-describedby") |> Enum.flat_map(&String.split(&1, " ")))
    assert conn.private.plug_session["admin_reauth"] != nil, "a refusal keeps the marker"
    refute_received {:tx, _, _}
    refute_received {:audit, _, _, _, _, _, _, _}
    doc
  end

  # Scenario: The role mapping page sets, validates and disables the compliance claim
  #   Given an admin who has just signed in again for the role mapping page, so a fresh re-authentication marker bound to that page is present
  #   When the admin saves the compliance claim path and value, or saves an empty compliance value to disable compliance login
  #   Then a change is applied only when every rule holds and otherwise nothing is written: the path is a dot-path of non-empty segments of bounded length; the value is non-empty, is not a universal value of the admin form (openid, profile, email, offline_access, default-roles-*, everyone and the like, and the configured issuer and client ids), is not satisfied by the saving admin's own fresh sign-in (the same fingerprint check as the admin self-lockout guard, applied to the whole claims tree so the path can be chosen on the form; an undecidable check is a refusal), and does not make the compliance pair equal to the admin pair; the admin claim save is refused when its new value equals the stored compliance pair at the same path; an empty value disables compliance login and the page says so in words; the save needs the fresh marker and the marker is consumed after a successful write; each applied change writes exactly one audit row (action "compliance_group_claim_changed", metadata: the configured path and value as the admin row records its value, no token claim value beyond them, no secret), and every refusal is an inline error bound to its field (role="alert", aria-invalid, aria-describedby) with keyboard-only operation and no contrast or name-role-value failures (WCAG 2.1 AA)
  @tag ac: "the-role-mapping-page-sets-validates-and-disables-the-compliance-claim"
  test "Scenario: The role mapping page sets, validates and disables the compliance claim" do
    session = fresh_role_session()
    conn = post_compliance(session, "groups", @compliance_value)

    assert conn.status in [302, 303], "a valid pair is saved and the admin returns to the page, got #{conn.status}"
    assert location(conn) == @role_page
    assert_received {:tx, changes, true}
    assert changes == %{"compliance_group_claim" => @compliance_value, "compliance_group_claim_path" => "groups"}
    refute_received {:tx, _, _}

    assert_received {:audit, "@admin:test.local", "compliance_group_claim_changed", "server_config", _target, metadata, "success", _}
    assert metadata["compliance_group_claim"] == @compliance_value
    assert metadata["compliance_group_claim_path"] == "groups"
    refute inspect(metadata) =~ "ops", "no token claim value beyond the configured pair"
    refute_received {:audit, _, _, _, _, _, _, _}, "exactly one audit row"

    assert conn.private.plug_session["admin_reauth"] == nil, "single use: the marker is consumed after the successful write"
  end

  @tag ac: "the-role-mapping-page-sets-validates-and-disables-the-compliance-claim"
  test "the save needs the fresh marker: without one nothing is written and the admin is sent to sign in again" do
    put_config(%{})
    conn = http(:post, @compliance_post, admin_user(%{"sub" => "admin-1"}), %{"compliance_group_claim_path" => "groups", "compliance_group_claim" => @compliance_value})

    assert conn.status in [302, 303]
    assert location(conn) == Auth.reauth_start_path(@role_page)
    refute_received {:tx, _, _}
    refute_received {:audit, _, _, _, _, _, _, _}
  end

  @tag ac: "the-role-mapping-page-sets-validates-and-disables-the-compliance-claim"
  test "the path must be a dot-path of non-empty segments of bounded length: otherwise an inline error on the path field and nothing is written" do
    session = fresh_role_session()

    for bad <- ["", "a..b", ".groups", "groups.", String.duplicate("a", 300)] do
      refused(post_compliance(session, bad, @compliance_value), "compliance_group_claim_path")
    end
  end

  @tag ac: "the-role-mapping-page-sets-validates-and-disables-the-compliance-claim"
  test "a universal value of the admin form is refused on the value field" do
    session = fresh_role_session()

    for universal <- ["openid", "profile", "email", "offline_access", "Everyone", "default-roles-nebu"] do
      refused(post_compliance(session, "groups", universal), "compliance_group_claim")
    end
  end

  @tag ac: "the-role-mapping-page-sets-validates-and-disables-the-compliance-claim"
  test "a value the saving admin's own fresh sign-in satisfies is refused (it would make the admin a 'both claims' user at the next sign-in)" do
    session = fresh_role_session()

    # held at the chosen path; the admin's own admin value is held too (the pair would equal the admin pair)
    for held <- ["ops", "instance_admin"] do
      refused(post_compliance(session, "groups", held), "compliance_group_claim")
    end

    # the path can be chosen on the form: the check covers the whole claims tree, not only the admin claim path
    tree = fresh_role_session(%{"groups" => ["instance_admin"], "realm_access" => %{"roles" => ["auditors"]}})
    refused(post_compliance(tree, "realm_access.roles", "auditors"), "compliance_group_claim")

    # a value the admin does not hold is fine
    assert post_compliance(tree, "realm_access.roles", "somebody-elses-group").status in [302, 303]
  end

  @tag ac: "the-role-mapping-page-sets-validates-and-disables-the-compliance-claim"
  test "an undecidable check is a refusal: a sign-in token with more than 32 values cannot be checked" do
    many = fresh_role_session(%{"groups" => ["instance_admin" | Enum.map(1..40, &"g#{&1}")]})
    refused(post_compliance(many, "groups", "not-in-the-kept-part"), "compliance_group_claim")
  end

  @tag ac: "the-role-mapping-page-sets-validates-and-disables-the-compliance-claim"
  test "an empty value disables compliance login: saved, one audit row, and the page says so in words" do
    session = fresh_role_session()
    conn = post_compliance(session, "groups", "")

    assert conn.status in [302, 303], "an empty value is the way to disable, not a refusal; got #{conn.status}"
    assert_received {:tx, %{"compliance_group_claim" => ""}, true}
    assert_received {:audit, _, "compliance_group_claim_changed", "server_config", _, _, "success", _}
    refute_received {:audit, _, _, _, _, _, _, _}
    assert conn.private.plug_session["admin_reauth"] == nil

    # the page: disabled in words ...
    put_config(%{})
    page = http(:get, @role_page, admin_user(%{"sub" => "admin-1"}))
    assert page.status == 200
    assert page.resp_body =~ ~r/compliance login[^<]*disabled/i

    # ... and enabled with the pair when it is set
    put_config(compliance_cfg("groups", @compliance_value))
    page = http(:get, @role_page, admin_user(%{"sub" => "admin-1"}))
    assert page.resp_body =~ ~r/enabled/i
    assert page.resp_body =~ @compliance_value
  end

  @tag ac: "the-role-mapping-page-sets-validates-and-disables-the-compliance-claim"
  test "the admin claim save is refused when its new value equals the stored compliance pair at the same path" do
    # the marker is made while compliance is not configured; then the pair is stored
    session = fresh_role_session(%{"groups" => ["instance_admin", "auditors"]})
    put_config(compliance_cfg("groups", "auditors"))

    conn = post_admin_claim(session, "auditors")

    assert conn.status == 200
    {:ok, doc} = Floki.parse_document(conn.resp_body)
    assert [_] = Floki.find(doc, ~s(p[role="alert"][data-field="admin_group_claim"]))
    refute_received {:tx, _, _}
    refute_received {:audit, _, _, _, _, _, _, _}
    assert conn.private.plug_session["admin_reauth"] != nil, "a refusal keeps the marker"
  end

  # ══════════════════════════════════════════════════════════════════════════
  # (d) revoke names the successor (integration: live Nebu.Repo)
  # ══════════════════════════════════════════════════════════════════════════

  describe "(d) revoke names the version that becomes active (needs the live database: make test-integration)" do
    @describetag :integration

    setup do
      ensure_repo!()
      isolate!()
      Nebu.Release.migrate()
      Nebu.Admin.DB.upsert_server_config(%{"bootstrap_completed" => "true"})
      config!(stores: [db_store()], allow_env_overwrite: false, allow_read: false, posture: "normal")
      :ok
    end

    defp put!(name) do
      assert {:ok, %{version: version}} = Secrets.put(name, unique_value("cal"), "@admin:test.local")
      version
    end

    # leaves exactly ONE non-revoked version (the newest)
    defp reduce_to_single_version!(name) do
      newest = put!(name)

      for %{version: v, revoked_at: nil} <- versions(name), v != newest do
        assert {:ok, _} = Secrets.revoke(name, v, compliance_actor())
      end

      newest
    end

    defp plaintext_of(name) do
      assert {:ok, secret} = Secrets.fetch(name)
      Secret.expose(secret)
    end

    defp audit_rows_after(name, before), do: "secret_revoked" |> audit_db_rows(name) |> Enum.drop(before)
    defp audit_count(name), do: length(audit_db_rows("secret_revoked", name))

    defp live_user,
      do: %{"admin" => false, "role" => "compliance", "sub" => "sub-auditor", "matrix_user_id" => "@auditor:test.local", "session_exp" => now() + 3600, "refresh_grace_exp" => now() + 3780}

    defp mount_history(name) do
      path = "/admin/secrets/#{name}/history"
      sent = http_session_conn(path)
      assert sent.status == 200, "GET #{path} answered #{sent.status}"
      {:ok, view, _html} = live(sent)
      view
    end

    defp http_session_conn(path) do
      %{conn(:get, path) | secret_key_base: @skb}
      |> @endpoint.admin_session([])
      |> fetch_session()
      |> put_session("current_user", live_user())
      |> then(fn c -> @endpoint.call(c, @endpoint.init([])) end)
    end

    defp dialog(view) do
      {:ok, doc} = view |> render() |> Floki.parse_document()
      assert [dialog | _] = Floki.find(doc, ~s([data-role="revoke-confirm"])), "the confirm dialog is not open"
      dialog
    end

    defp dialog_text(dialog), do: dialog |> Floki.text() |> String.replace(~r/\s+/, " ")
    defp dialog_buttons(dialog), do: dialog |> Floki.find("button") |> Enum.map(&(&1 |> Floki.text() |> String.trim())) |> Enum.sort()

    defp request_revoke(view, name, version), do: render_hook(view, "request_revoke", %{"name" => name, "version" => Integer.to_string(version)})

    # Scenario: Revoking the active version names the version that becomes active and offers revoke and deactivate
    #   Given a compliance officer on the history page of a secret whose active version is 3 and whose version 2 is not revoked
    #   When the officer asks to revoke version 3 and then confirms the revoke
    #   Then the confirm dialog (role="dialog", aria-modal, focus inside, Cancel focused by default, Escape cancels) names version 2 as the version that becomes active and offers "Confirm revoke" (version 2 becomes active) and "Revoke and deactivate" (no version is active afterwards, which is refused for a required secret), and nothing else; with no earlier live version the dialog says that no version will be active and offers only "Revoke and deactivate" when the secret is not required; asking to revoke a version that is not the active one names that the active version stays unchanged and offers only "Confirm revoke"; a cancelled dialog changes nothing; each confirmed revoke writes one "secret_revoked" audit row with the name, version, fingerprint, the resulting active version and whether it was deactivated; and for media.storage.* a deactivated secret leaves the server without a database credential (fail closed, or the environment value where one is set), never the rotated-away predecessor
    @tag ac: "revoking-the-active-version-names-the-version-that-becomes-active-and"
    test "Scenario: Revoking the active version names the version that becomes active and offers revoke and deactivate" do
      _v1 = put!(@plain)
      v2 = put!(@plain)
      v3 = put!(@plain)
      assert active_version(@plain) == v3
      before = audit_count(@plain)
      view = mount_history(@plain)

      request_revoke(view, @plain, v3)
      dialog = dialog(view)

      assert Floki.attribute(dialog, "role") == ["dialog"]
      assert Floki.attribute(dialog, "aria-modal") == ["true"]
      text = dialog_text(dialog)

      assert text =~ ~r/version #{v2}\b[^.]*\b(becomes?|will become)\b[^.]*\bactive/i,
             "the dialog must name version #{v2} as the version that becomes active, got: #{text}"

      assert dialog_buttons(dialog) == ["Cancel", "Confirm revoke", "Revoke and deactivate"], "the two revoke choices and nothing else"
      assert [cancel] = Floki.find(dialog, "#revoke-confirm-cancel")
      assert Floki.attribute(cancel, "autofocus") != [], "Cancel is focused by default"

      [deactivate] = Enum.filter(Floki.find(dialog, "button"), &(String.trim(Floki.text(&1)) == "Revoke and deactivate"))
      assert Floki.attribute(deactivate, "phx-click") == ["confirm_revoke"]
      assert Floki.attribute(deactivate, "phx-value-deactivate") == ["true"]
      [confirm] = Enum.filter(Floki.find(dialog, "button"), &(String.trim(Floki.text(&1)) == "Confirm revoke"))
      assert Floki.attribute(confirm, "phx-value-deactivate") in [[], ["false"]]

      # a cancelled dialog (button or Escape) changes nothing
      render_hook(view, "cancel_revoke", %{})
      refute render(view) =~ ~s(data-role="revoke-confirm")
      request_revoke(view, @plain, v3)
      render_keydown(view, "cancel_revoke", %{"key" => "Escape"})
      refute render(view) =~ ~s(data-role="revoke-confirm")
      assert active_version(@plain) == v3
      assert version_row(@plain, v3).revoked_at == nil
      assert audit_count(@plain) == before

      # confirm: version 2 becomes active, one audit row names the resulting version and that it was not deactivated
      request_revoke(view, @plain, v3)
      view |> element(~s(button[phx-click="confirm_revoke"]), "Confirm revoke") |> render_click()

      assert active_version(@plain) == v2
      assert version_row(@plain, v3).revoked_at != nil
      assert [row] = audit_rows_after(@plain, before)
      assert row.metadata["name"] == @plain
      assert row.metadata["version"] == v3
      assert is_binary(row.metadata["fingerprint"])
      assert row.metadata["active_version"] == v2
      assert row.metadata["deactivated"] == false
    end

    @tag ac: "revoking-the-active-version-names-the-version-that-becomes-active-and"
    test "'Revoke and deactivate' leaves no active version, writes one audit row and the successor is not reinstated" do
      v1 = put!(@plain)
      v2 = put!(@plain)
      before = audit_count(@plain)
      view = mount_history(@plain)

      request_revoke(view, @plain, v2)
      view |> element(~s(button[phx-click="confirm_revoke"]), "Revoke and deactivate") |> render_click()

      assert active_version(@plain) == nil, "no version is active afterwards"
      assert version_row(@plain, v1).revoked_at == nil, "the predecessor is not touched ..."
      assert Secrets.fetch(@plain) == {:error, :not_set}, "... and not reinstated: the secret is unset"
      assert [row] = audit_rows_after(@plain, before)
      assert row.metadata["active_version"] == nil
      assert row.metadata["deactivated"] == true
    end

    @tag ac: "revoking-the-active-version-names-the-version-that-becomes-active-and"
    test "with no earlier live version the dialog says that no version will be active and offers only 'Revoke and deactivate'" do
      only = reduce_to_single_version!(@plain)
      view = mount_history(@plain)

      request_revoke(view, @plain, only)
      dialog = dialog(view)

      assert dialog_text(dialog) =~ ~r/no version will be active/i
      assert dialog_buttons(dialog) == ["Cancel", "Revoke and deactivate"]
    end

    @tag ac: "revoking-the-active-version-names-the-version-that-becomes-active-and"
    test "asking to revoke a version that is not the active one says the active version stays unchanged and offers only 'Confirm revoke'" do
      v1 = put!(@plain)
      _v2 = put!(@plain)
      v3 = put!(@plain)
      view = mount_history(@plain)

      request_revoke(view, @plain, v1)
      dialog = dialog(view)

      assert dialog_text(dialog) =~ ~r/active version (stays|remains) unchanged/i
      assert dialog_buttons(dialog) == ["Cancel", "Confirm revoke"]

      view |> element(~s(button[phx-click="confirm_revoke"]), "Confirm revoke") |> render_click()
      assert active_version(@plain) == v3
      assert version_row(@plain, v1).revoked_at != nil
    end

    @tag ac: "revoking-the-active-version-names-the-version-that-becomes-active-and"
    test "a deactivate request for a required secret is refused server-side: nothing changes" do
      _v1 = put!(@required)
      v2 = put!(@required)
      before = audit_count(@required)
      view = mount_history(@required)

      request_revoke(view, @required, v2)
      html = render_hook(view, "confirm_revoke", %{"name" => @required, "version" => Integer.to_string(v2), "deactivate" => "true"})

      assert active_version(@required) == v2
      assert version_row(@required, v2).revoked_at == nil
      assert audit_count(@required) == before
      assert html =~ ~r/required/i
    end

    @tag ac: "revoking-the-active-version-names-the-version-that-becomes-active-and"
    test "Secrets.revoke/4 with deactivate: true: no active version, fail closed (never the predecessor), the result and the audit row say so" do
      v1 = put!(@plain)
      v2 = put!(@plain)
      before = audit_count(@plain)

      assert {:ok, %{version: ^v2, active_version: nil, deactivated: true}} = Secrets.revoke(@plain, v2, compliance_actor(), deactivate: true)
      assert active_version(@plain) == nil
      assert Secrets.fetch(@plain) == {:error, :not_set}
      assert version_row(@plain, v1).revoked_at == nil
      assert [row] = audit_rows_after(@plain, before)
      assert row.metadata["deactivated"] == true
      assert Map.has_key?(row.metadata, "active_version") and row.metadata["active_version"] == nil
    end

    @tag ac: "revoking-the-active-version-names-the-version-that-becomes-active-and"
    test "Secrets.revoke/4 default (and revoke/3): the predecessor becomes active, deactivated is false" do
      v1 = put!(@plain)
      v2 = put!(@plain)

      assert {:ok, %{version: ^v2, active_version: ^v1, deactivated: false}} = Secrets.revoke(@plain, v2, compliance_actor(), deactivate: false)
      assert active_version(@plain) == v1
    end

    @tag ac: "revoking-the-active-version-names-the-version-that-becomes-active-and"
    test "Secrets.revoke/4 refuses to deactivate a required secret (media.storage.* are required): nothing changes" do
      # The registry declares both media.storage.* secrets as required. They are pinned WITHOUT writing a version: secret_versions is
      # append-only and the storage tests require a database without media.storage.* versions. The refusal is decided before any
      # database access, so no row has to exist.
      for name <- ["media.storage.access_key_id", "media.storage.secret_access_key"] do
        assert {:ok, %{required: true}} = Nebu.Secrets.Registry.lookup(name)
        before = audit_count(name)

        assert Secrets.revoke(name, 1, compliance_actor(), deactivate: true) == {:error, :cannot_deactivate_required}
        assert audit_count(name) == before
      end

      # The same refusal with a version that exists, on a test secret that is required (writes only to the test namespace).
      _v1 = put!(@required)
      v2 = put!(@required)
      before = audit_count(@required)

      assert Secrets.revoke(@required, v2, compliance_actor(), deactivate: true) == {:error, :cannot_deactivate_required}
      assert active_version(@required) == v2
      assert version_row(@required, v2).revoked_at == nil
      assert audit_count(@required) == before
    end

    @tag ac: "revoking-the-active-version-names-the-version-that-becomes-active-and"
    test "a deactivated secret falls back to the environment value where one is set, never to the rotated-away predecessor" do
      value1 = unique_value("cal-old")
      assert {:ok, %{version: v1}} = Secrets.put(@plain, value1, "@admin:test.local")
      v2 = put!(@plain)
      env_value = unique_value("cal-env")

      config!(stores: [db_store(), env_store()], allow_env_overwrite: false, allow_read: false, posture: "normal")
      set_env!(%{env_var(@plain) => env_value})

      assert {:ok, %{active_version: nil}} = Secrets.revoke(@plain, v2, compliance_actor(), deactivate: true)
      assert plaintext_of(@plain) == env_value
      refute plaintext_of(@plain) == value1
      assert version_row(@plain, v1).revoked_at == nil
    end
  end
end
