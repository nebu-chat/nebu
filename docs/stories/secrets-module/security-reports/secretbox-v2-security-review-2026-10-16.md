## Security Review — secretbox-v2 (epic secrets-module, SEC Gate 1, story-level)

**Diff scope:** staged diff on branch feature/secrets-module: `server/lib/nebu/web/secret_box.ex` (v2 envelope, HKDF-SHA256, kid, keyring incl. `NEBU_INTERNAL_SECRET_PREVIOUS[_FILE]`, `rewrap/2`), `server/lib/nebu/media/crypto.ex` (`encrypt/4`, `decrypt/4` with AAD), `server/lib/nebu/admin/bootstrap_live.ex` (OIDC client secret now delegates to SecretBox), `server/lib/nebu/media/storage_config.ex` (comment only), tests (`secret_box_test.exs`, `crypto_aad_test.exs`, `bootstrap_live_secret_rotation_test.exs`, `storage_config_test.exs`), CHANGELOG, ADR-033 §7, helm values/secret template, docker-compose comment. Pipeline step results under `_bmad-output/` were read for context only. Callers of SecretBox outside the diff (`Nebu.Admin.Auth`, `Nebu.Matrix.HttpPublic`, `Nebu.Matrix.Session.RefreshWorker`, `Nebu.Matrix.SsoLogin`, `Nebu.Media.StorageConfig`, `Nebu.Admin.Endpoint` session options, `config/runtime.exs`) were checked for fail-open and leakage behavior.
**Date:** 2026-10-16
**Reviewer:** Kassandra (independent view; prior code-review reports were read, not adopted)
**Known accepted risk (owner, 2026-10-16, not re-flagged):** v2 blobs are written immediately, with no rolling upgrade or downgrade. A release note exists (CHANGELOG, ADR-033 §7).

### Findings

