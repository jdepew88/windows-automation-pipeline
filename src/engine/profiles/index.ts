import ownerDefaultJson from '../../../profiles/owner-default.json';
import { catalogRemovals, resolveSelection } from '../applications/selection';
import { ProfileSchema, SCHEMA_VERSION, type Profile } from '../schema/profile';
import { migrate } from './migrations';
import { deploymentName, isAutomaticDeploymentName } from '../naming';

/** Owner defaults, validated once at module load so a broken JSON file fails loudly. */
const OWNER_DEFAULT: Profile = ProfileSchema.parse(ownerDefaultJson);

/** A fresh, deep copy of the owner-default profile. The only reset target in the app. */
export function ownerDefaults(): Profile {
  return structuredClone(OWNER_DEFAULT);
}

export interface ImportResult {
  profile?: Profile;
  /** The schema version the file was saved with (when it states one). */
  fromVersion?: number;
  errors: { path: string; message: string }[];
  warnings: string[];
}

type Json = null | boolean | number | string | Json[] | { [k: string]: Json };

function isPlainObject(v: unknown): v is Record<string, Json> {
  return typeof v === 'object' && v !== null && !Array.isArray(v);
}

/**
 * Fills missing fields from owner defaults. Arrays and record-like maps from the import replace the
 * default wholesale, so an imported empty script list stays empty. Unknown keys pass through so
 * strict schema validation can report them.
 */
function fillMissing(defaults: Json, imported: Json, path: string, filled: string[]): Json {
  if (isPlainObject(defaults) && isPlainObject(imported)) {
    const out: Record<string, Json> = { ...imported };
    for (const [k, v] of Object.entries(defaults)) {
      const p = path ? `${path}.${k}` : k;
      if (!(k in imported)) {
        out[k] = structuredClone(v);
        filled.push(p);
      } else if (isPlainObject(v) && !RECORD_PATHS.has(p)) {
        out[k] = fillMissing(v, imported[k]!, p, filled);
      }
    }
    return out;
  }
  return imported;
}

/** Map-shaped sections: missing keys are filled per entry (new catalog items get owner defaults). */
const RECORD_PATHS = new Set(['bloatware', 'desktop.icons', 'start.folders']);

function fillRecordEntries(profile: Record<string, Json>, defaults: Record<string, Json>, filled: string[]): void {
  for (const p of RECORD_PATHS) {
    const [a, b] = p.split('.') as [string, string | undefined];
    const target = b ? (profile[a] as Record<string, Json> | undefined)?.[b] : profile[a];
    const source = b ? (defaults[a] as Record<string, Json>)[b] : defaults[a];
    if (!isPlainObject(target) || !isPlainObject(source)) continue;
    for (const [k, v] of Object.entries(source)) {
      if (!(k in target)) {
        target[k] = v;
        filled.push(`${p}.${k}`);
      }
    }
  }
}

/**
 * Largest profile file accepted: far above any real profile (they are kilobytes), and a bound on the
 * work the schema validation does on a hostile or corrupt file.
 */
export const MAX_PROFILE_BYTES = 16 * 1024 * 1024;

/** Parses and validates profile JSON text (any supported schema version). */
export function importProfile(text: string): ImportResult {
  if (text.length > MAX_PROFILE_BYTES) return { errors: [{ path: '', message: `File is larger than ${MAX_PROFILE_BYTES / 1024 / 1024} MB: not a deployment profile.` }], warnings: [] };
  let raw: unknown;
  try {
    raw = JSON.parse(text);
  } catch (e) {
    return { errors: [{ path: '', message: `Not valid JSON: ${(e as Error).message}` }], warnings: [] };
  }
  if (!isPlainObject(raw)) {
    return { errors: [{ path: '', message: 'Profile must be a JSON object.' }], warnings: [] };
  }
  const fromVersion = typeof raw.schemaVersion === 'number' ? raw.schemaVersion : undefined;
  const migrated = migrate(raw);
  if (!migrated.ok) {
    return { errors: [{ path: 'schemaVersion', message: migrated.error }], warnings: [], fromVersion };
  }
  const warnings = [...migrated.notes];
  const filled: string[] = [];
  const defaults = ownerDefaults() as unknown as Record<string, Json>;
  const merged = fillMissing(defaults, migrated.value as Json, '', filled) as Record<string, Json>;
  fillRecordEntries(merged, defaults, filled);
  if (filled.length > 0) {
    warnings.push(`Filled ${filled.length} missing field(s) from owner defaults: ${filled.slice(0, 8).join(', ')}${filled.length > 8 ? ', …' : ''}`);
  }
  const parsed = ProfileSchema.safeParse(merged);
  if (!parsed.success) {
    return {
      errors: parsed.error.issues.map((i) => ({ path: i.path.join('.'), message: i.message })),
      warnings,
      fromVersion,
    };
  }
  // 2026-12-06: a name that only repeats the template ("Owner default") or the computer name is
  // automatic, so the deployment keeps following its computer name; a name of its own is kept.
  if (isAutomaticDeploymentName(parsed.data.profileName, parsed.data.accounts)) parsed.data.profileName = '';
  // Schema 16: applications that are no longer in the WDB catalog are named (kept, never installed, never substituted).
  const removed = catalogRemovals(resolveSelection(parsed.data.applications.selection));
  if (removed.message) warnings.push(removed.message);
  const inProfiles = [...new Set(parsed.data.applications.selection.profiles.flatMap((ap) => ap.packages.map((ref) => catalogRemovals(resolveSelection({ ...parsed.data.applications.selection, selectedProfiles: [], added: [ref], removed: [] })).names).flat()))].filter((n) => !removed.names.includes(n));
  if (inProfiles.length) warnings.push(`Saved profiles in this file name applications that are no longer in the WDB catalog: ${inProfiles.sort((a, b) => a.localeCompare(b)).join(', ')}. They are never installed and nothing replaces them.`);
  const missing = missingRedactedSecrets(parsed.data);
  if (missing.length) {
    warnings.push(`Passwords were left out of this profile when it was saved: enter ${missing.map((x) => REDACTED_LABEL[x]).join(' and ')} again before generating a package (or choose "no password" or another connection on purpose).`);
  }
  return { profile: parsed.data, errors: [], warnings, fromVersion };
}

