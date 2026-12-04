# Startup Application Cleanup 1.0: contracts (final RC for deployment 6)

Branch `feature/final-rc-deployment6`, from `main` `efced29` (schema 17).

- **Lead:** schema 18, the website, the deployment hook, reports and the antivirus recommendation.
- **Specialist:** the standalone engine, its rules, fixtures and tests, on branch
  `feature/startup-engine`.

**Evidence:** the deployment-5 `startup-inventory.txt` is **not on the development computer**.
Fixtures are synthetic, modelled on the entries the owner named. The existing read-only inventory
(`src/engine/deployment/scripts/DeploymentInventory.ps1`, `Get-WdiStartupInventory` and its adapters)
shows which sources exist and how StartupApproved is read.

## 1. Behaviour (owner decision)

- **During a deployment** the cleanup runs **automatically, with no preview and no confirmation**. It
  disables every ordinary application startup entry and preserves only essential ones.
- **Disable, never delete.** The user can re-enable any entry in Settings › Apps › Startup or in Task
  Manager.
- **Preview and restore stay available** for technicians (standalone script and maintenance tool),
  but are never required.

### What is disabled (ordinary applications, whatever their category)

- Discord (both registrations, including the machine-level `Update.exe --processStart` bootstrap).
- Steam, Epic Games Launcher, GOG GALAXY, EA app, Ubisoft Connect.
- Box, Google Drive, OneDrive, Dropbox: synchronization stops until the user starts the app or
  re-enables it. This is said in the report and on the website.
- KeePassXC, the 1Password interface, the Adobe Creative Cloud interface, the Autodesk Access
  interface.
- Webex, Zoom, Teams (classic/new) user launchers, iTunesHelper, UniGetUI, the Docker Desktop
  interface, the Ollama interface, KDE Connect, Greenshot, ShareX, Spotify, Slack.
- The SUPERAntiSpyware interface (it is not real-time protection).
- Any other ordinary tray utility or launcher.

### What is preserved (genuinely necessary only; never by category alone)

- **Windows Security** (SecurityHealthSystray) and the **active antivirus' own** protection or UI
  components. The real-time antivirus products of the catalog's `realtime-antivirus` group are
  matched by rule.
- **Required hardware and driver functionality:** audio or touchpad driver helpers by rule, for
  example Realtek audio, Synaptics/ELAN/Precision touchpad, pen and touch services' user parts.
  Gaming peripheral suites are **not** essential.
- **Accessibility components.**
- **Windows servicing and security updates.** Updater tasks such as "GoogleUpdateTaskMachine",
  "MicrosoftEdgeUpdateTask…", "OneDrive Standalone Update Task" and Adobe/Mozilla maintenance are
  **not touched**.
- **WDB deployment and recovery components** (anything targeting `WindowsDeploymentBuilder`).
- **The user's explicit exceptions** (configuration `exceptions`: catalog ids or display names).
- **Never touched:** Windows services, device drivers, `\Microsoft\` scheduled tasks, Winlogon,
  Active Setup and shell extensions.

### Sources and how an entry is disabled (as Task Manager does it)

| Source | Disabled through |
| --- | --- |
| HKCU and HKLM `...\CurrentVersion\Run` | `...\Explorer\StartupApproved\Run` binary value: `03 00 00 00` plus an 8-byte FILETIME |
| 32-bit HKLM `WOW6432Node\...\Run` | `StartupApproved\Run32` |
| Startup folders (user and all users) | `StartupApproved\StartupFolder`. The `.lnk` file stays; nothing is deleted. |
| Packaged (MSIX/Store) startup tasks | Per-user `...\AppModel\SystemAppData\<PackageFamily>\<TaskId>` `State` = 1 (disabled by the user) |
| Third-party logon scheduled tasks | Report only, unless a rule explicitly says disable (UI launchers only, never updaters) |

- `RunOnce` is reported only, never changed.
- When running as **SYSTEM**, the target user's hive is `HKU\<SID>` (loaded while the deployment user
  is signed in). If it is not loaded, the engine loads `NTUSER.DAT` read/write via `reg load` under a
  unique key and **always** unloads it. If that fails, HKCU entries are reported as `skipped`, never
  guessed.

## 2. Command line (`Invoke-StartupCleanup.ps1`, ASCII, PowerShell 5.1, functions only when dot-sourced)

```
-Preview (default when neither -Apply nor -Restore)   -Apply   -Restore [-BackupId <id>] [-All]
-TargetUser <name|SID> (required as SYSTEM; never SYSTEM's own hive)
-ConfigPath <file>  -RulesPath <file>  -ReportPath <folder>  -BackupRoot <folder>
-Simulation <file>   (tests: a JSON "computer" replacing the registry, startup folders, packaged tasks and scheduled tasks; nothing real is read or written)
```

- **Exit codes:**

  | Code | Meaning |
  | --- | --- |
  | 0 | Success |
  | 10 | Completed with warnings (an entry could not be disabled, the hive was not available) |
  | 20 | Refused or failed: no verified backup, SYSTEM without a target user, invalid input |

- **Backup** (before any change):
  `<BackupRoot>\<id>\backup.json` holds every touched value's original StartupApproved bytes, or
  "absent", plus the packaged task `State`. Startup folder `.lnk` files are copied as bytes. The
  backup root is created with a SYSTEM/Administrators-only ACL, and an untrusted root is refused at
  restore.
- **Restore** puts back exactly the original bytes, or "absent". `-All` undoes every run, newest
  first.
- **Idempotent:** a second Apply changes nothing and creates no backup.

## 3. Configuration (`startup-config.json`, generated by the lead)

```json
{ "schemaVersion": 1, "enabled": true, "disableOrdinary": true,
  "exceptions": ["keepassxc"],
  "catalog": [ { "id": "discord", "displayName": "Discord", "publisher": "Discord Inc.", "packageIdentifier": "Discord.Discord", "detectNames": ["Discord"], "conflictGroup": "" } ] }
```

## 4. Report (`<ReportPath>\startup-cleanup.json` and `.txt`; `before`/`after` inventories)

```
{ version: '1.0.0', status, exitCode, mode, startedUtc, durationMs, targetUser{name,sid},
  counts: { discovered, disabled, alreadyDisabled, preserved, reportOnly, failed, skipped },
  entries: [ { source, scope, name, command, app, classification: 'ordinary'|'essential'|'reportOnly',
               reason, before: 'enabled'|'disabled', action: 'disable'|'keep'|'none', result, error } ],
  backup{ id, path } | null, restore{ command, allCommand } }
```

- The **lead's hook** (Complete-Deployment.ps1 `Invoke-WddStartupCleanupHook`) runs it after the
  Start Menu Organizer and before the primary report and third-party antivirus, as SYSTEM with
  `-Apply -TargetUser <SID> -ReportPath <dataRoot>\reports\startup -BackupRoot <dataRoot>\Startup\Backups`.
- The **final report** re-reads the startup inventory at the end (after any restart) and flags
  ordinary entries that are enabled again.
