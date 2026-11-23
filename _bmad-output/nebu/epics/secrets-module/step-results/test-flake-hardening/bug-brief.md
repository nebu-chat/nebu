# Bug run: test-flake-hardening (epic secrets-module)

Source: docs/stories/secrets-module/follow-ups.md (last bullet of "secrets-compliance-hardening", "known flakes" lines of earlier runs), pipeline-state log 2026-11-16..19.
Owner request 2026-11-19: "mach mit dem Flake-Härtungs-Story weiter". Prior art: docs/stories/bugfix/integration-test-flakes-fix.md (triage A-F, J, done).
Scope: TEST-ONLY (server/test, test support helpers, Makefile test target). No server/lib change, no migration, no UI (ui=false, matrix=false).
A full integration run (~14.4k tests) on a shared dev machine produces 1-11 failures that all pass alone. Goal: find the root cause per test and remove it. NO blanket retries, NO sleeps-as-fix, NO @tag :skip, NO loosening an assertion until it is meaningless.

## Items (root cause first, then fix; read the test AND its support module before changing anything)

1. MemberSliceGateTest FIFO order test (fails under load, 12/12 alone)
2. StatePredecessorsDbTest AC1(h) EXPLAIN seq-scan check (planner choice depends on table stats/size left by other tests; fails under load, 42/42 alone)
3. RateLimitTakeAllTest (13/13 alone) and MembershipWriteLimitsCycle1HttpTest (11/11 alone): suspect global rate-limit clock/buckets/env shared across async tests
4. RoomTagsTest /sync delivery (10 failures in one run, 85/85 alone) and RoomKeysBudgetHttpTest (1)
5. WarRoomExclusiveScopeTest: leftover war_room_sessions row / unique_violation; needs per-test cleanup or unique scope
6. OidcPlugTest "token denylist (F-1)": FAILS when oidc_plug_test.exs runs alone (also on HEAD) -> order dependency on state another file sets up; make the test set up its own precondition
7. SyncRejoinFloorBoundDbTest (planner) and Migration000060 stamp test (pass alone)
8. MediaStorageUnreadableCredentialsTest: async log capture leaks an unrelated ensure_personal_room warning into the captured log -> assert on the relevant line only / isolate capture
9. The room_keys / to_device / power_levels / event_size / membership limits / create_room / oauth_revoke_lock family seen in the 2026-11-16 run (15 load flakes, 268 tests pass alone): find the COMMON shared state (rate limiter, application env, ETS table, DB rows) instead of patching 15 tests one by one; a shared helper fix is preferred.

Cross-cutting: tests must never write media.storage.* secret versions (append-only); Secrets.TestSupport.isolate! runs FIRST in a setup.

## Verification of the story
- For each item the dev records the root cause and how it was shown (isolation run, ordering reproduction via `--seed`, or reading of the shared state).
- A pair/ordering reproduction (e.g. the polluting file first, then the victim, same seed) is the "failing test" where it can be constructed; otherwise the defect is the reproduction and the regression guard is a unit test of the changed helper.
- Final gate: full `make test-integration` in a private compose project; the failure list must be a subset of the baseline pre-existing failures (OAuthSigningKeys, OAuthIdpDelegation AC6/D19 are out of scope) and the flakes of the list above must not reappear (2 full runs if time allows).

## Out of scope
Product defects found on the way (record them in follow-ups.md, do not fix), the 2 baseline failures, perf tests.
