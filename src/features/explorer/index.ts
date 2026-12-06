import type { GenContext } from '../../engine/context';
import type { SettingDef } from '../../engine/settings/types';
import { HKU_DEFAULT, regAdd } from '../shared';

const ADVANCED = `${HKU_DEFAULT}\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced`;
const EXPLORER = `${HKU_DEFAULT}\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer`;

/** Per-user folder type defaults: Explorer uses this copy instead of HKLM's (the mechanism WinSetView uses). */
export const FOLDER_TYPES_LM = 'HKLM\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Explorer\\FolderTypes';
export const FOLDER_TYPES_CU = 'HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\FolderTypes';
/** The per-user default for every folder without a saved view or explicit template. */
export const ALL_FOLDERS_SHELL = 'HKCU\\Software\\Classes\\Local Settings\\Software\\Microsoft\\Windows\\Shell\\Bags\\AllFolders\\Shell';
/** Folder types whose grouping is structure, not automatic file grouping: Home (pinned / recent), Start menu, Gallery, libraries (by location). */
export const GROUPING_KEPT = ['HomeFolder', 'StartMenu', 'Gallery', '*.Library'];

/**
 * UserOnce (the deployment user, at first sign-in): copies Windows' folder type defaults into the user's
 * own key once (an existing copy is kept), then clears GroupBy wherever it is set, except the folder
 * types in GROUPING_KEPT. Sorting, view modes, columns and thumbnails are untouched; Group by stays
 * available in every folder. Open and Save dialogs read the same defaults. Idempotent.
 */
export function noGroupingScript(): string {
  const kept = GROUPING_KEPT.map((k) => `'${k}'`).join(', ');
  return [
    '# File Explorer: folder views without automatic grouping (WDB schema 20).',
    `$lm = '${FOLDER_TYPES_LM}';`,
    `$cu = '${FOLDER_TYPES_CU}';`,
    "if (-not (Test-Path -LiteralPath \"Registry::$cu\")) { reg.exe copy $lm $cu /s /f | Out-Null; };",
    `$kept = @(${kept});`,
    '$cleared = 0;',
    'foreach ($ft in @(Get-ChildItem -LiteralPath "Registry::$cu" -ErrorAction SilentlyContinue)) {',
    "  $name = [string] $ft.GetValue('CanonicalName');",
    '  if (@($kept | Where-Object { $name -like $_ }).Count) { continue; };',
    "  $tv = $ft.OpenSubKey('TopViews');",
    '  if ($null -eq $tv) { continue; };',
    '  foreach ($id in $tv.GetSubKeyNames()) {',
    '    $v = $tv.OpenSubKey($id, $true);',
    "    if ($null -ne $v -and [string] $v.GetValue('GroupBy') -ne '') { $v.SetValue('GroupBy', '', [Microsoft.Win32.RegistryValueKind]::String); $cleared++; };",
    '    if ($null -ne $v) { $v.Close(); };',
    '  };',
    '  $tv.Close();',
    '};',
    "'Folder views: automatic grouping cleared in {0} default view(s).' -f $cleared;",
  ].join('\n');
}

/** UserOnce: folders without an explicit template are no longer retyped by their content. Idempotent. */
export function noFolderTypeDiscoveryScript(): string {
  return `# File Explorer: no automatic folder type detection (WDB schema 20).\nreg.exe add "${ALL_FOLDERS_SHELL}" /v FolderType /t REG_SZ /d NotSpecified /f;`;
}

