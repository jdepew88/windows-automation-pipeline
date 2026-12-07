# After deployment 6: performance and security refinements (profile schema 19)

| Component | Version |
| --- | --- |
| Profile schema | **19** |
| Application engine (signed, `app-engine-1.12.0`) | **1.12.0** |
| Windows Update engine / Retry tool | **2.5.0** / **1.3.0** |
| Start Menu Organizer | **1.0.1** |
| Built-in application profiles | revision **4** (Bitwarden Desktop no longer a Core default) |

Everything here is tested against **simulated** Windows and deployment-6 evidence only. No physical
installation has run this build.

## What changed and why (measured from deployment 6)

- **Windows Update report is cumulative.** The post-security re-check relaunched the stage and the new run
  started a fresh record, so the final report said "Installed 1, Restarts 0" instead of 14 and 3. A relaunched
  stage now continues the same record; every update is listed with its run, pass and search.
- **No full update cycle after Malwarebytes.** Definition updates alone never relaunch the stage, and a stage
  whose final verification completed is reported, not relaunched (saved about 20 minutes).
- **Settings refresh no longer waits 15 minutes.** The scan is requested early and confirmed within at most
  3 minutes; skipped when Windows already checked after the last install. The result separates: update agent
  verified, Settings refresh confirmed/unconfirmed, remaining updates, pending restart. "Fully verified" only
  when all four are good.
- **Timings:** result.json splits installing, downloading, searching, Settings refresh, install-lock waits,
  restarts and idle monitoring. No installer or download timeout was shortened.
- **Bitwarden Desktop (23.5 min)** was its web installer downloading 146 MB inside `winget install` while
  holding the install lock. Such packages now go last (catalog flag `installerDownloadsApp`), and the download
  pump no longer idles 60 s while waiting for Windows Update. Bitwarden stays in the catalog but is not a
  recommended default (the owner uses the browser extension).
- **Malwarebytes (14 min)** was the 411 MB download starting only at release. The main run now prefetches and
  verifies the installer; the security stage re-hashes and installs it, still absolutely last.
- **Malwarebytes and Defender:** Defender protection is now read from Get-MpComputerStatus (active, passive,
  off ...). Malwarebytes Premium and its trial register in Windows Security and switch Defender off; the only
  documented control is Malwarebytes Settings > Security > "Always register Malwarebytes in the Windows
  Security Center". WDB does not automate it; the report names the manual step when Defender is not active.
- **SYSTEM-profile shortcut targets** were a reading artefact: per-user shortcuts read as SYSTEM resolve to the
  systemprofile folder. The organizer and inventory now use the path stored in the shortcut; nothing on disk is
  rewritten. Duplicates and uninstallers of per-user apps are cleaned again.
- **"New" labels in Start:** best effort only (`Start_NotifyNewApps = 0`); Windows 11 has no documented
  control. Labels clear when an app is opened or right-clicked, or after a few days.
- **BitLocker without a compatible TPM:** new, off by default, Setup > Drive encryption. A Group Policy only;
  nothing is encrypted. See [../bitlocker-without-tpm.md](../bitlocker-without-tpm.md).

Details: [windows-update-findings.md](../deployment-6/windows-update-findings.md),
[apps-security-findings.md](../deployment-6/apps-security-findings.md).

## Also new before deployment 7 (profile schema 20)

- **Consistent File Explorer folder views:** "Turn off automatic file grouping" and "Turn off automatic folder
  type detection", both on by default (File Explorer > Folder views), written as the deployment user at first
  sign-in. See [../explorer-folder-views.md](../explorer-folder-views.md). To check on deployment 7: Downloads
  and an Open dialog on Downloads show one ungrouped list; a new folder of photos stays General items; Group by
  still works; the Health Report shows the three folder view checks as passed.

## Backup & Recovery catalog (built-in profiles revision 6)

New category **Backup & Recovery** (Duplicati and Kopia moved there from Files, unchanged otherwise):

| App | How | Everyday / Home |
|---|---|---|
| FreeFileSync (Standard Edition, includes RealTimeSync) | Manual: not in WinGet, and freefilesync.org offers silent installation only in the paid Business Edition. Listed with the official link in the deployment's manual installations; never run unattended. Private use only; commercial use needs the Business Edition. | Default (9 defaults now) |
| UrBackup Client (`UrBackup.UrBackup.Client`) | WinGet, silent, machine. Client only: the server is never installed, nothing is configured. | Optional |
| Veeam Agent for Microsoft Windows Free (`Veeam.VeeamAgent`) | WinGet, silent with the publisher's unattended switches (accepts Veeam's EULA and licensing policy through WinGet's package agreements); special-purpose install tier; a restart may be needed. No job created. | Optional |
| Clonezilla Live | Manual: bootable ISO from clonezilla.org (checksums GPG-signed), written to a spare USB drive; nothing installed in Windows. | Optional |

Saved configurations keep their revision (5 or earlier) and exactly their applications. To check on deployment 7:
FreeFileSync appears under the manual installations with its link; an optional UrBackup or Veeam selection
installs and verifies; no backup job, server or schedule exists afterwards.

## Importing a saved deployment (2026-12-06)

Importing the deployment 6 profile (`Windows-Deployment-Builder.json`, schema 18) did nothing visible in Quick
Deployment, the default mode. A profile from an older schema version waited for a "Use the imported profile"
click, and that confirmation was drawn inside the Advanced page, which is hidden in Quick Deployment. Import and
export themselves were complete: every one of the file's 368 values comes back unchanged.

Now a valid profile, old or current, replaces the whole configuration at once in either mode. The confirmation
names the deployment (for example "Imported Windows-Deployment-Builder.json: Joe-Desktop"), what the migration
added, and anything that still needs attention (a password that was left out). "Undo import" restores the
previous configuration. A damaged, foreign or newer file changes nothing and says why.

- **Deployment name** (Output, optional): names the exported profile and the ZIP (`Joe-Desktop.json`,
  `Joe-Desktop-deployment-package.zip`). Left empty, it is the computer name and follows the person's name and
  device type. Older profiles carry "Owner default", the starting template's name; it is read as automatic. The
  files inside the ZIP keep their fixed names (`autounattend.xml`, `Windows-Deployment-Builder.json`).
- **Applications:** a saved profile keeps its built-in profile revision (deployment 6: revision 3). It resolves
  to the same 67 applications that deployment 6 installed (66 WinGet and Store packages plus Battle.net as a
  manual follow-up), and nothing from newer defaults is added. "Use the new profile defaults" stays an explicit
  choice.
- **Passwords:** a password left out of the profile is asked for again. The SSID and every other network
  option are restored. A local account without a password stays a supported choice.

To check before deployment 7: on the live site, in a clean browser window, import the deployment 6 profile.
Joe, Joe-Desktop and the application list appear without another click. Enter the Wi-Fi password, make the
changes for deployment 7, then export (`Joe-Desktop.json`) and download `Joe-Desktop-deployment-package.zip`.
