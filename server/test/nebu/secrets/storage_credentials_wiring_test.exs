defmodule Nebu.Secrets.StorageCredentialsWiringTest do
  @moduledoc """
  ATDD (DB-free) for story `secrets-module/media-storage-consumes-secrets`: the parts of AC5 and AC9.1 that are visible
  without PostgreSQL.

  Design decision (coordinator): the AC5 import does NOT run in `Nebu.Release.migrate/0` (it starts no application and no
  `Nebu.Repo`, so `Nebu.Secrets.put/3` would silently do nothing). It runs as a supervised `restart: :temporary` Task child
  started right after `Nebu.Repo` in `Nebu.Application` (like `Nebu.Secrets.Boot.audit_conflicts/0`), on EVERY boot
  (idempotent), with bounded DB retries. `Release.migrate/0` only applies the SQL migrations.

    * source scan of application.ex: the child sits in `repo_children/0` (only started when the Repo is configured), after
      `Nebu.Repo` and before Oban, runs `Nebu.Secrets.Migration.StorageCredentials.run/0` and is `restart: :temporary`;
      release.ex does not call it;
    * `run/0` never aborts the boot: with no `Nebu.Repo` (unit environment, tag `:no_repo`) it returns `:ok` and logs exactly
      ONE warning that names the migration, no `[error]`, no value. The retry knobs are app env of `:nebu`
      (`:secrets_migration_db_attempts`, `:secrets_migration_db_retry_ms`; the tests set 1 / 0), so a missing DB costs no time;
    * the new SQL migration(s) after `000065`: `media_storage_config.target_changed_at` (nullable `TIMESTAMPTZ`, AC9.1) with
      a working down migration, and `COMMENT ON COLUMN` marking `access_key_encrypted` / `secret_key_encrypted` deprecated
      (AC5, the columns stay).
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  Code.require_file("storage_admin_target_support.exs", Path.expand("../media", __DIR__))
  Code.require_file("storage_secrets_support.exs", Path.expand("../media", __DIR__))

  alias Nebu.Media.StorageAdminTargetSupport, as: T
  alias Nebu.Media.StorageSecretsSupport, as: SS
  alias Nebu.Secrets.Migration.StorageCredentials

  @migrations_dir Path.expand("../../../priv/migrations", __DIR__)

  # every migration file after 000065_secrets
  defp new_migrations do
    @migrations_dir
    |> Path.join("*.sql")
    |> Path.wildcard()
    |> Enum.filter(fn path ->
      case Integer.parse(Path.basename(path)) do
        {version, "_" <> _} -> version > 65
        _ -> false
      end
    end)
  end

  defp code(sql), do: sql |> String.split("\n") |> Enum.map(&Regex.replace(~r/--.*$/, &1, "")) |> Enum.join("\n")

  describe "AC5: the import is a supervised boot task after the Repo" do
    defp repo_children_body do
      source = SS.read_code!("server/lib/nebu/application.ex")
      [_before, from_fun] = String.split(source, "defp repo_children do", parts: 2)
      [body | _] = String.split(from_fun, "\n  end\n", parts: 2)
      body
    end

    @tag ac: "ac5-boot-task-after-the-repo"
    test "repo_children/0 starts a restart: :temporary Task that runs StorageCredentials.run/0 after Nebu.Repo and before Oban" do
      body = repo_children_body()

      {repo_at, _} = :binary.match(body, "Nebu.Repo,")
      {task_at, _} = :binary.match(body, "Nebu.Secrets.Migration.StorageCredentials")
      {oban_at, _} = :binary.match(body, "{Oban")

      assert repo_at < task_at and task_at < oban_at, "the task is started right after Nebu.Repo (and before Oban)"

      spec = binary_part(body, task_at, min(200, byte_size(body) - task_at))
      assert spec =~ ":run", "the child calls run/0"
      assert spec =~ "restart: :temporary", "once per boot, a failure never affects the supervisor"
      assert body =~ "Application.get_env(:nebu, Nebu.Repo)", "only started when the Repo is configured (pure unit runs start nothing)"
    end

    @tag ac: "ac5-boot-task-after-the-repo"
    test "Release.migrate/0 only applies SQL migrations: it does not call the credential import" do
      source = SS.read_code!("server/lib/nebu/release.ex")

      refute source =~ "StorageCredentials", "migrate/0 starts no application and no Repo, the import cannot run there"
    end

    @tag ac: "ac5-migration-function-exists"
    test "the module exports run/0" do
      assert Code.ensure_loaded?(StorageCredentials), "Nebu.Secrets.Migration.StorageCredentials does not exist"
      assert function_exported?(StorageCredentials, :run, 0)
    end

    @tag :no_repo
    @tag ac: "ac5-migration-never-aborts-the-boot"
    test "without a database run/0 returns :ok (never raises) and logs exactly one warning naming the migration, no error, no value" do
      assert Process.whereis(Nebu.Repo) == nil, "this test needs a unit environment without a database"
      SS.isolate!()
      T.put_env_scoped(:nebu, :secrets_migration_db_attempts, 1)
      T.put_env_scoped(:nebu, :secrets_migration_db_retry_ms, 0)

      log = capture_log([level: :debug], fn -> send(self(), {:result, StorageCredentials.run()}) end)

      assert_received {:result, :ok}
      warnings = Regex.scan(~r/\[warning\][^\n]*/, log)
      assert length(warnings) == 1, "exactly one warning line, got: #{log}"
      assert hd(hd(warnings)) =~ "Nebu.Secrets.Migration.StorageCredentials"
      assert hd(hd(warnings)) =~ ~r/unavailable|unreachable|skipp/i
      refute log =~ ~r/\[error\]/, "an unavailable database is a warning, not an error: #{log}"
    end
  end

  describe "AC9.1 / AC5: SQL migrations after 000065" do
    @tag ac: "ac9-1-migration-adds-target-changed-at"
    test "one new up/down pair adds media_storage_config.target_changed_at as a nullable TIMESTAMPTZ and the down drops it" do
      ups = Enum.filter(new_migrations(), &(String.ends_with?(&1, ".up.sql") and File.read!(&1) =~ "target_changed_at"))
      assert [up] = ups, "exactly one new up migration adds target_changed_at"
      down = String.replace_suffix(up, ".up.sql", ".down.sql")
      assert File.exists?(down), "the down migration exists"

      up_sql = code(File.read!(up))
      down_sql = code(File.read!(down))

      assert up_sql =~ ~r/ALTER\s+TABLE\s+media_storage_config\s+ADD\s+COLUMN\s+(IF\s+NOT\s+EXISTS\s+)?target_changed_at\s+TIMESTAMPTZ/i
      refute up_sql =~ ~r/target_changed_at\s+TIMESTAMPTZ\s+NOT\s+NULL/i, "the column is nullable: NULL means no change was ever recorded"
      refute up_sql =~ ~r/target_changed_at[^,;]*DEFAULT/i, "no default: existing rows must stay NULL"
      assert down_sql =~ ~r/DROP\s+COLUMN\s+(IF\s+EXISTS\s+)?target_changed_at/i
    end

    @tag ac: "ac5-columns-kept-and-marked-deprecated"
    test "the old credential columns are commented as deprecated and are not dropped in this release" do
      up_sql = new_migrations() |> Enum.filter(&String.ends_with?(&1, ".up.sql")) |> Enum.map_join("\n", &(&1 |> File.read!() |> code()))

      for column <- ["access_key_encrypted", "secret_key_encrypted"] do
        assert up_sql =~ ~r/COMMENT\s+ON\s+COLUMN\s+media_storage_config\.#{column}\s+IS\s+'[^']*deprecated[^']*'/i,
               "#{column} needs a COMMENT ... deprecated"

        refute up_sql =~ ~r/DROP\s+COLUMN\s+(IF\s+EXISTS\s+)?#{column}/i, "#{column} is dropped in a follow-up, not here"
      end
    end
  end
end
