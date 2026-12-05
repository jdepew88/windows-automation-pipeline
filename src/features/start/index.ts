import type { GenContext } from '../../engine/context';
import type { SettingDef } from '../../engine/settings/types';
import type { Profile } from '../../engine/schema/profile';
import type { Issue } from '../../engine/validation/issues';
import { START_FOLDERS } from '../../data';
import { UPSTREAM_RESOURCES } from '../../engine/resources/upstream';
import { HKLM_POLICIES, HKU_DEFAULT, regAdd } from '../shared';

const ADVANCED = `${HKU_DEFAULT}\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced`;
const START = `${HKU_DEFAULT}\\Software\\Microsoft\\Windows\\CurrentVersion\\Start`;

export const settings: SettingDef[] = [
  {
    path: 'start.pinsMode',
    section: 'start',
    label: 'Start menu pins',
    control: 'radio',
    choices: [
      { value: 'essentials', label: 'Essentials: Edge, Settings, Control Panel, Microsoft Store, File Explorer (owner default)' },
      { value: 'minimal', label: 'Minimal: Microsoft Edge and Settings only' },
      { value: 'empty', label: 'Empty pinned layout: remove the standard and promotional pins' },
      { value: 'default', label: 'Windows default pins' },
      { value: 'custom', label: 'Custom pinned layout (ConfigureStartPins JSON)' },
    ],
    description:
      `Essentials (default: Microsoft Edge, Settings, Control Panel, Microsoft Store and File Explorer, in that order) and Minimal (Edge and Settings) are initial layouts, not enforced ones: they are written with "applyOnce": true, which Windows 11 24H2 with KB5062660 or later (and 25H2) applies once, keeping the user's changes. Earlier builds ignore applyOnce and would restore the pins at every sign-in, so on those builds the deployment removes the pin value when it finishes; the pins stay and the user can pin and unpin freely (accounts created later then start with Windows' own pins). Without any deployment stage nothing removes it on those earlier builds. No promotional apps, Store promotions or games are pinned. Empty and custom layouts behave as before: the policy value stays and Windows re-applies it at each sign-in unless the JSON says "applyOnce": true. Removing a pin never uninstalls anything: every app stays in All apps.`,
    applicability: 'Windows 11 (build ≥ 20000); one-time application needs 24H2 with KB5062660, otherwise until the deployment finishes',
    stages: ['specialize'],
    mapping:
      'SetStartPins.ps1 (upstream): HKLM\\SOFTWARE\\Microsoft\\PolicyManager\\current\\device\\Start\\ConfigureStartPins (minimal: {"applyOnce":true,"pinnedList":[…]}, removed at the end of the deployment only on builds that ignore applyOnce). Essentials: desktopAppLink %ALLUSERSPROFILE%\\…\\Programs\\Microsoft Edge.lnk, packagedAppId windows.immersivecontrolpanel_cw5n1h2txyewy!microsoft.windows.immersivecontrolpanel (Settings), desktopAppId Microsoft.Windows.ControlPanel, packagedAppId Microsoft.WindowsStore_8wekyb3d8bbwe!App, desktopAppId Microsoft.Windows.Explorer (the AppIDs Get-StartApps reports; identities, never display names). Minimal: the first two.',
    advanced: true,
    verification: 'documented',
  },
  {
    path: 'start.pinsJson',
    section: 'start',
    label: 'ConfigureStartPins JSON',
    control: 'textarea',
    placeholder: '{"pinnedList":[{"desktopAppLink":"%ALLUSERSPROFILE%\\\\Microsoft\\\\Windows\\\\Start Menu\\\\Programs\\\\File Explorer.lnk"}]}',
    description: 'Must be valid JSON in the documented ConfigureStartPins format. Add "applyOnce": true for a layout applied only once (24H2 with KB5062660 or later); without it Windows re-applies the layout at each sign-in.',
    applicability: 'Windows 11',
    stages: ['specialize'],
    mapping: 'Value of ConfigureStartPins',
    advanced: true,
    visibleWhen: (p) => p.start.pinsMode === 'custom',
    verification: 'upstream-tested',
  },
  {
    path: 'start.allAppsView',
    section: 'start',
    label: 'All apps view',
    control: 'radio',
    choices: [
      { value: 'list', label: 'List: every app alphabetically (owner default)' },
      { value: 'category', label: 'Category' },
      { value: 'grid', label: 'Grid' },
      { value: 'windowsDefault', label: 'Windows default (nothing written)' },
    ],
    description:
      'The redesigned Start menu (Windows 11 24H2 and 25H2 with the update KB5067036 or later) has Pinned, Recommended/Recent and All sections, and shows All apps as Category, Grid or List. Microsoft documents no setting for the default view; its only related policy, HideCategoryView, forces Grid. WDB therefore sets the per-user preference the Start menu itself stores (AllAppsViewMode) as a starting value, and the user can switch views at any time. The value is written only on builds that have the redesigned Start menu: at Windows Setup, and again for the deployment user at the end of the deployment, because Windows Update may have installed the new Start menu in the meantime. The result is verified and reported. Earlier builds already list All apps alphabetically, so nothing is written there.',
    applicability: 'Windows 11 24H2/25H2 with KB5067036+ (build 26100/26200.7019 or later); not a documented Microsoft setting',
    risk: 'A community-documented value (0 Category, 1 Grid, 2 List), not a Microsoft-documented one. A future Start menu update may ignore or reset it; the deployment report says whether it held.',
    stages: ['defaultUser'],
    mapping: 'HKU\\DefaultUser\\Software\\Microsoft\\Windows\\CurrentVersion\\Start\\AllAppsViewMode (0 = Category, 1 = Grid, 2 = List), build-gated; HKEY_USERS\\<deployment user>\\… at the end of the deployment',
    advanced: false,
    verification: 'unverified',
  },
  {
    path: 'start.foldersMode',
    section: 'start',
    label: 'Folders next to the power button',
    control: 'radio',
    choices: [
      { value: 'default', label: 'Windows default' },
      { value: 'custom', label: 'Show only the folders selected below' },
    ],
    description: '',
    applicability: 'Windows 11',
    stages: ['userOnce'],
    mapping: 'UserOnce.ps1: HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Start\\VisiblePlaces (REG_BINARY concatenated folder GUIDs)',
    advanced: false,
    verification: 'upstream-tested',
  },
  {
    path: 'start.folders',
    section: 'start',
    label: 'Folders on Start',
    control: 'custom',
    choices: () => START_FOLDERS.map((f) => ({ value: f.Id, label: f.DisplayName })),
    description: 'Owner default: Downloads, Personal folder, Pictures and Settings shown; the others hidden.',
    applicability: 'Windows 11',
    stages: ['userOnce'],
    mapping: 'GUID bytes from upstream resource/StartFolder.json',
    advanced: false,
    visibleWhen: (p) => p.start.foldersMode === 'custom',
    verification: 'upstream-tested',
  },
  {
    path: 'start.hideRecommendations',
    section: 'start',
    label: 'Hide recommendations, tips and promoted apps in Start',
    control: 'checkbox',
    description: 'Turns off "Show recommendations for tips, shortcuts, new apps, and more" for new users. Promoted apps such as TikTok or Instagram are not pinned by the minimal or empty layouts either.',
    applicability: 'Windows 11 22H2+',
    stages: ['defaultUser'],
    mapping: `${ADVANCED}\\Start_IrisRecommendations = 0`,
    advanced: false,
    verification: 'documented',
  },
  {
    path: 'start.hideRecentFiles',
    section: 'start',
    label: 'Hide recently opened files (Start, Jump Lists and File Explorer)',
    control: 'checkbox',
    description: 'On (default): recently opened files are not listed in Start, Jump Lists or File Explorer. Turns off the Windows option "Show recently opened items in Start, Jump Lists, and File Explorer" for every new user account; each user can turn it back on in Settings. Files themselves are never touched. Off: Windows keeps its own default (recent files shown).',
    applicability: 'Windows 10/11',
    stages: ['defaultUser'],
    mapping: `${ADVANCED}\\Start_TrackDocs = 0`,
    advanced: false,
    verification: 'documented',
  },
  {
    path: 'start.hideRecentlyAddedApps',
    section: 'start',
    label: 'Hide the "Recently added" list in Start',
    control: 'checkbox',
    description: 'On (default): newly installed apps are not listed under "Recently added" in Start. Sets the policy "Remove Recently added list from Start Menu" (Start/HideRecentlyAddedApps); Settings then shows the option as managed by your organization. Off: nothing is configured.',
    applicability: 'Windows 10 1703+ / Windows 11',
    stages: ['specialize'],
    mapping: `${HKLM_POLICIES}\\Windows\\Explorer\\HideRecentlyAddedApps = 1`,
    advanced: false,
    verification: 'documented',
  },
  {
    path: 'start.suppressNewAppLabels',
    section: 'start',
    label: 'Try to suppress "New" labels on installed apps',
    control: 'checkbox',
    description:
      'Best effort. A fresh deployment installs every app at once, so Start marks them all "New". Windows 11 has no documented setting for this label: WDB turns off the older "highlight newly installed programs" preference for new users (Start_NotifyNewApps = 0), which some Windows builds ignore. A label always clears when you open the app or right-click it in All apps, and otherwise after a few days. The report records the preference, not whether the labels disappeared.',
    applicability: 'Windows 10/11 (effect not guaranteed on Windows 11)',
    stages: ['defaultUser'],
    mapping: `${ADVANCED}\\Start_NotifyNewApps = 0 (legacy preference; community-documented, unverified on current Windows 11 builds)`,
    advanced: false,
    verification: 'unverified',
  },
  {
    path: 'start.hideMostUsedApps',
    section: 'start',
    label: 'Hide most used apps in Start',
    control: 'checkbox',
    description:
      'On (default): for every new user account, turns off app-launch tracking (Settings › Privacy & security › General › "Let Windows improve Start and search results by tracking app launches"), which Start\'s most used list is built from, and the "Show most used apps" preference itself. Preferences, not policies: each user can turn them back on.',
    applicability: 'Windows 10/11',
    stages: ['defaultUser'],
    mapping: `${ADVANCED}\\Start_TrackProgs = 0 (app-launch tracking); ${START}\\ShowFrequentList = 0 (the Settings toggle on newer builds; community-documented)`,
    advanced: false,
    verification: 'documented',
  },
  {
    path: 'start.hideRecommendedSection',
    section: 'start',
    label: 'Remove the Recommended / Recent section with a policy',
    control: 'checkbox',
    description:
      'Off (default): the section is emptied by the user preferences above, which each user can change back. On: the documented policy "Remove Recommended section from Start Menu" (Start/HideRecommendedSection), which users cannot override in Settings. Microsoft has supported it on Windows 11 SE and Education; other editions may ignore it.',
    applicability: 'Windows 11 (edition-dependent; verify on the target build)',
    risk: 'An enforced policy: Settings shows the option as managed by your organization.',
    stages: ['specialize'],
    mapping: `${HKLM_POLICIES}\\Windows\\Explorer\\HideRecommendedSection = 1`,
    advanced: true,
    verification: 'documented',
  },
];

