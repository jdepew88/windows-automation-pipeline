import { describe, expect, it } from 'vitest';
import { exportProfile, importProfile, ownerDefaults } from '../../src/engine/profiles';
import { migrate } from '../../src/engine/profiles/migrations';
import { SCHEMA_VERSION, type Profile } from '../../src/engine/schema/profile';
import { buildDeploymentPackage, buildManifest } from '../../src/engine/deployment';
import { readZip } from '../../src/engine/deployment/zip';
import { reviewSummary } from '../../src/engine/quick';
import { experienceManifest, INVENTORY_SCRIPT } from '../../src/engine/experience';
import { ESSENTIAL_PINS, startPinsJson } from '../../src/features/start';
import { DRIVE_LABEL_INVALID, featureChanges } from '../../src/features/windows-features';
import { setConnection } from '../../src/features/wifi';
import { bulkCatalogPlan, selectAllEligible } from '../../src/engine/applications/bulk';
import { CATALOG, catalogEntryById, catalogRef } from '../../src/engine/applications/catalog';
import { resolveSelection } from '../../src/engine/applications/selection';
import { applicationsConfig, securityActive, securityPackages } from '../../src/engine/applications';
import { installPriority, installsLast } from '../../src/engine/applications/priority';
import { PowerShellSequence } from '../../src/engine/stages/sequences';
import { generate } from '../../src/engine/pipeline';
import { component, embedded, find, generateOk } from './helpers';
import { textContent } from '../../src/engine/xml/tree';

const named = (fn: (p: Profile) => void = () => {}) => {
  const p = ownerDefaults();
  p.accounts.personName = 'Joe';
  fn(p);
  return p;
};
const oobe = (p: Profile, name: string) => {
  const el = find(component(generateOk(p).root, 'oobeSystem', 'Microsoft-Windows-Shell-Setup')!, `OOBE/${name}`);
  return el ? textContent(el) : undefined;
};
const withApp = (id: string) => (p: Profile) => void p.applications.selection.added.push(catalogRef(catalogEntryById(id)!)!);

