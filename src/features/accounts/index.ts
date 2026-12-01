import type { GenContext } from '../../engine/context';
import type { SettingDef } from '../../engine/settings/types';
import type { Profile } from '../../engine/schema/profile';
import type { Issue } from '../../engine/validation/issues';
import { computerNameProblem, resolveIdentity, usernameProblem } from '../../engine/naming';
import { NS, append, child, el, leaf, remove, setAttr, type XElement } from '../../engine/xml/tree';

const unattended = (p: Profile) => p.accounts.accountMode === 'unattendedLocal';

/**
 * Schema 12: automatic sign-ins Windows Setup allows for a deploymentOnly account (its counted
 * AutoLogon). Enough for every restart of a long deployment; the deployment switches automatic
 * sign-in off when it finishes or is abandoned, whatever is left of the count.
 */
export const DEPLOYMENT_LOGON_COUNT = 30;

/** Schema 12, computerNameMode "serial": the name chosen in specialize, read again at the first sign-in. */
export const SERIAL_NAME_FILE = 'C:\\Windows\\Setup\\Scripts\\ComputerName.txt';

export const AUTOLOGON_WARNING =
  'An Administrator account with an empty password that signs in automatically gives anyone with physical access a full administrator session. BitLocker/device encryption does not prevent this, because Windows unlocks the drive and signs in without asking for anything.';

