defmodule Nebu.Web.SecretBoxTest do
  @moduledoc """
  RED-phase ATDD tests for story `secretbox-v2` (epic `secrets-module`, ADR-033 §2/§7).

  Covers AC1..AC7 of `docs/stories/secrets-module/01-secretbox-v2.md`.
  Target: `Nebu.Web.SecretBox` (`server/lib/nebu/web/secret_box.ex`). The AAD-capable
  `Nebu.Media.Crypto` variants are covered in `test/nebu/media/crypto_aad_test.exs`.

  ## Normative definitions (the dev agent MUST implement exactly these)

  Root secret sources (unchanged from v1, current key):
    1. `Application.get_env(:nebu_http, :admin_secret_at_rest)` (non-empty binary), else
    2. `NEBU_INTERNAL_SECRET_FILE` (file content, `String.trim/1`), else
    3. `NEBU_INTERNAL_SECRET`.
  Empty/unset => `encrypt`/`decrypt` raise (fail closed).

  Previous secrets (AC4): `NEBU_INTERNAL_SECRET_PREVIOUS_FILE` (file content) if that var is
  set, else `NEBU_INTERNAL_SECRET_PREVIOUS`. The value is split on newlines (`\\n`, `\\r\\n`)
  and commas, every entry is `String.trim/1`-ed, empty entries are dropped (never a key).
  Keyring = current secret + previous secrets.

  Key id (kid), 8 chars:

      kid(secret) = first 8 chars of lower-case hex of
                    SHA-256("nebu.secretbox.v2.kid:" <> secret)

  (domain-separated so the kid reveals nothing about the v1 key `SHA-256(secret)`.)

  v2 key derivation (HKDF-SHA256, RFC 5869; salt = empty => HashLen zero bytes; L = 32):

      key(secret) = HKDF-SHA256(ikm = secret, salt = "", info = "nebu.secretbox.v2:" <> kid(secret), 32)

  v2 blob layout:

      "v2." <> kid <> "." <> lower_hex(nonce(12) <> ciphertext <> tag(16))

  AES-256-GCM with the 12-byte random nonce; AAD = the raw `aad:` binary (empty when absent).

  v1 blob layout (read-only, never written): `hex(nonce(12) <> ciphertext <> tag(16))`
  (upper- or lower-case hex accepted) under key `SHA-256(secret)`, empty AAD. v1 is pure hex,
  so the `v2.` prefix is unambiguous.

  API under test: `encrypt/1`, `encrypt/2 (plaintext, aad: binary)`, `decrypt/1`,
  `decrypt/2 (blob, aad: binary)` -> `{:ok, plaintext} | {:error, :decrypt_failed}`,
  `rewrap/2 (blob, aad: binary)` -> `{:ok, v2_blob_under_current_kid} | {:error, :decrypt_failed}`
  (`aad:` is applied to BOTH decrypting the old blob and encrypting the new one).

  Not-yet-defined functions are invoked via `apply/3` so the red phase yields test failures
  (UndefinedFunctionError), not a compile error that would break the whole suite.

  `async: false`: mutates Application + System env; everything is restored in `on_exit`.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Nebu.Web.SecretBox

  @env_vars ~w(NEBU_INTERNAL_SECRET NEBU_INTERNAL_SECRET_FILE
               NEBU_INTERNAL_SECRET_PREVIOUS NEBU_INTERNAL_SECRET_PREVIOUS_FILE)

  @current "current-root-secret-0123456789-abcdef"
  @old "old-root-secret-ZYXWVUTSRQ-9876543210"
  @older "older-root-secret-QWERTYUIOP-1357924680"

  setup do
    saved_env = Map.new(@env_vars, fn v -> {v, System.get_env(v)} end)
    saved_app = Application.fetch_env(:nebu_http, :admin_secret_at_rest)
    saved_level = Logger.level()

    Enum.each(@env_vars, &System.delete_env/1)
    Application.put_env(:nebu_http, :admin_secret_at_rest, @current)

    tmp = Path.join(System.tmp_dir!(), "secretbox_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)

    on_exit(fn ->
      Enum.each(saved_env, fn
        {v, nil} -> System.delete_env(v)
        {v, val} -> System.put_env(v, val)
      end)

      case saved_app do
        {:ok, val} -> Application.put_env(:nebu_http, :admin_secret_at_rest, val)
        :error -> Application.delete_env(:nebu_http, :admin_secret_at_rest)
      end

      Logger.configure(level: saved_level)
      File.rm_rf!(tmp)
    end)

    {:ok, tmp: tmp}
  end

  # ── test-local reference implementation (independent of the module under test) ──

  defp kid(secret) do
    :crypto.hash(:sha256, "nebu.secretbox.v2.kid:" <> secret)
    |> Base.encode16(case: :lower)
    |> binary_part(0, 8)
  end

  # RFC 5869 HKDF-SHA256, empty salt (=> 32 zero bytes), single block (L <= 32).
  defp hkdf_sha256(ikm, salt, info, len) when len <= 32 do
    salt = if salt == <<>>, do: :binary.copy(<<0>>, 32), else: salt
    prk = :crypto.mac(:hmac, :sha256, salt, ikm)
    :crypto.mac(:hmac, :sha256, prk, info <> <<1>>) |> binary_part(0, len)
  end

  defp v2_key(secret), do: hkdf_sha256(secret, <<>>, "nebu.secretbox.v2:" <> kid(secret), 32)
  defp v1_key(secret), do: :crypto.hash(:sha256, secret)

  defp gcm_seal(key, nonce, plaintext, aad) do
    {ct, tag} = :crypto.crypto_one_time_aead(:aes_256_gcm, key, nonce, plaintext, aad, true)
    nonce <> ct <> tag
  end

  defp gcm_open(key, <<nonce::binary-size(12), rest::binary>>, aad) do
    ct_size = byte_size(rest) - 16
    <<ct::binary-size(^ct_size), tag::binary-size(16)>> = rest

    case :crypto.crypto_one_time_aead(:aes_256_gcm, key, nonce, ct, aad, tag, false) do
      pt when is_binary(pt) -> {:ok, pt}
      _ -> :error
    end
  end

  defp build_v2(plaintext, secret, aad \\ <<>>) do
    nonce = :crypto.strong_rand_bytes(12)
    raw = gcm_seal(v2_key(secret), nonce, plaintext, aad)
    "v2." <> kid(secret) <> "." <> Base.encode16(raw, case: :lower)
  end

  defp build_v1(plaintext, secret, case_mode \\ :lower) do
    nonce = :crypto.strong_rand_bytes(12)
    Base.encode16(gcm_seal(v1_key(secret), nonce, plaintext, <<>>), case: case_mode)
  end

  defp parse_v2("v2." <> <<k::binary-size(8), ".", hex::binary>>),
    do: {k, Base.decode16!(hex, case: :lower)}

  # ── seams ──

  defp enc(pt), do: apply(SecretBox, :encrypt, [pt])
  defp enc(pt, opts), do: apply(SecretBox, :encrypt, [pt, opts])
  defp dec(blob), do: apply(SecretBox, :decrypt, [blob])
  defp dec(blob, opts), do: apply(SecretBox, :decrypt, [blob, opts])
  defp rewrap(blob, opts), do: apply(SecretBox, :rewrap, [blob, opts])

  defp set_previous(value), do: System.put_env("NEBU_INTERNAL_SECRET_PREVIOUS", value)

  defp rotate_to(new_current),
    do: Application.put_env(:nebu_http, :admin_secret_at_rest, new_current)

  # ── test-helper sanity (guards the reference implementation itself) ──

  describe "reference HKDF helper" do
    test "matches RFC 5869 test case 3 (SHA-256, empty salt and info)" do
      # Case 3: IKM = 22 x 0x0b, salt = "", info = "", L = 42 (first 32 bytes compared)
      ikm = :binary.copy(<<0x0B>>, 22)

      okm3 =
        Base.decode16!("8DA4E775A563C18F715F802A063C5A31B8A11F5C5EE1879EC3454E5F3C738D2D",
          case: :upper
        )

      assert hkdf_sha256(ikm, <<>>, <<>>, 32) == okm3
    end
  end

  # ── AC1: v2 envelope ──

  describe "AC1: v2 envelope" do
    test "encrypt/1 writes a v2 blob: v2.<kid>.<lower hex>" do
      blob = enc("hello")
      assert blob =~ ~r/\Av2\.[0-9a-f]{8}\.[0-9a-f]+\z/
    end

    test "encrypt/1 never emits a v1 (pure hex) blob" do
      for _ <- 1..20 do
        blob = enc("x")
        refute blob =~ ~r/\A[0-9a-fA-F]+\z/
        assert String.starts_with?(blob, "v2.")
      end
    end

    test "kid is the documented deterministic function of the current root secret" do
      {k, _raw} = parse_v2(enc("hello"))
      assert k == kid(@current)
    end

    test "kid differs for a different root secret and is stable per secret" do
      {k1, _} = parse_v2(enc("a"))
      {k1b, _} = parse_v2(enc("b"))
      rotate_to(@old)
      {k2, _} = parse_v2(enc("a"))
      assert k1 == k1b
      assert k1 != k2
    end

    test "hex payload is exactly nonce(12) + plaintext + tag(16) bytes" do
      pt = "payload-of-31-bytes-0123456789a"
      {_k, raw} = parse_v2(enc(pt))
      assert byte_size(raw) == 12 + byte_size(pt) + 16
    end

    test "encrypt/1 and encrypt/2 round-trip through decrypt/1" do
      assert {:ok, "hello"} = dec(enc("hello"))
      assert {:ok, "hello"} = dec(enc("hello", []))
      assert {:ok, ""} = dec(enc(""))
      bin = :crypto.strong_rand_bytes(300)
      assert {:ok, ^bin} = dec(enc(bin))
    end

    test "two encrypts of the same plaintext differ (fresh 12-byte nonce each time)" do
      b1 = enc("same")
      b2 = enc("same")
      assert b1 != b2
      {_, r1} = parse_v2(b1)
      {_, r2} = parse_v2(b2)
      assert binary_part(r1, 0, 12) != binary_part(r2, 0, 12)
    end

    test "nonces are unique across many encrypts" do
      nonces =
        for _ <- 1..200 do
          {_, raw} = parse_v2(enc("n"))
          binary_part(raw, 0, 12)
        end

      assert length(Enum.uniq(nonces)) == 200
    end

    test "blob carries neither plaintext nor root secret bytes" do
      pt = "very-recognizable-plaintext"
      blob = enc(pt)
      refute blob =~ pt
      refute blob =~ Base.encode16(pt, case: :lower)
      refute blob =~ @current
      refute blob =~ Base.encode16(@current, case: :lower)
    end
  end

  # ── AC2: HKDF ──

  describe "AC2: HKDF-SHA256 key derivation" do
    test "a hand-built v2 blob (independently derived HKDF key) decrypts" do
      blob = build_v2("hand-built", @current)
      assert {:ok, "hand-built"} = dec(blob)
    end

    test "encrypt/1 output decrypts with the independently derived HKDF key" do
      {k, raw} = parse_v2(enc("independent-check"))
      assert k == kid(@current)
      assert {:ok, "independent-check"} = gcm_open(v2_key(@current), raw, <<>>)
    end

    test "encrypt/1 output does NOT open under the legacy SHA-256 key" do
      {_k, raw} = parse_v2(enc("not-sha256"))
      assert :error = gcm_open(v1_key(@current), raw, <<>>)
    end

    test "HKDF info includes the key id (domain separation)" do
      # same HKDF but info WITHOUT the kid must not decrypt
      key_no_kid = hkdf_sha256(@current, <<>>, "nebu.secretbox.v2:", 32)
      nonce = :crypto.strong_rand_bytes(12)
      raw = gcm_seal(key_no_kid, nonce, "x", <<>>)
      blob = "v2." <> kid(@current) <> "." <> Base.encode16(raw, case: :lower)
      assert {:error, :decrypt_failed} = dec(blob)
    end

    test "a v2-labelled blob sealed with the legacy SHA-256 key does not decrypt" do
      nonce = :crypto.strong_rand_bytes(12)
      raw = gcm_seal(v1_key(@current), nonce, "x", <<>>)
      blob = "v2." <> kid(@current) <> "." <> Base.encode16(raw, case: :lower)
      assert {:error, :decrypt_failed} = dec(blob)
    end
  end

  # ── AC3: AAD binding ──

  describe "AC3: AAD binding" do
    test "round trip with the same aad" do
      blob = enc("bound", aad: "secret:media.storage.access_key:3")
      assert {:ok, "bound"} = dec(blob, aad: "secret:media.storage.access_key:3")
    end

    test "different aad -> {:error, :decrypt_failed}" do
      blob = enc("bound", aad: "secret:a:1")
      assert {:error, :decrypt_failed} = dec(blob, aad: "secret:a:2")
      assert {:error, :decrypt_failed} = dec(blob, aad: "secret:b:1")
    end

    test "missing aad on decrypt (decrypt/1 and decrypt/2 without aad) -> error" do
      blob = enc("bound", aad: "secret:a:1")
      assert {:error, :decrypt_failed} = dec(blob)
      assert {:error, :decrypt_failed} = dec(blob, [])
    end

    test "aad supplied on decrypt for a blob encrypted without aad -> error" do
      blob = enc("unbound")
      assert {:error, :decrypt_failed} = dec(blob, aad: "secret:a:1")
    end

    test "aad: \"\" is equivalent to no aad" do
      assert {:ok, "x"} = dec(enc("x", aad: ""))
      assert {:ok, "x"} = dec(enc("x"), aad: "")
    end

    test "aad is the raw binary passed to AES-GCM (hand-built v2 blob with aad decrypts)" do
      aad = "secret:oidc.client:7"
      blob = build_v2("hand-aad", @current, aad)
      assert {:ok, "hand-aad"} = dec(blob, aad: aad)
      assert {:error, :decrypt_failed} = dec(blob)
    end

    test "encrypt/2 with aad: output opens with the independent key + aad" do
      aad = "secret:n:9"
      {_k, raw} = parse_v2(enc("indep", aad: aad))
      assert {:ok, "indep"} = gcm_open(v2_key(@current), raw, aad)
      assert :error = gcm_open(v2_key(@current), raw, <<>>)
    end

    test "aad does not have to be valid UTF-8" do
      aad = <<0, 255, 254, 1, 2>>
      assert {:ok, "bin"} = dec(enc("bin", aad: aad), aad: aad)
    end

    test "aad binding survives rotation (decrypt under previous key still checks aad)" do
      blob = enc("rot", aad: "secret:a:1")
      rotate_to(@old)
      set_previous(@current)
      assert {:ok, "rot"} = dec(blob, aad: "secret:a:1")
      assert {:error, :decrypt_failed} = dec(blob, aad: "secret:a:2")
    end
  end

  # ── AC4: rotation ──

  describe "AC4: rotation / keyring" do
    test "blob encrypted under the old secret decrypts after rotation (previous via env)" do
      rotate_to(@old)
      blob = enc("before-rotation")
      rotate_to(@current)
      set_previous(@old)
      assert {:ok, "before-rotation"} = dec(blob)
    end

    test "after rotation encrypt always uses the current key id" do
      rotate_to(@old)
      old_blob = enc("o")
      rotate_to(@current)
      set_previous(@old)
      new_blob = enc("n")
      {ok, _} = parse_v2(old_blob)
      {nk, raw} = parse_v2(new_blob)
      assert ok == kid(@old)
      assert nk == kid(@current)
      assert {:ok, "n"} = gcm_open(v2_key(@current), raw, <<>>)
    end

    test "without the old secret in the keyring the old blob fails (unknown kid, no guessing)" do
      rotate_to(@old)
      blob = enc("lost")
      rotate_to(@current)
      assert {:error, :decrypt_failed} = dec(blob)
    end

    test "unknown kid whose payload WOULD open under the current key still fails (no fallback)" do
      {_k, raw} = parse_v2(enc("fallback-probe"))
      forged = "v2.deadbeef." <> Base.encode16(raw, case: :lower)
      refute kid(@current) == "deadbeef"
      assert {:error, :decrypt_failed} = dec(forged)
    end

    test "tampered kid pointing at ANOTHER keyring key fails (key chosen by kid, tag mismatch)" do
      set_previous(@old)
      {_k, raw} = parse_v2(enc("tamper"))
      forged = "v2." <> kid(@old) <> "." <> Base.encode16(raw, case: :lower)
      assert {:error, :decrypt_failed} = dec(forged)
    end

    test "malformed / unexpected kid fields fail closed" do
      {_k, raw} = parse_v2(enc("m"))
      hex = Base.encode16(raw, case: :lower)

      for bad <- ["", "short", "toolongkid0", "ZZZZZZZZ", String.upcase(kid(@current))] do
        assert {:error, :decrypt_failed} = dec("v2." <> bad <> "." <> hex), "kid #{inspect(bad)}"
      end
    end

    test "keyring with multiple previous secrets: all decrypt, newest first or last" do
      rotate_to(@older)
      b_older = enc("from-older")
      rotate_to(@old)
      set_previous(@older)
      b_old = enc("from-old")
      rotate_to(@current)
      set_previous(@old <> "\n" <> @older)

      assert {:ok, "from-older"} = dec(b_older)
      assert {:ok, "from-old"} = dec(b_old)
      assert {:ok, "current"} = dec(enc("current"))
    end

    test "previous secrets may be comma separated" do
      rotate_to(@old)
      b1 = enc("one")
      rotate_to(@older)
      b2 = enc("two")
      rotate_to(@current)
      set_previous(@old <> "," <> @older)
      assert {:ok, "one"} = dec(b1)
      assert {:ok, "two"} = dec(b2)
    end

    test "previous secrets may be newline separated (LF and CRLF, trailing newline)" do
      rotate_to(@old)
      b1 = enc("one")
      rotate_to(@older)
      b2 = enc("two")
      rotate_to(@current)
      set_previous(@old <> "\r\n" <> @older <> "\n")
      assert {:ok, "one"} = dec(b1)
      assert {:ok, "two"} = dec(b2)
    end

    test "whitespace around previous entries is trimmed" do
      rotate_to(@old)
      b1 = enc("one")
      rotate_to(@older)
      b2 = enc("two")
      rotate_to(@current)
      set_previous("  " <> @old <> " \t,\n   " <> @older <> "  \n\n")
      assert {:ok, "one"} = dec(b1)
      assert {:ok, "two"} = dec(b2)
    end

    test "NEBU_INTERNAL_SECRET_PREVIOUS_FILE is read and trimmed", %{tmp: tmp} do
      rotate_to(@old)
      blob = enc("from-file")
      rotate_to(@current)
      path = Path.join(tmp, "previous")
      File.write!(path, @old <> "\n")
      System.put_env("NEBU_INTERNAL_SECRET_PREVIOUS_FILE", path)
      assert {:ok, "from-file"} = dec(blob)
    end

    test "NEBU_INTERNAL_SECRET_PREVIOUS_FILE takes precedence over NEBU_INTERNAL_SECRET_PREVIOUS",
         %{tmp: tmp} do
      rotate_to(@old)
      b_old = enc("old")
      rotate_to(@older)
      b_older = enc("older")
      rotate_to(@current)

      path = Path.join(tmp, "previous")
      File.write!(path, @old)
      System.put_env("NEBU_INTERNAL_SECRET_PREVIOUS_FILE", path)
      set_previous(@older)

      assert {:ok, "old"} = dec(b_old)
      assert {:error, :decrypt_failed} = dec(b_older)
    end

    test "current secret can come from NEBU_INTERNAL_SECRET (env) and _FILE; kid follows it", %{
      tmp: tmp
    } do
      Application.delete_env(:nebu_http, :admin_secret_at_rest)

      System.put_env("NEBU_INTERNAL_SECRET", @old)
      blob = enc("via-env")
      {k, _} = parse_v2(blob)
      assert k == kid(@old)
      assert {:ok, "via-env"} = dec(blob)

      path = Path.join(tmp, "secret")
      File.write!(path, @current <> "\n")
      System.put_env("NEBU_INTERNAL_SECRET_FILE", path)
      blob2 = enc("via-file")
      {k2, _} = parse_v2(blob2)
      assert k2 == kid(@current)
      assert {:ok, "via-file"} = dec(blob2)
    end

    test "Application env takes precedence over NEBU_INTERNAL_SECRET" do
      System.put_env("NEBU_INTERNAL_SECRET", @old)
      {k, _} = parse_v2(enc("prec"))
      assert k == kid(@current)
    end

    test "blob under the current secret still decrypts when a previous list is configured" do
      set_previous(@old)
      assert {:ok, "ok"} = dec(enc("ok"))
    end
  end

  # ── AC5: v1 compatibility + rewrap ──

  describe "AC5: v1 read-compatibility" do
    test "hand-built v1 blob (hex(nonce||ct||tag) under SHA-256(secret)) decrypts" do
      assert {:ok, "legacy"} = dec(build_v1("legacy", @current))
    end

    test "legacy-style upper-case hex v1 blob decrypts" do
      blob = build_v1("legacy-upper", @current, :upper)
      assert {:ok, "legacy-upper"} = dec(blob)
    end

    test "v1 blob made by the old encrypt path (Crypto.encrypt/3 + SHA-256 key) decrypts" do
      nonce = :crypto.strong_rand_bytes(12)
      ct = Nebu.Media.Crypto.encrypt("old-path", :crypto.hash(:sha256, @current), nonce)
      assert {:ok, "old-path"} = dec(Base.encode16(nonce <> ct, case: :lower))
    end

    test "v1 blob under a wrong secret fails" do
      assert {:error, :decrypt_failed} = dec(build_v1("legacy", @old))
    end

    test "empty-plaintext v1 blob decrypts" do
      assert {:ok, ""} = dec(build_v1("", @current))
    end

    test "decrypt/2 with aad on a v1 blob fails (v1 never carried aad)" do
      assert {:error, :decrypt_failed} = dec(build_v1("legacy", @current), aad: "x")
    end
  end

  describe "AC5: rewrap/2" do
    test "v1 blob -> {:ok, v2 blob} with the same plaintext under the current kid" do
      assert {:ok, new} = rewrap(build_v1("legacy", @current), [])
      assert new =~ ~r/\Av2\.[0-9a-f]{8}\.[0-9a-f]+\z/
      {k, _} = parse_v2(new)
      assert k == kid(@current)
      assert {:ok, "legacy"} = dec(new)
    end

    test "upper-case v1 blob can be rewrapped" do
      assert {:ok, new} = rewrap(build_v1("legacy", @current, :upper), [])
      assert {:ok, "legacy"} = dec(new)
    end

    test "v2 blob under an OLD key -> v2 blob under the current kid, plaintext preserved" do
      rotate_to(@old)
      old_blob = enc("migrate-me")
      rotate_to(@current)
      set_previous(@old)

      assert {:ok, new} = rewrap(old_blob, [])
      {k, _} = parse_v2(new)
      assert k == kid(@current)
      assert new != old_blob
      assert {:ok, "migrate-me"} = dec(new)

      # new blob no longer needs the previous key
      System.delete_env("NEBU_INTERNAL_SECRET_PREVIOUS")
      assert {:ok, "migrate-me"} = dec(new)
    end

    test "rewrap of a current-key v2 blob yields a fresh v2 blob with the same plaintext" do
      blob = enc("again")
      assert {:ok, new} = rewrap(blob, [])
      assert new != blob
      assert {:ok, "again"} = dec(new)
    end

    test "rewrap with aad: preserves the binding on the new blob" do
      aad = "secret:a:1"
      blob = enc("bound", aad: aad)
      assert {:ok, new} = rewrap(blob, aad: aad)
      assert {:ok, "bound"} = dec(new, aad: aad)
      assert {:error, :decrypt_failed} = dec(new)
      assert {:error, :decrypt_failed} = dec(new, aad: "secret:a:2")
    end

    test "rewrap with the wrong aad -> {:error, :decrypt_failed}" do
      blob = enc("bound", aad: "secret:a:1")
      assert {:error, :decrypt_failed} = rewrap(blob, aad: "secret:a:2")
      assert {:error, :decrypt_failed} = rewrap(blob, [])
    end

    test "rewrap of undecryptable input -> {:error, :decrypt_failed}" do
      assert {:error, :decrypt_failed} = rewrap("garbage", [])
      assert {:error, :decrypt_failed} = rewrap("", [])
      assert {:error, :decrypt_failed} = rewrap(nil, [])
      assert {:error, :decrypt_failed} = rewrap(build_v1("x", @old), [])
      assert {:error, :decrypt_failed} = rewrap("v2.deadbeef." <> String.duplicate("ab", 40), [])
    end

    test "rewrap does not mutate or invalidate the source blob" do
      blob = build_v1("keep", @current)
      assert {:ok, _} = rewrap(blob, [])
      assert {:ok, "keep"} = dec(blob)
    end
  end

  # ── AC6: fail closed ──

  describe "AC6: fail closed" do
    setup do
      Application.delete_env(:nebu_http, :admin_secret_at_rest)
      :ok
    end

    test "no root secret -> encrypt/1 and encrypt/2 raise" do
      assert_raise RuntimeError, fn -> enc("x") end
      assert_raise RuntimeError, fn -> enc("x", aad: "a") end
    end

    test "no root secret -> decrypt/1 and decrypt/2 of a well-formed blob raise" do
      v2 = build_v2("x", @current)
      v1 = build_v1("x", @current)
      assert_raise RuntimeError, fn -> dec(v2) end
      assert_raise RuntimeError, fn -> dec(v2, aad: "a") end
      assert_raise RuntimeError, fn -> dec(v1) end
    end

    test "no root secret -> rewrap raises" do
      assert_raise RuntimeError, fn -> rewrap(build_v2("x", @current), []) end
    end

    test "empty NEBU_INTERNAL_SECRET and empty secret file raise", %{tmp: tmp} do
      System.put_env("NEBU_INTERNAL_SECRET", "")
      assert_raise RuntimeError, fn -> enc("x") end

      path = Path.join(tmp, "empty")
      File.write!(path, "\n")
      System.put_env("NEBU_INTERNAL_SECRET_FILE", path)
      assert_raise RuntimeError, fn -> enc("x") end
    end

    test "empty Application env value falls through and (with nothing else) raises" do
      Application.put_env(:nebu_http, :admin_secret_at_rest, "")
      assert_raise RuntimeError, fn -> enc("x") end
    end

    test "a PREVIOUS secret alone never substitutes for a missing current secret" do
      set_previous(@old)
      assert_raise RuntimeError, fn -> enc("x") end
      assert_raise RuntimeError, fn -> dec(build_v2("x", @old)) end
    end

    test "empty entries in PREVIOUS are ignored: blobs under the empty secret never decrypt" do
      Application.put_env(:nebu_http, :admin_secret_at_rest, @current)
      set_previous("\n,  ,\n" <> @old <> ",,\n \n")

      v2_empty = build_v2("pwn", "")
      v1_empty = build_v1("pwn", "")
      assert {:error, :decrypt_failed} = dec(v2_empty)
      assert {:error, :decrypt_failed} = dec(v1_empty)
      assert {:error, :decrypt_failed} = rewrap(v2_empty, [])
      assert {:error, :decrypt_failed} = rewrap(v1_empty, [])
    end

    test "PREVIOUS consisting only of empty entries behaves like no previous list" do
      Application.put_env(:nebu_http, :admin_secret_at_rest, @current)
      set_previous(" , \n,\r\n")

      assert {:ok, "fine"} = dec(enc("fine"))
      assert {:error, :decrypt_failed} = dec(build_v2("pwn", ""))
      assert {:error, :decrypt_failed} = dec(build_v1("pwn", ""))
    end

    test "empty PREVIOUS_FILE content is ignored", %{tmp: tmp} do
      Application.put_env(:nebu_http, :admin_secret_at_rest, @current)
      path = Path.join(tmp, "prev-empty")
      File.write!(path, "\n\n")
      System.put_env("NEBU_INTERNAL_SECRET_PREVIOUS_FILE", path)

      assert {:ok, "fine"} = dec(enc("fine"))
      assert {:error, :decrypt_failed} = dec(build_v2("pwn", ""))
    end
  end

  # ── Edge cases: garbage / malformed input ──

  describe "malformed input" do
    test "garbage, empty and non-hex strings -> {:error, :decrypt_failed}" do
      for bad <- [
            "",
            "garbage",
            "zz",
            "not hex at all",
            "v2",
            "v2.",
            "v2..",
            "v2.abc",
            "v3.deadbeef.00"
          ] do
        assert {:error, :decrypt_failed} = dec(bad), "input #{inspect(bad)}"
        assert {:error, :decrypt_failed} = dec(bad, aad: "a"), "input #{inspect(bad)} with aad"
      end
    end

    test "non-binary input -> {:error, :decrypt_failed}" do
      for bad <- [nil, 123, :atom, ["list"], %{}, {:t, 1}] do
        assert {:error, :decrypt_failed} = dec(bad), "input #{inspect(bad)}"
        assert {:error, :decrypt_failed} = dec(bad, aad: "a"), "input #{inspect(bad)} with aad"
      end
    end

    test "truncated v2 blobs fail at every cut point" do
      blob = enc("truncate-me")
      size = byte_size(blob)

      for n <- [0, 1, 2, 3, 5, 11, 12, 13, 20, 30, size - 40, size - 2, size - 1] do
        assert {:error, :decrypt_failed} = dec(binary_part(blob, 0, n)), "cut at #{n}"
      end
    end

    test "v2 blob with payload shorter than nonce + tag fails" do
      short =
        "v2." <>
          kid(@current) <> "." <> Base.encode16(:crypto.strong_rand_bytes(27), case: :lower)

      assert {:error, :decrypt_failed} = dec(short)
    end

    test "v2 blob with odd-length or non-hex payload fails" do
      k = kid(@current)
      assert {:error, :decrypt_failed} = dec("v2." <> k <> "." <> String.duplicate("a", 61))
      assert {:error, :decrypt_failed} = dec("v2." <> k <> "." <> String.duplicate("zz", 30))
    end

    test "truncated v1 blob fails" do
      blob = build_v1("truncate-me", @current)

      for n <- [0, 2, 24, 25, 48, byte_size(blob) - 2] do
        assert {:error, :decrypt_failed} = dec(binary_part(blob, 0, n)), "cut at #{n}"
      end
    end

    test "bit-flipped ciphertext (v2 and v1) fails the auth tag" do
      for blob <- [enc("flip"), build_v1("flip", @current)] do
        flipped = flip_last_hex_char(blob)
        assert {:error, :decrypt_failed} = dec(flipped)
      end
    end

    test "non-binary plaintext raises FunctionClauseError (unchanged guard)" do
      assert_raise FunctionClauseError, fn -> enc(123) end
      assert_raise FunctionClauseError, fn -> enc(nil, aad: "a") end
    end
  end

  defp flip_last_hex_char(blob) do
    {head, last} = String.split_at(blob, -1)
    head <> if(last == "0", do: "1", else: "0")
  end

  # ── AC7: no leakage ──

  describe "AC7: no leakage" do
    test "inspect/1 of error tuples never contains secret, plaintext or blob bytes" do
      plaintext = "TOP-SECRET-PLAINTEXT-do-not-leak"
      blob = enc(plaintext, aad: "secret:a:1")
      v1 = build_v1(plaintext, @current)
      forged = "v2.deadbeef." <> String.duplicate("ab", 40)

      results = [
        dec(blob, aad: "secret:a:2"),
        dec(blob),
        dec(binary_part(blob, 0, byte_size(blob) - 4)),
        dec(forged),
        dec("garbage"),
        dec(nil),
        dec(build_v1(plaintext, @old)),
        dec(v1, aad: "x"),
        rewrap(blob, aad: "wrong"),
        rewrap(forged, [])
      ]

      for r <- results do
        assert r == {:error, :decrypt_failed}
        text = inspect(r)
        refute text =~ plaintext
        refute text =~ @current
        refute text =~ blob
        refute text =~ v1
        refute text =~ Base.encode16(@current, case: :lower)
      end
    end

    test "raised messages never contain secret bytes, plaintext or blob" do
      set_previous(@old)
      Application.delete_env(:nebu_http, :admin_secret_at_rest)
      System.put_env("NEBU_INTERNAL_SECRET", "")
      blob = build_v2("TOP-SECRET-PLAINTEXT", @current)

      for fun <- [
            fn -> enc("TOP-SECRET-PLAINTEXT") end,
            fn -> dec(blob) end,
            fn -> rewrap(blob, []) end
          ] do
        e = assert_raise RuntimeError, fun
        msg = Exception.message(e) <> inspect(e)
        refute msg =~ @old
        refute msg =~ @current
        refute msg =~ "TOP-SECRET-PLAINTEXT"
        refute msg =~ blob
      end
    end

    test "unreadable secret file raises without leaking other secret material", %{tmp: tmp} do
      Application.delete_env(:nebu_http, :admin_secret_at_rest)
      set_previous(@old)
      System.put_env("NEBU_INTERNAL_SECRET_FILE", Path.join(tmp, "does-not-exist"))

      e = assert_raise File.Error, fn -> enc("x") end
      refute Exception.message(e) =~ @old
      refute Exception.message(e) =~ @current
    end

    test "the module emits no log output on success or error paths" do
      Logger.configure(level: :debug)
      set_previous(@old)
      plaintext = "LOG-PROBE-PLAINTEXT"

      log =
        capture_log([level: :debug], fn ->
          blob = enc(plaintext, aad: "a")
          {:ok, _} = dec(blob, aad: "a")
          {:error, _} = dec(blob, aad: "b")
          {:error, _} = dec("garbage")
          {:error, _} = dec(nil)
          {:error, _} = dec("v2.deadbeef." <> String.duplicate("ab", 40))
          {:ok, _} = rewrap(build_v1(plaintext, @current), [])
          {:error, _} = rewrap("garbage", [])
          {:error, _} = dec(build_v2(plaintext, ""))
        end)

      assert log == ""
    end

    test "module source contains no Logger calls except the one column-only line of decrypt_legacy/2" do
      src = Path.expand("../../../lib/nebu/web/secret_box.ex", __DIR__)
      assert File.exists?(src)

      # story oauth-modules-aad-binding: the legacy no-AAD read of an OAuth column logs ONE line naming only the column
      code = src |> File.read!() |> String.split("\n") |> Enum.reject(&String.match?(&1, ~r/^\s*(#|require Logger)/))
      calls = Enum.filter(code, &String.match?(&1, ~r/Logger\./))
      assert [call] = calls
      assert call =~ ~r/Logger\.warning\("SecretBox: legacy no-AAD read, [^"]*column=\#\{column\}"\)\z/
      refute File.read!(src) =~ ~r/IO\.(puts|inspect)/
    end
  end

  # ── Review decisions M2 / M4 / M5 / M6 (added in the dev phase) ──

  describe "M4: rewrap/2 from_aad" do
    test "v1 blob is rewrapped with empty source AAD and bound to the new aad (legacy: true, AC6)" do
      assert {:error, :decrypt_failed} = rewrap(build_v1("legacy", @current), aad: "secret:a:1")
      assert {:ok, new} = rewrap(build_v1("legacy", @current), aad: "secret:a:1", legacy: true)
      assert {:ok, "legacy"} = dec(new, aad: "secret:a:1")
      assert {:error, :decrypt_failed} = dec(new)
    end

    test "v1 blob ignores from_aad (always opened with empty AAD)" do
      assert {:ok, new} = rewrap(build_v1("legacy", @current), aad: "n:1", from_aad: "ignored", legacy: true)
      assert {:ok, "legacy"} = dec(new, aad: "n:1")
    end

    test "v2 blob: from_aad opens the old blob, aad binds the new one" do
      old = enc("move", aad: "secret:a:1")
      assert {:ok, new} = rewrap(old, aad: "secret:b:2", from_aad: "secret:a:1")
      assert {:ok, "move"} = dec(new, aad: "secret:b:2")
      assert {:error, :decrypt_failed} = dec(new, aad: "secret:a:1")
    end

    test "v2 blob: from_aad defaults to aad (and a wrong from_aad fails)" do
      old = enc("move", aad: "secret:a:1")
      assert {:error, :decrypt_failed} = rewrap(old, aad: "secret:b:2")
      assert {:error, :decrypt_failed} = rewrap(old, aad: "secret:b:2", from_aad: "secret:x:9")
    end

    test "v2 blob without aad can be rebound to a new aad" do
      old = enc("unbound")
      assert {:ok, new} = rewrap(old, aad: "secret:a:1", from_aad: "")
      assert {:ok, "unbound"} = dec(new, aad: "secret:a:1")
    end
  end

  describe "M5: v1 + keyring" do
    test "v1 blob under a PREVIOUS secret decrypts (current tried first, then each previous)" do
      v1_old = build_v1("legacy-old", @old)
      v1_older = build_v1("legacy-older", @older)
      set_previous(@old <> "\n" <> @older)

      assert {:ok, "legacy-old"} = dec(v1_old)
      assert {:ok, "legacy-older"} = dec(v1_older)
      assert {:ok, "legacy-old"} = dec(build_v1("legacy-old", @old, :upper))
    end

    test "v1 blob under a secret NOT in the keyring fails" do
      set_previous(@old)
      assert {:error, :decrypt_failed} = dec(build_v1("x", @older))
    end

    test "v1 blob under a previous secret can be rewrapped to the current kid" do
      set_previous(@old)
      assert {:ok, new} = rewrap(build_v1("legacy-old", @old), [])
      {k, _} = parse_v2(new)
      assert k == kid(@current)
      System.delete_env("NEBU_INTERNAL_SECRET_PREVIOUS")
      assert {:ok, "legacy-old"} = dec(new)
    end

    test "v2 still selects strictly by kid even though v1 probes all keys" do
      # raw payload sealed with the v2 key of @old but labelled with the kid of @current
      set_previous(@old)
      raw = gcm_seal(v2_key(@old), :crypto.strong_rand_bytes(12), "x", <<>>)
      forged = "v2." <> kid(@current) <> "." <> Base.encode16(raw, case: :lower)
      assert {:error, :decrypt_failed} = dec(forged)
    end
  end

  describe "M2: keyring deduplication" do
    test "current secret also listed in PREVIOUS behaves like a single entry" do
      set_previous(@current <> "\n" <> @old <> "," <> @old)
      blob = enc("dup")
      assert {:ok, "dup"} = dec(blob)
      assert {:ok, "legacy"} = dec(build_v1("legacy", @current))
      assert {:ok, "legacy-old"} = dec(build_v1("legacy-old", @old))
      assert {:ok, new} = rewrap(blob, [])
      {k, _} = parse_v2(new)
      assert k == kid(@current)
    end

    test "after rotation the new current secret listed in PREVIOUS still encrypts under its own kid" do
      rotate_to(@old)
      old_blob = enc("o")
      rotate_to(@current)
      set_previous(@current <> "," <> @old)
      {k, _} = parse_v2(enc("n"))
      assert k == kid(@current)
      assert {:ok, "o"} = dec(old_blob)
    end
  end

  describe "M6: pinned fail-closed ordering" do
    setup do
      Application.delete_env(:nebu_http, :admin_secret_at_rest)
      :ok
    end

    test "no root secret: decrypt/rewrap raise for ANY binary input, even garbage" do
      for bad <- ["", "garbage", "v2.", "v2.deadbeef.zz", "zz"] do
        assert_raise RuntimeError, fn -> dec(bad) end
        assert_raise RuntimeError, fn -> dec(bad, aad: "a") end
        assert_raise RuntimeError, fn -> rewrap(bad, []) end
      end
    end

    test "no root secret: non-binary input -> {:error, :decrypt_failed} (no raise)" do
      for bad <- [nil, 123, :atom, %{}] do
        assert {:error, :decrypt_failed} = dec(bad)
        assert {:error, :decrypt_failed} = rewrap(bad, [])
      end
    end

    test "unreadable PREVIOUS_FILE raises RuntimeError naming only the variable", %{tmp: tmp} do
      Application.put_env(:nebu_http, :admin_secret_at_rest, @current)
      missing = Path.join(tmp, "missing-previous")
      System.put_env("NEBU_INTERNAL_SECRET_PREVIOUS_FILE", missing)
      blob = build_v2("x", @current)

      # encrypt only needs the current key and never reads the previous list
      assert is_binary(enc("x"))

      for fun <- [fn -> dec(blob) end, fn -> rewrap(blob, []) end] do
        e = assert_raise RuntimeError, fun
        msg = Exception.message(e) <> inspect(e)
        assert msg =~ "NEBU_INTERNAL_SECRET_PREVIOUS_FILE"
        refute msg =~ missing
        refute msg =~ tmp
        refute msg =~ "enoent"
        refute msg =~ @current
        refute msg =~ blob
      end
    end

    test "PREVIOUS_FILE pointing at a directory raises the same path-free RuntimeError", %{
      tmp: tmp
    } do
      Application.put_env(:nebu_http, :admin_secret_at_rest, @current)
      System.put_env("NEBU_INTERNAL_SECRET_PREVIOUS_FILE", tmp)

      e = assert_raise RuntimeError, fn -> dec(build_v2("x", @current)) end
      msg = Exception.message(e)
      assert msg =~ "NEBU_INTERNAL_SECRET_PREVIOUS_FILE"
      refute msg =~ tmp
      refute msg =~ "eisdir"
    end

    test "empty PREVIOUS_FILE variable is treated as unset" do
      Application.put_env(:nebu_http, :admin_secret_at_rest, @current)
      System.put_env("NEBU_INTERNAL_SECRET_PREVIOUS_FILE", "")
      set_previous(@old)
      rotate_to(@old)
      blob = enc("fallback-env")
      rotate_to(@current)
      assert {:ok, "fallback-env"} = dec(blob)
    end
  end

  describe "input strictness" do
    test "v2 blob with upper-case hex payload is rejected (canonical lower-case only)" do
      blob = enc("case")
      "v2." <> <<k::binary-size(8), ".", hex::binary>> = blob
      assert {:error, :decrypt_failed} = dec("v2." <> k <> "." <> String.upcase(hex))
    end

    test "non-binary aad raises ArgumentError without echoing the value" do
      for fun <- [
            fn -> enc("x", aad: :oops) end,
            fn -> dec(enc("x"), aad: 123) end,
            fn -> rewrap(enc("x"), aad: nil) end,
            fn -> rewrap(enc("x"), from_aad: :bad) end
          ] do
        e = assert_raise ArgumentError, fun
        refute Exception.message(e) =~ "oops"
      end
    end

    test "non-list opts raises ArgumentError and never leaks the plaintext (M2)" do
      plaintext = "TOP-SECRET-PLAINTEXT-M2"
      blob = enc(plaintext)

      for fun <- [
            fn -> enc(plaintext, :not_a_list) end,
            fn -> enc(plaintext, "aad") end,
            fn -> dec(blob, :not_a_list) end,
            fn -> dec(blob, "aad") end,
            fn -> rewrap(blob, :not_a_list) end,
            fn -> rewrap(blob, %{aad: "x"}) end
          ] do
        e = assert_raise ArgumentError, fun
        text = Exception.message(e) <> inspect(e)
        refute text =~ plaintext
        refute text =~ blob
        refute text =~ @current
      end
    end

    test "mixed separators in PREVIOUS (comma, LF, CRLF) are all honoured" do
      rotate_to(@old)
      b1 = enc("one")
      rotate_to(@older)
      b2 = enc("two")
      rotate_to("third-root-secret-AAAAAAAAAAAAAAAA")
      b3 = enc("three")
      rotate_to(@current)
      set_previous(@old <> ",\r\n" <> @older <> "\n,third-root-secret-AAAAAAAAAAAAAAAA")
      assert {:ok, "one"} = dec(b1)
      assert {:ok, "two"} = dec(b2)
      assert {:ok, "three"} = dec(b3)
    end
  end
end
