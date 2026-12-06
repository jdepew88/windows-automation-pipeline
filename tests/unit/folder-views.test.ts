import { describe, expect, it } from 'vitest';
import { exportProfile, importProfile, ownerDefaults } from '../../src/engine/profiles';
import { migrate } from '../../src/engine/profiles/migrations';
import { SCHEMA_VERSION, type Profile } from '../../src/engine/schema/profile';
import { considerations, reviewSummary } from '../../src/engine/quick';
import { customizationAdapters, DOWNLOADS_FOLDER_TYPE } from '../../src/engine/health';
import { ALL_FOLDERS_SHELL, FOLDER_TYPES_CU, FOLDER_TYPES_LM, GROUPING_KEPT, noFolderTypeDiscoveryScript, noGroupingScript } from '../../src/features/explorer';
import { SETTINGS_BY_PATH } from '../../src/features';
import { FIELD_GROUPS } from '../../src/ui/layout';
import { embedded, generateOk } from './helpers';

/** Schema 20: consistent File Explorer folder views (no automatic grouping, no automatic folder type detection). */

// eslint-disable-next-line @typescript-eslint/no-explicit-any
type Loose = Record<string, any>;
const named = (fn: (p: Profile) => void = () => {}) => {
  const p = ownerDefaults();
  p.accounts.personName = 'Joe';
  fn(p);
  return p;
};
const scripts = (p: Profile) => embedded(generateOk(p).root);
const userOnce = (p: Profile) => scripts(p).get('UserOnce.ps1') ?? '';
const notUserOnce = (p: Profile) => [...scripts(p)].filter(([k]) => k !== 'UserOnce.ps1' && k !== 'health-config.json').map(([, v]) => v).join('\n');

describe('schema 20 folder view preferences', () => {
  it('both on by default for new deployments (owner default)', () => {
    expect(SCHEMA_VERSION).toBeGreaterThanOrEqual(20);
    expect(ownerDefaults().explorer).toMatchObject({ disableAutoGrouping: true, disableFolderTypeDiscovery: true });
  });

  it('a schema 19 profile generates what it did before: both off, nothing written', () => {
    const raw = JSON.parse(exportProfile(named())) as Loose;
    raw.schemaVersion = 19;
    delete raw.explorer.disableAutoGrouping;
    delete raw.explorer.disableFolderTypeDiscovery;
    const m = migrate(raw);
    expect(m.ok).toBe(true);
    if (!m.ok) return;
    expect(m.value.explorer).toMatchObject({ disableAutoGrouping: false, disableFolderTypeDiscovery: false });
    expect(m.notes.join(' ')).toMatch(/automatic grouping/);
    const back = importProfile(JSON.stringify(raw));
    expect(back.errors).toEqual([]);
    expect(userOnce(back.profile!)).not.toMatch(/FolderTypes|AllFolders/);
  });

  it('explicit choices in an imported profile are kept, whichever way they were set', () => {
    for (const [g, d] of [[true, false], [false, true], [false, false], [true, true]] as const) {
      const back = importProfile(exportProfile(named((q) => Object.assign(q.explorer, { disableAutoGrouping: g, disableFolderTypeDiscovery: d }))));
      expect(back.errors).toEqual([]);
      expect(back.profile!.explorer).toMatchObject({ disableAutoGrouping: g, disableFolderTypeDiscovery: d });
    }
  });

  it('two independent Basic settings in a Folder views card of the File Explorer page', () => {
    for (const path of ['explorer.disableAutoGrouping', 'explorer.disableFolderTypeDiscovery']) {
      expect(SETTINGS_BY_PATH.get(path)).toMatchObject({ section: 'explorer', control: 'checkbox', advanced: false, stages: ['userOnce'] });
    }
    expect((FIELD_GROUPS.explorer ?? []).find((c) => c.title === 'Folder views')?.paths).toEqual(['explorer.disableAutoGrouping', 'explorer.disableFolderTypeDiscovery']);
  });
});

