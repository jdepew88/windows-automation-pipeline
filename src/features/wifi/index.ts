import type { GenContext } from '../../engine/context';
import type { SettingDef } from '../../engine/settings/types';
import type { Profile } from '../../engine/schema/profile';
import type { Issue } from '../../engine/validation/issues';
import wifiScript from './Add-WifiProfile.ps1?raw';
import { parseXml } from '../../engine/xml/parse';
import { serializeFragment } from '../../engine/xml/serialize';
import { child, el, leaf, textContent, type XElement } from '../../engine/xml/tree';

export const WLAN_NS = 'http://www.microsoft.com/networking/WLAN/profile/v1';
const WLAN_NS_V4 = 'http://www.microsoft.com/networking/WLAN/profile/v4';

const params = (p: Profile) => p.wifi.mode === 'parameters';

export const settings: SettingDef[] = [
  {
    path: 'wifi.connection',
    section: 'wifi',
    label: 'How will this computer connect to the internet during installation?',
    control: 'radio',
    // Schema 18: choosing Wi-Fi reveals the network fields at once (the same rule as Quick Deployment).
    apply: (p, v) => setConnection(p, v as Profile['wifi']['connection']),
    choices: [
      { value: 'ethernet', label: 'Ethernet (a working wired connection is expected during the deployment)' },
      { value: 'wifi', label: 'Wi-Fi (network name and password below)' },
      { value: 'offline', label: 'No network / configure later' },
      { value: 'unspecified', label: 'Not answered' },
    ],
    description:
      'Separate from the account: the local account is created the same way with Ethernet, Wi-Fi or no network. Windows Update, driver downloads, Office and online applications need a connection; without one they wait for the network and are reported, never shown as done.',
    applicability: 'All',
    stages: ['oobeSystem'],
    mapping: 'Ethernet / no network: Wi-Fi page hidden in OOBE (HideWirelessSetupInOOBE). Wi-Fi: the network below (WLAN profile).',
    advanced: false,
    verification: 'documented',
  },
  {
    path: 'wifi.mode',
    section: 'wifi',
    label: 'Wi-Fi during setup',
    control: 'radio',
    choices: [
      { value: 'skip', label: 'Skip the network page in OOBE (owner default)' },
      { value: 'interactive', label: 'Show the network page in OOBE and connect interactively (Windows Setup waits for a person)' },
      { value: 'parameters', label: 'Configure a network from SSID and password' },
      { value: 'profileXml', label: 'Import a WLAN profile XML (netsh wlan export profile)' },
    ],
    description:
      'Credentials entered here are written in plain text into the answer file and are never saved in the owner profile. Exported profiles leave them out by default.',
    applicability: 'Devices with a Wi-Fi adapter supported by inbox drivers',
    risk: 'SSID/password modes put the Wi-Fi key in the answer file. It is deleted from disk at first logon unless "Keep sensitive files" is on.',
    stages: ['oobeSystem', 'specialize'],
    mapping:
      'oobeSystem › Shell-Setup › OOBE/HideWirelessSetupInOOBE (false = interactive; true = skip, and also with a Wi-Fi profile, so OOBE never waits on the network page). Profiles: embedded Wifi.xml and Add-WifiProfile.ps1. Specialize waits for WlanSvc, checks for a Wi-Fi adapter with a driver and runs netsh wlan add profile … user=all [connect]; without an adapter it retries once at the first sign-in. Result (no key): C:\\ProgramData\\WindowsDeploymentBuilder\\Network\\wifi-result.json.',
    advanced: false,
    verification: 'upstream-tested',
  },
  {
    path: 'wifi.ssid',
    section: 'wifi',
    label: 'Network name (SSID)',
    control: 'text',
    description: '1–32 bytes. Any characters, including spaces, quotes and non-Latin letters: the exact bytes are written as hex.',
    applicability: 'All',
    stages: ['specialize'],
    mapping: 'WLANProfile/name, SSIDConfig/SSID/name and hex',
    advanced: false,
    visibleWhen: params,
    verification: 'upstream-tested',
  },
  {
    path: 'wifi.authentication',
    section: 'wifi',
    label: 'Authentication',
    control: 'radio',
    choices: [
      { value: 'WPA2PSK', label: 'WPA2-Personal (AES)' },
      { value: 'WPA3SAE', label: 'WPA3-Personal (SAE, with WPA2 transition)' },
      { value: 'open', label: 'Open (no password)' },
    ],
    description: '',
    applicability: 'WPA3 requires a WPA3-capable adapter and driver',
    stages: ['specialize'],
    mapping: 'MSM/security/authEncryption/authentication + encryption',
    advanced: true,
    visibleWhen: params,
    verification: 'upstream-tested',
  },
  {
    path: 'wifi.password',
    section: 'wifi',
    label: 'Wi-Fi password',
    control: 'password',
    description: '8–63 characters.',
    applicability: 'All',
    risk: 'Stored in plain text in the answer file.',
    stages: ['specialize'],
    mapping: 'MSM/security/sharedKey/keyMaterial (protected=false)',
    advanced: false,
    visibleWhen: (p) => params(p) && p.wifi.authentication !== 'open',
    verification: 'upstream-tested',
  },
  {
    path: 'wifi.passwordConfirm',
    section: 'wifi',
    label: 'Confirm the Wi-Fi password',
    control: 'password',
    description: 'Type the password again; it must match exactly. A mistyped password would leave the computer offline, so the package is not generated until both match.',
    applicability: 'All',
    stages: ['specialize'],
    mapping: 'Checked here only; never written to the answer file',
    advanced: false,
    visibleWhen: (p) => params(p) && p.wifi.authentication !== 'open',
    verification: 'documented',
  },
  {
    path: 'wifi.nonBroadcast',
    section: 'wifi',
    label: 'Connect even if the network is not broadcasting',
    control: 'checkbox',
    description: '',
    applicability: 'All',
    stages: ['specialize'],
    mapping: 'SSIDConfig/nonBroadcast = true',
    advanced: true,
    visibleWhen: params,
    verification: 'upstream-tested',
  },
  {
    path: 'wifi.connectAutomatically',
    section: 'wifi',
    label: 'Connect automatically',
    control: 'checkbox',
    description: '',
    applicability: 'All',
    stages: ['specialize'],
    mapping: 'connectionMode = auto, followed by netsh wlan connect',
    advanced: true,
    visibleWhen: params,
    verification: 'upstream-tested',
  },
  {
    path: 'wifi.profileXml',
    section: 'wifi',
    label: 'WLAN profile XML',
    control: 'textarea',
    placeholder: '<WLANProfile xmlns="http://www.microsoft.com/networking/WLAN/profile/v1"> … </WLANProfile>',
    description: 'Export one with: netsh wlan export profile name="MyNet" key=clear',
    applicability: 'All',
    risk: 'Exports made with key=clear contain the password.',
    stages: ['specialize'],
    mapping: 'Embedded C:\\Windows\\Setup\\Scripts\\Wifi.xml',
    advanced: true,
    visibleWhen: (p) => p.wifi.mode === 'profileXml',
    verification: 'upstream-tested',
  },
];

