# Bug: non-UTF-8 reveal leaks the secret into the crash log (Kassandra MEDIUM, secrets-admin-ui)

Source: docs/stories/secrets-module/follow-ups.md, section "Must be fixed before SECRETS_ALLOW_READ=true".

## Defect
`Nebu.Secrets.reveal/2` (server/lib/nebu/secrets.ex) returns whatever bytes the store holds. A value that is not valid UTF-8 can exist
(values that come from the environment; values set through the admin form are UTF-8 checked). `Nebu.Admin.SecretsLive.reveal/3`
(server/lib/nebu/admin/secrets_live.ex) puts the value into the assigns/diff; Jason raises `Jason.EncodeError` and its message contains the
full string, so the crash log holds the plaintext secret (violates the "No Sensitive Data in Logs" law).

## Required behaviour
1. `Nebu.Secrets.reveal/2` checks `String.valid?(value)` AFTER reading and BEFORE writing the audit row. A non-UTF-8 value returns
   `{:error, :not_displayable}`. No `secret_revealed` audit row is written (nothing was revealed). The error term, any log line and any
   exception message never contain the value or a prefix of it.
2. `Nebu.Admin.SecretsLive` maps `:not_displayable` to a notice that names the rule ("This value is not valid UTF-8 and cannot be shown in
   the browser.") and never the value. `revealed` stays nil.
3. A valid UTF-8 value (including multi-byte) still reveals exactly as before (regression guard), with its audit row.

## Test hints
- Existing tests: server/test/nebu/secrets/reveal_test.exs (unit, how reveal is exercised and how the ENV store is faked),
  server/test/nebu/admin/secrets_live_test.exs (LiveView reveal tests).
- The test file to fill: server/test/nebu/secrets/reveal_non_utf8_test.exs (scaffold; replace the placeholder, keep the `ac` tag naming).
  The LiveView case may go into secrets_live_test.exs instead when that file already has the reveal setup (then say so).
- A non-UTF-8 binary: `<<0xFF, 0xFE, "hunter2">>`. Assert with `refute inspect(result) =~ "hunter2"` and capture_log for the no-leak part.
