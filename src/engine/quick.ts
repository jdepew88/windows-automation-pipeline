import type { Profile } from './schema/profile';
import { featureChanges } from '../features/windows-features';
import { securityPackages } from './applications';
import type { Issue } from './validation/issues';
import { lookup } from '../data';
import { resolveIdentity } from './naming';
import { ownerDefaults, hasSecrets } from './profiles';
import { diffProfiles } from './profiles/diff';
import { AUTOLOGON_WARNING } from '../features/accounts';
import { BYPASSES, enabledBypasses } from '../features/setup';
import { SETTINGS_BY_PATH } from '../features';
import { BUILTIN_PROFILES, UNIVERSAL_PROFILES } from './applications/builtin';
import { allProfiles, installable, resolveSelection, type SelectionResult } from './applications/selection';
import { toggleProfile } from './applications/profiles';
import { applicationsActive, isReviewed, recommendedApplicationRuntimeHours } from './applications';
import { ongoingPolicyDeferred, resolveDrivers } from './windows-update';
import { deploymentActive } from './deployment';
import { HEALTH_SHORTCUT, healthActive } from './health';
import { migrationActive, settingsRestoreActive } from './migration/plan';
import { NETWORK_READINESS_LABEL, NO_NETWORK_TITLE, NO_NETWORK_WARNING, networkReadiness } from '../features/wifi';
import { officeActive } from './office';
import { recentActivityExceptions, recentActivityState } from './recent-activity';
import { organizerSummary } from './start-menu';
import { editionLacksBitLocker } from '../features/setup';

/** Schema 19: the BitLocker policy in words for the review and the reports. */
export function bitLockerText(p: Profile): string {
  if (!p.setup.bitLockerWithoutTpm) return 'Windows default: BitLocker requires a TPM';
  return `Allowed without a compatible TPM (Group Policy); not encrypted by WDB: turn BitLocker on yourself after the deployment report checks out${editionLacksBitLocker(p) ? '. Windows Home has no BitLocker: no effect' : ''}`;
}
import { startupSummary } from './startup';
/** Everyday Essentials in their documented installation order (tier 1, priority.ts). */
export { ESSENTIAL_ORDER as EVERYDAY_ESSENTIAL_IDS } from './applications/priority';
import { ESSENTIAL_ORDER as EVERYDAY_ESSENTIAL_IDS } from './applications/priority';

import { PROFILE_FILE_NAME } from './deployment';

/**
 * Phase 4.3 Quick Deployment: a second way to edit the SAME Profile the Advanced Configuration
 * pages edit. Nothing here keeps its own copy of a setting; every helper reads or mutates the
 * profile, so both modes, the review and the generated files always agree.
 */

// ------------------------------------------------------------------------------------------------
// Customer / computer types: the Phase 4.2 built-in profiles, not a second set of presets.
// ------------------------------------------------------------------------------------------------

export interface CustomerType {
  /** Built-in application profile id (src/data/apps/profiles.json). */
  profile: string;
  label: string;
  hint: string;
}

export const CUSTOMER_TYPES: readonly CustomerType[] = [
  { profile: 'everyday', label: 'Everyday / Home', hint: 'Zoom, Teams, LibreOffice, Everything, TeraCopy, HWMonitor and Revo Uninstaller' },
  { profile: 'gaming', label: 'Gamer', hint: 'Steam, Epic, Battle.net, GOG, Ubisoft, Rockstar and Discord' },
  { profile: 'music', label: 'Music Lover', hint: 'Spotify, MusicBee, Audacity, mpv.net and Mp3tag' },
  { profile: 'student-office', label: 'Student / Office', hint: 'LibreOffice, Thunderbird, Teams, PDFsam, Zotero and Anki' },
  { profile: 'creator', label: 'Content Creator', hint: 'OBS Studio, GIMP, Inkscape, Audacity, HandBrake and ShareX' },
  { profile: 'developer', label: 'Developer', hint: 'Git, Visual Studio Code, Python, Node.js LTS and GitHub CLI' },
  { profile: 'network-engineer', label: 'IT Technician / Network Engineer', hint: 'HWiNFO, CrystalDiskInfo, Sysinternals, WinSCP, PuTTY, Wireshark, Rufus, Revo' },
  { profile: 'remote-support', label: 'Remote Support', hint: 'TeamViewer; RustDesk and AnyDesk as alternatives. Never unattended.' },
];

for (const t of CUSTOMER_TYPES) if (!BUILTIN_PROFILES.some((p) => p.id === t.profile)) throw new Error(`Customer type refers to unknown profile ${t.profile}`);

/** The customer types a selection can tick: an older deployment (earlier profile defaults) has no Student or Remote Support profile. */
export const customerTypesFor = (sel: Profile['applications']['selection']): readonly CustomerType[] => {
  const ids = new Set(allProfiles(sel).map((p) => p.id));
  return CUSTOMER_TYPES.filter((t) => ids.has(t.profile));
};

export const LAPTOP_PROFILE = 'laptop';
export const TOUCH_PROFILE = 'touch';

// ------------------------------------------------------------------------------------------------
// Schema 12: device type and touchscreen (step 1). They suggest the computer name (derived names
// follow the device type) and the device application profiles. A change only adds or removes the
// profile whose recommendation changed: applications chosen by hand, and a profile ticked by hand
// in Advanced while the recommendation stays the same, are never touched.
// ------------------------------------------------------------------------------------------------

export type DeviceType = Profile['accounts']['deviceType'];
export type Touchscreen = Profile['accounts']['touchscreen'];

/** Schema 12/13: what the Start and File Explorer recent-item options do, in one line. */
function recentActivityText(p: Profile): string {
  const state = recentActivityState(p);
  if (state === 'all') return 'Off everywhere: recent files, recently added and most used apps, recommendations, Explorer recent files and frequent folders, search history and activity history';
  if (state === 'none') return 'Windows default (shown)';
  return `Off, except: ${recentActivityExceptions(p).join(', ')}`;
}

/** The device profiles the answers recommend: Laptop for laptops, Touchscreen / 2-in-1 for tablets and touchscreens. */
export function deviceRecommendations(device: DeviceType, touch: Touchscreen): string[] {
  const out: string[] = [];
  if (device === 'laptop') out.push(LAPTOP_PROFILE);
  if (device === 'tablet' || touch === 'yes') out.push(TOUCH_PROFILE);
  return out;
}

