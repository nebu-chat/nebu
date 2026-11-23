defmodule Nebu.Secrets.BootConflictOnceTest do
  @moduledoc """
  RED-phase regression tests for item 4(a) of the bug run `secrets-followups-hardening`
  (epic `secrets-module`, follow-up "LOW 3" of `secret-fingerprint-hmac`).

  After a key was removed from the keyring (compromise procedure) the stored fingerprint of an
  active DB version no longer matches any keyring key, so `Nebu.Secrets.Boot.audit_conflicts/0`
  wrote one `secret_env_conflict` audit row per affected secret on EVERY boot while that DB version
  stayed active. Required (4a, no schema change): write the conflict audit row only ONCE per
  `(secret name, db version, env fingerprint)`; the existing `audit_log` rows (`action`,
  `target_id` = name, `metadata` = `%{name, env_fingerprint, db_version, db_fingerprint}`) are the
  memory, so the condition can be checked without a migration.

  A "boot" is one call of `Boot.audit_conflicts/0` (what the supervised task runs). The behaviour
  of a REAL conflict on the FIRST boot (exactly one audit row with the documented metadata) is
  unchanged and pinned again here.

  Needs a live PostgreSQL (migrated): run with `--include integration`.
  """

  use ExUnit.Case, async: false

  @moduletag :integration

  import ExUnit.CaptureLog
  import Nebu.Secrets.TestSupport

  alias Nebu.Secrets
  alias Nebu.Secrets.Boot

  @root_a "boot-conflict-once-root-A-0123456789abcdef-synthetic"
  @root_b "boot-conflict-once-root-B-fedcba9876543210-synthetic"

  @name "test.alpha.hyphen-key"
  @env_var "SECRETS_VAL_TEST_ALPHA_HYPHEN_KEY"

  setup do
    # isolate!/0 MUST run first (it snapshots the Application env it later restores)
    isolate!()
    no_root_secret!()
    keyring!(@root_a)
    ensure_repo!()
    config!(stores: [db_store()])
    :ok
  end

  defp keyring!(current) do
    Application.put_env(:nebu_http, :admin_secret_at_rest, current)
    System.delete_env("NEBU_INTERNAL_SECRET_PREVIOUS")
    :ok
  end

  # audit rows of `action` for `name` that appeared while `fun` ran (the audit table is append-only and shared)
  defp new_rows(action, name, fun) do
    before = length(audit_db_rows(action, name))
    result = fun.()
    {result, Enum.drop(audit_db_rows(action, name), before)}
  end

  # one boot with `env_value` configured (ENV wins, DB is read by the boot task): the NEW conflict rows
  defp boot(env_value) do
    config!([])
    set_env!(%{@env_var => env_value})
    {_, rows} = new_rows("secret_env_conflict", @name, fn -> Boot.audit_conflicts() end)
    rows
  end

  # a DB write needs the DB-only chain (ENV would be authoritative)
  defp put!(value) do
    config!(stores: [db_store()])
    set_env!(%{})
    {:ok, %{version: version}} = Secrets.put(@name, value, admin_actor())
    version
  end

  describe "item 4(a): one conflict row per (secret, db version, env fingerprint)" do
    @tag ac: "bug-secrets-followups-hardening-4"
    test "a REAL conflict still writes exactly one row on the first boot, with the documented metadata" do
      db_value = "once-db-" <> unique_value("db")
      env_value = "once-env-" <> unique_value("env")
      v = put!(db_value)

      assert [row] = boot(env_value)

      assert row.actor_user_id == "system:secrets"
      assert row.target_id == @name

      assert row.metadata == %{
               "name" => @name,
               "env_fingerprint" => Secrets.fingerprint(env_value),
               "db_version" => v,
               "db_fingerprint" => Secrets.fingerprint(db_value)
             }
    end

    @tag ac: "bug-secrets-followups-hardening-4"
    test "booting again with the same conflict writes NO further row" do
      put!("once-db-" <> unique_value("db"))
      env_value = "once-env-" <> unique_value("env")

      assert [_first] = boot(env_value)

      assert boot(env_value) == []
      assert boot(env_value) == []
    end

    @tag ac: "bug-secrets-followups-hardening-4"
    test "after a key was REMOVED from the keyring the conflict is audited once, not on every boot" do
      value = "once-removed-" <> unique_value("rm")
      v = put!(value)

      # compromise procedure: the old root secret leaves the keyring, the stored fingerprint matches no key
      keyring!(@root_b)

      assert [row] = boot(value)
      assert row.metadata["db_version"] == v
      assert row.metadata["env_fingerprint"] == Secrets.fingerprint(value)

      assert boot(value) == []
      assert boot(value) == []
    end

    @tag ac: "bug-secrets-followups-hardening-4"
    test "a different ENV value is a new conflict and is audited once more" do
      put!("once-db-" <> unique_value("db"))
      env_one = "once-env-one-" <> unique_value("e1")
      env_two = "once-env-two-" <> unique_value("e2")

      assert [_] = boot(env_one)
      assert boot(env_one) == []

      assert [row] = boot(env_two)
      assert row.metadata["env_fingerprint"] == Secrets.fingerprint(env_two)
      assert boot(env_two) == []
    end

    @tag ac: "bug-secrets-followups-hardening-4"
    test "a NEW DB version that still differs from ENV is a new conflict and is audited once more" do
      put!("once-db-v1-" <> unique_value("db1"))
      env_value = "once-env-" <> unique_value("env")

      assert [first] = boot(env_value)
      assert boot(env_value) == []

      v2 = put!("once-db-v2-" <> unique_value("db2"))

      assert [second] = boot(env_value)
      assert second.metadata["db_version"] == v2
      refute second.metadata["db_version"] == first.metadata["db_version"]
      assert boot(env_value) == []
    end

    @tag ac: "bug-secrets-followups-hardening-4"
    test "removing the ENV variable and setting it again later does not re-audit the same pair" do
      put!("once-db-" <> unique_value("db"))
      env_value = "once-env-" <> unique_value("env")

      assert [_] = boot(env_value)

      # boot without the variable: nothing to compare, no row
      config!([])
      set_env!(%{})
      {_, rows} = new_rows("secret_env_conflict", @name, fn -> Boot.audit_conflicts() end)
      assert rows == []

      assert boot(env_value) == []
    end

    @tag ac: "bug-secrets-followups-hardening-4"
    test "no conflict still writes nothing (identical value, normal case)" do
      value = "once-same-" <> unique_value("same")
      put!(value)

      assert boot(value) == []
      assert boot(value) == []
    end

    @tag ac: "bug-secrets-followups-hardening-4"
    test "the dedup memory carries no value: the audit rows hold fingerprints only" do
      db_value = "once-leak-db-" <> unique_value("db")
      env_value = "once-leak-env-" <> unique_value("env")
      put!(db_value)

      [first] = boot(env_value)
      assert boot(env_value) == []

      refute contains?(first, db_value)
      refute contains?(first, env_value)
      refute contains?(audit_db_rows("secret_env_conflict", @name), db_value)
      refute contains?(audit_db_rows("secret_env_conflict", @name), env_value)
    end

    @tag ac: "bug-secrets-followups-hardening-3"
    test "no keyring at all: an ENV value next to a DB version compares nothing, writes no row and logs no failure" do
      put!("once-nokey-db-" <> unique_value("db"))
      env_value = "once-nokey-env-" <> unique_value("env")

      # the keyring disappears after the DB version was written: the ENV fingerprint is absent (nil)
      no_root_secret!()

      log =
        capture_log(fn ->
          config!([])
          set_env!(%{@env_var => env_value})
          {result, rows} = new_rows("secret_env_conflict", @name, fn -> Boot.audit_conflicts() end)
          send(self(), {:outcome, result, rows})
        end)

      assert_received {:outcome, :ok, []}
      refute log =~ "conflict audit failed"
      refute log =~ env_value
    end
  end
end
