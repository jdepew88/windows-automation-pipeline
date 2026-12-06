import { describe, expect, it } from 'vitest';
import { CATALOG, catalogEntryById, entryKey, verifySpec } from '../../src/engine/applications/catalog';
import { CURRENT_PROFILE_REVISION, builtinProfile, type ProfileRevision } from '../../src/engine/applications/builtin';
import { packageKey } from '../../src/engine/applications/ids';
import { allProfiles, resolveSelection } from '../../src/engine/applications/selection';
import { adoptCurrentProfiles, adoptProfileDefaults, saveAsNewProfile, toggleProfile, usesEarlierProfiles } from '../../src/engine/applications/profiles';
import { applicationsConfig } from '../../src/engine/applications';
import { catalogPolicy } from '../../src/engine/manager';
import { engineConfig } from '../../src/engine/windows-update';
import { buildDeploymentPackage, PROFILE_FILE_NAME } from '../../src/engine/deployment';
import { readZip } from '../../src/engine/deployment/zip';
import { exportProfile, importProfile, ownerDefaults } from '../../src/engine/profiles';
import { SETTINGS_BY_PATH } from '../../src/features';
import type { ApplicationsSelection } from '../../src/engine/schema/applications';
import { embedded, generateOk, profile } from './helpers';

/**
 * 2026-11-30 defaults: Everyday / Home (formerly "Everyday Essentials") selects TeraCopy and CPUID
 * HWMonitor (built-in profiles revision 3), recent files and "Recently added" are hidden in new
 * profiles, and Windows Insider enrollment is left unconfigured. Saved and imported configurations
 * keep their explicit choices.
 */

const fresh = (): ApplicationsSelection => structuredClone(ownerDefaults().applications.selection);
const ids = (s: ApplicationsSelection) => resolveSelection(s).packages.map((p) => p.catalog?.id ?? p.key);
const defaultsOf = (id: string, rev: ProfileRevision = CURRENT_PROFILE_REVISION) => builtinProfile(id, rev)!.packages.map((r) => CATALOG.find((e) => entryKey(e) === packageKey(r))!.id);
const withEveryday = () => {
  const s = fresh();
  toggleProfile(s, 'everyday', true);
  return s;
};

