defmodule Nebu.Secrets.AadTest do
  @moduledoc """
  RED-phase ATDD tests for story `secrets-foundation` (epic `secrets-module`).

  Covers AC3 (the structured, length-prefixed AAD; Kassandra `secretbox-v2` LOW #2) of
  `docs/stories/secrets-module/02-secrets-foundation.md`. Target: `Nebu.Secrets.aad/2`
  (`@doc false`, public for tests) in `server/lib/nebu/secrets.ex` (does not exist yet).

  ## Normative AAD encoding (Dev Notes, "AAD")

      aad(name, version) =
        <<byte_size(d)::32, d::binary, byte_size(n)::32, n::binary, version::64>>
        with d = "nebu.secrets.secret_versions", n = name, version a positive integer.

  Story 05 (`secretbox-aad-adoption`) must stay byte-compatible with this encoding, so the
  exact bytes are asserted here. Any non-integer / zero / negative version raises
  `ArgumentError` (never a silent coercion into an ambiguous AAD).

  The DB-level proof (ciphertext copied to another `(name, version)` fails to decrypt) lives
  in `secrets_put_revoke_integration_test.exs`.
  """

  use ExUnit.Case, async: true

  alias Nebu.Secrets

  @domain "nebu.secrets.secret_versions"

  defp expected(name, version) do
    <<byte_size(@domain)::32, @domain::binary, byte_size(name)::32, name::binary, version::64>>
  end

  describe "AC3: exact AAD bytes" do
    test "aad/2 matches the length-prefixed layout from the Dev Notes" do
      assert Secrets.aad("test.alpha.plain_key", 1) == expected("test.alpha.plain_key", 1)
      assert Secrets.aad("test.alpha.hyphen-key", 42) == expected("test.alpha.hyphen-key", 42)
      assert Secrets.aad("a.b.c", 4_294_967_296) == expected("a.b.c", 4_294_967_296)
    end

    test "aad/2 is a non-empty binary (an empty AAD would silently disable the binding)" do
      aad = Secrets.aad("test.alpha.plain_key", 1)
      assert is_binary(aad)
      assert byte_size(aad) > 0
    end

    test "length is 4 + 28 + 4 + byte_size(name) + 8" do
      for name <- ["a.b.c", "test.alpha.plain_key", "x.y.ü"] do
        assert byte_size(Secrets.aad(name, 7)) == 4 + 28 + 4 + byte_size(name) + 8
      end
    end

    test "starts with the length-prefixed domain" do
      assert <<28::32, @domain::binary, _rest::binary>> = Secrets.aad("test.alpha.plain_key", 3)
    end

    test "is deterministic" do
      assert Secrets.aad("test.alpha.plain_key", 5) == Secrets.aad("test.alpha.plain_key", 5)
    end
  end

  describe "AC3: injectivity" do
    test "different versions give different AAD" do
      refute Secrets.aad("test.alpha.plain_key", 1) == Secrets.aad("test.alpha.plain_key", 2)
      refute Secrets.aad("test.alpha.plain_key", 255) == Secrets.aad("test.alpha.plain_key", 256)
    end

    test "different names give different AAD" do
      refute Secrets.aad("test.alpha.plain_key", 1) == Secrets.aad("test.alpha.hyphen-key", 1)
    end

    test "boundary shifts between name and version do not collide" do
      # With naive `name <> version` concatenation these pairs would collide; the length
      # prefix over the name makes the encoding injective.
      a = Secrets.aad("a.b.c", 1)
      b = Secrets.aad("a.b.c" <> <<0, 0, 0, 0, 0, 0, 0>>, 1)
      refute a == b

      # ("a","bc") vs ("ab","c")-style shift over name parts
      refute Secrets.aad("a.b.cd", 1) == Secrets.aad("a.b.c", 1)
      refute Secrets.aad("a.bc.d", 1) == Secrets.aad("a.b.c.d", 1)
      refute Secrets.aad("ab.c.d", 1) == Secrets.aad("a.bc.d", 1)
    end

    test "a ':'-concatenation collision pair stays distinct" do
      # name <> ":" <> version is ambiguous: ("x.y.k:1", 2) vs ("x.y.k", "1:2") - here the
      # integer version removes one side, but the name containing ':' must still be distinct.
      refute Secrets.aad("x.y.k:1", 2) == Secrets.aad("x.y.k", 12)
      refute Secrets.aad("x.y.k:12", 3) == Secrets.aad("x.y.k:1", 23)
    end

    test "a grid of (name, version) pairs is pairwise distinct" do
      names = ["a", "ab", "abc", "a.b.c", "a.b.cd", "a.b.c\0", "a.b.c\0\0", "test.alpha.plain_key"]
      versions = [1, 2, 255, 256, 65_535, 65_536, 4_294_967_295, 4_294_967_296, 9_223_372_036_854_775_807]

      all = for n <- names, v <- versions, do: Secrets.aad(n, v)
      assert length(Enum.uniq(all)) == length(all)
    end
  end

  describe "AC3: invalid versions raise ArgumentError" do
    test "zero, negative, non-integer and nil versions raise" do
      for bad <- [0, -1, -100, 1.0, 1.5, "1", nil, :one, [1], %{}] do
        assert_raise ArgumentError, fn -> Secrets.aad("test.alpha.plain_key", bad) end
      end
    end
  end
end
