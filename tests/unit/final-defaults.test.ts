import { describe, expect, it } from 'vitest';
import { generate } from '../../src/engine/pipeline';
import { exportProfile, importProfile, ownerDefaults } from '../../src/engine/profiles';
import { migrate } from '../../src/engine/profiles/migrations';
import { SCHEMA_VERSION, type Profile } from '../../src/engine/schema/profile';
import { buildDeploymentPackage, buildManifest, packageFiles, PROFILE_FILE_NAME } from '../../src/engine/deployment';
import { readZip } from '../../src/engine/deployment/zip';
import { reviewSummary } from '../../src/engine/quick';
import { RECENT_ACTIVITY_SETTINGS, recentActivityChecks, recentActivityExceptions, recentActivityState, setRecentActivity } from '../../src/engine/recent-activity';
import { EXPERIENCE_SCRIPT, experienceActive } from '../../src/engine/experience';
import { MINIMAL_PINS, startPinsJson } from '../../src/features/start';
import { setConnection } from '../../src/features/wifi';
import { bulkCatalogPlan, bulkSummary, clearAllSelection, selectAllEligible } from '../../src/engine/applications/bulk';
import { CATALOG, catalogEntryById, catalogRef, entryKey, isManual } from '../../src/engine/applications/catalog';
import { installable, resolveSelection } from '../../src/engine/applications/selection';
import { removePackage } from '../../src/engine/applications/profiles';
import { reviewInstall } from '../../src/engine/applications/review';
import { applicationsConfig } from '../../src/engine/applications';
import { ENGINE_RELEASE } from '../../src/engine/release';
import { engineConfig } from '../../src/engine/windows-update';
import { healthConfig } from '../../src/engine/health';
import { component, embedded, find, generateOk } from './helpers';
import { textContent } from '../../src/engine/xml/tree';
import experienceSource from '../../src/engine/deployment/scripts/WindowsExperience.ps1?raw';

const named = (fn: (p: Profile) => void = () => {}) => {
  const p = ownerDefaults();
  p.accounts.personName = 'Joe';
  fn(p);
  return p;
};
const files = (p: Profile) => embedded(generateOk(p).root);
const oobe = (p: Profile, name: string) => {
  const el = find(component(generateOk(p).root, 'oobeSystem', 'Microsoft-Windows-Shell-Setup')!, `OOBE/${name}`);
  return el ? textContent(el) : undefined;
};

