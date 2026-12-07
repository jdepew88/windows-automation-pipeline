import { expect, test, type Page } from '@playwright/test';
import { readFile } from 'node:fs/promises';

/**
 * Schema 12 deployment experience: device type and touchscreen, the Windows Setup (OOBE) account
 * controls in Basic, the network connection question, the Office card, the reusable profile in the
 * ZIP and the profile import (passwords left out, older schemas with a migration report). Each
 * check reads the shared profile back through the other mode or through the generated ZIP.
 */

const PROFILE = 'Windows-Deployment-Builder.json';
const wiz = (page: Page) => page.getByTestId('wizard');
const step = (page: Page, id: string) => wiz(page).locator(`.wiz-step[data-step="${id}"] button`);
const quick = (page: Page) => page.locator('.mode-switch [data-mode="quick"]').click();
const advanced = (page: Page) => page.locator('.mode-switch [data-mode="advanced"]').click();
const checkbox = (page: Page, path: string) => page.locator(`input[type=checkbox][name="${path}"]`);
const radio = (page: Page, path: string, value: string) => page.locator(`input[type=radio][name="${path}"][value="${value}"]`);

/** Opens an Advanced section through the sidebar (through the navigation drawer on narrow screens). */
async function adv(page: Page, target: string) {
  const menu = page.locator('.menu-btn.in-bar');
  if ((await menu.isVisible()) && (await menu.getAttribute('aria-expanded')) !== 'true') await menu.click();
  await page.locator(`.sidebar a.nav-item[data-target="${target}"]`).click();
  await expect(page.locator(`#${target}`)).toBeVisible();
}

async function toReview(page: Page) {
  await wiz(page).locator('[data-wiz="go-review"]').click();
  await expect(wiz(page)).toHaveAttribute('data-step', 'review');
}

async function ackAll(page: Page) {
  for (const box of await wiz(page).locator('[data-ack]').all()) await box.check();
}

/** Generates the ZIP from Final Review and reads it back. */
async function download(page: Page) {
  const [dl] = await Promise.all([page.waitForEvent('download'), wiz(page).locator('[data-action="wiz-generate"]').click()]);
  const { readZip } = await import('../../src/engine/deployment/zip');
  const entries = readZip(new Uint8Array(await readFile((await dl.path())!)));
  const text = (path: string) => new TextDecoder().decode(entries.find((e) => e.path === path)!.data);
  return { entries, text, profile: text(PROFILE), manifest: JSON.parse(text('WindowsDeployment/deployment-manifest.json')) };
}

async function importProfile(page: Page, name: string, json: string) {
  await page.getByTestId('import-input').setInputFiles({ name, mimeType: 'application/json', buffer: Buffer.from(json) });
}

/** Back to the owner defaults (Advanced toolbar), then Quick Deployment step 1. */
async function reset(page: Page) {
  await advanced(page);
  page.once('dialog', (d) => d.accept());
  await page.locator('[data-action="reset"]').click();
  await quick(page);
  await step(page, 'identity').click();
  await expect(wiz(page).getByTestId('wiz-username')).toHaveValue('owner');
}

test.beforeEach(async ({ page }) => {
  await page.goto('/');
  await expect(wiz(page)).toBeVisible();
});

