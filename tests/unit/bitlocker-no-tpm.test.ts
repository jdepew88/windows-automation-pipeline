import { describe, expect, it } from 'vitest';
import { exportProfile, importProfile, ownerDefaults } from '../../src/engine/profiles';
import { migrate } from '../../src/engine/profiles/migrations';
import { SCHEMA_VERSION, type Profile } from '../../src/engine/schema/profile';
import { buildManifest, packageFiles } from '../../src/engine/deployment';
import { generate } from '../../src/engine/pipeline';
import { reviewSummary } from '../../src/engine/quick';
import { customizationAdapters } from '../../src/engine/health';
import { BITLOCKER_NO_TPM_VALUES, bitLockerPolicyScript, enabledBypasses } from '../../src/features/setup';
import { SETTINGS_BY_PATH } from '../../src/features';
import { FIELD_GROUPS } from '../../src/ui/layout';
import { validateProfile } from '../../src/engine/validation/validate';
const validate = (p: Profile) => validateProfile(p).issues;

/** Schema 19: "Allow BitLocker without a compatible TPM" and the best-effort "New" label preference. */

// eslint-disable-next-line @typescript-eslint/no-explicit-any
type Loose = Record<string, any>;
const named = (fn: (p: Profile) => void = () => {}) => {
  const p = ownerDefaults();
  p.accounts.personName = 'Joe';
  fn(p);
  return p;
};
const xmlOf = (p: Profile) => {
  const r = generate(p);
  if (!r.ok) throw new Error('generation failed');
  return r.xml;
};

describe('schema 19 profile', () => {
  it('owner default: BitLocker policy off (an explicit choice), "New" label preference on', () => {
    const p = ownerDefaults();
    expect(SCHEMA_VERSION).toBeGreaterThanOrEqual(19);
    expect(p.setup.bitLockerWithoutTpm).toBe(false);
    expect(p.start.suppressNewAppLabels).toBe(true);
  });

  it('a schema 18 profile generates what it did before: both off, no FVE policy, no guide, no manifest block', () => {
    const raw = JSON.parse(exportProfile(named((q) => (q.setup.bypassTpmCheck = true)))) as Loose;
    raw.schemaVersion = 18;
    delete raw.setup.bitLockerWithoutTpm;
    delete raw.start.suppressNewAppLabels;
    const m = migrate(raw);
    expect(m.ok).toBe(true);
    if (!m.ok) return;
    expect((m.value.setup as Loose).bitLockerWithoutTpm).toBe(false);
    expect((m.value.start as Loose).suppressNewAppLabels).toBe(false);
    expect(m.notes.join(' ')).toMatch(/BitLocker without a compatible TPM/);
    const back = importProfile(JSON.stringify(raw));
    expect(back.errors).toEqual([]);
    const xml = xmlOf(back.profile!);
    expect(xml).not.toMatch(/Microsoft\\FVE|EnableBDEWithNoTPM|Start_NotifyNewApps/);
    expect(back.profile!.setup.bypassTpmCheck).toBe(true);
    expect(packageFiles(back.profile!).some((f) => f.path === 'docs/BITLOCKER-WITHOUT-TPM.md')).toBe(false);
    expect(buildManifest(back.profile!).manifest).not.toHaveProperty('driveEncryption');
  });

  it('settings: a Drive encryption card of its own on the Setup page, in Basic', () => {
    expect(SETTINGS_BY_PATH.get('setup.bitLockerWithoutTpm')).toMatchObject({ section: 'setup', advanced: false, stages: ['specialize'] });
    expect((FIELD_GROUPS.setup ?? []).find((c) => c.title === 'Drive encryption')!.paths).toEqual(['setup.bitLockerWithoutTpm']);
    expect((FIELD_GROUPS.start ?? []).some((c) => c.paths.includes('start.suppressNewAppLabels'))).toBe(true);
  });
});

