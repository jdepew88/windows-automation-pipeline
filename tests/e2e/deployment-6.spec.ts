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

test('Final review: "Your deployment is ready", severity tiles in order, one confirmation gates the download', async ({ page }) => {
  await page.goto('/');
  await wiz(page).getByTestId('wiz-username').fill('Alex');
  await wiz(page).getByTestId('wiz-connection-wifi').check();
  await wiz(page).getByTestId('wiz-ssid').fill('HomeNet');
  await wiz(page).getByTestId('wiz-wifi-password').fill('correct horse battery');
  await wiz(page).getByTestId('wiz-wifi-password-confirm').fill('correct horse battery');
  await wiz(page).getByTestId('wiz-compat-link').click();
  await wiz(page).getByTestId('wiz-bitLockerWithoutTpm').check();
  await wiz(page).locator('[data-wiz="go-review"]').click();
  const review = wiz(page).getByTestId('final-review');
  await expect(review.getByTestId('review-status')).toContainText('Your deployment is ready');
  const important = review.getByTestId('notices-important');
  for (const id of ['autologon-admin', 'wifi-secret', 'keep-sensitive']) await expect(important.locator(`[data-consideration="${id}"]`)).toBeVisible();
  await expect(important.locator('[data-consideration="wifi-secret"]')).toContainText('Your deployment package contains your Wi-Fi password. Store it securely.');
  await expect(important.locator('[data-consideration="wifi-secret"] .notice-sev')).toHaveText('Warning');
  const notices = review.getByTestId('notices-notice');
  await expect(notices.locator('[data-consideration="bitlocker-no-tpm"]')).toContainText('will not be automatically encrypted');
  await expect(notices.locator('[data-consideration="restarts"] .notice-sev')).toHaveText('Notice');
  // Informational items sit in the optional section, closed by default, and are never confirmed.
  const info = review.getByTestId('notices-info');
  await expect(info).not.toHaveAttribute('open', '');
  await expect(info.locator('[data-consideration="manual-disk"]')).toBeHidden();
  await info.locator('summary').first().click();
  await expect(info.locator('[data-consideration="manual-disk"]')).toContainText('does not automatically partition or erase');
  // Sorted by internal level; no debug items.
  const levels = (await review.locator('[data-consideration]').evaluateAll((els) => els.map((e) => Number(e.getAttribute('data-level'))))) as number[];
  expect(levels).toEqual([...levels].sort((a, b) => a - b));
  expect(levels.every((l) => l < 7)).toBe(true);
  // One confirmation.
  await expect(review.locator('[data-ack]')).toHaveCount(1);
  await expect(review.getByTestId('review-ack')).toContainText('I have reviewed the important information and understand how to handle my deployment package securely.');
  await expect(review.locator('[data-action="wiz-generate"]')).toBeDisabled();
  await review.locator('[data-ack="review"]').check();
  await expect(review.locator('[data-action="wiz-generate"]')).toBeEnabled();
  const [dl] = await Promise.all([page.waitForEvent('download'), review.locator('[data-action="wiz-generate"]').click()]);
  expect(dl.suggestedFilename()).toMatch(/\.zip$/);
});