describe('schema 14 factory defaults', () => {
  it('new profiles: the requested Start, recent-activity, printer, update and driver defaults', () => {
    const p = ownerDefaults();
    expect(SCHEMA_VERSION).toBeGreaterThanOrEqual(15);
    expect(p.schemaVersion).toBe(SCHEMA_VERSION);
    expect(p.start).toMatchObject({ pinsMode: 'essentials', allAppsView: 'list', hideRecentFiles: true, hideRecentlyAddedApps: true, hideRecommendations: true, hideMostUsedApps: true, hideRecommendedSection: false });
    expect(p.explorer).toMatchObject({ hideRecentInHome: true, hideFrequentFolders: true });
    expect(p.privacy).toMatchObject({ disableSearchHistory: true, disableActivityHistory: true });
    expect(p.system).toMatchObject({ removePrintToPdf: true, removeOneNotePrinter: true });
    expect(p.bloatware.GetStarted).toBe('remove');
    expect(p.windowsUpdate).toMatchObject({ enabled: true, optionalUpdates: 'install', previewUpdates: true, microsoftUpdate: false, drivers: 'resolveMissing' }); // schema 16
    expect(p.security.disableInsiderBuilds).toBe(false); // Insider enrollment prevention: not configured
    expect(p.updates.excludeDrivers).toBe(false); // Windows' own driver servicing is never blocked
    expect(p.drivers.enabled).toBe(false);
    expect(p.wifi.mode).toBe('skip');
    expect(recentActivityState(p)).toBe('all');
  });

  it('an older (schema 13) profile keeps every explicit value and gets the new options off: what it generates does not change', () => {
    const before = named((q) => {
      q.start.pinsMode = 'default';
      q.wifi.mode = 'skip';
      Object.assign(q.explorer, { hideRecentInHome: false, hideFrequentFolders: false });
      q.drivers.enabled = true;
      q.windowsUpdate.drivers = 'followPolicy';
    });
    const raw = JSON.parse(exportProfile(before)) as { schemaVersion: number; start: Record<string, unknown>; privacy: Record<string, unknown>; system: Record<string, unknown> };
    raw.schemaVersion = 13;
    for (const k of ['hideMostUsedApps', 'hideRecommendedSection', 'allAppsView']) delete raw.start[k];
    for (const k of ['disableSearchHistory', 'disableActivityHistory']) delete raw.privacy[k];
    for (const k of ['removePrintToPdf', 'removeOneNotePrinter']) delete raw.system[k];
    // Nor the schema 15 fields (a schema 13 export never had them).
    for (const k of ['removeXpsWriter', 'printFeatures', 'optionalFeatures', 'systemDriveLabel']) delete raw.system[k];
    delete (raw as unknown as { office: Record<string, unknown> }).office.excludeOneNote;
    delete (raw as unknown as { setup: Record<string, unknown> }).setup.showSetupStatus;
    const m = migrate(raw);
    expect(m.ok).toBe(true);
    if (!m.ok) return;
    expect(m.notes.join(' ')).toMatch(/left off for this profile, so it generates what it did before/);
    const back = importProfile(JSON.stringify(raw));
    expect(back.errors).toEqual([]);
    const p = back.profile!;
    expect(p.start).toMatchObject({ pinsMode: 'default', allAppsView: 'windowsDefault', hideMostUsedApps: false, hideRecommendedSection: false });
    expect(p.privacy).toMatchObject({ disableSearchHistory: false, disableActivityHistory: false });
    expect(p.system).toMatchObject({ removePrintToPdf: false, removeOneNotePrinter: false });
    expect(p.drivers.enabled).toBe(true);
    expect(p.windowsUpdate.drivers).toBe('followPolicy');
    const f = files(p);
    expect(f.get('DefaultUser.ps1') ?? '').not.toMatch(/AllAppsViewMode|Start_TrackProgs|IsDeviceSearchHistoryEnabled/);
    expect(f.get('Specialize.ps1') ?? '').not.toMatch(/PublishUserActivities/);
    expect(f.has('SetStartPins.ps1')).toBe(false);
    expect(experienceActive(p, true)).toBe(false);
  });
});

