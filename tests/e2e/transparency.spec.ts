import { expect, test, type Page } from '@playwright/test';

/**
 * Application engine 1.9.0: Review Install (before the package is generated) and the signed engine
 * card with links that never change. The deployment-side views (progress window, monitor, report)
 * are covered by the PowerShell suites.
 */

const wiz = (page: Page) => page.getByTestId('wizard');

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

test('Advanced: Review Install lists each application once with its exact WinGet identity; nothing claims the installer was checked', async ({ page }) => {
  await page.addInitScript(() => {
    if (!sessionStorage.getItem('e2e-init')) {
      localStorage.setItem('wdb.mode', 'advanced');
      sessionStorage.setItem('e2e-init', '1');
    }
  });
  await page.goto('/');
  await go(page, 'usb-prep');
  const card = page.getByTestId('review-install');
  await expect(card.locator('h3')).toHaveText('Review Install');
  const items = page.getByTestId('review-install-list').locator('> li');
  // The owner default: Core Essentials (8 applications).
  await expect(items).toHaveCount(8);
  await expect(card).toContainText('8 applications will be installed');
  const chrome = items.filter({ hasText: 'Google Chrome' });
  await chrome.locator('summary').click();
  await expect(chrome).toContainText('Google.Chrome');
  await expect(chrome).toContainText('WinGet community repository (winget-pkgs)');
  await expect(chrome).toContainText('This website has not downloaded or checked the installer');
  await expect(chrome).toContainText("WinGet's own record of the package");
  await expect(page.getByTestId('review-install-legend')).toContainText('Known only on the target computer');
  await expect(page.getByTestId('review-install-legend')).toContainText('Confirmed during the deployment');
  // The signed engine: immutable links (a tag and a commit), the key fingerprint.
  const eng = page.getByTestId('engine-release');
  await expect(page.getByTestId('engine-key-fingerprint')).toHaveText('SHA256:RafFVR+a722RY6AO6Y/Wc21KZ92/c/67AcusQIitkYs');
  await expect(eng.getByRole('link', { name: /^commit [0-9a-f]{12}$/ })).toHaveAttribute('href', /\/tree\/[0-9a-f]{40}\/src\/engine\/applications\/scripts$/);
  await expect(eng.getByRole('link', { name: 'app-engine-1.12.0' })).toHaveAttribute('href', 'https://github.com/jdepew88/windows-automation-pipeline/releases/tag/app-engine-1.12.0');
  await expect(eng.getByRole('link', { name: 'public key at the release tag' })).toHaveAttribute('href', /\/blob\/app-engine-1\.12\.0\/release-signing\/allowed_signers$/);
  for (const a of await eng.locator('a').all()) expect(await a.getAttribute('href')).not.toMatch(/\/(main|master)\//);
  // No horizontal scrolling with an application expanded.
  const overflow = await page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);
  expect(overflow).toBeLessThanOrEqual(1);
});

test('Quick Deployment: the Final Review has Review Install, and it follows the selected customer type', async ({ page }) => {
  await page.goto('/');
  await wiz(page).locator('[data-wiz="go-review"]').click();
  await expect(wiz(page)).toHaveAttribute('data-step', 'review');
  const card = wiz(page).getByTestId('wiz-review-install');
  await expect(card).toBeVisible();
  const before = await card.getByTestId('review-install-list').locator('> li').count();
  await wiz(page).locator('.wiz-step[data-step="type"] button').click();
  await wiz(page).locator('[data-type="everyday"] input').check();
  await wiz(page).locator('[data-wiz="go-review"]').click();
  await expect(card.getByTestId('review-install-list').locator('> li')).toHaveCount(before + 8); // revision 5: Everyday / Home adds Free Download Manager
  await expect(card).toContainText('SoftDeluxe.FreeDownloadManager');
  await expect(card).toContainText('CodeSector.TeraCopy');
  await expect(card).toContainText('CPUID.HWMonitor');
});
