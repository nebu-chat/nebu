# Code review - secrets-foundation

## Cycle 0 (opus): 0 CRITICAL, 0 MAJOR, 5 MINOR, 11 INFO
AC1-AC13 met; Kassandra secretbox-v2 LOW #2 met (single builder `Nebu.Secrets.aad/2`, length-prefixed, integer version, used by encrypt and decrypt).

MINORs (all fixed in dev cycle 1, verified by cycle-1 re-review):
1. `status/1` `writable?: false` in the `:env_unreadable` branch although ENV not first in chain (put succeeds) -> now `not state.env_authoritative?`.
2. Cache generation restarted at 0 after cache restart (stale snapshot re-insertable) -> monotonic `System.unique_integer([:positive, :monotonic])`.
3. Failed audit write did not stop `reveal/2` returning plaintext -> audit row written first, `{:error, :audit_failed}` without plaintext on error/raise/exit; posture re-check added.
4. `audit/5` rescued exceptions only, not exits (also `Boot.audit_conflicts/0`) -> `:exit` caught, name-only log.
5. `revoke/3` raised on versions >= 2^31 -> returns `{:error, :version_not_found}` before any I/O.

INFO (cycle 0): Ecto repo telemetry carries bound params (mitigated by log:false + sanitising QueryTelemetry); unsalted 64-bit fingerprint (ADR-accepted); table owner can bypass trigger (ADR-031 limitation; REVOKE comment corrected); no DB check on `active_version` semantics; empty `_FILE` edge (documented); `x`/`x_file` name clash not flagged by validator; every node audits conflicts at boot; ADR-033 `revoke/2` -> `revoke/3` (fixed).

## Cycle 1 re-review (opus): 0 MAJOR, 2 MINOR, 4 INFO
All five cycle-0 MINORs fixed correctly; no regression in leaks, AAD encoding, put/revoke transactions; AC1-AC13 still met.

MINORs (handed to dev cycle 2):
1. `reveal_test.exs` exit test uses `Nebu.Secrets.PutValidationTest.ExitingRepo` defined in another test file -> move `ExitingRepo` into `secrets_test_support.exs` next to `FailingRepo`, reference from both.
2. Docs drift after the reveal change: `Nebu.Secrets` moduledoc "An audit failure never breaks the operation" no longer true for `reveal/2`; story Dev Notes (reveal gate, check order) lack the posture re-check and `:audit_failed`.

INFO: `[Db, Env]` writable path covered by stub-store unit test only; theoretical fail-open if `Env.snapshot/0` ever errors (unreachable in practice); empty `_FILE` does not fall back to the plain variable (documented); cache restart test leaves `:fresh_store_for_test` key in ETS (harmless).
