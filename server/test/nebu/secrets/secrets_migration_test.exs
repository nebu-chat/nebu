defmodule Nebu.Secrets.MigrationTest do
  @moduledoc """
  RED-phase static SQL-analysis tests for migration `000065_secrets` (story `secrets-foundation`,
  AC2). Mirrors the style of `Nebu.Media.StateTransitionsMigrationTest` and
  `Nebu.Matrix.MigrationsGrantTest`: no database, the `.sql` files are parsed as plain text.

  RED by design: `server/priv/migrations/000065_secrets.up.sql` / `.down.sql` do not exist yet,
  so every test reading them raises (File.read!) until dev-story creates them. (If the oauth
  branch forces a renumber, change `@up_migration` / `@down_migration` AND the entries in
  `MigrationsGrantTest`.)

  The behavioural proof (trigger really blocks UPDATE/DELETE/TRUNCATE, SQLSTATE 23001, grants
  really missing) is in `secrets_immutability_integration_test.exs`; this file pins the DDL.

  ## Schema pinned (Dev Notes "Schema")

      secrets(name TEXT PK, type TEXT NOT NULL CHECK in ('string','pem'),
              active_version INTEGER NULL, created_at TIMESTAMPTZ NOT NULL DEFAULT now())
      secret_versions(name TEXT NOT NULL REFERENCES secrets(name), version INTEGER NOT NULL
              CHECK (version > 0), ciphertext TEXT NOT NULL, fingerprint TEXT NOT NULL,
              created_by TEXT NOT NULL, created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
              revoked_at TIMESTAMPTZ NULL, revoked_by TEXT NULL, not_after TIMESTAMPTZ NULL,
              PRIMARY KEY (name, version),
              CHECK ((revoked_at IS NULL) = (revoked_by IS NULL)))
      secrets.active_version -> secret_versions(name, version)  DEFERRABLE INITIALLY DEFERRED

  Trigger (ADR-031 pattern): plpgsql function `RETURNS TRIGGER`, `SET search_path =
  pg_catalog, public`, `ERRCODE = 'restrict_violation'`; BEFORE UPDATE (row), BEFORE DELETE
  (row), BEFORE TRUNCATE (statement) on `secret_versions`. Function / trigger names are not
  pinned. Grants: SELECT, INSERT, UPDATE on both tables to nebu_app; no DELETE anywhere.
  """

  use ExUnit.Case, async: true

  @migrations_dir Path.expand("../../../priv/migrations", __DIR__)
  @up_migration "000065_secrets.up.sql"
  @down_migration "000065_secrets.down.sql"

  defp read!(filename), do: File.read!(Path.join(@migrations_dir, filename))

  # SQL without `-- line comments`, so commented-out statements never satisfy an assertion.
  defp code(sql), do: sql |> String.split("\n") |> Enum.map(&Regex.replace(~r/--.*$/, &1, "")) |> Enum.join("\n")

  defp up, do: code(read!(@up_migration))
  defp down, do: code(read!(@down_migration))

  defp triggers(sql) do
    ~r/CREATE\s+(?:OR\s+REPLACE\s+)?TRIGGER\s+\w+\s+(.*?);/is
    |> Regex.scan(sql, capture: :all_but_first)
    |> Enum.map(fn [body] -> String.replace(body, ~r/\s+/, " ") end)
  end

  describe "AC2: migration files" do
    test "000065_secrets up and down exist and no other 000065 migration does" do
      files = @migrations_dir |> Path.join("000065_*") |> Path.wildcard() |> Enum.map(&Path.basename/1) |> Enum.sort()
      assert files == [@down_migration, @up_migration]
    end
  end

  describe "AC2: secrets table" do
    test "is created with name TEXT PRIMARY KEY" do
      assert up() =~ ~r/CREATE\s+TABLE\s+(?:IF\s+NOT\s+EXISTS\s+)?secrets\s*\(/i
      assert up() =~ ~r/\bname\s+TEXT\s+PRIMARY\s+KEY/i
    end

    test "type is TEXT NOT NULL and CHECK-constrained to 'string' and 'pem'" do
      sql = up()
      assert sql =~ ~r/\btype\s+TEXT\s+NOT\s+NULL/i
      assert sql =~ ~r/CHECK\s*\(\s*type\s+IN\s*\(\s*'string'\s*,\s*'pem'\s*\)\s*\)/i
    end

    test "active_version is a nullable INTEGER" do
      sql = up()
      assert sql =~ ~r/\bactive_version\s+INTEGER\b/i
      refute sql =~ ~r/\bactive_version\s+INTEGER\s+NOT\s+NULL/i
    end

    test "created_at is TIMESTAMPTZ NOT NULL DEFAULT now()" do
      assert up() =~ ~r/\bcreated_at\s+TIMESTAMPTZ\s+NOT\s+NULL\s+DEFAULT\s+now\(\)/i
    end

    test "the active pointer is a DEFERRABLE INITIALLY DEFERRED composite FK to secret_versions(name, version)" do
      assert up() =~
               ~r/FOREIGN\s+KEY\s*\(\s*name\s*,\s*active_version\s*\)\s*REFERENCES\s+secret_versions\s*\(\s*name\s*,\s*version\s*\)\s*DEFERRABLE\s+INITIALLY\s+DEFERRED/i
    end
  end

  describe "AC2: secret_versions table" do
    test "is created" do
      assert up() =~ ~r/CREATE\s+TABLE\s+(?:IF\s+NOT\s+EXISTS\s+)?secret_versions\s*\(/i
    end

    test "has every column with the documented type and nullability" do
      sql = up()

      for col <- [
            ~r/\bname\s+TEXT\s+NOT\s+NULL\s+REFERENCES\s+secrets\s*\(\s*name\s*\)/i,
            ~r/\bversion\s+INTEGER\s+NOT\s+NULL/i,
            ~r/\bciphertext\s+TEXT\s+NOT\s+NULL/i,
            ~r/\bfingerprint\s+TEXT\s+NOT\s+NULL/i,
            ~r/\bcreated_by\s+TEXT\s+NOT\s+NULL/i,
            ~r/\brevoked_at\s+TIMESTAMPTZ\b/i,
            ~r/\brevoked_by\s+TEXT\b/i,
            ~r/\bnot_after\s+TIMESTAMPTZ\b/i
          ] do
        assert sql =~ col, "missing column definition matching #{inspect(col)}"
      end

      refute sql =~ ~r/\brevoked_at\s+TIMESTAMPTZ\s+NOT\s+NULL/i
      refute sql =~ ~r/\brevoked_by\s+TEXT\s+NOT\s+NULL/i
      refute sql =~ ~r/\bnot_after\s+TIMESTAMPTZ\s+NOT\s+NULL/i
    end

    test "primary key is (name, version)" do
      assert up() =~ ~r/PRIMARY\s+KEY\s*\(\s*name\s*,\s*version\s*\)/i
    end

    test "version > 0 and the revoked_at/revoked_by pairing are CHECK constraints" do
      sql = up()
      assert sql =~ ~r/CHECK\s*\(\s*version\s*>\s*0\s*\)/i

      assert sql =~
               ~r/CHECK\s*\(\s*\(\s*revoked_at\s+IS\s+NULL\s*\)\s*=\s*\(\s*revoked_by\s+IS\s+NULL\s*\)\s*\)/i
    end

    test "ciphertext is TEXT (a SecretBox v2 blob), never a plaintext column" do
      sql = up()
      refute sql =~ ~r/\bplaintext\b/i
      refute sql =~ ~r/\bvalue\s+TEXT\b/i
    end
  end

  describe "AC2: immutability trigger (ADR-031 pattern)" do
    test "a plpgsql trigger function raises restrict_violation with a pinned search_path" do
      sql = up()
      assert sql =~ ~r/CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+\w+\s*\(\s*\)\s+RETURNS\s+TRIGGER/i
      assert sql =~ ~r/LANGUAGE\s+plpgsql/i
      assert sql =~ ~r/SET\s+search_path\s*=\s*pg_catalog\s*,\s*public/i
      assert sql =~ ~r/ERRCODE\s*=\s*'restrict_violation'/i
    end

    test "the function knows the single allowed transition (revoked_at / revoked_by)" do
      sql = up()
      assert sql =~ "revoked_at"
      assert sql =~ "revoked_by"
      assert sql =~ ~r/\bOLD\b/
      assert sql =~ ~r/\bNEW\b/
    end

    test "BEFORE UPDATE row trigger on secret_versions" do
      assert Enum.any?(triggers(up()), fn t ->
               t =~ ~r/\bBEFORE\b.*\bUPDATE\b.*\bON\s+secret_versions\b.*FOR\s+EACH\s+ROW/i
             end)
    end

    test "BEFORE DELETE row trigger on secret_versions" do
      assert Enum.any?(triggers(up()), fn t ->
               t =~ ~r/\bBEFORE\b.*\bDELETE\b.*\bON\s+secret_versions\b.*FOR\s+EACH\s+ROW/i
             end)
    end

    test "BEFORE TRUNCATE statement-level trigger on secret_versions" do
      # (TRUNCATE triggers are statement-level by definition; `FOR EACH STATEMENT` may be
      # spelled out or omitted, but `FOR EACH ROW` is invalid for TRUNCATE.)
      assert Enum.any?(triggers(up()), fn t ->
               t =~ ~r/\bBEFORE\b.*\bTRUNCATE\b.*\bON\s+secret_versions\b/i and
                 not (t =~ ~r/FOR\s+EACH\s+ROW/i)
             end)
    end

    test "no trigger is disabled and no RLS escape hatch / purge function is created" do
      sql = up()
      refute sql =~ ~r/DISABLE\s+TRIGGER/i
      refute sql =~ ~r/CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+\w*(purge|delete|erase)\w*/i
    end
  end

  describe "AC2: grants (MigrationsGrantTest convention)" do
    test "GRANT SELECT, INSERT, UPDATE ON secrets TO nebu_app" do
      assert up() =~ ~r/GRANT\s+SELECT\s*,\s*INSERT\s*,\s*UPDATE\s+ON\s+secrets\s+TO\s+nebu_app/i
    end

    test "GRANT SELECT, INSERT, UPDATE ON secret_versions TO nebu_app" do
      assert up() =~ ~r/GRANT\s+SELECT\s*,\s*INSERT\s*,\s*UPDATE\s+ON\s+secret_versions\s+TO\s+nebu_app/i
    end

    test "no DELETE / TRUNCATE / ALL grant anywhere" do
      sql = up()
      refute sql =~ ~r/GRANT[^;]*\bDELETE\b/i
      refute sql =~ ~r/GRANT[^;]*\bTRUNCATE\b/i
      refute sql =~ ~r/GRANT\s+ALL\b/i
      refute sql =~ ~r/GRANT[^;]*ON\s+ALL\s+TABLES/i
    end

    test "has no serial/identity column (so no sequence grant is needed)" do
      refute up() =~ ~r/\bBIGSERIAL\b|\bSERIAL\b|\bGENERATED\s+ALWAYS\s+AS\s+IDENTITY\b|\bCREATE\s+SEQUENCE\b/i
    end
  end

  describe "AC2: down migration" do
    test "drops both tables and the trigger function(s)" do
      sql = down()
      assert sql =~ ~r/DROP\s+TABLE\s+(?:IF\s+EXISTS\s+)?secret_versions\b/i
      assert sql =~ ~r/DROP\s+TABLE\s+(?:IF\s+EXISTS\s+)?secrets\b/i
      assert sql =~ ~r/DROP\s+FUNCTION\b/i
    end

    test "contains no GRANT statement" do
      refute down() =~ ~r/GRANT\s+.+\s+TO\s+nebu_app/i
      refute down() =~ ~r/\bGRANT\b/i
    end
  end
end
