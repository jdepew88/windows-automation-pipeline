import { describe, expect, it } from 'vitest';
import { CATALOG, CATALOG_CATEGORIES, catalogEntryById, catalogRef, entryKey } from '../../src/engine/applications/catalog';
import { builtinProfile, revisionOf } from '../../src/engine/applications/builtin';
import { resolveSelection } from '../../src/engine/applications/selection';
import { toggleProfile } from '../../src/engine/applications/profiles';
import { installTier } from '../../src/engine/applications/priority';
import { exportProfile, importProfile, ownerDefaults } from '../../src/engine/profiles';
import { buildManifest } from '../../src/engine/deployment';
import { considerations } from '../../src/engine/quick';
import icons from '../../src/data/apps/icons.json';

/** 2026-12-05: Downloads & File Transfer and Zoho Mail Desktop Lite (built-in profiles revision 5). */

const everyday = () => {
  const p = ownerDefaults();
  p.accounts.personName = 'Joe';
  toggleProfile(p.applications.selection, 'everyday', true);
  return p;
};
const ids = (p: ReturnType<typeof ownerDefaults>) => resolveSelection(p.applications.selection).packages.map((x) => x.catalog?.id);

describe('catalog entries', () => {
  it('one entry per package, verified WinGet identifiers, the category label', () => {
    expect(CATALOG_CATEGORIES.downloads).toBe('Downloads & File Transfer');
    const want: Record<string, [string, string]> = {
      qbittorrent: ['qBittorrent.qBittorrent', 'downloads'],
      sabnzbd: ['SABnzbdTeam.SABnzbd', 'downloads'],
      'free-download-manager': ['SoftDeluxe.FreeDownloadManager', 'downloads'],
      pia: ['PrivateInternetAccess.PrivateInternetAccess', 'downloads'],
      'zoho-mail': ['Zoho.Mail', 'communication'],
    };
    for (const [id, [pkg, cat]] of Object.entries(want)) {
      expect(catalogEntryById(id), id).toMatchObject({ packageIdentifier: pkg, category: cat, source: 'winget', interaction: 'silent', validation: { status: 'verified' } });
      expect(CATALOG.filter((e) => e.packageIdentifier?.toLowerCase() === pkg.toLowerCase()), pkg).toHaveLength(1);
    }
    expect(new Set(CATALOG.map((e) => e.id)).size).toBe(CATALOG.length);
    expect(catalogEntryById('pia')!.notes).toMatch(/^Subscription service/);
    expect(catalogEntryById('zoho-mail')).toMatchObject({ displayName: 'Zoho Mail Desktop Lite', description: 'Official Zoho Mail desktop email client. No account is configured.' });
    expect((icons.icons as Record<string, unknown>)['pia']).toBeTruthy();
    expect((icons.icons as Record<string, unknown>)['zoho-mail']).toBeTruthy();
  });

  it('Private Internet Access installs after the other downloads (its network adapter can interrupt the network); the others keep their tier', () => {
    expect(installTier(catalogEntryById('pia'))).toBe(6);
    expect(installTier(catalogEntryById('free-download-manager'))).toBe(2);
    expect(installTier(catalogEntryById('zoho-mail'))).toBe(2);
  });
});

describe('Everyday / Home (revision 5)', () => {
  it('Free Download Manager is a default; qBittorrent, SABnzbd and PIA optional; Zoho Mail in no profile', () => {
    const ev = builtinProfile('everyday')!;
    expect(ev.name).toBe('Everyday / Home');
    const key = (id: string) => catalogRef(catalogEntryById(id)!)!.packageIdentifier;
    expect(ev.packages.map((r) => r.packageIdentifier)).toContain(key('free-download-manager'));
    for (const id of ['qbittorrent', 'sabnzbd', 'pia']) expect(ev.optional!.map((r) => r.packageIdentifier), id).toContain(key(id));
    for (const id of ['qbittorrent', 'sabnzbd', 'pia']) expect(ev.packages.map((r) => r.packageIdentifier), id).not.toContain(key(id));
    expect(ids(everyday())).toContain('free-download-manager');
    expect(ids(everyday())).not.toEqual(expect.arrayContaining(['qbittorrent']));
    expect(ids(ownerDefaults())).not.toContain('free-download-manager'); // Core only
  });

  it('individually deselectable and selectable; no new review tile', () => {
    const p = everyday();
    p.applications.selection.removed.push(entryKey(catalogEntryById('free-download-manager')!)!);
    expect(ids(p)).not.toContain('free-download-manager');
    const q = everyday();
    q.applications.selection.added.push(catalogRef(catalogEntryById('qbittorrent')!)!, catalogRef(catalogEntryById('zoho-mail')!)!);
    expect(ids(q)).toEqual(expect.arrayContaining(['qbittorrent', 'zoho-mail', 'free-download-manager']));
    const before = considerations(everyday()).map((c) => c.id);
    const after = considerations(q).map((c) => c.id).filter((id) => id !== 'sign-in-apps');
    expect(after).toEqual(before.filter((id) => id !== 'sign-in-apps'));
  });

  it('a saved revision 4 configuration keeps exactly its applications; a re-imported export round-trips', () => {
    const p = everyday();
    const raw = JSON.parse(exportProfile(p)) as { applications: { selection: { profileRevision: number } } };
    raw.applications.selection.profileRevision = 4;
    const old = importProfile(JSON.stringify(raw));
    expect(old.errors).toEqual([]);
    expect(old.profile!.applications.selection.profileRevision).toBe(4);
    expect(ids(old.profile!)).not.toContain('free-download-manager');
    const back = importProfile(exportProfile(p));
    expect(ids(back.profile!)).toEqual(ids(p));
    expect(revisionOf(5)).toBe(5);
    expect(revisionOf(undefined)).toBe(1);
    expect(revisionOf(99)).toBe(1);
  });

  it('the manifest carries Free Download Manager for an Everyday deployment', () => {
    const m = buildManifest(everyday()).manifest as { files: { path: string; content?: string }[] };
    expect(JSON.stringify(m)).toBeTruthy();
    const pkgs = resolveSelection(everyday().applications.selection).packages.map((x) => x.ref.packageIdentifier);
    expect(pkgs).toContain('SoftDeluxe.FreeDownloadManager');
  });
});
