import { describe, expect, it } from 'vitest';
import { readFileSync } from 'node:fs';
import { exportProfile, importProfile, missingRedactedSecrets, ownerDefaults } from '../../src/engine/profiles';
import { SCHEMA_VERSION, type Profile } from '../../src/engine/schema/profile';
import { generate } from '../../src/engine/pipeline';
import { buildDeploymentPackage, PROFILE_FILE_NAME } from '../../src/engine/deployment';
import { readZip } from '../../src/engine/deployment/zip';
import { resolveSelection } from '../../src/engine/applications/selection';
import { catalogEntryById, catalogRef } from '../../src/engine/applications/catalog';
import { deploymentFileBase, deploymentName, resolveIdentity } from '../../src/engine/naming';

/**
 * 2026-12-06: configuration portability. The fixture is the deployment #6 export (schema 18,
 * application profile revision 3) with only its network name replaced; its Wi-Fi password was left
 * out when it was saved, and its local account has no password.
 */
const FIXTURE = readFileSync(new URL('../fixtures/profiles/deployment-6-schema-18.json', import.meta.url), 'utf8');
const ORIGINAL = JSON.parse(FIXTURE) as Record<string, unknown>;

/** The applications the deployment #6 package installed (its applications-config.json, main and security lists, and the manual follow-up). */
const DEPLOYMENT_6_APPS = [
  'Microsoft.VCRedist.2015+.x64', 'Microsoft.VCRedist.2015+.x86', 'Microsoft.DotNet.DesktopRuntime.8', 'Google.Chrome', '7zip.7zip', 'SumatraPDF.SumatraPDF', 'Notepad++.Notepad++',
  'CodeSector.TeraCopy', 'voidtools.Everything', 'Bitwarden.Bitwarden', 'Zoom.Zoom', 'Microsoft.Teams', 'CPUID.HWMonitor', 'RevoUninstaller.RevoUninstaller', 'Discord.Discord', 'PDFsam.PDFsam',
  'REALiX.HWiNFO', '9P7KNL5RWT25', 'Rufus.Rufus', '9NP83LWLPZ9K', 'JGraph.Draw', 'Notion.Notion', 'Balena.Etcher', 'Ventoy.Ventoy', 'WinMerge.WinMerge', 'CrystalDewWorld.CrystalDiskMark',
  'Ridgecrop.guiformat', 'SDAssociation.SDMemoryCardFormatter', 'Git.Git', 'Microsoft.VisualStudioCode', 'Python.Python.3.14', 'OpenJS.NodeJS.LTS', 'GitHub.cli', 'WinSCP.WinSCP', 'PuTTY.PuTTY',
  'WiresharkFoundation.Wireshark', 'TeamViewer.TeamViewer', 'Tailscale.Tailscale', 'Postman.Postman', 'Neovim.Neovim', 'Anthropic.Claude', 'Anthropic.ClaudeCode', 'Microsoft.WSL', 'VideoLAN.VLC',
  'DuongDieuPhap.ImageGlass', 'Spotify.Spotify', '9P4CLT2RJ1RS', 'Audacity.Audacity', 'mpv.net', 'FlorianHeidenreich.Mp3tag', 'OBSProject.OBSStudio', 'GIMP.GIMP.3', 'Inkscape.Inkscape',
  'HandBrake.HandBrake', 'ShareX.ShareX', 'Valve.Steam', 'EpicGames.EpicGamesLauncher', 'GOG.Galaxy', 'Ubisoft.Connect', 'RockstarGames.Launcher', 'Playnite.Playnite', 'ElectronicArts.EADesktop',
  'Guru3D.Afterburner', 'Microsoft.VisualStudio.Community', 'Docker.DockerDesktop', 'Malwarebytes.Malwarebytes', 'battlenet',
];

const imported = (): Profile => {
  const r = importProfile(FIXTURE);
  expect(r.errors).toEqual([]);
  return r.profile!;
};
const appIds = (p: Profile) => resolveSelection(p.applications.selection).packages.map((x) => x.ref.packageIdentifier);

/** Every leaf of the saved file as its key path (keys can contain dots: "winget:git.git"). */
function leaves(o: unknown, path: string[] = [], out: [string[], unknown][] = []): [string[], unknown][] {
  if (o && typeof o === 'object' && !Array.isArray(o) && Object.keys(o).length) for (const [k, v] of Object.entries(o)) leaves(v, [...path, k], out);
  else out.push([path, o]);
  return out;
}
const at = (o: unknown, path: string[]) => path.reduce<unknown>((x, k) => (x as Record<string, unknown>)?.[k], o);

/**
 * Semantic comparison: the same configuration, ignoring the schema version stamp
 * and stale "password left out" markers (a marker whose password has been entered again means nothing).
 */
