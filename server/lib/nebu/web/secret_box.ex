defmodule Nebu.Web.SecretBox do
  @moduledoc """
  Shared AES-256-GCM helper for at-rest secrets (ADR-033 §2/§7, story `secretbox-v2`).

  Used by the Matrix session store (encrypted OIDC refresh token), the admin OIDC
  client secret and the media storage config, so there is ONE crypto path.

  ## Blob formats

  v2 (written by `encrypt/1,2`):

      "v2." <> kid <> "." <> lower_hex(nonce(12) <> ciphertext <> tag(16))

  AES-256-GCM, AAD = the raw `aad:` binary (empty when absent). The key is derived
  with HKDF-SHA256 (RFC 5869) from the root secret:

      kid(secret) = first 8 chars of lower-hex SHA-256("nebu.secretbox.v2.kid:" <> secret)
      key(secret) = HKDF-SHA256(ikm = secret, salt = "", info = "nebu.secretbox.v2:" <> kid, L = 32)

  v1 (legacy, READ-ONLY): `hex(nonce ‖ ciphertext ‖ tag)` under `SHA-256(secret)`,
  empty AAD. v1 is pure hex, so the `v2.` prefix is unambiguous.

  ## Keyring and rotation

  The keyring is the current root secret plus zero or more previous secrets
  (`NEBU_INTERNAL_SECRET_PREVIOUS_FILE` wins over `NEBU_INTERNAL_SECRET_PREVIOUS`;
  split on newlines and commas, entries trimmed, empty entries dropped, keyring
  deduplicated). `encrypt` always uses the current key. A v2 blob selects its key
  strictly by kid (an unknown kid fails; no guessing). A v1 blob has no kid, so it
  is tried against the current key and then each previous key.

  ## Fail closed

  The key is NEVER derived from an empty secret. With no root secret configured
  `encrypt`, `decrypt` (for any binary input) and `rewrap` raise before any parsing
  or crypto work. Non-binary `decrypt`/`rewrap` input returns
  `{:error, :decrypt_failed}` without touching configuration. An unreadable
  `NEBU_INTERNAL_SECRET_PREVIOUS_FILE` raises a `RuntimeError` whose message names only
  the variable (never the path, file content or the OS error text; never silently
  ignored). A non-binary `aad:` or a non-list `opts` raises `ArgumentError`.

  ## Structured AAD (story `secretbox-aad-adoption`)

  Every call site outside `secrets`/`secret_versions` binds its blob to the row/session
  it belongs to with `aad_for/2` (never hand-concatenated AAD):

      SecretBox.encrypt(token, aad: SecretBox.aad_for("matrix_sessions.oidc_refresh_token", [user_id, device_id]))

  Plain `encrypt/1` / `decrypt/1` (no AAD) are only for explicit location-independent uses.

  ## Lazy migration (read-compat for one release)

  Blobs written before the AAD adoption (v1, or v2 with empty AAD) still open at their
  location through `decrypt_legacy/1`, which every call site wraps in ONE per-location
  `legacy_*` function so it can be deleted in a later release. A successful legacy read
  reports "needs rewrap" to the caller, which writes the value back AAD-bound on its next
  natural write. There is no bulk migration job.

  ## Keyring sources and normalisation

  Every root/previous secret source (env and `_FILE`, current and previous) goes through
  ONE normaliser: leading/trailing whitespace and newlines are trimmed. PREVIOUS list
  separators: `,` or newline, for `NEBU_INTERNAL_SECRET_PREVIOUS` (env) and for
  `NEBU_INTERNAL_SECRET_PREVIOUS_FILE` alike (the boot validation refuses commas and
  newlines in the CURRENT secret). Entries are trimmed, empty entries are ignored.
  `validate_keyring!/0` (called at boot) refuses an unreadable `_FILE`, a current secret
  containing a comma or newline and any secret shorter than 32 bytes, naming only the
  variable and the rule.

  This module never puts secret material into errors and logs nothing, except the single
  column-only line of `decrypt_legacy/2` (never a value, blob or key).
  """

  require Logger

  @nonce_size 12
  @tag_size 16
  @kid_domain "nebu.secretbox.v2.kid:"
  @info_prefix "nebu.secretbox.v2:"
  @min_secret_bytes 32

  @doc """
  Builds the structured, length-prefixed AAD for `domain` and `parts`:

      <<byte_size(domain)::32, domain, length(parts)::32, (byte_size(part)::32, part)...>>

  The encoding is injective (`("a","bc")` and `("ab","c")` differ). `domain` must be a
  non-empty binary and `parts` a NON-empty list of binaries (parts may be any binary);
  anything else raises `ArgumentError` whose message never contains a part value.
  """
  @spec aad_for(String.t(), [binary(), ...]) :: binary()
  def aad_for(domain, parts)
      when is_binary(domain) and domain != "" and is_list(parts) and parts != [] do
    unless Enum.all?(parts, &is_binary/1) do
      raise ArgumentError, "SecretBox.aad_for/2: every part must be a binary"
    end

    encoded = for part <- parts, into: <<>>, do: <<byte_size(part)::32, part::binary>>
    <<byte_size(domain)::32, domain::binary, length(parts)::32, encoded::binary>>
  end

  def aad_for(_domain, _parts) do
    raise ArgumentError,
          "SecretBox.aad_for/2: domain must be a non-empty binary and parts a non-empty list of binaries"
  end

  @doc """
  Encrypts `plaintext` into a v2 blob under the current root secret.

  Options: `aad:` (binary, default `<<>>`) bound to the ciphertext. Raises if no root
  secret is configured.
  """
  @spec encrypt(binary(), keyword()) :: binary()
  def encrypt(plaintext, opts \\ [])

  def encrypt(plaintext, opts) when is_binary(plaintext) and is_list(opts) do
    aad = fetch_aad!(opts, :aad)
    secret = root_secret!()
    kid = kid(secret)
    seal_v2(plaintext, kid, secret, aad)
  end

  # Non-list opts: raise ArgumentError (never a FunctionClauseError, whose args would
  # carry the plaintext into the error/log output).
  def encrypt(plaintext, _opts) when is_binary(plaintext), do: raise_bad_opts!()

  @doc """
  Fails closed when no root secret is configured: raises the same `RuntimeError`
  ("SecretBox key unavailable ...", naming no secret) that `encrypt/2` / `decrypt/2`
  raise, and returns `:ok` otherwise. Lets callers (e.g. `Nebu.Secrets`) enforce the
  fail-closed rule BEFORE any other I/O such as a database query.
  """
  @spec ensure_root_secret!() :: :ok
  def ensure_root_secret! do
    _ = root_secret!()
    :ok
  end

  @doc """
  `true` when a root secret is configured (a keyring exists), `false` otherwise. Never raises
  for a missing secret; an unreadable `NEBU_INTERNAL_SECRET_FILE` raises `File.Error` exactly
  like `ensure_root_secret!/0`. Lets a caller (e.g. the ENV store's fingerprint) degrade
  gracefully where `ensure_root_secret!/0` would fail closed.
  """
  @spec keyring_available?() :: boolean()
  def keyring_available?, do: current_secret() != ""

  @doc """
  Decrypts a v2 or v1 blob. Returns `{:ok, plaintext}` or `{:error, :decrypt_failed}`
  on any decode / key / auth-tag failure. v1 blobs only decrypt with empty AAD.
  Raises if no root secret is configured (for binary input).
  """
  @spec decrypt(term(), keyword()) :: {:ok, binary()} | {:error, :decrypt_failed}
  def decrypt(blob, opts \\ [])

  def decrypt(blob, opts) when is_binary(blob) and is_list(opts) do
    aad = fetch_aad!(opts, :aad)
    keyring = keyring!()

    case parse(blob) do
      {:v2, kid, raw} -> open_v2(keyring, kid, raw, aad)
      {:v1, raw} -> open_v1(keyring, raw, aad)
      :error -> {:error, :decrypt_failed}
    end
  end

  def decrypt(blob, _opts) when is_binary(blob), do: raise_bad_opts!()

  def decrypt(_blob, opts) when is_list(opts) do
    _ = fetch_aad!(opts, :aad)
    {:error, :decrypt_failed}
  end

  @doc """
  Opens a blob WITHOUT associated data (v1, or v2 written with empty AAD): the read-compat
  path of the lazy AAD migration. Same results/raises as `decrypt/2`. ONLY the per-location
  `legacy_*` fallbacks may call this; it is location-independent by construction and is
  to be deleted together with them in a later release.
  """
  @spec decrypt_legacy(term()) :: {:ok, binary()} | {:error, :decrypt_failed}
  def decrypt_legacy(blob), do: decrypt(blob, [])

  @doc """
  `decrypt_legacy/1` for the OAuth broker columns (story `oauth-modules-aad-binding`): a successful
  no-AAD read logs ONE line that names only the column (`column`, e.g.
  `"oauth_signing_keys.private_jwk_enc"`), never a value, a blob or a key. Same results as
  `decrypt_legacy/1`. Removal condition: zero no-AAD blobs left in the OAuth columns (read-only count).
  """
  @spec decrypt_legacy(term(), String.t()) :: {:ok, binary()} | {:error, :decrypt_failed}
  def decrypt_legacy(blob, column) when is_binary(column) do
    case decrypt(blob, []) do
      {:ok, plain} ->
        Logger.warning("SecretBox: legacy no-AAD read, rewrite it AAD-bound on the next write column=#{column}")
        {:ok, plain}

      other ->
        other
    end
  end

  @doc """
  Returns `{:ok, v2_blob_under_current_kid}` carrying the same plaintext, or
  `{:error, :decrypt_failed}`.

  Options: `aad:` (binary, default `<<>>`) for the NEW blob; `from_aad:` for the OLD
  blob (v2 only; defaults to `aad:`). v1 blobs are always opened with empty AAD and carry
  no location, so a v1 blob is only rewrapped in the row it was read from: under a
  non-empty target `aad:` it requires the explicit `legacy: true` option (passed only by the
  lazy-migration code paths), otherwise the result is `{:error, :decrypt_failed}`. `legacy:
  true` never relaxes `from_aad:` for a v2 blob.
  """
  @spec rewrap(term(), keyword()) :: {:ok, binary()} | {:error, :decrypt_failed}
  def rewrap(blob, opts \\ [])

  def rewrap(blob, opts) when is_binary(blob) and is_list(opts) do
    aad = fetch_aad!(opts, :aad)
    from_aad = fetch_aad!(opts, :from_aad, aad)
    legacy? = Keyword.get(opts, :legacy, false) == true
    keyring = keyring!()

    opened =
      case parse(blob) do
        {:v2, kid, raw} -> open_v2(keyring, kid, raw, from_aad)
        {:v1, _raw} when aad != <<>> and not legacy? -> {:error, :decrypt_failed}
        {:v1, raw} -> open_v1(keyring, raw, <<>>)
        :error -> {:error, :decrypt_failed}
      end

    case opened do
      {:ok, plaintext} ->
        # keyring head is always the current secret
        {kid, secret} = hd(keyring)
        {:ok, seal_v2(plaintext, kid, secret, aad)}

      _ ->
        {:error, :decrypt_failed}
    end
  end

  def rewrap(blob, _opts) when is_binary(blob), do: raise_bad_opts!()

  def rewrap(_blob, opts) when is_list(opts) do
    _ = fetch_aad!(opts, :aad)
    _ = fetch_aad!(opts, :from_aad, <<>>)
    {:error, :decrypt_failed}
  end

  # ── option handling ──

  defp raise_bad_opts!, do: raise(ArgumentError, "SecretBox: opts must be a keyword list")

  defp fetch_aad!(opts, key, default \\ <<>>) do
    case Keyword.get(opts, key, default) do
      aad when is_binary(aad) -> aad
      _ -> raise ArgumentError, "SecretBox #{key}: option must be a binary"
    end
  end

  # ── envelope ──

  defp seal_v2(plaintext, kid, secret, aad) do
    nonce = :crypto.strong_rand_bytes(@nonce_size)
    blob = Nebu.Media.Crypto.encrypt(plaintext, v2_key(secret, kid), nonce, aad)
    "v2." <> kid <> "." <> Base.encode16(nonce <> blob, case: :lower)
  end

  defp parse("v2." <> <<kid::binary-size(8), ".", hex::binary>>) do
    with {:ok, raw} <- Base.decode16(hex, case: :lower),
         true <- byte_size(raw) >= @nonce_size + @tag_size do
      {:v2, kid, raw}
    else
      _ -> :error
    end
  end

  defp parse("v2." <> _), do: :error

  defp parse(hex) do
    with {:ok, raw} <- Base.decode16(hex, case: :mixed),
         true <- byte_size(raw) >= @nonce_size + @tag_size do
      {:v1, raw}
    else
      _ -> :error
    end
  end

  # v2 selects the key strictly by kid; an unknown kid fails (no guessing).
  defp open_v2(keyring, kid, raw, aad) do
    case List.keyfind(keyring, kid, 0) do
      {^kid, secret} -> open(raw, v2_key(secret, kid), aad)
      nil -> {:error, :decrypt_failed}
    end
  end

  # v1 has no kid and never carried AAD: try the current key, then each previous key.
  defp open_v1(_keyring, _raw, aad) when aad != <<>>, do: {:error, :decrypt_failed}

  defp open_v1(keyring, raw, <<>>) do
    Enum.find_value(keyring, {:error, :decrypt_failed}, fn {_kid, secret} ->
      case open(raw, :crypto.hash(:sha256, secret), <<>>) do
        {:ok, _} = ok -> ok
        _ -> nil
      end
    end)
  end

  defp open(<<nonce::binary-size(@nonce_size), blob::binary>>, key, aad) do
    Nebu.Media.Crypto.decrypt(blob, key, nonce, aad)
  end

  # ── key derivation ──

  defp kid(secret) do
    :sha256
    |> :crypto.hash(@kid_domain <> secret)
    |> Base.encode16(case: :lower)
    |> binary_part(0, 8)
  end

  # HKDF-SHA256 (RFC 5869) with empty salt (HashLen zero bytes), L = 32 = one block.
  defp v2_key(secret, kid), do: hkdf(secret, @info_prefix <> kid)

  defp hkdf(secret, info) do
    prk = :crypto.mac(:hmac, :sha256, :binary.copy(<<0>>, 32), secret)
    :crypto.mac(:hmac, :sha256, prk, info <> <<1>>)
  end

  defp current_entry(secret), do: {kid(secret), secret}

  # ── keyring ──

  # [{kid, secret}], current first, deduplicated. Raises when no root secret.
  defp keyring!(), do: build_keyring(root_secret!())

  defp build_keyring(current) do
    [current | previous_secrets()]
    |> Enum.uniq()
    |> Enum.map(&current_entry/1)
    |> Enum.uniq_by(&elem(&1, 0))
  end

  # Fails closed when no real secret is present (refuses to encrypt under SHA-256("")).
  defp root_secret! do
    secret = current_secret()

    if secret == "" do
      raise "SecretBox key unavailable: set NEBU_INTERNAL_SECRET_FILE or " <>
              "NEBU_INTERNAL_SECRET (refusing to encrypt under SHA-256(\"\"))"
    end

    secret
  end

  # The ONE normaliser for every root/previous secret source (AC7).
  defp normalize(value), do: String.trim(value)

  # Current secret, normalised; "" when none is configured. An unreadable
  # NEBU_INTERNAL_SECRET_FILE raises `File.Error` here (unchanged runtime behaviour);
  # `validate_keyring!/0` turns it into a variable-only `RuntimeError` at boot.
  defp current_secret do
    case Application.get_env(:nebu_http, :admin_secret_at_rest) do
      s when is_binary(s) and s != "" ->
        normalize(s)

      _ ->
        case System.get_env("NEBU_INTERNAL_SECRET_FILE") do
          path when is_binary(path) and path != "" ->
            normalize(File.read!(path))

          _ ->
            normalize(System.get_env("NEBU_INTERNAL_SECRET", ""))
        end
    end
  end

  # Previous secrets: both `NEBU_INTERNAL_SECRET_PREVIOUS` and `_PREVIOUS_FILE` split on
  # newline and comma (AC7: a comma-separated file that worked before keeps working).
  defp previous_secrets do
    case System.get_env("NEBU_INTERNAL_SECRET_PREVIOUS_FILE") do
      path when is_binary(path) and path != "" ->
        path
        |> read_secret_file!("NEBU_INTERNAL_SECRET_PREVIOUS_FILE")
        |> split_previous(["\r\n", "\n", ","])

      _ ->
        "NEBU_INTERNAL_SECRET_PREVIOUS"
        |> System.get_env("")
        |> split_previous(["\r\n", "\n", ","])
    end
  end

  defp split_previous(raw, separators) do
    raw
    |> String.split(separators)
    |> Enum.map(&normalize/1)
    |> Enum.reject(&(&1 == ""))
  end

  # Fail closed but safe: the message names ONLY the variable (no path, no file
  # content, no File.Error reason text that echoes the path).
  defp read_secret_file!(path, var) do
    case File.read(path) do
      {:ok, content} ->
        content

      {:error, _reason} ->
        raise "SecretBox keyring unavailable: #{var} is set but could not be read"
    end
  end

  @doc """
  Derives one 32-byte purpose key per keyring entry (current first, then the previous
  secrets, deduplicated) with HKDF-SHA256 (empty salt, `info = purpose`). `purpose` is a
  dedicated label and must NOT start with the SecretBox encryption-key info prefix
  (`"nebu.secretbox.v2:"`): such a purpose raises an `ArgumentError` naming only the rule
  (never the purpose or any key), so a derived key is neither the root secret nor a SecretBox
  encryption key. Raises a `RuntimeError` naming only the rule when
  no root secret is configured, and one naming only the variable for an unreadable
  `NEBU_INTERNAL_SECRET_PREVIOUS_FILE`. An unreadable `NEBU_INTERNAL_SECRET_FILE` raises
  `File.Error` at runtime (its message contains the path; `validate_keyring!/0` turns it into
  a variable-only error at boot). Never logs; never puts key material into errors.
  """
  @spec derive_keys!(String.t()) :: [binary(), ...]
  def derive_keys!(purpose) when is_binary(purpose) and purpose != "" do
    ensure_purpose_allowed!(purpose)

    [current_root!() | previous_secrets()]
    |> Enum.uniq()
    |> Enum.map(&hkdf(&1, purpose))
  end

  @doc """
  Like `derive_keys!/1` but derives ONLY the CURRENT key. The previous keyring
  (`NEBU_INTERNAL_SECRET_PREVIOUS[_FILE]`) is neither read nor parsed, so an unreadable
  previous file cannot make a caller that needs just the current key raise.
  """
  @spec derive_current_key!(String.t()) :: binary()
  def derive_current_key!(purpose) when is_binary(purpose) and purpose != "" do
    ensure_purpose_allowed!(purpose)
    current_root!() |> hkdf(purpose)
  end

  # Purpose separation: the HKDF info domain of the SecretBox encryption keys (`@info_prefix`) is
  # reserved. The message names the rule only, never the purpose.
  defp ensure_purpose_allowed!(purpose) do
    if String.starts_with?(purpose, @info_prefix) do
      raise ArgumentError,
            "SecretBox key derivation: purpose must not start with the reserved SecretBox encryption-key info prefix"
    end

    :ok
  end

  defp current_root! do
    secret = current_secret()

    if secret == "" do
      raise "SecretBox key unavailable: set NEBU_INTERNAL_SECRET_FILE or " <>
              "NEBU_INTERNAL_SECRET (refusing to derive a key from an empty secret)"
    end

    secret
  end

  @doc """
  Validates the whole keyring once (called from `Nebu.Application.start/2`): an unreadable
  `NEBU_INTERNAL_SECRET_FILE` / `NEBU_INTERNAL_SECRET_PREVIOUS_FILE`, a current secret that
  contains a comma or newline, and any current or PREVIOUS secret shorter than 32 bytes
  raise a `RuntimeError` that names only the variable and the rule (never a value or path).
  With no secret configured at all it returns `:ok` (use of SecretBox still fails closed).
  """
  @spec validate_keyring!() :: :ok
  def validate_keyring! do
    current =
      try do
        current_secret()
      rescue
        File.Error ->
          raise "SecretBox keyring unavailable: NEBU_INTERNAL_SECRET_FILE is set but could not be read"
      end

    if current != "" do
      if String.contains?(current, [",", "\n", "\r"]) do
        raise "SecretBox keyring invalid: NEBU_INTERNAL_SECRET must not contain a comma or a newline"
      end

      if byte_size(current) < @min_secret_bytes do
        raise "SecretBox keyring invalid: NEBU_INTERNAL_SECRET must be at least " <>
                "#{@min_secret_bytes} bytes"
      end
    end

    if Enum.any?(previous_secrets(), &(byte_size(&1) < @min_secret_bytes)) do
      raise "SecretBox keyring invalid: every NEBU_INTERNAL_SECRET_PREVIOUS entry must be at least " <>
              "#{@min_secret_bytes} bytes"
    end

    :ok
  end
end