/** The registry value of each All apps view (community-documented; see the setting). */
export const ALL_APPS_VIEW_MODE: Record<Exclude<Profile['start']['allAppsView'], 'windowsDefault'>, number> = { category: 0, grid: 1, list: 2 };

/**
 * PowerShell condition: this Windows build has the redesigned Start menu (24H2/25H2 with KB5067036,
 * UBR 7019, or any later build). Shared by the Default User stage and the end of the deployment.
 */
export const NEW_START_CONDITION =
  "($wdbOs = Get-ItemProperty -LiteralPath 'Registry::HKLM\\SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion' -ErrorAction 'SilentlyContinue') -and ([int] $wdbOs.CurrentBuildNumber -gt 26200 -or (([int] $wdbOs.CurrentBuildNumber -in 26100, 26200) -and [int] $wdbOs.UBR -ge 7019))";

/** Microsoft Learn's example entries for Microsoft Edge and Settings. */
export const MINIMAL_PINS = [
  { desktopAppLink: '%ALLUSERSPROFILE%\\Microsoft\\Windows\\Start Menu\\Programs\\Microsoft Edge.lnk' },
  { packagedAppId: 'windows.immersivecontrolpanel_cw5n1h2txyewy!microsoft.windows.immersivecontrolpanel' },
];

