# Final deployment refinements (profile schema 15)

This phase prepares the fourth physical test on the same computer, which runs the full eligible catalog. It builds on PR #11 (schema 14) and keeps its decisions. The engines are extended, not replaced. Priorities, the security-software stage and the performance figures come from the configuration the builder generates and from the orchestrator. The signed application engine needed one change, released as **1.10.0**: its installer now also accepts a folder inside the deployment's own data folder, so that the security software can run in `<dataRoot>\Security`. Before this change the installer refused that folder, and the security stage could never have registered. The independent review found this; the simulation tests had not, because they replace the installer. Everything else in the engine is unchanged. The release is signed with the maintainer key (`SHA256:RafFVR+a722RY6AO6Y/Wc21KZ92/c/67AcusQIitkYs`) and published as the GitHub release `app-engine-1.10.0`.

Physical test checklist: [full-catalog-test.md](full-catalog-test.md).

## Factory defaults (new profiles)

| Area | Default |
|---|---|
| Start, Pinned | Microsoft Edge, Settings, Control Panel, Microsoft Store, File Explorer, in that order. An initial layout (`applyOnce`), not an enforced one. |
| Start, Recent / recent activity | Off everywhere (schema 14 master switch, unchanged) |
| Start, All apps | List on the redesigned Start menu (schema 14, build-gated, unchanged) |
| Microsoft Print to PDF | Removed (optional feature off) |
| Microsoft XPS Document Writer | Removed (optional feature off) |
| OneNote virtual printers | Removed (only queues identified by name AND driver or port) |
| OneNote in Office LTSC | Not installed (`ExcludeApp ID="OneNote"`) |
| Internet Printing Client | Unchanged (needed for HTTP/IPP-URL printers) |
| LPD Print Service, LPR Port Monitor | Off (they are off in Windows by default; this makes sure) |
| Windows Fax and Scan | Removed (feature, or the `Print.Fax.Scan` capability on builds that ship it that way) |
| Virtual Machine Platform, Windows Subsystem for Linux | On. No Linux distribution is installed. |
| Remote Differential Compression, SMB Direct, Work Folders Client | Unchanged |
| Windows drive label | "Windows SSD" |
| Windows Update | On; optional and preview updates on; Microsoft Update off; Insider not configured; feature upgrades off |
| WDB driver engine | Off. WDB's own update pass excludes drivers; Windows' normal driver servicing is not blocked. |
| Application runtime limit | 4 h. The review suggests 12 h for a full catalog and never raises it by itself. |

Older profiles are imported unchanged. Every new option arrives as unchanged / off, and a saved "Minimal" pinned layout keeps its two pins; the import note says so. JSON export and import round-trip every new field.

## Start pins

The pins use the identities `Get-StartApps` reports, never display names:

- `desktopAppLink %ALLUSERSPROFILE%\…\Microsoft Edge.lnk`
- `packagedAppId windows.immersivecontrolpanel_cw5n1h2txyewy!microsoft.windows.immersivecontrolpanel` (Settings)
- `desktopAppId Microsoft.Windows.ControlPanel`
- `packagedAppId Microsoft.WindowsStore_8wekyb3d8bbwe!App`
- `desktopAppId Microsoft.Windows.Explorer`

`desktopAppId` is one of the `pinnedList` keys that `Export-StartLayout` writes.

Compatibility handling is unchanged from schema 14:

- Builds before 26100.4770 ignore `applyOnce`; on those, the pin value is removed at the end of the deployment.
- At the end, the deployment checks that each pinned item exists on the computer (the Edge shortcut, the Settings and Store packages, `control.exe`, `explorer.exe`) and reports any missing item.

Not verified on hardware: that the redesigned Start menu shows `desktopAppId` pins of shell apps the way `Export-StartLayout` exports them. This is item 1 of the physical checklist.

## Printers & peripherals, Windows optional features

| Option | Mechanism | Verification |
|---|---|---|
| Print to PDF, XPS writer | `Disable-WindowsOptionalFeature -NoRestart` | Feature state is read back; the XPS print queue must be gone |
| Printing components and optional features | Enable or disable through the optional feature; Fax and Scan through its capability on builds that ship it that way | Feature state is read back; `EnablePending` and `DisablePending` are reported as "restart needed" |

