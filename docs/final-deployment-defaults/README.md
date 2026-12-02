# Final deployment defaults (schema 14)

This phase sets the factory defaults for the full-catalog test. It adds the following:

- a minimal, one-time Start layout and the All apps List view;
- recent activity turned off everywhere;
- removal of the virtual printers;
- drivers left to Windows;
- a fix for the OOBE network page;
- **Install All / Clear All** in both application catalogs.

The Start menu shortcut organizer is **not** part of this phase.

## Factory defaults (new profiles)

| Area | Setting | Default |
|---|---|---|
| Start, Pinned | `start.pinsMode` | `minimal`: Microsoft Edge and Settings, applied once (empty and custom layouts behave as before) |
| Start, Recent | `start.hideRecentFiles`, `hideRecentlyAddedApps`, `hideRecommendations`, `hideMostUsedApps` | all on (the user preferences are off) |
| Start, Recent | `start.hideRecommendedSection` (enforced policy) | off |
| Start, All | `start.allAppsView` | `list` (alphabetical) |
| File Explorer | `explorer.hideRecentInHome`, `hideFrequentFolders` | on |
| Privacy | `privacy.disableSearchHistory`, `disableActivityHistory` | on |
| Printers | `system.removePrintToPdf`, `removeOneNotePrinter` | on (independent) |
| App removal | Get Started (`Microsoft.Getstarted`, formerly "Tips") | remove (unchanged; already the default) |
| Windows Update | enabled / optional updates / previews / Microsoft Update | on / install / on / off |
| Windows Update | `windowsUpdate.drivers` | `exclude`: WDB's own update passes skip drivers |
| Windows Update | `updates.excludeDrivers` (system-wide policy) | off: Windows' own driver servicing is never blocked |
| Windows Insider | `security.disableInsiderBuilds` | off (not configured) |
| Drivers | `drivers.enabled` (WDB Hardware-aware Driver Engine) | **off** (opt-in) |
| OOBE | `wifi.mode` | `skip`: the network page is hidden |

The schema 13→14 migration **never changes an imported profile's values**. The new options arrive switched off and the existing options write exactly what they wrote before, so the profile generates what it did before; the importer says so in a note. Saved driver, update and Start choices (including empty and custom pin layouts) are kept as they were. One deliberate fix applies to every profile: with a Wi-Fi network configured, the OOBE network page is now hidden too (see below), and the note says so.

### "Disable Windows recent activity everywhere"

This is the master switch at the top of the Privacy page. It is not a stored value:

- it is **on** when every recent-activity setting is on;
- it is **mixed** (indeterminate) when only some are on, and lists the exceptions;
- ticking it sets every setting at once.

The individual settings stay on the Start menu, File Explorer and Privacy pages, for exceptions. The settings it covers are listed in `src/engine/recent-activity.ts`:

| Setting | What it writes |
|---|---|
| Recently opened files (Start, Jump Lists, File Explorer) | `Start_TrackDocs = 0` |
| Recently added apps | the documented `HideRecentlyAddedApps` policy (unchanged from schema 12) |
| Recommendations | `Start_IrisRecommendations = 0` |
| Most used apps | `Start_TrackProgs = 0` (app-launch tracking, which the most used list is built from) and `Start\ShowFrequentList = 0` (the Settings toggle on newer builds; community-documented) |
| File Explorer recent files | `ShowRecent = 0` |
| File Explorer frequent folders | `ShowFrequent = 0` |
| Search history on this device | `IsDeviceSearchHistoryEnabled = 0` |
| Activity history | the `PublishUserActivities` and `UploadUserActivities` policies |

Per-user values are written to the Default User profile, so every new account gets them, including the deployment user. Nothing deletes files, documents, browser history, shortcuts or Office recovery data, and no existing recent-item lists are cleared. A fresh installation has none.

**Verification.** The health check reads every value back from the deployment user's own registry (`HKEY_USERS\<SID>`) and from the policies, under "Windows settings". It does not just record that a command ran. If the user is not signed in, the result is "Deferred", not "Pass".

## Start menu compatibility findings

| Build | What WDB does |
|---|---|
| Windows 11 24H2 (26100) / 25H2 (26200) with KB5067036 (UBR ≥ 7019) or later: the redesigned Start menu with Pinned, Recommended/Recent and All, and All apps as Category, Grid or List | Minimal pins applied once (`applyOnce`; the value stays and is not removed); Recent preferences off; All apps set to List with `AllAppsViewMode = 2` |
| Earlier Windows 11 (no category/grid/list views) | Minimal pins (24H2 from 26100.4770 applies them once; on older builds `applyOnce` is ignored and the deployment removes the pin value at its end); Recent preferences off; **nothing written for All apps**, which is already an alphabetical list. Reported as "Compatibility fallback". |
| Windows 10 | `ConfigureStartPins` is not applied (build < 20000); the other preferences behave as on Windows 10 |