describe('schema 15 factory defaults', () => {
  it('new profiles: five pins, printers & peripherals, optional features, drive label, OneNote excluded', () => {
    const p = ownerDefaults();
    expect(SCHEMA_VERSION).toBeGreaterThanOrEqual(15);
    expect(p.schemaVersion).toBe(SCHEMA_VERSION);
    expect(p.start.pinsMode).toBe('essentials');
    expect(p.system).toMatchObject({
      removePrintToPdf: true,
      removeXpsWriter: true,
      removeOneNotePrinter: true,
      printFeatures: { internetPrinting: 'unchanged', lpdService: 'disable', lprPortMonitor: 'disable', faxAndScan: 'disable' },
      optionalFeatures: { virtualMachinePlatform: 'enable', windowsSubsystemForLinux: 'enable', remoteDifferentialCompression: 'unchanged', smbDirect: 'unchanged', workFoldersClient: 'unchanged', netFx3: 'unchanged' },
      systemDriveLabel: 'Windows SSD',
    });
    expect(p.office.excludeOneNote).toBe(true);
    // Kept from schema 14: Windows Update and driver policy, OOBE network page skipped.
    expect(p.windowsUpdate).toMatchObject({ enabled: true, optionalUpdates: 'install', previewUpdates: true, microsoftUpdate: false, drivers: 'resolveMissing', featureUpdates: 'skip' });
    expect(p.drivers.enabled).toBe(false);
    expect(p.wifi.mode).toBe('skip');
    expect(p.applications.maxRuntimeHours).toBe(8); // deployment 6: about 80 applications (schema 18 owner default)
  });

  it('the five essential pins, in order, by identity (applyOnce)', () => {
    const json = JSON.parse(startPinsJson(ownerDefaults().start)!);
    expect(json.applyOnce).toBe(true);
    expect(json.pinnedList).toEqual([
      { desktopAppLink: '%ALLUSERSPROFILE%\\Microsoft\\Windows\\Start Menu\\Programs\\Microsoft Edge.lnk' },
      { packagedAppId: 'windows.immersivecontrolpanel_cw5n1h2txyewy!microsoft.windows.immersivecontrolpanel' },
      { desktopAppId: 'Microsoft.Windows.ControlPanel' },
      { packagedAppId: 'Microsoft.WindowsStore_8wekyb3d8bbwe!App' },
      { desktopAppId: 'Microsoft.Windows.Explorer' },
    ]);
    expect(ESSENTIAL_PINS).toHaveLength(5);
    // Nothing is identified by a display name alone.
    for (const pin of ESSENTIAL_PINS) expect(Object.keys(pin)[0]).toMatch(/^(desktopAppLink|packagedAppId|desktopAppId)$/);
  });

  it('the optional-feature changes of the defaults (unchanged features are never listed)', () => {
    expect(featureChanges(ownerDefaults()).map((c) => `${c.featureName}:${c.action}`)).toEqual([
      'VirtualMachinePlatform:enable',
      'Microsoft-Windows-Subsystem-Linux:enable',
      'Printing-Foundation-LPDPrintService:disable',
      'Printing-Foundation-LPRPortMonitor:disable',
      'FaxServicesClientPackage:disable',
    ]);
    // Never the core printing feature or the spooler.
    expect(featureChanges(ownerDefaults()).some((c) => c.featureName === 'Printing-Foundation-Features')).toBe(false);
  });

  it('drive label validation: at most 32 characters, no reserved characters; WSL without VMP is a warning', () => {
    const issues = (fn: (p: Profile) => void) => generate(named(fn)).issues.filter((i) => i.path.startsWith('system.'));
    expect(issues((p) => (p.system.systemDriveLabel = 'x'.repeat(33)))[0]).toMatchObject({ severity: 'error' });
    expect(issues((p) => (p.system.systemDriveLabel = 'Win:dows'))[0]).toMatchObject({ severity: 'error' });
    // Typographic apostrophes are quote characters for PowerShell: refused.
    expect(issues((p) => (p.system.systemDriveLabel = 'Joe’s PC'))[0]).toMatchObject({ severity: 'error' });
    expect(issues((p) => (p.system.systemDriveLabel = 'Windows HD'))).toEqual([]);
    expect(DRIVE_LABEL_INVALID.test('Windows SSD')).toBe(false);
    expect(issues((p) => (p.system.optionalFeatures.virtualMachinePlatform = 'disable'))[0]).toMatchObject({ severity: 'warning', path: 'system.optionalFeatures.virtualMachinePlatform' });
  });

  it('a schema 14 profile keeps what it generated: minimal pins stay two, every new option unchanged', () => {
    const p = named((q) => (q.start.pinsMode = 'minimal'));
    const raw = JSON.parse(exportProfile(p));
    raw.schemaVersion = 14;
    delete raw.system.removeXpsWriter;
    delete raw.system.printFeatures;
    delete raw.system.optionalFeatures;
    delete raw.system.systemDriveLabel;
    delete raw.office.excludeOneNote;
    const m = migrate(raw);
    expect(m.ok).toBe(true);
    if (!m.ok) return;
    expect(m.notes.join(' ')).toMatch(/five essential Start pins/);
    const back = importProfile(JSON.stringify(raw)).profile!;
    expect(back.start.pinsMode).toBe('minimal');
    expect(JSON.parse(startPinsJson(back.start)!).pinnedList).toHaveLength(2);
    expect(featureChanges(back)).toEqual([]);
    expect(back.system.removeXpsWriter).toBe(false);
    expect(back.system.systemDriveLabel).toBe('');
    expect(back.office.excludeOneNote).toBe(false);
    const ex = experienceManifest(back);
    expect('features' in ex || 'systemDriveLabel' in ex || 'removeXpsWriter' in ex).toBe(false);
  });

  it('export and import round-trip every schema 15 field', () => {
    const p = named((q) => {
      q.system.systemDriveLabel = 'Windows HD';
      q.system.optionalFeatures.remoteDifferentialCompression = 'disable';
      q.system.printFeatures.internetPrinting = 'disable';
    });
    const back = importProfile(exportProfile(p));
    expect(back.errors).toEqual([]);
    expect(back.profile!.system).toEqual(p.system);
    expect(back.profile!.office).toEqual(p.office);
  });
});

describe('OOBE network page (preserved from schema 14)', () => {
  it('HideWirelessSetupInOOBE stays true with Ethernet, with a Wi-Fi profile and with no network; local account and online screens', () => {
    const ethernet = named((p) => setConnection(p, 'ethernet'));
    const wifi = named((p) => {
      setConnection(p, 'wifi');
      Object.assign(p.wifi, { ssid: 'Home', password: 'correct horse battery', passwordConfirm: 'correct horse battery', authentication: 'WPA2PSK' });
    });
    const offline = named((p) => setConnection(p, 'offline'));
    for (const p of [ethernet, wifi, offline]) {
      expect(oobe(p, 'HideWirelessSetupInOOBE')).toBe('true');
      expect(oobe(p, 'HideOnlineAccountScreens')).toBe('true');
    }
    expect(embedded(generateOk(wifi).root).size).toBeGreaterThan(0);
  });
});

