# Startup Application Cleanup 1.0.0: specialist handoff

Branch `feature/startup-engine` (from `5a595fd`, contracts). Not pushed, not merged.

| File | Purpose |
| --- | --- |
| `src/engine/startup/scripts/Invoke-StartupCleanup.ps1` | The engine (PowerShell 5.1, ASCII, functions only when dot-sourced; prefix `Wsc`) |
| `src/engine/startup/rules/startup-rules.json` | Rules 1.0.0: 68 application rules (28 essential, 40 ordinary) (essential: Windows Security, accessibility, 9 antivirus products, hardware helpers, updaters; ordinary: the owner's examples, peripheral suites, display trays), logon-task updater guard |
| `tests/powershell/StartupFixture.ps1` | The simulated computer (63 startup entries) and helpers |
| `tests/powershell/StartupCleanup.Tests.ps1` | 32 scenarios, all on `-Simulation` |
| `tests/unit/powershell.test.ts` | One `it` block runs the suite (timeout 300 s) |
| `docs/startup-cleanup/rules.md`, `physical-test.md` | Rule reference with evidence; the owner's commands on a real PC |

## 1. Interface (contracts section 2)

```
Invoke-StartupCleanup.ps1 [-Preview] [-Apply] [-Restore [-All | -BackupId <id>]] [-TargetUser <name|SID>]
    [-ConfigPath <file>] [-RulesPath <file>] [-ReportPath <folder>] [-BackupRoot <folder>] [-Simulation <file>]
```

- Preview is the default. `-Apply` and `-Restore` need SYSTEM or an elevated administrator (exit 20
  otherwise). As SYSTEM, `-TargetUser` is required (exit 20); SYSTEM / LocalService / NetworkService (by name
  or SID) are refused as targets, and a profile under `config\systemprofile` is refused.
- Defaults: `-RulesPath` = `..\rules\startup-rules.json`, then `startup-rules.json` next to the script;
  `-BackupRoot` = `%ProgramData%\WindowsDeploymentBuilder\Startup\Backups`; `-ReportPath` =
  `%ProgramData%\WindowsDeploymentBuilder\Startup\Reports`. The hook passes both explicitly.
- Exit codes: `0` success; `10` completed with warnings (an entry failed, user entries skipped because the
  hive was unavailable, a hive could not be unloaded, a restore collision, any warning); `20` refused or
  failed (no verified backup, SYSTEM without a target user, invalid input, untrusted or tampered backup,
  restore errors). A refusal still writes `startup-cleanup.json` (or `-restore.json`) with
  `status: refused` and `message` when a report folder is known.
- User hive: `HKU\<SID>` and `HKU\<SID>_Classes` when Windows loaded them; otherwise `reg load` of
  `NTUSER.DAT` and `AppData\Local\Microsoft\Windows\UsrClass.dat` under `HKU\WDB_SUC_<8 hex>` /
  `..._Classes`, always unloaded in `finally` (GC first, 5 tries); an unload failure is a warning. Packaged
  tasks live in the **classes** hive (UsrClass.dat), not in NTUSER.DAT; the existing read-only inventory
  reads `HKU\<SID>\Software\Classes\...`, which only works while Windows has the profile loaded.
- Backup: `<BackupRoot>\<yyyyMMdd-HHmmssfff-xxxxxx>\backup.json` + `backup.json.sha256` + `files\NNN-<scope>-<name>.lnk`.
  Items: `kind` (`approved` | `packagedState` | `task`), logical `key` (`HKLM\...`, `USER\...`,
  `USERCLASSES\...`: independent of where the hive was mounted), `valueName`, `original`
  (`{present, kind, hex}` or the State / task state), `written` (recorded **before** the write, so an
  interrupted Apply, `status: prepared`, is restorable), `result`, `file {path, backupRelativePath, sha256}`.
  A real elevated run creates the backup root with SYSTEM + Administrators only (inheritance off, owner
  Administrators); Restore refuses an untrusted root and skips an untrusted backup folder/manifest. The ACL is
  neither set nor checked in `-Simulation` runs.
- Restore: only a value that still holds exactly what the cleanup wrote is put back (original bytes, or
  the value deleted when it was absent); a value equal to the original is `alreadyRestored`; anything else
  is a `collision` (left as it is). A Startup-folder shortcut that disappeared is noted with the path of its
  copy (never re-created automatically). Restored manifests get `status: restored`; `-Restore` picks the
  newest open backup of this target user, `-All` all of them newest first; backups of other users are
  skipped (`skippedOtherUsers`), an explicit `-BackupId` of another user is refused.

## 2. Configuration fields read (`startup-config.json`, contracts section 3)

`schemaVersion` (warning if not 1), `enabled` (false: nothing disabled, note in the report),
`disableOrdinary` (false: ordinary entries `keptByConfiguration`), `exceptions[]` (catalog ids or display
names; normalized: letters+digits, case-insensitive), `catalog[]`: `id`, `displayName`, `publisher`,
`packageIdentifier`, `detectNames[]`, `conflictGroup` (read; catalog entries only name entries and feed
exceptions; antivirus preservation is by rule + installed product). Unknown fields are ignored. Without
`-ConfigPath`: enabled, disableOrdinary, no exceptions, no catalog.

## 3. Report fields (`startup-cleanup.json` / `.txt`, plus `startup-before.txt`, `startup-after.txt`)

Contract fields: `version` `1.0.0`, `status` (`completed` | `completedWithWarnings` | `refused`), `exitCode`,
`mode` (`preview` | `apply`), `startedUtc`, `durationMs`, `targetUser {name, sid, profile}`,
`counts {discovered, disabled, alreadyDisabled, preserved, reportOnly, failed, skipped}`,
`entries[] {source, scope, name, command, app, classification, reason, before, action, result, error}`,
`backup {id, path} | null`, `restore {command, allCommand}`.

Additions (the lead may ignore them): `counts.wouldDisable` (preview), `counts.keptByConfiguration`;
`entries[].rule`, `group`, `catalogId`, `note`, `location`, `valueName`, `stateDetail`, `publisher`;
`result` values `disabled | wouldDisable | alreadyDisabled | preserved | reportOnly | keptByConfiguration |
failed | skipped`; `source` values `Run | Run32 | StartupFolder | PackagedTask | ScheduledTask | RunOnce |
PolicyRun`; `userRegistry {user, classes}`, `notes[]` (the sync-client sentences, deduplicated),
`warnings[]`, `rulesVersion`, `configuration {present, enabled, disableOrdinary, exceptions}`,
`installedProducts[]`, `timings`, `before[]` / `after[]` (`{source, scope, name, command, state, detail}`;
`after` is projected in a preview, re-read after an Apply). `counts` add up to `discovered`.

Restore report `startup-cleanup-restore.json` / `.txt`: `operation: restore`, `all`, `restored`,
`alreadyRestored`, `backups[] {id, path, errors}`, `collisions[]`, `errors[]`, `items[]`, `notes[]`, `note`,
`skippedOtherUsers`, `exitCode`, `status`.

## 4. Lead actions

1. Hook (`Invoke-WddStartupCleanupHook`): `-Apply -TargetUser <SID> -ConfigPath <generated config>
   -ReportPath <dataRoot>\reports\startup -BackupRoot <dataRoot>\Startup\Backups`; package
   `startup-rules.json` in `..\rules` (or next to the script). Treat `10` as warning, `20` as a reported
   failure (nothing changed when the backup failed).
2. Website / report text: the sync note is in `notes[]` and in each sync entry's `note`; the restore
   commands are in `restore.command` / `restore.allCommand`.
3. Final report: re-read with the inventory and flag `ordinary` entries enabled again; matching by
   `source` + `scope` + `name` (the StartupApproved value name / Startup file name / `family\task`).
4. Order note: the hook runs **before** the third-party antivirus is installed, so a freshly installed
   antivirus keeps its startup entries enabled; a re-run after installation preserves it by rule.

## 5. Decisions for the lead to confirm

- **Display helpers are all ordinary** (Intel tray/hotkeys/`igfxpers`, NVIDIA GeForce Experience and
  `NvCpl.dll,NvStartup`, AMD Radeon Software): modern drivers do their work in services. Evidence on old
  hardware may move `igfxpers` to essential.
- **Adobe**: `Creative Cloud.exe`, `CCXProcess.exe`, `AGCInvokerUtility.exe` (Genuine Service invoker),
  `acrotray.exe` disabled; `AdobeARM` and the AAM `UpdaterStartupUtility` preserved as updaters; Adobe
  services and scheduled tasks untouched.
- **Kept although not in the owner's list**: `ctfmon.exe` (text input), VM guest tools (`vmtoolsd -n vmusr`,
  `VBoxTray`), Waves `WavesSvc64` (jack detection), ASUS ATK hotkeys, Alps touchpad, Windows Speech
  Recognition, `jusched` (Java updates).