const utf8Length = (s: string) => new TextEncoder().encode(s).length;

function hex(s: string): string {
  return [...new TextEncoder().encode(s)].map((b) => b.toString(16).padStart(2, '0').toUpperCase()).join('');
}

interface WifiProfile {
  doc: XElement;
  name: string;
  connectAutomatically: boolean;
}

function profileFromXml(xml: string): WifiProfile | string {
  const r = parseXml(xml);
  if (!r.root) return `WLAN profile XML is not well-formed: ${r.errors[0]}`;
  const root = r.root;
  if (root.name !== 'WLANProfile' || root.ns !== WLAN_NS) return `Root element must be <WLANProfile xmlns="${WLAN_NS}">.`;
  const name = child(root, 'name');
  const ssid = child(child(root, 'SSIDConfig') ?? root, 'SSID');
  if (!name || textContent(name).trim() === '') return 'WLAN profile must contain a <name>.';
  if (!ssid || (!child(ssid, 'name') && !child(ssid, 'hex'))) return 'WLAN profile must contain SSIDConfig/SSID/name or hex.';
  if (!child(root, 'MSM')) return 'WLAN profile must contain an <MSM> security section.';
  const mode = child(root, 'connectionMode');
  return { doc: root, name: textContent(name).trim(), connectAutomatically: mode ? textContent(mode).trim() === 'auto' : false };
}

/** Hex PSK (64 hex digits) instead of a passphrase. */
const HEX_KEY = /^[0-9a-fA-F]{64}$/;

/**
 * The WLAN profile name is only a local label: the network is matched by SSIDConfig/SSID/hex,
 * which carries the exact UTF-8 bytes. A name that netsh could mangle (quotes, non-ASCII) is
 * replaced by a stable ASCII label, so SSIDs with any characters work.
 */
