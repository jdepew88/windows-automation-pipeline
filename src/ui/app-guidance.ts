import type { ApplicationsSelection } from '../engine/schema/applications';
import { CATALOG, catalogEntryById, catalogRef, entryKey, type CatalogCategory, type CatalogEntry } from '../engine/applications/catalog';
import { installsLast } from '../engine/applications/priority';
import { addPackage, removePackage } from '../engine/applications/profiles';
import type { SelectionResult } from '../engine/applications/selection';
import { h, patchChildren, uid } from './dom';
import { icon } from './icons';

/**
 * Post-deployment 5 (schema 16): guidance around the application catalog, kept apart from the
 * catalog data so that display never changes what is installed or in which order.
 *   - display order of the catalog categories (installation order is priority.ts, never this);
 *   - WDB creator recommendations (restrained: lightweight, open source, no account where suitable);
 *   - disclosures for commercial and resource-intensive applications, with alternatives;
 *   - the security choice near the top: Microsoft Defender recommended, third-party antivirus optional
 *     and installed last;
 *   - "Regarding your peripherals": official manufacturer support first, an optional search helper.
 */

/**
 * Category order on the website: Everyday Essentials first (their own group), then security,
 * productivity, system utilities, storage and backup, communication, networking, development,
 * media and creative, gaming, specialized software, and peripherals last. Display only.
 */
export const DISPLAY_ORDER: readonly CatalogCategory[] = [
  'browsers',
  'security',
  'documents',
  'books',
  'cloud',
  'utilities',
  'usb',
  'files',
  'backup',
  'storage',
  'communication',
  'networking',
  'remote',
  'downloads',
  'development',
  'ai',
  'virtualization',
  'media',
  'music',
  'video',
  'disc',
  'creative',
  'gaming',
  'runtimes',
  'hardware',
  'touch',
  'peripherals',
];

export function displayRank(c: CatalogCategory): number {
  const i = DISPLAY_ORDER.indexOf(c);
  return i < 0 ? DISPLAY_ORDER.length : i;
}

/**
 * Everyday Essentials shown first on the website, in the documented installation order of tier 1
 * (priority.ts). Only what is selected is installed; this group only makes them easy to find.
 */
export { EVERYDAY_ESSENTIAL_IDS } from '../engine/quick';

export interface Recommendation {
  /** Short label shown as a badge. */
  label: string;
  /** One sentence: why. */
  note: string;
}

/** WDB creator recommendations. Restrained on purpose: a few lightweight defaults, not a ranking. */
export const WDB_RECOMMENDED: Record<string, Recommendation> = {
  sumatrapdf: { label: 'WDB Recommended', note: 'Lightweight, open-source PDF reading without an account.' },
  '7zip': { label: 'WDB Recommended', note: 'Free, open-source archive manager without trial reminders or an account.' },
  notepadpp: { label: 'WDB Recommended', note: 'Lightweight, open-source text editor that starts instantly.' },
  everything: { label: 'WDB Recommended', note: 'Instant file-name search with a small footprint.' },
  libreoffice: { label: 'WDB Recommended', note: 'Free, open-source office suite without an account or subscription.' },
};

/** Disclosures for commercial or resource-intensive software, with lighter alternatives (informed choice, not discouragement). */
export const DISCLOSURES: Record<string, { note: string; alternatives?: string[] }> = {
  'acrobat-reader': {
    note: 'Consider SumatraPDF first for ordinary PDF reading. Adobe Acrobat may be necessary for specialized forms, signatures, and document workflows. Acrobat installs background update services and offers an optional Adobe account.',
    alternatives: ['sumatrapdf'],
  },
  'adobe-creative-cloud': {
    note: 'Needs an Adobe account; the applications need a subscription. Installs background services and large downloads on first use.',
    alternatives: ['gimp', 'krita', 'inkscape', 'kdenlive', 'shotcut', 'audacity'],
  },
  'autodesk-access': {
    note: 'Autodesk’s application manager: needs an Autodesk account and licences for the products it installs; runs a background service.',
    alternatives: ['freecad'],
  },
  winrar: { note: 'Commercial software with an evaluation period.', alternatives: ['7zip'] },
};

/** "Photoshop workflows → GIMP or Krita" etc.: the alternatives' names, for the badge text. */
function names(ids: string[] | undefined): string {
  return (ids ?? []).map((id) => catalogEntryById(id)?.displayName).filter(Boolean).join(', ');
}