/**
 * Schema 15: the five essential pins, in order. Identities only (the AppIDs Get-StartApps reports on
 * Windows 11: Control Panel and File Explorer are shell apps with a desktopAppId, the Store is a
 * packaged app), so they work in every display language and need no shortcut file.
 */
export const ESSENTIAL_PINS = [
  ...MINIMAL_PINS,
  { desktopAppId: 'Microsoft.Windows.ControlPanel' },
  { packagedAppId: 'Microsoft.WindowsStore_8wekyb3d8bbwe!App' },
  { desktopAppId: 'Microsoft.Windows.Explorer' },
];

/** Names for reports, in pin order. */
export const ESSENTIAL_PIN_NAMES = ['Microsoft Edge', 'Settings', 'Control Panel', 'Microsoft Store', 'File Explorer'];

/** The ConfigureStartPins JSON for a pins mode (null = Windows default, nothing written). */
export function startPinsJson(s: Profile['start']): string | null {
  if (s.pinsMode === 'default') return null;
  // Empty and custom layouts are written exactly as before schema 14 (saved profiles generate the same file).
  if (s.pinsMode === 'empty') return '{"pinnedList":[]}';
  if (s.pinsMode === 'minimal') return JSON.stringify({ applyOnce: true, pinnedList: MINIMAL_PINS });
  if (s.pinsMode === 'essentials') return JSON.stringify({ applyOnce: true, pinnedList: ESSENTIAL_PINS });
  return s.pinsJson.trim();
}

