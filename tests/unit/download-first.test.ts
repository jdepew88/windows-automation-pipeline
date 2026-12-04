import { describe, expect, it } from 'vitest';
import { generate } from '../../src/engine/pipeline';
import { APP_ENGINE_VERSION, APP_LIMITS, DOWNLOAD_LIMITS, applicationsConfig, planPreview, recommendedApplicationRuntimeHours } from '../../src/engine/applications';
import { ApplicationsResultSchema, DEADLINE_STATES, OPERATION_OUTCOMES, PACKAGE_STATUSES, RESULTS_JSON_SCHEMA, TERMINAL_STATUSES } from '../../src/engine/applications/results';
import { DOWNLOAD_FIRST_DEFAULTS } from '../../src/engine/schema/applications';
import { importProfile } from '../../src/engine/profiles';
import { SCHEMA_VERSION } from '../../src/engine/schema/profile';
import { reviewSummary } from '../../src/engine/quick';
import { APP_VERIFICATION_STATES } from '../../src/engine/health/contract';
import engineSource from '../../src/engine/applications/scripts/ApplicationEngine.ps1?raw';
import { profile } from './helpers';

/** Application engine 1.8.0: download-first installation and active-work runtime accounting. */
describe('engine 1.8.0: runtime recommendation', () => {
  it('recommends 2.5 min per package plus 1 h, rounded up, between 2 and 48 h', () => {
    expect(APP_ENGINE_VERSION).toBe('1.11.0');
    expect(APP_LIMITS.maxRuntimeHours).toEqual([1, 48]);
    expect(recommendedApplicationRuntimeHours(0)).toBe(2);
    expect(recommendedApplicationRuntimeHours(20)).toBe(2);
    expect(recommendedApplicationRuntimeHours(72)).toBe(4);
    expect(recommendedApplicationRuntimeHours(73)).toBe(5);
    // The deployment that hit the old 4 h wall-clock limit selected 133 applications.
    expect(recommendedApplicationRuntimeHours(133)).toBe(7);
    expect(recommendedApplicationRuntimeHours(5000)).toBe(48);
  });

  it('validation warns when the limit is below the recommendation, and accepts up to 48 h', () => {
    const many = (n: number) =>
      profile((p) => {
        p.applications.maxRuntimeHours = 4; // below the recommendation for 150 packages
        p.applications.selection.added = Array.from({ length: n }, (_, i) => ({ packageIdentifier: `Vendor.App${i}`, source: 'winget', displayName: `App ${i}`, version: '', scope: '' }) as never);
      });
    const low = generate(many(150));
    expect(low.issues.filter((i) => i.path === 'applications.maxRuntimeHours' && i.severity === 'warning').map((i) => i.message).join(' ')).toMatch(/recommended.*not attempted/);
    const ok = generate(profile((p) => (p.applications.maxRuntimeHours = 48)));
    expect(ok.issues.filter((i) => i.path === 'applications.maxRuntimeHours')).toEqual([]);
  });

  it('the review summary and the plan preview state the budget and the recommendation', () => {
    const p = profile();
    const s = reviewSummary(p);
    expect(s.applications.runtime.text).toMatch(/h of active installation time \(recommended for \d+ apps: \d+ h\)/);
    const plan = planPreview(p);
    expect(plan).toMatch(/Runtime: {7}8 h of active work .* Recommended for \d+ package\(s\): \d+ h\./); // schema 18 owner default
    expect(plan).toMatch(/Downloads: {5}download-first: up to 3 WinGet download\(s\) at once.*handed to "winget install"/);
  });
});