function applyDeviceChange(p: Profile, device: DeviceType, touch: Touchscreen): void {
  const before = deviceRecommendations(p.accounts.deviceType, p.accounts.touchscreen);
  const after = deviceRecommendations(device, touch);
  p.accounts.deviceType = device;
  p.accounts.touchscreen = touch;
  const sel = p.applications.selection;
  const known = new Set(allProfiles(sel).map((x) => x.id));
  for (const id of before) if (!after.includes(id) && known.has(id) && sel.selectedProfiles.includes(id)) toggleProfile(sel, id, false);
  for (const id of after) if (!before.includes(id) && known.has(id) && !sel.selectedProfiles.includes(id)) toggleProfile(sel, id, true);
  // Location stays available for a laptop (it travels); other devices keep the privacy setting.
  if (device === 'laptop' && before.indexOf(LAPTOP_PROFILE) < 0) p.privacy.disableLocation = false;
}

export function setDeviceType(p: Profile, device: DeviceType): void {
  // Leaving "laptop" keeps the location setting as it is (it may be an explicit choice); the
  // "location services are allowed" note under step 1 shows it. A tablet / 2-in-1 has a
  // touchscreen, so choosing it answers that question too (it can still be changed afterwards).
  applyDeviceChange(p, device, device === 'tablet' ? 'yes' : p.accounts.touchscreen);
}

export function setTouchscreen(p: Profile, touch: Touchscreen): void {
  applyDeviceChange(p, p.accounts.deviceType, touch);
}

export const DEVICE_LABEL: Record<DeviceType, string> = { desktop: 'Desktop', laptop: 'Laptop', tablet: 'Tablet / 2-in-1', unspecified: 'Not specified' };
export const TOUCH_LABEL: Record<Touchscreen, string> = { yes: 'Yes', no: 'No', unspecified: 'Not specified' };

export const isTypeSelected = (p: Profile, profile: string) => p.applications.selection.selectedProfiles.includes(profile);

/** Ticks or unticks a customer type: exactly the Advanced profile checkbox (individual overrides are kept). */
export function setCustomerType(p: Profile, profile: string, on: boolean): void {
  toggleProfile(p.applications.selection, profile, on);
}

/** Location is only offered for laptops; it maps onto the existing privacy setting. */
export const locationAllowed = (p: Profile) => !p.privacy.disableLocation;
export function setLocationAllowed(p: Profile, allowed: boolean): void {
  p.privacy.disableLocation = !allowed;
}

// ------------------------------------------------------------------------------------------------
// Identity: the two wizard fields map onto the existing account settings.
// ------------------------------------------------------------------------------------------------

/** The value the "Local account username" field shows. */
export const usernameInput = (p: Profile) => (p.accounts.usernameMode === 'custom' ? p.accounts.customUsername : p.accounts.personName);

export function setUsernameInput(p: Profile, value: string): void {
  if (p.accounts.usernameMode === 'custom') p.accounts.customUsername = value;
  else p.accounts.personName = value;
}

/** The value the "Computer name" field shows: the derived one until someone types their own. */
export function computerNameInput(p: Profile): string {
  return resolveIdentity(p.accounts).computerName ?? '';
}

/** Typing a computer name makes it custom; an empty field returns to the derived name. */
export function setComputerNameInput(p: Profile, value: string): void {
  if (p.accounts.computerNameMode === 'random') return;
  const derived = resolveIdentity({ ...p.accounts, computerNameMode: 'derived' }).computerName ?? '';
  if (value.trim() === '' || value === derived) {
    p.accounts.computerNameMode = 'derived';
    p.accounts.customComputerName = '';
  } else {
    p.accounts.computerNameMode = 'custom';
    p.accounts.customComputerName = value;
  }
}

// ------------------------------------------------------------------------------------------------
// Wizard steps
// ------------------------------------------------------------------------------------------------

export type StepId = 'identity' | 'type' | 'apps' | 'review';
export type StepStatus = 'complete' | 'defaults' | 'customized' | 'incomplete' | 'attention';

export const STEPS: readonly { id: StepId; title: string; short: string }[] = [
  { id: 'identity', title: 'Computer & local account', short: 'Account' },
  { id: 'type', title: 'Customer type', short: 'Type' },
  { id: 'apps', title: 'Office & applications', short: 'Apps' },
  { id: 'review', title: 'Final Review & Considerations', short: 'Review' },
];

/** Which settings each step is responsible for (issues on these paths belong to the step). */
const STEP_PATHS: Record<Exclude<StepId, 'review'>, string[]> = {
  identity: ['accounts.', 'setup.editionId', 'setup.editionMode', 'setup.languageMode', 'setup.bypassNetworkCheck', 'updates.', 'wifi.', 'privacy.disableLocation'],
  type: ['applications.selection.selectedProfiles', 'applications.selection.devices'],
  apps: ['applications.', 'office.'],
};

const matches = (path: string, prefixes: string[]) => prefixes.some((x) => (x.endsWith('.') ? path.startsWith(x) : path === x || path.startsWith(`${x}.`)));

/** The step whose fields an issue belongs to, or null when it belongs to Advanced only. */
export function stepOfIssue(issue: Pick<Issue, 'path'>): Exclude<StepId, 'review'> | null {
  for (const id of ['identity', 'type'] as const) if (matches(issue.path, STEP_PATHS[id])) return id;
  if (matches(issue.path, STEP_PATHS.apps)) return 'apps';
  return null;
}

export function stepErrors(issues: Issue[], step: StepId): Issue[] {
  if (step === 'review') return issues.filter((i) => i.severity === 'error');
  return issues.filter((i) => i.severity === 'error' && stepOfIssue(i) === step);
}

/**
 * Status of a step for the progress bar. "defaults": valid and unchanged from the owner defaults;
 * "customized": valid with changes; "complete": required input given; "incomplete": required
 * input missing; "attention": an error to fix.
 */
