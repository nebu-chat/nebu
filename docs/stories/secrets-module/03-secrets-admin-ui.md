---
story_id: secrets-admin-ui
title: "Admin UI: Secrets page (status, set, revoke, history)"
epic: secrets-module
status: done
security_review: required
matrix: false
ui: true
created: 2026-10-16
---

# Secrets Admin UI

Story 2 of the `secrets-module` epic (ADR-033 §4). Depends on `secrets-foundation`.
Stack: Phoenix LiveView + Tailwind/DaisyUI as the existing admin pages; accessibility
requirements from the PRD are hard constraints.

## Story

**As** an `admin` or `compliance` operator,
**I want** a Secrets page that shows every registered secret's status and lets me change or
revert it,
**so that** I can rotate credentials without redeploying and prove who changed what.

## Acceptance Criteria

**AC1: List.** `/admin/secrets` lists every registered secret grouped by `module.function`:
label, source (`environment` / `database` / `unset`), active version, fingerprint, `required`
badge, `not_after` (when present). Values are **never** rendered.

**AC2: Set.** An `admin` can set a new value for a registered, DB-writable secret via a
write-only password-type field (never pre-filled, `autocomplete="new-password"`). Success shows
the new version + fingerprint; the form field is cleared. Validation errors (type, size) name the
rule, not the value.

**AC3: ENV-authoritative.** A secret provided by environment (with
`SECRETS_ALLOW_ENV_OVERWRITE=false`) is shown as "set by environment — read-only"; the set control
is disabled and a direct POST is rejected server-side with the same reason.

**AC4: History + revoke.** Each secret has a history view (versions, creator, timestamp, revoked
state — never values). A `compliance` user can revoke the active version, which re-activates the
predecessor; revoking the last version of a `required` secret is blocked with an explanation.
There is no delete control anywhere.

**AC5: Roles.** `admin` may set; `compliance` may view history and revoke; any other session
gets the standard 403. Role checks are enforced in the controller/LiveView event handlers, not
only by hiding buttons.

**AC6: Reveal.** The "reveal" action appears only for `compliance` **and** when
`SECRETS_ALLOW_READ=true`; revealed values are shown once, are not stored in LiveView assigns
beyond the render, and the action is audited. With the flag off the control is absent and the
event handler rejects.

**AC7: CSRF / confirmation.** Set and revoke are POST/LiveView events with CSRF protection; revoke
requires an explicit confirm step.

**AC8: Accessibility.** Form fields have labels, status is not conveyed by colour alone, focus
management on dialogs, keyboard operable; a Playwright E2E scenario (feature file first, per the
Epic 3 retro) covers set → status change → revoke → ENV-locked state, without cookie forging.

**AC9: No leakage.** LiveView assigns, flash messages, telemetry and logs never contain secret
values; a test inspects the socket assigns after a set.

## Out of scope

Feature-specific forms linking to this page (done per consumer story), PEM upload helpers.
