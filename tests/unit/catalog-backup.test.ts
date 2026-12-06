import { describe, expect, it } from 'vitest';
import { CATALOG, CATALOG_CATEGORIES, catalogEntryById, catalogRef, entryKey } from '../../src/engine/applications/catalog';
import { builtinProfile, CURRENT_PROFILE_REVISION, revisionOf } from '../../src/engine/applications/builtin';
import { resolveSelection } from '../../src/engine/applications/selection';
import { toggleProfile } from '../../src/engine/applications/profiles';
import { installTier } from '../../src/engine/applications/priority';
import { exportProfile, importProfile, ownerDefaults } from '../../src/engine/profiles';
import { packageFiles } from '../../src/engine/deployment';
import { considerations } from '../../src/engine/quick';
import icons from '../../src/data/apps/icons.json';

/** 2026-12-05: Backup & Recovery (built-in profiles revision 6). */

type P = ReturnType<typeof ownerDefaults>;
const everyday = () => {
  const p = ownerDefaults();
  p.accounts.personName = 'Joe';
  toggleProfile(p.applications.selection, 'everyday', true);
  return p;
};
const ids = (p: P) => resolveSelection(p.applications.selection).packages.map((x) => x.catalog?.id);
// eslint-disable-next-line @typescript-eslint/no-explicit-any
const appConfig = (p: P): any => JSON.parse(packageFiles(p).find((f) => /applications.*config\.json$/i.test(f.path))!.content as string);

describe('Backup & Recovery entries', () => {
  it('one category with every backup app; one entry per product; verified WinGet identifiers', () => {
    expect(CATALOG_CATEGORIES.backup).toBe('Backup & Recovery');
    expect(CATALOG_CATEGORIES.files).toBe('Files & Archives');
    expect(CATALOG.filter((e) => e.category === 'backup').map((e) => e.id)).toEqual(['duplicati', 'kopia', 'freefilesync', 'urbackup-client', 'veeam-agent', 'clonezilla-live']);
    for (const re of [/freefilesync/i, /urbackup/i, /veeam/i, /clonezilla/i]) expect(CATALOG.filter((e) => re.test(e.id + e.displayName + (e.packageIdentifier ?? ''))), String(re)).toHaveLength(1);
    expect(new Set(CATALOG.map((e) => e.id)).size).toBe(CATALOG.length);
    expect(catalogEntryById('urbackup-client')).toMatchObject({ packageIdentifier: 'UrBackup.UrBackup.Client', source: 'winget', scope: 'machine', interaction: 'silent', license: 'AGPL-3.0-or-later', validation: { status: 'verified' } });
    expect(catalogEntryById('veeam-agent')).toMatchObject({ displayName: 'Veeam Agent for Microsoft Windows Free', packageIdentifier: 'Veeam.VeeamAgent', source: 'winget', scope: 'machine', interaction: 'silent', reboot: 'mayRequire', validation: { status: 'verified' } });
    expect((icons.icons as Record<string, unknown>)['veeam-agent']).toBeTruthy();
  });

  it('FreeFileSync Standard Edition is never installed unattended (silent install is Business Edition only); RealTimeSync is in the same installer', () => {
    const e = catalogEntryById('freefilesync')!;
    expect(e).toMatchObject({ packageIdentifier: null, source: 'none', interaction: 'required', validation: { status: 'manual' } });
    expect(e.manual!.reason).toMatch(/silent installation only in the paid Business Edition/);
    expect(e.manual!.url).toBe('https://freefilesync.org/download.php');
    expect(e.description + e.manual!.instructions).toMatch(/RealTimeSync/);
    expect(e.license).toMatch(/commercial use needs the Business Edition/);
  });

  it('Clonezilla Live is a recovery-media download, not a Windows installation', () => {
    expect(catalogEntryById('clonezilla-live')).toMatchObject({ packageIdentifier: null, source: 'none', method: 'manual', kind: 'system', license: 'GPL-2.0', manual: { url: 'https://clonezilla.org/downloads.php' } });
    expect(catalogEntryById('clonezilla-live')!.description).toMatch(/not a Windows application/);
  });

  it('client only, nothing configured: no UrBackup server, no jobs, destinations or schedules', () => {
    expect(CATALOG.some((e) => /UrBackup\.UrBackup\.Server/i.test(e.packageIdentifier ?? ''))).toBe(false);
    expect(catalogEntryById('urbackup-client')!.notes).toMatch(/never installs; no server address, backup paths or schedules are set/);
    expect(catalogEntryById('veeam-agent')!.description).toMatch(/No backup job is created/);
  });

  it('install tiers: Veeam (large, service and driver) with the special-purpose tier; UrBackup with ordinary apps', () => {
    expect(installTier(catalogEntryById('veeam-agent'))).toBe(6);
    expect(installTier(catalogEntryById('urbackup-client'))).toBe(2);
  });
});

