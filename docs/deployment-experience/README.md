# Deployment experience (profile schema 12)

This phase covers:
- device type and touchscreen;
- computer naming;
- the local account and the OOBE bypasses, visible in Basic;
- Ethernet, Wi-Fi or no network;
- temporary sleep prevention;
- the Office page;
- new factory defaults;
- the reusable profile in every ZIP;
- LAN monitor access and revocation.

It was validated by simulation only. See [physical-test.md](physical-test.md) for what still has to be checked on hardware, and [pxe-architecture.md](pxe-architecture.md) for future network deployment.

## Factory defaults (new configurations only)

The defaults come from `Owner-default (3).json`, using only the values the assignment listed:

| Setting | New default |
| --- | --- |
| Start menu pins / taskbar pins | Empty / empty |
| Show hidden files / End Task in the taskbar menu | On / on |
| Delete an empty C:\Windows.old / keep sensitive setup files | On (an existing, non-empty Windows.old is never deleted) / on |
| Local account / hide online account screens / bypass the OOBE network requirement | On / on / on |
| Automatic sign-in | **While the deployment runs, then off** (was "at every start") |
| Prevent sleep during deployment | On |
| Start recommendations and tips | Hidden |
| Device type / touchscreen | Desktop / no |
| Network connection | Not answered: the review warns until Ethernet, Wi-Fi or "no network" is chosen |
| Bloatware | BingSearch, Camera, Clock, Copilot, Cortana, Office365, Outlook, RdpClient, Recall, Solitaire, StickyNotes, ToDo, WindowsMediaPlayer and ZuneMusic are removed. MailCalendar is untouched. |

The 14 bloatware removals use the existing supported mechanisms:
- provisioned AppX removal;
- DISM optional features (Recall, Remote Desktop Connection);
- capability removal (legacy Media Player).

Each item is looked up first, and one that is missing is logged as not installed. Removing both Media Player apps leaves no built-in media player; VLC is in Core Essentials.

The owner file also had the TPM, CPU and Secure Boot bypasses on, a personal Wi-Fi network, Office LTSC 2024 and the name `Joe-Desktop`. These were **not** made factory defaults, because the assignment did not list them.

## Saved profiles (migration 11 → 12)

Every new field is set by the migration, so an older profile is never filled with the new factory defaults:
- device type and touchscreen `unspecified`, so the name stays `<Name>-Computer`;
- Start and File Explorer "hide" options off;
- connection derived from its Wi-Fi mode;
- passwords left out of the reusable profile.

A profile that never recorded one of the changed defaults (because it was saved before the field existed) keeps the earlier default. The one addition is sleep prevention, turned on with a migration note: it changes nothing after the deployment.

Tests prove it:
- an old schema-3 export still generates the Milestone 1 answer file byte for byte;
- the earlier milestone answer files are reproduced exactly when the earlier values are set.

When a profile from an older schema is imported, a **migration report** is shown first, and nothing is replaced until it is accepted.

## Device type, touchscreen and naming

- **Suggested names:** `<name>-Desktop`, `-Laptop` or `-Tablet`, with the name shortened so the total is at most 15 characters (NetBIOS). Examples: `Joe-Laptop`, `Alexand-Desktop`. A typed name is kept when the account name or the device changes.
- **Device recommendations:**
  - Laptop suggests the Laptop profile and keeps location available.
  - Tablet, or "touchscreen: yes", suggests the Touchscreen / 2-in-1 profile.
  - Desktop suggests neither.
- **Changing the device:** it adds or removes only the device profile whose recommendation changed. Applications chosen by hand are never removed.
- **Several computers:** "Use this package for several computers" (`computerNameMode: serial`) names each computer `<prefix><last 4 characters of the BIOS serial number>`, for example `Joe-LT-1A2B`.
  - Without a usable serial number, 4 random hex characters are used.
  - The answer file keeps the suggested name as a fallback.
  - The specialize pass sets the serial-number name.
  - The first sign-in renames the computer if specialize did not take effect; the rename applies at the deployment's next restart.
  - **This needs VM validation.**

## Local account and OOBE

