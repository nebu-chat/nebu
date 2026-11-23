defmodule Nebu.Secrets.FingerprintHmacTest do
  @moduledoc """
  RED-phase regression tests for the bug `secret-fingerprint-hmac` (epic `secrets-module`,
  SEC Gate 2 MEDIUM #1): `Nebu.Secrets.fingerprint/1` was the first 64 bits of an UNSALTED
  SHA-256 of the cleartext, so a low-entropy secret could be guessed offline from a stored or
  displayed fingerprint.

  Required behaviour (see the bug brief), one `@tag ac: "bug-secret-fingerprint-hmac-N"` each:

    1. `fingerprint/1` is a keyed HMAC-SHA256 (same 16 lower-hex format) under a key DERIVED
       (HKDF, dedicated purpose label) from the SecretBox keyring: never the raw root secret and
       never the SecretBox encryption key; deterministic per installation.
    2. `fingerprint/1` always uses the CURRENT key; `Nebu.Secrets.fingerprint_matches?/2` tries
       every keyring key (current + `NEBU_INTERNAL_SECRET_PREVIOUS`), so `Boot.audit_conflicts/0`
       reports no conflict for an identical value across a root-secret rotation and exactly one
       for a real difference. A key removed from the keyring no longer matches.
    3. No migration and no row rewrite (migration 000065 stays the only one that knows the
       column); documented in ADR-033 section 7 and the CHANGELOG.
    4. No leakage: no value / root secret / key material in results, captured logs or raised
       messages, also when no keyring key is available.
    5. Documentation: ADR-033, CHANGELOG, follow-ups (MEDIUM #1 FIXED), no stale
       "truncated SHA-256" wording in the code docs.

  The keyring is manipulated exactly like the SecretBox tests do: the root secret through
  `Application` env `:nebu_http, :admin_secret_at_rest`, previous secrets through the
  `NEBU_INTERNAL_SECRET_PREVIOUS` system variable (restored by `Nebu.Secrets.TestSupport`).

  The Boot / put tests (describe "integration") need a live PostgreSQL: run with
  `--include integration`.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Nebu.Secrets.TestSupport

  alias Nebu.Secrets
  alias Nebu.Secrets.Boot

  @root_a "fingerprint-hmac-root-A-0123456789abcdef-synthetic"
  @root_b "fingerprint-hmac-root-B-fedcba9876543210-synthetic"
  @root_c "fingerprint-hmac-root-C-0f1e2d3c4b5a6978-synthetic"

  @repo_root Path.expand("../../../..", __DIR__)
  @adr Path.join(@repo_root, "docs/architecture/adr/ADR-033-secrets-module.md")
  @changelog Path.join(@repo_root, "CHANGELOG.md")
  @follow_ups Path.join(@repo_root, "docs/stories/secrets-module/follow-ups.md")
  @secrets_ex Path.join(@repo_root, "server/lib/nebu/secrets.ex")
  @store_ex Path.join(@repo_root, "server/lib/nebu/secrets/store.ex")
  @migrations Path.join(@repo_root, "server/priv/migrations")
  @concepts Path.join(@repo_root, "docs/architecture/08-concepts.md")

  @name "test.alpha.hyphen-key"
  @env_var "SECRETS_VAL_TEST_ALPHA_HYPHEN_KEY"

  setup do
    # isolate!/0 MUST run first (it snapshots the Application env it later restores)
    isolate!()
    no_root_secret!()
    keyring!(@root_a, [])
    :ok
  end

  # ── keyring helpers (same mechanism as the SecretBox tests) ───────────────

  defp keyring!(current, previous) when is_binary(current) and is_list(previous) do
    Application.put_env(:nebu_http, :admin_secret_at_rest, current)

    case previous do
      [] -> System.delete_env("NEBU_INTERNAL_SECRET_PREVIOUS")
      list -> System.put_env("NEBU_INTERNAL_SECRET_PREVIOUS", Enum.join(list, ","))
    end

    :ok
  end

  defp sha256_prefix(value), do: :sha256 |> :crypto.hash(value) |> Base.encode16(case: :lower) |> binary_part(0, 16)

  defp hmac_prefix(key, value),
    do: :hmac |> :crypto.mac(:sha256, key, value) |> Base.encode16(case: :lower) |> binary_part(0, 16)

  # The SecretBox v2 ENCRYPTION key of a root secret (HKDF-SHA256, empty salt, info "nebu.secretbox.v2:" <> kid <> 1).
  defp secretbox_v2_key(secret) do
    kid = :sha256 |> :crypto.hash("nebu.secretbox.v2.kid:" <> secret) |> Base.encode16(case: :lower) |> binary_part(0, 8)
    prk = :crypto.mac(:hmac, :sha256, :binary.copy(<<0>>, 32), secret)
    :crypto.mac(:hmac, :sha256, prk, "nebu.secretbox.v2:" <> kid <> <<1>>)
  end

  # message of the exception `fun` raises; fails when it does not raise
  defp raised_message(fun) do
    fun.()
    flunk("expected the call to raise, but it returned")
  rescue
    error in ExUnit.AssertionError -> reraise error, __STACKTRACE__
    error -> Exception.message(error)
  end

  # ── 1: keyed HMAC ─────────────────────────────────────────────────────────

  describe "behaviour 1: fingerprint/1 is a keyed HMAC under a derived key" do
    @tag ac: "bug-secret-fingerprint-hmac-1"
    test "keeps the displayable format: 16 lower-hex characters" do
      fp = Secrets.fingerprint(unique_value("fmt"))

      assert is_binary(fp)
      assert fp =~ ~r/\A[0-9a-f]{16}\z/
    end

    @tag ac: "bug-secret-fingerprint-hmac-1"
    test "the same value under two different keyrings gives different fingerprints" do
      value = unique_value("two-keyrings")

      keyring!(@root_a, [])
      under_a = Secrets.fingerprint(value)
      keyring!(@root_b, [])
      under_b = Secrets.fingerprint(value)

      refute under_a == under_b
    end

    @tag ac: "bug-secret-fingerprint-hmac-1"
    test "is NOT the first 64 bits of the unkeyed SHA-256 of the value" do
      for value <- ["", "a", "hunter2", unique_value("not-sha")] do
        refute Secrets.fingerprint(value) == sha256_prefix(value)
      end
    end

    @tag ac: "bug-secret-fingerprint-hmac-1"
    test "is stable for the same key + value and differs for different values" do
      value = unique_value("stable")

      assert Secrets.fingerprint(value) == Secrets.fingerprint(value)
      assert Secrets.fingerprint(value) == Secrets.fingerprint(String.duplicate(value, 1))
      refute Secrets.fingerprint(value) == Secrets.fingerprint(value <> "x")
      refute Secrets.fingerprint("alpha-" <> value) == Secrets.fingerprint("beta-" <> value)
    end

    @tag ac: "bug-secret-fingerprint-hmac-1"
    test "the HMAC key is derived: neither the raw root secret nor its hash nor the SecretBox encryption key" do
      value = unique_value("derived")
      fp = Secrets.fingerprint(value)

      # positive precondition: keyed (depends on the keyring), not the unkeyed digest
      refute fp == sha256_prefix(value), "must not be the unkeyed SHA-256"
      keyring!(@root_b, [])
      refute fp == Secrets.fingerprint(value), "must depend on the keyring"
      keyring!(@root_a, [])

      refute fp == hmac_prefix(@root_a, value), "HMAC under the raw root secret"
      refute fp == hmac_prefix(:crypto.hash(:sha256, @root_a), value), "HMAC under SHA-256(root secret)"
      refute fp == hmac_prefix(secretbox_v2_key(@root_a), value), "HMAC under the SecretBox v2 encryption key"
      refute fp == sha256_prefix(@root_a <> value)
      refute fp == sha256_prefix(value <> @root_a)
    end

    @tag ac: "bug-secret-fingerprint-hmac-1"
    test "a leading/trailing whitespace difference in the root secret does not change the key (same normaliser as SecretBox)" do
      value = unique_value("normalised")

      keyring!(@root_a, [])
      plain = Secrets.fingerprint(value)

      # preconditions: the fingerprint is keyed (a different root gives a different one) and not SHA-256
      refute plain == sha256_prefix(value)
      keyring!(@root_b, [])
      refute Secrets.fingerprint(value) == plain

      keyring!(@root_a <> "\n", [])

      assert Secrets.fingerprint(value) == plain
    end

    @tag ac: "bug-secret-fingerprint-hmac-2"
    test "fingerprint/1 and an ENV-backed fetch/status do not read the PREVIOUS keyring (unreadable file cannot make them raise)" do
      value = unique_value("prev-unreadable")
      set_env!(%{@env_var => value})
      expected = Secrets.fingerprint(value)

      missing = Path.join(System.tmp_dir!(), "nebu-fp-missing-previous-#{System.unique_integer([:positive])}")
      refute File.exists?(missing)
      previous_file = System.get_env("NEBU_INTERNAL_SECRET_PREVIOUS_FILE")
      System.put_env("NEBU_INTERNAL_SECRET_PREVIOUS_FILE", missing)

      on_exit(fn ->
        if previous_file,
          do: System.put_env("NEBU_INTERNAL_SECRET_PREVIOUS_FILE", previous_file),
          else: System.delete_env("NEBU_INTERNAL_SECRET_PREVIOUS_FILE")
      end)

      # precondition: the previous keyring really is unreadable now (keyring-wide derivation raises)
      assert_raise RuntimeError, fn -> Nebu.Web.SecretBox.derive_keys!("nebu.secrets.fingerprint.v1") end

      assert Secrets.fingerprint(value) == expected
      assert Secrets.status(@name).fingerprint == expected
    end

    @tag ac: "bug-secret-fingerprint-hmac-1"
    test "status/1 of an ENV secret reports the keyed fingerprint (no SHA-256 anywhere)" do
      value = unique_value("status")
      set_env!(%{@env_var => value})

      fp = Secrets.status(@name).fingerprint

      assert fp == Secrets.fingerprint(value)
      refute fp == sha256_prefix(value)
    end
  end

  # ── 2: rotation ───────────────────────────────────────────────────────────

  describe "behaviour 2: rotation - fingerprint/1 uses the current key, fingerprint_matches?/2 every key" do
    @tag ac: "bug-secret-fingerprint-hmac-2"
    test "fingerprint/1 always uses the CURRENT key: previous keys do not change it" do
      value = unique_value("current-only")

      # precondition: the fingerprint is keyed, so the current key matters
      keyring!(@root_a, [])
      under_a = Secrets.fingerprint(value)
      keyring!(@root_b, [])
      refute Secrets.fingerprint(value) == under_a

      keyring!(@root_b, [])
      alone = Secrets.fingerprint(value)
      keyring!(@root_b, [@root_a, @root_c])

      assert Secrets.fingerprint(value) == alone
    end

    @tag ac: "bug-secret-fingerprint-hmac-2"
    test "fingerprint_matches?/2 accepts the fingerprint under the current key" do
      value = unique_value("matches-current")

      assert Secrets.fingerprint_matches?(value, Secrets.fingerprint(value)) == true
    end

    @tag ac: "bug-secret-fingerprint-hmac-2"
    test "after a rotation (old secret moved to PREVIOUS) a fingerprint made under the OLD key still matches" do
      value = unique_value("rotated")

      keyring!(@root_a, [])
      stored_under_old = Secrets.fingerprint(value)

      keyring!(@root_b, [@root_a])

      refute Secrets.fingerprint(value) == stored_under_old, "fingerprint/1 must already use the new key"
      assert Secrets.fingerprint_matches?(value, stored_under_old) == true
      assert Secrets.fingerprint_matches?(value, Secrets.fingerprint(value)) == true
    end

    @tag ac: "bug-secret-fingerprint-hmac-2"
    test "every previous key is tried, not only the first one" do
      value = unique_value("any-previous")

      keyring!(@root_c, [])
      stored_under_c = Secrets.fingerprint(value)

      keyring!(@root_b, [@root_a, @root_c])

      assert Secrets.fingerprint_matches?(value, stored_under_c) == true
    end

    @tag ac: "bug-secret-fingerprint-hmac-2"
    test "a fingerprint made under a key that is no longer in the keyring does not match" do
      value = unique_value("removed-key")

      keyring!(@root_a, [])
      stored_under_removed = Secrets.fingerprint(value)

      keyring!(@root_b, [])

      assert Secrets.fingerprint_matches?(value, stored_under_removed) == false
    end

    @tag ac: "bug-secret-fingerprint-hmac-2"
    test "a different value never matches, under any keyring key" do
      value = unique_value("real")
      other = unique_value("other")

      keyring!(@root_a, [])
      stored = Secrets.fingerprint(value)
      keyring!(@root_b, [@root_a])

      assert Secrets.fingerprint_matches?(other, stored) == false
      assert Secrets.fingerprint_matches?(other, Secrets.fingerprint(value)) == false
    end

    @tag ac: "bug-secret-fingerprint-hmac-2"
    test "garbage stored fingerprints do not match and do not crash" do
      value = unique_value("garbage")

      for stored <- ["", "0000000000000000", "not-a-fingerprint", String.duplicate("f", 64)] do
        assert Secrets.fingerprint_matches?(value, stored) == false
      end
    end

    @tag ac: "bug-secret-fingerprint-hmac-2"
    test "an ENV resolution (not only a bare value) can be matched, also across a rotation" do
      value = unique_value("resolution")

      keyring!(@root_a, [])
      stored_under_old = Secrets.fingerprint(value)
      keyring!(@root_b, [@root_a])

      set_env!(%{@env_var => value})
      {:ok, mapping} = Nebu.Secrets.Store.Env.snapshot()
      {:ok, resolution} = Nebu.Secrets.Store.Env.resolve(@name, mapping)

      assert Secrets.fingerprint_matches?(resolution, stored_under_old) == true
      assert Secrets.fingerprint_matches?(resolution, "0000000000000000") == false
    end
  end

  describe "behaviour 2 (integration): Boot.audit_conflicts/0 across a rotation" do
    @describetag :integration

    setup do
      ensure_repo!()
      config!(stores: [db_store()])
      :ok
    end

    # audit rows of `action` for `name` that appeared while `fun` ran (the audit table is append-only and shared)
    defp new_rows(action, name, fun) do
      before = length(audit_db_rows(action, name))
      result = fun.()
      {result, Enum.drop(audit_db_rows(action, name), before)}
    end

    defp boot_with_env(value) do
      config!([])
      set_env!(%{@env_var => value})
      new_rows("secret_env_conflict", @name, fn -> Boot.audit_conflicts() end)
    end

    @tag ac: "bug-secret-fingerprint-hmac-2"
    test "the stored fingerprint of a put is the keyed one" do
      value = "fp-put-" <> unique_value("put")
      {:ok, %{version: v, fingerprint: fp}} = Secrets.put(@name, value, admin_actor())

      assert fp == Secrets.fingerprint(value)
      refute fp == sha256_prefix(value)
      assert version_row(@name, v).fingerprint == fp
    end

    @tag ac: "bug-secret-fingerprint-hmac-2"
    test "an identical ENV value is no conflict" do
      value = "fp-same-" <> unique_value("same")
      {:ok, _} = Secrets.put(@name, value, admin_actor())

      {_, rows} = boot_with_env(value)

      assert rows == []
    end

    @tag ac: "bug-secret-fingerprint-hmac-2"
    test "a real difference writes exactly ONE secret_env_conflict, with the keyed fingerprints" do
      db_value = "fp-db-" <> unique_value("db")
      env_value = "fp-env-" <> unique_value("env")
      {:ok, %{version: v}} = Secrets.put(@name, db_value, admin_actor())

      {_, rows} = boot_with_env(env_value)

      assert [row] = rows

      refute row.metadata["env_fingerprint"] == sha256_prefix(env_value)
      refute row.metadata["db_fingerprint"] == sha256_prefix(db_value)

      assert row.metadata == %{
               "name" => @name,
               "env_fingerprint" => Secrets.fingerprint(env_value),
               "db_version" => v,
               "db_fingerprint" => Secrets.fingerprint(db_value)
             }
    end

    @tag ac: "bug-secret-fingerprint-hmac-2"
    test "an identical ENV value across a rotation (stored under the old key) is NO conflict" do
      value = "fp-rot-same-" <> unique_value("rot")
      {:ok, _} = Secrets.put(@name, value, admin_actor())

      keyring!(@root_b, [@root_a])

      {_, rows} = boot_with_env(value)

      assert rows == []
    end

    @tag ac: "bug-secret-fingerprint-hmac-2"
    test "a real difference across a rotation still writes exactly ONE conflict" do
      {:ok, _} = Secrets.put(@name, "fp-rot-db-" <> unique_value("db"), admin_actor())

      keyring!(@root_b, [@root_a])

      {_, rows} = boot_with_env("fp-rot-env-" <> unique_value("env"))

      assert [_one] = rows
    end

    @tag ac: "bug-secret-fingerprint-hmac-2"
    test "an identical value after the old key was REMOVED from the keyring is the documented single conflict" do
      value = "fp-rot-removed-" <> unique_value("rm")
      {:ok, _} = Secrets.put(@name, value, admin_actor())

      keyring!(@root_b, [])

      {_, rows} = boot_with_env(value)

      assert [_one] = rows
    end
  end

  # ── 3: no migration, no row rewrite ───────────────────────────────────────

  describe "behaviour 3: no migration and no row rewrite" do
    @tag ac: "bug-secret-fingerprint-hmac-3"
    test "migration 000065 stays the only migration that touches the fingerprint column" do
      offenders =
        @migrations
        |> Path.join("*.sql")
        |> Path.wildcard()
        |> Enum.reject(&(Path.basename(&1) =~ ~r/\A000065_secrets\./))
        |> Enum.filter(&(File.read!(&1) =~ ~r/fingerprint/i))

      assert offenders == []
    end

    @tag ac: "bug-secret-fingerprint-hmac-3"
    test "ADR-033 section 7 and the CHANGELOG say the fingerprint is a keyed HMAC and what older development databases show" do
      s7 = adr_section7()
      assert s7 =~ ~r/fingerprint/i
      assert s7 =~ ~r/HMAC/
      assert s7 =~ "secret_env_conflict"
      assert s7 =~ ~r/development database|dev database|reset/i

      unreleased = changelog_unreleased()
      assert unreleased =~ ~r/fingerprint.{0,200}HMAC|HMAC.{0,200}fingerprint/is
      assert unreleased =~ "secret_env_conflict"
    end
  end

  # ── 4: no leakage ─────────────────────────────────────────────────────────

  describe "behaviour 4: no value or key material leaks" do
    @tag ac: "bug-secret-fingerprint-hmac-4"
    test "results, captured logs and the status map carry no value or key material" do
      value = "leak-check-" <> unique_value("leak")
      keyring!(@root_a, [])
      stored_old = Secrets.fingerprint(value)
      keyring!(@root_b, [@root_a])
      set_env!(%{@env_var => value})

      key_material = [
        @root_a,
        @root_b,
        secretbox_v2_key(@root_a),
        secretbox_v2_key(@root_b),
        :crypto.hash(:sha256, @root_a),
        :crypto.hash(:sha256, @root_b)
      ]

      {results, log} =
        with_log(fn ->
          fp = Secrets.fingerprint(value)

          [
            fp,
            Secrets.fingerprint_matches?(value, stored_old),
            Secrets.fingerprint_matches?(value, "0000000000000000"),
            Secrets.status(@name)
          ]
        end)

      for needle <- [value | key_material] do
        refute contains?(results, needle), "a value / key leaked into a result"
        refute log =~ needle, "a value / key leaked into the log"
        refute inspect(results, limit: :infinity, printable_limit: :infinity) =~ Base.encode16(needle, case: :lower)
      end
    end

    @tag ac: "bug-secret-fingerprint-hmac-4"
    test "without any keyring key it fails with a clear error naming the rule, never a value" do
      no_root_secret!()
      value = "no-key-" <> unique_value("nokey")

      log =
        capture_log(fn ->
          message = raised_message(fn -> Secrets.fingerprint(value) end)

          assert message =~ "NEBU_INTERNAL_SECRET"
          refute message =~ value
          refute message =~ @root_a

          message2 = raised_message(fn -> Secrets.fingerprint_matches?(value, "0000000000000000") end)

          assert message2 =~ "NEBU_INTERNAL_SECRET"
          refute message2 =~ value
        end)

      refute log =~ value
    end

    @tag ac: "bug-secret-fingerprint-hmac-4"
    test "an unreadable PREVIOUS file does not echo the path or the value" do
      value = "bad-prev-" <> unique_value("prev")
      System.put_env("NEBU_INTERNAL_SECRET_PREVIOUS_FILE", "/nonexistent/fingerprint-hmac/previous-secrets")
      on_exit(fn -> System.delete_env("NEBU_INTERNAL_SECRET_PREVIOUS_FILE") end)

      # a RuntimeError of the keyring (not an UndefinedFunctionError of a missing function) naming the variable
      message =
        try do
          Secrets.fingerprint_matches?(value, "0000000000000000")
          flunk("expected the call to raise, but it returned")
        rescue
          error in RuntimeError -> Exception.message(error)
        end

      assert message =~ "NEBU_INTERNAL_SECRET_PREVIOUS_FILE"
      refute message =~ value
      refute message =~ "/nonexistent/fingerprint-hmac"
      refute message =~ @root_a
    end
  end

  # ── 5: documentation ──────────────────────────────────────────────────────

  describe "behaviour 5: documentation" do
    @tag ac: "bug-secret-fingerprint-hmac-5"
    test "ADR-033 describes the keyed HMAC, the HKDF derivation and the rotation behaviour (no stale SHA-256 claim)" do
      adr = File.read!(@adr)

      assert adr =~ ~r/same\s+keyring key/i
      assert adr =~ "sha256sum"

      refute adr =~ ~r/fingerprint. = truncated SHA-256/i
      assert adr =~ ~r/fingerprint[^\n]{0,200}HMAC|HMAC[^\n]{0,200}fingerprint/i
      assert adr =~ ~r/HKDF/
      assert adr =~ "fingerprint_matches?"
      assert adr =~ ~r/PREVIOUS|previous key/i
    end

    @tag ac: "bug-secret-fingerprint-hmac-5"
    test "CHANGELOG [Unreleased] lists the fix under Security" do
      unreleased = changelog_unreleased()

      assert [_, security] = String.split(unreleased, "### Security", parts: 2)
      [security, _] = String.split(security <> "\n### ", "\n### ", parts: 2)
      assert security =~ ~r/fingerprint/i
      assert security =~ "HMAC"
    end

    @tag ac: "bug-secret-fingerprint-hmac-5"
    test "follow-ups marks SEC Gate 2 MEDIUM #1 as FIXED with a date" do
      line =
        @follow_ups
        |> File.read!()
        |> String.split("\n")
        |> Enum.find(&(&1 =~ "MEDIUM #1"))

      assert is_binary(line), "MEDIUM #1 entry not found in follow-ups.md"
      assert line =~ "FIXED"
      assert line =~ ~r/\d{4}-\d{2}-\d{2}/
    end

    @tag ac: "bug-secret-fingerprint-hmac-5"
    test "the code docs and the arc42 concepts no longer claim a truncated SHA-256 fingerprint" do
      for path <- [@secrets_ex, @store_ex, @concepts] do
        refute File.read!(path) =~ ~r/truncated SHA-256/i, "stale wording in #{Path.relative_to(path, @repo_root)}"
      end

      migration = File.read!(Path.join(@migrations, "000065_secrets.up.sql"))
      refute migration =~ ~r/truncated SHA-256/i
      assert migration =~ ~r/HMAC/
    end
  end

  # ── doc helpers ───────────────────────────────────────────────────────────

  defp adr_section7 do
    [_, s7] = @adr |> File.read!() |> String.split("### 7. Rollout and migration", parts: 2)
    [s7, _] = String.split(s7, "\n## ", parts: 2)
    s7
  end

  defp changelog_unreleased do
    @changelog
    |> File.read!()
    |> String.split("\n## [", parts: 3)
    |> Enum.at(1, "")
  end
end
