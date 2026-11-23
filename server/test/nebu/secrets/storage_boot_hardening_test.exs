defmodule Nebu.Secrets.StorageBootHardeningTest do
  @moduledoc """
  Regression tests of the bug run `secrets-storage-boot-hardening` (epic `secrets-module`),
  one `@tag ac: "item-N"` per numbered item of the bug brief.

    * item 1 - `Boot.audit_conflicts/0` logs ONE value-free warning per boot when the keyring was removed while
      `secret_versions` rows exist (the ENV fingerprint is nil, the conflict check itself stays skipped).
    * item 2 - the conflict dedup lookup is scoped to the Boot actor (`system:secrets`) and the audit target type
      (`secret`): a foreign row with the same metadata no longer suppresses the conflict row.
    * item 3 - `StorageConfig.upsert/2` decides "the target changed" IN SQL (against the stored row of the same
      statement/transaction), not from an earlier unlocked read; the legacy import reads the row `FOR SHARE`.
    * item 4 - after a successful, verified import the v1 `media_storage_config.access_key_encrypted` /
      `secret_key_encrypted` copies are set to NULL in the same transaction. Both columns are nullable TEXT
      (migration 000024, no NOT NULL): NO migration is needed.

  Needs a live PostgreSQL (migrated): run with `--include integration`.

  Isolation: the item 3 / item 4 tests run inside `StorageSecretsSupport.in_rollback/1` (no `media.storage.*` secret
  version, no `media_storage_config` change is ever committed; the precondition "no media.storage.* version exists" is
  checked, never repaired). The item 1 / item 2 tests use the `test.alpha.hyphen-key` secret like
  `boot_conflict_once_test.exs`.

  ## What is NOT deterministic (item 3)

  Two really concurrent transactions cannot be driven here without committing the shared singleton row (and, for the
  import, without a committed `media.storage.*` version in the append-only table). The race is therefore tested
  through its cause: the application-side read that decides the target change is made STALE on purpose (loader seam
  returns an older row than the database holds) and the SQL decision must still be right. The `FOR SHARE` of the import
  is pinned by a source scan of the SQL text.
  """

  use ExUnit.Case, async: false

  @moduletag :integration

  import ExUnit.CaptureLog

  Code.require_file("../media/storage_admin_target_support.exs", __DIR__)
  Code.require_file("../media/storage_secrets_support.exs", __DIR__)

  alias Nebu.Media.StorageAdminTargetSupport, as: T
  alias Nebu.Media.StorageConfig
  alias Nebu.Media.StorageSecretsSupport, as: SS
  alias Nebu.Secrets
  alias Nebu.Secrets.Boot
  alias Nebu.Secrets.Migration.StorageCredentials
  alias Nebu.Secrets.TestSupport, as: S
  alias Nebu.Web.SecretBox

  @root_a "storage-boot-hardening-root-A-0123456789abcdef-synthetic"

  @name "test.alpha.hyphen-key"
  @env_var "SECRETS_VAL_TEST_ALPHA_HYPHEN_KEY"

  # the keyring warning of item 1: logged by Boot, mentions the keyring / root secret
  @keyring_warning ~r/Nebu\.Secrets\.Boot:[^\n]*(keyring|root secret)/i

  # ── shared boot helpers (copied from boot_conflict_once_test.exs) ───────────

  defp boot_setup do
    # isolate!/0 MUST run first (it snapshots the Application env it later restores)
    S.isolate!()
    S.no_root_secret!()
    keyring!(@root_a)
    S.ensure_repo!()
    S.config!(stores: [S.db_store()])
    :ok
  end

  defp keyring!(current) do
    Application.put_env(:nebu_http, :admin_secret_at_rest, current)
    System.delete_env("NEBU_INTERNAL_SECRET_PREVIOUS")
    :ok
  end

  # audit rows of `action` for `name` that appeared while `fun` ran (the audit table is append-only and shared)
  defp new_rows(action, name, fun) do
    before = length(S.audit_db_rows(action, name))
    result = fun.()
    {result, Enum.drop(S.audit_db_rows(action, name), before)}
  end

  # one boot with `env_value` configured: the NEW conflict rows
  defp boot(env_value) do
    S.config!([])
    S.set_env!(%{@env_var => env_value})
    {_, rows} = new_rows("secret_env_conflict", @name, fn -> Boot.audit_conflicts() end)
    rows
  end

  # a DB write needs the DB-only chain (ENV would be authoritative)
  defp put!(value) do
    S.config!(stores: [S.db_store()])
    S.set_env!(%{})
    {:ok, %{version: version}} = Secrets.put(@name, value, S.admin_actor())
    version
  end

  # one boot, log captured; returns `{log, new_conflict_rows}`
  defp boot_logged(env) do
    log =
      capture_log(fn ->
        S.config!([])
        S.set_env!(env)
        {result, rows} = new_rows("secret_env_conflict", @name, fn -> Boot.audit_conflicts() end)
        send(self(), {:outcome, result, rows})
      end)

    assert_received {:outcome, :ok, rows}
    {log, rows}
  end

  defp warning_count(log), do: @keyring_warning |> Regex.scan(log) |> length()

  defp all_secret_names do
    %{rows: rows} = S.sql!("SELECT DISTINCT name FROM secret_versions")
    Enum.map(rows, fn [name] -> name end)
  end

  # ── item 1 ──────────────────────────────────────────────────────────────────

  describe "item 1: keyring removed while DB versions exist" do
    setup do
      boot_setup()
    end

    @tag ac: "item-1"
    test "no root secret + ENV value + a DB version: ONE value-free warning, the check stays skipped" do
      db_value = "hardening-db-" <> S.unique_value("db")
      env_value = "hardening-env-" <> S.unique_value("env")
      put!(db_value)
      db_fingerprint = S.fingerprint(db_value)

      # the keyring disappears after the DB version was written: the ENV fingerprint is absent (nil)
      S.no_root_secret!()

      {log, rows} = boot_logged(%{@env_var => env_value})

      assert warning_count(log) == 1, "exactly one keyring warning per boot, got log: #{inspect(log)}"
      assert log =~ ~r/\[warning\][^\n]*Nebu\.Secrets\.Boot[^\n]*(keyring|root secret)/i,
             "the keyring line must be logged at warning level, got log: #{inspect(log)}"
      assert rows == [], "the conflict check itself stays skipped: no row"
      refute log =~ "conflict audit failed"

      refute log =~ env_value
      refute log =~ db_value
      refute log =~ db_fingerprint
      refute log =~ Base.encode64(env_value)

      for name <- all_secret_names() do
        refute log =~ name, "the warning must not name a secret (count only), but it names #{name}"
      end
    end

    @tag ac: "item-1"
    test "the warning is logged once PER BOOT (two boots, two warnings, never two in one boot)" do
      put!("hardening-db-" <> S.unique_value("db"))
      S.no_root_secret!()

      {first, _} = boot_logged(%{})
      {second, _} = boot_logged(%{})

      assert warning_count(first) == 1
      assert warning_count(second) == 1
    end

    @tag ac: "item-1"
    test "no ENV variable at all: the removed keyring next to existing DB versions is still warned about once" do
      put!("hardening-db-" <> S.unique_value("db"))
      S.no_root_secret!()

      {log, rows} = boot_logged(%{})

      assert warning_count(log) == 1
      assert rows == []
    end

    @tag ac: "item-1"
    test "with a keyring configured there is no keyring warning (normal boots stay quiet)" do
      value = "hardening-same-" <> S.unique_value("same")
      put!(value)

      {log, rows} = boot_logged(%{@env_var => value})

      assert warning_count(log) == 0
      assert rows == []
    end
  end

  # ── item 2 ──────────────────────────────────────────────────────────────────

  describe "item 2: the conflict dedup lookup is scoped to the Boot actor and the target type" do
    setup do
      boot_setup()
    end

    defp conflict_metadata(v, db_value, env_value) do
      %{name: @name, env_fingerprint: Secrets.fingerprint(env_value), db_version: v, db_fingerprint: Secrets.fingerprint(db_value)}
    end

    @tag ac: "item-2"
    test "a row of a FOREIGN actor with the same metadata does not suppress the conflict row" do
      db_value = "hardening-db-" <> S.unique_value("db")
      env_value = "hardening-env-" <> S.unique_value("env")
      v = put!(db_value)

      assert :ok = Secrets.audit("@someone-else:test.local", "secret_env_conflict", @name, conflict_metadata(v, db_value, env_value), "success")

      assert [row] = boot(env_value)
      assert row.actor_user_id == "system:secrets"
      assert row.metadata["db_version"] == v
      assert row.metadata["env_fingerprint"] == Secrets.fingerprint(env_value)

      # and the Boot row is now the memory: no further row
      assert boot(env_value) == []
    end

    @tag ac: "item-2"
    test "a row of the Boot actor with the same metadata but ANOTHER target type does not suppress the conflict row" do
      db_value = "hardening-db-" <> S.unique_value("db")
      env_value = "hardening-env-" <> S.unique_value("env")
      v = put!(db_value)

      S.sql!(
        """
        INSERT INTO audit_log (actor_user_id, action, target_type, target_id, metadata, outcome)
        VALUES ('system:secrets', 'secret_env_conflict', 'not-a-secret', $1, $2, 'success')
        """,
        [@name, conflict_metadata(v, db_value, env_value)]
      )

      assert [row] = boot(env_value)
      assert row.actor_user_id == "system:secrets"
      assert row.target_type == "secret"

      assert boot(env_value) == []
    end

    @tag ac: "item-2"
    test "the genuine Boot row (actor system:secrets, target type secret) still suppresses a repeat" do
      db_value = "hardening-db-" <> S.unique_value("db")
      env_value = "hardening-env-" <> S.unique_value("env")
      put!(db_value)

      assert [row] = boot(env_value)
      assert row.actor_user_id == "system:secrets"
      assert row.target_type == "secret"

      assert boot(env_value) == []
      assert boot(env_value) == []
    end
  end

  # ── item 3 ──────────────────────────────────────────────────────────────────

  describe "item 3: StorageConfig.upsert decides the target change in SQL" do
    @endpoint_old "93.184.216.50:9443"
    @endpoint_new "93.184.216.51:9443"

    setup do
      S.ensure_repo!()
      SS.isolate!()
      S.config!(stores: [S.db_store()])
      SS.assert_no_media_secret_versions!()
      T.put_env_scoped(:nebu_http, :media_ssrf_resolver, fn _host -> {:ok, [{93, 184, 216, 34}]} end)
      :ok
    end

    # the row as the DATABASE holds it (inside the test transaction): no recorded target change
    defp seed_row!(endpoint, use_ssl) do
      S.sql!(
        """
        INSERT INTO media_storage_config (id, endpoint, use_ssl, set_at)
        VALUES (1, $1, $2, $3)
        ON CONFLICT (id) DO UPDATE
          SET endpoint = EXCLUDED.endpoint, use_ssl = EXCLUDED.use_ssl, target_changed_at = NULL
        """,
        [endpoint, use_ssl, System.system_time(:millisecond)]
      )
    end

    defp stored_row do
      %{rows: [[endpoint, use_ssl, changed_at]]} =
        S.sql!("SELECT endpoint, use_ssl, target_changed_at FROM media_storage_config WHERE id = 1")

      {endpoint, use_ssl, changed_at}
    end

    @tag ac: "item-3"
    test "STALE read says unchanged, the database row really changes: target_changed_at is still recorded (never NULL)" do
      SS.in_rollback(fn ->
        seed_row!(@endpoint_old, false)

        # the application-side read (what an unlocked read-then-write sees) is OLDER than the database row:
        # it already shows the endpoint this save writes, so the Elixir decision is "no change"
        T.install_row(SS.saved_row(%{endpoint: @endpoint_new, use_ssl: false}))

        assert :ok = StorageConfig.upsert(%{endpoint: @endpoint_new}, "@admin:hardening.test")

        assert {@endpoint_new, false, %DateTime{}} = stored_row()
      end)
    end

    @tag ac: "item-3"
    test "STALE read says unchanged, only Use SSL really changes in the database: target_changed_at is recorded" do
      SS.in_rollback(fn ->
        seed_row!(@endpoint_old, true)
        T.install_row(SS.saved_row(%{endpoint: @endpoint_old, use_ssl: false}))

        assert :ok = StorageConfig.upsert(%{use_ssl: false}, "@admin:hardening.test")

        assert {@endpoint_old, false, %DateTime{}} = stored_row()
      end)
    end

    @tag ac: "item-3"
    test "STALE read says changed, the database row already holds the new endpoint: no target change is invented" do
      SS.in_rollback(fn ->
        seed_row!(@endpoint_new, false)
        T.install_row(SS.saved_row(%{endpoint: @endpoint_old, use_ssl: false}))

        assert :ok = StorageConfig.upsert(%{endpoint: @endpoint_new}, "@admin:hardening.test")

        assert {@endpoint_new, false, nil} = stored_row()
      end)
    end

    @tag ac: "item-3"
    test "an up-to-date read behaves as before: a real change is recorded, a field outside the target is not" do
      SS.in_rollback(fn ->
        seed_row!(@endpoint_old, false)
        T.install_row(SS.saved_row(%{endpoint: @endpoint_old, use_ssl: false}))

        assert :ok = StorageConfig.upsert(%{bucket: "hardening-bucket"}, "@admin:hardening.test")
        assert {@endpoint_old, false, nil} = stored_row()

        assert :ok = StorageConfig.upsert(%{endpoint: @endpoint_new}, "@admin:hardening.test")
        assert {@endpoint_new, false, %DateTime{}} = stored_row()
      end)
    end

    @tag ac: "item-3"
    test "target_changed_at is taken when the statement runs (clock_timestamp), not at the transaction start (now)" do
      SS.in_rollback(fn ->
        seed_row!(@endpoint_old, false)
        T.install_row(SS.saved_row(%{endpoint: @endpoint_old, use_ssl: false}))

        # `now()` is frozen for the whole transaction: it stands for the start of a save that then waits for a lock
        # (here the wait is a sleep) and for the `created_at` of a credential an import put with its own `now()`
        %{rows: [[tx_start]]} = S.sql!("SELECT now()")
        Process.sleep(50)

        assert :ok = StorageConfig.upsert(%{endpoint: @endpoint_new}, "@admin:hardening.test")

        assert {@endpoint_new, false, %DateTime{} = changed_at} = stored_row()

        assert DateTime.compare(changed_at, tx_start) == :gt,
               "target_changed_at must be later than the transaction start (now()), got #{inspect(changed_at)} vs #{inspect(tx_start)}"

        assert DateTime.diff(changed_at, tx_start, :millisecond) >= 40
      end)
    end

    @tag ac: "item-3"
    test "a credential put before the target change stays unbound, one put after it is bound (created_at vs target_changed_at)" do
      SS.in_rollback(fn ->
        seed_row!(@endpoint_old, false)
        T.install_row(SS.saved_row(%{endpoint: @endpoint_old, use_ssl: false}))

        # the import's `put` inside a transaction that started BEFORE the save committed: created_at = now() (frozen)
        %{rows: [[created_at]]} = S.sql!("SELECT now()")
        Process.sleep(50)

        assert :ok = StorageConfig.upsert(%{endpoint: @endpoint_new}, "@admin:hardening.test")
        {_endpoint, _ssl, changed_at} = stored_row()

        refute DateTime.compare(created_at, changed_at) in [:gt, :eq],
               "the old-target credential (created_at) must be older than the recorded target change"
      end)
    end

    @tag ac: "item-3"
    test "the SQL decision writes clock_timestamp(), never now() (source scan)" do
      code = SS.read_code!("server/lib/nebu/media/storage_config.ex")

      assert code =~ "THEN clock_timestamp() ELSE media_storage_config.target_changed_at END"
      assert code =~ ~s|do: ["clock_timestamp()"]|
      refute code =~ ~r/THEN now\(\) ELSE media_storage_config/
      refute code =~ ~s|do: ["now()"]|
    end

    @tag ac: "item-3"
    test "the legacy import reads media_storage_config FOR SHARE inside its (advisory-locked) transaction (SQL scan)" do
      code = SS.read_code!("server/lib/nebu/secrets/migration/storage_credentials.ex")

      assert code =~ ~r/FROM media_storage_config[^"]*FOR SHARE/,
             "the import's read of media_storage_config (target_changed_at) must be `... WHERE id = 1 FOR SHARE`"
    end
  end

  # ── item 4 ──────────────────────────────────────────────────────────────────

  describe "item 4: the v1 credential copies are nulled after a verified import" do
    @akid_plain "HARDENINGAKIDCANARY1401"
    @secret_plain "hardening-secret-canary-1401"

    setup do
      S.ensure_repo!()
      SS.isolate!()
      S.config!(stores: [S.env_store(), S.db_store()])
      SS.assert_no_media_secret_versions!()
      :ok
    end

    defp seed_legacy!(access_ciphertext, secret_ciphertext) do
      S.sql!(
        """
        INSERT INTO media_storage_config (id, access_key_encrypted, secret_key_encrypted, set_at)
        VALUES (1, $1, $2, $3)
        ON CONFLICT (id) DO UPDATE
          SET access_key_encrypted = EXCLUDED.access_key_encrypted, secret_key_encrypted = EXCLUDED.secret_key_encrypted,
              target_changed_at = NULL
        """,
        [access_ciphertext, secret_ciphertext, System.system_time(:millisecond)]
      )
    end

    defp legacy_columns do
      %{rows: [[access, secret]]} = S.sql!("SELECT access_key_encrypted, secret_key_encrypted FROM media_storage_config WHERE id = 1")
      {access, secret}
    end

    defp plaintext_of(name) do
      assert {:ok, secret} = Secrets.fetch(name)
      Secrets.Secret.expose(secret)
    end

    @tag ac: "item-4"
    test "both columns are NULL after a successful import, the values live on as version 1 of the two secrets" do
      SS.in_rollback(fn ->
        seed_legacy!(SecretBox.encrypt(@akid_plain), SecretBox.encrypt(@secret_plain))
        assert {access, secret} = legacy_columns()
        assert is_binary(access) and is_binary(secret)

        assert :ok = StorageCredentials.run()

        assert legacy_columns() == {nil, nil}

        for {name, plain} <- [{SS.akid_name(), @akid_plain}, {SS.secret_name(), @secret_plain}] do
          assert [%{version: 1}] = S.versions(name)
          assert plaintext_of(name) == plain
        end
      end)
    end

    @tag ac: "item-4"
    test "a second run is a no-op: no new version, columns stay NULL, nothing is logged as skipped or failed" do
      SS.in_rollback(fn ->
        seed_legacy!(SecretBox.encrypt(@akid_plain), SecretBox.encrypt(@secret_plain))
        assert :ok = StorageCredentials.run()
        ledger = Map.new(SS.names(), &{&1, Enum.map(S.versions(&1), fn v -> {v.version, v.ciphertext} end)})

        log =
          capture_log([level: :debug], fn ->
            assert :ok = StorageCredentials.run()
            assert :ok = StorageCredentials.run()
          end)

        assert legacy_columns() == {nil, nil}
        for name <- SS.names(), do: assert(Enum.map(S.versions(name), fn v -> {v.version, v.ciphertext} end) == ledger[name])

        refute log =~ "skipping"
        refute log =~ "failed"
        refute log =~ @akid_plain
        refute log =~ @secret_plain
      end)
    end

    @tag ac: "item-4"
    test "a put that is refused keeps the column: nothing is nulled before the credential is stored" do
      SS.in_rollback(fn ->
        # an empty plaintext decrypts fine but `Secrets.put/3` refuses it (:empty_value)
        empty = SecretBox.encrypt("")
        seed_legacy!(empty, SecretBox.encrypt(@secret_plain))

        capture_log([level: :debug], fn -> assert :ok = StorageCredentials.run() end)

        assert S.versions(SS.akid_name()) == []
        assert {^empty, nil} = legacy_columns()
      end)
    end

    @tag ac: "item-4"
    test "null_copy runs in the import_one with-chain after put and the read-back verification (source scan)" do
      code = SS.read_code!("server/lib/nebu/secrets/migration/storage_credentials.ex")

      assert [_, chain] = Regex.run(~r/defp import_one\(column, name, ciphertext\) when is_binary\(ciphertext\) do\s*with(.*?)\s+do\b/s, code)

      steps = ["not_versioned_yet(", "not_provided_by_env(", "decrypt(", "put(", "verify_imported(", "null_copy("]
      positions = Enum.map(steps, fn step -> {step, :binary.match(chain, step)} end)

      for {step, match} <- positions, do: assert(match != :nomatch, "#{step} is missing from the with-chain")

      offsets = Enum.map(positions, fn {_step, {offset, _len}} -> offset end)
      assert offsets == Enum.sort(offsets), "the with-chain must stay put -> verify_imported -> null_copy, got #{inspect(positions)}"

      # one single place nulls the copy, and it is not reachable outside the chain
      assert length(Regex.scan(~r/null_copy\(/, code)) == 2
    end

    @tag ac: "item-4"
    test "a NULL column means already imported: a row with NULL columns is a quiet no-op" do
      SS.in_rollback(fn ->
        seed_legacy!(nil, nil)

        log = capture_log([level: :debug], fn -> assert :ok = StorageCredentials.run() end)

        assert legacy_columns() == {nil, nil}
        for name <- SS.names(), do: assert(S.versions(name) == [])
        refute log =~ "failed"
      end)
    end

    @tag ac: "item-4"
    test "only the verified credential is nulled: an undecryptable one keeps its column, the imported one is nulled" do
      SS.in_rollback(fn ->
        corrupt = T.corrupt_ciphertext()
        seed_legacy!(corrupt, SecretBox.encrypt(@secret_plain))

        capture_log([level: :debug], fn -> assert :ok = StorageCredentials.run() end)

        assert S.versions(SS.akid_name()) == []
        assert [%{version: 1}] = S.versions(SS.secret_name())

        assert {^corrupt, nil} = legacy_columns()
      end)
    end

    @tag ac: "item-4"
    test "a credential the ENVIRONMENT provides is not imported, so its legacy copy is NOT nulled; the other one is" do
      SS.in_rollback(fn ->
        access_ciphertext = SecretBox.encrypt(@akid_plain)
        seed_legacy!(access_ciphertext, SecretBox.encrypt(@secret_plain))
        S.set_env!(SS.secrets_env(%{akid: "ENVAKIDCANARY1402"}))

        assert :ok = StorageCredentials.run()

        assert S.versions(SS.akid_name()) == []
        assert [%{version: 1}] = S.versions(SS.secret_name())
        assert {^access_ciphertext, nil} = legacy_columns()
      end)
    end

    @tag ac: "item-4"
    test "the busy advisory lock imports nothing and nulls nothing" do
      SS.in_rollback(fn ->
        access_ciphertext = SecretBox.encrypt(@akid_plain)
        secret_ciphertext = SecretBox.encrypt(@secret_plain)
        seed_legacy!(access_ciphertext, secret_ciphertext)
        parent = self()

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

        capture_log([level: :debug], fn -> assert :ok = StorageCredentials.run() end)

        assert {^access_ciphertext, ^secret_ciphertext} = legacy_columns()
        for name <- SS.names(), do: assert(S.versions(name) == [])

        send(holder.pid, :release)
        assert {:ok, :ok} = Task.await(holder, 5_000)
      end)
    end

    @tag ac: "item-4"
    test "the legacy read path of the storage config does not depend on the credential columns (NULL columns, row still loads)" do
      SS.in_rollback(fn ->
        seed_legacy!(SecretBox.encrypt(@akid_plain), SecretBox.encrypt(@secret_plain))
        assert :ok = StorageCredentials.run()
        assert legacy_columns() == {nil, nil}

        T.delete_env_scoped(:nebu_http, :media_storage_config_loader)
        assert %{access_key: nil, secret_key: nil} = StorageConfig.get()

        # the Secrets-held pair is what the legacy read path resolves after the columns are gone
        assert [%{source: :db, state: :set, version: 1}, %{source: :db, state: :set, version: 1}] =
                 StorageConfig.credentials_status()
      end)
    end
  end
end
