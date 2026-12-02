# Windows Deployment Builder (Milestone 1 + Phase 2 Windows Update + Phase 3 WinGet provisioning + Phase 4 USB deployment + Phase 4.2 application profiles + Phase 4.3 Quick Deployment + Phase 5 resilient provisioning + Phase 6 application backup and restore + Phase 7 USB media preparation + Phase 8 hardware-aware drivers + Phase 9 deployment verification and health)

A local, offline, browser-based generator for **Windows 11 Pro `autounattend.xml`** answer files,
written entirely in TypeScript. It is built on the option model and XML patterns of
[cschneegans/unattend-generator](https://github.com/cschneegans/unattend-generator) (MIT) and
pre-set with the owner's defaults. Every implemented setting stays editable, and rare settings sit
behind an **Advanced** view.

> **Status:** Implemented and covered by automated tests. **Not yet validated with Windows
> ADK/WSIM or a VM installation.** See [docs/testing.md](docs/testing.md) for the procedure. Do not
> use it on a machine you care about until that is done.

## Quick start

```bash
npm install
npm run dev        # http://localhost:5173
npm run build      # typecheck + production build in dist/
npm test           # unit and snapshot tests (on Windows also the PowerShell engine scenarios)
npm run test:ps    # only the PowerShell engine scenarios (simulated; installs nothing)
npx playwright install chromium && npm run test:e2e   # browser smoke tests
npm run lint
```

## Deployment (Cloudflare Pages or Workers)

`npm run build` produces a fully static site in `dist/`, with security headers in `public/_headers`.
It can be hosted on Cloudflare Pages with Git integration (framework preset None, build command
`npm run build`, output directory `dist`); see
[docs/cloudflare-pages/deployment.md](docs/cloudflare-pages/deployment.md). The existing
static-assets-only Worker `windows-automation-pipeline` (`wrangler.jsonc`, `npm run deploy`) serves
the same `dist/` with the same headers. Production builds contain no source maps
(`WDB_SOURCEMAP=1 npm run build` writes them for local debugging). `npm run test:e2e:production`
tests the build as Pages serves it (local emulator, no account needed).

Everything runs locally in the browser, including on the deployed site. Nothing is uploaded, no script runs in the browser, and the
configuration is not saved automatically. Only application profiles you save with "Save as new profile…" are kept in this
browser's local storage (no names or passwords); export them for a backup.

## Using it

**Quick Deployment** (the default view) asks only what changes between customers, in five steps:
computer & local account, computer & customer type (Everyday, Gamer, Developer, Network Engineer /
Developer / Technician, Music, Laptop, Touchscreen, plus phones and tablets), network (Wi-Fi is
skipped unless you enter an SSID and password), applications (logo grid, logos only, compact or
detailed list), and **Final Review & Considerations**, where you confirm the relevant risks and
generate the ZIP. Next/Back sit at the top and the bottom; *Go to Applications* skips steps that are
fine as they are; nothing invalid gets past a step. **Advanced Configuration** (header switch) is the
full set of pages below; both edit the same configuration, so you can switch at any time.

In Advanced Configuration:

1. Enter **one person's name**. The username and the `<Name>-Computer` computer name (≤ 15 chars)
   are derived live.
2. Review the sections. **Basic** shows everyday choices. **Advanced** adds rare settings, the other
   three script stages, extra XML components, mapping details and the full diff.
3. Fix anything listed under **Review & download**. Errors block output.
4. **Download** `autounattend.xml` and copy it to the **root** of your Windows installation USB drive
   yourself.
5. Use **Export profile** / **Import profile** (JSON) to save and reuse settings. Passwords are left
   out of exports unless you tick "include passwords". **Reset to owner defaults** restores every
   decision.

## When something goes wrong (Phase 5)

Progress is saved after every step on the installed computer, so restarts, power loss and lost
connections never repeat finished work, and the deployment never reports success just because its
scripts ran. Temporary application failures are retried automatically (3 attempts by default, with
a growing wait; a lost connection pauses instead of failing); permanent ones (hash mismatch, policy,
not found, cancelled) are not. What still fails is listed in the report, and a technician can retry
it later with **Deployment recovery** on the desktop, without reinstalling Windows and without
repeating anything that succeeded:

```
DeploymentRecovery.ps1 -Action Status | PendingActions | RetryFailed | Retry -Operation <id> | Resume | ExportDiagnostics
```

Settings: Advanced Configuration › Applications › Reliability & recovery. Details:
[docs/phase-5-resilient-provisioning/recovery.md](docs/phase-5-resilient-provisioning/recovery.md).
New deployments start with the local username `owner` (Quick Deployment and Advanced).

## Hardware-aware drivers (Phase 8)

**Advanced Configuration › Hardware & Drivers** (opt-in; off for new deployments since schema 14, when
Windows installs drivers itself and the health report lists devices still missing one). On the installed
computer a SYSTEM task identifies every device by its hardware IDs, keeps every working driver,
lets the Windows Update stage go first, inspects again after its restart, and installs a driver only
where one is missing or not working and a verified, compatible package exists: the Windows driver
store, a pinned offline bundle (exported from a computer with the same hardware, or INF drivers from
the manufacturer), or a technician-verified package (official HTTPS host + SHA-256). Packages must be
Microsoft-signed INF packages that declare the device; Windows' own ranking makes the final choice
and success is read from the device itself. Everything else is reported with the official support
page. A missing network driver is installed from the offline bundle before anything waits for the
network; storage drivers Windows Setup needs go to `$WinPEDriver$` on the USB drive. Vendor
utilities (NVIDIA App, CUDA, Intel DSA, OEM tools) are never installed because hardware is present;
BIOS and firmware are never updated. Result: `reports\drivers.json`. The website cannot see a
computer: an inventory taken on it (read-only tool) can be imported to review it beforehand. Details:
[docs/phase-8-hardware-aware-drivers/architecture.md](docs/phase-8-hardware-aware-drivers/architecture.md).

## Deployment verification and health (Phase 9)

**Advanced Configuration › Verification & Health** (on for new deployments). When the deployment
ends, the installed computer checks what was requested against Windows itself, read-only. It
checks:

- the edition, the `owner` account and its rights, and the computer name;
- Windows Update;
- the selected applications (only those) and restored settings;
- every device's problem code;
- Defender, the firewall, UAC and encryption;
- the network and the system drive.

A script that exited with 0 is never taken as proof. The result is one of:

| State | Meaning |
|---|---|
| Ready | everything required is verified |
| ReadyWithWarnings | required items verified; follow-ups remain |
| NeedsAttention | a required item is not met |
| Incomplete | still working, or waiting for a restart or the network |
| Unverifiable | evidence is missing or damaged |
| Failed | a critical check failed |

**Reports** (`C:\ProgramData\WindowsDeploymentBuilder\reports\health`): a technician dashboard (offline
HTML; print it to PDF), a separate customer handoff without passwords or technical details, and
`deployment-health.json`. Earlier reports are kept, so a re-check shows what was resolved.

**Desktop:** "Windows Deployment — Health Report" verifies again and opens the dashboard.

**Repairs** stay in "Deployment recovery". It now also refuses to move per-user installations to
another administrator's profile unless asked (`-RetargetUser`).

New deployments also let Windows Update offer compatible drivers again: the old default hid them
from the driver stage.

Details: [docs/phase-9-deployment-verification-health/architecture.md](docs/phase-9-deployment-verification-health/architecture.md).

## Prepare Your Windows Installation USB

Microsoft's Media Creation Tool makes the Windows USB drive; WDB only provides the deployment files
you copy onto it. Nothing in WDB creates, formats, partitions or erases a drive (the former USB
Preparation Assistant was retired on 2026-11-30).

[Download Microsoft's Windows 11 Media Creation Tool](https://www.microsoft.com/software-download/windows11)

1. **Download the installer.** Download Microsoft's Windows 11 Media Creation Tool from the official Microsoft website.
2. **Insert a USB drive.** Use an empty USB flash drive with more than 16 GB of capacity. Microsoft's tool may erase everything on it.
3. **Run the tool.** Open Microsoft's Media Creation Tool and follow its prompts to create Windows installation media.
4. **Select your USB drive.** Choose the correct USB device and allow Microsoft's tool to finish preparing it.
5. **Copy your WDB deployment.** Extract the contents of the WDB deployment ZIP directly to the root of the finished Windows USB drive.

```text
USB Drive\
├── autounattend.xml
├── WindowsDeployment\
└── Windows-Deployment-Builder.json
```

These are the three WDB items, next to Microsoft's own installation files, which stay as they are.
Extract the ZIP (do not copy the .zip itself). Extracting over an earlier WDB deployment replaces its
files but leaves files only it had, and keeps no backup: move the old WDB items (and an old
`$WinPEDriver$` folder) to your computer before extracting.
Optional and read-only: `powershell -ExecutionPolicy Bypass -File E:\WindowsDeployment\setup.ps1 -Verify`.
Details: [docs/phase-4-usb-deployment/usb-preparation.md](docs/phase-4-usb-deployment/usb-preparation.md).

## What gets installed, and the signed engine

Before you download a deployment, **Review Install** (Deployment package page; Final Review in
Quick Deployment) lists every application once with its exact WinGet ID, source, version
constraint and how its installation is verified. The installer itself (URL, file, SHA-256) is
resolved by WinGet on the target computer, never by the website; the progress window (**D**, **L**)
and the deployment monitor (**Show details**, **Save detailed log**) show what was downloaded,
verified and installed, and the engine writes the installation report to
`C:\ProgramData\WindowsDeploymentBuilder\Applications\audit.txt` and `audit.json`.

The application engine is the same for every deployment and is published as a signed release
(`app-engine-<version>`, Ed25519 key `SHA256:RafFVR+a722RY6AO6Y/Wc21KZ92/c/67AcusQIitkYs`). Each
deployment checks the signature with Windows' own `ssh-keygen` before it runs the engine and never
runs one that fails. Check a deployment yourself:
[docs/deployment-transparency/verify-engine.md](docs/deployment-transparency/verify-engine.md);
what the protections cover and what they do not:
[docs/deployment-transparency/README.md](docs/deployment-transparency/README.md).

## Reconstruct an existing computer (Phase 6)

**Advanced Configuration › Application Backup & Restore** (or "Import applications from an existing
computer" in the application catalog):

1. Run the local collector `WdbMigration.ps1 -Mode Inventory` on the existing computer. It only
   reads: WinGet, the Windows uninstall records, Store packages and, if you name them, portable
   folders and repository folders. No passwords, tokens, user names or uninstall commands are
   collected; nothing is uploaded.
2. Import the inventory here and review every application. Only identifiers WinGet itself reported
   are exact matches; name matches are "strong" or "possible" (a possible match must be confirmed
   before it can be installed); unknown applications can only be manual follow-ups;
   hardware-specific utilities are left to the later hardware-aware driver phase.
3. Save the result as a named profile (default "Personal Workstation", built on Network Engineer /
   Developer / Technician, which stays unchanged).
4. Optionally back up supported settings with `-Mode Backup` (VS Code, Cursor, Windows Terminal,
   Git, OpenSSH config, PuTTY and WinSCP sessions without passwords, Notepad++, WinGet settings, and
   PowerShell profiles for review). Attach its `backup-manifest.json`: the deployment accepts only
   that backup, by the SHA-256 of its manifest, and restores the settings after their applications
   are installed. Copy the backup folder to the USB drive as `WindowsDeployment\backups\<folder>`.

Not every program, setting or licence can be restored: browsers, credential stores, private keys,
Docker data, game launchers and account-bound apps are listed as unsupported, and everything that
needs a person ends up in the follow-up list and in `restoration.json`. Details:
[docs/phase-6-application-backup-restore/architecture.md](docs/phase-6-application-backup-restore/architecture.md).

## Owner defaults (highlights)

**Since schema 15 (final deployment refinements,
[docs/final-deployment-refinements/README.md](docs/final-deployment-refinements/README.md)):**

- **Start pins:** Edge, Settings, Control Panel, Microsoft Store and File Explorer, applied once.
- **Printers & peripherals:** the XPS Document Writer is removed, OneNote is left out of Office, and LPD, LPR and Fax and Scan are turned off. The Print Spooler and the core printing feature are never touched.
- **Windows optional features:** Virtual Machine Platform and WSL are turned on (no Linux distribution is installed).
- **Windows drive:** labelled "Windows SSD".
- **Quick Deployment:** a link for older PCs (hardware checks and local account).
- **Applications:** installed in priority order. Third-party real-time security software installs last in its own stage, after everything else.
- **Inventories:** read-only Start menu and startup inventories are collected for the future organizer.
- **Reports:** copies of the real report files are saved in Public Documents\WDB Reports.

The fourth physical test follows
[docs/final-deployment-refinements/full-catalog-test.md](docs/final-deployment-refinements/full-catalog-test.md).

**Since schema 14 (final deployment defaults,
[docs/final-deployment-defaults/README.md](docs/final-deployment-defaults/README.md)):**

- **Start menu:** Microsoft Edge and Settings are pinned once, and the user can change the pins. All apps opens as an alphabetical List on the redesigned Start menu.
- **Recent activity:** turned off everywhere. This covers recent files, recently added and most used apps, recommendations, Explorer recent files and frequent folders, search history and activity history. Nothing is deleted. A master switch on the Privacy page controls all of these settings together.
- **Printers:** Microsoft Print to PDF and the OneNote virtual printer are removed at the end of the deployment, and the result is verified.
- **Drivers:** left to Windows. The WDB driver engine is off and WDB's update passes exclude drivers; Windows' own driver servicing is untouched.
- **OOBE:** the network page is never shown.
- **Install All / Clear All:** available in both application catalogs.

The full-catalog test checklist is in
[docs/final-deployment-defaults/full-catalog-test.md](docs/final-deployment-defaults/full-catalog-test.md).
The list below predates some of these changes; where they differ, the summary above applies.

- English (US), Windows 11 Pro via its **generic installation key**. The key only selects the
  edition; it does not license or activate Windows.
- **Disk selection stays interactive.** The file contains no disk configuration at all.
- One local **Administrator** account with an **empty password** and **automatic sign-in**, with no
  Microsoft account. ⚠️ Anyone with physical access gets an administrator session, and
  BitLocker/device encryption does not prevent this. This is the requested default and is labelled
  in the UI.
- UAC on, "notify without dimming". Defender, Firewall, SmartScreen, Smart App Control and device
  encryption are untouched. System Restore is on.
- Maximum practical privacy: required diagnostic data only (the minimum on Pro), and advertising
  ID, tailored experiences, inking/typing, location, suggestions, Bing results, Copilot and Recall
  are off.
- Windows Update: download automatically, notify to install, no drivers via Windows Update. With
  the update automation on, this policy is applied after the initial updates have finished
  (Phase 4.3), not on Windows Home and never over domain/MDM/WSUS policy.
- Fast Startup off, hibernation untouched, WER off, PowerShell `RemoteSigned`, Edge first-run,
  Startup Boost and background mode off.
- Explorer: extensions shown, opens to This PC. Left taskbar, search icon only, no Widgets.
  Recycle Bin is the only desktop icon. Custom Start folders.
- App removal with **Keep / Remove / Leave untouched** for each app (owner list applied). Wi-Fi is
  interactive. Scripts and extra XML are empty.
- **Windows Update automation (Phase 2), on.** After the first sign-in, a SYSTEM scheduled task
  installs all applicable updates. It restarts as needed (with a warning) and resumes, until none
  remain. Drivers follow the driver policy above, and feature updates are skipped. It stops after at
  most 10 restarts, 2 attempts per update, or 6 hours, and reports `Succeeded`,
  `CompletedWithFailures`, `Failed` or `Offline`. It is built only on documented Windows APIs. The
  scripts are also offered as separate downloads under **Review & download → Deployment assets**.
  ⚠️ **Not yet validated in a VM.**
- **Application provisioning (Phases 3 and 4.2), on, with Core Essentials.** Every new deployment
  installs Google Chrome, VLC, 7-Zip, TeraCopy, Bitwarden and the Visual C++ runtimes; RustDesk is
  listed as a manual step because it has no WinGet or Store package. Each of them can be unticked.
  - **Choosing applications:** tick profiles (Everyday / Home, which selects TeraCopy and CPUID
    HWMonitor since 2026-11-30, Gaming, General Developer,
    Network Engineer / Developer / Technician, Music Enthusiast, Laptop, Touchscreen), answer the
    mobile-device questions (an iPhone or iPad adds Apple Devices), then tick or untick single apps
    from a catalog of 115 apps verified on 2026-10-21, or add any exact WinGet/Store ID.
  - **Saved profiles:** "Save as new profile…" keeps a selection (for example "Aunt's Computer") in
    this browser; export it as JSON for a real backup or another computer.
  - **Installation methods:** WinGet, Microsoft Store, portable tools (Rufus, Ventoy, … installed
    machine-wide with a Start menu shortcut, never run) and manual follow-ups that are never
    reported as installed. Only one real-time antivirus can be selected.
  - **What happens on the PC:** after Windows Update has finished, a task running as the signed-in
    user (elevated) checks WinGet, installs each package once with its exact identifier and source,
    restarts when a package needs it, and records a result for every package.
  - **Additional Software:** records installers that WinGet does not cover, as a manual follow-up.
    Nothing is downloaded.
  - ⚠️ **Not yet validated in a VM.**
- **USB deployment package (Phase 4).** **Deployment package** (or **Review & download**) builds
  `windows-deployment-package.zip` in the browser: `autounattend.xml` for the root of an ordinary
  Windows 11 installation USB drive plus a `WindowsDeployment` folder (manifest with SHA-256 of
  every file, `setup.cmd`, orchestrator, both engines, profiles, docs).
  - **Installation:** Setup still stops at disk selection; you choose the disk.
  - **First sign-in:** the orchestrator verifies the embedded files, starts Windows Update (SYSTEM)
    and the applications (signed-in user) once each, follows them across restarts, shows progress,
    and writes a deployment report. The USB drive is not needed after Setup.
  - Guides: [USB preparation](docs/phase-4-usb-deployment/usb-preparation.md),
    [recovery](docs/phase-4-usb-deployment/recovery.md).
  - ⚠️ **Tested with simulations only; not yet run in a VM or on hardware.**

The full per-setting mapping is in [docs/settings-mapping.md](docs/settings-mapping.md) (generated
from code).

## Quick start (Quick Deployment): a gaming laptop in a few clicks

1. Open the site: Quick Deployment starts at **Computer & local account**. Type the account name
   (for example `Sam`); the computer name `Sam-Computer` follows (type your own to override).
2. **Next**: tick **Gamer** and **Laptop**; answer the phone question if relevant.
3. **Go to Applications**: Steam and the Epic Games Launcher are ticked. Click a tile to untick or
   add an app; switch layouts with Logos / Grid / Compact / Detailed.
4. **Final Review**: check the summary, confirm the administrator-without-password consideration,
   and **Generate Deployment ZIP**. Extract it to the root of a Windows 11 installation USB drive
   made with Microsoft's Media Creation Tool.

## Quick start (Advanced Configuration): a gaming PC with a PDF reader, on a USB drive

1. Open the site. Enter the customer's name under **Account & computer name**.
2. Go to **WinGet applications**. Core Essentials is already ticked.
3. Under **Profiles**, tick **Gaming**. Steam and the Epic Games Launcher are ticked; Battle.net, EA
   app, Discord and the others appear unticked as recommendations.
4. The customer only uses Steam: untick **Epic Games Launcher**. It is marked "Unticked by you" and
   the Gaming profile itself stays unchanged.
5. Type `pdf` in the search box and tick **Adobe Acrobat Reader**.
6. If the customer has an iPhone, choose **iPhone** under **Mobile devices & ecosystem**; Apple
   Devices is ticked automatically.
7. Check **Installation plan** on the right: it lists exactly what will be installed, in order, plus
   the manual follow-ups (RustDesk) and what you unticked.
8. Optional: **Save as new profile…** to reuse this selection for the next computer.
9. Go to **Deployment package** and download `windows-deployment-package.zip`. Extract it to the root
   of a Windows 11 installation USB drive ([how](docs/phase-4-usb-deployment/usb-preparation.md)).
   The ZIP's application plan is the one you saw on screen.

⚠️ Application installation from a real USB drive has not been tested in a VM or on hardware yet.

## Documentation

- [docs/implementation-plan.md](docs/implementation-plan.md): plan
- [docs/architecture.md](docs/architecture.md): engine, stages, staging of scripts, extension points
- [docs/settings-mapping.md](docs/settings-mapping.md): every setting with its pass/stage, XML/registry/policy, caveats and status
- [docs/testing.md](docs/testing.md): automated tests and the **WSIM/VM procedure**
- [docs/roadmap.md](docs/roadmap.md): later milestones
- [docs/upstream-attribution.md](docs/upstream-attribution.md): what was adapted, from which revision, and the deviations
- [docs/implementation-report.md](docs/implementation-report.md): what was built, tested and not tested, blockers
- [docs/samples/autounattend.sample.xml](docs/samples/autounattend.sample.xml): owner defaults with the name "Alex" (`npm run generate:sample`), and the update engine assets in [docs/samples/windows-update/](docs/samples/windows-update/)
- [docs/phase-2/review.md](docs/phase-2/review.md): Windows Update engine licensing and architecture review
- [docs/phase-2/implementation-report.md](docs/phase-2/implementation-report.md): what Phase 2 built, tested and left unverified
- [docs/phase-3/implementation-report.md](docs/phase-3/implementation-report.md): Phase 3 (WinGet) built, tested, limitations, next steps
- [docs/phase-3/orchestration.md](docs/phase-3/orchestration.md): stages, Windows Update / WinGet coordination, results, Phase 4 driver interface
- [docs/phase-3/profile-format.md](docs/phase-3/profile-format.md): builder profile JSON vs Microsoft's WinGet JSON
- [docs/phase-3/testing.md](docs/phase-3/testing.md): Phase 3 test coverage, read-only real-Windows checks and the VM checklist
- [docs/phase-4-usb-deployment/architecture.md](docs/phase-4-usb-deployment/architecture.md): audit, staging method, package layout, manifest, orchestration, restarts
- [docs/phase-4-usb-deployment/implementation-report.md](docs/phase-4-usb-deployment/implementation-report.md): Phase 4 built, answer-file changes, defects found, limitations
- [docs/phase-4-usb-deployment/testing.md](docs/phase-4-usb-deployment/testing.md): Phase 4 coverage, regression results, VM/hardware checklist
- [docs/phase-4-usb-deployment/usb-preparation.md](docs/phase-4-usb-deployment/usb-preparation.md): preparing the USB drive (Media Creation Tool, Rufus, manual copy)
- [docs/phase-4-usb-deployment/recovery.md](docs/phase-4-usb-deployment/recovery.md): progress, logs, recovery commands
- [docs/phase-4-2-application-profiles/catalog.md](docs/phase-4-2-application-profiles/catalog.md): catalog schema, source verification, installation methods, portable tools, security software, runtimes
- [docs/phase-4-2-application-profiles/profiles.md](docs/phase-4-2-application-profiles/profiles.md): built-in profiles, devices, selection rules, saved profiles, browser storage, JSON formats
- [docs/phase-4-2-application-profiles/testing.md](docs/phase-4-2-application-profiles/testing.md): test results, regression against Phase 4, VM/hardware checklist
- [docs/phase-4-2-application-profiles/implementation-report.md](docs/phase-4-2-application-profiles/implementation-report.md): what Phase 4.2 changed, engine 1.1.0, ZIP integration, limitations
- [docs/phase-4-3-quick-deployment-wizard/architecture.md](docs/phase-4-3-quick-deployment-wizard/architecture.md): Quick Deployment and Advanced Configuration on one configuration, wizard flow, defaults, Final Review, persistence
- [docs/phase-4-3-quick-deployment-wizard/wifi.md](docs/phase-4-3-quick-deployment-wizard/wifi.md): Wi-Fi provisioning and the credential security model
- [docs/phase-4-3-quick-deployment-wizard/windows-update.md](docs/phase-4-3-quick-deployment-wizard/windows-update.md): initial updates vs the ongoing policy, ordering, outcomes
- [docs/phase-4-3-quick-deployment-wizard/catalog-and-icons.md](docs/phase-4-3-quick-deployment-wizard/catalog-and-icons.md): the four catalog layouts and logo sources
- [docs/phase-4-3-quick-deployment-wizard/testing.md](docs/phase-4-3-quick-deployment-wizard/testing.md) and [implementation-report.md](docs/phase-4-3-quick-deployment-wizard/implementation-report.md)
- [docs/phase-5-resilient-provisioning/audit.md](docs/phase-5-resilient-provisioning/audit.md): what already existed, what was incomplete, what Phase 5 changed
- [docs/phase-5-resilient-provisioning/architecture.md](docs/phase-5-resilient-provisioning/architecture.md): state model, operation lifecycle, retry policy, failure classes, network and reboot recovery, outcomes and exit codes, compatibility
- [docs/phase-5-resilient-provisioning/recovery.md](docs/phase-5-resilient-provisioning/recovery.md): automatic retry vs manual recovery, technician commands, a worked 20-application example
- [docs/phase-5-resilient-provisioning/security.md](docs/phase-5-resilient-provisioning/security.md): security controls of retry and recovery
- [docs/phase-5-resilient-provisioning/bare-metal-checklist.md](docs/phase-5-resilient-provisioning/bare-metal-checklist.md): the first real installation, step by step
- [docs/phase-5-resilient-provisioning/testing.md](docs/phase-5-resilient-provisioning/testing.md) and [implementation-report.md](docs/phase-5-resilient-provisioning/implementation-report.md)
- [docs/phase-6-application-backup-restore/architecture.md](docs/phase-6-application-backup-restore/architecture.md): inventory, backup and restore, restore sequencing, profile and recovery integration
- [docs/phase-6-application-backup-restore/collector.md](docs/phase-6-application-backup-restore/collector.md): using `WdbMigration.ps1` on the existing computer
- [docs/phase-6-application-backup-restore/inventory-and-matching.md](docs/phase-6-application-backup-restore/inventory-and-matching.md), [backup-format.md](docs/phase-6-application-backup-restore/backup-format.md), [adapters.md](docs/phase-6-application-backup-restore/adapters.md), [security.md](docs/phase-6-application-backup-restore/security.md)
- [docs/phase-6-application-backup-restore/testing.md](docs/phase-6-application-backup-restore/testing.md), [bare-metal-checklist.md](docs/phase-6-application-backup-restore/bare-metal-checklist.md) and [implementation-report.md](docs/phase-6-application-backup-restore/implementation-report.md)
- [docs/phase-7-usb-media-preparation/README.md](docs/phase-7-usb-media-preparation/README.md): the USB Preparation Assistant (retired 2026-11-30) and what remains of its contract
- [docs/final-deployment-refinements/README.md](docs/final-deployment-refinements/README.md): schema 15 factory defaults, five Start pins, printers & peripherals, optional features, drive label, OOBE status feasibility, priorities, security software last, inventories, reporting; [fourth physical test checklist](docs/final-deployment-refinements/full-catalog-test.md)
- [docs/final-deployment-defaults/README.md](docs/final-deployment-defaults/README.md): schema 14 factory defaults, Start menu compatibility findings, the OOBE network fix, driver policy, Install All / Clear All, catalog counts and known conflicts; [full-catalog test checklist](docs/final-deployment-defaults/full-catalog-test.md)
- [docs/deployment-transparency/README.md](docs/deployment-transparency/README.md): Review Install, the signed application engine (verification, release signing, rotation), the installation report and the threat model
- [docs/defaults-and-usb-cleanup/README.md](docs/defaults-and-usb-cleanup/README.md): 2026-11-30 defaults (Everyday / Home with TeraCopy and HWMonitor, recent items hidden, Insider not configured) and the Media Creation Tool USB workflow
- [docs/phase-8-hardware-aware-drivers/architecture.md](docs/phase-8-hardware-aware-drivers/architecture.md), [inventory-and-identification.md](docs/phase-8-hardware-aware-drivers/inventory-and-identification.md), [matching-and-sources.md](docs/phase-8-hardware-aware-drivers/matching-and-sources.md), [windows-update.md](docs/phase-8-hardware-aware-drivers/windows-update.md), [offline-setup-network.md](docs/phase-8-hardware-aware-drivers/offline-setup-network.md), [sequencing-and-recovery.md](docs/phase-8-hardware-aware-drivers/sequencing-and-recovery.md), [security.md](docs/phase-8-hardware-aware-drivers/security.md), [phase9-integration.md](docs/phase-8-hardware-aware-drivers/phase9-integration.md)
- [docs/phase-8-hardware-aware-drivers/testing.md](docs/phase-8-hardware-aware-drivers/testing.md), [bare-metal-checklist.md](docs/phase-8-hardware-aware-drivers/bare-metal-checklist.md) and [implementation-report.md](docs/phase-8-hardware-aware-drivers/implementation-report.md)
- [docs/phase-9-deployment-verification-health/architecture.md](docs/phase-9-deployment-verification-health/architecture.md), [health-states.md](docs/phase-9-deployment-verification-health/health-states.md), [checks.md](docs/phase-9-deployment-verification-health/checks.md), [reports.md](docs/phase-9-deployment-verification-health/reports.md), [security.md](docs/phase-9-deployment-verification-health/security.md)
- [docs/office-ltsc-and-activation.md](docs/office-ltsc-and-activation.md): optional Office LTSC 2021/2024 (pinned installer, its own stage) and independent Windows/Office activation (Microsoft licensing only, at the end)
- [docs/phase-9-deployment-verification-health/testing.md](docs/phase-9-deployment-verification-health/testing.md), [audit.md](docs/phase-9-deployment-verification-health/audit.md), [bare-metal-checklist.md](docs/phase-9-deployment-verification-health/bare-metal-checklist.md) (the combined first installation, Phases 1-9) and [implementation-report.md](docs/phase-9-deployment-verification-health/implementation-report.md)

## Not yet implemented

Vendor EXE driver installers, OEM update tools and BIOS/firmware updates (Phase 8 installs only
verified INF driver packages and reports the rest), PXE or
network delivery, automatic execution of Additional Software installers, ISO/boot media editing,
unattended disk formatting, and restoration of user files and documents (Phase 6 restores applications and supported application settings only). The profile records `deferred.installPowerShell7` as an extension point
only. To install PowerShell 7, select "PowerShell 7" under Application provisioning.
