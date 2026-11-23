# Bug run: secrets-module storage + boot hardening follow-ups (epic secrets-module)

Source: docs/stories/secrets-module/follow-ups.md, sections "Follow-ups from the `secrets-followups-hardening` bug run" (LOW 1, LOW 2),
"Follow-ups from the SEC Gate 1 review of `media-storage-consumes-secrets`" (LOW 2) and "SEC Gate 2 ... LOW #2". Owner request 2026-11-18 ("mach mit den restlichen follow ups weiter").
NOT in scope (owner decision pending): LOW 3 time-based target binding; media.storage.* deactivation; the 503 question.

## Items

### 1. Boot: value-free warning when the keyring was removed while DB versions exist (secrets/boot.ex ~line 57)
When no root secret is configured but `secret_versions` rows exist, the ENV-vs-DB conflict check is skipped silently (the ENV fingerprint is nil, nothing to compare).
Required: log ONE value-free warning (no secret name list beyond a count, no value, no fingerprint) per boot when `db_rows` is non-empty and the ENV fingerprint is nil. Failing test first
(capture_log, assert the warning and that it contains no secret value or name of a value). The check itself stays skipped.

### 2. Boot: scope the conflict dedup query (secrets/boot.ex ~lines 91-96)
The dedup query for `secret_env_conflict` rows is not scoped to the Boot actor / target type, so an unrelated audit row with the same metadata could suppress the conflict row, and a recurring ENV
value flip (A -> B -> A) is audited only once per `(secret, db version, env fingerprint)`. Required: add `actor_id = 'system:secrets'` (use the module's actor constant) and the target type to the WHERE
clause; test that a foreign-actor row with the same metadata does NOT suppress the conflict row. Document the flip-back behaviour in ADR-033 section 7 (one sentence, keep the "set a new version" remedy).

### 3. StorageConfig.upsert target-changed decision race (SEC Gate 1 media-storage-consumes-secrets LOW 2)
`StorageConfig.upsert/2` reads the row and then writes (no row lock), and the legacy import (`secrets/migration/storage_credentials.ex`) reads `target_changed_at` without a lock, so an import
racing a concurrent save can still see NULL. Required: decide in SQL (a `CASE` on the stored endpoint / use_ssl inside the same `INSERT ... ON CONFLICT DO UPDATE`, or `SELECT ... FOR UPDATE` of
row id 1 inside the save transaction) and read the row `FOR SHARE` inside the import transaction (it already holds the advisory lock). Keep ADR-018 (inline SQL). Test: two concurrent
transactions (save with changed endpoint vs import) never leave `target_changed_at` NULL after the target changed; if a deterministic concurrency test is not feasible, test the SQL decision and say so.

### 4. Null the v1 `media_storage_config.*_key_encrypted` copies after a successful import (SEC Gate 2 LOW #2)
After the credentials are imported into `Nebu.Secrets`, the old-format (v1) ciphertexts stay in `media_storage_config.access_key_encrypted` / `secret_key_encrypted` (check the real column names), and rotating or
revoking in `Nebu.Secrets` never removes these copies. Required: set the columns to NULL in the SAME transaction as a successful import (and only after the import verified); the import stays
idempotent and the legacy read path must not break (a NULL column means "already imported"). First check whether the columns are NOT NULL: if making them NULL needs a migration, STOP and report to the
orchestrator instead of adding one on your own. Also add the heap-residue note (dead tuples keep the old ciphertext until vacuum) to ADR-033 section 7.

## Constraints
No secret values, ciphertexts or fingerprints in logs or error terms. Dev agents run only unit tests: the orchestrator runs the integration suite; still run every integration-tagged test file you touch
in the container with `--include integration` against a fresh private compose project when you can, and say plainly when you could not. Tests must never write `media.storage.*` secret versions into the shared
DB unless the test file already isolates it (append-only table, order-dependent suites). Record every remaining finding in follow-ups.md and mark the items above as FIXED there.
