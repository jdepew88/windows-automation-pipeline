import type { SettingDef } from '../../engine/settings/types';
import type { Profile } from '../../engine/schema/profile';
import type { Issue } from '../../engine/validation/issues';
import { ORGANIZER_BACKUP_ROOT, ORGANIZER_REPORT_DIR, ORGANIZER_SHORTCUT, START_MENU_CATEGORY_DEFAULTS, START_MENU_CATEGORY_KEYS } from '../../engine/start-menu';

/**
 * Schema 17: Start Menu Organizer 1.0 (Personalization › Start menu). Every option edits the same
 * profile section in Quick Deployment, Advanced › Basic and Advanced › Advanced.
 */

export const ORGANIZER_EXPLANATION = 'Remove unnecessary Start menu shortcuts, flatten redundant folders, and optionally organize applications into logical categories. Installed applications and their files are not removed.';

const on = (p: Profile) => p.startMenuOrganizer.enabled;
const APPLIES = 'Windows 10/11: classic Start menu shortcuts (.lnk/.url) of all users and of the deployment user. Store/MSIX apps have no shortcut files and are left as they are.';
const MAPPING = 'Organize-StartMenu.ps1 with start-menu-config.json and start-menu-rules.json (package folder scripts\\start-menu)';

function option(key: keyof Profile['startMenuOrganizer'], label: string, description: string, advanced = true): SettingDef {
  return {
    path: `startMenuOrganizer.${key}`,
    section: 'start',
    label,
    control: 'checkbox',
    description,
    applicability: APPLIES,
    stages: ['firstLogon'],
    mapping: `${MAPPING} › options.${key}`,
    advanced,
    visibleWhen: on,
    verification: 'unverified',
  };
}

export const settings: SettingDef[] = [
  {
    path: 'startMenuOrganizer.enabled',
    section: 'start',
    label: 'Organize the Start menu at the end of the deployment',
    control: 'checkbox',
    description: `${ORGANIZER_EXPLANATION} Runs after Windows Update, the applications, Office and the Windows settings, and before any third-party antivirus. Every changed shortcut is backed up first (${ORGANIZER_BACKUP_ROOT}); the "${ORGANIZER_SHORTCUT}" tool previews, re-applies or restores the original layout at any time. Reports: ${ORGANIZER_REPORT_DIR}.`,
    applicability: APPLIES,
    risk: 'Shortcuts other than the ones in the preview are never touched, but the classification is rule-based: check the report, and restore the original layout with the organizer tool if a shortcut you wanted was removed. Not yet validated on a physical computer.',
    stages: ['firstLogon'],
    mapping: MAPPING,
    advanced: false,
    verification: 'unverified',
  },
  {
    path: 'startMenuOrganizer.mode',
    section: 'start',
    label: 'Organization',
    control: 'radio',
    choices: [
      { value: 'cleanOnly', label: 'Clean only', description: 'Remove the selected kinds of shortcuts; folders stay as the installers made them.' },
      { value: 'flatten', label: 'Clean and flatten (owner default)', description: 'Also move single-application folders to the top level (7-Zip\\7-Zip File Manager becomes 7-Zip) and remove empty folders. Real multi-tool collections (PuTTY, Git, LibreOffice, Python …) keep their folder.' },
      { value: 'categorize', label: 'Organize into folders', description: 'Clean, then group applications into category (or publisher) folders. How the Windows 11 All apps list shows folders depends on the Windows build: check it on your computer before relying on it.' },
    ],
    description: '',
    applicability: APPLIES,
    stages: ['firstLogon'],
    mapping: `${MAPPING} › mode`,
    advanced: false,
    visibleWhen: on,
    verification: 'unverified',
  },
  {
    path: 'startMenuOrganizer.grouping',
    section: 'start',
    label: 'Folders by',
    control: 'radio',
    choices: [
      { value: 'category', label: 'Category (Office, Development, Media …)' },
      { value: 'publisher', label: 'Publisher (Google, Microsoft, Adobe …)', description: 'Shortcuts inside a publisher folder drop the publisher name: Google\\Chrome, not Google\\Google Chrome.' },
    ],
    description: '',
    applicability: APPLIES,
    stages: ['firstLogon'],
    mapping: `${MAPPING} › grouping`,
    advanced: false,
    visibleWhen: (p) => on(p) && p.startMenuOrganizer.mode === 'categorize',
    verification: 'unverified',
  },
  option('removeUninstallers', 'Remove uninstall shortcuts', 'Shortcuts that start an uninstaller (unins000.exe, uninstall.exe, msiexec /x …). Uninstall tools such as Revo Uninstaller and Bulk Crap Uninstaller are applications and stay. The uninstaller itself is never deleted; Settings › Apps still lists every application.', false),
  option('removeDocumentation', 'Remove help and documentation shortcuts', 'Manuals, help files, user guides, FAQs (CHM, PDF, HTML …). The documents themselves stay in the application folder.', false),
  option('removeWebsiteLinks', 'Remove publisher website shortcuts', 'Links the installer added to the publisher\'s homepage, wiki or support site. Shortcuts you created yourself, web apps (PWAs) and unknown links stay.', false),
  option('removePromotional', 'Remove promotional shortcuts', 'Links to other products, registration offers and similar.'),
  option('removeLicenseReadme', 'Remove license and Readme shortcuts', 'License, EULA, Readme and credits documents.'),
  option('removeReleaseNotes', 'Remove release-note shortcuts', 'Release notes, change logs and version histories.'),
  option('removeDuplicates', 'Remove duplicate shortcuts', 'Only true duplicates: the same application, target, arguments and working folder. Different versions, variants and launch modes stay; a shortcut another Windows user needs is never removed.', false),
  option('flattenSingleAppFolders', 'Flatten single-application folders', 'A folder that holds one application after the cleanup becomes a single top-level shortcut.'),
  option('flattenPublisherFolders', 'Flatten unnecessary publisher folders', 'CPUID\\CPU-Z\\CPU-Z becomes CPU-Z.'),
  option('removeEmptyFolders', 'Remove empty application folders', 'Windows folders (Accessibility, Windows Tools, Startup …) are never removed.'),
  option('preserveCollections', 'Keep useful multi-tool folders', 'PuTTY, Git, LibreOffice, calibre, Python (per version), PostgreSQL, MobaXterm, VeraCrypt, Inkscape … keep their folder with their real tools.'),
  option('simplifyNames', 'Simplify shortcut names', 'Remove ®/™, architecture and redundant version suffixes: "HWiNFO® 64" → "HWiNFO", "Krita (x64)" → "Krita". Labels that tell two installed applications apart stay (Python 3.12 / 3.14, 32-/64-bit tools). Only the shortcut name changes.', false),
  option('removePublisherPrefixes', 'Remove redundant publisher names', '"Google Chrome" → "Chrome", "Mozilla Firefox" → "Firefox", "Oracle VirtualBox" → "VirtualBox", by application-specific rules, never by cutting the first word. Microsoft Edge keeps its name: the Start pin points to that shortcut.'),
  option('aggressiveCleanup', 'Remove redundant alternate launch modes', 'Extra shortcuts such as "VLC (skinned)", "Reset preferences", "Safe Mode" or document-creation shortcuts, keeping one ordinary launcher per application. Accessibility, elevated and troubleshooting options that would otherwise be lost stay.'),
  {
    path: 'startMenuOrganizer.sortPrefix',
    section: 'start',
    label: 'Folder sorting prefix',
    control: 'text',
    placeholder: 'e.g. ! ',
    description: 'Put in front of category folder names so they sort before single applications (for example "! Office"). Leave empty for plain names.',
    applicability: APPLIES,
    stages: ['firstLogon'],
    mapping: `${MAPPING} › sortPrefix`,
    advanced: true,
    visibleWhen: (p) => on(p) && p.startMenuOrganizer.mode === 'categorize',
    verification: 'unverified',
  },
  {
    path: 'startMenuOrganizer.categoryNames',
    section: 'start',
    label: 'Category folder names',
    control: 'custom',
    description: 'Leave a name empty to use the default. Categories without applications get no folder.',
    applicability: APPLIES,
    stages: ['firstLogon'],
    mapping: `${MAPPING} › categories`,
    advanced: true,
    visibleWhen: (p) => on(p) && p.startMenuOrganizer.mode === 'categorize' && p.startMenuOrganizer.grouping === 'category',
    verification: 'unverified',
  },
];

