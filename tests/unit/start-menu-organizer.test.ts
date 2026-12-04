import { describe, expect, it } from 'vitest';
import { exportProfile, importProfile, ownerDefaults } from '../../src/engine/profiles';
import { migrate } from '../../src/engine/profiles/migrations';
import { SCHEMA_VERSION, type Profile } from '../../src/engine/schema/profile';
import { buildManifest, packageFiles } from '../../src/engine/deployment';
import { generate } from '../../src/engine/pipeline';
import { reviewSummary } from '../../src/engine/quick';
import { catalogEntryById } from '../../src/engine/applications/catalog';
import { START_MENU_CATEGORY_KEYS, organizerConfig, startMenuCategory } from '../../src/engine/start-menu';
import { SETTINGS_BY_PATH } from '../../src/features';
import { FIELD_GROUPS } from '../../src/ui/layout';
import { errorsOf } from './helpers';

/** Schema 17: Start Menu Organizer 1.0 (the lead's side: profile, configuration, package, review). */

// eslint-disable-next-line @typescript-eslint/no-explicit-any
type Loose = Record<string, any>;
const named = (fn: (p: Profile) => void = () => {}) => {
  const p = ownerDefaults();
  p.accounts.personName = 'Joe';
  fn(p);
  return p;
};

describe('schema 17 profile', () => {
  it('owner default: on, clean and flatten, every cleanup option and the publisher names on, aggressive cleanup on', () => {
    const p = ownerDefaults();
    expect(SCHEMA_VERSION).toBeGreaterThanOrEqual(17);
    expect(p.startMenuOrganizer).toMatchObject({ enabled: true, mode: 'flatten', grouping: 'category', removeUninstallers: true, removeDocumentation: true, removeWebsiteLinks: true, removeDuplicates: true, flattenSingleAppFolders: true, preserveCollections: true, simplifyNames: true, removePublisherPrefixes: true, aggressiveCleanup: true, sortPrefix: '' });
  });

  it('a schema 16 profile keeps generating what it did before: the organizer is off', () => {
    const raw = JSON.parse(exportProfile(named())) as Loose;
    raw.schemaVersion = 16;
    delete raw.startMenuOrganizer;
    const m = migrate(raw);
    expect(m.ok).toBe(true);
    if (!m.ok) return;
    expect((m.value.startMenuOrganizer as Loose).enabled).toBe(false);
    expect((m.value.startMenuOrganizer as Loose).aggressiveCleanup).toBe(false);
    expect(m.notes.join(' ')).toMatch(/Start Menu Organizer .* left off|left off for this profile.*Start Menu Organizer/);
    const back = importProfile(JSON.stringify(raw));
    expect(back.errors).toEqual([]);
    expect(packageFiles(back.profile!).some((f) => f.path.includes('start-menu/'))).toBe(false);
    expect(buildManifest(back.profile!).manifest).not.toHaveProperty('startMenu');
  });

  it('every organizer setting is on the Start menu page, in the organizer card; the essential ones in Basic', () => {
    const paths = Object.keys(ownerDefaults().startMenuOrganizer).map((k) => `startMenuOrganizer.${k}`);
    for (const path of paths) expect(SETTINGS_BY_PATH.get(path)?.section, path).toBe('start');
    const card = (FIELD_GROUPS.start ?? []).find((c) => c.title === 'Start Menu Organizer')!;
    expect(card.paths.slice().sort()).toEqual(paths.slice().sort());
    for (const k of ['enabled', 'mode', 'removeUninstallers', 'removeDocumentation', 'removeWebsiteLinks', 'removeDuplicates', 'simplifyNames']) expect(SETTINGS_BY_PATH.get(`startMenuOrganizer.${k}`)?.advanced, k).toBe(false);
  });

  it('validation: no asterisk or other invalid characters, no duplicate folder names', () => {
    expect(errorsOf(named((q) => (q.startMenuOrganizer.sortPrefix = '*')))).toContainEqual(expect.objectContaining({ path: 'startMenuOrganizer.sortPrefix' }));
    expect(errorsOf(named((q) => (q.startMenuOrganizer.categoryNames = { office: 'Media' })))).toContainEqual(expect.objectContaining({ path: 'startMenuOrganizer.categoryNames' }));
    expect(errorsOf(named((q) => (q.startMenuOrganizer.categoryNames = { office: 'Office.' })))).toContainEqual(expect.objectContaining({ path: 'startMenuOrganizer.categoryNames' }));
    expect(generate(named((q) => { q.startMenuOrganizer.sortPrefix = '! '; q.startMenuOrganizer.categoryNames = { office: 'Documents & Office' }; })).ok).toBe(true);
    // The organizer's own rules (independent review): reserved and protected names, dots and leading spaces in the prefix.
    for (const name of ['Startup', 'CON', 'Windows Tools', 'Accessibility']) expect(errorsOf(named((q) => (q.startMenuOrganizer.categoryNames = { office: name }))), name).toContainEqual(expect.objectContaining({ path: 'startMenuOrganizer.categoryNames' }));
    for (const prefix of ['.', ' !', '1.']) expect(errorsOf(named((q) => (q.startMenuOrganizer.sortPrefix = prefix))), prefix).toContainEqual(expect.objectContaining({ path: 'startMenuOrganizer.sortPrefix' }));
  });
});

