# ADR-033: Secrets Module — Purpose-Bound, Versioned, Audited Secret Storage

## Status

**Accepted** — 2026-10-16 (proposed 2026-10-15; the five open questions were decided by the
owner on 2026-10-16, see *Decisions on the open questions*)

Builds on: ADR-018 (no domain model — inline SQL), ADR-020 (Public-API rule, cluster-aware
cache propagation), ADR-022 (DB-backed configuration, no env-based configuration),
ADR-027 (media config table — first secrets in `server_config`-style tables), ADR-031
(DB-level immutability pattern for the version ledger). Relates to: ADR-012 (no real credentials
in the upstream repo), ADR-023 (deployment postures: compliance vs. normal).

Raised by the owner while closing the oauth-broker epic follow-up "stored-secret rule on the
storage SAVE path" — deliberately **not** folded into that epic.

## Context

Nebu handles secrets in several unrelated ways today:

| Secret | Where it lives | How it is protected |
|---|---|---|
| Media storage `access_key` / `secret_key` | `media_storage_config.*_encrypted` (+ env fallback `NEBU_MEDIA_STORAGE_ACCESS_KEY` / `_SECRET_KEY`, `*_FILE`; formerly `NEBU_MINIO_*`) | `Nebu.Web.SecretBox` (AES-256-GCM) |
| OIDC client secret | `server_config` (bootstrap wizard) | `Nebu.Web.SecretBox` |
| OIDC refresh tokens | `matrix_sessions` | `Nebu.Web.SecretBox` (session data, **not** a managed secret) |
| Root key `NEBU_INTERNAL_SECRET[_FILE]` | env / file | plain (it is the KEK for `SecretBox`) |
| PII server key (`:signature, :pii_encryption_key`) | Application env | plain |

Each feature re-implements the same concerns ad hoc: *how is the value entered* (own form
field, own masking rule), *how does ENV interact with the DB value* (precedence is different
per feature — see `Nebu.Media.StorageConfig.resolve_secret/5`), *who may read it back*, *is the
change audited*, *can a bad change be reverted*. Upcoming needs make this worse: **mTLS client
certificates and CA keys** (PEM material, with expiry), and operators in the regulated target
market (Kommunen / Behörden, ADR-023 compliance posture) who will ask "who changed this
credential, when, and can we prove nobody can read it back?".

Two design directions were considered and one rejected early (see *Alternatives*): a global
secret store where other forms **pick a secret from a dropdown**. It couples every form to a
global namespace, lets any admin bind any secret to any purpose, and makes "what is this secret
allowed to be used for" unanswerable.

## Decision

Introduce a **Secrets module** — `Nebu.Secrets` — as shared infrastructure (like
`Nebu.Compliance`) that is the **only** place where managed secrets are stored, resolved,
rotated and audited. Features consume secrets by **purpose-bound name**; they never see a
secret picker, a ciphertext column, or an ENV variable.

### 1. Purpose-bound names, declared in code

A secret is identified by exactly **three parts**: `module.function.name`, e.g.
`media.storage.secret_access_key`, `admin.oidc.client_secret`, `mtls.upstream.client_key`.

- `module` — the owning domain (`media`, `admin`, `mtls`, …): `[a-z0-9]+`, **no `_`/`-`**.
- `function` — what the secret is used for within that domain: `[a-z0-9]+`, **no `_`/`-`**.
- `name` — the rest: `[a-z0-9]+([_-][a-z0-9]+)*`. Underscores **and** hyphens are allowed in
  the name; the convention is `_` (more readable), `-` is accepted.

Names are **declared in a compile-time registry** (`Nebu.Secrets.Registry`), contributed by the
owning domain module: name, type (`:string` | `:pem`), max size, human label, **`required`**
(mandatory secrets can never end up unset, see §2), optional `required_by` module. A secret can only be created/updated for a **registered** name; there is
no free-form name entry and no dropdown in other forms. The owning feature's admin form shows
the secret's *status* (set / unset / source / version / expiry) and links to the Secrets page
for the actual write.

Consequence: "what may this secret be used for?" is answered by the name itself, and an
admin cannot rebind e.g. a media credential to a different consumer.

### 2. Storage: versioned, append-only

