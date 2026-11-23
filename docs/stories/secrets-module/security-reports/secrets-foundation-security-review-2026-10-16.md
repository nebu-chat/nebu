## Security Review — secrets-foundation (epic secrets-module, SEC Gate 1, story-level)

**Diff scope:** staged diff on `feature/secrets-module` (51 files, +6901/-12).

- Production code: `server/lib/nebu/secrets.ex`, `server/lib/nebu/secrets/` (boot, cache, cache_supervisor, config, registry, registry_validator, secret, store), `server/lib/nebu/secrets/store/` (db, env), `server/lib/nebu/application.ex` (boot guard, cache supervisor, conflict-audit task), `server/lib/nebu/compliance/audit_writer.ex` (5 allowlist actions), `server/lib/nebu/web/secret_box.ex` (`ensure_root_secret!/0`), migration `000065_secrets` up/down, `server/config/runtime.exs` and `test.exs`, `server/mix.exs`.
- Docs/infra: CHANGELOG, ADR-033 (`revoke/3`), helm `values.yaml` + `templates/secrets.yaml`, `docker-compose.yml` (comments only).
- Tests (22 files): read to check for real secrets and to see what they actually prove.
- Context read: story 02 (AC1-AC13, Dev Notes, Dev Agent Record), ADR-033, prior report `secretbox-v2-security-review-2026-10-16.md`, code-review findings (cycles 0/1).
- Checked outside the diff: `Nebu.Repo.QueryTelemetry` (params never logged), `config :nebu, Nebu.Repo, log: false`, `AuditWriter.log/7`, the dev Postgres role init script (single-role model: `nebu_app` owns the tables).

**Date:** 2026-10-16
**Reviewer:** Kassandra (independent view; the code-review reports were read for context, not adopted)

**Known accepted risks (not re-flagged as new):**

