/**
 * Step definitions for features/dependency-majors/tailwind4-daisyui5-admin-ui-parity.feature
 *
 * Story tailwind4-daisyui5-admin-ui-parity (REQ-2026-001) — ATDD, written FIRST.
 * docs/stories/dependency-majors/tailwind4-daisyui5-admin-ui-parity.md
 *
 * Real Authorization Code + PKCE login via Dex (kai = admin), no cookie forging.
 * No existing step definition matches these step texts (grep'd step-definitions/**),
 * so they are defined here; the login flow mirrors admin/bootstrap.steps.ts
 * ("the operator is logged in as admin") and the axe usage mirrors
 * oauth/oauth-account-management.steps.ts.
 */

import { Given, When, Then } from '../../fixtures/nebu-fixtures';
import { expect } from '@playwright/test';
import type { Page } from '@playwright/test';
import AxeBuilder from '@axe-core/playwright';
import { DEX_TEST_PASSWORD } from '../../fixtures/users';

const ADMIN_BASE_URL = process.env.NEBU_ADMIN_URL ?? 'http://localhost:8008';
const ADMIN_EMAIL = process.env.NEBU_ADMIN_EMAIL ?? 'kai@example.com';
const ADMIN_PAGE_RE = /\/admin\/(?:dashboard|rooms|users|config|compliance|audit)/;

// Admin pages scanned for colour contrast (all server-rendered, no live data needed).
const AXE_PAGES = ['/admin/config', '/admin/rooms', '/admin/rooms/new', '/admin/users', '/admin/logs/config'];

async function loginAsAdmin(page: Page): Promise<void> {
  await page.goto(`${ADMIN_BASE_URL}/admin/login/start`);
  await page.waitForLoadState('domcontentloaded', { timeout: 15_000 }).catch(() => {});
  if (ADMIN_PAGE_RE.test(page.url())) return; // already authenticated

  if (!/dex.*\/auth/i.test(page.url())) {
    const sso = page.getByRole('link', { name: /login with sso|sign in with sso/i });
    if (await sso.isVisible({ timeout: 3_000 }).catch(() => false)) {
      await sso.click();
    } else {
      await page.getByRole('button', { name: /login with sso|sign in with sso/i }).click();
    }
    await page.waitForURL(/dex.*\/auth/i, { timeout: 15_000 });
  }

  await page.locator('input[name="login"]').fill(ADMIN_EMAIL);
  await page.locator('input[name="password"]').fill(DEX_TEST_PASSWORD);
  await page.locator('button[type="submit"]').click();
  const grant = page.locator('button[type="submit"]:has-text("Grant"), button:has-text("Grant Access")');
  if (await grant.first().isVisible({ timeout: 8_000 }).catch(() => false)) {
    await grant.first().click();
  }
  await page.waitForURL(ADMIN_PAGE_RE, { timeout: 20_000 });
}

// ─── Scenarios 1 + 2: upgraded assets served ─────────────────────────────────

Given('the Admin UI is served with the upgraded assets', async ({ page }: { page: Page }) => {
  await loginAsAdmin(page);
  const resp = await page.request.get(`${ADMIN_BASE_URL}/admin/static/assets/app.css`);
  expect(resp.status()).toBe(200);
  expect(await resp.text()).toMatch(/\/\*! tailwindcss v4\./);
});

When('I open an Admin form page with text inputs and selects', async ({ page }: { page: Page }) => {
  await page.goto(`${ADMIN_BASE_URL}/admin/rooms/new`);
  await expect(page.locator('form input.input').first()).toBeVisible({ timeout: 15_000 });
  await expect(page.locator('form select.select').first()).toBeVisible();
});

Then(
  'the inputs and selects show the same borders and layout as before the upgrade',
  async ({ page }: { page: Page }) => {
    for (const selector of ['form input.input', 'form select.select']) {
      const control = page.locator(selector).first();
      const style = await control.evaluate((el) => {
        const cs = getComputedStyle(el);
        return {
          width: parseFloat(cs.borderTopWidth),
          style: cs.borderTopStyle,
          color: cs.borderTopColor,
          display: cs.display,
          boxWidth: el.getBoundingClientRect().width,
          boxHeight: el.getBoundingClientRect().height,
          classes: Array.from(el.classList),
          // Content width of the wrapping container (flex-col label / form group)
          parentContentWidth: (() => {
            const parent = el.parentElement as HTMLElement;
            const pcs = getComputedStyle(parent);
            return (
              parent.clientWidth - parseFloat(pcs.paddingLeft) - parseFloat(pcs.paddingRight)
            );
          })(),
          parentIsColumnFlex: (() => {
            const pcs = getComputedStyle(el.parentElement as HTMLElement);
            return pcs.display.includes('flex') && pcs.flexDirection === 'column';
          })(),
        };
      });
      // Bordered: a visible 1px solid border with a non-transparent colour
      expect(style.width, `${selector} border width`).toBeGreaterThanOrEqual(1);
      expect(style.style, `${selector} border style`).toBe('solid');
      expect(style.color, `${selector} border colour`).not.toMatch(/rgba\(0, 0, 0, 0\)|transparent/);
      // Layout: a full-width form control, not collapsed
      expect(style.boxWidth, `${selector} width`).toBeGreaterThan(100);
      // DaisyUI 5 caps unsized controls at 20rem (320px) — DaisyUI 4 stretched them inside
      // flex-col labels. An unsized control must fill its wrapping container.
      const sized = style.classes.some((c: string) => /^(w-|max-w-|min-w-)/.test(c));
      if (!sized && style.parentIsColumnFlex) {
        expect(style.boxWidth, `${selector} fills its wrapping container`).toBeGreaterThanOrEqual(
          style.parentContentWidth - 2,
        );
      }
      // DaisyUI 4 default control height was 3rem (48px); DaisyUI 5 defaults to 2.5rem.
      const sizeModified = style.classes.some((c: string) => /-(xs|sm|lg|xl)$/.test(c));
      if (!sizeModified) {
        expect(style.boxHeight, `${selector} default height`).toBeCloseTo(48, 0);
      }
    }
  },
);

