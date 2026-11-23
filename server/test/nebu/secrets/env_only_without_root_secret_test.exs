defmodule Nebu.Secrets.EnvOnlyWithoutRootSecretTest do
  @moduledoc """
  RED-phase regression tests for item 3 of the bug run `secrets-followups-hardening`
  (epic `secrets-module`, follow-up "LOW 1-3" of `secret-fingerprint-hmac`).

  An ENV-only installation WITHOUT `NEBU_INTERNAL_SECRET` is allowed (`SecretBox.validate_keyring!/0`
  returns `:ok`), but `Nebu.Secrets.fetch/1` and `status/1` raised a `RuntimeError`: the ENV store
  computes the keyed fingerprint eagerly and the fingerprint needs a keyring key.

  Required behaviour:

    * `fetch/1` returns the ENV value and `status/1` reports the ENV source WITHOUT a keyring;
      the fingerprint is simply absent (`nil`).
    * A DB write (`put/3`) without a root secret stays fail-closed: a clear error naming the rule,
      never the value.
    * `Nebu.Secrets.fingerprint/1` itself stays strict (still raises without a root secret).
    * With a keyring nothing changes: the ENV resolution carries the keyed fingerprint.

  Tests touch process/Application env: `async: false`. Everything that is set is restored
  (`Nebu.Secrets.TestSupport.isolate!/0` for the Application env + cache, `no_root_secret!/0` for the
  `NEBU_INTERNAL_SECRET*` variables, an explicit `on_exit` for the `SECRETS_VAL_*` variable).
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Nebu.Secrets.TestSupport

  alias Nebu.Secrets
  alias Nebu.Secrets.Secret

  @name "test.alpha.hyphen-key"
  @env_var "SECRETS_VAL_TEST_ALPHA_HYPHEN_KEY"
  @root "env-only-root-secret-0123456789abcdef-synthetic"

  setup do
    # isolate!/0 MUST run first (it snapshots the Application env it later restores)
    isolate!()
    # no keyring at all: no app env, no NEBU_INTERNAL_SECRET[_FILE|_PREVIOUS[_FILE]] (restored on exit)
    no_root_secret!()
    :ok
  end

  # `{:raised, message}` | `{:returned, term}` of a call
  defp outcome(fun) do
    {:returned, fun.()}
  rescue
    error -> {:raised, Exception.message(error)}
  end

  defp assert_blank_status(status) do
    assert status.source == :env
    assert status.fingerprint == nil
    assert status.version == nil
    assert status.not_after == nil
    assert status.created_at == nil
  end

  describe "item 3: ENV-only without a root secret" do
    @tag ac: "bug-secrets-followups-hardening-3"
    test "fetch/1 returns the ENV value" do
      value = unique_value("env-only-fetch")
      set_env!(%{@env_var => value})

      assert {:ok, secret} = Secrets.fetch(@name)
      assert Secret.expose(secret) == value
    end

    @tag ac: "bug-secrets-followups-hardening-3"
    test "status/1 reports the ENV source with a nil fingerprint and does not raise" do
      value = unique_value("env-only-status")
      set_env!(%{@env_var => value})

      status = Secrets.status(@name)

      assert_blank_status(status)
      # ENV is authoritative: the admin UI must show the secret read-only
      assert status.writable? == false
    end

    @tag ac: "bug-secrets-followups-hardening-3"
    test "list/0 (the admin overview) does not raise and carries the nil fingerprint" do
      set_env!(%{@env_var => unique_value("env-only-list")})

      entry = Enum.find(Secrets.list(), &(&1.name == @name))

      assert entry, "the registered secret must be listed"
      assert_blank_status(entry.status)
    end

    @tag ac: "bug-secrets-followups-hardening-3"
    test "a secret read from a _FILE variable works without a keyring too" do
      value = unique_value("env-only-file")
      path = "/run/secrets/env-only-without-root-secret-#{System.unique_integer([:positive])}"
      set_env!(%{(@env_var <> "_FILE") => path})
      set_files!(%{path => {:ok, value <> "\n"}})

      assert {:ok, secret} = Secrets.fetch(@name)
      assert Secret.expose(secret) == value
      assert_blank_status(Secrets.status(@name))
    end

    @tag ac: "bug-secrets-followups-hardening-3"
    test "a real process environment variable works without a keyring (no env reader seam)" do
      value = unique_value("env-only-system")
      previous = System.get_env(@env_var)

      on_exit(fn ->
        if previous, do: System.put_env(@env_var, previous), else: System.delete_env(@env_var)
        reset_cache!()
      end)

      Application.delete_env(:nebu, :secrets_env_reader)
      System.put_env(@env_var, value)
      reset_cache!()

      assert {:ok, secret} = Secrets.fetch(@name)
      assert Secret.expose(secret) == value
      assert_blank_status(Secrets.status(@name))
    end

    @tag ac: "bug-secrets-followups-hardening-3"
    test "neither the result, the status nor the log carries the value" do
      value = "env-only-leak-check-" <> unique_value("leak")
      set_env!(%{@env_var => value})

      {results, log} =
        with_log(fn ->
          {:ok, secret} = Secrets.fetch(@name)
          # Secret redacts via Inspect/String.Chars only (its value sits in a closure), so check the rendered forms
          [inspect(secret), to_string(secret), Secrets.status(@name), Secrets.list()]
        end)

      refute contains?(results, value), "the value leaked into a redacted result / status"
      refute log =~ value
    end

    @tag ac: "bug-secrets-followups-hardening-3"
    test "the fingerprint appears as soon as a keyring exists (nothing is cached without it)" do
      value = unique_value("env-only-then-keyring")
      set_env!(%{@env_var => value})

      assert_blank_status(Secrets.status(@name))

      Application.put_env(:nebu_http, :admin_secret_at_rest, @root)

      assert Secrets.status(@name).fingerprint == Secrets.fingerprint(value)
      assert Secrets.status(@name).fingerprint =~ ~r/\A[0-9a-f]{16}\z/
    end

    @tag ac: "bug-secrets-followups-hardening-3"
    test "with a keyring the ENV resolution still carries the keyed fingerprint" do
      value = unique_value("env-with-keyring")
      Application.put_env(:nebu_http, :admin_secret_at_rest, @root)
      set_env!(%{@env_var => value})

      assert {:ok, secret} = Secrets.fetch(@name)
      assert Secret.expose(secret) == value
      assert Secrets.status(@name).fingerprint == Secrets.fingerprint(value)

      {:ok, mapping} = Nebu.Secrets.Store.Env.snapshot()
      assert {:ok, %{fingerprint: fp}} = Nebu.Secrets.Store.Env.resolve(@name, mapping)
      assert fp == Secrets.fingerprint(value)
    end

    @tag ac: "bug-secrets-followups-hardening-3"
    test "a missing ENV value without a keyring is still :not_set (unset secret, no raise)" do
      set_env!(%{})

      assert {:error, :not_set} = Secrets.fetch(@name)
      assert Secrets.status(@name).source == :unset
    end
  end

  describe "item 3: writes stay fail-closed without a root secret" do
    @tag ac: "bug-secrets-followups-hardening-3"
    test "put/3 to the database chain fails closed with an error naming the rule, never the value" do
      config!(stores: [db_store()])
      set_env!(%{})
      value = "env-only-put-" <> unique_value("put")

      log =
        capture_log(fn ->
          outcome = outcome(fn -> Secrets.put(@name, value, admin_actor()) end)

          refute match?({:returned, {:ok, _}}, outcome), "a write without a root secret must never succeed"
          refute contains?(outcome, value), "the value leaked into the error term"

          # put/3 checks the root secret before anything else: it always raises, naming the variable
          assert {:raised, message} = outcome
          assert message =~ "NEBU_INTERNAL_SECRET"
        end)

      refute log =~ value
    end

    @tag ac: "bug-secrets-followups-hardening-3"
    test "put/3 against an ENV-authoritative secret without a keyring is not a success and leaks nothing" do
      env_value = unique_value("env-only-authoritative")
      attempted = "env-only-attempt-" <> unique_value("attempt")
      set_env!(%{@env_var => env_value})

      outcome = outcome(fn -> Secrets.put(@name, attempted, admin_actor()) end)

      refute match?({:returned, {:ok, _}}, outcome)
      refute contains?(outcome, attempted)
      refute contains?(outcome, env_value)
    end
  end

  describe "item 3: fingerprint/1 itself stays strict" do
    @tag ac: "bug-secrets-followups-hardening-3"
    test "fingerprint/1 still raises a RuntimeError naming the rule when no root secret is configured" do
      value = "env-only-strict-" <> unique_value("strict")

      assert {:raised, message} = outcome(fn -> Secrets.fingerprint(value) end)

      assert message =~ "NEBU_INTERNAL_SECRET"
      refute message =~ value
    end

    @tag ac: "bug-secrets-followups-hardening-3"
    test "fingerprint_matches?/2 still raises without a root secret and never matches silently" do
      value = "env-only-strict-match-" <> unique_value("strict")

      assert {:raised, message} = outcome(fn -> Secrets.fingerprint_matches?(value, "0000000000000000") end)

      assert message =~ "NEBU_INTERNAL_SECRET"
      refute message =~ value
    end
  end
end