export const settings: SettingDef[] = [
  {
    path: 'explorer.showFileExtensions',
    section: 'explorer',
    label: 'Always show file extensions',
    control: 'checkbox',
    description: 'Helps spot disguised files such as "invoice.pdf.exe".',
    applicability: 'Windows 10/11',
    stages: ['defaultUser'],
    mapping: `${ADVANCED}\\HideFileExt = 0`,
    advanced: false,
    verification: 'upstream-tested',
  },
  {
    path: 'explorer.hiddenFiles',
    section: 'explorer',
    label: 'Hidden files',
    control: 'radio',
    choices: [
      { value: 'hideAll', label: 'Hide hidden and protected operating system files (Windows default)' },
      { value: 'showHidden', label: 'Show hidden files, hide protected OS files' },
      { value: 'showAll', label: 'Show all files' },
    ],
    description: '',
    applicability: 'Windows 10/11',
    stages: ['defaultUser'],
    mapping: `${ADVANCED}\\Hidden = 1 (show) and ShowSuperHidden = 1 (show protected)`,
    advanced: false,
    verification: 'upstream-tested',
  },
  {
    path: 'explorer.launchToThisPC',
    section: 'explorer',
    label: 'Open File Explorer to This PC',
    control: 'checkbox',
    description: 'Affects where File Explorer opens. This is separate from the This PC desktop icon.',
    applicability: 'Windows 10/11',
    stages: ['userOnce'],
    mapping: 'UserOnce.ps1: HKCU\\…\\Explorer\\Advanced\\LaunchTo = 1',
    advanced: false,
    verification: 'upstream-tested',
  },
  {
    path: 'explorer.classicContextMenu',
    section: 'explorer',
    label: 'Use the classic (Windows 10) context menu',
    control: 'checkbox',
    description: 'Owner default keeps the native Windows 11 context menu.',
    applicability: 'Windows 11',
    stages: ['userOnce'],
    mapping: 'UserOnce.ps1: HKCU\\Software\\Classes\\CLSID\\{86ca1aa0-34aa-4e8b-a509-50c905bae2a2}\\InprocServer32 (empty default); restart Explorer',
    advanced: true,
    verification: 'upstream-tested',
  },
  {
    path: 'explorer.disableAutoGrouping',
    section: 'explorer',
    label: 'Turn off automatic file grouping',
    control: 'checkbox',
    description:
      'Files appear in one continuous list instead of groups such as "Earlier this week" (Downloads, search results and other folder types that group by date, type, size or name), including in Open and Save dialogs. Sorting, views and thumbnails are unchanged, and Group by stays available in every folder. Home, libraries and the Start menu keep their own layout.',
    applicability: 'Windows 10/11',
    stages: ['userOnce'],
    mapping: 'UserOnce.ps1: copy of HKLM\\…\\Explorer\\FolderTypes to HKCU (once), TopViews GroupBy = "" (as WinSetView does)',
    advanced: false,
    verification: 'upstream-tested',
  },
  {
    path: 'explorer.disableFolderTypeDiscovery',
    section: 'explorer',
    label: 'Turn off automatic folder type detection',
    control: 'checkbox',
    description:
      'Windows stops switching a folder to the Pictures, Music or Videos layout because of the files in it. Folders without a template of their own, including Documents, Pictures, Music and Videos, open as General items; Downloads keeps its own layout. A template chosen with "Customize this folder" is kept.',
    applicability: 'Windows 10/11',
    stages: ['userOnce'],
    mapping: 'UserOnce.ps1: HKCU\\Software\\Classes\\Local Settings\\…\\Shell\\Bags\\AllFolders\\Shell\\FolderType = NotSpecified',
    advanced: false,
    verification: 'upstream-tested',
  },
  {
    path: 'explorer.hideInfoTip',
    section: 'explorer',
    label: 'Hide pop-up descriptions for folder and desktop items',
    control: 'checkbox',
    description: '',
    applicability: 'Windows 10/11',
    stages: ['defaultUser'],
    mapping: `${ADVANCED}\\ShowInfoTip = 0`,
    advanced: true,
    verification: 'upstream-tested',
  },
  {
    path: 'explorer.removeShortcutArrows',
    section: 'explorer',
    label: 'Remove shortcut arrow overlays',
    control: 'checkbox',
    description:
      'Undocumented shell tweak: replaces shell icon index 29 (shortcut overlay) with a blank icon from imageres.dll. Not part of upstream. Some builds show black squares instead; verify in a VM. Thumbnail overlays are unchanged.',
    applicability: 'Windows 10/11 (undocumented)',
    risk: 'Not a supported Microsoft setting and may stop working or render incorrectly after feature updates. Undo by deleting the "29" value.',
    stages: ['specialize'],
    mapping: 'HKLM\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Shell Icons\\29 = "%SystemRoot%\\System32\\imageres.dll,-17" (REG_EXPAND_SZ)',
    advanced: false,
    verification: 'unverified',
  },
  {
    path: 'explorer.showEndTask',
    section: 'explorer',
    label: 'Show "End task" in taskbar right-click menu',
    control: 'checkbox',
    description: '',
    applicability: 'Windows 11 23H2+',
    stages: ['defaultUser'],
    mapping: `${ADVANCED}\\TaskbarDeveloperSettings\\TaskbarEndTask = 1`,
    advanced: true,
    verification: 'upstream-tested',
  },
  {
    path: 'explorer.hideRecentInHome',
    section: 'explorer',
    label: 'Hide recent files in File Explorer Home / Quick access',
    control: 'checkbox',
    description: 'On (default): turns off "Show recently used files" in Folder Options for new users. The files themselves are never touched; each user can turn the options back on.',
    applicability: 'Windows 10/11',
    stages: ['defaultUser'],
    mapping: `${EXPLORER}\\ShowRecent = 0`,
    advanced: false,
    verification: 'documented',
  },
  {
    path: 'explorer.hideFrequentFolders',
    section: 'explorer',
    label: 'Hide frequently used folders in File Explorer Home / Quick access',
    control: 'checkbox',
    description: 'On (default): turns off "Show frequently used folders" in Folder Options for new users, so Quick access lists only the folders the user pins.',
    applicability: 'Windows 10/11',
    stages: ['defaultUser'],
    mapping: `${EXPLORER}\\ShowFrequent = 0`,
    advanced: false,
    verification: 'documented',
  },
];