- A feature that this Windows build does not have is reported as NotApplicable, never as a failure.
- **Never changed:** `Printing-Foundation-Features` (the parent feature), the Print Spooler, physical, shared and network printers. No Windows file is ever deleted.
- **Timing:** the optional features are changed at the first sign-in, before the stages start, so the restarts Windows Update makes finish them. They are verified again at the end of the deployment. The printer items run at the end, after Office and the applications, because Office can add the OneNote queue during installation.
- **Virtual Machine Platform:** the result also says whether hardware virtualization is turned off in the firmware. In that case WSL 2 and Docker cannot start virtual machines until it is turned on in the UEFI settings.
- **WSL:** turning WSL on installs no distribution. A distribution is installed only when one is selected in the catalog, or later with `wsl --install -d <name>`.
- **Without a deployment stage:** the same changes are made by FirstLogon commands instead.

## Windows system drive label

- **Where to set it:** in Quick Deployment, in Windows settings (the first field), with the choices Windows SSD, Windows HD, another name, or leave unchanged; in Advanced, under Setup › Windows system drive.
- **What changes:** only the label of the volume that `%SystemDrive%` points to on the installed system, set with `Set-Volume -NewFileSystemLabel` and read back. Nothing is formatted, and no drive letter, partition or encryption changes. Other drives and the USB drive are never touched.
- **Hard disks:** on an HDD a label containing "SSD" is kept, and the report and the health check suggest "Windows HD".

## Quick Deployment: older PCs

The link **Installing Windows 11 on an older PC? Compatibility & local-account options** sits above the Windows settings:

- It opens those settings at the Windows 11 hardware checks (TPM, CPU, Secure Boot).
- The hardware checks point to the Windows Setup account options: local account, Microsoft-account bypass and OOBE network bypass.
- It uses the same settings as Advanced; nothing is duplicated.
- The text says that bypassing the checks does not make the computer supported by Microsoft.

## OOBE network page (schema 14 fix, kept)

`HideWirelessSetupInOOBE` is `true` with Ethernet, with a Wi-Fi profile and with no network; unit tests cover all three. The rest is unchanged:

- `HideOnlineAccountScreens` and the local account;
- BypassNRO as a second safeguard;
- the deployment-only automatic sign-in;
- Wi-Fi provisioning.

No clicks or keystrokes are simulated.

## OOBE status indicator: what is possible, and what was built

- **Specialize pass (before OOBE):**
  - Windows Setup runs WDB's scripts in a console window that the user can see; this is the window seen in the last test.
  - That window is now titled "Windows Deployment Builder - Preparing Windows…".
  - Instead of a percentage calculated from the number of commands, it shows: the activity, derived from the command itself ("Applying system settings", "Removing unwanted apps", "Configuring the local account", "Preparing the network configuration", "Configuring optional Windows features", "Staging the deployment scripts"), "step N of M", the elapsed time, and "Working; no action is required. Do not close this window".
- **OOBE pages:**
  - These are drawn by Windows' own protected OOBE processes.
  - No supported mechanism lets a script draw over them, or reliably detect which page is waiting. A SYSTEM process in session 0 is invisible to the user.
  - So WDB does not claim to detect "Windows is waiting for input".
  - Instead, the configuration makes those pages not appear, and the checklist and documentation say: if a setup page appears and asks something, Windows is waiting for you; choose the offline or limited-setup option ("I don't have Internet").
  - Nothing is injected into OOBE and no Setup component is replaced.
- **After the first sign-in:** FirstLogon shows the same status line, then hands over to the deployment progress window (unchanged).

## Applications: priorities, prefetching and security software last

**Priorities** (`src/engine/applications/priority.ts`). These are categories, not a fixed sequence:

| Priority | Contents |
|---|---|
| 1. Essentials | Browsers, archivers and file tools, Notepad++, runtimes |
| 2. Productivity | Documents and PDF, communication, cloud storage, everyday utilities, hardware tools |
| 3. Development & administration | Development tools, networking, remote access, virtualization, password and encryption tools |
| 4. Media & entertainment | Video, music, media, creative tools, games |
| 5. Security software | Installed last, in its own stage |

- The builder writes the queue in this order; the engine already installs in queue order.
- Dependencies (`after`), packages that need interaction, and manual follow-ups keep their own rules.
- Only selected packages are ordered.

**Prefetching:**

