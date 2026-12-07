import { expect, test, type Browser, type Page } from '@playwright/test';
import { readFile } from 'node:fs/promises';
import type { Profile } from '../../src/engine/schema/profile';

/**
 * 2026-12-06: configuration portability, through the website. The fixture is the deployment #6 export
 * (schema 18, application profile revision 3) with only its network name replaced; its Wi-Fi password
 * was left out when it was saved. Before the fix, importing it in Quick Deployment (the default mode)
 * did nothing visible: the migration preview and its confirmation button were inside the hidden
 * Advanced page.
 */

const FIXTURE_URL = new URL('../fixtures/profiles/deployment-6-schema-18.json', import.meta.url);
const SYNTHETIC_WIFI = 'Synthetic-Wifi-Key-1';
const wiz = (page: Page) => page.getByTestId('wizard');
const notice = (page: Page) => page.getByTestId('notice');
const actions = (page: Page) => page.getByTestId('notice-actions');
const radio = (page: Page, path: string, value: string) => page.locator(`input[type=radio][name="${path}"][value="${value}"]`);
const checkbox = (page: Page, path: string) => page.locator(`input[type=checkbox][name="${path}"]`);

async function adv(page: Page, target: string) {
  const menu = page.locator('.menu-btn.in-bar');
  if ((await menu.isVisible()) && (await menu.getAttribute('aria-expanded')) !== 'true') await menu.click();
  await page.locator(`.sidebar a.nav-item[data-target="${target}"]`).click();
  await expect(page.locator(`#${target}`)).toBeVisible();
}

async function importFile(page: Page, name: string, json: string | Buffer) {
  await page.getByTestId('import-input').setInputFiles({ name, mimeType: 'application/json', buffer: Buffer.isBuffer(json) ? json : Buffer.from(json) });
}

/** The toolbar export (without passwords unless ticked): its file name and content. */
async function exportProfile(page: Page) {
  const [dl] = await Promise.all([page.waitForEvent('download'), page.locator('[data-action="export"]').click()]);
  return { name: dl.suggestedFilename(), json: JSON.parse(await readFile((await dl.path())!, 'utf8')) as Profile };
}

async function generateZip(page: Page) {
  for (const box of await wiz(page).locator('[data-ack]').all()) await box.check();
  const [dl] = await Promise.all([page.waitForEvent('download'), wiz(page).locator('[data-action="wiz-generate"]').click()]);
  const { readZip } = await import('../../src/engine/deployment/zip');
  const entries = readZip(new Uint8Array(await readFile((await dl.path())!)));
  const text = (path: string) => new TextDecoder().decode(entries.find((e) => e.path === path)!.data);
  return { name: dl.suggestedFilename(), text };
}

/** A completely fresh browser session (no storage, no state), same device settings as the test. */
async function freshPage(browser: Browser, page: Page) {
  const vp = page.viewportSize();
  const ctx = await browser.newContext({ viewport: vp, isMobile: (vp?.width ?? 1000) < 600, hasTouch: (vp?.width ?? 1000) < 600, acceptDownloads: true, baseURL: new URL(page.url()).origin });
  const p = await ctx.newPage();
  await p.goto('/');
  return p;
}

/** The configuration without what an export may legitimately normalise. */
const comparable = (j: Profile) => ({ ...j, redactedSecrets: j.redactedSecrets ?? [] });

test.beforeEach(async ({ page }) => {
  await page.goto('/');
});