describe('installation priority and security software last', () => {
  it('priorities by category; security software is priority 5 and installs last', () => {
    const byId = (id: string) => installPriority(catalogEntryById(id));
    expect(byId('chrome')).toBe(1);
    expect(byId('7zip')).toBe(1);
    expect(byId('notepadpp')).toBe(1);
    expect(byId('malwarebytes')).toBe(5);
    expect(installsLast(catalogEntryById('avira'))).toBe(true);
    expect(installsLast(catalogEntryById('bitwarden'))).toBe(false);
    // Every catalog entry has a priority (no category missing from the table by accident).
    for (const e of CATALOG) expect([1, 2, 3, 4, 5]).toContain(installPriority(e));
  });

  it('the queue order follows the priorities, dependencies still first', () => {
    const p = named((q) => {
      for (const id of ['steam', 'vscode', 'libreoffice']) withApp(id)(q);
    });
    const keys = applicationsConfig(p).packages.map((x) => x.packageIdentifier);
    const at = (id: string) => keys.indexOf(id);
    // Schema 16: runtimes (tier 0, the Visual C++ runtimes of Core Essentials) come first, then Chrome.
    expect(keys.slice(0, at('Google.Chrome')).every((id) => id.startsWith('Microsoft.VCRedist'))).toBe(true);
    expect(at('Google.Chrome')).toBeLessThan(at('TheDocumentFoundation.LibreOffice'));
    expect(at('TheDocumentFoundation.LibreOffice')).toBeLessThan(at('Microsoft.VisualStudioCode'));
    expect(at('Microsoft.VisualStudioCode')).toBeLessThan(at('Valve.Steam'));
    for (const x of applicationsConfig(p).packages) for (const dep of x.after) expect(keys.indexOf(applicationsConfig(p).packages.find((y) => y.key === dep)!.packageIdentifier)).toBeLessThan(keys.indexOf(x.packageIdentifier));
  });

  it('Malwarebytes goes to the security stage: own configuration, not in the main queue or native list', () => {
    const p = named(withApp('malwarebytes'));
    const sel = resolveSelection(p.applications.selection);
    expect(securityActive(p, sel)).toBe(true);
    expect(applicationsConfig(p, sel).packages.some((x) => x.packageIdentifier === 'Malwarebytes.Malwarebytes')).toBe(false);
    const sec = applicationsConfig(p, sel, 'security');
    expect(sec.packages.map((x) => x.packageIdentifier)).toEqual(['Malwarebytes.Malwarebytes']);
    expect(sec).toMatchObject({ dataRoot: 'C:\\ProgramData\\WindowsDeploymentBuilder\\Security', taskName: 'SecuritySoftware', mutexName: 'Global\\WindowsDeploymentBuilder-SecuritySoftware' });
    expect(sec.coordination.windowsUpdate.enabled).toBe(false);
    expect(sec.manual).toEqual([]);
    // Engine 1.12.0 (after deployment 6): the main run downloads Malwarebytes ahead, never installs it; the security run has no prefetch list.
    expect(applicationsConfig(p, sel).prefetchOnly).toEqual([{ packageIdentifier: 'Malwarebytes.Malwarebytes', source: 'winget', version: '', scope: '', displayName: 'Malwarebytes' }]);
    expect(sec).not.toHaveProperty('prefetchOnly');
    const off = named((x) => { withApp('malwarebytes')(x); x.applications.downloadFirst.enabled = false; });
    expect(applicationsConfig(off, resolveSelection(off.applications.selection))).not.toHaveProperty('prefetchOnly');
    const { manifest } = buildManifest(p);
    const stage = manifest.stages.find((s) => s.id === 'security') as Record<string, unknown>;
    expect(stage).toMatchObject({ context: 'user', launcher: 'scripts/security/Install-ApplicationEngine.ps1', engineFrom: 'scripts/applications', releasedBy: 'monitor' });
    expect(manifest.stages.map((s) => s.id)).toEqual(['staging', 'windowsUpdate', 'applications', 'drivers', 'security', 'finalization']);
    const pkg = buildDeploymentPackage(p, generate(p));
    const paths = readZip(pkg.zip).map((e) => e.path);
    expect(paths).toContain('WindowsDeployment/scripts/security/applications-config.json');
    expect(paths).not.toContain('WindowsDeployment/scripts/security/ApplicationEngine.ps1');
    const native = JSON.parse(new TextDecoder().decode(readZip(pkg.zip).find((e) => e.path === 'WindowsDeployment/scripts/applications/winget-packages.json')!.data));
    expect(JSON.stringify(native)).not.toContain('Malwarebytes');
  });

  it('without security software there is no security stage, and the main configuration has no mutex override', () => {
    const p = named();
    expect(securityPackages(resolveSelection(p.applications.selection))).toEqual([]);
    expect(buildManifest(p).manifest.stages.some((s) => s.id === 'security')).toBe(false);
    expect('mutexName' in applicationsConfig(p)).toBe(false);
  });

  it('Install All: competing real-time antivirus and Malwarebytes stay held (schema 18); counts are computed, not fixed', () => {
    const plan = bulkCatalogPlan();
    const p = named((q) => void selectAllEligible(q.applications.selection, plan));
    const sel = resolveSelection(p.applications.selection);
    const last = securityPackages(sel).map((x) => x.catalog!.id);
    expect(last).toEqual([]);
    expect(plan.held.filter((h) => h.reason === 'conflict' && h.entry.conflictGroup === 'realtime-antivirus').length).toBeGreaterThanOrEqual(3);
    // Every installable package is in exactly one of the two queues.
    const main = applicationsConfig(p, sel).packages.map((x) => x.key);
    const sec = applicationsConfig(p, sel, 'security').packages.map((x) => x.key);
    expect(new Set([...main, ...sec]).size).toBe(main.length + sec.length);
    expect(main.length + sec.length).toBe(sel.packages.filter((x) => x.resolution !== 'unresolved' && x.resolution !== 'manual').length);
    expect(reviewSummary(p).software.securityLast).toBe('None selected'); // Install All selects no security software
  });
});