export function wlanProfileName(ssid: string): string {
  return /^[\x20-\x7e]+$/.test(ssid) && !ssid.includes('"') && ssid.trim() === ssid ? ssid : `WiFi-${hex(ssid).slice(0, 12)}`;
}

function profileFromParameters(w: Profile['wifi']): WifiProfile {
  const ns = WLAN_NS;
  const name = wlanProfileName(w.ssid);
  const ssidConfig = el('SSIDConfig', ns, [el('SSID', ns, [leaf('hex', hex(w.ssid), ns), leaf('name', w.ssid, ns)])]);
  if (w.nonBroadcast) ssidConfig.children.push(leaf('nonBroadcast', 'true', ns));
  const auth = el('authEncryption', ns, [
    leaf('authentication', w.authentication === 'open' ? 'open' : w.authentication, ns),
    leaf('encryption', w.authentication === 'open' ? 'none' : 'AES', ns),
    leaf('useOneX', 'false', ns),
  ]);
  if (w.authentication === 'WPA3SAE') auth.children.push(leaf('transitionMode', 'true', WLAN_NS_V4));
  const security = el('security', ns, [auth]);
  if (w.authentication !== 'open') {
    security.children.push(el('sharedKey', ns, [leaf('keyType', HEX_KEY.test(w.password) ? 'networkKey' : 'passPhrase', ns), leaf('protected', 'false', ns), leaf('keyMaterial', w.password, ns)]));
  }
  const doc = el('WLANProfile', ns, [
    leaf('name', name, ns),
    ssidConfig,
    leaf('connectionType', 'ESS', ns),
    leaf('connectionMode', w.connectAutomatically ? 'auto' : 'manual', ns),
    el('MSM', ns, [security]),
  ]);
  return { doc, name, connectAutomatically: w.connectAutomatically };
}

export const NO_NETWORK_TITLE = 'No internet connection configured';
export const NO_NETWORK_WARNING =
  'This deployment does not include Wi-Fi credentials, and you have not indicated that Ethernet will be available. Windows may require manual network configuration during setup if automatic OOBE bypass is unsuccessful. Windows Update, driver downloads, Office installation, and online application installation will need an internet connection.';

/** Schema 12: what the deployment expects for the network (the review's Connectivity line). */
export type NetworkReadiness = 'ethernet' | 'wifi' | 'offline';
export function networkReadiness(p: Profile): NetworkReadiness {
  if (p.wifi.connection === 'ethernet') return 'ethernet';
  if (p.wifi.mode === 'parameters' || p.wifi.mode === 'profileXml') return 'wifi';
  return 'offline';
}
export const NETWORK_READINESS_LABEL: Record<NetworkReadiness, string> = {
  ethernet: 'Ethernet expected',
  wifi: 'Wi-Fi configured',
  offline: 'Offline / manual connection required',
};

/** Quick and the Network page: choosing the connection sets the Wi-Fi mode that matches it. */
export function setConnection(p: Profile, connection: Profile['wifi']['connection']): void {
  p.wifi.connection = connection;
  if (connection === 'wifi') {
    if (p.wifi.mode !== 'parameters' && p.wifi.mode !== 'profileXml') p.wifi.mode = 'parameters';
  } else if (connection === 'ethernet' || connection === 'offline') {
    // An unattended OOBE must not stop on the Wi-Fi page; a wired connection needs no page.
    p.wifi.mode = 'skip';
  }
}

