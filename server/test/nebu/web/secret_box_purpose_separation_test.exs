defmodule Nebu.Web.SecretBoxPurposeSeparationTest do
  @moduledoc """
  RED-phase regression tests for item 2 of the bug run `secrets-followups-hardening`
  (epic `secrets-module`, follow-up "LOW SEC #2" of `secretbox-aad-adoption`).

  `Nebu.Web.SecretBox.derive_keys!/1` and `derive_current_key!/1` accept any non-empty purpose,
  including `"nebu.secretbox.v2:" <> kid` (the HKDF info prefix of the SecretBox ENCRYPTION keys):
  that call returns the encryption key of the current secret. Required: a purpose that STARTS WITH
  the SecretBox info prefix raises `ArgumentError`; the message names the rule and never a value,
  the purpose, or key material. The fingerprint purpose `nebu.secrets.fingerprint.v1` keeps working.

  The keyring is manipulated like the other SecretBox tests: root secret through the Application
  env `:nebu_http, :admin_secret_at_rest`, previous secrets through `NEBU_INTERNAL_SECRET_PREVIOUS`
  (restored by `Nebu.Secrets.TestSupport.no_root_secret!/0`). `async: false` (global env).
  """

  use ExUnit.Case, async: false

  import Nebu.Secrets.TestSupport

  alias Nebu.Web.SecretBox

  @root "purpose-separation-root-0123456789abcdef-synthetic"
  @previous "purpose-separation-previous-fedcba9876543210-synthetic"
  @fingerprint_purpose "nebu.secrets.fingerprint.v1"
  @info_prefix "nebu.secretbox.v2:"

  setup do
    # isolate!/0 MUST run first (it snapshots the Application env it later restores)
    isolate!()
    no_root_secret!()
    Application.put_env(:nebu_http, :admin_secret_at_rest, @root)
    System.put_env("NEBU_INTERNAL_SECRET_PREVIOUS", @previous)
    :ok
  end

  # kid + HKDF exactly as SecretBox derives its encryption keys (the key this defect would hand out)
  defp kid(secret),
    do: :sha256 |> :crypto.hash("nebu.secretbox.v2.kid:" <> secret) |> Base.encode16(case: :lower) |> binary_part(0, 8)

  defp encryption_key(secret) do
    prk = :crypto.mac(:hmac, :sha256, :binary.copy(<<0>>, 32), secret)
    :crypto.mac(:hmac, :sha256, prk, @info_prefix <> kid(secret) <> <<1>>)
  end

  # the message of the ArgumentError `fun` raises; fails (not errors) when it returns or raises another error
  defp argument_error_message(fun) do
    result = fun.()
    flunk("expected ArgumentError, but the call returned #{inspect(byte_size(inspect(result)))} bytes of result")
  rescue
    error in ArgumentError -> Exception.message(error)
    error in ExUnit.AssertionError -> reraise error, __STACKTRACE__
    error -> flunk("expected ArgumentError, got #{inspect(error.__struct__)}")
  end

  defp assert_no_material(message, purpose) do
    material = [
      @root,
      @previous,
      encryption_key(@root),
      encryption_key(@previous),
      :crypto.hash(:sha256, @root),
      kid(@root),
      kid(@previous)
    ]

    for needle <- material do
      refute message =~ needle, "the error message leaks a value / key material"
      refute message =~ Base.encode16(needle, case: :lower), "the error message leaks hex key material"
      refute message =~ Base.encode16(needle, case: :upper), "the error message leaks hex key material"
      refute message =~ Base.encode64(needle), "the error message leaks base64 key material"
    end

    refute message =~ purpose, "the error message echoes the purpose"
  end

  describe "item 2: purpose separation of derive_keys!/1 and derive_current_key!/1" do
    @tag ac: "bug-secrets-followups-hardening-2"
    test "derive_current_key!/1 rejects the SecretBox encryption-key purpose with an ArgumentError" do
      purpose = @info_prefix <> kid(@root)

      message = argument_error_message(fn -> SecretBox.derive_current_key!(purpose) end)

      assert message =~ ~r/purpose/i, "the message must name the rule"
      assert_no_material(message, purpose)
    end

    @tag ac: "bug-secrets-followups-hardening-2"
    test "derive_keys!/1 rejects the SecretBox encryption-key purpose with an ArgumentError" do
      purpose = @info_prefix <> kid(@root)

      message = argument_error_message(fn -> SecretBox.derive_keys!(purpose) end)

      assert message =~ ~r/purpose/i, "the message must name the rule"
      assert_no_material(message, purpose)
    end

    @tag ac: "bug-secrets-followups-hardening-2"
    test "the kid of a PREVIOUS keyring entry and any other suffix are rejected too" do
      for suffix <- [kid(@previous), "", "deadbeef", "anything at all"],
          fun <- [&SecretBox.derive_keys!/1, &SecretBox.derive_current_key!/1] do
        purpose = @info_prefix <> suffix
        message = argument_error_message(fn -> fun.(purpose) end)

        assert_no_material(message, if(suffix == "", do: "\0never-matches\0", else: purpose))
      end
    end

    @tag ac: "bug-secrets-followups-hardening-2"
    test "encryption_key/1 of this test is the real SecretBox v2 key (the negatives above are not vacuous)" do
      blob = SecretBox.encrypt("purpose-separation-plaintext", aad: "aad")
      assert "v2." <> <<_kid::binary-size(8), ".", hex::binary>> = blob
      <<nonce::binary-size(12), sealed::binary>> = Base.decode16!(hex, case: :lower)

      assert {:ok, "purpose-separation-plaintext"} =
               Nebu.Media.Crypto.decrypt(sealed, encryption_key(@root), nonce, "aad")

      # an allowed purpose yields a different key, and the guarded call returns no key at all
      refute SecretBox.derive_current_key!(@fingerprint_purpose) == encryption_key(@root)
      assert_raise ArgumentError, fn -> SecretBox.derive_current_key!(@info_prefix <> kid(@root)) end
    end

    @tag ac: "bug-secrets-followups-hardening-2"
    test "the fingerprint purpose keeps working: 32-byte keys, one per keyring entry, current first" do
      assert [current, previous] = SecretBox.derive_keys!(@fingerprint_purpose)
      assert byte_size(current) == 32
      assert byte_size(previous) == 32
      refute current == previous

      assert SecretBox.derive_current_key!(@fingerprint_purpose) == current

      refute current == encryption_key(@root)
      refute previous == encryption_key(@previous)
    end

    @tag ac: "bug-secrets-followups-hardening-2"
    test "Nebu.Secrets.fingerprint/1 still works (16 lower-hex chars) and matches across the keyring" do
      value = unique_value("purpose-fp")
      fp = Nebu.Secrets.fingerprint(value)

      assert fp =~ ~r/\A[0-9a-f]{16}\z/
      assert Nebu.Secrets.fingerprint_matches?(value, fp) == true
    end

    @tag ac: "bug-secrets-followups-hardening-2"
    test "only a purpose that STARTS WITH the prefix is rejected: look-alikes still derive" do
      for purpose <- ["x." <> @info_prefix <> "abc", "nebu.secretbox.v2", "nebu.secretbox.v1:abc"] do
        assert byte_size(SecretBox.derive_current_key!(purpose)) == 32
        assert [_, _] = SecretBox.derive_keys!(purpose)
      end
    end
  end
end
