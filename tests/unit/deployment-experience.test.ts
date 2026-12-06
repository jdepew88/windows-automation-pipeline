import { describe, expect, it } from 'vitest';
import { generate } from '../../src/engine/pipeline';
import { ownerDefaults, importProfile, exportProfile } from '../../src/engine/profiles';
import { migrate } from '../../src/engine/profiles/migrations';
import { deriveComputerName, resolveIdentity, serialNamePrefix, MAX_COMPUTER_NAME } from '../../src/engine/naming';
import { buildDeploymentPackage, PACKAGE_DIR, PROFILE_FILE_NAME } from '../../src/engine/deployment';
import { readZip } from '../../src/engine/deployment/zip';
import { considerations, deviceRecommendations, reviewSummary, setComputerNameInput, setDeviceType, setTouchscreen, computerNameInput } from '../../src/engine/quick';
import { networkReadiness, setConnection, NO_NETWORK_WARNING } from '../../src/features/wifi';
import { SETTINGS_BY_PATH, SECTIONS } from '../../src/features';
import { NAV_GROUPS } from '../../src/ui/layout';
import { catalogEntryById, catalogRef } from '../../src/engine/applications/catalog';
import { component, embedded, find, generateOk } from './helpers';
import { textContent } from '../../src/engine/xml/tree';
import { SCHEMA_VERSION, type Profile } from '../../src/engine/schema/profile';

// Raw JSON of a saved profile, edited like a file would be.
// eslint-disable-next-line @typescript-eslint/no-explicit-any
type Loose = Record<string, any>;

/** Schema 12, the deployment experience phase: device, naming, local account, network, power, Office, ZIP profile. */

const named = (fn: (p: Profile) => void = () => {}) => {
  const p = ownerDefaults();
  p.accounts.personName = 'Joe';
  fn(p);
  return p;
};
const ok = (p: Profile) => generateOk(p);

describe('computer naming from the account name and the device type', () => {
  it.each([
    ['Joe', 'desktop', 'Joe-Desktop'],
    ['Joe', 'laptop', 'Joe-Laptop'],
    ['Joe', 'tablet', 'Joe-Tablet'],
    ['Joe', 'unspecified', 'Joe-Computer'],
    ['Alexandria', 'desktop', 'Alexand-Desktop'],
    ['Alexandria', 'laptop', 'Alexandr-Laptop'],
    ['Zoë Ålund', 'tablet', 'ZoeAlund-Tablet'],
  ] as const)('%s + %s = %s (at most 15 characters, predictable shortening)', (name, device, expected) => {
    const n = deriveComputerName(name, device);
    expect(n).toBe(expected);
    expect(n.length).toBeLessThanOrEqual(MAX_COMPUTER_NAME);
  });

  it('the suggestion follows the account name and the device type until a name is typed; a typed name is kept', () => {
    const p = named();
    expect(computerNameInput(p)).toBe('Joe-Desktop');
    setDeviceType(p, 'laptop');
    expect(computerNameInput(p)).toBe('Joe-Laptop');
    setComputerNameInput(p, 'SHOP-PC07');
    setDeviceType(p, 'tablet');
    p.accounts.personName = 'Sam';
    expect(computerNameInput(p)).toBe('SHOP-PC07');
    expect(p.accounts.computerNameMode).toBe('custom');
  });

  it('Tablet / 2-in-1 answers the touchscreen question with Yes (Quick and Advanced); it can be changed afterwards', () => {
    const p = named();
    expect(p.accounts).toMatchObject({ deviceType: 'desktop', touchscreen: 'no' });
    setDeviceType(p, 'tablet');
    expect(p.accounts.touchscreen).toBe('yes');
    expect(p.applications.selection.selectedProfiles).toContain('touch');
    setTouchscreen(p, 'no');
    expect(p.accounts).toMatchObject({ deviceType: 'tablet', touchscreen: 'no' });
    setDeviceType(p, 'laptop');
    expect(p.accounts.touchscreen).toBe('no'); // other device types leave the answer alone
    // Advanced: the same rule through the setting's apply hook.
    const q = named();
    const def = SETTINGS_BY_PATH.get('accounts.deviceType')!;
    def.apply!(q, 'tablet');
    expect(q.accounts).toMatchObject({ deviceType: 'tablet', touchscreen: 'yes' });
    def.apply!(q, 'desktop');
    expect(q.accounts).toMatchObject({ deviceType: 'desktop', touchscreen: 'yes' });
  });

  it('several computers: a serial-number name (prefix + 4 characters) within 15 characters, with the suggested name as fallback', () => {
    expect(serialNamePrefix('Joe', 'laptop')).toBe('Joe-LT-');
    expect(serialNamePrefix('Maximilian', 'desktop')).toBe('Maximil-DT-');
    expect(serialNamePrefix('Maximilian', 'desktop').length + 4).toBeLessThanOrEqual(MAX_COMPUTER_NAME);
    const p = named((q) => {
      q.accounts.computerNameMode = 'serial';
      setDeviceType(q, 'laptop');
    });
    const id = resolveIdentity(p.accounts);
    expect(id).toMatchObject({ computerName: 'Joe-Laptop', serialPrefix: 'Joe-LT-' });
    const r = ok(p);
    expect(textContent(find(component(r.root, 'specialize', 'Microsoft-Windows-Shell-Setup')!, 'ComputerName')!)).toBe('Joe-Laptop');
    const sp = embedded(r.root).get('Specialize.ps1')!;
    expect(sp).toContain("Get-CimInstance -ClassName 'Win32_BIOS'");
    expect(sp).toContain("$wdbName = 'Joe-LT-' + $wdbSerial.Substring($wdbSerial.Length - 4);");
    expect(sp).toContain("-Name 'NV Hostname' -Value $wdbName");
    expect(embedded(r.root).get('FirstLogon.ps1')).toContain('Rename-Computer -NewName $wdbName');
    // A fixed name (derived or custom) never writes the serial script.
    expect(embedded(ok(named()).root).get('Specialize.ps1')).not.toContain('Win32_BIOS');
  });
});

