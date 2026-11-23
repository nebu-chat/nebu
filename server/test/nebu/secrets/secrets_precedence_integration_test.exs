defmodule Nebu.Secrets.PrecedenceIntegrationTest do
  @moduledoc """
  RED-phase ATDD integration tests for story `secrets-foundation` (epic `secrets-module`,
  ADR-033 §3/§5). The DB-backed halves of AC6, AC8, AC9 and AC12:

    * AC6  - precedence: ENV wins by default; `SECRETS_ALLOW_ENV_OVERWRITE=true` makes the DB's
             active version win; `status/1` reports `%{source, version, fingerprint, not_after,
             writable?}` for each source; an empty ENV value falls through to the DB
    * AC8  - the chain order is configuration: swapping `stores: [Env, Db]` <-> `[Db, Env]`
             changes the result of `fetch/1` without any code change
    * AC5/AC6 - an unreadable ENV `_FILE` does NOT fall through to the DB (`:store_unavailable`)
    * AC9  - the ETS cache holds the DB store's raw rows (ciphertext + metadata) of ACTIVE
             versions only - never plaintext, never a revoked or superseded version's ciphertext
    * AC12 - the fingerprint of equal plaintexts is equal across ENV and DB and never logged

  Uses `test.alpha.hyphen-key` (ENV variable `SECRETS_VAL_TEST_ALPHA_HYPHEN_KEY`) so the
  `-`/`_` mapping is exercised end to end. Rows are never deleted; versions are relative.

  Needs `make test-integration`; excluded from unit runs.
  """

  use ExUnit.Case, async: false

  @moduletag :integration

  import ExUnit.CaptureLog
  import Nebu.Secrets.TestSupport

  alias Nebu.Secrets
  alias Nebu.Secrets.Secret

  @name "test.alpha.hyphen-key"
  @var "SECRETS_VAL_TEST_ALPHA_HYPHEN_KEY"
  @table :nebu_secrets_cache

  setup do
    ensure_repo!()
    isolate!()
    # seed a DB value while ENV is empty (default chain: ENV first, then DB)
    config!(stores: [env_store(), db_store()])
    db_value = "db-value-" <> unique_value("prec")
    assert {:ok, %{version: v, fingerprint: fp}} = Secrets.put(@name, db_value, admin_actor())
    {:ok, db_value: db_value, db_version: v, db_fp: fp}
  end

  defp dump, do: :ets.tab2list(@table)

  # wait until the cache process has handled everything queued for it
  defp settle, do: :sys.get_state(Process.whereis(Nebu.Secrets.Cache))

  defp plaintext_of(name) do
    assert {:ok, secret} = Secrets.fetch(name)
    Secret.expose(secret)
  end

  describe "AC6: default precedence (ENV wins)" do
    test "ENV set + DB set: fetch returns ENV; status is :env / version nil / writable? false", %{db_fp: _} do
      env_value = "env-value-" <> unique_value("prec")
      set_env!(%{@var => env_value})

      assert plaintext_of(@name) == env_value

      assert Secrets.status(@name) == %{
               source: :env,
               version: nil,
               fingerprint: fingerprint(env_value),
               not_after: nil,
               created_at: nil,
               writable?: false
             }
    end

    test "ENV set: put is {:error, :env_authoritative} and the DB active version is untouched",
         %{db_version: v} do
      set_env!(%{@var => unique_value("prec-env")})

      assert Secrets.put(@name, "attempted-prec", admin_actor()) == {:error, :env_authoritative}
      assert active_version(@name) == v
      assert max_version(@name) == v
    end

    test "ENV unset: the DB value is used; status is :db with the active version", %{
      db_value: db_value,
      db_version: v,
      db_fp: fp
    } do
      assert plaintext_of(@name) == db_value

      assert %{
               source: :db,
               version: ^v,
               fingerprint: ^fp,
               not_after: nil,
               created_at: %DateTime{},
               writable?: true
             } = Secrets.status(@name)
    end

    test "an empty ENV value counts as unset and falls through to the DB", %{db_value: db_value} do
      set_env!(%{@var => ""})

      assert plaintext_of(@name) == db_value
      assert Secrets.status(@name).source == :db
    end

    test "an ENV _FILE value wins over the DB; its trailing newline is stripped" do
      set_env!(%{@var <> "_FILE" => "/run/secrets/prec"})
      set_files!(%{"/run/secrets/prec" => {:ok, "file-value-prec\n"}})

      assert plaintext_of(@name) == "file-value-prec"
      assert Secrets.status(@name).source == :env
    end

    test "an unreadable ENV _FILE does NOT fall through to the DB (no silent credential substitution)" do
      set_env!(%{@var <> "_FILE" => "/run/secrets/missing-prec"})
      set_files!(%{"/run/secrets/missing-prec" => {:error, :enoent}})

      assert Secrets.fetch(@name) == {:error, :store_unavailable}
    end
  end

  describe "AC6: SECRETS_ALLOW_ENV_OVERWRITE=true (DB wins)" do
    setup do
      config!(allow_env_overwrite: true)
      :ok
    end

    test "the default chain becomes [Db, Env]" do
      assert Nebu.Secrets.Config.stores() == [db_store(), env_store()]
    end

    test "ENV set + DB set: fetch returns the DB value; status is :db and writable", %{
      db_value: db_value,
      db_version: v,
      db_fp: fp
    } do
      set_env!(%{@var => "env-value-loses-" <> unique_value("prec")})

      assert plaintext_of(@name) == db_value

      assert %{
               source: :db,
               version: ^v,
               fingerprint: ^fp,
               not_after: nil,
               created_at: %DateTime{},
               writable?: true
             } = Secrets.status(@name)
    end

    test "put succeeds and the new DB version overrides the ENV value" do
      set_env!(%{@var => "env-value-seed-" <> unique_value("prec")})
      new_value = "db-value-new-" <> unique_value("prec")

      assert {:ok, %{version: v}} = Secrets.put(@name, new_value, admin_actor())
      assert plaintext_of(@name) == new_value
      assert Secrets.status(@name).version == v
    end

    test "the ENV value is only used while the DB has no active version (secret seeded via ENV)" do
      # a registered secret that never had a DB version in these tests
      env_value = "env-seed-" <> unique_value("prec")
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_EXACT" => env_value})

      assert plaintext_of("test.alpha.exact") == env_value
      assert Secrets.status("test.alpha.exact").source == :env
      # ENV is not authoritative here: a put is allowed
      assert Secrets.status("test.alpha.exact").writable? == true
    end
  end

  describe "AC8: the chain order is configuration (no code change)" do
    test "explicit stores: [Env, Db] vs [Db, Env] flip the fetch result", %{db_value: db_value} do
      env_value = "env-value-order-" <> unique_value("prec")
      set_env!(%{@var => env_value})

      config!(stores: [env_store(), db_store()])
      assert plaintext_of(@name) == env_value

      config!(stores: [db_store(), env_store()])
      assert plaintext_of(@name) == db_value

      config!(stores: [env_store(), db_store()])
      assert plaintext_of(@name) == env_value
    end

    test "stores: [Db] ignores ENV entirely; stores: [Env] ignores the DB", %{db_value: db_value} do
      env_value = "env-value-solo-" <> unique_value("prec")
      set_env!(%{@var => env_value})

      config!(stores: [db_store()])
      assert plaintext_of(@name) == db_value

      config!(stores: [env_store()])
      assert plaintext_of(@name) == env_value

      set_env!(%{})
      assert Secrets.fetch(@name) == {:error, :not_set}
    end
  end

  describe "AC12: fingerprint across sources" do
    test "equal plaintexts have equal fingerprints in ENV and in the DB" do
      value = "same-value-" <> unique_value("fp")
      assert {:ok, %{fingerprint: db_fp}} = Secrets.put(@name, value, admin_actor())
      assert db_fp == fingerprint(value)

      set_env!(%{@var => value})
      assert Secrets.status(@name).fingerprint == db_fp
      assert Secrets.status(@name).source == :env

      set_env!(%{})
      assert Secrets.status(@name).fingerprint == db_fp
      assert Secrets.status(@name).source == :db
    end

    test "the fingerprint is not logged at debug level by put/fetch/status/list" do
      value = "fp-log-value-" <> unique_value("fp")

      log =
        capture_log(fn ->
          assert {:ok, %{fingerprint: fp}} = Secrets.put(@name, value, admin_actor())
          send(self(), {:fp, fp})
          Secrets.fetch(@name)
          Secrets.status(@name)
          Secrets.list()
        end)

      assert_received {:fp, fp}
      refute log =~ fp
      refute log =~ value
    end
  end

  describe "AC6: list/0 with DB status" do
    test "reports the DB source for a stored secret", %{db_version: v, db_fp: fp} do
      entry = Enum.find(Secrets.list(), &(&1.name == @name))

      assert %{source: :db, version: ^v, fingerprint: ^fp, not_after: nil, created_at: %DateTime{}, writable?: true} = entry.status
      assert entry.type == :string
      assert entry.required == false
    end
  end

  describe "AC9: cache holds only the DB store's raw rows of ACTIVE versions, never plaintext" do
    test "after fetch the cache contains the active ciphertext and no plaintext" do
      value = "cached-plaintext-" <> unique_value("cache")
      assert {:ok, %{version: v}} = Secrets.put(@name, value, admin_actor())
      reset_cache!()

      assert plaintext_of(@name) == value
      settle()

      ct = version_row(@name, v).ciphertext
      assert contains?(dump(), ct), "the cache must hold the raw ciphertext of the active version"

      refute contains?(dump(), value)
      refute contains?(dump(), Base.encode16(value, case: :lower))
      refute contains?(dump(), Base.encode16(value, case: :upper))
      refute contains?(dump(), Base.encode64(value))
    end

    test "superseded and revoked versions are not cached" do
      assert {:ok, %{version: v1}} = Secrets.put(@name, unique_value("cache-old"), admin_actor())
      assert {:ok, %{version: v2}} = Secrets.put(@name, unique_value("cache-new"), admin_actor())
      reset_cache!()
      _ = plaintext_of(@name)
      settle()

      old_ct = version_row(@name, v1).ciphertext
      new_ct = version_row(@name, v2).ciphertext
      assert contains?(dump(), new_ct)
      refute contains?(dump(), old_ct), "only ACTIVE versions are cached"

      # revoke the active one: the pointer moves back to v1, v2's ciphertext must disappear
      assert {:ok, %{active_version: ^v1}} = Secrets.revoke(@name, v2, admin_actor())
      _ = plaintext_of(@name)
      settle()

      assert contains?(dump(), old_ct)
      refute contains?(dump(), new_ct), "a revoked version must not stay cached"
    end

    test "the ENV mapping and the DB rows coexist without any value in the table" do
      env_value = "cached-env-" <> unique_value("cache")
      set_env!(%{@var => env_value})
      _ = Secrets.status(@name)
      _ = Secrets.list()
      settle()

      refute contains?(dump(), env_value)
      refute contains?(dump(), fingerprint(env_value))
    end
  end
end
