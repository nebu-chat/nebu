## Security Review — reveal-non-utf8 (secrets-module, bug run)

**Diff scope:** `git diff --staged -- server`: `Nebu.Secrets.reveal/2` gains a `displayable/1` step (`String.valid?/1`) between the read and the audit write; `Nebu.Admin.SecretsLive` maps `:not_displayable` to a fixed notice; new unit test `reveal_non_utf8_test.exs` and 2 LiveView cases. Closes Kassandra MEDIUM (secrets-admin-ui review, 2026-11-13: non-UTF-8 reveal leaks the plaintext into the crash log through `Jason.EncodeError`).
**Date:** 2026-11-14
**Prescan candidates:** none (empty candidates file).

### Leak class verification (not just the one path)

| Route for a stored/revealed value | Result |
|---|---|
| LiveView assign / diff (`revealed.value`, Jason encode of the diff) | Closed. Only `{:ok, value}` reaches `assign(revealed: ...)`; `{:ok, value}` is now only returned after `String.valid?`. Every valid UTF-8 binary is Jason-encodable (default `escape: :json`), so `Jason.EncodeError` with the value cannot be raised from this assign any more. |
| Error term | `{:error, :not_displayable}`: a bare atom, no value or prefix. |
| Logger calls | `displayable/1` logs nothing; `safe_reveal` rescue logs only `error.__struct__`; `write_audit` is not reached. No new log line. |
| Exception messages | `displayable/1` has `when is_binary(value)` guard, but `read/1` only returns `{:ok, value}` when `is_binary(value)`, so no `FunctionClauseError` (which would print args) is reachable. |
| Audit payload | Unchanged (name, version, fingerprint), and not written at all on refusal. |
| Telemetry / crash report | No `:telemetry.attach` on LiveView events in `lib/` (only `Nebu.Repo.QueryTelemetry`). LiveView process no longer crashes on this path (test asserts `Process.alive?`), so no crash report carrying socket assigns. |
| Bypass: cache | The check runs on the final value from `read(resolution)` after the chain walk, regardless of whether the snapshot came from `Cache` or a fresh load. |
| Bypass: ENV vs DB source | Source-agnostic: one check after `read/1`, which covers Env (var + secret file) and Db (decrypted) resolutions alike. |
| Bypass: order in `reveal/2` | `actor -> reveal_allowed -> registered -> root secret -> resolve -> read -> displayable -> write_audit -> {:ok, value}`. The check is strictly before the audit write and before the only `{:ok, value}` return; the fake-failing audit repo test proves the audit write is never attempted. |
| Other cleartext exits | `reveal/2` is still the only bare-binary cleartext exit to the UI; `fetch/1` consumers do not render values (unchanged, out of diff). |

The leak class described in the MEDIUM is closed.

### Findings

| # | Severity | Location | Vulnerability | Remediation |
|---|----------|----------|---------------|-------------|
| 1 | LOW | server/lib/nebu/secrets.ex:336-345 (`validate_value/2`) | `put/3` accepts non-UTF-8 values (accepted gap (a)); earlier "form checks UTF-8" statement was wrong at the domain level | Optional: add `String.valid?` to `validate_value/2` for non-binary-typed entries, or document that only the transport enforces it |
| 2 | LOW | server/lib/nebu/secrets.ex:227-243 | A refused reveal (`:not_displayable`, also pre-existing `:read_disabled`) leaves no audit/log trace (accepted gap (b)) | Optional: audit `secret_reveal_refused` with `outcome: "failure"` and `reason` atom only (name + version + fingerprint, never the value) |

### Detail

**Finding #1 — put/3 accepts non-UTF-8 values** [LOW]
`validate_value/2` checks binary, non-empty, size and PEM shape, not UTF-8. The only caller in `lib/` is `Nebu.Admin.SecretsController`, behind the admin endpoint's `Plug.Parsers` (`:urlencoded, :multipart, :json`, default options). Plug's urlencoded and multipart parsers default to `validate_utf8: true` and validate AFTER percent-decoding (`Plug.Conn.Query.decode_www_form`); the raised `InvalidQueryError` / `BadEncodingError` message carries only the offending byte number, never the value; Jason rejects invalid bytes in JSON strings. So non-UTF-8 DB values are reachable only via an in-process caller (IEx/remote console, future code), i.e. by someone who already holds the root secret context. With this diff such a value is refused at reveal without leak, so the gap no longer has a confidentiality consequence. Defence-in-depth only. Note: secrets may legitimately be binary (keys) for `fetch/1` consumers, so a hard UTF-8 rule in `put/3` would need a registry type decision; documenting it (as the new `reveal/2` @doc already does) is acceptable.

**Finding #2 — refused reveal is unaudited** [LOW]
Nothing is revealed on refusal, so there is no confidentiality event to account for, and the behaviour is consistent with the existing `:read_disabled` / `:not_set` refusals, which are also unaudited. The forensic loss is "a compliance user tried to reveal X" for a value that cannot be shown. That is a detection/hardening gap, not an exploit path: the attempt cannot be repeated into a leak (refusal is stable, no state consumed, test `reveal-non-utf8-repeatable`). If added later, the refusal audit must carry only name/version/fingerprint/reason atom and must not fail the call (put/revoke policy), and must be rate-insensitive (no amplification beyond the existing per-click audit volume).

### Judgement on (a)/(b) before SECRETS_ALLOW_READ=true

Neither (a) nor (b) needs to be fixed before `SECRETS_ALLOW_READ=true`. The pre-ALLOW_READ blocker was the plaintext leak into the crash log; it is closed for every source and every order, and both remaining gaps have no path to a value leaving the process. Track both in `docs/stories/secrets-module/follow-ups.md` as advisory hardening.

Minor note (no finding): the comment in `secrets_live_test.exs` says a non-UTF-8 value is "only reachable through the ENV store"; the `reveal/2` @doc correctly says ENV, secret files, and DB via `put/3`. Align the test comment.

### Summary

CRITICAL: 0 — block commit
HIGH: 0 — block commit
MEDIUM: 0 — advisory, address before epic end
LOW: 2 — advisory

The earlier MEDIUM (secrets-admin-ui 2026-11-13, non-UTF-8 reveal crash-log leak) is RESOLVED by this diff.

**Verdict:** APPROVED
