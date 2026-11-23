defmodule Nebu.Secrets.RevealNonUtf8Test do
  @moduledoc """
  ATDD for the bug "non-UTF-8 reveal leaks the secret into the crash log" (Kassandra MEDIUM of secrets-admin-ui).

  Unit level, DB-free via the ENV store and the fake audit repo (same seams as `reveal_test.exs`).
  The LiveView half (notice names the rule, `revealed` stays nil) lives in
  `server/test/nebu/admin/secrets_live_test.exs` (describe "reveal of a non-UTF-8 value"), because that
  file already holds the reveal mount/session setup.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Nebu.Secrets.TestSupport

  alias Nebu.Secrets

  @name "test.alpha.plain_key"
  @var "SECRETS_VAL_TEST_ALPHA_PLAIN_KEY"

  # not valid UTF-8 (0xFF 0xFE can never start a UTF-8 sequence) but with a recognisable ASCII tail
  @bad <<0xFF, 0xFE, "hunter2">>
  # valid UTF-8, multi-byte (umlaut, CJK, 4-byte emoji)
  @multibyte "hünter2-日本語-🔑"

  setup do
    isolate!()
    config!(stores: [Nebu.Secrets.Store.Env], allow_read: true, posture: "normal")
    {:ok, bucket: install_fake_audit_repo!()}
  end

  defp leaks?(term) do
    contains?(term, "hunter2") or contains?(term, Base.encode64(@bad)) or contains?(term, Base.encode16(@bad, case: :lower)) or
      inspect(term, limit: :infinity, binaries: :as_binaries) =~ "hunter2"
  end

  # Scenario: reveal of a non-UTF-8 value is refused (Kassandra MEDIUM, secrets-admin-ui)
  #   Given an ENV-provided secret whose value is not valid UTF-8
  #   When a compliance actor reveals it with SECRETS_ALLOW_READ=true
  #   Then the result is {:error, :not_displayable} and no secret_revealed audit row exists
  @tag ac: "bug-nebu-secrets-reveal-2-returns-a-non-utf"
  test "reveal refuses a value that is not valid UTF-8 and writes no audit row",
       %{bucket: bucket} do
    set_env!(%{@var => @bad})
    refute String.valid?(@bad)

    assert Secrets.reveal(@name, compliance_actor()) == {:error, :not_displayable}

    # nothing was revealed, so nothing is audited as revealed
    refute Enum.any?(audit_rows(bucket), &(&1.action == "secret_revealed"))
    assert audit_rows(bucket) == []
  end

  # Given a non-UTF-8 value / When reveal/2 refuses it / Then neither the result, the audit rows nor the log hold the value or a prefix
  @tag ac: "reveal-non-utf8-no-leak"
  test "the not_displayable result, the audit bucket and the log never contain the value or a prefix of it", %{bucket: bucket} do
    set_env!(%{@var => @bad})

    log =
      capture_log(fn ->
        send(self(), {:result, Secrets.reveal(@name, compliance_actor())})
      end)

    assert_received {:result, {:error, :not_displayable} = result}

    refute leaks?(result)
    refute leaks?(audit_rows(bucket))
    refute log =~ "hunter2"
    refute log =~ "\xFF\xFE"
    refute log =~ Base.encode64(@bad)
    refute log =~ Base.encode16(@bad, case: :lower)
    refute log =~ Base.encode16(@bad)
  end

  # Given a non-UTF-8 value and a broken audit repo / When revealed / Then the UTF-8 check runs BEFORE the audit write
  @tag ac: "reveal-non-utf8-check-before-audit"
  test "the UTF-8 check happens before the audit write: a failing audit repo still yields :not_displayable" do
    set_env!(%{@var => @bad})
    Application.put_env(:compliance, :repo, Nebu.Secrets.TestSupport.FailingRepo)

    log =
      capture_log(fn ->
        send(self(), {:result, Secrets.reveal(@name, compliance_actor())})
      end)

    assert_received {:result, {:error, :not_displayable}}
    refute log =~ "hunter2"
    # the audit write was never attempted
    refute log =~ "audit write"
  end

  # Given a non-UTF-8 value / When revealed twice / Then still no audit row and a stable result (no state is consumed)
  @tag ac: "reveal-non-utf8-repeatable"
  test "revealing a non-UTF-8 value repeatedly stays :not_displayable and writes no audit row", %{bucket: bucket} do
    set_env!(%{@var => @bad})

    assert Secrets.reveal(@name, compliance_actor()) == {:error, :not_displayable}
    assert Secrets.reveal(@name, compliance_actor()) == {:error, :not_displayable}
    assert audit_rows(bucket) == []
  end

  # Given a valid multi-byte UTF-8 value / When revealed / Then it is returned exactly, with its audit row (regression guard)
  @tag ac: "reveal-utf8-regression"
  test "a valid multi-byte UTF-8 value still reveals exactly as before, with its audit row", %{bucket: bucket} do
    set_env!(%{@var => @multibyte})
    assert String.valid?(@multibyte)

    assert Secrets.reveal(@name, compliance_actor()) == {:ok, @multibyte}

    assert [row] = audit_rows(bucket)
    assert row.action == "secret_revealed"
    assert row.target_type == "secret"
    assert row.target_id == @name
    assert row.actor_user_id == compliance_actor().id
    assert meta(row.metadata, :name) == @name
    assert meta(row.metadata, :fingerprint) == fingerprint(@multibyte)
    refute contains?(row, @multibyte)
  end

  # Given a plain ASCII value / When revealed / Then the happy path is unchanged
  @tag ac: "reveal-utf8-regression-ascii"
  test "a plain ASCII value still reveals with exactly one audit row", %{bucket: bucket} do
    set_env!(%{@var => "plain-ascii-value"})

    assert Secrets.reveal(@name, compliance_actor()) == {:ok, "plain-ascii-value"}
    assert [%{action: "secret_revealed"}] = audit_rows(bucket)
  end

  # Given a valid UTF-8 value with control characters / When revealed / Then it reveals (guards against String.printable?/1)
  @tag ac: "reveal-utf8-regression-control-chars"
  test "a valid UTF-8 value with control characters still reveals, with its audit row", %{bucket: bucket} do
    value = "l1\nl2\t\0"
    set_env!(%{@var => value})
    assert String.valid?(value)

    assert Secrets.reveal(@name, compliance_actor()) == {:ok, value}
    assert [%{action: "secret_revealed"}] = audit_rows(bucket)
  end

  # Given a value with a truncated multi-byte tail / When revealed / Then :not_displayable and no audit row
  @tag ac: "reveal-non-utf8-truncated-multibyte"
  test "a truncated multi-byte tail is not displayable and writes no audit row", %{bucket: bucket} do
    bad = <<"ok-", 0xE6, 0x97>>
    set_env!(%{@var => bad})
    refute String.valid?(bad)

    assert Secrets.reveal(@name, compliance_actor()) == {:error, :not_displayable}
    assert audit_rows(bucket) == []
  end
end
