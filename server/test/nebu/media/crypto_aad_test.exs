defmodule Nebu.Media.CryptoAadTest do
  @moduledoc """
  RED-phase ATDD tests for story `secretbox-v2` (epic `secrets-module`), AC3:
  `Nebu.Media.Crypto` gains AAD-capable variants while the 3-arity functions stay untouched.

  Chosen API (the dev agent MUST implement exactly this):

    * `Nebu.Media.Crypto.encrypt(plaintext, key, nonce, aad)` -> `ciphertext <> tag`
      (`aad` is a binary, passed verbatim to AES-256-GCM as additional authenticated data)
    * `Nebu.Media.Crypto.decrypt(blob, key, nonce, aad)` -> `{:ok, plaintext} | {:error, :decrypt_failed}`

  With `aad == <<>>` the 4-arity output is byte-identical to the 3-arity output.

  Not-yet-defined arities are called through `apply/3` so the red phase yields
  UndefinedFunctionError test failures instead of a suite-wide compile error.
  Pure unit tests; no env/state is touched, so `async: true`.
  """

  use ExUnit.Case, async: true

  alias Nebu.Media.Crypto

  @key :binary.copy(<<7>>, 32)
  @nonce :binary.copy(<<9>>, 12)

  defp enc4(pt, key, nonce, aad), do: apply(Crypto, :encrypt, [pt, key, nonce, aad])
  defp dec4(blob, key, nonce, aad), do: apply(Crypto, :decrypt, [blob, key, nonce, aad])

  defp reference_seal(pt, key, nonce, aad) do
    {ct, tag} = :crypto.crypto_one_time_aead(:aes_256_gcm, key, nonce, pt, aad, true)
    ct <> tag
  end

  describe "encrypt/4" do
    test "output is ciphertext <> 16-byte tag, equal to an independent AES-256-GCM seal with the aad" do
      blob = enc4("plaintext", @key, @nonce, "secret:a:1")
      assert blob == reference_seal("plaintext", @key, @nonce, "secret:a:1")
      assert byte_size(blob) == byte_size("plaintext") + 16
    end

    test "empty aad is byte-identical to the 3-arity output" do
      assert enc4("plaintext", @key, @nonce, <<>>) == Crypto.encrypt("plaintext", @key, @nonce)
    end

    test "different aad changes the tag" do
      b1 = enc4("plaintext", @key, @nonce, "a")
      b2 = enc4("plaintext", @key, @nonce, "b")
      assert b1 != b2
      # GCM is CTR-based: ciphertext part is aad-independent, only the tag differs
      ct_size = byte_size("plaintext")
      assert binary_part(b1, 0, ct_size) == binary_part(b2, 0, ct_size)
    end

    test "rejects a key that is not 32 bytes or a nonce that is not 12 bytes (parity with encrypt/3)" do
      assert_raise FunctionClauseError, fn -> enc4("x", :binary.copy(<<1>>, 16), @nonce, "a") end
      assert_raise FunctionClauseError, fn -> enc4("x", @key, :binary.copy(<<1>>, 8), "a") end
    end
  end

  describe "decrypt/4" do
    test "round trip with the same aad" do
      blob = enc4("hello", @key, @nonce, "secret:a:1")
      assert {:ok, "hello"} = dec4(blob, @key, @nonce, "secret:a:1")
    end

    test "different aad -> {:error, :decrypt_failed}" do
      blob = enc4("hello", @key, @nonce, "secret:a:1")
      assert {:error, :decrypt_failed} = dec4(blob, @key, @nonce, "secret:a:2")
      assert {:error, :decrypt_failed} = dec4(blob, @key, @nonce, <<>>)
    end

    test "decrypts a blob sealed independently with the same aad" do
      blob = reference_seal("ref", @key, @nonce, "bound")
      assert {:ok, "ref"} = dec4(blob, @key, @nonce, "bound")
    end

    test "wrong key or wrong nonce -> {:error, :decrypt_failed}" do
      blob = enc4("hello", @key, @nonce, "a")
      assert {:error, :decrypt_failed} = dec4(blob, :binary.copy(<<8>>, 32), @nonce, "a")
      assert {:error, :decrypt_failed} = dec4(blob, @key, :binary.copy(<<1>>, 12), "a")
    end

    test "tampered ciphertext and truncated blobs -> {:error, :decrypt_failed}" do
      blob = enc4("hello", @key, @nonce, "a")
      <<first, rest::binary>> = blob

      assert {:error, :decrypt_failed} =
               dec4(<<Bitwise.bxor(first, 1), rest::binary>>, @key, @nonce, "a")

      assert {:error, :decrypt_failed} = dec4(binary_part(blob, 0, 15), @key, @nonce, "a")
      assert {:error, :decrypt_failed} = dec4(<<>>, @key, @nonce, "a")
    end

    test "bad key/nonce sizes and non-binary blob -> {:error, :decrypt_failed} (parity with decrypt/3)" do
      blob = enc4("hello", @key, @nonce, "a")
      assert {:error, :decrypt_failed} = dec4(blob, :binary.copy(<<1>>, 16), @nonce, "a")
      assert {:error, :decrypt_failed} = dec4(blob, @key, :binary.copy(<<1>>, 8), "a")
      assert {:error, :decrypt_failed} = dec4(nil, @key, @nonce, "a")
    end

    test "empty plaintext round-trips" do
      assert {:ok, ""} = dec4(enc4("", @key, @nonce, "a"), @key, @nonce, "a")
    end

    test "empty-aad decrypt/4 opens an encrypt/3 blob and vice versa" do
      assert {:ok, "x"} = dec4(Crypto.encrypt("x", @key, @nonce), @key, @nonce, <<>>)
      assert {:ok, "x"} = Crypto.decrypt(enc4("x", @key, @nonce, <<>>), @key, @nonce)
    end

    test "aad-bound blob does not open through decrypt/3" do
      blob = enc4("x", @key, @nonce, "aad")
      assert {:error, :decrypt_failed} = Crypto.decrypt(blob, @key, @nonce)
    end
  end

  describe "3-arity functions are unchanged (existing callers)" do
    test "encrypt/3 equals an independent AES-256-GCM seal with empty aad (Go gcm.Seal parity)" do
      assert Crypto.encrypt("legacy", @key, @nonce) ==
               reference_seal("legacy", @key, @nonce, <<>>)
    end

    test "decrypt/3 round-trips and rejects a tampered tag" do
      blob = Crypto.encrypt("legacy", @key, @nonce)
      assert {:ok, "legacy"} = Crypto.decrypt(blob, @key, @nonce)
      n = byte_size(blob) - 1
      <<head::binary-size(^n), last>> = blob

      assert {:error, :decrypt_failed} =
               Crypto.decrypt(<<head::binary, Bitwise.bxor(last, 1)>>, @key, @nonce)
    end

    test "decrypt/3 error shape for bad inputs is unchanged" do
      assert {:error, :decrypt_failed} = Crypto.decrypt("short", @key, @nonce)
      assert {:error, :decrypt_failed} = Crypto.decrypt(nil, @key, @nonce)
    end

    test "3-arity and 4-arity are both exported (3-arity kept)" do
      Code.ensure_loaded!(Crypto)
      assert function_exported?(Crypto, :encrypt, 3)
      assert function_exported?(Crypto, :decrypt, 3)
      assert function_exported?(Crypto, :encrypt, 4)
      assert function_exported?(Crypto, :decrypt, 4)
    end
  end
end
