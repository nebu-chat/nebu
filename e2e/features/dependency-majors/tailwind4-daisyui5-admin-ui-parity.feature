Feature: Tailwind CSS 4 and DaisyUI 5 upgrade with unchanged Admin UI

  @REQ-2026-001 @ac-admin-form-controls-render-with-the-same-bordered-style
  Scenario: Admin form controls render with the same bordered style
    Given the Admin UI is served with the upgraded assets
    When I open an Admin form page with text inputs and selects
    Then the inputs and selects show the same borders and layout as before the upgrade

  @REQ-2026-001 @ac-form-labels-stay-associated-with-their-controls
  Scenario: Form labels stay associated with their controls
    Given the Admin UI is served with the upgraded assets
    When I open an Admin form page that uses labelled fields
    Then each label is associated with its control and the label text is displayed as before

  @REQ-2026-001 @ac-theme-colours-keep-wcag-aa-contrast
  Scenario: Theme colours keep WCAG AA contrast
    Given the "nebu" DaisyUI theme is applied to the Admin UI
    When the axe-core accessibility checks run on the Admin pages
    Then no colour contrast violations are reported

  @REQ-2026-001 @ac-unauthorized-access-to-the-admin-ui-is-still-rejected
  Scenario: Unauthorized access to the Admin UI is still rejected
    Given I am not logged in as an administrator
    When I request an Admin UI page after the upgrade
    Then I am denied access as before the upgrade
