defmodule Nebu.Media.StorageSecretsBindingTest do
  @moduledoc """
  ATDD for story `secrets-module/media-storage-consumes-secrets`, AC9 (owner decision 2026-11-15): credentials stay bound
  to their target. "A signed request only ever goes out with credentials meant for its host."

  Pinned contract (invented where the story leaves it open):

    * the saved row carries `"target_changed_at"` (new nullable TIMESTAMPTZ column, read as a `DateTime`): the time the
      endpoint or Use SSL last changed (AC9.1, the write side is in `StorageSecretsSavePathTest`);
    * `Nebu.Secrets.status/1` exposes `created_at` (the creation time of the active version, nil for ENV); the store
      resolution carries it too (`StorageSecretsSupport.FakeDbStore`), see `Nebu.Secrets.StatusCreatedAtTest`;
    * DB credentials (AC9.2): usable for the stored target only when BOTH active versions were created at or after
      `target_changed_at` (or no change was ever recorded); otherwise `request_target/0` is
      `{:error, :storage_credentials_missing}`;
    * ENV credentials (AC9.3): usable only for the environment's own target (`NEBU_MEDIA_STORAGE_ENDPOINT` / `_USE_SSL`,
      compared trimmed + ASCII-downcased, `use_ssl == true`): a row that points to another target never gets them;
    * `test_connection/1` (AC9.4) for a candidate that is not the stored target returns
      `{:error, :target_credentials_required}` WITHOUT calling the test function (the alternative the story allows, testing
      only the stored target, is accepted too: then the function may only ever see the STORED endpoint). The candidate map
      no longer carries `access_key` / `secret_key`. For the stored target with unusable credentials the answer is the
      operational class (`:storage_credentials_missing` / `:storage_credentials_unreadable`).

  DB-free (ENV store + `StorageSecretsSupport.FakeDbStore` behind `Nebu.Secrets`, loader/env seams of `StorageConfig`).
  """
  use ExUnit.Case, async: false

  Code.require_file("storage_admin_target_support.exs", __DIR__)
  Code.require_file("storage_secrets_support.exs", __DIR__)

  alias Nebu.Media.StorageAdminTargetSupport, as: T
  alias Nebu.Media.StorageConfig
  alias Nebu.Media.StorageSecretsSupport, as: SS
  alias Nebu.Secrets.TestSupport, as: S

  @akid "BINDINGAKIDCANARY0601"
  @secret "binding-secret-canary-0601"
  @other_endpoint "other.example.test:9000"

  setup do
    SS.isolate!()
    :ok
  end

  # DB chain with both versions created at `akid_at` / `secret_at` (days after 2026-11-01)
  defp db_credentials!(akid_at, secret_at) do
    SS.chain!([SS.fake_db_store()])

    SS.fake_db!(%{
      SS.akid_name() => SS.db_version(2, @akid, SS.at(akid_at)),
      SS.secret_name() => SS.db_version(4, @secret, SS.at(secret_at))
    })
  end

  defp saved_other_target(changed_at_days) do
    attrs = %{endpoint: @other_endpoint}
    attrs = if changed_at_days, do: Map.put(attrs, :target_changed_at, SS.at(changed_at_days)), else: attrs
    T.install_row(SS.saved_row(attrs))
  end

  describe "AC9.2: credentials from a DB version apply to the stored target only if created at or after the target change" do
    @tag ac: "ac9-2-db-versions-newer-than-target-change-apply"
    test "both versions newer than the recorded change: the saved target is signed with them" do
      db_credentials!(5, 6)
      saved_other_target(3)

      assert {:ok, %{overrides: overrides}} = StorageConfig.request_target()
      assert overrides[:host] == "other.example.test"
      assert {@akid, @secret} = SS.credentials(StorageConfig.request_target())
    end

    @tag ac: "ac9-2-db-versions-newer-than-target-change-apply"
    test "a version created exactly at the change time counts as at or after" do
      db_credentials!(3, 3)
      saved_other_target(3)

      assert {@akid, @secret} = SS.credentials(StorageConfig.request_target())
    end

    @tag ac: "ac9-2-db-version-older-than-target-change-is-refused"
    test "the access key id version is older than the change: missing, no credential in the answer" do
      db_credentials!(2, 6)
      saved_other_target(3)

      assert StorageConfig.request_target() == {:error, :storage_credentials_missing}
    end

    @tag ac: "ac9-2-db-version-older-than-target-change-is-refused"
    test "the secret access key version is older than the change: missing" do
      db_credentials!(6, 2)
      saved_other_target(3)

      assert StorageConfig.request_target() == {:error, :storage_credentials_missing}
    end

    @tag ac: "ac9-2-db-version-older-than-target-change-is-refused"
    test "both versions older than the change: missing; a newer pair set afterwards applies again" do
      db_credentials!(1, 2)
      saved_other_target(3)

      assert StorageConfig.request_target() == {:error, :storage_credentials_missing}

      db_credentials!(4, 4)
      assert {@akid, @secret} = SS.credentials(StorageConfig.request_target())
    end

    @tag ac: "ac9-2-no-change-recorded-versions-apply"
    test "no change ever recorded (NULL / absent column): versions of any age apply to the saved target" do
      db_credentials!(-300, -200)
      saved_other_target(nil)

      assert {@akid, @secret} = SS.credentials(StorageConfig.request_target())

      T.install_row(SS.saved_row(%{endpoint: @other_endpoint}) |> Map.put("target_changed_at", nil))
      assert {@akid, @secret} = SS.credentials(StorageConfig.request_target())
    end

    @tag ac: "ac9-2-no-change-recorded-versions-apply"
    test "no saved row at all: DB credentials of any age apply to the environment's target" do
      db_credentials!(-300, -200)

      assert {:ok, %{overrides: overrides}} = StorageConfig.request_target()
      assert overrides[:host] == "storage.example.test"
      assert {@akid, @secret} = SS.credentials(StorageConfig.request_target())
    end

    @tag ac: "ac9-2-db-version-older-than-target-change-is-refused"
    test "all five operations fail closed and send nothing for an unbound DB pair" do
      T.use_recording_client!()
      db_credentials!(1, 1)
      saved_other_target(3)

      for {name, fun, _expect} <- T.operations() do
        assert fun.() == {:error, :storage_credentials_missing}, "#{name} must fail closed"
      end

      refute_receive {:http_request, _, _, _, _}, 50
    end
  end

  describe "documented residual: DB credentials and environment drift (ADR-033 7.3, follow-ups.md)" do
    @tag ac: "ac9-2-residual-env-drift-with-db-credentials"
    test "RESIDUAL (documented, not a defect): with no recorded target change, a DB version keeps applying after the environment's endpoint moved" do
      db_credentials!(-300, -200)
      assert {:ok, %{overrides: before}} = StorageConfig.request_target()
      assert before[:host] == "storage.example.test"

      # the operator moves NEBU_MEDIA_STORAGE_ENDPOINT: the environment is operator-controlled, the threat the binding
      # closes is an admin acting through the UI, and treating these versions as unbound would break "seed via ENV, then
      # manage in the portal". This pins the current behaviour; changing it is a decision, not a bug fix.
      SS.install_env_target!(%{"NEBU_MEDIA_STORAGE_ENDPOINT" => "moved.example.test:9000"})

      assert {:ok, %{overrides: moved}} = StorageConfig.request_target()
      assert moved[:host] == "moved.example.test"
      assert {@akid, @secret} = SS.credentials(StorageConfig.request_target())
    end
  end

  describe "AC9.3: credentials from the environment apply only to the environment's own target" do
    @tag ac: "ac9-3-env-credentials-apply-to-env-target"
    test "no saved row, a row without endpoint and a row equal to the environment's target are signed with the ENV pair" do
      SS.env_secrets!(%{akid: @akid, secret: @secret})

      assert {@akid, @secret} = SS.credentials(StorageConfig.request_target())

      T.install_row(SS.saved_row(%{bucket: "row-bucket"}))
      assert {@akid, @secret} = SS.credentials(StorageConfig.request_target())

      T.install_row(SS.saved_row(%{endpoint: SS.env_endpoint()}))
      assert {@akid, @secret} = SS.credentials(StorageConfig.request_target())

      T.install_row(SS.saved_row(%{endpoint: "Storage.Example.TEST:9000"}))
      assert {@akid, @secret} = SS.credentials(StorageConfig.request_target())
    end

    @tag ac: "ac9-3-env-credentials-never-sign-another-target"
    test "a row without endpoint but with another Use SSL than the environment's is another target: no ENV credentials" do
      SS.env_secrets!(%{akid: @akid, secret: @secret})

      # the environment says use_ssl false; a legacy row without endpoint switched it on
      T.install_row(SS.saved_row(%{use_ssl: true}))
      assert StorageConfig.request_target() == {:error, :storage_credentials_missing}

      # and the other way round: the environment says use_ssl true, the row turned it off
      SS.install_env_target!(%{"NEBU_MEDIA_STORAGE_USE_SSL" => "true"})
      T.install_row(SS.saved_row(%{use_ssl: false}))
      assert StorageConfig.request_target() == {:error, :storage_credentials_missing}
    end

    @tag ac: "ac9-3-env-credentials-apply-to-env-target"
    test "a row without endpoint whose Use SSL equals the environment's, or is absent, still gets the ENV credentials" do
      SS.env_secrets!(%{akid: @akid, secret: @secret})

      T.install_row(SS.saved_row(%{use_ssl: false}))
      assert {@akid, @secret} = SS.credentials(StorageConfig.request_target())

      # no use_ssl in the row at all: the environment's value is inherited
      T.install_row(T.saved_row(%{bucket: "row-bucket"}))
      assert {@akid, @secret} = SS.credentials(StorageConfig.request_target())

      SS.install_env_target!(%{"NEBU_MEDIA_STORAGE_USE_SSL" => "true"})
      T.install_row(SS.saved_row(%{use_ssl: true}))
      assert {@akid, @secret} = SS.credentials(StorageConfig.request_target())
    end

    @tag ac: "ac9-3-env-credentials-apply-to-env-target"
    test "a recorded target change does not matter for ENV credentials of the environment's own target" do
      SS.env_secrets!(%{akid: @akid, secret: @secret})
      T.install_row(SS.saved_row(%{endpoint: SS.env_endpoint(), target_changed_at: SS.at(30)}))

      assert {@akid, @secret} = SS.credentials(StorageConfig.request_target())
    end

    @tag ac: "ac9-3-env-credentials-never-sign-another-target"
    test "a row that points to another endpoint never gets the ENV pair: missing, nothing sent" do
      T.use_recording_client!()
      SS.env_secrets!(%{akid: @akid, secret: @secret})
      assert {@akid, @secret} = SS.credentials(StorageConfig.request_target())

      saved_other_target(nil)

      assert StorageConfig.request_target() == {:error, :storage_credentials_missing}

      for {name, fun, _expect} <- T.operations() do
        assert fun.() == {:error, :storage_credentials_missing}, "#{name} must fail closed"
      end

      refute_receive {:http_request, _, _, _, _}, 50
    end

    @tag ac: "ac9-3-env-credentials-never-sign-another-target"
    test "the same endpoint with another Use SSL setting, or the same host on another port, is another target" do
      SS.env_secrets!(%{akid: @akid, secret: @secret})
      assert {@akid, @secret} = SS.credentials(StorageConfig.request_target())

      T.install_row(SS.saved_row(%{endpoint: SS.env_endpoint(), use_ssl: true}))
      assert StorageConfig.request_target() == {:error, :storage_credentials_missing}

      T.install_row(SS.saved_row(%{endpoint: "storage.example.test:9001"}))
      assert StorageConfig.request_target() == {:error, :storage_credentials_missing}
    end

    @tag ac: "ac9-3-env-credentials-never-sign-another-target"
    test "a row that matched the environment no longer does after NEBU_MEDIA_STORAGE_ENDPOINT or _USE_SSL changed" do
      SS.env_secrets!(%{akid: @akid, secret: @secret})
      T.install_row(SS.saved_row(%{endpoint: SS.env_endpoint()}))
      assert {@akid, @secret} = SS.credentials(StorageConfig.request_target())

      SS.install_env_target!(%{"NEBU_MEDIA_STORAGE_ENDPOINT" => "moved.example.test:9000"})
      assert StorageConfig.request_target() == {:error, :storage_credentials_missing}

      SS.install_env_target!(%{"NEBU_MEDIA_STORAGE_USE_SSL" => "true"})
      assert StorageConfig.request_target() == {:error, :storage_credentials_missing}
    end

    @tag ac: "ac9-3-env-credentials-never-sign-another-target"
    test "a mixed pair (access key id from ENV, secret from a fresh DB version) is not usable for another target" do
      SS.chain!([S.env_store(), SS.fake_db_store()])
      S.set_env!(SS.secrets_env(%{akid: @akid}))
      SS.fake_db!(%{SS.secret_name() => SS.db_version(1, @secret, SS.at(9))})
      saved_other_target(3)

      assert StorageConfig.request_target() == {:error, :storage_credentials_missing}
    end

    @tag ac: "ac9-3-env-credentials-apply-to-env-target"
    test "ENV wins over a DB version for the environment's own target, and the DB version is ignored for the time check" do
      SS.chain!([S.env_store(), SS.fake_db_store()])
      S.set_env!(SS.secrets_env(%{akid: @akid, secret: @secret}))

      SS.fake_db!(%{
        SS.akid_name() => SS.db_version(1, "DBAKID0602", SS.at(-100)),
        SS.secret_name() => SS.db_version(1, "db-secret-0602", SS.at(-100))
      })

      T.install_row(SS.saved_row(%{endpoint: SS.env_endpoint(), target_changed_at: SS.at(30)}))

      assert {@akid, @secret} = SS.credentials(StorageConfig.request_target())
    end
  end

  describe "AC9.3 twin: a mixed pair on the environment's own target" do
    @tag ac: "ac9-3-env-credentials-apply-to-env-target"
    test "access key id from ENV plus a fresh DB secret is usable for the environment's own target" do
      SS.chain!([S.env_store(), SS.fake_db_store()])
      S.set_env!(SS.secrets_env(%{akid: @akid}))
      SS.fake_db!(%{SS.secret_name() => SS.db_version(1, @secret, SS.at(9))})
      T.install_row(SS.saved_row(%{endpoint: SS.env_endpoint(), target_changed_at: SS.at(3)}))

      assert {@akid, @secret} = SS.credentials(StorageConfig.request_target())
    end
  end

  describe "get_for_connection/0 follows the same binding rules as request_target/0" do
    @tag ac: "ac9-2-get-for-connection-bound-db-pair"
    test "a DB pair created at or after the target change is returned" do
      db_credentials!(5, 6)
      saved_other_target(3)

      cfg = StorageConfig.get_for_connection()
      assert SS.plain(cfg.access_key) == @akid
      assert SS.plain(cfg.secret_key) == @secret
    end

    @tag ac: "ac9-2-get-for-connection-unbound-db-pair"
    test "a DB pair older than the target change yields no credentials in the map (while a bound pair works)" do
      db_credentials!(5, 6)
      saved_other_target(3)
      assert SS.plain(StorageConfig.get_for_connection().access_key) == @akid

      db_credentials!(1, 2)

      cfg = StorageConfig.get_for_connection()
      assert SS.plain(cfg.access_key) == nil
      assert SS.plain(cfg.secret_key) == nil
      refute inspect(cfg) =~ @akid
      refute inspect(cfg) =~ @secret
    end

    @tag ac: "ac9-3-get-for-connection-env-only-for-env-target"
    test "ENV credentials are returned for the environment's own target and withheld for a row on another endpoint" do
      SS.env_secrets!(%{akid: @akid, secret: @secret})
      assert SS.plain(StorageConfig.get_for_connection().access_key) == @akid

      saved_other_target(nil)

      cfg = StorageConfig.get_for_connection()
      assert SS.plain(cfg.access_key) == nil
      assert SS.plain(cfg.secret_key) == nil
      refute inspect(cfg) =~ @akid
      refute inspect(cfg) =~ @secret
    end
  end

  describe "AC9.4: test_connection/1 against a candidate that is not the stored target" do
    setup do
      test_pid = self()
      T.put_env_scoped(:nebu_http, :media_ssrf_resolver, fn _host -> {:ok, [{93, 184, 216, 34}]} end)

      T.put_env_scoped(:nebu_http, :media_storage_test_connection_fun, fn candidate ->
        send(test_pid, {:tested, candidate})
        :ok
      end)

      :ok
    end

    defp candidate(endpoint, extra \\ %{}) do
      Map.merge(%{endpoint: endpoint, bucket: "b", region: "r", use_ssl: false}, extra)
    end

    defp tested_candidates do
      receive do
        {:tested, candidate} -> [candidate | tested_candidates()]
      after
        0 -> []
      end
    end

    # never sends the stored credentials to a candidate: either no request at all, or only the STORED target is tested
    defp assert_never_sent_to(candidates, endpoint) do
      for tested <- candidates do
        refute String.downcase(tested.endpoint) == endpoint,
               "the stored credentials must never be sent to #{endpoint}"
      end
    end

    @tag ac: "ac9-4-test-connection-other-candidate-gets-no-stored-credentials"
    test "ENV credentials, another endpoint: :target_credentials_required (or the stored target only), never a request to the candidate" do
      SS.env_secrets!(%{akid: @akid, secret: @secret})

      result = StorageConfig.test_connection(candidate(@other_endpoint))

      tested = tested_candidates()
      assert_never_sent_to(tested, @other_endpoint)

      assert result == {:error, :target_credentials_required} or
               (result == :ok and tested != [] and Enum.all?(tested, &(String.downcase(&1.endpoint) == SS.env_endpoint()))),
             "got #{inspect(result)}"
    end

    @tag ac: "ac9-4-test-connection-other-candidate-gets-no-stored-credentials"
    test "DB credentials of the saved target, another endpoint or another Use SSL: no credentials for the candidate" do
      db_credentials!(5, 6)
      saved_other_target(3)

      for cand <- [candidate("93.184.216.35:9000"), candidate(@other_endpoint, %{use_ssl: true})] do
        result = StorageConfig.test_connection(cand)
        tested = tested_candidates()

        assert result == {:error, :target_credentials_required} or
                 (result == :ok and tested != [] and
                    Enum.all?(tested, &(String.downcase(&1.endpoint) == @other_endpoint and &1.use_ssl == false))),
               "got #{inspect(result)}"

        refute Enum.any?(tested, &(String.downcase(&1.endpoint) == "93.184.216.35:9000"))
        refute Enum.any?(tested, &(&1.endpoint == @other_endpoint and &1.use_ssl == true))
      end
    end

    @tag ac: "ac9-4-test-connection-stored-target-uses-resolved-credentials"
    test "the stored (bound) target is tested with the resolved credentials, which are not part of the result" do
      db_credentials!(5, 6)
      saved_other_target(3)

      assert :ok = StorageConfig.test_connection(candidate(@other_endpoint))

      assert [tested] = tested_candidates()
      assert SS.plain(tested.access_key) == @akid
      assert SS.plain(tested.secret_key) == @secret
    end

    @tag ac: "ac9-4-test-connection-stored-target-uses-resolved-credentials"
    test "the stored target with an unbound DB pair answers the operational class, no request" do
      db_credentials!(1, 1)
      saved_other_target(3)

      assert StorageConfig.test_connection(candidate(@other_endpoint)) == {:error, :storage_credentials_missing}
      assert tested_candidates() == []
    end

    @tag ac: "ac9-4-test-connection-stored-target-uses-resolved-credentials"
    test "the stored target with no credentials at all answers :storage_credentials_missing, no request" do
      saved_other_target(nil)

      assert StorageConfig.test_connection(candidate(@other_endpoint)) == {:error, :storage_credentials_missing}
      assert tested_candidates() == []
    end
  end
end