export function recommendationOf(e: CatalogEntry): Recommendation | undefined {
  // The catalog's own recommendation (contracts §6) wins over the website's list.
  if (e.recommended) return { label: 'WDB Recommended', note: e.recommended.note };
  return WDB_RECOMMENDED[e.id];
}

/** Badges and notes for one catalog row or tile (recommendation, disclosure). */
export function guidanceBadges(e: CatalogEntry): HTMLElement[] {
  const out: HTMLElement[] = [];
  const r = recommendationOf(e);
  if (r) out.push(h('span', { class: 'badge ok wdb-recommended', title: r.note, 'data-recommended': e.id }, icon('star'), r.label));
  if (e.availability?.status === 'unavailableUnattended') out.push(h('span', { class: 'badge warn', title: `${e.availability.reason} (checked ${e.availability.checkedAt})`, 'data-unavailable': e.id }, 'not installed unattended at the moment'));
  if (e.bulkExcluded) out.push(h('span', { class: 'badge muted', title: e.bulkExcluded, 'data-bulk-excluded': e.id }, 'not in Install All'));
  const d = DISCLOSURES[e.id];
  if (d) out.push(h('span', { class: 'badge muted', title: `${d.note}${d.alternatives?.length ? ` Alternatives: ${names(d.alternatives)}.` : ''}`, 'data-disclosure': e.id }, 'account / licence notes'));
  return out;
}

export function guidanceNote(e: CatalogEntry): HTMLElement | null {
  const r = recommendationOf(e);
  const d = DISCLOSURES[e.id];
  const held = e.availability?.status === 'unavailableUnattended' ? e.availability : undefined;
  if (!r && !d && !held && !e.bulkExcluded) return null;
  return h(
    'span',
    { class: 'choice-desc guidance-note' },
    r ? h('span', {}, h('strong', {}, `${r.label} — ${e.displayName}. `), r.note, ' ') : null,
    d ? h('span', {}, d.note, d.alternatives?.length ? ` Alternatives: ${names(d.alternatives)}.` : '') : null,
    held ? h('span', {}, ` Not installed unattended at the moment: ${held.reason} The integrity check is never bypassed.`) : null,
    e.bulkExcluded ? h('span', {}, ` Not selected by Install All: ${e.bulkExcluded}`) : null,
  );
}

// ------------------------------------------------------------------------------------------------
// Security protection
// ------------------------------------------------------------------------------------------------

export const SECURITY_LAST_TEXT = 'Third-party antivirus is installed after Windows updates, ordinary applications, configuration, and primary deployment reporting.';
export const BITDEFENDER_FREE_URL = 'https://www.bitdefender.com/en-us/consumer/free-antivirus';
export const ANTIVIRUS_AFTERWARDS =
  'Third-party antivirus definitions can interfere with WDB scripts, recovery tools and report generation (this happened with Avira during WDB testing). Let the deployment finish, check its report, and only then install another antivirus by hand.';
export const AVIRA_WARNING =
  'Compatibility warning: in a WDB test deployment Avira Security quarantined WDB deployment components, which interfered with recovery and report access. If you choose it, WDB installs it last, after the main report is saved; never add exclusions or turn protection off to work around it.';

/** Third-party security products offered in the security panel (the final security stage installs them). */
export function securityProducts(): CatalogEntry[] {
  return CATALOG.filter((e) => installsLast(e));
}

/**
 * The security choice near the top of the application selection. Microsoft Defender is the WDB
 * recommendation and needs nothing selected; at most one primary real-time antivirus can be chosen
 * (the existing conflict group enforces it). Selecting one only adds it to the final security stage.
 */
