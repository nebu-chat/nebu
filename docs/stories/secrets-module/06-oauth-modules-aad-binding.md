---
story_id: oauth-modules-aad-binding
title: "Bind the OAuth broker SecretBox blobs to their row via AAD"
epic: secrets-module
status: done
security_review: required
matrix: false
ui: false
traceability_id: REQ-2026-001
created: 2026-11-18
---

## Story

**As** a Nebu server operator and security reviewer, **I want** every remaining no-AAD SecretBox blob of the OAuth broker (IdP code verifiers, IdP refresh tokens, the signing key JWK, and the refresh tokens of Matrix and OAuth sessions) bound to the row, key, or user it is stored for, **so that** a ciphertext copied from one row into another fails closed instead of decrypting, and the AC1 AAD scan no longer needs allowlist entries for the OAuth modules.

## Acceptance Criteria

```gherkin
Feature: OAuth broker SecretBox blobs bound to their row via AAD

  Scenario: Signing key JWK is bound to its kid
    Given an OAuth signing key row with kid "K1" whose private_jwk_enc is encrypted under aad_for("oauth_signing_keys.private_jwk_enc", ["K1"])
    When the blob is copied onto the row of kid "K2" and the signing key store loads kid "K2"
    Then the load fails closed with today's failed-decrypt handling (no key loaded, no 500, no JWK in logs or error terms), kid "K1" still loads, and a SecretBox.rewrap of K1 to a new keyring key keeps its blob bound to kid "K1"

  Scenario: Authorization request and account-management verifiers are bound to their row
    Given an authorization request with state_hash "R1" whose idp_code_verifier_enc is encrypted under aad_for("oauth_authz_requests.idp_code_verifier_enc", ["R1"]) and an account login request with state_hash "A1" in oauth_account_login_requests whose idp_verifier_enc is encrypted under aad_for("oauth_account_login_requests.idp_verifier_enc", ["A1"])
    When the callback and the account-management flow decrypt the verifiers and a copy of either blob is placed on request "R2" or account row "A2"
    Then "R1" and "A1" decrypt, the copies fail closed (no verifier in logs or error terms), and the change keeps the SQL inline in the handler (ADR-018) and calls only the public API of the owning domain (ADR-020)

  Scenario: IdP refresh token is bound while it travels and re-encrypted under the session AAD at the move
    Given the authorize callback of user "U1" on device "D1" for client "C1" has encrypted the IdP refresh token (`oauth_consent_requests.idp_rt_enc`, then `oauth_codes.idp_rt_enc`, the same ciphertext is copied between those rows) under a stable AAD of its pre-session hops, aad_for("oauth.idp_refresh_token.pending", ["U1", "D1", "C1"]), which is known at the callback and survives the consent row and the code row (their primary keys differ per hop, so they cannot be the AAD)
    When the code is exchanged and `Nebu.Matrix.oauth_issue_session` (`matrix/session/oauth_session_store.ex`, the INSERT INTO matrix_sessions) writes the token, it decrypts it under the pending AAD and re-encrypts it in the same transaction under aad_for(<the domain string HttpPublic already uses for matrix_sessions.oidc_refresh_token>, ["U1", "D1"])
    Then a pending blob copied to a consent or code row of another user, device or client fails closed (the code exchange fails like today's failed decrypt, never a 500, no token in logs or error terms), the session row holds only the session-bound ciphertext, and a session blob copied to another user or device fails closed

  Scenario: Session refresh-token rotation is bound to user and device
    Given an OAuth session is a `matrix_sessions` row with auth_api 'oauth' (there is no separate oauth_sessions refresh-token column) for user "U1" and device "D1" whose oidc_refresh_token is bound to aad_for(<the domain string HttpPublic already uses for matrix_sessions.oidc_refresh_token>, ["U1", "D1"])
    When `Nebu.Matrix.OAuthSession` rotation (`rotate_loop`, `encrypt/1`) writes the new refresh token and `HttpPublic.revalidate_with_idp` reads it back, and a copy of the blob is placed on user "U2" or device "D2"
    Then the rotation writes under the same AAD as the HttpPublic path, the read succeeds, the copy fails closed as a failed refresh under the unchanged confirmed-failure rules (never a 500), and the HttpPublic legacy_decrypt_session_rt window is recorded in follow-ups, ADR-033 section 7 and the CHANGELOG with a removal condition but not removed in this story

  Scenario: Rows written before this story stay readable for one release
    Given rows written before this story hold no-AAD blobs in the four OAuth columns
    When each of them is read by its call site and the AC1 secretbox AAD scan runs
    Then each legacy blob decrypts through the legacy helper inside the SecretBox module with a log line naming only the column (never a value), the next write of that row uses AAD, the scan passes with the four OAuth files removed from its allowlist so that only nebu/secrets/migration/storage_credentials.ex remains, no migration is added, no new env var is introduced so deploy/, compose and Helm stay unchanged, and the fallback removal condition is recorded as zero no-AAD blobs left in these columns (read-only count) before the fallback is removed in a later story
```

## Definition of Done

- [ ] All Gherkin scenarios have failing tests (ATDD)
- [ ] All tests pass (green)
- [ ] Code review clean (0 MAJOR)
- [ ] Security review (if required) clean

## Notes (verified against the code 2026-11-18)

- Resolved: the account-management table is `oauth_account_login_requests` (PK `state_hash`); `oauth_account_sessions` holds no ciphertext.
- Resolved: there is no `oauth_sessions` refresh-token column; OAuth sessions are `matrix_sessions` rows (`auth_api = 'oauth'`).
- The AAD of the pre-session hops is a design decision of the dev step within the constraint above (stable across consent row and code row, known at the callback); the exact domain string is fixed in ATDD.
- No migration is expected (lazy read-compat only); if one turns out to be necessary the dev agent must stop and report.
