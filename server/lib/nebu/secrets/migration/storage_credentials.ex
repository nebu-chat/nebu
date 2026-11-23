defmodule Nebu.Secrets.Migration.StorageCredentials do
  @moduledoc """
  Idempotent import of the DB-stored media storage credentials into `Nebu.Secrets`
  (story `secrets-module/media-storage-consumes-secrets`, AC5; ADR-033 section 7.3).

  Before this story the S3 / MinIO access key and secret key lived encrypted in
  `media_storage_config.access_key_encrypted` / `secret_key_encrypted` (SecretBox v1, empty AAD). They now live
  in the Secrets store as `media.storage.access_key_id` / `media.storage.secret_access_key`. `run/0` copies
  each stored credential, decrypted with the at-rest key (`Nebu.Web.SecretBox.decrypt/1`), through
  `Nebu.Secrets.put/3` as version 1 (re-encrypted under SecretBox v2 with the Secrets AAD), actor
  `"system:secrets_migration"`. `put/3` writes the audit row (`secret_put`: name + version + fingerprint, never a
  value).

  ## When it runs

  A supervised `restart: :temporary` Task started right after `Nebu.Repo` by `Nebu.Application` (like
  `Nebu.Secrets.Boot.audit_conflicts/0`), on EVERY boot: it is idempotent (a second run is a no-op) and it never
  imports once the storage target has been changed (see the rules). It is NOT part of `Nebu.Release.migrate/0`, which starts
  no application and no Repo (`Nebu.Secrets.put/3` would silently do nothing there). The task starts while the
  pool may still be connecting, so the first read retries a bounded number of times (`:nebu` app env
  `:secrets_migration_db_attempts`, default 10, and `:secrets_migration_db_retry_ms`, default 1000; retried only
  while a `Nebu.Repo` process exists at all).

  ## Rules

    * idempotent: a secret that already has ANY version (a migrated one, one set in the UI, a revoked one) is not
      touched; a second run is a no-op;
    * ENV stays authoritative (ADR-033): a secret the environment provides is not copied;
    * target binding (AC9): once `media_storage_config.target_changed_at` is recorded (an admin changed the endpoint or
      Use SSL), the legacy columns predate that change - they were saved for the OLD target - so nothing is imported
      any more, whatever the state of the environment variables. Otherwise a stale credential could be imported late
      (for example after the operator removed the `SECRETS_VAL_*` variables) and be signed into requests to the new host;
    * two nodes booting together: the whole run holds the transaction-scoped advisory lock
      `pg_try_advisory_xact_lock(hashtext('nebu_secrets_storage_credentials_import'))` (see `lock_name/0`); a node that
      does not get it logs one info line and skips (the other node does the import), so no secret gets two versions;
    * a value that cannot be decrypted (corrupt, or encrypted under another at-rest key), or that `put/3` refuses,
      is skipped with ONE log line that names the secret and the reason, never a value or a ciphertext; the other
      secret is still imported;
    * the legacy copy is removed once it is safe (SEC Gate 2 LOW 2, bug run `secrets-storage-boot-hardening`): after a
      credential was imported AND read back from `Nebu.Secrets` with the same value, the matching v1 column
      (`access_key_encrypted` / `secret_key_encrypted`, nullable TEXT: no migration needed) is set to `NULL` in the SAME
      transaction (`... SET col = NULL WHERE id = 1 AND col = <the imported ciphertext>`). Nothing else is nulled: a
      credential that was skipped (undecryptable, provided by the environment, already versioned, storage target
      changed, busy advisory lock) keeps its column. A `NULL` column means "already imported (or never set)": it is
      skipped quietly, so the import stays idempotent and the legacy read path (which never reads these columns) is
      unaffected. Dead tuples keep the old ciphertext in the table heap until vacuum (ADR-033 section 7); the columns
      themselves are dropped in a follow-up release.

  Never raises and never aborts the boot: `run/0` always returns `:ok`. A database that cannot be read ends in
  exactly ONE warning that names this migration.
  """

  require Logger

  alias Nebu.Secrets
  alias Nebu.Web.SecretBox

  @actor "system:secrets_migration"
  @default_attempts 10
  @default_retry_ms 1_000
  @log "Nebu.Secrets.Migration.StorageCredentials:"

  @credentials [
    {"access_key_encrypted", "media.storage.access_key_id"},
    {"secret_key_encrypted", "media.storage.secret_access_key"}
  ]

  # The key of the advisory lock that serializes the import between nodes (hashed by PostgreSQL, one fixed key).
  @lock_name "nebu_secrets_storage_credentials_import"
  @sql_try_lock "SELECT pg_try_advisory_xact_lock(hashtext($1))"

  @sql_legacy """
  SELECT access_key_encrypted, secret_key_encrypted, target_changed_at
  FROM media_storage_config WHERE id = 1
  """
  # Inside the import transaction (which holds the advisory lock) the row is read `FOR SHARE`: a concurrent save of
  # `StorageConfig.upsert/2` that changes the target cannot commit between this read and the import: its statement
  # waits for the lock until the import transaction ends, then records `target_changed_at` with `clock_timestamp()`
  # (evaluated after the lock wait, so later than the `created_at` of the credential this import put). So the import
  # never decides on a stale `NULL`, and the credential it put stays on the right side of the target change.
  @sql_legacy_locked """
  SELECT access_key_encrypted, secret_key_encrypted, target_changed_at
  FROM media_storage_config WHERE id = 1 FOR SHARE
  """
  # Column names come from `@credentials` (fixed), never from input.
  @sql_null_copy Map.new(@credentials, fn {column, _name} ->
                   {column, "UPDATE media_storage_config SET #{column} = NULL WHERE id = 1 AND #{column} = $1"}
                 end)
  @sql_has_version "SELECT 1 FROM secret_versions WHERE name = $1 LIMIT 1"

  @doc "The name hashed into the advisory lock key that serializes the import between nodes."
  @spec lock_name() :: String.t()
  def lock_name, do: @lock_name

  @doc "Imports the stored credentials (see moduledoc). Always returns `:ok`."
  @spec run() :: :ok
  def run do
    case load_legacy(attempts()) do
      {:ok, nil} -> :ok
      {:ok, _legacy} -> locked(&import_all/0)
      :unavailable -> Logger.warning("#{@log} skipping the storage credential import (database unavailable)")
    end

    :ok
  rescue
    error ->
      Logger.error("#{@log} the storage credential import failed error=#{inspect(error.__struct__)}")
      :ok
  catch
    :exit, _ ->
      Logger.warning("#{@log} skipping the storage credential import (database unavailable)")
      :ok
  end

  # The whole import (re-reading the row) runs in ONE transaction that holds the advisory lock, so two nodes booting
  # together never both see "no version yet" and both put. Not getting the lock is not an error: the other node imports.
  defp locked(fun) do
    result =
      Nebu.Repo.transaction(fn ->
        case Ecto.Adapters.SQL.query(Nebu.Repo, @sql_try_lock, [@lock_name]) do
          {:ok, %{rows: [[true]]}} ->
            fun.()
            :done

          {:ok, _} ->
            :busy

          {:error, _reason} ->
            Nebu.Repo.rollback(:lock_failed)
        end
      end)

    case result do
      {:ok, :done} ->
        forget_uncommitted_reads()

      {:ok, :busy} ->
        Logger.info("#{@log} another node is running the storage credential import, skipping")

      {:error, _reason} ->
        # a rolled-back transaction: the read-back verification may have cached a version that does not exist
        forget_uncommitted_reads()
        Logger.warning("#{@log} skipping the storage credential import (database unavailable)")
    end
  end

  # `verify_imported/2` and `not_provided_by_env/1` read the Secrets store INSIDE the still uncommitted import
  # transaction, and the Db store caches that snapshot node-wide (TTL). If the transaction does not commit, the cache
  # would serve a version that does not exist: drop it whatever the outcome (`Cache.invalidate_all/0` never raises
  # and also tells the other nodes).
  defp forget_uncommitted_reads do
    Secrets.Cache.invalidate_all()
    :ok
  rescue
    _ -> :ok
  end

  defp import_all do
    case query_legacy(@sql_legacy_locked) do
      {:ok, nil} ->
        :ok

      {:ok, %{"target_changed_at" => %DateTime{}}} ->
        Logger.info(
          "#{@log} nothing to import reason=storage_target_changed (the stored credentials predate the last target change)"
        )

      {:ok, legacy} ->
        Enum.each(@credentials, fn {column, name} -> import_one(column, name, Map.fetch!(legacy, column)) end)

      :unavailable ->
        Logger.warning("#{@log} skipping the storage credential import (database unavailable)")
    end
  end

  # ── reading the legacy row ────────────────────────────────────────────────

  # `{:ok, nil}` (no row), `{:ok, %{column => ciphertext | nil}}` or `:unavailable`.
  defp load_legacy(attempts_left) do
    case query_legacy(@sql_legacy) do
      {:ok, _} = ok ->
        ok

      :unavailable ->
        if attempts_left > 1 and Process.whereis(Nebu.Repo) != nil do
          Process.sleep(retry_ms())
          load_legacy(attempts_left - 1)
        else
          :unavailable
        end
    end
  end

  defp query_legacy(sql) do
    if Process.whereis(Nebu.Repo) == nil do
      :unavailable
    else
      case Ecto.Adapters.SQL.query(Nebu.Repo, sql, []) do
        {:ok, %{rows: [[access, secret, changed_at]]}} ->
          {:ok, %{"access_key_encrypted" => access, "secret_key_encrypted" => secret, "target_changed_at" => changed_at}}

        {:ok, %{rows: []}} ->
          {:ok, nil}

        {:error, _reason} ->
          :unavailable
      end
    end
  rescue
    _ -> :unavailable
  catch
    :exit, _ -> :unavailable
  end

  # ── one secret ────────────────────────────────────────────────────────────

  defp import_one(_column, _name, nil), do: :ok

  defp import_one(column, name, ciphertext) when is_binary(ciphertext) do
    with :ok <- not_versioned_yet(name),
         :ok <- not_provided_by_env(name),
         {:ok, plaintext} <- decrypt(name, ciphertext),
         {:ok, version} <- put(name, plaintext),
         :ok <- verify_imported(name, plaintext),
         :ok <- null_copy(column, ciphertext) do
      Logger.info("#{@log} imported the stored credential secret=#{name} version=#{version}")
    else
      {:skip, reason} -> Logger.info("#{@log} nothing to import secret=#{name} reason=#{reason}")
      {:failed, reason} -> Logger.warning("#{@log} skipping secret=#{name} reason=#{reason}")
    end

    :ok
  rescue
    error ->
      Logger.warning("#{@log} skipping secret=#{name} reason=#{exception_reason(error)}")
      :ok
  catch
    :exit, _ ->
      Logger.warning("#{@log} skipping secret=#{name} reason=store_unavailable")
      :ok
  end

  defp import_one(_column, _name, _other), do: :ok

  # Any version, also a revoked one, means the secret is managed in the Secrets store: never overwritten.
  defp not_versioned_yet(name) do
    case Ecto.Adapters.SQL.query(Nebu.Repo, @sql_has_version, [name]) do
      {:ok, %{rows: []}} -> :ok
      {:ok, _} -> {:skip, "already_has_a_version"}
      {:error, _reason} -> {:failed, "store_unavailable"}
    end
  end

  # ENV stays authoritative (ADR-033): the status only names the source, never a value.
  defp not_provided_by_env(name) do
    case Secrets.status(name) do
      %{source: :env} -> {:skip, "provided_by_environment"}
      _ -> :ok
    end
  end

  # The import counts as verified only when the Secrets store hands back exactly the imported value: the legacy copy
  # is the only other one, so it is never removed on an unverified import.
  defp verify_imported(name, plaintext) do
    with {:ok, secret} <- Secrets.fetch(name),
         true <- Secrets.Secret.expose(secret) == plaintext do
      :ok
    else
      _ -> {:failed, "imported value could not be verified, the stored copy is kept"}
    end
  end

  # Same transaction as the import (the caller holds the advisory lock). Guarded by the imported ciphertext: a
  # column that changed meanwhile is left alone. Never logs a value.
  defp null_copy(column, ciphertext) do
    case Ecto.Adapters.SQL.query(Nebu.Repo, Map.fetch!(@sql_null_copy, column), [ciphertext]) do
      {:ok, _result} -> :ok
      {:error, _reason} -> {:failed, "the imported copy in #{column} could not be cleared"}
    end
  end

  defp decrypt(_name, ciphertext) do
    case SecretBox.decrypt(ciphertext) do
      {:ok, plaintext} when is_binary(plaintext) -> {:ok, plaintext}
      _ -> {:failed, "undecryptable (the stored value cannot be decrypted with the at-rest key)"}
    end
  end

  defp put(name, plaintext) do
    case Secrets.put(name, plaintext, @actor) do
      {:ok, %{version: version}} -> {:ok, version}
      {:error, :env_authoritative} -> {:skip, "provided_by_environment"}
      {:error, reason} -> {:failed, "put_failed #{inspect(reason)}"}
    end
  end

  # The exception class only: the message of a crypto / database error may carry detail.
  defp exception_reason(%RuntimeError{}), do: "at_rest_key_unavailable"
  defp exception_reason(error), do: "exception #{inspect(error.__struct__)}"

  defp attempts, do: positive(Application.get_env(:nebu, :secrets_migration_db_attempts), @default_attempts)
  defp retry_ms, do: non_negative(Application.get_env(:nebu, :secrets_migration_db_retry_ms), @default_retry_ms)

  defp positive(value, _default) when is_integer(value) and value > 0, do: value
  defp positive(_value, default), do: default

  defp non_negative(value, _default) when is_integer(value) and value >= 0, do: value
  defp non_negative(_value, default), do: default
end
