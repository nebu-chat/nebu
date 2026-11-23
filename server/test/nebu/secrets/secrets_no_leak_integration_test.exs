defmodule Nebu.Secrets.NoLeakIntegrationTest do
  @moduledoc """
  RED-phase ATDD integration tests for story `secrets-foundation` (epic `secrets-module`).

  The DB-backed half of the "No Sensitive Data in Logs Law" assertions (AC10 / AC12); the
  DB-free half is `no_leak_test.exs`.

  `put`, `fetch`, `status`, `list`, `revoke`, `reveal` and the failure paths (rejected ENV write,
  decrypt failure, validation errors) run under captured Logger output at `:debug` level, then:

    * the log contains neither the plaintext (raw / hex / base64), nor the stored ciphertext, nor
      any fingerprint (fingerprints are allowed ONLY in the `secret_versions` row, the audit row
      and `status/1`)
    * telemetry events observed on the calling process (`[:nebu, :repo, :query]` and any
      `[:nebu, :secrets, ...]` event) never carry the PLAINTEXT. (Ecto's own query event does
      carry the bound parameters of the INSERT - ciphertext and fingerprint - by design of
      Ecto; that is the stored row itself, not an extra disclosure, so only the plaintext is
      asserted there. No new `Nebu.Secrets` telemetry event may carry a value.)
    * error tuples and exception messages carry no secret material

  Needs `make test-integration`; excluded from unit runs.
  """

  use ExUnit.Case, async: false

  @moduletag :integration

  import ExUnit.CaptureLog
  import Nebu.Secrets.TestSupport

  alias Nebu.Secrets

  @plain "test.alpha.plain_key"

  setup do
    ensure_repo!()
    isolate!()
    config!(stores: [db_store()], allow_read: true, posture: "normal")
    :ok
  end

  defp attach_telemetry! do
    me = self()
    id = "secrets-noleak-int-#{System.unique_integer([:positive])}"

    :telemetry.attach_many(
      id,
      [
        [:nebu, :repo, :query],
        [:nebu, :secrets, :fetch],
        [:nebu, :secrets, :put],
        [:nebu, :secrets, :revoke],
        [:nebu, :secrets, :reveal],
        [:nebu, :secrets, :cache]
      ],
      fn event, measurements, metadata, _cfg ->
        if self() == me, do: send(me, {:telemetry_event, event, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  defp telemetry_events(acc \\ []) do
    receive do
      {:telemetry_event, _, _, _} = ev -> telemetry_events([ev | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "AC10/AC12: put -> fetch -> status -> list -> reveal -> revoke leak nothing into logs or telemetry" do
    install_value = "ac10-int-plaintext-" <> unique_value("flow")
    attach_telemetry!()

    log =
      capture_log(fn ->
        assert {:ok, %{version: v, fingerprint: fp}} = Secrets.put(@plain, install_value, admin_actor())
        assert {:ok, secret} = Secrets.fetch(@plain)
        assert Nebu.Secrets.Secret.expose(secret) == install_value
        assert %{source: :db, fingerprint: ^fp} = Secrets.status(@plain)
        assert is_list(Secrets.list())
        assert {:ok, ^install_value} = Secrets.reveal(@plain, compliance_actor())
        assert {:ok, _} = Secrets.revoke(@plain, v, admin_actor())
        send(self(), {:done, v, fp})
      end)

    assert_received {:done, v, fp}
    ciphertext = version_row(@plain, v).ciphertext

    for secret_material <- [
          install_value,
          Base.encode16(install_value, case: :lower),
          Base.encode16(install_value, case: :upper),
          Base.encode64(install_value),
          ciphertext,
          fp
        ] do
      refute log =~ secret_material, "a secret-derived value leaked into the log: #{String.slice(secret_material, 0, 12)}..."
    end

    for {:telemetry_event, event, measurements, metadata} <- telemetry_events() do
      refute contains?({measurements, metadata}, install_value),
             "telemetry event #{inspect(event)} carries the plaintext"

      # Ecto's own query event carries the bound INSERT parameters (the stored row itself);
      # an event of the secrets domain must carry neither ciphertext nor fingerprint.
      if match?([:nebu, :secrets | _], event) do
        refute contains?({measurements, metadata}, ciphertext), "telemetry event #{inspect(event)} carries the ciphertext"
        refute contains?({measurements, metadata}, fp), "telemetry event #{inspect(event)} carries a fingerprint"
      end
    end
  end

  test "AC10: failure paths leak nothing (validation, rejected ENV write, decrypt failure)" do
    offered = "ac10-int-offered-" <> unique_value("fail")
    env_value = "ac10-int-env-" <> unique_value("fail")
    attach_telemetry!()

    # a poisoned version so fetch/1 fails to decrypt
    poison = "test.beta.poison"
    assert {:ok, _} = Secrets.put(poison, unique_value("noleak-poison-good"), admin_actor())
    assert {:ok, %{version: src_v}} = Secrets.put(@plain, unique_value("noleak-poison-src"), admin_actor())
    foreign_ct = version_row(@plain, src_v).ciphertext
    bad_v = max_version(poison) + 1

    {:ok, _} =
      Nebu.Repo.transaction(fn ->
        sql!(
          "INSERT INTO secret_versions (name, version, ciphertext, fingerprint, created_by) VALUES ($1, $2, $3, '0000000000000000', 'noleak-test')",
          [poison, bad_v, foreign_ct]
        )

        sql!("UPDATE secrets SET active_version = $2 WHERE name = $1", [poison, bad_v])
      end)

    reset_cache!()
    flush = telemetry_events()
    assert is_list(flush)

    log =
      capture_log(fn ->
        assert {:error, :too_large} = Secrets.put("test.beta.small", String.duplicate("z", 17) <> offered, admin_actor())
        assert {:error, :invalid_type} = Secrets.put("test.alpha.cert_pem", offered, admin_actor())
        assert {:error, :unregistered} = Secrets.put("nope.nope.nope", offered, admin_actor())
        assert {:error, :invalid_actor} = Secrets.put(@plain, offered, "")
        assert {:error, :decrypt_failed} = Secrets.fetch(poison)

        config!(stores: [env_store(), db_store()])
        set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY" => env_value})
        assert {:error, :env_authoritative} = Secrets.put(@plain, offered, admin_actor())
      end)

    for material <- [offered, env_value, fingerprint(offered), fingerprint(env_value), foreign_ct] do
      refute log =~ material
    end

    for {:telemetry_event, event, measurements, metadata} <- telemetry_events() do
      refute contains?({measurements, metadata}, offered), "telemetry event #{inspect(event)} carries the offered value"
      refute contains?({measurements, metadata}, env_value), "telemetry event #{inspect(event)} carries the ENV value"
    end

    # cleanup through the public API: the good version becomes active again
    config!(stores: [db_store()])
    assert {:ok, _} = Secrets.revoke(poison, bad_v, admin_actor())
  end

  test "AC10: error tuples and exception messages carry no secret material" do
    offered = "ac10-int-msg-" <> unique_value("msg")

    results = [
      Secrets.put(@plain, "", admin_actor()),
      Secrets.put("test.beta.small", String.duplicate("q", 17), admin_actor()),
      Secrets.put("test.alpha.cert_pem", offered, admin_actor()),
      Secrets.put("nope.nope.nope", offered, admin_actor()),
      Secrets.revoke(@plain, max_version(@plain) + 1000, admin_actor()),
      Secrets.revoke("nope.nope.nope", 1, admin_actor()),
      Secrets.reveal(@plain, %{id: "@x:test.local", role: "admin"})
    ]

    for result <- results do
      assert {:error, reason} = result
      assert is_atom(reason), "error reasons must be plain atoms, got #{inspect(reason)}"
    end

    no_root_secret!()

    error = assert_raise RuntimeError, fn -> Secrets.put(@plain, offered, admin_actor()) end
    refute error.message =~ offered
  end
end