describe('Everyday / Home: TeraCopy and HWMonitor instead of HWiNFO', () => {
  it('the verified WinGet packages: CodeSector.TeraCopy and CPUID.HWMonitor, unattended, machine scope', () => {
    expect(catalogEntryById('teracopy')).toMatchObject({ packageIdentifier: 'CodeSector.TeraCopy', source: 'winget', publisher: 'Code Sector', interaction: 'silent', scope: 'machine', upgrade: 'winget' });
    expect(catalogEntryById('hwmonitor')).toMatchObject({ packageIdentifier: 'CPUID.HWMonitor', source: 'winget', publisher: 'CPUID, Inc.', interaction: 'silent', scope: 'machine', upgrade: 'winget' });
  });

  it('1/2: a new configuration that ticks Everyday / Home selects TeraCopy and HWMonitor, not HWiNFO', () => {
    // Revision 4 (after deployment 6) kept Everyday / Home; revision 5 adds Free Download Manager to it, revision 6 FreeFileSync (manual).
    expect(CURRENT_PROFILE_REVISION).toBe(6);
    expect(fresh().profileRevision).toBe(6);
    expect(defaultsOf('everyday')).toEqual(['zoom', 'teams', 'libreoffice', 'everything', 'teracopy', 'hwmonitor', 'revo-uninstaller', 'free-download-manager', 'freefilesync']);
    expect(defaultsOf('everyday', 5)).toEqual(['zoom', 'teams', 'libreoffice', 'everything', 'teracopy', 'hwmonitor', 'revo-uninstaller', 'free-download-manager']);
    expect(defaultsOf('everyday', 4)).toEqual(['zoom', 'teams', 'libreoffice', 'everything', 'teracopy', 'hwmonitor', 'revo-uninstaller']);
    const sel = ids(withEveryday());
    expect(sel).toContain('teracopy');
    expect(sel).toContain('hwmonitor');
    expect(sel).not.toContain('hwinfo');
  });

  it('3: HWiNFO stays in the catalog, selectable by hand and still a default of IT Technician', () => {
    expect(catalogEntryById('hwinfo')).toMatchObject({ packageIdentifier: 'REALiX.HWiNFO', source: 'winget' });
    expect(defaultsOf('network-engineer')).toContain('hwinfo');
    const s = withEveryday();
    toggleProfile(s, 'network-engineer', true);
    expect(ids(s)).toContain('hwinfo');
  });

  it('4: overlapping profiles select each app once (TeraCopy is also a Core recommendation; Revo and HWMonitor overlap IT Technician)', () => {
    const s = withEveryday();
    toggleProfile(s, 'network-engineer', true);
    toggleProfile(s, 'student-office', true);
    const r = resolveSelection(s);
    const keys = r.packages.map((p) => p.key);
    expect(new Set(keys).size).toBe(keys.length);
    expect(keys.filter((k) => k === entryKey(catalogEntryById('teracopy')!))).toHaveLength(1);
    expect(keys.filter((k) => k === entryKey(catalogEntryById('hwmonitor')!))).toHaveLength(1);
    // Selected, so no longer shown as a recommendation of Core Essentials or IT Technician.
    expect(r.recommended.map((x) => x.catalog?.id)).not.toContain('teracopy');
    expect(r.recommended.map((x) => x.catalog?.id)).not.toContain('hwmonitor');
    const p = profile((x) => (x.applications.selection = s));
    const cfg = applicationsConfig(p);
    expect(cfg.packages.filter((x) => x.packageIdentifier === 'CodeSector.TeraCopy')).toHaveLength(1);
  });

  it('both go through the WinGet download-first engine, are verified by WinGet and their Apps & Features name, and are upgradeable in the Application Manager', () => {
    const cfg = applicationsConfig(profile((x) => (x.applications.selection = withEveryday())));
    expect(cfg.packages.find((x) => x.packageIdentifier === 'CodeSector.TeraCopy')).toMatchObject({ method: 'winget', source: 'winget', verify: { uninstall: ['TeraCopy'] } });
    expect(cfg.packages.find((x) => x.packageIdentifier === 'CPUID.HWMonitor')).toMatchObject({ method: 'winget', source: 'winget', verify: { uninstall: ['CPUID HWMonitor'] } });
    expect(cfg.downloadFirst).toBeDefined();
    expect(verifySpec(catalogEntryById('hwmonitor'))).toEqual({ uninstall: ['CPUID HWMonitor'] });
    const policy = catalogPolicy().packages;
    for (const id of ['teracopy', 'hwmonitor', 'hwinfo']) expect(policy.find((x) => x.catalogId === id)?.upgrade, id).toBe('winget');
  });

  it('5: a deployment saved with revision 2 keeps exactly its applications until the technician adopts the new defaults', () => {
    const old = { ...withEveryday(), profileRevision: 2 as const };
    expect(defaultsOf('everyday', 2)).toEqual(['zoom', 'teams', 'libreoffice', 'everything', 'revo-uninstaller']);
    expect(ids(old)).not.toContain('teracopy');
    expect(ids(old)).not.toContain('hwmonitor');
    expect(usesEarlierProfiles(old)).toBe(true);
    // Saved, exported and imported again: still revision 2, still the same applications.
    const p = profile((x) => (x.applications.selection = old));
    const back = importProfile(exportProfile(p));
    expect(back.errors).toEqual([]);
    expect(back.profile!.applications.selection.profileRevision).toBe(2);
    expect(ids(back.profile!.applications.selection)).toEqual(ids(old));
    // Adopting is explicit and keeps the ticked profiles and individual changes.
    const adopted = structuredClone(old);
    adopted.removed.push(entryKey(catalogEntryById('zoom')!)!);
    adoptCurrentProfiles(adopted);
    expect(adopted.profileRevision).toBe(6);
    expect(adopted.selectedProfiles).toEqual(old.selectedProfiles);
    expect(ids(adopted)).toContain('teracopy');
    expect(ids(adopted)).not.toContain('zoom');
  });

  it('5: a saved custom profile built on revision 2 keeps resolving Everyday / Home without TeraCopy and HWMonitor inside a new deployment', () => {
    const old = { ...fresh(), profileRevision: 2 as const };
    toggleProfile(old, 'everyday', true);
    const saved = saveAsNewProfile(old, 'Family PC');
    expect(saved.builtinRevision).toBe(2);
    const now = fresh();
    now.profiles.push(saved);
    now.selectedProfiles = [saved.id];
    expect(allProfiles(now).some((p) => p.id === 'everyday~2')).toBe(true);
    expect(ids(now)).not.toContain('teracopy');
    expect(ids(now)).not.toContain('hwmonitor');
    expect(adoptProfileDefaults(now, saved.id)).toBe(true);
    expect(ids(now)).toContain('teracopy');
  });

  it('5: explicit choices in a saved profile survive: TeraCopy removed by hand stays removed; HWiNFO added by hand stays', () => {
    const s = withEveryday();
    s.removed.push(entryKey(catalogEntryById('teracopy')!)!);
    s.added.push({ packageIdentifier: 'REALiX.HWiNFO', source: 'winget', displayName: 'HWiNFO', version: '', scope: '' });
    const back = importProfile(exportProfile(profile((x) => (x.applications.selection = s))));
    expect(back.errors).toEqual([]);
    expect(ids(back.profile!.applications.selection)).not.toContain('teracopy');
    expect(ids(back.profile!.applications.selection)).toContain('hwinfo');
  });
});