test('device type and touchscreen drive the recommendations and the suggested name; a typed name is kept', async ({ page }) => {
  const rec = wiz(page).getByTestId('wiz-device-recommendations');
  const name = wiz(page).getByTestId('wiz-computername');
  await wiz(page).getByTestId('wiz-username').fill('Joe');
  // Owner defaults: a desktop without a touchscreen, no device profile.
  await expect(wiz(page).getByTestId('wiz-device-desktop')).toBeChecked();
  await expect(wiz(page).getByTestId('wiz-touch-no')).toBeChecked();
  await expect(name).toHaveValue('Joe-Desktop');
  await expect(rec).toContainText('No device-specific applications');

  // A tablet / 2-in-1 has a touchscreen: choosing it ticks Yes; another device type leaves the answer.
  await wiz(page).getByTestId('wiz-device-tablet').check();
  await expect(wiz(page).getByTestId('wiz-touch-yes')).toBeChecked();
  await wiz(page).getByTestId('wiz-touch-no').check();

  await wiz(page).getByTestId('wiz-device-laptop').check();
  await expect(wiz(page).getByTestId('wiz-touch-no')).toBeChecked();
  await expect(name).toHaveValue('Joe-Laptop');
  await expect(rec).toContainText('Recommended for this device: Laptop');
  await expect(wiz(page).getByTestId('wiz-location-toggle')).toBeVisible();
  await wiz(page).getByTestId('wiz-touch-yes').check();
  await expect(rec).toContainText('Laptop and Touchscreen / 2-in-1');

  await wiz(page).getByTestId('wiz-device-tablet').check();
  await expect(name).toHaveValue('Joe-Tablet');
  await expect(rec).not.toContainText('Laptop');
  await expect(rec).toContainText('Touchscreen / 2-in-1');
  await expect(wiz(page).getByTestId('wiz-location-toggle')).toHaveCount(0);

  // The 15-character NetBIOS limit shortens the name part, never the device suffix.
  await wiz(page).getByTestId('wiz-username').fill('Alexandria');
  await expect(name).toHaveValue('Alexandr-Tablet');

  // A name typed by hand is kept when the device changes; "Use the default name" returns to the suggestion.
  await name.fill('SHOP-PC1');
  await wiz(page).getByTestId('wiz-device-desktop').check();
  await expect(name).toHaveValue('SHOP-PC1');
  await wiz(page).locator('[data-action="wiz-computer-default"]').click();
  await expect(name).toHaveValue('Alexand-Desktop');

  // Customer type: Laptop and Touchscreen are no longer cards; the device answers tick them.
  await wiz(page).getByTestId('wiz-touch-yes').check();
  await wiz(page).locator('[data-wiz="top-next"]').click();
  await expect(wiz(page)).toHaveAttribute('data-step', 'type');
  await expect(wiz(page).locator('[data-type="laptop"], [data-type="touch"]')).toHaveCount(0);
  await expect(wiz(page).getByTestId('wiz-location')).toContainText('Touchscreen / 2-in-1');

  // The same answers in Advanced › Account & computer name (Device card).
  await advanced(page);
  await adv(page, 'section-accounts');
  await expect(page.locator('#section-accounts')).toContainText('Device');
  await expect(radio(page, 'accounts.deviceType', 'desktop')).toBeChecked();
  await expect(radio(page, 'accounts.touchscreen', 'yes')).toBeChecked();
  await radio(page, 'accounts.deviceType', 'laptop').check();
  await quick(page);
  await step(page, 'identity').click();
  await expect(wiz(page).getByTestId('wiz-device-laptop')).toBeChecked();
  await expect(name).toHaveValue('Alexandr-Laptop');
});

test('OOBE account controls are in Basic and stay synchronised with Advanced in both directions', async ({ page }) => {
  // Owner defaults, visible in Quick step 1.
  await expect(wiz(page).getByTestId('wiz-local-account')).toBeChecked();
  await expect(wiz(page).getByTestId('wiz-msa-bypass')).toBeChecked();
  await expect(wiz(page).getByTestId('wiz-network-bypass')).toBeChecked();
  await expect(wiz(page).getByTestId('wiz-autologon')).toHaveValue('deploymentOnly');
  await expect(wiz(page).getByTestId('wiz-multi-computer')).not.toBeChecked();

  // Quick → Advanced (Basic view).
  await wiz(page).getByTestId('wiz-network-bypass').uncheck();
  await wiz(page).getByTestId('wiz-autologon').selectOption('firstLogonOnly');
  await advanced(page);
  await page.getByRole('button', { name: 'Basic', exact: true }).click();
  await adv(page, 'section-setup');
  await expect(page.locator('#section-setup')).toContainText('Out-of-box experience (OOBE)');
  await expect(checkbox(page, 'setup.bypassNetworkCheck')).toBeVisible();
  await expect(checkbox(page, 'setup.bypassNetworkCheck')).not.toBeChecked();
  await adv(page, 'section-accounts');
  await expect(radio(page, 'accounts.autoLogon', 'firstLogonOnly')).toBeChecked();
  await expect(checkbox(page, 'accounts.hideOnlineAccountScreens')).toBeVisible();
  await expect(checkbox(page, 'accounts.hideOnlineAccountScreens')).toBeChecked();

  // Advanced → Quick.
  await checkbox(page, 'accounts.hideOnlineAccountScreens').uncheck();
  await radio(page, 'accounts.autoLogon', 'none').check();
  await adv(page, 'section-setup');
  await checkbox(page, 'setup.bypassNetworkCheck').check();
  await quick(page);
  await expect(wiz(page).getByTestId('wiz-msa-bypass')).not.toBeChecked();
  await expect(wiz(page).getByTestId('wiz-network-bypass')).toBeChecked();
  await expect(wiz(page).getByTestId('wiz-autologon')).toHaveValue('none');

  // Without the answer-file account the Microsoft account bypass does not apply and automatic sign-in is not offered.
  await wiz(page).getByTestId('wiz-local-account').uncheck();
  await expect(wiz(page).getByTestId('wiz-msa-bypass')).toBeDisabled();
  await expect(wiz(page).getByTestId('wiz-autologon')).toHaveCount(0);
  await advanced(page);
  await adv(page, 'section-accounts');
  await expect(radio(page, 'accounts.accountMode', 'interactiveMicrosoft')).toBeChecked();
});

