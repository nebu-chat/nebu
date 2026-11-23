defmodule Nebu.Admin.BootstrapLiveSecretRotationTest do
  @moduledoc """
  Regression tests for story `secretbox-v2` (MAJOR-1, code-review cycle 1).

  `Nebu.Admin.BootstrapLive.encrypt_secret/1` / `decrypt_secret/1` (the OIDC client
  secret at-rest path used by `Nebu.Admin.Auth`, `Nebu.Matrix.SsoLogin` and the bootstrap
  controller) delegate to `Nebu.Web.SecretBox`, so root-secret rotation
  (`NEBU_INTERNAL_SECRET_PREVIOUS`) and legacy v1 hex blobs keep working. Before the
  delegation this path used a private v1 copy that returned "" after a rotation and
  broke admin OIDC login / Matrix SSO.

  `async: false`: mutates Application + System env; restored in `on_exit`.
  """
  use ExUnit.Case, async: false

  alias Nebu.Admin.BootstrapLive

  @env_vars ~w(NEBU_INTERNAL_SECRET NEBU_INTERNAL_SECRET_FILE
               NEBU_INTERNAL_SECRET_PREVIOUS NEBU_INTERNAL_SECRET_PREVIOUS_FILE)

  @old "old-root-secret-for-oidc-client-ZYXWV"
  @new "new-root-secret-for-oidc-client-ABCDE"
  @client_secret "oidc-client-secret-PLAINTEXT-123"

  setup do
    saved_env = Map.new(@env_vars, fn v -> {v, System.get_env(v)} end)
    saved_app = Application.fetch_env(:nebu_http, :admin_secret_at_rest)

    Enum.each(@env_vars, &System.delete_env/1)
    Application.put_env(:nebu_http, :admin_secret_at_rest, @old)

    on_exit(fn ->
      Enum.each(saved_env, fn
        {v, nil} -> System.delete_env(v)
        {v, val} -> System.put_env(v, val)
      end)

      case saved_app do
        {:ok, val} -> Application.put_env(:nebu_http, :admin_secret_at_rest, val)
        :error -> Application.delete_env(:nebu_http, :admin_secret_at_rest)
      end
    end)

    :ok
  end

  # Legacy v1 blob: hex(nonce ‖ ciphertext ‖ tag) under SHA-256(secret), empty AAD.
  defp build_v1(plaintext, secret) do
    nonce = :crypto.strong_rand_bytes(12)

    {ct, tag} =
      :crypto.crypto_one_time_aead(
        :aes_256_gcm,
        :crypto.hash(:sha256, secret),
        nonce,
        plaintext,
        <<>>,
        true
      )

    Base.encode16(nonce <> ct <> tag, case: :lower)
  end

  defp rotate_to_new do
    Application.put_env(:nebu_http, :admin_secret_at_rest, @new)
    System.put_env("NEBU_INTERNAL_SECRET_PREVIOUS", @old)
  end

  describe "encrypt_secret/1 / decrypt_secret/1 round trip" do
    test "writes a v2 blob that round-trips and never contains the plaintext" do
      blob = BootstrapLive.encrypt_secret(@client_secret)

      assert blob =~ ~r/\Av2\.[0-9a-f]{8}\.[0-9a-f]+\z/
      refute blob =~ @client_secret
      assert BootstrapLive.decrypt_secret(blob) == @client_secret
    end

    test "decrypt_secret/1 returns \"\" for empty, garbage and non-binary input" do
      assert BootstrapLive.decrypt_secret("") == ""
      assert BootstrapLive.decrypt_secret("not-a-blob") == ""
      assert BootstrapLive.decrypt_secret("v2.deadbeef.zz") == ""
      assert BootstrapLive.decrypt_secret(nil) == ""
    end

    test "fails closed (raises) without a root secret" do
      Application.delete_env(:nebu_http, :admin_secret_at_rest)
      System.put_env("NEBU_INTERNAL_SECRET", "")

      assert_raise RuntimeError, ~r/key unavailable/, fn ->
        BootstrapLive.encrypt_secret(@client_secret)
      end
    end
  end

  describe "root secret rotation" do
    test "OIDC client secret encrypted under the OLD root secret decrypts after rotation" do
      blob = BootstrapLive.encrypt_secret(@client_secret)

      rotate_to_new()

      assert BootstrapLive.decrypt_secret(blob) == @client_secret
    end

    test "after rotation new blobs are written under the new key and the old secret can be dropped" do
      old_blob = BootstrapLive.encrypt_secret(@client_secret)
      rotate_to_new()
      new_blob = BootstrapLive.encrypt_secret(@client_secret)

      refute new_blob == old_blob

      System.delete_env("NEBU_INTERNAL_SECRET_PREVIOUS")

      assert BootstrapLive.decrypt_secret(new_blob) == @client_secret
      # old secret dropped from the keyring: the old blob is no longer readable
      assert BootstrapLive.decrypt_secret(old_blob) == ""
    end
  end

  describe "legacy v1 blobs (stored in server_config before secretbox-v2)" do
    test "a v1 hex blob under the current root secret still decrypts" do
      assert BootstrapLive.decrypt_secret(build_v1(@client_secret, @old)) == @client_secret
    end

    test "a v1 hex blob under the previous root secret decrypts after rotation" do
      v1 = build_v1(@client_secret, @old)

      rotate_to_new()

      assert BootstrapLive.decrypt_secret(v1) == @client_secret
    end

    test "a v1 hex blob under a root secret that is not in the keyring yields \"\"" do
      v1 = build_v1(@client_secret, "some-unrelated-root-secret-QQQQQQ")

      assert BootstrapLive.decrypt_secret(v1) == ""
    end
  end
end