export const settings: SettingDef[] = [
  {
    path: 'accounts.accountMode',
    section: 'accounts',
    label: 'Account creation',
    control: 'radio',
    choices: [
      { value: 'unattendedLocal', label: 'Create a local account from this answer file (no Microsoft account)' },
      { value: 'interactiveLocal', label: 'Create a local account interactively during OOBE' },
      { value: 'interactiveMicrosoft', label: 'Sign in with a Microsoft account interactively during OOBE' },
    ],
    description:
      'The standard WDB deployment creates a local Windows account from the answer file: no Microsoft account is needed. With an answer-file account, OOBE skips account creation, so network availability does not change which account is created. Verify this on your target build; Microsoft changes OOBE frequently.',
    applicability: 'Windows 11 Pro (verify per build)',
    stages: ['oobeSystem'],
    mapping: 'oobeSystem › Microsoft-Windows-Shell-Setup › UserAccounts/LocalAccounts/LocalAccount (wcm:action="add")',
    advanced: false,
    verification: 'upstream-tested',
  },
  {
    path: 'accounts.personName',
    section: 'accounts',
    label: "Person's name",
    control: 'text',
    placeholder: 'e.g. Alex',
    description: 'Used as the account display name. The local username and the suggested computer name (<Name>-Desktop, -Laptop or -Tablet, from the device type) are derived from it.',
    applicability: 'All',
    stages: ['oobeSystem', 'specialize'],
    mapping: 'LocalAccount/DisplayName; derived LocalAccount/Name, AutoLogon/Username; derived specialize › Shell-Setup › ComputerName',
    advanced: false,
    visibleWhen: unattended,
    verification: 'documented',
  },
  {
    path: 'accounts.usernameMode',
    section: 'accounts',
    label: 'Local username',
    control: 'radio',
    choices: [
      { value: 'derived', label: "Derive from the person's name" },
      { value: 'custom', label: 'Enter a username' },
    ],
    description: 'Derivation removes accents, spaces and characters Windows forbids. It truncates to 20 characters and appends "1" to built-in account names.',
    applicability: 'All',
    stages: ['oobeSystem'],
    mapping: 'LocalAccount/Name and AutoLogon/Username',
    advanced: true,
    visibleWhen: unattended,
    verification: 'documented',
  },
  {
    path: 'accounts.customUsername',
    section: 'accounts',
    label: 'Username',
    control: 'text',
    description: 'At most 20 characters; no / \\ [ ] : ; | = , + * ? < > " %; no trailing period.',
    applicability: 'All',
    stages: ['oobeSystem'],
    mapping: 'LocalAccount/Name',
    advanced: true,
    visibleWhen: (p) => unattended(p) && p.accounts.usernameMode === 'custom',
    verification: 'documented',
  },
  {
    path: 'accounts.accountGroup',
    section: 'accounts',
    label: 'Account group',
    control: 'radio',
    choices: [
      { value: 'Administrators', label: 'Administrators' },
      { value: 'Users', label: 'Users (standard account)' },
    ],
    description: 'The owner default is a local administrator, with UAC still enabled.',
    applicability: 'All',
    stages: ['oobeSystem'],
    mapping: 'LocalAccount/Group',
    advanced: true,
    visibleWhen: unattended,
    verification: 'upstream-tested',
  },
  {
    path: 'accounts.noInitialPassword',
    section: 'accounts',
    label: 'Create the account without an initial password',
    control: 'checkbox',
    description:
      'The answer file contains no password value (an empty plain-text Password element, as Windows Setup requires for an account without one). Automatic sign-in can only be "once" (for first-logon provisioning) or off; set a password in Windows afterwards.',
    applicability: 'Windows 10/11',
    risk: 'Until a password is set, anyone with physical access can sign in to this account.',
    stages: ['oobeSystem'],
    mapping: 'LocalAccount/Password and AutoLogon/Password: empty Value, PlainText=true (never Base64-encoded)',
    advanced: true,
    visibleWhen: unattended,
    verification: 'documented',
  },
  {
    path: 'accounts.password',
    section: 'accounts',
    label: 'Password',
    control: 'password',
    description: 'The owner default is an empty password. Passwords are never included in exported profiles unless you choose to include them.',
    applicability: 'All',
    risk: 'Answer-file passwords can be recovered from the file and from C:\\Windows\\Panther. Base64 "obscuring" is not encryption.',
    stages: ['oobeSystem'],
    mapping: 'LocalAccount/Password/Value (+ AutoLogon/Password/Value)',
    advanced: true,
    visibleWhen: (p) => unattended(p) && !p.accounts.noInitialPassword,
    verification: 'upstream-tested',
  },
  {
    path: 'accounts.autoLogon',
    section: 'accounts',
    label: 'Automatic sign-in',
    control: 'radio',
    choices: [
      { value: 'deploymentOnly', label: 'Sign in automatically while the deployment runs, then turn it off (owner default)' },
      { value: 'persistent', label: 'Sign in automatically at every start, also after the deployment' },
      { value: 'firstLogonOnly', label: 'Sign in automatically once, for first-logon setup only' },
      { value: 'none', label: 'Do not sign in automatically' },
    ],
    description:
      'The deployment installs applications in a signed-in session, so it signs in automatically across its restarts. "While the deployment runs" uses Windows Setup\'s counted automatic sign-in (no password is written to the registry by WDB) and switches it off when the deployment finishes, fails or is abandoned. This is separate from "Disable automatic sign-on of last user after a restart" (Windows Update restart sign-on) under System.',
    applicability: 'Windows 10/11. "At every start" requires an empty password.',
    // Phase 4.3: the full explanation (AUTOLOGON_WARNING) is shown in Final Review & Considerations.
    risk: 'With an Administrator account and no password, anyone with physical access gets an administrator session. See Final Review & Considerations.',
    stages: ['oobeSystem', 'firstLogon'],
    mapping:
      'oobeSystem › Shell-Setup › AutoLogon (Username, Enabled, LogonCount, Password). deploymentOnly: LogonCount=30, switched off by the deployment at its end (Winlogon AutoAdminLogon=0, AutoLogonCount and DefaultPassword removed). FirstLogon.ps1: firstLogonOnly sets Winlogon\\AutoLogonCount=0; persistent removes AutoLogonCount and sets AutoAdminLogon=1, DefaultUserName and an empty DefaultPassword.',
    advanced: false,
    visibleWhen: unattended,
    verification: 'unverified',
  },
  {
    path: 'accounts.obscurePasswords',
    section: 'accounts',
    label: 'Obscure passwords with Base64 (PlainText=false)',
    control: 'checkbox',
    description: 'Same encoding as WSIM: Base64 of UTF-16LE(password + element name). This prevents casual reading only.',
    applicability: 'All',
    stages: ['oobeSystem'],
    mapping: '…/Password/PlainText = false and an encoded Value',
    advanced: true,
    visibleWhen: (p) => unattended(p) && !p.accounts.noInitialPassword,
    verification: 'upstream-tested',
  },
  {
    path: 'accounts.hideOnlineAccountScreens',
    section: 'accounts',
    label: 'Bypass the Microsoft account requirement (hide the online account screens)',
    control: 'checkbox',
    description:
      'Together with the answer-file local account: tells OOBE not to show the Microsoft account pages, also when the computer is connected to the Internet. Independent of the network: Ethernet or Wi-Fi during setup does not switch Windows to a Microsoft account.',
    applicability: 'Windows 10/11 (OOBE behaviour varies by build; verify on the target build)',
    stages: ['oobeSystem'],
    mapping: 'oobeSystem › Shell-Setup › OOBE/HideOnlineAccountScreens',
    advanced: false,
    visibleWhen: unattended,
    verification: 'documented',
  },
  {
    path: 'accounts.computerNameMode',
    section: 'accounts',
    label: 'Computer name',
    control: 'radio',
    choices: [
      { value: 'derived', label: 'Suggest from the person\'s name and the device type (Joe-Desktop, Joe-Laptop, Joe-Tablet)' },
      { value: 'custom', label: 'Enter a computer name' },
      { value: 'serial', label: 'One package for several computers: the name plus the end of each computer\'s serial number (Joe-LT-1A2B)' },
      { value: 'random', label: 'Let Windows generate a random name' },
    ],
    description:
      'Suggested names keep the device suffix and shorten the name part so the total is at most 15 characters (NetBIOS limit); profiles without a device type keep "<Name>-Computer". A fixed name gives every computer installed with this package the same name: for several computers, choose the serial-number name (needs a BIOS serial number; otherwise 4 random characters) or a random name.',
    applicability: 'All',
    stages: ['specialize'],
    mapping: 'specialize › Microsoft-Windows-Shell-Setup › ComputerName',
    advanced: true,
    verification: 'upstream-tested',
  },
  {
    path: 'accounts.customComputerName',
    section: 'accounts',
    label: 'Computer name',
    control: 'text',
    description: 'At most 15 characters, letters, digits and hyphens, not all digits.',
    applicability: 'All',
    stages: ['specialize'],
    mapping: 'specialize › Shell-Setup › ComputerName',
    advanced: true,
    visibleWhen: (p) => p.accounts.computerNameMode === 'custom',
    verification: 'upstream-tested',
  },
  {
    path: 'accounts.deviceType',
    section: 'accounts',
    label: 'What type of computer are you installing Windows on?',
    control: 'radio',
    choices: [
      { value: 'desktop', label: 'Desktop' },
      { value: 'laptop', label: 'Laptop' },
      { value: 'tablet', label: 'Tablet / 2-in-1' },
      { value: 'unspecified', label: 'Not specified' },
    ],
    description:
      'Suggests the computer name (Joe-Desktop, Joe-Laptop, Joe-Tablet) and the device recommendations: a laptop suggests the Laptop application profile and keeps location available; a tablet or a touchscreen suggests the Touchscreen / 2-in-1 profile. Choosing Tablet / 2-in-1 also answers "Yes" to the touchscreen question (you can change it). Applications you chose yourself are never removed when this changes.',
    applicability: 'All',
    stages: ['none'],
    mapping: 'No answer-file element: the suggested ComputerName and the application recommendations',
    apply: (p, value) => {
      p.accounts.deviceType = value as Profile['accounts']['deviceType'];
      if (value === 'tablet') p.accounts.touchscreen = 'yes';
    },
    advanced: false,
    verification: 'documented',
  },
  {
    path: 'accounts.touchscreen',
    section: 'accounts',
    label: 'Does this device have a touchscreen?',
    control: 'radio',
    choices: [
      { value: 'yes', label: 'Yes' },
      { value: 'no', label: 'No' },
      { value: 'unspecified', label: 'Not specified' },
    ],
    description: 'Separate from the device type: a laptop can have a touchscreen, and a desktop can use a touchscreen monitor. "Yes" suggests the Touchscreen / 2-in-1 application profile.',
    applicability: 'All',
    stages: ['none'],
    mapping: 'No answer-file element: the application recommendations',
    advanced: false,
    verification: 'documented',
  },
  {
    path: 'accounts.lockoutMode',
    section: 'accounts',
    label: 'Account lockout policy',
    control: 'radio',
    choices: [
      { value: 'default', label: 'Windows default' },
      { value: 'disabled', label: 'Disable account lockout' },
      { value: 'custom', label: 'Custom policy' },
    ],
    description: 'Windows 11 default: lock for 10 minutes after 10 failed attempts.',
    applicability: 'Windows 10/11 local accounts',
    stages: ['specialize'],
    mapping: 'Specialize.ps1: net.exe accounts /lockoutthreshold /lockoutduration /lockoutwindow',
    advanced: true,
    verification: 'upstream-tested',
  },
  {
    path: 'accounts.lockoutThreshold',
    section: 'accounts',
    label: 'Lockout threshold (failed attempts, 0–999)',
    control: 'number',
    description: '0 disables lockout.',
    applicability: 'Windows 10/11',
    stages: ['specialize'],
    mapping: 'net.exe accounts /lockoutthreshold',
    advanced: true,
    visibleWhen: (p) => p.accounts.lockoutMode === 'custom',
    verification: 'upstream-tested',
  },
  {
    path: 'accounts.lockoutDuration',
    section: 'accounts',
    label: 'Lockout duration (minutes, 1–99999)',
    control: 'number',
    description: '',
    applicability: 'Windows 10/11',
    stages: ['specialize'],
    mapping: 'net.exe accounts /lockoutduration',
    advanced: true,
    visibleWhen: (p) => p.accounts.lockoutMode === 'custom',
    verification: 'upstream-tested',
  },
  {
    path: 'accounts.lockoutWindow',
    section: 'accounts',
    label: 'Reset counter after (minutes, 1–99999, ≤ duration)',
    control: 'number',
    description: '',
    applicability: 'Windows 10/11',
    stages: ['specialize'],
    mapping: 'net.exe accounts /lockoutwindow',
    advanced: true,
    visibleWhen: (p) => p.accounts.lockoutMode === 'custom',
    verification: 'upstream-tested',
  },
  {
    path: 'accounts.passwordExpirationMode',
    section: 'accounts',
    label: 'Password expiration',
    control: 'radio',
    choices: [
      { value: 'default', label: 'Windows default (42 days for local accounts)' },
      { value: 'unlimited', label: 'Passwords never expire' },
      { value: 'custom', label: 'Custom maximum age' },
    ],
    description: 'Applies to local accounts with passwords.',
    applicability: 'Windows 10/11',
    stages: ['specialize'],
    mapping: 'Specialize.ps1: net.exe accounts /maxpwage',
    advanced: true,
    verification: 'upstream-tested',
  },
  {
    path: 'accounts.maxPasswordAge',
    section: 'accounts',
    label: 'Maximum password age (days, 1–999)',
    control: 'number',
    description: '',
    applicability: 'Windows 10/11',
    stages: ['specialize'],
    mapping: 'net.exe accounts /maxpwage:<days>',
    advanced: true,
    visibleWhen: (p) => p.accounts.passwordExpirationMode === 'custom',
    verification: 'upstream-tested',
  },
];

