/**
 * Step definitions for features/admin/secrets-admin-ui.feature
 *
 * Story: secrets-module / secrets-admin-ui (AC1-AC8, ADR-033 section 4) — ATDD: written first, red until the Secrets page
 * exists; run only against the full compose stack with Dex.
 *
 * Shared steps reused (NOT redefined here — bddgen rejects duplicates):
 *   - "the Nebu stack is running"                                   -> common/stack-health.steps.ts
 *   - "bootstrap has been completed" / "the operator is logged in as admin" /
 *     "the operator navigates to {string}" / "the page shows {string}" -> admin/bootstrap.steps.ts
 *   - "the page has no detectable accessibility violations"         -> oauth/oauth-account-management.steps.ts
 *
 * Real flows only: both operators sign in through the REAL OIDC login at Dex (no cookie forging); values are typed into the
 * REAL form; the database is only READ (audit rows). The synthetic values typed here are never real credentials.
 */

import { Given, When, Then, Before } from '../../fixtures/nebu-fixtures';
import { expect } from '@playwright/test';
import type { Locator, Page } from '@playwright/test';
import { DEX_TEST_PASSWORD } from '../../fixtures/users';
import { countAuditEntries } from '../../fixtures/db';

const ADMIN_BASE_URL = process.env.NEBU_ADMIN_URL ?? 'http://localhost:8008';
const COMPLIANCE_EMAIL = 'compliance@example.com';
const NAV_TIMEOUT_MS = 20_000;

/** The value the compose e2e stack provides for e2e.secretsui.env_key (SECRETS_VAL_E2E_SECRETSUI_ENV_KEY). */
const ENV_KEY_VALUE = 'e2e-secrets-ui-env-value-0001';

// Scenario-scoped state (reset by the Before hook).
let typedValues: string[] = [];
let rememberedVersion: number | null = null;
let rememberedHistoryVersion: number | null = null;

Before({ tags: '@secrets-admin-ui' }, async () => {
  typedValues = [];
  rememberedVersion = null;
  rememberedHistoryVersion = null;
});

// ─── helpers ───────────────────────────────────────────────────────────────────

const row = (page: Page, name: string): Locator =>
  page.locator(`[data-role="secret-row"][data-secret-name="${name}"]`);

const versionRow = (page: Page, version: number): Locator =>
  page.locator(`[data-role="secret-version-row"][data-version="${version}"]`);

const activeVersionRow = (page: Page): Locator =>
  page.locator('[data-role="secret-version-row"]').filter({ has: page.locator('[data-field="state"]', { hasText: /active|current/i }) });

const valueInput = (page: Page, name: string): Locator =>
  row(page, name).locator('form input[name="secret[value]"]');

const submitButton = (page: Page, name: string): Locator =>
  row(page, name).locator('form button[type="submit"]');

function syntheticValue(): string {
  const v = `e2e-synthetic-${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 10)}`;
  typedValues.push(v);
  return v;
}

/** The number in the version cell ("v3", "3", "Version 3"); 0 for an unset secret ("-", "none"). */
async function readVersion(cell: Locator): Promise<number> {
  const text = (await cell.innerText()).trim();
  const match = /(\d+)/.exec(text);
  return match ? Number(match[1]) : 0;
}

async function expectNoTypedValue(page: Page): Promise<void> {
  expect(typedValues.length, 'a value was typed in this scenario').toBeGreaterThan(0);
  const html = await page.content();
  const text = await page.locator('body').innerText();
  for (const v of typedValues) {
    expect(html.includes(v), 'the secret value must never appear in the page markup').toBe(false);
    expect(text.includes(v), 'the secret value must never appear in the page text').toBe(false);
  }
}

// ─── AC1: list ─────────────────────────────────────────────────────────────────

Then(
  'the Secrets page lists the secret {string} with the label {string}',
  async ({ page }: { page: Page }, name: string, label: string) => {
    await expect(page.locator('[data-page="secrets"]')).toBeVisible({ timeout: NAV_TIMEOUT_MS });
    await expect(row(page, name)).toBeVisible();
    await expect(row(page, name).locator('[data-field="label"]')).toContainText(label);
  },
);

Then('the status of the secret {string} is written in words', async ({ page }: { page: Page }, name: string) => {
  // WCAG 1.4.1: the status is not conveyed by colour alone
  await expect(row(page, name).locator('[data-field="source"]')).toHaveText(/environment|database|unset/i);
});