describe('Everyday / Home (revision 6)', () => {
  it('9 defaults: the previous 8 (Free Download Manager included) plus FreeFileSync; the other three optional', () => {
    expect(CURRENT_PROFILE_REVISION).toBe(6);
    const def = (rev: 5 | 6) => builtinProfile('everyday', rev)!.packages.map((r) => r.packageIdentifier);
    expect(def(5)).toHaveLength(8);
    expect(def(6)).toHaveLength(9);
    expect(def(6).slice(0, 8)).toEqual(def(5));
    const key = (id: string) => catalogRef(catalogEntryById(id)!)!.packageIdentifier;
    expect(def(6)).toContain(key('free-download-manager'));
    expect(def(6)).toContain(key('freefilesync'));
    for (const id of ['urbackup-client', 'veeam-agent', 'clonezilla-live']) {
      expect(builtinProfile('everyday')!.optional!.map((r) => r.packageIdentifier), id).toContain(key(id));
      expect(ids(everyday()), id).not.toContain(id);
    }
    // Every other built-in profile is unchanged.
    for (const p of ['core', 'gaming', 'music', 'student-office', 'creator', 'developer', 'network-engineer', 'remote-support', 'workstation']) {
      expect(builtinProfile(p, 6), p).toEqual(builtinProfile(p, 5));
    }
  });

  it('the deployment lists FreeFileSync as a manual installation with the official link, never as a WinGet package', () => {
    const c = appConfig(everyday());
    expect(c.manual.map((m: { key: string }) => m.key)).toContain('catalog:freefilesync');
    expect(JSON.stringify(c.packages)).not.toMatch(/freefilesync|clonezilla/i);
    const opt = everyday();
    opt.applications.selection.added.push(catalogRef(catalogEntryById('urbackup-client')!)!, catalogRef(catalogEntryById('veeam-agent')!)!, catalogRef(catalogEntryById('clonezilla-live')!)!);
    const o = appConfig(opt);
    expect(JSON.stringify(o.packages)).toMatch(/UrBackup\.UrBackup\.Client/);
    expect(JSON.stringify(o.packages)).toMatch(/Veeam\.VeeamAgent/);
    expect(o.manual.map((m: { key: string }) => m.key)).toContain('catalog:clonezilla-live');
  });

  it('individually deselectable; no new final review tile', () => {
    const p = everyday();
    p.applications.selection.removed.push(entryKey(catalogEntryById('freefilesync')!) || 'catalog:freefilesync');
    expect(ids(p)).not.toContain('freefilesync');
    const before = considerations(everyday()).map((c) => c.id);
    const q = everyday();
    q.applications.selection.added.push(catalogRef(catalogEntryById('veeam-agent')!)!, catalogRef(catalogEntryById('urbackup-client')!)!);
    expect(considerations(q).map((c) => c.id)).toEqual(before);
  });

  it('saved revision 5 and 4 configurations keep exactly their applications', () => {
    for (const rev of [4, 5]) {
      const raw = JSON.parse(exportProfile(everyday())) as { applications: { selection: { profileRevision: number } } };
      raw.applications.selection.profileRevision = rev;
      const old = importProfile(JSON.stringify(raw));
      expect(old.errors).toEqual([]);
      expect(old.profile!.applications.selection.profileRevision).toBe(rev);
      expect(ids(old.profile!), String(rev)).not.toContain('freefilesync');
      expect(ids(old.profile!).includes('free-download-manager'), String(rev)).toBe(rev === 5);
    }
    expect(revisionOf(6)).toBe(6);
    expect(ownerDefaults().applications.selection.profileRevision).toBe(6);
    expect(ids(ownerDefaults())).not.toContain('freefilesync'); // the owner default selects Core only
  });
});
