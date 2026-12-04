# Startup Application Cleanup 1.0.0: rules

Engine: `src/engine/startup/scripts/Invoke-StartupCleanup.ps1`. Rules: `src/engine/startup/rules/startup-rules.json`
(version 1.1.0). Contracts: [contracts.md](contracts.md).

**Principle (owner decision):** every startup entry is **ordinary and disabled** unless a rule below shows
that it is genuinely necessary. An application is never kept because of its category (security,
authentication, backup, hardware, networking, productivity). Disabling never deletes anything: the user
re-enables an entry in Settings > Apps > Startup or Task Manager > Startup apps.

## 1. Sources and how an entry is disabled

| Source (`entries[].source`) | Where it is read | How it is disabled |
| --- | --- | --- |
| `Run` (machine) | `HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Run` | `HKLM\...\Explorer\StartupApproved\Run` |
| `Run32` (machine) | `HKLM\SOFTWARE\WOW6432Node\...\Run` | `HKLM\...\Explorer\StartupApproved\Run32` |
| `Run` (user) | `<user hive>\Software\...\Run` | `<user hive>\...\Explorer\StartupApproved\Run` |
| `StartupFolder` (machine / user) | All-users Startup folder; the user's Startup folder (`User Shell Folders\Startup`, else `<profile>\AppData\Roaming\...\Startup`) | `StartupApproved\StartupFolder` (HKLM / user hive), value name = file name (`Greenshot.lnk`). **The file stays.** |
| `PackagedTask` (user) | `<user classes hive>\Local Settings\Software\Microsoft\Windows\CurrentVersion\AppModel\SystemAppData\<PackageFamily>\<TaskId>` value `State` | `State` = 1 (disabled by the user) |
| `ScheduledTask` | Tasks with a logon trigger outside `\Microsoft\` | Reported only; disabled only by a `logonTasks.disable` rule (none shipped) |
| `RunOnce` | HKLM (64/32-bit) and user `RunOnce` | Never: reported only |
| `PolicyRun` | `...\Policies\Explorer\Run` (HKLM and user) | Never: reported only (set by policy) |

The StartupApproved value Task Manager writes, and the cleanup writes: **`03 00 00 00` + 8-byte FILETIME
(UTC, little-endian)**, 12 bytes. Read rule: value absent or first byte even (`02 ...`) = enabled; first byte
odd (`03 ...`) = disabled; a value that is not binary = `reportOnly` (never overwritten).

Packaged task `State` values:

| State | Meaning | Cleanup |
| --- | --- | --- |
| 2 | enabled | set to 1 |
| 1 | disabled by the user | `alreadyDisabled` |
| 0 | disabled (the app's default) | `alreadyDisabled` |
| 4 | disabled by policy (owner's table; the WinRT `StartupTaskState` enum calls 3 "DisabledByPolicy") | `reportOnly` |
| 5 | enabled by policy (owner's table; WinRT enum value 4 = "EnabledByPolicy") | `reportOnly` |
| any other | unknown / policy | `reportOnly` |

Only state 2 is ever written, so the two numberings cannot cause a wrong write. Subkeys of
`SystemAppData` without a DWORD `State` value are not startup tasks and are ignored.

**Never touched:** Windows services, device drivers, `\Microsoft\` scheduled tasks (not even listed),
Winlogon (`Shell`, `Userinit`), Active Setup, shell extensions, `RunOnce`, policy Run keys, the `Run` values
themselves, any file. The write guard (`Assert-WscWriteAllowed`) refuses any registry write that is not a
`StartupApproved\Run|Run32|StartupFolder` value of HKLM or of the target user's hive, or a packaged-task
`State` value of the target user's classes hive.

## 2. Decision order (first match wins; `entries[].rule` records it)

1. **Source**: `RunOnce` -> `source:RunOnce`; `PolicyRun` -> `source:PolicyRun`; packaged task in a policy
   state -> `source:policy`; StartupApproved value of an unexpected type -> `source:unexpectedValue`;
   a source that could not be read (user hive unavailable) -> placeholder entry, result `skipped`.
   All `reportOnly`.
2. **WDB components** (`wdbPattern`: `WindowsDeploymentBuilder|Windows Deployment Builder` in the value
   name, command, executable path or task path) -> `essential`, rule `wdb`.
3. **Configuration exceptions** (`exceptions[]`, normalized: letters and digits, case-insensitive) compared
   with the matching rule's id and catalogId, the entry's catalog id, the application name, the display
   name and the value / file name -> `essential`, rule `exception:<text>`.
4. **Logon scheduled tasks**: updater pattern (`logonTasks.updaterPattern` on task path+name and action file)
   -> `essential` (`updater-task`, never touched); a `logonTasks.disable` rule (task name pattern, optional
   path pattern and action file) -> `ordinary` (`task:<id>`); an essential application rule -> `essential`;
   anything else -> `reportOnly` (`source:ScheduledTask`).
5. **Application rules** (`rules[]`, file order): the first rule whose identity matches and whose
   `requiresInstalled` product (if any) is installed -> its classification, rule `rule:<id>`.
6. **Registered antivirus without a rule** (rule `securityCenter`, `essential`): Windows Security Center
   lists the product (other than Microsoft Defender) and the entry's executable is in the product's vendor
   folder (the first folder below Program Files, Program Files (x86) or ProgramData of the product's signed
   executable, e.g. `\Trend Micro\`, `\Webroot\`), or the file's company name (legal suffixes removed)
   starts the product name (`McAfee, LLC` / `McAfee VirusScan(R)`). Reason: "Registered antivirus product".
   Application rules come first, so `SUPERAntiSpyware` stays ordinary.
7. **Driver package helper** (rule `driverPackage`, `essential`): the executable runs from
   `\System32\DriverStore\` or `\System32\drivers\` (a component of an installed device driver).
8. **Catalog** (configuration `catalog[]`) -> `ordinary`, rule `catalog:<id>`, application = catalog
   display name.
9. Otherwise `ordinary`, rule `default`. When an antivirus rule matched a product that is not installed,
   the reason says so ("Rule 'avast' (Avast) matches, but Avast is not installed.").

### Rule fields

| Field | Meaning |
| --- | --- |
| `id`, `app`, `classification` (`essential`/`ordinary`), `group`, `reason` | Required (`reason` is copied to the report) |
| `exe` | File names of the executable (exact, case-insensitive) |
| `commandPattern` | Regex on the whole command line |
| `packageFamilyPattern` | Regex on the package family name (packaged tasks) |
| `pathPattern`, `argumentsPattern` | Narrow a match: regex on the executable path / the arguments |
| `publisherPattern` | Narrows a match only when the file's company name is known |
| `requiresInstalled` | Regex on installed programs (Uninstall `DisplayName`, HKLM 64/32-bit and the user) and Windows Security Center antivirus products (`"<name> (Windows Security Center)"`) |
| `note` | Report note; `{app}` is replaced (used for the sync clients) |
| `catalogId`, `sources` | Optional: catalog id when it differs from `id`; restrict to sources |

A rule must have an identity (`exe`, `commandPattern` or `packageFamilyPattern`): keyword-only rules are
rejected when the rules are loaded. Catalog matching is by **equality** of normalized names (value name,
Startup file name, the last segment of a package family, the executable name) with the catalog's
`detectNames`, `displayName`, `id` and the last segment of `packageIdentifier` (4+ characters); the only
prefix match is an executable name that starts with a 5+ character catalog name (`GoogleDriveFS` /
`googledrive`). Catalog matches only name entries and feed exceptions; they never preserve anything.

## 3. Essential rules (preserved) and the evidence

| Rule | Executables | Why it is necessary |
| --- | --- | --- |
| `windows-security` | `SecurityHealthSystray.exe`, `MSASCuiL.exe`, `MSASCui.exe` | Windows Security notification icon (Defender status and alerts) |
| `windows-text-input` | `ctfmon.exe` | Input methods, touch keyboard, handwriting |
| `windows-speech-recognition` | `sapisvr.exe` | Accessibility (Windows Speech Recognition) |
| `accessibility-windows` | `Narrator.exe`, `Magnify.exe`, `osk.exe`, `AtBroker.exe`, `VoiceAccess.exe` | Accessibility |
| `accessibility-screen-readers` | `nvda.exe`, `nvda_slave.exe`, `jfw.exe`, `ZoomText.exe`, `Fusion.exe`, `natspeak.exe`, `dragonbar.exe` | Accessibility (NVDA, JAWS, ZoomText/Fusion, Dragon) |
| `bitdefender-free`, `eset`, `avg`, `avast`, `avira`, `malwarebytes`, `norton`, `mcafee`, `kaspersky` | The product's own UI/protection executables, under the product's folder (`pathPattern`) | **Only when the product is installed** (`requiresInstalled`). Microsoft Defender has no third-party entry: it is covered by `windows-security`. |
| `realtek-audio` | `RtkAudUService64.exe`, `RtkAudUService.exe`, `RAVCpl64.exe`, `RAVBg64.exe`, `RtkNGUI64.exe` | The Realtek driver's user-session part: jack detection, effects and device settings at sign-in (DCH: `RtkAudUService`; legacy HD Audio Manager: `RAVCpl64`/`RAVBg64`/`RtkNGUI64`) |
| `waves-maxxaudio` | `WavesSvc64.exe` | Dell/Waves audio driver helper: headset jack detection, speaker tuning |
| `synaptics-touchpad`, `elan-touchpad`, `alps-touchpad` | `SynTPEnh.exe`, `SynTPHelper.exe`; `ETDCtrl.exe`, `ETDCtrlHelper.exe`; `Apoint.exe` | Scrolling, gestures and palm rejection of **non-Precision** touchpads. Precision touchpads are built into Windows and have no startup entry. |
| `wacom-pen` | `Wacom_Tablet.exe`, `Wacom_TabletUser.exe`, `Wacom_TouchUser.exe`, `WacomHost.exe`, `Pen_Tablet.exe`, `Pen_TabletUser.exe` | Pen pressure, buttons and touch (the Wacom services are never touched anyway) |
| `vm-guest-tools` | `vmtoolsd.exe` (`-n vmusr`), `VBoxTray.exe` | Virtual hardware: display resizing, clipboard (test deployments in VMs) |
| `asus-smart-gesture` | `AsusTPLoader.exe`, `AsusTPCenter.exe`, `AsusTPHelper.exe` | ASUS Smart Gesture touchpad scrolling and gestures |
| `conexant-audio`, `idt-audio`, `dolby-audio` | `SmartAudio.exe`, `SmartAudio3.exe`, `CxAudMsg64.exe`, `CxAudMsg32.exe`; `sttray64.exe`, `sttray.exe`; `DolbyDAX2TrayIcon.exe`, `DolbyDAX3TrayIcon.exe`, `DAX3API.exe` | Audio driver helpers: jack detection, microphone/speaker modes, speaker tuning |
| `asus-atk-hotkeys` | `HControl.exe`, `HControlUser.exe`, `ATKOSD2.exe` | Function keys of ASUS laptops (brightness, volume, wireless) |
| `adobe-acrobat-updater`, `adobe-aam-updater`, `java-updater`, `google-updater`, `edge-updater`, `onedrive-updater` | `AdobeARM.exe`, `UpdaterStartupUtility.exe` (under `\Adobe\`), `jusched.exe`, `GoogleUpdate.exe` / `\Google\GoogleUpdater\`, `MicrosoftEdgeUpdate.exe`, `OneDriveStandaloneUpdater.exe` | Security update mechanisms: never touched |

### Display helpers (Intel / AMD / NVIDIA): none is essential

| Helper | Classification | Reason |
| --- | --- | --- |
| Intel `igfxtray.exe` (tray icon), `hkcmd.exe` (hotkeys), `igfxpers.exe` (legacy persistence), `IntelGraphicsSoftware.exe` | ordinary (`intel-graphics-tray`) | The display driver works without them; Windows keeps the display layout itself; only custom profiles made in the legacy Intel panel depend on `igfxpers`. The Intel services are not startup entries. |
| NVIDIA `NvBackend.exe`, `nvtray.exe`, `NVIDIA Share.exe`, `NvTmRep.exe`, `NvCpl.dll,NvStartup`, ShadowPlay | ordinary (`nvidia-tray`) | GeForce Experience / legacy control-panel helpers; `NVDisplay.Container` is a service and is never touched |
| AMD `RadeonSoftware.exe`, `cnext.exe`, `AMDRSSrcExt.exe`, `AMDRSServ.exe` | ordinary (`amd-radeon-software`) | Radeon Software interface; the AMD services are never touched. AMD's `StartCN` logon task is reported only. |

**To confirm on hardware** (physical-test.md): a laptop whose function keys or touchpad gestures stop working
after the cleanup means a helper is missing from the hardware rules.

## 4. Ordinary rules (disabled; they name the application and give the reason)

| Rule | Executables / identity | Note |
| --- | --- | --- |
| `discord` | `Discord.exe`; `\Discord\Update.exe --processStart Discord.exe` (user launcher **and** the machine-level bootstrap) | |
| `teams` | `ms-teams.exe`, `msteams.exe`; `\Microsoft\Teams\Update.exe --processStart`; `\Teams Installer\Teams.exe` (machine-wide installer bootstrap); packages `MSTeams_8wekyb3d8bbwe`, `MicrosoftTeams_8wekyb3d8bbwe` | |
| `slack`, `zoom`, `webex` | `slack.exe` (+ Store package), `Zoom.exe`, `CiscoCollabHost.exe`, `CiscoWebexStart.exe`, `ptoneclk.exe`, ... | |
| `steam`, `epic`, `gog-galaxy`, `ea-app`, `ubisoft-connect` | `steam.exe`, `EpicGamesLauncher.exe`, `GalaxyClient.exe`, `EADesktop.exe`, `UbisoftConnect.exe` / `upc.exe` | |
| `box-drive`, `google-drive`, `onedrive`, `dropbox` | `Box.exe`, `GoogleDriveFS.exe`, `OneDrive.exe`, `Dropbox.exe` | Sync note: "Automatic synchronization resumes when you start <app> or re-enable it in Settings > Apps > Startup." The OneDrive updater task is not touched. |
| `keepassxc`, `1password` | `KeePassXC.exe`; `1Password.exe` (+ Store package) | |
| `adobe-creative-cloud` | `Creative Cloud.exe`, `Adobe Desktop Service.exe`, `CCLibrary.exe` | The CC desktop interface; Adobe apps start it when they need licensing/sync |
| `adobe-ccx-process` | `CCXProcess.exe` | Creative Cloud Experience: in-app content/tutorial panels, started by the CC apps when needed; not an updater |
| `adobe-genuine-invoker` | `AGCInvokerUtility.exe`, `\AdobeGCClient\` | Adobe Genuine Service invoker: a licence integrity check, not an updater, not needed for the apps to run; the AGS service and its scheduled task are not touched |
| `adobe-acrotray` | `acrotray.exe`, `reader_sl.exe` | Acrobat tray / speed launcher |
| `autodesk-access` | `AdskAccessUIHost.exe`, `AdskIdentityManager.exe`, `AdAppMgr.exe`, `AutodeskDesktopApp.exe` | Autodesk services are not touched |
| `itunes`, `spotify`, `unigetui`, `docker-desktop`, `ollama`, `kde-connect`, `greenshot`, `sharex`, `phone-link` | `iTunesHelper.exe`, `Spotify.exe` (+ Store), `UniGetUI.exe`/`WingetUI.exe`, `Docker Desktop.exe`, `ollama app.exe`, `kdeconnect-indicator.exe` (+ Store), `Greenshot.exe`, `ShareX.exe` (+ Store), `Microsoft.YourPhone` | |
| `superantispyware` | `SUPERAntiSpyware.exe`, `SASTray.exe` | On-demand scanner, **not** real-time protection: never preserved |
| `corsair-icue`, `logitech-g-hub`, `razer-synapse`, `armoury-crate`, `steelseries-gg` | `iCUE.exe`, `iCUE Launcher.exe`, `lghub.exe`, `RazerCentral.exe`, `Razer Synapse 3.exe`, `RazerAppEngine.exe`, `ArmouryCrate.exe` (+ Store), `SteelSeriesGG.exe` | Gaming peripheral suites are **not** essential |
| `edge-startup-boost` | `msedge.exe` with `--no-startup-window` | Edge pre-loading |

Everything else (tray utilities, VPN clients, download managers, launchers) is `ordinary` by the default
rule. The named rules exist to give the application name and the reason in the report.

## 5. Logon scheduled tasks

`logonTasks.updaterPattern` = `update|updater|upgrade|maintenance|patch|GoogleUpdate|MicrosoftEdgeUpdate|OneDriveStandaloneUpdater|AdobeARM|jusched`
(task path + name and action file): never touched, also not when a `disable` rule names the task
(`Set-WscTaskEnabled` refuses too). `logonTasks.disable` is **empty** in 1.0.0: no UI-launcher task is
disabled until a real inventory shows one (candidate: AMD `StartCN`, Radeon Software at sign-in). A disable
rule: `{ "id", "app", "taskNamePattern", "taskPathPattern"?, "actionExe"?: [...], "reason" }`; the original
task state is backed up and Restore enables the task again.

## 6. Restore equivalence (absent = enabled)

Restore puts a value back only when it still holds what the cleanup wrote; otherwise it is a collision and
is left alone. One equivalence applies: when the backup recorded the value as **absent** and the value now
holds an **enabled** state (first byte even, e.g. `02 ...` after the user re-enabled the entry, or after
`-Restore -All` undid a later run that disabled it again), the value is deleted. Absent and enabled mean the
same to Windows (the entry starts), so this cannot disable anything, and a `-Restore -All` chain ends
exactly at the original absent value instead of reporting a collision.

## 7. Backup folder trust

A new backup root is created SYSTEM + Administrators only. An existing root that others can write is
re-protected when it holds only this engine's backups (folders with `backup.json`) or nothing, with a
warning (exit 10); a root holding anything else is refused **before any change** (exit 20). Restore refuses
an untrusted root and skips an untrusted backup folder or manifest. In `-Simulation` the trust state is
simulated (`untrustedPaths`, log `protectAcl`); the real ACLs are never touched by the tests.

## 8. Changing the rules

Add a rule before the `ordinary` section for anything that must be kept, with the evidence in `reason`
and in this file; run `tests/powershell/StartupCleanup.Tests.ps1`. The rules version is reported
(`rulesVersion`).
