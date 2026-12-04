# Catalog audit after deployment 5 (2026-12-03)

Agent 2 (applications). Read-only: nothing was installed or run on the development computer.
Deployment-5 figures are **reported by the owner, not re-verified from logs** (the diagnostics are not on
this computer). Deployment-4 figures come from the owner's deployment-4 report, read-only.

## Method

| Check | Tool | Result |
| --- | --- | --- |
| Every WinGet and Microsoft Store entry resolves | `winget show --id <id> --exact --source <winget\|msstore> --accept-source-agreements --disable-interactivity`, winget v1.30.310, 2026-12-04T04:22Z | **280 of 280** found (the 270 entries kept plus the 10 automated entries removed below). Raw output: [winget-audit-2026-12-03.json](winget-audit-2026-12-03.json) |
| Manual entries still have no unattended package | `winget search` (winget and msstore sources) and `gh api repos/microsoft/winget-pkgs/contents/manifests/...` | unchanged, see below |
| PowerISO and Termius hashes | installer downloaded to a scratch folder (never executed), `Get-FileHash -Algorithm SHA256`, `Get-AuthenticodeSignature`, compared with the manifest | see below |
| Store package names (verification evidence) | `https://storeedgefd.dsx.mp.microsoft.com/v9.0/packageManifests/<id>` (the endpoint the msstore source uses) | package family names recorded |
| Manifests of the unverified per-user apps | `gh api` on winget-pkgs (newest version folder) | see "Verification evidence" |

`scripts/verify-winget-ids.ts` reported existing identifiers as "not found": it treated every non-200
answer (a throttled raw.githubusercontent.com request, a server error) as a missing manifest. It now
retries 403/429/5xx and network errors, reports a request that still fails as `ERR` (never `NO`), and
finds the installer manifest from the version folder listing (case-insensitive). Re-run on 2026-12-03:
Google.Chrome, Termius.Termius and PowerSoftware.PowerISO `ok`, a made-up id `NO`.

## Decisions

### Removed (owner decision; the WinGet packages still exist)

Moved to `excluded` with `removed: { date: '2026-12-03', formerId }`. A saved profile that names one
imports with "… is no longer in the WDB catalog …" and keeps the reference; nothing installs it or
replaces it.

| Entry | Identifier | Reported deployment-5 failure |
| --- | --- | --- |
| PlayStation Plus | PlayStation.PSPlus | HTTP 404 |
| Windsurf | Codeium.Windsurf | HTTP 404 |
| Blender | BlenderFoundation.Blender | HTTP 403 |
| Amazon Kindle | Amazon.Kindle | HTTP 403 |
| Glary Utilities | Glarysoft.GlaryUtilities | installer hash mismatch |
| GeForce NOW | Nvidia.GeForceNow | installer failed |
| NZXT CAM | NZXT.CAM | installer failed |
| Logitech G HUB | Logitech.GHUB | installer hash mismatch |
| AOMEI Backupper Standard | AOMEI.Backupper.Standard | installer hash mismatch (also reported slow) |
| Termius | Termius.Termius | installer failed (see below) |
| .NET Framework 3.5 | (manual entry) | not a failure: it is the Windows feature NetFx3 |

### PowerISO: `availability.status = unavailableUnattended`

| | Value |
| --- | --- |
| Manifest (winget show, winget-pkgs `manifests/p/PowerSoftware/PowerISO/9.4.0.0`) | version 9.4.0.0, `https://www.poweriso.com/PowerISO9-x64.exe`, SHA-256 `E86986B849AA32270EDE79012357161544C0647329D5E8D1D68AE505AC765C91` |
| Publisher's file today (HTTP 200, Last-Modified 2026-09-20) | 8,582,336 bytes, file version 9.5.0.0, SHA-256 `208C63F599CE938FF49BBB13C322F4B9C5B0B0FC91011820902FB6902D406944`, Authenticode **Valid**, signer Power Software Limited |
| winget-pkgs | automatic 9.4 → 9.5 update PR #482073 **open** since 2026-11-17 (two earlier ones closed) |

The unversioned URL now serves 9.5 while the manifest still describes 9.4, so every unattended install
fails WinGet's hash check (correctly). PowerISO stays visible with this reason, is skipped by Install
All and reported as skipped by a deployment. No `--ignore-security-hash`, no "install anyway". Lift the
flag once the manifest matches (re-run the hash comparison).

### Termius: removed from the automated catalog