/** Schema 14: only the minimal layout is an initial (one-time) layout, finished at the end of the deployment. */
export const startPinsOneTime = (s: Profile['start']): boolean => s.pinsMode === 'minimal' || s.pinsMode === 'essentials';

export function validate(p: Profile, issues: Issue[]): void {
  if (p.start.pinsMode === 'custom') {
    try {
      JSON.parse(p.start.pinsJson);
    } catch {
      issues.push({ severity: 'error', path: 'start.pinsJson', message: 'Start pins must be valid JSON.' });
    }
  }
  const known = new Set(START_FOLDERS.map((f) => f.Id));
  for (const id of Object.keys(p.start.folders)) {
    if (!known.has(id)) issues.push({ severity: 'error', path: 'start.folders', message: `Unknown Start folder "${id}".` });
  }
}

function base64ToBytes(b64: string): number[] {
  return [...atob(b64)].map((c) => c.charCodeAt(0));
}

function bytesToBase64(bytes: number[]): string {
  return btoa(String.fromCharCode(...bytes));
}

export function modifyPins(ctx: GenContext): void {
  const json = startPinsJson(ctx.profile.start);
  if (json === null) return;
  const ps1 = ctx.embedFile('SetStartPins.ps1', `$json = '${json.replace(/'/g, "''")}';\n${UPSTREAM_RESOURCES['SetStartPins.ps1']}`);
  ctx.seq.specialize.invokeFile(ps1);
}

/** Recent items, recommendations and the All apps view in Start (new users, plus the documented policies). */
export function modifyRecent(ctx: GenContext): void {
  const s = ctx.profile.start;
  const du = ctx.seq.defaultUser;
  if (s.hideRecommendations) du.append(regAdd(ADVANCED, 'Start_IrisRecommendations', 0));
  if (s.hideRecentFiles) du.append(regAdd(ADVANCED, 'Start_TrackDocs', 0));
  if (s.hideRecentlyAddedApps) {
    ctx.seq.specialize.append(regAdd(`${HKLM_POLICIES}\\Windows\\Explorer`, 'HideRecentlyAddedApps', 1));
  }
  if (s.suppressNewAppLabels) du.append(regAdd(ADVANCED, 'Start_NotifyNewApps', 0));
  if (s.hideMostUsedApps) du.append([regAdd(ADVANCED, 'Start_TrackProgs', 0), regAdd(START, 'ShowFrequentList', 0)].join('\n'));
  if (s.hideRecommendedSection) ctx.seq.specialize.append(regAdd(`${HKLM_POLICIES}\\Windows\\Explorer`, 'HideRecommendedSection', 1));
  if (s.allAppsView !== 'windowsDefault') {
    // Build-gated: only the redesigned Start menu reads this value; nothing is written elsewhere.
    du.append(`if (${NEW_START_CONDITION}) { ${regAdd(START, 'AllAppsViewMode', ALL_APPS_VIEW_MODE[s.allAppsView])} }`);
  }
}

export function modifyFolders(ctx: GenContext): void {
  const s = ctx.profile.start;
  if (s.foldersMode !== 'custom') return;
  const sorted = [...START_FOLDERS].sort((a, b) => (a.Id < b.Id ? -1 : 1));
  const bytes = sorted.filter((f) => s.folders[f.Id]).flatMap((f) => base64ToBytes(f.Bytes));
  ctx.seq.userOnce.append(
    `Set-ItemProperty -Path 'Registry::HKEY_CURRENT_USER\\Software\\Microsoft\\Windows\\CurrentVersion\\Start' -Name 'VisiblePlaces' -Value $( [convert]::FromBase64String('${bytesToBase64(bytes)}') ) -Type 'Binary';`,
  );
}
