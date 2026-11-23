---
story_id: secrets-foundation
title: "Nebu.Secrets: registry, versioned DB store, ENV store, audit, cache"
epic: secrets-module
status: done
security_review: required
matrix: false
ui: false
created: 2026-10-16
---

# Secrets Foundation

Story 1 of the `secrets-module` epic (ADR-033 §1–§6). Depends on `secretbox-v2`. No consumers
and no UI yet.

## Story

**As** a Nebu feature owner,
**I want** one module that stores, resolves, versions and audits purpose-bound secrets,
**so that** features fetch `module.function.name` secrets without handling ciphertext, ENV
variables or precedence rules themselves.

## Acceptance Criteria

**AC1: Names and registry.** `Nebu.Secrets.Registry` holds compile-time declarations
(`name`, `type` `:string | :pem`, `max_size`, `label`, `required`). Names are exactly
`module.function.name`: `module`/`function` match `[a-z0-9]+`, `name` matches
`[a-z0-9]+([_-][a-z0-9]+)*`. Registering an invalid name, a duplicate, or two names that
collide after `-` → `_` normalisation fails at compile/test time. Writing an unregistered name
is rejected.

**AC2: Schema.** One migration (`000065`; drafted as `000040` and renumbered after the rebase onto main) adds `secrets (name PK, type, active_version, created_at)` and
`secret_versions (name FK, version, ciphertext, fingerprint, created_by, created_at,
revoked_at, revoked_by, not_after, PK(name, version))` with a DB trigger that forbids any
UPDATE other than setting `revoked_at/by` once (ADR-031 pattern) and forbids DELETE. DB-role
grants follow the existing `MigrationsGrantTest` pattern.

