import { describe, expect, it } from 'vitest';
import { exportProfile, importProfile, ownerDefaults } from '../../src/engine/profiles';
import { migrate } from '../../src/engine/profiles/migrations';
import type { Profile } from '../../src/engine/schema/profile';
import { generate } from '../../src/engine/pipeline';
import { SETTINGS_BY_PATH } from '../../src/features';
import { buildDeploymentPackage } from '../../src/engine/deployment';
import { readZip } from '../../src/engine/deployment/zip';
import { diffProfiles, displayValue } from '../../src/engine/profiles/diff';

/** Schema 18 (final RC): the Wi-Fi password must be typed twice and match exactly before a package is built. */

// eslint-disable-next-line @typescript-eslint/no-explicit-any
type Loose = Record<string, any>;
const wifi = (fn: (p: Profile) => void = () => {}) => {
  const p = ownerDefaults();
  p.accounts.personName = 'Joe';
  Object.assign(p.wifi, { connection: 'wifi', mode: 'parameters', ssid: 'HomeNet', authentication: 'WPA2PSK', password: 'correct horse battery', passwordConfirm: 'correct horse battery' });
  fn(p);
  return p;
};
const errors = (p: Profile) => generate(p).issues.filter((i) => i.severity === 'error').map((i) => `${i.path}: ${i.message}`);

describe('Wi-Fi password confirmation', () => {
  it('matching passwords generate; a mismatch or an empty confirmation blocks the package', () => {
    expect(generate(wifi()).ok).toBe(true);
    expect(errors(wifi((p) => (p.wifi.passwordConfirm = 'correct horse batterY')))).toEqual(['wifi.passwordConfirm: The two Wi-Fi passwords do not match. They must be identical (upper and lower case count).']);
    expect(errors(wifi((p) => (p.wifi.passwordConfirm = '')))).toEqual(['wifi.passwordConfirm: Type the Wi-Fi password a second time to confirm it.']);
    expect(generate(wifi((p) => (p.wifi.passwordConfirm = 'other'))).ok).toBe(false);
  });

  it('open networks, Ethernet and deliberately offline configurations need no confirmation', () => {
    expect(generate(wifi((p) => { p.wifi.authentication = 'open'; p.wifi.password = ''; p.wifi.passwordConfirm = ''; })).ok).toBe(true);
    for (const c of ['ethernet', 'offline'] as const) expect(generate(wifi((p) => { p.wifi.connection = c; p.wifi.mode = 'skip'; p.wifi.password = ''; p.wifi.passwordConfirm = ''; })).ok, c).toBe(true);
  });

  it('Wi-Fi chosen with no network configured is an error (it was only a warning)', () => {
    expect(errors(wifi((p) => (p.wifi.mode = 'skip'))).join(' ')).toMatch(/wifi\.mode: Wi-Fi is the chosen connection, but no network is configured/);
  });

  it('Advanced: choosing Wi-Fi reveals the network fields at once (the same rule as Quick Deployment); Ethernet hides the network page', () => {
    const def = SETTINGS_BY_PATH.get('wifi.connection')!;
    const p = ownerDefaults();
    def.apply!(p, 'wifi');
    expect(p.wifi.mode).toBe('parameters');
    expect(SETTINGS_BY_PATH.get('wifi.passwordConfirm')!.visibleWhen!(p)).toBe(true);
    def.apply!(p, 'ethernet');
    expect([p.wifi.connection, p.wifi.mode]).toEqual(['ethernet', 'skip']);
  });

  it('the confirmation is a secret: never exported, never in the answer file twice, never outside it', () => {
    const p = wifi();
    const exported = JSON.parse(exportProfile(p)) as Loose;
    expect([exported.wifi.password, exported.wifi.passwordConfirm]).toEqual(['', '']);
    const r = generate(p);
    expect(r.ok).toBe(true);
    expect(r.xml!.split('correct horse battery').length - 1).toBe(1);
    const zip = readZip(buildDeploymentPackage(p, r).zip);
    for (const e of zip.filter((x) => x.path !== 'autounattend.xml')) expect(new TextDecoder().decode(e.data), e.path).not.toContain('correct horse battery');
  });

  it('the review never shows the confirmation in plain text (independent review)', () => {
    const p = wifi();
    const c = diffProfiles(ownerDefaults(), p).find((x) => x.path === 'wifi.passwordConfirm')!;
    expect(c).toBeDefined();
    expect(c.to).toBe('correct horse battery');
    expect(displayValue(c.path, c.to)).toBe('••••••');
  });

  it('older profiles: their saved password counts as confirmed (they keep generating)', () => {
    const raw = JSON.parse(exportProfile(wifi(), { includeSecrets: true })) as Loose;
    raw.schemaVersion = 17;
    delete raw.wifi.passwordConfirm;
    delete raw.startupCleanup;
    const m = migrate(raw);
    expect(m.ok && (m.value.wifi as Loose).passwordConfirm).toBe((raw.wifi as Loose).password);
    expect(importProfile(JSON.stringify(raw)).errors).toEqual([]);
  });
});
