defmodule Nebu.Secrets.PutValidationTest do
  @moduledoc """
  RED-phase ATDD tests for story `secrets-foundation` (epic `secrets-module`).

  DB-free half of `Nebu.Secrets.put/3`: everything that must be decided BEFORE the database is
  touched. (The no-Repo unit environment is itself the proof: had `put/3` reached the DB in any
  of these cases it would raise/return a database error instead of the asserted result.)

    * AC1  - writing an unregistered name is rejected (`{:error, :unregistered}`)
    * AC3  - value validation: binary, non-empty (`:empty_value`), `byte_size <= max_size`
             (`:too_large`), `:pem` needs a `-----BEGIN ` ... `-----END ` pair (`:invalid_type`)
    * AC13 - fail closed: no root secret -> `put/3` raises BEFORE any DB I/O (after validation)
    * AC6  - ENV-authoritative secret -> `{:error, :env_authoritative}`, no DB access, and a
             `secret_write_rejected` audit row (via the AuditWriter's `:compliance, :repo` seam)
    * AC10 - the rejection audit row carries name + reason, never a value
    * actor handling: binary id or `%{id:, role:}`; empty/nil id -> `{:error, :invalid_actor}`
      before any I/O

  ## Order of checks (Dev Notes "Versioned put / revoke") pinned by these tests

  registered -> value (binary / non-empty / size / type) -> root secret configured (raises)
  -> ENV-authoritative check -> DB transaction. An invalid actor is rejected before any I/O.

  Nebu.Secrets must call `Nebu.Compliance.AuditWriter.log/7` directly (not through the NoOp
  `:compliance, :audit_writer` seam), so the `:compliance, :repo` capture sees its rows.
  """

  use ExUnit.Case, async: false

  import Nebu.Secrets.TestSupport

  alias Nebu.Secrets

  setup do
    isolate!()
    :ok
  end

  @plain "test.alpha.plain_key"

  defmodule EmptyDbStore do
    @moduledoc "A Db-like store without any secret: chain [EmptyDbStore, Env] = 'DB has no active version'."
    @behaviour Nebu.Secrets.Store
    @impl true
    def id, do: :empty_db_for_test
    @impl true
    def snapshot, do: {:ok, %{}}
    @impl true
    def resolve(_name, _snapshot), do: :not_set
  end

  describe "AC1: unregistered names" do
    test "put/3 of an unregistered name is rejected" do
      assert Secrets.put("nope.nope.nope", "value", admin_actor()) == {:error, :unregistered}
    end

    test "malformed names are unregistered too (no raise)" do
      for bad <- ["", "media.storage", "test.alpha.plain_key\n", "TEST.ALPHA.PLAIN_KEY", "a.b.c.d"] do
        assert Secrets.put(bad, "value", admin_actor()) == {:error, :unregistered}
      end
    end

    test "an unregistered name is rejected before the root-secret check (no raise without KEK)" do
      no_root_secret!()
      assert Secrets.put("nope.nope.nope", "value", admin_actor()) == {:error, :unregistered}
    end

    test "an unregistered name is rejected even when an ENV variable for it exists" do
      set_env!(%{"SECRETS_VAL_NOPE_NOPE_NOPE" => unique_value("unreg")})
      assert Secrets.put("nope.nope.nope", "value", admin_actor()) == {:error, :unregistered}
    end
  end

  describe "AC3: value validation (before the root-secret check and before any DB I/O)" do
    test "an empty value is {:error, :empty_value}" do
      assert Secrets.put(@plain, "", admin_actor()) == {:error, :empty_value}
    end

    test "a non-binary value is rejected with an error tuple (never a crash that echoes the term)" do
      for bad <- [nil, 123, :atom, ["list"], %{k: "v"}, {:t, 1}] do
        assert {:error, _reason} = Secrets.put(@plain, bad, admin_actor())
      end
    end

    test "a value above max_size is {:error, :too_large} (bytes, not characters)" do
      # test.beta.small has max_size 16
      assert Secrets.put("test.beta.small", String.duplicate("x", 17), admin_actor()) == {:error, :too_large}
      # 9 x 2-byte characters = 18 bytes, only 9 characters
      assert Secrets.put("test.beta.small", String.duplicate("é", 9), admin_actor()) == {:error, :too_large}
      assert Secrets.put(@plain, String.duplicate("x", 4097), admin_actor()) == {:error, :too_large}
    end

    test "a :pem secret without a BEGIN/END pair is {:error, :invalid_type}" do
      cert = "test.alpha.cert_pem"

      for bad <- [
            "just some text",
            "-----BEGIN CERTIFICATE-----\nMIIB\n",
            "MIIB\n-----END CERTIFICATE-----\n",
            "-----BEGIN-----",
            "BEGIN CERTIFICATE END CERTIFICATE"
          ] do
        assert Secrets.put(cert, bad, admin_actor()) == {:error, :invalid_type}, "#{inspect(bad)}"
      end
    end

    test "validation errors win over the missing root secret (checked first, no raise)" do
      no_root_secret!()

      assert Secrets.put(@plain, "", admin_actor()) == {:error, :empty_value}
      assert Secrets.put("test.beta.small", String.duplicate("x", 17), admin_actor()) == {:error, :too_large}
      assert Secrets.put("test.alpha.cert_pem", "not pem", admin_actor()) == {:error, :invalid_type}
    end

    test "a rejected put writes no secret_put audit row" do
      bucket = install_fake_audit_repo!()

      Secrets.put("nope.nope.nope", "v", admin_actor())
      Secrets.put(@plain, "", admin_actor())
      Secrets.put("test.beta.small", String.duplicate("x", 17), admin_actor())

      refute Enum.any?(audit_rows(bucket), &(&1.action == "secret_put"))
    end
  end

  describe "actor handling" do
    test "an empty or nil actor id is {:error, :invalid_actor} before any I/O" do
      for bad <- ["", nil, %{id: "", role: "admin"}, %{id: nil, role: "admin"}, %{role: "admin"}, 123, %{}] do
        assert Secrets.put(@plain, "valid-value", bad) == {:error, :invalid_actor}, "actor #{inspect(bad)}"
      end
    end

    test "an invalid actor is rejected even before the root-secret check" do
      no_root_secret!()
      assert Secrets.put(@plain, "valid-value", "") == {:error, :invalid_actor}
    end
  end

  describe "AC13: fail closed" do
    test "put/3 raises (naming no secret) when no root secret is configured" do
      no_root_secret!()

      error = assert_raise RuntimeError, fn -> Secrets.put(@plain, "synthetic-ac13-value", admin_actor()) end

      # the SecretBox fail-closed message, NOT a database / Repo error
      assert error.message =~ "SecretBox key unavailable"
      refute error.message =~ "synthetic-ac13-value"
    end

    test "the raise happens before the ENV-authoritative check (no rejection audit row)" do
      no_root_secret!()
      bucket = install_fake_audit_repo!()
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY" => unique_value("ac13-env")})
      config!(stores: [Nebu.Secrets.Store.Env, Nebu.Secrets.Store.Db])

      assert_raise RuntimeError, fn -> Secrets.put(@plain, "synthetic-ac13-value", admin_actor()) end
      assert audit_rows(bucket) == []
    end
  end

  describe "AC6/AC10: ENV-authoritative secrets reject writes" do
    setup do
      # default chain: ENV first, then DB
      config!(stores: [Nebu.Secrets.Store.Env, Nebu.Secrets.Store.Db])
      {:ok, bucket: install_fake_audit_repo!()}
    end

    test "put/3 returns {:error, :env_authoritative} (never a silent no-op, never the DB)" do
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY" => unique_value("ac6-env")})

      assert Secrets.put(@plain, "attempted-new-value-ac6", admin_actor()) == {:error, :env_authoritative}
    end

    test "also for a _FILE-provided secret and for hyphen names" do
      set_env!(%{
        "SECRETS_VAL_TEST_ALPHA_PLAIN_KEY_FILE" => "/run/secrets/p",
        "SECRETS_VAL_TEST_ALPHA_HYPHEN_KEY" => unique_value("ac6-h")
      })

      set_files!(%{"/run/secrets/p" => {:ok, "file-value\n"}})

      assert Secrets.put(@plain, "attempted-ac6", admin_actor()) == {:error, :env_authoritative}
      assert Secrets.put("test.alpha.hyphen-key", "attempted-ac6", admin_actor()) == {:error, :env_authoritative}
    end

    test "writable? is false exactly when put/3 would return :env_authoritative" do
      # precondition without touching the (absent) database: ENV-only chain, nothing set
      config!(stores: [Nebu.Secrets.Store.Env])
      assert Secrets.status(@plain).writable? == true
      config!(stores: [Nebu.Secrets.Store.Env, Nebu.Secrets.Store.Db])

      set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY" => unique_value("ac6-writable")})
      assert Secrets.status(@plain).writable? == false
      assert Secrets.put(@plain, "attempted-ac6", admin_actor()) == {:error, :env_authoritative}
    end

    test "writes one secret_write_rejected audit row with name + reason and no value",
         %{bucket: bucket} do
      env_value = "env-value-ac10-" <> unique_value("e")
      attempted = "attempted-value-ac10-" <> unique_value("a")
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY" => env_value})

      assert Secrets.put(@plain, attempted, admin_actor()) == {:error, :env_authoritative}

      assert [row] = audit_rows(bucket)
      assert row.action == "secret_write_rejected"
      assert row.target_type == "secret"
      assert row.target_id == @plain
      assert row.actor_user_id == admin_actor()
      assert is_binary(row.outcome) and row.outcome != ""

      assert meta(row.metadata, :name) == @plain
      assert meta_has?(row.metadata, :reason)

      refute contains?(row, env_value)
      refute contains?(row, attempted)
    end

    test "a map actor is audited by its id", %{bucket: bucket} do
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY" => unique_value("ac10-actor")})

      assert Secrets.put(@plain, "attempted", admin_map_actor()) == {:error, :env_authoritative}
      assert [row] = audit_rows(bucket)
      assert row.actor_user_id == admin_map_actor().id
    end

    test "an audit failure does not change the returned error", %{bucket: _bucket} do
      Application.put_env(:compliance, :repo, Nebu.Secrets.TestSupport.FailingRepo)
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY" => unique_value("ac10-fail")})

      ExUnit.CaptureLog.capture_log(fn ->
        assert Secrets.put(@plain, "attempted", admin_actor()) == {:error, :env_authoritative}
      end)
    end
  end

  describe "cycle 1: writable? / env_authoritative with ENV not first in the chain" do
    # (the put reaches the DB transaction: only meaningful without a Repo, i.e. in unit runs)
    @tag :no_repo
    test "[Db, Env] + unreadable _FILE + no active DB version: status is writable, put is not :env_authoritative" do
      config!(stores: [EmptyDbStore, Nebu.Secrets.Store.Env])
      bucket = install_fake_audit_repo!()
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY_FILE" => "/run/secrets/unreadable"})
      set_files!(%{"/run/secrets/unreadable" => {:error, :enoent}})

      assert Secrets.status(@plain) ==
               %{source: :env, version: nil, fingerprint: nil, not_after: nil, created_at: nil, writable?: true}

      # (no Repo in unit runs: the DB transaction is reached and reports the unavailable store)
      ExUnit.CaptureLog.capture_log(fn ->
        assert Secrets.put(@plain, "new-value-cycle1", admin_actor()) == {:error, :store_unavailable}
      end)

      refute Enum.any?(audit_rows(bucket), &(&1.action == "secret_write_rejected"))
    end

    test "ENV first + unreadable _FILE: not writable and put is :env_authoritative" do
      config!(stores: [Nebu.Secrets.Store.Env, EmptyDbStore])
      install_fake_audit_repo!()
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY_FILE" => "/run/secrets/unreadable"})
      set_files!(%{"/run/secrets/unreadable" => {:error, :enoent}})

      ExUnit.CaptureLog.capture_log(fn ->
        assert Secrets.status(@plain).writable? == false
        assert Secrets.put(@plain, "new-value-cycle1", admin_actor()) == {:error, :env_authoritative}
      end)
    end
  end

  describe "cycle 1: audit exits never break put/revoke paths" do
    test "an EXIT from the audit repo does not change the returned error and logs name-only" do
      config!(stores: [Nebu.Secrets.Store.Env, Nebu.Secrets.Store.Db])
      Application.put_env(:compliance, :repo, Nebu.Secrets.TestSupport.ExitingRepo)
      env_value = unique_value("cycle1-exit")
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY" => env_value})

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert Secrets.put(@plain, "attempted", admin_actor()) == {:error, :env_authoritative}
        end)

      assert log =~ @plain
      refute log =~ env_value
      refute log =~ fingerprint(env_value)
    end

    test "Nebu.Secrets.audit/5 returns :ok when the repo exits" do
      Application.put_env(:compliance, :repo, Nebu.Secrets.TestSupport.ExitingRepo)

      ExUnit.CaptureLog.capture_log(fn ->
        assert Secrets.audit(admin_actor(), "secret_put", @plain, %{name: @plain, version: 1, fingerprint: "0123456789abcdef"}, "success") == :ok
      end)
    end
  end

  describe "cycle 1: revoke version bounds (no I/O)" do
    test "versions outside the int4 range and other non-versions are :version_not_found" do
      for bad <- [2_147_483_648, 4_294_967_296, 9_223_372_036_854_775_807, 0, -1, "1", nil, 1.0] do
        assert Secrets.revoke(@plain, bad, admin_actor()) == {:error, :version_not_found}, "version #{inspect(bad)}"
      end
    end

    test "aad/2 still accepts large positive versions" do
      assert is_binary(Secrets.aad(@plain, 4_294_967_296))
    end
  end
end