test('connection: Ethernet, Wi-Fi or offline; the missing-network warning in step 1, the review and before download', async ({ page }) => {
  const warning = wiz(page).getByTestId('wiz-no-network');
  const form = wiz(page).getByTestId('wiz-wifi-form');
  await wiz(page).getByTestId('wiz-username').fill('Alex');
  // Default: nothing chosen, so the deployment has no network.
  await expect(warning).toBeVisible();
  await expect(warning).toContainText('No internet connection configured');
  await expect(form).toBeHidden();
  await toReview(page);
  const review = wiz(page).getByTestId('final-review');
  await expect(review.getByTestId('review-connectivity')).toHaveAttribute('data-readiness', 'offline');
  await expect(review.getByTestId('review-no-network')).toBeVisible();
  await expect(review.getByTestId('generate-no-network')).toBeVisible();
  await expect(review.locator('[data-consideration="no-network"]')).toHaveCount(1);
  await expect(review.locator('[data-ack="review"]')).toHaveCount(1);

  // Ethernet: no warning, no acknowledgement.
  await step(page, 'identity').click();
  await wiz(page).getByTestId('wiz-connection-ethernet').check();
  await expect(warning).toBeHidden();
  await expect(form).toBeHidden();
  await toReview(page);
  await expect(review.getByTestId('review-connectivity')).toHaveAttribute('data-readiness', 'ethernet');
  await expect(review.getByTestId('review-connectivity')).toContainText('Ethernet expected');
  await expect(review.getByTestId('review-no-network')).toHaveCount(0);
  await expect(review.getByTestId('generate-no-network')).toHaveCount(0);
  await expect(review.locator('[data-consideration="no-network"]')).toHaveCount(0);

  // Wi-Fi: the form appears in step 1; the review says Wi-Fi configured.
  await step(page, 'identity').click();
  await wiz(page).getByTestId('wiz-connection-wifi').check();
  await expect(form).toBeVisible();
  await expect(warning).toBeHidden();
  await wiz(page).getByTestId('wiz-ssid').fill('Workshop');
  await wiz(page).getByTestId('wiz-wifi-password').fill('wifi-pass-123');
  await wiz(page).getByTestId('wiz-wifi-password-confirm').fill('wifi-pass-123');
  await toReview(page);
  await expect(review.getByTestId('review-connectivity')).toHaveAttribute('data-readiness', 'wifi');
  await expect(review.getByTestId('review-network')).toContainText('Workshop');
  await expect(review.getByTestId('generate-no-network')).toHaveCount(0);

  // Offline on purpose: the warning comes back everywhere, and the download waits for the acknowledgement.
  await step(page, 'identity').click();
  await wiz(page).getByTestId('wiz-connection-offline').check();
  await expect(form).toBeHidden();
  await expect(warning).toBeVisible();
  await toReview(page);
  await expect(review.getByTestId('review-connectivity')).toHaveAttribute('data-readiness', 'offline');
  await expect(review.getByTestId('review-no-network')).toBeVisible();
  await expect(review.getByTestId('generate-no-network')).toBeVisible();
  await expect(review.locator('[data-action="wiz-generate"]')).toBeDisabled();
  await review.locator('[data-ack="review"]').check();
  await expect(review.locator('[data-action="wiz-generate"]')).toBeEnabled();
  const zip = await download(page);
  // Offline: no Wi-Fi profile in the package although an SSID was typed earlier.
  expect(zip.text('autounattend.xml')).not.toMatch(/<File path="[^"]*(Wifi\.xml|Add-WifiProfile\.ps1)"/);
  expect(JSON.parse(zip.profile).wifi.connection).toBe('offline');
});