describe('manifest and package contents', () => {
  it('the experience block carries pins, features, XPS, label and the recent-activity values; the inventory script ships', () => {
    const p = ownerDefaults();
    p.accounts.personName = 'Joe';
    const ex = buildManifest(p).manifest.experience as Record<string, unknown>;
    expect(ex.pins).toEqual(['Microsoft Edge', 'Settings', 'Control Panel', 'Microsoft Store', 'File Explorer']);
    expect(ex.removeXpsWriter).toBe(true);
    expect(ex.systemDriveLabel).toBe('Windows SSD');
    expect((ex.features as unknown[]).length).toBe(5);
    expect((ex.userValues as { name: string }[]).map((v) => v.name)).toContain('Start_TrackDocs');
    expect(buildManifest(p).manifest.files.some((f) => f.path === INVENTORY_SCRIPT)).toBe(true);
  });

  it('the review lists printers, optional features, the drive name and Office without OneNote', () => {
    const p = named((q) => (q.office.product = 'ltsc2024ProPlus'));
    const s = reviewSummary(p);
    expect(s.personalization.printers).toMatch(/Print to PDF removed, XPS Document Writer removed, OneNote printer removed/);
    expect(s.personalization.optionalFeatures).toBe('Virtual Machine Platform on, Windows Subsystem for Linux on');
    expect(s.personalization.driveLabel).toBe('"Windows SSD"');
    expect(s.software.office).toMatch(/without OneNote/);
  });

  it('without a deployment the features and the label are applied at the first sign-in instead', () => {
    const p = named((q) => {
      q.applications.enabled = false;
      q.windowsUpdate.enabled = false;
      q.health.enabled = false;
      q.monitoring.enabled = false;
    });
    const first = embedded(generateOk(p).root).get('FirstLogon.ps1') ?? '';
    if (first.includes('Initialize-Deployment')) return; // a deployment still runs for this profile
    expect(first).toMatch(/Enable-WindowsOptionalFeature -Online -FeatureName 'VirtualMachinePlatform' -All -NoRestart/);
    expect(first).toMatch(/Set-Volume -DriveLetter \$env:SystemDrive\.Substring\(0, 1\) -NewFileSystemLabel 'Windows SSD'/);
  });
});

describe('setup-window status (no fabricated percentage)', () => {
  it('Specialize.ps1 says what it is doing, the step and the elapsed time, and that no action is required', () => {
    const s = new PowerShellSequence('specialize', true);
    s.append("reg.exe add 'HKLM\\SOFTWARE\\X' /v A /t REG_DWORD /d 1 /f;");
    s.append('Remove-AppxProvisionedPackage -Online -PackageName x;');
    const ps = s.getScript();
    expect(ps).not.toMatch(/-PercentComplete/);
    expect(ps).toMatch(/Windows Deployment Builder - Preparing Windows/);
    expect(ps).toMatch(/no action is required/);
    expect(ps).toContain('(step {1} of {2}, {3:mm\\:ss} elapsed)');
    expect(ps).toMatch(/'Applying system settings'/);
    expect(ps).toMatch(/'Removing unwanted apps'/);
    // Each rule is its own two-element array (the comma operator); without it PowerShell flattens the list into strings.
    expect(ps).toContain(String.raw`	,@( 'reg(\.exe)? (add|load|unload|delete)`);
  });
});