export function validate(p: Profile, issues: Issue[]): void {
  const a = p.accounts;
  const id = resolveIdentity(a);
  const err = (path: string, message: string) => issues.push({ severity: 'error', path, message });

  if ((p.redactedSecrets ?? []).includes('accounts.password') && a.accountMode === 'unattendedLocal' && a.password === '' && !a.noInitialPassword) {
    err('accounts.password', 'This profile was saved without its account password. Enter the password again, or tick "Create the account without an initial password" if the account should have none.');
  }
  if (a.accountMode === 'unattendedLocal') {
    if (a.personName.trim() === '' && a.usernameMode === 'derived') {
      err('accounts.personName', "Enter a name for the local account (the person's name). The username and computer name are derived from it.");
    } else {
      const problem = usernameProblem(id.username);
      if (problem) err(a.usernameMode === 'custom' ? 'accounts.customUsername' : 'accounts.personName', problem);
    }
    if (a.autoLogon !== 'none' && a.accountGroup !== 'Administrators') {
      err('accounts.autoLogon', 'Automatic sign-in requires the account to be an administrator. First-logon commands need administrative rights.');
    }
    if (a.noInitialPassword && a.autoLogon === 'persistent') {
      err('accounts.autoLogon', 'An account created without a password cannot keep automatic sign-in on. Choose "Sign in automatically once" (first-logon provisioning still runs) or "Do not sign in automatically".');
    } else if (a.autoLogon === 'persistent' && a.password !== '') {
      err(
        'accounts.autoLogon',
        'Persistent automatic sign-in with a password would require storing the password in plain text in the registry. Use "once" or an empty password.',
      );
    }
    if (a.computerNameMode === 'serial' && !id.serialPrefix) {
      err('accounts.personName', 'A per-computer name needs a person\'s name with letters or digits.');
    }
    if (id.computerName && id.username && id.computerName.toLowerCase() === id.username.toLowerCase()) {
      err('accounts.customComputerName', 'The computer name must differ from the account name.');
    }
    if (!p.setup.keepSensitiveFiles && a.autoLogon === 'none') {
      err('setup.keepSensitiveFiles', 'Deleting sensitive files needs a first logon with administrative rights. Enable automatic sign-in or keep sensitive files.');
    }
  }

  if (a.computerNameMode !== 'random') {
    if (a.computerNameMode === 'derived' && a.personName.trim() === '') {
      if (a.accountMode !== 'unattendedLocal') err('accounts.computerNameMode', 'A derived computer name needs a person\'s name. Choose "custom" or "random".');
    } else if (id.computerName !== undefined) {
      const problem = computerNameProblem(id.computerName);
      if (problem) err(a.computerNameMode === 'custom' ? 'accounts.customComputerName' : 'accounts.personName', problem);
    }
  }

  if (a.lockoutMode === 'custom') {
    const range = (path: string, v: number, min: number, max: number) => {
      if (v < min || v > max) err(path, `Must be between ${min} and ${max}.`);
    };
    range('accounts.lockoutThreshold', a.lockoutThreshold, 0, 999);
    range('accounts.lockoutDuration', a.lockoutDuration, 1, 99_999);
    range('accounts.lockoutWindow', a.lockoutWindow, 1, 99_999);
    if (a.lockoutWindow > a.lockoutDuration) err('accounts.lockoutWindow', 'The reset window must be less than or equal to the lockout duration.');
  }
  if (a.passwordExpirationMode === 'custom' && (a.maxPasswordAge < 1 || a.maxPasswordAge > 999)) {
    err('accounts.maxPasswordAge', 'Must be between 1 and 999 days.');
  }
}

