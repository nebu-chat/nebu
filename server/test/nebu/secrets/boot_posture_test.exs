defmodule Nebu.Secrets.BootPostureTest do
  @moduledoc """
  RED-phase ATDD tests for story `secrets-foundation` (epic `secrets-module`, ADR-033 §4).

  Covers the boot half of AC11 ("In the compliance posture (ADR-023) the application refuses
  to boot with `SECRETS_ALLOW_READ=true`") and the application wiring:

    * `Nebu.Secrets.Boot.verify!/0` posture guard, called directly (no second application is
      booted); `Nebu.Application` aborts because `verify!/0` runs at the top of `start/2`
      without a rescue (asserted statically on server/lib/nebu/application.ex).
    * `Nebu.Secrets.Config.compliance_posture?/0`.
    * `config/runtime.exs` feeds `config :nebu, :secrets` from `SECRETS_ALLOW_ENV_OVERWRITE`,
      `SECRETS_ALLOW_READ` and `NEBU_DEPLOYMENT_POSTURE` (static).

  ## Contract pinned here (Dev Notes "Precedence, status/1, fetch/1, reveal/2 - Posture")

    * Config keys under `config :nebu, :secrets`: `allow_env_overwrite:`, `allow_read:` (booleans)
      and `posture:` - the RAW `NEBU_DEPLOYMENT_POSTURE` string (`"compliance"` | `"normal"`,
      matched case-insensitively) or `nil` when unset. (The key name `posture` is the tests'
      choice; the Dev Notes only say the value comes from `NEBU_DEPLOYMENT_POSTURE`.)
    * UNSET posture counts as `compliance` for the guard (fail closed).
    * `verify!/0` raises when `allow_read == true` and the posture is compliance or unset.
      It passes with posture normal, or whenever `allow_read` is false/unset.
    * Any posture value other than compliance/normal raises (even with `allow_read` off).
    * The raise messages name only the VARIABLES (`SECRETS_ALLOW_READ`, `NEBU_DEPLOYMENT_POSTURE`),
      never an offending configured value.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Nebu.Secrets.TestSupport

  alias Nebu.Secrets.{Boot, Config}

  @root Path.expand("../../..", __DIR__)

  setup do
    isolate!()
    :ok
  end

  # Runs verify!/0 and returns {:ok, :passed} | {:raised, message}; the log is swallowed.
  defp verify do
    capture_log(fn ->
      send(self(), {:result, run_verify()})
    end)

    receive do
      {:result, r} -> r
    end
  end

  defp run_verify do
    Boot.verify!()
    :passed
  rescue
    # a missing Boot module (red phase) must fail the test, not count as "raised"
    e in UndefinedFunctionError -> reraise e, __STACKTRACE__
    e -> {:raised, Exception.message(e)}
  end

  describe "AC11: Boot.verify!/0 refuses SECRETS_ALLOW_READ=true in the compliance posture" do
    test "allow_read=true + posture 'compliance' raises" do
      config!(allow_read: true, posture: "compliance")
      assert {:raised, msg} = verify()
      assert msg =~ "SECRETS_ALLOW_READ"
      assert msg =~ "NEBU_DEPLOYMENT_POSTURE"
    end

    test "posture matching is case-insensitive" do
      for p <- ["COMPLIANCE", "Compliance", "cOmPlIaNcE"] do
        config!(allow_read: true, posture: p)
        assert {:raised, _} = verify(), "posture #{inspect(p)} must count as compliance"
      end
    end

    test "allow_read=true + posture UNSET raises (unset counts as compliance, fail closed)" do
      config!(allow_read: true)
      assert {:raised, msg} = verify()
      assert msg =~ "SECRETS_ALLOW_READ"

      config!(allow_read: true, posture: nil)
      assert {:raised, _} = verify()
    end

    test "allow_read=true + posture 'normal' passes (also upper/mixed case)" do
      for p <- ["normal", "NORMAL", "Normal"] do
        config!(allow_read: true, posture: p)
        assert verify() == :passed, "posture #{inspect(p)} with allow_read=true must boot"
      end
    end

    test "allow_read=false / unset passes in every valid posture" do
      for posture <- ["compliance", "normal", nil], allow_read <- [false, :unset] do
        kw =
          [posture: posture]
          |> then(fn kw -> if allow_read == :unset, do: kw, else: [allow_read: false] ++ kw end)

        config!(kw)
        assert verify() == :passed, "allow_read=#{inspect(allow_read)} posture=#{inspect(posture)} must boot"
      end
    end

    test "the default configuration (nothing set) boots" do
      Application.delete_env(:nebu, :secrets)
      reset_cache!()
      assert verify() == :passed
    end

    test "an invalid posture value raises even with allow_read off, and the message does not echo the value" do
      for bad <- ["weird-posture-value-xyz", "zzstrictzz", "zzprodzz"] do
        config!(allow_read: false, posture: bad)
        assert {:raised, msg} = verify(), "posture #{inspect(bad)} must raise"
        assert msg =~ "NEBU_DEPLOYMENT_POSTURE"
        refute msg =~ bad
      end
    end

    test "the raise message names only variables - no configured ENV value is echoed" do
      config!(allow_read: true, posture: "compliance")
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY" => "must-not-appear-in-boot-error"})

      assert {:raised, msg} = verify()
      refute msg =~ "must-not-appear-in-boot-error"
    end
  end

  describe "AC11: Config.compliance_posture?/0" do
    test "unset -> true (fail closed)" do
      config!([])
      assert Config.compliance_posture?() == true
      config!(posture: nil)
      assert Config.compliance_posture?() == true
    end

    test "compliance (any case) -> true, normal (any case) -> false" do
      for p <- ["compliance", "COMPLIANCE", "Compliance"] do
        config!(posture: p)
        assert Config.compliance_posture?() == true
      end

      for p <- ["normal", "NORMAL", "Normal"] do
        config!(posture: p)
        assert Config.compliance_posture?() == false
      end
    end
  end

  describe "AC11: runtime.exs populates config :nebu, :secrets" do
    setup do
      {:ok, src: File.read!(Path.join(@root, "config/runtime.exs"))}
    end

    test "reads SECRETS_ALLOW_ENV_OVERWRITE, SECRETS_ALLOW_READ and NEBU_DEPLOYMENT_POSTURE", %{src: src} do
      assert src =~ "SECRETS_ALLOW_ENV_OVERWRITE"
      assert src =~ "SECRETS_ALLOW_READ"
      assert src =~ "NEBU_DEPLOYMENT_POSTURE"
      assert src =~ ~r/config\s+:nebu\s*,\s*:secrets\b/
    end

    test "both switches default to false (only an explicit \"true\" enables them)", %{src: src} do
      assert src =~ "SECRETS_ALLOW_READ" and src =~ "SECRETS_ALLOW_ENV_OVERWRITE"

      # Neither variable may be parsed with a truthy default.
      refute src =~ ~r/SECRETS_ALLOW_READ["']\s*,\s*["']true["']/
      refute src =~ ~r/SECRETS_ALLOW_ENV_OVERWRITE["']\s*,\s*["']true["']/
    end
  end

  describe "AC10/AC11: Nebu.Application wiring (static; no second application is booted)" do
    setup do
      {:ok, src: File.read!(Path.join(@root, "lib/nebu/application.ex"))}
    end

    test "Boot.verify!/0 is called, unwrapped, at the top of start/2 (before any child starts)", %{src: src} do
      assert src =~ ~r/^\s*(?::ok\s*=\s*)?Nebu\.Secrets\.Boot\.verify!\(\)\s*$/m,
             "start/2 must call Nebu.Secrets.Boot.verify!() as a bare statement (no try/rescue) so a raise aborts boot"

      # anchored index of the bare call statement (a moduledoc/comment mention must not count)
      [{verify_at, _}] =
        Regex.run(~r/^\s*(?::ok\s*=\s*)?Nebu\.Secrets\.Boot\.verify!\(\)\s*$/m, src, return: :index)

      {start_at, _} = :binary.match(src, "def start(")
      {first_table_at, _} = :binary.match(src, "Nebu.Web.TokenDenylist.init_table()")
      {sup_at, _} = :binary.match(src, "Supervisor.start_link(children")

      assert start_at < verify_at
      assert verify_at < first_table_at
      assert verify_at < sup_at
    end

    test "Boot.audit_conflicts/0 runs as a supervised restart: :temporary task", %{src: src} do
      assert src =~ "audit_conflicts"
      assert src =~ ":temporary"
    end

    test "the secrets cache is started unconditionally (not behind a start_* flag)", %{src: src} do
      assert src =~ "Nebu.Secrets"
      refute src =~ ~r/start_secrets/
    end
  end
end
