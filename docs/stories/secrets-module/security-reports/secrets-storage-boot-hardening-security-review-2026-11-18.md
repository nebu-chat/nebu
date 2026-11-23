## Security Review — secrets-storage-boot-hardening (bug run, epic secrets-module)

**Diff scope:** staged diff — `server/lib/nebu/secrets/boot.ex` (keyring-removed warning, dedup scoped to actor + target type), `server/lib/nebu/media/storage_config.ex` (target-change decision moved into SQL `CASE` inside `INSERT ... ON CONFLICT DO UPDATE`, `clock_timestamp()`), `server/lib/nebu/secrets/migration/storage_credentials.ex` (row read `FOR SHARE` in the advisory-locked import tx, read-back verification, NULL of the v1 `*_key_encrypted` copy guarded by the imported ciphertext, cache invalidation after the tx), tests, ADR-033 / 08-concepts / follow-ups docs.
**Date:** 2026-11-18

### Prescan candidates

| Candidate | Decision |
|---|---|
| `storage_credentials.ex:87` SQL interpolates `column` | Dismissed. `@sql_null_copy` is built at compile time from the fixed `@credentials` module attribute (`access_key_encrypted` / `secret_key_encrypted`); `null_copy/2` looks it up with `Map.fetch!` and only the ciphertext is a bound parameter (`$1`). No input reaches the identifier. |

### Findings

| # | Severity | Location | Vulnerability | Remediation |
|---|----------|----------|---------------|-------------|
| 1 | LOW | server/lib/nebu/secrets/migration/storage_credentials.ex:214-240 | Residual v1 ciphertext copies: only a verified import nulls the column; credentials skipped because already versioned / ENV-provided / target changed keep their unbound v1 ciphertext (and every nulled value survives in dead tuples, WAL and backups until vacuum/rotation) | Already tracked in follow-ups.md ("Follow-ups from the secrets-storage-boot-hardening bug run", LOW) and ADR-033 section 7; resolve together with the column drop (drop + table rewrite or null-all-then-VACUUM FULL) |

### Detail

**Finding #1 — Non-imported legacy copies remain** [LOW]
The SEC Gate 2 LOW #2 is closed for the normal import path: the copy is removed in the same transaction only after `put` AND a read-back that returns the identical value, guarded by `WHERE col = <imported ciphertext>`, so a concurrently changed column is never touched and no unverified credential loses its only copy. For the skip paths the v1 ciphertext stays (never read by any code path: grep of `server/lib/nebu/media` finds no reader of `*_key_encrypted`). Exploitation requires DB read access plus the v1 SecretBox key, i.e. the same position that already reads `Nebu.Secrets`; the only extra exposure is that a credential revoked/rotated in `Nebu.Secrets` survives here. No direct exploit path. Tracked; close with the column drop.

### Verified (no finding)

- **Boot warning (item 1):** static literal plus `map_size(db_rows)` only; no secret name, value or fingerprint. `SecretBox.keyring_available?/0` is a pure ENV check; any raise is inside the existing `rescue` (logs the struct name only).
- **Dedup scoping (item 2):** all five values are bound parameters; `actor_user_id = 'system:secrets'` and `target_type = 'secret'` match what `Nebu.Secrets.audit/5` writes (`@audit_target "secret"`), so genuine rows still dedup and a foreign-actor row can no longer suppress a conflict row. Flip-back (A->B->A audited once) documented in ADR-033 section 7; it is an audit-completeness trade-off, not a suppression primitive (an attacker able to write `audit_log` rows as `system:secrets` already owns the DB).
- **Target change in SQL (item 3):** the `CASE` is evaluated against the row version the `ON CONFLICT DO UPDATE` holds locked, so a stale app-side read can no longer leave `target_changed_at` NULL/old after a real target change. All dynamic parts are fixed SQL fragments; the endpoint / use_ssl fallbacks are bound parameters (`$n::text`, `$n::boolean`), only referenced parameters are bound. `clock_timestamp()` instead of `now()` closes the "save started before the import tx, waited for the lock, stamped earlier than the imported credential" ordering. Import reads row 1 `FOR SHARE` inside the advisory-locked tx: a save's row lock waits for the import to commit; a save that committed first makes the import see the non-NULL `target_changed_at` and skip. Divergence `lower(btrim())` vs `String.trim |> downcase(:ascii)` only for non-ASCII / tab / newline endpoints that the endpoint validator rejects; any other divergence errs toward "changed" (unbinds credentials, fail-safe).
- **Lock upgrade:** import's `FOR SHARE` followed by its own `UPDATE ... SET col = NULL` does not wait on itself; a waiting save cannot deadlock it (and a PG deadlock would only abort one tx; the import is self-healing on the next boot).
- **Cache:** reads inside the uncommitted tx may populate the node-wide Secrets cache with the not-yet-committed version (same plaintext as the legacy copy, so no new value is exposed); `forget_uncommitted_reads/0` invalidates on commit and on rollback, never raises.
- **Logging:** new log lines carry secret name, version, column name or a fixed reason; no plaintext, ciphertext or fingerprint. `verify_imported/2` failure returns a static message.
- No new routes, endpoints, migrations, auth or session changes; no new HTML output.

### Summary

CRITICAL: 0 — block commit
HIGH: 0 — block commit
MEDIUM: 0 — advisory, address before epic end
LOW: 1 — advisory (already tracked in follow-ups.md)

**Verdict:** APPROVED