describe('Start menu: Pinned, Recent and All', () => {
  it('Pinned (minimal layout, schema 14): Microsoft Edge and Settings only, applied once (applyOnce), the documented Microsoft Learn entries', () => {
    const json = JSON.parse(startPinsJson({ ...ownerDefaults().start, pinsMode: 'minimal' })!) as { applyOnce: boolean; pinnedList: unknown[] };
    expect(json.applyOnce).toBe(true);
    expect(json.pinnedList).toEqual(MINIMAL_PINS);
    expect(JSON.stringify(json)).not.toMatch(/Store|Xbox|TikTok|Instagram|Solitaire|Spotify/i);
    expect(files(named()).get('SetStartPins.ps1')).toContain('"applyOnce":true');
    // Older builds ignore applyOnce: the deployment removes the pin value at its end, so pins are never enforced.
    expect(buildManifest(named()).manifest.experience).toMatchObject({ startPinsOneTime: true });
  });

  it('empty and custom layouts are written exactly as before schema 14 and are never removed; only minimal is one-time', () => {
    const s = ownerDefaults().start;
    expect(startPinsJson({ ...s, pinsMode: 'custom', pinsJson: ' {"pinnedList":[]} ' })).toBe('{"pinnedList":[]}');
    expect(startPinsJson({ ...s, pinsMode: 'empty' })).toBe('{"pinnedList":[]}');
    expect(startPinsJson({ ...s, pinsMode: 'default' })).toBeNull();
    for (const mode of ['empty', 'custom', 'default'] as const) {
      const p = named((q) => Object.assign(q.start, { pinsMode: mode, pinsJson: '{"pinnedList":[]}' }));
      expect(buildManifest(p).manifest.experience?.startPinsOneTime, mode).toBe(false);
    }
    // The pin value is removed only on builds that ignore applyOnce (before 26100.4770, KB5062660).
    expect(experienceSource).toMatch(/\$b -gt 26100 -or \(\$b -eq 26100 -and \[int\] \$Os\.ubr -ge 4770\)/);
  });

  it('Recent off: every supported per-user toggle, no enforced section policy unless chosen', () => {
    const du = files(named()).get('DefaultUser.ps1')!;
    for (const v of ['Start_TrackDocs', 'Start_IrisRecommendations', 'Start_TrackProgs', 'ShowFrequentList']) expect(du).toMatch(new RegExp(`/v "${v}" /t REG_DWORD /d 0`));
    const sp = files(named()).get('Specialize.ps1')!;
    expect(sp).toContain('/v "HideRecentlyAddedApps" /t REG_DWORD /d 1');
    expect(sp).not.toContain('HideRecommendedSection');
    expect(files(named((q) => (q.start.hideRecommendedSection = true))).get('Specialize.ps1')).toContain('/v "HideRecommendedSection" /t REG_DWORD /d 1');
  });

  it('All: List by default, written only on a build with the redesigned Start menu (never blindly), no policy', () => {
    const du = files(named()).get('DefaultUser.ps1')!;
    const line = du.split(/\r?\n/).find((l) => l.includes('AllAppsViewMode'))!.trim();
    expect(line.startsWith('if ((')).toBe(true);
    expect(line).toContain('[int] $wdbOs.CurrentBuildNumber -gt 26200 -or (([int] $wdbOs.CurrentBuildNumber -in 26100, 26200) -and [int] $wdbOs.UBR -ge 7019)');
    expect(line.endsWith('/v "AllAppsViewMode" /t REG_DWORD /d 2 /f; }')).toBe(true);
    expect(du).not.toContain('HideCategoryView'); // the only documented view policy forces Grid
    expect(files(named((q) => (q.start.allAppsView = 'grid'))).get('DefaultUser.ps1')).toMatch(/"AllAppsViewMode" \/t REG_DWORD \/d 1/);
    expect(files(named((q) => (q.start.allAppsView = 'windowsDefault'))).get('DefaultUser.ps1')).not.toContain('AllAppsViewMode');
    expect(buildManifest(named()).manifest.experience).toMatchObject({ allAppsView: { mode: 'list', value: 2 } });
    // The end-of-deployment step uses the same build rule and reports the fallback on earlier builds.
    expect(experienceSource).toMatch(/\$b -gt 26200 -or \(\(\$b -eq 26100 -or \$b -eq 26200\) -and \[int\] \$Os\.ubr -ge 7019\)/);
    expect(experienceSource).toContain('Compatibility fallback');
  });
});

describe('recent activity everywhere', () => {
  it('the master preference is derived: all, some or none; it sets every setting; exceptions are listed', () => {
    const p = ownerDefaults();
    expect(recentActivityState(p)).toBe('all');
    p.privacy.disableSearchHistory = false;
    expect(recentActivityState(p)).toBe('some');
    expect(recentActivityExceptions(p)).toEqual(['Search history on this device']);
    setRecentActivity(p, false);
    expect(recentActivityState(p)).toBe('none');
    setRecentActivity(p, true);
    expect(recentActivityState(p)).toBe('all');
    expect(RECENT_ACTIVITY_SETTINGS).toHaveLength(8);
  });

  it('every surface is written for new users, and the health check reads back the same values (not just "the command ran")', () => {
    const p = named();
    const all = generateOk(p).embeddedFiles.map((f) => f.content).join('\n');
    const checks = recentActivityChecks(p);
    expect(checks).toHaveLength(8);
    for (const c of checks) expect(all, c.id).toMatch(new RegExp(`/v "${c.registry.name}" /t REG_DWORD /d ${c.registry.expected}`));
    const cfg = healthConfig(p).customizations.map((c) => c.id);
    for (const c of checks) expect(cfg).toContain(c.id);
    // Nothing deletes files, history or shortcuts.
    expect(all).not.toMatch(/Remove-Item[^\n]*(Recent|AutomaticDestinations|CustomDestinations)/i);
  });

  it('turning the master off writes none of them (and the review says so)', () => {
    const p = named((q) => setRecentActivity(q, false));
    const all = generateOk(p).embeddedFiles.map((f) => f.content).join('\n');
    for (const v of ['Start_TrackDocs', 'Start_TrackProgs', 'ShowFrequentList', 'ShowRecent"', 'ShowFrequent', 'IsDeviceSearchHistoryEnabled', 'PublishUserActivities']) expect(all).not.toContain(v);
    expect(reviewSummary(p).personalization.recentActivity).toBe('Windows default (shown)');
    expect(reviewSummary(named()).personalization.recentActivity).toMatch(/^Off everywhere/);
  });
});