**Pinned.** `ConfigureStartPins` with `"applyOnce": true` is Microsoft-documented: Windows 11 24H2 with KB5062660 or later applies the list once and keeps the user's changes. Earlier builds (before 26100.4770) ignore `applyOnce` and re-apply the policy at every sign-in. Only on those builds does `WindowsExperience.ps1` remove the value at the end of the deployment: the pins stay and the user can pin and unpin freely, but accounts created later start with the Windows default pins. On builds that honour `applyOnce` the value stays, so later accounts get the same minimal pins. Without any deployment stage nothing removes it on the earlier builds. Empty and custom layouts are written exactly as before schema 14 and are never removed (Windows re-applies them unless their JSON says `"applyOnce": true`). Edge and Settings use the entries from Microsoft Learn's example (`desktopAppLink …\Microsoft Edge.lnk` and `packagedAppId windows.immersivecontrolpanel_cw5n1h2txyewy!microsoft.windows.immersivecontrolpanel`).

**Recent.** Only per-user preferences are used, so users can turn any of them back on. The documented `HideRecommendedSection` policy, which is enforced, is opt-in. Microsoft documents it for Windows 11 SE and Education, and other editions may ignore it. Hiding the entire section is done with the toggles, not a policy. On builds that still draw an empty header, the header may remain.

**All (List).** Microsoft documents **no** setting for the default All apps view. Its only related policy, `HideCategoryView`, forces Grid. WDB therefore sets the per-user preference the Start menu stores itself: `HKCU\Software\Microsoft\Windows\CurrentVersion\Start\AllAppsViewMode`, where 0 is Category, 1 Grid and 2 List.

- This value is community-documented, not Microsoft-documented, and is marked "unverified" in the settings mapping.
- It is a starting value, not a policy: the user can change the view at any time.
- It is written only when the build has the redesigned Start menu. It goes into the Default User profile at Windows Setup, and again for the deployment user at the end of the deployment, because Windows Update may have installed the new Start menu in the meantime.
- It is read back and reported (`reports\windows-experience.json` and the deployment report). A Start menu update could reset it; the report shows whether it held.

## OOBE network page: cause and fix

**Cause.** The factory default was `wifi.mode = interactive`, which writes `HideWirelessSetupInOOBE = false`. Unless Quick Deployment's connection question was answered, OOBE showed the "Let's connect you to a network" page. BypassNRO then offered "I don't have Internet", which is exactly what the physical test showed. A Wi-Fi profile also *removed* `HideWirelessSetupInOOBE`. If the Wi-Fi adapter had no driver during specialize, the page appeared there too.

**Fix.**
- `HideWirelessSetupInOOBE` is `true` for the default, for Ethernet, for no network, and with a Wi-Fi profile. The profile is still added during specialize and retried at the first sign-in.
- Showing the page (`interactive`) is an explicit choice. Validation warns that Windows Setup will wait there.
- The local account (`UserAccounts/LocalAccounts`), `HideOnlineAccountScreens = true` and `ProtectYourPC = 3` are unchanged.
- BypassNRO stays a second safeguard only; nothing depends on it.
- No key presses or mouse clicks are automated.

**Limitation.** Microsoft keeps changing OOBE. `HideWirelessSetupInOOBE` and `HideOnlineAccountScreens` are documented unattend settings that Windows 11 25H2 honours according to current reports. If a future build ignores them, setup may again show the page. The physical test checklist checks this.

## Drivers: Windows handles them

WDB no longer starts its own driver installation by default:

- the Hardware-aware Driver Engine is off;
- WDB's Windows Update passes search with `Type='Software'`;
- no offline driver packages are provisioned.

Windows itself is not restricted. Plug and Play installs the drivers Windows has, and Windows Update keeps offering drivers through its normal servicing. The system-wide `ExcludeWUDriversInQualityUpdate` policy is **not** written.

The health report still lists every device with a problem code, for example Code 28 "missing driver", together with what to do. Reporting is kept; automatic repair is not the default.

The driver controls stay available as opt-in options. Profiles that turn the engine on keep working unchanged.

## Hardware-vendor utilities

| Utility | In WinGet? | WDB |
|---|---|---|
| Intel Extreme Tuning Utility | yes, `Intel.IntelExtremeTuningUtility` | catalog entry, opt-in only; recommended by the health report for an unlocked Intel desktop CPU (K/KF/KS) |
| NVIDIA App | no | health report recommendation for NVIDIA GeForce/RTX/TITAN/Quadro graphics (PCI vendor 10DE), with the official page |
| AMD Software: Adrenalin Edition | no | health report recommendation for Radeon graphics (PCI vendor 1002); never because of an AMD CPU alone |
| AMD Ryzen Master | no | health report recommendation for a Ryzen CPU in a desktop chassis |

