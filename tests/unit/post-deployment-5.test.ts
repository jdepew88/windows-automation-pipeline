import { describe, expect, it } from 'vitest';
import { exportProfile, importProfile, ownerDefaults } from '../../src/engine/profiles';
import { migrate } from '../../src/engine/profiles/migrations';
import { SCHEMA_VERSION, type Profile } from '../../src/engine/schema/profile';
import { buildManifest } from '../../src/engine/deployment';
import { officeConfig } from '../../src/engine/office';
import { orchestrationContract } from '../../src/engine/orchestration';
import { catalogEntryById, catalogRef } from '../../src/engine/applications/catalog';
import { reviewSummary, driverPolicyText } from '../../src/engine/quick';
import { errorsOf } from './helpers';
import { generate } from '../../src/engine/pipeline';

/** Schema 16 (post-deployment 5): the lead's contracts in the generated configuration. */

// eslint-disable-next-line @typescript-eslint/no-explicit-any
type Loose = Record<string, any>;
const named = (fn: (p: Profile) => void = () => {}) => {
  const p = ownerDefaults();
  p.accounts.personName = 'Joe';
  fn(p);
  return p;
};

describe('schema 16 owner defaults and migration', () => {
  it('new profiles: lifecycle until finalization, resolveMissing drivers, concurrent applications, fixed 125 %', () => {
    const p = ownerDefaults();
    expect(SCHEMA_VERSION).toBeGreaterThanOrEqual(16);
    expect(p.windowsUpdate).toMatchObject({ drivers: 'resolveMissing', lifecycle: 'untilFinalization', recheckIntervalHours: 3, microsoftUpdate: false, featureUpdates: 'skip', previewUpdates: true });
    expect(p.applications.coordination).toBe('concurrent');
    expect(p.display).toMatchObject({ optimizeScaling: true, rule: 'fixed', fixedPercent: 125 });
  });

  it('a schema 15 profile keeps its behaviour: single run, its driver choice, applications after Windows Update', () => {
    const raw = JSON.parse(exportProfile(named())) as Loose;
    raw.schemaVersion = 15;
    delete raw.windowsUpdate.lifecycle;
    delete raw.windowsUpdate.recheckIntervalHours;
    raw.windowsUpdate.drivers = 'exclude';
    raw.applications.coordination = 'updatesFirst';
    const m = migrate(raw);
    expect(m.ok).toBe(true);
    if (!m.ok) return;
    expect((m.value.windowsUpdate as Loose)).toMatchObject({ lifecycle: 'singleRun', recheckIntervalHours: 3, drivers: 'exclude' });
    expect((m.value.applications as Loose).coordination).toBe('updatesFirst');
    expect(m.notes.join(' ')).toMatch(/left unchanged for this profile/);
    const back = importProfile(JSON.stringify(raw));
    expect(back.errors).toEqual([]);
    expect(generate(back.profile!).ok).toBe(true);
  });
});

describe('the orchestration contract in the package', () => {
  it('manifest: lifecycle block and the orchestrator as restart owner; Office and applications wait for the ready marker', () => {
    const p = named();
    const m = buildManifest(p).manifest as Loose;
    expect(m.updateLifecycle).toEqual({ lifecycle: 'untilFinalization', recheckIntervalHours: 3, readyMarker: 'state\\windows-update.ready.json', finalizeSignal: 'state\\finalize-requested.json', restartRequests: 'state\\restart-requests', applications: 'concurrent' });
    expect(m.failureHandling.orchestrator).toMatchObject({ restartOwner: 'orchestrator', coordinatedRestarts: 3, requestedRestarts: 15 });
    expect(m.failureHandling.windowsUpdate.drivers).toBe('resolveMissing');
    const o = officeConfig(named((q) => (q.office.product = 'ltsc2024ProPlus'))) as Loose;
    expect(o.waitFor.windowsUpdate.marker).toBe('state\\windows-update.ready.json');
    const single = officeConfig(named((q) => { q.office.product = 'ltsc2024ProPlus'; q.windowsUpdate.lifecycle = 'singleRun'; })) as Loose;
    expect(single.waitFor.windowsUpdate.marker).toBe('state\\windows-update.done');
    expect(orchestrationContract(p).stages.find((s) => s.id === 'applications')!.waitsFor[0]).toBe('windowsUpdate:ready');
  });

  it('single-run packages keep the engines restarting themselves (no restartOwner)', () => {
    const m = buildManifest(named((q) => (q.windowsUpdate.lifecycle = 'singleRun'))).manifest as Loose;
    expect(m.failureHandling.orchestrator.restartOwner).toBeUndefined();
    expect(m.updateLifecycle.lifecycle).toBe('singleRun');
  });

  it('validation: applications after Windows Update cannot wait for a stage kept open until finalization', () => {
    expect(errorsOf(named((q) => (q.applications.coordination = 'updatesFirst'))).map((e) => e.path)).toContain('applications.coordination');
    expect(generate(named((q) => { q.applications.coordination = 'updatesFirst'; q.windowsUpdate.lifecycle = 'singleRun'; })).ok).toBe(true);
  });
});

describe('catalog changes as the user sees them', () => {
  it('an imported profile naming a removed application gets a notice; nothing replaces it', () => {
    const raw = JSON.parse(exportProfile(named())) as Loose;
    raw.applications.selection.added.push({ packageIdentifier: 'psplus', source: 'catalog', displayName: 'PlayStation Plus', version: '', scope: '' });
    const r = importProfile(JSON.stringify(raw));
    expect(r.errors).toEqual([]);
    expect(r.warnings.join(' ')).toMatch(/No longer in the WDB catalog: PlayStation Plus/);
  });

  it('Bitdefender Antivirus Free is a manual follow-up: named in the manifest, never queued for the security stage', () => {
    const e = catalogEntryById('bitdefender-free')!;
    expect(e).toMatchObject({ conflictGroup: 'realtime-antivirus' });
    const p = named((q) => q.applications.selection.added.push(catalogRef(e)!));
    const m = buildManifest(p).manifest as Loose;
    expect(m.securityManual).toEqual([e.displayName]);
    expect(m.stages.some((s: Loose) => s.id === 'security')).toBe(false);
    expect(reviewSummary(p).applications.manual).toContain(e.displayName);
  });

  it('review: the driver policy in words for each choice', () => {
    expect(driverPolicyText(named())).toMatch(/^Resolve missing and necessary drivers/);
    expect(driverPolicyText(named((q) => (q.windowsUpdate.drivers = 'include')))).toMatch(/not necessarily better than a working driver/);
    expect(driverPolicyText(named((q) => (q.windowsUpdate.drivers = 'exclude')))).toMatch(/^Windows native behaviour only/);
    expect(reviewSummary(named()).updates.lifecycle).toMatch(/every 3 h/);
  });
});
