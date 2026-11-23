# Epic secrets-module Security Review — 2026-11-16

## Scope
- Epic: secrets-module (ADR-033, Nebu.Secrets + SecretBox v2/AAD)
- Base: f38b9c42cf42b1db2c2c2c40b733c7608e617a25
- HEAD: a9b55a17
- Stories covered: 01 secretbox-v2, 02 secrets-foundation, 03 secrets-admin-ui, bug reveal-non-utf8, 04 media-storage-consumes-secrets, 05 secretbox-aad-adoption (+ fixes 0d4bc55b migration renumber, f0eb41f5 erasure inventory)
- Reviewed in full: router + `SecretsAccess` gate / on_mount, `SecretsController` (POST set), `SecretsLive` event handlers, `Nebu.Secrets` put/revoke/reveal/fingerprint/aad, `Store.Db` decrypt, `Migration.StorageCredentials`, `StorageConfig` binding / upsert / test_connection / writer clock, `SecretBox` v1/v2/AAD/legacy paths, AuditWriter allowlist, app.js hooks, config/runtime/Dockerfile/compose, migrations 000065 + 000066.
- Per-story reports (all APPROVED, 0 CRITICAL/HIGH): `docs/stories/secrets-module/security-reports/*.md`.

## Findings

| # | Severity | Story | Location | Vulnerability | Status |
|---|----------|-------|----------|---------------|--------|
| 1 | MEDIUM | 02 (widened by 03, 04) | server/lib/nebu/secrets.ex:287-289 (`fingerprint/1`) | Unkeyed 64-bit SHA-256 fingerprint = offline guess oracle for low-entropy secrets; story-02 MEDIUM #1 is still OPEN and is NOT tracked in follow-ups.md or accepted in ADR-033 | Open, untracked |
| 2 | LOW | 04 + 02 | server/lib/nebu/secrets/migration/storage_credentials.ex (moduledoc "old columns are never changed"); migration 000066 | Legacy SecretBox v1 (no-AAD) ciphertexts of the S3 credentials stay in `media_storage_config.{access,secret}_key_encrypted` indefinitely; rotate/revoke in Nebu.Secrets never purges them, and a v1 blob opens at every remaining `decrypt_legacy`/no-AAD site | Open |
| 3 | LOW | 02 + 04 | server/lib/nebu/secrets.ex `revoke/3` (newest non-revoked predecessor becomes active) | Revoking a compromised version silently re-activates the previous one; for `media.storage.*` the older (rotated-away) credential is signed into requests immediately (if still bound to the target). No "revoke without fallback" option, UI does not warn | Open (latent: compliance role not reachable yet) |
| 4 | LOW | 03 | server/lib/nebu/admin/secrets_access.ex on_mount compliance branch (`session_live?(_) -> true`, no bootstrap/refresh-grace check) | Carried from story 03 #2: must be closed by compliance-admin-login | Tracked (follow-ups.md "Must hold when the compliance-login story lands") |
| 5 | LOW | 04 | storage_config.ex `upsert/2`, storage_credentials.ex `import_all/0` | Carried: read-then-write target-change decision without row lock; time-based (not host-based) binding | Tracked (follow-ups.md, LOW 2/3) |
| 6 | LOW | 05 | oauth/authorize.ex, oauth/account.ex, oauth/signing_key_store.ex, matrix/oauth_session.ex | Carried: OAuth blobs still no-AAD; `legacy_decrypt_session_rt` fallback not time-bounded | Tracked (owner decision 2026-11-16, follow-up story) |
| 7 | LOW | 02, reveal-non-utf8 | secrets.ex `validate_value/2`, env store `_FILE` reads, refused reveal not audited | Carried LOWs (no size cap on ENV `_FILE`, alias names, put accepts non-UTF-8, refused reveal no trace) | Tracked / accepted per story reports |

Story-level MEDIUMs resolved within the epic (verified at HEAD):
- 01 MEDIUM #1 (cross-location ciphertext swap): resolved by story 05 for all in-scope sites; `Store.Db` decrypts strictly with `aad: Nebu.Secrets.aad(name, version)`, and `open_v1` refuses any non-empty AAD (`secret_box.ex:266`), so no v1/legacy blob can be planted into `secret_versions`. Remaining OAuth sites = #6.
- 03 MEDIUM #1 (non-UTF-8 reveal crash-log leak): fixed (`displayable/1` before audit + render; JS hook uses `textContent`).
- 04 LOW #1 (env-target NULL-endpoint shortcut ignoring Use SSL): fixed, `env_target?/2` now compares `plain_fields` only.

### Detail