export function stepStatus(p: Profile, issues: Issue[], step: StepId, acknowledged: (id: string) => boolean = () => false): StepStatus {
  const errors = stepErrors(issues, step);
  const base = ownerDefaults();
  switch (step) {
    case 'identity':
      if (resolveIdentity(p.accounts).username.trim() === '' && p.accounts.accountMode === 'unattendedLocal') return 'incomplete';
      if (errors.length) return p.wifi.mode === 'parameters' && errors.every((e) => e.path.startsWith('wifi.')) && (p.wifi.ssid === '' || p.wifi.password === '' || p.wifi.passwordConfirm === '') ? 'incomplete' : 'attention';
      return 'complete';
    case 'type': {
      if (errors.length) return 'attention';
      const s = p.applications.selection;
      const same = JSON.stringify(s.selectedProfiles) === JSON.stringify(base.applications.selection.selectedProfiles) && JSON.stringify(s.devices) === JSON.stringify(base.applications.selection.devices);
      return same ? 'defaults' : 'customized';
    }
    case 'apps': {
      if (errors.length) return 'attention';
      const s = p.applications.selection;
      return s.added.length || s.removed.length || !p.applications.enabled || p.office.product !== base.office.product ? 'customized' : 'defaults';
    }
    case 'review': {
      if (errors.length) return 'attention';
      return considerations(p).some((c) => c.ack && !acknowledged(ackKey(p, c.id))) ? 'incomplete' : 'complete';
    }
  }
}

/** The first step before `target` that blocks moving on (required data missing or invalid). */
export function blockingStep(p: Profile, issues: Issue[], target: StepId): StepId | null {
  for (const s of STEPS) {
    if (s.id === target) return null;
    if (stepErrors(issues, s.id).length || stepStatus(p, issues, s.id) === 'incomplete') return s.id;
  }
  return null;
}

// ------------------------------------------------------------------------------------------------
// "Customized in Advanced Settings"
// ------------------------------------------------------------------------------------------------

/** Settings of these sections that differ from the owner defaults (labels for people). */
export function customizedSettings(p: Profile, prefixes: string[]): { path: string; label: string }[] {
  return diffProfiles(ownerDefaults(), p)
    .filter((c) => prefixes.some((x) => c.path.startsWith(x)))
    .map((c) => {
      const parts = c.path.split('.');
      let def = undefined;
      for (let i = parts.length; i > 0 && !def; i--) def = SETTINGS_BY_PATH.get(parts.slice(0, i).join('.'));
      return { path: c.path, label: def?.label ?? c.path };
    })
    .filter((x, i, all) => all.findIndex((y) => y.label === x.label) === i);
}

// ------------------------------------------------------------------------------------------------
// Ongoing Windows Update policy (the Quick selector for updates.mode)
// ------------------------------------------------------------------------------------------------

export type UpdateChoice = 'recommended' | 'notify' | 'custom';

export function updateChoice(p: Profile): UpdateChoice {
  if (p.updates.mode === 'windowsDefault' && !p.updates.preventAutomaticReboot) return 'recommended';
  if (p.updates.mode === 'notifyInstall') return 'notify';
  return 'custom';
}

export function setUpdateChoice(p: Profile, c: Exclude<UpdateChoice, 'custom'>): void {
  p.updates.mode = c === 'recommended' ? 'windowsDefault' : 'notifyInstall';
  if (c === 'notify') p.updates.preventAutomaticReboot = false;
}

export function ongoingPolicyText(p: Profile): string {
  switch (p.updates.mode) {
    case 'windowsDefault':
      return p.updates.preventAutomaticReboot ? 'Windows default (automatic), with restarts deferred while someone is signed in' : 'Windows recommended defaults: updates download and install automatically, with normal restart protections';
    case 'notifyInstall':
      return 'Download automatically; ask before installing (Configure Automatic Updates = 3)';
    case 'notifyDownload':
      return 'Ask before downloading and installing (Configure Automatic Updates = 2)';
  }
}

export function ongoingPolicyTiming(p: Profile): string {
  if (p.updates.mode === 'windowsDefault') return 'No policy is written; Windows keeps its own behaviour.';
  return ongoingPolicyDeferred(p)
    ? 'Applied after the initial Windows Update stage has finished (including its restarts), by the deployment monitor. Not applied on Windows Home, and never over domain, MDM or WSUS policy; the deployment report says what happened.'
    : 'Written during Windows Setup (specialize), because the initial update automation is off.';
}

// ------------------------------------------------------------------------------------------------
// Considerations: the risk and licensing notes of Final Review, only when relevant.
// ------------------------------------------------------------------------------------------------

/**
 * Internal severity, after the Cisco/syslog scale (0 = most severe). Users see a word, an icon and a
 * colour, never the number; the number orders the tiles and is kept for tests and diagnostics.
 */
export type SeverityLevel = 0 | 1 | 2 | 3 | 4 | 5 | 6 | 7;
export const SEVERITY: Record<SeverityLevel, { key: string; label: string; tone: 'red' | 'orange' | 'amber' | 'blue' | 'gray' | 'muted' }> = {
  0: { key: 'emergency', label: 'Emergency', tone: 'red' },
  1: { key: 'alert', label: 'Alert', tone: 'red' },
  2: { key: 'critical', label: 'Critical', tone: 'orange' },
  3: { key: 'error', label: 'Error', tone: 'orange' },
  4: { key: 'warning', label: 'Warning', tone: 'amber' },
  5: { key: 'notice', label: 'Notice', tone: 'blue' },
  6: { key: 'informational', label: 'Info', tone: 'gray' },
  7: { key: 'debug', label: 'Debug', tone: 'muted' },
};
/** Levels 0-4 are covered by the single review confirmation; 5-6 are shown only; 7 is never shown to users. */
export const ACK_MAX_LEVEL = 4;
export const DEBUG_LEVEL = 7;
export const REVIEW_ACK_TEXT = 'I have reviewed the important information and understand how to handle my deployment package securely.';

export type ConsiderationSeverity = 'critical' | 'warning' | 'info';

export interface Consideration {
  id: string;
  level: SeverityLevel;
  /** Coarse class derived from level (the Advanced review list styles by it). */
  severity: ConsiderationSeverity;
  title: string;
  /** One or two short sentences for the tile. */
  summary: string;
  /** The full explanation, behind "Details". */
  detail: string;
  /** Covered by the single review confirmation (levels 0-4), remembered per session per risk (ackKey). */
  ack: boolean;
  icon: 'wifi' | 'lock' | 'user' | 'shield' | 'refresh' | 'disk' | 'alert' | 'info' | 'package' | 'clock' | 'globe' | 'archive' | 'chip' | 'login';
  /** Where to change it: a wizard step or an Advanced section id. */
  edit: { step?: StepId; section?: string };
}

