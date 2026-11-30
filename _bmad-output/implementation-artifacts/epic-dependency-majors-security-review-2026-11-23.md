# Epic dependency-majors Security Review — 2026-11-23

## Scope
- Epic: dependency-majors, Renovate #13 major updates
- Base: 8ee82ad1
- HEAD: 6c421652
- Stories covered:
  - 6bc8e6bf: postgres 16 to 19 in docker-compose and the CI service, node 20/22 to 26 in the Dockerfile assets stage, the CI docs job and a smoke-test comment, helm 3.17 to 4.3 in the validate-iac job
  - 9a5c393e: e2e tooling: typescript 7, playwright-bdd 9, types/node 26, plus two step-definition signature fixes
  - 6c421652: tailwind4-daisyui5-admin-ui-parity. Per-story SEC Gate 1 report: APPROVED, 1 LOW

## Method
- Word-level diff of all of server/lib across the epic. Every changed token is a CSS class: shadow to shadow-sm, rounded to rounded-sm, outline-none to outline-hidden, card-compact to card-sm, plus the form-control, label-text and bordered migrations. No raw, safe tuple, phx attribute, CSRF input, form action or method, href or escaping boundary changed. The only touched form is the bootstrap select-claim form in auth.ex, and only its class changed.
- priv/static/assets/app.js: only className literals changed. No new DOM sinks.
- css/app.css: Tailwind 4 CSS-first directives only: a local import of tailwindcss with source none, a local source directive and the daisyui plugin. No remote import and no remote url. Fonts are still self-hosted.
- Infrastructure: docker-compose changes the postgres image and the volume mount path. This is dev only, and the postgres 18+ image layout requires the new path. The CI postgres service is a test-only container. helm 4.3 runs only in the validate-iac lint job. The node bump in the Dockerfile affects only the build-only assets stage, and only app.css leaves that stage.
- e2e: the new step file uses the existing DEX_TEST_PASSWORD fixture, which is the test credential for the local Dex. It logs in through a real Auth Code + PKCE flow. No cookie forging, and no new committed secrets. The two step-definition changes only add unused parameters.

## Findings

| # | Severity | Story | Location | Vulnerability | Status |
|---|----------|-------|----------|---------------|--------|
| 1 | LOW | 6bc8e6bf + tailwind4-daisyui5 | server/Dockerfile:7 | The assets stage node:26-alpine is not digest-pinned, but the builder and runtime stages are. npm ci runs install scripts, and the Tailwind 4 native optional deps for oxide and lightningcss widen the build-time tree. Impact is limited to tampering with the build output, which is the admin CSS. There is no access to the runtime image. | Open, carried from the story report |
| 2 | LOW | 6bc8e6bf | .gitlab-ci.yml:42,504,590 | The bumped CI images node:26-alpine, postgres:19-alpine and alpine/helm:4.3 are tag-only, with no digest. This matches the existing practice in the file, which also uses docker:latest and similar tags, so it is not a regression. | Open, advisory |

## Cross-Story Patterns
- Supply-chain pinning is inconsistent. The release images for builder and runtime are digest-pinned, but the build-helper and CI images are tag-only. Renovate can manage tag and digest together, so pinning all of them would remove both LOWs at once.
- No auth, session, CSRF or escaping logic was touched anywhere in the epic. The admin UI change is purely presentational.

## Migration chain
- No SQL migrations in this epic. The Postgres 16 to 19 major is a runtime-version change only. Existing dev volumes need pg_upgrade or a dump and restore. This is an operational point, not a security one. This epic does not change the production deploy templates under deploy/.

## Limitations
- The sandbox denies reads of package-lock.json files in e2e and server/assets. So this review did NOT verify resolved URLs, sha512 integrity values or hasInstallScript entries for the new dependency trees. Someone with lockfile access should confirm that all resolved values point to registry.npmjs.org and should review any install-script packages.

## Accepted Risks
None required, since there are no CRITICAL or HIGH findings.

## Follow-up Stories Required
None. Optional hardening: digest-pin node:26-alpine in server/Dockerfile and the CI images, and evaluate npm ci with ignore-scripts.

## Summary
CRITICAL: 0 | HIGH: 0 | MEDIUM: 0 | LOW: 2

**Epic security gate:** PASS