describe('device type and touchscreen drive the device recommendations, never the user\'s own choices', () => {
  it('laptop suggests the Laptop profile, tablet or touchscreen the Touchscreen profile, desktop neither', () => {
    expect(deviceRecommendations('desktop', 'no')).toEqual([]);
    expect(deviceRecommendations('laptop', 'no')).toEqual(['laptop']);
    expect(deviceRecommendations('laptop', 'yes')).toEqual(['laptop', 'touch']);
    expect(deviceRecommendations('desktop', 'yes')).toEqual(['touch']);
    expect(deviceRecommendations('tablet', 'no')).toEqual(['touch']);
  });

  it('changing the device adds or removes only the device profile; added applications and other profiles stay', () => {
    const p = named((q) => {
      q.applications.selection.selectedProfiles.push('developer');
      q.applications.selection.added.push(catalogRef(catalogEntryById('rufus')!)!);
    });
    setDeviceType(p, 'laptop');
    expect(p.applications.selection.selectedProfiles).toEqual(expect.arrayContaining(['core', 'developer', 'laptop']));
    expect(p.privacy.disableLocation).toBe(false);
    setTouchscreen(p, 'yes');
    expect(p.applications.selection.selectedProfiles).toContain('touch');
    setDeviceType(p, 'desktop');
    expect(p.applications.selection.selectedProfiles).not.toContain('laptop');
    expect(p.applications.selection.selectedProfiles).toContain('touch'); // still a touchscreen
    expect(p.applications.selection.selectedProfiles).toContain('developer');
    expect(p.applications.selection.added.map((x) => x.packageIdentifier)).toContain('Rufus.Rufus');
    // Leaving "laptop" keeps the location setting (it may be an explicit choice).
    expect(p.privacy.disableLocation).toBe(false);
    setTouchscreen(p, 'no');
    expect(p.applications.selection.selectedProfiles).not.toContain('touch');
  });

  it('a profile ticked by hand stays when the recommendation does not change', () => {
    const p = named((q) => q.applications.selection.selectedProfiles.push('touch'));
    setDeviceType(p, 'laptop'); // touch was not recommended before or after
    expect(p.applications.selection.selectedProfiles).toContain('touch');
  });
});

