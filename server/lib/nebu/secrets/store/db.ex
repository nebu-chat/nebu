defmodule Nebu.Secrets.Store.Db do
  @moduledoc """
  Versioned database store of `Nebu.Secrets` (ADR-033 §2/§3, AC2-AC4). Inline SQL (ADR-018);
  no repository layer.

  Tables (migration `000065_secrets`): `secrets` (name, type, `active_version` pointer) and
  the append-only `secret_versions` ledger (ciphertext, fingerprint, revocation stamp). There
  is no delete or purge function anywhere: a revoked version stays in the ledger.

  ## Reading

  `snapshot/0` returns the raw rows of the ACTIVE, non-revoked versions as
  `%{name => %{version, ciphertext, fingerprint, not_after, created_at}}` - this is what the cache holds
  (ciphertext, never cleartext). `resolve/2` decrypts lazily with the structured AAD
  `Nebu.Secrets.aad(name, version)`.

  ## Writing

  `put_version/4` and `revoke_version/3` each run in ONE transaction that first locks the
  `secrets` row (`SELECT ... FOR UPDATE`), so concurrent writers of one secret serialise.

  Failures: an unavailable database (Repo not started, connection error, constraint error at
  commit) is `{:error, :store_unavailable}`. The log line names the operation and the secret
  name only - never a value, ciphertext, fingerprint or the database error text.
  """

  @behaviour Nebu.Secrets.Store

  require Logger

  alias Nebu.Web.SecretBox

  @sql_snapshot """
  SELECT s.name, s.active_version, v.ciphertext, v.fingerprint, v.not_after, v.created_at
  FROM secrets s
  JOIN secret_versions v ON v.name = s.name AND v.version = s.active_version
  WHERE v.revoked_at IS NULL
  """

  @impl Nebu.Secrets.Store
  def id, do: :db

  @impl Nebu.Secrets.Store
  def snapshot, do: load_snapshot(true)

  @doc false
  # `log?: false` lets Nebu.Secrets.Boot retry quietly while the pool is still connecting.
  @spec load_snapshot(boolean()) :: {:ok, map()} | {:error, :unavailable}
  def load_snapshot(log?) do
    if repo_up?() do
      case Ecto.Adapters.SQL.query(Nebu.Repo, @sql_snapshot, []) do
        {:ok, %{rows: rows}} ->
          {:ok,
           Map.new(rows, fn [name, version, ciphertext, fingerprint, not_after, created_at] ->
             {name,
              %{
                version: version,
                ciphertext: ciphertext,
                fingerprint: fingerprint,
                not_after: not_after,
                created_at: created_at
              }}
           end)}

        {:error, _reason} ->
          snapshot_failed(log?)
      end
    else
      {:error, :unavailable}
    end
  rescue
    _ -> snapshot_failed(log?)
  catch
    :exit, _ -> snapshot_failed(log?)
  end

  # Never logs the database error text (it may carry query detail).
  defp snapshot_failed(log?) do
    if log?, do: Logger.warning("Nebu.Secrets.Store.Db: could not load the secrets snapshot")
    {:error, :unavailable}
  end

  @impl Nebu.Secrets.Store
  def resolve(name, snapshot) when is_binary(name) and is_map(snapshot) do
    case Map.fetch(snapshot, name) do
      {:ok, %{version: version, ciphertext: ciphertext, fingerprint: fingerprint, not_after: not_after} = row} ->
        {:ok,
         %{
           source: :db,
           version: version,
           fingerprint: fingerprint,
           not_after: not_after,
           created_at: Map.get(row, :created_at),
           read: fn -> SecretBox.decrypt(ciphertext, aad: Nebu.Secrets.aad(name, version)) end
         }}

      :error ->
        :not_set
    end
  end

  @doc """
  Inserts the next version of `entry` and makes it the active one, atomically. `encrypt` is
  called with the new version number (inside the transaction, so the AAD binds the real
  version) and must return the ciphertext. Versions are never reused (revoked ones count).

  Returns `{:ok, %{version: n}}` or `{:error, :store_unavailable}`.
  """
  @spec put_version(Nebu.Secrets.Registry.Entry.t(), String.t(), String.t(), (pos_integer() -> binary())) ::
          {:ok, %{version: pos_integer()}} | {:error, :store_unavailable}
  def put_version(entry, actor_id, fingerprint, encrypt) when is_function(encrypt, 1) do
    transaction(entry.name, "put", fn ->
      q!("INSERT INTO secrets (name, type) VALUES ($1, $2) ON CONFLICT (name) DO NOTHING", [
        entry.name,
        Atom.to_string(entry.type)
      ])

      q!("SELECT name FROM secrets WHERE name = $1 FOR UPDATE", [entry.name])

      %{rows: [[max_version]]} =
        q!("SELECT COALESCE(MAX(version), 0) FROM secret_versions WHERE name = $1", [entry.name])

      version = max_version + 1
      ciphertext = encrypt.(version)

      q!(
        """
        INSERT INTO secret_versions (name, version, ciphertext, fingerprint, created_by)
        VALUES ($1, $2, $3, $4, $5)
        """,
        [entry.name, version, ciphertext, fingerprint, actor_id]
      )

      q!("UPDATE secrets SET active_version = $2 WHERE name = $1", [entry.name, version])

      %{version: version}
    end)
  end

  @doc """
  Stamps `revoked_at/by` on one version and re-points `active_version` to the newest
  non-revoked predecessor when the revoked version was the active one (NULL when there is
  none and the secret is not `required`). Revoking a non-active version leaves the pointer
  untouched.

  With `deactivate: true` (only for the active version, else `:not_active_version`) the pointer is set to
  NULL instead: the predecessor is not reinstated and no DB version is active afterwards.

  Returns `{:ok, %{fingerprint:, active_version:, deactivated:}}`, or `{:error, reason}` with `reason` one
  of `:version_not_found`, `:already_revoked`, `:last_version_of_required_secret`, `:not_active_version`,
  `:store_unavailable`, `:plan_changed`. On any error nothing has changed.

  Option `expected: %{active_version: n | nil, successor: n | nil}` (what the operator was shown: the active version and the version that becomes
  active, nil when the revoked version is not the active one or no earlier version is live) is compared UNDER the row lock, inside the transaction:
  a mismatch rolls back with `{:error, :plan_changed}` (nothing written, no value or ciphertext involved). Without the option nothing is compared.
  """
  @spec revoke_version(Nebu.Secrets.Registry.Entry.t(), integer(), String.t(), keyword()) ::
          {:ok, %{fingerprint: String.t(), active_version: pos_integer() | nil, deactivated: boolean()}}
          | {:error, :version_not_found | :already_revoked | :last_version_of_required_secret | :not_active_version | :plan_changed | :store_unavailable}
  def revoke_version(entry, version, actor_id, opts \\ []) do
    deactivate? = Keyword.get(opts, :deactivate, false) == true
    expected = Keyword.get(opts, :expected)

    transaction(entry.name, "revoke", fn ->
      %{rows: locked} = q!("SELECT active_version FROM secrets WHERE name = $1 FOR UPDATE", [entry.name])

      active =
        case locked do
          [[active]] -> active
          [] -> rollback(:version_not_found)
        end

      %{rows: found} =
        q!("SELECT fingerprint, revoked_at IS NOT NULL FROM secret_versions WHERE name = $1 AND version = $2", [
          entry.name,
          version
        ])

      fingerprint =
        case found do
          [] -> rollback(:version_not_found)
          [[_fingerprint, true]] -> rollback(:already_revoked)
          [[fingerprint, false]] -> fingerprint
        end

      if is_map(expected) do
        successor =
          if active == version do
            %{rows: [[predecessor]]} =
              q!("SELECT MAX(version) FROM secret_versions WHERE name = $1 AND version < $2 AND revoked_at IS NULL", [entry.name, version])

            predecessor
          end

        if Map.get(expected, :active_version) != active or Map.get(expected, :successor) != successor, do: rollback(:plan_changed)
      end

      if entry.required do
        %{rows: [[live]]} =
          q!("SELECT count(*) FROM secret_versions WHERE name = $1 AND revoked_at IS NULL", [entry.name])

        if live <= 1, do: rollback(:last_version_of_required_secret)
      end

      q!("UPDATE secret_versions SET revoked_at = now(), revoked_by = $3 WHERE name = $1 AND version = $2", [
        entry.name,
        version,
        actor_id
      ])

      if deactivate? and active != version, do: rollback(:not_active_version)

      new_active =
        cond do
          active != version ->
            active

          deactivate? ->
            # "Revoke and deactivate": the predecessor is NOT reinstated, the secret has no active DB version afterwards
            q!("UPDATE secrets SET active_version = NULL WHERE name = $1", [entry.name])
            nil

          true ->
            %{rows: [[predecessor]]} =
              q!(
                """
                SELECT MAX(version) FROM secret_versions
                WHERE name = $1 AND version < $2 AND revoked_at IS NULL
                """,
                [entry.name, version]
              )

            q!("UPDATE secrets SET active_version = $2 WHERE name = $1", [entry.name, predecessor])
            predecessor
        end

      %{fingerprint: fingerprint, active_version: new_active, deactivated: deactivate?}
    end)
  end

  @doc """
  The version ledger of `name`, newest first: `{:ok, [%{version, fingerprint, created_by, created_at, revoked_at,
  revoked_by, not_after, active?}]}` or `{:error, :store_unavailable}`. Never selects the ciphertext.
  """
  @spec history(String.t()) :: {:ok, [map()]} | {:error, :store_unavailable}
  def history(name) when is_binary(name) do
    sql = """
    SELECT v.version, v.fingerprint, v.created_by, v.created_at, v.revoked_at, v.revoked_by, v.not_after,
           COALESCE(s.active_version = v.version, false)
    FROM secret_versions v
    JOIN secrets s ON s.name = v.name
    WHERE v.name = $1
    ORDER BY v.version DESC
    """

    if repo_up?() do
      case Ecto.Adapters.SQL.query(Nebu.Repo, sql, [name]) do
        {:ok, %{rows: rows}} ->
          {:ok,
           Enum.map(rows, fn [version, fingerprint, created_by, created_at, revoked_at, revoked_by, not_after, active?] ->
             %{
               version: version,
               fingerprint: fingerprint,
               created_by: created_by,
               created_at: created_at,
               revoked_at: revoked_at,
               revoked_by: revoked_by,
               not_after: not_after,
               active?: active?
             }
           end)}

        {:error, _reason} ->
          log_unavailable("history", name)
          {:error, :store_unavailable}
      end
    else
      log_unavailable("history", name)
      {:error, :store_unavailable}
    end
  rescue
    error in [Postgrex.Error, DBConnection.ConnectionError] ->
      Logger.error("Nebu.Secrets.Store.Db: history failed name=#{name} error=#{inspect(error.__struct__)}")
      {:error, :store_unavailable}
  catch
    :exit, _ ->
      log_unavailable("history", name)
      {:error, :store_unavailable}
  end

  # ── helpers ───────────────────────────────────────────────────────────────

  defp repo_up?, do: Process.whereis(Nebu.Repo) != nil

  defp q!(sql, params), do: Ecto.Adapters.SQL.query!(Nebu.Repo, sql, params)

  defp rollback(reason), do: Nebu.Repo.rollback(reason)

  defp transaction(name, op, fun) do
    if repo_up?() do
      case Nebu.Repo.transaction(fun) do
        {:ok, result} -> {:ok, result}
        {:error, reason} when is_atom(reason) -> {:error, reason}
      end
    else
      log_unavailable(op, name)
      {:error, :store_unavailable}
    end
  rescue
    error in [Postgrex.Error, DBConnection.ConnectionError] ->
      # Log the exception CLASS only: the message may carry query detail.
      Logger.error("Nebu.Secrets.Store.Db: #{op} failed name=#{name} error=#{inspect(error.__struct__)}")
      {:error, :store_unavailable}
  catch
    :exit, _ ->
      log_unavailable(op, name)
      {:error, :store_unavailable}
  end

  defp log_unavailable(op, name), do: Logger.error("Nebu.Secrets.Store.Db: #{op} failed name=#{name} store unavailable")
end