export const isEmptyPasswordAutoAdmin = (p: Profile) =>
  p.accounts.accountMode === 'unattendedLocal' && p.accounts.accountGroup === 'Administrators' && (p.accounts.password === '' || p.accounts.noInitialPassword) && p.accounts.autoLogon !== 'none';

export const wifiSecretEmbedded = (p: Profile) =>
  (p.wifi.mode === 'parameters' && p.wifi.authentication !== 'open' && p.wifi.password !== '') || (p.wifi.mode === 'profileXml' && /keyMaterial/i.test(p.wifi.profileXml));

const passwordless = (p: Profile) => p.accounts.accountMode === 'unattendedLocal' && (p.accounts.password === '' || p.accounts.noInitialPassword);

type Draft = Omit<Consideration, 'severity' | 'ack'>;

export function considerations(p: Profile, sel: SelectionResult = resolveSelection(p.applications.selection)): Consideration[] {
  const out: Draft[] = [];
  const a = p.accounts;
  if (passwordless(p)) {
    const auto = a.autoLogon === 'persistent' ? ' It signs in automatically at every start.' : a.autoLogon === 'deploymentOnly' ? ' It signs in automatically while the deployment runs.' : a.autoLogon === 'firstLogonOnly' ? ' It signs in automatically once, at the first sign-in.' : '';
    out.push({
      id: 'autologon-admin',
      level: 4,
      icon: 'user',
      title: 'Passwordless local account',
      summary: `Your Windows account will be created without a password. You can add one after installation.${auto}`,
      detail: isEmptyPasswordAutoAdmin(p)
        ? `${AUTOLOGON_WARNING} ${a.autoLogon === 'persistent' ? 'Automatic sign-in stays on after setup.' : a.autoLogon === 'deploymentOnly' ? 'Automatic sign-in lasts while the deployment runs and is switched off when it finishes or is abandoned.' : 'Automatic sign-in happens once, at the first sign-in.'} To reduce the risk, set a password, or choose "once" or "none" under Advanced › Account & computer name.`
        : 'The account has no password until you add one (Settings › Accounts › Sign-in options). Anyone with physical access to the computer can sign in to it.',
      edit: { step: 'identity', section: 'accounts' },
    });
  } else if (a.accountMode === 'unattendedLocal' && a.autoLogon === 'persistent') {
    out.push({ id: 'autologon-password', level: 4, icon: 'lock', title: 'Account password stored for automatic sign-in', summary: 'Automatic sign-in keeps your account password readable by administrators on the installed computer.', detail: 'Persistent automatic sign-in keeps the password readable by administrators in the registry (Winlogon DefaultPassword), and the answer file contains it until it is deleted at the first sign-in.', edit: { section: 'accounts' } });
  }
  if (a.accountMode === 'unattendedLocal' && a.autoLogon === 'persistent') {
    out.push({ id: 'autologon-persistent', level: 4, icon: 'login', title: 'Automatic sign-in stays on', summary: 'The computer signs in without a prompt at every start, also after the deployment.', detail: 'Anyone who switches it on gets the desktop. Choose "Sign in automatically while the deployment runs" to have it switched off at the end.', edit: { step: 'identity', section: 'accounts' } });
  }
  if (networkReadiness(p) === 'offline') {
    out.push({ id: 'no-network', level: 4, icon: 'globe', title: NO_NETWORK_TITLE, summary: 'Connect a network by hand during setup. Online steps wait until there is one.', detail: NO_NETWORK_WARNING, edit: { step: 'identity', section: 'wifi' } });
  }
  if (wifiSecretEmbedded(p)) {
    out.push({
      id: 'wifi-secret',
      level: 4,
      icon: 'wifi',
      title: 'Wi-Fi credentials',
      summary: 'Your deployment package contains your Wi-Fi password. Store it securely.',
      detail: `The password is stored in plain text in autounattend.xml inside the ZIP and on the USB drive (it is not encrypted). Anyone with the ZIP or the drive can read it. On the installed computer it is deleted at the first sign-in${p.setup.keepSensitiveFiles ? ' unless "Keep sensitive setup files" is on (it is on for this deployment)' : ''}.`,
      edit: { step: 'identity', section: 'wifi' },
    });
  }
  const secretsInPackage = hasSecrets(p) || p.setup.editionMode === 'customKey';
  if (secretsInPackage || p.setup.keepSensitiveFiles) {
    const kept = p.setup.keepSensitiveFiles
      ? ' "Keep sensitive setup files" is on, so the answer file and Wi-Fi profile also stay on the installed computer (C:\\Windows\\Panther).'
      : '';
    out.push({
      id: 'keep-sensitive',
      level: secretsInPackage ? 4 : 6,
      icon: 'archive',
      title: 'Sensitive setup files',
      summary: secretsInPackage ? `Erase the deployment files from your USB drive when finished, or store the USB drive securely for future deployments.${kept}` : `Setup files are kept on the installed computer (C:\\Windows\\Panther). They contain no passwords for this deployment.`,
      detail: `"Keep sensitive setup files" ${p.setup.keepSensitiveFiles ? 'is on: it leaves the answer file (C:\\Windows\\Panther\\unattend.xml) and the Wi-Fi profile on the installed system' : 'is off: the answer file and the Wi-Fi profile are deleted from the installed computer at the first sign-in'}${hasSecrets(p) ? '; they contain the account and Wi-Fi passwords entered here' : ''}. The ZIP and the USB drive keep their copies until you delete them. Nothing else is deleted either way.`,
      edit: { section: 'setup' },
    });
  }
  if (p.setup.editionMode === 'customKey') {
    out.push({ id: 'product-key', level: 4, icon: 'lock', title: 'Product key in the answer file', summary: 'The product key is stored in plain text on the USB drive. Keep the ZIP and the drive private.', detail: 'The key is written in plain text to autounattend.xml and C:\\Windows\\Panther until it is deleted.', edit: { section: 'setup' } });
  }
  if (!p.system.preventSleepDuringDeployment && deploymentActive(p)) {
    out.push({ id: 'sleep-allowed', level: 4, icon: 'clock', title: 'Windows may sleep during the deployment', summary: 'If the computer sleeps, the deployment pauses until it wakes up.', detail: '"Prevent sleep during deployment" is off: if the computer goes to sleep while Windows Update, drivers, Office or applications install, the deployment stops until it wakes up. Keep it on unless this environment manages power itself.', edit: { section: 'system' } });
  }
  if (p.updates.mode !== 'windowsDefault') {
    out.push({ id: 'update-approval', level: 4, icon: 'refresh', title: 'Later updates wait for approval', summary: 'After the deployment, updates wait for someone to approve them in Settings › Windows Update.', detail: `${ongoingPolicyText(p)}. Security fixes are delayed until someone installs them from Settings › Windows Update. ${ongoingPolicyTiming(p)}`, edit: { step: 'identity', section: 'updates' } });
  }
  const bypassed = enabledBypasses(p);
  if (bypassed.length) out.push({ id: 'bypass', level: 4, icon: 'chip', title: 'Windows 11 hardware checks bypassed', summary: 'Microsoft does not support Windows 11 on hardware that fails these checks; it may not receive updates.', detail: `${BYPASSES.filter(([, , v]) => bypassed.includes(v)).map(([, label]) => label).join('; ')}. The bypasses apply only to a clean installation started from this USB; they cannot make Windows 11 run on a processor that lacks the instructions it requires.`, edit: { section: 'setup' } });
  if (p.setup.bitLockerWithoutTpm) {
    out.push({ id: 'bitlocker-no-tpm', level: 5, icon: 'shield', title: 'BitLocker without TPM', summary: 'Windows will allow BitLocker without a TPM. Your drive will not be automatically encrypted.', detail: 'A Group Policy only. Turn BitLocker on yourself after the deployment report checks out, and keep the recovery password somewhere safe (docs\\BITLOCKER-WITHOUT-TPM.md in the ZIP).', edit: { section: 'setup' } });
  }
  out.push({ id: 'restarts', level: 5, icon: 'refresh', title: 'Automatic restarts', summary: 'Windows may restart several times while completing your deployment.', detail: 'Windows Setup, updates, drivers and some applications need restarts. They happen automatically; let the computer run until the deployment report opens.', edit: { section: 'updates' } });
  if (applicationsActive(p)) {
    const manual = sel.packages.filter((x) => x.resolution === 'manual');
    if (manual.length) out.push({ id: 'manual-apps', level: 5, icon: 'package', title: `${manual.length} application${manual.length === 1 ? '' : 's'} to install by hand`, summary: `${manual.map((x) => x.displayName).join(', ')}: listed as a follow-up with the official download link.`, detail: `No WinGet or Microsoft Store package exists, so the deployment lists ${manual.length === 1 ? 'it' : 'them'} as a follow-up and never reports ${manual.length === 1 ? 'it' : 'them'} as installed.`, edit: { step: 'apps' } });
  }
  out.push({ id: 'manual-disk', level: 6, icon: 'disk', title: 'Manual drive selection', summary: 'WDB does not automatically partition or erase your drives. Review your drive selection carefully during Windows Setup.', detail: 'You choose the drive and partition in Windows Setup. Whatever you choose there is replaced, so check the drive size and name before continuing; WDB cannot prevent choosing the wrong drive.', edit: { section: 'setup' } });
  if (p.wifi.mode === 'parameters' || p.wifi.mode === 'profileXml') {
    out.push({ id: 'wifi-driver', level: 6, icon: 'wifi', title: 'Wi-Fi needs a working adapter', summary: 'The network is added once Windows has a driver for the Wi-Fi adapter.', detail: 'The profile is added during setup if Windows has a driver for the Wi-Fi adapter, otherwise once more at the first sign-in. Without a working adapter it is reported in the deployment report and must be connected by hand later.', edit: { step: 'identity', section: 'wifi' } });
  }
  if (p.setup.editionMode === 'genericKey') {
    const ed = lookup.edition(p.setup.editionId)?.DisplayName ?? p.setup.editionId;
    out.push({ id: 'generic-key', level: 6, icon: 'info', title: 'Generic setup key', summary: `Installs Windows 11 ${ed}; it does not activate Windows.`, detail: `The generic key only tells Setup which edition to install. It does not license or activate Windows: activation needs a valid license or the computer's digital entitlement.`, edit: { section: 'setup' } });
  }
  if (p.system.deleteWindowsOld) {
    out.push({ id: 'windows-old', level: 6, icon: 'info', title: 'Empty Windows.old removed', summary: 'An empty C:\\Windows.old folder is removed after setup; one with files is left alone.', detail: 'At the first sign-in WDB removes C:\\Windows.old only if it is empty. A Windows.old that holds a previous installation (after installing over an existing Windows without formatting) is left alone, so the files and the option to go back stay until you remove them with Disk Cleanup. A clean installation has no Windows.old.', edit: { section: 'system' } });
  }
  if (applicationsActive(p)) {
    const prompts = installable(sel).filter((x) => x.interaction === 'mayPrompt' || x.interaction === 'required');
    if (prompts.length) out.push({ id: 'interactive-apps', level: 6, icon: 'info', title: 'Some installers may ask questions', summary: `${prompts.map((x) => x.displayName).join(', ')}: check them after the deployment.`, detail: 'These installers may prompt or offer extra products.', edit: { step: 'apps' } });
    const signIn = installable(sel).filter((x) => x.accountSignIn);
    if (signIn.length) out.push({ id: 'sign-in-apps', level: 6, icon: 'info', title: 'App accounts are not configured', summary: `${signIn.map((x) => x.displayName).join(', ')}: sign in after the deployment.`, detail: 'They install unattended; signing in to their accounts is left to the user.', edit: { step: 'apps' } });
  }
  return out
    .map((d, i) => ({ d, i }))
    .sort((x, y) => x.d.level - y.d.level || x.i - y.i)
    .map(({ d }) => ({ ...d, severity: d.level <= 2 ? 'critical' : d.level <= 4 ? 'warning' : 'info', ack: d.level <= ACK_MAX_LEVEL }) as Consideration);
}

