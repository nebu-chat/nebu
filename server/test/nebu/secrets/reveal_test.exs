defmodule Nebu.Secrets.RevealTest do
  @moduledoc """
  RED-phase ATDD tests for story `secrets-foundation` (epic `secrets-module`, ADR-033 §4/§6).

  Covers AC11 (`Nebu.Secrets.reveal/2`) and the `secret_revealed` half of AC10, DB-free via the
  ENV store behind the seams (the DB-backed reveal audit row is in
  `secrets_audit_integration_test.exs`).

  ## Contract pinned here

    * `reveal(name, actor)` -> `{:error, :read_disabled}` unless `Config.allow_read?/0` is true
      AND the actor is the map form with `role: "compliance"`. A plain binary actor and any other
      role are denied. Denied calls return no plaintext and write no `secret_revealed` row.
    * Success: `{:ok, plaintext_binary}` and exactly one `secret_revealed` audit row
      (target_type "secret", target_id name, metadata name + version + fingerprint, actor = the
      actor id). The metadata never contains the plaintext. (ENV secrets have `version: nil`.)
    * `{:error, :unregistered}` / `{:error, :not_set}` as for `fetch/1`; an empty/nil actor id is
      `{:error, :invalid_actor}` (rejected before any I/O).
    * No other function returns plaintext as a bare binary (`fetch/1` returns the redacted struct).
  """

  use ExUnit.Case, async: false

  import Nebu.Secrets.TestSupport

  alias Nebu.Secrets

  @name "test.alpha.plain_key"
  @var "SECRETS_VAL_TEST_ALPHA_PLAIN_KEY"

  setup do
    isolate!()
    value = "ac11-plaintext-" <> unique_value("reveal")
    set_env!(%{@var => value})
    {:ok, value: value, bucket: install_fake_audit_repo!()}
  end

  describe "AC11: reveal is disabled by default" do
    test "default config (allow_read unset): {:error, :read_disabled} even for a compliance actor",
         %{bucket: bucket} do
      Application.delete_env(:nebu, :secrets)
      set_env!(%{@var => "x-default-config-value"})

      assert Secrets.reveal(@name, compliance_actor()) == {:error, :read_disabled}
      refute Enum.any?(audit_rows(bucket), &(&1.action == "secret_revealed"))
    end

    test "allow_read: false: {:error, :read_disabled}", %{bucket: bucket} do
      config!(stores: [Nebu.Secrets.Store.Env], allow_read: false)

      assert Secrets.reveal(@name, compliance_actor()) == {:error, :read_disabled}
      assert audit_rows(bucket) == []
    end
  end

  describe "AC11: reveal needs the compliance role" do
    setup do
      config!(stores: [Nebu.Secrets.Store.Env], allow_read: true, posture: "normal")
      :ok
    end

    test "a plain binary actor is denied" do
      assert Secrets.reveal(@name, "@someone:test.local") == {:error, :read_disabled}
    end

    test "role admin (or any non-compliance role) is denied", %{bucket: bucket} do
      for role <- ["admin", "user", "Compliance", "COMPLIANCE", "compliance ", ""] do
        assert Secrets.reveal(@name, %{id: "@x:test.local", role: role}) == {:error, :read_disabled},
               "role #{inspect(role)} must be denied"
      end

      assert audit_rows(bucket) == []
    end

    test "a role-less map or non-binary role is denied" do
      assert Secrets.reveal(@name, %{id: "@x:test.local"}) == {:error, :read_disabled}
      assert Secrets.reveal(@name, %{id: "@x:test.local", role: :compliance}) == {:error, :read_disabled}
    end

    test "allow_read true + role compliance returns the plaintext", %{value: value} do
      assert Secrets.reveal(@name, compliance_actor()) == {:ok, value}
    end

    test "an empty / nil actor id is {:error, :invalid_actor}" do
      assert Secrets.reveal(@name, %{id: "", role: "compliance"}) == {:error, :invalid_actor}
      assert Secrets.reveal(@name, %{id: nil, role: "compliance"}) == {:error, :invalid_actor}
      assert Secrets.reveal(@name, "") == {:error, :invalid_actor}
      assert Secrets.reveal(@name, nil) == {:error, :invalid_actor}
    end

    test "unregistered and unset names" do
      assert Secrets.reveal("nope.nope.nope", compliance_actor()) == {:error, :unregistered}

      set_env!(%{})
      assert Secrets.reveal(@name, compliance_actor()) == {:error, :not_set}
    end

    test "fetch/1 still never returns a bare binary", %{value: value} do
      assert {:ok, secret} = Secrets.fetch(@name)
      refute is_binary(secret)
      refute contains?(inspect(secret), value)
    end
  end

  describe "AC10/AC11: a successful reveal is audited with name + version + fingerprint" do
    setup do
      config!(stores: [Nebu.Secrets.Store.Env], allow_read: true, posture: "normal")
      :ok
    end

    test "writes exactly one secret_revealed row", %{bucket: bucket, value: value} do
      assert {:ok, ^value} = Secrets.reveal(@name, compliance_actor())

      assert [row] = audit_rows(bucket)
      assert row.action == "secret_revealed"
      assert row.target_type == "secret"
      assert row.target_id == @name
      assert row.actor_user_id == compliance_actor().id
      assert is_binary(row.outcome) and row.outcome != ""

      assert meta(row.metadata, :name) == @name
      assert meta_has?(row.metadata, :version)
      assert meta(row.metadata, :fingerprint) == fingerprint(value)
    end

    test "the audit row never contains the plaintext", %{bucket: bucket, value: value} do
      assert {:ok, ^value} = Secrets.reveal(@name, compliance_actor())

      for row <- audit_rows(bucket) do
        refute contains?(row, value)
        refute contains?(row, Base.encode16(value, case: :lower))
        refute contains?(row, Base.encode64(value))
      end
    end

    test "every reveal is audited (two reveals, two rows)", %{bucket: bucket, value: value} do
      assert {:ok, ^value} = Secrets.reveal(@name, compliance_actor())
      assert {:ok, ^value} = Secrets.reveal(@name, compliance_actor())

      assert length(Enum.filter(audit_rows(bucket), &(&1.action == "secret_revealed"))) == 2
    end
  end

  describe "cycle 1: audit-before-plaintext and posture re-check" do
    test "a failed audit write returns {:error, :audit_failed} and no plaintext", %{value: value} do
      config!(stores: [Nebu.Secrets.Store.Env], allow_read: true, posture: "normal")
      Application.put_env(:compliance, :repo, Nebu.Secrets.TestSupport.FailingRepo)

      result =
        ExUnit.CaptureLog.capture_log(fn ->
          send(self(), {:result, Secrets.reveal(@name, compliance_actor())})
        end)

      assert_received {:result, {:error, :audit_failed}}
      refute result =~ value
    end

    test "an EXIT from the audit repo is also {:error, :audit_failed}" do
      config!(stores: [Nebu.Secrets.Store.Env], allow_read: true, posture: "normal")
      Application.put_env(:compliance, :repo, Nebu.Secrets.TestSupport.ExitingRepo)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert Secrets.reveal(@name, compliance_actor()) == {:error, :audit_failed}
        end)

      # the EXIT path (not the raise path) was taken
      assert log =~ "audit write exited"
    end

    test "compliance or unset posture denies reveal even if allow_read is (somehow) true", %{bucket: bucket} do
      for posture <- ["compliance", "COMPLIANCE", nil] do
        config!(stores: [Nebu.Secrets.Store.Env], allow_read: true, posture: posture)
        assert Secrets.reveal(@name, compliance_actor()) == {:error, :read_disabled}
      end

      assert audit_rows(bucket) == []
    end
  end
end
