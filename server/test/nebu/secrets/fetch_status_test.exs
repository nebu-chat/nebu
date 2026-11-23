defmodule Nebu.Secrets.FetchStatusTest do
  @moduledoc """
  RED-phase ATDD tests for story `secrets-foundation` (epic `secrets-module`, ADR-033 §3/§5).

  Covers (DB-free, via the ENV store behind the `:secrets_env_reader` seam):
    * AC7  - `fetch/1` result shapes (`{:ok, %Secret{}}`, `{:error, :not_set}`, `:unregistered`)
    * AC6  - `status/1` map shape, ENV source, `writable?`, `list/0`
    * AC8  - the resolution chain is configuration (`Config.stores/0`), not code
    * AC12 - fingerprint = 16 lower-hex chars of a keyed HMAC-SHA256 of the plaintext (bug secret-fingerprint-hmac)
    * AC13 - no root secret -> `fetch/1` raises BEFORE any DB I/O (fail closed);
             DB down -> `{:error, :store_unavailable}` (no ENV fall-through)
    * AC4  - there is no delete/purge API
    * public API surface (ADR-020: `Nebu.Secrets` is the single public-API module)

  The DB-backed halves (ENV-vs-DB precedence, DB source status) are in
  `secrets_precedence_integration_test.exs`.

  Target modules (`server/lib/nebu/secrets.ex`, `secrets/*.ex`) do not exist yet: every test
  fails until dev-story.
  """

  use ExUnit.Case, async: false

  import Nebu.Secrets.TestSupport

  alias Nebu.Secrets
  alias Nebu.Secrets.Config
  alias Nebu.Secrets.Secret

  setup do
    isolate!()
    :ok
  end

  @status_keys [:created_at, :fingerprint, :not_after, :source, :version, :writable?]

  describe "AC7: fetch/1" do
    test "returns {:ok, %Nebu.Secrets.Secret{}} for an ENV-provided secret" do
      value = unique_value("ac7-fetch")
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY" => value})

      assert {:ok, secret} = Secrets.fetch("test.alpha.plain_key")
      assert secret.__struct__ == Secret
      assert Secret.expose(secret) == value
    end

    test "returns {:error, :not_set} for a registered but unset secret" do
      assert Secrets.fetch("test.alpha.plain_key") == {:error, :not_set}
      assert Secrets.fetch("test.alpha.required_key") == {:error, :not_set}
    end

    test "returns {:error, :unregistered} for an unregistered or malformed name" do
      assert Secrets.fetch("nope.nope.nope") == {:error, :unregistered}
      assert Secrets.fetch("test.alpha.plain_key\n") == {:error, :unregistered}
      assert Secrets.fetch("TEST.ALPHA.PLAIN_KEY") == {:error, :unregistered}
      assert Secrets.fetch("") == {:error, :unregistered}
    end

    test "an unregistered name is unregistered even if an ENV variable for it exists" do
      set_env!(%{"SECRETS_VAL_NOPE_NOPE_NOPE" => unique_value("unreg")})
      assert Secrets.fetch("nope.nope.nope") == {:error, :unregistered}
    end

    test "two fetches return equal plaintext but the struct is a fresh, redacted value each time" do
      value = unique_value("ac7-twice")
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY" => value})

      assert {:ok, a} = Secrets.fetch("test.alpha.plain_key")
      assert {:ok, b} = Secrets.fetch("test.alpha.plain_key")
      assert Secret.expose(a) == Secret.expose(b)
    end
  end

  describe "AC6: status/1 and list/0" do
    test "ENV source: %{source: :env, version: nil, fingerprint, not_after: nil, writable?: false}" do
      value = unique_value("ac6-status")
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY" => value})

      status = Secrets.status("test.alpha.plain_key")

      assert Enum.sort(Map.keys(status)) == @status_keys
      assert status.source == :env
      assert status.version == nil
      assert status.not_after == nil
      assert status.created_at == nil
      assert status.writable? == false
      assert status.fingerprint == fingerprint(value)
    end

    test "unset: %{source: :unset, version: nil, fingerprint: nil, not_after: nil, writable?: true}" do
      status = Secrets.status("test.alpha.plain_key")

      assert Enum.sort(Map.keys(status)) == @status_keys
      assert status == %{source: :unset, version: nil, fingerprint: nil, not_after: nil, created_at: nil, writable?: true}
    end

    test "status/1 raises ArgumentError for an unregistered name" do
      assert_raise ArgumentError, fn -> Secrets.status("nope.nope.nope") end
      assert_raise ArgumentError, fn -> Secrets.status("not-a-name") end
    end

    test "the ENV fingerprint is computed from the plaintext at call time" do
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY" => "first-value-ac6"})
      assert Secrets.status("test.alpha.plain_key").fingerprint == fingerprint("first-value-ac6")

      set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY" => "second-value-ac6"})
      assert Secrets.status("test.alpha.plain_key").fingerprint == fingerprint("second-value-ac6")
    end

    test "status/1 never contains the plaintext" do
      value = unique_value("ac6-noplain")
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY" => value})

      refute contains?(Secrets.status("test.alpha.plain_key"), value)
    end

    test "list/0 returns one map per registered secret, sorted by name, with a status map" do
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY" => unique_value("ac6-list")})

      list = Secrets.list()
      registered = Nebu.Secrets.Registry.all()

      assert length(list) == length(registered)
      names = Enum.map(list, & &1.name)
      assert names == Enum.sort(names)

      for entry <- list do
        assert Enum.sort(Map.keys(entry)) == [:label, :name, :required, :status, :type]
        assert is_binary(entry.name)
        assert entry.type in [:string, :pem]
        assert is_binary(entry.label)
        assert is_boolean(entry.required)
        assert Enum.sort(Map.keys(entry.status)) == @status_keys
      end

      plain = Enum.find(list, &(&1.name == "test.alpha.plain_key"))
      assert plain.status.source == :env
      assert plain.type == :string
      assert plain.required == false

      required = Enum.find(list, &(&1.name == "test.alpha.required_key"))
      assert required.required == true
      assert required.status.source == :unset
    end

    test "list/0 never contains a plaintext" do
      value = unique_value("ac6-listnoplain")
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY" => value})

      refute contains?(Secrets.list(), value)
    end
  end

  describe "AC12: fingerprint" do
    test "is 16 lower-hex chars and NOT the unkeyed SHA-256 prefix (keyed HMAC, see fingerprint_hmac_test.exs)" do
      value = unique_value("ac12")
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY" => value})

      fp = Secrets.status("test.alpha.plain_key").fingerprint

      assert fp =~ ~r/\A[0-9a-f]{16}\z/
      full = :sha256 |> :crypto.hash(value) |> Base.encode16(case: :lower)
      refute fp == binary_part(full, 0, 16)
      assert fp == Secrets.fingerprint(value)
    end

    test "equal plaintexts give equal fingerprints across ENV variants (plain and _FILE)" do
      value = unique_value("ac12-same")

      set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY" => value})
      from_plain = Secrets.status("test.alpha.plain_key").fingerprint

      set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY_FILE" => "/run/secrets/fp"})
      set_files!(%{"/run/secrets/fp" => {:ok, value <> "\n"}})
      from_file = Secrets.status("test.alpha.plain_key").fingerprint

      assert from_plain == from_file
      assert from_plain == fingerprint(value)
    end

    test "different plaintexts give different fingerprints" do
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY" => "value-one-ac12"})
      one = Secrets.status("test.alpha.plain_key").fingerprint
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY" => "value-two-ac12"})
      two = Secrets.status("test.alpha.plain_key").fingerprint

      refute one == two
    end
  end

  describe "AC8: the resolution chain is configuration" do
    test "Config.stores/0 defaults to [Env, Db] (ENV wins)" do
      Application.delete_env(:nebu, :secrets)
      assert Config.stores() == [Nebu.Secrets.Store.Env, Nebu.Secrets.Store.Db]
    end

    test "SECRETS_ALLOW_ENV_OVERWRITE=true flips the default chain to [Db, Env]" do
      config!(allow_env_overwrite: true)
      assert Config.stores() == [Nebu.Secrets.Store.Db, Nebu.Secrets.Store.Env]
    end

    test "an explicit `stores:` entry overrides the default in either mode" do
      config!(stores: [Nebu.Secrets.Store.Env])
      assert Config.stores() == [Nebu.Secrets.Store.Env]

      config!(stores: [Nebu.Secrets.Store.Env], allow_env_overwrite: true)
      assert Config.stores() == [Nebu.Secrets.Store.Env]

      config!(stores: [Nebu.Secrets.Store.Db, Nebu.Secrets.Store.Env])
      assert Config.stores() == [Nebu.Secrets.Store.Db, Nebu.Secrets.Store.Env]
    end

    test "fetch/1 follows the configured chain: [Env] resolves ENV, [] resolves nothing (no code change)" do
      value = unique_value("ac8")
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY" => value})

      config!(stores: [Nebu.Secrets.Store.Env])
      assert {:ok, secret} = Secrets.fetch("test.alpha.plain_key")
      assert Secret.expose(secret) == value
      assert Secrets.status("test.alpha.plain_key").source == :env

      config!(stores: [])
      assert Secrets.fetch("test.alpha.plain_key") == {:error, :not_set}
      assert Secrets.status("test.alpha.plain_key").source == :unset
    end

    test "Config.allow_env_overwrite?/0 and allow_read?/0 default to false" do
      Application.delete_env(:nebu, :secrets)
      assert Config.allow_env_overwrite?() == false
      assert Config.allow_read?() == false

      config!([])
      assert Config.allow_env_overwrite?() == false
      assert Config.allow_read?() == false
    end

    test "Config.allow_env_overwrite?/0 and allow_read?/0 follow the :secrets config" do
      config!(allow_env_overwrite: true, allow_read: true)
      assert Config.allow_env_overwrite?() == true
      assert Config.allow_read?() == true

      config!(allow_env_overwrite: false, allow_read: false)
      assert Config.allow_env_overwrite?() == false
      assert Config.allow_read?() == false
    end

    test "Nebu.Secrets.Store.Db implements the Store behaviour" do
      mod = Nebu.Secrets.Store.Db
      assert Code.ensure_loaded?(mod)
      behaviours = mod.module_info(:attributes) |> Keyword.get_values(:behaviour) |> List.flatten()
      assert Nebu.Secrets.Store in behaviours

      for {f, a} <- [id: 0, snapshot: 0, resolve: 2] do
        assert function_exported?(mod, f, a)
      end
    end
  end

  describe "AC13: fail closed" do
    test "Nebu.Web.SecretBox.ensure_root_secret!/0 raises without a root secret, naming no secret" do
      no_root_secret!()

      error = assert_raise RuntimeError, fn -> Nebu.Web.SecretBox.ensure_root_secret!() end
      assert error.message =~ "SecretBox key unavailable"
    end

    test "Nebu.Web.SecretBox.ensure_root_secret!/0 does not raise with a root secret" do
      assert Nebu.Web.SecretBox.ensure_root_secret!() == :ok
    end

    test "fetch/1 raises BEFORE any DB I/O when no root secret is configured" do
      config!(stores: [Nebu.Secrets.Store.Db])
      no_root_secret!()

      # No Repo exists in unit runs: had fetch/1 reached the DB it would raise/return a
      # database error instead of this exact fail-closed message.
      error = assert_raise RuntimeError, fn -> Secrets.fetch("test.alpha.plain_key") end
      assert error.message =~ "SecretBox key unavailable"
    end

    test "the fail-closed message never contains configured values" do
      config!(stores: [Nebu.Secrets.Store.Db])
      no_root_secret!()
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY" => "must-not-appear-in-message"})

      error = assert_raise RuntimeError, fn -> Secrets.fetch("test.alpha.plain_key") end
      refute error.message =~ "must-not-appear-in-message"
    end

    @tag :no_repo
    test "DB down (no Repo) -> {:error, :store_unavailable}, never an ENV fall-through" do
      config!(stores: [Nebu.Secrets.Store.Db, Nebu.Secrets.Store.Env])
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY" => unique_value("no-fallthrough")})

      assert Secrets.fetch("test.alpha.plain_key") == {:error, :store_unavailable}
    end
  end

  describe "AC4 / ADR-020: public API surface" do
    test "Nebu.Secrets exports fetch/1, status/1, put/3, revoke/3, list/0, reveal/2" do
      assert Code.ensure_loaded?(Secrets)

      for {f, a} <- [fetch: 1, status: 1, put: 3, revoke: 3, list: 0, reveal: 2] do
        assert function_exported?(Secrets, f, a), "Nebu.Secrets.#{f}/#{a} must be public"
      end
    end

    test "there is NO delete / purge API anywhere in Nebu.Secrets or its stores" do
      forbidden = ~w(delete purge remove destroy drop wipe truncate erase)a

      # (the Cache may legitimately flush/purge ITS OWN ETS entries, so it is not listed)
      for mod <- [Secrets, Nebu.Secrets.Store.Db, Nebu.Secrets.Store.Env] do
        assert Code.ensure_loaded?(mod)

        # word match on the `_`-separated parts of each function name (`delete`, `purge_all`,
        # `hard_delete` are caught; an unrelated name that merely contains the letters is not)
        words =
          mod.__info__(:functions)
          |> Enum.flat_map(fn {name, _arity} -> name |> Atom.to_string() |> String.split("_") end)

        for bad <- forbidden do
          refute Atom.to_string(bad) in words,
                 "#{inspect(mod)} must not export a #{bad}-style function (secrets are never deleted)"
        end
      end
    end
  end
end