- Engine 1.8.0+ already runs a bounded producer/consumer pipeline: up to three downloads run while one installer runs, verified against the manifest SHA-256, with WinGet running every installer.
- That was kept. Ordering essentials first makes the first useful applications arrive earlier.
- The engine still never runs installers in parallel.

**Security software last:**

- Products of the real-time antivirus group (Avast, AVG, Avira) and Malwarebytes (its Premium trial turns real-time protection on) are moved to a separate **security stage**.
- That stage is a second run of the same signed engine, with its own configuration in `scripts/security`, its own data folder (`…\Security`), task (`\WindowsDeploymentBuilder\SecuritySoftware`) and mutex.

How it runs:

1. **At the first sign-in:**
   - The engine release is verified, as it is for the applications.
   - The three verified engine files are copied next to the security configuration, and the copies are checked byte for byte.
   - The task is registered with `-NoStart` and **disabled** at once.
2. **During the deployment:** the monitor shows the stage as "Waiting for the rest of the deployment". It is never stale and the watchdog never restarts it.
3. **When every other stage is final and no restart is announced or running:**
   - The monitor applies the Windows settings of the end of the deployment (printers, features, Start).
   - It saves the main stage results to `reports\main-deployment.json`, which is never overwritten.
   - It then enables and starts the task.
4. **At the end:** the report has a separate "Security software (installed last)" section, with the products registered with Windows Security (`root\SecurityCenter2`).

Safeguards:

- Microsoft Defender is never turned off, no exclusion is added, and detections are not bypassed or restored.
- Install All still selects no real-time antivirus, and two are refused.
- `Resume-Deployment.ps1 -RestartStage security` restarts the stage.

## Verification of specific applications

| Application | Change |
|---|---|
| Win32 Disk Imager | Install evidence added: `%ProgramFiles(x86)%\ImageWriter\Win32DiskImager.exe` and the uninstall name `Win32DiskImager`. |
| Discord | Per-user evidence `%LocalAppData%\Discord\Update.exe`. The Squirrel installer finishes after WinGet returns, so the engine's existing re-verification after sign-in can now find a file. |
| balenaEtcher | Per-user evidence `%LocalAppData%\Programs\balena-etcher\balenaEtcher.exe`. |
| LaunchBox | Manual only (email download), already held by Install All; never reported as a failed unattended installation. |
| RustDesk | Not in WinGet (`winget search rustdesk` finds nothing on 2026-12-02); stays manual. |
| Battle.net | `Blizzard.BattleNet` exists, but it is a downloader exe with no silent switch and an unversioned installer URL; stays manual. |

Kept in the catalog with the existing retry behaviour, and no cause invented without evidence:

- **VLC (0x80072EE7):** a WinINet "server name could not be resolved" error, i.e. DNS or network. The engine's network classification retries it.
- **Rockstar Games Launcher (0x80004004, E_ABORT):** cause not established; retried successfully.
- **Bitwarden:** timed out at 30 minutes once; cause not established.

## Reporting

**Application summary** (deployment report):

- It counts unique packages of the main application stage and says so ("Counted: …").
- Office and the security software are reported separately.
- The health report re-checks every package independently; an application the deployment could not verify but that is verified later appears as **"Resolved since the deployment"**, not as an open warning.
- The deployment result file is never rewritten; the report shows "At deployment" and "Now" side by side.

**Performance:**

- **Measured by the engine (unchanged):** download time and bytes, install time, waiting for Windows Update, restart downtime, active and total minutes.
- **Derived afterwards from the engine's own timestamps:** the gaps between installations, the minutes spent waiting for the next package's download (with the longest waits named), installs from a verified download versus online, and retries.
- **Not measured by the engine, and listed as such:** package resolution time, installer-lock wait, network wait, retry delay, verification time.

**Monitor and progress window:**

- Both show the current activity, the active downloads separately from the installing package, and the prefetch line.
- A detailed table per package: ID, source, requested and resolved version, file, size, hash, state, waiting reason, elapsed time, attempts.
- Cards for the security software and Office progress (bytes in the working folder and the last log line; no percentage).

**Printing:**

- The monitor and the health report have print stylesheets: fixed-layout tables, long IDs wrap, counters stay on one line, table headers repeat, no blank pages, summary first.

**Real report files:**

- Copies go to `Public Documents\WDB Reports\<package id>`, with a README explaining that the desktop item is only a `.lnk`.
- The monitor lists the real files with their paths and serves an allow-list of them behind its token. Secrets are masked; passwords, keys and tokens are never written.

