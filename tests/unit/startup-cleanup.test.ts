import { describe, expect, it } from 'vitest';
import { exportProfile, importProfile, ownerDefaults } from '../../src/engine/profiles';
import { migrate } from '../../src/engine/profiles/migrations';
import { SCHEMA_VERSION, type Profile } from '../../src/engine/schema/profile';
import { buildManifest, packageFiles } from '../../src/engine/deployment';
import { reviewSummary } from '../../src/engine/quick';
import { startupConfig, startupExceptions } from '../../src/engine/startup';
import { SETTINGS_BY_PATH } from '../../src/features';
import { FIELD_GROUPS } from '../../src/ui/layout';
import { errorsOf } from './helpers';

/** Schema 18: Startup Application Cleanup (the lead's side: profile, configuration, package, review). */

// eslint-disable-next-line @typescript-eslint/no-explicit-any
type Loose = Record<string, any>;
const named = (fn: (p: Profile) => void = () => {}) => {
  const p = ownerDefaults();
  p.accounts.personName = 'Joe';
  fn(p);
  return p;
};

describe('schema 18 profile', () => {
  it('owner default: on, no exceptions; applications get 8 h of active runtime (about 80 applications)', () => {
    const p = ownerDefaults();
    expect(SCHEMA_VERSION).toBeGreaterThanOrEqual(18);
    expect(p.startupCleanup).toEqual({ enabled: true, exceptions: '' });
    expect(p.applications.maxRuntimeHours).toBe(8);
  });

  it('a schema 17 profile keeps generating what it did before: off, nothing shipped', () => {
    const raw = JSON.parse(exportProfile(named())) as Loose;
    raw.schemaVersion = 17;
    delete raw.startupCleanup;
    const m = migrate(raw);
    expect(m.ok).toBe(true);
    if (!m.ok) return;
    expect(m.value.startupCleanup).toEqual({ enabled: false, exceptions: '' });
    const back = importProfile(JSON.stringify(raw));
    expect(back.errors).toEqual([]);
    expect(packageFiles(back.profile!).some((f) => f.path.startsWith('scripts/startup/'))).toBe(false);
    expect(buildManifest(back.profile!).manifest).not.toHaveProperty('startupCleanup');
  });

  it('settings: on the Start menu page in their own card; the switch in Basic, exceptions in Advanced', () => {
    expect(SETTINGS_BY_PATH.get('startupCleanup.enabled')).toMatchObject({ section: 'start', advanced: false });
    expect(SETTINGS_BY_PATH.get('startupCleanup.exceptions')).toMatchObject({ section: 'start', advanced: true });
    expect((FIELD_GROUPS.start ?? []).find((c) => c.title === 'Startup applications')!.paths).toEqual(['startupCleanup.enabled', 'startupCleanup.exceptions']);
    expect(errorsOf(named((q) => (q.startupCleanup.exceptions = 'OneDrive|<x>')))).toContainEqual(expect.objectContaining({ path: 'startupCleanup.exceptions' }));
  });
});

describe('configuration and package', () => {
  it('exceptions are split and de-duplicated; ordinary entries are disabled; the catalog identities travel along', () => {
    const p = named((q) => (q.startupCleanup.exceptions = 'OneDrive, KeePassXC\nonedrive;OneDrive'));
    expect(startupExceptions(p)).toEqual(['OneDrive', 'KeePassXC', 'onedrive']);
    const c = startupConfig(p);
    expect(c).toMatchObject({ schemaVersion: 1, enabled: true, disableOrdinary: true });
    expect(c.catalog.find((e) => e.id === 'discord')).toMatchObject({ packageIdentifier: 'Discord.Discord' });
    expect(c.catalog.find((e) => e.id === 'avast')).toMatchObject({ conflictGroup: 'realtime-antivirus' });
  });

  it('owner default ships the engine, rules, configuration and launcher, embedded; the manifest names the stage', () => {
    const p = named();
    const files = packageFiles(p).filter((f) => f.path.startsWith('scripts/startup/'));
    expect(files.map((f) => f.path).sort()).toEqual(['scripts/startup/Invoke-StartupCleanup.ps1', 'scripts/startup/Startup-Apps-Cleanup.cmd', 'scripts/startup/startup-config.json', 'scripts/startup/startup-rules.json']);
    expect(files.every((f) => f.embedded)).toBe(true);
    const m = buildManifest(p).manifest as Loose;
    expect(m.startupCleanup).toMatchObject({ enabled: true, shortcut: 'WDB Startup Apps Cleanup', backupRoot: 'C:\\ProgramData\\WindowsDeploymentBuilder\\Startup\\Backups' });
    expect(m.startupCleanup.runsAt).toMatch(/after the Start Menu Organizer; before the primary report and third-party security software; automatic/);
    expect(packageFiles(named((q) => (q.startupCleanup.enabled = false))).some((f) => f.path.startsWith('scripts/startup/'))).toBe(false);
  });

  it('review: what stops, what stays, how to re-enable', () => {
    expect(reviewSummary(named()).personalization.startupCleanup).toMatch(/^On: ordinary applications no longer start with Windows .*Windows Security, the active antivirus, required hardware helpers and accessibility stay\. Re-enable any app in Settings › Apps › Startup$/);
    expect(reviewSummary(named((q) => (q.startupCleanup.exceptions = 'OneDrive'))).personalization.startupCleanup).toMatch(/kept on request: OneDrive/);
    expect(reviewSummary(named((q) => (q.startupCleanup.enabled = false))).personalization.startupCleanup).toMatch(/^Off/);
  });
});
