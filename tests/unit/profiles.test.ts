import { describe, expect, it } from 'vitest';
import ownerJson from '../../profiles/owner-default.json';
import { exportProfile, hasSecrets, importProfile, ownerDefaults, stripSecrets } from '../../src/engine/profiles';
import { migrate } from '../../src/engine/profiles/migrations';
import { ProfileSchema, SCHEMA_VERSION } from '../../src/engine/schema/profile';
import { BLOATWARE } from '../../src/features/bloatware/catalog';
import { DESKTOP_ICONS, START_FOLDERS } from '../../src/data';

describe('owner-default profile', () => {
  const p = ownerDefaults();

  it('validates against the schema and equals the JSON file', () => {
    expect(ProfileSchema.safeParse(ownerJson).success).toBe(true);
    expect(p).toEqual(ownerJson);
  });

  it('records the owner decisions from the specification', () => {
    expect(p.setup).toMatchObject({ languageMode: 'unattended', imageLanguage: 'en-US', userLocale: 'en-US', keyboard: '00000409', geoLocation: '244', editionMode: 'genericKey', editionId: 'pro', diskMode: 'interactive' });
    // Schema 12 (Owner-default (3)): network requirement bypass on, sensitive setup files kept.
    expect(p.setup).toMatchObject({ bypassNetworkCheck: true, keepSensitiveFiles: true, bypassTpmCheck: false, bypassCpuCheck: false, bypassSecureBootCheck: false });
    expect(p.accounts).toMatchObject({ accountMode: 'unattendedLocal', hideOnlineAccountScreens: true, accountGroup: 'Administrators', password: '', autoLogon: 'deploymentOnly', computerNameMode: 'derived', usernameMode: 'derived', deviceType: 'desktop', touchscreen: 'no', lockoutMode: 'default', passwordExpirationMode: 'default' });
    expect(p.security).toMatchObject({ uacLevel: 'noDim', disableSmartScreen: false, disableSmartAppControl: false, systemRestore: 'enable', preventDeviceEncryption: false, enableRemoteDesktop: false, processAudit: 'disabled', disableInsiderBuilds: false, appLockerMode: 'none' });
    expect(p.privacy.expressSettings).toBe('disableAll');
    // Phase 9: Windows Update may supply compatible drivers to new deployments (the driver stage waits for it).
    expect(p.updates).toEqual({ mode: 'notifyInstall', excludeDrivers: false, preventAutomaticReboot: false });
    expect(p.system).toMatchObject({ disableFastStartup: true, disableErrorReporting: true, powerShellExecutionPolicy: 'remoteSigned', hardenSystemDriveAcl: false, enableLongPaths: false, deleteJunctions: false, disableLastAccess: false, turnOffSystemSounds: false, deleteWindowsOld: true, disableAutomaticRestartSignOn: false, disableWpbt: false, preventDeviceApps: true, disablePointerPrecision: true, hideEdgeFirstRun: true, disableEdgeStartupBoost: true, makeEdgeUninstallable: false, preventSleepDuringDeployment: true, removePrintToPdf: true, removeOneNotePrinter: true });
    expect(p.explorer).toMatchObject({ showFileExtensions: true, hiddenFiles: 'showHidden', launchToThisPC: true, classicContextMenu: false, removeShortcutArrows: true, showEndTask: true, hideRecentInHome: true, hideFrequentFolders: true });
    expect(p.taskbar).toMatchObject({ leftAlign: true, search: 'icon', hideTaskView: false, disableWidgets: true, icons: 'empty' });
    expect(Object.entries(p.desktop.icons).filter(([, v]) => v).map(([k]) => k)).toEqual(['RecycleBin']);
    expect(p.desktop.deleteEdgeShortcut).toBe(true);
    expect(Object.entries(p.start.folders).filter(([, v]) => v).map(([k]) => k).sort()).toEqual(['Downloads', 'PersonalFolder', 'Pictures', 'Settings']);
    // 2026-11-30: recently opened files and "Recently added" are hidden; Insider enrollment is not configured.
    // 2026-12-02 (schema 14): Edge and Settings pinned once, All apps as List, recent activity off everywhere.
    expect(p.start).toMatchObject({ pinsMode: 'essentials', hideRecommendations: true, hideRecentFiles: true, hideRecentlyAddedApps: true, hideMostUsedApps: true, hideRecommendedSection: false, allAppsView: 'list' });
    expect(p.privacy).toMatchObject({ disableSearchHistory: true, disableActivityHistory: true });
    expect(p.virtualization).toEqual({ disableCoreIsolation: false, vboxGuestAdditions: false, vmwareTools: false, virtioGuestTools: false, parallelsTools: false });
    // Schema 14 (OOBE fix): the network page is skipped unless someone chooses to connect there.
    expect(p.wifi.mode).toBe('skip');
    // Not answered: the review asks for Ethernet, Wi-Fi or no network (and warns until then).
    expect(p.wifi.connection).toBe('unspecified');
    expect(p.wifi.password).toBe('');
    expect(p.scripts).toEqual({ system: [], defaultUser: [], firstLogon: [], userOnce: [], restartExplorer: false });
    expect(p.advancedXml.components).toEqual([]);
    expect(p.output).toEqual({ answerFileName: 'autounattend.xml', profileSecrets: 'omit' });
    expect(p.deferred).toEqual({ installPowerShell7: true });
  });

  it('starts application provisioning with Core Essentials only (Phase 4.2), no saved profiles, no devices', () => {
    const sel = p.applications.selection;
    expect(sel.profiles).toEqual([]);
    expect(sel.selectedProfiles).toEqual(['core']);
    expect(sel.devices).toEqual({ phone: 'none', ipad: false, extraIphone: false, androidTablet: false });
    expect(sel.added).toEqual([]);
    expect(sel.removed).toEqual([]);
    expect(p.additionalSoftware.items).toEqual([]);
    expect(p.applications).toMatchObject({ enabled: true, coordination: 'updatesFirst', restartPolicy: 'whenRequired', registerAppInstaller: true, onlineRepair: false });
  });

  it('has an explicit decision for every catalog app, icon and Start folder', () => {
    expect(Object.keys(p.bloatware).sort()).toEqual(BLOATWARE.map((b) => b.id).sort());
    expect(Object.keys(p.desktop.icons).sort()).toEqual(DESKTOP_ICONS.map((i) => i.Id).sort());
    expect(Object.keys(p.start.folders).sort()).toEqual(START_FOLDERS.map((f) => f.Id).sort());
  });

  it('sets the specified bloatware decisions', () => {
    // Schema 12 (Owner-default (3)): BingSearch, Camera, Clock, Copilot, Cortana, Office365, Outlook,
    // RdpClient, Recall, Solitaire, StickyNotes, ToDo, WindowsMediaPlayer and ZuneMusic removed too;
    // MailCalendar untouched. Schema 13: Get Help removed too.
    const remove = ['3DViewer', 'Clipchamp', 'FeedbackHub', 'Maps', 'News', 'Wallet', 'Teams', 'MixedReality', 'ZuneVideo', 'OneNote', 'People', 'QuickAssist', 'Skype', 'GetHelp', 'GetStarted', 'Weather', 'OneDrive',
      'BingSearch', 'Camera', 'Clock', 'Copilot', 'Cortana', 'Office365', 'Outlook', 'RdpClient', 'Recall', 'Solitaire', 'StickyNotes', 'ToDo', 'WindowsMediaPlayer', 'ZuneMusic'];
    const keep = ['Calculator', 'DevHome', 'Photos', 'Store', 'Paint3D', 'PowerAutomate', 'SnippingTool', 'VoiceRecorder', 'WindowsBackup', 'XboxApp', 'XboxGameBar', 'XboxIdentityProvider', 'YourPhone'];
    for (const id of remove) expect(p.bloatware[id], id).toBe('remove');
    for (const id of keep) expect(p.bloatware[id], id).toBe('keep');
    expect(p.bloatware.MailCalendar).toBe('untouched');
    expect(Object.values(p.bloatware).filter((v) => v === 'remove')).toHaveLength(remove.length);
  });

  it('returns independent copies (reset cannot be corrupted by edits)', () => {
    const a = ownerDefaults();
    a.accounts.personName = 'Changed';
    a.bloatware.Calculator = 'remove';
    expect(ownerDefaults().accounts.personName).toBe('owner');
    expect(ownerDefaults().bloatware.Calculator).toBe('keep');
  });
});

