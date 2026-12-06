import { describe, expect, it } from 'vitest';
import { catalogRemovals, installable, resolveSelection } from '../../src/engine/applications/selection';
import { CATALOG, CATALOG_EXCLUDED, catalogEntryById, catalogRef, unavailableUnattended } from '../../src/engine/applications/catalog';
import { ESSENTIAL_ORDER, TIER_LABELS, installTier, installsLast } from '../../src/engine/applications/priority';
import { bulkCatalogPlan, selectAllEligible } from '../../src/engine/applications/bulk';
import { applicationsConfig, planPreview } from '../../src/engine/applications';
import { builtinProfiles } from '../../src/engine/applications/builtin';
import type { ApplicationsSelection, PackageRef } from '../../src/engine/schema/applications';
import { profile } from './helpers';
import { generate } from '../../src/engine/pipeline';
import { OPTIONAL_FEATURES, featureChanges } from '../../src/features/windows-features';
import { exportProfile, importProfile, ownerDefaults } from '../../src/engine/profiles';

describe('.NET Framework 3.5 is a Windows feature now', () => {
  it('NetFx3 is an optional feature, unchanged by default and for migrated profiles; turning it on changes NetFx3 only', () => {
    expect(OPTIONAL_FEATURES.netFx3).toMatchObject({ featureName: 'NetFx3', actions: ['enable', 'disable'] });
    expect(ownerDefaults().system.optionalFeatures.netFx3).toBe('unchanged');
    expect(featureChanges(profile((p) => (p.system.optionalFeatures.netFx3 = 'enable')))).toContainEqual(expect.objectContaining({ featureName: 'NetFx3', action: 'enable', group: 'optional' }));
    expect(featureChanges(profile()).some((c) => c.featureName === 'NetFx3')).toBe(false);
    const old = JSON.parse(exportProfile(ownerDefaults())) as { schemaVersion: number; system: { optionalFeatures: Record<string, string> } };
    old.schemaVersion = 15;
    delete old.system.optionalFeatures.netFx3;
    const r = importProfile(JSON.stringify(old));
    expect(r.errors).toEqual([]);
    expect(r.profile!.system.optionalFeatures.netFx3).toBe('unchanged');
  });
});

/**
 * Post-deployment 5 (schema 16, contracts §6): owner removals with an import notice and no
 * substitution, PowerISO held back (hash mismatch), SUPERAntiSpyware out of Install All, and the
 * installation tiers (Everyday Essentials first, heavy software late, security software last).
 */

const base = (mutate: (s: ApplicationsSelection) => void = () => {}): ApplicationsSelection => {
  const s = structuredClone(profile().applications.selection);
  s.selectedProfiles = [];
  s.added = [];
  s.removed = [];
  mutate(s);
  return s;
};
const ref = (source: string, id: string, displayName = ''): PackageRef => ({ source, packageIdentifier: id, displayName, version: '', scope: '' });
const add = (...ids: string[]) => base((s) => s.added.push(...ids.map((id) => catalogRef(catalogEntryById(id)!)!)));

const REMOVED = {
  'PlayStation.PSPlus': 'PlayStation Plus',
  'Codeium.Windsurf': 'Windsurf',
  'BlenderFoundation.Blender': 'Blender',
  'Amazon.Kindle': 'Amazon Kindle',
  'Glarysoft.GlaryUtilities': 'Glary Utilities',
  'Nvidia.GeForceNow': 'GeForce NOW',
  'NZXT.CAM': 'NZXT CAM',
  'Logitech.GHUB': 'Logitech G HUB',
  'AOMEI.Backupper.Standard': 'AOMEI Backupper Standard',
  'Termius.Termius': 'Termius',
};