test('deployment #6 (schema 18) in Quick Deployment: restored at once, password asked for, ZIP named Joe-Desktop; export and re-import in a fresh session keep everything', async ({ page, browser }) => {
  test.setTimeout(120_000);
  const original = await readFile(FIXTURE_URL);
  await expect(page.locator('body')).toHaveAttribute('data-mode', 'quick');
  await expect(wiz(page).getByTestId('wiz-username')).toHaveValue('owner');
  const [chooser] = await Promise.all([page.waitForEvent('filechooser'), wiz(page).locator('[data-wiz="import-profile"]').click()]);
  await chooser.setFiles({ name: 'Windows-Deployment-Builder.json', mimeType: 'application/json', buffer: original });

  // The confirmation is visible in Quick Deployment and names the deployment and what needs attention.
  await expect(notice(page)).toBeVisible();
  await expect(notice(page)).toContainText('Imported Windows-Deployment-Builder.json: Joe-Desktop');
  await expect(notice(page)).toContainText('profile schema 18');
  await expect(notice(page)).toContainText('Local account Joe · computer Joe-Desktop · 67 applications');
  await expect(notice(page)).toContainText('Wi-Fi password');
  await expect(actions(page).getByRole('button')).toHaveText(['Fix and review', 'Undo import']);
  // The whole configuration is in place without another click.
  await expect(wiz(page).getByTestId('wiz-username')).toHaveValue('Joe');
  await expect(wiz(page).getByTestId('wiz-computername')).toHaveValue('Joe-Desktop');
  await expect(wiz(page).getByTestId('wiz-ssid')).toHaveValue('ExampleNet-5G');
  await expect(wiz(page).getByTestId('wiz-wifi-password')).toHaveValue('');

  // "Fix and review" stops at the step that needs the password; then straight to the download.
  await actions(page).getByRole('button', { name: 'Fix and review' }).click();
  await expect(wiz(page)).toHaveAttribute('data-step', 'identity');
  await wiz(page).getByTestId('wiz-wifi-password').fill(SYNTHETIC_WIFI);
  const confirm = wiz(page).getByTestId('wiz-wifi-password-confirm');
  if (await confirm.isVisible()) await confirm.fill(SYNTHETIC_WIFI);
  await wiz(page).locator('[data-wiz="go-review"]').click();
  await expect(wiz(page)).toHaveAttribute('data-step', 'review');
  const zip = await generateZip(page);
  expect(zip.name).toBe('Joe-Desktop-deployment-package.zip');
  const xml = zip.text('autounattend.xml');
  expect(xml).toContain('<ComputerName>Joe-Desktop</ComputerName>');
  expect(xml).toContain('<Name>Joe</Name>');
  expect(xml).toContain('ExampleNet-5G');
  const apps = JSON.parse(zip.text('WindowsDeployment/scripts/applications/applications-config.json').replace(/^\uFEFF/, ''));
  const security = JSON.parse(zip.text('WindowsDeployment/scripts/security/applications-config.json').replace(/^\uFEFF/, ''));
  expect(apps.packages.length + security.packages.length + apps.manual.length).toBe(67);
  const reusable = JSON.parse(zip.text('Windows-Deployment-Builder.json'));
  expect(reusable.profileName).toBe('Joe-Desktop');
  expect(JSON.stringify(reusable)).not.toContain(SYNTHETIC_WIFI);

  // Export (current schema), then a completely fresh browser session imports it.
  const first = await exportProfile(page);
  expect(first.name).toBe('Joe-Desktop.json');
  expect(first.json.profileName).toBe('Joe-Desktop');
  expect(first.json.redactedSecrets).toEqual(['wifi.password']);
  const savedSel = JSON.parse(original.toString()).applications.selection;
  expect(first.json.applications.selection).toMatchObject({ selectedProfiles: savedSel.selectedProfiles, removed: savedSel.removed, devices: savedSel.devices, profileRevision: 3, addedWith: savedSel.addedWith });
  expect(first.json.applications.selection.added.map((r) => r.packageIdentifier)).toEqual(savedSel.added.map((r: { packageIdentifier: string }) => r.packageIdentifier));

  const fresh = await freshPage(browser, page);
  await importFile(fresh, first.name, JSON.stringify(first.json));
  await expect(notice(fresh)).toContainText('Imported Joe-Desktop.json: Joe-Desktop');
  await expect(notice(fresh)).not.toContainText('earlier version');
  await expect(wiz(fresh).getByTestId('wiz-username')).toHaveValue('Joe');
  const second = await exportProfile(fresh);
  expect(second.name).toBe('Joe-Desktop.json');
  expect(comparable(second.json)).toEqual(comparable(first.json));

  // Changes in Advanced Configuration, exported and imported again in another fresh session.
  await fresh.locator('.mode-switch [data-mode="advanced"]').click();
  await adv(fresh, 'section-taskbar');
  await radio(fresh, 'taskbar.search', 'hide').check();
  await adv(fresh, 'section-explorer');
  await checkbox(fresh, 'explorer.disableAutoGrouping').check();
  await adv(fresh, 'section-accounts');
  await radio(fresh, 'accounts.deviceType', 'laptop').check();
  await adv(fresh, 'section-output');
  await fresh.locator('input[name="profileName"]').fill('Joe workshop');
  const third = await exportProfile(fresh);
  expect(third.name).toBe('Joe-workshop.json');
  const again = await freshPage(browser, page);
  await importFile(again, third.name, JSON.stringify(third.json));
  await expect(notice(again)).toContainText('Imported Joe-workshop.json: Joe workshop');
  const fourth = await exportProfile(again);
  expect(comparable(fourth.json)).toEqual(comparable(third.json));
  expect(fourth.json).toMatchObject({ profileName: 'Joe workshop', taskbar: { search: 'hide' }, explorer: { disableAutoGrouping: true }, accounts: { deviceType: 'laptop' } });
  await expect(wiz(again).getByTestId('wiz-computername')).toHaveValue('Joe-Laptop');
  await fresh.context().close();
  await again.context().close();
});