describe('configuration for the organizer', () => {
  it('mode, options, categories with names and prefix, the catalog identities', () => {
    const c = organizerConfig(named((q) => { q.startMenuOrganizer.mode = 'categorize'; q.startMenuOrganizer.sortPrefix = '! '; q.startMenuOrganizer.categoryNames = { office: 'Documents & Office' }; }));
    expect(c).toMatchObject({ schemaVersion: 1, mode: 'Categorize', grouping: 'category', sortPrefix: '! ' });
    expect(Object.keys(c.categories)).toEqual([...START_MENU_CATEGORY_KEYS]);
    expect(c.categories).toMatchObject({ office: 'Documents & Office', storage: 'Storage & Backup', graphics: 'Graphics & Design' });
    expect(c.options.aggressiveCleanup).toBe(true);
    expect(c.rootApps.slice(0, 3)).toEqual(['chrome', '7zip', 'sumatrapdf']);
    const seven = c.catalog.find((e) => e.id === '7zip')!;
    expect(seven).toMatchObject({ packageIdentifier: '7zip.7zip', category: 'utilities' });
    expect(organizerConfig(named()).mode).toBe('Flatten');
  });

  it('categories come from the catalog, with corrections (Private Internet Access is security, NoMachine networking, Creative Cloud graphics)', () => {
    expect(startMenuCategory(catalogEntryById('pia')!)).toBe('security');
    expect(startMenuCategory(catalogEntryById('nomachine')!)).toBe('networking');
    expect(startMenuCategory(catalogEntryById('adobe-creative-cloud')!)).toBe('graphics');
    expect(startMenuCategory(catalogEntryById('steam')!)).toBe('games');
    expect(startMenuCategory(catalogEntryById('libreoffice')!)).toBe('office');
    expect(startMenuCategory(catalogEntryById('putty')!)).toBe('networking');
    expect(startMenuCategory(catalogEntryById('freefilesync')!)).toBe('storage');
  });
});

describe('deployment package', () => {
  it('owner default: organizer, rules, configuration and launcher, embedded and listed in the manifest', () => {
    const p = named();
    const files = packageFiles(p).filter((f) => f.path.startsWith('scripts/start-menu/'));
    expect(files.map((f) => f.path).sort()).toEqual(['scripts/start-menu/Organize-StartMenu.ps1', 'scripts/start-menu/Start-Menu-Organizer.cmd', 'scripts/start-menu/start-menu-config.json', 'scripts/start-menu/start-menu-rules.json']);
    expect(files.every((f) => f.embedded)).toBe(true);
    const m = buildManifest(p).manifest as Loose;
    expect(m.startMenu).toMatchObject({ enabled: true, mode: 'Flatten', shortcut: 'WDB Start Menu Organizer', backupRoot: 'C:\\ProgramData\\WindowsDeploymentBuilder\\StartMenu\\Backups' });
    expect(m.startMenu.neverTouches).toContain('the Startup folder and startup registrations');
    expect(JSON.parse(files.find((f) => f.path.endsWith('start-menu-config.json'))!.content).mode).toBe('Flatten');
  });

  it('turned off: nothing is shipped', () => {
    const p = named((q) => (q.startMenuOrganizer.enabled = false));
    expect(packageFiles(p).some((f) => f.path.startsWith('scripts/start-menu/'))).toBe(false);
    expect(buildManifest(p).manifest).not.toHaveProperty('startMenu');
  });
});

describe('review', () => {
  it('names the mode, what is removed and that applications stay', () => {
    expect(reviewSummary(named()).personalization.startMenuOrganizer).toMatch(/^Clean and flatten: removes uninstallers, manuals and help, website and promotional links, duplicates, redundant alternate launch modes; simpler shortcut names\. Backed up first, before the security software; installed applications are never removed$/);
    expect(reviewSummary(named((q) => { q.startMenuOrganizer.mode = 'categorize'; q.startMenuOrganizer.grouping = 'publisher'; })).personalization.startMenuOrganizer).toMatch(/^Organize into publisher folders/);
    expect(reviewSummary(named((q) => (q.startMenuOrganizer.enabled = false))).personalization.startMenuOrganizer).toMatch(/^Off/);
  });
});
