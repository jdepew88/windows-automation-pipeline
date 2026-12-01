import type { Profile } from '../schema/profile';
import { DOWNLOAD_FIRST_DEFAULTS } from '../schema/applications';
import { allProfiles, installable, manualItems, resolveSelection, type PlannedPackage } from './selection';
import { verifySpec } from './catalog';
import { ADDED, REQUIRED } from './selection';

/**
 * Review Install: the effective application selection, exactly as the deployment will install it
 * (after profiles, additions, removals and duplicates are resolved), with what is known now and what
 * only the target computer can know. Nothing here claims that an installer was checked: the website
 * never downloads one. WinGet resolves the installer (URL, file, SHA-256) on the target computer from
 * the winget-pkgs manifest and checks its hash; the installation report records what it used.
 */

export interface ReviewInstallRow {
  key: string;
  name: string;
  publisher: string;
  packageIdentifier: string;
  source: 'winget' | 'msstore' | string;
  sourceLabel: string;
  /** "latest available" or the pinned version. */
  versionConstraint: string;
  /** The version WDB last saw in the winget-pkgs repository, with the date of that check (never the version that will install). */
  catalogVersion: { version: string; checkedAt: string } | null;
  scope: string;
  method: 'winget' | 'msstore' | 'portable';
  /** How the engine installs it with this deployment's settings (download-first or WinGet directly). */
  installedWith: string;
  unattended: 'yes' | 'may prompt' | 'no' | 'unknown';
  accountSignIn: boolean;
  reboot: string;
  /** What confirms the installation on the target computer. */
  verification: string[];
  limitations: string[];
  /** Which profiles (or "added by you", "needed by ...") selected it. */
  selectedBy: string[];
}

export interface ReviewInstall {
  rows: ReviewInstallRow[];
  manual: { name: string; reason: string }[];
  counts: { total: number; unattended: number; mayPrompt: number; store: number };
  /** Facts that hold for every row, stated once. */
  knownOnTarget: string[];
}

const SOURCE_LABEL: Record<string, string> = { winget: 'WinGet community repository (winget-pkgs)', msstore: 'Microsoft Store' };

/** "winget-pkgs a549889c manifests/c/CodeSector/TeraCopy/4.0.5 (installer ..." -> 4.0.5 (the version folder WDB checked). */
export function catalogVersionOf(method: string | undefined): string {
  const m = /manifests\/[0-9a-z]\/(?:[^/\s]+\/)+?([^/\s]+) \(installer/.exec(method ?? '');
  return m ? m[1]! : '';
}

function row(p: PlannedPackage, profileName: (id: string) => string, downloadFirst: boolean): ReviewInstallRow {
  const c = p.catalog;
  const v = verifySpec(c);
  const verification = [
    p.method === 'msstore' ? 'WinGet confirms the Microsoft Store package is installed' : "WinGet's own record of the package (winget list)",
    ...(v.uninstall?.length ? [`Apps & Features entry starting with ${v.uninstall.map((n) => `"${n}"`).join(' or ')}`] : []),
    ...(v.files?.length ? [`file ${v.files.join(', ')}`] : []),
    ...(v.appx?.length ? [`app package ${v.appx.join(', ')}`] : []),
  ];
  const limitations = [
    p.interaction === 'mayPrompt' ? 'The installer may show a prompt; it is given its time limit, then reported for a person to finish.' : '',
    p.interaction === 'required' ? 'Needs a person: not installed automatically.' : '',
    p.accountSignIn ? 'Needs a sign-in to an account after installation (never done automatically).' : '',
    p.reboot === 'mayRequire' ? 'May need a restart; the deployment restarts and resumes by itself.' : '',
    p.method === 'portable' ? 'Portable application: WinGet places it and the deployment adds a Start menu shortcut.' : '',
    c?.notes ?? '',
  ].filter(Boolean);
  const selectedBy = p.origins.map((o) => (o === ADDED ? 'added by you' : o === REQUIRED ? `needed by ${p.requiredBy.length} other application(s)` : profileName(o)));
  const version = catalogVersionOf(c?.validation.method);
  const store = p.ref.source.toLowerCase() === 'msstore';
  // The same rules as the engine (Test-WdaDownloadEligible): Store packages and packages that need a person install online.
  const ahead = downloadFirst && !store && p.interaction !== 'required';
  const installedWith = store
    ? 'winget install from the Microsoft Store (WinGet downloads and checks it)'
    : ahead
      ? `winget download, SHA-256 check against the manifest by WDB, then winget install with that verified file${p.method === 'portable' ? ', plus a Start menu shortcut' : ''}`
      : `winget install (WinGet downloads the installer and checks its SHA-256)${p.method === 'portable' ? ', plus a Start menu shortcut' : ''}`;
  return {
    key: p.key,
    name: p.displayName,
    publisher: c?.publisher ?? '',
    packageIdentifier: p.ref.packageIdentifier,
    source: p.ref.source.toLowerCase(),
    sourceLabel: SOURCE_LABEL[p.ref.source.toLowerCase()] ?? p.ref.source,
    versionConstraint: p.ref.version ? `exactly ${p.ref.version}` : 'latest available on the target computer',
    catalogVersion: version && c ? { version, checkedAt: c.validation.checkedAt } : null,
    scope: p.ref.scope ? p.ref.scope : c?.scope === 'machine' || c?.scope === 'user' ? c.scope : 'chosen by WinGet',
    method: p.method === 'portable' ? 'portable' : store ? 'msstore' : 'winget',
    installedWith,
    unattended: p.interaction === 'silent' ? 'yes' : p.interaction === 'mayPrompt' ? 'may prompt' : p.interaction === 'required' ? 'no' : 'unknown',
    accountSignIn: p.accountSignIn,
    reboot: p.reboot,
    verification,
    limitations,
    selectedBy,
  };
}

export function reviewInstall(p: Profile): ReviewInstall {
  const sel = p.applications.selection;
  const r = resolveSelection(sel);
  const names = new Map(allProfiles(sel).map((x) => [x.id, x.name]));
  const downloadFirst = { ...DOWNLOAD_FIRST_DEFAULTS, ...p.applications.downloadFirst }.enabled;
  const rows = installable(r).map((x) => row(x, (id) => names.get(id) ?? id, downloadFirst));
  return {
    rows,
    manual: manualItems(r).map((x) => ({ name: x.displayName, reason: x.catalog?.manual?.instructions ?? 'Installed by a person.' })),
    counts: {
      total: rows.length,
      unattended: rows.filter((x) => x.unattended === 'yes').length,
      mayPrompt: rows.filter((x) => x.unattended === 'may prompt').length,
      store: rows.filter((x) => x.source === 'msstore').length,
    },
    knownOnTarget: [
      'Installer URL, file name and SHA-256: resolved on the target computer by WinGet from the package manifest, never by this website. WinGet refuses an installer whose SHA-256 differs from the manifest.',
      'Version installed: the latest WinGet offers when the deployment runs, unless a version is pinned.',
      'Already installed: checked on the target computer before anything is downloaded.',
      'What was actually downloaded, verified and installed is recorded in the installation report on the target computer (Applications\\audit.txt and audit.json).',
    ],
  };
}