describe('the BitLocker policy in the answer file', () => {
  it('enabled: exactly the Group Policy values in specialize, guarded so an existing policy is preserved', () => {
    const xml = xmlOf(named((q) => (q.setup.bitLockerWithoutTpm = true)));
    expect(BITLOCKER_NO_TPM_VALUES).toEqual([['UseAdvancedStartup', 1], ['EnableBDEWithNoTPM', 1], ['UseTPM', 2], ['UseTPMPIN', 2], ['UseTPMKey', 2], ['UseTPMKeyPIN', 2]]);
    for (const [name, data] of BITLOCKER_NO_TPM_VALUES) {
      expect(xml).toContain(`reg.exe add "HKLM\\SOFTWARE\\Policies\\Microsoft\\FVE" /v ${name} /t REG_DWORD /d ${data} /f;`);
    }
    expect(bitLockerPolicyScript()).toMatch(/^if \(\$null -eq \(Get-ItemProperty -LiteralPath 'Registry::HKEY_LOCAL_MACHINE\\SOFTWARE\\Policies\\Microsoft\\FVE' -Name UseAdvancedStartup/);
    expect(bitLockerPolicyScript()).toMatch(/left unchanged/);
  });

  it('never encrypts, never touches the TPM, Secure Boot or protectors, never handles a password', () => {
    const xml = xmlOf(named((q) => { q.setup.bitLockerWithoutTpm = true; q.setup.bypassTpmCheck = true; q.setup.bypassSecureBootCheck = true; }));
    expect(xml).not.toMatch(/manage-bde|Enable-BitLocker|Add-BitLockerKeyProtector|Clear-Tpm|Disable-Tpm|Initialize-Tpm|Suspend-BitLocker|Disable-BitLocker|-RecoveryPasswordProtector|\.RecoveryPassword\b|SecureBoot\s*\/d\s*0/i);
    expect(xml).not.toMatch(/diskpart|clean\b|format\s+fs/i);
  });

  it('independent of the TPM bypass: either without the other', () => {
    const policyOnly = named((q) => (q.setup.bitLockerWithoutTpm = true));
    expect(enabledBypasses(policyOnly)).toEqual([]);
    expect(xmlOf(policyOnly)).not.toMatch(/LabConfig/);
    const bypassOnly = named((q) => (q.setup.bypassTpmCheck = true));
    expect(enabledBypasses(bypassOnly)).toEqual(['BypassTPMCheck']);
    expect(xmlOf(bypassOnly)).not.toMatch(/Microsoft\\FVE/);
  });

  it('disabled (default): nothing BitLocker-related is written; TPM-backed defaults stay Windows defaults', () => {
    const xml = xmlOf(named());
    expect(xml).not.toMatch(/Microsoft\\FVE|EnableBDEWithNoTPM|UseAdvancedStartup/);
  });

  it('Windows Home: a warning, not an error (BitLocker editions only)', () => {
    const issues = validate(named((q) => { q.setup.bitLockerWithoutTpm = true; q.setup.editionMode = 'genericKey'; q.setup.editionId = 'home'; }));
    expect(issues).toContainEqual(expect.objectContaining({ severity: 'warning', path: 'setup.bitLockerWithoutTpm' }));
    expect(validate(named((q) => (q.setup.bitLockerWithoutTpm = true))).filter((i) => i.path === 'setup.bitLockerWithoutTpm')).toEqual([]);
  });
});

describe('package, review and verification', () => {
  it('ZIP: the guide and a manifest block that says nothing is encrypted; no key material anywhere', () => {
    const p = named((q) => (q.setup.bitLockerWithoutTpm = true));
    const guide = packageFiles(p).find((f) => f.path === 'docs/BITLOCKER-WITHOUT-TPM.md')!;
    expect(guide.content).toMatch(/48-digit recovery password/);
    expect(guide.content).toMatch(/FIDO2\/U2F security keys/);
    expect(guide.content).toMatch(/has not verified, and does not claim/);
    expect(buildManifest(p).manifest).toMatchObject({ driveEncryption: { allowWithoutTpm: true, encryptsDrive: false, guidance: 'docs\\BITLOCKER-WITHOUT-TPM.md' } });
    const all = packageFiles(p).map((f) => f.content).join('\n');
    expect(all).not.toMatch(/\b\d{6}-\d{6}-\d{6}-\d{6}-\d{6}-\d{6}-\d{6}-\d{6}\b/);
  });

  it('review and health: the policy in words and read back as written', () => {
    expect(reviewSummary(named()).windowsSetup.bitLocker).toMatch(/requires a TPM/);
    expect(reviewSummary(named((q) => (q.setup.bitLockerWithoutTpm = true))).windowsSetup.bitLocker).toMatch(/^Allowed without a compatible TPM .*not encrypted by WDB/);
    const checks = customizationAdapters(named((q) => (q.setup.bitLockerWithoutTpm = true))).filter((c) => c.id.startsWith('setup.bitLocker'));
    expect(checks.map((c) => [c.registry.name, c.registry.expected, c.scope])).toEqual([['UseAdvancedStartup', 1, 'machine'], ['EnableBDEWithNoTPM', 1, 'machine']]);
    expect(customizationAdapters(named()).some((c) => c.id.startsWith('setup.bitLocker'))).toBe(false);
  });
});

describe('"New" labels in Start (best effort)', () => {
  it('on: the legacy preference for new users, recorded as a preference only; off: nothing', () => {
    expect(xmlOf(named())).toMatch(/Start_NotifyNewApps/);
    expect(xmlOf(named((q) => (q.start.suppressNewAppLabels = false)))).not.toMatch(/Start_NotifyNewApps/);
    expect(SETTINGS_BY_PATH.get('start.suppressNewAppLabels')).toMatchObject({ verification: 'unverified' });
    expect(reviewSummary(named()).personalization.newAppLabels).toMatch(/^Best effort/);
    expect(customizationAdapters(named()).find((c) => c.id === 'start.suppressNewAppLabels')).toMatchObject({ scope: 'user', registry: { name: 'Start_NotifyNewApps', expected: 0 } });
  });
});
