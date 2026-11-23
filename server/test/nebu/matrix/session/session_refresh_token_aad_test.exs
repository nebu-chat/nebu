defmodule Nebu.Matrix.Session.SessionRefreshTokenAadTest do
  @moduledoc """
  RED-phase ATDD unit tests for story `secretbox-aad-adoption` (epic `secrets-module`), AC2 + AC5 + AC11
  for `matrix_sessions.oidc_refresh_token` (no database needed; the DB write paths are in
  `session_refresh_token_aad_integration_test.exs`).

  Location AAD (normative, from the story):

      Nebu.Web.SecretBox.aad_for("matrix_sessions.oidc_refresh_token", [user_id, device_id])

  Under test: `Nebu.Matrix.HttpPublic.revalidate_with_idp/1`, the shared read path of `POST /refresh`
  and the `RefreshWorker`. It receives the session map (`user_id`, `device_id`, `oidc_refresh_token`).
  The IdP leg is short-circuited by the existing `:matrix_oidc_refresh_override` seam, which sends
  `{:exchanged, decrypted_rt}` to the test process so that "no IdP call is made with it" is observable.
  The `check_still_active` leg after the exchange needs the database; its outcome is irrelevant for
  these tests (wrapped), only whether the exchange happened and what `revalidate_with_idp/1` returned
  BEFORE it matters.

  `async: false`: mutates Application env.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Nebu.Matrix.HttpPublic
  alias Nebu.Web.SecretBox

  @domain "matrix_sessions.oidc_refresh_token"
  @user "@aadtest:test.local"
  @device "AADDEVICE"

  setup do
    Nebu.Secrets.TestSupport.isolate!()

    test_pid = self()

    Application.put_env(:nebu_http, :matrix_oidc_refresh_override, fn rt ->
      send(test_pid, {:exchanged, rt})
      {:ok, %{"sub" => "aadtest", "exp" => System.system_time(:second) + 3600}, nil}
    end)

    on_exit(fn -> Application.delete_env(:nebu_http, :matrix_oidc_refresh_override) end)
    :ok
  end

  defp aad(user, device), do: apply(SecretBox, :aad_for, [@domain, [user, device]])

  defp sess(blob, user \\ @user, device \\ @device),
    do: %{user_id: user, device_id: device, oidc_refresh_token: blob}

  # `revalidate_with_idp/1` may fail AFTER the exchange (no database in the unit run): never let that
  # mask the assertion on the decrypt step.
  defp revalidate(sess) do
    HttpPublic.revalidate_with_idp(sess)
  rescue
    e -> {:crashed_after_decrypt, e.__struct__}
  catch
    kind, _ -> {:crashed_after_decrypt, kind}
  end

  describe "AC2: reads use the (user_id, device_id) AAD" do
    @tag ac: "AC2"
    test "a blob bound to this (user_id, device_id) is decrypted and redeemed" do
      blob = SecretBox.encrypt("idp-refresh-token-1", aad: aad(@user, @device))

      _ = revalidate(sess(blob))

      assert_received {:exchanged, "idp-refresh-token-1"}
    end

    @tag ac: "AC2"
    test "a blob copied to a row with a different user_id fails like any decrypt failure; no IdP call" do
      blob = SecretBox.encrypt("victim-refresh-token", aad: aad("@victim:test.local", @device))

      assert {:error, :decrypt_failed} = HttpPublic.revalidate_with_idp(sess(blob, @user, @device))
      refute_received {:exchanged, _}
    end

    @tag ac: "AC2"
    test "a blob copied to a row with a different device_id fails; no IdP call" do
      blob = SecretBox.encrypt("other-device-token", aad: aad(@user, "OTHERDEVICE"))

      assert {:error, :decrypt_failed} = HttpPublic.revalidate_with_idp(sess(blob, @user, @device))
      refute_received {:exchanged, _}
    end

    @tag ac: "AC2"
    test "a blob bound to another location domain (e.g. the admin cookie) is rejected" do
      blob =
        SecretBox.encrypt("admin-cookie-rt",
          aad: apply(SecretBox, :aad_for, ["admin.session.oidc_refresh_token", [@user]])
        )

      assert {:error, :decrypt_failed} = HttpPublic.revalidate_with_idp(sess(blob))
      refute_received {:exchanged, _}
    end

    @tag ac: "AC2"
    test "the decrypt failure is a CONFIRMED (non-transient) failure: /refresh answers 401, not 503" do
      assert Nebu.Matrix.Session.RefreshErrors.transient?(:decrypt_failed) == false
      # guards that the AAD mismatch above is mapped to the same atom the 401 path classifies
      blob = SecretBox.encrypt("x", aad: aad("@victim:test.local", @device))
      assert {:error, reason} = HttpPublic.revalidate_with_idp(sess(blob))
      refute Nebu.Matrix.Session.RefreshErrors.transient?(reason)
    end
  end

  describe "AC5: legacy blobs stay readable at this location (read-compat)" do
    @tag ac: "AC5"
    test "a v2 no-AAD blob and a v1 blob decrypt and are redeemed, and a wrong-location AAD blob still fails" do
      v2_no_aad = SecretBox.encrypt("legacy-v2-token")
      v1 = legacy_v1_blob("legacy-v1-token", Nebu.Secrets.TestSupport.root_secret())

      _ = revalidate(sess(v2_no_aad))
      assert_received {:exchanged, "legacy-v2-token"}

      _ = revalidate(sess(v1))
      assert_received {:exchanged, "legacy-v1-token"}

      # the fallback must not become a bypass for a blob that is bound elsewhere
      bound_elsewhere = SecretBox.encrypt("bound-elsewhere", aad: aad("@victim:test.local", @device))
      assert {:error, :decrypt_failed} = HttpPublic.revalidate_with_idp(sess(bound_elsewhere))
      refute_received {:exchanged, "bound-elsewhere"}
    end

    @tag ac: "AC5"
    test "the legacy fallback is a per-location function that can be deleted later (documented marker)" do
      source = File.read!(Path.expand("../../../../lib/nebu/matrix/http_public.ex", __DIR__))

      assert source =~ ~r/legacy/i,
             "the matrix refresh-token legacy (no-AAD) read fallback must be a clearly named per-location function"

      assert source =~ "matrix_sessions.oidc_refresh_token"
    end
  end

  describe "AC11: no leakage" do
    @tag ac: "AC11"
    test "the AAD-mismatch path logs and returns neither the token, the blob nor the AAD parts" do
      victim = "@victim:test.local"
      blob = SecretBox.encrypt("victim-refresh-token", aad: aad(victim, @device))

      log =
        capture_log([level: :debug], fn ->
          result = HttpPublic.revalidate_with_idp(sess(blob))
          assert result == {:error, :decrypt_failed}
          refute inspect(result) =~ "victim-refresh-token"
        end)

      refute log =~ "victim-refresh-token"
      refute log =~ blob
      refute log =~ victim
      refute log =~ Nebu.Secrets.TestSupport.root_secret()
    end
  end

  defp legacy_v1_blob(plaintext, secret) do
    nonce = :crypto.strong_rand_bytes(12)
    key = :crypto.hash(:sha256, secret)
    {ct, tag} = :crypto.crypto_one_time_aead(:aes_256_gcm, key, nonce, plaintext, <<>>, true)
    Base.encode16(nonce <> ct <> tag, case: :lower)
  end
end