**AC3: Versioned put.** `Nebu.Secrets.put(name, value, actor)` validates type/size, encrypts with
`SecretBox` v2 using a non-empty, structured, length-prefixed AAD over (domain, name, integer
version) (never ad-hoc `name <> ":" <> version` concatenation; Kassandra `secretbox-v2` LOW #2),
inserts a new version, and sets
`active_version` atomically in one transaction. Previous versions remain.

**AC4: Revoke.** `Nebu.Secrets.revoke(name, version, actor)` marks the version revoked and
re-activates the newest non-revoked predecessor. Revoking the only remaining version of a
`required` secret returns `{:error, :last_version_of_required_secret}`. There is **no** delete
or purge API.

**AC5: ENV store.** `SECRETS_VAL_<MODULE>_<FUNCTION>_<NAME…>` is parsed positionally (3rd part
module, 4th part function, the remainder = name; `_` in the variable may stand for `-` in a
registered name). `…_FILE` variants read a file (trailing newline stripped) and apply only if
the stripped name resolves to a registered secret. A variable that maps to no registered secret
is ignored with a startup warning that logs the variable **name only**.

**AC6: Precedence.** ENV wins unless `SECRETS_ALLOW_ENV_OVERWRITE=true`, in which case the DB's
active version wins. Default is `false`. `Nebu.Secrets.status(name)` reports
`%{source: :env | :db | :unset, version, fingerprint, not_after, writable?}`; a `put` against an
ENV-authoritative secret returns `{:error, :env_authoritative}` (never a silent no-op).

**AC7: `fetch/1`.** Returns `{:ok, %Nebu.Secrets.Secret{}}` or `{:error, :not_set}`. The struct's
`Inspect` and `String.Chars` are redacted; plaintext only via `Secret.expose/1`. A test asserts
`inspect/1`, `Logger` metadata and crash-report formatting never contain the value.

**AC8: Store behaviour.** `Nebu.Secrets.Store` defines the callbacks; `Env` and `Db` implement
them; the resolution chain order is configuration, not hard-coded in `fetch/1`.

**AC9: Cache + cluster.** An ETS cache holds raw store results (ciphertext / ENV map) only — never
plaintext. A `put`/`revoke` invalidates the cache cluster-wide via `pg` (ADR-020/022); decrypt
happens per `fetch/1`.

**AC10: Audit.** `put`, `revoke`, `reveal`, a rejected ENV-authoritative write, and an ENV/DB
conflict detected at boot are written via `Nebu.Compliance.AuditWriter.log/7` with name +
version + fingerprint only. Tests assert neither value nor ciphertext reaches the audit row,
logs or telemetry.

**AC11: Reveal + posture.** `Nebu.Secrets.reveal(name, actor)` requires role `compliance` and
`SECRETS_ALLOW_READ=true` (default `false`); otherwise `{:error, :read_disabled}`. In the
compliance posture (ADR-023) the application **refuses to boot** with `SECRETS_ALLOW_READ=true`.

**AC12: Fingerprint.** `fingerprint` is a truncated SHA-256 of the plaintext, never logged at
debug level.

**AC13: Fail closed.** No root secret → `put`/`fetch` raise before DB I/O.

## Out of scope

Admin UI (next story), any consumer, PEM certificate parsing beyond type/size validation
(`not_after` is populated by a later story), Vault store.

## Dev Notes (normative design, fixed by the ATDD tests)

Design source: ADR-033. Code conventions: ADR-018 (inline SQL, no repository layer), ADR-020
(`Nebu.Secrets` is the single public-API module; cross-domain callers use only `fetch/1`),
cluster-safety (ETS cache + `:pg` invalidation + TTL fallback, like `Nebu.Media.StorageConfig`).
No Sensitive Data in Logs Law: no plaintext, ciphertext, key material or fingerprint in logs,
telemetry, inspect output, error tuples or exception messages (fingerprints are allowed ONLY in
the `secret_versions` row, the audit row and `status/1`; never in any `Logger` call).

### Modules

| Module | Role |
|---|---|
| `Nebu.Secrets` | public API: `fetch/1`, `status/1`, `put/3`, `revoke/3`, `list/0`, `reveal/2`. Inline SQL for the DB store lives in `Nebu.Secrets.Store.Db`. |
| `Nebu.Secrets.Secret` | struct returned by `fetch/1`; value reachable only via `Secret.expose/1`; `Inspect` and `String.Chars` redacted; the value is held in a closure (so even `:io_lib ~p` / `Map.from_struct` / crash-report formatting cannot print it). |
| `Nebu.Secrets.Registry` | compile-time declarations + validation (see below). |
| `Nebu.Secrets.Store` | behaviour (`id/0`, `snapshot/0`, `resolve/2` + status helpers); `Nebu.Secrets.Store.Env` and `Nebu.Secrets.Store.Db` implement it. |
| `Nebu.Secrets.Cache` | GenServer owning ETS `:nebu_secrets_cache` (`:protected`, `read_concurrency`), `:pg` group `"nebu_secrets"`, 60 s TTL tick, `{:invalidate_secrets}` broadcast. Started unconditionally by `Nebu.Application`. `Nebu.Secrets` must keep working (direct snapshot load) when the table is absent. |
| `Nebu.Secrets.Config` | `allow_env_overwrite?/0` and `allow_read?/0` (default `false`), `stores/0` (ordered chain), `compliance_posture?/0`. Values come from `Application.get_env(:nebu, :secrets, [])`, populated in `config/runtime.exs` from `SECRETS_ALLOW_ENV_OVERWRITE` / `SECRETS_ALLOW_READ` / `NEBU_DEPLOYMENT_POSTURE`. |
| `Nebu.Secrets.Boot` | `verify!/0` (posture guard, ENV scan with name-only warnings), `audit_conflicts/0` (ENV/DB conflict audit). `verify!/0` runs at the top of `Nebu.Application.start/2`. |

### Registry

- `Nebu.Secrets.Registry.all/0`, `lookup/1` (`{:ok, entry} | :error`), `valid_name?/1`, pure
  `validate/1` (`:ok | {:error, reason}`) and `validate!/1` over a declaration list (so tests can
  feed bad lists); the shipped list is validated at compile time (`validate!` in the module body).
- Entry fields: `name`, `type` (`:string | :pem`), `max_size` (bytes of plaintext), `label`, `required`
  (boolean), optional `required_by`.
- Name rules exactly as AC1 (`module`/`function` `[a-z0-9]+`, `name` `[a-z0-9]+([_-][a-z0-9]+)*`; three
  parts). Rejected at validation: invalid name, duplicate name, two names equal after `-` -> `_`
  normalisation, unknown type, non-positive `max_size`.
- No production secret is declared in this story (no consumers). Test-only declarations come from
  `Application.compile_env(:nebu, :secrets_extra_declarations, [])`, set in `server/config/test.exs`
  only (so they are never compiled into a dev/prod build). Names used by tests: `test.alpha.plain_key`
  (`:string`, optional), `test.alpha.required_key` (`:string`, `required: true`), `test.alpha.hyphen-key`
  (`:string`), `test.alpha.cert_pem` (`:pem`), `test.beta.small` (`:string`, `max_size: 16`) - extend as needed.

### Schema (migration `000065_secrets.up.sql` / `.down.sql`)

- `secrets(name TEXT PRIMARY KEY, type TEXT NOT NULL CHECK in ('string','pem'), active_version INTEGER NULL, created_at TIMESTAMPTZ NOT NULL DEFAULT now())`.
- `secret_versions(name TEXT NOT NULL REFERENCES secrets(name), version INTEGER NOT NULL CHECK (version > 0), ciphertext TEXT NOT NULL, fingerprint TEXT NOT NULL, created_by TEXT NOT NULL, created_at TIMESTAMPTZ NOT NULL DEFAULT now(), revoked_at TIMESTAMPTZ NULL, revoked_by TEXT NULL, not_after TIMESTAMPTZ NULL, PRIMARY KEY (name, version))`; `CHECK ((revoked_at IS NULL) = (revoked_by IS NULL))`.
- `secrets.active_version` -> `secret_versions(name, version)` as a `DEFERRABLE INITIALLY DEFERRED` composite FK (the pointer row is created before its first version).
- Trigger (ADR-031 pattern, SQLSTATE `restrict_violation` 23001, `SET search_path = pg_catalog, public`): `BEFORE UPDATE` on `secret_versions` allows exactly one transition - `revoked_at`/`revoked_by` from NULL to non-NULL with every other column unchanged - otherwise raises; `BEFORE DELETE` always raises; also `BEFORE TRUNCATE` (statement-level) raises. `secrets` itself stays updatable (`active_version` pointer) but gets no DELETE grant for `nebu_app`.
- Grants: `GRANT SELECT, INSERT, UPDATE ON secrets TO nebu_app`; `GRANT SELECT, INSERT, UPDATE ON secret_versions TO nebu_app` (UPDATE is needed for the revoke transition, constrained by the trigger); no DELETE anywhere. `MigrationsGrantTest` gets the matching static assertions; `.down.sql` has no GRANT (AC4 of that test) and drops the triggers/functions/tables.
- No `secret_versions` row may ever be deleted, so integration tests must NOT assume a clean table: use the registered test names, assert versions relative to the version observed at test start, and never DELETE.

### Versioned put / revoke

- `put(name, value, actor)` order of checks: actor (`{:error, :invalid_actor}`) -> registered (`{:error, :unregistered}`) -> value is a binary, non-empty (`:empty_value`), `byte_size <= max_size` (`:too_large`), type check (`:pem` must contain a `-----BEGIN ` ... `-----END ` pair, else `:invalid_type`) -> root secret configured (fail closed: `SecretBox` raises BEFORE any DB I/O, AC13) -> ENV-authoritative check (`{:error, :env_authoritative}`, audited as `secret_write_rejected`, NO row written) -> one DB transaction: `INSERT secrets ... ON CONFLICT DO NOTHING`, `SELECT ... FOR UPDATE` on the `secrets` row, `version = COALESCE(MAX(version),0)+1` (versions are never reused, revoked ones included), encrypt, insert version, set `active_version`. After commit: cache invalidation (local + `:pg`) and the `secret_put` audit row. Returns `{:ok, %{name: name, version: n, fingerprint: fp}}`.
- `revoke(name, version, actor)`: one transaction with the same row lock. `{:error, :version_not_found}`, `{:error, :already_revoked}`, `{:error, :last_version_of_required_secret}` (only non-revoked version of a `required` secret; nothing changes), otherwise stamps `revoked_at/by` and, if the revoked version was `active_version`, re-points `active_version` to the newest non-revoked version below it (NULL if none and the secret is not `required`). Revoking a non-active version leaves `active_version` untouched. Revocation is a DB-ledger operation and is allowed even while ENV is authoritative. Returns `{:ok, %{name:, version:, active_version:}}`; audited as `secret_revoked`; cache invalidated. There is no delete/purge function anywhere in `Nebu.Secrets`.
- Actor: a binary user id, or `%{id: binary, role: binary}`. `reveal/2` needs the map form with `role: "compliance"`. An empty/nil actor id is rejected before any I/O (`{:error, :invalid_actor}`).

### AAD (Kassandra `secretbox-v2` LOW #2)

Every `secret_versions.ciphertext` is `SecretBox.encrypt(value, aad: aad)` with a non-empty
canonical, length-prefixed, injective AAD built by ONE function, `Nebu.Secrets.aad/2`
(`@doc false`, public for tests): `<<byte_size(d)::32, d::binary, byte_size(n)::32, n::binary, version::64>>`
with `d = "nebu.secrets.secret_versions"`, `n = name`, `version` a positive integer (any other
version type raises `ArgumentError`). Decrypt uses the same function with the version stored in
the row. A test asserts that ciphertext copied to another `(name, version)` fails to decrypt and
that boundary shifts produce different AAD bytes. `SecretBox` has no `aad_for/2` yet (story 05
adds it for the legacy call sites); this story's AAD must stay byte-compatible with what is
written here, so story 05 must not re-derive it differently for `secret_versions`.

### ENV store

- Variables are read from a 0-arity seam `Application.get_env(:nebu, :secrets_env_reader)` (default `&System.get_env/0`, returning a `%{String => String}` map) and files via `:secrets_file_reader` (arity-1, default `File.read/1`).
- Parse positionally: split on `_`; parts 1/2 must be `SECRETS`/`VAL`; part 3 = module, part 4 = function, remainder joined by `_` = name; all lower-cased. A variable ending in `_FILE` is first tried unstripped (exact registered match wins), else stripped. `_` in the variable matches either `_` or `-` in a registered name (via the normalised registry lookup). `SECRETS_ALLOW_ENV_OVERWRITE`, `SECRETS_ALLOW_READ` and any variable that does not start with `SECRETS_VAL_` are never treated as secrets.
- When both `X` and `X_FILE` are set, `_FILE` wins (mirrors `NEBU_INTERNAL_SECRET_FILE`). Trailing `\n` / `\r\n` of file content is stripped (nothing else). An empty value counts as unset. This includes an empty (or newline-only) `_FILE`: it counts as unset and the chain continues with the next store (it is NOT an unreadable file).
- A `SECRETS_VAL_*` variable that maps to no registered secret: ignored, one `Logger.warning` naming the variable NAME only (never value, never path, never file content).
- An unreadable `_FILE` for a registered secret: the Env store reports `{:error, :unreadable}`, `fetch/1` returns `{:error, :store_unavailable}` and does NOT silently fall through to the DB (no silent credential substitution); the log line names only the variable.
- The cache holds only the parsed name -> variable-name mapping for the ENV store (never values); the value (or file) is read at `fetch/1` / `status/1` time. The DB store caches the raw rows (ciphertext + metadata) of ACTIVE versions only.

### Precedence, `status/1`, `fetch/1`, `reveal/2`

- `Nebu.Secrets.Config.stores/0` is the resolution chain: default `[Nebu.Secrets.Store.Env, Nebu.Secrets.Store.Db]` (ENV wins), `[Db, Env]` when `SECRETS_ALLOW_ENV_OVERWRITE=true`; an explicit `config :nebu, :secrets, stores: [...]` overrides (tests use this).
- `fetch/1` -> `{:ok, %Secret{}}` | `{:error, :not_set}` | `{:error, :unregistered}` | `{:error, :store_unavailable}` (DB down or unreadable ENV file; never an ENV/DB fallthrough on error) | `{:error, :decrypt_failed}`. Fail closed: with no root secret configured `fetch/1` and `put/3` raise BEFORE any DB I/O (new public `Nebu.Web.SecretBox.ensure_root_secret!/0`, same raise as today, message names no secret).
- `status/1` returns the bare map `%{source: :env | :db | :unset, version: integer | nil, fingerprint: binary | nil, not_after: DateTime | nil, writable?: boolean}` for a registered name (raises `ArgumentError` for an unregistered one). `source` is the store that would win `fetch/1`; ENV source has `version: nil` and its fingerprint is computed from the plaintext at call time; `writable?` is `false` exactly when `put/3` would return `:env_authoritative`. `list/0` returns one map per registered secret: `%{name, type, label, required, status}` sorted by name.
- `reveal(name, actor)`: `{:error, :read_disabled}` unless `Config.allow_read?/0` AND actor role `"compliance"` AND the posture is not compliance (set to `normal`; unset counts as compliance; defence in depth next to the boot guard). Check order: actor (`:invalid_actor`) -> read gate (`:read_disabled`) -> registered (`:unregistered`) -> root secret (raises) -> resolve (`:not_set` / `:store_unavailable` / `:decrypt_failed`) -> the `secret_revealed` audit row (name + version + fingerprint) is written FIRST; only if that succeeds `{:ok, plaintext_binary}` is returned, otherwise `{:error, :audit_failed}` and no plaintext (reveal fails closed on audit failure; `put`/`revoke` keep the audit-never-breaks policy). No other function returns plaintext as a bare binary.
- Posture: `NEBU_DEPLOYMENT_POSTURE` (`compliance` | `normal`, case-insensitive; any other value raises at boot). ADR-023's mode switch is not implemented elsewhere, so this story introduces the variable for the boot guard only. UNSET counts as `compliance` for this guard (fail closed): `SECRETS_ALLOW_READ=true` together with a compliance/unset posture makes `Nebu.Secrets.Boot.verify!/0` raise, which aborts `Nebu.Application.start/2` (ADR-033 §4). Dev compose or local runs that want reveal set `NEBU_DEPLOYMENT_POSTURE=normal` explicitly.

### Audit

New `AuditWriter` allowlist actions (documented in its comment block like the others): `secret_put`, `secret_revoked`, `secret_revealed`, `secret_write_rejected`, `secret_env_conflict`. `target_type` `"secret"`, `target_id` = name, metadata only `%{name, version, fingerprint}` (+ `reason` for the rejected write; for `secret_env_conflict`: `%{name, env_fingerprint, db_version, db_fingerprint}`). Never value or ciphertext. `Boot.audit_conflicts/0` runs as a supervised `restart: :temporary` task after `Nebu.Repo` (only when a Repo is configured): a conflict is a registered secret that has BOTH an ENV value and an active DB version whose fingerprints differ; actor `"system:secrets"`. Audit failures never break `put/revoke` (same policy as `Nebu.Media.Config`: log the failure with name/reason only).

### Contract details pinned after the pre-dev test review

- Config keys under `config :nebu, :secrets` (runtime.exs fills them from the env vars; the shipped default for each flag is absent/`false`; do not parse the switches with a literal `"true"` default): `allow_env_overwrite:` (bool), `allow_read:` (bool), `posture:` (raw `NEBU_DEPLOYMENT_POSTURE` string, matched case-insensitively), `stores:` (ordered module list override). `Config.compliance_posture?/0` is true for unset and `"compliance"`, false for `"normal"`.
- Audit goes through `Nebu.Compliance.AuditWriter.log/7` DIRECTLY (not through the `:compliance, :audit_writer` NoOp seam), so the tests' `:compliance, :repo` capture sees the rows.
- `Nebu.Secrets.Cache` runs under its own dedicated supervisor with generous restart intensity (like `Nebu.Media.Config.Supervisor`), because tests kill it repeatedly.
- `server/mix.exs` `test_ignore_filters` gets an entry for `secrets_test_support.exs`.
- `Store.Db` rescues a missing/unavailable Repo; with the DB unavailable `status/1` does not raise (the unavailable store counts as `:unset` for the status map) and `fetch/1` returns `{:error, :store_unavailable}`.
- Avoid a bare `Registry` alias inside `Nebu.Secrets.*` (shadows Elixir's `Registry`).

### Out of scope reminders

No admin UI, no consumers, no `not_after` extraction (always NULL here), no `versions/1` history function (story 03 adds what the UI needs), no Vault store.

## Dev Agent Record

### Decisions / deviations from the Dev Notes

- **Registry validation lives in `Nebu.Secrets.Registry.Validator`.** `Registry.validate/1`, `validate!/1` and `valid_name?/1` delegate to it, because the shipped list is validated in the `Registry` module body at compile time and a module cannot call its own functions there. Same rules, one implementation. `Registry` also exports `lookup_normalised/1` (the `-`/`_`-insensitive lookup the ENV parser needs). The nested struct is `Nebu.Secrets.Registry.Entry`.
- **`Store` behaviour**: `id/0`, `snapshot/0`, `resolve/2` as pinned. `resolve/2` returns `{:ok, resolution} | :not_set | {:error, :unreadable | :unavailable}`; a resolution is `%{source, version, fingerprint, not_after, read}` where `read` is a thunk (cleartext for ENV, SecretBox decrypt with `aad(name, version)` for the DB), so `status/1` never decrypts (DB fingerprint comes from the row) and `fetch/1` decrypts per call. Extra helpers beyond the callbacks: `Store.Env.scan/1`, `Store.Env.env_map/0`, `Store.Db.put_version/4`, `Store.Db.revoke_version/3`, `Store.Db.load_snapshot/1`.
- **Cache loads in the caller, inserts via a generation-checked synchronous call** (instead of loading inside the GenServer): a slow DB never blocks the cache process, and a snapshot loaded before an invalidation is discarded, so a stale row cannot be resurrected. Locally `invalidate_all/0` clears synchronously (the node sees its own put/revoke immediately) and broadcasts `{:invalidate_secrets}` to every OTHER `:pg` member.
- **ENV-authoritative definition**: the ENV store is first in the chain AND has the secret configured (readable, or an unreadable `_FILE`). With `[Db, Env]` an ENV value is only used while the DB has no active version and is then NOT authoritative (put allowed). An unreadable ENV `_FILE` first in the chain reports `status/1` as `%{source: :env, fingerprint: nil, writable?: false}` (not `:unset`), consistent with `put/3` returning `:env_authoritative`.
- **`reveal/2` order**: actor validity, then `read_disabled` (config flag AND role `"compliance"` AND non-compliance posture re-check), then registered/root secret/resolve, then the `secret_revealed` audit row is written FIRST (`{:error, :audit_failed}`, no plaintext, if that fails). A denied reveal never reveals whether a name is registered. `put/3` additionally returns `{:error, :invalid_value}` for a non-binary value (the Dev Notes only pin `:empty_value`/`:too_large`/`:invalid_type`).
- **`Boot.audit_conflicts/0` retries quietly** (max 10 x 1 s, only while a `Nebu.Repo` process exists): it starts right after `Nebu.Repo`, whose pool may still be connecting; without the retry the conflict audit could be skipped on a normal boot. A permanent failure logs one name-free warning.
- **Migration `000065`** additionally `REVOKE DELETE ON secrets/secret_versions FROM nebu_app`: the dev role setup (`dev/postgres/init/01-roles.sql`) installs default privileges that hand `nebu_app` DELETE on every new table, so without the REVOKE the "no DELETE grant" requirement (and the integration test) would not hold. Trigger function `secret_versions_immutable()` is shared by three triggers (`BEFORE UPDATE` row, `BEFORE DELETE` row, `BEFORE TRUNCATE`); names avoid delete/purge/erase (the migration test forbids those in function names).
- **runtime.exs** reads the three variables in every environment (not only prod/dev) so the strictness is identical everywhere; flags are enabled only by a case-insensitive `"true"`; an empty posture counts as unset.
- **No telemetry events** are emitted by `Nebu.Secrets` at all (the tests' `[:nebu, :secrets, _]` handlers stay silent).
- docker-compose / helm: comments only (documented optional variables, same style as `NEBU_INTERNAL_SECRET_PREVIOUS`); no values, no ports, no secrets added.

### Test-side changes (allowed per the pre-dev review; the contract was not weakened)

- M1 `cache_test`: `:sys.get_state(new_pid)` inside `wait_for_new_pid/2`, before any ETS/`:pg` assertion.
- M5 `boot_posture_test`: the `Boot.verify!()` ordering assertion uses an anchored regex index instead of the first string match.
- M6 `put_validation_test`: the `writable?` precondition runs with `stores: [Env]`, then the `[Env, Db]` chain is restored.
- M7 `no_leak_test` / `secrets_no_leak_integration_test`: events of `[:nebu, :secrets, _]` are additionally checked for fingerprint (and ciphertext in the integration flow).
- M8: the three `Process.sleep(100)` in `secret_redaction_test` replaced by `Logger.flush()`; `collect_telemetry` no longer waits 50 ms (handlers run synchronously in the emitting process). 12 consecutive runs of `test/nebu/secrets` were stable.
- M9 (narrow): the "no delete/purge API" check now matches on `_`-separated words of exported function names instead of substrings.
- **Genuine test bugs fixed** (they could not pass against a correct schema/compiler): (a) `secrets_immutability_integration_test`: `$1::regclass` with a text bind raises in Postgrex -> `to_regclass($1)`; (b) the same file: `TRUNCATE secret_versions` as the owner cannot reach the trigger because `secrets.active_version` references the table (PostgreSQL rejects it with `0A000` before any trigger fires), so the assertion accepts `23001` or `0A000`, and a new test proves the BEFORE TRUNCATE trigger with `TRUNCATE secrets, secret_versions` (passes the FK check, raises `23001`); (c) three weak `!= :boom` / `!= []` assertions that produced Elixir 1.20 "comparison between distinct types" warnings (an error under `--warnings-as-errors`) became `== :ok` / `refute Enum.empty?(...)` (`env_store_test`, `fetch_status_test`, `registry_test`).

### File List

New:
- `server/priv/migrations/000065_secrets.up.sql`, `000065_secrets.down.sql`
- `server/lib/nebu/secrets.ex`
- `server/lib/nebu/secrets/{secret,registry,registry_validator,store,config,cache,cache_supervisor,boot}.ex`
- `server/lib/nebu/secrets/store/{env,db}.ex`

Changed:
- `server/lib/nebu/application.ex` (`Boot.verify!/0` bare statement at the top of `start/2`; `Nebu.Secrets.CacheSupervisor` child; `restart: :temporary` `audit_conflicts` task after `Nebu.Repo`)
- `server/lib/nebu/web/secret_box.ex` (`ensure_root_secret!/0`)
- `server/lib/nebu/compliance/audit_writer.ex` (five allowlist actions + comment)
- `server/config/runtime.exs`, `server/mix.exs` (`test_ignore_filters`)
- `CHANGELOG.md`, `docker-compose.yml`, `deploy/helm/nebu/values.yaml`, `deploy/helm/nebu/templates/secrets.yaml`
- tests (see above): `cache_test`, `boot_posture_test`, `put_validation_test`, `secret_redaction_test`, `no_leak_test`, `secrets_no_leak_integration_test`, `fetch_status_test`, `env_store_test`, `registry_test`, `secrets_immutability_integration_test`

### Change Log

- 2026-10-16: dev-story cycle 0: implemented the secrets foundation (registry, versioned DB store, ENV store, cache + cluster invalidation, audit, reveal + posture guard, migration 000065, runtime wiring, docs); applied the pre-dev test review fixes.

### Test Results

- Focused unit run (`mix test test/nebu/secrets test/nebu/compliance test/nebu/matrix/migrations_grant_test.exs --warnings-as-errors`, elixir:1.20-alpine): **391 passed, 0 failed, 97 excluded** (integration-tagged).
- Full unit suite (`make test-unit-elixir`, 8 runs): **2762 passed, 0 failed, 2 skipped, 1035 excluded** in 6 of 8 runs. The other 2 runs each had exactly 1 failure; one was identified as the pre-existing flaky `Nebu.Workers.MediaScanWorkerKillSwitchTest` ("fail-closed transitions to scan_failed ..." - race in its `on_exit` `GenServer.stop` of an already dead process; passes alone 8/8), the other run's log was not captured. Story 01 baseline: 2484 passed.
- Focused integration run (`mix test --include integration --warnings-as-errors test/nebu/secrets`, elixir:1.19-alpine against a fresh compose project `nebu-secrets-it` with migration 000065 applied, no host ports): **362 tests, 0 failures (1 excluded `:no_repo`)**, all 96 integration tests green; re-run on the dirty DB with seeds 1 / 42 also 0 failures; `test/nebu/secrets test/nebu/compliance test/nebu/matrix/migrations_grant_test.exs test/nebu/release_test.exs` with `--include integration`: 499 tests, 0 failures.
- Boot guard verified end to end in the container: `NEBU_DEPLOYMENT_POSTURE=bogus` and `SECRETS_ALLOW_READ=true` (posture unset) both abort `Nebu.Application.start/2` with a message naming only the variables.

### Cycle 1 (code-review MINOR fixes)

Change log:
- `status/1`: the unreadable-ENV-`_FILE` branch reports `writable?: not env_authoritative?` (ENV owns a secret only when it is first in the chain), so `[Db, Env]` + unreadable `_FILE` + no active DB version is writable and `put/3` is not `:env_authoritative`.
- `Nebu.Secrets.Cache`: the generation is now `System.unique_integer([:positive, :monotonic])` at init AND at every invalidation, so it is monotonic across cache restarts: a snapshot loaded before a crash or an invalidation can never be inserted by the successor.
- `reveal/2`: the `secret_revealed` audit row is written BEFORE the plaintext is returned; a failed audit write (error, raise or exit) yields `{:error, :audit_failed}` and no plaintext. `put/revoke` keep the audit-never-breaks policy. The reveal gate additionally re-checks the posture (`allow_read` AND non-compliance posture, unset counts as compliance -> `{:error, :read_disabled}`); every existing reveal test already configures `posture: "normal"`, so no test contradicted this.
- `Nebu.Secrets.audit/5` (via a private `write_audit/5`) and `Boot.audit_conflicts/0` also catch `:exit`, logging action + name only (no fingerprint).
- `revoke/3`: versions outside the int4 range (> 2_147_483_647), non-integers and values <= 0 are `{:error, :version_not_found}` before any I/O; `aad/2` still accepts every positive integer below 2^64.
- INFO: migration comment about the `REVOKE` corrected (it applies to the owner role too, the owner can re-grant, the trigger is the guarantee); ADR-033 `revoke/2` -> `revoke/3`; Dev Notes now state that an empty or newline-only `_FILE` counts as unset (continues with the next store, not an unreadable file).

Tests added: `put_validation_test` (`[Db, Env]` unreadable `_FILE` writable via a stub store - tagged `:no_repo` because a Repo would really write a version; ENV-first unreadable `_FILE` stays read-only; audit repo that EXITS for put-rejection and `audit/5`; revoke version bounds), `reveal_test` (audit failure and audit exit -> `:audit_failed` without plaintext; compliance/unset posture denies), `cache_test` (stale `{:put, id, old_generation, snapshot}` after kill/restart is rejected, current generation accepted; invalidation bumps the generation).

Test results (cycle 1):
- Focused unit run (`secrets`, `compliance`, `migrations_grant_test`, `--warnings-as-errors`): 402 passed, 0 failed, 97 excluded.
- Full unit suite (`make test-unit-elixir`): 2773 passed, 0 failed, 2 skipped, 1035 excluded.
- Focused integration (`--include integration test/nebu/secrets`, isolated project `nebu-secrets-it`, torn down with `down -v`, image removed): 372 tests, 0 failures, 2 excluded (`:no_repo`); `secrets` + `compliance` + `migrations_grant_test` with `--include integration`, seed 7: 497 tests, 0 failures.

### Cycle 2 (code-review cycle 1 MINORs)

Change log:
- `ExitingRepo` moved from `put_validation_test.exs` into `secrets_test_support.exs` next to `FailingRepo`; `put_validation_test.exs` and `reveal_test.exs` reference `Nebu.Secrets.TestSupport.ExitingRepo`, so `reveal_test.exs` passes alone. The reveal exit test now also asserts the log line `audit write exited`, proving the exit path (not the raise path) is taken.
- Docs drift: `Nebu.Secrets` @moduledoc (audit failure never breaks put/revoke, but `reveal/2` fails closed with `{:error, :audit_failed}`) and the story Dev Notes (reveal bullet incl. posture gate, audit-first and check order; `put` check order now starts with the actor check).
- The `:fresh_store_for_test` cache key needs no extra cleanup: `isolate!/0`'s `on_exit` already resets the cache. No behaviour changes.

Test results: `reveal_test.exs` alone 15 passed; focused unit (secrets, compliance, migrations_grant, `--warnings-as-errors`) 402 passed, 97 excluded; `make test-unit-elixir` 2773 passed, 2 skipped, 1035 excluded, 0 failed (one earlier run had a single unrelated rate-limit flake, `MatrixMutualRoomsTest` 429 vs 400, passing on re-run); focused integration (isolated project, torn down) 372 tests, 0 failures, 2 excluded.