// ─── AC2: set ──────────────────────────────────────────────────────────────────

When('the operator remembers the active version of the secret {string}', async ({ page }: { page: Page }, name: string) => {
  rememberedVersion = await readVersion(row(page, name).locator('[data-field="version"]'));
});

Then(
  'the value field of the secret {string} is a labelled password field that is empty and not auto-completed',
  async ({ page }: { page: Page }, name: string) => {
    const input = valueInput(page, name);
    await expect(input).toBeVisible();
    await expect(input).toHaveAttribute('type', 'password');
    await expect(input).toHaveAttribute('autocomplete', 'new-password');
    await expect(input).toHaveValue('');
    // a programmatically associated label (WCAG 1.3.1 / 3.3.2)
    const id = await input.getAttribute('id');
    expect(id, 'the value input has an id for its label').toBeTruthy();
    await expect(row(page, name).locator(`label[for="${id}"]`)).toHaveCount(1);
  },
);

When(
  'the operator sets the secret {string} to a new synthetic value',
  async ({ page }: { page: Page }, name: string) => {
    await valueInput(page, name).fill(syntheticValue());
    await Promise.all([
      page.waitForURL(/\/admin\/secrets(\/|\?|$)/, { timeout: NAV_TIMEOUT_MS }),
      submitButton(page, name).click(),
    ]);
    await expect(row(page, name)).toBeVisible({ timeout: NAV_TIMEOUT_MS });
  },
);

When(
  'the operator sets the secret {string} to a new synthetic value using only the keyboard',
  async ({ page }: { page: Page }, name: string) => {
    const input = valueInput(page, name);
    await input.focus();
    await expect(input).toBeFocused();
    await page.keyboard.type(syntheticValue());
    await page.keyboard.press('Tab');
    await expect(submitButton(page, name), 'the next tab stop after the value field is the submit button').toBeFocused();
    await Promise.all([
      page.waitForURL(/\/admin\/secrets(\/|\?|$)/, { timeout: NAV_TIMEOUT_MS }),
      page.keyboard.press('Enter'),
    ]);
    await expect(row(page, name)).toBeVisible({ timeout: NAV_TIMEOUT_MS });
  },
);

Then('the source of the secret {string} is {string}', async ({ page }: { page: Page }, name: string, source: string) => {
  await expect(row(page, name).locator('[data-field="source"]')).toHaveText(new RegExp(source, 'i'));
});

Then(
  'the active version of the secret {string} is one higher than remembered',
  async ({ page }: { page: Page }, name: string) => {
    expect(rememberedVersion, 'the active version was remembered first').not.toBeNull();
    const now = await readVersion(row(page, name).locator('[data-field="version"]'));
    expect(now).toBe((rememberedVersion as number) + 1);
  },
);

Then('the secret {string} shows a fingerprint', async ({ page }: { page: Page }, name: string) => {
  await expect(row(page, name).locator('[data-field="fingerprint"]')).toHaveText(/[0-9a-f]{16}/);
});

Then('the value field of the secret {string} is empty again', async ({ page }: { page: Page }, name: string) => {
  await expect(valueInput(page, name)).toHaveValue('');
});

Then('the page does not contain the typed secret value', async ({ page }: { page: Page }) => {
  await expectNoTypedValue(page);
});

Then(
  'the audit log has a {string} entry for {string}',
  async ({}: object, action: string, name: string) => {
    expect(countAuditEntries(action, name), `audit_log has a ${action} row for ${name}`).toBeGreaterThan(0);
  },
);

// ─── AC3: ENV-authoritative ────────────────────────────────────────────────────

Then(
  'the secret {string} is shown as {string} and read-only',
  async ({ page }: { page: Page }, name: string, phrase: string) => {
    const r = row(page, name);
    await expect(r).toContainText(new RegExp(phrase, 'i'));
    await expect(r).toContainText(/read-only/i);
    await expect(r.locator('[data-field="source"]')).toHaveText(/environment/i);
  },
);

Then('the set control of the secret {string} is disabled', async ({ page }: { page: Page }, name: string) => {
  const inputs = valueInput(page, name);
  const buttons = submitButton(page, name);
  // an absent form is acceptable, an enabled one is not
  for (const control of [inputs, buttons]) {
    const count = await control.count();
    for (let i = 0; i < count; i += 1) {
      await expect(control.nth(i)).toBeDisabled();
    }
  }
});