describe('printers and Get Started', () => {
  it('both printer options are independent, run at the end of the deployment and are verified there', () => {
    const p = named();
    expect(experienceActive(p, true)).toBe(true);
    expect(packageFiles(p).some((f) => f.path === EXPERIENCE_SCRIPT)).toBe(true);
    expect(buildManifest(named((q) => (q.system.removeOneNotePrinter = false))).manifest.experience).toMatchObject({ removePrintToPdf: true, removeOneNotePrinter: false });
    expect(buildManifest(named((q) => (q.system.removePrintToPdf = false))).manifest.experience).toMatchObject({ removePrintToPdf: false, removeOneNotePrinter: true });
    expect(experienceSource).toContain("Disable-WindowsOptionalFeature -Online -FeatureName $script:WdxPrintToPdfFeature -NoRestart");
    expect(experienceSource).toContain("'Printing-PrintToPDFServices-Features'");
    // OneNote itself is never uninstalled.
    expect(experienceSource).not.toMatch(/Remove-AppxPackage|winget|uninstall/i);
  });

  it('without a deployment, Print to PDF is turned off at the first sign-in instead', () => {
    const p = named((q) => {
      q.windowsUpdate.enabled = false;
      q.applications.enabled = false;
      q.office.product = 'none';
    });
    const g = generate(p);
    expect(g.ok).toBe(true);
    expect(g.embeddedFiles.find((f) => f.path.endsWith('FirstLogon.ps1'))!.content).toContain("Disable-WindowsOptionalFeature -Online -FeatureName 'Printing-PrintToPDFServices-Features' -NoRestart");
  });

  it('Get Started (Microsoft.Getstarted) is removed by the existing App removal entry, provisioned package only', () => {
    const sp = generateOk(named()).embeddedFiles.map((f) => f.content).join('\n');
    expect(sp).toContain('Microsoft.Getstarted');
    expect(sp).not.toMatch(/Microsoft\.Windows\.CloudExperienceHost|Microsoft\.AAD\.BrokerPlugin|Microsoft\.AccountsControl/);
  });
});

describe('OOBE: no network page', () => {
  it('the factory default skips the network page; Ethernet, Wi-Fi profile and offline all keep it hidden; local account without Microsoft account screens', () => {
    expect(oobe(named(), 'HideWirelessSetupInOOBE')).toBe('true');
    expect(oobe(named(), 'HideOnlineAccountScreens')).toBe('true');
    for (const c of ['ethernet', 'offline'] as const) expect(oobe(named((q) => setConnection(q, c)), 'HideWirelessSetupInOOBE'), c).toBe('true');
    const wifi = named((q) => {
      setConnection(q, 'wifi');
      Object.assign(q.wifi, { ssid: 'Home', password: 'correct horse battery', passwordConfirm: 'correct horse battery' });
    });
    expect(oobe(wifi, 'HideWirelessSetupInOOBE')).toBe('true');
    expect(files(wifi).has('Wifi.xml')).toBe(true);
    // BypassNRO stays a second safeguard only.
    expect(files(named()).get('Specialize.ps1')).toContain('/v BypassNRO /t REG_DWORD /d 1');
  });

  it('showing the network page is an explicit choice, and the review warns that setup will wait', () => {
    const p = named((q) => (q.wifi.mode = 'interactive'));
    expect(oobe(p, 'HideWirelessSetupInOOBE')).toBe('false');
    expect(generate(p).issues.some((i) => i.path === 'wifi.mode' && /stop at the network page/.test(i.message))).toBe(true);
  });
});