| # | Severity | Location | Vulnerability | Remediation |
|---|----------|----------|---------------|-------------|
| 1 | MEDIUM | `server/lib/nebu/web/secret_box.ex:57-68` + all call sites (`admin/auth.ex:231,365`, `matrix/http_public.ex:404,827`, `matrix/session/refresh_worker.ex:380`, `media/storage_config.ex:653,655`, `admin/bootstrap_live.ex:279`) | Cross-location ciphertext substitution (confused deputy). AAD support exists, but no call site passes `aad:`. Every new v2 blob is still location-independent, so someone with DB write access can copy any blob into another row and make the server decrypt it. Pre-existing for v1, and this story does not close it. | Wire a non-empty, location-specific `aad:` into every call site. Story 02/04 cover only the new `secrets` table and media storage. Add explicit follow-up work for Matrix session RTs, the admin cookie RT and `server_config.oidc_client_secret`. Migrate with `rewrap(blob, aad: ctx, from_aad: "")`. |
| 2 | LOW | `secret_box.ex:141-147`, `crypto.ex:52,66` | AAD semantics are weak for future callers. `aad: ""` is the same as no AAD (no binding). AAD is a raw binary with no canonical encoding, so ad-hoc concatenations can collide. | Make SecretBox build the AAD itself from a structured context, e.g. `aad: {domain, name, version}` encoded with length prefixes, or reject `aad: ""` once the call sites are wired. Pin story 02's `name <> ":" <> version` to an integer version, or use a length-prefixed form. |
| 3 | LOW | `secret_box.ex:230-262` | Root-secret normalization is asymmetric. `NEBU_INTERNAL_SECRET` (env) is not trimmed, `NEBU_INTERNAL_SECRET_FILE` is trimmed, and `…_PREVIOUS` entries are trimmed and split on `,`/newline. A former current secret with surrounding whitespace or a comma cannot be put into PREVIOUS byte-for-byte. Its kid/key changes, so old blobs become unreadable. Users then have to log in again (fail closed), and StorageConfig silently uses the env/default credentials. | Use one normalization function for all sources (trim everywhere). Use newline-only splitting for the `_FILE` variant, or reject current secrets that contain `,`/newline at boot. Document this in the runbook. |
| 4 | LOW | `secret_box.ex:265-275`, `media/storage_config.ex:898-919`, `admin/auth.ex:196-199` | A broken keyring source is only noticed per call. An unreadable `…_PREVIOUS_FILE` makes every `decrypt`/`rewrap` raise. StorageConfig rescues the error and quietly switches to the env/default S3 credentials (with only a warning log). `refresh_admin_session` crashes with a 500 instead of a clean redirect. Nodes boot successfully with a broken keyring. | Validate the whole keyring once at boot (Application start / `runtime.exs`) and refuse to start when a configured `_FILE` is unreadable. Optionally cache the parsed keyring. Keep the StorageConfig fallback, but raise its visibility (e.g. an admin UI banner). |
| 5 | LOW | `secret_box.ex:202-208`, `230-249`; `admin/endpoint.ex:30-33` | No minimum length/entropy check on root or previous secrets, and the kid is a publicly visible fingerprint. The kid (32-bit SHA-256 of the secret) is stored in DB rows and in the admin session cookie (signed, not encrypted). For a weak secret it allows a cheap offline guess check (one SHA-256 per guess). This is only marginal: the GCM tag and the cookie HMAC were already offline oracles. | Enforce a minimum of 32 bytes for `NEBU_INTERNAL_SECRET[_FILE]` and every PREVIOUS entry at boot. Optionally set `encryption_salt` on the admin `Plug.Session` so the encrypted RT blob is not visible client-side. |
| 6 | LOW | ADR-033 §7 rotation runbook | Compromise-driven rotation is not covered. All keyring keys are trusted for authenticity. Keeping a compromised secret in PREVIOUS lets anyone holding it forge blobs that will be accepted. Retiring it is "not yet supported", so a compromised root secret cannot currently be removed without data loss. | State explicitly in §7 that rotation does not yet support the compromise case. For compromise, require forced re-entry (re-save storage credentials, re-run bootstrap, invalidate sessions) instead of keeping the old key. Prioritize the rewrap/kid-inventory tooling. |
| 7 | INFO | `secret_box.ex:202-216` | Crypto design checked and found correct (details below). | none |
| 8 | INFO | `secret_box.ex:156-198` | Downgrade / v1-v2 confusion checked: not exploitable (details below). | none |
| 9 | INFO | `secret_box.ex:104-127` | `rewrap/2` on a v1 blob ignores `from_aad`. This binds a location-independent blob to the new AAD (laundering a swapped-in blob during migration). | Future migration tooling must only rewrap a v1 blob in the row it was read from, and treat the result as trusted only to the extent the source row was. |
| 10 | INFO | `secret_box.ex:239`, `storage_config.ex:912` | `NEBU_INTERNAL_SECRET_FILE` is still read with `File.read!`. The `File.Error` text contains the path (not secret material) and is NOT a `RuntimeError`, so the StorageConfig rescue does not catch it. A missing root file crash-loops the GenServer. Pre-existing. | Same boot-time validation as #4, or a path-free `RuntimeError` like the one used for PREVIOUS_FILE. |
| 11 | INFO | `secret_box.ex:57,76,104` | A non-binary plaintext in `encrypt/2` (or a non-binary blob with non-list opts) still produces a `FunctionClauseError` carrying the arguments. All current callers pass binaries. | Optional: add a catch-all clause that raises an `ArgumentError` without the arguments. |
| 12 | INFO | per-call keyring | Each `decrypt` reads up to two files, computes N SHA-256 kids and (v2) one HKDF + GCM. The cost is negligible. Inputs are server-side (DB rows, signed cookie), not attacker-supplied blobs, so this is not a DoS amplifier. | Covered by the #4 caching suggestion. |
| 13 | INFO | logging / errors | No Sensitive Data in Logs law: complied with (details below). | none |
| 14 | INFO | cluster-safety | No process registration or PubSub changes. The keyring is per node from env. The runbook invariant "every node has the new key before any node uses it" covers the multi-node case. Compliant with `skills/nebu-conventions/cluster-safety`. | none |

### Detail

**Finding #1 — AAD binding is available but not used, so cross-location substitution still works** [MEDIUM]
The story's purpose is that "a ciphertext cannot be copied into another secret's row". It implements the mechanism but explicitly leaves call sites unchanged (Out of scope). As a result, every blob written from this release on is a v2 blob with empty AAD, which is just as location-independent as v1. An example chain for an attacker with DB write access but no root secret (the threat model at-rest encryption exists for: SQL injection, a stolen writable backup, a compromised DB account):
1. Copy a user's encrypted OIDC refresh token blob from `sessions` (or `server_config.oidc_client_secret`) into `media_storage_config.access_key_encrypted`.
2. Point the storage `endpoint` (DB-configurable) at an attacker host.
3. StorageConfig decrypts the blob as "access key". SigV4 sends the access key id in clear in the `Authorization: ... Credential=<access_key>/...` header to the attacker. The attacker has now decrypted a SecretBox blob.

The same confused-deputy pattern applies between `server_config.oidc_client_secret` (sent to the IdP token endpoint) and any other blob. This is pre-existing and needs DB write access plus a chain, so MEDIUM and advisory, not blocking. The design itself is sound for the fix: `open_v1/3` refuses v1 under non-empty AAD (`secret_box.ex:185`), so once call sites pass AAD, old location-independent blobs cannot be substituted in. Remediation: track explicit AAD wiring for all four legacy locations, not only the `secrets` table (story 02) and media storage (story 04). The Matrix session RT, the admin cookie RT and the bootstrap OIDC client secret are currently not covered by any story in the epic.

**Finding #2 — AAD semantics** [LOW]
`fetch_aad!` treats `aad: ""` the same as no option. A future caller computing an AAD from data that can be empty silently gets no binding. Raw-binary AAD invites ambiguous concatenations; for example, story 02's `name <> ":" <> version` is only unambiguous while `version` stays an integer. Prefer SecretBox-owned canonical encoding.