export function securityPanel(mutate: (fn: (s: ApplicationsSelection) => void) => void) {
  // One radio group per panel (Quick and Advanced editors can be in the page at the same time).
  const group = uid('security-choice');
  const list = h('fieldset', { class: 'security-choices', 'data-testid': 'security-choices' }, h('legend', { class: 'sr-only' }, 'Security protection'));
  const el = h(
    'div',
    { class: 'apps-block security-block', id: 'app-security', 'data-testid': 'app-security' },
    h('div', { class: 'block-head' }, h('h4', {}, icon('shieldCheck'), 'Security protection')),
    h(
      'div',
      { class: 'callout ok', 'data-testid': 'defender-recommendation' },
      icon('shield'),
      h(
        'div',
        { class: 'notice-body' },
        h('strong', {}, 'WDB recommendation: Microsoft Defender'),
        h('p', { class: 'desc' }, 'Windows includes Microsoft Defender Antivirus, and it stays on throughout the deployment. Third-party antivirus is optional; a deployment is complete without it.'),
        h('p', { class: 'desc', 'data-testid': 'security-last' }, SECURITY_LAST_TEXT),
      ),
    ),
    h(
      'div',
      { class: 'callout', 'data-testid': 'bitdefender-recommendation' },
      icon('star'),
      h(
        'div',
        { class: 'notice-body' },
        h('strong', {}, 'Preferred third-party alternative, installed by hand afterwards: Bitdefender Antivirus Free'),
        h(
          'p',
          { class: 'desc' },
          'After the deployment has finished and its report looks right, download it from the official Bitdefender page and install it with the computer\u2019s owner, who creates their own Bitdefender account. Bitdefender decides how long the free edition stays available. ',
          h('a', { href: BITDEFENDER_FREE_URL, target: '_blank', rel: 'noopener noreferrer', 'data-testid': 'bitdefender-link' }, icon('external'), 'Bitdefender Antivirus Free (official download)'),
        ),
        h('p', { class: 'desc', 'data-testid': 'antivirus-afterwards' }, ANTIVIRUS_AFTERWARDS),
      ),
    ),
    list,
  );
  function sync(sel: ApplicationsSelection, r: SelectionResult): void {
    const planned = new Set(r.packages.map((p) => p.key));
    const primary = (e: CatalogEntry) => e.conflictGroup === 'realtime-antivirus';
    const chosen = securityProducts().filter((e) => primary(e) && planned.has(entryKey(e)));
    const defenderId = uid('sec');
    const rows: HTMLElement[] = [
      h(
        'label',
        { class: `security-choice${chosen.length ? '' : ' on'}`, for: defenderId, 'data-security': 'defender' },
        h('input', {
          type: 'radio',
          id: defenderId,
          name: group,
          checked: chosen.length === 0,
          // Only the primary real-time antivirus products: Malwarebytes may stay next to Defender.
          onchange: () => mutate((s) => { for (const e of securityProducts()) if (primary(e)) removePackage(s, entryKey(e)); }),
        }),
        h('span', {}, h('strong', {}, 'Microsoft Defender only (recommended)'), h('span', { class: 'choice-desc' }, ' Built into Windows; nothing to install.')),
      ),
    ];
    for (const e of securityProducts()) {
      const id = uid('sec');
      const on = planned.has(entryKey(e));
      const isPrimary = primary(e);
      rows.push(
        h(
          'label',
          { class: `security-choice${on ? ' on' : ''}`, for: id, 'data-security': e.id },
          h('input', {
            type: isPrimary ? 'radio' : 'checkbox',
            id,
            name: isPrimary ? group : undefined,
            checked: on,
            onchange: (ev: Event) => {
              const want = (ev.target as HTMLInputElement).checked;
              const ref = catalogRef(e);
              if (!ref) return;
              mutate((s) => {
                if (want && isPrimary) for (const other of securityProducts()) if (other.id !== e.id && other.conflictGroup === 'realtime-antivirus') removePackage(s, entryKey(other));
                if (want) addPackage(s, ref);
                else removePackage(s, entryKey(e));
              });
            },
          }),
          h(
            'span',
            {},
            h('strong', {}, e.displayName),
            h('span', { class: 'choice-desc' }, ` ${e.description}`),
            e.accountSignIn ? h('span', { class: 'choice-desc' }, ' Account sign-in or setup after installation; protection is reported active only when Windows Security confirms it.') : null,
            e.id === 'avira' ? h('span', { class: 'app-warning', 'data-testid': 'avira-warning' }, icon('alert'), AVIRA_WARNING) : null,
            e.selectionWarning && e.id !== 'avira' ? h('span', { class: 'app-warning' }, icon('alert'), e.selectionWarning) : null,
          ),
        ),
      );
    }
    void sel;
    patchChildren(list, [list.querySelector('legend'), ...rows]);
  }
  return { el, sync };
}

// ------------------------------------------------------------------------------------------------
// Peripherals
// ------------------------------------------------------------------------------------------------

