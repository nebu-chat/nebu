defmodule Nebu.Secrets.AuditIntegrationTest do
  @moduledoc """
  RED-phase ATDD integration tests for story `secrets-foundation` (epic `secrets-module`,
  ADR-033 §6). Covers AC10 and the DB-backed audit halves of AC6 / AC11:

    * `put`, `revoke`, `reveal`, a rejected ENV-authoritative write and an ENV/DB conflict found
      at boot each write exactly one `audit_log` row through
      `Nebu.Compliance.AuditWriter.log/7`
    * row shape: `target_type` "secret", `target_id` = secret name, `actor_user_id` = the actor id
      (`"system:secrets"` for the boot conflict), `outcome` non-empty
    * metadata is EXACTLY `%{name, version, fingerprint}`; `reason` is added for the rejected
      write; for `secret_env_conflict` it is `%{name, env_fingerprint, db_version, db_fingerprint}`
    * neither the plaintext (any encoding) nor the ciphertext appears anywhere in the audit row
      (asserted on the JSON-encoded metadata)
    * an audit failure never breaks `put` / `revoke` (logged with name/reason only)

  The audit table is append-only and shared, so every assertion is RELATIVE (rows for this
  secret name before vs. after).

  Needs `make test-integration`; excluded from unit runs.
  """

  use ExUnit.Case, async: false

  @moduletag :integration

  import ExUnit.CaptureLog
  import Nebu.Secrets.TestSupport

  alias Nebu.Secrets

  @plain "test.alpha.plain_key"
  @hyphen "test.alpha.hyphen-key"
  @var "SECRETS_VAL_TEST_ALPHA_PLAIN_KEY"

  setup do
    ensure_repo!()
    isolate!()
    config!(stores: [db_store()])
    :ok
  end

  # audit rows of `action` for `name` that appeared while `fun` ran
  defp new_rows(action, name, fun) do
    before = length(audit_db_rows(action, name))
    result = fun.()
    {result, Enum.drop(audit_db_rows(action, name), before)}
  end

  defp json(map), do: Jason.encode!(map)

  defp refute_secret_material(row, plaintext, ciphertexts) do
    blob = json(row.metadata) <> " " <> to_string(row.actor_user_id) <> " " <> to_string(row.error_detail)

    refute blob =~ plaintext
    refute blob =~ Base.encode16(plaintext, case: :lower)
    refute blob =~ Base.encode16(plaintext, case: :upper)
    refute blob =~ Base.encode64(plaintext)

    for ct <- ciphertexts do
      refute blob =~ ct
    end
  end

  describe "AC10: put" do
    test "writes exactly one secret_put row with name + version + fingerprint" do
      value = "ac10-put-plaintext-" <> unique_value("p")

      {{:ok, %{version: v}}, rows} =
        new_rows("secret_put", @plain, fn -> Secrets.put(@plain, value, admin_actor()) end)

      assert [row] = rows
      assert row.action == "secret_put"
      assert row.target_type == "secret"
      assert row.target_id == @plain
      assert row.actor_user_id == admin_actor()
      assert is_binary(row.outcome) and row.outcome != ""

      assert row.metadata == %{"name" => @plain, "version" => v, "fingerprint" => fingerprint(value)}
    end

    test "neither plaintext nor ciphertext reaches the audit row" do
      value = "ac10-put-secret-" <> unique_value("p2")

      {{:ok, %{version: v}}, [row]} =
        new_rows("secret_put", @plain, fn -> Secrets.put(@plain, value, admin_actor()) end)

      ct = version_row(@plain, v).ciphertext
      refute_secret_material(row, value, [ct])
    end

    test "a hyphen name is audited under its exact registered name" do
      value = unique_value("ac10-hyphen")

      {{:ok, _}, rows} = new_rows("secret_put", @hyphen, fn -> Secrets.put(@hyphen, value, admin_actor()) end)

      assert [row] = rows
      assert row.target_id == @hyphen
      assert row.metadata["name"] == @hyphen
    end

    test "a map actor is audited by its id" do
      {{:ok, _}, [row]} =
        new_rows("secret_put", @plain, fn -> Secrets.put(@plain, unique_value("ac10-actor"), admin_map_actor()) end)

      assert row.actor_user_id == admin_map_actor().id
    end

    test "a rejected put (validation) writes no secret_put row" do
      {_, rows} = new_rows("secret_put", "test.beta.small", fn -> Secrets.put("test.beta.small", String.duplicate("x", 17), admin_actor()) end)
      assert rows == []
    end
  end

  describe "AC10: revoke" do
    test "writes exactly one secret_revoked row with the REVOKED version and its fingerprint" do
      value = unique_value("ac10-revoke")
      {:ok, %{version: v}} = Secrets.put(@plain, value, admin_actor())

      {{:ok, %{active_version: resulting_active}}, rows} =
        new_rows("secret_revoked", @plain, fn -> Secrets.revoke(@plain, v, admin_map_actor()) end)

      assert [row] = rows
      assert row.action == "secret_revoked"
      assert row.target_type == "secret"
      assert row.target_id == @plain
      assert row.actor_user_id == admin_map_actor().id
      # the metadata also names the resulting active version and whether the revoke deactivated the secret
      assert row.metadata == %{
               "name" => @plain,
               "version" => v,
               "fingerprint" => fingerprint(value),
               "active_version" => resulting_active,
               "deactivated" => false
             }

      ct = version_row(@plain, v).ciphertext
      refute_secret_material(row, value, [ct])
    end

    test "a failed revoke (already revoked / unknown version) writes no secret_revoked row" do
      {:ok, %{version: v}} = Secrets.put(@plain, unique_value("ac10-revoke-twice"), admin_actor())
      assert {:ok, _} = Secrets.revoke(@plain, v, admin_actor())

      {_, rows} =
        new_rows("secret_revoked", @plain, fn ->
          assert {:error, :already_revoked} = Secrets.revoke(@plain, v, admin_actor())
          assert {:error, :version_not_found} = Secrets.revoke(@plain, max_version(@plain) + 1000, admin_actor())
        end)

      assert rows == []
    end
  end

  describe "AC10/AC11: reveal" do
    setup do
      config!(stores: [db_store()], allow_read: true, posture: "normal")
      :ok
    end

    test "writes exactly one secret_revealed row with name + version + fingerprint" do
      value = "ac11-reveal-plaintext-" <> unique_value("r")
      {:ok, %{version: v}} = Secrets.put(@plain, value, admin_actor())

      {result, rows} = new_rows("secret_revealed", @plain, fn -> Secrets.reveal(@plain, compliance_actor()) end)

      assert result == {:ok, value}
      assert [row] = rows
      assert row.action == "secret_revealed"
      assert row.target_type == "secret"
      assert row.target_id == @plain
      assert row.actor_user_id == compliance_actor().id
      assert row.metadata == %{"name" => @plain, "version" => v, "fingerprint" => fingerprint(value)}

      ct = version_row(@plain, v).ciphertext
      refute_secret_material(row, value, [ct])
    end

    test "a denied reveal writes no secret_revealed row and returns no plaintext" do
      {:ok, _} = Secrets.put(@plain, unique_value("ac11-denied"), admin_actor())

      {result, rows} =
        new_rows("secret_revealed", @plain, fn ->
          config!(stores: [db_store()], allow_read: false)
          r1 = Secrets.reveal(@plain, compliance_actor())
          config!(stores: [db_store()], allow_read: true, posture: "normal")
          r2 = Secrets.reveal(@plain, admin_map_actor())
          {r1, r2}
        end)

      assert result == {{:error, :read_disabled}, {:error, :read_disabled}}
      assert rows == []
    end
  end

  describe "AC6/AC10: ENV-authoritative write is rejected, audited, and writes no row" do
    test "returns {:error, :env_authoritative}, adds no version, writes a secret_write_rejected row" do
      {:ok, %{version: v}} = Secrets.put(@plain, db_value = unique_value("ac6-db"), admin_actor())

      config!(stores: [env_store(), db_store()])
      env_value = "ac6-env-plaintext-" <> unique_value("e")
      attempted = "ac6-attempted-plaintext-" <> unique_value("a")
      set_env!(%{@var => env_value})

      versions_before = versions(@plain)

      {result, rows} =
        new_rows("secret_write_rejected", @plain, fn -> Secrets.put(@plain, attempted, admin_actor()) end)

      assert result == {:error, :env_authoritative}

      # no version row, pointer unchanged
      assert versions(@plain) == versions_before
      assert active_version(@plain) == v

      assert [row] = rows
      assert row.action == "secret_write_rejected"
      assert row.target_type == "secret"
      assert row.target_id == @plain
      assert row.actor_user_id == admin_actor()
      assert row.metadata["name"] == @plain
      assert Map.has_key?(row.metadata, "reason")

      for plaintext <- [env_value, attempted, db_value] do
        refute_secret_material(row, plaintext, Enum.map(versions_before, & &1.ciphertext))
      end
    end
  end

  describe "AC10: ENV/DB conflict at boot (Boot.audit_conflicts/0)" do
    test "an ENV value whose fingerprint differs from the active DB version writes secret_env_conflict" do
      db_value = "ac10-conflict-db-" <> unique_value("d")
      env_value = "ac10-conflict-env-" <> unique_value("e")
      {:ok, %{version: v}} = Secrets.put(@hyphen, db_value, admin_actor())

      config!([])
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_HYPHEN_KEY" => env_value})

      {_, rows} = new_rows("secret_env_conflict", @hyphen, fn -> Nebu.Secrets.Boot.audit_conflicts() end)

      assert [row] = rows
      assert row.action == "secret_env_conflict"
      assert row.target_type == "secret"
      assert row.target_id == @hyphen
      assert row.actor_user_id == "system:secrets"

      assert row.metadata == %{
               "name" => @hyphen,
               "env_fingerprint" => fingerprint(env_value),
               "db_version" => v,
               "db_fingerprint" => fingerprint(db_value)
             }

      ct = version_row(@hyphen, v).ciphertext
      refute_secret_material(row, env_value, [ct])
      refute_secret_material(row, db_value, [ct])
    end

    test "equal fingerprints (ENV == active DB value) are no conflict" do
      value = unique_value("ac10-noconflict")
      {:ok, _} = Secrets.put(@hyphen, value, admin_actor())

      config!([])
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_HYPHEN_KEY" => value})

      {_, rows} = new_rows("secret_env_conflict", @hyphen, fn -> Nebu.Secrets.Boot.audit_conflicts() end)
      assert rows == []
    end

    test "ENV without a DB version, or a DB version without ENV, are no conflict" do
      {:ok, _} = Secrets.put(@hyphen, unique_value("ac10-db-only"), admin_actor())
      config!([])

      # DB only
      set_env!(%{})
      {_, rows} = new_rows("secret_env_conflict", @hyphen, fn -> Nebu.Secrets.Boot.audit_conflicts() end)
      assert rows == []

      # ENV only, for a secret without any DB version ("test.alpha.exact" is never put by tests)
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_EXACT" => unique_value("ac10-env-only")})
      {_, rows} = new_rows("secret_env_conflict", "test.alpha.exact", fn -> Nebu.Secrets.Boot.audit_conflicts() end)
      assert rows == []
    end

    test "the conflict is audited with fingerprints only - nothing is logged with a value" do
      db_value = "ac10-conflict-log-db-" <> unique_value("d")
      env_value = "ac10-conflict-log-env-" <> unique_value("e")
      {:ok, _} = Secrets.put(@hyphen, db_value, admin_actor())

      config!([])
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_HYPHEN_KEY" => env_value})

      log = capture_log(fn -> Nebu.Secrets.Boot.audit_conflicts() end)

      for v <- [db_value, env_value, fingerprint(db_value), fingerprint(env_value)] do
        refute log =~ v
      end
    end
  end

  describe "AC10: audit failures never break put/revoke" do
    test "put and revoke succeed when the audit write fails; the log names no value, fingerprint or ciphertext" do
      Application.put_env(:compliance, :repo, Nebu.Secrets.TestSupport.FailingRepo)
      value = "ac10-auditfail-plaintext-" <> unique_value("f")

      log =
        capture_log(fn ->
          assert {:ok, %{version: v, fingerprint: fp}} = Secrets.put(@plain, value, admin_actor())
          assert fp == fingerprint(value)
          assert active_version(@plain) == v

          ct = version_row(@plain, v).ciphertext
          send(self(), {:written, v, ct})

          assert {:ok, %{version: ^v}} = Secrets.revoke(@plain, v, admin_actor())
          assert version_row(@plain, v).revoked_at != nil
        end)

      assert_received {:written, _v, ct}
      refute log =~ value
      refute log =~ fingerprint(value)
      refute log =~ ct
    end
  end
end
