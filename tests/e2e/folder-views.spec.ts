import { expect, test, type Page } from '@playwright/test';

/** Schema 20: consistent File Explorer folder views, two independent settings, on by default. */

const wiz = (page: Page) => page.getByTestId('wizard');

async function adv(page: Page, target: string) {
  const menu = page.locator('.menu-btn.in-bar');
  if ((await menu.isVisible()) && (await menu.getAttribute('aria-expanded')) !== 'true') await menu.click();
  await page.locator(`.sidebar a.nav-item[data-target="${target}"]`).click();
  await expect(page.locator(`#${target}`)).toBeVisible();
}

test.beforeEach(async ({ page }) => {
  page.on('dialog', (d) => void d.accept());
});

test('Folder views: both on by default, in the review, independently selectable in Advanced, no extra confirmation', async ({ page }) => {
  await page.goto('/');
  await wiz(page).getByTestId('wiz-username').fill('Alex');
  await wiz(page).locator('[data-wiz="go-review"]').click();
  await expect(wiz(page)).toHaveAttribute('data-step', 'review');
  await expect(wiz(page).getByTestId('review-folder-views')).toHaveText('No automatic file grouping; no automatic folder type detection');
  const tiles = await wiz(page).locator('[data-consideration]').evaluateAll((els) => els.map((e) => e.getAttribute('data-consideration')));
  expect(tiles.some((t) => /folder|group/i.test(t ?? ''))).toBe(false);

  await page.locator('.mode-switch [data-mode="advanced"]').click();
  await adv(page, 'section-explorer');
  const grouping = page.locator('[data-path="explorer.disableAutoGrouping"] input');
  const detection = page.locator('[data-path="explorer.disableFolderTypeDiscovery"] input');
  await expect(grouping).toBeChecked();
  await expect(detection).toBeChecked();
  await grouping.uncheck();
  await expect(detection).toBeChecked();
  await expect(grouping).not.toBeChecked();
});
