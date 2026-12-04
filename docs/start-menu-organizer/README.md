# Start Menu Organizer 1.0 (profile schema 17)

Remove unnecessary Start menu shortcuts, flatten redundant folders, and optionally organize
applications into logical categories. **Installed applications and their files are not removed.**

## Three ways to use it

| How | Where | What it does |
| --- | --- | --- |
| **Automatic deployment stage** | Website › Personalization › Start menu (also Quick Deployment › Windows settings) | Runs once at the end of the deployment, after Windows Update, the applications, Office and the Windows settings, **before** third-party antivirus and before the primary report. It runs as SYSTEM, for the deployment user's Start menu and the all-users Start menu. |
| **Maintenance tool** | Desktop shortcut **WDB Start Menu Organizer** (`<dataRoot>\Package\scripts\start-menu\Start-Menu-Organizer.cmd`) | Preview, apply the saved rules again, restore, view the report, open the backups. Use it after installing more applications. No scheduled task is installed. |
| **Standalone script** | `Organize-StartMenu.ps1` with `start-menu-rules.json` (and optionally a `start-menu-config.json`) | Defaults to **Preview** (changes nothing). `-Apply`, `-Restore [-BackupId]`, `-Mode CleanOnly\|Flatten\|Categorize`, `-TargetUser`, `-MachineOnly`/`-UserOnly`, `-RulesPath`, `-ConfigPath`, `-ReportPath`, `-BackupRoot`, `-InputRoot` (a copied Start menu for testing), `-WhatIf`. |

Exact commands for a computer: [physical-test.md](physical-test.md). Rule reference: [rules.md](rules.md).
Synthetic before/after example: [fixture-preview.md](fixture-preview.md).

## Modes

| Mode | Result |
| --- | --- |
| **Clean only** | Removes the selected kinds of shortcuts (uninstallers, manuals, publisher links, promotional, license/readme, release notes, duplicates, optionally redundant alternate launch modes). Folders stay. |
| **Clean and flatten** (owner default) | Also turns folders that hold one application into a top-level shortcut (`7-Zip\7-Zip File Manager` → `7-Zip`, `CPUID\CPU-Z\CPU-Z` → `CPU-Z`) and removes empty folders. Real multi-tool collections keep their folder: PuTTY, Git, LibreOffice, calibre, Python (per version), PostgreSQL, MobaXterm, VeraCrypt, Inkscape, Voicemeeter, K-Lite. |
| **Organize into folders** | Cleans, then groups applications into category folders (names and an optional sorting prefix such as `! ` are configurable) or publisher folders (shortcuts inside drop the publisher name). Categories come from the WDB catalog. Windows 11 Start shows one folder level, so collections stay at the top level. |

Name options:

- `simplifyNames`: `HWiNFO® 64` → `HWiNFO`, `Krita (x64)` → `Krita`. Labels that tell installed
  applications apart stay (Python 3.12 / 3.14, 32/64-bit).
- `removePublisherPrefixes`: `Google Chrome` → `Chrome`, `Oracle VirtualBox` → `VirtualBox`, by
  application-specific rules. **Microsoft Edge keeps its name and place**, because the WDB Start pin
  points to that shortcut.

## Safety

- **Shortcuts and their folders only.** It never touches:
  - applications, uninstallers and manuals in installation folders;
  - the registry, services or antivirus;
  - the Startup folder or any startup registration (that is the separate startup-cleanup feature);
  - Start pins;
  - Store/MSIX apps;
  - anything outside the Start menu folders.

  It never follows junctions or symbolic links, and never runs a shortcut.
- **A full backup comes before any change.** The actual shortcut bytes, the folder structure and
  `desktop.ini` files are copied to `C:\ProgramData\WindowsDeploymentBuilder\StartMenu\Backups\<id>`
  with `backup-manifest.json` (hashes, planned and applied actions). If the backup fails, nothing
  changes (exit code 20).
- **Restore** works as an undo stack. `-Restore` undoes the last change; `-Restore -All` undoes every
  run, newest first, back to the original layout. Shortcuts added in between stay, nothing newer and
  unrelated is overwritten, and collisions are reported. An Apply that changes nothing creates no backup.
- **Protected entries:** Windows folders (Accessibility, Windows Tools / Administrative Tools, System
  Tools, Startup), File Explorer, Settings, Microsoft Store, Control Panel, Windows Security, every
  WDB shortcut, and the pinned shortcuts.
- **Doubtful shortcuts are reported, never repaired.** Shortcuts whose target is in
  `C:\Windows\System32\config\systemprofile` (a per-user application installed in SYSTEM's context)
  are kept and flagged.
- **Idempotent:** running it again with the same rules changes nothing.

## Reports

- **Files:** `C:\ProgramData\WindowsDeploymentBuilder\reports\start-menu\`
  - `start-menu-organizer.json` and `.txt`: counts, every action with its reason, backup, restore
    command, timings;
  - before and after inventories (JSON and TXT).
- **Deployment report:** the summary also appears there, under "integration hooks".

## Known limits

- **The deployment-5 shortcut archives were not available while this was built.** The rules and
  tests use synthetic fixtures modelled on the shortcuts named by the owner. Validate on the real
  computer with the preview first.
- **Store/MSIX apps have no shortcut files**, so they cannot be placed in folders by file operations.
  They are left as they are and counted in the report.
- **How Windows 11 shows Start menu folders** in the All apps list depends on the build (the
  redesigned Start menu shows one level). Check "Organize into folders" on your build before relying
  on it.
