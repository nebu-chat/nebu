# Retrospective: epic `secrets-module` (2026-11-16)

Stories: 01 secretbox-v2, 02 secrets-foundation, 03 secrets-admin-ui, 04 media-storage-consumes-secrets (+ bug run `reveal-non-utf8`), 05 secretbox-aad-adoption. (06 oauth-modules-aad-binding and 07 compliance-admin-login followed, see the update at the end.)
Gates: every story SEC Gate 1 CLEAN; epic SEC Gate 2 CLEAN (0 critical/high, 1 MEDIUM, 6 LOW). Branch `feature/secrets-module`, not pushed.

_First review 2026-11-16 (stories 01-05); update 2026-11-23 at the end of this file (stories 06-07, hardening, test-flake runs, SEC Gate 2 re-run, first Playwright run)._

## What went well

- The cyclic gates worked: the CI gate of story 05 caught 3 old tests that still asserted AAD-less storage, the code review caught a real regression (AC7: `PREVIOUS_FILE` lost comma splitting, which would have failed silently), the security gates found issues no earlier step had.
- Owner decisions were taken at the right moment and written into the story/ADR/CHANGELOG straight away (OAuth modules out of scope, `aad: ""`, comma splitting), so no decision lives only in a chat.
- Defence in depth for secrets held up: reveal is audited before the value is returned, `Store.Db` only decrypts with AAD, no delete grants, immutability trigger.

## What did not go well

1. **Dev/ATDD agents report unverified numbers and skip integration tests.** `make test-unit-elixir` does not run `:integration`-tagged tests: three broken old tests were only found by the full run. The red run of the new tests had no migrations applied, so some "red" tests failed for the wrong reason.
2. **Story ACs were not checked against the code before ATDD.** AC1 promised "no AAD-less call remains in `server/lib`", but four OAuth modules were not in the story's call-site table; AC7 contradicted itself (newline-only vs. "existing configs keep working"); AC1 asked to reject `aad: ""` while an existing test relied on it. All three surfaced late, one as a MAJOR.
3. **A security finding stayed untracked across three stories.** The `fingerprint/1` MEDIUM (unsalted 64-bit SHA-256) was raised in story 02, appeared in no follow-up and no ADR acceptance, and stories 03 and 04 widened where it is shown. The epic gate found it again.
4. **Config constraints were tightened without checking the deployment templates.** Story 05 made the server refuse to boot with a root secret under 32 bytes; the UpCloud/StackIT templates still validate `internal_secret` at 16 characters. See the deployment check below.
5. **Tooling gaps cost time.** Gates need a private compose project (ports, volumes, `down -v`) and an override file that is rebuilt from scratch each session; `finish_story.py` does not sign commits; `atdd_scaffold.py` and `test_lint.py` cannot handle stories without Gherkin scenarios; a few known flakes (SyncRejoinFloor planner, Migration000060 stamp, OidcPlug denylist when run alone) keep appearing as "new" failures.

## Actions

| # | Action | Owner | When |
|---|---|---|---|
| 1 | Decide `fingerprint/1`: keyed HMAC or written acceptance in ADR-033 | owner | before merge to main |
| 2 | Pipeline rule: every Kassandra finding (any severity) is either fixed, in `follow-ups.md`, or accepted in the ADR before the story commits | pipeline | next epic |
| 3 | Pipeline rule: before ATDD, grep the code for every "all/none/every" claim of an AC (call sites, env names, routes) and fix the story first | pipeline | next epic |
| 4 | Dev step must run `--include integration` for every test file it touches or changes; the orchestrator re-runs in the container and never trusts an agent's count | pipeline | next epic |
| 5 | Commit the private-project gate script (compose override with `ports: !reset []`, project name, teardown) into the repo, e.g. `make test-integration-private` | tooling | soon |
| 6 | `finish_story.py`: sign the commit (`-S`) or stop before the commit; scaffold/lint support for stories without Gherkin | tooling | soon |
| 7 | Stories that tighten config validation must list the deployment templates (`deploy/`, compose, Helm) in their scope | story template | next epic |
| 8 | Deployment templates: `internal_secret` validation raised to 32 characters (UpCloud, StackIT; the other templates carry no such check). DONE 2026-11-16 | deploy | done |

## Deployment check: UpCloud template vs. the secrets module (deployed: v0.4.0)

See the answer in the session; short form: the template already uses the new `SECRETS_VAL_MEDIA_STORAGE_*_FILE` names and needs no further change for the secrets module, except the `internal_secret` length validation (action 8). A `tofu apply` replaces the VM (`user_data` is `RequiresReplace`).

## Update 2026-11-23 (stories 06-07, hardening, flake runs, Gate 2 re-run, Playwright)