- **Logon task disable rules: none shipped**; the mechanism (backup, restore, updater guard) is tested with a
  test-only rule. AMD `StartCN` is the first candidate once a real inventory shows it.
- **Packaged `State` numbering**: the owner's table (4 disabled by policy, 5 enabled by policy) differs from
  the WinRT enum (3 / 4). Only `2 -> 1` is ever written; every other value except 0/1 is report-only, so
  both readings are safe.
- **Microsoft Edge startup boost** (`msedge.exe --no-startup-window`) is disabled.
- **Non-elevated Apply is refused** (exit 20) rather than disabling only the user's entries.

## 6. Tests and timings

`powershell -NoProfile -ExecutionPolicy Bypass -File tests\powershell\StartupCleanup.Tests.ps1`: 32 passed,
about 13 s (preview ~0.6 s, apply ~0.35 s on the simulated computer; 4 standalone `powershell.exe` runs).
Real read-only preview on the development computer: 52 entries in 2.3 s (inventory 1.3 s, of which most is
`Get-ScheduledTask` and the Uninstall keys). `WDB_NO_SYSTEM_CHANGES=1`: every real adapter throws (tested);
no run touches `%ProgramData%\WindowsDeploymentBuilder`.

## 7. Review fixes (rules 1.1.0, engine still reports version 1.0.0)

- Antivirus registered with Windows Security Center but without a rule: kept (`securityCenter`) by vendor
  folder or publisher; Microsoft Defender never makes Microsoft entries essential. McAfee rule now matches
  any installed `McAfee...` product except WebAdvisor / Safe Connect.
- Unmatched helpers under `\System32\DriverStore\` or `\System32\drivers\`: kept (`driverPackage`);
  new rules `asus-smart-gesture`, `conexant-audio`, `idt-audio`, `dolby-audio` (72 rules, 32 essential).
- Existing untrusted backup root: re-protected when it holds only engine backups (warning, exit 10), else
  Apply refused before any change (exit 20).
- A failure after values were written (manifest update, report writing) returns exit 10,
  `status: completedWithWarnings`, with `backup {id, path}` and the counts; the manifest stays `prepared`,
  which Restore handles. Test fault hooks: simulation `faults: ["manifestUpdate" | "reportWrite"]`.
- Restore: recorded 'absent' + current enabled value = delete (rules.md section 6); a `-Restore -All` chain
  ends at the original state without a collision.
- Report fields unchanged.
