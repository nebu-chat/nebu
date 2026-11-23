# Shared test support for the ATDD tests of story `secrets-module/media-storage-consumes-secrets` (ADR-033 §7.3).
#
# Loaded with `Code.require_file("storage_secrets_support.exs", __DIR__)` from each test (like
# `storage_admin_target_support.exs`), NOT an ExUnit "*_test.exs" file. The dev-story agent adds
# `&String.ends_with?(&1, "storage_secrets_support.exs")` to `test_ignore_filters` in server/mix.exs.
#
# What it gives the tests (all DB-free):
#
#   * `isolate!/0`        - media isolation (`StorageAdminTargetSupport.isolate!/0`) + Secrets isolation
#                           (`Nebu.Secrets.TestSupport.isolate!/0`: root secret, ENV chain only, empty ENV).
#   * `env_secrets!/1`    - the two credentials as `SECRETS_VAL_MEDIA_STORAGE_*` variables behind the
#                           `:secrets_env_reader` seam (ENV store only).
#   * `FakeDbStore`       - a `Nebu.Secrets.Store` that stands in for the DB store: it serves versions
#                           (`%{version, value, created_at}`) from the app env, so the "DB source" half of the
#                           credential binding (AC9) is testable without PostgreSQL.
#                           CONTRACT PINNED HERE: a store's resolution map carries `created_at` (the creation time
#                           of the active version, `DateTime` or `nil`), and `Nebu.Secrets.status/1` exposes it as
#                           `created_at` (nil for the ENV source). The real `Nebu.Secrets.Store.Db` must fill it
#                           from `secret_versions.created_at` (see `storage_secrets_integration_test.exs`).
#   * `saved_row/1`       - a saved `media_storage_config` row for the loader seam (credentials are NOT part of it any
#                           more; the keys `:access_key` / `:secret_key` of the old helper are deliberately absent
#                           here, `target_changed_at` (a `DateTime`) is the new column of AC9).
#   * `read_code!/1`      - a repo file without its `#` comment lines (source-scan tests).
#
# IMPORTANT: compiles in the RED phase (no reference to a not-yet-existing module outside function bodies).