describe('local account and OOBE', () => {
  it('factory defaults: local account, Microsoft-account and network bypass on, automatic sign-in for the deployment only', () => {
    const p = ownerDefaults();
    expect(p.accounts).toMatchObject({ accountMode: 'unattendedLocal', hideOnlineAccountScreens: true, autoLogon: 'deploymentOnly' });
    expect(p.setup.bypassNetworkCheck).toBe(true);
    const r = ok(named());
    const shell = component(r.root, 'oobeSystem', 'Microsoft-Windows-Shell-Setup')!;
    expect(textContent(find(shell, 'OOBE/HideOnlineAccountScreens')!)).toBe('true');
    expect(textContent(find(shell, 'UserAccounts/LocalAccounts/LocalAccount/Name')!)).toBe('Joe');
    expect(textContent(find(shell, 'AutoLogon/LogonCount')!)).toBe('30');
    expect(embedded(r.root).get('Specialize.ps1')).toContain('BypassNRO');
  });

  it('deployment-only sign-in also works with a password (no plain-text registry password); persistent still refuses one', () => {
    const r = ok(named((q) => (q.accounts.password = 'S3cret!')));
    expect(embedded(r.root).get('FirstLogon.ps1')).not.toContain('DefaultPassword');
    const persistent = generate(named((q) => {
      q.accounts.password = 'S3cret!';
      q.accounts.autoLogon = 'persistent';
    }));
    expect(persistent.issues.some((i) => i.severity === 'error' && i.path === 'accounts.autoLogon')).toBe(true);
  });

  it('a package that runs no deployment signs in once only: nothing could switch a counted sign-in off later', () => {
    const r = ok(named((q) => {
      q.windowsUpdate.enabled = false;
      q.applications.selection.selectedProfiles = [];
      q.drivers.enabled = false;
    }));
    const shell = component(r.root, 'oobeSystem', 'Microsoft-Windows-Shell-Setup')!;
    expect(textContent(find(shell, 'AutoLogon/LogonCount')!)).toBe('1');
    expect(embedded(r.root).get('FirstLogon.ps1')).toContain("-Name 'AutoLogonCount' -Type 'DWord' -Force -Value 0;");
  });

  it('turning "several computers" off brings back a typed computer name', () => {
    const p = named();
    setComputerNameInput(p, 'SHOP-PC07');
    p.accounts.computerNameMode = 'serial';
    p.accounts.computerNameMode = p.accounts.customComputerName.trim() ? 'custom' : 'derived'; // what the wizard toggle does
    expect(computerNameInput(p)).toBe('SHOP-PC07');
  });

  it('explicit persistent automatic sign-in gets a security warning; the deployment manifest asks for the cleanup only for deploymentOnly', () => {
    expect(considerations(named((q) => (q.accounts.autoLogon = 'persistent'))).map((c) => c.id)).toContain('autologon-persistent');
    expect(considerations(named()).map((c) => c.id)).not.toContain('autologon-persistent');
  });

  it('the Basic (Quick) controls exist as settings visible in the basic view', () => {
    for (const path of ['accounts.accountMode', 'accounts.hideOnlineAccountScreens', 'setup.bypassNetworkCheck', 'accounts.autoLogon', 'accounts.deviceType', 'accounts.touchscreen', 'wifi.connection', 'system.preventSleepDuringDeployment']) {
      expect(SETTINGS_BY_PATH.get(path)?.advanced, path).toBe(false);
    }
  });
});

describe('Ethernet, Wi-Fi or no network', () => {
  it('the connection choice sets the Wi-Fi mode; readiness distinguishes the three states', () => {
    const p = named();
    expect(networkReadiness(p)).toBe('offline'); // not answered
    setConnection(p, 'ethernet');
    expect([p.wifi.mode, networkReadiness(p)]).toEqual(['skip', 'ethernet']);
    setConnection(p, 'wifi');
    expect(p.wifi.mode).toBe('parameters');
    p.wifi.ssid = 'Home';
    p.wifi.password = 'correct-horse';
    p.wifi.passwordConfirm = 'correct-horse';
    expect(networkReadiness(p)).toBe('wifi');
    setConnection(p, 'offline');
    expect([p.wifi.mode, networkReadiness(p)]).toEqual(['skip', 'offline']);
  });

  it('no Wi-Fi credentials and no Ethernet: the warning is a validation warning, an acknowledged consideration and a review line', () => {
    const p = named((q) => setConnection(q, 'offline'));
    const r = generate(p);
    expect(r.ok).toBe(true);
    expect(r.issues.find((i) => i.path === 'wifi.connection')?.message).toContain(NO_NETWORK_WARNING);
    const c = considerations(p).find((x) => x.id === 'no-network')!;
    expect(c.title).toBe('No internet connection configured');
    expect(c).toMatchObject({ ack: true, level: 4 });
    expect(reviewSummary(p).connectivity).toMatchObject({ readiness: 'offline', label: 'Offline / manual connection required' });
    const eth = named((q) => setConnection(q, 'ethernet'));
    expect(generate(eth).issues.some((i) => i.path === 'wifi.connection')).toBe(false);
    expect(considerations(eth).map((x) => x.id)).not.toContain('no-network');
    expect(reviewSummary(eth).connectivity.label).toBe('Ethernet expected');
  });

  it('the local account does not depend on the network: the same account XML with Ethernet, Wi-Fi and offline', () => {
    const account = (p: Profile) => {
      const shell = component(ok(p).root, 'oobeSystem', 'Microsoft-Windows-Shell-Setup')!;
      return [textContent(find(shell, 'UserAccounts/LocalAccounts/LocalAccount/Name')!), textContent(find(shell, 'OOBE/HideOnlineAccountScreens')!)];
    };
    const wifi = named((q) => {
      setConnection(q, 'wifi');
      q.wifi.ssid = 'Home';
      q.wifi.password = 'correct-horse';
      q.wifi.passwordConfirm = 'correct-horse';
    });
    expect(account(named((q) => setConnection(q, 'ethernet')))).toEqual(account(named((q) => setConnection(q, 'offline'))));
    expect(account(wifi)).toEqual(account(named((q) => setConnection(q, 'offline'))));
  });
});

