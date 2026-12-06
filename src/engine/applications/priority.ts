import type { CatalogEntry } from './catalog';

/**
 * Schema 16 (post-deployment 5, contracts §6): installation tiers. A tier is an ORDER among the
 * applications the user selected, never a reason to install anything: only selected packages are
 * ordered, and dependencies (`after`), interaction, manual follow-ups and restarts keep their own rules
 * (selection.ts `order`). The tier is derived here from the catalog; it is separate from the display
 * category, the display order, the creator recommendation (`recommended`), hardware applicability
 * (`hardware`) and the security stage (`installsLast`).
 *
 *   0 Runtimes          runtimes and dependencies other applications need (Visual C++, .NET, Java)
 *   1 Everyday          Everyday Essentials, in a fixed order: Chrome, 7-Zip, SumatraPDF, Notepad++,
 *                       TeraCopy, Everything, then the other entries tagged "essential" in catalog
 *                       order (after deployment 6 Bitwarden is an optional catalog app, not an
 *                       Essential: the owner uses its browser extension)
 *   2 Productivity      documents and PDF, communication, cloud, file and backup tools, utilities
 *   3 Development       IDEs and developer tools, networking, remote access, virtualization, AI
 *   4 Media             media players, music, photos, audio and video production
 *   5 Gaming            game launchers and gaming tools
 *   6 Heavy             large or special-purpose software: Autodesk Access, Adobe Creative Cloud,
 *                       Adobe Acrobat, large SDKs (Visual Studio, Android Studio), Docker Desktop,
 *                       peripheral suites and manufacturer tools; and applications whose WinGet
 *                       installer downloads the application itself during installation
 *                       (`installerDownloadsApp`, e.g. Bitwarden's 0.7 MB web installer): that download
 *                       runs outside download-first while the install lock is held, so they install
 *                       after the other packages' downloads instead of holding up everything behind them
 *   security            third-party real-time security software: a separate final stage after
 *                       everything else (Windows Update, the applications, Office, the settings)
 */
export type InstallTier = 0 | 1 | 2 | 3 | 4 | 5 | 6 | 'security';

export const TIER_LABELS: Record<`${InstallTier}`, string> = {
  0: 'Runtimes and dependencies',
  1: 'Everyday Essentials',
  2: 'Productivity and utilities',
  3: 'Development, networking and remote access',
  4: 'Media and creative',
  5: 'Gaming and launchers',
  6: 'Heavy and special-purpose',
  security: 'Security software (separate final stage)',
};

/** The tiers in installation order (for the UI legend and the engine telemetry). */
export const TIER_ORDER: readonly InstallTier[] = [0, 1, 2, 3, 4, 5, 6, 'security'];

/** The Everyday Essentials, in the order they install when selected. */
export const ESSENTIAL_ORDER: readonly string[] = ['chrome', '7zip', 'sumatrapdf', 'notepadpp', 'teracopy', 'everything'];

const BY_CATEGORY: Record<string, Exclude<InstallTier, 'security'>> = {
  runtimes: 0,
  browsers: 2,
  documents: 2,
  communication: 2,
  cloud: 2,
  books: 2,
  utilities: 2,
  downloads: 2,
  storage: 2,
  usb: 2,
  touch: 2,
  files: 2,
  backup: 2,
  hardware: 2,
  security: 2,
  development: 3,
  ai: 3,
  virtualization: 3,
  networking: 3,
  remote: 3,
  video: 4,
  disc: 4,
  music: 4,
  media: 4,
  creative: 4,
  gaming: 5,
  peripherals: 6,
};

/** Heavy or special-purpose by identity, wherever their category put them. */
// Private Internet Access installs a virtual network adapter that can briefly interrupt the network: it goes
// with the special-purpose tier, after the other packages' downloads.
const HEAVY_IDS = new Set(['autodesk-access', 'adobe-creative-cloud', 'acrobat-reader', 'visual-studio-community', 'android-studio', 'docker-desktop', 'pia', 'veeam-agent']);

type TierInput = Pick<CatalogEntry, 'id' | 'category' | 'conflictGroup'> & Partial<Pick<CatalogEntry, 'kind' | 'tags' | 'installerDownloadsApp'>>;

/**
 * Third-party real-time security software: installed by its own stage after the main deployment,
 * so its real-time scanner cannot interfere with the other installers. Products of the
 * real-time antivirus conflict group, and Malwarebytes (its Premium trial turns real-time protection on).
 */
export function installsLast(e: Pick<CatalogEntry, 'id' | 'conflictGroup'> | undefined): boolean {
  return !!e && (e.conflictGroup === 'realtime-antivirus' || e.id === 'malwarebytes');
}

/** True for the Everyday Essentials (the fixed list and the entries tagged "essential"). */
export function isEssential(e: Pick<CatalogEntry, 'id'> & Partial<Pick<CatalogEntry, 'tags'>>): boolean {
  return ESSENTIAL_ORDER.includes(e.id) || !!e.tags?.includes('essential');
}

/** The installation tier of a catalog entry; packages outside the catalog (custom ids) are tier 2. */
export function installTier(e: TierInput | undefined): InstallTier {
  if (!e) return 2;
  if (installsLast(e)) return 'security';
  if (e.kind === 'runtime' || e.category === 'runtimes') return 0;
  if (isEssential(e)) return 1;
  if (HEAVY_IDS.has(e.id) || e.kind === 'manufacturer' || e.installerDownloadsApp) return 6;
  return BY_CATEGORY[e.category] ?? 2;
}

/** A number for sorting: the tier, security last. */
export const tierRank = (t: InstallTier): number => (t === 'security' ? 7 : t);

/**
 * Position inside tier 1: the fixed Essentials first (0-5), then the entries tagged "essential" by
 * their catalog position (`catalogIndex`). Other tiers keep the selection's own order (0).
 */
export function essentialRank(e: Pick<CatalogEntry, 'id'> & Partial<Pick<CatalogEntry, 'tags'>> | undefined, catalogIndex: number): number {
  if (!e) return 0;
  const i = ESSENTIAL_ORDER.indexOf(e.id);
  if (i >= 0) return i;
  return e.tags?.includes('essential') ? ESSENTIAL_ORDER.length + Math.max(0, catalogIndex) : 0;
}

/**
 * Schema 15 compatibility: the five installation priorities that existed before the tiers
 * (1 essentials, 2 productivity, 3 development, 4 media and games, 5 security). Derived from the tier.
 */
export type InstallPriority = 1 | 2 | 3 | 4 | 5;
export const PRIORITY_LABELS: Record<InstallPriority, string> = {
  1: 'Essentials',
  2: 'Productivity',
  3: 'Development & administration',
  4: 'Media & entertainment',
  5: 'Security software (installed last)',
};
export function installPriority(e: TierInput | undefined): InstallPriority {
  const t = installTier(e);
  if (t === 'security') return 5;
  if (t <= 1) return 1;
  if (t === 2) return 2;
  if (t === 3) return 3;
  return 4;
}
