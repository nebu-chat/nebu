# Test review (pre-dev) - secrets-foundation

Verdict: PASS, 0 MAJOR, 10 MINOR, 10 INFO. Every AC1-AC13 has at least one test; Cache has crash/restart tests;
integration tests are re-runnable on a dirty DB (immutable ledger, relative versions, no DELETE).

## MINOR (summary; handed to dev-story)

- M1 cache_test: after wait_for_new_pid call `:sys.get_state(new)` before asserting ETS/pg (restart race).
- M2 Cache must sit under a dedicated supervisor with generous restart intensity (like Media.Config.Supervisor); tests kill it repeatedly.
- M3 contract pinned in tests only: config keys `posture:`, `allow_read:`, `allow_env_overwrite:`, `stores:` under `config :nebu, :secrets`; audit goes through `Nebu.Compliance.AuditWriter.log/7` directly (NOT the `:compliance, :audit_writer` NoOp seam). Pinned into story Dev Notes by the pipeline.
- M4 `server/mix.exs` `test_ignore_filters` needs an entry for `secrets_test_support.exs`.
- M5 boot_posture_test: ordering check of `Boot.verify!()` in application.ex uses first string match; use an anchored regex index (moduledoc mention must not break it).
- M6 status/1 with DB down in unit env: must not raise, treated as unset/writable (pinned into Dev Notes); precondition could use `stores: [Env]`.
- M7 telemetry: also refute ciphertext/fingerprint for `[:nebu, :secrets, _]` events.
- M8 remove avoidable Process.sleep (redaction test crash-report flush, no_leak collect_telemetry).
- M9 over-constrained static spelling checks (runtime.exs regex, DDL spelling, no-delete-API substring match): relax where cheap.
- M10 owner_conn! hard-coded password (matches existing convention; optional: use NEBU_DB_URL_MIGRATE).

INFO: TTL tick and multi-node pg untested by design; put atomicity only indirectly tested; a few weak "!= :boom" assertions;
root secret/key material not asserted absent from logs; avoid bare `Registry` alias inside Nebu.Secrets.*.