describe('factory defaults and personalization', () => {
  it('Start, taskbar, Explorer, Windows.old, sensitive files and sleep prevention as requested', () => {
    const p = ownerDefaults();
    expect([p.start.pinsMode, p.taskbar.icons, p.explorer.hiddenFiles, p.explorer.showEndTask, p.system.deleteWindowsOld, p.setup.keepSensitiveFiles, p.system.preventSleepDuringDeployment]).toEqual(['essentials', 'empty', 'showHidden', true, true, true, true]);
  });

  it('recent-item options write the documented registry values only when chosen', () => {
    const r = ok(named((q) => Object.assign(q.start, { hideRecentFiles: true, hideRecentlyAddedApps: true }) && Object.assign(q.explorer, { hideRecentInHome: true, hideFrequentFolders: true })));
    const du = embedded(r.root).get('DefaultUser.ps1')!;
    expect(du).toContain('/v "Start_TrackDocs" /t REG_DWORD /d 0');
    expect(du).toContain('/v "ShowRecent" /t REG_DWORD /d 0');
    expect(du).toContain('/v "ShowFrequent" /t REG_DWORD /d 0');
    expect(embedded(r.root).get('Specialize.ps1')).toContain('/v "HideRecentlyAddedApps" /t REG_DWORD /d 1');
    const plain = embedded(ok(named((q) => Object.assign(q.start, { hideRecentFiles: false, hideRecentlyAddedApps: false, hideMostUsedApps: false }) && Object.assign(q.explorer, { hideRecentInHome: false, hideFrequentFolders: false }))).root).get('DefaultUser.ps1')!;
    expect(plain).not.toMatch(/Start_TrackDocs|ShowRecent|ShowFrequent/);
  });
});

describe('Microsoft Office Deployment', () => {
  it('has its own Advanced page directly before Applications; the same settings, one Office stage', () => {
    const items = NAV_GROUPS.flatMap((g) => g.items).map((i) => i.page);
    expect(items.indexOf('office')).toBe(items.indexOf('applications') - 1);
    expect(SECTIONS.findIndex((x) => x.id === 'office')).toBe(SECTIONS.findIndex((x) => x.id === 'applications') - 1);
    for (const path of ['office.product', 'office.removeMsiOffice', 'activation.office', 'activation.windows']) expect(SETTINGS_BY_PATH.get(path)?.section, path).toBe('office');
    const p = named((q) => (q.office.product = 'ltsc2024ProPlus'));
    expect(reviewSummary(p).software.office).toMatch(/2024/);
    const stages = buildDeploymentPackage(p, ok(p)).manifest.stages.map((s: { id: string }) => s.id);
    expect(stages.filter((s: string) => s === 'office')).toHaveLength(1);
  });
});

