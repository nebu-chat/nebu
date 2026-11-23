# Merge preparation: `feature/secrets-module` -> `main` (2026-11-23)

Read-only analysis; nothing was merged or pushed.

## State
- Branch `feature/secrets-module`: 55 commits ahead of `main`, merge base `0ad0e90a`; `main` is 2 commits ahead of the branch (`816e18e2` nginx 1.30.7 pin, `8ee82ad1` merge of `bugfix/nginx-http2-rce`; they change 4 files: `deploy/tofu/examples/{stackit,upcloud}/cloud-init.tftpl`, `docker/Dockerfile.element-e2e`, `docker/Dockerfile.fluffychat-e2e`; the unit-test CI sharding merge `0ad0e90a` is the base).
- Probe merge (`git merge-tree --write-tree main feature/secrets-module`): clean, no textual conflicts (result tree `2e619ad6`).
- All gates of the epic are done: 7/7 stories, SEC Gate 2 re-run CLEAN (`_bmad-output/implementation-artifacts/epic-secrets-module-security-review-2026-11-22.md`), the 10 Secrets Playwright scenarios 10/10 green after the contrast fixes.

## The old merge-order rule is obsolete
The earlier note "merge AFTER the OAuth branch (migrations 56/57 gap)" no longer applies: `main` already contains the OAuth broker (`000040`-`000057`, `000062`), the E2EE client support (`000058`-`000061`) and the schema work up to `000064_grant_missing_table_privileges`. The newest migration on `main` is `000064`, so the secrets migrations `000065_secrets`, `000066_media_storage_target_changed_at` and `000067_config_compliance_claim_mutable` are exactly the next free numbers: no renumbering is needed for this merge.

## Migration collisions are for the OTHER branches (they merge after this one)
| Branch | New migrations | Needs |
|---|---|---|
| `feature/sliding-sync` | `000065_sliding_sync_connections` | renumber to `000068` (or later) when it merges after secrets |
| `feature/push-notifications` | `000065`-`000071` (push RLS, dispatch, receipts thread id, egress allowlist, pushers api, dual control gate, users role gate) | renumber to `000068`-`000074`; its `000068_config_push_egress_allowlist_mutable` must keep the same key list rule as `000067_config_compliance_claim_mutable` (the mutable-keys CHECK constraint is re-created by every such migration: the later one must contain the union of all keys) |

Probe merges of `feature/sliding-sync` and `feature/push-notifications` against the secrets branch show no textual conflicts. If the secrets branch merges FIRST, the two others carry the renumbering; if one of them merges first, secrets `000065`-`000067` must be renumbered instead (rename the three files, nothing references the numbers except the story docs and `follow-ups.md`; the mutable-keys migration `000067` must then be rebuilt on top of the other branch's key list).

## Before the merge request
1. Merge (or rebase onto) current `main` and run the full integration suite in a private stack once (the last full run was 14524/14525 on the epic head, one load flake; the 2 commits of `main` since the base touch only the nginx pin in `deploy/` and `docker/`).
2. `build-server-image-e2e` and the e2e-admin CI job have never run on GitLab: run them on the merge request (locally the same build arg and the 10 scoped scenarios pass).
3. `bugfix/oauth-clients-button-contrast` (afc2a4a1) is main code and merges to `main` on its own; the Secrets branch does not depend on it.
4. Open owner decisions are all taken (2026-11-22, see `follow-ups.md`): `server_error` at code issuance, `media.storage.*` kept, legacy no-AAD fallback removed after the next release.
5. Known OPEN items that do not block the merge (tracked in `follow-ups.md` / `retrospective.md`): the legacy Matrix SSO paths and `/refresh` answer 500 without a root secret (misconfiguration only); the CI does not run the `:perf` chunk (`make test-perf` on demand); `MembershipStateHttpTest` AC4 and a few older perf tests are load-sensitive.