Detection runs on the installed computer from WMI, with CPU and GPU vendors checked independently; the website never guesses. Nothing is installed automatically. Install All skips every hardware-specific entry (Dell, Lenovo, Samsung, Corsair, Logitech, NZXT, Intel XTU and others). No BIOS, firmware or driver-bundle tool is ever installed by default.

## Install All / Clear All

Both catalog interfaces get a bar at the very top: the Deployment Builder catalog (Advanced › WinGet applications, and the Quick Deployment applications step) and the Application Manager.

- **Install All** selects every *eligible* package of that catalog: an automatic WinGet or Microsoft Store package, deduplicated by source and identifier.
  - It reports how many it added and how many were already selected.
  - It undoes earlier removals of eligible packages.
  - It never raises the application runtime limit.
- **Clear All** unticks every profile and device and every individual choice. Saved profiles are kept.
- The summary under the bar shows:
  - unique packages, and packages that may need interaction;
  - manual entries, security software and conflicts;
  - restarts, sign-ins, time and storage;
  - the runtime limit the selection would need;
  - the held entries, with a button that removes selected hardware-specific or conflicting entries.
- Review Install, the plan, the counts and JSON export/import all follow the selection immediately. Every package can still be unticked.

**Catalog counts (2026-12-02).** The catalog has 288 entries: the 287 audited on 2026-11-27 plus Intel XTU. 264 are eligible: 256 WinGet and 8 Microsoft Store. 24 are held back:

| Held | Count | Entries |
|---|---|---|
| Manual | 8 | Battle.net, RustDesk, FileZilla, FreeFileSync, Spybot, LaunchBox, VMware Workstation Pro, .NET Framework 3.5 |
| Hardware-specific (a vendor requirement, or a manufacturer tool) | 13 | OpenRGB, Samsung Smart Switch, Dell Command Update, Intel XTU, Lenovo System Update, Lenovo Vantage, PS Remote Play, UniFi OS Server, Corsair iCUE, Logitech G HUB, NZXT CAM, Logitech MyHarmony, Yubico Authenticator |
| Conflict | 3 | Avast, AVG, Avira (real-time antivirus; choose at most one; Microsoft Defender otherwise) |

**Why "196" and "251".** Neither number comes from the current code: both interfaces read the same catalog, `src/data/apps/catalog.json`.
- **196** matches builds of the unmerged branches that still carry the 190-entry catalog.
- **251** is close to the number of WinGet packages marked silent (250), or to "available" after some profiles were ticked.

**Known installation conflicts and cautions in a full-catalog selection:**
- **May ask for a person (13):** Nmap, Malwarebytes, SUPERAntiSpyware, K-Lite Codec Pack, PostgreSQL 18, Ubuntu 24.04 (WSL), JDownloader 2, EaseUS Partition Master, ImgBurn, Glary Utilities, Exact Audio Copy, AOMEI Backupper, Speccy.
- **Security software:** Malwarebytes and SUPERAntiSpyware. A Malwarebytes Premium trial turns on real-time protection.
- **Overlapping tools, allowed but reported:**
  - remote support: TeamViewer, AnyDesk, Chrome Remote Desktop;
  - PDF readers: SumatraPDF, Acrobat Reader;
  - office suites: LibreOffice, ONLYOFFICE.
- **Packages that change the system:**
  - K-Lite (system-wide codecs);
  - HidHide and Voicemeeter (drivers);
  - VeraCrypt (blocks feature updates if the system drive is encrypted);
  - EaseUS Partition Master;
  - MSI Afterburner;
  - Display Driver Uninstaller;
  - Glary Utilities and BleachBit;
  - Winhance.
- **iCloud:** syncing later can use a lot of disk and network.
- **Totals:** about 22 packages may ask for a restart, and 67 need an account sign-in after installation.
- **Runtime:** the suggested application runtime limit for 264 packages is **12 h** of active work; the factory default is 4 h. The review warns about this. The limit is raised only by the person, under Applications › Reliability.

## Printers

The two printer options are separate settings, and both are done at the end of the deployment (`WindowsExperience.ps1`, SYSTEM, after the applications and Office):

- **Microsoft Print to PDF:** `Disable-WindowsOptionalFeature -Online -FeatureName Printing-PrintToPDFServices-Features -NoRestart`, then the state is read back. `Disabled` or `DisablePending` count as done. Without any deployment stage, this runs at the first sign-in instead.
- **OneNote:** only queues whose name is a OneNote queue name (OneNote (Desktop), Send To OneNote 16/2016, OneNote for Windows 10, OneNote) are removed. The driver or port must also be OneNote's, on a local queue that is not shared, and not on a USB, IP, WSD or network port. OneNote itself and physical printers are never touched. OneNote may add its queue again when it runs, and the report says so.
- Both steps are idempotent: a second run reports "AlreadyDone". Failures become remaining tasks with the manual step.