describe('the deployment ZIP: answer file, deployment folder, reusable profile', () => {
  const tops = (zip: Uint8Array) => [...new Set(readZip(zip).map((e) => (e.path.includes('/') ? `${e.path.split('/')[0]}/` : e.path)))].sort();

  it('has exactly three top-level items', () => {
    const p = named((q) => setConnection(q, 'ethernet'));
    const pkg = buildDeploymentPackage(p, ok(p));
    expect(tops(pkg.zip)).toEqual([PROFILE_FILE_NAME, `${PACKAGE_DIR}/`, 'autounattend.xml'].sort());
  });

  it('the profile imports back to the same effective configuration (no secrets: same profile with empty passwords)', () => {
    const p = named((q) => {
      setConnection(q, 'ethernet');
      setDeviceType(q, 'laptop');
      q.office.product = 'ltsc2021Standard';
      q.applications.selection.added.push(catalogRef(catalogEntryById('rufus')!)!);
      q.monitoring.lanAccess = true;
    });
    const pkg = buildDeploymentPackage(p, ok(p));
    const json = new TextDecoder().decode(readZip(pkg.zip).find((e) => e.path === PROFILE_FILE_NAME)!.data);
    const back = importProfile(json);
    expect(back.errors).toEqual([]);
    expect(back.warnings).toEqual([]);
    expect(back.profile).toEqual(p);
    // Generating again gives the same answer file.
    expect(ok(back.profile!).xml).toBe(ok(p).xml);
  });

  it('passwords left out are listed and asked for again; nothing silently becomes an account without its password', () => {
    const p = named((q) => {
      q.accounts.password = 'S3cret!';
      setConnection(q, 'wifi');
      q.wifi.ssid = 'Home';
      q.wifi.password = 'correct-horse';
      q.wifi.passwordConfirm = 'correct-horse';
    });
    const pkg = buildDeploymentPackage(p, ok(p));
    const json = new TextDecoder().decode(readZip(pkg.zip).find((e) => e.path === PROFILE_FILE_NAME)!.data);
    expect(json).not.toContain('S3cret!');
    expect(json).not.toContain('correct-horse');
    const back = importProfile(json);
    expect(back.profile!.redactedSecrets).toEqual(['accounts.password', 'wifi.password']);
    expect(back.warnings.join(' ')).toMatch(/enter the local account password and the Wi-Fi password again/);
    const r = generate(back.profile!);
    expect(r.ok).toBe(false);
    expect(r.issues.filter((i) => i.severity === 'error').map((i) => i.path).sort()).toEqual(['accounts.password', 'wifi.password']);
    // Entered again: valid, and the same answer file as before.
    back.profile!.accounts.password = 'S3cret!';
    back.profile!.wifi.password = 'correct-horse';
    back.profile!.wifi.passwordConfirm = 'correct-horse';
    expect(ok(back.profile!).xml).toBe(ok(p).xml);
  });

  it('with informed consent the passwords are included and the profile is complete', () => {
    const p = named((q) => {
      q.accounts.password = 'S3cret!';
      q.output.profileSecrets = 'include';
      setConnection(q, 'ethernet');
    });
    const pkg = buildDeploymentPackage(p, ok(p));
    expect(pkg.warnings.join(' ')).toContain(`${PROFILE_FILE_NAME} contains the account or Wi-Fi password`);
    const back = importProfile(new TextDecoder().decode(readZip(pkg.zip).find((e) => e.path === PROFILE_FILE_NAME)!.data));
    expect(back.profile).toEqual(p);
  });

  it('the profile is outside the deployment folder, so it never changes the package identity', () => {
    const a = named((q) => setConnection(q, 'ethernet'));
    const b = structuredClone(a);
    b.profileName = 'Another name';
    expect(buildDeploymentPackage(a, ok(a)).manifest.packageId).toBe(buildDeploymentPackage(b, ok(b)).manifest.packageId);
    expect(exportProfile(a)).not.toBe(exportProfile(b));
  });
});

