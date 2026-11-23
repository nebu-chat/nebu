# Bug run: small secrets-module hardening follow-ups (epic secrets-module)

Source: docs/stories/secrets-module/follow-ups.md, sections "Follow-ups from `secretbox-aad-adoption`" (LOW SEC #2) and
"Follow-ups from the `secret-fingerprint-hmac` bug run" (LOW 1-3). Owner request 2026-11-17: handle them on feature/secrets-module (MR !97).

## Items

### 1. Moduledoc of server/lib/nebu/web/secret_box.ex (comment only)
The section "Keyring sources and normalisation" (~lines 63-65) says `NEBU_INTERNAL_SECRET_PREVIOUS_FILE` splits on newline only. Code,
ADR-033 section 7 and CHANGELOG say: comma OR newline, for env and `_FILE`. Fix the comment. No behaviour change, no test needed beyond the
existing AC7 test staying green.

### 2. Purpose separation in `SecretBox.derive_keys!/1` and `derive_current_key!/1`
Both accept any non-empty purpose, including `"nebu.secretbox.v2:" <> kid` (the HKDF info prefix of the encryption keys). That would return
the SecretBox encryption key. The docstring forbids it, nothing enforces it. Required: reject any purpose that starts with the SecretBox info
prefix (use the module's own prefix constant, do not duplicate the literal) with an `ArgumentError`. The message names the rule, never a
value or key material. The fingerprint purpose `nebu.secrets.fingerprint.v1` keeps working. Failing test first.

### 3. Fingerprint must not break ENV-only installations without a root secret
`Nebu.Secrets.fingerprint/1` (server/lib/nebu/secrets.ex) raises when no root secret is configured, and `Secrets.Store.Env.resolve/2` computes the
fingerprint eagerly. An ENV-only installation without `NEBU_INTERNAL_SECRET` (allowed by `SecretBox.validate_keyring!/0`) therefore gets a
RuntimeError from `Nebu.Secrets.fetch/1` and `status/1`. Required:
- `fetch/1` returns the env value and `status/1` reports the env source also without a keyring; the fingerprint is simply absent (nil) in that
  case. The status/UI must tolerate a nil fingerprint (check secrets_live.ex and the templates).
- A DB write (`Secrets.put/3`) without a root secret stays fail-closed (clear error naming the rule, no value in the term). Reading a DB value
  needs the keyring anyway.
- The env-vs-db conflict comparison in `Secrets.Boot` only needs the fingerprint where a DB version exists, which implies a keyring.
  Without a keyring there is no DB version, so nothing to compare.
- Keep `fingerprint/1` itself strict (still raises without a root secret). Add a non-raising path for the ENV resolve, e.g. a `fingerprint_or_nil`
  / `{:ok, fp} | :unavailable` variant. No value or key material in any term, log line or message.
Failing tests first: ENV-only without `NEBU_INTERNAL_SECRET`: `fetch/1` returns the env value, `status/1` returns the env status with a nil
fingerprint, `put/3` returns/raises the fail-closed error, no value in the error term.

### 4. Recurring `secret_env_conflict` after a key was removed from the keyring
After a key was removed from the keyring (compromise procedure) the stored fingerprint of an active DB version no longer matches any keyring key.
`Secrets.Boot` then writes one `secret_env_conflict` audit row per affected secret on EVERY boot while that DB version stays active (the stored
fingerprint is immutable and never re-keyed). Required, in this order of preference:
- (a) If it can be done cheaply and safely: write the conflict audit row only once per `(secret name, db version, env fingerprint)`. Look at how
  the audit table is queried elsewhere before choosing the mechanism; do not add a migration for this and do not make the boot check slower in
  the normal case. If this needs a schema change or is not safe, do (b) only and say so in the report.
- (b) Document "one conflict row per boot until a new version is set or the env variable is removed" in ADR-033 section 7 and in the secrets
  admin documentation, plus the remedy (set a new version through the Secrets page).
The behaviour for a REAL conflict (env differs from the active DB version) must stay exactly as today: one audit row on the first boot.
Failing test first for (a) when chosen.

## Docs to update
ADR-033 (section 7: purpose separation rule, ENV-only fingerprint absence, conflict audit behaviour), CHANGELOG `[Unreleased]`,
docs/stories/secrets-module/follow-ups.md (mark each of the four items FIXED, or document the decision and why).

## Must not break
- server/test/nebu/secrets/fingerprint_hmac_test.exs (all HMAC fingerprint tests of the previous bug run stay green and unweakened).
- `Secrets.TestSupport.isolate!` must run FIRST in a setup of any secrets test.
- Tests that touch ENV: do not leak process env between tests (existing helpers).
- Run touched test files in the container WITH `--include integration` (migrated DB: run `Nebu.Release.migrate()` first).