describe('Windows privacy defaults', () => {
  it('6/7: new profiles hide recently opened files and the "Recently added" list; both stay visible, ordinary checkboxes', () => {
    const p = ownerDefaults();
    expect(p.start.hideRecentFiles).toBe(true);
    expect(p.start.hideRecentlyAddedApps).toBe(true);
    for (const path of ['start.hideRecentFiles', 'start.hideRecentlyAddedApps']) {
      const def = SETTINGS_BY_PATH.get(path)!;
      expect(def, path).toMatchObject({ control: 'checkbox', advanced: false });
      expect(def.label, path).toMatch(/^Hide /);
      expect(def.description, path).toMatch(/^On \(default\)/);
    }
    expect(SETTINGS_BY_PATH.get('start.hideRecentFiles')!.label).toBe('Hide recently opened files (Start, Jump Lists and File Explorer)');
    expect(SETTINGS_BY_PATH.get('start.hideRecentlyAddedApps')!.label).toBe('Hide the "Recently added" list in Start');
    expect(SETTINGS_BY_PATH.get('start.hideRecentlyAddedApps')!.applicability).toMatch(/1703/);
  });

  it('6/7: the owner default writes Start_TrackDocs = 0 for new users and the HideRecentlyAddedApps policy', () => {
    const files = [...embedded(generateOk(profile()).root).values()].join('\n');
    const xml = generateOk(profile()).xml;
    expect(xml + files).toMatch(/Start_TrackDocs.{0,80}\b0\b/s);
    expect(xml + files).toMatch(/HideRecentlyAddedApps.{0,80}\b1\b/s);
    const off = generateOk(profile((p) => ((p.start.hideRecentFiles = false), (p.start.hideRecentlyAddedApps = false))));
    expect(off.xml + [...embedded(off.root).values()].join('\n')).not.toMatch(/Start_TrackDocs|HideRecentlyAddedApps/);
  });

  it('6/7: a saved profile that chose to show recent items keeps that choice', () => {
    const p = profile((x) => ((x.start.hideRecentFiles = false), (x.start.hideRecentlyAddedApps = false)));
    const back = importProfile(exportProfile(p));
    expect(back.profile!.start).toMatchObject({ hideRecentFiles: false, hideRecentlyAddedApps: false });
  });
});

describe('Windows Insider enrollment: not configured by default', () => {
  it('8: the owner default writes no Insider policy at all', () => {
    expect(ownerDefaults().security.disableInsiderBuilds).toBe(false);
    const r = generateOk(profile());
    expect(r.xml + [...embedded(r.root).values()].join('\n')).not.toMatch(/PreviewBuilds|AllowBuildPreview/);
    const def = SETTINGS_BY_PATH.get('security.disableInsiderBuilds')!;
    expect(def.label).toBe('Prevent Windows Insider enrollment');
    expect(def.description).toMatch(/^Off \(default\): not configured/);
    expect(def.description).toMatch(/documents that policy only up to Windows 10 version 1703/);
  });

  it('8: technicians can still prevent enrollment, and a saved profile that did keeps it', () => {
    const p = profile((x) => (x.security.disableInsiderBuilds = true));
    const r = generateOk(p);
    expect(r.xml + [...embedded(r.root).values()].join('\n')).toMatch(/PreviewBuilds.{0,80}AllowBuildPreview/s);
    expect(importProfile(exportProfile(p)).profile!.security.disableInsiderBuilds).toBe(true);
  });

  it('9: Windows and .NET preview updates are independent of the Insider setting', () => {
    for (const insider of [false, true]) {
      const on = engineConfig(profile((x) => ((x.security.disableInsiderBuilds = insider), (x.windowsUpdate.previewUpdates = true), (x.windowsUpdate.optionalUpdates = 'install'))));
      expect(on.previewUpdates, `insider ${insider}`).toBe(true);
      expect(on.optionalUpdates, `insider ${insider}`).toBe('install');
      const off = engineConfig(profile((x) => ((x.security.disableInsiderBuilds = insider), (x.windowsUpdate.previewUpdates = false))));
      expect(off.previewUpdates, `insider ${insider}`).toBe(false);
    }
    expect(ownerDefaults().windowsUpdate.previewUpdates).toBe(true);
  });
});

describe('13: the reusable profile in the ZIP round-trips every non-secret setting', () => {
  it('application profiles, Windows setup, personalization, Windows Update, previews and Office come back unchanged', () => {
    const p = profile((x) => {
      x.applications.selection = withEveryday();
      toggleProfile(x.applications.selection, 'gaming', true);
      x.applications.selection.removed.push(entryKey(catalogEntryById('zoom')!)!);
      x.start.hideRecentFiles = false;
      x.security.disableInsiderBuilds = true;
      x.windowsUpdate.previewUpdates = false;
      x.windowsUpdate.optionalUpdates = 'skip';
      x.office.product = 'ltsc2021Standard';
      x.accounts.password = 'S3cret!';
    });
    const pkg = buildDeploymentPackage(p, generateOk(p));
    const json = new TextDecoder().decode(readZip(pkg.zip).find((e) => e.path === PROFILE_FILE_NAME)!.data);
    expect(json).not.toContain('S3cret!');
    const back = importProfile(json).profile!;
    expect(back.redactedSecrets).toEqual(['accounts.password']);
    // Everything except the intentionally excluded password is the same.
    const rest = structuredClone(back);
    delete rest.redactedSecrets;
    expect({ ...rest, accounts: { ...rest.accounts, password: 'S3cret!' } }).toEqual(p);
  });
});