- Single-role deployment: `nebu_app` is the table owner, so the owner can bypass DB-enforced append-only guarantees. Accepted in Story 13.14 for `audit_log`; same model here.
- v2 blobs have no rolling upgrade or downgrade (secretbox-v2).
- Legacy AAD adoption (secretbox-v2 MEDIUM #1) belongs to story 05 and is out of scope.

### Findings

| # | Severity | Location | Vulnerability | Remediation |
|---|----------|----------|---------------|-------------|
| 1 | MEDIUM | `server/lib/nebu/secrets.ex:245-246`; stored in migration 000065 (`secret_versions.fingerprint`), audit metadata (put/revoke/reveal in `secrets.ex`, `env_fingerprint` in `boot.ex:49-55`), `status/1` | The fingerprint is an unsalted, unkeyed 64-bit SHA-256 prefix of the plaintext. Anyone who can read it can check guesses offline. That includes a stolen DB backup (the fingerprint sits next to the ciphertext and no root secret is needed), the audit log, `status/1`, and the future admin/compliance UI. Low-entropy secrets (passwords, short API tokens, passphrases) can be recovered at GPU speed. For those secrets this defeats both at-rest encryption and the `SECRETS_ALLOW_READ=false` read lockdown. | Use a keyed fingerprint: HMAC-SHA256 with a key derived via HKDF from the root secret (info `nebu.secrets.fingerprint.v1`), truncated, with an `fp1:` prefix so the format can change later. Operators can still confirm "is this the value I think" through a server-side compare action (story 03) instead of hashing locally. If the owner keeps the unkeyed design, record it as an accepted risk with that justification, and have the registry reject or warn on `:string` secrets below a minimum length. |
| 2 | LOW | `server/lib/nebu/secrets/store/env.ex:140-169`, `196-201` | ENV values bypass the registry contract and have no read limits. `max_size` and the `:pem` check apply only to `put/3`. A `_FILE` is read with `File.read/1` without a stat, size cap or file-type check. This happens on every `fetch/1`, `status/1`, `list/0` and `put/3` (writable check), and nothing is cached. A huge file, `/dev/zero`, a FIFO (the caller blocks forever) or a directory can exhaust memory or hang callers. | Before reading, call `File.stat` and require `type: :regular` and `size <= entry.max_size + 2` (allowing for the newline). Otherwise return `{:error, :unreadable}` and log the variable name only. After reading, apply the same `validate_value/2` as `put/3`; a value that violates the contract also returns `{:error, :unreadable}` with a name-only log. |
| 3 | LOW | `server/lib/nebu/secrets/store/env.ex:63-75`, `119-135` | Several variables can silently map to the same secret. Only the `SECRETS_VAL_` prefix must be upper-case; the rest is lower-cased and `-`/`_`-normalised. So `SECRETS_VAL_TEST_ALPHA_PLAIN_KEY`, `SECRETS_VAL_test_alpha_plain_key` and `SECRETS_VAL_TEST_ALPHA_PLAIN-KEY` all address `test.alpha.plain_key`. The last one in ASCII sort order wins without any warning, and lower-case sorts after upper-case. Someone who can add one env entry (e.g. through a ConfigMap `envFrom` next to the operator's Secret) can shadow the operator's credential, and it is still served as "ENV, read-only". | Accept only `[A-Z0-9_]+` after the prefix. When two or more variables of the same kind map to one secret, treat it as a conflict: refuse to resolve (`{:error, :unreadable}`) and warn at boot, naming the variables. |
| 4 | LOW | `server/lib/nebu/secrets/store/env.ex:156-161`; Dev Notes, ENV store | An empty or newline-only `_FILE` counts as unset, so the chain continues with the DB. With the default `[Env, Db]`, a broken secret mount (empty projected file, truncated volume) silently switches the consumer to a possibly stale DB version. This contradicts the "no silent credential substitution" principle that already applies to an unreadable file. It is a documented decision, hence LOW. | Treat a configured but empty `_FILE` like an unreadable one (`{:error, :unreadable}`); an operator who wants the DB value removes the variable. At minimum, log a name-only warning. |
| 5 | LOW | `server/lib/nebu/secrets/store/db.ex:33-38` (snapshot trusts `secrets.active_version`), `126`, `192` | The active pointer is never checked. The app keeps the invariant active_version = MAX(non-revoked version), but nothing verifies it. With DB write access, setting `secrets.active_version` to an older non-revoked version silently rolls a consumer back to a superseded credential, for example one that was rotated after a leak but never revoked. AAD stops cross-row substitution, but not this rollback. | In the snapshot, select the newest non-revoked version per name (DISTINCT ON name, ORDER BY version DESC, revoked_at IS NULL) and compare it with the pointer. On a mismatch, fail closed (`{:error, :store_unavailable}`) with a name-only log. In story 03, offer "revoke previous version" when a new value is saved after a compromise. |
| 6 | LOW | `server/lib/nebu/secrets.ex:202-219`, `295-303` | `reveal/2` trusts a role the caller asserts, and denied reveals are not audited. Any in-process caller can pass `%{id: anything, role: "compliance"}`, and `actor_id` goes into the audit row unchecked. A reveal rejected with `:read_disabled`, `:invalid_actor` or `:unregistered` leaves no audit trace. No HTTP caller exists yet, so this is not exploitable today. | Story 03 must derive `id`/`role` only from the verified admin session, never from params. Consider an opaque principal struct that only the admin auth layer can build. Audit denied reveal attempts as `secret_reveal_denied` (name and reason, never a value). |
| 7 | INFO | migration 000065 up, lines 46-103 | The trigger is correct (see "Verified good"). Two limitations remain. (a) `nebu_app` owns the tables, so it can disable or drop the trigger, or re-grant itself DELETE; the REVOKE DELETE is cosmetic for the owner (the migration comment says so; accepted single-role model). (b) `revoked_at`/`revoked_by` values are not constrained, so a DB writer can backdate a revocation or stamp a fake actor. | Keep this in mind for any deployment that can split the migrator and runtime roles. Optionally add a CHECK that revoked_at >= created_at. |
| 8 | INFO | `server/lib/nebu/secrets/cache.ex:136-139`, `147-150` | Any process in the VM or on a connected node can send the cache a `{:put, id, current_generation, forged}` call; the generation is readable from the ETS table. That poisons the ENV mapping (e.g. pointing a secret at `NEBU_INTERNAL_SECRET`) or the DB rows. `{:invalidate_secrets}` from any `:pg` member only forces a cache clear: a cheap DoS, no poisoning. Both require code execution in the cluster, which is already a full compromise. | None required. Optionally check that every variable in an ENV mapping starts with `SECRETS_VAL_` before inserting it. |
| 9 | INFO | `server/lib/nebu/secrets/store/env.ex:81-88`, `188-201`; `config.ex:16-21` | Test seams (`:secrets_env_reader`, `:secrets_file_reader`, `:secrets` `stores:`) are read with `Application.get_env` in production code. Changing them requires runtime app-env control (in-VM). The compile-time registry seam (`compile_env`, set only in `config/test.exs`) is safe. | Optional: resolve the reader seams through `Application.compile_env`, or gate them at compile time on the test env. |
| 10 | INFO | `secrets.ex:145-166`, `179-188`; `boot.ex` | The put/revoke audit row is written after commit and never breaks the operation. A crash or audit failure between commit and audit therefore leaves a version without an audit row. This is acceptable because the ledger itself (`created_by/at`, `revoked_by/at`) is an immutable secondary record. Separately, `audit_conflicts/0` runs on every node, so a cluster writes duplicate `secret_env_conflict` rows. | Consider running the conflict audit on one node only, via a cluster leader or a Postgres advisory lock. |
| 11 | INFO | `config/runtime.exs:111-116`, `boot.ex`, `config.ex` | The posture guard fails closed (see "Verified good"). `NEBU_DEPLOYMENT_POSTURE` is not trimmed, so "normal" plus a trailing newline from a mounted secret aborts boot: fail closed, but an operational nuisance. The guard does not stop an operator who sets `posture=normal` themselves; that is by design (ADR-033 §4). | Optionally trim the posture value the same way as the flags. |
| 12 | INFO | Forward to story 03 (admin UI) | The plaintext will pass through LiveView form params and assigns. A LiveView crash report includes the last message (params) and the assigns, so the plaintext would reach a crash report, breaking the No Sensitive Data in Logs Law. Separately, a `%Secret{}` sent across nodes serialises its closure, plaintext included, over Erlang distribution. | Story 03: clear the value from assigns right after `put/3`; use a password input without `phx-change`, or filter params in crash/log formatting (`filter_parameters` + a custom `format_status`); never put a `%Secret{}` into a cross-node message; send reveal responses with `Cache-Control: no-store`. |
| 13 | INFO | `secret_versions.version` INTEGER | Exhausting versions (2^31-1 puts) is only possible for an authenticated admin running a deliberate loop. `revoke/3` rejects out-of-range versions before any I/O. | None. Rate-limit put in story 03. |

### Detail

**Finding #1 — Unkeyed 64-bit fingerprint is an offline guess oracle** [MEDIUM]

`fingerprint/1` is the first 16 hex characters of SHA-256(value). That value appears in plaintext in:

- `secret_versions.fingerprint`
- every `secret_put`/`secret_revoked`/`secret_revealed` audit row
- `secret_env_conflict` rows (`env_fingerprint` plus `db_fingerprint`)
- the return values of `status/1` and `list/0`

ADR-033 §4 lets `compliance` view fingerprints while reveal is off.

Exploit scenario:

1. An attacker steals a database backup. At-rest encryption exists for exactly this case, and the attacker does not need the root secret.
2. For each `secret_versions` row, they run a dictionary or brute-force attack against the 16-hex prefix.
3. At about 10^10 SHA-256/s on one GPU, any human-chosen password or short token falls quickly. With 64 bits, false positives are negligible for realistic candidate sets, so a match is the secret.

The same attack works for a compliance user who reads fingerprints in the UI or an audit export, even though `SECRETS_ALLOW_READ=false` promises "no plaintext to any HTTP caller". The fingerprint also lets anyone correlate secrets across deployments: the same password has the same fingerprint everywhere.

ADR-033 only claims irreversibility "for high-entropy secrets", and nothing enforces high entropy. MEDIUM because the attack needs both a low-entropy secret and read access to the fingerprint.

Remediation: a keyed HMAC fingerprint as described in the table. It keeps every operator-facing property except checking a value locally with `sha256sum`. The alternative is an explicit owner acceptance.

**Finding #2 — ENV `_FILE` reads have no size, type or contract checks** [LOW]

The path is under the operator's control, so outsiders cannot use it for path traversal. But the ENV store is where the registry's `max_size`/`type` contract has to be enforced for ENV values, and it re-reads the file on every call (the snapshot caches only variable names). A misconfigured or hostile path (`/dev/zero`, a FIFO, a multi-GB log file) turns `list/0` (the admin page) and every consumer `fetch/1` into a memory or hang DoS. A non-PEM value for a `:pem` secret reaches the consumer unchecked.

Remediation: as in the table. Logging already names only the variable, never anything about the file; keep it that way.

**Finding #3 — ENV variable names alias regardless of case and `-`/`_`** [LOW]

`parse/1` lower-cases parts 3 and later, `lookup_normalised/1` folds `-` into `_`, and `Map.update` in `scan/1` lets the last sorted variable win. POSIX environments are case-sensitive, so the variants can exist side by side. The documented contract is upper-case `SECRETS_VAL_<MODULE>_<FUNCTION>_<NAME>`, so accepting other spellings only adds ambiguity. The risk is the silent shadowing: neither the startup scan nor `status/1` shows that two sources exist.

**Finding #4 — Empty `_FILE` falls through to the DB** [LOW]

An unreadable file fails closed (`:store_unavailable`), but an empty one counts as "not set" and the DB version is served. Kubernetes can project a Secret key as an empty file, for example a key created with an empty value during a botched rotation. The old DB credential is then used and nothing reports it. Fail closed instead, or at least log a warning.

**Finding #5 — `active_version` is not checked** [LOW]

AAD binding (verified below) prevents moving ciphertext between names or versions. It cannot stop a DB writer from moving the pointer to another genuine version of the same name. Deriving the active version from the ledger, or checking the pointer against it, closes this rollback.

**Finding #6 — Caller-asserted role for reveal; denials not audited** [LOW]

The reveal gate checks the string "compliance" in a plain map. That is fine for an internal API, but the role must never come from request input. Denied attempts also belong in the compliance record: a compliance-native product should show who tried to read secrets, not only who succeeded.

### Verified good (no finding)

**Plaintext confinement**

- `Secret` holds the value in a closure, and `Inspect`/`String.Chars` are redacted. `structs: false`, `Map.from_struct`, `~p` and crash reports show only a function reference.
- The ETS cache (`:protected`) holds only the ENV name-to-variable mapping and the ciphertext rows of active versions. It never holds plaintext or ENV values. The cache GenServer state is an empty map.
- No telemetry events are emitted.
- Repo telemetry params (ciphertext, fingerprint) are never logged: `log: false` is set, and `QueryTelemetry` logs only source, duration and outcome.
- Every `Logger` call names only the action, secret name, variable or exception class. No log contains a path, OS error text, fingerprint or value, nor a Postgrex message (which can include "Failing row contains" with the ciphertext).
- Error tuples are atoms. Exception messages (`aad/2`, `status/1`, `Boot`, registry validation) carry no value.
- `reveal/2` is the only function that returns a bare plaintext.

**AAD (closes secretbox-v2 LOW #2)**

- One builder, `aad/2`: 32-bit length + domain, 32-bit length + name, 64-bit version. It is non-empty, length-prefixed and injective, and raises on a non-integer or out-of-range version.
- Encryption runs inside the transaction with the real version number; decryption uses the row's (name, version).
- Ciphertext copied to another name or version fails to decrypt. A revoked version's blob cannot be re-inserted either, because the primary key blocks reuse of the number.

**Ledger integrity**

- The trigger covers UPDATE, row DELETE and statement TRUNCATE and raises SQLSTATE 23001. The only UPDATE it allows is the one-time NULL → non-NULL revoke stamp; it compares every other column, using IS NOT DISTINCT FROM for the nullable `not_after`. The function pins `search_path`, and the grants are SELECT/INSERT/UPDATE only.
- TRUNCATE on `secrets` with CASCADE also reaches the `secret_versions` truncate trigger.
- The deferred composite FK ensures the pointer references an existing version.
- A pointer to a revoked version is not served, because the snapshot filters `revoked_at IS NULL`. The trigger blocks un-revoking.

**Concurrency**

- Each write runs an insert-or-nothing, then a FOR UPDATE row lock on the single `secrets` row, then computes MAX(version)+1 under that lock.
- put and revoke take the same single-row lock, so there is no deadlock and no lost update. Versions are never reused.
- The required-secret check counts live versions under the lock.

**Precedence and fail closed**

- A failing store ends the chain walk with `:store_unavailable`; ENV and DB never substitute for each other on error (exception: #4).
- An unreadable ENV file first in the chain makes the secret read-only.
- With no root secret, `fetch`, `put` and `reveal` raise before any DB I/O (`ensure_root_secret!/0`).
- During a DB outage, `status/1` returns `:unset` without raising.

**Reveal**

- Requires the flag, the role and a non-compliance posture; the posture is re-checked at runtime.
- A denial does not reveal whether a name is registered, because the gate runs before the registry check.
- The audit row is written before the plaintext is returned. An audit error, raise or exit returns `{:error, :audit_failed}` with no plaintext.

**Boot guard**

- `Boot.verify!/0` is a bare statement at the top of `Application.start/2`, before any child starts.
- An unset or empty posture counts as compliance; any value other than compliance/normal aborts boot.
- Raise messages name only variables. Flags are strict (only "true" enables them).

**Registry**

- Validated at compile time.
- Test declarations come from `compile_env` and are set only in `config/test.exs`; no dev or prod config sets them.
- The name regex excludes dots inside parts, slashes and whitespace, and `-`/`_` collisions are rejected.

**SQL**

- Every query is parameterised, and the snapshot query is static.

**Cache coherence**

- Inserts are generation-checked, and generations stay monotonic across restarts, so stale snapshots cannot come back.
- Local invalidation is synchronous; remote invalidation goes through `:pg`; a 60 s TTL is the fallback.
- `Nebu.Application` starts `:pg` before the cache.

**Infra and docs**

- The docker-compose, helm and CHANGELOG changes are comments only: no values, no published ports, no secrets.
- Test fixtures are synthetic.
- The OIDC scope law is untouched (no OIDC change).

### Summary

CRITICAL: 0 — block commit
HIGH: 0 — block commit
MEDIUM: 1 — advisory, address before epic end (#1: keyed fingerprint, or explicit owner acceptance)
LOW: 5 — advisory (#2-#6)
INFO: 7 (#7-#13)

**Verdict:** APPROVED — CLEAN-with-advisories (no CRITICAL or HIGH).

- #6 and #12 are requirements for story 03 (admin UI).
- Decide #1 before story 03 shows fingerprints in the UI. Changing the fingerprint format afterwards means migrating the stored fingerprints.