export interface ExportOptions {
  /** Include account and Wi-Fi passwords. Off by default so exported profiles are safe to share. */
  includeSecrets?: boolean;
}

/** Paths that may hold secrets, blanked by {@link stripSecrets}. */
export const SECRET_PATHS = ['accounts.password', 'wifi.password', 'wifi.passwordConfirm'] as const;

export type RedactedSecret = NonNullable<Profile['redactedSecrets']>[number];

export const REDACTED_LABEL: Record<RedactedSecret, string> = {
  'accounts.password': 'the local account password',
  'wifi.password': 'the Wi-Fi password',
  'wifi.profileXml': 'the Wi-Fi profile XML (it contained the network key)',
};

/** The secrets this profile holds that an export without passwords leaves out. */
export function secretsToRedact(profile: Profile): RedactedSecret[] {
  const out: RedactedSecret[] = [];
  if (profile.accounts.password !== '' && !profile.accounts.noInitialPassword) out.push('accounts.password');
  if (profile.wifi.password !== '') out.push('wifi.password');
  if (profile.wifi.profileXml && /keyMaterial/i.test(profile.wifi.profileXml)) out.push('wifi.profileXml');
  return out;
}

/** The secrets an imported profile left out that are still empty (validation asks for them). */
export function missingRedactedSecrets(profile: Profile): RedactedSecret[] {
  return (profile.redactedSecrets ?? []).filter((x) =>
    x === 'accounts.password'
      ? profile.accounts.password === '' && !profile.accounts.noInitialPassword && profile.accounts.accountMode === 'unattendedLocal'
      : x === 'wifi.password'
        ? profile.wifi.password === '' && profile.wifi.mode === 'parameters' && profile.wifi.authentication !== 'open'
        : profile.wifi.profileXml === '' && profile.wifi.mode === 'profileXml',
  );
}

/**
 * A copy without passwords. Schema 12: records what was left out (redactedSecrets), so importing it
 * asks for those values again instead of producing an account without its password.
 */
export function stripSecrets(profile: Profile): Profile {
  const copy = structuredClone(profile);
  const redacted = [...new Set([...missingRedactedSecrets(profile), ...secretsToRedact(profile)])];
  copy.accounts.password = '';
  copy.wifi.password = '';
  copy.wifi.passwordConfirm = '';
  // A Wi-Fi XML profile can carry <keyMaterial>; drop it rather than parse-and-redact partially.
  if (copy.wifi.profileXml && /keyMaterial/i.test(copy.wifi.profileXml)) copy.wifi.profileXml = '';
  if (redacted.length) copy.redactedSecrets = redacted;
  else delete copy.redactedSecrets;
  return copy;
}

export function hasSecrets(profile: Profile): boolean {
  return (profile.accounts.password !== '' && !profile.accounts.noInitialPassword) || profile.wifi.password !== '' || /keyMaterial/i.test(profile.wifi.profileXml);
}

export function exportProfile(profile: Profile, options: ExportOptions = {}): string {
  const out: Profile = options.includeSecrets ? structuredClone(profile) : stripSecrets(profile);
  // With the secrets included nothing is missing, unless the source itself still waits for one.
  if (options.includeSecrets) {
    const still = missingRedactedSecrets(profile);
    if (still.length) out.redactedSecrets = still;
    else delete out.redactedSecrets;
  }
  // The file carries the deployment's name (automatic: the computer name), not the template's.
  return JSON.stringify({ ...out, schemaVersion: SCHEMA_VERSION, profileName: deploymentName(out) }, null, 2) + '\n';
}
