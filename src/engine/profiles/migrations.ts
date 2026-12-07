import { SCHEMA_VERSION } from '../schema/profile';
import { normalizeId, WINGET_ID } from '../applications/ids';

/**
 * Schema migrations. `MIGRATIONS[n]` upgrades a version-n object to version n+1. Add entries here
 * (and tests) whenever `SCHEMA_VERSION` is bumped. Fields a migration leaves out are filled from
 * owner defaults by the importer.
 */
export type Migration = (input: Record<string, unknown>) => { value: Record<string, unknown>; note?: string };

const isObj = (v: unknown): v is Record<string, unknown> => typeof v === 'object' && v !== null && !Array.isArray(v);

export const MIGRATIONS: Record<number, Migration> = {
  // v2 adds Windows Update automation. Profiles saved before it existed keep generating the same
  // answer file, so the engine starts disabled for them.
  1: (input) => {
    if ('windowsUpdate' in input) return { value: input };
    return {
      value: { ...input, windowsUpdate: { enabled: false } },
      note: 'Windows Update automation (added in schema version 2) is turned off for this older profile. Turn it on under "Windows Update automation" if you want it.',
    };
  },

  // v3 adds application provisioning. The selection starts empty, so the answer file is unchanged.
  // The old record-only `deferred.wingetPackages` list moves into an unselected custom profile:
  // kept, but never installed until someone selects it.
  2: (input) => {
    const value = { ...input };
    const deferred = isObj(value.deferred) ? { ...value.deferred } : undefined;
    const legacy = deferred && Array.isArray(deferred.wingetPackages) ? deferred.wingetPackages.filter((x): x is string => typeof x === 'string') : [];
    if (deferred) {
      delete deferred.wingetPackages;
      value.deferred = deferred;
    }
    if ('applications' in value || legacy.length === 0) return { value };

    // WinGet identifiers are case-insensitive: keep the first spelling of each.
    const byKey = new Map<string, string>();
    for (const id of legacy.map((x) => normalizeId('winget', x))) if (!byKey.has(id.toLowerCase())) byKey.set(id.toLowerCase(), id);
    const ids = [...byKey.values()];
    const valid = ids.filter((id) => WINGET_ID.test(id));
    value.applications = {
      selection: {
        profiles: [
          ...structuredClone(V3_BUILTIN_PROFILES),
          {
            id: 'imported-legacy',
            name: 'Imported from an older profile',
            category: 'custom',
            description: 'Package IDs recorded by Milestone 1 (deferred.wingetPackages). Not selected: select this profile to install them.',
            builtin: false,
            inherits: [],
            packages: valid.map((id) => ({ packageIdentifier: id, source: 'winget', displayName: id, version: '', scope: '' })),
          },
        ],
        selectedProfiles: [],
        added: [],
        removed: [],
      },
    };
    const dropped = ids.length - valid.length;
    return {
      value,
      note: `${valid.length} WinGet package ID(s) from this older profile were moved to the unselected profile "Imported from an older profile" under Application provisioning${dropped ? `; ${dropped} invalid ID(s) were dropped` : ''}. Nothing is installed unless you select it.`,
    };
  },

  // v4 (Phase 4.2): built-in application profiles become read-only templates from the catalog data,
  // the selection gains device answers, and new deployments start with Core Essentials. An older
  // profile keeps producing the same answer file: Core Essentials is NOT added, the empty v3
  // built-ins are dropped (and unticked), and a v3 built-in that someone had filled becomes a
  // custom profile with the same packages, ticked if it was.
  3: (input) => {
    const value = { ...input };
    const apps = isObj(value.applications) ? { ...value.applications } : {};
    const sel = isObj(apps.selection) ? { ...apps.selection } : {};
    const profiles = Array.isArray(sel.profiles) ? sel.profiles.filter(isObj) : [];
    const selected = Array.isArray(sel.selectedProfiles) ? sel.selectedProfiles.filter((x): x is string => typeof x === 'string') : [];
    const kept: Record<string, unknown>[] = [];
    const renamed = new Map<string, string | null>();
    const converted: string[] = [];
    for (const p of profiles) {
      if (p.builtin !== true) {
        kept.push(p);
        continue;
      }
      const packages = Array.isArray(p.packages) ? p.packages : [];
      const inherits = Array.isArray(p.inherits) ? p.inherits : [];
      if (packages.length === 0 && inherits.length === 0) {
        renamed.set(String(p.id), null);
        continue;
      }
      const id = `${String(p.id).slice(0, 40)}-saved`;
      renamed.set(String(p.id), id);
      converted.push(String(p.name));
      kept.push({ ...p, id, name: `${String(p.name)} (from an older profile)`.slice(0, 80), builtin: false, category: 'custom' });
    }
    const remap = (ids: unknown[]) => ids.flatMap((x) => (typeof x === 'string' && renamed.has(x) ? (renamed.get(x) ? [renamed.get(x)!] : []) : typeof x === 'string' ? [x] : []));
    for (const p of kept) if (Array.isArray(p.inherits)) p.inherits = remap(p.inherits);
    value.applications = {
      ...apps,
      selection: {
        ...sel,
        profiles: kept,
        selectedProfiles: remap(selected),
        devices: { phone: 'none', ipad: false, extraIphone: false, androidTablet: false },
        added: Array.isArray(sel.added) ? sel.added : [],
        removed: Array.isArray(sel.removed) ? sel.removed : [],
      },
    };
    const notes = ['Core Essentials (Chrome, VLC, 7-Zip, TeraCopy, RustDesk, Bitwarden and the Visual C++ runtimes) is not selected for this older profile, so it installs the same applications as before. Tick "Core Essentials" under Applications to add it.'];
    if (converted.length) notes.push(`Built-in profiles are now fixed templates; your filled-in ${converted.map((n) => `"${n}"`).join(', ')} became custom profile(s) "… (from an older profile)" with the same packages.`);
    return { value, note: notes.join(' ') };
  },

  // v5 (Phase 8) adds hardware-aware driver provisioning. New deployments start with it on; an
  // older profile keeps the deployment it produced, so the stage starts off for it.
  4: (input) => {
    if (isObj(input.drivers)) return { value: input };
    return {
      value: { ...input, drivers: { enabled: false } },
      note: 'Hardware-aware driver provisioning (added in schema version 5) is turned off for this older profile, so it produces the same deployment as before. Turn it on under "Hardware & Drivers" if you want it.',
    };
  },

  // v6 (Phase 9) adds deployment verification and health reports. New deployments verify
  // themselves; an older profile keeps the package it produced (no health engine), and its
  // explicit Windows Update driver policy is kept as it was.
  5: (input) => {
    if (isObj(input.health)) return { value: input };
    return {
      value: { ...input, health: { enabled: false } },
      note: 'Deployment verification and health reports (added in schema version 6) are turned off for this older profile, so it produces the same deployment as before. Turn them on under "Verification & Health" if you want them.',
    };
  },

  // v7 splits the combined Windows 11 requirements bypass (TPM, Secure Boot, RAM) into separate
  // TPM, CPU and Secure Boot options. A profile that had it on keeps the TPM and Secure Boot bypasses.
  6: (input) => {
    const setup = isObj(input.setup) ? { ...input.setup } : undefined;
    if (!setup || !('bypassRequirementsCheck' in setup)) return { value: input };
    const on = setup.bypassRequirementsCheck === true;
    delete setup.bypassRequirementsCheck;
    Object.assign(setup, { bypassTpmCheck: on, bypassCpuCheck: false, bypassSecureBootCheck: on });
    return {
      value: { ...input, setup },
      note: on ? 'The Windows 11 requirements bypass is now three separate options. This profile keeps the TPM and Secure Boot bypasses; the RAM check is no longer bypassed, and the CPU bypass is off. Change them under "Setup, region & edition".' : undefined,
    };
  },

  // v8 adds the read-only deployment monitor (an HTTP status page). An older profile keeps the
  // package it produced: the monitor is off and never reachable from the network.
  7: (input) => {
    if (isObj(input.monitoring)) return { value: input };
    return {
      value: { ...input, monitoring: { enabled: false, lanAccess: false } },
      note: 'The deployment monitor (added in schema version 8) is turned off for this older profile. Turn it on under "Verification & Health" if you want to follow the deployment from another device.',
    };
  },

  // v9 adds optional Office LTSC and the activation preferences. An older profile installs no
  // Office and activates nothing, so its package is unchanged.
  8: (input) => ({
    value: {
      ...input,
      office: isObj(input.office) ? input.office : { product: 'none', removeMsiOffice: false },
      activation: isObj(input.activation) ? input.activation : { windows: 'none', windowsMethod: 'digitalLicense', windowsKmsHost: '', office: 'none', officeMethod: 'kms', officeKmsHost: '' },
    },
  }),

  // v10 separates Windows and .NET Framework preview updates from the other optional updates
  // ("Install preview updates"). Up to schema 9 "Optional and preview updates" covered both, so an
  // older profile keeps exactly what it installed: previews follow its optionalUpdates choice.
  9: (input) => {
    if (!isObj(input.windowsUpdate) || typeof input.windowsUpdate.previewUpdates === 'boolean') return { value: input };
    const previews = input.windowsUpdate.optionalUpdates !== 'skip';
    return {
      value: { ...input, windowsUpdate: { ...input.windowsUpdate, previewUpdates: previews } },
      note: previews ? undefined : 'Preview updates (separate from the other optional updates since schema version 10) stay off for this profile, as before.',
    };
  },

  // v11: the built-in application profiles were rebuilt (revision 2). An older profile keeps the
  // revision-1 definitions, so it selects exactly the applications it did before; adopting the new
  // defaults is an explicit button under Applications. Saved custom profiles whose id is now a
  // built-in id get a free id, and every reference to them follows.
  10: (input) => {
    const apps = isObj(input.applications) ? { ...input.applications } : undefined;
    const sel = apps && isObj(apps.selection) ? { ...apps.selection } : undefined;
    if (!apps || !sel) return { value: input };
    if (sel.profileRevision === undefined) sel.profileRevision = 1;
    const custom = Array.isArray(sel.profiles) ? (sel.profiles as unknown[]).filter(isObj) : [];
    const taken = new Set<string>([...V11_NEW_BUILTIN_IDS, ...custom.map((p) => String(p.id))]);
    const renamed = new Map<string, string>();
    for (const id of V11_NEW_BUILTIN_IDS) {
      if (!custom.some((p) => p.id === id)) continue;
      let n = 2;
      while (taken.has(`${id}-${n}`)) n++;
      renamed.set(id, `${id}-${n}`);
      taken.add(`${id}-${n}`);
    }
    if (renamed.size) {
      const map = (v: unknown) => (typeof v === 'string' ? (renamed.get(v) ?? v) : v);
      sel.profiles = (sel.profiles as unknown[]).map((p) => (isObj(p) ? { ...p, id: map(p.id), inherits: Array.isArray(p.inherits) ? p.inherits.map(map) : p.inherits } : p));
      if (Array.isArray(sel.selectedProfiles)) sel.selectedProfiles = sel.selectedProfiles.map(map);
      if (isObj(sel.addedWith)) sel.addedWith = Object.fromEntries(Object.entries(sel.addedWith).map(([k, v]) => [k, Array.isArray(v) ? v.map(map) : v]));
    }
    return {
      value: { ...input, applications: { ...apps, selection: sel } },
      note: `The built-in application profiles were rebuilt (Core Essentials, Gamer, Student / Office, Remote Support and others). This older profile keeps the applications its profiles selected before; choose "Use the new profile defaults" under Applications to adopt them.${renamed.size ? ` Saved profile id(s) ${[...renamed].map(([a, b]) => `"${a}" → "${b}"`).join(', ')} were renamed because they are now built-in profile ids.` : ''}`,
    };
  },

  // v12 (deployment experience): device type and touchscreen, the network connection, automatic
  // sign-in for the deployment only, temporary sleep prevention, Start / File Explorer recent-item
  // options and the reusable profile in the ZIP. Every new field is set here, so the importer never
  // fills them with the new factory defaults: an older profile generates what it generated before
  // (same computer name, same Start and Explorer behaviour, same sign-in). The one addition is the
  // temporary sleep prevention, which changes nothing after the deployment.
  11: (input) => {
    const value: Record<string, unknown> = { ...input };
    const notes: string[] = [];
    // The owner defaults schema 12 changed: a profile that never recorded one of these (saved before
    // the field existed) keeps the earlier default instead of being filled with the new one.
    for (const [section, fields] of Object.entries(V12_PREVIOUS_DEFAULTS)) {
      const cur = isObj(value[section]) ? { ...(value[section] as Record<string, unknown>) } : {};
      for (const [k, v] of Object.entries(fields)) if (cur[k] === undefined) cur[k] = v;
      value[section] = cur;
    }
    if (isObj(value.accounts)) {
      const a = { ...value.accounts };
      if (a.deviceType === undefined) a.deviceType = 'unspecified';
      if (a.touchscreen === undefined) a.touchscreen = 'unspecified';
      value.accounts = a;
    }
    if (isObj(value.system)) {
      const s = { ...value.system };
      if (s.preventSleepDuringDeployment === undefined) {
        s.preventSleepDuringDeployment = true;
        notes.push('Sleep is now prevented while the deployment runs (a temporary power scheme, restored when it finishes or stops); turn it off under System if this computer must keep its own power settings during the deployment.');
      }
      value.system = s;
    }
    if (isObj(value.explorer)) value.explorer = { hideRecentInHome: false, hideFrequentFolders: false, ...value.explorer };
    if (isObj(value.start)) value.start = { hideRecentFiles: false, hideRecommendations: false, hideRecentlyAddedApps: false, ...value.start };
    if (isObj(value.wifi)) {
      const w = value.wifi;
      const connection = w.connection ?? (w.mode === 'parameters' || w.mode === 'profileXml' ? 'wifi' : 'unspecified');
      value.wifi = { connection, ...w };
      if (connection === 'unspecified') notes.push('Choose how this computer connects during installation (Ethernet, Wi-Fi or no network) under Network; until then the review warns that no connection is configured.');
    }
    if (isObj(value.output)) value.output = { profileSecrets: 'omit', ...value.output };
    return { value, note: notes.length ? notes.join(' ') : undefined };
  },

  // v13 (consolidated release): automatic display scaling after the graphics drivers, and a custom
  // taskbar layout. An older profile keeps what it generated before: display scaling stays off
  // (it changes how the installed computer looks) until it is turned on under Hardware & Drivers.
  12: (input) => {
    const value: Record<string, unknown> = { ...input };
    let note: string | undefined;
    if (!isObj(value.display)) {
      value.display = { optimizeScaling: false, rule: 'recommended', fixedPercent: 125 };
      note = 'Automatic display scaling (new) is off for this profile, so the installed computer keeps the scaling Windows chooses as before; turn it on under Hardware & Drivers › Display scaling.';
    }
    if (isObj(value.taskbar)) value.taskbar = { customLayoutXml: '', ...value.taskbar };
    return { value, note };
  },

  // v14 (final defaults): more recent-activity surfaces, the All apps view, a minimal pinned layout and
  // the virtual printers. An older profile keeps what it generated before: every new option starts at
  // the Windows default (nothing written), and the values the profile already had stay as they were.
  13: (input) => {
    const value: Record<string, unknown> = { ...input };
    if (isObj(value.start)) value.start = { hideMostUsedApps: false, hideRecommendedSection: false, allAppsView: 'windowsDefault', ...value.start };
    if (isObj(value.privacy)) value.privacy = { disableSearchHistory: false, disableActivityHistory: false, ...value.privacy };
    if (isObj(value.system)) value.system = { removePrintToPdf: false, removeOneNotePrinter: false, ...value.system };
    return {
      value,
      note: 'New in this version and left off for this profile, so it generates what it did before: more recent-activity settings (most used apps, search history, activity history), the Start menu All apps view (List), and removing the Microsoft Print to PDF and OneNote virtual printers. Turn them on under Privacy, Start menu and System tweaks, or with "Disable Windows recent activity everywhere". One fix applies to every profile: with a Wi-Fi network configured, Windows Setup no longer shows its network page (the network is still added automatically).',
    };
  },

  // v15 (final refinements): five essential pins, XPS Document Writer, Print and Document Services
  // components, Windows optional features (Virtual Machine Platform, WSL), the system drive label and
  // OneNote excluded from Office. An older profile generates what it did before: everything new is
  // unchanged / off; a saved pinned layout (minimal = Edge and Settings) keeps its meaning.
  14: (input) => {
    const value: Record<string, unknown> = { ...input };
    const u = 'unchanged';
    if (isObj(value.system))
      value.system = {
        removeXpsWriter: false,
        printFeatures: { internetPrinting: u, lpdService: u, lprPortMonitor: u, faxAndScan: u },
        optionalFeatures: { virtualMachinePlatform: u, windowsSubsystemForLinux: u, remoteDifferentialCompression: u, smbDirect: u, workFoldersClient: u },
        systemDriveLabel: '',
        ...value.system,
      };
    if (isObj(value.office)) value.office = { excludeOneNote: false, ...value.office };
    if (isObj(value.setup)) value.setup = { showSetupStatus: false, ...value.setup };
    return {
      value,
      note: 'New in this version and left unchanged for this profile, so it generates what it did before: the five essential Start pins (Edge, Settings, Control Panel, Microsoft Store, File Explorer), removing the Microsoft XPS Document Writer, optional Print and Document Services components, Windows optional features (Virtual Machine Platform and WSL are on in new profiles), the "Windows SSD" system drive label, leaving OneNote out of Office, and the WDB status line in the setup windows. Turn them on under Start menu, Printers & peripherals, Windows optional features, Setup and Office.',
    };
  },

  // v16 (post-deployment 5): Windows Update lifecycle until finalization with scheduled re-searches,
  // the "resolve missing drivers" policy and concurrent application coordination. An older profile
  // keeps generating what it did before: a single Windows Update run, its driver choice unchanged,
  // applications after Windows Update.
  15: (input) => {
    const value: Record<string, unknown> = { ...input };
    if (isObj(value.windowsUpdate)) value.windowsUpdate = { lifecycle: 'singleRun', recheckIntervalHours: 3, ...value.windowsUpdate };
    // .NET Framework 3.5 became a Windows optional feature (it left the application catalog): unchanged.
    if (isObj(value.system) && isObj(value.system.optionalFeatures)) value.system = { ...value.system, optionalFeatures: { netFx3: 'unchanged', ...value.system.optionalFeatures } };
    return {
      value,
      note: 'New in this version and left unchanged for this profile, so it generates what it did before: Windows Update kept open for the whole deployment (searches again after restarts, every few hours and a final search before the deployment finishes), the "Resolve missing and necessary drivers" policy, and installing everyday applications while Windows Update is still working. Turn them on under Windows Update automation and Applications.',
    };
  },

  // v17 (Start Menu Organizer 1.0): new. An older profile generates what it did before: the organizer
  // is off (its cleanup settings take the owner values, but nothing runs until it is turned on).
  16: (input) => {
    const value: Record<string, unknown> = { ...input };
    if (!isObj(value.startMenuOrganizer)) {
      value.startMenuOrganizer = {
        enabled: false, mode: 'flatten', grouping: 'category',
        removeUninstallers: true, removeDocumentation: true, removeWebsiteLinks: true, removePromotional: true, removeLicenseReadme: true, removeReleaseNotes: true,
        removeDuplicates: true, flattenSingleAppFolders: true, flattenPublisherFolders: true, removeEmptyFolders: true, simplifyNames: true, removePublisherPrefixes: true,
        preserveCollections: true, aggressiveCleanup: false, sortPrefix: '', categoryNames: {},
      };
    }
    return {
      value,
      note: 'New in this version and left off for this profile, so it generates what it did before: the Start Menu Organizer (removes uninstaller, manual and publisher-link shortcuts, flattens redundant folders, optionally organizes applications into folders; installed applications are never removed). Turn it on under Start menu.',
    };
  },

  // v18 (Startup Application Cleanup 1.0): new. An older profile generates what it did before: off.
  17: (input) => {
    const value: Record<string, unknown> = { ...input };
    if (!isObj(value.startupCleanup)) value.startupCleanup = { enabled: false, exceptions: '' };
    // The Wi-Fi password confirmation (new): an older profile's password counts as confirmed.
    if (isObj(value.wifi) && typeof value.wifi.passwordConfirm !== 'string') value.wifi = { ...value.wifi, passwordConfirm: typeof value.wifi.password === 'string' ? value.wifi.password : '' };
    return {
      value,
      note: 'New in this version and left off for this profile, so it generates what it did before: disabling ordinary applications at Windows startup (Discord, Steam, cloud sync clients …; Windows Security, the active antivirus, hardware helpers and accessibility stay; nothing is deleted). Turn it on under Start menu › Startup applications. One check is stricter: Wi-Fi chosen as the connection without a configured network is now an error (it was a warning); enter the network, or choose Ethernet or "No network".',
    };
  },
  18: (input) => {
    const value: Record<string, unknown> = { ...input };
    if (isObj(value.setup) && typeof value.setup.bitLockerWithoutTpm !== 'boolean') value.setup = { ...value.setup, bitLockerWithoutTpm: false };
    if (isObj(value.start) && typeof value.start.suppressNewAppLabels !== 'boolean') value.start = { ...value.start, suppressNewAppLabels: false };
    return {
      value,
      note: 'New in this version and left off for this profile, so it generates what it did before: allowing BitLocker without a compatible TPM (a policy only; nothing is encrypted) under Setup › Drive encryption, and the best-effort "New" label suppression in Start.',
    };
  },
  // v20 (consistent folder views): new. An older profile generates what it did before: both off.
  19: (input) => {
    const value: Record<string, unknown> = { ...input };
    if (isObj(value.explorer)) {
      const e = value.explorer;
      value.explorer = { ...e, disableAutoGrouping: typeof e.disableAutoGrouping === 'boolean' ? e.disableAutoGrouping : false, disableFolderTypeDiscovery: typeof e.disableFolderTypeDiscovery === 'boolean' ? e.disableFolderTypeDiscovery : false };
    }
    return {
      value,
      note: 'New in this version and left off for this profile, so it generates what it did before: File Explorer folder views without automatic grouping, and without automatic folder type detection. Turn them on under File Explorer › Folder views.',
    };
  },
};

