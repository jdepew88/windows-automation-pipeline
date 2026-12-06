import type { Profile } from '../schema/profile';
import { CATALOG, type CatalogCategory, type CatalogEntry } from '../applications/catalog';
import { ESSENTIAL_ORDER } from '../applications/priority';
import { DATA_ROOT } from '../windows-update';
import organizerScript from './scripts/Organize-StartMenu.ps1?raw';
import rulesJson from './rules/start-menu-rules.json?raw';
import launcherCmd from './scripts/Start-Menu-Organizer.cmd?raw';

/**
 * Start Menu Organizer 1.0 (schema 17): the configuration the standalone organizer reads
 * (docs/start-menu-organizer/contracts.md §3) and the files the deployment package carries. The
 * organizer changes Start menu shortcuts and folders only: installed applications and their files
 * are never removed.
 */

export const ORGANIZER_VERSION = '1.0.1';
export const ORGANIZER_SCRIPT = 'Organize-StartMenu.ps1';
export const ORGANIZER_RULES = 'start-menu-rules.json';
export const ORGANIZER_CONFIG = 'start-menu-config.json';
export const ORGANIZER_LAUNCHER = 'Start-Menu-Organizer.cmd';
/** Package folder (below WindowsDeployment\scripts) and data folders on the installed computer. */
export const ORGANIZER_PACKAGE_DIR = 'start-menu';
export const ORGANIZER_BACKUP_ROOT = `${DATA_ROOT}\\StartMenu\\Backups`;
export const ORGANIZER_REPORT_DIR = `${DATA_ROOT}\\reports\\start-menu`;
export const ORGANIZER_SHORTCUT = 'WDB Start Menu Organizer';

export const START_MENU_CATEGORY_KEYS = ['applications', 'communication', 'development', 'games', 'graphics', 'hardware', 'media', 'networking', 'office', 'security', 'storage', 'utilities'] as const;
export type StartMenuCategory = (typeof START_MENU_CATEGORY_KEYS)[number];

export const START_MENU_CATEGORY_DEFAULTS: Record<StartMenuCategory, string> = {
  applications: 'Applications',
  communication: 'Communication',
  development: 'Development',
  games: 'Games',
  graphics: 'Graphics & Design',
  hardware: 'Hardware',
  media: 'Media',
  networking: 'Networking',
  office: 'Office',
  security: 'Security',
  storage: 'Storage & Backup',
  utilities: 'Utilities',
};

/** The WDB catalog category of an application → its Start menu category (display only). */
const BY_CATALOG_CATEGORY: Record<CatalogCategory, StartMenuCategory> = {
  browsers: 'applications',
  communication: 'communication',
  documents: 'office',
  books: 'office',
  media: 'graphics',
  music: 'media',
  video: 'media',
  disc: 'media',
  creative: 'media',
  gaming: 'games',
  development: 'development',
  ai: 'applications',
  virtualization: 'development',
  networking: 'networking',
  remote: 'networking',
  downloads: 'networking',
  files: 'utilities',
  backup: 'utilities',
  storage: 'storage',
  usb: 'storage',
  utilities: 'utilities',
  cloud: 'storage',
  security: 'security',
  peripherals: 'hardware',
  runtimes: 'utilities',
  hardware: 'hardware',
  touch: 'applications',
};

/** Applications whose catalog category is a poor fit for a Start menu folder. */
const BY_ID: Record<string, StartMenuCategory> = {
  // Moved to Disc Imaging & Media Conversion (2026-12-05); its Start menu folder stays Storage.
  imgburn: 'storage',
  'adobe-creative-cloud': 'graphics',
  'autodesk-access': 'graphics',
  freecad: 'graphics',
  syncthing: 'storage',
  duplicati: 'storage',
  kopia: 'storage',
  freefilesync: 'storage',
  obsidian: 'office',
  // A VPN client: listed under Downloads & File Transfer in the catalog, kept in the Security folder in Start.
  pia: 'security',
};

export function startMenuCategory(e: Pick<CatalogEntry, 'id' | 'category'>): StartMenuCategory {
  return BY_ID[e.id] ?? BY_CATALOG_CATEGORY[e.category] ?? 'applications';
}

