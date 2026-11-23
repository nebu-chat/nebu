# Diagnosis: RegressionSyncLoadTest (200 concurrent /sync clients) and exit 137

- Symptom: `make test-integration` killed with 137 (Docker `oom` event on the elixir:1.19-alpine test container, confirmed via `docker events`) during `Nebu.Web.RegressionSyncLoadTest`, 7 of 8 attempts since cycle 0, with the Docker VM at 7.75 GiB shared with other sessions' stacks.
- After the owner raised the VM to 16.55 GiB / 14 CPUs: ran `regression_sync_load_test.exs` ALONE against the redeployed stack (story diff, same container/network setup as make test-integration; log diag-regression-sync-load.log).
- Result alone: NOT killed. Test fails with `ExUnit.TimeoutError: test timed out after 300000ms` (stacktrace in Nebu.Matrix.Http.decode_content / build_joined_rooms via do_sync), finished in 301.3 s.
- Baseline (baseline-integration.log, pre-change codebase): the identical test failed with the identical `ExUnit.TimeoutError ... 300000ms` (it is in baseline-failures.txt). So the failure mode is unchanged by the story; it is a pre-existing timeout, and the test is memory-hungry during its 300 s (log growth: thousands of OIDC warning lines + 200 tasks), which exceeds what a 7.75 GiB shared VM leaves.
- Clean-baseline re-run in a separate worktree not needed: the recorded baseline log shows the same timeout.
- Conclusion: the OOM-kill was environmental (VM memory); the test is a pre-existing baseline failure with the same signature on the story diff.
