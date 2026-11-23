# SEC Gate 1 finding to fix (LOW, but it breaks the run's own "no ciphertexts in logs" rule and the project's No-Sensitive-Data-in-Logs law)

Report: docs/stories/secrets-module/security-reports/secrets-compliance-hardening-security-review-2026-11-18.md

The encrypted `admin_oidc_rt` blob is kept in the Secrets LiveView socket data (`auth_snapshot`, `server/lib/nebu/admin/secrets_live.ex` ~line 62, helpers in `secrets_access.ex`). Phoenix LiveView writes the whole socket state
into the crash report, so a crash of the page process puts the refresh-token ciphertext into the server log.
Fix: at mount decide ONCE whether the session is refreshable (does the RT decrypt, is it present) and store only that boolean (plus the integer `session_exp` / `refresh_grace_exp` values, which are not secrets) in the socket; run the 30 s
re-check (`Auth.session_usable?/2` semantics: past session_exp but refreshable stays, grace passed redirects) against the snapshot WITHOUT the blob. Keep every behaviour the existing tests pin (30 s tick, `:recheck_session`, the
two boundary tests that use `:sys.replace_state` will need to age the new snapshot shape instead). Add a test that asserts the socket assigns contain no `admin_oidc_rt` value/ciphertext (walk `:sys.get_state` of the LiveView
process for the blob). Do not widen scope: the revealed-secret value in the socket data is a known separate issue, only list it in follow-ups.md (SEC follow-up, same class: plaintext/ciphertext in LiveView assigns appears in crash reports).
Run every integration-tagged file you touch in the container (fresh private postgres nebu_s05; the scratchpad override file must keep `ports: !reset []` for ALL services, do not overwrite the shared override.yml, make your own copy) and report exact commands and counts.