The manifest 10.4.1 (`https://autoupdate.termius.com/windows/Install%20Termius.exe`, nullsoft, scope
user) hash `9EC2C3EF5903E73E8CD72D27569B25F8535B087F7CD2E8B726FA0E5985D84A49` **matches** the publisher's
current file (343,825,648 bytes, version 10.4.1, Authenticode Valid, Termius Corporation). The reported
deployment-5 failure is therefore not a hash problem; without the deployment logs there is no verified,
straightforward fix, so it left the automated catalog (owner instruction). Deployment 4 installed Termius
successfully (137 s install, 132 s download), so the failure may be intermittent.

### SUPERAntiSpyware: `bulkExcluded`

Not selected by Install All; a selection warning when ticked by hand. Reason (reported by the owner):
its drivers SASKUTIL and SASDIFSV showed Device Manager code 52 (driver signature not verified), not
resolved. Its manifest also uses an unversioned URL (`https://secure.superantispyware.com/SUPERAntiSpyware.exe`).

### Install All and antivirus

Install All holds the whole real-time antivirus conflict group (Avast, AVG, Avira), so it never selects
a primary real-time antivirus, let alone two. Malwarebytes stays eligible (on-demand scanner; installed
in the security stage).

### Manual entries (re-checked 2026-12-03)

| Entry | Evidence | Decision |
| --- | --- | --- |
| Battle.net | `Blizzard.BattleNet` 2.0.0.4232: exe, no `Silent` switch, `InstallLocationRequired`, unversioned URL | stays manual |
| RustDesk | no `manifests/r/RustDesk` folder; no winget or msstore search result | stays manual |
| FileZilla Client | no `manifests/t/TimKosse`; no search result | stays manual |
| FreeFileSync | no `manifests/f/FreeFileSync`; no search result | stays manual |
| Spybot – Search & Destroy | only Spybot Anti-Beacon (winget) and Spybot Identity Monitor (Store) | stays manual |
| LaunchBox | no package (search matches an unrelated tool by tag only) | stays manual |
| VMware Workstation Pro | no package (`manifests/v/VMware` holds Spring Tool Suite only) | stays manual |
| .NET Framework 3.5 | Windows optional feature NetFx3 | moved to Windows features (`system.optionalFeatures.netFx3`, default "Leave unchanged") |

## Verification evidence added (the seven unverified apps of deployment 5)

| App | Evidence in the manifest | Catalog `verify` now |
| --- | --- | --- |
| balenaEtcher | 2.1.9, exe `--silent`, scope user, ProductCode `balena_etcher` (Squirrel). The old evidence `%LocalAppData%\Programs\balena-etcher\balenaEtcher.exe` is the 1.x NSIS layout and cannot exist for 2.x | `%LocalAppData%\balena_etcher\Update.exe`, uninstall `balenaEtcher`, per user |
| GitHub Desktop | user exe (ProductCode `GitHubDesktop`, Squirrel) and machine MSI "GitHub Desktop Deployment Tool"; only the latter name was evidence | `%LocalAppData%\GitHubDesktop\Update.exe`, uninstall prefix `GitHub Desktop` (matches both), per user |
| Postman | exe `--silent`, scope user, ProductCode `Postman` | `%LocalAppData%\Postman\Update.exe`, uninstall `Postman`, per user |
| TIDAL | exe (comment "Squirrel"), scope user, DefaultInstallLocation `%LocalAppData%\TIDAL` | `%LocalAppData%\TIDAL\Update.exe`, uninstall `TIDAL`, per user |
| Figma | user exe (ProductCode `Figma`) and machine MSI | `%LocalAppData%\Figma\Update.exe`, uninstall prefix `Figma`, per user |
| Sysinternals Suite | Store 9P7KNL5RWT25, package family `Microsoft.SysinternalsSuite_8wekyb3d8bbwe` | AppX `Microsoft.SysinternalsSuite` |
| Corsair iCUE 5 | exe `--quiet`, machine, ProductCode GUID only, no Apps & features name | unchanged: no evidence-backed name or path to add (a guess would be worse). Hardware-specific, never in Install All |