// Windows does not allow these in a file or folder name.
const INVALID = { test: (s: string) => /[<>:"/\\|?*]/.test(s) || [...s].some((c) => c.charCodeAt(0) < 32) };
/** Folder names the organizer protects or Windows reserves (the organizer's Test-WsmValidName and rules.protected.folders). */
const RESERVED = /^(con|prn|aux|nul|com\d|lpt\d)$/i;
const PROTECTED_FOLDERS = ['accessibility', 'accessories', 'administrative tools', 'windows tools', 'windows administrative tools', 'system tools', 'startup', 'windows powershell', 'maintenance', 'windows accessories', 'windows ease of access', 'windows system', 'windows deployment builder'];
/** The same rules as the organizer, for the full folder name (prefix + name). */
function folderNameProblem(full: string): string | null {
  if (!full || full.trim() !== full || full.endsWith('.')) return 'must not start or end with a space or end with a dot';
  if (INVALID.test(full)) return 'contains a character Windows does not allow (< > : " / \\ | ? *)';
  if (RESERVED.test(full)) return 'is a name Windows reserves';
  if (PROTECTED_FOLDERS.includes(full.toLowerCase())) return 'is a Windows or WDB folder the organizer protects';
  if (full.length > 120) return 'is too long';
  return null;
}

export function validate(p: Profile, issues: Issue[]): void {
  const o = p.startMenuOrganizer;
  if (!o.enabled) return;
  if (INVALID.test(o.sortPrefix) || o.sortPrefix.includes('.') || (o.sortPrefix !== '' && o.sortPrefix.trimStart() !== o.sortPrefix)) issues.push({ severity: 'error', path: 'startMenuOrganizer.sortPrefix', message: 'Use characters such as "!" or "_" (an asterisk is not allowed in Windows file names; no dot, no leading space). "! " works.' });
  for (const [k, v] of Object.entries(o.categoryNames)) {
    if (!(START_MENU_CATEGORY_KEYS as readonly string[]).includes(k)) issues.push({ severity: 'error', path: 'startMenuOrganizer.categoryNames', message: `Unknown category "${k}".` });
    else {
      const problem = folderNameProblem(o.sortPrefix + v);
      if (problem) issues.push({ severity: 'error', path: 'startMenuOrganizer.categoryNames', message: `"${o.sortPrefix}${v}" ${problem}.` });
    }
  }
  const names = START_MENU_CATEGORY_KEYS.map((k) => (o.categoryNames[k]?.trim() || START_MENU_CATEGORY_DEFAULTS[k]).toLowerCase());
  if (new Set(names).size !== names.length) issues.push({ severity: 'error', path: 'startMenuOrganizer.categoryNames', message: 'Two categories have the same folder name.' });
}
