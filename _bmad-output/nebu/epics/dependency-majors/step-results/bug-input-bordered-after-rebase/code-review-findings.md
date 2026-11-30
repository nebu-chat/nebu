# code-review — cycle 0
INFO | prescan | No MAJOR/MINOR/HINT lines in review-prescan.md | -
INFO | server/lib/nebu/admin/secrets_live.ex:459 | AC covered: input-bordered removed, id/name/type/autocomplete/disabled/aria-describedby unchanged; no other DaisyUI 4-only class left in server/lib (badge-ghost still exists in DaisyUI 5) | -
INFO | server/lib/nebu/admin/templates/role_mapping/index.html.heex:84 | AC covered: both compliance inputs changed; the form is always rendered, so the existing Scenario 2 stale-class check over /admin/config/role-mapping guards it | -
INFO | server/test/nebu/admin/tailwind4_daisyui5_admin_ui_parity_test.exs:222 | The guard only covers pages it renders; a future rebase can bring DaisyUI 4 classes back into a page that is not in @form_pages or this test | optional: add a source-level grep test over lib/**/*.{ex,heex} for @daisyui4_only_classes
