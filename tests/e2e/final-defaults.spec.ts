import { expect, test, type Page } from '@playwright/test';

/**
 * Schema 14 (final deployment defaults): Install All / Clear All in both application catalogs (the
 * Deployment Builder, in Advanced and in Quick Deployment, and the Application Manager), the
 * "Disable Windows recent activity everywhere" master switch, and the OOBE network page.
 * Runs on desktop, tablet and phone.
 */

const ELIGIBLE = 260; // 2026-12-05: 287 catalog entries minus manual, hardware-specific, conflicting antivirus, held (PowerISO) and bulk-excluded entries (SUPERAntiSpyware, Malwarebytes, MSI Afterburner)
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

function advanced(page: Page) {
  return page.addInitScript(() => {
    if (!sessionStorage.getItem('e2e-init')) {
      localStorage.setItem('wdb.mode', 'advanced');
      localStorage.setItem('wdb.catalogView', 'detailed');
      sessionStorage.setItem('e2e-init', '1');
    }
  });
}

test.beforeEach(async ({ page }) => {
  page.on('dialog', (d) => void d.accept());
});

test('Advanced catalog: Install All selects every eligible package, held ones stay unticked, one can be unticked, Clear All empties the selection', async ({ page }) => {
  await advanced(page);
  await page.goto('/');
  await go(page, 'applications');
  const bar = page.getByTestId('app-bulk-bar');
  await expect(bar).toBeVisible();
  await expect(bar).toContainText(`${ELIGIBLE} eligible packages`);
  // At the very top of the catalog editor.
  const barBox = (await bar.boundingBox())!;
  const toolbarBox = (await page.locator('.app-toolbar').first().boundingBox())!;
  expect(barBox.y).toBeLessThan(toolbarBox.y);

  await page.getByTestId('app-install-all').click();
  await expect(page.getByTestId('app-bulk-result')).toContainText('already selected');
  const summary = page.getByTestId('app-bulk-summary');
  await expect(summary).toContainText(`${ELIGIBLE} unique package(s)`);
  await expect(page.getByTestId('app-bulk-interaction')).not.toContainText('Malwarebytes'); // schema 18: never selected by Install All
  await expect(summary).toContainText('not raised automatically');
  await expect(page.getByTestId('app-bulk-held')).toContainText('Not selected by Install All (26)');
  await page.locator('[data-filter="all"]').click();
  for (const id of ['intel-xtu', 'avast', 'dell-command-update']) await expect(page.locator(`[data-app="${id}"] input`)).not.toBeChecked();
  for (const id of ['chrome', 'vlc', 'git']) await expect(page.locator(`[data-app="${id}"] input`)).toBeChecked();

  await page.locator('[data-app="vlc"] input').uncheck();
  await expect(summary).toContainText(`${ELIGIBLE - 1} unique package(s)`);

  await page.getByTestId('app-clear-all').click();
  await expect(page.getByTestId('app-bulk-result')).toContainText('Nothing is selected');
  await expect(summary).toBeEmpty();
  await expect(page.locator('[data-app="chrome"] input')).not.toBeChecked();
});

test('Quick Deployment catalog: the same Install All, and the review counts follow at once', async ({ page }) => {
  await page.goto('/');
  await wiz(page).getByTestId('wiz-username').fill('Ari');
  await wiz(page).locator('[data-wiz="go-apps"]').click();
  const bar = wiz(page).getByTestId('app-bulk-bar');
  await expect(bar).toBeVisible();
  await wiz(page).getByTestId('app-install-all').click();
  await expect(wiz(page).getByTestId('app-bulk-summary')).toContainText(`${ELIGIBLE} unique package(s)`);
  await expect(wiz(page).getByTestId('app-selected')).toContainText(String(ELIGIBLE));
  await wiz(page).getByTestId('app-clear-all').click();
  await expect(wiz(page).getByTestId('app-bulk-summary')).toBeEmpty();
});

test('Application Manager catalog: Install All and Clear All at the top of the catalog (selection only; installing still needs the review)', async ({ page }) => {
  await page.goto('/manager.html');
  const bar = page.getByTestId('mgr-bulk-bar');
  await expect(bar).toBeVisible();
  await expect(bar).toContainText(`${ELIGIBLE} eligible packages`);
  await page.getByTestId('mgr-install-all').click();
  await expect(page.getByTestId('mgr-plan-count')).toContainText(`${ELIGIBLE} selected`);
  await expect(page.getByTestId('mgr-bulk-summary')).toContainText(`${ELIGIBLE} unique package(s)`);
  await expect(page.locator('[data-pick="avast"]')).not.toBeChecked();
  await page.getByTestId('mgr-clear-all').click();
  await expect(page.getByTestId('mgr-plan-count')).toContainText('0 selected');
});

test('Privacy: "Disable Windows recent activity everywhere" is on by default, sets every setting, and shows exceptions', async ({ page }) => {
  await advanced(page);
  await page.goto('/');
  await go(page, 'privacy');
  const master = page.getByTestId('recent-activity-master');
  await expect(master).toBeChecked();
  await expect(page.getByTestId('recent-activity-master-status')).toContainText('every recent-activity surface is off');
  await master.uncheck();
  await expect(page.locator('input[type=checkbox][name="privacy.disableSearchHistory"]')).not.toBeChecked();
  await go(page, 'start');
  await expect(page.locator('input[type=checkbox][name="start.hideRecentFiles"]')).not.toBeChecked();
  await page.locator('input[type=checkbox][name="start.hideRecentFiles"]').check();
  await go(page, 'privacy');
  await expect(master).not.toBeChecked();
  expect(await master.evaluate((e) => (e as HTMLInputElement).indeterminate)).toBe(true);
  await expect(page.getByTestId('recent-activity-master-status')).toContainText('Mixed');
  await master.check();
  await expect(page.locator('input[type=checkbox][name="privacy.disableActivityHistory"]')).toBeChecked();
});

test('Start menu and OOBE defaults reach the answer file: minimal one-time pins, All apps List, no network page', async ({ page }) => {
  await advanced(page);
  await page.goto('/');
  await go(page, 'start');
  await expect(page.locator('input[type=radio][name="start.allAppsView"][value="list"]')).toBeChecked();
  await go(page, 'wifi');
  await expect(page.locator('input[type=radio][name="wifi.mode"][value="skip"]')).toBeChecked();
  const xml = page.getByTestId('xml-preview');
  await go(page, 'review');
  await expect(xml).toContainText('<HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE>');
  await expect(xml).toContainText('"applyOnce":true');
  await expect(xml).toContainText('AllAppsViewMode');
});
