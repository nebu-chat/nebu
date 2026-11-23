defmodule Nebu.Secrets do
  @moduledoc """
  Purpose-bound secrets: store, resolve, version and audit (ADR-033, story `secrets-foundation`).

  Public API (ADR-020: the single public-API module of the secrets domain; cross-domain callers
  use only `fetch/1`):

    * `fetch/1`   - `{:ok, %Nebu.Secrets.Secret{}}` | `{:error, reason}`; cleartext only via
      `Nebu.Secrets.Secret.expose/1`.
    * `status/1`  - `%{source, version, fingerprint, not_after, created_at, writable?}`.
    * `list/0`    - one map per registered secret, sorted by name.
    * `history/1` - the version ledger of a secret (no values), for the admin history view.
    * `put/3`     - validates, encrypts (SecretBox v2, structured AAD) and inserts a new version.
    * `revoke/3`  - revokes a version and re-activates the newest non-revoked predecessor.
    * `reveal/2`  - cleartext for the `compliance` role, only with `SECRETS_ALLOW_READ=true`.

  Names are `module.function.name` and must be registered in `Nebu.Secrets.Registry`.
  There is NO delete or purge API: versions are revoked, never removed.

  ## Resolution

  `fetch/1` walks the configured store chain (`Nebu.Secrets.Config.stores/0`; default
  `[Env, Db]`, ENV wins, `[Db, Env]` with `SECRETS_ALLOW_ENV_OVERWRITE=true`). A store that
  holds the secret wins; a store that FAILS (database down, unreadable ENV `_FILE`) yields
  `{:error, :store_unavailable}` - ENV and DB never silently substitute for each other.

  ## Fail closed and no leaks

  With no root secret configured `put/3` raises BEFORE any database I/O, and `fetch/1` /
  `reveal/2` raise before reading the database store (`Nebu.Web.SecretBox.ensure_root_secret!/0`);
  an ENV value is still served (ENV-only installations without `NEBU_INTERNAL_SECRET`), only its
  fingerprint is then absent (`nil`). Nothing in this domain logs, raises or
  emits as telemetry any cleartext, ciphertext, key material, file path or content. The
  fingerprint appears only in the `secret_versions` row, the audit row and `status/1`.

  ## Audit

  `put`, `revoke`, `reveal`, a rejected write against an ENV-authoritative secret and an
  ENV/DB conflict at boot (`Nebu.Secrets.Boot.audit_conflicts/0`) are written via
  `Nebu.Compliance.AuditWriter.log/7` with name + version + fingerprint only. An audit failure
  never breaks `put/3` / `revoke/3` (it is logged with action, name and reason only), but
  `reveal/2` fails closed: its audit row is written BEFORE the cleartext is returned, and a
  failed audit write yields `{:error, :audit_failed}` without any cleartext.
  """

  require Logger

  alias Nebu.Compliance.AuditWriter
  alias Nebu.Secrets.{Cache, Config, Registry, Secret}
  alias Nebu.Secrets.Store.{Db, Env}
  alias Nebu.Web.SecretBox

  @aad_domain "nebu.secrets.secret_versions"
  @audit_target "secret"
  @fingerprint_purpose "nebu.secrets.fingerprint.v1"
  @max_version 0xFFFFFFFFFFFFFFFF

  @type actor :: String.t() | %{required(:id) => String.t(), optional(:role) => String.t()}
  @type status :: %{
          source: :env | :db | :unset,
          version: pos_integer() | nil,
          fingerprint: String.t() | nil,
          not_after: DateTime.t() | nil,
          created_at: DateTime.t() | nil,
          writable?: boolean()
        }

  # ── fetch ─────────────────────────────────────────────────────────────────

  @doc """
  The secret `name`: `{:ok, %Nebu.Secrets.Secret{}}`, `{:error, :not_set}`,
  `{:error, :unregistered}`, `{:error, :store_unavailable}` or `{:error, :decrypt_failed}`.
  Raises (before any database I/O) when no root secret is configured and the chain reaches the
  database store: a DB value cannot be read without a keyring. An ENV value needs no keyring, so an
  ENV-only installation without `NEBU_INTERNAL_SECRET` still resolves it (`status/1` then reports a
  `nil` fingerprint).
  """
  @spec fetch(String.t()) ::
          {:ok, Secret.t()}
          | {:error, :not_set | :unregistered | :store_unavailable | :decrypt_failed}
  def fetch(name) do
    with {:ok, entry} <- registered(name),
         {:ok, resolution} <- resolve_or_error(entry.name),
         {:ok, value} <- read(resolution) do
      {:ok, Secret.new(entry.name, value)}
    end
  end

  # ── status / list ─────────────────────────────────────────────────────────

  @doc """
  `%{source: :env | :db | :unset, version, fingerprint, not_after, created_at, writable?}` for a registered
  name (raises `ArgumentError` for an unregistered one). `source` is the store that would win
  `fetch/1`; an unavailable store counts as `:unset`. `writable?` is `false` exactly when
  `put/3` would return `{:error, :env_authoritative}`. `created_at` is the creation time of the ACTIVE
  database version (`nil` for the ENV source and for an unset secret: an environment value has no version
  time); consumers that bind a credential to a target (`Nebu.Media.StorageConfig`) compare it, it is not a value.
  """
  @spec status(String.t()) :: status()
  def status(name) do
    entry =
      case Registry.lookup(name) do
        {:ok, entry} -> entry
        :error -> raise ArgumentError, "Nebu.Secrets.status/1: unregistered secret name"
      end

    state = chain_state(entry.name)

    case state.result do
      {:ok, resolution} ->
        %{
          source: resolution.source,
          version: resolution.version,
          fingerprint: resolution.fingerprint,
          not_after: resolution.not_after,
          created_at: Map.get(resolution, :created_at),
          writable?: not state.env_authoritative?
        }

      {:error, :env_unreadable} ->
        # configured but unreadable: the fingerprint is unknown. ENV owns the secret (read-only)
        # only when it is first in the chain; with [Db, Env] a put is allowed (see put/3).
        %{
          source: :env,
          version: nil,
          fingerprint: nil,
          not_after: nil,
          created_at: nil,
          writable?: not state.env_authoritative?
        }

      _unset_or_unavailable ->
        %{source: :unset, version: nil, fingerprint: nil, not_after: nil, created_at: nil, writable?: true}
    end
  end

  @doc "One map per registered secret, sorted by name: `%{name, type, label, required, status}`."
  @spec list() :: [map()]
  def list do
    Registry.all()
    |> Enum.sort_by(& &1.name)
    |> Enum.map(fn entry ->
      %{name: entry.name, type: entry.type, label: entry.label, required: entry.required, status: status(entry.name)}
    end)
  end

  @doc """
  The version ledger of a registered secret, newest first (admin history view): version, fingerprint,
  creator, timestamps, revoked state and whether it is the active DB version. Never a value or ciphertext.
  `{:error, :unregistered}` or `{:error, :store_unavailable}`.
  """
  @spec history(String.t()) :: {:ok, [map()]} | {:error, :unregistered | :store_unavailable}
  def history(name) do
    with {:ok, entry} <- registered(name) do
      Db.history(entry.name)
    end
  end

  # ── put ───────────────────────────────────────────────────────────────────

  @doc """
  Stores `value` as the next version of `name` and makes it active.

  Checks, in order: actor (`{:error, :invalid_actor}`), registered (`:unregistered`), value is a
  non-empty binary within `max_size` bytes (`:invalid_value`, `:empty_value`, `:too_large`),
  `:pem` secrets contain a `-----BEGIN ` ... `-----END ` pair (`:invalid_type`), root secret
  configured (raises), ENV-authoritative (`:env_authoritative`, audited as
  `secret_write_rejected`, nothing written), then one DB transaction. Returns
  `{:ok, %{name:, version:, fingerprint:}}` or `{:error, :store_unavailable}`.
  """
  @spec put(String.t(), binary(), actor()) ::
          {:ok, %{name: String.t(), version: pos_integer(), fingerprint: String.t()}}
          | {:error, atom()}
  def put(name, value, actor) do
    with {:ok, actor_id, _role} <- actor_parts(actor),
         {:ok, entry} <- registered(name),
         :ok <- validate_value(entry, value),
         :ok <- SecretBox.ensure_root_secret!(),
         :ok <- ensure_writable(entry.name, actor_id) do
      fingerprint = fingerprint(value)
      encrypt = fn version -> SecretBox.encrypt(value, aad: aad(entry.name, version)) end

      case Db.put_version(entry, actor_id, fingerprint, encrypt) do
        {:ok, %{version: version}} ->
          Cache.invalidate_all()
          audit(actor_id, "secret_put", entry.name, %{name: entry.name, version: version, fingerprint: fingerprint}, "success")
          {:ok, %{name: entry.name, version: version, fingerprint: fingerprint}}

        {:error, _reason} = error ->
          error
      end
    end
  end

  # ── revoke ────────────────────────────────────────────────────────────────

  @doc """
  Revokes `version` of `name`; if it was the active version the newest non-revoked predecessor
  becomes active (none: the secret has no active DB version, unless it is `required`).

  Errors: `:invalid_actor`, `:unregistered`, `:version_not_found`, `:already_revoked`,
  `:last_version_of_required_secret`, `:plan_changed`, `:store_unavailable`. Revocation is a DB-ledger operation
  and is allowed while ENV is authoritative. Returns `{:ok, %{name:, version:, active_version:, deactivated:}}`.

  Option `deactivate: true` ("Revoke and deactivate", only for the active version): the predecessor is
  NOT reinstated, no DB version is active afterwards (`active_version: nil`, `deactivated: true`; the
  environment value still applies where one is set). Refused for a `required` secret with
  `{:error, :cannot_deactivate_required}`, nothing changed.

  Option `expected: %{active_version: n | nil, successor: n | nil}`: what the caller showed the operator (the active version and the version that
  becomes active). It is compared under `FOR UPDATE` inside the transaction (`Nebu.Secrets.Store.Db.revoke_version/4`); a mismatch returns
  `{:error, :plan_changed}` with nothing changed and no audit row.
  """
  @spec revoke(String.t(), integer(), actor(), keyword()) ::
          {:ok, %{name: String.t(), version: pos_integer(), active_version: pos_integer() | nil, deactivated: boolean()}}
          | {:error, atom()}
  def revoke(name, version, actor, opts \\ []) do
    deactivate? = Keyword.get(opts, :deactivate, false) == true

    with {:ok, actor_id, _role} <- actor_parts(actor),
         {:ok, entry} <- registered(name),
         :ok <- valid_version(version),
         :ok <- deactivation_allowed(entry, deactivate?),
         {:ok, %{fingerprint: fingerprint, active_version: active, deactivated: deactivated}} <-
           Db.revoke_version(entry, version, actor_id, deactivate: deactivate?, expected: Keyword.get(opts, :expected)) do
      Cache.invalidate_all()

      audit(
        actor_id,
        "secret_revoked",
        entry.name,
        %{name: entry.name, version: version, fingerprint: fingerprint, active_version: active, deactivated: deactivated},
        "success"
      )

      {:ok, %{name: entry.name, version: version, active_version: active, deactivated: deactivated}}
    end
  end

  # A required secret must keep an active version: deactivating it would leave its consumer without a credential.
  defp deactivation_allowed(%{required: true}, true), do: {:error, :cannot_deactivate_required}
  defp deactivation_allowed(_entry, _deactivate?), do: :ok

  # ── reveal ────────────────────────────────────────────────────────────────

  @doc """
  True when `reveal/2` may return a cleartext at all: `SECRETS_ALLOW_READ=true` and a non-compliance
  posture. The admin UI shows its reveal control only when this holds (the role check stays in `reveal/2`).
  """
  @spec reveal_enabled?() :: boolean()
  def reveal_enabled?, do: Config.allow_read?() and not Config.compliance_posture?()

  @doc """
  The cleartext of `name` as a bare binary, audited as `secret_revealed` (name + version +
  fingerprint). Requires the actor map form with `role: "compliance"` AND
  `SECRETS_ALLOW_READ=true` and a non-compliance posture (defence in depth next to the boot
  guard); otherwise `{:error, :read_disabled}`. The audit row is written BEFORE the cleartext
  is returned: if the audit write fails the result is `{:error, :audit_failed}` and no
  cleartext leaves this function (put/revoke keep the audit-never-breaks policy; reveal does
  not). No other function of this module returns a cleartext as a bare binary.

  The value must be valid UTF-8 (`String.valid?/1`, checked after the read and BEFORE the audit
  write): a value that is not (any store may hold non-UTF-8 bytes: ENV and secret files, and the
  DB via `put/3`, which does not check UTF-8) yields `{:error, :not_displayable}`, no `secret_revealed` audit row (nothing was
  revealed), and neither the error term nor any log line carries the value or a prefix of it.
  """
  @spec reveal(String.t(), actor()) :: {:ok, binary()} | {:error, atom()}
  def reveal(name, actor) do
    with {:ok, actor_id, role} <- actor_parts(actor),
         :ok <- reveal_allowed(role),
         {:ok, entry} <- registered(name),
         {:ok, resolution} <- resolve_or_error(entry.name),
         {:ok, value} <- read(resolution),
         :ok <- displayable(value) do
      case write_audit(
             actor_id,
             "secret_revealed",
             entry.name,
             %{name: entry.name, version: resolution.version, fingerprint: resolution.fingerprint},
             "success"
           ) do
        :ok -> {:ok, value}
        :error -> {:error, :audit_failed}
      end
    end
  end

  # Only valid UTF-8 can be shown in the browser; the error term never carries the value.
  defp displayable(value) when is_binary(value) do
    if String.valid?(value), do: :ok, else: {:error, :not_displayable}
  end

  # ── helpers shared with the stores / Boot (internal) ──────────────────────

  # The AAD bound to every `secret_versions.ciphertext`: canonical, length-prefixed and
  # injective, built by this ONE function (Kassandra `secretbox-v2` LOW #2).
  #
  #     <<byte_size(d)::32, d::binary, byte_size(n)::32, n::binary, version::64>>
  #
  # with `d = "nebu.secrets.secret_versions"`, `n = name` and `version` a positive integer
  # (anything else raises `ArgumentError`). Story `secretbox-aad-adoption` must stay
  # byte-compatible with this encoding for `secret_versions`.
  @doc false
  @spec aad(String.t(), pos_integer()) :: binary()
  def aad(name, version) when is_binary(name) and is_integer(version) and version > 0 and version <= @max_version do
    <<byte_size(@aad_domain)::32, @aad_domain::binary, byte_size(name)::32, name::binary, version::64>>
  end

  def aad(_name, _version) do
    raise ArgumentError, "Nebu.Secrets.aad/2: name must be a binary and version a positive integer"
  end

  @doc false
  # Keyed fingerprint of the cleartext: HMAC-SHA256 truncated to 16 lower-hex chars (AC12), under a
  # key derived (HKDF, dedicated purpose label) from the CURRENT SecretBox keyring key. Deterministic
  # per installation. Never logged; raises (naming the rule only) when no keyring key exists.
  # Derives ONLY the current key: the previous keyring is not read, so an unreadable PREVIOUS file
  # cannot make ENV-backed fetch/1 / status/1 raise.
  @spec fingerprint(binary()) :: String.t()
  def fingerprint(value) when is_binary(value) do
    @fingerprint_purpose |> SecretBox.derive_current_key!() |> hmac_prefix(value)
  end

  @doc false
  # Non-raising variant for the ENV store: the keyed fingerprint, or `nil` when no root secret is
  # configured (an ENV-only installation without a keyring). Never logs; no value in any term.
  @spec fingerprint_or_nil(binary()) :: String.t() | nil
  def fingerprint_or_nil(value) when is_binary(value) do
    if SecretBox.keyring_available?(), do: fingerprint(value), else: nil
  end

  @doc false
  # `true` when the fingerprint of `value` under ANY keyring key (current or previous) equals
  # `stored`. `value_or_resolution` is a cleartext binary or a resolution (its `read` thunk is
  # used). A fingerprint made under a key that left the keyring no longer matches.
  @spec fingerprint_matches?(binary() | map(), term()) :: boolean()
  def fingerprint_matches?(%{read: read}, stored) when is_function(read, 0) do
    case read.() do
      {:ok, value} when is_binary(value) -> fingerprint_matches?(value, stored)
      _ -> false
    end
  end

  def fingerprint_matches?(value, stored) when is_binary(value) do
    keys = SecretBox.derive_keys!(@fingerprint_purpose)

    is_binary(stored) and
      Enum.any?(keys, fn key -> Plug.Crypto.secure_compare(hmac_prefix(key, value), stored) end)
  end

  def fingerprint_matches?(_value, _stored), do: false

  defp hmac_prefix(key, value) do
    :hmac |> :crypto.mac(:sha256, key, value) |> Base.encode16(case: :lower) |> binary_part(0, 16)
  end

  @doc false
  # Writes one audit row through AuditWriter.log/7. Never raises and never breaks the caller:
  # a failure is logged with action, name and reason only (no metadata, no fingerprint).
  @spec audit(String.t(), String.t(), String.t(), map(), String.t()) :: :ok
  def audit(actor_id, action, name, metadata, outcome) do
    _ = write_audit(actor_id, action, name, metadata, outcome)
    :ok
  end

  # `:ok | :error`. Never raises, never exits (an exit from the Repo/pool after a commit must
  # not crash the caller); the log names action, name and reason class only.
  defp write_audit(actor_id, action, name, metadata, outcome) do
    case AuditWriter.log(actor_id, action, @audit_target, name, metadata, outcome) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error("Nebu.Secrets: audit write failed action=#{action} name=#{name} reason=#{inspect(reason)}")
        :error
    end
  rescue
    error ->
      Logger.error("Nebu.Secrets: audit write raised action=#{action} name=#{name} error=#{inspect(error.__struct__)}")
      :error
  catch
    :exit, _ ->
      Logger.error("Nebu.Secrets: audit write exited action=#{action} name=#{name}")
      :error
  end

  # ── internals ─────────────────────────────────────────────────────────────

  defp registered(name) do
    case Registry.lookup(name) do
      {:ok, entry} -> {:ok, entry}
      :error -> {:error, :unregistered}
    end
  end

  # secret_versions.version is an int4 column: anything above that cannot exist (and would make
  # the DB driver raise on encoding), so it is simply an unknown version.
  @max_db_version 2_147_483_647
  defp valid_version(version) when is_integer(version) and version > 0 and version <= @max_db_version, do: :ok
  defp valid_version(_), do: {:error, :version_not_found}

  # actor: a non-empty binary id, or a map with a non-empty binary `:id` (+ optional `:role`).
  defp actor_parts(id) when is_binary(id) and id != "", do: {:ok, id, nil}
  defp actor_parts(%{id: id} = actor) when is_binary(id) and id != "", do: {:ok, id, Map.get(actor, :role)}
  defp actor_parts(_), do: {:error, :invalid_actor}

  defp reveal_allowed("compliance") do
    if Config.allow_read?() and not Config.compliance_posture?(), do: :ok, else: {:error, :read_disabled}
  end

  defp reveal_allowed(_role), do: {:error, :read_disabled}

  defp validate_value(_entry, value) when not is_binary(value), do: {:error, :invalid_value}
  defp validate_value(_entry, ""), do: {:error, :empty_value}

  defp validate_value(entry, value) do
    cond do
      byte_size(value) > entry.max_size -> {:error, :too_large}
      entry.type == :pem and not pem?(value) -> {:error, :invalid_type}
      true -> :ok
    end
  end

  # `-----BEGIN ` ... `-----END ` pair (full certificate parsing is a later story).
  defp pem?(value) do
    case :binary.match(value, "-----BEGIN ") do
      {start, len} ->
        rest = binary_part(value, start + len, byte_size(value) - start - len)
        :binary.match(rest, "-----END ") != :nomatch

      :nomatch ->
        false
    end
  end

  defp ensure_writable(name, actor_id) do
    if chain_state(name).env_authoritative? do
      audit(actor_id, "secret_write_rejected", name, %{name: name, reason: "env_authoritative"}, "failure")
      {:error, :env_authoritative}
    else
      :ok
    end
  end

  defp read(%{read: read}) do
    case read.() do
      {:ok, value} when is_binary(value) -> {:ok, value}
      _ -> {:error, :decrypt_failed}
    end
  end

  # fetch/reveal: a DB value is unreadable without a keyring, so the database store is not even
  # consulted then (fail closed, before any DB I/O); an ENV hit earlier in the chain needs no keyring.
  defp resolve_or_error(name) do
    case chain_state(name, true).result do
      {:ok, resolution} -> {:ok, resolution}
      :not_set -> {:error, :not_set}
      {:error, _store_failure} -> {:error, :store_unavailable}
    end
  end

  # Walks the configured chain. `result` is `{:ok, resolution}`, `:not_set`, or
  # `{:error, :env_unreadable | :store_unavailable}` (a failing store ends the walk: no
  # fall-through to the next store). `env_authoritative?` is true exactly when the ENV store
  # is first in the chain and has the secret configured (readable or not): then ENV owns it
  # and writes are rejected.
  defp chain_state(name, require_keyring_for_db? \\ false) do
    stores = Config.stores()
    result = walk(stores, name, require_keyring_for_db?)

    env_authoritative? =
      match?([Env | _], stores) and
        (match?({:ok, %{source: :env}}, result) or result == {:error, :env_unreadable})

    %{result: result, env_authoritative?: env_authoritative?}
  end

  defp walk([], _name, _strict?), do: :not_set

  defp walk([store | rest], name, strict?) do
    if strict? and store == Db, do: SecretBox.ensure_root_secret!()

    case Cache.snapshot(store) do
      {:ok, snapshot} ->
        case store.resolve(name, snapshot) do
          {:ok, _resolution} = ok -> ok
          :not_set -> walk(rest, name, strict?)
          {:error, :unreadable} when store == Env -> {:error, :env_unreadable}
          {:error, _reason} -> {:error, :store_unavailable}
        end

      {:error, _unavailable} ->
        {:error, :store_unavailable}
    end
  end
end
