## Security Review — secrets-revoke-button-contrast

**Diff scope:** `server/lib/nebu/admin/secrets_live.ex` (2 lines: `btn-outline` class token removed from the row revoke button `#revoke-version-N` and the dialog's `#revoke-confirm-deactivate` button); `e2e/step-definitions/admin/secrets-admin-ui.steps.ts` (+2: test waits for `[data-phx-main].phx-connected` before clicking). Pipeline metadata/briefs not security-relevant.
**Date:** 2026-11-22

### Verification
- Only the static `class` literal changed on both buttons. `id`, `type`, `data-role`, `phx-click` (`request_revoke` / `confirm_revoke`), `phx-value-name`, `phx-value-version`, `phx-value-deactivate`, `aria-label` and the `:if` guards (`is_nil(v.revoked_at)`, `@pending_revoke.active? and not @secret.required`) are byte-identical.
- No `handle_event`, mount, compliance-role check or confirmation-dialog logic touched: revoke still goes request_revoke -> dialog -> confirm_revoke, gated server-side as before.
- New markup adds no interpolation: the class is a static literal; existing interpolations (secret name/label, version number) are unchanged and HEEx-escaped. No secret value, ciphertext or fingerprint appears.
- e2e change is test-only (wait for LiveView socket join); no production effect.
- Prescan candidates: only the path trigger (admin/ file touched); nothing exploitable.

### Findings
No security issues found.

### Summary
CRITICAL: 0 — HIGH: 0 — MEDIUM: 0 — LOW: 0

**Verdict:** APPROVED
