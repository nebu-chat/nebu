## Security Review — tailwind4-daisyui5-admin-ui-parity

**Diff scope:** Staged diff (54 files): Tailwind 3 to 4 and DaisyUI 4 to 5 migration (server/assets/package.json, package-lock.json, css/app.css, tailwind.config.js deleted), class-name migration across the admin LiveViews and HEEx templates (server/lib/nebu/admin/**, including auth.ex and login_controller.ex), regenerated priv/static/assets/app.css and app.js, a Makefile comment, the Playwright config, and new ATDD tests. The prescan reported 0 candidates. The review was required because the diff touches the admin path.
**Date:** 2026-11-23

### Method
- Word-level staged diff of all of server/lib: every changed token is a CSS class value (form-control/label-text/input-bordered/select-bordered/textarea-bordered/card-compact/shadow/rounded/outline-none, replaced by their Tailwind 4/DaisyUI 5 equivalents). The only non-class additions are one id="child_room_id" and a matching for= on a label in spaces/show.html.heex, which is an accessibility fix.
- Grepped the changed lines for raw, :safe tuples, phx-*, _csrf_token, form action/method, href, script and javascript:. The only hit is the bootstrap select-claim form in auth.ex. Only its class changed (shadow to shadow-sm). Its action, method and the _csrf_token hidden input (still wrapped in esc) are untouched. No _click_proof, phx-*, data-confirm or CSRF input was added, removed or moved. No output was switched between escaped and raw. HEEx interpolations are unchanged.
- In priv/static/assets/app.js only className string literals changed. textContent is still used for the label text, so no new DOM sink.
- css/app.css only adds the Tailwind 4 CSS-first directives: an @import of tailwindcss with source(none), an @source pointing at lib/nebu, and @plugin daisyui plus daisyui/theme. There is no remote @import and no remote url(). Fonts are still self-hosted under /admin/static/fonts. The compiled CSS has DaisyUI data:image/svg+xml mask and loading URIs, which are inert (CSS images, not script).
- server/Dockerfile assets stage (node:26-alpine, npm ci with no-audit and no-fund, then npm run build): the stage is build-only and copies only the generated app.css into the builder stage. No node_modules or Node runtime reaches the release image.

### Limitation
The sandbox denies reads of **/package-lock.json, so this review could NOT check resolved URLs, sha512 integrity values or hasInstallScript flags in the lockfile. The package.json side was reviewed: tailwindcss ^4.3.5, @tailwindcss/cli ^4.3.5 and daisyui ^5.8.2 are all first-party upstream package names, with no typosquats and no scope confusion. npm ci enforces lockfile integrity. Someone with lockfile access should confirm that every "resolved" value points to registry.npmjs.org, and should list any hasInstallScript:true entries (Tailwind 4 pulls native optional deps: @tailwindcss/oxide-*, lightningcss-*, and possibly @parcel/watcher).

### Findings

| # | Severity | Location | Vulnerability | Remediation |
|---|----------|----------|---------------|-------------|
| 1 | LOW | server/Dockerfile:7,11 | Supply-chain hardening: the assets stage base node:26-alpine is not digest-pinned (the builder stage is), and npm ci runs dependency install scripts. Tailwind 4 adds native optional binaries to the build-time dependency set. | Pin node:26-alpine by digest (Renovate bumps tag and digest together). Consider npm ci with ignore-scripts if the build still works, since Tailwind 4 oxide/lightningcss ship prebuilt binaries via optionalDependencies. |

### Detail

**Finding #1 — Unpinned Node build image + install scripts in the asset build** [LOW]
This story does not change the Dockerfile (the node:26 bump came in the previous Renovate commit), but this story widens the npm dependency tree that runs there. The stage is build-only and only a CSS file leaves it. So a compromised package could tamper with the build output (CSS-based exfiltration or UI redress inside the admin UI) but could not reach the runtime image directly. There is no direct exploit path without an upstream compromise, so the rating is LOW. Remediation: add a digest pin and ignore-scripts (verify the build), and verify the lockfile as described under Limitation.

### Summary

CRITICAL: 0 — block commit
HIGH: 0 — block commit
MEDIUM: 0 — advisory, address before epic end
LOW: 1 — advisory

**Verdict:** APPROVED. The template, CSS and JS changes are class-only. No auth, CSRF, phx-* or escaping boundary is affected. The lockfile integrity check is pending because the sandbox denies reading the lockfile.