Then(
  'the page does not contain the environment value of the secret {string}',
  async ({ page }: { page: Page }, _name: string) => {
    expect((await page.content()).includes(ENV_KEY_VALUE), 'the ENV value must never be rendered').toBe(false);
    expect((await page.locator('body').innerText()).includes(ENV_KEY_VALUE)).toBe(false);
  },
);

// ─── AC4: no delete ────────────────────────────────────────────────────────────

Then('the page has no delete, purge or remove control', async ({ page }: { page: Page }) => {
  const labels = await page.locator('main button, main a, main input[type="submit"]').allInnerTexts();
  expect(labels.filter((t) => /\b(delete|purge|remove|destroy)\b/i.test(t))).toEqual([]);
  await expect(page.locator('[phx-click*="delete"], [phx-click*="purge"], [phx-click*="remove"]')).toHaveCount(0);
});

// ─── AC5: the second operator (real OIDC login at Dex) ─────────────────────────

/** The real Dex sign-in form (and the optional grant screen); returns once the browser is back on an /admin page. */
async function signInAtDex(page: Page, email: string): Promise<void> {
  await page.waitForURL(/\/dex\/auth(\/|\?|$)/i, { timeout: NAV_TIMEOUT_MS });
  await page.locator('input[name="login"]').fill(email);
  await page.locator('input[name="password"]').fill(DEX_TEST_PASSWORD);
  await page.locator('button[type="submit"]').click();
  const grant = page.getByRole('button', { name: /^(grant access|allow|approve|confirm)$/i });
  const outcome = await Promise.race([
    grant.waitFor({ state: 'visible', timeout: NAV_TIMEOUT_MS }).then(() => 'grant' as const),
    page.waitForURL((u) => !/\/dex(\/|$)/i.test(u.pathname), { timeout: NAV_TIMEOUT_MS }).then(() => 'redirected' as const),
  ]);
  if (outcome === 'grant') await grant.click();
  await page.waitForURL((u) => !/\/dex(\/|$)/i.test(u.pathname) && u.pathname.startsWith('/admin'), { timeout: NAV_TIMEOUT_MS });
}

When('the operator signs out and signs in as the compliance officer', async ({ page }: { page: Page }) => {
  await page.goto(`${ADMIN_BASE_URL}/admin/logout`).catch(() => {});
  await page.context().clearCookies();
  await page.goto(`${ADMIN_BASE_URL}/admin/login/start`);
  await signInAtDex(page, COMPLIANCE_EMAIL);
});

// Story compliance-admin-login (precondition): the compliance claim is stored through the REAL role mapping page with a real fresh sign-in
// (the dev Dex runs with NEBU_ADMIN_REAUTH_ALLOW_MISSING_AUTH_TIME). No seeding through an env variable, no bootstrap wizard field.
Given(
  'the compliance claim is configured as {string} at the claim path {string}',
  async ({ page }: { page: Page }, value: string, claimPath: string) => {
    const rolePage = `${ADMIN_BASE_URL}/admin/config/role-mapping`;
    await page.goto(rolePage);
    const state = page.locator('[data-role="compliance-state"]');
    await expect(state).toBeVisible({ timeout: NAV_TIMEOUT_MS });
    const text = await state.innerText();
    if (/enabled/i.test(text) && text.includes(value) && text.includes(claimPath)) return;

    const signInAgain = page.getByRole('link', { name: 'Sign in again to save' }).first();
    if (await signInAgain.isVisible()) {
      await signInAgain.click();
      await signInAtDex(page, 'kai@example.com');
      await page.goto(rolePage);
    }
    await page.locator('#compliance_group_claim_path').fill(claimPath);
    await page.locator('#compliance_group_claim').fill(value);
    await page.getByRole('button', { name: 'Save compliance claim' }).click();
    await expect(page.locator('[data-role="compliance-state"]')).toContainText(value, { timeout: NAV_TIMEOUT_MS });
  },
);

Then('the Secrets page has no value field for the secret {string}', async ({ page }: { page: Page }, name: string) => {
  await expect(row(page, name)).toBeVisible({ timeout: NAV_TIMEOUT_MS });
  await expect(row(page, name).locator('input[name="secret[value]"]')).toHaveCount(0);
});

// ─── AC4/AC7: history + revoke with confirmation ───────────────────────────────

