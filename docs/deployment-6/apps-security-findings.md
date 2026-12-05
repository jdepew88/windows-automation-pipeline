# Deployment 6: applications and security findings

Physical deployment 6 (2026-12-04), application engine 1.11.0, profile schema 18. Measured from the
deployment's own evidence: the applications and security audits (per-package timelines), the engine
logs and per-package WinGet logs, `security-result.json`, the Windows Security (SecurityCenter2)
export taken after the deployment, the Start Menu Organizer report and inventory, and copies of the
all-users and current-user Start menus. Times are UTC. No account, computer or package identifiers
are reproduced here; the user profile is written `<user>`.

Fixes: application engine **1.12.0** (signed), the security verification in
`Complete-Deployment.ps1`, catalog/profiles (built-in profiles revision 4) and Start Menu Organizer
**1.0.1** with the same reader in `DeploymentInventory.ps1`.

## 1. Bitwarden: 23.5 minutes

### Timeline (audit, engine log, WinGet log)

| Phase | Time | Duration |
|---|---|---|
| Queued | 21:32:05 | |
| `winget download` (installer 0.7 MB, hash and signature verified) | 21:32:35 - 21:32:38 | 2.9 s |
| Waiting for the Windows Update ready marker (gate opened 21:55:14), then the Essentials before it | until 21:57:06 | not counted |
| `winget install` (attempt 1, exit 0) | 21:57:06 - 22:20:35 | **1,409 s** |
| Verification passed | 22:20:37 | 2 s |

Resolution, download, hash check, WinGet completion detection and verification together took under
10 s. All of the time is inside the installer.

### Root cause

- WinGet's Bitwarden manifest (`Bitwarden.Bitwarden` 2026.11.0) lists `nullsoft` installers for user
  and machine scope that both point to `bit-Bitwarden-Installer-2026.11.0.exe`, a **734,264-byte
  electron-builder web installer**. It downloads the application archive itself during the
  installation: `bit-bitwarden-2026.11.0-x64.nsis.7z`, **146,292,009 bytes** (release assets of
  `desktop-v2026.11.0`). WinGet selected the user-scope installer
  (`Bitwarden_2026.11.0_User_X64_nullsoft`).
- That payload download is outside WDB's download-first pipeline and happens **while the install
  lock is held**: nothing else could install for 23.5 minutes (Windows Update, waiting for the lock,
  went next; the next application, Zoom, started at 22:22:14).
- The connection was shared at the time: three WDB pre-downloads (GIMP 177 MB in 550 s, Inkscape
  162 MB in 754 s, OBS 185 MB in 913 s, Epic 252 MB in 495 s, ShareX 160 MB in 701 s, ...) plus
  Windows Update (Defender platform, intelligence and MSRT, installed 22:20 - 22:25 once the lock was
  free). Bitwarden's archive arrived at about 0.10 MB/s (146 MB / 1,409 s), while the same connection
  had delivered 2 - 3 MB/s per download at 21:32 - 21:35 (Teams 274 MB in 91 s).
