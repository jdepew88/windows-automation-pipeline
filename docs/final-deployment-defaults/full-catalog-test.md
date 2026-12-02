# Full-catalog physical test: readiness checklist

One fresh Windows 11 installation from current Media Creation Tool media, with a new deployment ZIP from https://deploy.88pockets.app and every eligible package selected.

## Before building the ZIP

- [ ] Quick Deployment or Advanced: answer the connection question. Ethernet is recommended for a 264-package run.
- [ ] Applications: press **Install All** in the catalog. Check that the summary says 264 unique packages (256 WinGet, 8 Store) and lists 24 held entries.
- [ ] Optional: tick hardware utilities that match the test computer by hand (for example Intel XTU for an unlocked Intel desktop CPU).
- [ ] Antivirus: tick none (Microsoft Defender), or exactly one of Avast, AVG or Avira. Validation refuses two.
- [ ] Applications › Reliability: raise the **application runtime limit** to the suggested 12 h. The default is 4 h; the review warns, and nothing is raised automatically.
- [ ] Keep download-first, retries, the recovery tool and the monitor on (the defaults).
- [ ] Disk: at least 256 GB, with 150 GB free after Windows. The installers are cached during the run, and a full catalog installs tens of GB.
- [ ] Review Install shows every package with its WinGet ID; the 13 "may need interaction" packages are labelled.
- [ ] Download the ZIP and keep `Windows-Deployment-Builder.json` (the reusable profile).
- [ ] Optional: verify the engine with `WindowsDeployment\release\VERIFY.txt` (the key from the `app-engine-1.9.0` tag).

## During Windows Setup (watch, do not click)

- [ ] No network page and no Microsoft-account page. The local account signs in automatically. Note the Windows build (`winver`).
- [ ] The deployment progress window opens. The monitor works if LAN access was turned on.

## What the report must show (`C:\ProgramData\WindowsDeploymentBuilder\reports\`)

- [ ] **Application summary:**
  - selected;
  - attempted;
  - installed and verified (and engine-reported or already installed);
  - failed;
  - needing a person, needing a restart, unavailable;
  - not attempted;
  - skipped by policy;
  - active installation time, application stage time, whole deployment wall-clock time, application restarts.
- [ ] Windows Update: installed, optional, preview, failures and restarts. Drivers: "not part of this deployment"; Windows' own servicing is unchanged.
- [ ] **Start menu and printers** (`windows-experience.json`):
  - Start pins Done;
  - All apps view Done (on a build ≥ 26100/26200.7019) or NotApplicable (compatibility fallback);
  - Print to PDF Done;
  - OneNote printer Done or AlreadyDone (no OneNote installed).
- [ ] Health report › Windows settings: every recent-activity value is Pass for the deployment user.
- [ ] Health report › Drivers: any device without a driver is listed with its next step; nothing was installed automatically.
- [ ] Health report › Manufacturer software: recommendations match the actual CPU and GPU vendors.
- [ ] Export the application report: progress window **L**, monitor "Save detailed log" (TXT/JSON), and the `Applications\audit.txt` / `audit.json` files.

## Check by hand after the deployment

- [ ] Start: Pinned shows Edge and Settings. Pin and unpin something, sign out and back in, and confirm the change stays.
- [ ] Start: no recent files, no recently added or most used apps, no recommendations. All apps opens in List (on the redesigned Start menu).
- [ ] File Explorer Home: no recent files or frequent folders. Search: no recent searches.
- [ ] Printers & scanners: no "Microsoft Print to PDF", no OneNote printer; physical printers are untouched.
- [ ] Get Started is not in All apps.
- [ ] Device Manager: compare with the health report.
- [ ] Record the Start menu shortcuts the full installation created (input for the Start Menu Organizer phase).
