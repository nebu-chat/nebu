defmodule Nebu.Admin.AdminSecretAadTest do
  @moduledoc """
  RED-phase ATDD tests for story `secretbox-aad-adoption` (epic `secrets-module`):

    * AC3  - admin session-cookie OIDC refresh token bound to
             `SecretBox.aad_for("admin.session.oidc_refresh_token", [sub])`; a blob taken from another
             admin's cookie fails closed (clean redirect to `/admin/login`, never a 500)
    * AC4  - `BootstrapLive.encrypt_secret/1` / `decrypt_secret/1` bound to a fixed
             `aad_for("server_config.oidc_client_secret", [<fixed non-empty part>])` context;
             `decrypt_secret/1` still maps every failure to `""`
    * AC5  - lazy migration for both locations: a legacy (v2 no-AAD / v1) blob still works, is
             re-written AAD-bound on the next natural write (cookie refresh / bootstrap re-save) and the
             re-written blob no longer decrypts at another location
    * AC11 - no plaintext / blob / sub in logs on the new failure paths

  The fixed part of the OIDC client secret context is chosen by the dev agent, so the AC4 tests assert
  observable properties (not decryptable without AAD, not decryptable at another domain, round trip,
  legacy read-compat) instead of naming it.

  Seams (existing, see `admin_token_refresh_test.exs`): `:admin_oidc_refresh_override`,
  `:admin_oidc_token_override`, `:admin_secret_at_rest`, `init_test_session/2`.
  `async: false`: mutates Application env.
  """

  use ExUnit.Case, async: false

  import Plug.Test
  import Plug.Conn
  import ExUnit.CaptureLog

  alias Nebu.Admin.Auth
  alias Nebu.Admin.BootstrapLive
  alias Nebu.Web.SecretBox

  @issuer "https://keycloak.example.com/realms/nebu"
  @client_id "nebu-admin"
  @cookie_domain "admin.session.oidc_refresh_token"

  setup do
    Nebu.Secrets.TestSupport.isolate!()

    Nebu.Web.OidcTestSupport.configure(@issuer, @client_id)

    Application.put_env(:nebu_http, :admin_oidc_config_reader, fn
      "oidc_client_id" -> @client_id
      "oidc_client_secret" -> BootstrapLive.encrypt_secret("client-secret")
      _ -> nil
    end)

    Application.put_env(:nebu_http, :server_name, "localhost")
    Application.put_env(:nebu_http, :admin_session_secure, false)

    Application.put_env(:nebu_http, :oidc_metadata_override, %{
      "issuer" => @issuer,
      "authorization_endpoint" => @issuer <> "/auth",
      "token_endpoint" => @issuer <> "/token"
    })

    on_exit(fn ->
      Nebu.Web.OidcTestSupport.clear()

      for k <- [
            :admin_oidc_config_reader,
            :server_name,
            :admin_session_secure,
            :oidc_metadata_override,
            :admin_oidc_token_override,
            :admin_oidc_refresh_override,
            :admin_oidc_refresh_mode_reader
          ] do
        Application.delete_env(:nebu_http, k)
      end
    end)

    :ok
  end

  # ── helpers ──

  defp cookie_aad(sub), do: apply(SecretBox, :aad_for, [@cookie_domain, [sub]])

  defp admin_claims(sub, exp) do
    %{
      "sub" => sub,
      "email" => "#{sub}@example.com",
      "nonce" => "the-nonce",
      "exp" => exp,
      "groups" => ["instance_admin"]
    }
  end

  # An authenticated admin session (as put_current_user would have written it) inside the refresh
  # window, carrying `blob` as the stored encrypted OIDC refresh token.
  defp authed_conn(sub, blob) do
    user = %{
      "sub" => sub,
      "email" => "#{sub}@example.com",
      "admin" => true,
      "session_exp" => System.system_time(:second) + 30
    }

    conn(:get, "/admin/dashboard")
    |> init_test_session(%{})
    |> put_session("current_user", user)
    |> put_session("admin_oidc_rt", blob)
  end

  defp put_refresh_override(sub, new_rt) do
    test_pid = self()

    Application.put_env(:nebu_http, :admin_oidc_refresh_override, fn rt ->
      send(test_pid, {:refresh_called, rt})
      {:ok, admin_claims(sub, System.system_time(:second) + 8 * 3600), new_rt}
    end)
  end

  defp legacy_v1_blob(plaintext, secret) do
    nonce = :crypto.strong_rand_bytes(12)
    key = :crypto.hash(:sha256, secret)
    {ct, tag} = :crypto.crypto_one_time_aead(:aes_256_gcm, key, nonce, plaintext, <<>>, true)
    Base.encode16(nonce <> ct <> tag, case: :lower)
  end

  # ── AC3 ──

  describe "AC3: admin cookie refresh token is bound to the admin subject" do
    @tag ac: "AC3"
    test "the login callback stores a blob bound to aad_for(admin.session.oidc_refresh_token, [sub])" do
      Application.put_env(:nebu_http, :admin_oidc_token_override, fn ->
        {:ok, admin_claims("kai", System.system_time(:second) + 60), "cookie-idp-rt"}
      end)

      conn =
        conn(:get, "/admin/callback")
        |> init_test_session(%{})
        |> put_session("admin_oidc_login", %{
          "state" => "the-state",
          "verifier" => "the-verifier",
          "nonce" => "the-nonce",
          "exp" => System.system_time(:second) + 600,
          "mode" => nil
        })
        |> Auth.callback(%{"code" => "auth-code", "state" => "the-state"})

      assert conn.status == 302
      stored = get_session(conn, "admin_oidc_rt")

      assert {:ok, "cookie-idp-rt"} = SecretBox.decrypt(stored, aad: cookie_aad("kai"))
      assert {:error, :decrypt_failed} = SecretBox.decrypt(stored)
      assert {:error, :decrypt_failed} = SecretBox.decrypt(stored, aad: cookie_aad("mallory"))
    end

    @tag ac: "AC3"
    test "a refresh with the correctly bound blob succeeds and stores the rotated token bound again" do
      blob = SecretBox.encrypt("old-cookie-rt", aad: cookie_aad("kai"))
      put_refresh_override("kai", "rotated-cookie-rt")

      out = Auth.fetch_current_user(authed_conn("kai", blob), [])

      assert_received {:refresh_called, "old-cookie-rt"}
      refute out.halted

      rotated = get_session(out, "admin_oidc_rt")
      assert {:ok, "rotated-cookie-rt"} = SecretBox.decrypt(rotated, aad: cookie_aad("kai"))
      assert {:error, :decrypt_failed} = SecretBox.decrypt(rotated)
    end

    @tag ac: "AC3"
    test "a blob taken from another admin's cookie fails closed: redirect to /admin/login, no 500, no IdP call" do
      stolen = SecretBox.encrypt("mallory-cookie-rt", aad: cookie_aad("mallory"))
      put_refresh_override("kai", nil)

      log =
        capture_log([level: :debug], fn ->
          out = Auth.fetch_current_user(authed_conn("kai", stolen), [])

          assert out.halted
          assert out.status == 302
          assert get_resp_header(out, "location") == ["/admin/login"]
          assert get_session(out, "current_user") == nil
          assert get_session(out, "admin_oidc_rt") == nil
        end)

      refute_received {:refresh_called, _}

      # AC11
      refute log =~ stolen
      refute log =~ "mallory-cookie-rt"
      refute log =~ "mallory"
    end

    @tag ac: "AC3"
    test "a blob bound for a different domain (a matrix session) is rejected too" do
      other = SecretBox.encrypt("matrix-rt", aad: apply(SecretBox, :aad_for, ["matrix_sessions.oidc_refresh_token", ["kai", "DEV"]]))
      put_refresh_override("kai", nil)

      out = Auth.fetch_current_user(authed_conn("kai", other), [])

      assert out.halted
      assert get_resp_header(out, "location") == ["/admin/login"]
      refute_received {:refresh_called, _}
    end
  end

  # ── AC5: admin cookie lazy migration ──

  describe "AC5: admin cookie legacy blobs" do
    @tag ac: "AC5"
    test "a legacy v2 no-AAD blob still refreshes and is re-written AAD-bound even without a new IdP token" do
      legacy = SecretBox.encrypt("legacy-cookie-rt")
      put_refresh_override("kai", nil)

      out = Auth.fetch_current_user(authed_conn("kai", legacy), [])

      assert_received {:refresh_called, "legacy-cookie-rt"}
      refute out.halted

      rewritten = get_session(out, "admin_oidc_rt")
      assert {:ok, "legacy-cookie-rt"} = SecretBox.decrypt(rewritten, aad: cookie_aad("kai"))
      assert {:error, :decrypt_failed} = SecretBox.decrypt(rewritten)
      # no longer decrypts at another admin's location
      assert {:error, :decrypt_failed} = SecretBox.decrypt(rewritten, aad: cookie_aad("mallory"))
    end

    @tag ac: "AC5"
    test "a legacy v1 blob still refreshes and a rotated token is stored bound" do
      v1 = legacy_v1_blob("legacy-v1-cookie-rt", Nebu.Secrets.TestSupport.root_secret())
      put_refresh_override("kai", "fresh-cookie-rt")

      out = Auth.fetch_current_user(authed_conn("kai", v1), [])

      assert_received {:refresh_called, "legacy-v1-cookie-rt"}
      assert {:ok, "fresh-cookie-rt"} = SecretBox.decrypt(get_session(out, "admin_oidc_rt"), aad: cookie_aad("kai"))
    end
  end

  # ── AC3: LiveView on_mount gate (refreshable?/2) ──

  describe "AC3: LiveView on_mount refreshable? gate uses the bound decrypt" do
    # `Auth.on_mount/4` funnels every mount to /admin/bootstrap while the instance has not finished
    # the bootstrap wizard (`server_config.bootstrap_completed` absent). These tests are about the
    # refreshable? gate, so they must not depend on whatever row an earlier test left in the shared DB:
    # install the `:admin_bootstrap_store` seam (`T.install_bootstrap_completed!/0`, which restores the
    # PRIOR env value afterwards).
    setup do
      Nebu.OAuth.TestSupport.install_bootstrap_completed!()
    end

    defp on_mount_session(sub, blob) do
      now = System.system_time(:second)

      %{
        "current_user" => %{
          "sub" => sub,
          "email" => "#{sub}@example.com",
          "admin" => true,
          # id_token expired: only the refreshable? grace path can keep the mount alive
          "session_exp" => now - 1,
          "refresh_grace_exp" => now + 180
        },
        "admin_oidc_rt" => blob
      }
    end

    defp run_on_mount(session) do
      Auth.on_mount(:require_admin, %{}, session, %Phoenix.LiveView.Socket{endpoint: Nebu.Admin.Endpoint})
    end

    @tag ac: "AC3"
    test "a blob bound to the admin's own sub keeps the mount alive" do
      blob = SecretBox.encrypt("kai-cookie-rt", aad: cookie_aad("kai"))

      assert {:cont, _socket} = run_on_mount(on_mount_session("kai", blob))
    end

    # Guards the DB-independence of this describe: with the row deleted it fails on ANY DB if the describe seam is
    # removed or narrowed. It does not exercise the real SQL read of bootstrap_completed?/0 (auth_bootstrap_gate_test does).
    @tag ac: "AC3"
    @tag :integration
    test "the own-sub mount stays alive when no bootstrap_completed row is stored" do
      alias Nebu.OAuth.TestSupport, as: T

      T.without_bootstrap_row!()

      blob = SecretBox.encrypt("kai-cookie-rt", aad: cookie_aad("kai"))

      assert {:cont, _socket} = run_on_mount(on_mount_session("kai", blob))
    end

    @tag ac: "AC3"
    test "a blob bound to another admin's sub halts and redirects to /admin/login" do
      stolen = SecretBox.encrypt("mallory-cookie-rt", aad: cookie_aad("mallory"))

      assert {:halt, socket} = run_on_mount(on_mount_session("kai", stolen))
      assert {:redirect, %{to: "/admin/login"}} = socket.redirected
    end
  end

  # ── AC4 ──

  describe "AC4: OIDC client secret (server_config.oidc_client_secret)" do
    @tag ac: "AC4"
    test "encrypt_secret/1 writes a blob bound to a fixed context; decrypt_secret/1 round-trips it" do
      blob = BootstrapLive.encrypt_secret("client-secret-value")

      assert blob =~ ~r/\Av2\./
      assert BootstrapLive.decrypt_secret(blob) == "client-secret-value"
      # bound: the AAD-less open must fail
      assert {:error, :decrypt_failed} = SecretBox.decrypt(blob)
    end

    @tag ac: "AC4"
    test "a blob bound to another location is mapped to \"\" (copy from a matrix session / admin cookie)" do
      for {domain, parts} <- [
            {"matrix_sessions.oidc_refresh_token", ["@u:test.local", "DEV"]},
            {"admin.session.oidc_refresh_token", ["kai"]}
          ] do
        blob = SecretBox.encrypt("copied-secret", aad: apply(SecretBox, :aad_for, [domain, parts]))
        assert BootstrapLive.decrypt_secret(blob) == ""
      end
    end

    @tag ac: "AC4"
    test "the other direction: the client-secret blob is useless as a session / cookie refresh token" do
      blob = BootstrapLive.encrypt_secret("client-secret-value")

      assert {:error, :decrypt_failed} =
               SecretBox.decrypt(blob, aad: apply(SecretBox, :aad_for, ["admin.session.oidc_refresh_token", ["kai"]]))
    end

    @tag ac: "AC4"
    test "decrypt_secret/1 still maps every failure to \"\" and never raises for bad input" do
      assert BootstrapLive.decrypt_secret("") == ""
      assert BootstrapLive.decrypt_secret(nil) == ""
      assert BootstrapLive.decrypt_secret("not-a-blob") == ""
      assert BootstrapLive.decrypt_secret("v2.deadbeef.00") == ""
      assert BootstrapLive.decrypt_secret(42) == ""

      tampered = BootstrapLive.encrypt_secret("client-secret-value")
      flipped = String.slice(tampered, 0..-2//1) <> if(String.ends_with?(tampered, "0"), do: "1", else: "0")
      assert BootstrapLive.decrypt_secret(flipped) == ""
    end
  end

  describe "AC5: OIDC client secret legacy blobs" do
    @tag ac: "AC5"
    test "a legacy v2 no-AAD blob and a v1 blob still decrypt (read-compat)" do
      assert BootstrapLive.decrypt_secret(SecretBox.encrypt("legacy-client-secret")) == "legacy-client-secret"

      v1 = legacy_v1_blob("legacy-v1-client-secret", Nebu.Secrets.TestSupport.root_secret())
      assert BootstrapLive.decrypt_secret(v1) == "legacy-v1-client-secret"
    end

    @tag ac: "AC5"
    test "a bootstrap re-save of a legacy value writes an AAD-bound blob that no longer decrypts elsewhere" do
      legacy = SecretBox.encrypt("legacy-client-secret")
      plaintext = BootstrapLive.decrypt_secret(legacy)
      assert plaintext == "legacy-client-secret"

      # the re-save path (draft -> server_config) goes through encrypt_secret/1
      resaved = BootstrapLive.encrypt_secret(plaintext)

      assert BootstrapLive.decrypt_secret(resaved) == "legacy-client-secret"
      assert {:error, :decrypt_failed} = SecretBox.decrypt(resaved)

      assert {:error, :decrypt_failed} =
               SecretBox.decrypt(resaved,
                 aad: apply(SecretBox, :aad_for, ["matrix_sessions.oidc_refresh_token", ["@u:test.local", "DEV"]])
               )
    end
  end
end
