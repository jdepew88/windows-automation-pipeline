import { describe, expect, it } from 'vitest';
import { ownerDefaults, importProfile } from '../../src/engine/profiles';
import type { Profile } from '../../src/engine/schema/profile';
import { buildDeploymentPackage, buildManifest, PROFILE_FILE_NAME, PACKAGE_DIR } from '../../src/engine/deployment';
import { readZip } from '../../src/engine/deployment/zip';
import { CATALOG } from '../../src/engine/applications/catalog';
import { installable, resolveSelection } from '../../src/engine/applications/selection';
import { generateOk } from './helpers';

/**
 * The package a technician builds before a fresh installation: about 133 applications, Office,
 * and Windows Update with optional updates, preview updates and drivers. Built exactly as the
 * website builds the ZIP, then read back from the ZIP.
 */
// eslint-disable-next-line @typescript-eslint/no-explicit-any
type Loose = Record<string, any>;

// Security products are left out: two real-time antivirus products are refused by design.
const automatic = CATALOG.filter((e) => e.packageIdentifier && e.source !== 'none' && e.interaction !== 'required' && !e.manual && e.category !== 'security');

/** Core Essentials plus catalog applications, up to 133 automatic installations. */
function freshInstallProfile(): Profile {
  const p = ownerDefaults();
  p.accounts.personName = 'Alex';
  p.applications.selection.selectedProfiles = ['core'];
  const ref = (e: (typeof CATALOG)[number]) => ({ packageIdentifier: e.packageIdentifier!, source: e.source, displayName: e.displayName, version: '', scope: '' as const });
  for (const e of automatic) {
    if (installable(resolveSelection(p.applications.selection)).length >= 133) break;
    if (installable(resolveSelection(p.applications.selection)).some((x) => x.ref.packageIdentifier.toLowerCase() === e.packageIdentifier!.toLowerCase())) continue;
    p.applications.selection.added.push(ref(e));
  }
  p.applications.maxRuntimeHours = 8;
  p.office.product = 'ltsc2024ProPlus';
  Object.assign(p.windowsUpdate, { enabled: true, drivers: 'include', optionalUpdates: 'install', previewUpdates: true, microsoftUpdate: true, featureUpdates: 'skip' });
  p.wifi.connection = 'ethernet';
  return p;
}

const text = (e: { data: Uint8Array }) => new TextDecoder().decode(e.data);

describe('package check before a fresh installation (133 applications, Office, optional and preview updates)', () => {
  const p = freshInstallProfile();
  const generated = generateOk(p);
  const pkg = buildDeploymentPackage(p, generated);
  const entries = readZip(pkg.zip);
  const find = (suffix: string) => entries.find((e) => e.path.toLowerCase().endsWith(suffix.toLowerCase()));

  it('the ZIP holds autounattend.xml, the WindowsDeployment folder and the reusable profile', () => {
    const tops = [...new Set(entries.map((e) => (e.path.includes('/') ? `${e.path.split('/')[0]}/` : e.path)))].sort();
    expect(tops).toEqual([PROFILE_FILE_NAME, `${PACKAGE_DIR}/`, 'autounattend.xml'].sort());
  });

  it('the current application engine with download-first and active-work runtime accounting', () => {
    const engine = text(find('ApplicationEngine.ps1')!);
    expect(engine).toContain("$script:EngineVersion = '1.12.0'");
    expect(engine).toMatch(/function Copy-WdaToWinGetStage/);
    expect(engine).toMatch(/function Test-WdaDeadline/);
    expect(engine).not.toMatch(/function Invoke-WdaLocalInstaller/);
    const cfg = JSON.parse(text(find('applications-config.json')!)) as Loose;
    expect(cfg.engineVersion).toBe('1.12.0');
    expect(cfg.downloadFirst).toMatchObject({ enabled: true, prefetchDuringUpdates: true, installFromCache: true });
    expect(cfg.maxRuntimeHours).toBe(8);
  });

  it('every selected application is preserved; manual-only ones are follow-ups, never in the WinGet queue', () => {
    const cfg = JSON.parse(text(find('applications-config.json')!)) as Loose;
    const queue = installable(resolveSelection(p.applications.selection));
    expect(queue.length).toBe(133);
    expect(cfg.packages.length).toBe(133);
    expect(Array.isArray(cfg.manual)).toBe(true);
    const manualIds = new Set(CATALOG.filter((e) => e.manual).map((e) => e.displayName));
    expect(cfg.packages.filter((x: Loose) => manualIds.has(x.displayName))).toEqual([]);
  });

  it('Windows Update keeps optional, preview, driver and Microsoft Update updates; feature updates stay excluded', () => {
    const wu = JSON.parse(text(entries.find((e) => /windows-update\/config\.json$/i.test(e.path)) ?? find('Updates/config.json')!)) as Loose;
    expect(wu).toMatchObject({ optionalUpdates: 'install', previewUpdates: true, drivers: 'include', microsoftUpdate: true, featureUpdates: 'skip' });
    expect(text(find('WindowsUpdateEngine.ps1')!)).toContain("$script:EngineVersion = '2.5.0'");
  });

  it('the Office selection is preserved', () => {
    const office = entries.find((e) => /office.*config.*\.json$/i.test(e.path));
    expect(office, entries.map((e) => e.path).filter((x) => /office/i.test(x)).join(', ')).toBeDefined();
    expect(text(office!)).toMatch(/ltsc2024ProPlus|ProPlus2024Volume/);
  });

  it('every launcher and script path the manifest names exists in the package', () => {
    const manifest = buildManifest(p).manifest as Loose;
    const launchers: string[] = (manifest.stages as Loose[]).filter((s) => s.enabled && s.launcher).map((s) => s.launcher as string);
    expect(launchers.length).toBeGreaterThan(3);
    for (const l of launchers) expect(entries.some((e) => e.path === `${PACKAGE_DIR}/${l}`), l).toBe(true);
  });

  it('the saved profile imports and regenerates without losing selections', () => {
    const back = importProfile(text(entries.find((e) => e.path === PROFILE_FILE_NAME)!));
    expect(back.errors).toEqual([]);
    expect(back.profile).toEqual(p);
    expect(back.profile!.applications.selection.added.length).toBe(p.applications.selection.added.length);
    expect(back.profile!.applications.selection.selectedProfiles).toEqual(['core']);
    expect(generateOk(back.profile!).xml).toBe(generated.xml);
  });

  it('the catalog never offers a manual-only application as an unattended installation', () => {
    for (const e of CATALOG.filter((x) => x.manual || x.installerType === 'manual')) {
      expect(e.interaction, e.displayName).toBe('required');
      const sel = { ...ownerDefaults().applications.selection, selectedProfiles: [], added: [{ packageIdentifier: e.packageIdentifier ?? e.id, source: e.source === 'none' ? 'winget' : e.source, displayName: e.displayName, version: '', scope: '' as const }] };
      expect(installable(resolveSelection(sel)).map((x) => x.displayName), e.displayName).toEqual([]);
    }
  });
});
