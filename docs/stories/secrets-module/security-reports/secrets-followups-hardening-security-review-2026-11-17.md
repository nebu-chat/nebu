## Security Review — secrets-followups-hardening

**Diff scope:** staged diff, lib part: `server/lib/nebu/secrets.ex` (keyring check moved from fetch/reveal entry into the chain walk before the Db store; `fingerprint_or_nil/1`), `secrets/store/env.ex` (ENV resolution fingerprint may be nil), `secrets/boot.ex` (conflict audit dedup via `audit_log` lookup, new warning log), `web/secret_box.ex` (`keyring_available?/0`, purpose separation in `derive_keys!/1` / `derive_current_key!/1`, moduledoc), `media/storage_config.ex` (ENV credential with nil fingerprint -> `:set` via `Secrets.fetch/1`). Prescan: 0 candidates; logic reviewed by hand.
**Date:** 2026-11-17

### Findings

| # | Severity | Location | Vulnerability | Remediation |
|---|----------|----------|---------------|-------------|
| 1 | LOW | server/lib/nebu/secrets/boot.ex:57 | ENV/DB conflict silently unchecked when the keyring was removed while DB versions exist (previously an error log line) | Log a value-free warning when `db_rows` is non-empty and the ENV fingerprint is nil |
| 2 | LOW | server/lib/nebu/secrets/boot.ex:91-96 | Dedup query not scoped to the Boot actor / target type; a recurring (A -> B -> A) ENV value conflict is not re-audited | Add `actor_id = 'system:secrets'` (and target_type) to the WHERE clause; document flip-back behaviour |

### Detail

**Finding #1 — Silent skip of the conflict check without a keyring** [LOW]
`Env.resolve/2` now returns `fingerprint: nil` without a root secret and `audit_conflicts/0` skips that entry via the `is_binary(env_fingerprint)` guard. The brief's premise "without a keyring there is no DB version" holds for a fresh ENV-only install, but not for the misconfiguration "operator removed `NEBU_INTERNAL_SECRET` after DB versions were written" (nothing at boot refuses that). With an `[Env, Db]` chain the ENV value is then served (it was served before too, ENV wins the chain), and the conflict with the active DB version is neither audited nor logged; before this change `Env.resolve` raised and the rescue logged "ENV/DB conflict audit failed". No value is exposed and the DB value is still unreadable (the walk calls `ensure_root_secret!/0` before the Db store, fail closed), so this is a lost operator signal only. Remediation: when `db_rows` has entries and the keyring is unavailable, emit one `Logger.warning` naming only the rule (no name list needed, no value).

**Finding #2 — Dedup scope and value flip-back** [LOW]
The lookup is fully parameterised (`$1..$3`, `db_version` via `Integer.to_string/1` matching `metadata->>'db_version'` text of a JSON integer, so no type-coercion mismatch; a mismatch would only fail open = write the row). `secret_env_conflict` is in the AuditWriter allowlist and Boot is its only writer; nobody without direct DB write access can pre-seed a matching row, and the triple contains the keyed ENV fingerprint, so pre-seeding also needs the HMAC. Still, the WHERE clause does not pin `actor_id = 'system:secrets'` / target type, so any future writer of that action with a free-form `target_id` would be a suppression primitive — cheap hardening. Separately, an ENV value that conflicts as A, then B, then A again is audited for A only once (the earlier row exists); the reoccurrence is not recorded. Changing the ENV requires host access, so no external exploit path. Remediation: add the actor/target-type predicates; mention the flip-back case in ADR-033 §7 next to the retention/rotation caveats.

### Verified, no finding

- **Lazy fail-closed (fetch/reveal):** `resolve_or_error/1` walks with `strict? = true`; `ensure_root_secret!/0` runs before `Cache.snapshot(Db)` / `Db.resolve`, so no DB-backed or cached DB value is served without a keyring (`[Db, Env]` raises at the first store; `[Env, Db]` raises only when ENV has no value). `put/3` keeps `ensure_root_secret!/0` before any I/O. `status/1` (non-strict) reads only stored metadata (fingerprint already shown in the UI), never `read.()`. The raise message names only the rule. `reveal/2` audit metadata carries `fingerprint: nil` for keyless ENV — no value.
- **nil fingerprint vs conflict detection:** a nil ENV fingerprint occurs only when `current_secret() == ""`; with a keyring the fingerprint is always a binary (an unreadable PREVIOUS file does not affect `derive_current_key!/1`). An attacker cannot force nil without controlling process env. `fingerprint_matches?/2` is never reached with nil (guard). See Finding #1 for the misconfiguration case.
- **Dedup read failure:** `{:error, _}` -> `false` -> row written (fail-open toward audit completeness, as intended); `rescue`/`catch :exit` in `audit_conflicts/0` still covers a raising query. Real first-time conflicts are unaffected (no row with the triple -> written). Retention purge only causes a re-write (safe direction). Rotation changes the ENV fingerprint -> re-audit (safe direction).
- **Purpose separation:** `String.starts_with?/2` on the exact `@info_prefix` (module constant, not duplicated). HKDF here is one block `HMAC(PRK, info <> <<1>>)`, so only a byte-identical `info` reproduces `v2_key/2`; case variants, unicode look-alikes, leading/trailing characters give a different `info` and therefore an unrelated key — the byte-prefix check is exactly the right boundary. Non-binary / empty purposes fail the function head guard. `kid/1` (SHA-256 with `@kid_domain`) and the v1 key (`SHA-256(secret)`) are not HKDF outputs and cannot be reached. The `ArgumentError` names only the rule. Only callers: `Secrets.fingerprint/1` and `fingerprint_matches?/2` with `nebu.secrets.fingerprint.v1`.
- **New Logger.warning (Boot):** static literal + `inspect` of a struct module name or atom (`error_class/1`); `Postgrex.Error` / `DBConnection.ConnectionError` structs are reduced to their module, so no query params (name, fingerprint) reach the log.
- **Media settings status:** the nil-fingerprint ENV case now calls `Secrets.fetch/1` only to get a boolean; the `Secret` handle is discarded, nothing logged. In a `[Db, Env]` chain without keyring `fetch` raises at the Db store and the function's `rescue` reports `:unreadable` (cosmetic misreport, fail-safe, no exposure).
- **Security-rules categories:** no SQL interpolation (parameterised), no new routes/templates/redirects/cookies, no body-size or rate-limit surface, no weak primitive added, no secrets in logs, no timing-sensitive compare added (existing `secure_compare` unchanged).

### Summary

CRITICAL: 0 — block commit
HIGH: 0 — block commit
MEDIUM: 0 — advisory, address before epic end
LOW: 2 — advisory

**Verdict:** APPROVED