describe('post-deployment 5 removals', () => {
  it('the owner removals and Termius are excluded entries with an honest reason, never catalog entries', () => {
    for (const [id, name] of Object.entries(REMOVED)) {
      const x = CATALOG_EXCLUDED.find((e) => e.packageIdentifier === id);
      expect(x, id).toMatchObject({ name, removed: { date: '2026-12-03' } });
      expect(CATALOG.some((e) => e.packageIdentifier === id), id).toBe(false);
      // Honest: the WinGet package still exists (it did not vanish); the reason names the reported failure.
      if (id !== 'Termius.Termius') expect(x!.reason, id).toMatch(/^Owner decision .*reported failure "(HTTP 40[34]|installer hash mismatch|installer failed)".*still exists/);
    }
    expect(CATALOG_EXCLUDED.find((e) => e.removed?.formerId === 'termius')!.reason).toMatch(/no verified, straightforward fix.*hash matches/);
    expect(CATALOG.length).toBe(287);
  });

  it('an older profile that selects them imports with a "no longer in the WDB catalog" notice; nothing installs or replaces them', () => {
    const r = resolveSelection(base((s) => s.added.push(...Object.keys(REMOVED).map((id) => ref('winget', id)), ref('winget', 'Git.Git', 'Git'))));
    expect(installable(r).map((p) => p.key)).toEqual(['winget:git.git']);
    for (const id of Object.keys(REMOVED)) {
      const p = r.packages.find((x) => x.ref.packageIdentifier === id)!;
      expect(p.resolution, id).toBe('unresolved');
      expect(p.reason, id).toMatch(/is no longer in the WDB catalog: it was removed from the automated catalog on 2026-12-03\..*Nothing replaces it automatically\.$/);
      expect(r.notices.some((n) => n.key === p.key && n.kind === 'warning'), id).toBe(true);
    }
    const sum = catalogRemovals(r);
    expect(sum.names).toHaveLength(10);
    expect(sum.message).toMatch(/^No longer in the WDB catalog: Amazon Kindle, AOMEI Backupper Standard, Blender, .*They are kept in the saved selection for reference, never installed, and nothing replaces them\.$/);
    expect(catalogRemovals(resolveSelection(base())).message).toBe('');
  });

  it('a profile that still selects them generates with warnings (never errors), and the engine reports them as Skipped', () => {
    const p = profile((x) => x.applications.selection.added.push(ref('winget', 'Logitech.GHUB'), ref('catalog', 'dotnet-framework-35')));
    const r = generate(p);
    expect(r.ok).toBe(true);
    expect(r.issues.filter((i) => i.severity === 'error')).toEqual([]);
    const cfg = applicationsConfig(p);
    expect(cfg.packages.some((x) => x.packageIdentifier === 'Logitech.GHUB')).toBe(false);
    expect(cfg.unresolved.filter((x) => ['Logitech.GHUB', 'dotnet-framework-35'].includes(x.packageIdentifier)).every((x) => x.removed === true)).toBe(true);
    expect(CATALOG_EXCLUDED.find((x) => x.removed?.formerId === 'dotnet-framework-35')!.reason).toMatch(/Windows optional feature NetFx3/);
  });

  it('frozen profile revisions keep naming them (resolved as removed); no current profile recommends them', () => {
    const removedIds = new Set(CATALOG_EXCLUDED.flatMap((x) => (x.removed ? [x.removed.formerId] : [])));
    for (const rev of [2, 3] as const) {
      const r = resolveSelection(base((s) => {
        s.profileRevision = rev;
        s.selectedProfiles = ['gaming', 'creator', 'developer', 'everyday', 'network-engineer', 'workstation'];
      }));
      expect(r.recommended.filter((x) => x.excludedFromCatalog?.removed).map((x) => x.displayName), `revision ${rev}`).toEqual([]);
    }
    for (const p of builtinProfiles(3)) for (const x of [...p.packages, ...(p.optional ?? [])]) expect(removedIds.has(x.packageIdentifier), `${p.id}: ${x.packageIdentifier}`).toBe(false);
  });
});