When('I open an Admin form page that uses labelled fields', async ({ page }: { page: Page }) => {
  await page.goto(`${ADMIN_BASE_URL}/admin/config`);
  await expect(page.locator('form label').first()).toBeVisible({ timeout: 15_000 });
});

Then(
  'each label is associated with its control and the label text is displayed as before',
  async ({ page }: { page: Page }) => {
    const labels = page.locator('form label');
    const count = await labels.count();
    expect(count).toBeGreaterThan(0);

    for (let i = 0; i < count; i++) {
      const label = labels.nth(i);
      const text = (await label.innerText()).trim();
      const info = await label.evaluate((el: HTMLLabelElement) => ({
        // HTMLLabelElement.control resolves both `for=` and wrapped controls
        associated: el.control !== null,
        fontSize: parseFloat(getComputedStyle(el.querySelector('span') ?? el).fontSize),
        visible: !!(el.offsetWidth || el.offsetHeight),
      }));
      expect(info.associated, `label "${text}" is associated with a control`).toBe(true);
      expect(info.visible, `label "${text}" is displayed`).toBe(true);
      expect(text.length, 'label text is shown').toBeGreaterThan(0);
      // DaisyUI 4 .label-text was 0.875rem (14px); the text must not collapse or balloon
      expect(info.fontSize, `label "${text}" font size`).toBeGreaterThanOrEqual(12);
      expect(info.fontSize, `label "${text}" font size`).toBeLessThanOrEqual(18);
    }
  },
);

// ─── Scenario 3: theme contrast ──────────────────────────────────────────────

Given('the "nebu" DaisyUI theme is applied to the Admin UI', async ({ page }: { page: Page }) => {
  await loginAsAdmin(page);
  await page.goto(`${ADMIN_BASE_URL}/admin/config`);
  await expect(page.locator('html')).toHaveAttribute('data-theme', 'nebu');
});

When('the axe-core accessibility checks run on the Admin pages', async ({ page }: { page: Page }) => {
  const violations: string[] = [];
  for (const path of AXE_PAGES) {
    await page.goto(`${ADMIN_BASE_URL}${path}`);
    await page.waitForLoadState('domcontentloaded');
    const results = await new AxeBuilder({ page })
      .withTags(['wcag2a', 'wcag2aa', 'wcag21a', 'wcag21aa'])
      .withRules(['color-contrast'])
      .analyze();
    for (const v of results.violations) {
      for (const node of v.nodes) {
        violations.push(`${path}: ${v.id}: ${node.target.join(' ')}`);
      }
    }
  }
  // Stash for the Then step on the page object (one scenario = one page instance)
  (page as unknown as { __axeContrast: string[] }).__axeContrast = violations;
});

Then('no colour contrast violations are reported', async ({ page }: { page: Page }) => {
  const violations = (page as unknown as { __axeContrast?: string[] }).__axeContrast;
  expect(violations, 'axe step ran').toBeDefined();
  expect(violations).toEqual([]);
});

// ─── Scenario 4: unauthorized access ─────────────────────────────────────────

Given('I am not logged in as an administrator', async ({ page }: { page: Page }) => {
  await page.context().clearCookies();
});

When('I request an Admin UI page after the upgrade', async ({ page }: { page: Page }) => {
  await page.goto(`${ADMIN_BASE_URL}/admin/config`);
  await page.waitForLoadState('domcontentloaded', { timeout: 15_000 }).catch(() => {});
});

Then('I am denied access as before the upgrade', async ({ page }: { page: Page }) => {
  // Unchanged gate: anonymous request ends on the admin login, never on admin content
  await expect(page).toHaveURL(/\/admin\/login/, { timeout: 15_000 });
  await expect(page.locator('form[action*="/admin/config"]')).toHaveCount(0);
  // The login page is itself styled by the upgraded stylesheet
  const css = await page.request.get(`${ADMIN_BASE_URL}/admin/static/assets/app.css`);
  expect(await css.text()).toMatch(/\/\*! tailwindcss v4\./);
});
