import { expect, test, type Page } from '@playwright/test';

/**
 * Schema 15 (final deployment refinements): the Windows drive name and the "older PC" link in Quick
 * Deployment (the same settings as Advanced), Printers & peripherals and Windows optional features
 * in Advanced, and the review rows (five pins, features, drive name, security software installed
 * last). Runs on desktop, tablet and phone.
 */

const wiz = (page: Page) => page.getByTestId('wizard');

async function go(page: Page, id: string) {
  const target = `section-${id}`;
  const menu = page.locator('.menu-btn.in-bar');
  if ((await menu.isVisible()) && (await menu.getAttribute('aria-expanded')) !== 'true') {
    await menu.click();
    await expect(page.locator('body')).toHaveClass(/nav-open/);
  }
  await page.locator(`.sidebar a.nav-item[data-target="${target}"]`).click();
  await expect(page.locator(`#${target}`)).toBeVisible();
}

test.beforeEach(async ({ page }) => {
  page.on('dialog', (d) => void d.accept());
});

test('Quick Deployment: "Installing Windows 11 on an older PC?" opens the hardware checks; they are the Advanced settings', async ({ page }) => {
  await page.goto('/');
  const link = wiz(page).getByTestId('wiz-compat-link');
  await expect(link).toBeVisible();
  await expect(wiz(page).getByTestId('wiz-bypass')).toBeHidden();
  await link.click();
  await expect(wiz(page).getByTestId('wiz-windows')).toHaveAttribute('open', '');
  await expect(wiz(page).getByTestId('wiz-bypass')).toBeInViewport();
  await expect(wiz(page).getByTestId('wiz-bypass')).toContainText('does not make the computer supported by Microsoft');
  await expect(wiz(page).getByTestId('wiz-compat-account-link')).toBeVisible();
  await wiz(page).getByTestId('wiz-bypassTpmCheck').check();
  // The same setting in Advanced (no duplicate configuration).
  await page.locator('.mode-switch [data-mode="advanced"]').click();
  await go(page, 'setup');
  await expect(page.locator('[data-path="setup.bypassTpmCheck"] input')).toBeChecked();
});

test('Quick Deployment: the Windows drive name defaults to "Windows SSD"; Windows HD, another name or unchanged; Advanced shows the same value', async ({ page }) => {
  await page.goto('/');
  await wiz(page).locator('[data-testid="wiz-windows"] summary').click();
  const choice = wiz(page).getByTestId('wiz-drive-label-choice');
  await expect(choice).toHaveValue('Windows SSD');
  await choice.selectOption('Windows HD');
  await expect(wiz(page).getByTestId('wiz-windows-summary')).toContainText('drive "Windows HD"');
  await choice.selectOption('custom');
  const text = wiz(page).getByTestId('wiz-drive-label-text');
  await text.fill('Workstation');
  await text.blur();
  await page.locator('.mode-switch [data-mode="advanced"]').click();
  await go(page, 'setup');
  await expect(page.locator('[data-path="system.systemDriveLabel"] input')).toHaveValue('Workstation');
  await page.locator('[data-path="system.systemDriveLabel"] input').fill('Bad:Name');
  await page.locator('[data-path="system.systemDriveLabel"] input').blur();
  await expect(page.locator('[data-path="system.systemDriveLabel"]')).toContainText('cannot contain');
});

test('Advanced: Printers & peripherals and Windows optional features with their defaults', async ({ page }) => {
  await page.addInitScript(() => {
    if (!sessionStorage.getItem('e2e-init')) {
      localStorage.setItem('wdb.mode', 'advanced');
      sessionStorage.setItem('e2e-init', '1');
    }
  });
  await page.goto('/');
  await go(page, 'system');
  const advancedView = page.locator('button[data-view="advanced"]');
  if (await advancedView.isVisible()) await advancedView.click();
  await expect(page.getByText('Printers & peripherals', { exact: true })).toBeVisible();
  await expect(page.locator('[data-path="system.removeXpsWriter"] input')).toBeChecked();
  await expect(page.locator('[data-path="system.printFeatures.internetPrinting"] select')).toHaveValue('unchanged');
  await expect(page.locator('[data-path="system.printFeatures.faxAndScan"] select')).toHaveValue('disable');
  await expect(page.getByText('Windows optional features', { exact: true })).toBeVisible();
  await expect(page.locator('[data-path="system.optionalFeatures.virtualMachinePlatform"] select')).toHaveValue('enable');
  await expect(page.locator('[data-path="system.optionalFeatures.windowsSubsystemForLinux"] select')).toHaveValue('enable');
  await expect(page.locator('[data-path="system.optionalFeatures.remoteDifferentialCompression"] select')).toHaveValue('unchanged');
  await expect(page.locator('[data-path="system.optionalFeatures.windowsSubsystemForLinux"]')).toContainText('no Linux distribution is installed');
});

test('Final Review: five pins, printers & peripherals, optional features, drive name; Install All selects no security software (schema 18)', async ({ page }) => {
  await page.goto('/');
  await wiz(page).getByTestId('wiz-username').fill('Ari');
  await wiz(page).locator('[data-wiz="go-apps"]').click();
  await wiz(page).getByTestId('app-install-all').click();
  await wiz(page).locator('[data-wiz="go-review"]').first().click();
  const personal = wiz(page).getByTestId('review-personalization');
  await expect(personal).toContainText('Edge, Settings, Control Panel, Microsoft Store, File Explorer');
  await expect(personal).toContainText('XPS Document Writer removed');
  await expect(personal).toContainText('Virtual Machine Platform on, Windows Subsystem for Linux on');
  await expect(personal).toContainText('"Windows SSD"');
  await expect(wiz(page).getByTestId('review-apps')).not.toContainText('Malwarebytes'); // never selected by Install All
});
