defmodule Nebu.Secrets.Boot do
  @moduledoc """
  Boot-time checks of `Nebu.Secrets` (ADR-033 §4/§6).

    * `verify!/0` runs as a bare statement at the top of `Nebu.Application.start/2`, BEFORE any
      ETS table or child starts: it raises (aborting boot) on a configuration that must not
      run, and warns about stray `SECRETS_VAL_*` variables.
        - `NEBU_DEPLOYMENT_POSTURE` must be `compliance` or `normal` (case-insensitive) or
          unset; any other value raises.
        - `SECRETS_ALLOW_READ=true` together with the compliance posture - or an UNSET posture,
          which counts as compliance (fail closed) - raises (ADR-033 §4). Dev stacks that want
          `reveal/2` set `NEBU_DEPLOYMENT_POSTURE=normal` explicitly.
        - A `SECRETS_VAL_*` variable that maps to no registered secret is ignored with one
          warning that names the VARIABLE only (never a value, a path or a file content).
      The raise messages name only the variables, never a configured value.
    * `audit_conflicts/0` runs as a supervised `restart: :temporary` task after `Nebu.Repo`:
      a registered secret that has BOTH an ENV value and an active DB version whose
      fingerprints differ under EVERY keyring key (current and previous, so a root-secret rotation is no
      conflict; a key removed from the keyring is one documented conflict) is audited as `secret_env_conflict` (actor `system:secrets`;
      metadata `%{name, env_fingerprint, db_version, db_fingerprint}` - fingerprints only).
      The row is written ONCE per `(name, db_version, env_fingerprint)`: an existing
      `secret_env_conflict` row with the same triple (the `audit_log` is the memory; no schema
      change) suppresses a repeat on later boots. A new DB version or a different ENV value is a
      new conflict. Without a keyring the ENV fingerprint is absent (`nil`), so nothing is compared.
      (Rows removed by the audit retention purge may be written once more; after a root-secret rotation the
      ENV fingerprint changes, so a lingering conflict is audited once more per rotation; two nodes booting at
      the same moment can both write, the check is not locked. The lookup is one sequential scan of `audit_log`
      per conflicting secret per boot; a failing lookup is logged by class and the row is written.)

  The lookup is scoped to the Boot actor (`system:secrets`) and the audit target type `secret`: an unrelated row
  with the same metadata never suppresses the conflict row. A recurring ENV value flip (A -> B -> A) is audited
  only once per `(secret, db version, env fingerprint)`: the flip back to A adds no second row (ADR-033 section 7; the
  remedy stays "set a new version").

  When NO root secret is configured (no keyring) while `secret_versions` rows exist, the conflict check is skipped
  (the ENV fingerprint is `nil`, nothing to compare) and ONE value-free warning is logged per boot: only a COUNT of
  secrets, never a name, a value or a fingerprint.
  """

  require Logger

  alias Nebu.Secrets.{Config, Registry}
  alias Nebu.Secrets.Store.{Db, Env}
  alias Nebu.Web.SecretBox

  @audit_actor "system:secrets"
  @audit_target_type "secret"
  @db_attempts 10
  @db_retry_ms 1_000

  @doc "Posture guard + ENV scan. Raises on a forbidden configuration, returns `:ok` otherwise."
  @spec verify!() :: :ok
  def verify! do
    check_posture!()
    warn_unmapped_variables()
    :ok
  end

  @doc """
  Audits every ENV/DB conflict (see moduledoc). Never raises: a failure is logged without any
  value. Returns `:ok`.
  """
  @spec audit_conflicts() :: :ok
  def audit_conflicts do
    with {:ok, db_rows} <- load_db_rows(@db_attempts),
         {:ok, mapping} <- Env.snapshot() do
      warn_if_keyring_removed(db_rows)

      Enum.each(Registry.all(), fn entry ->
        with %{version: db_version, fingerprint: db_fingerprint} <- Map.get(db_rows, entry.name),
             {:ok, %{fingerprint: env_fingerprint} = env} when is_binary(env_fingerprint) <- Env.resolve(entry.name, mapping),
             false <- Nebu.Secrets.fingerprint_matches?(env, db_fingerprint),
             false <- already_audited?(entry.name, db_version, env_fingerprint) do
          Nebu.Secrets.audit(
            @audit_actor,
            "secret_env_conflict",
            entry.name,
            %{name: entry.name, env_fingerprint: env_fingerprint, db_version: db_version, db_fingerprint: db_fingerprint},
            "success"
          )
        end
      end)
    end

    :ok
  rescue
    error ->
      Logger.error("Nebu.Secrets.Boot: ENV/DB conflict audit failed error=#{inspect(error.__struct__)}")
      :ok
  catch
    :exit, _ ->
      Logger.error("Nebu.Secrets.Boot: ENV/DB conflict audit exited")
      :ok
  end

  # Conflict dedup (once per `(secret name, db version, env fingerprint)`): the `audit_log` rows
  # written by this very task are the durable memory, so the check survives restarts and needs no
  # schema change. It runs ONLY after a conflict was detected (the no-conflict boot path pays nothing).
  # Cost: `audit_log` has no index on action / target_id / metadata, so the lookup is one sequential
  # scan of `audit_log` per conflicting secret per boot (ADR-033 §7); on a very large audit log it can
  # hit the Repo timeout. A lookup that fails counts as "not audited yet": the row is written (audit
  # completeness wins over noise) and the failure CLASS is logged (never a value). The ENV value, DB
  # value and keys never reach the query: fingerprints and the version number only.
  defp already_audited?(name, db_version, env_fingerprint) do
    sql = """
    SELECT 1 FROM audit_log
    WHERE action = 'secret_env_conflict' AND target_id = $1
      AND actor_user_id = $4 AND target_type = $5
      AND metadata->>'db_version' = $2 AND metadata->>'env_fingerprint' = $3
    LIMIT 1
    """

    params = [name, Integer.to_string(db_version), env_fingerprint, @audit_actor, @audit_target_type]

    case Ecto.Adapters.SQL.query(Nebu.Repo, sql, params) do
      {:ok, %{rows: [_ | _]}} ->
        true

      {:ok, _no_rows} ->
        false

      {:error, error} ->
        Logger.warning(
          "Nebu.Secrets.Boot: conflict dedup lookup failed, writing the conflict row anyway error=#{inspect(error_class(error))}"
        )

        false
    end
  end

  # The keyring was removed while DB versions exist: the ENV fingerprints are `nil`, so the conflict check compares
  # nothing. One warning per boot, a count only (no name, no value, no fingerprint).
  defp warn_if_keyring_removed(db_rows) when map_size(db_rows) > 0 do
    if not SecretBox.keyring_available?() do
      Logger.warning(
        "Nebu.Secrets.Boot: no root secret (keyring) is configured but #{map_size(db_rows)} stored secret(s) exist; " <>
          "the ENV/DB conflict check is skipped and the stored secrets cannot be read until the root secret is configured again"
      )
    end

    :ok
  end

  defp warn_if_keyring_removed(_db_rows), do: :ok

  defp error_class(%{__struct__: struct}), do: struct
  defp error_class(other) when is_atom(other), do: other
  defp error_class(_other), do: :unknown

  # The task starts right after Nebu.Repo, whose pool may still be connecting: retry quietly
  # for a few seconds (only while a Repo process exists at all - without one there is nothing
  # to wait for). A permanent failure is logged once, without any detail.
  defp load_db_rows(attempts_left) do
    case Db.load_snapshot(false) do
      {:ok, _rows} = ok ->
        ok

      {:error, :unavailable} = error ->
        if attempts_left > 1 and Process.whereis(Nebu.Repo) != nil do
          Process.sleep(@db_retry_ms)
          load_db_rows(attempts_left - 1)
        else
          Logger.warning("Nebu.Secrets.Boot: skipping the ENV/DB conflict audit (secrets store unavailable)")
          error
        end
    end
  end

  # ── posture ───────────────────────────────────────────────────────────────

  defp check_posture! do
    case Config.posture_kind() do
      :invalid ->
        raise "invalid NEBU_DEPLOYMENT_POSTURE: expected \"compliance\" or \"normal\" (case-insensitive) or unset"

      :normal ->
        :ok

      :compliance ->
        if Config.allow_read?() do
          raise "SECRETS_ALLOW_READ=true is not permitted in the compliance posture " <>
                  "(NEBU_DEPLOYMENT_POSTURE is \"compliance\" or unset); " <>
                  "set NEBU_DEPLOYMENT_POSTURE=normal explicitly or unset SECRETS_ALLOW_READ"
        end

        :ok
    end
  end

  # ── ENV scan ──────────────────────────────────────────────────────────────

  defp warn_unmapped_variables do
    %{unmapped: unmapped} = Env.scan(Env.env_map())

    Enum.each(unmapped, fn var ->
      Logger.warning("Nebu.Secrets.Boot: ignoring SECRETS_VAL_* variable that maps to no registered secret variable=#{var}")
    end)
  end
end