/** What the user sees: everything except debug items. */
export const visibleConsiderations = (cons: Consideration[]) => cons.filter((c) => c.level < DEBUG_LEVEL);

/** Acknowledgments are remembered per session for the same risk (not per page visit). */
export function ackKey(p: Profile, id: string): string {
  if (id === 'autologon-admin') return `${id}:${resolveIdentity(p.accounts).username}:${p.accounts.autoLogon}`;
  if (id === 'wifi-secret') return `${id}:${p.wifi.mode}:${p.wifi.ssid}`;
  if (id === 'no-network') return `${id}:${p.wifi.connection}:${p.wifi.mode}`;
  return id;
}

// ------------------------------------------------------------------------------------------------
// Final Review: the effective configuration in words.
// ------------------------------------------------------------------------------------------------

const ARCH_LABEL: Record<string, string> = { amd64: 'x64', arm64: 'Arm64', x86: 'x86 (Windows 10 only)' };

export function reviewSummary(p: Profile, sel: SelectionResult = resolveSelection(p.applications.selection)) {
  const id = resolveIdentity(p.accounts);
  const unattendedLang = p.setup.languageMode === 'unattended';
  const edition = p.setup.editionMode === 'genericKey' ? `Windows 11 ${lookup.edition(p.setup.editionId)?.DisplayName ?? p.setup.editionId}` : p.setup.editionMode === 'interactive' ? 'Chosen during Setup' : p.setup.editionMode === 'firmware' ? 'From the firmware product key' : 'From the entered product key';
  const types = CUSTOMER_TYPES.filter((t) => isTypeSelected(p, t.profile)).map((t) => t.label);
  const privacyChanges = customizedSettings(p, ['privacy.']);
  const securityChanges = customizedSettings(p, ['security.']);
  const queue = installable(sel);
  const manual = sel.packages.filter((x) => x.resolution === 'manual');
  const profileName = (pid: string) => allProfiles(p.applications.selection).find((x) => x.id === pid)?.name ?? pid;
  const readiness = networkReadiness(p);
  const bloatRemoved = Object.values(p.bloatware).filter((v) => v === 'remove').length;
  return {
    computer: {
      deviceType: DEVICE_LABEL[p.accounts.deviceType],
      touchscreen: TOUCH_LABEL[p.accounts.touchscreen],
      computerName: id.serialPrefix ? `${id.serialPrefix}XXXX (end of each computer's serial number; fallback ${id.computerName})` : (id.computerName ?? 'Random name chosen by Windows'),
      username: p.accounts.accountMode === 'unattendedLocal' ? id.username : p.accounts.accountMode === 'interactiveLocal' ? 'Created during setup (interactive)' : 'Microsoft account (interactive)',
      accountType: p.accounts.accountGroup === 'Administrators' ? 'Administrator' : 'Standard user',
      signIn: p.accounts.autoLogon === 'persistent' ? 'Automatic (stays on after the deployment)' : p.accounts.autoLogon === 'deploymentOnly' ? 'Automatic while the deployment runs, then off' : p.accounts.autoLogon === 'firstLogonOnly' ? 'Automatic once' : 'Password required',
      password: p.accounts.noInitialPassword ? 'No initial password (chosen)' : p.accounts.password === '' ? 'No password' : 'Password set (not shown)',
      edition,
      architecture: p.setup.processorArchitectures.map((x) => ARCH_LABEL[x] ?? x).join(', '),
      locale: unattendedLang ? `${lookup.userLocale(p.setup.userLocale)?.DisplayName ?? p.setup.userLocale} · display language ${p.setup.imageLanguage}` : 'Chosen during Setup',
      keyboard: unattendedLang ? (lookup.keyboard(p.setup.keyboard)?.DisplayName ?? p.setup.keyboard) : 'Chosen during Setup',
      regionScreens: unattendedLang ? 'Skipped: the predefined region and keyboard are used' : 'Shown during Setup',
      timeZone: p.setup.timeZoneMode === 'explicit' ? p.setup.timeZone : 'Determined by Windows',
      computerTypes: types.length ? types : ['Core Essentials only'],
    },
    windowsSetup: {
      localAccount: p.accounts.accountMode === 'unattendedLocal' ? 'On: created by the answer file' : p.accounts.accountMode === 'interactiveLocal' ? 'Created interactively during setup' : 'Off: Microsoft account (interactive)',
      microsoftAccountBypass: p.accounts.accountMode === 'interactiveMicrosoft' ? 'Off (Microsoft account chosen)' : p.accounts.hideOnlineAccountScreens || p.accounts.accountMode === 'interactiveLocal' ? 'On: online account screens hidden' : 'Off',
      networkBypass: p.setup.bypassNetworkCheck ? 'On (BypassNRO, where the build supports it)' : 'Off',
      disk: p.setup.diskMode === 'interactive' ? 'Chosen during Setup (interactive)' : p.setup.diskMode,
      bitLocker: bitLockerText(p),
    },
    connectivity: {
      readiness,
      label: NETWORK_READINESS_LABEL[readiness],
      warning: readiness === 'offline' ? NO_NETWORK_WARNING : null,
    },
    networking: {
      wired: 'Ethernet works automatically when Windows has a driver for the adapter',
      wifi: p.wifi.mode === 'parameters' ? 'Configured from SSID and password' : p.wifi.mode === 'profileXml' ? 'Configured from a WLAN profile XML' : p.wifi.mode === 'skip' ? 'Skipped (the Wi-Fi page is hidden during setup)' : 'Not configured: Windows shows its own network page during setup if needed',
      ssid: p.wifi.mode === 'parameters' ? p.wifi.ssid : null,
      hidden: p.wifi.mode === 'parameters' ? p.wifi.nonBroadcast : null,
      security: p.wifi.mode === 'parameters' ? { open: 'Open (no password)', WPA2PSK: 'WPA2-Personal', WPA3SAE: 'WPA3-Personal' }[p.wifi.authentication] : null,
      password: p.wifi.mode === 'parameters' && p.wifi.authentication !== 'open' ? (p.wifi.password ? 'Password entered (not shown)' : 'Password missing') : null,
    },
    software: {
      office: officeActive(p) ? `${((SETTINGS_BY_PATH.get('office.product')?.choices as { value: string; label: string }[] | undefined) ?? []).find((c) => c.value === p.office.product)?.label ?? p.office.product}${p.office.excludeOneNote ? ' (without OneNote)' : ''}` : 'None',
      securityLast: (() => {
        const last = securityPackages(resolveSelection(p.applications.selection));
        return p.applications.enabled && last.length ? `${last.map((x) => x.displayName).join(', ')}: installed last, after everything else` : 'None selected';
      })(),
    },
    personalization: {
      startPins: p.start.pinsMode === 'essentials' ? 'Edge, Settings, Control Panel, Microsoft Store, File Explorer (initial layout; the user can change it)' : p.start.pinsMode === 'minimal' ? 'Microsoft Edge and Settings (initial layout; the user can change it)' : p.start.pinsMode === 'empty' ? 'Empty (no standard or promotional pins)' : p.start.pinsMode === 'custom' ? 'Custom layout' : 'Windows default',
      allAppsView: p.start.allAppsView === 'windowsDefault' ? 'Windows default' : `${{ list: 'List (alphabetical)', grid: 'Grid', category: 'Category' }[p.start.allAppsView]} on the redesigned Start menu; earlier builds are already alphabetical`,
      printers: [p.system.removePrintToPdf ? 'Microsoft Print to PDF removed' : '', p.system.removeXpsWriter ? 'XPS Document Writer removed' : '', p.system.removeOneNotePrinter ? 'OneNote printer removed' : '', ...featureChanges(p).filter((c) => c.group === 'printing').map((c) => `${c.label} ${c.action === 'enable' ? 'on' : 'off'}`)].filter(Boolean).join(', ') || 'Unchanged',
      optionalFeatures: featureChanges(p).filter((c) => c.group === 'optional').map((c) => `${c.label} ${c.action === 'enable' ? 'on' : 'off'}`).join(', ') || 'Unchanged',
      driveLabel: p.system.systemDriveLabel.trim() ? `"${p.system.systemDriveLabel.trim()}"` : 'Unchanged',
      taskbarPins: p.taskbar.icons === 'empty' ? 'Empty' : p.taskbar.icons === 'custom' ? 'Custom layout' : 'Windows default',
      recentActivity: recentActivityText(p),
      startMenuOrganizer: organizerSummary(p),
      startupCleanup: startupSummary(p),
      folderViews: [p.explorer.disableAutoGrouping ? 'No automatic file grouping' : '', p.explorer.disableFolderTypeDiscovery ? 'no automatic folder type detection' : ''].filter(Boolean).join('; ').replace(/^n/, 'N') || 'Windows default',
      newAppLabels: p.start.suppressNewAppLabels ? 'Best effort: the "highlight new apps" preference is off (Windows 11 may still show "New" until each app is opened)' : 'Windows default',
      displayScaling: !p.display.optimizeScaling
        ? 'Off: Windows chooses the scaling'
        : p.display.rule === 'fixed'
          ? `${p.display.fixedPercent}% for every display, after the graphics drivers (next sign-in)`
          : 'Automatic after the graphics drivers: by resolution and display size (1080p and 1440p 125%, 4K 150%); different displays keep Windows’ own choice',
      bloatware: `${bloatRemoved} component${bloatRemoved === 1 ? '' : 's'} removed (where present on the image)`,
    },
    operations: {
      preventSleep: p.system.preventSleepDuringDeployment ? 'On: no automatic sleep while the deployment runs; the original power plan is restored at the end' : 'Off: Windows may sleep during the deployment',
      monitoring: !p.monitoring.enabled ? 'Off' : p.monitoring.lanAccess ? `This computer and the local network (port ${p.monitoring.port}, token required)` : `This computer only (http://127.0.0.1:${p.monitoring.port})`,
      recovery: p.applications.recovery.includeRecoveryTool ? 'Deployment recovery tool included' : 'No recovery tool',
      reusableProfile: `${PROFILE_FILE_NAME} (${p.output.profileSecrets === 'include' ? 'passwords included' : 'passwords left out: re-enter them after importing'})`,
    },
    updates: {
      initial: p.windowsUpdate.enabled ? `Automatic after the first sign-in: every applicable update, restarts and resumes (at most ${p.windowsUpdate.maxReboots} restarts, ${p.windowsUpdate.maxRuntimeHours} h); feature updates ${p.windowsUpdate.featureUpdates === 'skip' ? 'skipped' : 'installed'}` : 'Off: Windows updates itself on its own schedule',
      ongoing: ongoingPolicyText(p),
      optionalDrivers: driverPolicyText(p),
      lifecycle: !p.windowsUpdate.enabled ? null : p.windowsUpdate.lifecycle === 'untilFinalization' ? `Kept open for the whole deployment: searched again after restarts and installations, every ${p.windowsUpdate.recheckIntervalHours} h, and once more before the deployment finishes` : 'One run: finishes when a search finds nothing more to install',
      previews: p.windowsUpdate.previewUpdates ? 'Installed' : 'Not installed',
      featureUpgrades: !p.windowsUpdate.enabled ? null : p.windowsUpdate.featureUpdates === 'install' ? 'Installed when offered (a new Windows version)' : 'Not installed (the Windows version stays as installed)',
      microsoftUpdate: !p.windowsUpdate.enabled ? null : p.windowsUpdate.microsoftUpdate ? 'On: other Microsoft products are updated too' : 'Off: Windows only',
      insider: 'Never enrolled in Windows Insider builds',
      timing: ongoingPolicyTiming(p),
    },
    drivers: {
      summary: p.drivers.enabled
        ? 'Windows will identify hardware, use compatible existing or Windows Update drivers, and report any missing drivers.'
        : p.windowsUpdate.enabled && resolveDrivers(p) === 'resolveMissing'
          ? 'Missing and generic drivers are resolved through Windows Update early in the deployment (network, graphics, chipset, storage, audio first); the WDB driver engine stays off and the health report lists any device still missing a driver.'
          : 'WDB driver engine off: Windows installs drivers itself (Plug and Play and its normal Windows Update servicing); the health report lists any device still missing a driver.',
      detail: p.drivers.enabled
        ? `Detected on the installed computer, not by this website.${p.windowsUpdate.enabled && p.updates.excludeDrivers && p.windowsUpdate.drivers === 'followPolicy' ? ' Windows Update is set not to install drivers, so missing ones come from the Windows driver store or approved offline packages, or are reported.' : p.windowsUpdate.enabled && p.drivers.useWindowsUpdate && resolveDrivers(p) === 'include' ? ' Windows Update goes first and may supply compatible drivers; the driver stage handles only what is still missing.' : ''}`
        : null,
      offline: p.drivers.enabled && p.drivers.bundle && p.drivers.includeOfflinePackages ? `Offline bundle ${p.drivers.bundle.folderName} (${p.drivers.bundle.packages.length} package(s))` : null,
    },
    privacy: { usesDefaults: privacyChanges.length === 0, changes: privacyChanges, securityChanges, location: p.privacy.disableLocation ? 'Off (policy)' : 'Allowed: the user can turn it on in Settings › Privacy & security › Location' },
    applications: {
      enabled: applicationsActive(p),
      toInstall: queue.length,
      manual: manual.map((x) => x.displayName),
      store: queue.filter((x) => x.ref.source === 'msstore').map((x) => x.displayName),
      unticked: sel.removed.length,
      added: p.applications.selection.added.length,
      profiles: sel.activeProfiles.map(profileName),
      universal: UNIVERSAL_PROFILES.filter((u) => sel.activeProfiles.includes(u)).map(profileName),
      conflicts: sel.groupConflicts.map((g) => g.message),
      dependencies: sel.packages.filter((x) => x.origins.includes('required')).map((x) => x.displayName),
      // Phase 9: installers WinGet does not cover, so they are visible before deployment too.
      additional: p.additionalSoftware.items.map((i) => `${i.name || i.fileName || 'Unnamed installer'} (${i.execution === 'automatic' && isReviewed(i) ? 'installed from the supplied file' : 'manual follow-up'})`),
      // Phase 5: how failures are handled (configured in Advanced > Applications > Reliability & recovery).
      // Engine 1.8.0: the runtime budget (active work only) against the recommendation for this selection, and download-first.
      runtime: (() => {
        const rec = recommendedApplicationRuntimeHours(queue.length);
        const low = p.applications.maxRuntimeHours < rec;
        return { text: `${p.applications.maxRuntimeHours} h of active installation time (recommended for ${queue.length} apps: ${rec} h)${p.applications.downloadFirst.enabled ? '; installers are downloaded and verified first, several at a time' : ''}`, warning: low ? `Below the recommendation: applications left when the limit is reached are reported as not attempted and can be finished with the recovery tool.` : null };
      })(),
      // Schema 16: the first applications installed, first-launch tasks and known installer limitations of this selection.
      essentials: queue.filter((x) => x.catalog && EVERYDAY_ESSENTIAL_IDS.includes(x.catalog.id)).sort((a, b) => EVERYDAY_ESSENTIAL_IDS.indexOf(a.catalog!.id) - EVERYDAY_ESSENTIAL_IDS.indexOf(b.catalog!.id)).map((x) => x.displayName),
      firstLaunch: queue.filter((x) => x.catalog?.accountSignIn).map((x) => x.displayName),
      limitations: queue.filter((x) => x.catalog && (x.catalog.interaction === 'mayPrompt' || x.catalog.selectionWarning)).map((x) => `${x.displayName}${x.catalog!.selectionWarning ? `: ${x.catalog!.selectionWarning}` : ': the installer may prompt'}`),
      coordination: p.applications.coordination === 'concurrent' && p.windowsUpdate.enabled ? 'While Windows Update continues: everyday essentials first, once servicing prerequisites and missing drivers are handled; installers never overlap Windows servicing' : p.windowsUpdate.enabled ? 'After the Windows Update stage has finished' : 'At once',
      recovery: `${p.applications.recovery.automaticRetry ? `Temporary failures retried automatically (up to ${p.applications.maxAttemptsPerPackage} attempts, growing wait); a lost connection pauses instead of failing` : 'No automatic retry (one attempt each)'}. ${p.applications.recovery.includeRecoveryTool ? 'Failed apps can be retried later with the "Deployment recovery" tool, without reinstalling Windows.' : 'No recovery tool in the package.'}`,
    },
    verification: {
      final: healthActive(p)
        ? 'Automatic and read-only: when the deployment finishes, the computer checks the edition, account, updates, selected applications, drivers, security and storage against Windows itself, and again after a pending restart'
        : p.health.enabled
          ? 'Nothing runs after installation, so there is nothing to verify'
          : 'Off: no health report (the deployment report is still written)',
      reports: healthActive(p) ? [p.health.technicianReport ? 'technician dashboard' : '', p.health.customerReport ? 'customer handoff' : '', 'machine-readable JSON'].filter(Boolean).join(', ') + ` on the installed computer ("${HEALTH_SHORTCUT}")` : null,
      restoration: settingsRestoreActive(p) ? `Settings restored from backup ${p.migration.backup!.folderName} (put it on the USB drive); verified per application` : migrationActive(p) ? 'Applications from the inventory review; no settings backup' : 'No backup restoration',
    },
    package: {
      starts: deploymentActive(p),
      media: `Official Windows 11 ${ARCH_LABEL[p.setup.processorArchitectures[0] ?? 'amd64'] ?? ''} installation media that contains ${edition === 'Chosen during Setup' ? 'the edition you will choose' : edition}. A multi-edition ISO (Media Creation Tool) contains Home and Pro; the answer file cannot add an edition the image does not contain.`,
      answerFile: p.output.answerFileName,
      secrets: hasSecrets(p),
    },
  };
}

export type ReviewSummary = ReturnType<typeof reviewSummary>;

/** Schema 16: the Windows Update driver policy in plain words (review and Quick Deployment). */
export function driverPolicyText(p: Profile): string {
  if (!p.windowsUpdate.enabled) return 'Windows Update automation off: Windows handles drivers itself';
  switch (resolveDrivers(p)) {
    case 'resolveMissing':
      return 'Resolve missing and necessary drivers: Windows Update drivers (optional ones included) for devices without a working driver or on a generic driver';
    case 'include':
      return 'All applicable Windows Update drivers, optional ones included (an offered replacement is not necessarily better than a working driver)';
    default:
      return 'Windows native behaviour only: not part of WDB’s update passes (Windows’ own driver servicing is unchanged)';
  }
}
