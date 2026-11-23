defmodule Nebu.Compliance.AuditWriterSecretsActionsTest do
  @moduledoc """
  Allowlist regression test for `secrets-module/secrets-foundation` (AC10) - mirrors
  `AuditWriterMediaActionsTest` exactly (same `FakeRepo`-injection pattern).

  The five new audit actions of ADR-033 §6 must be in `AuditWriter.@known_actions`
  (`server/lib/nebu/compliance/audit_writer.ex`), otherwise every `Nebu.Secrets` audit call
  silently degrades to `{:error, :audit_unknown_action}` (logged at Logger.error only) and the
  event vanishes from the compliance record while the secret change itself still commits.

    * `secret_put`, `secret_revoked`, `secret_revealed`, `secret_write_rejected`,
      `secret_env_conflict`

  RED until dev-story adds them (and documents them in the allowlist's comment block).
  """

  use ExUnit.Case, async: false

  alias Nebu.Compliance.AuditWriter

  defmodule FakeRepo do
    @moduledoc "In-process fake for Nebu.Repo. Test-private."

    def transaction(fun) when is_function(fun, 0) do
      result = fun.()
      {:ok, result}
    end

    def insert(struct, _opts \\ []) do
      bucket = Application.get_env(:compliance, :__test_fake_repo_bucket__)
      if bucket, do: Agent.update(bucket, fn rows -> [struct | rows] end)
      {:ok, struct}
    end

    def insert!(struct, opts \\ []) do
      {:ok, s} = insert(struct, opts)
      s
    end
  end

  setup do
    {:ok, bucket} = Agent.start_link(fn -> [] end)
    Application.put_env(:compliance, :__test_fake_repo_bucket__, bucket)
    Application.put_env(:compliance, :repo, FakeRepo)

    on_exit(fn ->
      Application.delete_env(:compliance, :__test_fake_repo_bucket__)
      Application.delete_env(:compliance, :repo)
    end)

    {:ok, bucket: bucket}
  end

  @fp "0123456789abcdef"

  @cases [
    {"secret_put", "success", %{name: "test.alpha.plain_key", version: 1, fingerprint: @fp}},
    {"secret_revoked", "success", %{name: "test.alpha.plain_key", version: 1, fingerprint: @fp}},
    {"secret_revealed", "success", %{name: "test.alpha.plain_key", version: 1, fingerprint: @fp}},
    {"secret_write_rejected", "failure",
     %{name: "test.alpha.plain_key", version: nil, fingerprint: nil, reason: "env_authoritative"}},
    {"secret_env_conflict", "success",
     %{name: "test.alpha.plain_key", env_fingerprint: @fp, db_version: 2, db_fingerprint: "fedcba9876543210"}}
  ]

  for {action, outcome, metadata} <- @cases do
    test ~s|log/7 - action "#{action}" returns :ok and persists exactly one row|, %{bucket: bucket} do
      action = unquote(action)

      result =
        AuditWriter.log(
          "system:secrets",
          action,
          "secret",
          "test.alpha.plain_key",
          unquote(Macro.escape(metadata)),
          unquote(outcome)
        )

      refute result == {:error, :audit_unknown_action},
             ~s|"#{action}" must be in @known_actions, got #{inspect(result)}|

      assert result == :ok

      assert [row] = Agent.get(bucket, & &1)
      assert row.action == action
      assert row.target_type == "secret"
      assert row.target_id == "test.alpha.plain_key"
      assert row.outcome == unquote(outcome)
      assert row.metadata == unquote(Macro.escape(metadata))
    end
  end

  test "an unknown secret_* action is still rejected (allowlist is not a prefix match)", %{bucket: bucket} do
    result = AuditWriter.log("system:secrets", "secret_deleted", "secret", "x.y.z", %{}, "success")

    assert result == {:error, :audit_unknown_action}
    assert Agent.get(bucket, & &1) == []
  end
end