const norm = (p: Profile) => {
  const missing = missingRedactedSecrets(p);
  const rest: Partial<Profile> = { ...p };
  delete rest.schemaVersion;
  delete rest.redactedSecrets;
  return { ...rest, ...(missing.length ? { redactedSecrets: missing } : {}) };
};
const same = (a: Profile, b: Profile) => expect(norm(b)).toEqual(norm(a));

describe('deployment #6 profile (schema 18) imports completely', () => {
  it('every setting the file holds is restored unchanged; the migration only adds what schema 18 did not have', () => {
    const r = importProfile(FIXTURE);
    expect(r.errors).toEqual([]);
    expect(r.fromVersion).toBe(18);
    const p = r.profile!;
    expect(p.schemaVersion).toBe(SCHEMA_VERSION);
    const changed = leaves(ORIGINAL).filter(([path, v]) => !['schemaVersion', 'profileName'].includes(path.join('.')) && JSON.stringify(at(p, path)) !== JSON.stringify(v)).map(([path]) => path.join('.'));
    expect(leaves(ORIGINAL).length).toBe(368);
    expect(changed).toEqual([]);
    // Settings newer than schema 18 stay off, so the import generates what deployment #6 did.
    expect(p.explorer.disableAutoGrouping).toBe(false);
    expect(p.explorer.disableFolderTypeDiscovery).toBe(false);
    expect(r.warnings.join(' ')).toMatch(/File Explorer folder views/);
  });

  it('identity: person Joe, local account Joe, computer Joe-Desktop, saved deployment name Joe-Desktop', () => {
    const p = imported();
    expect(resolveIdentity(p.accounts)).toMatchObject({ displayName: 'Joe', username: 'Joe', computerName: 'Joe-Desktop' });
    // "Owner default" named the starting template, not the deployment: the name is automatic now.
    expect(ORIGINAL.profileName).toBe('Owner default');
    expect(p.profileName).toBe('');
    expect(deploymentName(p)).toBe('Joe-Desktop');
    expect(JSON.parse(exportProfile(p)).profileName).toBe('Joe-Desktop');
  });

  it('applications: the same 67 applications deployment #6 installed (historical revision 3, nothing added by newer defaults)', () => {
    const p = imported();
    expect(p.applications.selection.profileRevision).toBe(3);
    const ids = appIds(p);
    expect([...ids].sort()).toEqual([...DEPLOYMENT_6_APPS].sort());
    // Revision 6 added FreeFileSync to Everyday / Home; this deployment keeps its own revision.
    expect(ids).not.toContain(catalogRef(catalogEntryById('freefilesync')!)!.packageIdentifier);
    for (const key of ORIGINAL_REMOVED) expect(resolveSelection(p.applications.selection).packages.map((x) => x.key)).not.toContain(key);
  });

  it('credentials: the omitted Wi-Fi password is asked for again; the SSID, the network options and the passwordless account stay', () => {
    const p = imported();
    expect(p.wifi).toMatchObject({ connection: 'wifi', mode: 'parameters', ssid: 'ExampleNet-5G', authentication: 'WPA2PSK', connectAutomatically: true, password: '' });
    expect(missingRedactedSecrets(p)).toEqual(['wifi.password']);
    expect(importProfile(FIXTURE).warnings.join(' ')).toMatch(/enter the Wi-Fi password again/);
    const errors = generate(p).issues.filter((i) => i.severity === 'error');
    expect(errors.map((e) => e.path)).toEqual(['wifi.password']);
    // A local account without a password is a supported choice, not something to fill in.
    expect(p.accounts.password).toBe('');
    expect(errors.some((e) => e.path.startsWith('accounts'))).toBe(false);
  });
});

const ORIGINAL_REMOVED = ((ORIGINAL.applications as { selection: { removed: string[] } }).selection.removed);