Then(
  'the history of {string} lists at least {int} versions with creator, time and state in words',
  async ({ page }: { page: Page }, _name: string, minimum: number) => {
    const rows = page.locator('[data-role="secret-version-row"]');
    await expect(rows.first()).toBeVisible({ timeout: NAV_TIMEOUT_MS });
    expect(await rows.count()).toBeGreaterThanOrEqual(minimum);
    const count = await rows.count();
    for (let i = 0; i < count; i += 1) {
      const r = rows.nth(i);
      expect((await r.locator('[data-field="created-by"]').innerText()).trim()).not.toBe('');
      expect((await r.locator('[data-field="created-at"]').innerText()).trim()).not.toBe('');
      await expect(r.locator('[data-field="state"]')).toHaveText(/\S/);
    }
  },
);

Then('the history page does not contain the typed secret value', async ({ page }: { page: Page }) => {
  // the values were typed by the admin in an earlier step of this scenario
  const html = await page.content();
  const text = await page.locator('body').innerText();
  for (const v of typedValues) {
    expect(html.includes(v)).toBe(false);
    expect(text.includes(v)).toBe(false);
  }
});

When(
  'the operator remembers the active version of the secret {string} in the history',
  async ({ page }: { page: Page }, _name: string) => {
    const active = activeVersionRow(page).first();
    await expect(active).toBeVisible({ timeout: NAV_TIMEOUT_MS });
    rememberedHistoryVersion = Number(await active.getAttribute('data-version'));
    expect(rememberedHistoryVersion).toBeGreaterThan(0);
  },
);

When('the operator asks to revoke the active version of {string}', async ({ page }: { page: Page }, _name: string) => {
  // the revoke button is a LiveView `phx-click`: a click before the socket has joined is lost (no dialog, no error)
  await page.locator('[data-phx-main].phx-connected').waitFor({ timeout: NAV_TIMEOUT_MS });
  const active = activeVersionRow(page).first();
  await expect(active).toBeVisible({ timeout: NAV_TIMEOUT_MS });
  await active.locator('[data-role="revoke-version"]').click();
});

Then('a revoke confirmation dialog is shown with keyboard focus inside it', async ({ page }: { page: Page }) => {
  const dialog = page.locator('[data-role="revoke-confirm"][role="dialog"]');
  await expect(dialog).toBeVisible({ timeout: NAV_TIMEOUT_MS });
  await expect
    .poll(() => page.evaluate(() => document.activeElement?.closest('[data-role="revoke-confirm"]') !== null), {
      message: 'focus moves into the confirmation dialog (WCAG 2.4.3)',
      timeout: 5_000,
    })
    .toBe(true);
});

When('the operator cancels the revoke confirmation', async ({ page }: { page: Page }) => {
  await page.locator('[data-role="revoke-confirm"]').getByRole('button', { name: /cancel/i }).click();
  await expect(page.locator('[data-role="revoke-confirm"]')).toHaveCount(0);
});

Then(
  'the active version of the secret {string} in the history is unchanged',
  async ({ page }: { page: Page }, _name: string) => {
    expect(rememberedHistoryVersion).not.toBeNull();
    const active = activeVersionRow(page).first();
    await expect(active).toHaveAttribute('data-version', String(rememberedHistoryVersion));
  },
);

When('the operator confirms the revoke', async ({ page }: { page: Page }) => {
  await page.locator('[data-role="revoke-confirm"]').getByRole('button', { name: /confirm/i }).click();
});

Then('the remembered version of {string} is shown as revoked in words', async ({ page }: { page: Page }, _name: string) => {
  expect(rememberedHistoryVersion).not.toBeNull();
  await expect(versionRow(page, rememberedHistoryVersion as number).locator('[data-field="state"]')).toHaveText(
    /revoked/i,
    { timeout: NAV_TIMEOUT_MS },
  );
});

Then('the previous version of {string} is now the active one', async ({ page }: { page: Page }, _name: string) => {
  expect(rememberedHistoryVersion).not.toBeNull();
  const active = activeVersionRow(page).first();
  await expect(active).toBeVisible({ timeout: NAV_TIMEOUT_MS });
  const now = Number(await active.getAttribute('data-version'));
  expect(now, 'the predecessor became active').toBeLessThan(rememberedHistoryVersion as number);
  expect(now).toBeGreaterThan(0);
});
