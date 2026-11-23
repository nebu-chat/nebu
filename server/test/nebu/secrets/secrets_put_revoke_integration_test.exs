defmodule Nebu.Secrets.PutRevokeIntegrationTest do
  @moduledoc """
  RED-phase ATDD integration tests for story `secrets-foundation` (epic `secrets-module`).

  Covers (against a real PostgreSQL migrated with `000065_secrets`):
    * AC3  - versioned `put/3`: new version n+1, `active_version` set atomically, previous
             versions remain, ciphertext is a SecretBox v2 blob bound to (name, version) by the
             structured AAD, never contains the plaintext; ciphertext copied to another
             (name, version) fails to decrypt; versions are never reused; concurrent puts
             serialise; failed validation changes nothing
    * AC4  - `revoke/3`: re-activates the newest NON-revoked predecessor, revoking a non-active
             version leaves the active one, error atoms, last version of a `required` secret is
             rejected with state unchanged, optional secret may end up without an active version
    * AC9  - `put`/`revoke` invalidate the cache cluster-wide (`:pg` group "nebu_secrets") and the
             local node sees the new value immediately
    * AC13 - no root secret: `put/3` / `fetch/1` raise before ANY database query

  ## Re-runnable on a dirty database

  `secrets` / `secret_versions` rows are immutable by design and are NEVER deleted. Every test
  reads the current max version first and asserts RELATIVE versions; nothing assumes a clean
  table. Registered names used: `test.alpha.plain_key` (lifecycle), `test.alpha.required_key`
  (required), `test.beta.many_part_name_here` (last-version revoke), `test.beta.small`
  (size boundary), `test.alpha.cert_pem` (PEM), `test.beta.poison` (AAD copy).

  Needs `make test-integration` (live Nebu.Repo, NEBU_DB_URL); excluded from unit runs.
  """

  use ExUnit.Case, async: false

  @moduletag :integration

  import Nebu.Secrets.TestSupport

  alias Nebu.Secrets
  alias Nebu.Secrets.Secret
  alias Nebu.Web.SecretBox

  @plain "test.alpha.plain_key"
  @required "test.alpha.required_key"
  @optional_last "test.beta.many_part_name_here"

  setup do
    ensure_repo!()
    isolate!()
    config!(stores: [db_store()])
    :ok
  end

  defp put!(name, value) do
    assert {:ok, %{name: ^name, version: _, fingerprint: _} = res} = Secrets.put(name, value, admin_actor())
    res
  end

  defp plaintext_of(name) do
    assert {:ok, secret} = Secrets.fetch(name)
    Secret.expose(secret)
  end

  describe "AC3: versioned put" do
    test "creates version n+1, sets active_version, returns %{name, version, fingerprint}" do
      before = max_version(@plain)
      value = unique_value("ac3-first")

      assert {:ok, result} = Secrets.put(@plain, value, admin_actor())

      assert result == %{name: @plain, version: before + 1, fingerprint: fingerprint(value)}
      assert Enum.sort(Map.keys(result)) == [:fingerprint, :name, :version]
      assert active_version(@plain) == before + 1

      row = version_row(@plain, before + 1)
      assert row.created_by == admin_actor()
      assert row.fingerprint == fingerprint(value)
      assert row.revoked_at == nil
      assert row.revoked_by == nil
      assert row.not_after == nil
      assert %DateTime{} = row.created_at
    end

    test "a map actor is recorded by its id in created_by" do
      value = unique_value("ac3-actor")
      assert {:ok, %{version: v}} = Secrets.put(@plain, value, admin_map_actor())
      assert version_row(@plain, v).created_by == admin_map_actor().id
    end

    test "a second put creates n+2 and the previous version remains untouched" do
      first = put!(@plain, unique_value("ac3-a"))
      first_row = version_row(@plain, first.version)

      second = put!(@plain, unique_value("ac3-b"))

      assert second.version == first.version + 1
      assert active_version(@plain) == second.version
      assert version_row(@plain, first.version) == first_row, "the previous version must remain byte-for-byte"
      assert Enum.any?(versions(@plain), &(&1.version == second.version))
    end

    test "fetch/1 returns the newest value, never an older one" do
      put!(@plain, unique_value("ac3-old"))
      newest = unique_value("ac3-new")
      put!(@plain, newest)

      assert plaintext_of(@plain) == newest
    end

    test "versions are never reused: after revoking the newest, the next put still gets max+1" do
      %{version: v} = put!(@plain, unique_value("ac3-reuse-a"))
      %{version: top} = put!(@plain, unique_value("ac3-reuse-b"))
      assert top == v + 1
      assert {:ok, _} = Secrets.revoke(@plain, top, admin_actor())

      %{version: next} = put!(@plain, unique_value("ac3-reuse-c"))
      assert next == top + 1, "a revoked version number must not be reused"
    end

    test "the same plaintext put twice yields two versions with different ciphertext" do
      value = unique_value("ac3-same")
      a = put!(@plain, value)
      b = put!(@plain, value)

      refute version_row(@plain, a.version).ciphertext == version_row(@plain, b.version).ciphertext
      assert a.fingerprint == b.fingerprint
    end

    test "concurrent puts serialise: consecutive versions, active = max, fetch matches" do
      before = max_version(@plain)
      values = for n <- 1..6, do: {n, unique_value("ac3-conc-#{n}")}

      results =
        values
        |> Task.async_stream(fn {_n, v} -> {v, Secrets.put(@plain, v, admin_actor())} end,
          max_concurrency: 6,
          timeout: 30_000
        )
        |> Enum.map(fn {:ok, r} -> r end)

      assert Enum.all?(results, fn {_v, r} -> match?({:ok, _}, r) end)

      versions_issued = results |> Enum.map(fn {_v, {:ok, r}} -> r.version end) |> Enum.sort()
      assert versions_issued == Enum.to_list((before + 1)..(before + 6))
      assert active_version(@plain) == before + 6

      {top_value, _} = Enum.find(results, fn {_v, {:ok, r}} -> r.version == before + 6 end)
      assert plaintext_of(@plain) == top_value
    end

    test "a failed validation changes nothing (no row, no pointer move)" do
      %{version: v} = put!("test.beta.small", "0123456789abcdef")
      rows = versions("test.beta.small")

      assert Secrets.put("test.beta.small", String.duplicate("x", 17), admin_actor()) == {:error, :too_large}
      assert Secrets.put("test.beta.small", "", admin_actor()) == {:error, :empty_value}

      assert versions("test.beta.small") == rows
      assert active_version("test.beta.small") == v
    end

    test "max_size boundary: exactly 16 bytes is accepted, 17 is not" do
      before = max_version("test.beta.small")
      assert {:ok, %{version: v}} = Secrets.put("test.beta.small", String.duplicate("k", 16), admin_actor())
      assert v == before + 1
      assert plaintext_of("test.beta.small") == String.duplicate("k", 16)
    end

    test "a :pem secret round-trips" do
      pem = "-----BEGIN CERTIFICATE-----\nMIIBsyntheticACthree\n-----END CERTIFICATE-----\n"
      put!("test.alpha.cert_pem", pem)

      assert plaintext_of("test.alpha.cert_pem") == pem
      assert Secrets.status("test.alpha.cert_pem").not_after == nil
    end

    test "a hyphen name and a many-underscore name are stored under their exact registered name" do
      put!("test.alpha.hyphen-key", unique_value("ac3-hyphen"))
      put!(@optional_last, unique_value("ac3-many"))

      assert max_version("test.alpha.hyphen-key") > 0
      assert max_version(@optional_last) > 0
      assert max_version("test.alpha.hyphen_key") == 0
    end
  end

  describe "AC3: ciphertext at rest" do
    test "is a SecretBox v2 blob and never contains the plaintext" do
      value = "ac3-plaintext-" <> unique_value("rest")
      %{version: v} = put!(@plain, value)

      ct = version_row(@plain, v).ciphertext

      assert String.starts_with?(ct, "v2."), "stored value must be a SecretBox v2 blob, got #{String.slice(ct, 0, 8)}"
      refute ct =~ value
      refute ct =~ Base.encode16(value, case: :lower)
      refute ct =~ Base.encode16(value, case: :upper)
      refute ct =~ Base.encode64(value)
      refute ct =~ fingerprint(value)
    end

    test "decrypts with exactly aad(name, version) and with nothing else" do
      value = unique_value("ac3-aad")
      %{version: v} = put!(@plain, value)
      ct = version_row(@plain, v).ciphertext

      assert SecretBox.decrypt(ct, aad: Secrets.aad(@plain, v)) == {:ok, value}

      assert SecretBox.decrypt(ct) == {:error, :decrypt_failed}
      assert SecretBox.decrypt(ct, aad: Secrets.aad(@plain, v + 1)) == {:error, :decrypt_failed}
      assert SecretBox.decrypt(ct, aad: Secrets.aad("test.alpha.hyphen-key", v)) == {:error, :decrypt_failed}
      assert SecretBox.decrypt(ct, aad: Secrets.aad(@plain, 1)) == {:error, :decrypt_failed} or v == 1
      assert SecretBox.decrypt(ct, aad: <<>>) == {:error, :decrypt_failed}
      # naive concatenation is NOT the AAD
      assert SecretBox.decrypt(ct, aad: @plain <> ":" <> Integer.to_string(v)) == {:error, :decrypt_failed}
    end

    test "ciphertext copied to another (name, version) fails to decrypt via fetch/1 (cross-secret)" do
      poison = "test.beta.poison"
      good_value = unique_value("ac3-poison-good")
      %{version: good_v} = put!(poison, good_value)

      # a ciphertext that is valid for ANOTHER secret
      %{version: other_v} = put!(@plain, unique_value("ac3-poison-src"))
      foreign_ct = version_row(@plain, other_v).ciphertext

      bad_v = max_version(poison) + 1
      insert_raw_version!(poison, bad_v, foreign_ct)
      reset_cache!()

      assert Secrets.fetch(poison) == {:error, :decrypt_failed}

      # cleanup via the public API: revoke re-activates the good predecessor
      assert {:ok, %{active_version: ^good_v}} = Secrets.revoke(poison, bad_v, admin_actor())
      assert plaintext_of(poison) == good_value
    end

    test "ciphertext copied to another VERSION of the same name fails to decrypt via fetch/1" do
      poison = "test.beta.poison"
      good_value = unique_value("ac3-poison-ver-good")
      %{version: good_v} = put!(poison, good_value)
      good_ct = version_row(poison, good_v).ciphertext

      bad_v = max_version(poison) + 1
      insert_raw_version!(poison, bad_v, good_ct)
      reset_cache!()

      assert Secrets.fetch(poison) == {:error, :decrypt_failed}

      assert {:ok, %{active_version: ^good_v}} = Secrets.revoke(poison, bad_v, admin_actor())
      assert plaintext_of(poison) == good_value
    end

    test "a decrypt failure is a plain error atom, with no ciphertext or plaintext in the result" do
      poison = "test.beta.poison"
      put!(poison, unique_value("ac3-poison-leak-good"))
      %{version: src_v} = put!(@plain, "src-plaintext-leak-check")
      foreign_ct = version_row(@plain, src_v).ciphertext
      bad_v = max_version(poison) + 1
      insert_raw_version!(poison, bad_v, foreign_ct)
      reset_cache!()

      result = Secrets.fetch(poison)
      assert result == {:error, :decrypt_failed}

      assert {:ok, _} = Secrets.revoke(poison, bad_v, admin_actor())
    end
  end

  describe "AC4: revoke" do
    test "re-activates the newest NON-revoked predecessor (skipping revoked ones)" do
      %{version: v1} = put!(@plain, value1 = unique_value("ac4-v1"))
      %{version: v2} = put!(@plain, unique_value("ac4-v2"))
      %{version: v3} = put!(@plain, unique_value("ac4-v3"))
      assert {v2, v3} == {v1 + 1, v1 + 2}

      # revoke the middle (non-active) one: active untouched
      assert {:ok, r2} = Secrets.revoke(@plain, v2, admin_actor())
      assert r2 == %{name: @plain, version: v2, active_version: v3, deactivated: false}
      assert active_version(@plain) == v3

      # revoke the active one: v2 is revoked, so the pointer goes to v1
      assert {:ok, r3} = Secrets.revoke(@plain, v3, admin_actor())
      assert r3 == %{name: @plain, version: v3, active_version: v1, deactivated: false}
      assert active_version(@plain) == v1
      assert plaintext_of(@plain) == value1

      for v <- [v2, v3] do
        row = version_row(@plain, v)
        assert %DateTime{} = row.revoked_at
        assert row.revoked_by == admin_actor()
      end

      assert version_row(@plain, v1).revoked_at == nil

      # nothing was deleted
      assert Enum.map(Enum.filter(versions(@plain), &(&1.version in [v1, v2, v3])), & &1.version) == [v1, v2, v3]
    end

    test "revoking a non-active version leaves active_version untouched" do
      %{version: v1} = put!(@plain, unique_value("ac4-na-1"))
      %{version: v2} = put!(@plain, unique_value("ac4-na-2"))

      assert {:ok, %{version: ^v1, active_version: ^v2}} = Secrets.revoke(@plain, v1, admin_actor())
      assert active_version(@plain) == v2
    end

    test "the result map has exactly name, version, active_version and deactivated" do
      %{version: v} = put!(@plain, unique_value("ac4-shape"))
      assert {:ok, res} = Secrets.revoke(@plain, v, admin_actor())
      assert Enum.sort(Map.keys(res)) == [:active_version, :deactivated, :name, :version]
    end

    test "revoke is allowed while ENV is authoritative (it is a DB-ledger operation)" do
      %{version: v} = put!(@plain, unique_value("ac4-env"))
      config!(stores: [env_store(), db_store()])
      set_env!(%{"SECRETS_VAL_TEST_ALPHA_PLAIN_KEY" => unique_value("ac4-env-wins")})

      assert {:ok, %{version: ^v}} = Secrets.revoke(@plain, v, admin_actor())
    end

    test "error atoms: :version_not_found, :already_revoked, :unregistered, :invalid_actor; state unchanged" do
      %{version: v} = put!(@plain, unique_value("ac4-err"))
      assert {:ok, _} = Secrets.revoke(@plain, v, admin_actor())

      rows = versions(@plain)
      active = active_version(@plain)

      assert Secrets.revoke(@plain, v, admin_actor()) == {:error, :already_revoked}
      assert Secrets.revoke(@plain, max_version(@plain) + 1000, admin_actor()) == {:error, :version_not_found}
      assert Secrets.revoke("nope.nope.nope", 1, admin_actor()) == {:error, :unregistered}
      assert Secrets.revoke(@plain, v, "") == {:error, :invalid_actor}
      assert Secrets.revoke(@plain, v, nil) == {:error, :invalid_actor}

      assert versions(@plain) == rows
      assert active_version(@plain) == active
    end

    test "a registered secret that never had a version: :version_not_found" do
      assert Secrets.revoke("test.alpha.exact", 1, admin_actor()) == {:error, :version_not_found}
    end

    test "revoking the only remaining version of a required secret is rejected, state unchanged" do
      %{version: keep} = put!(@required, keep_value = unique_value("ac4-required"))

      # revoke every OTHER non-revoked version (allowed: `keep` stays)
      for row <- versions(@required), row.version != keep, is_nil(row.revoked_at) do
        assert {:ok, _} = Secrets.revoke(@required, row.version, admin_actor())
      end

      assert active_version(@required) == keep
      rows = versions(@required)

      assert Secrets.revoke(@required, keep, admin_actor()) == {:error, :last_version_of_required_secret}

      assert versions(@required) == rows
      assert active_version(@required) == keep
      assert plaintext_of(@required) == keep_value
    end

    test "an optional secret may lose its last version: active_version becomes NULL, fetch is :not_set" do
      %{version: v} = put!(@optional_last, unique_value("ac4-optional"))

      for row <- versions(@optional_last), row.version != v, is_nil(row.revoked_at) do
        assert {:ok, _} = Secrets.revoke(@optional_last, row.version, admin_actor())
      end

      assert {:ok, %{name: @optional_last, version: ^v, active_version: nil}} =
               Secrets.revoke(@optional_last, v, admin_actor())

      assert active_version(@optional_last) == nil
      assert Secrets.fetch(@optional_last) == {:error, :not_set}
      assert Secrets.status(@optional_last).source == :unset
      assert Secrets.status(@optional_last).writable? == true

      # a later put creates a brand-new version and re-activates the secret
      %{version: next} = put!(@optional_last, unique_value("ac4-optional-again"))
      assert next > v
      assert active_version(@optional_last) == next
    end
  end

  describe "AC9: cache invalidation on put/revoke" do
    test "put sends {:invalidate_secrets} to the :pg group \"nebu_secrets\"" do
      :ok = :pg.join("nebu_secrets", self())
      on_exit(fn -> :pg.leave("nebu_secrets", self()) end)
      flush_invalidations()

      put!(@plain, unique_value("ac9-put"))

      assert_receive {:invalidate_secrets}, 1_000
    end

    test "revoke sends {:invalidate_secrets} to the :pg group" do
      %{version: v} = put!(@plain, unique_value("ac9-revoke"))
      :ok = :pg.join("nebu_secrets", self())
      on_exit(fn -> :pg.leave("nebu_secrets", self()) end)
      flush_invalidations()

      assert {:ok, _} = Secrets.revoke(@plain, v, admin_actor())

      assert_receive {:invalidate_secrets}, 1_000
    end

    test "a failed put does not invalidate" do
      :ok = :pg.join("nebu_secrets", self())
      on_exit(fn -> :pg.leave("nebu_secrets", self()) end)
      flush_invalidations()

      assert {:error, :empty_value} = Secrets.put(@plain, "", admin_actor())
      refute_receive {:invalidate_secrets}, 200
    end

    test "this node sees a new put / revoke immediately even after the value was cached" do
      %{version: v1} = put!(@plain, value1 = unique_value("ac9-local-1"))
      assert plaintext_of(@plain) == value1

      value2 = unique_value("ac9-local-2")
      %{version: v2} = put!(@plain, value2)
      assert plaintext_of(@plain) == value2

      assert {:ok, %{active_version: ^v1}} = Secrets.revoke(@plain, v2, admin_actor())
      assert plaintext_of(@plain) == value1
    end
  end

  describe "AC13: fail closed before any database query" do
    setup do
      me = self()
      id = "secrets-ac13-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        id,
        [:nebu, :repo, :query],
        fn _event, _measurements, metadata, _cfg ->
          if self() == me, do: send(me, {:repo_query, metadata[:source], metadata[:query]})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)
      :ok
    end

    test "put/3 with no root secret raises and issues no query" do
      no_root_secret!()
      rows_before = versions(@plain)
      flush_queries()

      error = assert_raise RuntimeError, fn -> Secrets.put(@plain, unique_value("ac13"), admin_actor()) end
      assert error.message =~ "SecretBox key unavailable"

      refute_received {:repo_query, _, _}
      # (the assertion helper below runs queries itself, so it comes after the check)
      assert versions(@plain) == rows_before
    end

    test "fetch/1 with no root secret raises and issues no query" do
      no_root_secret!()
      flush_queries()

      assert_raise RuntimeError, ~r/SecretBox key unavailable/, fn -> Secrets.fetch(@plain) end
      refute_received {:repo_query, _, _}
    end
  end

  # ── helpers ───────────────────────────────────────────────────────────────

  defp insert_raw_version!(name, version, ciphertext) do
    {:ok, _} =
      Nebu.Repo.transaction(fn ->
        sql!(
          """
          INSERT INTO secret_versions (name, version, ciphertext, fingerprint, created_by)
          VALUES ($1, $2, $3, $4, 'raw-poison-test')
          """,
          [name, version, ciphertext, "0000000000000000"]
        )

        sql!("UPDATE secrets SET active_version = $2 WHERE name = $1", [name, version])
      end)

    :ok
  end

  defp flush_invalidations do
    receive do
      {:invalidate_secrets} -> flush_invalidations()
    after
      100 -> :ok
    end
  end

  defp flush_queries do
    receive do
      {:repo_query, _, _} -> flush_queries()
    after
      0 -> :ok
    end
  end
end
