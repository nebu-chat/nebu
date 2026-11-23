defmodule Nebu.Matrix.Session.SessionRefreshTokenAadIntegrationTest do
  @moduledoc """
  RED-phase ATDD integration tests for story `secretbox-aad-adoption` (epic `secrets-module`),
  AC2 / AC5 / AC11 for `matrix_sessions.oidc_refresh_token` against a real PostgreSQL.

  Every WRITE path must produce a blob bound to

      Nebu.Web.SecretBox.aad_for("matrix_sessions.oidc_refresh_token", [user_id, device_id])

    * login (`POST /login` with `refresh_token: true`),
    * refresh rotation (`POST /refresh`, new IdP refresh token),
    * `Nebu.Matrix.Session.RefreshWorker` (`extend/3`, new IdP refresh token),
  and a legacy (v2 no-AAD) blob must be re-written AAD-bound on the next natural write even when the
  IdP returns no new refresh token (lazy migration, AC5; no bulk job). The re-written blob must not
  decrypt at another (user_id, device_id).

  Seams (all existing): `:matrix_oidc_refresh_override` (IdP leg), `:matrix_sso_token_override`
  (login code exchange), `:oidc_jwks`, `:sso_bootstrap_reader`, `:oidc_metadata_override`.

  Tagged `:integration` - excluded from `mix test`; runs via `make test-integration`.
  """

  use ExUnit.Case, async: false

  import Plug.Test
  import Plug.Conn
  import ExUnit.CaptureLog
  import Nebu.Secrets.TestSupport, only: [ensure_repo!: 0, isolate!: 0]

  @moduletag :integration

  alias Nebu.Matrix.SsoStore
  alias Nebu.Matrix.Session.MatrixSessionStore, as: Store
  alias Nebu.Web.SecretBox

  @server_name "test.local"
  @issuer "https://idp.example.com/realms/nebu"
  @audience "nebu-client"
  @kid "session-aad-key-1"
  @authorize "https://idp.example.com/realms/nebu/auth"
  @token_endpoint "https://idp.example.com/realms/nebu/token"
  @domain "matrix_sessions.oidc_refresh_token"
  @worker Nebu.Matrix.Session.RefreshWorker
  @router_opts Nebu.Web.Router.init([])

  defp future_exp, do: System.system_time(:second) + 3600
  defp aad(user, device), do: apply(SecretBox, :aad_for, [@domain, [user, device]])

  setup do
    ensure_repo!()
    isolate!()

    prev_rl = Application.get_env(:nebu_http, :rate_limit_disabled)
    Application.put_env(:nebu_http, :rate_limit_disabled, true)

    on_exit(fn ->
      case prev_rl do
        nil -> Application.delete_env(:nebu_http, :rate_limit_disabled)
        v -> Application.put_env(:nebu_http, :rate_limit_disabled, v)
      end

      for k <- [
            :server_name,
            :oidc_jwks,
            :sso_bootstrap_reader,
            :oidc_metadata_override,
            :matrix_sso_token_override,
            :matrix_oidc_refresh_override,
            :matrix_refresh_worker_lookahead_seconds
          ] do
        Application.delete_env(:nebu_http, k)
      end

      Nebu.Web.OidcTestSupport.clear()
    end)

    if Process.whereis(SsoStore) == nil, do: start_supervised!(SsoStore)
    priv = setup_oidc()

    sub = "aad" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    uid = "@" <> sub <> ":" <> @server_name

    _ = Nebu.Matrix.Session.TokenValidator.validate(uid, "user", "Aad Test", "aad@example.com")
    _ = Nebu.Matrix.Profile.DB.upsert_profile(uid, "Aad Test", nil)

    on_exit(fn ->
      if Process.whereis(Nebu.Repo) do
        for table <- ["matrix_sessions", "profiles", "users"] do
          _ = Ecto.Adapters.SQL.query(Nebu.Repo, "DELETE FROM #{table} WHERE user_id = $1", [uid])
        end
      end
    end)

    {:ok, priv_jwk: priv, sub: sub, user_id: uid}
  end

  # ── fixtures ──

  defp setup_oidc do
    jwk = JOSE.JWK.generate_key({:rsa, 2048})
    {_, priv_map} = JOSE.JWK.to_map(jwk)

    pub_jwk =
      jwk
      |> JOSE.JWK.to_public()
      |> JOSE.JWK.to_map()
      |> elem(1)
      |> Map.put("kid", @kid)
      |> Map.put("alg", "RS256")
      |> Map.put("use", "sig")

    Application.put_env(:nebu_http, :server_name, @server_name)
    Nebu.Web.OidcTestSupport.configure(@issuer, @audience)
    Application.put_env(:nebu_http, :oidc_jwks, [pub_jwk])

    encrypted_secret = Nebu.Admin.BootstrapLive.encrypt_secret("shhh")

    Application.put_env(:nebu_http, :sso_bootstrap_reader, fn
      "oidc_client_id" -> "nebu-client"
      "oidc_client_secret" -> encrypted_secret
      _ -> nil
    end)

    Application.put_env(:nebu_http, :oidc_metadata_override, %{
      "issuer" => @issuer,
      "authorization_endpoint" => @authorize,
      "token_endpoint" => @token_endpoint,
      "jwks_uri" => @issuer <> "/jwks"
    })

    Map.put(priv_map, "kid", @kid)
  end

  defp sign_id_token(priv_jwk, claims_in) do
    claims =
      Map.merge(
        %{"iss" => @issuer, "aud" => @audience, "exp" => future_exp(), "iat" => System.system_time(:second)},
        claims_in
      )

    {_, compact} =
      priv_jwk
      |> JOSE.JWK.from_map()
      |> then(&JOSE.JWT.sign(&1, %{"alg" => "RS256", "kid" => @kid}, claims))
      |> JOSE.JWS.compact()

    compact
  end

  defp call(method, path, body \\ nil) do
    conn =
      case body do
        nil -> conn(method, path)
        b -> conn(method, path, Jason.encode!(b)) |> put_req_header("content-type", "application/json")
      end

    Nebu.Web.Router.call(conn, @router_opts)
  end

  defp json(conn), do: Jason.decode!(conn.resp_body)
  defp location(conn), do: conn |> get_resp_header("location") |> List.first()

  # Inserts a session row directly with the given (already encrypted) OIDC refresh token blob.
  defp insert_session(uid, device, blob, expires_in_s \\ 600) do
    at = Store.generate_opaque_token()
    rt = Store.generate_opaque_token()

    :ok =
      Store.create(%{
        access_token: at,
        refresh_token: rt,
        user_id: uid,
        device_id: device,
        expires_at: DateTime.add(DateTime.utc_now(), expires_in_s, :second),
        oidc_refresh_token: blob
      })

    %{access_token: at, refresh_token: rt}
  end

  defp active_blob(uid, device) do
    {:ok, %{rows: rows}} =
      Ecto.Adapters.SQL.query(
        Nebu.Repo,
        """
        SELECT oidc_refresh_token FROM matrix_sessions
        WHERE user_id = $1 AND device_id = $2 AND revoked_at IS NULL
        ORDER BY created_at DESC LIMIT 1
        """,
        [uid, device]
      )

    case rows do
      [[blob]] -> blob
      [] -> nil
    end
  end

  defp session_rows(uid, device) do
    {:ok, %{rows: [[n]]}} =
      Ecto.Adapters.SQL.query(
        Nebu.Repo,
        "SELECT COUNT(*) FROM matrix_sessions WHERE user_id = $1 AND device_id = $2",
        [uid, device]
      )

    n
  end

  defp put_refresh_override(sub, new_rt) do
    test_pid = self()

    Application.put_env(:nebu_http, :matrix_oidc_refresh_override, fn rt ->
      send(test_pid, {:exchanged, rt})
      {:ok, %{"sub" => sub, "exp" => future_exp()}, new_rt}
    end)
  end

  defp run_one_refresh_cycle do
    Application.put_env(:nebu_http, :matrix_refresh_worker_lookahead_seconds, 3600)
    _ = stop_supervised(@worker)
    pid = start_supervised!(@worker)
    send(pid, :refresh)
    :sys.get_state(pid)
    pid
  end

  defp refresh!(refresh_token), do: call(:post, "/_matrix/client/v3/refresh", %{"refresh_token" => refresh_token})

  # ── AC2: login ──

  describe "AC2: login writes an AAD-bound blob" do
    @tag ac: "AC2"
    test "POST /login stores the OIDC refresh token bound to (user_id, device_id)", %{
      priv_jwk: priv,
      sub: sub,
      user_id: uid
    } do
      init =
        call(:get, "/_matrix/client/v3/login/sso/redirect?redirectUrl=" <> URI.encode_www_form("http://localhost:7070/#/home"))

      assert init.status == 302
      params = init |> location() |> URI.parse() |> Map.get(:query) |> URI.decode_query()
      id_token = sign_id_token(priv, %{"sub" => sub, "nonce" => params["nonce"]})

      Application.put_env(:nebu_http, :matrix_sso_token_override, fn -> {:ok, id_token, "login-idp-rt"} end)

      cb =
        call(:get, "/_matrix/client/v3/login/sso/redirect/oidc?code=authcode&state=" <> URI.encode_www_form(params["state"]))

      assert cb.status == 302
      login_token = cb |> location() |> URI.parse() |> Map.get(:query) |> URI.decode_query() |> Map.get("loginToken")

      resp =
        call(:post, "/_matrix/client/v3/login", %{
          "type" => "m.login.token",
          "token" => login_token,
          "refresh_token" => true,
          "device_id" => "LOGINDEV"
        })

      assert resp.status == 200

      blob = active_blob(uid, "LOGINDEV")
      assert is_binary(blob)
      assert {:ok, "login-idp-rt"} = SecretBox.decrypt(blob, aad: aad(uid, "LOGINDEV"))
      assert {:error, :decrypt_failed} = SecretBox.decrypt(blob)
      assert {:error, :decrypt_failed} = SecretBox.decrypt(blob, aad: aad(uid, "OTHERDEV"))
      assert {:error, :decrypt_failed} = SecretBox.decrypt(blob, aad: aad("@other:test.local", "LOGINDEV"))
    end
  end

  # ── AC2: /refresh ──

  describe "AC2: /refresh rotation" do
    @tag ac: "AC2"
    test "a bound blob is redeemed and the rotated IdP refresh token is stored bound again", %{sub: sub, user_id: uid} do
      s = insert_session(uid, "ROTDEV", SecretBox.encrypt("old-idp-rt", aad: aad(uid, "ROTDEV")))
      put_refresh_override(sub, "rotated-idp-rt")

      resp = refresh!(s.refresh_token)
      assert resp.status == 200
      assert_received {:exchanged, "old-idp-rt"}

      blob = active_blob(uid, "ROTDEV")
      assert {:ok, "rotated-idp-rt"} = SecretBox.decrypt(blob, aad: aad(uid, "ROTDEV"))
      assert {:error, :decrypt_failed} = SecretBox.decrypt(blob)
    end

    @tag ac: "AC2"
    test "a blob copied from another user's row is a confirmed failure: 401, no IdP call, session removed", %{
      sub: sub,
      user_id: uid
    } do
      stolen = SecretBox.encrypt("victim-idp-rt", aad: aad("@victim:test.local", "ROTDEV"))
      s = insert_session(uid, "COPYDEV", stolen)
      put_refresh_override(sub, nil)

      log =
        capture_log([level: :debug], fn ->
          resp = refresh!(s.refresh_token)
          assert resp.status == 401
          assert json(resp)["errcode"] == "M_UNKNOWN_TOKEN"
          refute resp.resp_body =~ stolen
          refute resp.resp_body =~ "victim-idp-rt"
        end)

      refute_received {:exchanged, _}
      assert session_rows(uid, "COPYDEV") == 0

      # AC11
      refute log =~ stolen
      refute log =~ "victim-idp-rt"
      refute log =~ "@victim:test.local"
    end

    @tag ac: "AC2"
    test "a blob copied from another device of the same user is rejected the same way", %{sub: sub, user_id: uid} do
      stolen = SecretBox.encrypt("other-device-rt", aad: aad(uid, "SOMEOTHERDEV"))
      s = insert_session(uid, "COPYDEV2", stolen)
      put_refresh_override(sub, nil)

      resp = refresh!(s.refresh_token)
      assert resp.status == 401
      refute_received {:exchanged, _}
    end
  end

  # ── AC5: lazy migration at this location ──

  describe "AC5: legacy blobs are re-written AAD-bound on the next natural write" do
    @tag ac: "AC5"
    test "/refresh with a legacy v2 no-AAD blob and NO new IdP token re-wraps the stored blob", %{sub: sub, user_id: uid} do
      s = insert_session(uid, "LEGDEV1", SecretBox.encrypt("legacy-idp-rt"))
      put_refresh_override(sub, nil)

      assert refresh!(s.refresh_token).status == 200
      assert_received {:exchanged, "legacy-idp-rt"}

      blob = active_blob(uid, "LEGDEV1")
      assert {:ok, "legacy-idp-rt"} = SecretBox.decrypt(blob, aad: aad(uid, "LEGDEV1"))
      assert {:error, :decrypt_failed} = SecretBox.decrypt(blob)
      # no longer decrypts at another location
      assert {:error, :decrypt_failed} = SecretBox.decrypt(blob, aad: aad(uid, "LEGDEV2"))
      assert {:error, :decrypt_failed} = SecretBox.decrypt(blob, aad: aad("@other:test.local", "LEGDEV1"))
    end

    @tag ac: "AC5"
    test "/refresh with a legacy blob and a rotated IdP token stores the NEW token bound", %{sub: sub, user_id: uid} do
      s = insert_session(uid, "LEGDEV3", SecretBox.encrypt("legacy-idp-rt-2"))
      put_refresh_override(sub, "new-idp-rt-2")

      assert refresh!(s.refresh_token).status == 200
      blob = active_blob(uid, "LEGDEV3")
      assert {:ok, "new-idp-rt-2"} = SecretBox.decrypt(blob, aad: aad(uid, "LEGDEV3"))
    end

    @tag ac: "AC5"
    test "the RefreshWorker re-wraps a legacy blob in place (no new IdP token)", %{sub: sub, user_id: uid} do
      _s = insert_session(uid, "WRKDEV1", SecretBox.encrypt("worker-legacy-rt"))
      put_refresh_override(sub, nil)

      run_one_refresh_cycle()

      assert_received {:exchanged, "worker-legacy-rt"}
      assert session_rows(uid, "WRKDEV1") == 1, "extend/3 works in place: no sibling row"

      blob = active_blob(uid, "WRKDEV1")
      assert {:ok, "worker-legacy-rt"} = SecretBox.decrypt(blob, aad: aad(uid, "WRKDEV1"))
      assert {:error, :decrypt_failed} = SecretBox.decrypt(blob)
      assert {:error, :decrypt_failed} = SecretBox.decrypt(blob, aad: aad(uid, "WRKDEV9"))
    end
  end

  # ── AC2: RefreshWorker.extend ──

  describe "AC2: RefreshWorker.extend writes AAD-bound" do
    @tag ac: "AC2"
    test "a rotated IdP token written by the worker is bound to (user_id, device_id)", %{sub: sub, user_id: uid} do
      _s = insert_session(uid, "WRKDEV2", SecretBox.encrypt("worker-old-rt", aad: aad(uid, "WRKDEV2")))
      put_refresh_override(sub, "worker-new-rt")

      run_one_refresh_cycle()

      assert_received {:exchanged, "worker-old-rt"}
      blob = active_blob(uid, "WRKDEV2")
      assert {:ok, "worker-new-rt"} = SecretBox.decrypt(blob, aad: aad(uid, "WRKDEV2"))
      assert {:error, :decrypt_failed} = SecretBox.decrypt(blob)
    end

    @tag ac: "AC2"
    test "a copied blob makes the worker hard-invalidate the session; no IdP call (like any decrypt failure)", %{
      sub: sub,
      user_id: uid
    } do
      stolen = SecretBox.encrypt("victim-rt", aad: aad("@victim:test.local", "WRKDEV3"))
      _s = insert_session(uid, "WRKDEV3", stolen)
      put_refresh_override(sub, nil)

      log = capture_log([level: :debug], fn -> run_one_refresh_cycle() end)

      refute_received {:exchanged, "victim-rt"}
      assert session_rows(uid, "WRKDEV3") == 0
      refute log =~ stolen
      refute log =~ "victim-rt"
    end
  end
end