describe('engine 1.8.0: download-first settings', () => {
  it('new profiles and the generated configuration carry the defaults', () => {
    expect(profile().applications.downloadFirst).toEqual(DOWNLOAD_FIRST_DEFAULTS);
    const c = applicationsConfig(profile());
    expect(c.engineVersion).toBe('1.11.0');
    expect(c.downloadFirst).toEqual({ enabled: true, prefetchDuringUpdates: true, installFromCache: true, concurrentDownloads: 3, maxCacheGB: 20, reserveFreeGB: 15, downloadTimeoutMinutes: 30 });
    expect(applicationsConfig(profile((p) => (p.applications.downloadFirst.enabled = false))).downloadFirst.enabled).toBe(false);
  });

  it('a schema 13 profile saved before download-first imports unchanged and gets the defaults (no schema bump)', () => {
    const p = profile() as unknown as { applications: Record<string, unknown> };
    delete p.applications.downloadFirst;
    const r = importProfile(JSON.stringify(p));
    expect(r.errors).toEqual([]);
    expect(r.profile?.applications.downloadFirst).toEqual(DOWNLOAD_FIRST_DEFAULTS);
    expect(r.profile?.schemaVersion).toBe(SCHEMA_VERSION);
  });

  it.each([
    ['concurrentDownloads', 7],
    ['concurrentDownloads', 0],
    ['maxCacheGB', 0],
    ['reserveFreeGB', 1],
    ['downloadTimeoutMinutes', 181],
  ] as const)('rejects downloadFirst.%s = %d', (key, value) => {
    const r = generate(profile((p) => (p.applications.downloadFirst[key] = value)));
    expect(r.ok).toBe(false);
    expect(r.issues.filter((i) => i.severity === 'error').map((i) => i.path)).toEqual([`applications.downloadFirst.${key}`]);
    expect(DOWNLOAD_LIMITS[key]).toBeDefined();
  });

  it('the engine clamps to the same ranges', () => {
    for (const [k, [min, max]] of Object.entries(DOWNLOAD_LIMITS)) expect(engineSource).toContain(`'${k}' ${(DOWNLOAD_FIRST_DEFAULTS as unknown as Record<string, number>)[k]} ${min} ${max}`);
    expect(engineSource).toMatch(/\[Math\]::Min\(48\.0, \[Math\]::Max\(1\.0, \[double\] \$Config\.maxRuntimeHours\)\)/);
  });
});

