import { readFile } from 'node:fs/promises';
import { expect, test, type Page } from '@playwright/test';

/**
 * Schema 18 (final release candidate for deployment 6): Wi-Fi password confirmation in Quick and
 * Advanced, Advanced "Wi-Fi" revealing the network fields at once, startup cleanup in every view,
 * and the Bitdefender Antivirus Free recommendation for manual installation afterwards.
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

test('Quick: Wi-Fi shows SSID, password, confirmation and Show at once; a mismatch blocks; matching passwords pass', async ({ page }) => {
  await page.goto('/');
  await wiz(page).getByTestId('wiz-username').fill('Alex');
  await wiz(page).getByTestId('wiz-connection-wifi').check();
  for (const id of ['wiz-ssid', 'wiz-wifi-password', 'wiz-wifi-password-confirm', 'wiz-wifi-show']) await expect(wiz(page).getByTestId(id)).toBeVisible();
  await wiz(page).getByTestId('wiz-ssid').fill('HomeNet');
  await wiz(page).getByTestId('wiz-wifi-password').fill('correct horse battery');
  await wiz(page).getByTestId('wiz-wifi-password-confirm').fill('correct horse batterY');
  await expect(wiz(page).getByTestId('wiz-wifi-confirm-issues')).toContainText('do not match');
  await wiz(page).getByTestId('wiz-wifi-show').click();
  await expect(wiz(page).getByTestId('wiz-wifi-password-confirm')).toHaveAttribute('type', 'text');
  await wiz(page).locator('[data-wiz="go-review"]').click();
  await expect(wiz(page)).toHaveAttribute('data-step', 'identity');
  await wiz(page).getByTestId('wiz-wifi-password-confirm').fill('correct horse battery');
  await expect(wiz(page).getByTestId('wiz-wifi-confirm-issues')).toBeEmpty();
  await wiz(page).locator('[data-wiz="go-review"]').click();
  await expect(wiz(page)).toHaveAttribute('data-step', 'review');
  await expect(wiz(page).getByTestId('review-startup')).toContainText('ordinary applications no longer start with Windows');
});

test('Advanced: choosing Wi-Fi reveals the network fields at once, with confirmation and Show', async ({ page }) => {
  await page.goto('/');
  await page.locator('.mode-switch [data-mode="advanced"]').click();
  await adv(page, 'section-wifi');
  await page.locator('input[type=radio][name="wifi.connection"][value="wifi"]').check();
  await expect(page.locator('input[name="wifi.ssid"]')).toBeVisible();
  await expect(page.locator('input[name="wifi.password"]')).toBeVisible();
  await expect(page.locator('input[name="wifi.passwordConfirm"]')).toBeVisible();
  await page.locator('input[name="wifi.password"]').fill('advanced-secret-1');
  await page.locator('input[name="wifi.passwordConfirm"]').fill('advanced-secret-2');
  await page.locator('input[name="wifi.passwordConfirm"]').blur();
  await expect(page.locator('[data-path="wifi.passwordConfirm"]')).toContainText('do not match');
  await page.locator('[data-path="wifi.password"] [data-action="show-password"]').click();
  await expect(page.locator('input[name="wifi.password"]')).toHaveAttribute('type', 'text');
});

test('startup cleanup: on by default in Quick and Advanced, exceptions in Advanced; the package carries it', async ({ page }) => {
  await page.goto('/');
  await wiz(page).getByTestId('wiz-username').fill('Alex');
  await wiz(page).locator('[data-testid="wiz-windows"] summary').click();
  await expect(wiz(page).getByTestId('wiz-startup-cleanup')).toBeChecked();
  await page.locator('.mode-switch [data-mode="advanced"]').click();
  await adv(page, 'section-start');
  const s = page.locator('#section-start');
  await expect(s.locator('[data-path="startupCleanup.enabled"] input')).toBeChecked();
  await page.locator('button[data-view="advanced"]').click();
  await s.locator('[data-path="startupCleanup.exceptions"] textarea').fill('OneDrive');
  await s.locator('[data-path="startupCleanup.exceptions"] textarea').blur();
  await page.locator('.mode-switch [data-mode="quick"]').click();
  await wiz(page).locator('[data-wiz="go-review"]').click();
  await expect(wiz(page).getByTestId('review-startup')).toContainText('kept on request: OneDrive');
  for (const box of await wiz(page).locator('[data-ack]').all()) await box.check();
  const [dl] = await Promise.all([page.waitForEvent('download'), wiz(page).locator('[data-action="wiz-generate"]').click()]);
  const { readZip } = await import('../../src/engine/deployment/zip');
  const entries = readZip(new Uint8Array(await readFile((await dl.path())!)));
  for (const f of ['Invoke-StartupCleanup.ps1', 'startup-rules.json', 'startup-config.json', 'Startup-Apps-Cleanup.cmd']) expect(entries.map((e) => e.path)).toContain(`WindowsDeployment/scripts/startup/${f}`);
  const cfg = JSON.parse(new TextDecoder().decode(entries.find((e) => e.path.endsWith('startup-config.json'))!.data));
  expect(cfg).toMatchObject({ enabled: true, disableOrdinary: true, exceptions: ['OneDrive'] });
});

test('security: Defender recommended; Bitdefender Antivirus Free recommended for manual installation afterwards, with the official link', async ({ page }) => {
  await page.goto('/');
  await wiz(page).getByTestId('wiz-username').fill('Alex');
  await wiz(page).locator('[data-wiz="go-apps"]').click();
  const sec = wiz(page).getByTestId('app-security');
  await expect(sec.getByTestId('defender-recommendation')).toContainText('WDB recommendation: Microsoft Defender');
  await expect(sec.getByTestId('bitdefender-recommendation')).toContainText('creates their own Bitdefender account');
  await expect(sec.getByTestId('bitdefender-link')).toHaveAttribute('href', 'https://www.bitdefender.com/en-us/consumer/free-antivirus');
  await expect(sec.getByTestId('antivirus-afterwards')).toContainText('this happened with Avira');
  await expect(sec.locator('[data-security="defender"] input')).toBeChecked();
});
