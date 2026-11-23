defmodule Nebu.Media.StorageConfig do
  @moduledoc """
  ETS-backed cache for the singleton `media_storage_config` table (story
  `media-security-admin-control/11a-storage-config-schema-secrets`).

  ## Purpose

  The S3/MinIO storage target comes from the boot-time `NEBU_MEDIA_STORAGE_*`/
  `NEBU_S3_REGION` env vars (`server/config/runtime.exs`) unless an admin saved
  an override for it. This module holds that admin-configurable override of the
  NON-secret target fields (endpoint, bucket, region, Use SSL, prefix template, archive bucket, IAM / STS endpoints).
  `Nebu.Media.Storage` resolves the effective target from here on every call
  (`request_target/0`), so a saved change needs no restart.

  ## Credentials live in `Nebu.Secrets` (story `media-storage-consumes-secrets`)

  The access key id and the secret access key are the registered secrets `media.storage.access_key_id` and
  `media.storage.secret_access_key` (ENV `SECRETS_VAL_MEDIA_STORAGE_ACCESS_KEY_ID[_FILE]` /
  `SECRETS_VAL_MEDIA_STORAGE_SECRET_ACCESS_KEY[_FILE]`, or a versioned database value set on `/admin/secrets`).
  This module never stores, encrypts, reads a file for or caches a credential: every operation resolves them with
  `Nebu.Secrets.fetch/1` and exposes the cleartext (`Nebu.Secrets.Secret.expose/1`) only where the ExAws overrides
  are built. The two credential columns of the row are deprecated (they were imported by
  `Nebu.Secrets.Migration.StorageCredentials`) and neither read nor written.

  ### Credentials stay bound to their target (AC9)

  "A signed request only ever goes out with credentials meant for its host":

    * a credential from a DATABASE version applies to the stored target only if its version was created at or after
      `media_storage_config.target_changed_at` (the time `upsert/2` last changed `endpoint` or Use SSL; `NULL`: never
      recorded, every version applies). Setting the credentials again after a target change binds them to the new one;
    * a credential from the ENVIRONMENT applies only to the environment's own target (`NEBU_MEDIA_STORAGE_ENDPOINT` /
      `NEBU_MEDIA_STORAGE_USE_SSL`, compared trimmed + ASCII-downcased): a row that points to another target never
      gets them;
    * Test Connection never sends the stored credentials to a candidate that is not the stored target.

  `target_changed_at` is written with the database clock `clock_timestamp()` (the wall clock at the moment the save
  statement holds the row lock), `secret_versions.created_at` is `now()` (the start of the writing transaction), both
  from the database's clock. `now()` would be wrong for the save: a save that starts before an import transaction, but
  waits for its row lock, would record a time EARLIER than the credential the import committed meanwhile, and that
  old-target credential would count as bound to the new target.

  Known residual (documented, not a defect, see ADR-033 section 7.3 and `docs/stories/secrets-module/follow-ups.md`): a
  DATABASE credential is bound to a RECORDED target change only. While the row has no endpoint (no admin save has ever
  moved the target, so `target_changed_at` stays `NULL`) the target is the environment's, and a credential set on
  `/admin/secrets` for it keeps applying after the operator changes `NEBU_MEDIA_STORAGE_ENDPOINT` / `_USE_SSL`. The
  environment is operator-controlled; the threat this binding closes is an admin acting through the UI. Treating such a
  version as unbound would break "seed via ENV, then manage in the portal". Also, the cache TTL (a missed `:pg`
  broadcast) can leave a node on the previous target for up to the TTL while its Secrets cache is already fresh.

  This module has no other file, key or secret input than `Nebu.Secrets`.

  This is a **separate** cache instance from `Nebu.Media.Config` (Story 9a) —
  its own ETS table (`:nebu_media_storage_config`), its own `:pg` group
  (`"nebu_media_storage_config"`), never shared, per the story's Summary:
  storage-target changes are rare/security-sensitive and must never couple to
  `media_config`'s hot-path invalidation group.

  ## Interface

  - `get/0` — the merged config map (DB row > env-var fallback > compiled
    default, per field). `access_key` / `secret_key` are always `nil`: no credential (not even a masked
    one) leaves this module in a config map; `credentials_status/0` is what the settings form shows.
  - `get_for_connection/0` — same merge, but `access_key`/`secret_key` are the
    `%Nebu.Secrets.Secret{}` handles of the pair `request_target/0` signs with (`nil` where that pair is unusable).
    No production caller (the operational path uses `request_target/0`); kept for tests and diagnostics. Not
    exposed to any LiveView/JSON-facing surface.
  - `credentials_status/0` — one map per credential for the settings form: source, version, set / unset and whether
    it is bound to the current target. Never a value.
  - `request_target/0` — the per-request `ExAws` overrides and the effective
    bucket / archive bucket for one operational S3 call of
    `Nebu.Media.Storage`: an error atom (no request) for a blank or invalid
    endpoint, missing / unreadable / unbound credentials or unreadable saved settings,
    never a fallback to the boot-time config.
    `archive_bucket/0` is the effective archive bucket alone;
    `key_prefix_template/0` the effective object key prefix template (both
    read no secret).
  - `stored_target?/2` — whether an endpoint and Use SSL are the stored
    (effective) target.
  - `describe_invalid_endpoint/1` — the admin-facing reason why an endpoint
    was refused (`{:error, :invalid_endpoint}` carries no detail).
  - `upsert/2` — `upsert(%{field => value, ...}, actor)`, a partial-update map.
    The ONLY write path to `media_storage_config`. Rejects an `endpoint` in
    `fields` the same way `test_connection/1` does (see below) BEFORE any DB
    write — fixed post-epic per Kassandra's epic-end security review finding
    M-3 (2026-07-20): previously `endpoint` was stored verbatim with no
    validation at all on this path. A map that contains `access_key` or `secret_key` is
    `{:error, :use_secrets_module}` (nothing written, nothing audited): credentials are managed on
    `/admin/secrets`. A save that changes `endpoint` or `use_ssl` versus the effective value records
    `target_changed_at`. Also `{:error, :storage_config_unavailable}` (the row being written cannot be read).
  - `persisted_target/0` — (story `11b-storage-ui-test-connection`) returns
    `{:ok, %{endpoint: ..., bucket: ...}}` when a `media_storage_config` row
    has ever been written, or `:fresh` when none has. This is the AC4
    orphan-risk-gate baseline for `Nebu.Admin.MediaSettingsController` —
    deliberately NOT `get/0`'s env-var/compiled-default-merged view, since a
    config that was never explicitly saved must never gate on the
    orphan-risk warning regardless of what the compiled/env-var default
    endpoint/bucket happens to be. Reads the same raw-row ingredient as
    `get/0`/`get_for_connection/0` (the `:media_storage_config_loader` seam,
    or a real `SELECT` when unset) — never touches `media_files`.
  - `test_connection/1` — (story `11b-storage-ui-test-connection`) accepts a
    candidate map (`%{endpoint:, bucket:, region:, use_ssl:}`; it carries no credentials), attaches the
    currently resolved credentials of the stored target internally (never returning them to the caller), and
    issues a single S3 `HEAD` against the candidate bucket root via the
    `:media_storage_test_connection_fun` test seam (falling back to a real
    `ExAws` call). Returns `:ok` or `{:error, reason}` — never persists. A candidate that is not the stored
    target gets `{:error, :target_credentials_required}` and no request. The credentials of the stored target
    that are missing / unreadable / unbound answer `:storage_credentials_missing` /
    `:storage_credentials_unreadable`, as `request_target/0` does.
    Rejects a candidate `endpoint` carrying an `http://`/`https://` scheme
    prefix (`{:error, :invalid_endpoint}`) BEFORE issuing any real request —
    this module's own env-var-fallback env reader and `runtime.exs`'s
    `NEBU_MEDIA_STORAGE_ENDPOINT` both use a bare `host[:port]` contract (no scheme),
    so a scheme-prefixed candidate is always a malformed/attacker-influenced
    value, not a legitimate configuration this module would ever itself
    produce. Beyond the scheme check, also resolves the host and rejects a
    private/loopback/link-local/CGNAT/cloud-metadata address via the SAME
    shared `Nebu.Media.SSRF.checked_target/1` guard `preview_url` and both
    webhook paths already use — fixed post-epic per Kassandra's epic-end
    security review finding M-2 (2026-07-20); previously only the scheme
    prefix was checked (forward-carried, under-scoped, from the 11a security
    review), leaving a blind admin-authenticated SSRF against internal
    infrastructure/cloud metadata endpoints.

    **Pinned target** (story `storage-test-pinned-target`, follow-up `do` part
    a): the target the SSRF check returned (`%{scheme, host, ip}`, the host
    resolved ONCE, every answer checked) is handed on to the request under
    `:pinned_target` in the candidate map, and the real `ExAws` request is made
    by `Nebu.Media.PinnedHttpClient`, which connects to that checked IP and
    keeps the ORIGINAL host name for the `Host` header (the SigV4 signature),
    the TLS SNI and the certificate hostname verification. There is no second
    DNS resolution between the check and the request (no DNS-rebinding window).
    `upsert/1` (save) performs no request, so there is nothing to pin there; the
    operational S3 calls of `Nebu.Media.Storage` (`request_target/0`) use the
    configured HTTP client and resolve the stored host per request, not pinned
    (a residual of the admin-trusted endpoint, see ADR-033 SO11 addendum).
    The same client also maps hackney 4.x's `HEAD` answer (a 3-tuple)
    that `ExAws.Request.Hackney` did not understand: the production test
    connection used to raise a `CaseClauseError` against any server.

  ## ETS table

  A named `:protected` set `:nebu_media_storage_config` with
  `read_concurrency: true`, owned by this GenServer — mirrors
  `Nebu.Media.Config` structurally but is its own dedicated instance. The cached value NEVER holds a
  credential, neither a cleartext nor a `%Nebu.Secrets.Secret{}`: only the raw DB row (non-secret columns) and the
  raw env-var map (non-secret target variables) are cached. The credentials are resolved through `Nebu.Secrets` on
  every operation — this ETS table is `:protected`, i.e. VM-globally readable by any process via `:ets.lookup/2`,
  so nothing secret may ever sit in it at rest.

  ## Cluster propagation + TTL fallback (AC7)

  The GenServer joins the `nebu_media_storage_config` `:pg` group on init.
  Every successful `upsert/1` re-reads the DB, updates the local ETS cache,
  and broadcasts `{:invalidate_media_storage_config}` to every OTHER `:pg`
  group member. A `Process.send_after(self(), :ttl_tick, 60_000)`
  self-message loop forces a re-read every 60 seconds regardless of broadcast
  receipt, so a node that misses an invalidation (network partition) cannot
  serve a stale endpoint indefinitely.

  ## Supervision

  Started unconditionally by `Nebu.Application` (via the dedicated
  `Nebu.Media.StorageConfig.Supervisor`, not gated behind any `:start_xxx`
  test flag) — mirrors `Nebu.Media.Config.Supervisor`'s placement exactly.
  AC7 requires changes to take effect cluster-wide without a restart, which
  requires this to be a genuinely supervised, always-running process: a
  crash must repopulate the ETS cache automatically.

  ## Read/write seams (ADR-018 / test isolation)

  - `Application.get_env(:nebu_http, :media_storage_config_source)` —
    0-arity fun. When set, `get/0` calls it directly (bypassing ETS/
    GenServer/DB/env-fallback entirely) and merges the returned map over the
    compiled defaults. Test-only fast path, mirrors `:media_config_source`.
  - `Application.get_env(:nebu_http, :media_storage_config_loader)` —
    0-arity fun returning the current persisted `media_storage_config` row as
    a STRING-keyed map (column names), or `nil` when no row has ever been
    written (a confirmed absence, which replaces the cached snapshot), or
    `{:error, term}` (or a raise) when the row could not be read: a failed
    read keeps the last good snapshot (a refresh) or, with none, makes
    `request_target/0` fail instead of using the environment target.
    Consulted by the GenServer's DB-refresh step AND directly by
    `get/0`/`get_for_connection/0` whenever the ETS table is not yet
    populated. Defaults to a real `SELECT ... FROM media_storage_config` when
    unset (a failed query or an unavailable Repo is an `{:error, _}`). The
    row carries `"target_changed_at"` (a `DateTime` or `nil`).
  - `Application.get_env(:nebu_http, :media_storage_config_writer)` — arity-2
    fun `fn columns, set_at -> :ok | {:error, term()} end`, where `columns`
    is a STRING-keyed map containing ONLY the columns that changed for this
    `upsert/1` call (plus `"target_changed_at"` for a changed target, a value only test seams use). The default
    writer IGNORES `"target_changed_at"`: it decides the target change itself, in SQL, against the stored row of the
    same statement, and writes `clock_timestamp()`. Defaults to a real
    `INSERT ... ON CONFLICT (id) DO UPDATE` with a partial `SET` clause when unset.
  - `Application.get_env(:nebu_http, :media_storage_env_reader)` — 0-arity
    fun returning a STRING-keyed map standing in for the `NEBU_MEDIA_STORAGE_*`/
    `NEBU_S3_REGION` target env vars `server/config/runtime.exs` already reads at
    boot (never a credential variable). Any absent/nil key means "not set", exactly like
    `System.get_env/1`'s own contract. Defaults to a real `System.get_env/1`
    read of each var when unset.

  Read/write is inline SQL per ADR-018 (no repository/service layer) — this
  module is the coherent single owner of the `media_storage_config`
  capability.
  """

  use GenServer
  require Logger

  alias Nebu.Compliance.AuditWriter
  alias Nebu.Media.SSRF
  alias Nebu.Secrets
  alias Nebu.Secrets.Secret

  @table :nebu_media_storage_config
  @pg_group "nebu_media_storage_config"
  @ttl_ms 60_000
  @audit_actor "system:media_storage_config"
  @audit_action "media_storage_config_updated"
  @audit_target_type "media_storage_config"
  @audit_target_id "1"

  # Story 11c: exact supported placeholder set for s3_key_prefix_template.
  # {media_id} is mandatory (AC2/AC6 — see validate_template/1); the other 4
  # are optional. No other placeholder (e.g. {room_id}) is ever recognized —
  # media_files has no room_id column (ADR-028/ADR-029) — do not add one here
  # without a new story explicitly updating this list and its validation.
  @placeholders ~w({media_id} {year} {month} {day} {server_name})

  # The two registered secrets (Nebu.Secrets.Registry) the operational path signs with.
  @access_key_secret "media.storage.access_key_id"
  @secret_key_secret "media.storage.secret_access_key"

  # config.exs-matching defaults (AC4's table). `access_key` / `secret_key` are always `nil` in get/0 and carry
  # `%Nebu.Secrets.Secret{}` handles only in get_for_connection/0.
  @defaults %{
    endpoint: "minio:9000",
    bucket: "nebu-media",
    region: "us-east-1",
    use_ssl: false,
    access_key: nil,
    secret_key: nil,
    s3_key_prefix_template: "{media_id}",
    archive_bucket: nil,
    # bugfix-upcloud-s3-iam-sts-endpoints (AC1) / bugfix-add-sts-iam-endpoints-
    # to-admin-ui (AC1): env-resolved full URLs (UpCloud IAM/STS endpoints).
    # Since the latter story, admin-settable via a media_storage_config
    # DB-override column (same DB > env > default precedence as every other
    # plain field) — still never masked (not secrets). See build_resolved/2
    # and default_env_reader/0 below. A non-nil write to either column is
    # validated by validate_iam_sts_fields/1 in upsert/1's `with` chain (F-1
    # fix, Kassandra security review, SEC Gate 1, 2026-10-08) — nil (unset)
    # and env/default-sourced values are never re-validated by this check.
    iam_endpoint: nil,
    sts_endpoint: nil
  }

  # ── Public API ──────────────────────────────────────────────────────────────

  @doc """
  Returns the merged config map (AC4/AC5). `access_key` / `secret_key` are always `nil`: no credential, not even a
  masked one, is part of this map (`credentials_status/0` reports whether they are set and bound).
  """
  @spec get() :: map()
  def get do
    case Application.get_env(:nebu_http, :media_storage_config_source) do
      fun when is_function(fun, 0) -> fun.() |> merge_over_defaults() |> without_credentials()
      _ -> plain_view()
    end
  end

  @doc """
  Returns the merged config map (AC4/AC5) with `access_key` / `secret_key` as the `%Nebu.Secrets.Secret{}` handles of
  the pair `request_target/0` signs with (`nil` for both where that pair is unusable: not set, unreadable or not bound
  to the stored target). The cleartext is only reachable through `Nebu.Secrets.Secret.expose/1`. It is NOT what the
  operational S3 calls use (`request_target/0` is; it also reports why a pair is unusable) and has no production
  caller. Never call this from a LiveView assign, a JSON response, or any other admin-facing surface.
  """
  @spec get_for_connection() :: map()
  def get_for_connection do
    resolved()
  end

  @doc """
  What `Nebu.Media.Storage` needs to address the object store for ONE operation, resolved now (DB > env > default for
  the target fields, `Nebu.Secrets` for the credentials): the per-request `ExAws` config overrides (host, scheme, port,
  region, credentials) plus the effective primary and archive bucket names.

  Never written into the global `:ex_aws` app env: the overrides travel with the request, so a changed saved
  target is in effect on the next call, on every node, and concurrent calls cannot see each other's values.
  Unlike the Test Connection overrides, these keep the configured `ExAws` HTTP client and retry policy.

  The credentials are `media.storage.access_key_id` / `media.storage.secret_access_key` from `Nebu.Secrets.fetch/1`,
  resolved on every call (nothing is cached here) and bound to the target they were meant for (see the moduledoc, AC9):
  environment credentials apply to the environment's own target only, a database version applies to the stored target
  only when it was created at or after the last recorded target change. A credential that is not set or is bound to
  another target is `:storage_credentials_missing`; one that cannot be read (secret file, store, decryption, no root
  secret) is `:storage_credentials_unreadable`. No fallback to the boot-time config, no other credential source.

  Errors, all without any credential or path in them (the caller must not send a request): `:storage_endpoint_blank`
  (no host: empty, whitespace only or just `:port`), `:storage_endpoint_invalid` (anything else that is not
  `host[:port]`), `:storage_credentials_missing`, `:storage_credentials_unreadable` and `:storage_config_unavailable`
  (the saved settings cannot be read and no earlier snapshot exists). Never raises.
  """
  @spec request_target() ::
          {:ok, %{overrides: keyword(), bucket: String.t(), archive_bucket: String.t()}}
          | {:error,
             :storage_endpoint_blank
             | :storage_endpoint_invalid
             | :storage_credentials_missing
             | :storage_credentials_unreadable
             | :storage_config_unavailable}
  def request_target do
    with {:ok, {row, env}} <- read_snapshot(),
         cfg = plain_fields(row, env),
         {:ok, host, port} <- parse_endpoint(cfg.endpoint, cfg.use_ssl),
         {:ok, credentials} <- operation_credentials(row, env) do
      cfg = Map.merge(cfg, credentials)
      {:ok, %{overrides: connection_overrides(host, port, cfg), bucket: cfg.bucket, archive_bucket: archive_bucket(cfg)}}
    end
  end

  @doc """
  The status of both storage credentials for the settings form: a list of
  `%{name, source, version, state, bound, reason}` (never a value, a fingerprint or a path).

    * `source` — `:env | :db | :unset` (what `Nebu.Secrets.status/1` reports);
    * `version` — the active database version, `nil` for ENV / unset;
    * `state` — `:set | :unset | :unreadable` (an ENV `_FILE` that cannot be read is `:unreadable`; an ENV value on an
      installation without a root secret is `:set`: it needs no keyring and `Nebu.Secrets.fetch/1` resolves it);
    * `bound` — whether the credential applies to the CURRENT target (AC9): `true | false`, `nil` when it is not set;
    * `reason` — why it does not: `:target_changed` (a database version older than the last target change: set the
      credentials again for the new target) or `:other_target` (an environment credential, but the stored target is
      not the environment's own); `nil` otherwise.

  Never raises.
  """
  @spec credentials_status() :: [
          %{
            name: String.t(),
            source: :env | :db | :unset,
            version: pos_integer() | nil,
            state: :set | :unset | :unreadable,
            bound: boolean() | nil,
            reason: :target_changed | :other_target | nil
          }
        ]
  def credentials_status do
    {row, env} = row_and_env()
    Enum.map([@access_key_secret, @secret_key_secret], &credential_status(&1, row, env))
  end

  defp credential_status(name, row, env) do
    status = Secrets.status(name)
    {bound, reason} = binding(status, row, env)

    state =
      case status do
        %{source: :unset} -> :unset
        # An ENV credential without a fingerprint is either unreadable (a `_FILE` that cannot be read) or readable
        # on an installation without a keyring (no fingerprint can be computed): only `Secrets.fetch/1` tells them apart.
        %{source: :env, fingerprint: nil} -> if match?({:ok, _}, Secrets.fetch(name)), do: :set, else: :unreadable
        _ -> :set
      end

    %{name: name, source: status.source, version: status.version, state: state, bound: bound, reason: reason}
  rescue
    _ -> %{name: name, source: :unset, version: nil, state: :unreadable, bound: nil, reason: nil}
  end

  # `{bound, reason}` of a credential as `Nebu.Secrets.status/1` describes it (see `credentials_status/0`).
  defp binding(%{source: :unset}, _row, _env), do: {nil, nil}

  defp binding(%{source: :env}, row, env), do: if(env_target?(row, env), do: {true, nil}, else: {false, :other_target})

  defp binding(%{source: :db} = status, row, _env) do
    if db_version_bound?(Map.get(status, :created_at), row), do: {true, nil}, else: {false, :target_changed}
  end

  # A database version applies to the stored target only if it was created at or after the last recorded target
  # change; no recorded change (NULL / absent column) binds every version.
  defp db_version_bound?(created_at, row) do
    case row_get(row, "target_changed_at") do
      %DateTime{} = changed_at -> match?(%DateTime{}, created_at) and DateTime.compare(created_at, changed_at) != :lt
      _ -> true
    end
  end

  @doc """
  Whether `endpoint` and `use_ssl` are the stored (effective) target, compared the way Test Connection does: trimmed,
  ASCII-downcased endpoint, `use_ssl == true`. The settings form uses it to word the Test Connection answer when the
  stored keys of THAT target are unusable.
  """
  @spec stored_target?(String.t() | nil, boolean() | nil) :: boolean()
  def stored_target?(endpoint, use_ssl) do
    {row, env} = row_and_env()
    same_target?(%{endpoint: endpoint, use_ssl: use_ssl}, plain_fields(row, env))
  end

  @doc """
  The effective archive bucket name: the saved one, else `:nebu_http, :media_archive_bucket`
  (`NEBU_MEDIA_STORAGE_ARCHIVE_BUCKET`, set by `runtime.exs`), else `"nebu-media-archive"`. Needs no usable endpoint and
  never touches a credential or a secret file.
  """
  @spec archive_bucket() :: String.t()
  def archive_bucket do
    {row, env} = row_and_env()
    archive_bucket(plain_fields(row, env))
  end

  @doc """
  The effective object key prefix template (`s3_key_prefix_template`, see `compute_key/2`). Reads no secret (no
  decryption, no secret file), so a missing key file cannot break an upload before it reaches storage; honours the
  `:media_storage_config_source` seam like `get/0`.
  """
  @spec key_prefix_template() :: String.t()
  def key_prefix_template do
    case Application.get_env(:nebu_http, :media_storage_config_source) do
      fun when is_function(fun, 0) ->
        fun.() |> merge_over_defaults() |> Map.fetch!(:s3_key_prefix_template)

      _ ->
        {row, env} = row_and_env()
        plain_fields(row, env).s3_key_prefix_template
    end
  end

  defp archive_bucket(%{archive_bucket: bucket}) when is_binary(bucket) and bucket != "", do: bucket
  defp archive_bucket(_cfg), do: Application.get_env(:nebu_http, :media_archive_bucket, "nebu-media-archive")

  # The credentials of ONE operational request: `{:ok, %{access_key: %Secret{}, secret_key: %Secret{}}}` or
  # `{:error, :storage_credentials_missing | :storage_credentials_unreadable}`. Both come from `Nebu.Secrets` and both must
  # be bound to the stored target (AC9); a credential that cannot be read wins over one that is merely missing, as the
  # operator has to fix a different thing. Logs nothing here (the Secrets stores log the variable names only).
  defp operation_credentials(row, env) do
    case {credential(@access_key_secret, row, env), credential(@secret_key_secret, row, env)} do
      {{:ok, access_key}, {:ok, secret_key}} -> {:ok, %{access_key: access_key, secret_key: secret_key}}
      {:unreadable, _} -> {:error, :storage_credentials_unreadable}
      {_, :unreadable} -> {:error, :storage_credentials_unreadable}
      _ -> {:error, :storage_credentials_missing}
    end
  end

  # `{:ok, %Secret{}}`, `:missing` (not set, or bound to another target) or `:unreadable` (the Secrets store, a secret file or
  # the decryption failed, or no root secret is configured: `Nebu.Secrets.fetch/1` raises before any I/O then).
  defp credential(name, row, env) do
    case Secrets.fetch(name) do
      {:ok, secret} -> if bound?(name, row, env), do: {:ok, secret}, else: :missing
      {:error, :not_set} -> :missing
      {:error, _reason} -> :unreadable
    end
  rescue
    _ -> :unreadable
  catch
    :exit, _ -> :unreadable
  end

  defp bound?(name, row, env) do
    {bound, _reason} = binding(Secrets.status(name), row, env)
    bound == true
  end

  # The environment's credentials are meant for the environment's own target: they apply when the effective endpoint and
  # Use SSL (`plain_fields/2` merges the row over the environment, so a row without an endpoint inherits the environment's)
  # are exactly the environment's. A row without an endpoint but with another Use SSL is another target (http vs https to
  # the same host), so it never gets them. A later change of the environment's endpoint ends the match again.
  defp env_target?(row, env) do
    same_target?(plain_fields(row, env), plain_fields(nil, env))
  end

  @doc """
  The ONLY write path to `media_storage_config` (AC6). `fields` is a
  partial-update map — only the keys present are written; omitted fields are
  left untouched (AC5/AT6). Credentials are not accepted: a map that contains
  `access_key` or `secret_key` (any value) is `{:error, :use_secrets_module}`, nothing written or audited
  (they are the secrets `media.storage.*` of `Nebu.Secrets`, managed on `/admin/secrets`, which audits their
  changes). A save that changes `endpoint` or `use_ssl` versus the effective value also writes
  `target_changed_at` in the same statement, which unbinds the database credentials created before
  it (see the moduledoc). The default writer decides that change in SQL against the stored row (a `CASE` inside the
  `INSERT ... ON CONFLICT DO UPDATE`, value `clock_timestamp()`); the fresh read of the row here only gates
  `{:error, :storage_config_unavailable}` (it cannot be read) and feeds the audit `changed_fields`, and a test writer
  seam receives its result as `"target_changed_at"`. An `endpoint` the operational parser rejects is `{:error, :invalid_endpoint}`. On
  success, writes a `media_storage_config_updated` audit-log entry with
  `changed_fields` naming ONLY the fields whose submitted value differs from the
  row as it was before the write (every submitted field when there was no row) — never their values (AC9) — then
  unconditionally refreshes this node's cache (and broadcasts
  the invalidation to `:pg` peers) before returning `:ok`.

  Also rejects a non-`nil` `iam_endpoint`/`sts_endpoint` in `fields` that is
  not a full `https://` URL passing `Nebu.Media.SSRF.checked_target/1` (F-1
  fix, Kassandra security review, SEC Gate 1, 2026-10-08) — see
  `validate_iam_sts_fields/1` below. `nil` (the explicit "clear this
  override" value) is always accepted unvalidated.
  """
  @spec upsert(map(), String.t()) :: :ok | {:error, term()}
  def upsert(fields, actor \\ @audit_actor) when is_map(fields) do
    with :ok <- reject_credentials(fields),
         :ok <- validate_template_field(fields),
         :ok <- validate_endpoint_field(fields),
         :ok <- validate_iam_sts_fields(fields),
         # the audit names what differs from the row as it was before this write; the same read decides the target change
         row_before = load_row(),
         {:ok, target_changed?} <- target_changed(fields, row_before) do
      columns = fields |> build_columns() |> put_target_changed_at(target_changed?)
      writer = Application.get_env(:nebu_http, :media_storage_config_writer, &default_writer/2)
      set_at = System.system_time(:millisecond)

      case writer.(columns, set_at) do
        :ok ->
          write_audit(actor, changed_fields(fields, row_before))
          refresh_cache()
          :ok

        {:error, _reason} = err ->
          err
      end
    end
  end

  # AC3: credentials are managed by the Secrets module. Checked first: nothing else is validated, written or logged.
  defp reject_credentials(fields) do
    if Map.has_key?(fields, :access_key) or Map.has_key?(fields, :secret_key), do: {:error, :use_secrets_module}, else: :ok
  end

  # AC9.1: whether this save moves `endpoint` or `use_ssl` away from the EFFECTIVE value (the row being written, else the
  # environment's, else the default), compared the way Test Connection does (`same_target?/2`). The base is a fresh, strict
  # read of the row, never the cached snapshot (a stale cache must neither miss a change nor invent one). A row that cannot be
  # read fails a save that touches the target: it cannot be decided whether the credentials would stay with another target.
  defp target_changed(fields, row_before) do
    if Map.has_key?(fields, :endpoint) or Map.has_key?(fields, :use_ssl) do
      case row_before do
        {:ok, row} ->
          effective = plain_fields(row, safe_env())
          candidate = %{endpoint: Map.get(fields, :endpoint, effective.endpoint), use_ssl: Map.get(fields, :use_ssl, effective.use_ssl)}
          {:ok, not same_target?(candidate, effective)}

        {:error, :storage_config_unavailable} = unavailable ->
          unavailable
      end
    else
      {:ok, false}
    end
  end

  defp put_target_changed_at(columns, true), do: Map.put(columns, "target_changed_at", DateTime.utc_now())
  defp put_target_changed_at(columns, false), do: columns

  # Story 11c AC5: validate s3_key_prefix_template BEFORE any DB write,
  # whenever `fields` contains that key. Absent key => nothing to validate,
  # every other field is untouched by this check (partial-update semantics).
  defp validate_template_field(%{s3_key_prefix_template: template}), do: validate_template(template)
  defp validate_template_field(_fields), do: :ok

  # M-3 fix (epic security review, 2026-07-20): validate `endpoint` BEFORE any
  # DB write, whenever `fields` contains that key — same partial-update-aware
  # gating as `validate_template_field/1` above. Prior to this fix, `upsert/1`
  # stored `endpoint` verbatim with NO validation at all (the scheme-only
  # guard ran only inside `test_connection/1`), so a private-host or
  # scheme-prefixed endpoint could be persisted directly — skipping
  # test-connection entirely — and later used by `Nebu.Media.Storage` for
  # real object-store traffic. Reuses `validate_candidate_endpoint/1` (the
  # SAME function `test_connection/1` calls, see its own doc below) so both
  # the test-connection and the persist path enforce an identical contract.
  #
  # The save path performs no request (storage-test-pinned-target D4), so the checked target returned by
  # `validate_candidate_endpoint/1` is not kept here: there is no second resolution to pin.
  defp validate_endpoint_field(%{endpoint: endpoint}) do
    with {:ok, _target} <- validate_candidate_endpoint(endpoint), do: :ok
  end

  defp validate_endpoint_field(_fields), do: :ok

  # F-1 fix (Kassandra security review, SEC Gate 1, 2026-10-08): validates
  # iam_endpoint/sts_endpoint BEFORE any DB write, whenever `fields` contains
  # either key — same partial-update-aware gating as validate_template_field/1
  # and validate_endpoint_field/1 above. Guards the persist path regardless of
  # caller (not just Nebu.Admin.MediaSettingsController's own controller-level
  # mirror of this check, `validate_changes_iam_sts/1`), closing the gap the
  # security review flagged: these two columns were the only admin-writable,
  # DB-persisted, URL-shaped fields on this table with no scheme assertion and
  # no SSRF guard — unlike `endpoint` (validate_endpoint_field/1 above) and
  # `webhook_url` (Nebu.Media.WebhookDelivery), both of which already route
  # through Nebu.Media.SSRF.checked_target/1 at persist/send time. Prior to
  # this fix, the only thing that made this acceptable at LOW was "no DB write
  # path exists at all" — a guarantee the bugfix-add-sts-iam-endpoints-to-
  # admin-ui story itself removed by adding column_for/2 clauses for both
  # keys.
  #
  # A `nil` value is ALWAYS accepted unvalidated — see
  # Nebu.Admin.MediaSettingsController.put_env_backed_field/5's rule 2: `nil`
  # is the explicit "clear this override, go back to env-controlled" value,
  # not a candidate endpoint to validate. A key absent from `fields` entirely
  # is likewise untouched (partial-update semantics, same as
  # validate_endpoint_field/1). Only a non-nil value gets the `https://` +
  # `SSRF.checked_target/1` check — unlike validate_candidate_endpoint/1 above
  # (endpoint's own guard), no synthetic scheme prefix needs to be prepended
  # here: iam_endpoint/sts_endpoint are already full URLs (UpCloud's own
  # iam_url/sts_url shape), so `SSRF.checked_target/1` is called directly.
  defp validate_iam_sts_fields(fields) do
    with :ok <- validate_iam_sts_field(:iam_endpoint, fields),
         :ok <- validate_iam_sts_field(:sts_endpoint, fields) do
      :ok
    end
  end

  defp validate_iam_sts_field(key, fields) do
    case Map.fetch(fields, key) do
      :error -> :ok
      {:ok, nil} -> :ok
      {:ok, value} when is_binary(value) -> validate_iam_sts_url(value)
      {:ok, _other} -> {:error, :invalid_iam_sts_endpoint}
    end
  end

  defp validate_iam_sts_url(value) do
    cond do
      not String.starts_with?(String.downcase(value), "https://") ->
        {:error, :invalid_iam_sts_endpoint}

      # before the SSRF check and before any log line: nothing of such a URL (a password may hold `/`, `?` or `#`, so even `URI.parse(value).host`
      # can be a piece of the credential) is logged or echoed
      iam_sts_user_info?(value) ->
        Logger.warning("Nebu.Media.StorageConfig: IAM/STS endpoint rejected: the URL carries user info (the URL is not logged)")
        {:error, :invalid_iam_sts_endpoint}

      true ->
        case SSRF.checked_target(value, allow_private: SSRF.allow_private_storage?()) do
          {:ok, _target} ->
            :ok

          {:error, reason} ->
            Logger.warning("Nebu.Media.StorageConfig: IAM/STS endpoint host #{inspect(URI.parse(value).host)} rejected: " <> SSRF.describe_error(reason))

            {:error, :invalid_iam_sts_endpoint}
        end
    end
  end

  @doc """
  Whether an IAM / STS endpoint URL carries user info (`https://user:password@host`). Any `@` counts: a password with `/`, `?` or `#` moves the `@` out of what
  `URI.parse/1` reads as the authority, so the parsed `userinfo` alone is not enough. A host URL has no legitimate `@`. Used by this module and by the
  admin form's own mirror of the check (`Nebu.Admin.MediaSettingsController`), so that both layers agree.
  """
  @spec iam_sts_user_info?(String.t()) :: boolean()
  def iam_sts_user_info?(url) when is_binary(url), do: String.contains?(url, "@") or URI.parse(url).userinfo != nil

  @doc "The `:pg` group used for cross-node cache invalidation (ADR-020)."
  @spec pg_group() :: String.t()
  def pg_group, do: @pg_group

  @doc """
  AC4 orphan-risk-gate baseline (story `11b-storage-ui-test-connection`).
  Returns `{:ok, %{endpoint: ..., bucket: ...}}` when a `media_storage_config`
  row has ever been written, or `:fresh` when none has. See moduledoc.
  """
  @spec persisted_target() :: {:ok, %{endpoint: String.t() | nil, bucket: String.t() | nil}} | :fresh
  def persisted_target do
    case safe_load() do
      nil -> :fresh
      row -> {:ok, %{endpoint: Map.get(row, "endpoint"), bucket: Map.get(row, "bucket")}}
    end
  end

  @doc """
  N2-MINOR-1 fix (`bugfix-add-sts-iam-endpoints-to-admin-ui`, finding raised
  in code-review cycle 2, fixed in dev-story cycle 3): returns the RAW,
  DB-ONLY `iam_endpoint`/`sts_endpoint` values —
  `nil` for a field whenever no `media_storage_config` row has ever been
  written, OR a row exists but that specific column was never overridden.
  Deliberately NOT `get/0`'s/`build_resolved/2`'s DB>env>default MERGED
  view — this is the same distinction `persisted_target/0` above already
  draws for `endpoint`/`bucket` (the AC4 orphan-risk-gate baseline),
  extended to these two columns.

  This is the baseline `Nebu.Admin.MediaSettingsController.put_env_backed_field/5`
  needs to tell "a DB override genuinely exists for this field" apart from
  "the resolved value merely happens to be non-blank because an env var is
  set" — without it, blanking an env-sourced (no DB override) field cannot
  be distinguished from blanking a genuine DB override, so the former was
  incorrectly written as a redundant `SET ... = NULL` (there being nothing
  to actually clear) plus a false audit `changed_fields` entry, forever
  non-convergent. Reads the same raw-row ingredient as `persisted_target/0`/
  `get/0` (the `:media_storage_config_loader` seam, or a real `SELECT` when
  unset) — never touches `media_files`.
  """
  @spec persisted_iam_sts() :: %{iam_endpoint: String.t() | nil, sts_endpoint: String.t() | nil}
  def persisted_iam_sts do
    case safe_load() do
      nil -> %{iam_endpoint: nil, sts_endpoint: nil}
      row -> %{iam_endpoint: Map.get(row, "iam_endpoint"), sts_endpoint: Map.get(row, "sts_endpoint")}
    end
  end

  @doc """
  Tests connectivity against the SUBMITTED, not-yet-saved candidate
  configuration (story `11b-storage-ui-test-connection`, AC3). Never
  persists, never reaches the write path. See moduledoc for the seam and the
  SSRF/transport-downgrade endpoint guard.

  The candidate carries no credentials (any `:access_key` / `:secret_key` key in it is dropped). The credentials of
  the STORED target are attached internally as `%Nebu.Secrets.Secret{}` handles and only if the candidate is the stored
  target (AC9.4): any other endpoint / Use SSL is `{:error, :target_credentials_required}` and no request is made. The
  stored target's own credentials that are missing, unreadable or not bound to it answer
  `:storage_credentials_missing` / `:storage_credentials_unreadable` (as `request_target/0`), also without a request.
  """
  @spec test_connection(map()) :: :ok | {:error, term()}
  def test_connection(candidate) when is_map(candidate) do
    with {:ok, target} <- validate_candidate_endpoint(Map.get(candidate, :endpoint)),
         {:ok, resolved} <- attach_stored_credentials(candidate) do
      fun = Application.get_env(:nebu_http, :media_storage_test_connection_fun, &default_test_connection/1)
      # D1 (storage-test-pinned-target): the checked target travels with the candidate to the request.
      # The target's scheme is the SSRF check's synthetic `http` (the contract is a bare `host[:port]`): carry the real transport.
      scheme = if Map.get(resolved, :use_ssl) == true, do: "https", else: "http"
      fun.(Map.put(resolved, :pinned_target, %{target | scheme: scheme}))
    end
  end

  @doc """
  Story `11c-s3-key-prefix-template` AC5: validates a candidate
  `s3_key_prefix_template` string BEFORE it is ever persisted. Called from
  `upsert/1` whenever `fields` contains `:s3_key_prefix_template` — this is
  the ONLY place this validation runs; `compute_key/2` deliberately does NOT
  re-validate (see its own @doc and the story's Dev Agent Guardrails).

  Rejects (all as `{:error, :invalid_key_prefix_template}`):

    * unbalanced/unparseable brace syntax (a `{` or `}` not part of a
      complete, non-nested `{...}` span);
    * any `{...}` token that is not exactly one of the 5 recognized
      placeholders (`@placeholders`) — e.g. `{room_id}`, `{yeat}` (typo);
    * a template missing the mandatory `{media_id}` placeholder (AC2/AC6 —
      this is what makes generated keys collision-resistant by construction);
    * a template that would produce a path-escaping key: a literal `".."`,
      a leading `"/"`, or a literal `"//"` in the literal (non-placeholder)
      skeleton of the template.

  Accepts `:ok` for the Story 11a default `"{media_id}"` and any template
  built from a subset of the 5 placeholders plus arbitrary non-escaping
  literal separators.
  """
  @spec validate_template(String.t()) :: :ok | {:error, :invalid_key_prefix_template}
  def validate_template(template) when is_binary(template) do
    with :ok <- check_balanced_braces(template),
         tokens = Regex.scan(~r/\{[^{}]*\}/, template) |> Enum.map(&hd/1),
         :ok <- check_known_placeholders(tokens),
         :ok <- check_media_id_present(template),
         :ok <- check_no_path_escape(template) do
      :ok
    end
  end

  def validate_template(_not_a_string), do: {:error, :invalid_key_prefix_template}

  @doc """
  Story `11c-s3-key-prefix-template` AC2/AC3: interpolates `template` into an
  actual S3 object key. Called from **exactly one** call site — the upload
  path of `Nebu.Media` (`lib/nebu/media.ex`), immediately before
  `Storage.put/2`.

  `attrs` is `%{media_id:, server_name:, uploaded_at: %DateTime{}}`.
  `{year}`/`{month}`/`{day}` are the UTC calendar date of `uploaded_at`
  (`Calendar.strftime/2`, zero-padded for month/day).

  Deliberately does **not** re-validate `template` — AC5's whole point is
  that an invalid template never reaches `media_storage_config` in the first
  place (`validate_template/1` runs once, at `upsert/1` time). Adding a
  second, possibly-diverging validation branch here is explicitly
  disallowed by the story's Dev Agent Guardrails.
  """
  @spec compute_key(String.t(), map()) :: String.t()
  def compute_key(template, %{media_id: media_id, server_name: server_name, uploaded_at: %DateTime{} = dt}) do
    template
    |> String.replace("{media_id}", media_id)
    |> String.replace("{server_name}", server_name)
    |> String.replace("{year}", Calendar.strftime(dt, "%Y"))
    |> String.replace("{month}", Calendar.strftime(dt, "%m"))
    |> String.replace("{day}", Calendar.strftime(dt, "%d"))
  end

  # ── validate_template/1 internals ────────────────────────────────────────

  # No placeholder ever nests, so a correct brace-balance check is simply:
  # every '{' must be closed by the very next '}' before another '{'
  # appears, and vice versa — i.e. depth never exceeds 1 and returns to 0
  # at the end.
  defp check_balanced_braces(template) do
    template
    |> String.to_charlist()
    |> Enum.reduce_while(0, fn
      ?{, 0 -> {:cont, 1}
      ?{, 1 -> {:halt, :unbalanced}
      ?}, 1 -> {:cont, 0}
      ?}, 0 -> {:halt, :unbalanced}
      _other, depth -> {:cont, depth}
    end)
    |> case do
      0 -> :ok
      _ -> {:error, :invalid_key_prefix_template}
    end
  end

  defp check_known_placeholders(tokens) do
    if Enum.all?(tokens, &(&1 in @placeholders)) do
      :ok
    else
      {:error, :invalid_key_prefix_template}
    end
  end

  defp check_media_id_present(template) do
    if String.contains?(template, "{media_id}") do
      :ok
    else
      {:error, :invalid_key_prefix_template}
    end
  end

  # Splits the raw template on every recognized placeholder span, yielding
  # only the LITERAL text that surrounds/separates placeholders (the
  # placeholder tokens themselves disappear from the split — they are never
  # part of any segment). Each literal segment is then checked in ISOLATION.
  #
  # This is deliberately NOT "strip placeholders then concatenate": doing
  # that collapses the `/` separators that legitimately sit *between*
  # adjacent placeholders (e.g. "{year}/{month}/{day}/{server_name}/{media_id}")
  # into false double/triple-slashes, rejecting every valid hierarchical
  # template. Checking each segment on its own avoids that: a `/` at the end
  # of one segment and a `/` at the start of the next segment are two
  # DIFFERENT segments (separated by a placeholder that was never part of
  # either), so they never combine into a literal "//" — only a genuine `//`
  # written directly in the template's literal text (with no placeholder
  # between the two slashes) ever lands inside a single segment.
  #
  # Run AFTER check_known_placeholders/1, so only genuine, recognized
  # placeholder tokens are ever split out.
  defp check_no_path_escape(template) do
    segments = Regex.split(~r/\{[^{}]*\}/, template)

    leading_slash? =
      case segments do
        [first | _] -> String.starts_with?(first, "/")
        [] -> false
      end

    has_dotdot? = Enum.any?(segments, &String.contains?(&1, ".."))
    has_double_slash? = Enum.any?(segments, &String.contains?(&1, "//"))

    if leading_slash? or has_dotdot? or has_double_slash? do
      {:error, :invalid_key_prefix_template}
    else
      :ok
    end
  end

  # ── GenServer ────────────────────────────────────────────────────────────────

  @doc """
  Ensures a running, SUPERVISED instance is registered under `__MODULE__` and
  returns its pid.

  `Nebu.Media.StorageConfig.Supervisor` starts its child via
  `raw_start_link/1` directly (see that module's `init/1`) — never via this
  function, to avoid calling back into the very supervisor that is still in
  the middle of starting it. Every OTHER caller (e.g. a test's own
  `ensure_started/0` helper) goes through here: if the supervised child is
  currently stopped (its `:transient` restart type does not auto-restart a
  NORMAL exit), `Supervisor.restart_child/2` brings it back up SYNCHRONOUSLY
  as a genuine child of that supervisor before returning — never a bare,
  unsupervised process sharing the registered name. Falls back to a raw,
  unsupervised start only if the dedicated supervisor itself is not running.
  """
  @spec start_link(keyword()) :: {:ok, pid()} | {:error, term()}
  def start_link(opts \\ []) do
    case Supervisor.restart_child(Nebu.Media.StorageConfig.Supervisor, __MODULE__) do
      {:ok, pid} -> {:ok, pid}
      {:ok, pid, _info} -> {:ok, pid}
      {:error, :running} -> {:error, {:already_started, Process.whereis(__MODULE__)}}
      {:error, :restarting} -> {:error, :restarting}
      {:error, _reason} -> raw_start_link(opts)
    end
  catch
    :exit, _ -> raw_start_link(opts)
  end

  @doc false
  @spec raw_start_link(keyword()) :: {:ok, pid()} | {:error, term()}
  def raw_start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @impl GenServer
  def init(_opts) do
    ensure_pg()
    :pg.join(@pg_group, self())
    ensure_table()
    do_refresh()
    schedule_ttl_tick()
    {:ok, %{}}
  end

  @impl GenServer
  def handle_call(:refresh, _from, state) do
    do_refresh()
    broadcast()
    {:reply, :ok, state}
  end

  # A peer node broadcast an invalidation (or our own upsert/1 triggered one
  # via handle_call(:refresh, ...) above already re-read locally on THIS
  # node) — re-read locally.
  @impl GenServer
  def handle_info({:invalidate_media_storage_config}, state) do
    do_refresh()
    {:noreply, state}
  end

  # AC7 TTL fallback: force a re-read every @ttl_ms regardless of whether a
  # :pg broadcast was received, so a partitioned/missed-broadcast node cannot
  # serve a stale endpoint/credential indefinitely.
  @impl GenServer
  def handle_info(:ttl_tick, state) do
    do_refresh()
    schedule_ttl_tick()
    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  # Robustness fix (story 11b-storage-ui-test-connection): `upsert/2`'s
  # write already succeeded via `writer.()` by the time this runs — a
  # missing/stopped singleton (e.g. a NORMAL `GenServer.stop/1` exit, which
  # this process's `:transient` restart strategy does not auto-restart, per
  # `start_link/0`'s own moduledoc) must never turn an already-successful DB
  # write into a crashed request just because the cache-refresh step had no
  # process to call. Reuses `start_link/0`'s own sanctioned
  # `Supervisor.restart_child/2`-then-raw-start fallback (the same path this
  # module's moduledoc already documents for "a test's own ensure_started/0
  # helper") to bring the singleton back before refreshing it.
  defp refresh_cache do
    case Process.whereis(__MODULE__) do
      nil ->
        case start_link() do
          {:ok, pid} -> GenServer.call(pid, :refresh)
          {:error, {:already_started, pid}} when is_pid(pid) -> GenServer.call(pid, :refresh)
          _ -> :ok
        end

      pid ->
        GenServer.call(pid, :refresh)
    end
  catch
    :exit, _ -> :ok
  end

  # ── Write path internals ─────────────────────────────────────────────────

  # Only the columns present in `fields` are included — this is what makes
  # upsert/1's DB write a genuine partial UPDATE (AT6). Credentials never get here (`reject_credentials/1`).
  defp build_columns(fields) do
    Enum.reduce(fields, %{}, fn {key, value}, acc ->
      case column_for(key, value) do
        {column, encoded} -> Map.put(acc, column, encoded)
        nil -> acc
      end
    end)
  end

  defp column_for(:endpoint, value), do: {"endpoint", value}
  defp column_for(:bucket, value), do: {"bucket", value}
  defp column_for(:region, value), do: {"region", value}
  defp column_for(:use_ssl, value), do: {"use_ssl", value}
  defp column_for(:s3_key_prefix_template, value), do: {"s3_key_prefix_template", value}
  defp column_for(:archive_bucket, value), do: {"archive_bucket", value}
  # bugfix-add-sts-iam-endpoints-to-admin-ui (AC1): DB-override columns added
  # by migration 000037 — same plain pass-through shape as every other
  # non-secret field above.
  defp column_for(:iam_endpoint, value), do: {"iam_endpoint", value}
  defp column_for(:sts_endpoint, value), do: {"sts_endpoint", value}
  defp column_for(_unknown_key, _value), do: nil

  # The plain fields of `fields` (atom key => column name) that can be compared with the row before the write.
  @plain_columns %{
    endpoint: "endpoint",
    use_ssl: "use_ssl",
    bucket: "bucket",
    region: "region",
    s3_key_prefix_template: "s3_key_prefix_template",
    archive_bucket: "archive_bucket",
    iam_endpoint: "iam_endpoint",
    sts_endpoint: "sts_endpoint"
  }

  # The field names (atoms, no values) whose submitted value differs from the row as it was read before the write. No
  # row, or a row that could not be read: every submitted field.
  defp changed_fields(fields, {:ok, row}) when is_map(row) do
    fields
    |> Enum.filter(fn {key, value} ->
      case Map.fetch(@plain_columns, key) do
        {:ok, column} -> Map.get(row, column) != value
        :error -> true
      end
    end)
    |> Enum.map(&elem(&1, 0))
  end

  defp changed_fields(fields, _no_row), do: Map.keys(fields)

  # AC9: metadata records ONLY which field names changed, never their values
  # (secret or not): `changed_fields/2` hands over atoms only, no value, secret
  # or plain, ever reaches this function (write_audit/2 itself never
  # touches `columns`/ciphertext/plaintext at all).
  defp write_audit(actor, changed) do
    case AuditWriter.log(
           actor,
           @audit_action,
           @audit_target_type,
           @audit_target_id,
           %{changed_fields: changed},
           "success"
         ) do
      :ok ->
        :ok

      {:error, audit_reason} ->
        Logger.error(
          "Nebu.Media.StorageConfig: media_storage_config_updated audit write failed " <>
            "after successful config write actor=#{inspect(actor)} " <>
            "reason=#{inspect(audit_reason)}"
        )
    end
  end

  # ── Read path internals ─────────────────────────────────────────────────

  # The only place the credentials are attached to a config map (`build_resolved/2`): `get_for_connection/0` (and, with
  # the credentials dropped again, `get/0`) go through this function, so a credential is resolved ON DEMAND on every read,
  # never while building/refreshing the ETS-cached catalog (see `row_and_env/0`/`do_refresh/0` below).
  defp resolved do
    {row, env} = row_and_env()
    build_resolved(row, env)
  end

  # `get/0`: the target fields only, resolves no secret at all (so it logs nothing, reads no secret file).
  defp plain_view do
    {row, env} = row_and_env()
    row |> plain_fields(env) |> without_credentials()
  end

  # Returns the RAW ingredients: the DB row (non-secret columns) and the raw target env-var map. Never a credential.
  #
  # Test-seam fix (story 11b-storage-ui-test-connection): the cached snapshot
  # is tagged with the EXACT `:media_storage_config_loader`/
  # `:media_storage_env_reader` `Application.get_env/2` values that produced
  # it. A cache hit is only served when BOTH still match the CURRENT seam
  # values (Erlang fun terms compare by identity of code+captured
  # environment, so two distinct anonymous functions — e.g. one set up by
  # THIS test, one left over from a PREVIOUS test/boot — never match, while
  # the SAME closure across repeated calls always does). This makes a fresh
  # `Application.put_env(:nebu_http, :media_storage_config_loader, fn -> ...
  # end)` in a NEW test observable immediately, without requiring an
  # explicit `:refresh`/`:ttl_tick` — while a test that installs ONE seam
  # once and only mutates data BEHIND it (e.g. AT11's TTL-fallback test,
  # which never changes the loader closure itself, only an Agent it reads)
  # still correctly observes the STALE cached value until a genuine
  # refresh — the seam VALUE hasn't changed, only what it happens to
  # return. Production (neither seam ever configured, both `nil` on every
  # call) is completely unaffected: `nil == nil` always matches, so the
  # ETS-cache-first hot path (this module's whole reason for existing, per
  # its moduledoc) is unchanged for every real deployment.
  #
  # A row that CANNOT be read (see `load_row/0`) is not "no row": `read_snapshot/0` reports it, and this lenient
  # variant (`get/0`, `get_for_connection/0`, which always answer a map) then shows the environment / defaults.
  defp row_and_env do
    case read_snapshot() do
      {:ok, snapshot} -> snapshot
      {:error, :storage_config_unavailable} -> {nil, safe_env()}
    end
  end

  # `{:ok, {row, env}}` from the cache, else from a direct read; `{:error, :storage_config_unavailable}` when there is
  # no usable snapshot and the row cannot be read. The operational path (`request_target/0`) must not fall back to the
  # environment target then, as a saved target may well exist.
  defp read_snapshot do
    case cached_snapshot() do
      {:ok, _snapshot} = hit ->
        hit

      :miss ->
        with {:ok, row} <- load_row(), do: {:ok, {row, safe_env()}}
    end
  end

  defp cached_snapshot do
    case :ets.lookup(@table, :catalog) do
      [{:catalog, {row, env, loader_seam, env_seam}}] ->
        if loader_seam == current_loader_seam() and env_seam == current_env_seam(), do: {:ok, {row, env}}, else: :miss

      _ ->
        :miss
    end
  rescue
    # the cache table does not exist (the cache process is not running)
    ArgumentError -> :miss
  end

  defp current_loader_seam, do: Application.get_env(:nebu_http, :media_storage_config_loader)
  defp current_env_seam, do: Application.get_env(:nebu_http, :media_storage_env_reader)

  # Refreshes the cached RAW ingredients only — no credential is resolved
  # here. This is what the GenServer's `:ttl_tick`/`:pg`-invalidation refresh
  # path runs, so (a) no credential (cleartext or `%Secret{}`) is ever written into the
  # `:protected` ETS table, and (b) an unreadable secret or an unset
  # root secret can never crash this periodic refresh.
  # Tags the snapshot with the seam values that produced it — see
  # `row_and_env/0` above.
  #
  # A refresh that cannot read the row keeps the last good snapshot (the next refresh retries): replacing it with "no
  # row" would send every operational call to the environment target until then. Only a confirmed absent row (`nil`)
  # replaces the snapshot.
  defp do_refresh do
    case load_row() do
      {:ok, row} -> :ets.insert(@table, {:catalog, {row, safe_env(), current_loader_seam(), current_env_seam()}})
      {:error, :storage_config_unavailable} -> :ok
    end
  end

  # `{:ok, row | nil}` (`nil`: the row is confirmed absent) or `{:error, :storage_config_unavailable}`: the loader seam
  # answered `{:error, _}` or raised (the default loader answers `{:error, _}` for a failed query or an unavailable Repo).
  defp load_row do
    loader = Application.get_env(:nebu_http, :media_storage_config_loader, &default_loader/0)

    case loader.() do
      map when is_map(map) -> {:ok, map}
      {:error, _reason} -> {:error, :storage_config_unavailable}
      _ -> {:ok, nil}
    end
  rescue
    e ->
      Logger.warning("Nebu.Media.StorageConfig: loader raised: #{inspect(e)}")
      {:error, :storage_config_unavailable}
  end

  # The row for the callers that treat an unreadable row as "no row" (the orphan-risk baselines of the admin form).
  defp safe_load do
    case load_row() do
      {:ok, row} -> row
      {:error, :storage_config_unavailable} -> nil
    end
  end

  defp safe_env do
    reader = Application.get_env(:nebu_http, :media_storage_env_reader, &default_env_reader/0)

    case reader.() do
      map when is_map(map) -> map
      _ -> %{}
    end
  rescue
    e ->
      Logger.warning("Nebu.Media.StorageConfig: env reader raised: #{inspect(e)}")
      %{}
  end

  # Builds the catalog (AC4/AC5): DB row value > env-var fallback > compiled default, per field, plus the credentials
  # as `%Nebu.Secrets.Secret{}` handles (`operation_credentials/2`): exactly the pair the operational path would sign
  # with, else `nil` for both (not set, unreadable, or bound to another target). A read never raises and logs nothing
  # here: the operational path reports an unusable pair once per operation. `row` is `nil` (no row ever written) or a
  # STRING-keyed map of column values. `env` is a STRING-keyed map standing in for NEBU_MEDIA_STORAGE_*/NEBU_S3_REGION.
  defp build_resolved(row, env) do
    {access_key, secret_key} =
      case operation_credentials(row, env) do
        {:ok, %{access_key: access_key, secret_key: secret_key}} -> {access_key, secret_key}
        {:error, _reason} -> {nil, nil}
      end

    Map.merge(plain_fields(row, env), %{access_key: access_key, secret_key: secret_key})
  end

  # `build_resolved/2` without the two credentials: what is needed to address a request (and to compare targets); it
  # never resolves a secret.
  defp plain_fields(row, env) do
    %{
      endpoint: pick(row_get(row, "endpoint"), Map.get(env, "NEBU_MEDIA_STORAGE_ENDPOINT"), @defaults.endpoint),
      bucket: pick(row_get(row, "bucket"), Map.get(env, "NEBU_MEDIA_STORAGE_BUCKET"), @defaults.bucket),
      region: pick(row_get(row, "region"), Map.get(env, "NEBU_S3_REGION"), @defaults.region),
      use_ssl:
        pick(
          row_get(row, "use_ssl"),
          parse_bool(Map.get(env, "NEBU_MEDIA_STORAGE_USE_SSL")),
          @defaults.use_ssl
        ),
      s3_key_prefix_template:
        pick(row_get(row, "s3_key_prefix_template"), nil, @defaults.s3_key_prefix_template),
      archive_bucket: pick(row_get(row, "archive_bucket"), nil, @defaults.archive_bucket),
      # bugfix-add-sts-iam-endpoints-to-admin-ui (AC1): DB row (migration
      # 000037's iam_endpoint/sts_endpoint columns) > env-var fallback >
      # compiled default — same precedence as every other plain field above.
      # Full URLs (scheme + port + path), so NOT run through
      # validate_candidate_endpoint/1 — that function's scheme-rejection is
      # specific to `endpoint`'s bare host[:port] contract. The WRITE path
      # (a non-nil value reaching upsert/1) is validated separately by
      # validate_iam_sts_fields/1 — this READ path never re-validates an
      # already-resolved value, DB-, env-, or default-sourced alike.
      iam_endpoint: pick(row_get(row, "iam_endpoint"), Map.get(env, "NEBU_MEDIA_STORAGE_IAM_ENDPOINT"), @defaults.iam_endpoint),
      sts_endpoint: pick(row_get(row, "sts_endpoint"), Map.get(env, "NEBU_MEDIA_STORAGE_STS_ENDPOINT"), @defaults.sts_endpoint)
    }
  end

  defp row_get(nil, _key), do: nil
  defp row_get(row, key) when is_map(row), do: Map.get(row, key)

  # Per-field precedence (AC5): DB value wins over the env-var fallback wins
  # over the compiled default — explicit `false` (use_ssl) is a legitimate
  # DB/env value, not "unset", so this must NOT be a plain `||` chain.
  defp pick(db_value, fallback_value, default) do
    cond do
      not is_nil(db_value) -> db_value
      not is_nil(fallback_value) -> fallback_value
      true -> default
    end
  end

  defp parse_bool(nil), do: nil
  defp parse_bool(value) when is_boolean(value), do: value
  defp parse_bool(value) when is_binary(value), do: value == "true"

  defp merge_over_defaults(override) when is_map(override), do: Map.merge(@defaults, override)
  defp merge_over_defaults(_), do: @defaults

  # No credential, not even a masked one, is part of the config map `get/0` returns (the `:media_storage_config_source`
  # seam included).
  defp without_credentials(map), do: Map.merge(map, %{access_key: nil, secret_key: nil})

  defp ensure_table do
    case :ets.whereis(@table) do
      :undefined ->
        :ets.new(@table, [:set, :protected, :named_table, read_concurrency: true])

      _ ->
        :ok
    end
  end

  defp schedule_ttl_tick do
    Process.send_after(self(), :ttl_tick, @ttl_ms)
  end

  defp broadcast do
    self_pid = self()

    for pid <- :pg.get_members(@pg_group), pid != self_pid do
      send(pid, {:invalidate_media_storage_config})
    end

    :ok
  end

  defp ensure_pg do
    case :pg.start_link() do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
      _ -> :ok
    end
  end

  # ── Default (real) DB read/write/env — only exercised when no test seam is set ──

  @sql_load_media_storage_config """
  SELECT endpoint, bucket, region, use_ssl, s3_key_prefix_template, archive_bucket,
         iam_endpoint, sts_endpoint, set_at, target_changed_at
  FROM media_storage_config
  WHERE id = 1
  """

  # `nil` only for a confirmed absent row; a failed query or an unavailable Repo is an `{:error, _}` (see `load_row/0`).
  defp default_loader do
    if Process.whereis(Nebu.Repo) != nil do
      case Ecto.Adapters.SQL.query(Nebu.Repo, @sql_load_media_storage_config, []) do
        {:ok, %{rows: [row], columns: columns}} ->
          Enum.zip(columns, row) |> Map.new()

        {:ok, %{rows: []}} ->
          nil

        {:error, reason} ->
          Logger.warning("Nebu.Media.StorageConfig: failed to load media_storage_config: #{inspect(reason)}")
          {:error, :load_failed}
      end
    else
      {:error, :repo_unavailable}
    end
  rescue
    e ->
      Logger.warning("Nebu.Media.StorageConfig: unexpected error loading media_storage_config: #{inspect(e)}")
      {:error, :load_failed}
  end

  # Dynamic partial column list built ONLY from `columns`' own keys — never
  # from unsanitized external input; `columns` is always produced by
  # build_columns/1's fixed, hardcoded column-name mapping above, never by a
  # caller-supplied string, so this is not a SQL-injection surface.
  #
  # `target_changed_at` is the one column that is NOT a parameter, and it is DECIDED HERE, in SQL (SEC Gate 1 LOW 2,
  # bug run secrets-storage-boot-hardening): whatever the caller's map carries (the writer seam's `DateTime`, decided
  # by `upsert/2` from an earlier unlocked read) is ignored. When the save touches `endpoint` or `use_ssl`, the same
  # `INSERT ... ON CONFLICT DO UPDATE` compares the STORED row (the row version this statement locks and updates) with
  # the new value and writes the time only when the effective target really changes (a NULL column stands for the
  # environment's / default value, bound as a parameter); otherwise the stored value stays. So a concurrent save or
  # the legacy import can never leave `target_changed_at` NULL after the target changed.
  #
  # The time is `clock_timestamp()`, NOT `now()` (code review MINOR 1, cycle 0): `now()` is the START of the save's
  # transaction. A save that starts at T0, then waits for the row lock (`FOR SHARE` of the import, which started at
  # T1 > T0 and put its credential with `created_at = now() = T1`), would commit `target_changed_at = T0 < T1`, and
  # the AC9 check (`created_at >= target_changed_at`) would treat the OLD-target credential as bound to the NEW
  # target. `clock_timestamp()` in the `CASE` / insert value is evaluated when the statement has the row lock, i.e.
  # after the import committed, so it is later than that `created_at`.
  defp default_writer(columns, set_at) do
    pairs = columns |> Map.delete("target_changed_at") |> Map.to_list() |> Kernel.++([{"set_at", set_at}])

    {exprs, params, next} =
      Enum.reduce(pairs, {[], [], 2}, fn {col, val}, {exprs, params, next} ->
        {[{col, "$#{next}"} | exprs], [val | params], next + 1}
      end)

    exprs = Enum.reverse(exprs)
    params = Enum.reverse(params)

    {target_expr, target_params} = target_changed_sql(columns, next)

    insert_cols = ["id" | Enum.map(exprs, &elem(&1, 0))] ++ target_col(target_expr, :insert)
    placeholders = ["$1" | Enum.map(exprs, &elem(&1, 1))] ++ target_col(target_expr, :insert_value)

    update_set =
      Enum.map_join(exprs ++ target_col(target_expr, :update), ", ", fn {col, expr} -> "#{col} = #{expr}" end)

    sql = """
    INSERT INTO media_storage_config (#{Enum.join(insert_cols, ", ")})
    VALUES (#{Enum.join(placeholders, ", ")})
    ON CONFLICT (id) DO UPDATE SET #{update_set}
    """

    case Ecto.Adapters.SQL.query(Nebu.Repo, sql, [1 | params] ++ target_params) do
      {:ok, _result} -> :ok
      {:error, reason} -> {:error, reason}
    end
  rescue
    e -> {:error, e}
  end

  # `nil` (the save does not touch the target) or `%{insert: boolean, update: sql_condition}`, plus the parameters
  # (the effective environment / default endpoint and Use SSL a NULL column stands for) starting at placeholder `next`.
  defp target_changed_sql(columns, next) do
    has_endpoint? = Map.has_key?(columns, "endpoint")
    has_ssl? = Map.has_key?(columns, "use_ssl")

    if has_endpoint? or has_ssl? do
      fallback = plain_fields(nil, safe_env())
      # only the parameters that are referenced are bound (an unreferenced one is an error), numbered consecutively
      ep_param = "$#{next}::text"
      ssl_param = "$#{if has_endpoint?, do: next + 1, else: next}::boolean"

      {conds, bound} =
        Enum.reduce(
          [
            {has_endpoint?, fallback.endpoint,
             "lower(btrim(COALESCE(media_storage_config.endpoint, #{ep_param}))) IS DISTINCT FROM " <>
               "lower(btrim(COALESCE(EXCLUDED.endpoint, #{ep_param})))"},
            {has_ssl?, fallback.use_ssl == true,
             "COALESCE(media_storage_config.use_ssl, #{ssl_param}) IS DISTINCT FROM COALESCE(EXCLUDED.use_ssl, #{ssl_param})"}
          ],
          {[], []},
          fn
            {true, param, cond_sql}, {conds, bound} -> {conds ++ [cond_sql], bound ++ [param]}
            {false, _param, _cond_sql}, acc -> acc
          end
        )

      # a brand-new row: compared with the environment / default target (the same effective value `upsert/2` used)
      candidate = %{
        endpoint: columns["endpoint"] || fallback.endpoint,
        use_ssl: if(is_nil(columns["use_ssl"]), do: fallback.use_ssl, else: columns["use_ssl"])
      }

      insert_changed? = not same_target?(candidate, fallback)

      {%{insert: insert_changed?, update: Enum.join(conds, " OR ")}, bound}
    else
      {nil, []}
    end
  end

  defp target_col(nil, _part), do: []
  defp target_col(%{insert: false}, :insert), do: []
  defp target_col(%{insert: false}, :insert_value), do: []
  defp target_col(%{insert: true}, :insert), do: ["target_changed_at"]
  defp target_col(%{insert: true}, :insert_value), do: ["clock_timestamp()"]

  defp target_col(%{update: cond_sql}, :update),
    do: [{"target_changed_at", "CASE WHEN #{cond_sql} THEN clock_timestamp() ELSE media_storage_config.target_changed_at END"}]

  # ── Test Connection internals (story 11b) ────────────────────────────────

  # M-1/M-2/M-3 (SSRF + transport-downgrade; M-1 forward-carried from the 11a
  # security review, M-2/M-3 fixed per the epic-end security review,
  # 2026-07-20): `runtime.exs`'s NEBU_MEDIA_STORAGE_ENDPOINT and this module's own
  # env-var-fallback reader both use a bare `host[:port]` contract, never a
  # URL with a scheme. A candidate carrying `http://`/`https://` would let an
  # admin (or a request that reached this far with attacker-influenced
  # input) silently redirect the real ExAws HTTP client's scheme/host
  # resolution in a way `config_overrides/1` below does not expect — reject
  # it before any request is built.
  #
  # Beyond the scheme check, the resolved host is now also run through the
  # SAME shared `Nebu.Media.SSRF.checked_target/1` guard `preview_url` and
  # both webhook paths already use (`Nebu.Media.WebhookDelivery.post/2`) —
  # closing M-2 (this function is called from `test_connection/1`, BEFORE any
  # real ExAws `head_bucket` request is issued) and M-3 (this function is ALSO
  # called from `upsert/1`'s `validate_endpoint_field/1`, BEFORE any DB write,
  # so a private/loopback/link-local/CGNAT/cloud-metadata endpoint can no
  # longer be persisted at all — not even by skipping test-connection).
  # `SSRF.checked_target/1` expects a full URL with a scheme; since this
  # module's own contract is a bare `host[:port]`, a synthetic `http://`
  # prefix is prepended purely to satisfy `URI.parse/1` — the scheme itself
  # is irrelevant to the private/loopback/link-local/metadata IP check that
  # follows, and the real ExAws request still uses `candidate.use_ssl`/
  # `config_overrides/1` to pick the actual transport scheme, unaffected by
  # this synthetic one.
  #
  # storage-test-pinned-target D1: returns `{:ok, %{scheme, host, ip}}`, the checked target (the host resolved ONCE),
  # instead of discarding it; `test_connection/1` carries it to the request, `upsert/1` ignores it (no request).
  defp validate_candidate_endpoint(endpoint) when is_binary(endpoint) do
    downcased = String.downcase(endpoint)

    cond do
      String.starts_with?(downcased, "http://") or String.starts_with?(downcased, "https://") ->
        {:error, :invalid_endpoint}

      # a bare `host[:port]` never carries user info (`user@host`): it would be signed into the Host value and could make the
      # host the SSRF check resolved differ from the one a reader of the endpoint sees (storage-test-pinned-target, Kassandra INFO-2)
      String.contains?(endpoint, "@") ->
        {:error, :invalid_endpoint}

      # what the operational parser would reject later (a path, an IPv6 literal, a bad port) must not be saved or tested
      unparsable_endpoint?(endpoint) ->
        {:error, :invalid_endpoint}

      true ->
        case SSRF.checked_target("http://" <> endpoint, allow_private: SSRF.allow_private_storage?()) do
          {:ok, target} ->
            {:ok, target}

          {:error, reason} ->
            Logger.warning(
              "Nebu.Media.StorageConfig: storage endpoint #{inspect(endpoint)} rejected: " <>
                SSRF.describe_error(reason)
            )

            {:error, :invalid_endpoint}
        end
    end
  end

  defp validate_candidate_endpoint(_), do: {:error, :invalid_endpoint}

  @doc """
  Admin-facing explanation of why `endpoint` failed `validate_candidate_endpoint/1`
  (`{:error, :invalid_endpoint}` carries no detail). Re-runs the check on the
  error path only, so the happy path pays no extra DNS lookup.
  """
  @spec describe_invalid_endpoint(term()) :: String.t()
  def describe_invalid_endpoint(endpoint) when is_binary(endpoint) do
    downcased = String.downcase(endpoint)

    if String.starts_with?(downcased, "http://") or String.starts_with?(downcased, "https://") do
      "Endpoint must be a bare host[:port] value (no http:// or https:// scheme prefix)."
    else
      cond do
        String.contains?(endpoint, "@") ->
          "Endpoint must be a bare host[:port] value (no user info before an @)."

        unparsable_endpoint?(endpoint) ->
          "Endpoint must be a host name or IPv4 address, optionally followed by :port (1 to 65535); no path, no IPv6 literal."

        true ->
          case SSRF.checked_target("http://" <> endpoint, allow_private: SSRF.allow_private_storage?()) do
            {:ok, _target} -> "Endpoint is not valid."
            {:error, reason} -> "Endpoint rejected: " <> SSRF.describe_error(reason) <> "."
          end
      end
    end
  end

  def describe_invalid_endpoint(_), do: "Endpoint must be a bare host[:port] value."

  defp unparsable_endpoint?(endpoint), do: match?({:error, _reason}, parse_endpoint(endpoint, false))

  # AC9.4: the credentials of the stored target are attached to a candidate that IS the stored target (`same_target?/2`:
  # endpoint and Use SSL; the IAM / STS endpoints are not compared, the test never contacts them) and to no other one: a
  # signed request to another host would hand the access key id and a signature (an offline guessing oracle for the secret)
  # to a host the credentials were never meant for. The form carries no credential fields, so there is nothing else to use.
  # The handles are the only place a credential is attached to a candidate; the result of the test never carries them.
  defp attach_stored_credentials(candidate) do
    base = Map.drop(candidate, [:access_key, :secret_key])

    with {:ok, {row, env}} <- read_snapshot(),
         true <- same_target?(base, plain_fields(row, env)) || {:error, :target_credentials_required},
         {:ok, credentials} <- operation_credentials(row, env) do
      {:ok, Map.merge(base, credentials)}
    end
  end

  defp same_target?(candidate, stored) do
    normalize_endpoint(Map.get(candidate, :endpoint)) == normalize_endpoint(Map.get(stored, :endpoint)) and
      (Map.get(candidate, :use_ssl) == true) == (Map.get(stored, :use_ssl) == true)
  end

  defp normalize_endpoint(endpoint) when is_binary(endpoint), do: endpoint |> String.trim() |> String.downcase(:ascii)
  defp normalize_endpoint(_other), do: nil

  # Production default: a single S3 HEAD against the candidate bucket root
  # (not put_object/get_object), using ExAws's per-request config-override
  # keyword list built from the CANDIDATE values (never the currently-active
  # Application-env-configured connection `Nebu.Media.Storage` uses) — so
  # this exercises exactly what would be saved. `ExAws.S3.head_bucket/1` (the
  # story's own Technical Requirement) is the pinned `ex_aws_s3` version's
  # public helper for exactly this operation.
  defp default_test_connection(candidate) do
    with {:ok, overrides} <- config_overrides(candidate),
         {:ok, _response} <- candidate.bucket |> ExAws.S3.head_bucket() |> ExAws.request(overrides) do
      :ok
    end
  rescue
    e -> {:error, e}
  end

  # storage-test-pinned-target D2: `http_client` / `http_opts` select the pin client for THIS request only (the operational
  # `Nebu.Media.Storage` calls, see `request_target/0`, keep the configured HTTP client). `http_opts` carries the checked target; the client
  # fails closed when it is missing (`Map.get/2`: a candidate without `:pinned_target` ends in an error, never in a
  # normal request).
  defp config_overrides(candidate) do
    with {:ok, host, port} <- parse_endpoint(candidate.endpoint, candidate.use_ssl) do
      {:ok,
       connection_overrides(host, port, candidate) ++
         [
           http_client: Nebu.Media.PinnedHttpClient,
           http_opts: [pinned_target: Map.get(candidate, :pinned_target)],
           # ONE attempt for the admin test (this override only; the operational calls keep the configured retries): ExAws would
           # otherwise repeat a refused / failed pinned request up to `max_attempts` times with a growing backoff while the admin waits.
           retries: [max_attempts: 1, base_backoff_in_ms: 1, max_backoff_in_ms: 1]
         ]}
    end
  end

  # The per-request ExAws overrides both the Test Connection and the operational calls (`request_target/0`) share.
  #
  # The ONE place a credential is exposed: `Secret.expose/1` only here, where the signing config is built.
  defp connection_overrides(host, port, cfg) do
    [
      access_key_id: Secret.expose(cfg.access_key),
      secret_access_key: Secret.expose(cfg.secret_key),
      host: host,
      scheme: if(ssl?(cfg.use_ssl), do: "https://", else: "http://"),
      port: port,
      region: cfg.region
    ]
  end

  defp ssl?(use_ssl), do: use_ssl == true
  defp default_port(use_ssl), do: if(ssl?(use_ssl), do: 443, else: 80)

  # THE `host[:port]` parser: save validation, Test Connection and every operational request decide with it what an
  # endpoint is, so none of them accepts a value another one rejects. The port defaults to 443/80 by scheme (as
  # `runtime.exs` does). Never raises: the saved endpoint is admin input and `NEBU_MEDIA_STORAGE_ENDPOINT` may be set empty.
  # `{:error, :storage_endpoint_blank}`: no host. `{:error, :storage_endpoint_invalid}`: a path, an IPv6 literal, a port
  # that is not a number from 1 to 65535 or any other character that does not belong to a host name.
  defp parse_endpoint(endpoint, use_ssl) when is_binary(endpoint) do
    case endpoint |> String.trim() |> String.split(":", parts: 2) do
      [host, port] -> parse_host_port(String.trim(host), String.trim(port))
      [host] -> parse_host_port(String.trim(host), default_port(use_ssl))
    end
  end

  defp parse_endpoint(_endpoint, _use_ssl), do: {:error, :storage_endpoint_blank}

  defp parse_host_port("", _port), do: {:error, :storage_endpoint_blank}

  defp parse_host_port(host, port) when is_binary(port) do
    case Integer.parse(port) do
      {number, ""} -> parse_host_port(host, number)
      _ -> {:error, :storage_endpoint_invalid}
    end
  end

  defp parse_host_port(host, port) when port in 1..65_535 do
    if host =~ ~r/\A[A-Za-z0-9._-]+\z/, do: {:ok, host, port}, else: {:error, :storage_endpoint_invalid}
  end

  defp parse_host_port(_host, _port), do: {:error, :storage_endpoint_invalid}

  # Mirrors server/config/runtime.exs's own NEBU_MEDIA_STORAGE_*/
  # NEBU_S3_REGION target reads exactly (never a credential: those are SECRETS_VAL_MEDIA_STORAGE_*, read by Nebu.Secrets). Any absent var is simply not put into the
  # map — "any absent/nil key means not set", matching System.get_env/1's own
  # nil-when-unset contract.
  defp default_env_reader do
    %{}
    |> maybe_put_env("NEBU_MEDIA_STORAGE_ENDPOINT")
    |> maybe_put_env("NEBU_MEDIA_STORAGE_USE_SSL")
    |> maybe_put_env("NEBU_MEDIA_STORAGE_BUCKET")
    |> maybe_put_env("NEBU_S3_REGION")
    # bugfix-upcloud-s3-iam-sts-endpoints (AC1): UpCloud Managed Object
    # Storage's separate IAM/STS endpoint URLs, mirroring runtime.exs's own
    # NEBU_MEDIA_STORAGE_IAM_ENDPOINT/NEBU_MEDIA_STORAGE_STS_ENDPOINT reads (AC2).
    |> maybe_put_env("NEBU_MEDIA_STORAGE_IAM_ENDPOINT")
    |> maybe_put_env("NEBU_MEDIA_STORAGE_STS_ENDPOINT")
  end

  defp maybe_put_env(map, key) do
    case System.get_env(key) do
      nil -> map
      value -> Map.put(map, key, value)
    end
  end
end
