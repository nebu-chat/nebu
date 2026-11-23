# CI gate (cycle 0) findings: full integration, private stack, 14382/14386, VS_BASELINE new=2 (2 more are pre-existing)

Log: _bmad-output/nebu/epics/secrets-module/step-results/oauth-modules-aad-binding/ci-integration.log

Both NEW failures are old tests that pin the pre-story behaviour "the IdP refresh token ciphertext is copied verbatim into matrix_sessions, never decrypted".
Story AC3 deliberately changes that (re-seal under the session AAD inside the INSERT transaction), so the tests must move to the new contract. Fix the TESTS (and only the
production code if you find a real defect), run both files in the container WITH `--include integration`:

1. server/test/nebu/matrix/session/oauth_session_store_test.exs:71 (AC7): asserts `row["oidc_refresh_token"] == a.idp_rt_enc`. New contract: the column holds a blob that
   differs from the pending ciphertext, decrypts under the session AAD for (user_id, device_id) to the same plaintext, and does NOT decrypt under the pending AAD.
2. server/test/nebu/oauth/oauth_token_code_grant_test.exs:515 (AC5.7/T19, "a non-openid code needs no SecretBox at issuance"): the test removes the SecretBox keyring and expects 200;
   the re-seal now needs the key at issuance and the endpoint answers 503. Decide with the story in hand: with an IdP refresh token present, issuance without the key must fail
   closed (no session row, no 500, no token in logs or error terms); a code WITHOUT an IdP refresh token (nil idp_rt_enc) must still issue without SecretBox. Rewrite the test to pin
   exactly that (two cases) and rename it so it no longer claims "copied, not decrypted". If the status code the endpoint returns for the fail-closed case is not what the OAuth
   token endpoint contract (RFC 6749, retry semantics) wants, say so in your report instead of silently changing it.

Also (from the test review, still open, MINOR): add the behavioural tests the dev digest listed as skipped (authorize callback pending-AAD write, insert_replacing_device re-seal,
rotation write side) if they fit this cycle.

Record the behaviour change (issuance now needs the SecretBox key when an IdP refresh token is present) in ADR-033 section 7 and follow-ups.md.