```
secrets          (name PK, type, active_version, created_at)
secret_versions  (name FK, version, ciphertext, fingerprint, created_by, created_at,
                  revoked_at NULL, revoked_by NULL, not_after NULL,
                  PRIMARY KEY (name, version))
```

- **Setting a value creates a new version**; versions are never updated in place. Only
  `revoked_at/by` may be written afterwards (DB trigger, same immutability pattern as ADR-031).
- **Revoke** marks a version revoked and re-activates the newest non-revoked predecessor
  ("changes are tracked and revocable"). **A secret is never deleted.** Secrets are mandatory
  for the features that own them, so removal makes no sense — the operation is *change*
  (new version) or *revoke back to the previous version*. Revoking the only remaining version
  of a `required` secret is rejected.
- `fingerprint` = keyed HMAC-SHA256 of the plaintext, truncated to 16 lower-hex chars (lets
  operators confirm "is this the value I think it is?" without reveal; the key makes a stored or
  displayed fingerprint useless for an offline guess of a low-entropy secret, see section 7). `not_after` is
  extracted from PEM certificates for expiry warnings.
- Ciphertext via `Nebu.Web.SecretBox` — **no second crypto path** (ADR-027 precedent). The
  blob gets a **key-id prefix** so the KEK can be rotated without a flag day. This
  ("SecretBox v2": key id / AAD / HKDF) was **deferred** by the oauth-broker epic and is
  therefore **Story 0 of this epic** (§7). The AAD binds a ciphertext to its secret name +
  version, so a ciphertext cannot be copied to another secret row.

### 3. Resolution chain and ENV overlay

`Nebu.Secrets.fetch(name)` resolves through an ordered list of **stores** behind a behaviour
(`Nebu.Secrets.Store`): v1 ships `Env` and `Db`; a Vault/KMS store is a later drop-in, no
consumer changes.

**ENV store.** A variable `SECRETS_VAL_<MODULE>_<FUNCTION>_<NAME>` provides a secret. The
variable is split on `_` and read **positionally**:

| Part | `SECRETS` | `VAL` | `MODULE` | `FUNCTION` | `NAME` |
|---|---|---|---|---|---|
| Index | 1st | 2nd | **3rd** | **4th** | **everything after** (any number of further `_`) |

`SECRETS_VAL_MEDIA_STORAGE_SECRET_ACCESS_KEY` → `media.storage.secret_access_key`.
Because `module` and `function` may not contain `_` (§1), this parse is **unambiguous** — the
rule the owner set is: 3rd part = module, 4th part = function, the rest (underscores
included) = name.

- Hyphens cannot appear in an env variable name, so a registered `name` containing `-` is
  addressed with `_` in the variable. The registry validation test rejects two registered
  names that collide after `-` → `_` normalisation, so the lookup stays unambiguous.
- `SECRETS_VAL_<…>_FILE` (path to a file, trailing newline stripped) is supported for
  Docker/K8s secret mounts, mirroring the existing `NEBU_MEDIA_STORAGE_*_KEY_FILE` convention (formerly `NEBU_MINIO_*_FILE`). Because
  that suffix would be read as part of `NAME`, the `_FILE` form is matched **only if** the
  stripped name resolves to a registered secret.
- A `SECRETS_VAL_*` variable that maps to **no registered secret** is ignored with a startup
  warning that logs the variable **name only**.

**Precedence.** ENV wins by default (IaC/GitOps deployments stay authoritative);
`SECRETS_ALLOW_ENV_OVERWRITE` **defaults to `false`**. Setting it to `true` is an **explicit ops
decision** and enables the intended workflow "seed the initial secrets via ENV (OpenTofu),
then manage them only through the admin portal": a DB version then overrides the ENV value.
When ENV is authoritative, the admin page shows the secret as **"set by environment —
read-only"** and rejects writes with a clear reason (never a silent no-op).

This is consistent with ADR-022: that ADR removed *configuration* from ENV; `SECRETS_VAL_*`
carries **secret values only**, never behaviour or endpoints, and has no wizard/UI twin that
could drift against it.

### 4. Access control, read lockdown, roles

