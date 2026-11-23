defmodule Nebu.Secrets.StorageCredentialsMigrationTest do
  @moduledoc """
  ATDD (integration, needs `make test-integration` with PostgreSQL) for story
  `secrets-module/media-storage-consumes-secrets`, AC5 (the one-shot migration of the DB-stored storage credentials).

  ## Function pinned here (invented, the dev uses exactly this)

      Nebu.Secrets.Migration.StorageCredentials.run() :: :ok

  Reads `access_key_encrypted` / `secret_key_encrypted` of the `media_storage_config` row, decrypts them with the at-rest key
  (`Nebu.Web.SecretBox.decrypt/1`) and stores each as version 1 of `media.storage.access_key_id` /
  `media.storage.secret_access_key` through `Nebu.Secrets.put/3` (re-encrypted under SecretBox v2 with the Secrets AAD), actor
  `"system:secrets_migration"`; that gives the audit row (`secret_put`, name + version + fingerprint) per copied secret.
  It runs as a supervised `restart: :temporary` Task child right after `Nebu.Repo` in `Nebu.Application`, on every boot
  (see `StorageCredentialsWiringTest`; NOT in `Nebu.Release.migrate/0`, which starts no Repo). Always returns `:ok`, never
  raises, never aborts the boot; its bounded DB retries are the `:nebu` app env `:secrets_migration_db_attempts` /
  `:secrets_migration_db_retry_ms` (set to 1 / 0 by the failure tests).

    * idempotent: a secret that already has ANY version (a migrated one, one set in the UI, a revoked one) is not touched;
      a second run is a no-op;
    * ENV stays authoritative: when ENV provides the secret nothing is copied for it (the DB value stays unmigrated);
    * a value that cannot be decrypted is skipped with a log line that names the secret and the reason, never a value;
      the other secret is still migrated;
    * the old columns stay (marked deprecated by a column comment) but each imported credential's column is set to NULL
      in the same transaction after the import was verified (bug run `secrets-storage-boot-hardening`, item 4).

  Every test runs INSIDE a transaction that is rolled back (the shared singleton row, the secrets tables and `audit_log` are
  never left changed; nothing can be deleted from the append-only tables otherwise). The tests need a database in which no
  version of `media.storage.*` exists (the precondition is checked, never repaired by deleting).
  """
  use ExUnit.Case, async: false

  @moduletag :integration

  import ExUnit.CaptureLog

  Code.require_file("../media/storage_admin_target_support.exs", __DIR__)
  Code.require_file("../media/storage_secrets_support.exs", __DIR__)

  alias Nebu.Media.StorageAdminTargetSupport, as: T
  alias Nebu.Media.StorageSecretsSupport, as: SS
  alias Nebu.Secrets
  alias Nebu.Secrets.Migration.StorageCredentials
  alias Nebu.Secrets.TestSupport, as: S
  alias Nebu.Web.SecretBox

  @akid_plain "LEGACYAKIDCANARY1301"
  @secret_plain "legacy-secret-canary-1301"
  @actor "system:secrets_migration"

  setup do
    S.ensure_repo!()
    SS.isolate!()
    S.config!(stores: [S.env_store(), S.db_store()])

    %{rows: [[existing]]} = S.sql!("SELECT count(*) FROM secret_versions WHERE name = ANY($1)", [SS.names()])

    if existing > 0 do
      flunk(
        "stale DB volume: recreate the compose project (docker compose down -v) - this test needs a database " <>
          "without media.storage.* secret versions (append-only table, #{existing} found)"
      )
    end

    :ok
  end

  # Runs `fun` inside a transaction that is always rolled back; a failure inside propagates.
  defp in_rollback(fun) when is_function(fun, 0) do
    assert {:error, :rolled_back_by_test} =
             Nebu.Repo.transaction(fn ->
               fun.()
               Nebu.Repo.rollback(:rolled_back_by_test)
             end)

    # the Secrets cache may have snapshotted uncommitted rows
    S.reset_cache!()
    :ok
  end

  defp seed!(access_ciphertext, secret_ciphertext) do
    S.sql!(
      """
      INSERT INTO media_storage_config (id, access_key_encrypted, secret_key_encrypted, set_at)
      VALUES (1, $1, $2, $3)
      ON CONFLICT (id) DO UPDATE
        SET access_key_encrypted = EXCLUDED.access_key_encrypted, secret_key_encrypted = EXCLUDED.secret_key_encrypted
      """,
      [access_ciphertext, secret_ciphertext, System.system_time(:millisecond)]
    )
  end

  defp seed_plain!(akid, secret) do
    seed!(akid && SecretBox.encrypt(akid), secret && SecretBox.encrypt(secret))
  end

  defp versions(name), do: S.versions(name)
  defp migration_audit_rows(name), do: Enum.filter(S.audit_db_rows("secret_put", name), &(&1.actor_user_id == @actor))

  defp plaintext_of(name) do
    assert {:ok, secret} = Secrets.fetch(name)
    Nebu.Secrets.Secret.expose(secret)
  end

  describe "AC5: copy" do
    @tag ac: "ac5-copies-the-stored-credentials-as-version-1"
    test "both stored credentials become version 1 of the two secrets, re-encrypted under the Secrets AAD" do
      in_rollback(fn ->
        seed_plain!(@akid_plain, @secret_plain)

        assert :ok = StorageCredentials.run()

        for {name, plain} <- [{SS.akid_name(), @akid_plain}, {SS.secret_name(), @secret_plain}] do
          assert [%{version: 1} = row] = versions(name)
          assert row.created_by == @actor
          assert row.fingerprint == S.fingerprint(plain)
          assert row.revoked_at == nil
          assert S.active_version(name) == 1

          assert {:ok, ^plain} = SecretBox.decrypt(row.ciphertext, aad: Secrets.aad(name, 1))
          assert {:error, _} = SecretBox.decrypt(row.ciphertext), "the blob is bound to its (name, version) by the AAD"
          refute row.ciphertext =~ plain

          assert plaintext_of(name) == plain
          assert %{source: :db, version: 1} = Secrets.status(name)
        end
      end)
    end

    @tag ac: "ac5-copies-the-stored-credentials-as-version-1"
    test "the old columns are nulled after the verified import (bug run secrets-storage-boot-hardening, item 4)" do
      in_rollback(fn ->
        seed_plain!(@akid_plain, @secret_plain)
        %{rows: [[access_before, secret_before]]} = S.sql!("SELECT access_key_encrypted, secret_key_encrypted FROM media_storage_config WHERE id = 1")
        assert is_binary(access_before) and is_binary(secret_before)

        assert :ok = StorageCredentials.run()

        %{rows: [[access_after, secret_after]]} = S.sql!("SELECT access_key_encrypted, secret_key_encrypted FROM media_storage_config WHERE id = 1")
        assert {access_after, secret_after} == {nil, nil}

        for {name, plain} <- [{SS.akid_name(), @akid_plain}, {SS.secret_name(), @secret_plain}] do
          assert plaintext_of(name) == plain
        end
      end)
    end

    @tag ac: "ac5-audit-row-per-copied-secret"
    test "one audit row per copied secret: actor system:secrets_migration, name + version + fingerprint, never a value" do
      in_rollback(fn ->
        seed_plain!(@akid_plain, @secret_plain)
        before = Map.new(SS.names(), &{&1, length(migration_audit_rows(&1))})

        assert :ok = StorageCredentials.run()

        for {name, plain} <- [{SS.akid_name(), @akid_plain}, {SS.secret_name(), @secret_plain}] do
          rows = Enum.drop(migration_audit_rows(name), before[name])
          assert [row] = rows, "exactly one audit row for #{name}"
          assert row.target_type == "secret"
          assert row.target_id == name
          assert row.actor_user_id == @actor
          assert row.metadata["version"] == 1
          assert row.metadata["fingerprint"] == S.fingerprint(plain)
          assert row.metadata["name"] == name

          blob = Jason.encode!(row.metadata)
          refute blob =~ plain
          refute blob =~ Base.encode64(plain)
        end
      end)
    end
  end

  describe "AC5: idempotency" do
    @tag ac: "ac5-rerun-is-a-no-op"
    test "a second run changes nothing: still exactly version 1 and one audit row per secret" do
      in_rollback(fn ->
        seed_plain!(@akid_plain, @secret_plain)
        assert :ok = StorageCredentials.run()
        ledger = Map.new(SS.names(), &{&1, Enum.map(versions(&1), fn v -> {v.version, v.ciphertext} end)})
        audit = Map.new(SS.names(), &{&1, length(migration_audit_rows(&1))})

        assert :ok = StorageCredentials.run()
        assert :ok = StorageCredentials.run()

        for name <- SS.names() do
          assert Enum.map(versions(name), fn v -> {v.version, v.ciphertext} end) == ledger[name]
          assert length(migration_audit_rows(name)) == audit[name]
        end
      end)
    end

    @tag ac: "ac5-existing-version-is-never-overwritten"
    test "a secret that already has a version (set in the UI) keeps it; the other one is still migrated" do
      in_rollback(fn ->
        seed_plain!(@akid_plain, @secret_plain)
        S.config!(stores: [S.db_store()])
        assert {:ok, %{version: 1}} = Secrets.put(SS.akid_name(), "ui-value-canary-1302", S.admin_actor())

        assert :ok = StorageCredentials.run()

        assert [%{version: 1, created_by: created_by}] = versions(SS.akid_name())
        assert created_by == S.admin_actor()
        assert plaintext_of(SS.akid_name()) == "ui-value-canary-1302"

        assert [%{version: 1, created_by: @actor}] = versions(SS.secret_name())
        assert plaintext_of(SS.secret_name()) == @secret_plain
      end)
    end

    @tag ac: "ac5-existing-version-is-never-overwritten"
    test "a secret whose only version was revoked is not migrated again" do
      in_rollback(fn ->
        seed_plain!(@akid_plain, @secret_plain)
        S.config!(stores: [S.db_store()])
        assert {:ok, %{version: 1}} = Secrets.put(SS.akid_name(), "ui-value-canary-1303", S.admin_actor())
        assert {:ok, %{version: 2}} = Secrets.put(SS.akid_name(), "ui-value-canary-1304", S.admin_actor())
        assert {:ok, _} = Secrets.revoke(SS.akid_name(), 2, S.admin_actor())

        assert :ok = StorageCredentials.run()

        assert Enum.map(versions(SS.akid_name()), & &1.version) == [1, 2]
      end)
    end

    @tag ac: "ac5-no-legacy-credentials-is-a-no-op"
    test "NULL columns: nothing is copied, no version, no audit row" do
      in_rollback(fn ->
        seed!(nil, nil)

        assert :ok = StorageCredentials.run()

        for name <- SS.names() do
          assert versions(name) == []
          assert migration_audit_rows(name) == []
        end
      end)
    end

    @tag ac: "ac5-no-legacy-credentials-is-a-no-op"
    test "only the secret key stored: only that secret is migrated" do
      in_rollback(fn ->
        seed_plain!(nil, @secret_plain)

        assert :ok = StorageCredentials.run()

        assert versions(SS.akid_name()) == []
        assert [%{version: 1}] = versions(SS.secret_name())
      end)
    end
  end

  describe "AC5: ENV stays authoritative" do
    @tag ac: "ac5-env-wins-nothing-is-copied"
    test "a secret that ENV provides is not copied; the one without an ENV value is" do
      in_rollback(fn ->
        seed_plain!(@akid_plain, @secret_plain)
        S.set_env!(SS.secrets_env(%{akid: "ENVAKIDCANARY1305"}))
        before = length(migration_audit_rows(SS.akid_name()))

        assert :ok = StorageCredentials.run()

        assert versions(SS.akid_name()) == []
        assert length(migration_audit_rows(SS.akid_name())) == before
        assert plaintext_of(SS.akid_name()) == "ENVAKIDCANARY1305"

        assert [%{version: 1}] = versions(SS.secret_name())
      end)
    end

    @tag ac: "ac5-env-wins-nothing-is-copied"
    test "ENV provides both: no version, no audit row at all" do
      in_rollback(fn ->
        seed_plain!(@akid_plain, @secret_plain)
        S.set_env!(SS.secrets_env(%{akid: "ENVAKIDCANARY1306", secret: "env-secret-canary-1306"}))

        assert :ok = StorageCredentials.run()

        for name <- SS.names() do
          assert versions(name) == []
          assert migration_audit_rows(name) == []
        end
      end)
    end
  end

  describe "AC9: the import never runs once the target has been changed" do
    @tag ac: "ac9-late-import-is-refused"
    test "ENV set -> run (skipped) -> target change recorded -> ENV removed -> run: nothing is imported" do
      in_rollback(fn ->
        seed_plain!(@akid_plain, @secret_plain)
        S.set_env!(SS.secrets_env(%{akid: "ENVAKIDCANARY1308", secret: "env-secret-canary-1308"}))

        log = capture_log([level: :debug], fn -> send(self(), {:result, StorageCredentials.run()}) end)
        assert_received {:result, :ok}
        assert log =~ "provided_by_environment"

        for name <- SS.names(), do: assert(versions(name) == [])

        # an admin changes the target; the legacy columns (saved for the OLD target) now predate that change
        S.sql!("UPDATE media_storage_config SET endpoint = $1, target_changed_at = now() WHERE id = 1", ["other.example.test:9000"])
        S.set_env!(%{})

        log = capture_log([level: :debug], fn -> send(self(), {:result, StorageCredentials.run()}) end)
        assert_received {:result, :ok}
        assert log =~ "storage_target_changed"

        for name <- SS.names() do
          assert versions(name) == [], "#{name}: a stale credential must never be imported late"
          assert migration_audit_rows(name) == []
          assert Secrets.status(name).source == :unset
        end
      end)
    end

    @tag ac: "ac9-late-import-is-refused"
    test "target_changed_at NULL: the import still copies both credentials (the legacy columns belong to the current target)" do
      in_rollback(fn ->
        seed_plain!(@akid_plain, @secret_plain)
        %{rows: [[nil]]} = S.sql!("SELECT target_changed_at FROM media_storage_config WHERE id = 1")

        assert :ok = StorageCredentials.run()

        for name <- SS.names(), do: assert([%{version: 1, created_by: @actor}] = versions(name))
      end)
    end
  end

  describe "two nodes booting together: the advisory lock" do
    @tag ac: "ac5-concurrent-boot-lock"
    test "a node that does not get the lock skips with one info line and imports nothing; once it is free the import runs" do
      in_rollback(fn ->
        seed_plain!(@akid_plain, @secret_plain)
        parent = self()

        # a second connection (another process = another pool connection) plays the node that holds the lock
        holder =
          Task.async(fn ->
            Nebu.Repo.transaction(fn ->
              S.sql!("SELECT pg_advisory_xact_lock(hashtext($1))", [StorageCredentials.lock_name()])
              send(parent, :lock_held)

              receive do
                :release -> :ok
              end
            end)
          end)

        assert_receive :lock_held, 5_000

        log = capture_log([level: :debug], fn -> send(self(), {:result, StorageCredentials.run()}) end)
        assert_received {:result, :ok}
        assert log =~ "another node is running the storage credential import"

        for name <- SS.names() do
          assert versions(name) == []
          assert migration_audit_rows(name) == []
        end

        send(holder.pid, :release)
        assert {:ok, :ok} = Task.await(holder, 5_000)

        assert :ok = StorageCredentials.run()
        for name <- SS.names(), do: assert([%{version: 1}] = versions(name))
      end)
    end
  end

  describe "AC5: a value that cannot be decrypted" do
    @tag ac: "ac5-undecryptable-is-skipped-and-logged"
    test "it is skipped with a log line that names the secret and the reason, never a value; the release is not aborted" do
      in_rollback(fn ->
        seed!(T.corrupt_ciphertext(), SecretBox.encrypt(@secret_plain))
        level = Logger.level()
        Logger.configure(level: :debug)
        on_exit(fn -> Logger.configure(level: level) end)

        log = capture_log([level: :debug], fn -> send(self(), {:result, StorageCredentials.run()}) end)

        assert_received {:result, :ok}
        assert versions(SS.akid_name()) == []
        assert [%{version: 1}] = versions(SS.secret_name())

        assert log =~ SS.akid_name(), "the log line names the secret"
        assert log =~ ~r/decrypt|undecrypt|unreadable/i, "the log line gives the reason"
        refute log =~ T.corrupt_ciphertext(), "no ciphertext in the log"
        refute log =~ @secret_plain, "no value in the log"
        refute log =~ Base.encode64(@secret_plain)
      end)
    end

    @tag ac: "ac5-undecryptable-is-skipped-and-logged"
    test "credentials stored under another at-rest key are skipped the same way (key rotated without the old key)" do
      in_rollback(fn ->
        T.put_env_scoped(:nebu_http, :admin_secret_at_rest, "an-older-at-rest-secret-for-the-rotation-test-1307")
        seed_plain!(@akid_plain, @secret_plain)
        T.put_env_scoped(:nebu_http, :admin_secret_at_rest, S.root_secret())

        log = capture_log([level: :debug], fn -> send(self(), {:result, StorageCredentials.run()}) end)

        assert_received {:result, :ok}

        for name <- SS.names() do
          assert versions(name) == []
          assert log =~ name
        end

        refute log =~ @akid_plain
        refute log =~ @secret_plain
      end)
    end
  end

  describe "AC5: the import never aborts the boot" do
    setup do
      T.put_env_scoped(:nebu, :secrets_migration_db_attempts, 1)
      T.put_env_scoped(:nebu, :secrets_migration_db_retry_ms, 0)
      level = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: level) end)
      :ok
    end

    @tag ac: "ac5-db-unreachable-is-a-warning"
    test "a database that cannot be queried (aborted transaction): :ok, nothing raised, ONE warning naming the migration, no value" do
      in_rollback(fn ->
        seed_plain!(@akid_plain, @secret_plain)
        # a real database error: every following statement of this transaction fails with in_failed_sql_transaction
        assert {:error, _} = Ecto.Adapters.SQL.query(Nebu.Repo, "SELECT 1/0", [])

        log = capture_log([level: :debug], fn -> send(self(), {:result, StorageCredentials.run()}) end)

        assert_received {:result, :ok}
        warnings = Regex.scan(~r/\[warning\][^\n]*/, log)
        assert length(warnings) == 1, "exactly one warning line, got: #{log}"
        assert hd(hd(warnings)) =~ "Nebu.Secrets.Migration.StorageCredentials"
        assert hd(hd(warnings)) =~ ~r/unavailable|unreachable|skipp/i
        refute log =~ @akid_plain
        refute log =~ @secret_plain
        refute log =~ Base.encode64(@secret_plain)
      end)
    end

    @tag ac: "ac5-put-failure-is-logged-not-raised"
    test "no root secret at boot: :ok, nothing raised, nothing copied, no value or ciphertext in the log" do
      in_rollback(fn ->
        seed_plain!(@akid_plain, @secret_plain)
        %{rows: [[access_ct]]} = S.sql!("SELECT access_key_encrypted FROM media_storage_config WHERE id = 1")
        S.no_root_secret!()

        log = capture_log([level: :debug], fn -> send(self(), {:result, StorageCredentials.run()}) end)

        assert_received {:result, :ok}

        for name <- SS.names() do
          assert versions(name) == []
          assert migration_audit_rows(name) == []
        end

        assert log =~ ~r/media\.storage|StorageCredentials/, "the log line names the secret or the migration"
        refute log =~ @akid_plain
        refute log =~ @secret_plain
        refute log =~ access_ct
      end)
    end

    @tag ac: "ac5-put-failure-is-logged-not-raised"
    test "Secrets.put/3 refuses the value (too large): :ok, that secret is skipped with a line naming it and the reason, no value" do
      in_rollback(fn ->
        huge = String.duplicate("x", 200_000)
        seed_plain!(huge, @secret_plain)

        log = capture_log([level: :debug], fn -> send(self(), {:result, StorageCredentials.run()}) end)

        assert_received {:result, :ok}
        assert versions(SS.akid_name()) == []
        assert [%{version: 1}] = versions(SS.secret_name()), "the other secret is still migrated"
        assert log =~ SS.akid_name()
        assert log =~ ~r/too_large|too large|refused|rejected|failed/i
        refute log =~ String.slice(huge, 0, 64)
        refute log =~ @secret_plain
      end)
    end
  end

  describe "AC5: the old columns are marked deprecated" do
    @tag ac: "ac5-columns-kept-and-marked-deprecated"
    test "both columns still exist and carry a column comment that says deprecated" do
      for column <- ["access_key_encrypted", "secret_key_encrypted"] do
        %{rows: rows} =
          S.sql!(
            """
            SELECT col_description('media_storage_config'::regclass, a.attnum)
            FROM pg_attribute a
            WHERE a.attrelid = 'media_storage_config'::regclass AND a.attname = $1 AND NOT a.attisdropped
            """,
            [column]
          )

        assert [[comment]] = rows, "#{column} must still exist"
        assert is_binary(comment) and comment =~ ~r/deprecated/i, "#{column} needs a COMMENT saying deprecated"
      end
    end
  end
end
