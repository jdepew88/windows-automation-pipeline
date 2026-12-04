import type { ApplicationsSelection, PackageRef } from '../schema/applications';
import { NO_DEVICES } from '../schema/applications';
import { CATALOG, CONFLICT_GROUPS, catalogRef, entryKey, isManual, unavailableUnattended, type CatalogEntry } from './catalog';
import { installable, resolveSelection, type SelectionResult } from './selection';
import { recommendedApplicationRuntimeHours } from './index';

/**
 * Schema 14: "Install All" and "Clear All" for the application catalog (the Deployment Builder's
 * catalog and the Application Manager). Install All selects every ELIGIBLE package of the catalog
 * the interface shows, not a fixed number:
 *
 *   eligible  an automatic WinGet or Microsoft Store package (deduplicated by source and identifier)
 *   held      not selected, each with the reason:
 *     manual     no unattended installation (manual follow-up); listed, never "installed"
 *     unresolved no package identifier
 *     hardware   only for specific hardware (Dell, Lenovo, Samsung, Corsair, Intel XTU...): opt-in,
 *                never selected because the catalog has it
 *     conflict   mutually exclusive (real-time antivirus): at most one may be chosen, by hand;
 *                Microsoft Defender stays on otherwise. Install All therefore never selects a
 *                primary real-time antivirus at all (so never more than one)
 *     unavailable schema 16: not installable unattended at the moment (availability, with its reason)
 *     excluded   schema 16: the catalog's bulkExcluded reason (for example SUPERAntiSpyware)
 *
 * Every package stays individually deselectable afterwards; nothing here changes runtime limits.
 */
export type HeldReason = 'manual' | 'unresolved' | 'hardware' | 'conflict' | 'unavailable' | 'excluded';

export interface BulkCatalogPlan {
  eligible: { entry: CatalogEntry; ref: PackageRef; key: string }[];
  held: { entry: CatalogEntry; reason: HeldReason; detail: string }[];
}

export const HELD_LABEL: Record<HeldReason, string> = {
  manual: 'Manual installation (no unattended installer)',
  unresolved: 'No package identifier',
  hardware: 'Only for specific hardware (opt-in)',
  conflict: 'Conflicts with similar products (choose at most one)',
  unavailable: 'Not installable unattended at the moment',
  excluded: 'Not included in Install All',
};

export function bulkCatalogPlan(catalog: readonly CatalogEntry[] = CATALOG): BulkCatalogPlan {
  const eligible: BulkCatalogPlan['eligible'] = [];
  const held: BulkCatalogPlan['held'] = [];
  const seen = new Set<string>();
  for (const entry of catalog) {
    if (isManual(entry)) {
      held.push({ entry, reason: 'manual', detail: 'Listed for manual follow-up; the deployment never reports it as installed.' });
      continue;
    }
    const ref = catalogRef(entry);
    if (!ref) {
      held.push({ entry, reason: 'unresolved', detail: 'The catalog has no package identifier for it.' });
      continue;
    }
    if ((entry.hardware && entry.hardware.vendors.length > 0) || entry.kind === 'manufacturer') {
      held.push({ entry, reason: 'hardware', detail: `Needs: ${entry.hardware?.requirement ?? 'specific hardware'}. Tick it yourself when the computer has it.` });
      continue;
    }
    if (entry.conflictGroup) {
      held.push({ entry, reason: 'conflict', detail: `${CONFLICT_GROUPS[entry.conflictGroup]}: running two at once causes conflicts. Choose at most one by hand; otherwise Microsoft Defender protects the computer.` });
      continue;
    }
    const unavailable = unavailableUnattended(entry);
    if (unavailable) {
      held.push({ entry, reason: 'unavailable', detail: `${unavailable.reason} (checked ${unavailable.checkedAt})` });
      continue;
    }
    if (entry.bulkExcluded) {
      held.push({ entry, reason: 'excluded', detail: entry.bulkExcluded });
      continue;
    }
    const key = entryKey(entry);
    if (seen.has(key)) continue;
    seen.add(key);
    eligible.push({ entry, ref, key });
  }
  return { eligible, held };
}

/**
 * Selects every eligible package (one structural change: no per-package re-resolution). Removals of
 * eligible packages are undone; packages already selected (by a profile or by hand) stay as they are;
 * held packages are never added, and a held package already selected stays selected.
 */
export function selectAllEligible(sel: ApplicationsSelection, plan: BulkCatalogPlan = bulkCatalogPlan()): { added: number; alreadySelected: number } {
  const keys = new Set(plan.eligible.map((x) => x.key));
  sel.removed = sel.removed.filter((k) => !keys.has(k.toLowerCase()));
  const current = new Set(resolveSelection(sel).packages.map((p) => p.key));
  let added = 0;
  for (const x of plan.eligible) {
    if (current.has(x.key)) continue;
    sel.added.push(structuredClone(x.ref));
    added++;
  }
  return { added, alreadySelected: plan.eligible.length - added };
}

/** Deselects everything: no profile, no device recommendations, no individual additions or removals. Custom profiles are kept (not ticked). */
export function clearAllSelection(sel: ApplicationsSelection): void {
  sel.selectedProfiles = [];
  sel.devices = { ...NO_DEVICES };
  sel.added = [];
  sel.removed = [];
  delete sel.addedWith;
}

/** The bulk-installation summary shown above both catalogs and in Review Install. */
export interface BulkSummary {
  unique: number;
  catalogSize: number;
  eligible: number;
  mayNeedInteraction: string[];
  manual: string[];
  securitySoftware: string[];
  conflicts: string[];
  heldSelected: string[];
  reboots: number;
  signIn: number;
  runtimeHours: number;
  large: boolean;
}

const SECURITY_CATEGORY = 'security';

export function bulkSummary(sel: ApplicationsSelection, r: SelectionResult = resolveSelection(sel), plan: BulkCatalogPlan = bulkCatalogPlan()): BulkSummary {
  const auto = installable(r);
  const heldKeys = new Map(plan.held.filter((h) => h.reason === 'hardware').map((h) => [entryKey(h.entry), h.entry.displayName]));
  return {
    unique: auto.length,
    catalogSize: CATALOG.length,
    eligible: plan.eligible.length,
    mayNeedInteraction: auto.filter((p) => p.interaction !== 'silent').map((p) => p.displayName),
    manual: r.packages.filter((p) => p.resolution === 'manual').map((p) => p.displayName),
    securitySoftware: auto.filter((p) => p.catalog?.category === SECURITY_CATEGORY && (p.catalog.conflictGroup || /antivirus|malware|spyware/i.test(`${p.catalog.displayName} ${p.catalog.description}`))).map((p) => p.displayName),
    conflicts: r.groupConflicts.map((g) => g.message),
    heldSelected: auto.filter((p) => heldKeys.has(p.key)).map((p) => p.displayName),
    reboots: auto.filter((p) => p.catalog?.reboot === 'mayRequire').length,
    signIn: auto.filter((p) => p.accountSignIn).length,
    runtimeHours: recommendedApplicationRuntimeHours(auto.length),
    large: auto.length >= 50,
  };
}