const MODE: Record<Profile['startMenuOrganizer']['mode'], 'CleanOnly' | 'Flatten' | 'Categorize'> = { cleanOnly: 'CleanOnly', flatten: 'Flatten', categorize: 'Categorize' };

export function organizerActive(p: Profile): boolean {
  return p.startMenuOrganizer.enabled;
}

/** start-menu-config.json (contracts §3): the owner's choices and the catalog identities. */
export function organizerConfig(p: Profile) {
  const o = p.startMenuOrganizer;
  return {
    schemaVersion: 1,
    organizerVersion: ORGANIZER_VERSION,
    mode: MODE[o.mode],
    options: {
      removeUninstallers: o.removeUninstallers,
      removeDocumentation: o.removeDocumentation,
      removeWebsiteLinks: o.removeWebsiteLinks,
      removePromotional: o.removePromotional,
      removeLicenseReadme: o.removeLicenseReadme,
      removeReleaseNotes: o.removeReleaseNotes,
      removeDuplicates: o.removeDuplicates,
      flattenSingleAppFolders: o.flattenSingleAppFolders,
      flattenPublisherFolders: o.flattenPublisherFolders,
      removeEmptyFolders: o.removeEmptyFolders,
      simplifyNames: o.simplifyNames,
      removePublisherPrefixes: o.removePublisherPrefixes,
      preserveCollections: o.preserveCollections,
      aggressiveCleanup: o.aggressiveCleanup,
    },
    grouping: o.grouping,
    sortPrefix: o.sortPrefix,
    categories: Object.fromEntries(START_MENU_CATEGORY_KEYS.map((k) => [k, o.categoryNames[k]?.trim() || START_MENU_CATEGORY_DEFAULTS[k]])),
    rootApps: [...ESSENTIAL_ORDER],
    backupRoot: ORGANIZER_BACKUP_ROOT,
    reportRoot: ORGANIZER_REPORT_DIR,
    catalog: CATALOG.map((e) => ({
      id: e.id,
      displayName: e.displayName,
      publisher: e.publisher ?? '',
      packageIdentifier: e.packageIdentifier ?? '',
      category: startMenuCategory(e),
      detectNames: [...(e.detectNames ?? [])],
    })),
  };
}

/** Non-ASCII escaped (\uXXXX): Windows PowerShell 5.1 may read the files in the ANSI code page. */
const ascii = (json: string) => json.replace(/[\u007f-\uffff]/g, (c) => `\\u${c.charCodeAt(0).toString(16).padStart(4, '0')}`);

export interface OrganizerAsset {
  name: string;
  content: string;
}

/** The organizer, its rules and the generated configuration (scripts\start-menu\ in the package). */
export function organizerAssets(p: Profile): OrganizerAsset[] {
  return [
    { name: ORGANIZER_SCRIPT, content: organizerScript },
    { name: ORGANIZER_RULES, content: ascii(rulesJson) },
    { name: ORGANIZER_CONFIG, content: ascii(JSON.stringify(organizerConfig(p), null, 2) + '\n') },
    { name: ORGANIZER_LAUNCHER, content: launcherCmd },
  ];
}

/** Plain-words summary for the review. */
export function organizerSummary(p: Profile): string {
  const o = p.startMenuOrganizer;
  if (!o.enabled) return 'Off: the Start menu keeps the shortcuts the installers created';
  const mode = o.mode === 'cleanOnly' ? 'Clean only' : o.mode === 'flatten' ? 'Clean and flatten' : o.grouping === 'publisher' ? 'Organize into publisher folders' : 'Organize into categories';
  const removes = [o.removeUninstallers && 'uninstallers', o.removeDocumentation && 'manuals and help', (o.removeWebsiteLinks || o.removePromotional) && 'website and promotional links', o.removeDuplicates && 'duplicates', o.aggressiveCleanup && 'redundant alternate launch modes'].filter(Boolean);
  return `${mode}${removes.length ? `: removes ${removes.join(', ')}` : ''}${o.simplifyNames || o.removePublisherPrefixes ? '; simpler shortcut names' : ''}. Backed up first, before the security software; installed applications are never removed`;
}
