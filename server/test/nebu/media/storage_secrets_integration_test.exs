defmodule Nebu.Media.StorageSecretsIntegrationTest do
  @moduledoc """
  ATDD (integration, needs `make test-integration` with PostgreSQL) for story
  `secrets-module/media-storage-consumes-secrets`: the database halves of AC1/AC2, AC8 and AC9.

    * AC9.5 against the REAL `Nebu.Secrets.Store.Db`: `Nebu.Secrets.status/1` carries `created_at` = the `created_at` of the
      active `secret_versions` row (and follows the active version, not the first one);
    * AC1/AC2: the production secrets `media.storage.*` can be written with `Nebu.Secrets.put/3` and are what
      `StorageConfig.request_target/0` signs with (a saved target without a recorded change takes them);
    * AC8: a credential change is audited by the Secrets module (`secret_put`, name + version + fingerprint, no value);
    * AC9.1: migration of the new column `media_storage_config.target_changed_at` (nullable TIMESTAMPTZ) and the real default
      writer: `StorageConfig.upsert/2` writes it in the same statement when the endpoint changes (inside a transaction that is
      rolled back, so the shared singleton row is never left changed).

  Every test that writes runs inside `StorageSecretsSupport.in_rollback/1` (a transaction that is always rolled back): the
  append-only secrets tables and `audit_log` are never left changed. The database must hold no version of `media.storage.*`
  (checked in `setup`, never repaired by deleting).
  """
  use ExUnit.Case, async: false

  @moduletag :integration

  Code.require_file("storage_admin_target_support.exs", __DIR__)
  Code.require_file("storage_secrets_support.exs", __DIR__)

  alias Nebu.Media.StorageAdminTargetSupport, as: T
  alias Nebu.Media.StorageConfig
  alias Nebu.Media.StorageSecretsSupport, as: SS
  alias Nebu.Secrets
  alias Nebu.Secrets.TestSupport, as: S

  @akid "INTEGRATIONAKIDCANARY1201"
  @secret "integration-secret-canary-1201"

  setup do
    S.ensure_repo!()
    SS.isolate!()
    S.config!(stores: [S.db_store()])
    SS.assert_no_media_secret_versions!()
    :ok
  end

  describe "AC9.5: status/1 and the real DB store" do
    @tag ac: "ac9-5-status-created-at-real-db"
    test "created_at is the created_at of the ACTIVE secret_versions row" do
      SS.in_rollback(fn ->
        assert {:ok, %{version: 1}} = Secrets.put(SS.akid_name(), @akid, S.admin_actor())
        first = S.version_row(SS.akid_name(), 1)
        status_1 = Secrets.status(SS.akid_name())
        assert status_1.version == 1
        assert DateTime.compare(status_1.created_at, first.created_at) == :eq

        assert {:ok, %{version: 2}} = Secrets.put(SS.akid_name(), @akid <> "-2", S.admin_actor())
        second = S.version_row(SS.akid_name(), 2)

        status = Secrets.status(SS.akid_name())
        assert status.version == 2
        assert DateTime.compare(status.created_at, second.created_at) == :eq
        refute inspect(status) =~ @akid
      end)
    end

    @tag ac: "ac9-5-status-created-at-real-db"
    test "after the newest version is revoked the predecessor is the active version and its creation time is reported" do
      SS.in_rollback(fn ->
        assert {:ok, %{version: 1}} = Secrets.put(SS.akid_name(), @akid, S.admin_actor())
        assert {:ok, %{version: 2}} = Secrets.put(SS.akid_name(), @akid <> "-2", S.admin_actor())
        assert {:ok, %{active_version: 1}} = Secrets.revoke(SS.akid_name(), 2, S.admin_actor())

        status = Secrets.status(SS.akid_name())
        assert status.version == 1
        assert DateTime.compare(status.created_at, S.version_row(SS.akid_name(), 1).created_at) == :eq
      end)
    end
  end

  describe "AC1/AC2: the production secrets are what the operational path signs with" do
    @tag ac: "ac2-request-target-uses-db-secrets"
    test "versions written with Secrets.put/3 sign the request to a target without a recorded change" do
      SS.in_rollback(fn ->
        assert {:ok, %{version: 1}} = Secrets.put(SS.akid_name(), @akid, S.admin_actor())
        assert {:ok, %{version: 1}} = Secrets.put(SS.secret_name(), @secret, S.admin_actor())

        assert {@akid, @secret} = SS.credentials(StorageConfig.request_target())
      end)
    end

    @tag ac: "ac9-2-db-versions-real-db-binding"
    test "versions created before a recorded target change are refused for the stored target, newer ones apply" do
      SS.in_rollback(fn ->
        assert {:ok, _} = Secrets.put(SS.akid_name(), @akid, S.admin_actor())
        assert {:ok, _} = Secrets.put(SS.secret_name(), @secret, S.admin_actor())

        # a saved target that changed AFTER the versions were created
        later = DateTime.add(DateTime.utc_now(), 3_600, :second)
        T.install_row(SS.saved_row(%{endpoint: "other.example.test:9000", target_changed_at: later}))

        assert StorageConfig.request_target() == {:error, :storage_credentials_missing}

        # the same change recorded BEFORE the versions: they apply
        earlier = DateTime.add(DateTime.utc_now(), -3_600, :second)
        T.install_row(SS.saved_row(%{endpoint: "other.example.test:9000", target_changed_at: earlier}))

        assert {@akid, @secret} = SS.credentials(StorageConfig.request_target())
      end)
    end
  end

  describe "AC8: credential changes are audited by the Secrets module" do
    @tag ac: "ac8-secrets-module-audits-credential-changes"
    test "put/3 of a media credential writes one secret_put row with name, version and fingerprint, never the value" do
      SS.in_rollback(fn ->
        before = length(S.audit_db_rows("secret_put", SS.secret_name()))

        assert {:ok, %{version: v, fingerprint: fingerprint}} = Secrets.put(SS.secret_name(), @secret, S.admin_actor())

        rows = Enum.drop(S.audit_db_rows("secret_put", SS.secret_name()), before)
        assert [row] = rows
        assert row.target_type == "secret"
        assert row.actor_user_id == S.admin_actor()
        assert row.metadata == %{"name" => SS.secret_name(), "version" => v, "fingerprint" => fingerprint}
        refute Jason.encode!(row.metadata) =~ @secret
      end)
    end
  end

  describe "AC9.1: the target_changed_at column" do
    @tag ac: "ac9-1-column-exists"
    test "media_storage_config.target_changed_at is a nullable TIMESTAMPTZ" do
      %{rows: rows} =
        S.sql!(
          """
          SELECT data_type, is_nullable FROM information_schema.columns
          WHERE table_name = 'media_storage_config' AND column_name = 'target_changed_at'
          """,
          []
        )

      assert rows == [["timestamp with time zone", "YES"]]
    end

    @tag ac: "ac9-1-real-writer-records-the-change"
    test "the default writer stores target_changed_at (about now) with a changed endpoint; a transaction rollback leaves the row untouched" do
      T.put_env_scoped(:nebu_http, :media_ssrf_resolver, fn _host -> {:ok, [{93, 184, 216, 34}]} end)
      # the loader is the REAL default one here (no seam): this exercises the SELECT list and the writer SQL
      T.delete_env_scoped(:nebu_http, :media_storage_config_loader)
      before = DateTime.utc_now()

      result =
        Nebu.Repo.transaction(fn ->
          assert :ok = StorageConfig.upsert(%{endpoint: "93.184.216.99:9443"}, "@admin:integration.test")

          %{rows: [[changed_at, endpoint]]} =
            Ecto.Adapters.SQL.query!(Nebu.Repo, "SELECT target_changed_at, endpoint FROM media_storage_config WHERE id = 1", [])

          Nebu.Repo.rollback({:probe, changed_at, endpoint})
        end)

      assert {:error, {:probe, %DateTime{} = changed_at, "93.184.216.99:9443"}} = result
      assert DateTime.diff(changed_at, before, :second) >= -5
      assert DateTime.diff(DateTime.utc_now(), changed_at, :second) <= 30
    end

    @tag ac: "ac9-1-real-writer-uses-the-database-clock"
    test "target_changed_at is written with the DATABASE clock_timestamp() (taken when the statement runs), not now() and not the application's DateTime" do
      T.put_env_scoped(:nebu_http, :media_ssrf_resolver, fn _host -> {:ok, [{93, 184, 216, 34}]} end)
      T.delete_env_scoped(:nebu_http, :media_storage_config_loader)

      result =
        Nebu.Repo.transaction(fn ->
          # `now()` is fixed for the whole transaction (the start of a save that then waits for a lock): the stored
          # value must be LATER, and bracketed by the database's own wall clock around the statement
          %{rows: [[db_now]]} = Ecto.Adapters.SQL.query!(Nebu.Repo, "SELECT now()", [])
          Process.sleep(50)
          %{rows: [[before_save]]} = Ecto.Adapters.SQL.query!(Nebu.Repo, "SELECT clock_timestamp()", [])

          assert :ok = StorageConfig.upsert(%{endpoint: "93.184.216.98:9443"}, "@admin:integration.test")

          %{rows: [[after_save]]} = Ecto.Adapters.SQL.query!(Nebu.Repo, "SELECT clock_timestamp()", [])

          %{rows: [[changed_at]]} =
            Ecto.Adapters.SQL.query!(Nebu.Repo, "SELECT target_changed_at FROM media_storage_config WHERE id = 1", [])

          Nebu.Repo.rollback({:probe, db_now, before_save, changed_at, after_save})
        end)

      assert {:error, {:probe, %DateTime{} = db_now, %DateTime{} = before_save, %DateTime{} = changed_at, %DateTime{} = after_save}} =
               result

      assert DateTime.compare(changed_at, db_now) == :gt, "now() (the transaction start) would not be later than the transaction start"
      assert DateTime.compare(changed_at, before_save) in [:gt, :eq]
      assert DateTime.compare(changed_at, after_save) in [:lt, :eq]
    end
  end
end
