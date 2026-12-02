# Fourth physical test (same computer): readiness checklist

The fourth fresh installation on JOE-DESKTOP, with the full eligible catalog, then the same on other computers. It runs from a new factory-default profile and a ZIP freshly generated from https://deploy.88pockets.app (or https://deploy-wdb.pages.dev).

The counts below come from the live catalog when this checklist was written. The builder computes them every time, so trust what the page shows if they differ.

## Prepare the USB drive

The Windows installation media is made with Microsoft's Media Creation Tool. Only the three WDB items at the root of the USB drive are replaced; do not reformat the drive and do not delete Microsoft's files.

- [ ] Delete only these three items from the root of the USB drive:
  - `autounattend.xml`
  - `WindowsDeployment\` (the folder)
  - `Windows-Deployment-Builder.json`
- [ ] Check that Microsoft's files are still there (`setup.exe`, `sources\`, `boot\`, `efi\`, ...).

## Build the profile and the ZIP

- [ ] Open the builder in a private window, or use **Reset to owner defaults** (Advanced), so the profile is new (schema 15). Do not import an older profile for this test.
- [ ] Quick Deployment: answer the connection question. Ethernet is recommended.
- [ ] Check the extra settings, **Windows settings** (or the link **Installing Windows 11 on an older PC?**):
  - Windows drive name "Windows SSD";
  - hardware checks off, unless the PC needs them.
- [ ] Applications: press **Install All**. The summary shows the eligible count (264 at last check), the held entries with reasons (24 at last check), "may need interaction" and the conflicts.
- [ ] Antivirus: Install All selects no real-time antivirus; Malwarebytes is selected and **installs last**. To test a real-time product, tick at most one of Avast, AVG or Avira by hand; it also installs last.
- [ ] Applications › Reliability: raise the **application runtime limit** to the suggested **12 h**. The default stays 4 h; the review warns until you raise it.
- [ ] Windows Update (defaults, check only):
  - Microsoft Update off;
  - optional updates installed;
  - preview updates on;
  - WDB driver engine off; WDB's update pass excludes drivers; Windows' own driver installation is unchanged.
- [ ] Office (optional): LTSC 2024 Pro Plus; the review says "without OneNote".
- [ ] Review: the Start pins (Edge, Settings, Control Panel, Microsoft Store, File Explorer), Printers & peripherals, Windows optional features (Virtual Machine Platform on, WSL on), the drive name, and the security software installed last.
- [ ] Download the ZIP and extract its three items to the USB root.

## During Windows Setup (watch, do not click)

- [ ] The setup windows are titled "Windows Deployment Builder - Preparing Windows". Each shows the current activity, step N of M, the elapsed time and "no action is required".
- [ ] No network page and no Microsoft-account page. The local account signs in by itself. If any setup page does appear, Windows is waiting for you (see the README, "OOBE status indicator"): take a photo, and choose the offline or limited setup option ("I don't have Internet").
- [ ] After sign-in, the deployment progress window opens. Note the Windows build (`winver`).

## During the deployment

- [ ] The progress window and monitor say what is happening now: waiting for Windows Update, downloading (listed separately), installing a named app, verifying, waiting for the install lock or a restart.
- [ ] The Office card shows the Office stage, the bytes in its working folder and the last log activity, with no percentage.
- [ ] The security software card says "Waiting for the rest of the deployment" until everything else is final.

## Collect after the deployment

`Public Documents\WDB Reports\<package id>\` holds copies of the real files. The desktop "Deployment report" item is only a shortcut (.lnk) and cannot be copied to another computer.

- [ ] `deployment-report.txt` and `deployment-report.json`
- [ ] `applications-audit.txt` and `applications-audit.json`
- [ ] `security-software-audit.txt` and `security-software-result.json`
- [ ] `windows-update-result.json`
- [ ] `health-report.json`, and the technician report (HTML; print it to PDF)
- [ ] `start-menu-inventory.txt` / `.json`, and `startup-inventory.txt` / `.json`
- [ ] `windows-experience.json`, `main-deployment.json`
- [ ] Windows Setup logs: `C:\Windows\Panther\setupact.log`, `C:\Windows\Panther\UnattendGC\setupact.log`, and `C:\Windows\Setup\Scripts\*.log`
- [ ] Antivirus evidence, if anything was detected: the product's detection or quarantine log, the Windows Security protection history, and `Applications\logs\engine.log` around the time of the detection. Do not restore quarantined files.

## What the report must show

- [ ] **Application summary:** selected, attempted, verified, failed, need a person, not attempted, skipped; the line "Counted: unique packages of the main application stage...". The prefetch line gives installs from a verified download, online installs, minutes spent waiting for a download, and what is not measured.
- [ ] **Security software (installed last):** started after the main deployment, its result, and the product registered with Windows Security.
- [ ] **Start menu, printers and Windows features:**
  - pinned items Done;
  - All apps view Done (or NotApplicable on an older build);
  - recent activity Done or AlreadyDone;
  - Print to PDF and XPS writer Done;
  - OneNote printer Done or AlreadyDone;
  - LPD, LPR and Fax and Scan off;
  - Virtual Machine Platform and WSL AlreadyDone (turned on at the first sign-in);
  - system drive label Done.
- [ ] **Health report:**
  - recent-activity values Pass for the deployment user;
  - optional features and the drive label checked;
  - apps the deployment could not verify but that are verified now appear as "Resolved since the deployment";
  - USB enumeration failures get cable, port and hub advice, never a driver recommendation.
- [ ] **Windows Update:** installed, optional, preview and driver counters kept separate. Waits while servicing was busy appear as `servicingWaits`, not as failures.

## Check by hand

- [ ] Start, Pinned shows exactly Edge, Settings, Control Panel, Microsoft Store and File Explorer. Unpin one, sign out and back in, and confirm the change stays.
- [ ] Start: no recent files, no recently added or most-used apps, no recommendations. All apps opens in List.
- [ ] File Explorer: the Windows drive is named "Windows SSD". Home shows no recent files or frequent folders.
- [ ] Printers & scanners: no Microsoft Print to PDF, no XPS Document Writer, no OneNote printer. A USB or network printer still installs and prints.
- [ ] `wsl --status` works and lists no installed distribution. Docker Desktop, if selected, starts.
- [ ] Windows Security shows the chosen antivirus, or Microsoft Defender if none was chosen.
