defmodule Nebu.Secrets.ImmutabilityIntegrationTest do
  @moduledoc """
  RED-phase ATDD integration tests for story `secrets-foundation` (epic `secrets-module`).

  Covers AC2 (schema + immutability trigger + grants) against a real PostgreSQL migrated with
  `000065_secrets` (the static DDL assertions are in `secrets_migration_test.exs` and
  `MigrationsGrantTest`; this file proves the BEHAVIOUR, ADR-031 pattern):

    * `secret_versions` rows are immutable: the ONLY allowed UPDATE is `revoked_at`/`revoked_by`
      NULL -> non-NULL with every other column unchanged, exactly once; every other UPDATE,
      every DELETE and TRUNCATE raise SQLSTATE 23001 (`restrict_violation`)
    * checked through BOTH the runtime role (`Nebu.Repo` = `nebu_app`, where a missing privilege
      may surface first as 42501) and a raw connection as the TABLE OWNER (`nebu_migrate`, which
      holds every privilege - so 23001 there proves it is the trigger, not a REVOKE)
    * CHECK / FK / PK constraints, the deferrable `active_version` pointer
    * `nebu_app` holds no DELETE (or TRUNCATE) privilege on either table

  NEVER deletes: the destructive owner-role statements run inside a transaction that is rolled
  back even if a (buggy) schema let them succeed. Rows created here stay (re-runnable, relative
  versions only).

  Needs `make test-integration`; excluded from unit runs.
  """

  use ExUnit.Case, async: false

  @moduletag :integration

  import Nebu.Secrets.TestSupport

  alias Nebu.Secrets

  @probe "test.beta.probe"

  setup_all do
    ensure_repo!()
    {:ok, owner: owner_conn!()}
  end

  setup do
    ensure_repo!()
    isolate!()
    config!(stores: [db_store()])
    :ok
  end

  # A brand-new version row of the probe secret (a fresh victim per destructive test).
  defp new_row! do
    value = unique_value("immutability")
    assert {:ok, %{version: v}} = Secrets.put(@probe, value, admin_actor())
    {v, value}
  end

  # Runs `fun`; returns :ok, or the SQLSTATE string of the Postgrex error it raised/returned.
  defp pg_code(fun) do
    case fun.() do
      {:error, %Postgrex.Error{postgres: %{pg_code: code}}} -> code
      _ -> :ok
    end
  rescue
    e in Postgrex.Error -> e.postgres.pg_code
  end

  defp repo_update(v, set_sql, params \\ []) do
    fn ->
      sql!("UPDATE secret_versions SET #{set_sql} WHERE name = $1 AND version = $2", [@probe, v | params])
    end
  end

  describe "AC2: schema exists as specified (information_schema / pg_catalog)" do
    test "secrets and secret_versions have exactly the documented columns, types and nullability" do
      cols = fn table ->
        %{rows: rows} =
          sql!(
            """
            SELECT column_name, data_type, is_nullable FROM information_schema.columns
            WHERE table_schema = 'public' AND table_name = $1 ORDER BY ordinal_position
            """,
            [table]
          )

        rows |> Enum.map(&List.to_tuple/1) |> Enum.sort()
      end

      assert cols.("secrets") ==
               Enum.sort([
                 {"name", "text", "NO"},
                 {"type", "text", "NO"},
                 {"active_version", "integer", "YES"},
                 {"created_at", "timestamp with time zone", "NO"}
               ])

      assert cols.("secret_versions") ==
               Enum.sort([
                 {"name", "text", "NO"},
                 {"version", "integer", "NO"},
                 {"ciphertext", "text", "NO"},
                 {"fingerprint", "text", "NO"},
                 {"created_by", "text", "NO"},
                 {"created_at", "timestamp with time zone", "NO"},
                 {"revoked_at", "timestamp with time zone", "YES"},
                 {"revoked_by", "text", "YES"},
                 {"not_after", "timestamp with time zone", "YES"}
               ])
    end

    test "primary keys are secrets(name) and secret_versions(name, version)" do
      pk = fn table ->
        %{rows: rows} =
          sql!(
            """
            SELECT a.attname FROM pg_index i
            JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = ANY (i.indkey)
            WHERE i.indrelid = to_regclass($1) AND i.indisprimary ORDER BY a.attnum
            """,
            [table]
          )

        List.flatten(rows)
      end

      assert pk.("secrets") == ["name"]
      assert pk.("secret_versions") == ["name", "version"]
    end

    test "FK secret_versions -> secrets, and the DEFERRABLE INITIALLY DEFERRED active_version pointer" do
      %{rows: rows} =
        sql!("""
        SELECT conrelid::regclass::text, confrelid::regclass::text, condeferrable, condeferred
        FROM pg_constraint
        WHERE contype = 'f' AND conrelid IN ('secrets'::regclass, 'secret_versions'::regclass)
        """)

      assert {"secret_versions", "secrets", _, _} = List.to_tuple(Enum.find(rows, &(hd(&1) == "secret_versions")))

      pointer = Enum.find(rows, &(hd(&1) == "secrets"))
      assert pointer, "secrets must carry a composite FK to secret_versions(name, version)"
      assert [_, "secret_versions", true, true] = pointer
    end

    test "secret_versions has an enabled BEFORE UPDATE row trigger, BEFORE DELETE row trigger and BEFORE TRUNCATE trigger" do
      %{rows: rows} =
        sql!("""
        SELECT t.tgtype::int, t.tgenabled::text
        FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid
        WHERE c.relname = 'secret_versions' AND NOT t.tgisinternal
        """)

      # tgtype bits: ROW=1 BEFORE=2 INSERT=4 DELETE=8 UPDATE=16 TRUNCATE=32
      import Bitwise
      enabled = for [type, state] <- rows, state != "D", do: type

      assert Enum.any?(enabled, &((&1 &&& 1) != 0 and (&1 &&& 2) != 0 and (&1 &&& 16) != 0)),
             "missing enabled BEFORE UPDATE FOR EACH ROW trigger"

      assert Enum.any?(enabled, &((&1 &&& 1) != 0 and (&1 &&& 2) != 0 and (&1 &&& 8) != 0)),
             "missing enabled BEFORE DELETE FOR EACH ROW trigger"

      assert Enum.any?(enabled, &((&1 &&& 2) != 0 and (&1 &&& 32) != 0)),
             "missing enabled BEFORE TRUNCATE trigger"
    end
  end

  describe "AC2: the only allowed UPDATE is revoked_at/revoked_by NULL -> non-NULL, once" do
    test "stamping revoked_at + revoked_by (everything else unchanged) succeeds exactly once" do
      {v, _} = new_row!()

      assert pg_code(repo_update(v, "revoked_at = now(), revoked_by = $3", ["@who:test.local"])) == :ok

      row = version_row(@probe, v)
      assert %DateTime{} = row.revoked_at
      assert row.revoked_by == "@who:test.local"
    end

    test "a second revocation stamp is blocked (23001)" do
      {v, _} = new_row!()
      assert pg_code(repo_update(v, "revoked_at = now(), revoked_by = $3", ["@first:test.local"])) == :ok

      assert pg_code(repo_update(v, "revoked_at = now(), revoked_by = $3", ["@second:test.local"])) == "23001"
      assert pg_code(repo_update(v, "revoked_by = $3", ["@third:test.local"])) in ["23001", "23514"]
      assert version_row(@probe, v).revoked_by == "@first:test.local"
    end

    test "un-revoking (setting revoked_at/by back to NULL) is blocked (23001)" do
      {v, _} = new_row!()
      assert pg_code(repo_update(v, "revoked_at = now(), revoked_by = $3", ["@first:test.local"])) == :ok

      assert pg_code(repo_update(v, "revoked_at = NULL, revoked_by = NULL")) == "23001"
      assert version_row(@probe, v).revoked_at != nil
    end

    test "stamping only one of revoked_at / revoked_by is blocked" do
      {v, _} = new_row!()
      assert pg_code(repo_update(v, "revoked_at = now()")) in ["23001", "23514"]
      assert pg_code(repo_update(v, "revoked_by = $3", ["@half:test.local"])) in ["23001", "23514"]
      assert version_row(@probe, v).revoked_at == nil
    end

    for {label, set_sql} <- [
          {"ciphertext", "ciphertext = 'v2.deadbeef.00'"},
          {"fingerprint", "fingerprint = 'ffffffffffffffff'"},
          {"created_by", "created_by = 'someone-else'"},
          {"created_at", "created_at = now() + interval '1 day'"},
          {"not_after", "not_after = now() + interval '1 year'"},
          {"version", "version = version + 1000000"},
          {"name", "name = 'test.alpha.plain_key'"}
        ] do
      test "UPDATE of #{label} is blocked (23001)" do
        {v, _} = new_row!()
        before = version_row(@probe, v)

        assert pg_code(repo_update(v, unquote(set_sql))) == "23001"
        assert version_row(@probe, v) == before
      end
    end

    test "a revocation stamp that also changes another column is blocked (23001)" do
      {v, _} = new_row!()
      before = version_row(@probe, v)

      assert pg_code(
               repo_update(v, "revoked_at = now(), revoked_by = $3, ciphertext = 'v2.deadbeef.00'", ["@x:test.local"])
             ) == "23001"

      assert pg_code(
               repo_update(v, "revoked_at = now(), revoked_by = $3, fingerprint = 'ffffffffffffffff'", ["@x:test.local"])
             ) == "23001"

      assert version_row(@probe, v) == before
    end

    test "the same holds for a raw connection as the table owner (it is the trigger, not a privilege)",
         %{owner: owner} do
      {v, _} = new_row!()
      before = version_row(@probe, v)

      assert owner_code(owner, "UPDATE secret_versions SET ciphertext = 'v2.deadbeef.00' WHERE name = $1 AND version = $2", [@probe, v]) == "23001"
      assert owner_code(owner, "UPDATE secret_versions SET fingerprint = 'ffffffffffffffff' WHERE name = $1 AND version = $2", [@probe, v]) == "23001"
      assert version_row(@probe, v) == before
    end
  end

  describe "AC2: DELETE and TRUNCATE are blocked" do
    test "DELETE through the runtime role (nebu_app) is rejected - trigger (23001) or missing privilege (42501)" do
      {v, _} = new_row!()

      code = pg_code(fn -> sql!("DELETE FROM secret_versions WHERE name = $1 AND version = $2", [@probe, v]) end)

      assert code in ["23001", "42501"]
      assert version_row(@probe, v) != nil
    end

    test "DELETE as the table owner raises 23001 (the trigger, for every role)", %{owner: owner} do
      {v, _} = new_row!()

      assert owner_code(owner, "DELETE FROM secret_versions WHERE name = $1 AND version = $2", [@probe, v]) == "23001"
      assert owner_code(owner, "DELETE FROM secret_versions WHERE name = $1", [@probe]) == "23001"
      assert version_row(@probe, v) != nil
    end

    test "DELETE of every row (no WHERE) as the owner raises 23001", %{owner: owner} do
      new_row!()
      assert owner_code(owner, "DELETE FROM secret_versions", []) == "23001"
    end

    test "TRUNCATE through the runtime role is rejected (23001 or 42501)" do
      new_row!()
      assert pg_code(fn -> sql!("TRUNCATE secret_versions") end) in ["23001", "42501"]
      assert max_version(@probe) > 0
    end

    test "TRUNCATE as the table owner is rejected (23001 from the trigger, or 0A000 from the FK check)", %{owner: owner} do
      new_row!()

      # `secrets.active_version` references secret_versions, so PostgreSQL refuses a TRUNCATE of
      # secret_versions ALONE (0A000, "cannot truncate a table referenced in a foreign key
      # constraint") before any trigger runs. Either way the statement is rejected.
      assert owner_code(owner, "TRUNCATE secret_versions", []) in ["23001", "0A000"]
      assert max_version(@probe) > 0
    end

    test "TRUNCATE of both tables together (which passes the FK check) hits the BEFORE TRUNCATE trigger: 23001",
         %{owner: owner} do
      new_row!()
      assert owner_code(owner, "TRUNCATE secrets, secret_versions", []) == "23001"
      assert max_version(@probe) > 0
    end

    test "the SQLSTATE of the trigger is restrict_violation 23001 and names the operation" do
      {v, _} = new_row!()

      error =
        try do
          sql!("UPDATE secret_versions SET ciphertext = 'x' WHERE name = $1 AND version = $2", [@probe, v])
          nil
        rescue
          e in Postgrex.Error -> e
        end

      assert %Postgrex.Error{postgres: %{pg_code: "23001", code: :restrict_violation}} = error
    end
  end

  describe "AC2: constraints" do
    test "secret_versions.version must be > 0 (CHECK)" do
      new_row!()

      code =
        pg_code(fn ->
          sql!("INSERT INTO secret_versions (name, version, ciphertext, fingerprint, created_by) VALUES ($1, 0, 'x', 'y', 'z')", [@probe])
        end)

      assert code == "23514"
    end

    test "a (name, version) pair cannot be inserted twice (PK)" do
      {v, _} = new_row!()

      code =
        pg_code(fn ->
          sql!("INSERT INTO secret_versions (name, version, ciphertext, fingerprint, created_by) VALUES ($1, $2, 'x', 'y', 'z')", [@probe, v])
        end)

      assert code == "23505"
    end

    test "a version row needs an existing secrets row (FK)" do
      code =
        pg_code(fn ->
          sql!("INSERT INTO secret_versions (name, version, ciphertext, fingerprint, created_by) VALUES ('no.such.secret', 1, 'x', 'y', 'z')")
        end)

      assert code == "23503"
    end

    test "secrets.type is restricted to 'string' | 'pem' (CHECK)" do
      code = pg_code(fn -> sql!("INSERT INTO secrets (name, type) VALUES ('no.such.bogustype', 'bogus')") end)
      assert code == "23514"
    end

    test "the active_version pointer must reference an existing version (checked at COMMIT, deferred)" do
      {v, _} = new_row!()
      assert active_version(@probe) == v

      code =
        pg_code(fn ->
          Nebu.Repo.transaction(fn ->
            sql!("UPDATE secrets SET active_version = 999999999 WHERE name = $1", [@probe])
          end)
        end)

      assert code == "23503"
      assert active_version(@probe) == v
    end

    test "the active_version pointer may be re-pointed to another existing version inside one transaction" do
      {v1, _} = new_row!()
      {v2, _} = new_row!()
      assert active_version(@probe) == v2

      assert {:ok, _} =
               Nebu.Repo.transaction(fn ->
                 sql!("UPDATE secrets SET active_version = $2 WHERE name = $1", [@probe, v1])
               end)

      assert active_version(@probe) == v1

      # restore, so later tests see the newest version active again
      assert {:ok, _} =
               Nebu.Repo.transaction(fn ->
                 sql!("UPDATE secrets SET active_version = $2 WHERE name = $1", [@probe, v2])
               end)
    end
  end

  describe "AC2: grants (nebu_app)" do
    test "nebu_app has SELECT, INSERT, UPDATE but neither DELETE nor TRUNCATE on both tables" do
      %{rows: [[owner_role]]} = sql!("SELECT tableowner FROM pg_tables WHERE tablename = 'secret_versions'")

      if owner_role == "nebu_app" do
        # single-role deployment: the owner implicitly holds every privilege; the trigger is the guarantee.
        :ok
      else
        for table <- ["secrets", "secret_versions"] do
          priv = fn p ->
            %{rows: [[granted]]} = sql!("SELECT has_table_privilege('nebu_app', $1, $2)", [table, p])
            granted
          end

          assert priv.("SELECT")
          assert priv.("INSERT")
          assert priv.("UPDATE")
          refute priv.("DELETE"), "nebu_app must not hold DELETE on #{table}"
          refute priv.("TRUNCATE"), "nebu_app must not hold TRUNCATE on #{table}"
        end
      end
    end
  end

  # Runs a statement on the owner connection inside a transaction that is ALWAYS rolled back
  # (a buggy schema that let a destructive statement through must not destroy ledger rows).
  defp owner_code(conn, sql, params) do
    result =
      try do
        Postgrex.transaction(conn, fn c ->
          Postgrex.query!(c, sql, params)
          Postgrex.rollback(c, :undo_even_if_it_worked)
        end)
      rescue
        e in Postgrex.Error -> {:error, e}
      end

    case result do
      {:error, %Postgrex.Error{postgres: %{pg_code: code}}} -> code
      {:error, :undo_even_if_it_worked} -> :statement_succeeded
      other -> other
    end
  end
end
