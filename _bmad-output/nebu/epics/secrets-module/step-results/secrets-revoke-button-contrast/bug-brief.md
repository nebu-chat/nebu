# Bug run: secrets-revoke-button-contrast

First real run of the Secrets Playwright scenarios (never run before; 2026-11-22, `scripts/e2e-ci.sh admin` scoped to `@secrets-admin-ui|@media-storage-secrets`, stack with a freshly built server image): 9 of 10 green. The 10th, "A compliance officer revokes the active version after an explicit confirmation" (secrets-admin-ui.feature:53), fails at its LAST step "the page has no detectable accessibility violations" (axe, WCAG tags of the project):

    color-contrast: #revoke-version-1 => insufficient color contrast of 3.9 (foreground #ef4444, background #1f2937, 14px, normal). Expected 4.5:1

The history page (`Nebu.Admin.SecretsLive`, `server/lib/nebu/admin/secrets_live.ex`, the per-row button `data-role="revoke-version"` ~line 356) renders the Revoke button as `btn btn-sm btn-error btn-outline`; red text on the dark striped table row fails WCAG 2.1 AA (1.4.3), which is a hard constraint of this project (ux-conventions). The even rows (darker background) happen to pass, the striped rows do not.

## Required
- Every text/background pair on the history page AND the revoke confirmation dialog (cancel / confirm / deactivate buttons, the success/error notice box) reaches >= 4.5:1 (normal text) on both table row backgrounds, in the project's dark `nebu` DaisyUI theme. Find how other admin pages style destructive actions with passing contrast (grep the admin templates / CSS for `btn-error`, the nebu theme definition) and reuse that; do not invent a one-off colour; do not disable the axe check or exclude the element.
- Keep roles, data-role attributes, ids, labels and behaviour unchanged (the e2e steps depend on them).
- The page-side check must stay green for the list page (`/admin/secrets`) too.
- Scope: `secrets_live.ex` (+ theme/CSS only if the shared theme is the right place). No logic change.

## Already fixed in this session (test-side, e2e)
- `e2e/step-definitions/admin/secrets-admin-ui.steps.ts`: the "asks to revoke" step waits for `[data-phx-main].phx-connected` before the click (a click before the LiveView socket joined was lost; first run failed on that).

## Verification (orchestrator, not the agents: docker)
`NEBU_E2E_GREP='--grep=revokes.the.active.version.after' bash <scratchpad>/e2e-ci-local.sh admin` (a copy of scripts/e2e-ci.sh with a minio port override, stale-image note: the compose does NOT rebuild `nebu-server:latest`; run `docker compose ... build server` first), then the whole scoped set of 10, then `make test-unit-elixir`-level unit tests for the LiveView.