- **Write-only by default.** The admin UI never displays a stored value (masked, status +
  fingerprint only), as `StorageConfig` does today.
- **Roles** (existing `admin` / `compliance` mapping): `admin` may create new versions;
  `compliance` may view history/fingerprints/audit and **revoke** to the previous version.
  There is **no purge/delete** (§2), hence no two-eyes gate in v1.
- **Reveal** (`Nebu.Secrets.reveal/2`, `compliance` only) is an audited convenience for
  **non-sensitive environments** (e.g. local development), **disabled unless
  `SECRETS_ALLOW_READ=true`** (default `false`). With `false` there is no code path that returns
  a plaintext to any HTTP/LiveView caller — only in-process consumers via `fetch/1`.
  **In the compliance posture (ADR-023) `SECRETS_ALLOW_READ=true` is rejected at boot**
  (fail closed: the application refuses to start).
- **Fail closed:** no KEK configured → `set`/`fetch` raise before any DB I/O (current
  `SecretBox` behaviour is retained).

### 5. Public API and layering (ADR-018 / ADR-020)

`Nebu.Secrets` is the **single public-API module**: `fetch/1`, `status/1`, `put/3`, `revoke/3`,
`list/0`, `reveal/2`. SQL is inline in that module and its private helpers (ADR-018); no
repository layer. Other domains call **only** `Nebu.Secrets.fetch/1`.

- `fetch/1` returns `{:ok, %Nebu.Secrets.Secret{}}`. The struct implements `Inspect`/`String.Chars`
  redaction; the plaintext is obtained only via `Secret.expose/1` at the call site that needs it
  (e.g. building the S3 client) — keeps values out of crash reports, `inspect/1`, and logs.
- **Cluster:** an ETS cache holds **ciphertext/raw store results only** — never plaintext
  (same rule as `Nebu.Media.Config`). Writes invalidate cluster-wide via `pg` (ADR-020/022).
  Decrypt happens per `fetch/1`.

### 6. Audit

Every `put`, `revoke`, `reveal`, rejected write (ENV-locked) and **ENV/DB conflict
detected at boot** is written through `Nebu.Compliance.AuditWriter.log/7` with secret **name +
version + fingerprint** — never the value, never the ciphertext. (No Sensitive Data in Logs
Law: neither logs, telemetry, nor audit metadata may carry plaintext, and — for secrets stored
here — also not the fingerprint in debug logs.)

### 7. Rollout and migration

Phased so no existing deployment breaks:

0. **SecretBox v2:** key id prefix, AAD (secret name + version), HKDF key derivation, with
   read-compatibility for existing v1 blobs (`StorageConfig`, OIDC client secret, refresh
   tokens keep decrypting). Deferred from the oauth-broker epic; prerequisite for everything
   below.
1. **Foundation:** migration (`secrets` + `secret_versions` + immutability trigger — the
   migration number is taken at implementation time, the oauth branch reserves `000044`–`000047`),
   `Nebu.Secrets`, registry, `Env`/`Db` stores, audit, cache + `pg` invalidation, boot-time
   posture check for `SECRETS_ALLOW_READ`. No consumers yet.
2. **Admin UI:** Secrets page (list/status, set, revoke, history; role-gated). Reveal behind
   `SECRETS_ALLOW_READ`.
