import type { CatalogEntry } from './catalog';

/**
 * Schema 15: installation priorities. Categories, not a fixed sequence: within the selection the
 * engine installs priority 1 first, and dependencies (`after`), interaction, manual follow-ups and
 * restarts keep their own rules (selection.ts `order`). Nothing is installed because of its
 * priority: only selected packages are ordered.
 *
 *   1 Essentials     browsers, archivers and file tools, Notepad++, runtimes other apps need
 *   2 Productivity   documents and PDF, communication, cloud storage, everyday utilities
 *   3 Development    IDEs and developer tools, networking, remote access, virtualization, admin tools
 *   4 Media & games  video, music, media, creative tools, game launchers
 *   5 Security       third-party real-time antivirus: a separate stage after everything else
 *                    (Windows Update, the applications, Office, the Windows settings); see `installsLast`
 */
export type InstallPriority = 1 | 2 | 3 | 4 | 5;

export const PRIORITY_LABELS: Record<InstallPriority, string> = {
  1: 'Essentials',
  2: 'Productivity',
  3: 'Development & administration',
  4: 'Media & entertainment',
  5: 'Security software (installed last)',
};

const BY_CATEGORY: Record<string, InstallPriority> = {
  browsers: 1,
  files: 1,
  runtimes: 1,
  documents: 2,
  communication: 2,
  cloud: 2,
  books: 2,
  utilities: 2,
  downloads: 2,
  storage: 2,
  usb: 2,
  touch: 2,
  peripherals: 2,
  hardware: 2,
  security: 3,
  development: 3,
  ai: 3,
  virtualization: 3,
  networking: 3,
  remote: 3,
  video: 4,
  music: 4,
  media: 4,
  creative: 4,
  gaming: 4,
};

/** Essentials by identity, wherever their category put them. */
const ESSENTIAL_IDS = new Set(['notepadpp', '7zip']);

/**
 * Third-party real-time security software: installed by its own stage after the main deployment,
 * so its real-time scanner cannot interfere with the other installers. Products of the
 * real-time antivirus conflict group, and Malwarebytes (its Premium trial turns real-time protection on).
 */
export function installsLast(e: Pick<CatalogEntry, 'id' | 'conflictGroup'> | undefined): boolean {
  return !!e && (e.conflictGroup === 'realtime-antivirus' || e.id === 'malwarebytes');
}

export function installPriority(e: Pick<CatalogEntry, 'id' | 'category' | 'conflictGroup'> | undefined): InstallPriority {
  if (!e) return 2;
  if (installsLast(e)) return 5;
  if (ESSENTIAL_IDS.has(e.id)) return 1;
  return BY_CATEGORY[e.category] ?? 2;
}
