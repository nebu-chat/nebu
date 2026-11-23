defmodule Nebu.Media.StorageSecretsRegistryTest do
  @moduledoc """
  ATDD for story `secrets-module/media-storage-consumes-secrets`, AC1 (registered secrets).

  `media.storage.access_key_id` and `media.storage.secret_access_key` are registered in `Nebu.Secrets.Registry` as `required`
  secrets of type `:string` (module `media`, function `storage`) in the PRODUCTION declaration list (not only through the
  test-only declarations of config/test.exs). The boot checks still pass for an installation whose ENV provides both
  (`SECRETS_VAL_MEDIA_STORAGE_*`, plain or `_FILE`): the variables map to a registered secret, so the startup scan does not
  warn about them.

  DB-free. Red until the registry declares the two secrets.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  Code.require_file("storage_admin_target_support.exs", __DIR__)
  Code.require_file("storage_secrets_support.exs", __DIR__)

  alias Nebu.Media.StorageSecretsSupport, as: SS
  alias Nebu.Secrets
  alias Nebu.Secrets.Boot
  alias Nebu.Secrets.Registry
  alias Nebu.Secrets.Store.Env
  alias Nebu.Secrets.TestSupport, as: S

  setup do
    SS.isolate!()
    :ok
  end

  describe "AC1: the registry declares both credentials" do
    @tag ac: "ac1-registered-secrets"
    test "both names are registered, required, of type :string, in module media / function storage" do
      for name <- SS.names() do
        assert {:ok, entry} = Registry.lookup(name), "#{name} is not registered"
        assert entry.name == name
        assert entry.type == :string
        assert entry.required == true
        assert entry.max_size >= 128
        assert String.trim(entry.label) != ""
        assert ["media", "storage", _last] = String.split(name, ".")
      end
    end

    @tag ac: "ac1-registered-secrets"
    test "each name appears exactly once in Registry.all/0" do
      all_names = Enum.map(Registry.all(), & &1.name)

      for name <- SS.names() do
        assert Enum.count(all_names, &(&1 == name)) == 1, "#{name} must be declared exactly once"
      end
    end

    @tag ac: "ac1-production-declarations"
    test "the names are in the PRODUCTION declaration list of registry.ex, not supplied by the test-only extras" do
      source = File.read!(SS.repo_path("server/lib/nebu/secrets/registry.ex"))

      [_before, from_production] = String.split(source, "@production_declarations", parts: 2)
      [production_block | _] = String.split(from_production, "@e2e_declarations", parts: 2)

      for name <- SS.names() do
        assert production_block =~ ~s("#{name}"), "#{name} must be declared in @production_declarations"
      end

      extras = Application.get_env(:nebu, :secrets_extra_declarations, [])

      for name <- SS.names() do
        refute Enum.any?(extras, &(&1.name == name)), "#{name} must not come from config/test.exs"
      end
    end

    @tag ac: "ac1-status-of-registered-secrets"
    test "status/1 knows both names: unset without ENV, source :env with ENV (no ArgumentError for an unregistered name)" do
      for name <- SS.names() do
        assert %{source: :unset} = Secrets.status(name)
      end

      SS.env_secrets!(%{akid: "AKIDREGISTRY0001", secret: "registry-secret-0001"})

      assert %{source: :env} = Secrets.status(SS.akid_name())
      assert %{source: :env} = Secrets.status(SS.secret_name())
    end
  end

  describe "AC1: boot with the ENV provided" do
    @tag ac: "ac1-boot-validation-passes"
    test "Boot.verify!/0 passes and the startup scan does not call the SECRETS_VAL_MEDIA_STORAGE_* variables unmapped" do
      SS.env_secrets!(%{akid: "AKIDBOOT0001", secret: "boot-secret-0001"})
      assert {:ok, _entry} = Registry.lookup(SS.akid_name()), "the secrets must be registered for the scan to map them"

      log = capture_log([level: :debug], fn -> assert :ok = Boot.verify!() end)

      refute log =~ "maps to no registered secret", "the variables of the two media secrets must map to registered secrets: #{log}"
      refute log =~ "AKIDBOOT0001"
      refute log =~ "boot-secret-0001"
      assert S.env_var(SS.akid_name()) == "SECRETS_VAL_MEDIA_STORAGE_ACCESS_KEY_ID"
      assert S.env_var(SS.secret_name()) == "SECRETS_VAL_MEDIA_STORAGE_SECRET_ACCESS_KEY"
    end

    @tag ac: "ac1-env-variable-names"
    test "the ENV store maps the plain and the _FILE variables of both secrets, and no other spelling" do
      scan =
        Env.scan(%{
          "SECRETS_VAL_MEDIA_STORAGE_ACCESS_KEY_ID" => "x",
          "SECRETS_VAL_MEDIA_STORAGE_SECRET_ACCESS_KEY_FILE" => "/run/secrets/s3_secret_key",
          # the removed names / near misses are no aliases
          "SECRETS_VAL_MEDIA_STORAGE_ACCESS_KEY" => "x",
          "SECRETS_VAL_MEDIA_STORAGE_SECRET_KEY" => "x"
        })

      assert Enum.sort(Map.keys(scan.mapped)) == Enum.sort(SS.names())
      assert scan.mapped[SS.akid_name()].plain == "SECRETS_VAL_MEDIA_STORAGE_ACCESS_KEY_ID"
      assert scan.mapped[SS.secret_name()].file == "SECRETS_VAL_MEDIA_STORAGE_SECRET_ACCESS_KEY_FILE"

      assert Enum.sort(scan.unmapped) ==
               Enum.sort(["SECRETS_VAL_MEDIA_STORAGE_ACCESS_KEY", "SECRETS_VAL_MEDIA_STORAGE_SECRET_KEY"])
    end

    @tag ac: "ac1-fetch-from-env"
    test "fetch/1 returns each credential from its ENV variable (plain and _FILE, trailing newline stripped)" do
      files = %{"/run/secrets/s3_secret_key" => {:ok, "file-secret-0002\n"}}
      S.set_files!(files)
      SS.env_secrets!(%{akid: "AKIDFETCH0002", secret_file: "/run/secrets/s3_secret_key"})

      assert {:ok, akid} = Secrets.fetch(SS.akid_name())
      assert {:ok, secret} = Secrets.fetch(SS.secret_name())
      assert Nebu.Secrets.Secret.expose(akid) == "AKIDFETCH0002"
      assert Nebu.Secrets.Secret.expose(secret) == "file-secret-0002"
    end
  end
end