3. **First consumer — `media.storage.*`:** `Nebu.Media.StorageConfig` reads `access_key` /
   `secret_key` via `Nebu.Secrets.fetch/1`; its form shows status instead of fields. A one-shot,
   idempotent migration moves `*_encrypted` columns into versions (original columns retained
   one release for rollback, then dropped). It runs on every boot, is idempotent, and never
   imports once the storage target has been changed (`target_changed_at` set): the legacy
   columns then predate the change. Two nodes booting together serialize on an advisory lock.
   The import reads the `media_storage_config` row `FOR SHARE` inside its advisory-locked transaction, and
   `StorageConfig.upsert/2` decides "the target changed" in SQL inside the same `INSERT ... ON CONFLICT DO
   UPDATE` (a `CASE` on the stored endpoint / Use SSL), so a racing save can never leave `target_changed_at`
   `NULL` after the target changed. After a credential was imported and read back with the same value, the
   matching v1 column (`access_key_encrypted` / `secret_key_encrypted`, nullable TEXT, no migration) is set to
   `NULL` in the same transaction; a `NULL` column means "already imported". **Heap residue:** PostgreSQL does
   not overwrite the old tuple on `UPDATE`: the dead tuple keeps the old (v1, empty-AAD) ciphertext in the table
   heap (and in WAL and backups made before) until `VACUUM` reclaims it, so nulling reduces the exposure but is no
   secure erase. The columns themselves are dropped in a follow-up release.
   **No compatibility aliases:** the legacy `NEBU_MEDIA_STORAGE_ACCESS_KEY[_FILE]` /
   `NEBU_MEDIA_STORAGE_SECRET_KEY[_FILE]` variables (earlier `NEBU_MINIO_*`) are removed
   outright; the single known installation (UpCloud) is switched to
   `SECRETS_VAL_MEDIA_STORAGE_*` in its OpenTofu scripts in the same release.

   **Target binding (AC9 of the story).** A signed request only goes out with credentials meant
   for its host. An ENV credential applies only to the environment's own target
   (`NEBU_MEDIA_STORAGE_ENDPOINT` / `_USE_SSL`); a database version applies to a saved target
   only if it was created at or after the last recorded target change
   (`media_storage_config.target_changed_at`, written with the database's `clock_timestamp()`, whereas
   `secret_versions.created_at` is `now()`, the start of the writing transaction: a save that waited for the import's
   row lock must record a time later than the credential the import committed, which the transaction-start `now()`
   would not guarantee). Test Connection
   never sends the stored credentials to a candidate that is not the stored target.
   **Known residual:** while no target change was ever recorded (no saved endpoint), a database
   credential set on `/admin/secrets` keeps applying after the operator changes the environment's
   endpoint. The environment is operator-controlled, the threat the binding closes is an admin
   acting through the UI, and treating those versions as unbound would break "seed via ENV, then
   manage in the portal".
4. **Follow-ups (separate stories, in order):** `admin.oidc.client_secret`; mTLS/CA PEM types
   with expiry warnings.

#### SecretBox v2 rollout and root-secret rotation (story `secretbox-v2`)

**Rollout (accepted risk, owner decision 2026-10-16).** `SecretBox.encrypt/1,2` writes v2
blobs (`v2.<kid>.<hex>`) from the first release that contains it; there is no "read v2 but
write v1" transition release and no write flag. Consequences:

- **No rolling upgrade or downgrade across this version.** Old nodes cannot read v2 blobs.
  Stop all nodes of the old version before starting the new one.
- **After a rollback** the v2 blobs written meanwhile are unreadable by the old version.
  Per location: the MinIO/S3 storage credentials must be re-saved in the Admin UI (until
  then the old `StorageConfig` falls back to the env/default credentials with only a log
  warning, no UI error); Matrix
  session refresh tokens re-encrypted as v2 fail to decrypt in `/refresh`, which is treated
  as a confirmed failure (401), so users must log in again; the admin session-cookie refresh
  token (`Nebu.Admin.Auth`) is a v2 blob too, so admins must log in again; an OIDC client
  secret stored as v2 by the bootstrap wizard on the new version decrypts to `""` on the old
  version (admin OIDC login and Matrix SSO break) - re-run the bootstrap wizard or restore
  `server_config.oidc_client_secret` from a pre-upgrade backup. Blobs that were never
  rewritten stay v1 and keep working.
- All call sites share one crypto path: refresh tokens (`Nebu.Matrix.Session.RefreshWorker`,
  `Nebu.Matrix.HttpPublic`), the admin OIDC client secret (`Nebu.Admin.BootstrapLive.encrypt_secret/1`
  / `decrypt_secret/1`, which delegate to `SecretBox`) and `Nebu.Media.StorageConfig`.

**Rotation runbook** (keyring = current `NEBU_INTERNAL_SECRET[_FILE]` + previous secrets in
`NEBU_INTERNAL_SECRET_PREVIOUS[_FILE]`, newline- or comma-separated; unset = no change in
behavior). The `_FILE` variants take precedence over the plain env variables
(`NEBU_INTERNAL_SECRET_FILE` over `NEBU_INTERNAL_SECRET`; `NEBU_INTERNAL_SECRET_PREVIOUS_FILE`
over `NEBU_INTERNAL_SECRET_PREVIOUS`), so edit the source that is actually in effect -
otherwise the old key can silently drop out of the keyring. A v2 blob selects its key strictly by key id (`kid`); a v1 blob has no `kid` and is
tried against the current key, then each previous key.