/** Owner defaults before schema 12 for the values schema 12 changed (Owner-default (3)). */
const V12_PREVIOUS_DEFAULTS: Record<string, Record<string, unknown>> = {
  setup: { bypassNetworkCheck: false, keepSensitiveFiles: false },
  accounts: { autoLogon: 'persistent' },
  system: { deleteWindowsOld: false },
  explorer: { hiddenFiles: 'hideAll', showEndTask: false },
  taskbar: { icons: 'default' },
  start: { pinsMode: 'default' },
  bloatware: {
    BingSearch: 'untouched', Camera: 'keep', Clock: 'keep', Copilot: 'untouched', Cortana: 'untouched', MailCalendar: 'keep', Office365: 'untouched',
    Outlook: 'untouched', RdpClient: 'untouched', Recall: 'untouched', Solitaire: 'keep', StickyNotes: 'keep', ToDo: 'keep', WindowsMediaPlayer: 'untouched', ZuneMusic: 'keep',
  },
};

/** Built-in profile ids that first appeared in revision 2 (schema version 11). */
const V11_NEW_BUILTIN_IDS = ['student-office', 'remote-support'];

/** The six (empty) built-in profiles of schema version 3, for the v2→v3 step. */
const V3_BUILTIN_PROFILES = [
  ['everyday', 'Everyday Essentials', 'everyday', 'Browsers, email, documents, PDFs, photo viewing and basic productivity for home users.'],
  ['gaming', 'Gaming', 'gaming', 'Game launchers, library managers and optional emulator frontends.'],
  ['developer', 'Developer / Power User', 'developer', 'Editors, terminals, Git, virtualization, networking and related tools.'],
  ['laptop', 'Laptop', 'laptop', 'Battery-management and optional manufacturer utilities for portable devices.'],
  ['touch', 'Touchscreen / 2-in-1', 'touch', 'Pen, handwriting, note-taking and touch-oriented apps for convertibles.'],
  ['custom', 'Custom', 'custom', 'Any combination you choose.'],
].map(([id, name, category, description]) => ({ id, name, category, description, builtin: true, inherits: [], packages: [] }));

export type MigrateResult =
  | { ok: true; value: Record<string, unknown>; notes: string[] }
  | { ok: false; error: string };

export function migrate(
  input: Record<string, unknown>,
  migrations: Record<number, Migration> = MIGRATIONS,
  target: number = SCHEMA_VERSION,
): MigrateResult {
  const version = input.schemaVersion;
  if (typeof version !== 'number' || !Number.isInteger(version) || version < 1) {
    return { ok: false, error: 'Missing or invalid "schemaVersion"; this does not look like a Windows Deployment Builder profile.' };
  }
  if (version > target) {
    return { ok: false, error: `This file was saved by a newer version of Windows Deployment Builder (profile schema ${version}; this page supports up to ${target}). Reload the page to get the latest version, then import it again.` };
  }
  let value = structuredClone(input);
  const notes: string[] = [];
  for (let v = version; v < target; v++) {
    const step = migrations[v];
    if (!step) return { ok: false, error: `No migration from schema version ${v} to ${v + 1}.` };
    const result = step(value);
    value = { ...result.value, schemaVersion: v + 1 };
    if (result.note) notes.push(result.note);
  }
  return { ok: true, value, notes };
}
