---
story_id: media-storage-consumes-secrets
title: "media.storage.* reads its credentials from Nebu.Secrets"
epic: secrets-module
status: done
security_review: required
matrix: false
ui: true
created: 2026-10-16
---

# Media storage as first Secrets consumer

Story 3 of the `secrets-module` epic (ADR-033 §7.3). Depends on `secrets-foundation` and
`secrets-admin-ui`. Also delivers the originally deferred oauth-broker follow-up "stored-secret
rule on the storage SAVE path".

## Story

**As** an operator,
**I want** the S3/MinIO access and secret key to be managed as purpose-bound secrets
(`media.storage.access_key_id`, `media.storage.secret_access_key`),
**so that** they are versioned, audited, revocable and no longer part of the storage form.

> **Names (decided):** `media.storage.access_key_id` and `media.storage.secret_access_key`, i.e. the
> S3 vocabulary the cloud consoles and the OpenTofu outputs use, not `StorageConfig`'s internal
> field names (`access_key`, `secret_key`). The ENV forms are
> `SECRETS_VAL_MEDIA_STORAGE_ACCESS_KEY_ID[_FILE]` / `SECRETS_VAL_MEDIA_STORAGE_SECRET_ACCESS_KEY[_FILE]`.

> **Revision 2026-11-15 (state of the code, before this story):** the story was written when the
> legacy variables were still called `NEBU_MINIO_*`. They are now `NEBU_MEDIA_STORAGE_ACCESS_KEY[_FILE]` /
> `NEBU_MEDIA_STORAGE_SECRET_KEY[_FILE]` (`server/config/runtime.exs`, `StorageConfig.env_credentials/1`,
> `docker-compose.yml`, `docs/architecture/07-deployment.md`), and the OpenTofu examples are in this repo
> (`deploy/tofu/examples/{stackit,upcloud}/cloud-init.tftpl`). Wherever the text below says `NEBU_MINIO_*`
> it means these names. `StorageConfig` also enforces a credential-to-target binding today
> (`:secret_required`, `env_credentials_apply?/2`, "a signed request only ever goes out with credentials
> meant for its host"); the owner decided to **keep that guarantee** (AC9).

## Acceptance Criteria

**AC1: Registered secrets.** `media.storage.access_key_id` and `media.storage.secret_access_key` are
registered in `Nebu.Secrets.Registry` as `required` secrets of type `:string` (module `media`,
function `storage`). The production registry contains them; the boot validation still passes
for an installation whose ENV provides both.

**AC2: Read path.** `Nebu.Media.StorageConfig.get_for_connection/0`, `request_target/0` and the
credential part of `test_connection/1` obtain the credentials via `Nebu.Secrets.fetch/1`
(`Secret.expose/1` only at the signing / connection call). The `*_encrypted` columns and the
`NEBU_MEDIA_STORAGE_ACCESS_KEY[_FILE]` / `..._SECRET_KEY[_FILE]` reading are no longer consulted.
`get/0` keeps returning masked values only (or status, see AC4). The ETS cache never holds a
decrypted value (it holds neither a `%Secret{}` nor a plaintext).

**AC3: Save path.** `StorageConfig.upsert/2` no longer accepts or persists credentials. A caller
that passes `access_key` or `secret_key` gets `{:error, :use_secrets_module}` (nothing written,
nothing audited). `:secret_required` and `:key_pair_required` no longer exist. Non-secret fields
(endpoint, bucket, region, use_ssl, prefix template, archive bucket, ...) behave as before,
including the endpoint validation and the SSRF guard.

**AC4: Form.** The storage settings form (`/admin/media/settings`) shows the **status** of both
credentials (source `env`/`db`, version, set/unset, "bound to the current target" yes/no, see
AC9) with a deep link to `/admin/secrets`, instead of input fields. "Test connection" uses the
currently resolved credentials and its result never echoes them. The page keeps the
accessibility conventions of the admin UI (labels, status not by colour alone).

**AC5: One-shot migration.** An idempotent step (it needs SecretBox and the Secrets store, so
an Elixir function, not plain SQL; it runs as a supervised `restart: :temporary` Task right after
`Nebu.Repo` in `Nebu.Application`, like `Nebu.Secrets.Boot.audit_conflicts/0`, with bounded DB
retries, on every boot; NOT in `Nebu.Release.migrate/0`, which starts no Repo) copies existing
`access_key_encrypted` / `secret_key_encrypted` values, decrypted with the at-rest key, into
`secrets` / `secret_versions` as version 1 (re-encrypted under SecretBox v2 with the Secrets AAD),
for an installation that has DB-stored credentials and no version yet. Re-running is a no-op.
A value that cannot be decrypted is skipped with a log line that names the secret and the
reason, never a value; the import never aborts the boot. When both an ENV value and
a DB value exist, nothing is copied for that secret (ENV stays authoritative, ADR-033). The old
columns are kept and marked deprecated (column comment) for one release; they are dropped in a
follow-up. The import writes an audit row per copied secret (actor `system:secrets_migration`).

**AC6: No compatibility aliases.** `NEBU_MEDIA_STORAGE_ACCESS_KEY[_FILE]` /
`NEBU_MEDIA_STORAGE_SECRET_KEY[_FILE]` are removed from `server/config/runtime.exs`,
`StorageConfig` (including the env reader seam) and every consumer. The deployment templates in
this repo (`docker-compose.yml`, `deploy/tofu/examples/*/cloud-init.tftpl`, `Makefile` / `make setup`
if it needs it, `docs/architecture/07-deployment.md`) use `SECRETS_VAL_MEDIA_STORAGE_*` (`_FILE` with a
path under `/run/secrets`). The release note (`CHANGELOG.md`) lists the exact variable renames
for installations whose scripts live outside this repo.

**AC7: Fail closed.** If a credential is unset or unreadable at connection time, media
upload/download returns the same failure class as today's missing credentials
(`:storage_credentials_missing` / `:storage_credentials_unreadable` at the `request_target/0`
level); the error never names or echoes a value.

**AC8: Audit/log hygiene.** Credential changes are audited by the Secrets module (not by
`StorageConfig`); `StorageConfig`'s own audit/log lines keep their no-secrets guarantee, and
`media_storage_config_updated` audit rows no longer mention credentials.

**AC9: Credentials stay bound to their target (owner decision 2026-11-15).** The guarantee "a
signed request only ever goes out with credentials meant for its host" is kept:
1. When `upsert/2` changes `endpoint` or `use_ssl` versus the effective value, `StorageConfig`
   records the change time on the `media_storage_config` row (new nullable column, new migration).
2. Credentials that come from a **DB version** apply to the stored target only if both active versions
   were created at or after that time (or no change was ever recorded). Otherwise `request_target/0`
   returns `{:error, :storage_credentials_missing}` and the form status says "set the credentials
   again for the new target".
3. Credentials that come from the **environment** (`SECRETS_VAL_MEDIA_STORAGE_*`) apply only to the
   environment's own target (`NEBU_MEDIA_STORAGE_ENDPOINT` / SSL), exactly as `env_credentials_apply?/2`
   does today: a row that points to another target never gets them.
4. `test_connection/1` against a candidate endpoint that is not the stored target never sends the
   stored credentials (the candidate has none, and the form no longer carries credential fields):
   it answers with a clear "set credentials for this target first" reason without a request, or
   tests only the stored target.
5. `Nebu.Secrets` gets the minimum API needed for (2) (for example the creation time of the active
   version in `status/1`'s result), without a path that returns a value.

## Out of scope

`admin.oidc.client_secret`, mTLS/CA PEM types, dropping the deprecated columns, the compliance
login (reveal/history stay unreachable until `compliance-admin-login`).