describe('import/export', () => {
  const edited = () => {
    const p = ownerDefaults();
    p.accounts.personName = 'Zoë';
    p.accounts.password = 'pw';
    p.accounts.autoLogon = 'firstLogonOnly';
    p.wifi = { ...p.wifi, mode: 'parameters', ssid: 'Net', password: 'wifipassword' };
    p.scripts.firstLogon.push({ id: 's1', name: 'Hello', type: 'ps1', enabled: true, content: "Write-Host 'hi & bye'" });
    p.scripts.system.push({ id: 's2', name: '', type: 'cmd', enabled: false, content: 'echo off' });
    p.advancedXml.components.push({ id: 'c1', enabled: true, component: 'Microsoft-Windows-TCPIP', pass: 'specialize', markup: '<IcmpRedirectsEnabled>false</IcmpRedirectsEnabled>' });
    p.bloatware.Calculator = 'remove';
    p.desktop.icons.ThisPC = true;
    p.applications.selection.added.push({ packageIdentifier: 'Git.Git', source: 'winget', displayName: 'Git', version: '', scope: '' });
    p.applications.selection.selectedProfiles = ['developer'];
    p.additionalSoftware.items.push({ id: 'a1', name: 'Tool', publisher: 'Pub', downloadUrl: 'https://example.org/tool', installerType: 'exe', fileName: 'tool.exe', sha256: '', silentArgs: '/S', prerequisites: '', interaction: 'unknown', manualSupply: true, license: 'Freeware', redistribution: 'unknown', execution: 'manual', notes: '' });
    return p;
  };

  it('round-trips every field when secrets are included', () => {
    const p = edited();
    const r = importProfile(exportProfile(p, { includeSecrets: true }));
    expect(r.errors).toEqual([]);
    expect(r.profile).toEqual(p);
  });

  it('strips passwords by default and round-trips everything else', () => {
    const p = edited();
    const json = exportProfile(p);
    expect(json).not.toContain('wifipassword');
    expect(json).not.toMatch(/"password": "pw"/);
    const r = importProfile(json);
    expect(r.profile).toEqual(stripSecrets(p));
    expect(hasSecrets(p)).toBe(true);
    expect(hasSecrets(r.profile!)).toBe(false);
  });

  it('owner defaults contain no secrets', () => {
    expect(hasSecrets(ownerDefaults())).toBe(false);
  });

  it('fills missing fields from owner defaults with a warning', () => {
    const r = importProfile(JSON.stringify({ schemaVersion: 1, accounts: { personName: 'Kim' }, bloatware: { Calculator: 'remove' } }));
    expect(r.errors).toEqual([]);
    expect(r.profile!.accounts.personName).toBe('Kim');
    // A field an older file does not have keeps the default of its time (schema 12 migration), not the new one.
    expect(r.profile!.accounts.autoLogon).toBe('persistent');
    expect(r.profile!.bloatware.Calculator).toBe('remove');
    expect(r.profile!.bloatware.Clipchamp).toBe('remove');
    expect(r.warnings.join(' ')).toMatch(/Filled \d+ missing field/);
  });

  it('reports field-level errors for wrong types, enums and unknown keys', () => {
    const r = importProfile(JSON.stringify({ ...ownerDefaults(), taskbar: { ...ownerDefaults().taskbar, search: 'giant' }, accounts: { ...ownerDefaults().accounts, autoLogon: true, extra: 1 } }));
    expect(r.profile).toBeUndefined();
    const paths = r.errors.map((e) => e.path);
    expect(paths).toContain('taskbar.search');
    expect(paths).toContain('accounts.autoLogon');
    expect(r.errors.some((e) => e.path === 'accounts' && /extra/.test(e.message))).toBe(true);
  });

  it('rejects disk automation smuggled in via diskMode', () => {
    const r = importProfile(JSON.stringify({ ...ownerDefaults(), setup: { ...ownerDefaults().setup, diskMode: 'wipeDisk0' } }));
    expect(r.errors.map((e) => e.path)).toContain('setup.diskMode');
  });

  it('rejects non-JSON, non-objects, missing and future schema versions', () => {
    expect(importProfile('{').errors[0]!.message).toMatch(/Not valid JSON/);
    expect(importProfile('[]').errors[0]!.message).toMatch(/object/);
    expect(importProfile('{"setup":{}}').errors[0]!.message).toMatch(/schemaVersion/);
    expect(importProfile(JSON.stringify({ schemaVersion: SCHEMA_VERSION + 1 })).errors[0]!.message).toMatch(/newer/);
  });
});

describe('migrations', () => {
  it('runs registered migrations in order and records notes', () => {
    const r = migrate(
      { schemaVersion: 1, a: 1 },
      { 1: (v) => ({ value: { ...v, b: 2 }, note: 'added b' }), 2: (v) => ({ value: { ...v, c: 3 } }) },
      3,
    );
    expect(r).toEqual({ ok: true, value: { schemaVersion: 3, a: 1, b: 2, c: 3 }, notes: ['added b'] });
  });

  it('fails when a step is missing', () => {
    expect(migrate({ schemaVersion: 1 }, {}, 2)).toEqual({ ok: false, error: 'No migration from schema version 1 to 2.' });
  });

  it('is a no-op for the current version', () => {
    const r = migrate({ schemaVersion: SCHEMA_VERSION, x: 1 });
    expect(r).toEqual({ ok: true, value: { schemaVersion: SCHEMA_VERSION, x: 1 }, notes: [] });
  });
});
