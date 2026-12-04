import { readFile } from 'node:fs/promises';
import { expect, test, type Page } from '@playwright/test';

/**
 * Schema 16 (post-deployment 5): the security choice near the top of the application selection
 * (Microsoft Defender recommended, third-party antivirus installed last, Avira warning), WDB
 * recommendations, the peripherals guidance with its search helper, and the review rows for the
 * Windows Update lifecycle and the driver policy. Runs on desktop, tablet and phone.
 */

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

test('Quick Deployment: Defender recommended, one third-party antivirus installed last, Avira warning; review shows the lifecycle and driver policy', async ({ page }) => {
  await page.goto('/');
  await wiz(page).getByTestId('wiz-username').fill('Alex');
  await wiz(page).locator('[data-wiz="go-apps"]').click();
  await expect(wiz(page)).toHaveAttribute('data-step', 'apps');
  const sec = wiz(page).getByTestId('app-security');
  await expect(sec.getByTestId('defender-recommendation')).toContainText('WDB recommendation: Microsoft Defender');
  await expect(sec.getByTestId('security-last')).toHaveText('Third-party antivirus is installed after Windows updates, ordinary applications, configuration, and primary deployment reporting.');
  await expect(sec.locator('[data-security="defender"] input')).toBeChecked();
  await sec.locator('[data-security="avira"] input').check();
  await expect(sec.getByTestId('avira-warning')).toContainText('quarantined WDB deployment components');
  await expect(sec.locator('[data-security="defender"] input')).not.toBeChecked();
  // Another primary antivirus replaces it (never two).
  await sec.locator('[data-security="avg"] input').check();
  await expect(sec.locator('[data-security="avira"] input')).not.toBeChecked();
  await sec.locator('[data-security="defender"] input').check();
  await expect(sec.locator('[data-security="avg"] input')).not.toBeChecked();
  // Malwarebytes is not a primary antivirus: it can stay next to Defender, and Defender stays the choice.
  await sec.locator('[data-security="malwarebytes"] input').check();
  await expect(sec.locator('[data-security="defender"] input')).toBeChecked();
  await sec.locator('[data-security="defender"] input').check();
  await expect(sec.locator('[data-security="malwarebytes"] input')).toBeChecked();
  await sec.locator('[data-security="malwarebytes"] input').uncheck();
  // Bitdefender Antivirus Free: offered as a manual follow-up (cannot be installed unattended).
  await expect(sec.locator('[data-security="bitdefender-free"], [data-security^="bitdefender"]').first()).toBeVisible();
  await wiz(page).locator('[data-wiz="go-review"]').click();
  const updates = wiz(page).getByTestId('review-updates');
  await expect(updates).toContainText('Kept open for the whole deployment');
  await expect(updates).toContainText('Resolve missing and necessary drivers');
  await expect(updates).toContainText('Never enrolled in Windows Insider builds');
  await expect(wiz(page).getByTestId('review-preferences-note')).toContainText('has not tested the target computer');
  await expect(wiz(page).getByTestId('review-apps')).toContainText('Everyday Essentials first');
  for (const box of await wiz(page).locator('[data-ack]').all()) await box.check();
  const [dl] = await Promise.all([page.waitForEvent('download'), wiz(page).locator('[data-action="wiz-generate"]').click()]);
  const { readZip } = await import('../../src/engine/deployment/zip');
  const entries = readZip(new Uint8Array(await readFile((await dl.path())!)));
  const manifest = JSON.parse(new TextDecoder().decode(entries.find((e) => e.path === 'WindowsDeployment/deployment-manifest.json')!.data));
  expect(manifest.updateLifecycle).toMatchObject({ lifecycle: 'untilFinalization', recheckIntervalHours: 3, applications: 'concurrent' });
  expect(manifest.failureHandling.orchestrator.restartOwner).toBe('orchestrator');
  expect(manifest.failureHandling.windowsUpdate.drivers).toBe('resolveMissing');
});

test('Advanced: SumatraPDF is a WDB recommendation, Acrobat carries its caveat; peripherals guidance builds an official-support search', async ({ page }) => {
  await page.goto('/');
  await page.locator('.mode-switch [data-mode="advanced"]').click();
  await adv(page, 'section-applications');
  const apps = page.locator('#section-applications');
  await apps.locator('.scope-tab[data-filter="all"]').click();
  await apps.getByTestId('app-search').fill('pdf');
  const view = apps.locator('[data-view-mode="detailed"]');
  if (await view.count()) await view.first().click();
  await expect(apps.locator('[data-app="sumatrapdf"] [data-recommended="sumatrapdf"]')).toContainText('WDB Recommended');
  await expect(apps.locator('[data-app="acrobat-reader"]')).toContainText('Consider SumatraPDF first for ordinary PDF reading');
  const per = apps.getByTestId('app-peripherals');
  await per.locator('summary').click();
  await expect(per).toContainText('Windows Update installs many device drivers on its own');
  await per.getByTestId('peripheral-maker').fill('Brother');
  await per.getByTestId('peripheral-model').fill('HL-L2350DW');
  await per.getByTestId('peripheral-type').selectOption('printer');
  await per.locator('[data-action="peripheral-search"]').click();
  await expect(per.getByTestId('peripheral-search-link')).toHaveAttribute('href', 'https://duckduckgo.com/?q=Brother%20HL-L2350DW%20printer%20official%20Windows%2011%20driver%20support');
  await expect(per.getByTestId('peripheral-search-link')).toHaveAttribute('rel', 'noopener noreferrer');
});

test('Quick Deployment: the driver policy is the same setting as Advanced (resolve missing drivers by default)', async ({ page }) => {
  await page.goto('/');
  await wiz(page).locator('[data-testid="wiz-windows"] summary').click();
  const sel = wiz(page).getByTestId('wiz-driver-policy');
  await expect(sel).toHaveValue('resolveMissing');
  await sel.selectOption('include');
  await page.locator('.mode-switch [data-mode="advanced"]').click();
  await adv(page, 'section-windowsUpdate');
  await expect(page.locator('[data-path="windowsUpdate.drivers"] input[value="include"]')).toBeChecked();
});