- Not the cause: install context or scope (the engine ran as the signed-in user, elevated; the
  shortcut's stored path is `C:\Users\<user>\AppData\Local\Programs\Bitwarden\Bitwarden.exe`),
  verification polling (2 s), WinGet completion detection (verification 2 s after WinGet's exit), a
  lingering child process, or the package timeout (30 min; not reached, but 23.5 min was close).

A contributing WDB inefficiency: while the stage waited for the Windows Update ready marker
(21:33 - 21:55), the download pump ran only once a minute (`Wait-Wda 60`). A finished download kept
its slot for up to 60 s: **27 of 62** recorded downloads show 60 - 64 s, including a 0.1 MB portable
tool. More large downloads were therefore still running when installation began.

### Fixes

- **Engine 1.12.0**: during the Windows Update wait the pump runs every few seconds
  (`Wait-WdaPumping`); a finished download frees its slot at once. Test: six 10 s downloads, two at a
  time, all finish inside a two-minute wait and are recorded as at most 15 s (before: four, at ~60 s).
- **Catalog `installerDownloadsApp`** (Bitwarden, EA app: 2 MB bootstrapper / 204 s,
  Visual Studio Community: 5.7 MB / 744 s): such entries install in **tier 6**, after the other
  packages' downloads, so their own download no longer competes with download-first or holds the
  lock while ready packages wait. The full offline `appx` installer in the manifest was not chosen:
  it would change the product's install type for existing users.
- **Bitwarden is optional, not recommended**: removed from `ESSENTIAL_ORDER` and from the Core
  Essentials defaults. Built-in profiles **revision 4** (revision 3 frozen in `profiles-v3.json`, so
  saved deployments keep exactly their applications); no built-in profile lists it as a default or a
  recommendation. The catalog entry stays (optional desktop client; the browser extension suffices).

## 2. Malwarebytes security stage: 14 minutes

| Phase | Time | Duration |
|---|---|---|
| Security stage released (after the primary report) | 23:50:00 | |
| Queued, download started | 23:50:02 - 23:50:03 | |
| `winget download` (410.8 MB offline installer, hash and signature verified) | 23:50:03 - 00:03:23 | **791 s** (0.52 MB/s) |
| `winget install` | 00:03:25 - 00:04:06 | 41 s |
| Verification passed, stage final | 00:04:07 | 1 s |

94 % of the stage was the download, which could only start at the release. There was no waiting for
service start, account or trial activation, or Windows Security registration: the engine verified
the installation 1 s after WinGet's exit and finished. (The final security verification ran at
00:24:23 because the release had triggered a Windows Update re-check, 00:04 - 00:24; that time is
Windows Update's, not Malwarebytes'.)

**Fix (engine 1.12.0)**: the main configuration carries `prefetchOnly` (the security stage's WinGet
packages, generated when download-first is on). The main run downloads and verifies them after every
download of its own queue has started, never installs them, and lets a running one finish (bounded)
before it ends. The security run moves the verified download out of the main cache, checks its
SHA-256 against WinGet's manifest again, and installs it with `winget install` (which checks the hash
once more). The absolute-final installation is unchanged: Malwarebytes is still installed only after
the main deployment, the primary report and the Windows settings. Expected security stage with the
installer already downloaded: about one minute (41 s installer + checks).

The verification itself never waits for real-time registration; nothing was removed from it.

## 3. Malwarebytes and Microsoft Defender

### What happened

- Final verification (00:24): Malwarebytes **not** registered in Windows Security; Windows Defender
  on (`productState` 397568 = 0x061100). The report said "installed, not registered".
- Evidence collected later (03:05): Malwarebytes registered and **on** (`397312` = 0x061000), Windows
  Defender **off** (`393472` = 0x060100). Malwarebytes registered after the verification (first start
  or the Premium trial turning on real-time protection), and Windows switched Defender off.

### Malwarebytes options (documented sources)

- Malwarebytes Help Center, *Register Malwarebytes for Windows v4 with the Windows Security Center*:
  <https://help.malwarebytes.com/hc/en-us/articles/360039024313> (automated fetching was refused,
  HTTP 403; content confirmed from the article title and search-result summaries): a toggle under
  Settings > Security > Windows Security Center; Premium and Premium Trial register by default.
- Malwarebytes for Windows Help - Settings (legacy guide, malwarebytes.com):
  <https://prod-www.malwarebytes.com/support/guides/mbam-legacy/Settings.html>: registration choices
  "Let Malwarebytes choose", "Always register", "Never register"; registration applies to Malwarebytes
  **Premium and Premium Trial** only.
- Malwarebytes forum (staff/community guidance, not product documentation):
  <https://forums.malwarebytes.com/topic/327340-how-to-malwarebytes-premium-windows-defender/> and
  <https://forums.malwarebytes.com/topic/303116-resolved-windows-security-center-registration/>:
  turn off "Always register Malwarebytes in the Windows Security Center" to keep Defender active.
