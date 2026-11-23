## Security Review — secrets-revoke-dialog-hierarchy

**Diff scope:** `git diff --cached -- server/lib server/test e2e`: one static CSS class literal change on `#revoke-confirm-deactivate` (server/lib/nebu/admin/secrets_live.ex:391), one Floki source-contract test (secrets_live_test.exs), one e2e axe step (secrets-admin-ui.feature). Remaining staged files are pipeline docs/state.
**Date:** 2026-11-23

### Verification

- Only the `class` attribute changed; it is a static string literal (no interpolation, no assign, no user data). `id`, `type`, `:if` guard (`@pending_revoke.active? and not @secret.required`), `phx-click="confirm_revoke"`, `phx-value-name`, `phx-value-version` and `phx-value-deactivate="true"` are byte-identical. No data attribute added or removed.
- Authorization unchanged: `request_revoke` (l.80) and `confirm_revoke` (l.96) still gate on `require_compliance/1` (l.256); the dialog is still rendered only after `request_revoke`; the destructive revoke+deactivate path (`Nebu.Secrets.revoke(..., deactivate: ..., expected: ...)`, l.187) is untouched. Periodic compliance session re-check untouched.
- No secret value or new data enters the markup; the button label and phx-values (name, version) were already present.
- Test: render_hook through the compliance mount, assertions on class only; no fixtures with secret values echoed. e2e step: read-only axe check.
- Prescan candidates file: path trigger only, no pattern candidates.

### Findings

No security issues found.

### Summary

CRITICAL: 0 — block commit
HIGH: 0 — block commit
MEDIUM: 0
LOW: 0

**Verdict:** APPROVED
