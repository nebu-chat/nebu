---
story_id: tailwind4-daisyui5-admin-ui-parity
title: "Tailwind CSS 4 and DaisyUI 5 upgrade with unchanged Admin UI"
epic: dependency-majors
status: done
security_review: optional
matrix: false
ui: true
traceability_id: REQ-2026-001
created: 2026-11-23
---

## Story

**As** an administrator using the Nebu Admin UI, **I want** the styling and behaviour of the Admin UI to remain exactly as before after the Tailwind CSS 3 to 4 and DaisyUI 4 to 5 major upgrade, **so that** the dependency update is invisible to me and I can keep managing the server without relearning or re-verifying any screen.

## Acceptance Criteria

```gherkin
Feature: Admin UI parity after Tailwind CSS 4 and DaisyUI 5 upgrade

  Scenario: Admin form controls render with the same bordered style
    Given the Admin UI is served with the upgraded assets
    When I open an Admin form page with text inputs and selects
    Then the inputs and selects show the same borders and layout as before the upgrade

  Scenario: Form labels stay associated with their controls
    Given the Admin UI is served with the upgraded assets
    When I open an Admin form page that uses labelled fields
    Then each label is associated with its control and the label text is displayed as before

  Scenario: Theme colours keep WCAG AA contrast
    Given the "nebu" DaisyUI theme is applied to the Admin UI
    When the axe-core accessibility checks run on the Admin pages
    Then no colour contrast violations are reported

  Scenario: Unauthorized access to the Admin UI is still rejected
    Given I am not logged in as an administrator
    When I request an Admin UI page after the upgrade
    Then I am denied access as before the upgrade
```

## Definition of Done

- [ ] All Gherkin scenarios have failing tests (ATDD)
- [ ] All tests pass (green)
- [ ] Code review clean (0 MAJOR)
- [ ] Security review (if required) clean