defmodule Nebu.Media.StorageSecretsSupport do
  @moduledoc false

  alias Nebu.Media.StorageAdminTargetSupport, as: T
  alias Nebu.Secrets.TestSupport, as: S

  @akid_name "media.storage.access_key_id"
  @secret_name "media.storage.secret_access_key"
  @env_endpoint "storage.example.test:9000"
  @base ~U[2026-11-01 10:00:00Z]

  def akid_name, do: @akid_name
  def secret_name, do: @secret_name
  def names, do: [@akid_name, @secret_name]
  def env_endpoint, do: @env_endpoint

  # ── isolation ───────────────────────────────────────────────────────────────

  @doc "Media + Secrets isolation, no saved row, the environment's own target installed (no credentials in it)."
  def isolate!(env_extra \\ %{}) do
    T.isolate!()
    S.isolate!()
    T.install_row(nil)
    install_env_target!(env_extra)
    :ok
  end

  @doc "The `:media_storage_env_reader` seam: the environment's own (non-secret) target, `extra` merged over it."
  def install_env_target!(extra \\ %{}) do
    T.install_env(
      Map.merge(
        %{
          "NEBU_MEDIA_STORAGE_ENDPOINT" => @env_endpoint,
          "NEBU_MEDIA_STORAGE_USE_SSL" => "false",
          "NEBU_S3_REGION" => "env-region-1",
          "NEBU_MEDIA_STORAGE_BUCKET" => "env-bucket"
        },
        extra
      )
    )
  end

  # ── Secrets: ENV store ──────────────────────────────────────────────────────

  @doc "`%{akid:, secret:, akid_file:, secret_file:}` (any subset) -> the `SECRETS_VAL_*` variable map."
  def secrets_env(opts) when is_map(opts) do
    Enum.reduce(opts, %{}, fn
      {:akid, v}, acc -> Map.put(acc, S.env_var(@akid_name), v)
      {:secret, v}, acc -> Map.put(acc, S.env_var(@secret_name), v)
      {:akid_file, v}, acc -> Map.put(acc, S.env_var(@akid_name) <> "_FILE", v)
      {:secret_file, v}, acc -> Map.put(acc, S.env_var(@secret_name) <> "_FILE", v)
    end)
  end

  @doc "Resolution chain `[Env]` and the given credentials in the (faked) ENV."
  def env_secrets!(opts) when is_map(opts) do
    S.config!(stores: [S.env_store()])
    S.set_env!(secrets_env(opts))
  end

  # ── Secrets: fake DB store ──────────────────────────────────────────────────

  defmodule FakeDbStore do
    @moduledoc "A `Nebu.Secrets.Store` that serves DB-like versions from the app env (test-private)."
    @behaviour Nebu.Secrets.Store

    @impl true
    def id, do: :fake_media_db

    @impl true
    def snapshot do
      case Application.get_env(:nebu, :__fake_secrets_db__, %{}) do
        :unavailable -> {:error, :unavailable}
        rows when is_map(rows) -> {:ok, rows}
      end
    end

    @impl true
    def resolve(name, rows) when is_binary(name) and is_map(rows) do
      case Map.fetch(rows, name) do
        {:ok, %{version: version, value: value, created_at: created_at}} ->
          {fingerprint, read} =
            case value do
              :undecryptable -> {"0000000000000000", fn -> {:error, :decrypt_failed} end}
              value when is_binary(value) -> {Nebu.Secrets.fingerprint(value), fn -> {:ok, value} end}
            end

          {:ok,
           %{
             source: :db,
             version: version,
             fingerprint: fingerprint,
             not_after: nil,
             created_at: created_at,
             read: read
           }}

        :error ->
          :not_set
      end
    end
  end

  def fake_db_store, do: FakeDbStore

  @doc "One fake version row: `db_version(3, \"value\", at(2))`. `value` may be `:undecryptable`."
  def db_version(version, value, created_at), do: %{version: version, value: value, created_at: created_at}

  @doc "Installs `rows` (`%{secret_name => db_version(...)}`) in the fake DB store and resets the Secrets cache."
  def fake_db!(rows) when is_map(rows) do
    T.put_env_scoped(:nebu, :__fake_secrets_db__, rows)
    S.reset_cache!()
  end

  @doc "The fake DB store cannot be read (`{:error, :unavailable}` snapshot)."
  def fake_db_unavailable! do
    T.put_env_scoped(:nebu, :__fake_secrets_db__, :unavailable)
    S.reset_cache!()
  end

  @doc """
  DB-like credentials for a SAVED target (resolution chain `[FakeDbStore]`): both versions created `age_days` before the
  base time (default 30), so they apply to any saved row without a recorded target change (or one recorded earlier).
  Used by the older storage tests that run against a stub endpoint other than the environment's own target.
  """
  def db_credentials!(akid, secret, age_days \\ 30) do
    chain!([FakeDbStore])

    fake_db!(%{
      @akid_name => db_version(1, akid, at(-age_days)),
      @secret_name => db_version(1, secret, at(-age_days))
    })
  end

  @doc "The resolution chain (list of store modules)."
  def chain!(stores) when is_list(stores), do: S.config!(stores: stores)

  # ── real database (integration tests only) ─────────────────────────────────

  @doc """
  Precondition of the integration tests: no version of `media.storage.*` exists in the database. `secret_versions` is append-only
  (nothing can be removed through the app role), so the tests never repair a dirty database by deleting: they run inside
  `in_rollback/1` and fail loudly here when an earlier real run left versions behind.
  """
  def assert_no_media_secret_versions! do
    %{rows: [[existing]]} = S.sql!("SELECT count(*) FROM secret_versions WHERE name = ANY($1)", [names()])

    if existing > 0 do
      ExUnit.Assertions.flunk(
        "stale DB volume: recreate the compose project (docker compose down -v) - this test needs a database " <>
          "without media.storage.* secret versions (append-only table, #{existing} found)"
      )
    end

    :ok
  end

  @doc """
  Runs `fun` inside a `Nebu.Repo` transaction that is ALWAYS rolled back (the secrets tables, `audit_log` and the shared
  singleton row are never left changed). A failure inside `fun` propagates. The Secrets cache may have snapshotted uncommitted
  rows, so it is reset afterwards.
  """
  def in_rollback(fun) when is_function(fun, 0) do
    result =
      Nebu.Repo.transaction(fn ->
        fun.()
        Nebu.Repo.rollback(:rolled_back_by_test)
      end)

    S.reset_cache!()
    {:error, :rolled_back_by_test} = result
    :ok
  end

  # ── rows, times, helpers ────────────────────────────────────────────────────

  @doc "A fixed UTC instant `days` after 2026-11-01 10:00:00Z (negative = before)."
  def at(days) when is_integer(days), do: DateTime.add(@base, days * 86_400, :second)

  @doc "A saved `media_storage_config` row (loader seam). `attrs`: endpoint, use_ssl, region, bucket, target_changed_at, ..."
  def saved_row(attrs) when is_map(attrs) do
    base = %{use_ssl: false, bucket: "row-bucket", region: "row-region-1"}
    T.saved_row(Map.merge(base, attrs))
  end

  @doc "The cleartext of a credential value that is either a bare binary or a `%Nebu.Secrets.Secret{}` handle."
  def plain(%{__struct__: Nebu.Secrets.Secret} = secret), do: Nebu.Secrets.Secret.expose(secret)
  def plain(value), do: value

  @doc "`{access_key_id, secret_access_key}` of the ExAws overrides of a `request_target/0` result."
  def credentials({:ok, %{overrides: overrides}}), do: {overrides[:access_key_id], overrides[:secret_access_key]}

  @doc "Absolute path below the repo root."
  def repo_path(relative), do: Path.join(Path.expand("../../../..", __DIR__), relative)

  @doc "A repo file's content without the lines that start with `#` (so a commented-out name never satisfies a scan)."
  def read_code!(relative) do
    relative
    |> repo_path()
    |> File.read!()
    |> String.split("\n")
    |> Enum.reject(&String.starts_with?(String.trim_leading(&1), "#"))
    |> Enum.join("\n")
  end
end