export function modify(ctx: GenContext): void {
  const e = ctx.profile.explorer;
  const du = ctx.seq.defaultUser;
  if (e.showFileExtensions) du.append(regAdd(ADVANCED, 'HideFileExt', 0));
  if (e.hiddenFiles === 'showAll') du.append([regAdd(ADVANCED, 'Hidden', 1), regAdd(ADVANCED, 'ShowSuperHidden', 1)].join('\n'));
  if (e.hiddenFiles === 'showHidden') du.append(regAdd(ADVANCED, 'Hidden', 1));
  if (e.classicContextMenu) {
    ctx.seq.userOnce.append('reg.exe add "HKCU\\Software\\Classes\\CLSID\\{86ca1aa0-34aa-4e8b-a509-50c905bae2a2}\\InprocServer32" /ve /f;');
    ctx.seq.userOnce.requestExplorerRestart();
  }
  if (e.launchToThisPC) {
    ctx.seq.userOnce.append("Set-ItemProperty -LiteralPath 'Registry::HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced' -Name 'LaunchTo' -Type 'DWord' -Value 1;");
  }
  if (e.showEndTask) du.append(regAdd(`${ADVANCED}\\TaskbarDeveloperSettings`, 'TaskbarEndTask', 1));
  if (e.hideInfoTip) du.append(regAdd(ADVANCED, 'ShowInfoTip', 0));
  if (e.hideRecentInHome) du.append(regAdd(EXPLORER, 'ShowRecent', 0));
  if (e.hideFrequentFolders) du.append(regAdd(EXPLORER, 'ShowFrequent', 0));
  // Schema 20: written as the deployment user (UserOnce), never to SYSTEM or the Default User hive:
  // the class settings live in the user's UsrClass.dat, which exists only after the first sign-in.
  if (e.disableAutoGrouping) ctx.seq.userOnce.append(noGroupingScript());
  if (e.disableFolderTypeDiscovery) ctx.seq.userOnce.append(noFolderTypeDiscoveryScript());
  if (e.disableAutoGrouping || e.disableFolderTypeDiscovery) ctx.seq.userOnce.requestExplorerRestart();
  if (e.removeShortcutArrows) {
    ctx.seq.specialize.append(regAdd('HKLM\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Shell Icons', '29', '%SystemRoot%\\System32\\imageres.dll,-17', 'REG_EXPAND_SZ'));
  }
}
