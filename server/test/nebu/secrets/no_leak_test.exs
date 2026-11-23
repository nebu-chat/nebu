defmodule Nebu.Secrets.NoLeakTest do
  @moduledoc """
  RED-phase ATDD tests for story `secrets-foundation` (epic `secrets-module`).

  DB-free half of the "No Sensitive Data in Logs Law" assertions of AC10 and AC12:

    * `fetch/1`, `status/1`, `list/0`, `reveal/2`, `Boot.verify!/0` and every failure path
      emit NO plaintext, file content, key material or fingerprint into captured logs - at
      `:debug` level too (`isolate!/0` sets the Logger level to `:debug`).
    * Error tuples and exception messages carry no plaintext.
    * Telemetry events attached for the duration of a call carry no plaintext either (no
      `Nebu.Secrets` event may carry a value; this DB-free run attaches to the secrets event
      prefix `[:nebu, :secrets, ...]` if one is ever emitted and to the Phoenix/Ecto query event).

  Fingerprints are allowed ONLY in the `secret_versions` row, the audit row and `status/1`
  (Dev Notes) - never in any Logger call, asserted here for every operation.

  The put/revoke/DB half is in `secrets_no_leak_integration_test.exs`.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Nebu.Secrets.TestSupport

  alias Nebu.Secrets

  @name "test.alpha.plain_key"
  @var "SECRETS_VAL_TEST_ALPHA_PLAIN_KEY"

  setup do
    isolate!()
    value = "ac10-plaintext-" <> unique_value("noleak")
    set_env!(%{@var => value})
    {:ok, value: value, fp: fingerprint(value)}
  end

  defp assert_clean(log, value, fp) do
    refute log =~ value, "plaintext leaked into the log"
    refute log =~ fp, "fingerprint leaked into the log"
    refute log =~ Base.encode16(value, case: :lower), "hex plaintext leaked into the log"
    refute log =~ Base.encode16(value, case: :upper), "hex plaintext leaked into the log"
    refute log =~ Base.encode64(value), "base64 plaintext leaked into the log"
  end

  describe "AC10/AC12: Logger output (at :debug)" do
    test "fetch/1 (ok and not_set)", %{value: value, fp: fp} do
      assert Logger.level() == :debug

      log =
        capture_log(fn ->
          assert {:ok, _} = Secrets.fetch(@name)
          assert {:error, :not_set} = Secrets.fetch("test.alpha.required_key")
          assert {:error, :unregistered} = Secrets.fetch("nope.nope.nope")
        end)

      assert_clean(log, value, fp)
    end

    test "status/1 and list/0", %{value: value, fp: fp} do
      log =
        capture_log(fn ->
          Secrets.status(@name)
          Secrets.list()
        end)

      assert_clean(log, value, fp)
    end

    test "reveal/2 (denied, allowed, unregistered)", %{value: value, fp: fp} do
      install_fake_audit_repo!()

      log =
        capture_log(fn ->
          config!(stores: [Nebu.Secrets.Store.Env], allow_read: false)
          assert {:error, :read_disabled} = Secrets.reveal(@name, compliance_actor())

          config!(stores: [Nebu.Secrets.Store.Env], allow_read: true, posture: "normal")
          assert {:ok, ^value} = Secrets.reveal(@name, compliance_actor())
          assert {:error, :unregistered} = Secrets.reveal("nope.nope.nope", compliance_actor())
        end)

      assert_clean(log, value, fp)
    end

    test "a _FILE secret: content, path and fingerprint never logged", %{} do
      content = "file-plaintext-" <> unique_value("file")
      path = "/run/secrets/noleak-distinct-path"
      set_env!(%{@var <> "_FILE" => path})
      set_files!(%{path => {:ok, content <> "\n"}})

      log =
        capture_log(fn ->
          assert {:ok, _} = Secrets.fetch(@name)
          Secrets.status(@name)
          Secrets.list()
        end)

      assert_clean(log, content, fingerprint(content))
      refute log =~ path
    end

    test "failure path: unreadable _FILE", %{} do
      path = "/run/secrets/unreadable-distinct-path"
      set_env!(%{@var <> "_FILE" => path, @var => "plain-should-not-leak-either"})
      set_files!(%{path => {:error, :eacces}})

      log = capture_log(fn -> assert {:error, :store_unavailable} = Secrets.fetch(@name) end)

      refute log =~ path
      refute log =~ "plain-should-not-leak-either"
      refute log =~ fingerprint("plain-should-not-leak-either")
    end

    test "failure path: rejected ENV-authoritative put (neither the ENV value nor the attempted value)", %{
      value: value,
      fp: fp
    } do
      install_fake_audit_repo!()
      config!(stores: [Nebu.Secrets.Store.Env, Nebu.Secrets.Store.Db])
      attempted = "attempted-" <> unique_value("attempt")

      log =
        capture_log(fn ->
          assert {:error, :env_authoritative} = Secrets.put(@name, attempted, admin_actor())
        end)

      assert_clean(log, value, fp)
      assert_clean(log, attempted, fingerprint(attempted))
    end

    test "failure path: validation errors never log the offered value", %{} do
      offered = String.duplicate("z", 17) <> unique_value("offered")

      log =
        capture_log(fn ->
          assert {:error, :too_large} = Secrets.put("test.beta.small", offered, admin_actor())
          assert {:error, :invalid_type} = Secrets.put("test.alpha.cert_pem", offered, admin_actor())
          assert {:error, :unregistered} = Secrets.put("nope.nope.nope", offered, admin_actor())
          assert {:error, :invalid_actor} = Secrets.put(@name, offered, "")
        end)

      assert_clean(log, offered, fingerprint(offered))
    end

    test "failure path: missing root secret raises without logging or echoing values", %{value: value, fp: fp} do
      config!(stores: [Nebu.Secrets.Store.Db])
      offered = "offered-" <> unique_value("noroot")
      # the fingerprint is keyed: compute it while a keyring key still exists
      offered_fp = fingerprint(offered)
      no_root_secret!()

      log =
        capture_log(fn ->
          error = assert_raise RuntimeError, fn -> Secrets.put(@name, offered, admin_actor()) end
          refute error.message =~ offered
          assert_raise RuntimeError, fn -> Secrets.fetch(@name) end
        end)

      assert_clean(log, offered, offered_fp)
      assert_clean(log, value, fp)
    end

    test "Boot.verify!/0 never logs a value (mapped or unmapped) or a fingerprint", %{value: value, fp: fp} do
      set_env!(%{@var => value, "SECRETS_VAL_NOPE_NOPE_X" => "unmapped-value-xyz"})

      log = capture_log(fn -> Secrets.Boot.verify!() end)

      assert_clean(log, value, fp)
      refute log =~ "unmapped-value-xyz"
      refute log =~ fingerprint("unmapped-value-xyz")
    end
  end

  describe "AC10: telemetry" do
    test "no telemetry event emitted during fetch/status/list/reveal carries the plaintext", %{value: value, fp: fp} do
      me = self()
      id = "nebu-secrets-noleak-#{System.unique_integer([:positive])}"

      events = [
        [:nebu, :secrets, :fetch],
        [:nebu, :secrets, :put],
        [:nebu, :secrets, :revoke],
        [:nebu, :secrets, :reveal],
        [:nebu, :secrets, :cache],
        [:nebu, :repo, :query]
      ]

      :telemetry.attach_many(
        id,
        events,
        fn event, measurements, metadata, _cfg -> send(me, {:telemetry, event, measurements, metadata}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)

      install_fake_audit_repo!()
      config!(stores: [Nebu.Secrets.Store.Env], allow_read: true, posture: "normal")

      assert {:ok, _} = Secrets.fetch(@name)
      Secrets.status(@name)
      Secrets.list()
      assert {:ok, ^value} = Secrets.reveal(@name, compliance_actor())

      for {:telemetry, name, _measurements, _metadata} = event <- collect_telemetry([]) do
        refute contains?(event, value), "telemetry event #{inspect(name)} carries the plaintext"

        # no Nebu.Secrets event may carry a fingerprint either (fingerprints live only in the
        # secret_versions row, the audit row and status/1)
        if match?([:nebu, :secrets | _], name) do
          refute contains?(event, fp), "telemetry event #{inspect(name)} carries a fingerprint"
        end
      end
    end
  end

  defp collect_telemetry(acc) do
    receive do
      {:telemetry, _, _, _} = ev -> collect_telemetry([ev | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
