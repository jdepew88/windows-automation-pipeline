import { readFile } from 'node:fs/promises';
import { expect, test, type Page } from '@playwright/test';

/**
 * Schema 17: Start Menu Organizer 1.0 on the website. Quick Deployment, Advanced › Basic and
 * Advanced › Advanced edit the same settings; the review names the mode; the package carries the
 * organizer, its rules, the generated configuration and the maintenance launcher.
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

test('Quick Deployment: clean and flatten by default; the same setting in Advanced; review and package', async ({ page }) => {
  await page.goto('/');
  await wiz(page).getByTestId('wiz-username').fill('Alex');
  await wiz(page).locator('[data-testid="wiz-windows"] summary').click();
  const mode = wiz(page).getByTestId('wiz-start-menu-mode');
  await expect(mode).toHaveValue('flatten');
  await expect(wiz(page).getByTestId('wiz-start-menu')).toContainText('Installed applications and their files are not removed.');
  await mode.selectOption('categorize');
  // Advanced › Start menu shows the same choice and the essential options in Basic.
  await page.locator('.mode-switch [data-mode="advanced"]').click();
  await adv(page, 'section-start');
  const section = page.locator('#section-start');
  await expect(section.locator('[data-path="startMenuOrganizer.enabled"] input')).toBeChecked();
  await expect(section.locator('[data-path="startMenuOrganizer.mode"] input[value="categorize"]')).toBeChecked();
  await expect(section.locator('[data-path="startMenuOrganizer.removeUninstallers"] input')).toBeChecked();
  await expect(section.locator('[data-path="startMenuOrganizer.grouping"] input[value="category"]')).toBeChecked();
  // Advanced view: every option, the folder names.
  await page.locator('button[data-view="advanced"]').click();
  await expect(section.locator('[data-path="startMenuOrganizer.aggressiveCleanup"] input')).toBeChecked();
  await section.getByTestId('smo-category-names').locator('input[name="startMenuOrganizer.categoryNames.office"]').fill('Documents & Office');
  await section.getByTestId('smo-category-names').locator('input[name="startMenuOrganizer.categoryNames.office"]').blur();
  await section.locator('[data-path="startMenuOrganizer.sortPrefix"] input').fill('*');
  await section.locator('[data-path="startMenuOrganizer.sortPrefix"] input').blur();
  await expect(section.locator('[data-path="startMenuOrganizer.sortPrefix"]')).toContainText('asterisk is not allowed');
  await section.locator('[data-path="startMenuOrganizer.sortPrefix"] input').fill('! ');
  await section.locator('[data-path="startMenuOrganizer.sortPrefix"] input').blur();
  // Back to Quick: review and the package.
  await page.locator('.mode-switch [data-mode="quick"]').click();
  await wiz(page).locator('[data-wiz="go-review"]').click();
  await expect(wiz(page).getByTestId('review-start-menu')).toContainText('Organize into categories');
  await expect(wiz(page).getByTestId('review-start-menu')).toContainText('installed applications are never removed');
  for (const box of await wiz(page).locator('[data-ack]').all()) await box.check();
  const [dl] = await Promise.all([page.waitForEvent('download'), wiz(page).locator('[data-action="wiz-generate"]').click()]);
  const { readZip } = await import('../../src/engine/deployment/zip');
  const entries = readZip(new Uint8Array(await readFile((await dl.path())!)));
  const paths = entries.map((e) => e.path);
  for (const f of ['Organize-StartMenu.ps1', 'start-menu-rules.json', 'start-menu-config.json', 'Start-Menu-Organizer.cmd']) expect(paths).toContain(`WindowsDeployment/scripts/start-menu/${f}`);
  const cfg = JSON.parse(new TextDecoder().decode(entries.find((e) => e.path.endsWith('start-menu-config.json'))!.data));
  expect(cfg).toMatchObject({ mode: 'Categorize', sortPrefix: '! ', grouping: 'category' });
  expect(cfg.categories.office).toBe('Documents & Office');
});

test('turning the organizer off in Quick Deployment hides it from the package', async ({ page }) => {
  await page.goto('/');
  await wiz(page).getByTestId('wiz-username').fill('Alex');
  await wiz(page).locator('[data-testid="wiz-windows"] summary').click();
  await wiz(page).getByTestId('wiz-start-menu-mode').selectOption('off');
  await wiz(page).locator('[data-wiz="go-review"]').click();
  await expect(wiz(page).getByTestId('review-start-menu')).toContainText('Off');
  for (const box of await wiz(page).locator('[data-ack]').all()) await box.check();
  const [dl] = await Promise.all([page.waitForEvent('download'), wiz(page).locator('[data-action="wiz-generate"]').click()]);
  const { readZip } = await import('../../src/engine/deployment/zip');
  const entries = readZip(new Uint8Array(await readFile((await dl.path())!)));
  expect(entries.some((e) => e.path.includes('scripts/start-menu/'))).toBe(false);
});
