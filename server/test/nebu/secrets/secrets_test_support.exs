# Shared test support for the secrets-module/secrets-foundation ATDD tests (ADR-033).
#
# Loaded once from test_helper.exs (Code.require_file), NOT an ExUnit "*_test.exs" file.
# (The dev-story agent should add `&String.ends_with?(&1, "secrets_test_support.exs")` to
# `test_ignore_filters` in server/mix.exs, like the other *_support.exs files.)
#
# IMPORTANT: this file must compile in the RED phase, i.e. while Nebu.Secrets.* does not
# exist yet. So it only references not-yet-existing modules inside function bodies (warnings
# only) and never uses struct literals / `import` / `use` of them.

defmodule Nebu.Secrets.TestSupport do
  @moduledoc false

  import ExUnit.Callbacks, only: [on_exit: 1]

  # Synthetic root secret (KEK) for the tests. Not a real credential.
  @root "synthetic-root-secret-for-secrets-tests-0123456789"

  @app_keys [
    {:nebu, :secrets},
    {:nebu, :secrets_env_reader},
    {:nebu, :secrets_file_reader},
    {:nebu_http, :admin_secret_at_rest},
    {:compliance, :repo},
    {:compliance, :__secrets_test_bucket__}
  ]

  @sys_env ~w(NEBU_INTERNAL_SECRET NEBU_INTERNAL_SECRET_FILE
              NEBU_INTERNAL_SECRET_PREVIOUS NEBU_INTERNAL_SECRET_PREVIOUS_FILE)

  def root_secret, do: @root

  def env_store, do: Nebu.Secrets.Store.Env
  def db_store, do: Nebu.Secrets.Store.Db

  def admin_actor, do: "@admin:test.local"
  def compliance_actor, do: %{id: "@auditor:test.local", role: "compliance"}
  def admin_map_actor, do: %{id: "@admin:test.local", role: "admin"}

  # ── Application-env isolation ─────────────────────────────────────────────

  @doc """
  Saves every Application/Logger knob the secrets tests touch, registers the restore in
  `on_exit`, then installs a clean baseline: root secret configured, ENV chain only
  (`stores: [Env]`), empty ENV, no file reader override, Logger at :debug.

  Pass `root: false` to start without a root secret.
  """
  def isolate!(opts \\ []) do
    saved = for {app, key} <- @app_keys, do: {app, key, Application.fetch_env(app, key)}
    saved_level = Logger.level()

    on_exit(fn ->
      Enum.each(saved, fn
        {app, key, {:ok, value}} -> Application.put_env(app, key, value)
        {app, key, :error} -> Application.delete_env(app, key)
      end)

      Logger.configure(level: saved_level)
      reset_cache!()
    end)

    if Keyword.get(opts, :root, true) do
      Application.put_env(:nebu_http, :admin_secret_at_rest, @root)
    else
      Application.delete_env(:nebu_http, :admin_secret_at_rest)
    end

    Application.delete_env(:nebu, :secrets_file_reader)
    Application.put_env(:nebu, :secrets_env_reader, fn -> %{} end)
    Application.put_env(:nebu, :secrets, stores: [env_store()], allow_env_overwrite: false, allow_read: false)
    Logger.configure(level: :debug)
    reset_cache!()
    :ok
  end

  @doc "Removes every source of the root secret (app env + NEBU_INTERNAL_SECRET* variables); restored on exit."
  def no_root_secret! do
    saved = Map.new(@sys_env, fn v -> {v, System.get_env(v)} end)

    on_exit(fn ->
      Enum.each(saved, fn
        {v, nil} -> System.delete_env(v)
        {v, value} -> System.put_env(v, value)
      end)
    end)

    Enum.each(@sys_env, &System.delete_env/1)
    Application.delete_env(:nebu_http, :admin_secret_at_rest)
    :ok
  end

  @doc "Installs the `:secrets` config keyword list and resets the cache."
  def config!(kw) when is_list(kw) do
    Application.put_env(:nebu, :secrets, kw)
    reset_cache!()
  end

  @doc "Installs a fake ENV map behind the `:secrets_env_reader` seam and resets the cache."
  def set_env!(map) when is_map(map) do
    Application.put_env(:nebu, :secrets_env_reader, fn -> map end)
    reset_cache!()
  end

  @doc """
  Installs a fake file system behind the `:secrets_file_reader` seam
  (`%{path => {:ok, binary} | {:error, reason}}`; unknown paths -> `{:error, :enoent}`).
  Every read sends `{:file_read, path}` to the calling (test) process.
  """
  def set_files!(files) when is_map(files) do
    me = self()

    Application.put_env(:nebu, :secrets_file_reader, fn path ->
      send(me, {:file_read, path})
      Map.get(files, path, {:error, :enoent})
    end)

    :ok
  end

  @doc """
  Forces the Nebu.Secrets.Cache to drop everything via its documented
  `{:invalidate_secrets}` message and waits until it has processed it.
  """
  def reset_cache! do
    case Process.whereis(Nebu.Secrets.Cache) do
      nil ->
        :ok

      pid ->
        send(pid, {:invalidate_secrets})
        _ = :sys.get_state(pid)
        :ok
    end
  catch
    :exit, _ -> :ok
  end

  # ── Values ────────────────────────────────────────────────────────────────

  @doc "A unique synthetic plaintext (never a real credential)."
  def unique_value(prefix) do
    "synthetic-#{prefix}-#{System.unique_integer([:positive])}-" <>
      Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
  end

  @doc """
  The fingerprint of the plaintext under the CURRENT keyring (keyed HMAC-SHA256, lower hex,
  16 chars; bug secret-fingerprint-hmac). Delegates to the production function: the
  independent properties (keyed, not SHA-256, rotation) are pinned in `fingerprint_hmac_test.exs`.
  """
  def fingerprint(plaintext), do: Nebu.Secrets.fingerprint(plaintext)

  @doc "Fetches a secret via the public API and returns the redacted struct (raises unless {:ok, _})."
  def fetch_secret!(name) do
    {:ok, secret} = Nebu.Secrets.fetch(name)
    secret
  end

  @doc "ENV variable name for a registered secret name (`.` -> `_`, `-` -> `_`, upper-case)."
  def env_var(name) do
    "SECRETS_VAL_" <> (name |> String.replace(["-", "."], "_") |> String.upcase())
  end

  @doc "True when `haystack` (any term) contains `needle` in its external binary form."
  def contains?(haystack, needle) when is_binary(needle) do
    :binary.match(:erlang.term_to_binary(haystack), needle) != :nomatch
  end

  # ── Audit seam (the AuditWriter's own `:compliance, :repo` seam) ───────────

  defmodule FakeRepo do
    @moduledoc "In-process fake for Nebu.Repo as seen by Nebu.Compliance.AuditWriter. Test-private."

    def transaction(fun) when is_function(fun, 0), do: {:ok, fun.()}

    def insert!(struct, _opts \\ []) do
      bucket = Application.get_env(:compliance, :__secrets_test_bucket__)
      if bucket, do: Agent.update(bucket, fn rows -> [struct | rows] end)
      struct
    end
  end

  defmodule FailingRepo do
    @moduledoc "Fake repo whose transaction raises (AuditWriter must degrade to {:error, :audit_write_failed})."

    def transaction(_fun), do: raise("audit repo down (synthetic)")
  end

  defmodule ExitingRepo do
    @moduledoc "Fake repo whose pool EXITS (not raises) - AuditWriter only rescues RuntimeError, so the exit escapes it."

    def transaction(_fun), do: exit({:timeout, {:fake_pool, :checkout}})
  end

  @doc """
  Routes `Nebu.Compliance.AuditWriter` writes into an in-memory bucket. Returns the bucket
  (an Agent). Nebu.Secrets must call `Nebu.Compliance.AuditWriter.log/7` directly (not the
  `:compliance, :audit_writer` NoOp seam) so that this capture sees its rows.
  """
  def install_fake_audit_repo! do
    {:ok, bucket} = Agent.start_link(fn -> [] end)
    Application.put_env(:compliance, :__secrets_test_bucket__, bucket)
    Application.put_env(:compliance, :repo, FakeRepo)
    bucket
  end

  @doc "Reads a metadata key whether the caller used atom or string keys."
  def meta(metadata, key) when is_map(metadata) and is_atom(key) do
    Map.get(metadata, key, Map.get(metadata, Atom.to_string(key)))
  end

  def meta_has?(metadata, key) when is_map(metadata) and is_atom(key) do
    Map.has_key?(metadata, key) or Map.has_key?(metadata, Atom.to_string(key))
  end

  @doc "Rows captured by the fake audit repo (oldest first), as `Nebu.Compliance.AuditLogEntry` structs."
  def audit_rows(bucket), do: bucket |> Agent.get(& &1) |> Enum.reverse()

  # ── GenServer holding a secret (crash-report formatting tests) ────────────

  defmodule Holder do
    @moduledoc false
    use GenServer

    def start(secret), do: GenServer.start(__MODULE__, secret)

    @impl true
    def init(secret), do: {:ok, %{secret: secret, list: [secret], tuple: {:wrapped, secret}}}

    @impl true
    def handle_call({:store, _other}, _from, _state), do: raise("holder call crash (synthetic)")
    def handle_call(:get, _from, state), do: {:reply, state, state}

    @impl true
    def handle_cast(:crash, _state), do: raise("holder cast crash (synthetic)")
    def handle_cast(:stop_with_state, state), do: {:stop, {:bad_state, state}, state}
  end

  # ── Real-DB helpers (integration tests only) ──────────────────────────────

  def ensure_repo! do
    if Process.whereis(Nebu.Repo) == nil do
      ExUnit.Assertions.flunk(
        "Nebu.Repo is not started - run with a live PostgreSQL (NEBU_DB_URL must be set), " <>
          "e.g. `make test-integration`"
      )
    end

    :ok
  end

  def sql!(sql, params \\ []), do: Ecto.Adapters.SQL.query!(Nebu.Repo, sql, params)

  defp to_maps(%{columns: cols, rows: rows}) do
    Enum.map(rows, fn row -> cols |> Enum.zip(row) |> Map.new(fn {k, v} -> {String.to_atom(k), v} end) end)
  end

  @doc "All version rows of `name`, ordered by version (maps with atom keys)."
  def versions(name) do
    sql!(
      """
      SELECT version, ciphertext, fingerprint, created_by, created_at, revoked_at, revoked_by, not_after
      FROM secret_versions WHERE name = $1 ORDER BY version
      """,
      [name]
    )
    |> to_maps()
  end

  def max_version(name) do
    %{rows: [[v]]} = sql!("SELECT COALESCE(MAX(version), 0) FROM secret_versions WHERE name = $1", [name])
    v
  end

  def active_version(name) do
    case sql!("SELECT active_version FROM secrets WHERE name = $1", [name]) do
      %{rows: [[v]]} -> v
      %{rows: []} -> :no_row
    end
  end

  def version_row(name, version), do: Enum.find(versions(name), &(&1.version == version))

  @doc "audit_log rows for `action` on target `name` (maps; `metadata` is the decoded JSON map)."
  def audit_db_rows(action, name) do
    sql!(
      """
      SELECT id, actor_user_id, action, target_type, target_id, metadata, outcome, error_detail
      FROM audit_log WHERE action = $1 AND target_id = $2 ORDER BY id
      """,
      [action, name]
    )
    |> to_maps()
  end

  @doc "Raw connection as the table owner role (nebu_migrate), same convention as the media tests."
  def owner_conn! do
    url =
      System.get_env("NEBU_DB_URL") ||
        raise "NEBU_DB_URL is not set - this test requires a live PostgreSQL connection"

    uri = URI.parse(url)

    {:ok, conn} =
      Postgrex.start_link(
        hostname: uri.host || "localhost",
        port: uri.port || 5432,
        database: String.trim_leading(uri.path || "", "/"),
        username: "nebu_migrate",
        password: "nebu_migrate_dev_pw"
      )

    conn
  end
end
