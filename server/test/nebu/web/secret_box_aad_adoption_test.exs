defmodule Nebu.Web.SecretBoxAadAdoptionTest do
  @moduledoc """
  RED-phase ATDD tests for story `secretbox-aad-adoption` (epic `secrets-module`, ADR-033 §7),
  `docs/stories/secrets-module/05-secretbox-aad-adoption.md`.

  Covers the `Nebu.Web.SecretBox` / boot-validation side of:

    * AC1  - `SecretBox.aad_for/2` (structured, length-prefixed AAD built by SecretBox itself),
             `ArgumentError` for an empty domain / empty part list / non-binary parts;
             no AAD-less `SecretBox.encrypt/decrypt/rewrap` call remains in `server/lib`
    * AC6  - `rewrap/2` of a v1 blob under a non-empty target AAD needs `legacy: true`
    * AC7  - one normalisation for every root/previous secret source (trim; env + `_FILE`)
    * AC8  - `Nebu.Application.validate_keyring!/0` (boot-time keyring validation, >= 32 bytes,
             comma/newline in the current secret, unreadable `_FILE`; message names only the variable)
    * AC11 - no plaintext / key material / blob bytes / AAD parts in errors or logs on the new paths

  The per-location tests (AC2 matrix sessions, AC3 admin cookie, AC4 OIDC client secret, AC5 lazy
  migration per location) live next to their domains:
  `test/nebu/matrix/session/session_refresh_token_aad_test.exs`,
  `test/nebu/admin/admin_secret_aad_test.exs`; AC9/AC10 (documents) in
  `test/nebu/secrets/secretbox_aad_docs_test.exs`.

  ## Normative definitions the dev agent MUST implement (names are part of the contract)

    * `Nebu.Web.SecretBox.aad_for(domain, parts)` -> binary. `domain` is a non-empty binary and
      `parts` a NON-empty list of binaries. The result is a canonical, injective, length-prefixed
      encoding of `domain` and EVERY part (`("a","bc")` and `("ab","c")` differ). Anything else raises
      `ArgumentError` whose message never contains a part value.
    * `Nebu.Web.SecretBox.rewrap(blob, aad: target, legacy: true)` is the only way to rewrap a v1
      (pure hex, no AAD) blob under a non-empty target AAD; without `legacy: true` the result is
      `{:error, :decrypt_failed}`.
    * `Nebu.Application.validate_keyring!/0` -> `:ok` or raises `RuntimeError` whose message names
      only the variable and the rule (never the value or a file path). Called from
      `Nebu.Application.start/2` (or `config/runtime.exs`).

  Not-yet-defined functions are invoked via `apply/3` so the red phase yields test failures
  (UndefinedFunctionError), not compile errors.

  Note on AC8 (StorageConfig fallback): story 04 (`media-storage-consumes-secrets`) already removed
  the silent env/default credential fallback from `Nebu.Media.StorageConfig` ("No fallback to the
  boot-time config"), so there is nothing left to assert for that sentence of AC8.

  `async: false`: mutates Application + System env; everything is restored in `on_exit`.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Nebu.Web.SecretBox

  @env_vars ~w(NEBU_INTERNAL_SECRET NEBU_INTERNAL_SECRET_FILE
               NEBU_INTERNAL_SECRET_PREVIOUS NEBU_INTERNAL_SECRET_PREVIOUS_FILE)

  @current "current-root-secret-for-aad-adoption-0123456789"
  @old "previous-root-secret-for-aad-adoption-9876543210"

  @lib Path.expand("../../../lib", __DIR__)

  setup do
    Nebu.Secrets.TestSupport.isolate!()

    saved_env = Map.new(@env_vars, fn v -> {v, System.get_env(v)} end)
    Enum.each(@env_vars, &System.delete_env/1)
    Application.put_env(:nebu_http, :admin_secret_at_rest, @current)

    tmp = Path.join(System.tmp_dir!(), "secretbox_aad_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)

    on_exit(fn ->
      Enum.each(saved_env, fn
        {v, nil} -> System.delete_env(v)
        {v, val} -> System.put_env(v, val)
      end)

      File.rm_rf!(tmp)
    end)

    {:ok, tmp: tmp}
  end

  # ── seams ──

  defp aad_for(domain, parts), do: apply(SecretBox, :aad_for, [domain, parts])

  defp use_env_secret(value) do
    Application.delete_env(:nebu_http, :admin_secret_at_rest)
    System.put_env("NEBU_INTERNAL_SECRET", value)
  end

  defp validate!, do: apply(Nebu.Application, :validate_keyring!, [])

  # test-local v1 blob: hex(nonce <> ct <> tag) under SHA-256(secret), empty AAD
  defp build_v1(plaintext, secret) do
    nonce = :crypto.strong_rand_bytes(12)
    key = :crypto.hash(:sha256, secret)
    {ct, tag} = :crypto.crypto_one_time_aead(:aes_256_gcm, key, nonce, plaintext, <<>>, true)
    Base.encode16(nonce <> ct <> tag, case: :lower)
  end

  # ── AC1 ──

  describe "AC1: aad_for/2" do
    @tag ac: "AC1"
    test "returns a non-empty, deterministic binary" do
      aad = aad_for("matrix_sessions.oidc_refresh_token", ["@u:test.local", "DEV1"])
      assert is_binary(aad)
      assert byte_size(aad) > 0
      assert aad == aad_for("matrix_sessions.oidc_refresh_token", ["@u:test.local", "DEV1"])
    end

    @tag ac: "AC1"
    test "the encoding is injective across domain and part boundaries" do
      pairs = [
        {aad_for("d", ["a", "bc"]), aad_for("d", ["ab", "c"])},
        {aad_for("a", ["bc"]), aad_for("ab", ["c"])},
        {aad_for("d", ["ab"]), aad_for("d", ["a", "b"])},
        {aad_for("d", ["a:b"]), aad_for("d", ["a", "b"])},
        {aad_for("d", ["a\0b"]), aad_for("d", ["a", "b"])},
        {aad_for("d", ["x", "y"]), aad_for("d", ["y", "x"])},
        {aad_for("d1", ["x"]), aad_for("d2", ["x"])}
      ]

      for {a, b} <- pairs, do: refute(a == b)
    end

    @tag ac: "AC1"
    test "a grid of (domain, parts) combinations is pairwise distinct" do
      domains = ["a", "ab", "a.b", "matrix_sessions.oidc_refresh_token"]
      parts = [["x"], ["xy"], ["x", "y"], ["xy", "z"], ["x", "yz"], ["x", "y", "z"], ["\0"], ["\0\0"]]
      all = for d <- domains, p <- parts, do: aad_for(d, p)
      assert length(Enum.uniq(all)) == length(all)
    end

    @tag ac: "AC1"
    test "an empty domain, an empty part list and non-binary arguments raise ArgumentError" do
      assert_raise ArgumentError, fn -> aad_for("", ["x"]) end
      assert_raise ArgumentError, fn -> aad_for("d", []) end
      assert_raise ArgumentError, fn -> aad_for(:d, ["x"]) end
      assert_raise ArgumentError, fn -> aad_for("d", "x") end
      assert_raise ArgumentError, fn -> aad_for("d", [42]) end
      assert_raise ArgumentError, fn -> aad_for(nil, nil) end
    end

    @tag ac: "AC1"
    test "encrypt/decrypt with aad_for binds the blob to the structured context" do
      aad = aad_for("test.domain", ["@a:test.local", "DEV"])
      blob = SecretBox.encrypt("top-secret-plaintext", aad: aad)

      assert {:ok, "top-secret-plaintext"} = SecretBox.decrypt(blob, aad: aad)
      assert {:error, :decrypt_failed} = SecretBox.decrypt(blob)

      for other <- [
            aad_for("test.domain", ["@b:test.local", "DEV"]),
            aad_for("test.domain", ["@a:test.local", "DEV2"]),
            aad_for("other.domain", ["@a:test.local", "DEV"])
          ] do
        assert {:error, :decrypt_failed} = SecretBox.decrypt(blob, aad: other)
      end
    end

    @tag ac: "AC1"
    test "no call site in server/lib uses SecretBox encrypt/decrypt/rewrap without AAD" do
      # SecretBox itself and the legacy-import migration (reads a v1 blob that has no location) are
      # the only places allowed to name the AAD-less forms (the OAuth modules were bound to their rows in
      # story oauth-modules-aad-binding).
      allowed = [
        Path.join(@lib, "nebu/web/secret_box.ex"),
        Path.join(@lib, "nebu/secrets/migration/storage_credentials.ex")
      ]

      offenders =
        @lib
        |> Path.join("**/*.ex")
        |> Path.wildcard()
        |> Enum.reject(&(&1 in allowed))
        |> Enum.flat_map(fn file ->
          lines = file |> File.read!() |> String.split("\n")

          lines
          |> Enum.with_index()
          |> Enum.filter(fn {line, idx} ->
            # code lines only (skip comments); a call is `SecretBox.<fun>(`
            not String.match?(line, ~r/^\s*#/) and
              String.match?(line, ~r/SecretBox\.(encrypt|decrypt|rewrap)\(/) and
              not (lines |> Enum.slice(idx, 4) |> Enum.join("\n") |> String.contains?("aad"))
          end)
          |> Enum.map(fn {_line, idx} -> "#{Path.relative_to(file, @lib)}:#{idx + 1}" end)
        end)

      assert offenders == [],
             "AAD-less SecretBox calls remain in server/lib (AC1): #{inspect(offenders)}"
    end
  end

  # ── AC6 ──

  describe "AC6: rewrap/2 v1 caveat" do
    @tag ac: "AC6"
    test "a v1 blob is NOT rewrapped under a non-empty target AAD without legacy: true" do
      v1 = build_v1("legacy-plaintext", @current)
      target = aad_for("test.domain", ["row-1"])

      assert {:error, :decrypt_failed} = SecretBox.rewrap(v1, aad: target)
      assert {:error, :decrypt_failed} = SecretBox.rewrap(v1, aad: target, legacy: false)
    end

    @tag ac: "AC6"
    test "legacy: true rewraps the v1 blob into a v2 blob bound to the target AAD" do
      v1 = build_v1("legacy-plaintext", @current)
      target = aad_for("test.domain", ["row-1"])

      assert {:ok, "v2." <> _ = v2} = SecretBox.rewrap(v1, aad: target, legacy: true)
      assert {:ok, "legacy-plaintext"} = SecretBox.decrypt(v2, aad: target)
      assert {:error, :decrypt_failed} = SecretBox.decrypt(v2, aad: aad_for("test.domain", ["row-2"]))
      assert {:error, :decrypt_failed} = SecretBox.decrypt(v2)
    end

    @tag ac: "AC6"
    test "a v2 blob rewrapped with a wrong from_aad still fails; the right from_aad works" do
      from = aad_for("test.domain", ["row-1"])
      to = aad_for("test.domain", ["row-2"])
      blob = SecretBox.encrypt("pt", aad: from)

      assert {:error, :decrypt_failed} =
               SecretBox.rewrap(blob, from_aad: aad_for("test.domain", ["row-3"]), aad: to)

      # legacy: true must not turn a v2 blob into an AAD bypass
      assert {:error, :decrypt_failed} =
               SecretBox.rewrap(blob, from_aad: aad_for("test.domain", ["row-3"]), aad: to, legacy: true)

      assert {:ok, moved} = SecretBox.rewrap(blob, from_aad: from, aad: to)
      assert {:ok, "pt"} = SecretBox.decrypt(moved, aad: to)
    end

    @tag ac: "AC6"
    test "the rewrap docs state the v1 caveat and name the legacy: true option" do
      {:docs_v1, _, _, _, _, _, docs} = Code.fetch_docs(SecretBox)

      text =
        for {{:function, :rewrap, _}, _, _, %{"en" => doc}, _} <- docs, into: "", do: doc

      assert text =~ "legacy: true"
      assert text =~ ~r/v1/
    end
  end

  # ── AC7 ──

  describe "AC7: source normalisation" do
    @tag ac: "AC7"
    test "leading/trailing whitespace and newlines of the current secret (env) are trimmed" do
      blob = SecretBox.encrypt("pt")
      use_env_secret("\n  " <> @current <> "  \r\n")

      assert {:ok, "pt"} = SecretBox.decrypt(blob)
    end

    @tag ac: "AC7"
    test "the current secret from a _FILE with surrounding whitespace is trimmed", %{tmp: tmp} do
      blob = SecretBox.encrypt("pt")
      path = Path.join(tmp, "current")
      File.write!(path, "\n  " <> @current <> "\n\n")
      Application.delete_env(:nebu_http, :admin_secret_at_rest)
      System.put_env("NEBU_INTERNAL_SECRET_FILE", path)

      assert {:ok, "pt"} = SecretBox.decrypt(blob)
    end

    @tag ac: "AC7"
    test "padded PREVIOUS entries (comma / newline, env and _FILE) keep working", %{tmp: tmp} do
      old_blob = build_v1("pt-old", @old)
      current_blob = SecretBox.encrypt("pt-current")

      # padded current secret from env + padded previous list: both sources normalised
      use_env_secret("  " <> @current <> "\n")
      System.put_env("NEBU_INTERNAL_SECRET_PREVIOUS", " ,\n  " <> @old <> " \r\n,, ")
      assert {:ok, "pt-old"} = SecretBox.decrypt(old_blob)
      assert {:ok, "pt-current"} = SecretBox.decrypt(current_blob)

      System.delete_env("NEBU_INTERNAL_SECRET_PREVIOUS")
      path = Path.join(tmp, "previous")
      File.write!(path, "\n  another-previous-secret-0123456789abcdef\r\n  " <> @old <> "  \n\n")
      System.put_env("NEBU_INTERNAL_SECRET_PREVIOUS_FILE", path)
      assert {:ok, "pt-old"} = SecretBox.decrypt(old_blob)
    end

    @tag ac: "AC7"
    test "a comma-separated NEBU_INTERNAL_SECRET_PREVIOUS_FILE keeps working (comma and newline)", %{tmp: tmp} do
      old_blob = build_v1("pt-old", @old)
      other_blob = build_v1("pt-other", "another-previous-secret-0123456789abcdef")
      use_env_secret(@current)

      path = Path.join(tmp, "previous-comma")
      File.write!(path, "another-previous-secret-0123456789abcdef," <> @old <> "\n")
      System.put_env("NEBU_INTERNAL_SECRET_PREVIOUS_FILE", path)

      assert {:ok, "pt-old"} = SecretBox.decrypt(old_blob)
      assert {:ok, "pt-other"} = SecretBox.decrypt(other_blob)
      assert :ok = Nebu.Web.SecretBox.validate_keyring!()
    end

    @tag ac: "AC7"
    test "the current secret is normalised identically on the encrypt side (padded env == trimmed app env)" do
      use_env_secret("  " <> @current <> "\n")
      blob = SecretBox.encrypt("pt")

      Application.put_env(:nebu_http, :admin_secret_at_rest, @current)
      System.delete_env("NEBU_INTERNAL_SECRET")
      assert {:ok, "pt"} = SecretBox.decrypt(blob)
    end
  end

  # ── AC8 ──

  describe "AC8: Nebu.Application.validate_keyring!/0" do
    @tag ac: "AC8"
    test "a valid keyring (current >= 32 bytes, previous entries >= 32 bytes, empty entries ignored) boots" do
      use_env_secret(@current)
      System.put_env("NEBU_INTERNAL_SECRET_PREVIOUS", @old <> ",,\n ," <> "x" <> String.duplicate("y", 40))
      assert validate!() == :ok
    end

    @tag ac: "AC8"
    test "exactly 32 bytes is accepted, 31 bytes is refused (current secret)" do
      use_env_secret(String.duplicate("k", 32))
      assert validate!() == :ok

      secret = String.duplicate("k", 31)
      use_env_secret(secret)
      error = assert_raise RuntimeError, fn -> validate!() end
      assert error.message =~ "NEBU_INTERNAL_SECRET"
      refute error.message =~ secret
    end

    @tag ac: "AC8"
    test "a too-short PREVIOUS entry refuses to boot, naming the variable but not the value" do
      use_env_secret(@current)
      short = "short-previous-secret"
      System.put_env("NEBU_INTERNAL_SECRET_PREVIOUS", @old <> "," <> short)

      error = assert_raise RuntimeError, fn -> validate!() end
      assert error.message =~ "NEBU_INTERNAL_SECRET_PREVIOUS"
      refute error.message =~ short
      refute error.message =~ @old
    end

    @tag ac: "AC8"
    test "a comma or a newline inside the current secret refuses to boot" do
      for bad <- [String.duplicate("a", 20) <> "," <> String.duplicate("b", 20),
                  String.duplicate("a", 20) <> "\n" <> String.duplicate("b", 20)] do
        use_env_secret(bad)
        error = assert_raise RuntimeError, fn -> validate!() end
        assert error.message =~ "NEBU_INTERNAL_SECRET"
        refute error.message =~ String.duplicate("a", 20)
      end
    end

    @tag ac: "AC8"
    test "an unreadable current _FILE refuses to boot without naming the path or the OS error", %{tmp: tmp} do
      Application.delete_env(:nebu_http, :admin_secret_at_rest)
      missing = Path.join(tmp, "does-not-exist-secret-file")
      System.put_env("NEBU_INTERNAL_SECRET_FILE", missing)

      error = assert_raise RuntimeError, fn -> validate!() end
      assert error.message =~ "NEBU_INTERNAL_SECRET_FILE"
      refute error.message =~ missing
      refute error.message =~ tmp
      refute error.message =~ "enoent"
    end

    @tag ac: "AC8"
    test "an unreadable PREVIOUS _FILE refuses to boot without naming the path", %{tmp: tmp} do
      use_env_secret(@current)
      missing = Path.join(tmp, "does-not-exist-previous-file")
      System.put_env("NEBU_INTERNAL_SECRET_PREVIOUS_FILE", missing)

      error = assert_raise RuntimeError, fn -> validate!() end
      assert error.message =~ "NEBU_INTERNAL_SECRET_PREVIOUS_FILE"
      refute error.message =~ missing
    end

    @tag ac: "AC8"
    test "Nebu.Application.start/2 (or runtime.exs) calls the keyring validation" do
      root = Path.expand("../../../..", __DIR__)

      sources =
        [Path.join(root, "server/lib/nebu/application.ex"), Path.join(root, "server/config/runtime.exs")]
        |> Enum.filter(&File.exists?/1)
        |> Enum.map_join("\n", &File.read!/1)

      assert sources =~ "validate_keyring!"
    end
  end

  # ── AC11 ──

  describe "AC11: no leakage on the new error paths" do
    @tag ac: "AC11"
    test "aad_for argument errors do not echo domain or part values" do
      for args <- [["", ["@alice:test.local"]], ["d", []], ["d", ["@alice:test.local", 42]]] do
        error = assert_raise ArgumentError, fn -> apply(SecretBox, :aad_for, args) end
        refute error.message =~ "alice"
      end
    end

    @tag ac: "AC11"
    test "failed AAD-bound decrypt / legacy rewrap return the bare error tuple and log nothing sensitive" do
      aad = aad_for("test.domain", ["@alice:test.local", "DEVICE-1"])
      plaintext = "very-secret-plaintext-value"
      blob = SecretBox.encrypt(plaintext, aad: aad)
      v1 = build_v1(plaintext, @current)

      log =
        capture_log([level: :debug], fn ->
          assert {:error, :decrypt_failed} =
                   SecretBox.decrypt(blob, aad: aad_for("test.domain", ["@bob:test.local", "DEVICE-1"]))

          assert {:error, :decrypt_failed} = SecretBox.rewrap(v1, aad: aad)
          assert {:error, :decrypt_failed} = SecretBox.rewrap(blob, from_aad: aad_for("x", ["y"]), aad: aad)
        end)

      for leaked <- [plaintext, blob, v1, @current, "alice", "bob", "DEVICE-1"] do
        refute log =~ leaked
      end
    end

    @tag ac: "AC11"
    test "the keyring validation message never contains key material" do
      use_env_secret("short-secret-value-xyz")
      error = assert_raise RuntimeError, fn -> validate!() end
      refute error.message =~ "short-secret-value-xyz"
      refute error.message =~ @current
    end
  end
end
