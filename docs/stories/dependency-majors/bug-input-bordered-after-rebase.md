---
story: bug-input-bordered-after-rebase
epic: dependency-majors
status: done
security_review: none
matrix: false
ui: false
---

# Bugfix — DaisyUI-4-only class `input-bordered` left in the Admin UI after rebasing the Tailwind 4 / DaisyUI 5 upgrade onto main

Follow-up of `tailwind4-daisyui5-admin-ui-parity`. The Secrets module (ADR-033) landed on `main` after that story was implemented and brought new
Admin UI markup that still uses the DaisyUI 4 class `input-bordered`. DaisyUI 5 removed it (inputs have a border by default), so the class is dead.

## Problem

After the rebase onto `main`, `Nebu.Admin.Tailwind4Daisyui5AdminUiParityTest` ("Scenario: Form labels stay associated with their controls",
`server/test/nebu/admin/tailwind4_daisyui5_admin_ui_parity_test.exs`) fails on `/admin/config/role-mapping`:
`DaisyUI 4-only classes no longer styled by DaisyUI 5: ["input-bordered"]`.

Known occurrences: `server/lib/nebu/admin/templates/role_mapping/index.html.heex` (two inputs) and `server/lib/nebu/admin/secrets_live.ex`
(`secret-value-*` password input). Remove the dead class everywhere under `server/lib/nebu/admin`; markup and behaviour stay otherwise unchanged.
The built stylesheet `server/priv/static/assets/app.css` is rebuilt with `make assets`.

## Acceptance criteria

```gherkin
Scenario: No Admin UI page uses a DaisyUI 4-only class after the rebase onto main
  Given the Admin UI pages including the role mapping page and the Secrets page
  When the pages are rendered
  Then no element carries a class that DaisyUI 5 removed, in particular "input-bordered"
  And the inputs keep their other classes, ids, names, labels and aria attributes
```

## Notes

- Existing red test (1) is the regression test; the Secrets page (`secrets_live.ex`) must be rendered by it as well, so that a re-introduction there fails.
- Unrelated known load flake, ignore: `Nebu.Web.RateLimitTakeAllTest`.
