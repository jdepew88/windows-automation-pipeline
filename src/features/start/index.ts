import type { GenContext } from '../../engine/context';
import type { SettingDef } from '../../engine/settings/types';
import type { Profile } from '../../engine/schema/profile';
import type { Issue } from '../../engine/validation/issues';
import { START_FOLDERS } from '../../data';
import { UPSTREAM_RESOURCES } from '../../engine/resources/upstream';
import { HKLM_POLICIES, HKU_DEFAULT, regAdd } from '../shared';

const ADVANCED = `${HKU_DEFAULT}\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced`;

export const settings: SettingDef[] = [
  {
    path: 'start.pinsMode',
    section: 'start',
    label: 'Start menu pins',
    control: 'radio',
    choices: [
      { value: 'empty', label: 'Empty pinned layout: remove the standard and promotional pins (owner default)' },
      { value: 'default', label: 'Windows default pins' },
      { value: 'custom', label: 'Custom pinned layout (ConfigureStartPins JSON)' },
    ],
    description:
      'Applied through the Start/ConfigureStartPins MDM policy value. Removing a pin never uninstalls the application: everything stays in All apps, and the user can pin applications again after the deployment. Windows 11 has no documented setting that opens Start in the All apps view; with an empty layout and the recommendations hidden, All apps is one click away.',
    applicability: 'Windows 11 (build ≥ 20000)',
    stages: ['specialize'],
    mapping: 'SetStartPins.ps1 (upstream): HKLM\\SOFTWARE\\Microsoft\\PolicyManager\\current\\device\\Start\\ConfigureStartPins',
    advanced: true,
    verification: 'upstream-tested',
  },
  {
    path: 'start.pinsJson',
    section: 'start',
    label: 'ConfigureStartPins JSON',
    control: 'textarea',
    placeholder: '{"pinnedList":[{"desktopAppLink":"%ALLUSERSPROFILE%\\\\Microsoft\\\\Windows\\\\Start Menu\\\\Programs\\\\File Explorer.lnk"}]}',
    description: 'Must be valid JSON in the documented ConfigureStartPins format.',
    applicability: 'Windows 11',
    stages: ['specialize'],
    mapping: 'Value of ConfigureStartPins',
    advanced: true,
    visibleWhen: (p) => p.start.pinsMode === 'custom',
    verification: 'upstream-tested',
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
    description: 'Turns off "Show recommendations for tips, shortcuts, new apps, and more" for new users. Promoted apps such as TikTok or Instagram are not pinned by an empty pinned layout either.',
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
    description: 'On (default): recently opened files are not listed in Start, Jump Lists or File Explorer. Turns off the Windows option "Show recently opened items in Start, Jump Lists, and File Explorer" for every new user account; each user can turn it back on in Settings. Off: Windows keeps its own default (recent files shown).',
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
    description: 'On (default): newly installed apps are not listed under "Recently added" in Start. Sets the policy "Remove Recently added list from Start Menu" (Start/HideRecentlyAddedApps) for every user; Settings then shows the option as managed by your organization. Microsoft documents it for Windows 10 version 1703 and later and does not list Windows 11 separately, so a Windows 11 Start menu design that ignores the policy can still show new apps. Off: nothing is configured.',
    applicability: 'Windows 10 1703+ (Windows 11 not listed separately by Microsoft)',
    stages: ['specialize'],
    mapping: `${HKLM_POLICIES}\\Windows\\Explorer\\HideRecentlyAddedApps = 1`,
    advanced: false,
    verification: 'documented',
  },
];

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
  const s = ctx.profile.start;
  if (s.pinsMode === 'default') return;
  const json = s.pinsMode === 'empty' ? '{"pinnedList":[]}' : s.pinsJson.trim();
  const ps1 = ctx.embedFile('SetStartPins.ps1', `$json = '${json.replace(/'/g, "''")}';\n${UPSTREAM_RESOURCES['SetStartPins.ps1']}`);
  ctx.seq.specialize.invokeFile(ps1);
}

/** Schema 12: recent items and recommendations in Start (new users, plus the recently-added policy). */
export function modifyRecent(ctx: GenContext): void {
  const s = ctx.profile.start;
  if (s.hideRecommendations) ctx.seq.defaultUser.append(regAdd(ADVANCED, 'Start_IrisRecommendations', 0));
  if (s.hideRecentFiles) ctx.seq.defaultUser.append(regAdd(ADVANCED, 'Start_TrackDocs', 0));
  if (s.hideRecentlyAddedApps) ctx.seq.specialize.append(regAdd(`${HKLM_POLICIES}\\Windows\\Explorer`, 'HideRecentlyAddedApps', 1));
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
