/**
 * Deterministic derivation of the local username and computer name from one person's name.
 *
 * Username rules follow upstream `Account.ValidateUsername` (max 20 chars, no `/\[]:;|=,+*?<>"%`, no
 * trailing period, not a built-in account name). Computer-name rules follow upstream
 * `CustomComputerNameSettings` (max 15 chars, no whitespace or listed punctuation, not all digits).
 * The derived computer name uses only letters, digits and hyphens for DNS/NetBIOS compatibility.
 */

export const COMPUTER_SUFFIX = '-Computer';
export type DeviceType = 'unspecified' | 'desktop' | 'laptop' | 'tablet';
/** Schema 12: the suggested name follows the device type (Joe-Desktop, Joe-Laptop, Joe-Tablet); profiles without one keep -Computer. */
export const DEVICE_SUFFIX: Record<DeviceType, string> = { unspecified: COMPUTER_SUFFIX, desktop: '-Desktop', laptop: '-Laptop', tablet: '-Tablet' };
/** Short device codes for the per-computer (serial) name: Joe-LT-1A2B. */
export const DEVICE_CODE: Record<DeviceType, string> = { unspecified: 'PC', desktop: 'DT', laptop: 'LT', tablet: 'TB' };
/** Characters of the BIOS serial number at the end of a per-computer name. */
export const SERIAL_CHARS = 4;
export const MAX_COMPUTER_NAME = 15;
export const MAX_USERNAME = 20;

const RESERVED_USERNAMES = [
  'administrator',
  'guest',
  'defaultaccount',
  'system',
  'network service',
  'local service',
  'none',
  'wdagutilityaccount',
];

