# Deployment 6: final release candidate (profile schema 18)

| Component | Version |
| --- | --- |
| Profile schema | **18** |
| Application engine (signed, `app-engine-1.11.0`) | 1.11.0, unchanged |
| Windows Update engine | 2.4.0 |
| Health engine | 1.5.0 |
| Display scaling | 1.1.0 |
| Start Menu Organizer | 1.0.0 |
| Startup Application Cleanup | **1.0.0** (new) |
| Catalog | 278 entries; Install All selects 252 (Malwarebytes and MSI Afterburner are now held) |

Everything below is tested against **simulated** Windows only. No real Windows installation has run
this build.

## Actual execution order (as implemented)

1. **Windows Setup** stops at the disk page: you choose the partition, and nothing is wiped
   automatically.
2. **specialize:** the Wi-Fi profile is added and connected, and the drive label is set.
3. **oobeSystem:** no network page and no Microsoft-account screens. The local account is created,
   with automatic sign-in for the deployment only.
4. **First sign-in:** the deployment initializes:
   - the package integrity check and protected folder;
   - power plan and auto-login overrides;
   - early optional features (WSL, Virtual Machine Platform);
   - the tasks are registered.
5. **Windows Update** (kept open until finalization):
   - servicing prerequisites, then **missing and generic drivers** (network, display, chipset, audio,
     …);
   - then `windows-update.ready.json`;
   - then searches after installs and restarts and every 3 h.
6. **Applications** (concurrent):
   - metadata and verified downloads start at once;
   - installation starts at the ready marker, in tiers: runtimes, **Everyday Essentials** (Chrome,
     7-Zip, SumatraPDF, Notepad++, …), productivity, development, media, gaming, heavy;
   - one install lock is shared with Windows Update, so installers and servicing never overlap.
7. **Microsoft Office** (after the applications; OneNote excluded).
8. **Finalization:**
   - `finalize-requested.json` once the applications and Office are final (or 3 h before the
     deadline);
   - Windows Update runs its **final search** and optional drivers;
   - the single restart coordinator restarts when nothing is installing.
9. **When everything else is final:**
   - **Without third-party antivirus (default):**
     1. device and graphics readiness;
     2. **display scaling 125 %** (deferred while the Basic Display Adapter is active);
     3. Windows settings (pins once, the All apps List view, recent activity, printers, features);
     4. **Start Menu Organizer** (clean and flatten);
     5. **startup cleanup**;
     6. **primary report**;
     7. inventories;
     8. **power plan and auto-login restored**;
     9. read-only **startup re-check**;
     10. **final report** and completion record;
     11. health verification, the `WDB Reports` copies, desktop tools, task cleanup.
   - **With an automated antivirus selected:**
     1. Windows settings;
     2. readiness and **display scaling**;
     3. **Start Menu Organizer**;
     4. **startup cleanup**;
     5. **primary report** (written once);
     6. the antivirus, installed **last**;
     7. security verification with Windows Security;
     8. power and auto-login restored;
     9. startup re-check;
     10. final report;
     11. health verification and export.

Compatible work overlaps: downloads and update searches never wait for an install. The Windows
settings run after the final Windows Update search rather than before it, so updates and Office
cannot undo them.

## Startup Application Cleanup 1.0

- **Automatic:** no preview or confirmation.
  - Ordinary applications are disabled the way Task Manager does it (StartupApproved; the
    packaged-task state set to "disabled by user").
  - Nothing is deleted.
  - The user re-enables any app in **Settings › Apps › Startup** or Task Manager.
- **Disabled:** Discord (both registrations), Steam, Epic, GOG GALAXY, EA app, Ubisoft Connect,
  OneDrive, Google Drive, Dropbox, Box, KeePassXC, 1Password, the Creative Cloud and Autodesk Access
  interfaces, Webex, Zoom, Teams launchers, iTunesHelper, UniGetUI, Docker Desktop, Ollama, KDE
  Connect, Greenshot, ShareX, Spotify, Slack, the SUPERAntiSpyware interface, display tray helpers,
  Edge startup boost, and other tray utilities. Sync clients resume when opened.
- **Kept, essential only:**
  - Windows Security, and the **installed** active antivirus;
  - text input (ctfmon), touchpad/audio/hotkey helpers by rule, VM guest tools;
  - accessibility;
  - updaters and Windows tasks (never touched);
  - WDB components and your exceptions.
- **Services, drivers, `\Microsoft\` tasks, RunOnce, Winlogon:** never changed.
- **Backup** goes to `C:\ProgramData\WindowsDeploymentBuilder\Startup\Backups`, before any change.
- **Restore:** the **WDB Startup Apps Cleanup** desktop tool previews, re-applies, undoes the last
  change, or restores the original settings.
- **Reports:** `reports\startup\startup-cleanup.txt` (discovered, disabled, already disabled, kept
  with reasons, could not be disabled, time).
- **End-of-deployment re-check:** lists any app that turned itself back on.

## Antivirus

- **Microsoft Defender** stays on throughout and is the WDB recommendation.
- **Bitdefender Antivirus Free** is the preferred third-party alternative, installed **by hand after**
  the deployment has finished and its report has been checked:
  https://www.bitdefender.com/en-us/consumer/free-antivirus.
  - The owner creates their own Bitdefender account.
  - Bitdefender decides how long the free edition stays available.
- **Third-party antivirus can interfere** with WDB scripts, recovery tools and reports; this happened
  with Avira in testing.
- **An automated antivirus** (AVG, Avast, Avira with its warning) installs only when explicitly
  selected, and always last. Install All never selects one (Malwarebytes included).

## Verified factory defaults (fresh profile, not a saved browser profile)

- **Setup and account:**
  - local account, unattended OOBE, network page bypassed;
  - drive label "Windows SSD".
- **Windows Update:**
  - Windows Update on;
  - missing and necessary drivers, optional hardware drivers considered;
  - optional updates and Windows/.NET previews on;
  - Microsoft Update off, feature upgrades skipped;
  - Insider: never enrolled. No Insider policy is written; the policy setting is "not configured".
  - The independent driver engine is off.
- **Display and Windows features:**
  - display fixed **125 %**;
  - WSL and Virtual Machine Platform on;
  - recent activity off;
  - Start All apps **List**, five pins;
  - Print to PDF, XPS and OneNote printers removed;
  - Office without OneNote.
- **Applications:**
  - Everyday Essentials first;
  - application runtime **8 h** of active installation time (the recommendation for about 80 apps is
    5 h; the 4-hour performance target is not a limit).
- **Cleanup:**
  - Start Menu Organizer on (clean and flatten);
  - **startup cleanup on**.
- **Security and monitoring:**
  - Defender recommended, no third-party antivirus selected;
  - monitor and reports on.

**Changed in this pass:**

- runtime 4 → 8 h;
- startup cleanup (new, on);
- Install All no longer selects Malwarebytes or MSI Afterburner.

**Unchanged on purpose, decide yourself:** *Keep sensitive setup files* is on, as you chose in
schema 12. It leaves the Wi-Fi key (`C:\Windows\Setup\Scripts\Wifi.xml`) and the Base64 account
password (`Panther\unattend.xml`) on disk after the deployment. Turn it off under Setup to have them
deleted at first sign-in.