describe('availability and Install All', () => {
  it('PowerISO is visible but not installable unattended: hash-mismatch evidence, skipped by Install All and by the deployment', () => {
    const e = catalogEntryById('poweriso')!;
    expect(unavailableUnattended(e)).toMatchObject({ status: 'unavailableUnattended', checkedAt: '2026-12-03' });
    expect(e.availability!.reason).toMatch(/hash mismatch.*9\.5.*9\.4\.0\.0/);
    const plan = bulkCatalogPlan();
    expect(plan.eligible.some((x) => x.entry.id === 'poweriso')).toBe(false);
    expect(plan.held.find((x) => x.entry.id === 'poweriso')).toMatchObject({ reason: 'unavailable' });
    const r = resolveSelection(add('poweriso', 'git'));
    const p = r.packages.find((x) => x.catalog?.id === 'poweriso')!;
    expect(p).toMatchObject({ resolution: 'unresolved', unavailable: { checkedAt: '2026-12-03' } });
    expect(p.reason).toMatch(/not installed unattended at the moment: .*The hash check is never bypassed\.$/);
    expect(installable(r).map((x) => x.catalog?.id)).toEqual(['git']);
    const prof = profile((x) => (x.applications.selection = add('poweriso', 'git')));
    expect(generate(prof).issues.filter((i) => i.severity === 'error')).toEqual([]);
    const cfg = applicationsConfig(prof);
    expect(cfg.unresolved.find((x) => x.packageIdentifier === 'PowerSoftware.PowerISO')).toMatchObject({ removed: true });
    expect(planPreview(prof)).toMatch(/Not installed \(not installable unattended at the moment; reported as Skipped\):\n {2}- PowerISO/);
    expect(JSON.stringify(cfg)).not.toMatch(/ignore-security-hash/);
  });

  it('SUPERAntiSpyware is never selected by Install All (code 52 drivers), and warns when ticked by hand', () => {
    const plan = bulkCatalogPlan();
    expect(plan.held.find((x) => x.entry.id === 'superantispyware')).toMatchObject({ reason: 'excluded', detail: expect.stringMatching(/signature verification \(code 52\)/) });
    const r = resolveSelection(add('superantispyware'));
    expect(r.notices.some((n) => /code 52/.test(n.message))).toBe(true);
  });

  it('Install All never selects a primary real-time antivirus (so never more than one), nor held entries', () => {
    const s = base();
    selectAllEligible(s);
    const r = resolveSelection(s);
    expect(r.packages.filter((p) => p.catalog?.conflictGroup === 'realtime-antivirus')).toEqual([]);
    expect(r.groupConflicts).toEqual([]);
    const held = new Set(bulkCatalogPlan().held.map((h) => h.entry.id));
    for (const id of ['poweriso', 'superantispyware', 'avast', 'avg', 'avira']) expect(held.has(id), id).toBe(true);
    for (const p of r.packages) expect(held.has(p.catalog?.id ?? ''), p.displayName).toBe(false);
    const plan = bulkCatalogPlan();
    expect([plan.eligible.length, CATALOG.length]).toEqual([260, 287]); // schema 18: Malwarebytes and MSI Afterburner held too; 2026-12-05: + Free Download Manager, Zoho Mail, then + UrBackup Client, Veeam Agent (Clonezilla Live is manual), then + MakeMKV, DVDStyler, Shutter Encoder, CUETools
  });
});

describe('engine 1.11.0 configuration', () => {
  it('carries the ready marker, the restart owner and request folder, and each package tier and icon id', () => {
    const p = profile((x) => (x.applications.selection = add('steam', 'chrome', 'vcredist-x64')));
    const c = applicationsConfig(p);
    expect(c.engineVersion).toBe('1.12.0');
    expect(c.coordination.windowsUpdate.readyMarker).toBe('C:\\ProgramData\\WindowsDeploymentBuilder\\state\\windows-update.ready.json');
    expect(c.restartOwner).toBe('orchestrator');
    expect(c).not.toHaveProperty('restartRequestsDir'); // derived from the data folder by the engine
    expect(c.packages.map((x) => [x.iconId, x.tier])).toEqual([['vcredist-x64', 0], ['chrome', 1], ['steam', 5]]);
    const sec = applicationsConfig(profile((x) => (x.applications.selection = add('avira'))), undefined, 'security');
    expect(sec.packages.map((x) => x.tier)).toEqual(['security']);
    expect(sec.restartOwner).toBe('orchestrator');
    expect(planPreview(p)).toMatch(/tier 1: Everyday Essentials/);
  });
});

