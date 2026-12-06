import { describe, expect, it } from 'vitest';
import { CATALOG, CATALOG_CATEGORIES, catalogEntryById, catalogRef, entryKey } from '../../src/engine/applications/catalog';
import { BUILTIN_PROFILES, builtinProfile } from '../../src/engine/applications/builtin';
import { resolveSelection } from '../../src/engine/applications/selection';
import { toggleProfile } from '../../src/engine/applications/profiles';
import { installTier } from '../../src/engine/applications/priority';
import { ownerDefaults } from '../../src/engine/profiles';
import { considerations } from '../../src/engine/quick';
import icons from '../../src/data/apps/icons.json';

/** 2026-12-05: Disc Imaging & Media Conversion (catalog only; no profile change). */

const APPS: Record<string, [string, string]> = {
  'exact-audio-copy': ['AndreWiethoff.ExactAudioCopy', 'disc'],
  makemkv: ['GuinpinSoft.MakeMKV', 'disc'],
  handbrake: ['HandBrake.HandBrake', 'disc'],
  dvdstyler: ['AlexThuering.DVDStyler', 'disc'],
  mkvtoolnix: ['MoritzBunkus.MKVToolNix', 'disc'],
  'shutter-encoder': ['PaulPacifico.ShutterEncoder', 'disc'],
  'musicbrainz-picard': ['MusicBrainz.Picard', 'music'],
  mp3tag: ['FlorianHeidenreich.Mp3tag', 'music'],
  cuetools: ['gchudov.CUETools', 'disc'],
  imgburn: ['LIGHTNINGUK.ImgBurn', 'disc'],
};

describe('Disc Imaging & Media Conversion', () => {
  it('every requested app exactly once, with its verified WinGet identifier', () => {
    expect(CATALOG_CATEGORIES.disc).toBe('Disc Imaging & Media Conversion');
    for (const [id, [pkg, cat]] of Object.entries(APPS)) {
      expect(catalogEntryById(id), id).toMatchObject({ packageIdentifier: pkg, source: 'winget', category: cat, validation: { status: 'verified' } });
      expect(CATALOG.filter((e) => (e.packageIdentifier ?? '').toLowerCase() === pkg.toLowerCase()), pkg).toHaveLength(1);
    }
    expect(new Set(CATALOG.map((e) => e.id)).size).toBe(CATALOG.length);
    expect(CATALOG.filter((e) => e.category === 'disc').map((e) => e.id)).toEqual(['mkvtoolnix', 'handbrake', 'exact-audio-copy', 'imgburn', 'makemkv', 'dvdstyler', 'shutter-encoder', 'cuetools']);
  });

  it('Exact Audio Copy: machine-wide, the requested description; the audit keeps "may prompt"', () => {
    expect(catalogEntryById('exact-audio-copy')).toMatchObject({
      displayName: 'Exact Audio Copy',
      scope: 'machine',
      interaction: 'mayPrompt',
      description: 'Secure audio CD extraction with AccurateRip verification and lossless FLAC support.',
    });
  });

  it('new entries: silent machine-wide installers; CUETools through the portable mechanism with its runtime first', () => {
    for (const id of ['makemkv', 'dvdstyler', 'shutter-encoder']) expect(catalogEntryById(id), id).toMatchObject({ scope: 'machine', interaction: 'silent' });
    expect(catalogEntryById('cuetools')).toMatchObject({ method: 'portable', scope: 'machine', interaction: 'silent', portable: { executable: 'CUETools.exe', shortcut: 'CUETools' }, requires: ['winget:microsoft.vcredist.2015+.x64'] });
    expect(entryKey(catalogEntryById('vcredist-x64')!)).toBe('winget:microsoft.vcredist.2015+.x64');
    expect(catalogEntryById('makemkv')!.notes).toMatch(/^Shareware/);
    for (const id of Object.keys(APPS)) expect(catalogEntryById(id)!.selectionWarning, id).toBeUndefined();
  });

  it('tiers and Start menu folders are unchanged for the moved entries', () => {
    for (const id of ['handbrake', 'mkvtoolnix', 'exact-audio-copy', 'makemkv', 'cuetools']) expect(installTier(catalogEntryById(id)), id).toBe(4);
    expect((icons.icons as Record<string, unknown>)['musicbrainz-picard']).toBeTruthy();
  });

  it('optional everywhere: no built-in profile selects a new app; existing profile memberships unchanged', () => {
    const key = (id: string) => catalogRef(catalogEntryById(id)!)!.packageIdentifier;
    for (const p of BUILTIN_PROFILES) for (const id of ['makemkv', 'dvdstyler', 'shutter-encoder', 'cuetools', 'exact-audio-copy', 'imgburn']) expect(p.packages.map((r) => r.packageIdentifier), `${p.id} ${id}`).not.toContain(key(id));
    const ev = ownerDefaults();
    toggleProfile(ev.applications.selection, 'everyday', true);
    const ids = resolveSelection(ev.applications.selection).packages.map((x) => x.catalog?.id);
    expect(ids.filter((id) => id && Object.keys(APPS).includes(id))).toEqual([]);
    expect(builtinProfile('creator')!.packages.map((r) => r.packageIdentifier)).toEqual(builtinProfile('creator', 5)!.packages.map((r) => r.packageIdentifier));
  });

  it('selectable individually; adding them creates no review tile', () => {
    const p = ownerDefaults();
    p.accounts.personName = 'Joe';
    const before = considerations(p).map((c) => c.id);
    for (const id of Object.keys(APPS)) p.applications.selection.added.push(catalogRef(catalogEntryById(id)!)!);
    const ids = resolveSelection(p.applications.selection).packages.map((x) => x.catalog?.id);
    expect(ids).toEqual(expect.arrayContaining([...Object.keys(APPS), 'vcredist-x64']));
    // Exact Audio Copy and ImgBurn were already "may prompt": selecting them shows the existing interactive-apps notice.
    expect(considerations(p).map((c) => c.id).filter((id) => id !== 'interactive-apps')).toEqual(before);
    const q = ownerDefaults();
    q.accounts.personName = 'Joe';
    for (const id of ['makemkv', 'dvdstyler', 'shutter-encoder', 'cuetools']) q.applications.selection.added.push(catalogRef(catalogEntryById(id)!)!);
    expect(considerations(q).map((c) => c.id)).toEqual(before);
  });
});