describe('drivers: no WDB driver engine by default', () => {
  it('no driver engine, WDB update passes resolve missing drivers (schema 16), no system-wide driver block; opt-in still works', () => {
    const p = named();
    expect(engineConfig(p).drivers).toBe('resolveMissing');
    expect(engineConfig(named((q) => (q.windowsUpdate.drivers = 'exclude'))).drivers).toBe('exclude');
    const all = generateOk(p).embeddedFiles;
    expect(all.some((f) => f.path.includes('\\Drivers\\'))).toBe(false);
    expect(all.find((f) => f.path.endsWith('Specialize.ps1'))!.content).not.toMatch(/ExcludeWUDriversInQualityUpdate/);
    expect(buildManifest(p).manifest.stages.find((s: { id: string }) => s.id === 'drivers')).toMatchObject({ enabled: false });
    const on = named((q) => (q.drivers.enabled = true));
    expect(generateOk(on).embeddedFiles.some((f) => f.path.includes('\\Drivers\\'))).toBe(true);
    expect(reviewSummary(p).drivers.summary).toMatch(/^Missing and generic drivers are resolved through Windows Update/);
    expect(reviewSummary(named((q) => (q.windowsUpdate.drivers = 'exclude'))).drivers.summary).toMatch(/Windows installs drivers itself/);
  });

  it('hardware-vendor utilities are opt-in: Intel XTU is in the catalog but never selected by profiles, Install All or hardware', () => {
    const xtu = catalogEntryById('intel-xtu')!;
    expect(xtu).toMatchObject({ packageIdentifier: 'Intel.IntelExtremeTuningUtility', kind: 'manufacturer', hardware: { vendors: ['Intel'] } });
    expect(resolveSelection(ownerDefaults().applications.selection).packages.some((x) => x.catalog?.id === 'intel-xtu')).toBe(false);
    expect(bulkCatalogPlan().held.find((h) => h.entry.id === 'intel-xtu')?.reason).toBe('hardware');
    // NVIDIA App, Adrenalin and Ryzen Master are not in WinGet: recommendations of the health report only.
    for (const id of ['nvidia-app', 'amd-adrenalin', 'amd-ryzen-master']) expect(catalogEntryById(id)).toBeUndefined();
  });
});

