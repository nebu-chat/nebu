defmodule Nebu.Media.StorageSecretsNoLegacyEnvTest do
  @moduledoc """
  ATDD for story `secrets-module/media-storage-consumes-secrets`, AC6 (no compatibility aliases).

  `NEBU_MEDIA_STORAGE_ACCESS_KEY[_FILE]` / `NEBU_MEDIA_STORAGE_SECRET_KEY[_FILE]` are removed from `server/config/runtime.exs`,
  `Nebu.Media.StorageConfig` (the env reader seam included) and every consumer under `server/lib`. The deployment templates of
  this repo (`docker-compose.yml`, `deploy/tofu/examples/*/cloud-init.tftpl`, `docs/architecture/07-deployment.md`) use
  `SECRETS_VAL_MEDIA_STORAGE_ACCESS_KEY_ID[_FILE]` / `SECRETS_VAL_MEDIA_STORAGE_SECRET_ACCESS_KEY[_FILE]` (`_FILE` with a path
  under `/run/secrets`). The `[Unreleased]` section of `CHANGELOG.md` lists the exact variable renames.

  Two techniques (like `NeutralMediaStorageEnvNamesTest`): the REAL `config/runtime.exs` is evaluated with
  `Config.Reader.read!/2` under a patched OS environment (behaviour: a legacy variable, even one that points to a missing file,
  neither aborts the boot nor reaches the config), and the files are scanned for the old names (a line that starts with `#`
  does not count; documentation strings do, so a stale `@doc` / `@moduledoc` mention has to be rewritten too).

  No database, no network.
  """
  use ExUnit.Case, async: false

  Code.require_file("storage_secrets_support.exs", __DIR__)

  alias Nebu.Media.StorageSecretsSupport, as: SS

  @runtime Path.expand("../../../config/runtime.exs", __DIR__)

  @required_env %{
    "NEBU_DB_URL" => "postgresql://u:p@localhost:5432/atdd",
    "NEBU_PII_ENCRYPTION_KEY" => String.duplicate("ab", 32),
    "NEBU_ADMIN_SECRET_KEY_BASE" => String.duplicate("k", 64)
  }
  @other_env ~w(CLUSTER_STRATEGY KUBERNETES_NAMESPACE KUBERNETES_SELECTOR KUBERNETES_SERVICE_NAME)

  # old name => its replacement
  @renames [
    {"NEBU_MEDIA_STORAGE_ACCESS_KEY", "SECRETS_VAL_MEDIA_STORAGE_ACCESS_KEY_ID"},
    {"NEBU_MEDIA_STORAGE_ACCESS_KEY_FILE", "SECRETS_VAL_MEDIA_STORAGE_ACCESS_KEY_ID_FILE"},
    {"NEBU_MEDIA_STORAGE_SECRET_KEY", "SECRETS_VAL_MEDIA_STORAGE_SECRET_ACCESS_KEY"},
    {"NEBU_MEDIA_STORAGE_SECRET_KEY_FILE", "SECRETS_VAL_MEDIA_STORAGE_SECRET_ACCESS_KEY_FILE"}
  ]

  # an old credential variable (also quoted forms like "NEBU_MEDIA_STORAGE_ACCESS_KEY_FILE") or the old wildcard spelling
  @old_name ~r/NEBU_MEDIA_STORAGE_(ACCESS_KEY|SECRET_KEY)|NEBU_MEDIA_STORAGE_\*_FILE/

  defp scoped?(name), do: String.starts_with?(name, "NEBU_") or String.starts_with?(name, "SECRETS_") or name in @other_env

  defp read_runtime, do: Config.Reader.read!(@runtime, env: :prod, target: :host)

  defp raised(fun) do
    fun.()
    nil
  rescue
    e -> e
  end

  defp lines_with_old_names(text), do: text |> String.split("\n") |> Enum.filter(&Regex.match?(@old_name, &1))

  describe "AC6: behaviour of config/runtime.exs" do
    setup do
      snapshot = for {name, value} <- System.get_env(), scoped?(name), do: {name, value}

      on_exit(fn ->
        for {name, _} <- System.get_env(), scoped?(name), do: System.delete_env(name)
        for {name, value} <- snapshot, do: System.put_env(name, value)
      end)

      for {name, _} <- System.get_env(), scoped?(name), do: System.delete_env(name)
      for {name, value} <- @required_env, do: System.put_env(name, value)
      :ok
    end

    @tag ac: "ac6-runtime-exs-does-not-read-the-old-variables"
    test "an unreadable NEBU_MEDIA_STORAGE_*_KEY_FILE does not abort the boot and no old value reaches the config" do
      System.put_env("NEBU_MEDIA_STORAGE_ACCESS_KEY_FILE", "/nonexistent/legacy-access-key-file-0901")
      System.put_env("NEBU_MEDIA_STORAGE_SECRET_KEY_FILE", "/nonexistent/legacy-secret-key-file-0901")

      assert raised(fn -> read_runtime() end) == nil, "the removed variables are not read, so a missing file cannot abort the boot"
    end

    @tag ac: "ac6-runtime-exs-does-not-read-the-old-variables"
    test "legacy credential values and SECRETS_VAL_* values never appear in the boot-time config" do
      System.put_env("NEBU_MEDIA_STORAGE_ACCESS_KEY", "LEGACYAKIDCANARY0902")
      System.put_env("NEBU_MEDIA_STORAGE_SECRET_KEY", "legacy-secret-canary-0902")
      System.put_env("SECRETS_VAL_MEDIA_STORAGE_ACCESS_KEY_ID", "SECRETSAKIDCANARY0902")
      System.put_env("SECRETS_VAL_MEDIA_STORAGE_SECRET_ACCESS_KEY", "secrets-secret-canary-0902")

      config = read_runtime()
      printed = inspect(config, limit: :infinity, printable_limit: :infinity)

      for value <- ["LEGACYAKIDCANARY0902", "legacy-secret-canary-0902", "SECRETSAKIDCANARY0902", "secrets-secret-canary-0902"] do
        refute printed =~ value, "a credential value ended up in the boot-time config"
      end
    end
  end

  describe "AC6: no consumer of the old names" do
    @tag ac: "ac6-no-old-names-in-runtime-exs"
    test "config/runtime.exs does not mention the old credential variables" do
      assert lines_with_old_names(SS.read_code!("server/config/runtime.exs")) == []
    end

    @tag ac: "ac6-no-old-names-in-lib"
    test "no file under server/lib mentions an old credential variable (StorageConfig and its env reader seam included)" do
      offenders =
        for path <- Path.wildcard(SS.repo_path("server/lib/**/*.{ex,heex}")),
            relative = Path.relative_to(path, SS.repo_path("")),
            lines = lines_with_old_names(SS.read_code!(relative)),
            lines != [] do
          {relative, Enum.map(lines, &String.trim/1)}
        end

      assert offenders == [], "old variable names are still referenced: #{inspect(offenders)}"
    end

    @tag ac: "ac6-no-old-names-in-lib"
    test "StorageConfig no longer reads a credential file itself (the Secrets module does)" do
      code = SS.read_code!("server/lib/nebu/media/storage_config.ex")

      refute code =~ "resolve_env_secret"
      refute code =~ "File.read"
    end
  end

  describe "AC6: the deployment templates of this repo use SECRETS_VAL_MEDIA_STORAGE_*" do
    for {label, relative} <- [
          {"docker-compose.yml", "docker-compose.yml"},
          {"StackIT cloud-init", "deploy/tofu/examples/stackit/cloud-init.tftpl"},
          {"UpCloud cloud-init", "deploy/tofu/examples/upcloud/cloud-init.tftpl"}
        ] do
      @tag ac: "ac6-templates-use-secrets-val"
      test "#{label}: the credential files are wired as SECRETS_VAL_*_FILE under /run/secrets, the old names are gone" do
        code = SS.read_code!(unquote(relative))

        assert lines_with_old_names(code) == [], "#{unquote(relative)} still sets an old variable"

        assert code =~ ~r{SECRETS_VAL_MEDIA_STORAGE_ACCESS_KEY_ID_FILE:\s*"?/run/secrets/\S+}
        assert code =~ ~r{SECRETS_VAL_MEDIA_STORAGE_SECRET_ACCESS_KEY_FILE:\s*"?/run/secrets/\S+}
      end
    end

    @tag ac: "ac6-deployment-doc-uses-secrets-val"
    test "docs/architecture/07-deployment.md documents the new names; an old name only appears with a removal note" do
      doc = File.read!(SS.repo_path("docs/architecture/07-deployment.md"))

      assert doc =~ "SECRETS_VAL_MEDIA_STORAGE_ACCESS_KEY_ID"
      assert doc =~ "SECRETS_VAL_MEDIA_STORAGE_SECRET_ACCESS_KEY"

      for line <- lines_with_old_names(doc) do
        assert line =~ ~r/removed|renamed|no longer|ignored|replaced|replaces/i,
               "the deployment doc names an old variable as if it were current: #{String.trim(line)}"
      end
    end
  end

  describe "AC6: the release note lists the exact renames" do
    @tag ac: "ac6-changelog-lists-the-renames"
    test "the [Unreleased] section of CHANGELOG.md names every old variable with its replacement on one line" do
      changelog = File.read!(SS.repo_path("CHANGELOG.md"))
      [_head, after_unreleased] = String.split(changelog, "## [Unreleased]", parts: 2)
      [unreleased | _] = String.split(after_unreleased, ~r/\n## \[/, parts: 2)
      lines = unreleased |> String.split("\n") |> Enum.map(&String.replace(&1, ~r/\s+/, " "))

      for {old, new} <- @renames do
        old_re = Regex.compile!(Regex.escape(old) <> "(?![A-Z_])")
        new_re = Regex.compile!(Regex.escape(new) <> "(?![A-Z_])")

        assert Enum.any?(lines, &(Regex.match?(old_re, &1) and Regex.match?(new_re, &1))),
               "no line of [Unreleased] maps #{old} to #{new}"
      end

      assert unreleased =~ "media.storage.access_key_id"
      assert unreleased =~ "media.storage.secret_access_key"
    end
  end
end