## Windows Update

Engine **2.3.0** checks, before each installation call:

- `IUpdateInstaller.IsBusy`;
- `RebootRequiredBeforeInstallation`;
- whether a Windows Installer transaction is running.

If any of them blocks installation, the engine waits for up to 30 minutes, with the status WaitingForInstaller.

- A refusal with 0x80240016 (WU_E_INSTALL_NOT_ALLOWED) costs the update at most one attempt; it is retried after the wait.
- Separate driver, optional and preview counters and the final applicability check are unchanged.

## Hardware diagnostics and vendor utilities

**Device diagnostics.** The health report now separates:

- missing driver;
- driver problem;
- failed enumeration, for example `USB\DEVICE_DESCRIPTOR_FAILURE` with code 43: reconnect, try another port, cable or hub, inspect the device, try another computer, and never a driver recommendation;
- hardware malfunction;
- unsupported device;
- firmware;
- unknown.

Nothing is repaired automatically.

**Vendor utilities.**

- Intel XTU is an opt-in catalog package.
- AMD Ryzen Master, AMD Software: Adrenalin Edition and the NVIDIA App are manual vendor downloads with official links.
- The CPU and the GPU vendor are detected independently, and BIOS or firmware is never touched.

## Inventories for the Start Menu Organizer and startup cleanup (Part B and C preparation)

`scripts/common/DeploymentInventory.ps1` runs at the end of every deployment, after the security software. It also runs by hand on any computer:

```
powershell -ExecutionPolicy Bypass -File DeploymentInventory.ps1 -OutputDirectory <folder>
```

It is **read-only**:

- shortcuts are parsed, never started;
- nothing is moved, renamed, disabled or deleted;
- Windows services are not listed.

**Start menu inventory:**

- every `.lnk` and `.url` for All Users and the user: target, arguments, working folder, icon, publisher, scope, folder;
- duplicates, uninstall shortcuts, architecture suffixes;
- a proposed category and a proposed action (flatten a single-app folder, remove an uninstall shortcut or duplicate, keep a multi-tool folder);
- the user's packaged apps, which have no shortcut.

**Startup inventory:**

- Run and RunOnce keys (HKLM 64-bit and 32-bit, and the user's), the StartupApproved state, both Startup folders, packaged-app startup tasks, and logon scheduled tasks outside `\Microsoft\`;
- a risk class (essential, review, optional) and a proposed action with its reason.

These categories are always kept: security, hardware, accessibility, authentication, backup, management and WDB entries.

The organizer and the startup cleanup themselves stay deferred until the inventories of the real installations have been reviewed.

## Known limitations (not verified on hardware)

- Whether `desktopAppId` pins of Control Panel and File Explorer render on every Windows 11 build.
- `AllAppsViewMode` and `ShowFrequentList` are community-documented, not Microsoft policies (unchanged from PR #11).
- The Fax and Scan capability name, `Get-PhysicalDisk` media type and the firmware-virtualization flag on the test computer.
- The Office log and working-folder locations used for progress.
- The derived prefetch waits assume the engine's install timestamps are complete for every package.
- The new performance figures are derived, not measured live.
- The security software is not in the health report's application table: the health engine reads the main stage's results. Its result and its registration with Windows Security are in the deployment report.
- The security software run keeps its activity log and install lock in `<dataRoot>\Security`, so its events appear on its own card and in its own audit, not in the main activity feed.
- If the security software is released while nobody is signed in, it starts at the next sign-in; the monitor's "run Resume-Deployment" hint is then not needed.
- Profiles imported from an older schema keep every setting, but these behaviours now apply to them too:
  - the install order follows the priorities;
  - selected real-time security software installs last;
  - the read-only inventories run;
  - the report files are copied;
  - the recent-activity preferences are re-checked at the end.
- - The custom domain blocks automated browsers. Production is verified through deploy-wdb.pages.dev.

## Deferred (by design)

- The Start Menu Organizer (flatten, groups such as "! Games", Windows shortcut cleanup, rollback) and the startup-application cleanup (preview, apply, restore). The inventories above are their evidence-gathering stage.
- Prefetching the Office files during another stage. It is documented in the Office docs; not implemented.
- Engine-side metrics for resolution time, lock wait and network wait. They need a signed engine release; the current figures are derived.