**Finding #3 — Normalization asymmetry** [LOW]
`root_secret!` trims only the `_FILE` source. `previous_secrets/0` trims every entry and splits on `,`, `\n` and `\r\n`. If an operator rotates away from an env-provided secret that had a trailing newline/space, or from any secret containing a comma, the PREVIOUS entry differs from the original bytes. The kid differs, and old v2 and v1 blobs fail closed. The impact is availability (re-login) plus the StorageConfig substitution path (#4). It is not a confidentiality issue.

**Finding #4 — Per-call fail-closed instead of boot-time fail-fast** [LOW]
Failing closed per call is correct for auth: the admin refresh does not proceed, and Matrix `/refresh` returns 401. But the StorageConfig rescue turns a keyring misconfiguration into a silent credential substitution: the env/default credentials are sent to the DB-configured endpoint. That is the same class as the earlier MINOR-2(a). Validating at boot removes the whole class.

**Finding #5 — Secret strength / kid fingerprint** [LOW]
`root_secret!` only rejects `""`. HKDF is not a password KDF. Combined with the 8-hex kid exposed in DB rows and in the admin cookie (the `Nebu.Admin.Endpoint` session is signed-only), a short secret can be checked offline with one SHA-256 per guess. The kid is domain-separated (`"nebu.secretbox.v2.kid:"`), so it does not equal any key or `secret_key_base` (SHA-512 of the file).

**Finding #6 — Compromise rotation** [LOW]
In GCM, the integrity guarantee depends on the key staying secret. Every keyring entry decrypts, so a leaked old secret kept in PREVIOUS lets an attacker with DB write access forge accepted blobs (e.g. their own storage credentials, or an admin cookie RT if they also hold `secret_key_base`). The runbook should state this limitation explicitly.

**#7 — Crypto design (verified)** [INFO]
- HKDF implementation matches RFC 5869: PRK = HMAC-SHA256(salt = 32 zero bytes, IKM = secret); OKM = HMAC-SHA256(PRK, info || 0x01); L = 32 in one block.
- Empty salt is acceptable for a high-entropy IKM.
- `info` = `"nebu.secretbox.v2:" <> kid` gives domain separation from v1 (`SHA-256(secret)`), from the kid derivation and from the admin `secret_key_base` (`SHA-512`). Key separation between v1 and v2 holds.
- Nonce: 96-bit `strong_rand_bytes` per seal, including `rewrap`. Collision risk is negligible below about 2^32 seals per kid.
- The 16-byte tag is checked by `:crypto.crypto_one_time_aead`.
- The 3-arity `Crypto` functions are unchanged, and `encrypt/4` with `<<>>` is byte-identical.

**#8 — Downgrade / format confusion (verified)** [INFO]
- The `v2.` prefix contains non-hex `v`, so a v1 blob can never parse as v2 and vice versa.
- Malformed `v2.` input does not fall through to v1 (`parse("v2." <> _) -> :error`).
- v2 selects the key strictly by kid (`List.keyfind`); there is no probing.
- v1 is refused under non-empty AAD, so later AAD-bound reads cannot be downgraded to an unbound v1 blob.
- An unknown kid and a tag failure return the same `{:error, :decrypt_failed}`, so the kid gives no usable oracle (blobs are not attacker-supplied at runtime; the admin cookie is HMAC-signed).
- The v1 multi-key probe is bounded by keyring size and only accepts a blob that authenticates under a configured key.
- A kid collision (2^-32 per pair) silently drops the later entry (`uniq_by`). This fails closed.

**#13 — Logs / error leakage (verified against the No Sensitive Data in Logs law)** [INFO]
- `SecretBox` and `Crypto` contain no `Logger`/`IO`/`inspect`.
- `ArgumentError` messages name only the option atom.
- The PREVIOUS_FILE error names only the variable (no path, content or OS reason).
- StorageConfig logs only `inspect(:decrypt_failed)` and that path-free message.
- `BootstrapLive.decrypt_secret/1` maps `{:error, _}` to `""`. This is pre-existing and not a substitution risk: an empty client secret is never replaced by another credential and fails at the IdP (`SsoLogin`, `Auth.oidc_config`). Without a root secret, a non-empty blob now raises in the SSO/admin login path. That is fail-closed and acceptable.
- Tests use synthetic secrets only.
- CHANGELOG/ADR/helm/compose edits contain no secret values.

### Summary

CRITICAL: 0 — would block
HIGH: 0 — would block
MEDIUM: 1 — advisory, address before epic end (#1: wire AAD into all call sites, including the legacy locations not covered by stories 02/04)
LOW: 5 — advisory (#2-#6)
INFO: 8 (#7-#14)

**Verdict:** APPROVED (CLEAN, no CRITICAL/HIGH)
