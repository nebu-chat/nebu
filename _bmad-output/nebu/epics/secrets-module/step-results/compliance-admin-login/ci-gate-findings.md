# CI gate (final, cycle 1 code) findings: full integration, FRESH DB (down -v), 14408/14418, VS_BASELINE new=8 (2 more are pre-existing: OAuthSigningKeysTest, OAuthIdpDelegationTest)

Log: _bmad-output/nebu/epics/secrets-module/step-results/compliance-admin-login/ci-final.log

## 1. REAL regression (blocking): the new test leaks media.storage.* secret versions
All 8 new failures are Nebu.Media.StorageSecretsIntegrationTest with "stale DB volume ... this test needs a database without media.storage.* secret versions (append-only table, 2 found)"
(server/test/nebu/media/storage_secrets_support.exs:175). The DB was fresh. The 2 versions come from OUR new test: server/test/nebu/admin/compliance_admin_login_test.exs:887
"Secrets.revoke/4 refuses to deactivate a required secret (media.storage.* are required)" loops over [@required, "media.storage.access_key_id"] and calls put!/1 on the media name; secret_versions is
append-only, so the rows can never be removed and the order-dependent storage tests (and storage_credentials_migration_test) fail afterwards. In cycle 1 this was wrongly written off as "stale DB volume from my own earlier runs".
Fix the TEST: write only to test secrets (e.g. @required "test.alpha.required_key"); pin the media.storage.* case WITHOUT writing a version (assert from the registry / required-secret predicate that
media.storage.access_key_id and secret_access_key are required, and that Secrets.revoke/4 deactivate: true on them returns the refusal only if that can be done without a put; otherwise drop the media loop element
and cover media.storage.* by the registry assertion). Then grep ALL new/changed tests of this story for any other write to a media.storage.* name or any other secret name that a pre-existing test requires to be absent.
Verify the way that found it: run test/nebu/admin/compliance_admin_login_test.exs FIRST and test/nebu/media/storage_secrets_integration_test.exs + test/nebu/secrets/storage_credentials_migration_test.exs AFTER it, in ONE mix invocation with --include integration against a fresh DB (--seed 0 for a fixed order).

## 2. Cheap review MINORs to close in the same cycle (see deferred-minor.md)
- docs/architecture/11-risks.md:30: the row "Secrets: no compliance login yet, history/revoke/reveal unreachable in production" is now false: update it (closed / residual risk: required secrets such as media.storage.* cannot be deactivated, a revoke of the active version reinstates the predecessor, now named in the dialog).
- docs/stories/secrets-module/follow-ups.md: mark section compliance-admin-login, "Must hold when ... lands" and SEC Gate 2 LOW #3 / LOW #4 as done by story compliance-admin-login (what is delivered, what stays residual: media.storage.* deactivation refused).
- e2e/features/secrets-module/compliance-admin-login.feature: no Playwright project globs features/secrets-module and its prose steps have no step definitions, so it never runs. Move it to e2e/features/admin and make it executable only if the step definitions exist or are cheap; otherwise delete it and say so (the two real e2e scenarios live in secrets-admin-ui.feature). Report what you did.

No production code change is expected; if you find one is needed, say why. Report the exact integration command and counts you ran.