test('import over an existing configuration; repeated import; "Undo import"; a damaged or newer file changes nothing', async ({ page }) => {
  const original = await readFile(FIXTURE_URL);
  await wiz(page).getByTestId('wiz-username').fill('Alex');
  await importFile(page, 'd6.json', original);
  await expect(wiz(page).getByTestId('wiz-username')).toHaveValue('Joe');
  await importFile(page, 'd6.json', original);
  await expect(notice(page)).toContainText('Imported d6.json: Joe-Desktop');
  await expect(wiz(page).getByTestId('wiz-username')).toHaveValue('Joe');
  await actions(page).getByRole('button', { name: 'Undo import' }).click();
  await expect(notice(page)).toContainText('Import undone');
  // The second import is undone: the first one's configuration is back.
  await expect(wiz(page).getByTestId('wiz-username')).toHaveValue('Joe');
  await importFile(page, 'broken.json', original.subarray(0, 300));
  await expect(notice(page)).toBeVisible();
  await expect(notice(page)).toContainText('Could not import broken.json');
  await expect(notice(page)).toContainText('Your current configuration is unchanged');
  const future = JSON.parse(original.toString());
  future.schemaVersion = 99;
  await importFile(page, 'future.json', JSON.stringify(future));
  await expect(notice(page)).toContainText('newer version of Windows Deployment Builder');
  await expect(wiz(page).getByTestId('wiz-username')).toHaveValue('Joe');
});

test('browser storage (saved application profiles, Advanced mode) does not change an imported deployment', async ({ page }) => {
  await page.evaluate(() => {
    localStorage.setItem('wdb.mode', 'advanced');
    localStorage.setItem('wdb.appProfiles', JSON.stringify({ format: 'windows-deployment-builder/app-profiles', formatVersion: 2, profiles: [{ id: 'my-tools', name: 'My tools', category: 'custom', description: '', builtin: false, inherits: [], packages: [{ packageIdentifier: 'Git.Git', source: 'winget', displayName: 'Git', version: '', scope: '' }] }] }));
  });
  await page.reload();
  await expect(page.locator('body')).toHaveAttribute('data-mode', 'advanced');
  const original = await readFile(FIXTURE_URL);
  await importFile(page, 'd6.json', original);
  await expect(notice(page)).toBeVisible();
  await expect(notice(page)).toContainText('67 applications');
  // The saved profile is offered, not ticked: the deployment keeps its own selection.
  await expect(page.getByTestId('notice')).not.toContainText('My tools');
  await adv(page, 'section-accounts');
  await expect(page.locator('input[name="accounts.personName"]')).toHaveValue('Joe');
  const out = await exportProfile(page);
  const savedSel = JSON.parse(original.toString()).applications.selection;
  expect(out.json.applications.selection.selectedProfiles).toEqual(savedSel.selectedProfiles);
  expect(out.json.applications.selection.removed).toEqual(savedSel.removed);
  expect(out.json.wifi.password).toBe('');
});
