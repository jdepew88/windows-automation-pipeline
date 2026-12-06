import { describe, expect, it } from 'vitest';
import { ownerDefaults } from '../../src/engine/profiles';
import type { Profile } from '../../src/engine/schema/profile';
import { ACK_MAX_LEVEL, REVIEW_ACK_TEXT, SEVERITY, ackKey, considerations, stepStatus, visibleConsiderations, type Consideration } from '../../src/engine/quick';
import { generate } from '../../src/engine/pipeline';

/** Final review tiles: internal severity levels, conditional content, one confirmation. */

const named = (fn: (p: Profile) => void = () => {}) => {
  const p = ownerDefaults();
  p.accounts.personName = 'Joe';
  fn(p);
  return p;
};
const wifi = (q: Profile) => {
  q.wifi.connection = 'wifi';
  q.wifi.mode = 'parameters';
  q.wifi.ssid = 'Home';
  q.wifi.password = 'wifi-pass-1';
  q.wifi.passwordConfirm = 'wifi-pass-1';
};
const ids = (c: Consideration[]) => c.map((x) => x.id);

describe('severity scale', () => {
  it('Cisco/syslog levels 0-7 with tones; words for users, numbers internal', () => {
    expect(Object.keys(SEVERITY).map(Number)).toEqual([0, 1, 2, 3, 4, 5, 6, 7]);
    expect([0, 1, 2, 3, 4, 5, 6, 7].map((l) => SEVERITY[l as 0].tone)).toEqual(['red', 'red', 'orange', 'orange', 'amber', 'blue', 'gray', 'muted']);
    expect(SEVERITY[4].label).toBe('Warning');
    expect(SEVERITY[5].label).toBe('Notice');
    expect(ACK_MAX_LEVEL).toBe(4);
  });

  it('tiles are sorted by level, debug never shown, and only levels 0-4 need the confirmation', () => {
    const c = considerations(named((q) => { wifi(q); q.setup.bitLockerWithoutTpm = true; }));
    const levels = c.map((x) => x.level);
    expect(levels).toEqual([...levels].sort((a, b) => a - b));
    for (const x of c) expect(x.ack).toBe(x.level <= 4);
    const withDebug = [...c, { ...c[0]!, id: 'debug', level: 7 as const }];
    expect(ids(visibleConsiderations(withDebug))).not.toContain('debug');
  });
});

describe('conditional content', () => {
  it('Wi-Fi credentials and sensitive files only when the package holds secrets; retention adds the installed-computer sentence', () => {
    expect(ids(considerations(named()))).not.toContain('wifi-secret');
    const c = considerations(named(wifi));
    expect(c.find((x) => x.id === 'wifi-secret')).toMatchObject({ level: 4, title: 'Wi-Fi credentials' });
    const sens = c.find((x) => x.id === 'keep-sensitive')!;
    expect(sens).toMatchObject({ level: 4, title: 'Sensitive setup files' });
    expect(sens.summary).toMatch(/^Erase the deployment files from your USB drive when finished, or store the USB drive securely for future deployments\./);
    expect(sens.summary).toMatch(/also stay on the installed computer/);
    const noKeep = considerations(named((q) => { wifi(q); q.setup.keepSensitiveFiles = false; })).find((x) => x.id === 'keep-sensitive')!;
    expect(noKeep.summary).not.toMatch(/installed computer/);
    expect(ids(considerations(named((q) => (q.setup.keepSensitiveFiles = false))))).not.toContain('keep-sensitive');
  });

  it('passwordless account: a warning, never a password requirement; with a password it disappears', () => {
    const p = named();
    expect(considerations(p).find((x) => x.id === 'autologon-admin')).toMatchObject({ level: 4, title: 'Passwordless local account' });
    expect(generate(p).ok).toBe(true);
    expect(ids(considerations(named((q) => { q.accounts.password = 'Secret#1'; q.accounts.autoLogon = 'none'; })))).not.toContain('autologon-admin');
  });

  it('BitLocker notice only with the policy; restarts and manual drive selection always', () => {
    expect(ids(considerations(named()))).not.toContain('bitlocker-no-tpm');
    const c = considerations(named((q) => (q.setup.bitLockerWithoutTpm = true)));
    expect(c.find((x) => x.id === 'bitlocker-no-tpm')).toMatchObject({ level: 5, ack: false, summary: 'Windows will allow BitLocker without a TPM. Your drive will not be automatically encrypted.' });
    expect(c.find((x) => x.id === 'restarts')).toMatchObject({ level: 5, ack: false, summary: 'Windows may restart several times while completing your deployment.' });
    const disk = c.find((x) => x.id === 'manual-disk')!;
    expect(disk).toMatchObject({ level: 6, ack: false, summary: 'WDB does not automatically partition or erase your drives. Review your drive selection carefully during Windows Setup.' });
    expect(disk.detail).toMatch(/cannot prevent choosing the wrong drive/);
  });
});

describe('one confirmation', () => {
  it('the review is complete only when every confirmable item is confirmed; a new important item asks again', () => {
    const p = named(wifi);
    const keys = considerations(p).filter((x) => x.ack).map((x) => ackKey(p, x.id));
    const acks = new Set<string>();
    expect(stepStatus(p, [], 'review', (k) => acks.has(k))).toBe('incomplete');
    keys.forEach((k) => acks.add(k));
    expect(stepStatus(p, [], 'review', (k) => acks.has(k))).toBe('complete');
    const other = named((q) => { wifi(q); q.wifi.ssid = 'Office'; });
    expect(stepStatus(other, [], 'review', (k) => acks.has(k))).toBe('incomplete');
    expect(REVIEW_ACK_TEXT).toBe('I have reviewed the important information and understand how to handle my deployment package securely.');
  });
});