Store package names were also added for WhatsApp (`5319275A.WhatsAppDesktop`), Apple Devices
(`AppleInc.AppleDevices`), Apple Music (`AppleInc.AppleMusicWin`), iCloud (`AppleInc.iCloud`), MusicBee
(`50072StevenMayall.MusicBee`), AIMP (`25018ArtemIzmaylov.AIMP`), Lenovo Vantage
(`E046963F.LenovoCompanion`) and ChatGPT. The ChatGPT product's package family is
`OpenAI.Codex_2p2nqsd0c76g0` (the Store manifest's own record).

Engine 1.11.0 also re-checks a per-user package that has no evidence right after a successful installer
(3 × 20 s, then once more at the end of the queue) because Squirrel installers can exit before their
registration exists. Deployment 4 shows the same pattern for Discord ("reported installed, but WinGet does
not find Discord.Discord"; its evidence `%LocalAppData%\Discord\Update.exe` was not found at that moment).

## SYSTEM-profile paths and duplicate Discord entries (investigation, no logs)

- The application engine cannot install as SYSTEM: it refuses to run as SYSTEM (`Get-WdaContext`, tested),
  the not-elevated fallback runs as the same signed-in user, and per-user evidence is never resolved in
  `systemprofile` (`Get-WdaDeploymentUser`, tested again in 1.11.0).
- The inventory (`DeploymentInventory.ps1`, Agent 3) falls back to the *running* account when no SID is
  given (`Get-WdiUserProfile` returns `GetFolderPath('UserProfile')`, `$hku` becomes `HKEY_CURRENT_USER`),
  and expands Run-key commands with `[Environment]::ExpandEnvironmentVariables` in its own context. Run
  as SYSTEM, both point at `C:\Windows\System32\config\systemprofile\AppData\...`. This is the most likely
  source of the reported paths; it needs the deployment user's SID and profile path, and expansion against
  that profile. Handed to Agent 3 / the lead (not my file).
- Discord duplicates: Discord registers a Start menu shortcut and an HKCU Run entry (two mechanisms of the
  same app); an inventory that also reads the SYSTEM profile can list it twice more. Shortcuts were not
  de-duplicated (Start Menu Organizer is deferred).

## Unversioned installer URLs (informational)

Entries whose manifest points at a fixed URL that the publisher can replace in place (the class that
produced the PowerISO, Glary, G HUB and AOMEI mismatches). WinGet's hash check catches a replaced file;
the engine retries once after a source refresh and never bypasses the check. Examples: Chrome
(enterprise MSI), Steam, Spotify, Ubisoft Connect, Rockstar Games Launcher, Parsec, PS Remote Play,
AnyDesk, TIDAL, PotPlayer (`.../Version/Latest/...`), Amazon Games, Minecraft Launcher, MEGA, pCloud, Box
Drive, Disk Drill, OSFMount, Autodesk Access, Adobe Creative Cloud, Microsoft 365 Copilot, Corsair iCUE,
SUPERAntiSpyware. The full machine list is `unversionedInstallerUrl` in the JSON (a heuristic: it also
lists URLs carrying a build number instead of the version).

## Security products (Agent 3's research, applied 2026-12-03)

From `docs/post-deployment-5/security-products.json` (branch feature/pd5-system-readiness):

- Avira, Avast, AVG, Malwarebytes, SUPERAntiSpyware: Agent 3's descriptions, selection warnings, `availability` records and `securityCenterName` (Avira, Avast, AVG, Malwarebytes). Avira and SUPERAntiSpyware carry `bulkExcluded` (Avira quarantined WDB components on deployment 5; SUPERAntiSpyware code 52 drivers, reported by the owner). Validation records and conflict groups unchanged.
- **Bitdefender Antivirus Free**: a **manual** entry (no package; `https://www.bitdefender.com/en-us/consumer/free-antivirus`; `Install after the deployment: requires a Bitdefender Central account; WDB keeps Microsoft Defender until then.`), conflict group `realtime-antivirus`, `alternateIds: ['Bitdefender.Bitdefender']` (recognised, never installed). The only WinGet package is the 2022 online agent without a silent mode; the Store listing XP9K931FWBP5V5 is Total Security (a trial) and is never used.
- ESET NOD32 not added (subscription / trial).
- `securityCenterName` is a new optional catalog field (brand word shown by Windows Security).

## Counts

| | Before | After |
| --- | --- | --- |
| Catalog entries | 288 | **278** (254 WinGet, 12 Store, 4 portable, 8 manual, incl. Bitdefender Antivirus Free) |
| Install All eligible | 264 | **254** |
| Held by Install All | 24 | 24: manual 8, hardware 11, conflict 3, unavailable 1 (PowerISO), excluded 1 (SUPERAntiSpyware) |
| Removal records | 2 | 13 |