/** Official manufacturer support pages (driver and software downloads). Checked 2026-12-03. */
export const MANUFACTURER_SUPPORT: readonly { name: string; url: string }[] = [
  { name: 'HP', url: 'https://support.hp.com/us-en/drivers' },
  { name: 'Brother', url: 'https://support.brother.com/' },
  { name: 'Canon', url: 'https://www.usa.canon.com/support' },
  { name: 'Epson', url: 'https://epson.com/Support/sl/s' },
  { name: 'Logitech', url: 'https://support.logi.com/' },
  { name: 'Corsair', url: 'https://www.corsair.com/us/en/downloads' },
  { name: 'Gigabyte', url: 'https://www.gigabyte.com/Support' },
  { name: 'ASUS', url: 'https://www.asus.com/support/' },
  { name: 'MSI', url: 'https://www.msi.com/support' },
  { name: 'Dell', url: 'https://www.dell.com/support/home' },
  { name: 'Lenovo', url: 'https://pcsupport.lenovo.com/' },
];

/** A DuckDuckGo search for a device's official Windows 11 support page. Never downloads anything. */
export function peripheralSearchUrl(manufacturer: string, model: string, type: string): string | null {
  const clean = (s: string) => s.replace(/[^\p{L}\p{N} ._+\-/()]/gu, ' ').replace(/\s+/g, ' ').trim().slice(0, 80);
  const m = clean(manufacturer);
  const d = clean(model);
  if (!m && !d) return null;
  const q = [m, d, clean(type), 'official Windows 11 driver support'].filter(Boolean).join(' ');
  return `https://duckduckgo.com/?q=${encodeURIComponent(q)}`;
}

export function peripheralsPanel(): HTMLElement {
  const maker = h('input', { type: 'text', placeholder: 'Manufacturer (e.g. Brother)', 'aria-label': 'Manufacturer', 'data-testid': 'peripheral-maker', autocomplete: 'off', maxlength: 80 });
  const model = h('input', { type: 'text', placeholder: 'Model (e.g. HL-L2350DW)', 'aria-label': 'Model', 'data-testid': 'peripheral-model', autocomplete: 'off', maxlength: 80 });
  const type = h('select', { 'aria-label': 'Device type', 'data-testid': 'peripheral-type' }, ...['printer', 'scanner', 'webcam', 'keyboard', 'mouse', 'headset', 'RGB controller', 'cooling', 'other'].map((t) => h('option', { value: t === 'other' ? '' : t }, t)));
  const out = h('p', { class: 'desc', 'data-testid': 'peripheral-search-result', 'aria-live': 'polite' });
  const go = () => {
    const url = peripheralSearchUrl(maker.value, model.value, type.value);
    patchChildren(out, [
      url
        ? h('a', { href: url, target: '_blank', rel: 'noopener noreferrer', 'data-testid': 'peripheral-search-link' }, icon('external'), `Search DuckDuckGo for the official ${maker.value.trim() || 'manufacturer'} support page`)
        : h('span', {}, 'Enter a manufacturer or a model first.'),
    ]);
  };
  return h(
    'details',
    { class: 'apps-block peripherals-block', id: 'app-peripherals', 'data-testid': 'app-peripherals' },
    h('summary', {}, icon('usb'), 'Regarding your peripherals'),
    h(
      'p',
      { class: 'desc' },
      'Printers, scanners, webcams, gaming keyboards and mice, RGB controllers, cooling systems and other accessories sometimes need software from their manufacturer. Windows Update installs many device drivers on its own, so start there; then use the manufacturer’s official support page. WDB does not install manufacturer suites automatically, and never downloads or runs search results.',
    ),
    h('ul', { class: 'manufacturer-links' }, MANUFACTURER_SUPPORT.map((m) => h('li', {}, h('a', { href: m.url, target: '_blank', rel: 'noopener noreferrer' }, `${m.name} support`)))),
    h(
      'p',
      { class: 'desc' },
      'Scanning: Windows can scan with most scanners on its own; ',
      h('strong', {}, 'NAPS2'),
      ' (in the catalog) is a free, open-source scanning application. It does not replace a scanner driver the device may still need.',
    ),
    h(
      'div',
      { class: 'peripheral-search' },
      h('p', { class: 'desc' }, 'Find the official support page for a specific device (opens a DuckDuckGo search in a new tab; prefer the manufacturer’s own website and avoid third-party driver download sites):'),
      h('div', { class: 'manual-grid' }, maker, model, type, h('button', { type: 'button', class: 'btn', 'data-action': 'peripheral-search', onclick: go }, icon('search'), 'Search')),
      out,
    ),
  );
}