describe('engine 1.8.0: safety of the download pipeline (static)', () => {
  it('never bypasses the hash check and checks the cached file again before use', () => {
    expect(engineSource).not.toMatch(/--ignore-security-hash|--skip-hash|--force\b/);
    expect(engineSource).toMatch(/function Test-WdaCachedInstaller[\s\S]{0,400}Get-WdaFileHash/);
    expect(engineSource).toMatch(/if \(\$hash -ne \$man\.Sha256\)/);
  });

  it('the engine never runs an installer itself: winget install reuses the verified download from the WinGet download folder', () => {
    expect(engineSource).not.toMatch(/function Invoke-WdaLocalInstaller|function Get-WdaLocalInstallPlan|function ConvertFrom-WdaInstallerResult/);
    expect(engineSource).toMatch(/Join-Path \(Get-WdaWinGetTempRoot\) "\$PackageIdentifier\.\$Version"/);
    expect(engineSource).toMatch(/Join-Path \$dir \(\[string\] \$Download\.sha256\)\.ToLowerInvariant\(\)/);
    expect(engineSource).toMatch(/\$r = Install-WdaPackage \$p/);
  });

  it('Microsoft Store packages are never downloaded ahead', () => {
    expect(engineSource).toMatch(/if \(\$P\.source -eq 'msstore'\) \{ return 'Microsoft Store packages install online/);
  });

  it('cache removal stays inside the cache and never follows links', () => {
    const fn = engineSource.slice(engineSource.indexOf('function Remove-WdaCacheFolder'), engineSource.indexOf('function Initialize-WdaDownloadCache'));
    expect(fn).toMatch(/ReparsePoint\) \{ return \}/);
    expect(fn).toMatch(/StartsWith\(\$base, \[StringComparison\]::OrdinalIgnoreCase\)/);
  });
});

describe('engine 1.8.0: result contract', () => {
  const pkg = {
    key: 'winget:git.git', name: 'Git', packageIdentifier: 'Git.Git', source: 'winget', status: 'NotAttempted', attempts: 0, exitCode: '', message: 'Not attempted: the application runtime limit was reached.', timestampUtc: '2026-11-30T10:00:00Z',
    operationId: 'app:winget:git.git', lifecycle: 'NotAttempted', failureClass: 'Deadline', retryable: true, detection: '', nextAttemptUtc: null, waitingFor: '', totalAttempts: 0, manualRetries: 0, history: [],
    verification: 'NotApplicable', verificationEvidence: [], verificationNote: '', outcome: 'NotAttemptedDeadline', deadlineState: 'downloaded',
    download: { status: 'Verified', plan: 'cache', planReason: 'verified inno installer, handed to winget install', installerType: 'inno', version: '2.56.1', bytes: 66870448, seconds: 41.5, attempts: 1, message: '' },
  };

  it('NotAttempted is a terminal status with its own outcomes, never a failure', () => {
    expect(PACKAGE_STATUSES).toContain('NotAttempted');
    expect(TERMINAL_STATUSES).toContain('NotAttempted');
    expect(OPERATION_OUTCOMES).toEqual(expect.arrayContaining(['NotAttemptedDeadline', 'InterruptedRetryable']));
    expect(DEADLINE_STATES).toEqual(['notStarted', 'downloaded', 'interrupted', 'retry']);
    expect(RESULTS_JSON_SCHEMA.properties.packages.items.properties.status.enum).toContain('NotAttempted');
    expect(APP_VERIFICATION_STATES).toContain('NotAttempted');
  });

  it('a result with the runtime budget, the pipeline and a not-attempted package validates', () => {
    const r = {
      schemaVersion: 2, stage: 'applications', status: 'CompletedWithFollowUp', reason: 'r', engineVersion: '1.8.0', computer: 'PC', user: 'Alex', startedUtc: null, finishedUtc: '2026-11-30T10:00:00Z', starts: 1, reboots: 0,
      bootstrap: { status: 'Healthy', method: '', winGetVersion: '1.30.310', message: '' },
      counts: { total: 1, succeeded: 0, alreadyInstalled: 0, skipped: 0, skippedByUser: 0, requiresInteraction: 0, requiresRestart: 0, failed: 0, unavailable: 0, pending: 0, notAttempted: 1 },
      packages: [pkg], additionalSoftware: [], followUp: [], outstanding: [],
      retryPolicy: { automatic: true, maxAttempts: 3, baseDelaySeconds: 60, maxDelaySeconds: 900, jitterRatio: 0.2, continueAfterFailure: true, maxNetworkDeferrals: 6 },
      recoveries: [], stateRecoveredFrom: '',
      runtime: { startedUtc: '2026-11-30T06:00:00Z', usedMinutes: 240, limitMinutes: 240, remainingMinutes: 0, phase: 'waiting', phasesMinutes: { waiting: 61.5, downloading: 3, installing: 220, verifying: 12, retryWait: 5, restarting: 9 }, sessions: 2, deadlineReachedUtc: '2026-11-30T10:00:00Z', migrated: false },
      pipeline: { selected: 1, alreadyInstalled: 0, downloaded: 1, downloading: 0, installing: 0, verified: 0, pendingRestart: 0, skipped: 0, failed: 0, needsPerson: 0, notAttempted: 1, interrupted: 0, downloadedBytes: 66870448, remainingDownloadBytes: null, online: 0, fromCache: 0, notDownloadedYet: 0, downloadBlocked: '' },
    };
    expect(ApplicationsResultSchema.safeParse(r).success).toBe(true);
    expect(ApplicationsResultSchema.safeParse({ ...r, packages: [{ ...pkg, download: { ...pkg.download, path: 'C:\\x' } }] }).success).toBe(false);
  });
});
