## Security Review — oauth-modules-aad-binding

**Diff scope:** staged diff of story 06 (epic secrets-module): SecretBox AAD binding of the OAuth broker blobs —
`oauth_signing_keys.private_jwk_enc` ([kid]), `oauth_authz_requests.idp_code_verifier_enc` and
`oauth_account_login_requests.idp_verifier_enc` ([state_hash]), IdP refresh token in consent/code rows
(`oauth.idp_refresh_token.pending`, [user_id, device_id, client_id]) re-sealed in the `matrix_sessions` INSERT
transaction under `matrix_sessions.oidc_refresh_token` [user_id, device_id], OAuth session RT rotation now written
through `HttpPublic.encrypt_session_rt/3`, new `SecretBox.decrypt_legacy/2` (column-only log line), token endpoint
`:decrypt_failed -> invalid_grant`. Files: server/lib/nebu/{matrix.ex, matrix/http_public.ex, matrix/oauth_session.ex,
matrix/session/oauth_session_store.ex, oauth/account.ex, oauth/authorize.ex, oauth/signing_key_store.ex, oauth/token.ex,
web/secret_box.ex} plus tests.
**Date:** 2026-11-18

Prescan candidates file contained no candidates (path trigger only).

### Findings

| # | Severity | Location | Vulnerability | Remediation |
|---|----------|----------|---------------|-------------|
| 1 | LOW | server/lib/nebu/oauth/signing_key_store.ex:410-427, ADR-033 sec. 7 / follow-ups.md | Legacy-window removal condition is not reachable by "next write" for immutable signing-key rows | Document that legacy JWK rows only leave the window via signing-key rotation (and retirement/purge of the old kid); the removal story must count `private_jwk_enc` separately and require a rotation first |

### Detail

**Finding #1 — Immutable signing-key rows never get rewritten AAD-bound** [LOW]
ADR-033 section 7 and the follow-up text state that a legacy no-AAD blob is re-written bound "on the next write of the row".
`oauth_signing_keys` rows are immutable (guard trigger, cache keyed by kid + ciphertext), so a pre-story active or retired
key keeps its no-AAD `private_jwk_enc` indefinitely; the read-only "zero no-AAD blobs" count will not reach zero without an
operator-driven key rotation and removal of the old row. No exploit path: a substituted ciphertext is still rejected by the
unchanged thumbprint == kid and public-part == public_jwk checks in `load_row/3`, which hold regardless of AAD. Risk is
procedural: a later story that removes the fallback because "one release has passed" would make the legacy active key
undecryptable (token endpoint 503 / no id_token signing) or tempt someone to weaken the count. Remediation: state the
rotation prerequisite in the removal condition.

### Verified (no finding)

- Copy attacks: AAD encoding is injective (length-prefixed domain + parts); a v2 blob sealed under a non-empty AAD fails
  both the bound open and the empty-AAD legacy open, so the per-location legacy fallbacks cannot be used to launder a
  NEW (bound) blob onto another row. Only pre-story no-AAD blobs ride the fallback (accepted one-release window,
  documented). No no-AAD `SecretBox.encrypt` writer remains anywhere in `server/lib` (grep), so the window cannot be refed.
- Code exchange: `CodeStore.consume/1` runs before and outside the issuance transaction, so `repo.rollback(:decrypt_failed)`
  in `reseal_idp_rt!` does not un-spend the code (no replay); the response is the generic `invalid_grant`, identical to other
  refused codes (no oracle). A missing SecretBox key raises inside the transaction and is mapped to
  `{:exception, struct_name}` -> 503, never a 500 and no plaintext in error terms.
- Pending AAD parts come from the code row itself (user_id, device_id, client_id copied unchanged authz -> consent -> code);
  `binding_ok?` already pins request client_id == row.client_id. Session row only ever receives the session-bound ciphertext.
- Rotation: `revalidate_and_migrate/1` returns the old plaintext only for a legacy blob that the IdP did not rotate, and it
  flows only into `encrypt_session_rt/3` keyed on the DB row's user_id/device_id (not request input).
- Verifier binding: `state_hash` used for the AAD is recomputed from the callback `state` that was used to look up the row
  (`AuthzStore.hash/1`, `AccountStore.hash/1`), so a legitimate flow always matches; decrypt errors are rescued to
  `{:error, :decrypt_failed}`.
- Logging: `decrypt_legacy/2` logs a static message plus the compile-time column literal; new warnings carry only
  user_id/device_id/client_id metadata (consistent with existing issuance logs); no token, verifier, JWK or blob logged.
- Informational (accepted class, not counted): during the legacy window an attacker with DB write access can move a
  pre-story no-AAD blob of ANY column into these columns; this is the documented one-release window of ADR-033 and
  requires DB write.
- No routes, plugs, SQL interpolation, migrations, env vars or crypto primitives changed.

### Summary

CRITICAL: 0 — block commit
HIGH: 0 — block commit
MEDIUM: 0 — advisory, address before epic end
LOW: 1 — advisory

**Verdict:** APPROVED