0. **Pin the admin session key:** set `NEBU_ADMIN_SECRET_KEY_BASE` explicitly **before**
   rotating. If it is unset, `config/runtime.exs` derives the admin `secret_key_base` from
   `NEBU_INTERNAL_SECRET_FILE`; rotating the root secret would then invalidate admin
   sessions/LiveView tokens and cause cookie mismatches between nodes. Note that setting
   it to a new random value itself invalidates admin sessions once. To avoid a forced admin
   re-login, set it to the value currently derived: the **upper-case** hex SHA-512 of the
   `NEBU_INTERNAL_SECRET_FILE` contents after trimming leading/trailing whitespace (only the
   file is used for the derivation, never the plain `NEBU_INTERNAL_SECRET`), e.g.
   `printf '%s' "$(cat "$NEBU_INTERNAL_SECRET_FILE")" | openssl dgst -sha512 -r | cut -d' ' -f1 | tr a-f A-F`.
   Otherwise expect one admin re-login.
1. **Distribute:** add the NEW secret to the keyring of **every node first**, as a
   *previous* secret (append it to the existing `NEBU_INTERNAL_SECRET_PREVIOUS[_FILE]`
   entries; keep earlier ones), keeping the old one as current. Roll out. Invariant: **every
   node must have the new key in its keyring (as previous or current) before any node uses it
   as current**, otherwise a node cannot read what another node already wrote.
2. **Switch:** set `NEBU_INTERNAL_SECRET[_FILE]=<new>` and prepend the old secret to the existing
   `NEBU_INTERNAL_SECRET_PREVIOUS[_FILE]` list (keep earlier entries; edit whichever of the
   plain/`_FILE` variants is in effect). From now on all writes use the
   new `kid`; every blob under the old key still decrypts.
3. **Migrate (no bulk tooling yet):** `SecretBox.rewrap/2` exists as a library helper, but
   this release ships no rewrap task and no way to list which `kid` stored blobs carry.
   Blobs move to the new key per location: storage credentials by re-saving them in the Admin
   UI; the OIDC client secret by re-running the bootstrap wizard; Matrix refresh tokens lazily
   when the session is refreshed; the admin cookie refresh token on its next refresh.
4. **Retire - not yet supported:** removing the old secret from `…_PREVIOUS` is only safe once
   follow-up migration tooling can verify that no blob still carries the old `kid` (or is a v1
   blob under the old secret). Until then keep old secrets in the keyring. A blob whose `kid`
   is not in the keyring fails closed (`{:error, :decrypt_failed}`; no fallback guessing).

A configured but unreadable `NEBU_INTERNAL_SECRET_PREVIOUS_FILE` fails closed: decrypt/rewrap
raise a `RuntimeError` naming only the variable (never the path or content). `StorageConfig`
rescues that and degrades to the env/default credentials with a log line naming only the
variable.

**Explicitly out of scope:** `NEBU_INTERNAL_SECRET` (it is the KEK and must exist before the
DB is readable — it stays ENV/file), OIDC refresh tokens and other per-session credentials
(session data, not operator-managed secrets), the PII server key (separate key-management
concern), and an actual Vault store (the behaviour only leaves room).

#### AAD adoption, compromise case and rollout (story `secretbox-aad-adoption`)

**AAD adoption.** Every SecretBox ciphertext outside `secrets` / `secret_versions` is now bound
to its location with `SecretBox.aad_for/2` (a length-prefixed, injective encoding built by
`SecretBox` itself; call sites never concatenate AAD): Matrix session refresh tokens to
`("matrix_sessions.oidc_refresh_token", [user_id, device_id])`, the admin cookie refresh token to
`("admin.session.oidc_refresh_token", [sub])`, the OIDC client secret to
`("server_config.oidc_client_secret", ["oidc_client_secret"])`. A blob copied to another row,
session or domain no longer decrypts. Legacy blobs (v1, v2 without AAD) stay readable at their own
location for **one release** through a per-location `legacy_*` fallback and are re-written
AAD-bound on the next natural write (refresh rotation, worker extend, cookie refresh, bootstrap
re-save); there is no bulk migration job. `SecretBox.rewrap/2` only rewraps a v1 blob under a
non-empty target AAD with the explicit `legacy: true` option.