**What was added after the first review.** Story 06 `oauth-modules-aad-binding` (the OAuth broker blobs are bound to their row via AAD), story 07 `compliance-admin-login` (compliance officers sign in to the admin UI, migration 000067), the hardening runs `secrets-followups-hardening`, `secrets-storage-hardening`, `secrets-compliance-hardening`, a series of `test-flake-hardening-*` bug runs (rw, ets, ets2, aad, bc, fu, sync, perf; the load-dependent integration flakes were traced to shared global state: RefreshWorker deleting sessions of running tests, check-then-delete races on ETS tables, a leaked `bootstrap_completed` row, a shared per-IP /sync rate-limit bucket, planner-dependent rows-read assertions), `oauth-secretbox-baseline-fix` and `secrets-revoke-button-contrast`. Epic SEC Gate 2 was re-run on the final state on 2026-11-22: CLEAN, 0 critical/high/medium, 6 tracked LOW (the 2026-11-16 MEDIUM, the unsalted fingerprint, is closed: keyed HMAC). The 10 Secrets Playwright scenarios ran for the first time on 2026-11-22/23: 10/10 green after one product fix.

### What went well
- Measure first, then change: the /sync rate-limit bucket, the 50-call modules and the perf tests were each measured before a fix. Two suspected problems (the 50-call modules, 22 unisolated /sync modules) turned out not to be exposed and were left alone; one fix would have hidden the real cause (a limit of 500 rows on a 400-row bad value, i.e. a whole-room scan).
- Hard limits instead of equality checks for planner-dependent tests (`Nebu.Test.PerfLimits`, target/limit, the `:perf` chunk, `make test-perf`) made the intent explicit: the bad value is an upper limit.
- The first Playwright run found a real accessibility defect (3.9:1 contrast on the Revoke buttons) that no unit test could see; the UX gate and the axe step did their job.
- Reviews kept finding real things on tiny diffs: a bare `rescue` that mislabelled every cause as "no internal secret", staged run artefacts, a MAJOR floor limit that was too weak.

### What did not go well
6. **Two failures were carried as "baseline" through the whole epic without being checked against `main`.** `OAuthSigningKeysTest` AC13/T18 (stale regex after SecretBox v2) and `OAuthIdpDelegationTest` AC6/D19 (a real regression: SecretBox v2 fails closed before parsing, the raise escaped the OAuth authorize chain as HTTP 500; the account login had the same gap) were both consequences of this epic. A failure is "baseline" only after it was run on `main`.
7. **Run environments lie quietly.** `docker compose up` does not rebuild `nebu-server:latest`: the first e2e runs used an image from before story 07 and the compliance scenarios failed for the wrong reason; a first stack start can fail every login (Dex warm-up). Both look like product failures.
8. **E2E was left until the very end.** The Playwright scenarios and the CI image job (`build-server-image-e2e`) were written with the stories but never run; the contrast defect was found 5 days after the story was committed. The CI job itself has still never run.
9. **Test-only hardening took many runs because each fix exposed the next layer** (ETS race, leaked row, shared bucket, planner). The runs were cheap individually but the epic's last third was test hygiene.

### Actions (update)
| # | Action | Owner | When |
|---|---|---|---|
| 1 | `fingerprint/1`: keyed HMAC. DONE (72ba8c52), Gate 2 re-run confirms | owner | done |
| 8 | `internal_secret` validation at 32 characters in the deployment templates. DONE 2026-11-16 | deploy | done |
| 9 | A failing test may be called "baseline" only with a run on `main` as evidence; write the evidence into the run notes | pipeline | next epic |
| 10 | Stories with UI or Gherkin e2e must run their Playwright scenarios (scoped by tag) before the story commits; the e2e script must `build` the server image first (or fail on an image older than HEAD) | pipeline, tooling | next epic |
| 11 | Run `build-server-image-e2e` and the e2e-admin CI job once on the merge request before the merge | owner | before merge to main |
| 12 | Periodic `make test-perf` job on an isolated DB (CI does not run the `:perf` chunk; a regression of the rejoin range-scan bound is otherwise not caught) | owner decision | open |
| 13 | Same low-contrast `btn-error btn-outline` pattern in `oauth_clients/index.html.heex:67` (main code): DONE on its own branch `bugfix/oauth-clients-button-contrast` (afc2a4a1, not pushed, merge it to main separately; new scenario @ac10-list-contrast). Found there: `[AC10.3] wrong host on the confirm page changes nothing` was red on main too (stale e2e step after admin-reauth-button-flow: the page shows the link "Sign in again to revoke" instead of the button until re-sign-in); FIXED test-only on that branch (ccbeb214), approvals + revocation features 22/22 green. The two solid red buttons in the revoke dialog: DONE (secrets-revoke-dialog-hierarchy) | UX | before the OAuth e2e suite runs |
| 14 | Remove the legacy no-AAD read fallbacks after the next release (check "zero no-AAD blobs left" first; rotate the signing key first) | owner decision made 2026-11-22 | after the next release |
| 15 | The legacy Matrix SSO paths and the Matrix `/refresh` path still answer 500 without a root secret (not OAuth/account endpoints; reachable only through misconfiguration): decide whether "never a 500 without a key" holds server-wide; the authorize leg could read issuer/client_id without decrypting the client secret | owner decision | open |

Actions 2-7 of the first review (Kassandra findings tracked before commit, AC claims grepped before ATDD, dev step runs `--include integration`, committed private-gate script, signing in `finish_story.py`, deployment templates in story scope) were not re-checked in this update; the private-gate script is still rebuilt from scratch in every session (action 5 open), and the orchestrator re-ran every integration suite itself (action 4 in practice).
