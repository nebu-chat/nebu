defmodule Nebu.Secrets.StatusCreatedAtTest do
  @moduledoc """
  ATDD for story `secrets-module/media-storage-consumes-secrets`, AC9.5: `Nebu.Secrets` gets the minimum API the credential
  binding needs, without any path that returns a value.

  Pinned (the story says "for example"): `Nebu.Secrets.status/1` (and with it `list/0`) carries `created_at`, the creation
  time (`DateTime`) of the ACTIVE version: `nil` for the ENV source and for an unset secret. Stores hand it through their
  resolution map under `:created_at` (`Nebu.Secrets.Store` contract; `StorageSecretsSupport.FakeDbStore` does, the real
  `Nebu.Secrets.Store.Db` must read `secret_versions.created_at`, proven against PostgreSQL in
  `Nebu.Media.StorageSecretsIntegrationTest`).

  DB-free: ENV store and the fake DB store behind the resolution chain. The existing `Nebu.Secrets.FetchStatusTest` pins the
  key set of status/1: it has to learn `:created_at` (see the old-tests inventory).
  """
  use ExUnit.Case, async: false

  Code.require_file("../media/storage_admin_target_support.exs", __DIR__)
  Code.require_file("../media/storage_secrets_support.exs", __DIR__)

  import Nebu.Secrets.TestSupport, only: [contains?: 2]

  alias Nebu.Media.StorageSecretsSupport, as: SS
  alias Nebu.Secrets

  @akid_name "media.storage.access_key_id"

  setup do
    SS.isolate!()
    :ok
  end

  describe "AC9.5: status/1 exposes created_at of the active version" do
    @tag ac: "ac9-5-status-created-at-db"
    test "database source: created_at is the creation time of the active version" do
      SS.chain!([SS.fake_db_store()])
      SS.fake_db!(%{@akid_name => SS.db_version(7, "db-value-canary-1001", SS.at(12))})

      status = Secrets.status(@akid_name)

      assert status.source == :db
      assert status.version == 7
      assert status.created_at == SS.at(12)
    end

    @tag ac: "ac9-5-status-created-at-db"
    test "list/0 carries created_at in every status map" do
      SS.chain!([SS.fake_db_store()])
      SS.fake_db!(%{@akid_name => SS.db_version(1, "db-value-canary-1002", SS.at(3))})

      for entry <- Secrets.list() do
        assert Map.has_key?(entry.status, :created_at), "#{entry.name}: status has no created_at"
      end

      media = Enum.find(Secrets.list(), &(&1.name == @akid_name))
      assert media.status.created_at == SS.at(3)
    end

    @tag ac: "ac9-5-status-created-at-env-and-unset"
    test "ENV source and unset secret: created_at is nil (an environment value has no version time)" do
      assert Map.fetch(Secrets.status(@akid_name), :created_at) == {:ok, nil}
      assert Secrets.status(@akid_name).source == :unset

      SS.env_secrets!(%{akid: "ENVAKIDCANARY1003", secret: "env-secret-canary-1003"})

      status = Secrets.status(@akid_name)
      assert status.source == :env
      assert Map.fetch(status, :created_at) == {:ok, nil}
    end

    @tag ac: "ac9-5-status-created-at-follows-the-winning-store"
    test "with the chain [Env, Db] ENV wins and so does its (nil) created_at; with [Db, Env] the DB version time wins" do
      SS.fake_db!(%{@akid_name => SS.db_version(2, "db-value-canary-1004", SS.at(5))})
      Nebu.Secrets.TestSupport.set_env!(SS.secrets_env(%{akid: "ENVAKIDCANARY1004"}))

      SS.chain!([Nebu.Secrets.TestSupport.env_store(), SS.fake_db_store()])
      assert %{source: :env, created_at: nil} = Secrets.status(@akid_name)

      SS.chain!([SS.fake_db_store(), Nebu.Secrets.TestSupport.env_store()])
      assert %{source: :db, created_at: created_at} = Secrets.status(@akid_name)
      assert created_at == SS.at(5)
    end
  end

  describe "AC9.5: no path that returns a value" do
    @tag ac: "ac9-5-no-value-in-status"
    test "status/1 and list/0 never contain the cleartext, the fetch result is a redacted handle" do
      value = "db-value-canary-1005"
      SS.chain!([SS.fake_db_store()])
      SS.fake_db!(%{@akid_name => SS.db_version(1, value, SS.at(1))})

      assert %{created_at: %DateTime{}} = Secrets.status(@akid_name)
      refute contains?(Secrets.status(@akid_name), value)
      refute contains?(Secrets.list(), value)

      assert {:ok, secret} = Secrets.fetch(@akid_name)
      refute inspect(secret) =~ value
      assert Nebu.Secrets.Secret.expose(secret) == value
    end
  end
end