describe('round trip: export, import in a fresh session, change, export and import again', () => {
  it('export → import gives back the same configuration, with and without passwords', () => {
    const p = imported();
    p.wifi.password = 'Synthetic-Test-1';
    p.wifi.passwordConfirm = 'Synthetic-Test-1';
    const withSecrets = importProfile(exportProfile(p, { includeSecrets: true }));
    expect(withSecrets.errors).toEqual([]);
    expect(withSecrets.fromVersion).toBe(SCHEMA_VERSION);
    expect(withSecrets.warnings).toEqual([]);
    same(p, withSecrets.profile!);
    expect(generate(withSecrets.profile!).ok).toBe(true);

    const text = exportProfile(p);
    expect(text).not.toContain('Synthetic-Test-1');
    const without = importProfile(text);
    expect(without.errors).toEqual([]);
    expect(without.profile!.redactedSecrets).toEqual(['wifi.password']);
    const expected = structuredClone(p);
    expected.wifi.password = '';
    expected.wifi.passwordConfirm = '';
    same(expected, without.profile!);
    // Importing the same file again gives the same result.
    expect(importProfile(text)).toEqual(without);
  });

  it('changes survive a second export and import (settings, applications, devices, a custom name)', () => {
    const p = imported();
    p.wifi.password = 'Synthetic-Test-2';
    p.wifi.passwordConfirm = 'Synthetic-Test-2';
    p.explorer.disableAutoGrouping = true;
    p.explorer.disableFolderTypeDiscovery = true;
    p.privacy.diagnosticData = 'required';
    p.taskbar.search = 'hide';
    p.bloatware.Calculator = 'remove';
    p.windowsUpdate.maxReboots = 7;
    p.office.product = 'none';
    p.applications.selection.devices.ipad = true;
    p.applications.selection.added.push(catalogRef(catalogEntryById('makemkv')!)!);
    p.applications.selection.removed.push('winget:valve.steam');
    p.accounts.deviceType = 'laptop';
    const first = importProfile(exportProfile(p, { includeSecrets: true })).profile!;
    same(p, first);
    expect(deploymentName(first)).toBe('Joe-Laptop');
    first.profileName = 'Workshop bench';
    const second = importProfile(exportProfile(first, { includeSecrets: true })).profile!;
    same(first, second);
    expect(second.profileName).toBe('Workshop bench');
    expect(appIds(second)).toContain('GuinpinSoft.MakeMKV');
    expect(appIds(second)).not.toContain('Valve.Steam');
    expect(second.applications.selection.profileRevision).toBe(3);
  });
});

describe('deployment naming', () => {
  const named = (personName: string, deviceType: Profile['accounts']['deviceType'], profileName = '') => {
    const p = ownerDefaults();
    p.accounts.personName = personName;
    p.accounts.deviceType = deviceType;
    p.profileName = profileName;
    return p;
  };

  it('automatic: the computer name (Joe-Desktop, Joe-Laptop, Patrick-Desktop), also for the export file and the ZIP', () => {
    expect(deploymentName(named('Joe', 'desktop'))).toBe('Joe-Desktop');
    expect(deploymentName(named('Joe', 'laptop'))).toBe('Joe-Laptop');
    expect(deploymentName(named('Patrick', 'desktop'))).toBe('Patrick-Desktop');
    expect(deploymentName(named('Patrick', 'desktop', 'Owner default'))).toBe('Patrick-Desktop');
    const p = named('Joe', 'desktop');
    const result = generate(p);
    expect(buildDeploymentPackage(p, result).fileName).toBe('Joe-Desktop-deployment-package.zip');
    expect(deploymentFileBase(deploymentName(p))).toBe('Joe-Desktop');
  });

  it('a custom computer name names the deployment; random and per-serial names fall back to the suggested name', () => {
    const p = named('Joe', 'desktop');
    p.accounts.computerNameMode = 'custom';
    p.accounts.customComputerName = 'STUDIO-PC';
    expect(deploymentName(p)).toBe('STUDIO-PC');
    p.accounts.computerNameMode = 'random';
    expect(deploymentName(p)).toBe('Joe-Desktop');
    p.accounts.computerNameMode = 'serial';
    expect(deploymentName(p)).toBe('Joe-Desktop');
    expect(deploymentName(named('', 'desktop'))).toBe('Windows-Deployment');
  });

  it('a name of its own is kept (import, export, file names); a name equal to the computer name stays automatic', () => {
    const p = named('Joe', 'desktop', "Joe's gaming rig");
    const back = importProfile(exportProfile(p)).profile!;
    expect(back.profileName).toBe("Joe's gaming rig");
    expect(deploymentFileBase(deploymentName(back))).toBe('Joe-s-gaming-rig');
    expect(buildDeploymentPackage(back, generate(back)).fileName).toBe('Joe-s-gaming-rig-deployment-package.zip');
    // An exported automatic name follows the person's name after importing.
    const auto = importProfile(exportProfile(named('Joe', 'desktop'))).profile!;
    expect(auto.profileName).toBe('');
    auto.accounts.personName = 'Patrick';
    expect(deploymentName(auto)).toBe('Patrick-Desktop');
  });
});