/** WSIM-compatible password obscuring: Base64(UTF-16LE(password + elementName)). */
export function obscurePassword(password: string, elementName: string): string {
  const s = password + elementName;
  let binary = '';
  for (let i = 0; i < s.length; i++) {
    const code = s.charCodeAt(i);
    binary += String.fromCharCode(code & 0xff, code >> 8);
  }
  return btoa(binary);
}

function passwordElement(parent: XElement, name: string, password: string, obscure: boolean, none = false): void {
  // No password: an empty plain-text value. Base64 would encode the element name as if it were a password.
  if (none) return void append(parent, el(name, NS.unattend, [leaf('Value', ''), leaf('PlainText', 'true')]));
  append(
    parent,
    el(name, NS.unattend, [leaf('Value', obscure ? obscurePassword(password, name) : password), leaf('PlainText', obscure ? 'false' : 'true')]),
  );
}

export function modifyComputerName(ctx: GenContext): void {
  if (ctx.identity.computerName !== undefined) {
    ctx.setValue('specialize', 'Microsoft-Windows-Shell-Setup', 'ComputerName', ctx.identity.computerName);
  }
  const prefix = ctx.identity.serialPrefix;
  if (prefix) {
    // Schema 12, one package for several computers. ComputerName above is the fallback (the suggested
    // name); specialize writes <prefix><last 4 of the BIOS serial> (4 random hex characters when the
    // firmware has no usable serial) and the first sign-in renames the computer if specialize did not
    // take effect (applied at the next restart, which the deployment performs).
    const q = prefix.replace(/'/g, "''");
    ctx.seq.specialize.append(`$wdbSerial = try { [string] (Get-CimInstance -ClassName 'Win32_BIOS' -ErrorAction 'Stop').SerialNumber } catch { '' };
$wdbSerial = ($wdbSerial -replace '[^A-Za-z0-9]', '').ToUpperInvariant();
if ($wdbSerial.Length -lt 4 -or $wdbSerial -match '^(0+|DEFAULTSTRING|TOBEFILLEDBYOEM|SYSTEMSERIALNUMBER|NONE|NA|INVALID)$') { $wdbSerial = -join (1..4 | ForEach-Object { '0123456789ABCDEF'[(Get-Random -Maximum 16)] }); }
$wdbName = '${q}' + $wdbSerial.Substring($wdbSerial.Length - 4);
Set-Content -LiteralPath '${SERIAL_NAME_FILE}' -Value $wdbName -Encoding 'Ascii' -Force;
Set-ItemProperty -LiteralPath 'Registry::HKLM\\SYSTEM\\CurrentControlSet\\Control\\ComputerName\\ComputerName' -Name 'ComputerName' -Value $wdbName -Force;
Set-ItemProperty -LiteralPath 'Registry::HKLM\\SYSTEM\\CurrentControlSet\\Services\\Tcpip\\Parameters' -Name 'NV Hostname' -Value $wdbName -Force;`);
    ctx.seq.firstLogon.append(`$wdbName = Get-Content -LiteralPath '${SERIAL_NAME_FILE}' -ErrorAction 'SilentlyContinue' | Select-Object -First 1;
if ($wdbName -and $env:COMPUTERNAME -ne $wdbName) { Rename-Computer -NewName $wdbName -Force -ErrorAction 'SilentlyContinue'; }`);
  }
}

/**
 * deploymentRuns: whether this package runs the deployment (which switches deployment-only sign-in
 * off at its end). Without one, deploymentOnly behaves exactly like firstLogonOnly, so automatic
 * sign-in never outlives the setup.
 */
export function modify(ctx: GenContext, deploymentRuns = true): void {
  const a = ctx.profile.accounts;
  const mode = a.autoLogon === 'deploymentOnly' && !deploymentRuns ? 'firstLogonOnly' : a.autoLogon;
  const shell = ctx.component('oobeSystem', 'Microsoft-Windows-Shell-Setup');
  const autoLogon = child(shell, 'AutoLogon')!;
  const userAccounts = child(shell, 'UserAccounts')!;
  const hideOnline = child(child(shell, 'OOBE')!, 'HideOnlineAccountScreens')!;

  if (a.accountMode !== 'unattendedLocal') {
    remove(shell, autoLogon);
    remove(shell, userAccounts);
    if (a.accountMode === 'interactiveLocal') hideOnline.children = [{ kind: 'text', value: 'true' }];
    return;
  }

  hideOnline.children = [{ kind: 'text', value: String(a.hideOnlineAccountScreens) }];
  const { username, displayName } = ctx.identity;

  if (a.autoLogon !== 'none') {
    const count = mode === 'deploymentOnly' ? DEPLOYMENT_LOGON_COUNT : 1;
    autoLogon.children.push(leaf('Username', username), leaf('Enabled', 'true'), leaf('LogonCount', String(count)));
    passwordElement(autoLogon, 'Password', a.password, a.obscurePasswords, a.noInitialPassword);
    const winlogon = "'Registry::HKLM\\SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion\\Winlogon'";
    if (mode === 'deploymentOnly') {
      // Schema 12: Windows Setup's counted sign-in carries the deployment across its restarts; the
      // deployment switches it off at its end (Complete-Deployment, or the recovery and guard tasks).
    } else if (mode === 'firstLogonOnly') {
      ctx.seq.firstLogon.append(`Set-ItemProperty -LiteralPath ${winlogon} -Name 'AutoLogonCount' -Type 'DWord' -Force -Value 0;`);
    } else {
      // Persistent: Windows decrements AutoLogonCount and disables auto-logon at zero. Removing the
      // counter and restating the Winlogon values keeps it on. Only allowed with an empty password,
      // so DefaultPassword never holds a secret.
      ctx.seq.firstLogon.append(`Remove-ItemProperty -LiteralPath ${winlogon} -Name 'AutoLogonCount' -Force -ErrorAction 'SilentlyContinue';
Set-ItemProperty -LiteralPath ${winlogon} -Name 'AutoAdminLogon' -Type 'String' -Value '1' -Force;
Set-ItemProperty -LiteralPath ${winlogon} -Name 'DefaultUserName' -Type 'String' -Value '${username.replace(/'/g, "''")}' -Force;
Set-ItemProperty -LiteralPath ${winlogon} -Name 'DefaultDomainName' -Type 'String' -Value $env:COMPUTERNAME -Force;
Set-ItemProperty -LiteralPath ${winlogon} -Name 'DefaultPassword' -Type 'String' -Value '' -Force;`);
    }
  }

  const local = el('LocalAccount');
  setAttr(local, 'action', 'add', NS.wcm, 'wcm');
  local.children.push(leaf('Name', username), leaf('DisplayName', displayName), leaf('Group', a.accountGroup));
  passwordElement(local, 'Password', a.password, a.obscurePasswords, a.noInitialPassword);
  append(userAccounts, el('LocalAccounts', NS.unattend, [local]));
}

/** Lockout and password-expiration policies (upstream LockoutModifier, PasswordExpirationModifier). */
export function modifyPolicies(ctx: GenContext): void {
  const a = ctx.profile.accounts;
  if (a.lockoutMode === 'disabled') ctx.seq.specialize.append('net.exe accounts /lockoutthreshold:0;');
  if (a.lockoutMode === 'custom') {
    ctx.seq.specialize.append(`net.exe accounts /lockoutthreshold:${a.lockoutThreshold} /lockoutduration:${a.lockoutDuration} /lockoutwindow:${a.lockoutWindow};`);
  }
  if (a.passwordExpirationMode === 'unlimited') ctx.seq.specialize.append('net.exe accounts /maxpwage:UNLIMITED;');
  if (a.passwordExpirationMode === 'custom') ctx.seq.specialize.append(`net.exe accounts /maxpwage:${a.maxPasswordAge};`);
}

/** Deletes files that may hold secrets at first logon (upstream DeleteModifier). */
export function modifyDeleteSensitive(ctx: GenContext): void {
  if (ctx.profile.setup.keepSensitiveFiles) return;
  ctx.seq.firstLogon.append(`Remove-Item -LiteralPath @(
	'C:\\Windows\\Panther\\unattend.xml';
	'C:\\Windows\\Panther\\unattend-original.xml';
	'C:\\Windows\\Setup\\Scripts\\Wifi.xml';
) -Force -ErrorAction 'SilentlyContinue' -Verbose;`);
}