export function validate(p: Profile, issues: Issue[]): void {
  const w = p.wifi;
  const redacted = p.redactedSecrets ?? [];
  if (redacted.includes('wifi.profileXml') && w.mode === 'profileXml' && w.profileXml === '') {
    issues.push({ severity: 'error', path: 'wifi.profileXml', message: 'This profile was saved without its Wi-Fi profile XML (it contained the network key). Paste it again, or choose another connection.' });
  }
  if (networkReadiness(p) === 'offline') issues.push({ severity: 'warning', path: 'wifi.connection', message: `${NO_NETWORK_TITLE}: ${NO_NETWORK_WARNING}` });
  if (w.mode === 'interactive') {
    issues.push({ severity: 'warning', path: 'wifi.mode', message: `Windows Setup will stop at the network page ("Let's connect you to a network") until someone connects or chooses "I don't have internet". Choose Ethernet, Wi-Fi or "No network" for an unattended setup.` });
  }
  if (w.connection === 'wifi' && w.mode === 'skip') {
    issues.push({ severity: 'error', path: 'wifi.mode', message: 'Wi-Fi is the chosen connection, but no network is configured: enter the network name and password, or choose Ethernet or "No network".' });
  } else if (w.connection === 'wifi' && w.mode === 'interactive') {
    issues.push({ severity: 'warning', path: 'wifi.mode', message: 'Wi-Fi is the chosen connection, but no network is configured here: Windows Setup waits on its network page for a person.' });
  }
  const err = (path: string, message: string) => issues.push({ severity: 'error', path, message });
  if (w.mode === 'parameters') {
    const len = utf8Length(w.ssid);
    if (len === 0) err('wifi.ssid', 'Enter the Wi-Fi network name (SSID). SSID must be 1–32 bytes long.');
    else if (len > 32) err('wifi.ssid', `SSID must be 1–32 bytes long (this one is ${len} bytes in UTF-8).`);
    if (w.authentication !== 'open') {
      if (w.password === '') err('wifi.password', redacted.includes('wifi.password') ? 'This profile was saved without its Wi-Fi password. Enter it again, or choose Ethernet or "No network".' : 'Enter the Wi-Fi password, or choose "Open (no password)". WPA2/WPA3 passwords must be 8–63 printable ASCII characters.');
      else if (!HEX_KEY.test(w.password) && (w.password.length < 8 || w.password.length > 63 || /[^\x20-\x7e]/.test(w.password))) {
        err('wifi.password', 'WPA2/WPA3 passwords must be 8–63 printable ASCII characters (or a 64-digit hexadecimal key).');
      }
      if (w.password !== '') {
        if (w.passwordConfirm === '') err('wifi.passwordConfirm', 'Type the Wi-Fi password a second time to confirm it.');
        else if (w.passwordConfirm !== w.password) err('wifi.passwordConfirm', 'The two Wi-Fi passwords do not match. They must be identical (upper and lower case count).');
      }
    }
  }
  if (w.mode === 'profileXml') {
    const r = profileFromXml(w.profileXml);
    if (typeof r === 'string') err('wifi.profileXml', r);
    else if (r.name.includes('"')) err('wifi.profileXml', 'Profile names containing double quotes are not supported.');
  }
  if ((w.mode === 'parameters' && w.authentication !== 'open') || (w.mode === 'profileXml' && /keyMaterial/i.test(w.profileXml))) {
    issues.push({ severity: 'warning', path: 'wifi.mode', message: 'The generated answer file (and the deployment ZIP) will contain the Wi-Fi password in plain text. Store it like a password: anyone with the USB drive or the ZIP can read it.' });
  }
}

export function modify(ctx: GenContext): void {
  const w = ctx.profile.wifi;
  const oobe = child(ctx.component('oobeSystem', 'Microsoft-Windows-Shell-Setup'), 'OOBE')!;
  const hide = child(oobe, 'HideWirelessSetupInOOBE')!;
  if (w.mode === 'interactive') {
    hide.children = [{ kind: 'text', value: 'false' }];
    return;
  }
  if (w.mode === 'skip') {
    hide.children = [{ kind: 'text', value: 'true' }];
    return;
  }
  // Schema 14 (OOBE fix): the network page stays hidden with a Wi-Fi profile too. Specialize has
  // already added (and connected) the profile; without a Wi-Fi driver at that point the page used to
  // appear and stop the unattended setup. The first sign-in retries the profile either way.
  hide.children = [{ kind: 'text', value: 'true' }];
  const profile = w.mode === 'parameters' ? profileFromParameters(w) : (profileFromXml(w.profileXml) as WifiProfile);
  const xmlFile = ctx.embedFile('Wifi.xml', serializeFragment(profile.doc));
  // Phase 4.3: Add-WifiProfile.ps1 checks for the WLAN service and a Wi-Fi adapter with a driver,
  // adds the profile, records a result without the key and retries once at the first sign-in
  // (before the sensitive-file cleanup deletes Wifi.xml) if specialize had no adapter yet.
  const script = ctx.embedFile('Add-WifiProfile.ps1', wifiScript);
  const args = `-ProfilePath '${xmlFile}'${profile.connectAutomatically ? ' -Connect' : ''}`;
  ctx.seq.specialize.append(`& '${script}' -Stage Specialize ${args};`);
  ctx.seq.firstLogon.append(`& '${script}' -Stage FirstLogon ${args};`);
}