**OAuth broker (story `oauth-modules-aad-binding`).** The OAuth modules are bound to their rows too:
`oauth_signing_keys.private_jwk_enc` to `("oauth_signing_keys.private_jwk_enc", [kid])`,
`oauth_authz_requests.idp_code_verifier_enc` to `("oauth_authz_requests.idp_code_verifier_enc", [state_hash])`,
`oauth_account_login_requests.idp_verifier_enc` to `("oauth_account_login_requests.idp_verifier_enc", [state_hash])`.
The IdP refresh token travels (consent row `oauth_consent_requests.idp_rt_enc`, code row `oauth_codes.idp_rt_enc`,
copied unchanged) under `("oauth.idp_refresh_token.pending", [user_id, device_id, client_id])`; the row keys of
those hops differ, so they cannot be the AAD. `Nebu.Matrix.oauth_issue_session` opens it under that AAD and
re-seals it under `("matrix_sessions.oidc_refresh_token", [user_id, device_id])` in the transaction of the
`matrix_sessions` INSERT, and the refresh rotation (`Nebu.Matrix.OAuthSession`) writes under the same AAD. The
AC1 scan allowlist holds only `secret_box.ex` and `secrets/migration/storage_credentials.ex`. The legacy read
window for these columns (`legacy_decrypt_session_rt` and the other per-location `legacy_*` fallbacks,
`SecretBox.decrypt_legacy/2` logs only the column) stays for one release; removal condition: zero no-AAD blobs
left in the OAuth columns (read-only count), then the fallbacks are removed in a later story.

*Behaviour change (CI gate, cycle 1):* issuing a session for a code that carries an IdP refresh token now needs the
SecretBox key at issuance (the token is opened under the pending AAD and re-sealed in the INSERT transaction); before,
the ciphertext was copied verbatim without decrypting. Without the key the token endpoint fails closed with 503 and
Retry-After (no session row, no token in the body, logs or error terms), the same as an unavailable signing key. A code
without an IdP refresh token (`idp_rt_enc` NULL) still issues without the key. A blob bound to another user, device or
client answers `invalid_grant`.

**Keyring hygiene.** Every root/previous secret source is trimmed by one normaliser; the previous
list is split on `,` / newline for both `NEBU_INTERNAL_SECRET_PREVIOUS` and
`NEBU_INTERNAL_SECRET_PREVIOUS_FILE`. The server refuses to boot (`Nebu.Application.validate_keyring!/0`)
on an unreadable `_FILE`, a current secret containing a comma or newline, or any current/previous
secret shorter than 32 bytes; the error names only the variable and the rule.

**Rotation does not cover the compromise case.** The rotation runbook above protects against
routine key aging, not against a leaked key: while a leaked secret stays in
`NEBU_INTERNAL_SECRET_PREVIOUS[_FILE]` it still opens, and whoever holds it can forge blobs the
server accepts (a forged blob under that `kid` is indistinguishable from a genuine one). Rotation
therefore gives no protection against a compromised key. Compromise procedure: (1) remove the
leaked key from the keyring entirely (current and every PREVIOUS source) and roll out a new
current secret; (2) force re-entry of everything that was protected by it: re-save the storage
and Secrets-module credentials in the Admin UI, re-run the bootstrap wizard (OIDC client secret),
and invalidate all sessions (users and admins log in again; set a new `NEBU_ADMIN_SECRET_KEY_BASE`
to invalidate admin cookies, delete the rows of `matrix_sessions`); (3) rotate the
credentials the leaked key protected at their issuers (IdP client secret, object store keys).