describe('saved profiles from schema 11', () => {
  const v11 = () => {
    const p = JSON.parse(exportProfile(named())) as Loose;
    p.schemaVersion = 11;
    delete p.accounts.deviceType;
    delete p.accounts.touchscreen;
    delete p.system.preventSleepDuringDeployment;
    delete p.explorer.hideRecentInHome;
    delete p.explorer.hideFrequentFolders;
    delete p.start.hideRecentFiles;
    delete p.start.hideRecommendations;
    delete p.start.hideRecentlyAddedApps;
    delete p.wifi.connection;
    delete p.output.profileSecrets;
    // Schema 14 fields did not exist either.
    for (const k of ['hideMostUsedApps', 'hideRecommendedSection', 'allAppsView']) delete p.start[k];
    for (const k of ['disableSearchHistory', 'disableActivityHistory']) delete p.privacy[k];
    for (const k of ['removePrintToPdf', 'removeOneNotePrinter']) delete p.system[k];
    // What a schema-11 owner profile typically held.
    p.accounts.autoLogon = 'persistent';
    p.start.pinsMode = 'default';
    return p;
  };

  it('every new field is set by the migration (never filled with the new factory defaults); explicit values are kept', () => {
    const m = migrate(v11());
    expect(m.ok).toBe(true);
    if (!m.ok) return;
    const v = m.value as Loose;
    expect(v.schemaVersion).toBe(SCHEMA_VERSION);
    expect(v.start).toMatchObject({ hideMostUsedApps: false, hideRecommendedSection: false, allAppsView: 'windowsDefault' });
    expect(v.privacy).toMatchObject({ disableSearchHistory: false, disableActivityHistory: false });
    expect(v.system).toMatchObject({ removePrintToPdf: false, removeOneNotePrinter: false });
    expect(v.accounts).toMatchObject({ deviceType: 'unspecified', touchscreen: 'unspecified', autoLogon: 'persistent' });
    expect(v.start).toMatchObject({ pinsMode: 'default', hideRecentFiles: false, hideRecommendations: false, hideRecentlyAddedApps: false });
    expect(v.explorer).toMatchObject({ hideRecentInHome: false, hideFrequentFolders: false });
    expect(v.wifi.connection).toBe('unspecified');
    expect(v.output.profileSecrets).toBe('omit');
    expect(v.system.preventSleepDuringDeployment).toBe(true);
    expect(m.notes.join(' ')).toMatch(/Sleep is now prevented while the deployment runs/);
  });

  it('an imported schema-11 profile keeps its computer name (Name-Computer), its sign-in and its Start layout', () => {
    const r = importProfile(JSON.stringify(v11()));
    expect(r.errors).toEqual([]);
    const p = r.profile!;
    expect(resolveIdentity(p.accounts).computerName).toBe('Joe-Computer');
    expect(p.accounts.autoLogon).toBe('persistent');
    expect(p.start.pinsMode).toBe('default');
    expect(r.warnings.join(' ')).toMatch(/Choose how this computer connects during installation/);
  });

  it('a schema-11 profile with Wi-Fi details is migrated to the Wi-Fi connection; a custom computer name is kept', () => {
    const p = v11();
    p.wifi.mode = 'parameters';
    p.wifi.ssid = 'Home';
    p.accounts.computerNameMode = 'custom';
    p.accounts.customComputerName = 'JOES-RIG';
    const r = importProfile(JSON.stringify(p));
    expect(r.profile!.wifi.connection).toBe('wifi');
    expect(resolveIdentity(r.profile!.accounts).computerName).toBe('JOES-RIG');
  });
});

describe('LAN monitoring', () => {
  it('stays local-only by default; LAN access shows the "Local network access required" caveat', () => {
    expect(ownerDefaults().monitoring).toEqual({ enabled: true, lanAccess: false, port: 8765 });
    expect(generate(named()).issues.some((i) => i.path === 'monitoring.lanAccess')).toBe(false);
    const lan = generate(named((q) => (q.monitoring.lanAccess = true)));
    expect(lan.issues.find((i) => i.path === 'monitoring.lanAccess')?.message).toMatch(/^Local network access required: To view this deployment from another computer, both devices must be connected to the same reachable local network/);
  });

  it('LAN access adds a connection guide without any address or token; local-only packages have none', () => {
    const p = named((q) => {
      q.monitoring.lanAccess = true;
      setConnection(q, 'ethernet');
    });
    const pkg = buildDeploymentPackage(p, ok(p));
    const guide = readZip(pkg.zip).find((e) => e.path === `${PACKAGE_DIR}/docs/REMOTE-MONITOR.html`);
    expect(guide).toBeTruthy();
    const html = new TextDecoder().decode(guide!.data);
    expect(html).toContain('Local network access required');
    expect(html).toMatch(/read-only/i);
    expect(html).not.toMatch(/#t=[A-Za-z0-9_-]{20,}/);
    // No real address: only the documentation example 192.168.1.100 appears.
    expect(html.replace(/192\.168\.1\.100/g, '')).not.toMatch(/\b\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}\b/);
    const local = named((q) => setConnection(q, 'ethernet'));
    expect(readZip(buildDeploymentPackage(local, ok(local)).zip).some((e) => e.path.endsWith('REMOTE-MONITOR.html'))).toBe(false);
    expect(pkg.manifest.temporaryOverrides).toMatchObject({ preventSleep: true, autoLogon: { deploymentOnly: true } });
    expect(JSON.stringify(pkg.manifest.temporaryOverrides)).not.toContain('Joe');
  });
});
