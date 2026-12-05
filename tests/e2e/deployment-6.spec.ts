import { expect, test, type Page } from '@playwright/test';

/** Schema 19: BitLocker without a compatible TPM (Drive encryption) and the best-effort "New" label row. */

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

test('Quick: Drive encryption is separate from the hardware checks, off by default, and reaches the review and Advanced', async ({ page }) => {
  await page.goto('/');
  await wiz(page).getByTestId('wiz-username').fill('Alex');
  await wiz(page).getByTestId('wiz-compat-link').click();
  await expect(wiz(page).getByTestId('wiz-windows')).toHaveAttribute('open', '');
  const box = wiz(page).getByTestId('wiz-drive-encryption');
  await expect(box).toContainText('does not let BitLocker run without a TPM');
  await expect(box.getByTestId('wiz-bitLockerWithoutTpm')).not.toBeChecked();
  await expect(wiz(page).getByTestId('wiz-bypass').getByTestId('wiz-bitLockerWithoutTpm')).toHaveCount(0);
  await box.getByTestId('wiz-bitLockerWithoutTpm').check();
  await expect(wiz(page).getByTestId('wiz-bypassTpmCheck')).not.toBeChecked();
  await wiz(page).locator('[data-wiz="go-review"]').click();
  await expect(wiz(page)).toHaveAttribute('data-step', 'review');
  await expect(wiz(page).getByTestId('review-bitlocker')).toContainText('Allowed without a compatible TPM');
  await expect(wiz(page).getByTestId('review-bitlocker')).toContainText('not encrypted by WDB');
  await expect(wiz(page).getByTestId('review-new-labels')).toContainText('Best effort');
  await page.locator('.mode-switch [data-mode="advanced"]').click();
  await adv(page, 'section-setup');
  await expect(page.locator('[data-path="setup.bitLockerWithoutTpm"] input')).toBeChecked();
});