describe('installation tiers (contracts §6)', () => {
  it('every entry has a tier 0-6 or the security stage; the categories map as specified', () => {
    for (const e of CATALOG) expect([0, 1, 2, 3, 4, 5, 6, 'security'], e.id).toContain(installTier(e));
    const t = (id: string) => installTier(catalogEntryById(id));
    expect(ESSENTIAL_ORDER.map(t)).toEqual([1, 1, 1, 1, 1, 1]);
    // After deployment 6: Bitwarden is optional, not an Essential, and its web installer downloads the app during installation (tier 6).
    expect(ESSENTIAL_ORDER).not.toContain('bitwarden');
    expect([t('bitwarden'), t('ea-app')]).toEqual([6, 6]);
    expect([t('vcredist-x64'), t('dotnet-desktop-8')]).toEqual([0, 0]);
    expect([t('thunderbird'), t('libreoffice')]).toEqual([2, 2]);
    expect([t('git'), t('vscode'), t('putty')]).toEqual([3, 3, 3]);
    expect([t('vlc'), t('audacity'), t('handbrake'), t('gimp'), t('krita'), t('obs-studio')]).toEqual([4, 4, 4, 4, 4, 4]);
    expect([t('steam'), t('epic')]).toEqual([5, 5]);
    expect([t('autodesk-access'), t('adobe-creative-cloud'), t('acrobat-reader'), t('visual-studio-community'), t('corsair-icue')]).toEqual([6, 6, 6, 6, 6]);
    expect([t('avira'), t('malwarebytes')]).toEqual(['security', 'security']);
    expect(installsLast(catalogEntryById('bitwarden'))).toBe(false);
    expect(Object.keys(TIER_LABELS)).toEqual(['0', '1', '2', '3', '4', '5', '6', 'security']);
  });

  it('Everyday Essentials install first in their fixed order (only when selected), then the tagged ones; gaming later; heavy last', () => {
    const r = resolveSelection(add('steam', 'adobe-creative-cloud', 'bitwarden', 'firefox', 'everything', 'chrome', 'vlc', 'libreoffice', 'git', 'notepadpp', 'vcredist-x64', '7zip'));
    const order = installable(r).map((p) => p.catalog!.id);
    expect(order).toEqual(['vcredist-x64', 'chrome', '7zip', 'notepadpp', 'everything', 'firefox', 'libreoffice', 'git', 'vlc', 'steam', 'adobe-creative-cloud', 'bitwarden']);
    expect(order).not.toContain('sumatrapdf'); // only selected apps install
    expect(installable(r).map((p) => p.tier)).toEqual([0, 1, 1, 1, 1, 1, 2, 3, 4, 5, 6, 6]);
  });

  it('dependencies stay first whatever their tier; security software goes to its own stage', () => {
    const r = resolveSelection(add('docker-desktop', 'chrome', 'malwarebytes'));
    const order = installable(r).map((p) => p.catalog!.id);
    expect(order.indexOf('wsl')).toBeLessThan(order.indexOf('docker-desktop'));
    expect(order.at(-1)).toBe('malwarebytes');
    const p = profile((x) => (x.applications.selection = add('docker-desktop', 'chrome', 'malwarebytes')));
    expect(applicationsConfig(p).packages.map((x) => x.packageIdentifier)).not.toContain('Malwarebytes.Malwarebytes');
  });
});

describe('security products (Agent 3 research, 2026-12-03)', () => {
  it('Bitdefender Antivirus Free is a manual entry in the antivirus group, never a package, never the Store Total Security trial', () => {
    const e = catalogEntryById('bitdefender-free')!;
    expect(e).toMatchObject({ packageIdentifier: null, source: 'none', method: 'manual', interaction: 'required', conflictGroup: 'realtime-antivirus', securityCenterName: 'Bitdefender', manual: { url: 'https://www.bitdefender.com/en-us/consumer/free-antivirus' } });
    expect(e.manual!.instructions).toMatch(/^After the deployment has finished and its report looks right: download Bitdefender Antivirus Free from the official page .*own Bitdefender account\. Microsoft Defender protects the computer until then\.$/);
    expect(CATALOG.some((x) => x.packageIdentifier === 'XP9K931FWBP5V5')).toBe(false);
    expect(bulkCatalogPlan().held.find((x) => x.entry.id === 'bitdefender-free')).toMatchObject({ reason: 'manual' });
    const r = resolveSelection(add('bitdefender-free'));
    expect(installable(r)).toEqual([]);
    // Two real-time products selected by hand are a conflict, also when one of them is manual.
    expect(resolveSelection(add('bitdefender-free', 'avira')).groupConflicts).toHaveLength(1);
  });

  it('no ESET (paid / trial); Avira, Avast, AVG, Malwarebytes and SUPERAntiSpyware carry the researched warnings and Security Center names', () => {
    expect(CATALOG.some((x) => /eset/i.test(`${x.displayName} ${x.packageIdentifier ?? ''}`))).toBe(false);
    expect(catalogEntryById('avira')!.selectionWarning).toMatch(/quarantined Windows Deployment Builder components.*never adds antivirus exclusions/);
    expect(catalogEntryById('avira')!.bulkExcluded).toMatch(/quarantined/);
    expect(catalogEntryById('superantispyware')!.selectionWarning).toMatch(/never turns off driver signature enforcement/);
    expect(['avira', 'avast', 'avg', 'malwarebytes'].map((id) => catalogEntryById(id)!.securityCenterName)).toEqual(['Avira', 'Avast', 'AVG', 'Malwarebytes']);
    expect(['avira', 'avast', 'avg', 'malwarebytes', 'superantispyware'].every((id) => catalogEntryById(id)!.availability?.status === 'available')).toBe(true);
  });
});