test('Office card in Quick and the Advanced Office page edit the same single product', async ({ page }) => {
  await wiz(page).getByTestId('wiz-username').fill('Alex');
  await wiz(page).locator('[data-wiz="go-apps"]').click();
  await expect(wiz(page)).toHaveAttribute('data-step', 'apps');
  await expect(wiz(page).getByTestId('wizard-count')).toHaveText('Step 3 of 4 · 1 remaining');
  // The Office card comes first in the step.
  await expect(wiz(page).locator('.wiz-panel[data-step="apps"] > :first-child')).toHaveAttribute('data-testid', 'wiz-office');
  await expect(wiz(page).getByTestId('wiz-office-install')).not.toBeChecked();
  await expect(wiz(page).getByTestId('wiz-office-product')).toHaveCount(0);
  await wiz(page).getByTestId('wiz-office-install').check();
  await expect(wiz(page).getByTestId('wiz-office-product')).toHaveValue('ltsc2024ProPlus');
  await wiz(page).getByTestId('wiz-office-product').selectOption('ltsc2024Standard');

  // Advanced: its own page directly before Applications, and no Office field on the Applications page.
  await advanced(page);
  const nav = await page.locator('.sidebar a.nav-item').evaluateAll((els) => els.map((e) => e.getAttribute('data-target')));
  expect(nav.indexOf('section-office')).toBeGreaterThanOrEqual(0);
  expect(nav.indexOf('section-applications')).toBe(nav.indexOf('section-office') + 1);
  await adv(page, 'section-applications');
  await expect(page.locator('#section-applications [data-path="office.product"]')).toHaveCount(0);
  await expect(page.locator('#section-applications [data-path^="activation."]')).toHaveCount(0);
  await adv(page, 'section-office');
  await expect(page.locator('#section-office')).toContainText('Microsoft Office Deployment');
  await expect(radio(page, 'office.product', 'ltsc2024Standard')).toBeChecked();
  await expect(page.locator('#section-office input[type=radio][name="office.product"]:checked')).toHaveCount(1);
  await radio(page, 'office.product', 'ltsc2024ProPlus').check();

  await quick(page);
  await expect(wiz(page)).toHaveAttribute('data-step', 'apps');
  await expect(wiz(page).getByTestId('wiz-office-install')).toBeChecked();
  await expect(wiz(page).getByTestId('wiz-office-product')).toHaveValue('ltsc2024ProPlus');
  await toReview(page);
  await expect(wiz(page).getByTestId('review-apps')).toContainText('Office LTSC Professional Plus 2024');
  await ackAll(page);
  const zip = await download(page);
  expect(zip.manifest.office).toMatchObject({ productId: 'ProPlus2024Volume' });
  expect(zip.entries.map((e) => e.path).filter((p) => /\/office\/config.*\.xml$/.test(p))).toEqual(['WindowsDeployment/scripts/office/config_ProPlus.xml']);

  // Unticking in Quick removes it in Advanced too.
  await wiz(page).locator('.wiz-step[data-step="apps"] button').click();
  await wiz(page).getByTestId('wiz-office-install').uncheck();
  await advanced(page);
  await adv(page, 'section-office');
  await expect(radio(page, 'office.product', 'none')).toBeChecked();
});