const USERNAME_FORBIDDEN = /[/\\[\]:;|=,+*?<>"%]/;
const COMPUTER_FORBIDDEN = /[{|}~[\\\]^':;<=>?@!"#$%`()+/.,*&]/;

/** Strips diacritics (é → e) and other combining marks; collapses whitespace. */
export function toAsciiBase(name: string): string {
  return name
    .normalize('NFKD')
    .replace(/\p{M}+/gu, '')
    .replace(/\s+/g, ' ')
    .trim();
}

export function deriveDisplayName(personName: string): string {
  return personName.replace(/\s+/g, ' ').trim();
}

export function deriveUsername(personName: string): string {
  let base = toAsciiBase(personName)
    .replace(/[^A-Za-z0-9._-]/g, '')
    .replace(/^\.+/, '')
    .slice(0, MAX_USERNAME)
    .replace(/\.+$/, '');
  if (base && RESERVED_USERNAMES.includes(base.toLowerCase())) {
    base = `${base.slice(0, MAX_USERNAME - 1)}1`;
  }
  return base;
}

/** The name's letters, digits and hyphens, at most max characters (a predictable shortening). */
function nameBase(personName: string, max: number): string {
  return toAsciiBase(personName)
    .replace(/[^A-Za-z0-9-]/g, '')
    .replace(/-+/g, '-')
    .replace(/^-+/, '')
    .slice(0, max)
    .replace(/-+$/, '');
}

/**
 * The suggested computer name: the person's name (shortened to fit) plus the device suffix, within
 * the 15-character NetBIOS limit. "Joe" + laptop = Joe-Laptop; "Alexandria" + desktop = Alexand-Desktop.
 */
export function deriveComputerName(personName: string, deviceType: DeviceType = 'unspecified'): string {
  const suffix = DEVICE_SUFFIX[deviceType];
  const base = nameBase(personName, MAX_COMPUTER_NAME - suffix.length);
  return base ? `${base}${suffix}` : '';
}

/**
 * The fixed part of a per-computer name (computerNameMode "serial"): Joe-LT- ; the deployment adds
 * the last SERIAL_CHARS letters or digits of the BIOS serial number (Joe-LT-1A2B).
 */
export function serialNamePrefix(personName: string, deviceType: DeviceType = 'unspecified'): string {
  const code = `-${DEVICE_CODE[deviceType]}-`;
  const base = nameBase(personName, MAX_COMPUTER_NAME - code.length - SERIAL_CHARS);
  return base ? `${base}${code}` : '';
}

/** Returns a problem description, or undefined when the username is acceptable. */
export function usernameProblem(name: string): string | undefined {
  if (name.trim() === '') return 'Username is empty. Enter a name that contains letters or digits.';
  if (name !== name.trim()) return 'Username must not start or end with spaces.';
  if (name.length > MAX_USERNAME) return `Username must be at most ${MAX_USERNAME} characters.`;
  if (USERNAME_FORBIDDEN.test(name)) return 'Username must not contain / \\ [ ] : ; | = , + * ? < > " %.';
  if (name.endsWith('.')) return 'Username must not end with a period.';
  if (RESERVED_USERNAMES.includes(name.toLowerCase())) return `"${name}" is a built-in Windows account name.`;
  return undefined;
}

export function computerNameProblem(name: string): string | undefined {
  if (name.trim() === '') return 'Computer name is empty.';
  if (name.length > MAX_COMPUTER_NAME) return `Computer name must be at most ${MAX_COMPUTER_NAME} characters.`;
  if (/\s/.test(name)) return 'Computer name must not contain whitespace.';
  if (/^[0-9]+$/.test(name)) return 'Computer name must not consist of digits only.';
  if (COMPUTER_FORBIDDEN.test(name)) return 'Computer name contains a character Windows does not allow.';
  if (/[^\x21-\x7e]/.test(name)) return 'Computer name must use ASCII letters, digits and hyphens.';
  return undefined;
}

export interface Identity {
  displayName: string;
  username: string;
  /** Undefined when Windows should generate a random name. */
  computerName?: string;
  /** computerNameMode "serial": the prefix the deployment completes with the BIOS serial number. computerName is then the fallback name. */
  serialPrefix?: string;
}

export interface IdentityInput {
  personName: string;
  usernameMode: 'derived' | 'custom';
  customUsername: string;
  computerNameMode: 'derived' | 'custom' | 'random' | 'serial';
  customComputerName: string;
  deviceType?: DeviceType;
}

// Saved deployment name ---------------------------------------------------------------------------
// The name of a saved deployment (profileName) is separate from the starting template (the owner
// defaults), the person's name, the local account and the computer name. Empty means automatic: the
// deployment is named after its computer (Joe-Desktop), and follows it when the name or device
// changes. "Owner default" is what profiles saved before 2026-12-06 carry: the template's name, not a
// name anybody chose, so it counts as automatic too.

/** Names that only name the starting template. */
const TEMPLATE_NAMES = new Set(['', 'owner default']);
/** The name when there is no person or computer name yet. */
export const FALLBACK_DEPLOYMENT_NAME = 'Windows-Deployment';

/** The automatic deployment name: the computer name, or the suggested one when Windows picks it at random or from the serial number. */
export function automaticDeploymentName(a: IdentityInput): string {
  const id = resolveIdentity(a);
  const computer = a.computerNameMode === 'derived' || a.computerNameMode === 'custom' ? id.computerName?.trim() : '';
  return computer || deriveComputerName(a.personName, a.deviceType ?? 'unspecified') || FALLBACK_DEPLOYMENT_NAME;
}

/** True when a saved name is not a choice of its own: empty, the template name, or the automatic name itself. */
export function isAutomaticDeploymentName(name: string, a: IdentityInput): boolean {
  const n = name.trim().toLowerCase();
  return TEMPLATE_NAMES.has(n) || n === automaticDeploymentName(a).toLowerCase();
}

/** The deployment's name: the one chosen, else the automatic one. */
export function deploymentName(p: { profileName: string; accounts: IdentityInput }): string {
  return TEMPLATE_NAMES.has(p.profileName.trim().toLowerCase()) ? automaticDeploymentName(p.accounts) : p.profileName.trim();
}

/** A deployment name as a file name part (Joe-Desktop, Joe-s-Laptop). */
export function deploymentFileBase(name: string): string {
  return toAsciiBase(name).replace(/[^\w.-]+/g, '-').replace(/-{2,}/g, '-').replace(/^[-.]+|[-.]+$/g, '').slice(0, 80).replace(/[-.]+$/, '') || FALLBACK_DEPLOYMENT_NAME;
}

export function resolveIdentity(a: IdentityInput): Identity {
  const displayName = deriveDisplayName(a.personName);
  const username = a.usernameMode === 'custom' ? a.customUsername : deriveUsername(a.personName);
  const device = a.deviceType ?? 'unspecified';
  const computerName =
    a.computerNameMode === 'random' ? undefined : a.computerNameMode === 'custom' ? a.customComputerName : deriveComputerName(a.personName, device);
  const id: Identity = { displayName: displayName || username, username, computerName };
  if (a.computerNameMode === 'serial') id.serialPrefix = serialNamePrefix(a.personName, device);
  return id;
}
