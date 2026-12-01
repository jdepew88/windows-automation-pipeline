import { expect, test, type Page } from '@playwright/test';

/**
 * Prepare Your Windows Installation USB (2026-11-30): Microsoft's Media Creation Tool makes the
 * drive; WDB only provides the deployment files. The former USB Preparation Assistant is gone.
 */

async function go(page: Page, target: string) {
  const link = page.locator(`.sidebar a.nav-item[data-target="${target}"]`);
  const menu = page.locator('.menu-btn.in-bar');
  if ((await menu.isVisible()) && (await menu.getAttribute('aria-expanded')) !== 'true') {
    await menu.click();
    await expect(page.locator('body')).toHaveClass(/nav-open/);
  }
  await link.click();
  await expect(page.locator(`#${target}`)).toBeVisible();
}

test.beforeEach(async ({ page }) => {
  await page.addInitScript(() => {
    if (!sessionStorage.getItem('e2e-init')) {
      localStorage.setItem('wdb.mode', 'advanced');
      sessionStorage.setItem('e2e-init', '1');
    }
  });
  await page.goto('/');
});

test('Prepare Your Windows Installation USB: the official link, exactly five steps and the three WDB files', async ({ page }) => {
  await go(page, 'usb-prep');
  const card = page.locator('.usb-prep-card');
  await expect(card.locator('h3')).toHaveText('Prepare Your Windows Installation USB');
  const link = card.getByRole('link', { name: "Download Microsoft's Windows 11 Media Creation Tool" });
  await expect(link).toHaveAttribute('href', 'https://www.microsoft.com/software-download/windows11');
  await expect(link).toHaveAttribute('target', '_blank');
  await expect(link).toHaveAttribute('rel', /noopener/);
  const steps = card.getByTestId('usb-steps').locator('> li');
  await expect(steps).toHaveCount(5);
  await expect(steps.locator('strong')).toHaveText(['Download the installer.', 'Insert a USB drive.', 'Run the tool.', 'Select your USB drive.', 'Copy your WDB deployment.']);
  await expect(card.getByTestId('usb-steps')).not.toContainText(/BIOS|UEFI|boot order|Boot from/i);
  await expect(card.getByTestId('usb-layout')).toHaveText('USB Drive\\\n├── autounattend.xml\n├── WindowsDeployment\\\n└── Windows-Deployment-Builder.json');
  await expect(card).toContainText('These are the three items WDB adds');
  await expect(card).toContainText('Extract the ZIP, do not just copy it');
  await expect(card.getByTestId('usb-existing')).toContainText('Extracting does not keep a backup');
  await expect(card.getByTestId('usb-verify')).toContainText('Optional, for advanced users');
  // Backup and driver notes appear only when the deployment needs them.
  await expect(page.getByTestId('usb-backup-note')).toBeHidden();
  await expect(page.getByTestId('usb-drivers-note')).toBeHidden();
  // The package download stays where it was.
  await expect(page.locator('[data-action="download-package"]').first()).toBeVisible();
});

test('the obsolete USB Preparation Assistant is not offered anywhere', async ({ page }) => {
  await go(page, 'usb-prep');
  await expect(page.locator('[data-action="download-usb-assistant"]')).toHaveCount(0);
  for (const gone of ['USB Preparation Assistant', 'Prepare-InstallationUSB', 'usb-preparation-assistant.zip', 'ERASES the USB flash drive']) await expect(page.locator('body')).not.toContainText(gone);
  await expect(page.locator('.sidebar a.nav-item[data-target="usb-prep"]')).toContainText('Prepare Your Windows Installation USB');
});

test('Prepare Your Windows Installation USB: readable in light and dark themes without horizontal scrolling', async ({ page }, info) => {
  for (const theme of ['Light', 'Dark']) {
    await page.getByRole('button', { name: `${theme} appearance` }).click();
    await go(page, 'usb-prep');
    const overflow = await page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);
    expect(overflow, theme).toBeLessThanOrEqual(1);
    const card = page.locator('.usb-prep-card');
    await card.scrollIntoViewIfNeeded();
    await info.attach(`usb-prep-${theme.toLowerCase()}`, { body: await card.screenshot(), contentType: 'image/png' });
    await card.screenshot({ path: info.outputPath(`usb-prep-${theme.toLowerCase()}.png`) });
  }
});