**Rollout (accepted risk, repeated from `secretbox-v2`).** There is no rolling downgrade: nodes of
the previous version cannot read AAD-bound blobs written after this release. After a rollback,
per location: Matrix users log in again (refresh fails as a confirmed 401), admins log in again
(cookie refresh token), and the OIDC client secret decrypts to `""` on the old version, so re-run
the bootstrap wizard or restore `server_config.oidc_client_secret` from a pre-upgrade backup.

**Fingerprint key and rotation (story `secret-fingerprint-hmac`, SEC Gate 2 MEDIUM #1).** The
fingerprint is a keyed HMAC-SHA256, never an unsalted hash. Its key is derived with HKDF-SHA256
(empty salt, purpose label `nebu.secrets.fingerprint.v1`) from each SecretBox keyring secret
(`SecretBox.derive_keys!/1`): never the raw root secret and never a SecretBox encryption key
(different HKDF `info`). It is deterministic per installation, so the ENV-versus-database
comparison keeps working. `Nebu.Secrets.fingerprint/1` always uses the CURRENT key;
`Nebu.Secrets.fingerprint_matches?/2` tries every keyring key (current and
`NEBU_INTERNAL_SECRET_PREVIOUS`), so `Secrets.Boot` reports no `secret_env_conflict` for an
identical value across a root-secret rotation. A key removed from the keyring (compromise
procedure) no longer matches: one `secret_env_conflict` audit per affected secret is accepted
and expected (written once, see "Conflict audit is written once" below). No migration and no row rewrite (the trigger forbids it): the secrets module was
not released before this change, so no production row carries the old SHA-256 fingerprint; a
development database with older fingerprints shows a one-time `secret_env_conflict` per secret
or is reset.

**Purpose separation (bug run `secrets-followups-hardening`).** `SecretBox.derive_keys!/1` and
`derive_current_key!/1` reject (`ArgumentError`, a message naming only the rule) every purpose that
starts with the SecretBox encryption-key info prefix (`"nebu.secretbox.v2:"`, one constant in
`secret_box.ex`), so a caller can never obtain a SecretBox encryption key through the derivation
API. The fingerprint purpose `nebu.secrets.fingerprint.v1` is unaffected.

**ENV-only installations without a root secret.** `NEBU_INTERNAL_SECRET` may be absent
(`SecretBox.validate_keyring!/0` allows it) when every secret comes from the ENV store. Then
`fetch/1` and `status/1` still serve the ENV value and the fingerprint is simply absent (`nil`;
the Secrets page shows a dash): the ENV store uses the non-raising `Nebu.Secrets.fingerprint_or_nil/1`,
while `fingerprint/1` itself stays strict (raises without a keyring). Everything that needs a
keyring stays fail-closed: `put/3` raises before any database I/O, and `fetch/1` / `reveal/2` raise
before the database store is read (a DB value cannot be decrypted without a key). Without a keyring
there is no readable DB version, so `Secrets.Boot` has nothing to compare. `reveal/2` of an ENV value
without a keyring succeeds and its `secret_revealed` audit row carries `fingerprint: nil`. The media
settings page (`StorageConfig.credentials_status/0`) reports such an ENV credential as `:set`: a nil
fingerprint alone no longer means "unreadable", `Secrets.fetch/1` decides; only a credential that
cannot be read (unreadable `_FILE`, store failure) is `:unreadable`.

**Conflict audit is written once.** `Secrets.Boot.audit_conflicts/0` writes the
`secret_env_conflict` row once per `(secret name, DB version, ENV fingerprint)`: before writing it
looks for an existing row with that triple in `audit_log` (the audit trail is the durable memory:
no migration, no in-memory state, queried only when a conflict was actually detected, so the
no-conflict boot costs nothing extra). A new DB version or a different ENV value is a new
conflict and is audited once more; so is a conflict whose earlier rows were removed by the audit
retention purge. After a key was removed from the keyring the stored fingerprint of the active DB
version matches no key; that conflict is now audited once (per root-secret rotation: the ENV fingerprint
is computed under the current key, so a rotation while the conflict lingers audits it once more; two
nodes booting at the same moment can both write it, the check-then-insert is not locked), and stays
visible on the Secrets page / in the audit log. Cost: `audit_log` has no index on `action` / `target_id` /
`metadata`, so the lookup is one sequential scan per conflicting secret per boot; if it fails (for example
a Repo timeout on a very large audit log) the failure class is logged and the row is written anyway
(audit completeness wins over noise). Remedy: set a new version through the Secrets page (it is fingerprinted
under the current key) or remove the ENV variable.

The dedup lookup is scoped to the Boot actor (`actor_user_id = 'system:secrets'`) and the audit target type
`secret`, so an unrelated row with the same metadata (another actor, another target type) never suppresses the
conflict row. A recurring ENV value flip (A -> B -> A) is audited only once per `(secret, DB version, ENV
fingerprint)`: the flip back to A finds the first row and writes no second one; the remedy stays "set a new
version" (a new version is a new triple). When no root secret is configured (no keyring) while the database holds
stored secrets, the conflict check stays skipped (the ENV fingerprint is `nil`, nothing to compare) and
`Secrets.Boot` logs ONE value-free warning per boot (a count of stored secrets only: no name, no value, no
fingerprint), so a removed keyring does not stay silent.

Because the key is derived from the keyring, fingerprints are comparable only under the same
keyring key (one key epoch): after a root-secret rotation the same value shows a different
fingerprint (`status/1` and new versions under the current key, older history and audit rows under
the old key). There is no offline or local check any more (`sha256sum` of a value no longer
reproduces a fingerprint); "is this the value I think it is?" holds only inside Nebu.

## Consequences

**Positive**

- One answer to "where is secret X, who can change it, who changed it, can we undo it".
- Purpose-bound names remove the dropdown-misbinding class of errors and make audits legible.
- ENV overlay keeps IaC deployments first-class without a second wizard-vs-env drift problem.
- Vault/KMS becomes a store plug-in, not a rewrite.

**Negative / costs**

- Another admin surface and another migration to maintain; the registry must be kept in sync
  with the consumers (mitigated by a test that every `fetch/1` literal is registered).
- Per-feature forms lose their inline secret fields: a two-step UX (configure feature, set
  secret on the Secrets page). Mitigation: status + deep link in the feature form.
- The ETS-ciphertext-only rule adds a decrypt per `fetch/1`; acceptable for the call rates
  involved (connection setup, not per-request).
- KEK rotation is only as good as the key-id prefix design; the KEK itself stays an ENV secret
  until a KMS store exists.

## Alternatives considered

1. **Keep per-feature secret handling** (status quo) — cheapest now, but every new feature
   (mTLS, CA keys) re-invents precedence, masking, audit and revocation.
2. **Global secret store with dropdown binding in other forms** — rejected: free rebinding of
   secrets to purposes, global namespace coupling, unanswerable "what is it used for".
3. **Vault/KMS only** — right long-term, but a hard external dependency contradicts the
   self-hosted, minimal-dependency stance (cf. ADR-002); kept as a later store.
4. **Mount-only secrets (K8s/Docker secrets, no DB)** — simplest and safest for IaC, but no
   admin rotation, history, or revocation; covered by the ENV store as one mode of this ADR.

## Decisions on the open questions (owner, 2026-10-16)

1. **SecretBox key id/rotation** — not delivered: the oauth-broker epic explicitly deferred
   "SecretBox key id/AAD/HKDF" and the git history contains no SecretBox v2 work. It becomes
   **Story 0** of this epic (§7).
2. **Purge** — dropped entirely, not merely deferred. Secrets are mandatory for their
   features; the operations are *change* and *revoke to previous version*. No two-eyes gate.
3. **`SECRETS_ALLOW_ENV_OVERWRITE`** — default **`false`**; setting it `true` is an explicit
   ops decision ("seed via ENV initially, manage via the admin portal afterwards").
4. **`NEBU_MINIO_*` aliases** — none; hard cut-over, handled in the OpenTofu scripts of the one
   known installation.
5. **Compliance posture** — `SECRETS_ALLOW_READ=true` is rejected at boot; reveal is only a
   convenience for non-sensitive environments such as local development.
6. **Naming scheme** — `SECRETS_VAL_<MODULE>_<FUNCTION>_<NAME…>` parsed positionally (3rd part
   module, 4th part function, the rest is the name); `module`/`function` carry no `_`/`-`,
   `name` may use `_` (preferred) or `-` (§1, §3).