describe('Install All and Clear All', () => {
  const plan = bulkCatalogPlan();
  const fresh = () => ownerDefaults().applications.selection;

  it('eligible = every automatic package of the catalog, deduplicated; manual, hardware-specific and conflicting entries are held with a reason', () => {
    expect(plan.eligible.length + plan.held.length).toBe(CATALOG.length);
    expect(new Set(plan.eligible.map((x) => x.key)).size).toBe(plan.eligible.length);
    expect(plan.eligible.every((x) => !isManual(x.entry) && !x.entry.conflictGroup && !(x.entry.hardware?.vendors.length))).toBe(true);
    const by = (r: string) => plan.held.filter((h) => h.reason === r).map((h) => h.entry.id).sort();
    expect(by('manual')).toEqual(['battlenet', 'bitdefender-free', 'clonezilla-live', 'filezilla', 'freefilesync', 'launchbox', 'rustdesk', 'spybot', 'vmware-workstation']);
    expect(by('conflict')).toEqual(['avast', 'avg', 'avira']);
    // Schema 16: held back with their reasons (hash mismatch; code 52 drivers).
    expect(by('unavailable')).toEqual(['poweriso']);
    // Schema 18: Malwarebytes (security software) and MSI Afterburner (overclocking) are never selected by Install All.
    expect(by('excluded')).toEqual(['malwarebytes', 'msi-afterburner', 'superantispyware']);
    expect(by('hardware')).toEqual(expect.arrayContaining(['dell-command-update', 'lenovo-vantage', 'intel-xtu', 'corsair-icue', 'openrgb']));
    expect(plan.eligible.length).toBe(CATALOG.length - plan.held.length);
  });

  it('Install All selects exactly the eligible packages, once; it is idempotent and needs no conflict resolution', () => {
    const sel = fresh();
    selectAllEligible(sel, plan);
    const r = resolveSelection(sel);
    const keys = new Set(installable(r).map((p) => p.key));
    for (const x of plan.eligible) expect(keys.has(x.key), x.entry.id).toBe(true);
    for (const h of plan.held.filter((x) => x.reason !== 'manual')) expect(keys.has(entryKey(h.entry)), h.entry.id).toBe(false);
    expect(r.groupConflicts).toEqual([]);
    expect(installable(r).length).toBe(plan.eligible.length);
    expect(sel.added.length).toBeLessThanOrEqual(500);
    const again = selectAllEligible(sel, plan);
    expect(again.added).toBe(0);
    expect(resolveSelection(sel).packages.length).toBe(r.packages.length);
  });

  it('removals of eligible packages are undone, and any package can be deselected afterwards', () => {
    const sel = fresh();
    const chrome = entryKey(catalogEntryById('chrome')!);
    removePackage(sel, chrome);
    selectAllEligible(sel, plan);
    expect(resolveSelection(sel).packages.some((p) => p.key === chrome)).toBe(true);
    removePackage(sel, chrome);
    expect(resolveSelection(sel).packages.some((p) => p.key === chrome)).toBe(false);
    expect(installable(resolveSelection(sel)).length).toBe(plan.eligible.length - 1);
  });

  it('Clear All deselects every profile, device and package; saved profiles are kept', () => {
    const sel = fresh();
    sel.profiles.push({ id: 'mine', name: 'Mine', category: 'custom', description: '', builtin: false, inherits: [], packages: [catalogRef(catalogEntryById('vlc')!)!] });
    selectAllEligible(sel, plan);
    clearAllSelection(sel);
    expect(resolveSelection(sel).packages).toEqual([]);
    expect(sel.profiles.map((p) => p.id)).toEqual(['mine']);
  });

  it('the bulk summary counts unique packages and names interaction, security software, conflicts and the runtime it would need (never raised automatically)', () => {
    const p = named();
    selectAllEligible(p.applications.selection, plan);
    const s = bulkSummary(p.applications.selection);
    expect(s.unique).toBe(plan.eligible.length);
    // Schema 18: Install All never selects third-party antivirus (Malwarebytes included).
    expect(s.securitySoftware).toEqual([]);
    expect(s.conflicts).toEqual([]);
    expect(s.runtimeHours).toBeGreaterThan(p.applications.maxRuntimeHours);
    expect(p.applications.maxRuntimeHours).toBe(ownerDefaults().applications.maxRuntimeHours);
    // Selecting a conflicting antivirus pair by hand is still a blocking validation error.
    const q = named();
    selectAllEligible(q.applications.selection, plan);
    for (const id of ['avast', 'avg']) q.applications.selection.added.push(catalogRef(catalogEntryById(id)!)!);
    expect(bulkSummary(q.applications.selection).conflicts.length).toBe(1);
    expect(generate(q).issues.some((i) => i.severity === 'error' && /antivirus/i.test(i.message))).toBe(true);
  });

  it('a full-catalog selection exports and imports unchanged, Review Install lists every package, and the ZIP keeps the signed engine', () => {
    const p = named((q) => setConnection(q, 'ethernet'));
    selectAllEligible(p.applications.selection, plan);
    const back = importProfile(exportProfile(p));
    expect(back.errors).toEqual([]);
    expect(back.profile!.applications.selection).toEqual(p.applications.selection);
    const review = reviewInstall(p);
    expect(review.rows.length).toBe(plan.eligible.length);
    // Schema 15: the security software (Malwarebytes) is in the security stage's queue, installed last.
    expect(applicationsConfig(p).packages.length + applicationsConfig(p, undefined, 'security').packages.length).toBe(plan.eligible.length);
    const g = generate(p);
    expect(g.ok).toBe(true);
    const pkg = buildDeploymentPackage(p, g);
    const entries = readZip(pkg.zip);
    expect(entries.some((e) => e.path === PROFILE_FILE_NAME)).toBe(true);
    expect(entries.some((e) => e.path.endsWith('release/wdb-engine-release.json.sig'))).toBe(true);
    expect(pkg.manifest.engineRelease).toMatchObject({ version: ENGINE_RELEASE.version, required: true });
  });
});