test('the ZIP has exactly three root items; re-importing its profile restores the same settings', async ({ page }) => {
  await wiz(page).getByTestId('wiz-username').fill('Morgan');
  await wiz(page).getByTestId('wiz-device-laptop').check();
  await wiz(page).getByTestId('wiz-touch-yes').check();
  await wiz(page).getByTestId('wiz-connection-ethernet').check();
  await wiz(page).getByTestId('wiz-network-bypass').uncheck();
  await wiz(page).locator('[data-wiz="top-next"]').click();
  await wiz(page).locator('[data-type="gaming"] input').check();
  await wiz(page).locator('[data-wiz="top-next"]').click();
  await wiz(page).getByTestId('wiz-office-install').check();
  await toReview(page);
  const contents = wiz(page).getByTestId('review-zip-contents');
  for (const item of ['autounattend.xml', 'WindowsDeployment\\', PROFILE]) await expect(contents).toContainText(item);
  await expect(wiz(page).getByTestId('deployment-instructions')).toContainText(PROFILE);
  // The same five USB steps and official link as the Deployment package page.
  await expect(wiz(page).getByTestId('deployment-instructions').locator('h3')).toHaveText('Prepare Your Windows Installation USB');
  await expect(wiz(page).getByTestId('deployment-instructions').getByTestId('usb-steps').locator('> li')).toHaveCount(5);
  await expect(wiz(page).getByTestId('media-creation-tool-link')).toHaveAttribute('href', 'https://www.microsoft.com/software-download/windows11');
  await expect(wiz(page).getByTestId('deployment-checklist').locator('li')).not.toHaveCount(0);
  await ackAll(page);
  const first = await download(page);
  const roots = [...new Set(first.entries.map((e) => e.path.split('/')[0]))].sort();
  expect(roots).toEqual([PROFILE, 'WindowsDeployment', 'autounattend.xml'].sort());
  const saved = JSON.parse(first.profile);
  expect(saved.accounts).toMatchObject({ personName: 'Morgan', deviceType: 'laptop', touchscreen: 'yes' });
  expect(saved.wifi.connection).toBe('ethernet');

  // Back to the owner defaults, then import the profile from the ZIP with the Quick import banner.
  await reset(page);
  await expect(wiz(page).getByTestId('wiz-device-desktop')).toBeChecked();
  await expect(wiz(page).getByTestId('wiz-import-banner')).toBeVisible();
  const [chooser] = await Promise.all([page.waitForEvent('filechooser'), wiz(page).locator('[data-wiz="import-profile"]').click()]);
  await chooser.setFiles({ name: PROFILE, mimeType: 'application/json', buffer: Buffer.from(first.profile) });
  await expect(page.getByTestId('notice')).toContainText(`Imported ${PROFILE}`);
  await expect(wiz(page).getByTestId('wiz-username')).toHaveValue('Morgan');
  await expect(wiz(page).getByTestId('wiz-computername')).toHaveValue('Morgan-Laptop');
  await expect(wiz(page).getByTestId('wiz-device-laptop')).toBeChecked();
  await expect(wiz(page).getByTestId('wiz-touch-yes')).toBeChecked();
  await expect(wiz(page).getByTestId('wiz-connection-ethernet')).toBeChecked();
  await expect(wiz(page).getByTestId('wiz-network-bypass')).not.toBeChecked();
  await wiz(page).locator('.wiz-step[data-step="type"] button').click();
  await expect(wiz(page).locator('[data-type="gaming"] input')).toBeChecked();
  await toReview(page);
  await ackAll(page);
  const second = await download(page);
  // The regenerated package holds the same profile and the same answer file.
  expect(JSON.parse(second.profile)).toEqual(saved);
  expect(second.text('autounattend.xml')).toBe(first.text('autounattend.xml'));
});

test('an account password left out of the profile is asked for after the import and blocks generation until entered', async ({ page }) => {
  await wiz(page).getByTestId('wiz-username').fill('Casey');
  await wiz(page).getByTestId('wiz-account-password').fill('Acc0unt-Secret!');
  await wiz(page).getByTestId('wiz-connection-ethernet').check();
  await toReview(page);
  await ackAll(page);
  const zip = await download(page);
  expect(zip.profile).not.toContain('Acc0unt-Secret!');
  expect(JSON.parse(zip.profile).redactedSecrets).toEqual(['accounts.password']);

  await reset(page);
  await importProfile(page, PROFILE, zip.profile);
  await expect(page.getByTestId('notice')).toContainText(`Imported ${PROFILE}`);
  await expect(page.getByTestId('notice')).toContainText('saved without its account password');
  await expect(wiz(page).getByTestId('wiz-username')).toHaveValue('Casey');
  await expect(wiz(page).getByTestId('wiz-account-password')).toHaveValue('');
  await expect(wiz(page).getByTestId('wiz-account-password-issues')).toContainText('saved without its account password');
  await expect(wiz(page).locator('.wiz-step[data-step="identity"]')).toHaveAttribute('data-status', 'attention');
  // Generation is blocked: Final Review cannot be reached and the bottom Generate button is off.
  await wiz(page).locator('[data-wiz="go-review"]').click();
  await expect(wiz(page)).toHaveAttribute('data-step', 'identity');
  await expect(wiz(page).getByTestId('wizard-blocked')).toBeVisible();
  await wiz(page).getByTestId('wiz-account-password').fill('Acc0unt-Secret!');
  await expect(wiz(page).getByTestId('wiz-account-password-issues')).not.toContainText('saved without its account password');
  await toReview(page);
  await ackAll(page);
  await expect(wiz(page).locator('[data-action="wiz-generate"]')).toBeEnabled();
  const again = await download(page);
  expect(again.text('autounattend.xml')).toContain('<Username>Casey</Username>');
});