describe('generated scripts', () => {
  it('grouping: a per-user copy of the folder types (only when absent), GroupBy cleared, structural groupings kept', () => {
    const s = noGroupingScript();
    expect(FOLDER_TYPES_LM).toBe('HKLM\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Explorer\\FolderTypes');
    expect(FOLDER_TYPES_CU).toBe('HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\FolderTypes');
    expect(s).toContain('if (-not (Test-Path -LiteralPath "Registry::$cu")) { reg.exe copy $lm $cu /s /f | Out-Null; };');
    expect(s).toContain("$v.SetValue('GroupBy', '', [Microsoft.Win32.RegistryValueKind]::String);");
    expect(GROUPING_KEPT).toEqual(['HomeFolder', 'StartMenu', 'Gallery', '*.Library']);
    expect(s).toContain("$kept = @('HomeFolder', 'StartMenu', 'Gallery', '*.Library');");
    // Only GroupBy changes: no view mode, sort, column, thumbnail or saved-view (Bags) changes, nothing deleted.
    expect(s).not.toMatch(/LogicalViewMode|SortByList|ColumnList|IconSize|IconsOnly|reg\.exe delete|Remove-Item|BagMRU|Streams/i);
  });

  it('folder type detection: one per-user value in the user\'s classes', () => {
    expect(ALL_FOLDERS_SHELL).toBe('HKCU\\Software\\Classes\\Local Settings\\Software\\Microsoft\\Windows\\Shell\\Bags\\AllFolders\\Shell');
    expect(noFolderTypeDiscoveryScript()).toContain(`reg.exe add "${ALL_FOLDERS_SHELL}" /v FolderType /t REG_SZ /d NotSpecified /f;`);
  });

  it('both on: written as the deployment user (UserOnce), never to SYSTEM, specialize or the Default User hive; Explorer restarts once', () => {
    const p = named();
    const uo = userOnce(p);
    expect(uo).toContain(noGroupingScript().split('\n')[1]!.trim());
    expect(uo).toContain('/v FolderType /t REG_SZ /d NotSpecified');
    expect(uo.match(/Stop-Process -Force;/g)?.length).toBe(1);
    expect(notUserOnce(p)).not.toMatch(/Explorer\\FolderTypes|AllFolders|NotSpecified/);
  });

  it('either one can be turned off without affecting the other', () => {
    const g = userOnce(named((q) => (q.explorer.disableFolderTypeDiscovery = false)));
    expect(g).toContain("$cu = 'HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\FolderTypes';");
    expect(g).not.toMatch(/AllFolders|NotSpecified/);
    const d = userOnce(named((q) => (q.explorer.disableAutoGrouping = false)));
    expect(d).toContain('/v FolderType /t REG_SZ /d NotSpecified');
    expect(d).not.toMatch(/Explorer\\FolderTypes|GroupBy/);
    const none = named((q) => Object.assign(q.explorer, { disableAutoGrouping: false, disableFolderTypeDiscovery: false, classicContextMenu: false }));
    expect(userOnce(none)).not.toMatch(/FolderTypes|AllFolders|GroupBy/);
  });

  it('other Explorer preferences are generated exactly as before', () => {
    const on = scripts(named());
    const off = scripts(named((q) => Object.assign(q.explorer, { disableAutoGrouping: false, disableFolderTypeDiscovery: false })));
    expect(on.get('DefaultUser.ps1')).toBe(off.get('DefaultUser.ps1'));
    expect(on.get('Specialize.ps1')).toBe(off.get('Specialize.ps1'));
    expect(userOnce(named())).toContain("-Name 'LaunchTo' -Type 'DWord' -Value 1;");
  });
});

describe('review and health', () => {
  it('review summary in words', () => {
    expect(reviewSummary(named()).personalization.folderViews).toBe('No automatic file grouping; no automatic folder type detection');
    expect(reviewSummary(named((q) => (q.explorer.disableAutoGrouping = false))).personalization.folderViews).toBe('No automatic folder type detection');
    expect(reviewSummary(named((q) => Object.assign(q.explorer, { disableAutoGrouping: false, disableFolderTypeDiscovery: false }))).personalization.folderViews).toBe('Windows default');
  });

  it('health: read back from the deployment user\'s registry, independently', () => {
    const ids = (p: Profile) => customizationAdapters(p).filter((c) => c.id.startsWith('explorer.disable'));
    expect(ids(named()).map((c) => [c.id, c.scope, c.registry.path, c.registry.name, c.registry.expected])).toEqual([
      ['explorer.disableAutoGrouping.folderTypes', 'user', `Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\FolderTypes\\${DOWNLOADS_FOLDER_TYPE}`, 'CanonicalName', 'Downloads'],
      ['explorer.disableAutoGrouping', 'user', `Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\FolderTypes\\${DOWNLOADS_FOLDER_TYPE}\\TopViews\\{00000000-0000-0000-0000-000000000000}`, 'GroupBy', ''],
      ['explorer.disableFolderTypeDiscovery', 'user', 'Software\\Classes\\Local Settings\\Software\\Microsoft\\Windows\\Shell\\Bags\\AllFolders\\Shell', 'FolderType', 'NotSpecified'],
    ]);
    expect(ids(named((q) => (q.explorer.disableAutoGrouping = false))).map((c) => c.id)).toEqual(['explorer.disableFolderTypeDiscovery']);
    expect(ids(named((q) => (q.explorer.disableFolderTypeDiscovery = false))).map((c) => c.id)).toEqual(['explorer.disableAutoGrouping.folderTypes', 'explorer.disableAutoGrouping']);
  });

  it('no new final deployment warning or acknowledgment', () => {
    const view = (p: Profile) => considerations(p).map((c) => [c.id, c.level, c.ack]);
    expect(view(named())).toEqual(view(named((q) => Object.assign(q.explorer, { disableAutoGrouping: false, disableFolderTypeDiscovery: false }))));
  });
});