- No documented installer switch, command-line option, configuration file or managed setting for the
  consumer product was found (the WinGet manifest's silent switches are `/VERYSILENT /NORESTART`).
  WDB therefore does **not** automate this: no registry or configuration edits, and neither product's
  protection is ever turned off.

Editions: **Free** has no real-time protection and does not register; **Premium trial** and
**Premium (paid)** register by default and cannot be told apart from outside the product. Whether a
fresh install starts a trial is not documented on the product page; deployment 6 behaved like one.

### What WDB does now

- `security-result.json` adds `defender`, Microsoft Defender Antivirus's own status from
  `Get-MpComputerStatus` (`AMServiceEnabled`, `AntivirusEnabled`, `RealTimeProtectionEnabled`,
  `AMRunningMode`): **active** (Normal, real-time on), realTimeOff, **passive** (Passive Mode / EDR
  block), periodicScanning (SxS passive), off or unknown, reported separately from the third-party
  product, in the report text as well.
- Malwarebytes is a **supplementary** product (`role`, `edition`):
  - not registered while Defender is verified active: new state **installedSupplementary** (edition
    `freeOrNotRegistered`), a success, with a note that a Premium trial can register later and how to
    prevent Defender being switched off;
  - registered with real-time protection on: `protectionActive`, edition `premiumOrTrial`; when
    Defender is then not active, the documented **manual step** is reported in `manualSteps`, as a
    remaining task and as a `MANUAL STEP` line: *Malwarebytes > Settings > Security > turn off
    "Always register Malwarebytes in the Windows Security Center", then restart and check Windows
    Security* (or end the trial). The deployment is then CompletedWithFollowUp.
- The catalog description and selection warning (shown on the website when Malwarebytes is chosen)
  state the same expectation honestly: a supplement to Defender; a Premium trial or licence registers
  in Windows Security and switches Defender off unless the setting is turned off by hand.

## 4. Shortcuts that point into the SYSTEM profile

The organizer reported **21** shortcuts as `systemProfileTarget` ("installed as SYSTEM"), all in the
user's Start menu: Claude, balenaEtcher, Bitwarden, Discord (2), GIMP, mpv.net, Notion, Playnite (3),
Postman, Python (4), Spotify, Visual Studio Code, WinMerge (2), WinSCP; the inventory showed the same
`C:\WINDOWS\system32\config\systemprofile\AppData\...` targets.

Evidence:

- The applications were installed for the user, as intended: the engine ran as the signed-in user,
  elevated (it refuses SYSTEM); the audit records user-scope installers (`..._User_X64_...`) for these
  packages; Installed-Applications lists them.
- Parsing the copied `.lnk` files (MS-SHLLINK, read-only): every one stores a **LinkInfo
  LocalBasePath under `C:\Users\<user>\AppData\Local\...`** (Spotify: `...\AppData\Roaming\...`), and
  most carry a KnownFolder data block. Read as the user, WScript.Shell returns the user's path.
- The organizer and the inventory run as **SYSTEM** (deployment finalization). WScript.Shell resolves
  the link's item ID list (relative to a per-user known folder such as Local AppData) against the
  reader's own profile, which for SYSTEM is `C:\Windows\System32\config\systemprofile`.

Conclusion: **an expansion artifact of reading per-user shortcuts as SYSTEM**, not an install-context
defect and not a broken path. It had real effects: those shortcuts were kept untouched, so a duplicate
(Discord), an uninstaller (Playnite) and documentation shortcuts (WinMerge, Python) were not cleaned,
and the reports were misleading. No stage runs a user-scope installer as SYSTEM.

Fix: Start Menu Organizer 1.0.1 and `DeploymentInventory.ps1` read the path stored in the link
(LinkInfo LocalBasePath + CommonPathSuffix, Unicode fields when present) whenever the shell target
lies in SYSTEM's profile and the stored path does not; the entry records `targetSource: linkInfo`.
Only a link whose stored path is itself in SYSTEM's profile remains a SYSTEM-profile target (kept,
never rewritten). Nothing on disk is rewritten.

## Tests

- `Applications.Tests.ps1`: pump cadence during the Windows Update wait; prefetch by the main run
  (after its own downloads, never installed, finished before the run ends); takeover by the security
  run without a second download; a foreign or mismatched folder is never taken over.
- `HealthReadiness.Tests.ps1`: Defender active/passive/off/periodic/realTimeOff/unknown;
  installedSupplementary as a success; registered Malwarebytes with Defender passive gives the manual
  step, a remaining task and the report lines.
- `StartMenu.Tests.ps1`: a real `.lnk` read through a simulated SYSTEM reader yields the stored
  path (organizer and inventory reader).
- Unit: Bitwarden not an Essential and in tier 6; revision 4 defaults; `prefetchOnly` generation.