describe('other versions and damaged files', () => {
  const current = () => JSON.parse(exportProfile(ownerDefaults())) as Record<string, unknown>;

  it('schema 19 and 20 profiles import; a missing optional field is filled from the owner defaults and named', () => {
    const v20 = current();
    expect(importProfile(JSON.stringify(v20)).errors).toEqual([]);
    const v19 = structuredClone(v20) as Record<string, Record<string, unknown>> & { schemaVersion: number };
    v19.schemaVersion = 19;
    delete v19.explorer!.disableAutoGrouping;
    delete v19.explorer!.disableFolderTypeDiscovery;
    const r19 = importProfile(JSON.stringify(v19));
    expect(r19.errors).toEqual([]);
    expect(r19.fromVersion).toBe(19);
    expect(r19.profile!.explorer).toMatchObject({ disableAutoGrouping: false, disableFolderTypeDiscovery: false });
    const partial = current() as Record<string, Record<string, unknown>>;
    delete partial.monitoring;
    const rp = importProfile(JSON.stringify(partial));
    expect(rp.errors).toEqual([]);
    expect(rp.warnings.join(' ')).toMatch(/Filled \d+ missing field\(s\) from owner defaults: monitoring/);
  });

  it('a newer schema, malformed JSON and a non-profile are refused with a reason (nothing is imported)', () => {
    const future = importProfile(JSON.stringify({ ...current(), schemaVersion: SCHEMA_VERSION + 1 }));
    expect(future.profile).toBeUndefined();
    expect(future.errors[0]!.message).toMatch(/newer version of Windows Deployment Builder .*Reload the page/);
    expect(importProfile(FIXTURE.slice(0, 400)).errors[0]!.message).toMatch(/^Not valid JSON/);
    expect(importProfile('[]').errors[0]!.message).toMatch(/JSON object/);
    expect(importProfile('{"hello":1}').errors[0]!.message).toMatch(/schemaVersion/);
  });

  it('an identifier outside the WDB catalog is kept exactly as saved (never dropped or replaced)', () => {
    const p = imported();
    p.applications.selection.added.push({ packageIdentifier: 'Example.RetiredApp', source: 'winget', displayName: 'Retired App', version: '', scope: '' });
    const r = importProfile(exportProfile(p));
    expect(r.profile!.applications.selection.added.map((x) => x.packageIdentifier)).toContain('Example.RetiredApp');
  });
});

describe('deployment package generated from the imported deployment #6 profile', () => {
  it('names, network, applications, settings and the reusable profile match the import; nothing touches the disk or encryption', () => {
    const p = imported();
    p.wifi.password = 'Synthetic-Test-3';
    p.wifi.passwordConfirm = 'Synthetic-Test-3';
    const result = generate(p);
    expect(result.issues.filter((i) => i.severity === 'error')).toEqual([]);
    const pkg = buildDeploymentPackage(p, result);
    expect(pkg.fileName).toBe('Joe-Desktop-deployment-package.zip');
    const files = new Map(readZip(pkg.zip).map((e) => [e.path, new TextDecoder().decode(e.data)]));
    const xml = files.get('autounattend.xml')!;
    expect(xml).toContain('<ComputerName>Joe-Desktop</ComputerName>');
    expect(xml).toContain('<Name>Joe</Name>');
    expect(xml).toContain('ExampleNet-5G');
    expect(xml).not.toMatch(/<DiskConfiguration|WillWipeDisk|diskpart|manage-bde|Enable-BitLocker|Clear-Tpm/i);
    const cfg = (path: string) => JSON.parse(files.get(path)!.replace(/^\uFEFF/, '')) as { packages: { packageIdentifier: string }[]; manual: { key: string }[] };
    const main = cfg('WindowsDeployment/scripts/applications/applications-config.json');
    const security = cfg('WindowsDeployment/scripts/security/applications-config.json');
    const planned = [...main.packages, ...security.packages].map((x) => x.packageIdentifier);
    expect([...planned, ...main.manual.map((m) => m.key.replace(/^catalog:/, ''))].sort()).toEqual([...DEPLOYMENT_6_APPS].sort());
    // The reusable profile in the ZIP: the deployment name, no password (left out by default), and it imports again.
    const reusable = files.get(PROFILE_FILE_NAME)!;
    expect(reusable).not.toContain('Synthetic-Test-3');
    expect(JSON.parse(reusable).profileName).toBe('Joe-Desktop');
    const again = importProfile(reusable).profile!;
    expect(again.redactedSecrets).toEqual(['wifi.password']);
    expect(appIds(again)).toEqual(appIds(p));
    const settings = JSON.parse(files.get('WindowsDeployment/profiles/windows-settings.json')!) as Profile;
    expect(settings.schemaVersion).toBe(SCHEMA_VERSION);
    expect(settings.bloatware).toEqual(p.bloatware);
    expect(settings.privacy).toEqual(p.privacy);
    expect(settings.windowsUpdate).toEqual(p.windowsUpdate);
  });
});