**Finding #1 — Unkeyed fingerprint oracle still open and untracked** [MEDIUM]
`fingerprint/1` = first 16 hex of SHA-256(cleartext), stored in `secret_versions.fingerprint`, every `secret_put`/`secret_revoked`/`secret_revealed`/`secret_env_conflict` audit row, `status/1`/`list/0`, and (story 03) the set-success flash and the Secrets page. A DB-backup thief (the exact threat at-rest encryption targets, no root secret needed) or any audit-log/compliance reader can brute-force low-entropy values offline at GPU speed; identical values also correlate across deployments. Story 03 and 04 widened the exposure (UI/flash, boot ENV-conflict fingerprints of ENV-only values that are otherwise never in the DB, imported S3 credentials). The story-02 report demanded a keyed fingerprint OR explicit owner acceptance; neither is recorded: follow-ups.md has no entry, ADR-033 still claims irreversibility only "for high-entropy secrets" with nothing enforcing entropy.
Remediation: `HMAC-SHA256(HKDF(root_secret, "nebu.secrets.fingerprint"), value)` truncated (existing rows: recompute on next put or migrate via the ledger's allowed columns — note the immutability trigger forbids rewriting `fingerprint`, so a new column or a version-scoped `fp_alg` is needed), or record a signed owner acceptance in follow-ups.md + ADR-033 before the epic merges.

**Finding #2 — Legacy credential ciphertexts never purged** [LOW]
The import copies the v1 blobs into Secrets and deliberately leaves the columns untouched "for one release". After an admin rotates the S3 credentials on `/admin/secrets` and compliance revokes the old version, the old credential still sits in `media_storage_config` as a location-independent v1 blob — readable by the same root secret, and openable at any site that still has a no-AAD fallback (`decrypt_legacy` in admin/auth.ex, bootstrap_live.ex, http_public.ex). An attacker with DB write could move it into `matrix_sessions.oidc_refresh_token` and have the server send it as a refresh_token to the IdP token endpoint. Requires DB write + only reaches the operator-configured IdP: LOW.
Remediation: NULL both columns in the import transaction after a successful `put` (or after "already has a version"), and track the column drop in follow-ups.md with the DROP COLUMN heap-residue note (rewrite / VACUUM FULL, not a bare DROP).

**Finding #3 — Revoke = rollback to the predecessor** [LOW]
`Db.revoke_version` makes the newest non-revoked predecessor active. For a credential (`media.storage.secret_access_key`) the predecessor is typically the credential that was rotated away — possibly the one whose compromise triggered the rotation chain. Revoking vN therefore immediately re-signs requests with vN-1 (bound if created after the last target change) without any warning. Unreachable today (revoke is compliance-only and no compliance session can be minted), so latent.
Remediation: before compliance-admin-login ships, show in the confirm dialog which version becomes active, and offer "revoke and deactivate" (active_version NULL) for non-required secrets; document in ADR-033 §4 that revoke is rollback.

## Cross-Story Patterns
- **Gate consistency (03):** HTTP plug `:gate`, controller `require_admin_role`, and on_mount use the same `admin?/1`/`compliance?/1` predicates read from the signed session only; set is a CSRF-protected POST behind `click_gate`; revoke/reveal re-check the role in the handler; reveal additionally checks `SECRETS_ALLOW_READ` + non-compliance posture inside `Nebu.Secrets.reveal/2` and is audited before return. The HTTP POST path does not check `session_exp` — identical to the pre-existing `require_admin` plug for every admin form POST (not new surface).
- **Compliance role is a latent surface across 02/03:** `reveal/2` trusts an asserted role (02 #6) and the on_mount compliance branch is weaker than the admin branch (03 #2). Today `"role" => "compliance"` is written nowhere in `lib/`, so history/revoke/reveal are unreachable; the follow-ups "must hold" list is the correct gate for the compliance-login story.
- **Binding chain (04 over 02):** credentials are bound by `created_at >= target_changed_at`, both on the DB clock (`now()` in the writer, verified at `storage_config.ex:1301`, not the app clock). Test Connection never attaches stored credentials to a non-stored target. ENV credentials only apply to the ENV target incl. Use SSL. The "stored-credential reuse for a submitted endpoint" class is closed.
- **Import idempotence vs revoke (04 over 02):** the boot import skips any secret with ANY version, including revoked ones, and the ledger cannot be deleted (trigger), so a revoked credential cannot be revived by a later boot.
- **AAD adoption (05 over 01/02):** Secrets ciphertexts are bound by an injective, length-prefixed AAD; v1 blobs cannot open under AAD; the remaining no-AAD writers are the four allowlisted OAuth files (#6).
- **Remediation-at-source (04):** legacy readers of `NEBU_MEDIA_STORAGE_{ACCESS,SECRET}_KEY[_FILE]` and of the encrypted columns are gone from `lib/` and `config/` (grep = 0 outside the import module); `:ex_aws` app env no longer carries credentials. Only the stored column data remains (#2).
- **Audit:** all five new actions are in `AuditWriter` `@known_actions`.

## Migration Chain
- 000065: `secret_versions` PK (name, version) covers the FK to `secrets(name)`; composite FK `secrets(name, active_version)` references the PK, DEFERRABLE. Immutability trigger (UPDATE except one-shot revoke stamp, DELETE, TRUNCATE) with pinned `search_path`. Grants SELECT/INSERT/UPDATE only, DELETE revoked (cosmetic for an owner, trigger authoritative — INFO from story 02). No plaintext column; ciphertext is v2 + AAD. Down migration drops all secret data (expected for a down).
- 000066: nullable `target_changed_at`, no default (existing rows NULL = unbound-by-time, intended), deprecation comments on the credential columns; no new grant needed (table-level grant). The deprecated columns still hold data (#2).
- Erasure inventory classifies `secret_versions` (f0eb41f5): `created_by`/`revoked_by` hold actor ids (Matrix user id / sub) in an append-only ledger whose trigger forbids rewriting them — consistent with the audit-log treatment, noted for GDPR erasure documentation (INFO).

## Accepted Risks
None at CRITICAL/HIGH. Finding #1 (MEDIUM) needs either the keyed-fingerprint fix or a written owner acceptance; it is not recorded anywhere yet.

## Follow-up Stories Required
None blocking (no CRITICAL/HIGH). Recommended before merge to main:
- Record Finding #1 in `docs/stories/secrets-module/follow-ups.md` (fix or owner acceptance).
- Add Findings #2 and #3 to follow-ups.md (#3 as a precondition of compliance-admin-login).

## Summary
CRITICAL: 0 | HIGH: 0 | MEDIUM: 1 | LOW: 6 (2 new cross-story: #2, #3; 4 carried + tracked: #4-#7)

**Epic security gate:** PASS
