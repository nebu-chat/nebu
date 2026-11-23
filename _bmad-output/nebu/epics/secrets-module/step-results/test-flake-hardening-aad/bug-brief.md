# Bug run: test-flake-hardening-aad - AdminSecretAadTest AC3 "own sub keeps the mount alive" depends on a leaked `server_config.bootstrap_completed = 'true'`

Scope: TEST-ONLY (server/test). NO change in server/lib (the gate is correct: an instance that has not finished the bootstrap wizard funnels every LiveView to /admin/bootstrap).

## Root cause (PROVEN 2026-11-20, evidence in exp-fresh-db-alone.log, exp-18-runs-used-db-summary.txt)
`test/nebu/admin/admin_secret_aad_test.exs` AC3 "a blob bound to the admin's own sub keeps the mount alive" calls `Nebu.Admin.Auth.on_mount(:require_admin, ...)`. `on_mount/4` first computes
`completed = bootstrap_completed?()` (server/lib/nebu/admin/auth.ex ~l.2025: reads `server_config.bootstrap_completed`; `{:ok, %{rows: [["true"]]}}` -> true, no row -> false) and `mount_admin/3`
returns `{:halt, redirect(socket, to: "/admin/bootstrap")}` when it is false. The test never sets the flag (no `bootstrap_completed` in the file) and does not use the existing seam
`Application.put_env(:nebu_http, :admin_bootstrap_store, fn :bootstrap_completed?, [] -> {:ok, true}; _, _ -> :default end)` (see layouts_nested_nav_test.exs l.182-188). It passes only if some earlier test left
the row `bootstrap_completed = 'true'` in the shared DB (35 test files touch it; the row is never cleaned up).
Evidence: fresh DB volume (no row) + the file alone: 13/14, AC3 fails; after that run the row is "true" (written by another test of the same file and leaked), every later run passes
(18/18 runs of a 7-file combination with the row present, also 6 under CPU stress; the same seed that failed once passed twice) = an order/DB-state dependency, NOT load, NOT a race, NOT the SecretBox key
(lib never writes :admin_secret_at_rest; AAD and key were fine). Full-run failures happen when AC3 runs before the first test that writes the row (it failed in the full run of test-flake-hardening-ets and
in the first run after a stack start).

## Required
1. RED first: a deterministic regression test in admin_secret_aad_test.exs (AC3 describe, tag ac: "AC3") that removes the stored `bootstrap_completed` row (privileged SQL through the existing helpers, remembering the old value and
   RESTORING it in an on_exit that tolerates both cases; the module is async: false) and then asserts the own-sub mount is `{:cont, _}` exactly like the existing AC3 test. It must fail today (halt to /admin/bootstrap).
2. FIX: make the AC3 mount tests independent of the DB: install the `:admin_bootstrap_store` seam returning `{:ok, true}` for `:bootstrap_completed?` (and `:default` for everything else) in the AC3 describe (or the shared setup if
   other tests of the file need it), restoring the PRIOR env value in on_exit (do not blindly delete: restore what was there). Do not write to server_config for it. The "another admin's sub halts and redirects to /admin/login" test must keep its meaning.
3. AUDIT (list only in audit.md, do not fix): other tests in server/test that mount a LiveView / call `Nebu.Admin.Auth.on_mount` or `bootstrap_completed?`-dependent pages without the seam and without writing the row
   themselves (candidates for the same fresh-DB flake), and which test of the AAD file writes the leaked row.
4. No change in server/lib, no sleep, no retry.

## Gate
Private stack `nebu_flake` (scratchpad exp.sh), `--include integration`: the AAD file ON A FRESH DB VOLUME alone (red before: 13/14; green after, run it 3 times with different seeds on the fresh volume and once more on the
used one), together with the neighbours (the touched files), then ONE full integration run on a fresh volume (expected: only the 2 pre-existing failures OAuthSigningKeys, OAuthIdpDelegation + load flakes recorded in follow-ups.md; run any other failure alone on a fresh volume before judging).