// 2026-12-06: a valid older profile is applied at once (the confirmation used to wait in Advanced only,
// so in Quick Deployment nothing happened); the report names what was added, and "Undo import" goes back.
test('an older-schema profile is applied at once with a migration report; "Undo import" restores the previous configuration', async ({ page }) => {
  // A schema 11 profile: no device type, touchscreen or connection yet.
  const old = JSON.parse(await readFile(new URL('../../profiles/owner-default.json', import.meta.url), 'utf8'));
  old.schemaVersion = 11;
  old.accounts.personName = 'Legacy';
  delete old.accounts.deviceType;
  delete old.accounts.touchscreen;
  delete old.wifi.connection;
  const json = JSON.stringify(old);
  await advanced(page);
  await expect(page.getByTestId('advanced-import-banner')).toBeVisible();
  const notice = page.getByTestId('notice');
  const actions = page.getByTestId('notice-actions');

  await adv(page, 'section-accounts');
  await importProfile(page, 'older.json', json);
  await expect(notice).toContainText('Imported older.json: Legacy-Computer');
  await expect(notice).toContainText('saved by an earlier version (profile schema 11');
  await expect(actions.getByRole('button')).toHaveText(['Review & download', 'Undo import']);
  await expect(page.locator('input[name="accounts.personName"]')).toHaveValue('Legacy');
  await actions.getByRole('button', { name: 'Undo import' }).click();
  await expect(notice).toContainText('Import undone');
  await expect(page.locator('input[name="accounts.personName"]')).toHaveValue('owner');

  await importProfile(page, 'older.json', json);
  await expect(notice).toContainText('Imported older.json');
  await expect(page.locator('input[name="accounts.personName"]')).toHaveValue('Legacy');
  // The fields the older version did not have are added, not guessed: device "Not specified", no connection.
  await expect(radio(page, 'accounts.deviceType', 'unspecified')).toBeChecked();
  await quick(page);
  await expect(wiz(page).getByTestId('wiz-username')).toHaveValue('Legacy');
  await expect(wiz(page).getByTestId('wiz-computername')).toHaveValue('Legacy-Computer');
  await expect(wiz(page).getByTestId('wiz-no-network')).toBeVisible();
});

test('schema 13: display scaling and recent activity in the review; the Advanced setting changes the review and the package', async ({ page }) => {
  await wiz(page).getByTestId('wiz-username').fill('Alex');
  await toReview(page);
  const pers = wiz(page).getByTestId('final-review').getByTestId('review-personalization');
  await expect(pers).toContainText('Display scaling');
  await expect(pers).toContainText('125% for every display, after the graphics drivers'); // schema 16: the owner's fixed 125 %
  await expect(pers).toContainText('Recent activity');
  await expect(pers).toContainText('Off everywhere:'); // schema 14: recent activity off everywhere
  // Advanced: Hardware & Drivers › Display scaling, the fixed rule.
  await advanced(page);
  await adv(page, 'section-drivers');
  await expect(checkbox(page, 'display.optimizeScaling')).toBeChecked();
  // The rule is an expert setting: shown in the Advanced settings view.
  await page.locator('button[data-view="advanced"]').click();
  await radio(page, 'display.rule', 'fixed').check();
  await page.locator('input[name="display.fixedPercent"]').fill('150');
  await quick(page);
  await step(page, 'identity').click();
  await toReview(page);
  await expect(wiz(page).getByTestId('review-personalization')).toContainText('150% for every display');
  await ackAll(page);
  const { manifest, entries } = await download(page);
  expect(manifest.display).toMatchObject({ rule: 'fixed', fixedPercent: 150 });
  expect(entries.some((e) => e.path === 'WindowsDeployment/scripts/common/DisplayScaling.ps1')).toBe(true);
  // Off: no script in the package.
  await advanced(page);
  await adv(page, 'section-drivers');
  await checkbox(page, 'display.optimizeScaling').uncheck();
  await quick(page);
  await step(page, 'identity').click();
  await toReview(page);
  await expect(wiz(page).getByTestId('review-personalization')).toContainText('Off: Windows chooses the scaling');
  await ackAll(page);
  const off = await download(page);
  expect(off.manifest.display).toBeUndefined();
  expect(off.entries.some((e) => e.path.endsWith('DisplayScaling.ps1'))).toBe(false);
});
