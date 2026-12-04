import { describe, expect, it } from 'vitest';
import { catalogEntryById, catalogRef } from '../../src/engine/applications/catalog';
import { validateProfile } from '../../src/engine/validation/validate';
import { errorsOf, profile } from './helpers';

const paths = (errs: { path: string }[]) => errs.map((e) => e.path);

describe('cross-field validation (field-level messages, no output)', () => {
  it('requires a person name for the derived account', () => {
    expect(paths(errorsOf(profile(undefined, '')))).toContain('accounts.personName');
    expect(paths(errorsOf(profile(undefined, '李雷')))).toContain('accounts.personName');
  });

  it('rejects persistent auto-logon with a password', () => {
    const errs = errorsOf(profile((p) => {
      p.accounts.password = 'x';
      p.accounts.autoLogon = 'persistent';
    }));
    expect(errs).toContainEqual(expect.objectContaining({ path: 'accounts.autoLogon', message: expect.stringMatching(/plain text/) }));
  });

  it('rejects auto-logon for a standard user', () => {
    expect(paths(errorsOf(profile((p) => (p.accounts.accountGroup = 'Users'))))).toContain('accounts.autoLogon');
  });

  it('rejects deleting sensitive files without a first logon', () => {
    // Schema 12: the owner default keeps the sensitive files; deleting them needs a first logon.
    expect(paths(errorsOf(profile((p) => {
      p.accounts.autoLogon = 'none';
      p.setup.keepSensitiveFiles = false;
    })))).toContain('setup.keepSensitiveFiles');
  });

  it('rejects computer name equal to username, and invalid custom names', () => {
    expect(paths(errorsOf(profile((p) => {
      p.accounts.computerNameMode = 'custom';
      p.accounts.customComputerName = 'Alex';
    })))).toContain('accounts.customComputerName');
    expect(paths(errorsOf(profile((p) => {
      p.accounts.computerNameMode = 'custom';
      p.accounts.customComputerName = '12345';
    })))).toContain('accounts.customComputerName');
    expect(paths(errorsOf(profile((p) => {
      p.accounts.usernameMode = 'custom';
      p.accounts.customUsername = 'Guest';
    })))).toContain('accounts.customUsername');
  });

  it('checks lockout and password-expiry ranges', () => {
    const errs = paths(errorsOf(profile((p) => {
      p.accounts.lockoutMode = 'custom';
      p.accounts.lockoutThreshold = 1000;
      p.accounts.lockoutDuration = 5;
      p.accounts.lockoutWindow = 10;
      p.accounts.passwordExpirationMode = 'custom';
      p.accounts.maxPasswordAge = 0;
    })));
    expect(errs).toEqual(expect.arrayContaining(['accounts.lockoutThreshold', 'accounts.lockoutWindow', 'accounts.maxPasswordAge']));
  });

  it('rejects the reboot workaround combined with a notify update mode', () => {
    expect(paths(errorsOf(profile((p) => (p.updates.preventAutomaticReboot = true))))).toContain('updates.preventAutomaticReboot');
  });

  it('validates product keys, architectures and catalog lookups', () => {
    const errs = paths(errorsOf(profile((p) => {
      p.setup.editionMode = 'customKey';
      p.setup.customProductKey = 'ABC';
      p.setup.processorArchitectures = [];
      p.setup.userLocale = 'xx-XX';
    })));
    expect(errs).toEqual(expect.arrayContaining(['setup.customProductKey', 'setup.processorArchitectures', 'setup.userLocale']));
  });

  it('validates Wi-Fi parameters and XML profiles', () => {
    expect(paths(errorsOf(profile((p) => {
      p.wifi.mode = 'parameters';
      p.wifi.ssid = '';
      p.wifi.password = 'short';
      p.wifi.passwordConfirm = 'short';
    })))).toEqual(expect.arrayContaining(['wifi.ssid', 'wifi.password']));
    expect(paths(errorsOf(profile((p) => {
      p.wifi.mode = 'profileXml';
      p.wifi.profileXml = '<WLANProfile><name>x</name>';
    })))).toContain('wifi.profileXml');
    expect(paths(errorsOf(profile((p) => {
      p.wifi.mode = 'profileXml';
      p.wifi.profileXml = '<WLANProfile><name>x</name></WLANProfile>';
    })))).toContain('wifi.profileXml');
  });

  it('validates AppLocker policy XML', () => {
    expect(paths(errorsOf(profile((p) => (p.security.appLockerMode = 'policy'))))).toContain('security.appLockerPolicyXml');
    expect(paths(errorsOf(profile((p) => {
      p.security.appLockerMode = 'policy';
      p.security.appLockerPolicyXml = '<AppLockerPolicy><oops></AppLockerPolicy>';
    })))).toContain('security.appLockerPolicyXml');
  });

  it('rejects removal of apps without a mechanism and unknown apps', () => {
    expect(paths(errorsOf(profile((p) => (p.bloatware.WindowsBackup = 'remove'))))).toContain('bloatware.WindowsBackup');
    expect(paths(errorsOf(profile((p) => (p.bloatware.NotAnApp = 'remove'))))).toContain('bloatware');
  });

  it('rejects invalid Start pins JSON', () => {
    expect(paths(errorsOf(profile((p) => {
      p.start.pinsMode = 'custom';
      p.start.pinsJson = '{nope';
    })))).toContain('start.pinsJson');
  });

  it('rejects characters that XML cannot carry, wherever they are', () => {
    const errs = errorsOf(profile((p) => p.scripts.firstLogon.push({ id: 'a', name: 'x', type: 'ps1', enabled: true, content: 'echo \u0001' })));
    expect(errs).toContainEqual(expect.objectContaining({ path: 'scripts.firstLogon.0.content' }));
  });

  it('warns (but still generates) for Wi-Fi passwords in the answer file', () => {
    const { issues } = validateProfile(profile((p) => {
      p.wifi.mode = 'parameters';
      p.wifi.ssid = 'Home';
      p.wifi.password = 'longenough';
      p.wifi.passwordConfirm = 'longenough';
    }));
    expect(issues.filter((i) => i.path !== 'applications.selection')).toEqual([expect.objectContaining({ severity: 'warning', path: 'wifi.mode' })]);
  });

  it('owner default with a name has no issues; a selected RustDesk is reported as a manual follow-up', () => {
    // Phase 10: RustDesk is optional in Core Essentials. When ticked it has no WinGet or Store package: reported, never hidden.
    // Schema 12: until the connection is answered, the only issue is the no-network warning.
    expect(validateProfile(profile()).issues).toEqual([expect.objectContaining({ severity: 'warning', path: 'wifi.connection', message: expect.stringMatching(/^No internet connection configured: This deployment does not include Wi-Fi credentials/) })]);
    expect(validateProfile(profile((p) => (p.wifi.connection = 'ethernet'))).issues).toEqual([]);
    const withRustDesk = profile((p) => {
      p.wifi.connection = 'ethernet';
      p.applications.selection.added.push(catalogRef(catalogEntryById('rustdesk')!)!);
    });
    expect(validateProfile(withRustDesk).issues).toEqual([expect.objectContaining({ severity: 'warning', path: 'applications.selection', message: expect.stringMatching(/^RustDesk: no unattended installation/) })]);
  });
});