- The account is created by the answer file (`LocalAccounts`). OOBE then skips account creation, so Ethernet, Wi-Fi or no network does not change which account is created. A test checks that the account XML is identical in all three cases.
- `HideOnlineAccountScreens` hides the Microsoft account pages.
- BypassNRO is a second safeguard only: WDB does not rely on it, because Microsoft has been removing it from newer builds.
- **Nothing here is guaranteed from the answer file alone.** OOBE changes between builds, and the VM checks in physical-test.md decide it.
- **Automatic sign-in for the deployment only:**
  - It uses Windows Setup's counted AutoLogon (`LogonCount` 30). WDB writes no password to the registry itself.
  - The deployment switches it off when it finishes, fails, is abandoned or cannot even start (staging failed): `AutoAdminLogon` 0, `AutoLogonCount` and `DefaultPassword` removed.
  - "At every start" (persistent) stays available. It shows a security warning and still requires an empty password.
  - Open question for the VM: whether Setup also stores the password as an LSA secret. Only the registry values are cleared.

## Network

Basic step 1 asks how the computer connects:
- **Ethernet:** no Wi-Fi page is shown.
- **Wi-Fi:** SSID, password, security, hidden network and connect automatically.
- **No network / configure later:** no Wi-Fi page is shown, so an unattended OOBE does not stop on it.

Without Wi-Fi credentials and without Ethernet, the required **No internet connection configured** warning appears:
- under the connection choice;
- on the Advanced Wi-Fi page (as a validation warning);
- in the Final Review, which also shows the state: Ethernet expected, Wi-Fi configured, or Offline / manual connection required;
- as an acknowledgement before the ZIP can be generated.

## Power during the deployment

- **Mechanism:** `scripts/common/DeploymentPower.ps1`, at the start of the deployment:
  1. Records the active power plan and its sleep, hibernate and display values in `Deployment\power.json`.
  2. Activates a **temporary copy** of that plan with idle sleep and idle hibernate off on AC and battery.

  The user's own plan is never edited. Display timeouts, the critical-battery action and thermal protection are unchanged.
- **Restore:** the original plan is made active again, checked, and the copy deleted. This happens at every terminal path:
  - completion, follow-up or failure;
  - the deadline;
  - the minimal-report fallback;
  - a damaged or missing state;
  - an integrity failure;
  - the end of a recovery run.
- **Crash safety:** a SYSTEM `\WindowsDeploymentBuilder\PowerGuard` task (at startup and hourly) restores after a crash, a power loss or an abandoned deployment. It never restores during an intentional restart or a pending resume.
- **If the original plan is gone:** Balanced is used, and the report says exact restoration was unavailable.
- **A plan you choose yourself during the deployment** is kept.
- **Reporting:** the report, the progress window and the monitor show the state ("Deployment power mode active — automatic sleep temporarily disabled.") and the restoration result.
- **Hardware caveat:** on Modern Standby laptops, display-off behaviour must be checked on hardware.

## Office

- **Advanced:** "Microsoft Office Deployment" is its own page, directly before Applications. It holds the product, Office removal and activation (separate from the product).
- **Basic:** the Office card is the first thing in the "Office & applications" step, above the profiles and the catalog.
- **One state for both modes:** they edit the same profile, and there is one Office stage.

## The deployment ZIP

```text
Joe-Desktop-deployment-package.zip   named after the deployment (Output › Deployment name; automatic: the computer name)
├── autounattend.xml                  Windows Setup answer file
├── WindowsDeployment\                the deployment folder (scripts, configuration, recovery, monitoring)
└── Windows-Deployment-Builder.json   the reusable configuration profile
```

The deployment folder keeps its existing name, `WindowsDeployment`, because the runtime, the USB instructions and the offline driver paths refer to it. Renaming it would change working runtime paths for no functional gain.

The profile sits outside that folder, so it never changes the package identity. Importing it gives exactly the same configuration (a test checks this, and the answer file it generates is identical).

Passwords are left out unless "Include the passwords" is chosen under Output:
- the file then lists what was left out (`redactedSecrets`);
- importing it asks for those values again;
- the package cannot be generated until they are entered, or "no password" or another connection is chosen on purpose.

## LAN monitor

- **Default:** this computer only (127.0.0.1).
- **LAN access (opt-in):**
  - It adds one firewall rule (TCP port, Private profile, LocalSubnet), removed when the monitor stops.
  - The package gets `docs/REMOTE-MONITOR.html`, a connection guide with no address and no token.
  - The **Local network access required** caveat is shown wherever LAN access is chosen.
- **Access tokens:**
  - The monitor stays read-only, with a 256-bit token.
  - A link expires 7 days after it was issued and is replaced automatically.
  - Recovery option **L** (`-Action RevokeMonitorAccess`) revokes it at once, and a new link appears in the progress window.
- **Never:** UPnP, port forwarding, Cloudflare exposure, passwords in responses, or any control.
- **Startup:** the monitor starts at the first sign-in (after Windows Setup). If there is no network yet, it answers locally and becomes reachable once a network appears.
