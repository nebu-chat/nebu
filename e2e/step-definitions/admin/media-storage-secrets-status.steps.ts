/**
 * Step definitions for features/admin/media-storage-secrets-status.feature
 *
 * Story: secrets-module / media-storage-consumes-secrets (AC4, AC9) — ATDD: written first, red until /admin/media/settings shows the
 * status block of the two storage credentials instead of the access key / secret key inputs; run only against the full compose stack
 * with Dex.
 *
 * Shared steps reused (NOT redefined here — bddgen rejects duplicates):
 *   - "the Nebu stack is running"                                   -> common/stack-health.steps.ts
 *   - "bootstrap has been completed" / "the operator is logged in as admin" /
 *     "the operator navigates to {string}"                          -> admin/bootstrap.steps.ts
 *   - "the page has no detectable accessibility violations"         -> oauth/oauth-account-management.steps.ts
 *
 * Real flows only: the page is READ; "Test Connection" posts the form but saves nothing. The credential values are read from the
 * generated secret files (.secrets/media_storage_app_access_key / _secret_key, created by `make setup`) only to prove that they never
 * reach the page.
 */

import { When, Then } from '../../fixtures/nebu-fixtures';
import { expect } from '@playwright/test';
import type { Locator, Page } from '@playwright/test';
import * as fs from 'fs';
import * as path from 'path';

const NAV_TIMEOUT_MS = 20_000;
const SECRET_DIR = path.resolve(__dirname, '../../../.secrets');

const block = (page: Page): Locator => page.locator('[data-role="storage-credentials"]');

const credentialRow = (page: Page, name: string): Locator =>
  block(page).locator(`[data-role="storage-credential"][data-secret-name="${name}"]`);

Then('the media settings page has no access key or secret key input', async ({ page }: { page: Page }) => {
  await expect(block(page), 'the status block of the storage credentials is shown').toBeVisible({ timeout: NAV_TIMEOUT_MS });
  await expect(page.locator('input[name="access_key"], input[name="secret_key"]')).toHaveCount(0);
});

Then(
  'the media storage credential {string} shows its status in words',
  async ({ page }: { page: Page }, name: string) => {
    const row = credentialRow(page, name);
    await expect(row).toBeVisible({ timeout: NAV_TIMEOUT_MS });
    // WCAG 1.4.1: the status is not conveyed by colour alone
    await expect(row.locator('[data-field="source"]')).toHaveText(/environment|database|not set/i);
    await expect(row.locator('[data-field="state"]')).toHaveText(/\bset\b|not set/i);
    await expect(row.locator('[data-field="bound"]')).toHaveText(/\byes\b|\bno\b/i);
    await expect(row).toContainText(name);
  },
);

Then('the media storage credentials link to the Secrets page', async ({ page }: { page: Page }) => {
  await expect(block(page).locator('a[href="/admin/secrets"]').first()).toBeVisible();
});

Then(
  'the source of the media storage credential {string} is {string}',
  async ({ page }: { page: Page }, name: string, source: string) => {
    await expect(credentialRow(page, name).locator('[data-field="source"]')).toHaveText(new RegExp(source, 'i'), {
      timeout: NAV_TIMEOUT_MS,
    });
  },
);

Then(
  'the media storage credential {string} is bound to the current target',
  async ({ page }: { page: Page }, name: string) => {
    await expect(credentialRow(page, name).locator('[data-field="bound"]')).toHaveText(/\byes\b/i);
  },
);

When('the operator tests the storage connection', async ({ page }: { page: Page }) => {
  const button = page.locator('#media-storage-form button', { hasText: /test connection/i });
  await expect(button).toBeVisible({ timeout: NAV_TIMEOUT_MS });
  await Promise.all([page.waitForLoadState('load'), button.click()]);
});

Then('the storage connection test shows a result', async ({ page }: { page: Page }) => {
  // the result is a p.alert[role=status] (success) or p.alert[role=alert] (failure); both are fine, a result must be there
  await expect(page.locator('p.alert[role="status"], p.alert[role="alert"]').first()).toBeVisible({ timeout: NAV_TIMEOUT_MS });
});

Then('the page does not contain the storage credentials', async ({ page }: { page: Page }) => {
  const values = ['media_storage_app_access_key', 'media_storage_app_secret_key'].map((file) => {
    const full = path.join(SECRET_DIR, file);
    expect(fs.existsSync(full), `${file} exists (make setup generates it)`).toBe(true);
    return fs.readFileSync(full, 'utf8').trim();
  });
  const html = await page.content();
  const text = await page.locator('body').innerText();
  for (const value of values) {
    expect(value.length, 'the generated credential is not empty').toBeGreaterThan(0);
    expect(html.includes(value), 'a storage credential must never appear in the page markup').toBe(false);
    expect(text.includes(value), 'a storage credential must never appear in the page text').toBe(false);
  }
});
