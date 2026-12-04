# Start Menu Organizer 1.0.0: specialist handoff

Branch `feature/smo-engine` (from `a199ffc`, contracts). Not pushed, not merged.

| File | Purpose |
| --- | --- |
| `src/engine/start-menu/scripts/Organize-StartMenu.ps1` | The organizer (PowerShell 5.1, ASCII, `[CmdletBinding(SupportsShouldProcess)]`, functions only when dot-sourced) |
| `src/engine/start-menu/rules/start-menu-rules.json` | Rules 1.0.0: 76 application rules, generic patterns, protected entries, publisher prefixes |
| `tests/powershell/StartMenuFixture.ps1` | Synthetic fixture: 243 real `.lnk`/`.url` + `desktop.ini` under a temp folder, a junction, a 500-shortcut generator |
| `tests/powershell/StartMenu.Tests.ps1` | 33 scenarios; `-WritePreviewDoc <file>` regenerates `fixture-preview.md` |
| `tests/unit/powershell.test.ts` | One `it` block runs the suite (timeout 300 s) |
| `docs/start-menu-organizer/rules.md`, `physical-test.md`, `fixture-preview.md` | Rule reference, owner commands, fixture before/after |

## 1. Interface (as in contracts section 2)

```
Organize-StartMenu.ps1 [-Mode CleanOnly|Flatten|Categorize] [-Preview] [-Apply] [-Restore [-All | -BackupId <id>]]
    [-TargetUser <name|SID>] [-MachineOnly|-UserOnly] [-RulesPath <file>] [-ConfigPath <file>]
    [-ReportPath <folder>] [-BackupRoot <folder>] [-InputRoot <folder>] [-WhatIf]
```

- Preview is the default. `-Apply -WhatIf` runs as a preview (warning in the report).
- Restore is an undo stack: each Apply that changes something makes one backup (none when nothing
  changes); `-Restore` undoes the newest backup not yet restored ("the layout before the last change");
  `-Restore -All` undoes all of them newest first ("the original layout"); `-BackupId` restores one backup.
  Restored manifests get `status: restored`. Shortcuts added in between are kept. The report's
  `restore.originalLayoutCommand` holds the `-All` command; the restore report lists `backups[]` and `note`.
- Categorize re-runs: managed category/publisher folders never give a shortcut a folder identity, and a
  shortcut whose category is only the fallback (`categorySource: fallback`, neither catalog nor rule) stays in
  the configured category folder it already sits in. Each action reports `categorySource`
  (`catalog | rule | folderRule | publisher | hint | fallback`).
- The configuration's `backupRoot`/`reportRoot` fields are ignored by the script: the command line
  (`-BackupRoot`, `-ReportPath`) or the defaults apply.
- Shared backup root: `-Restore` / `-Restore -All` choose only backups whose recorded roots match this run's
  roots; others are skipped (`skippedOtherStartMenus` in the restore report), never an error. An explicit
  foreign `-BackupId` is refused (20).
- Backup trust (real runs as SYSTEM or an elevated administrator): a backup root the organizer creates gets
  a SYSTEM + Administrators ACL (inheritance off, owner Administrators); an existing root writable by others
  is a warning at Apply. Restore refuses (20) a backup root, and skips (error) a backup folder or manifest,
  that is not owned by SYSTEM/Administrators/TrustedInstaller or is writable by anyone else. **Test hook:**
  the ACL is neither set nor checked in `-InputRoot` fixture runs or in non-elevated runs (which can only
  write where the user can anyway); `Test-WsmTrustedAcl` / `Test-WsmBackupTrust` are unit-tested.
- Stable `actions[].result` values: `removed`, `moved`, `renamed` (applied), `failed` (with `error`);
  empty in a preview. Folder actions: `removed` / `failed`.
- Defaults: `-RulesPath` = `..\rules\start-menu-rules.json`, then `start-menu-rules.json` next to the
  script (the package can ship both files in one folder). `-BackupRoot` =
  `%ProgramData%\WindowsDeploymentBuilder\StartMenu\Backups`, `-ReportPath` =
  `%ProgramData%\WindowsDeploymentBuilder\StartMenu\Reports`. Mode: `-Mode`, else `config.mode`, else
  `Flatten` with a configuration, `CleanOnly` without one.
- Exit codes: `0` success; `10` completed with warnings (unresolved targets, collisions, reparse points,
  per-item errors); `20` refused or failed (SYSTEM without `-TargetUser`, `-TargetUser` SYSTEM/LocalService/
  NetworkService, unknown user or profile, backup failure, rules/config missing or invalid, output folder
  inside a Start menu, junction as a root, `WDB_NO_SYSTEM_CHANGES=1` without `-InputRoot`).
- **The hook must treat 10 as success.** A real Start menu almost always has an unresolved target.
- Dot-sourcing defines the functions (entry point `Invoke-WsmOrganizer`, same parameters, returns
  `@{ exitCode; report; reportPath; message; detail; timings }`). Note: dot-sourcing a script with a
  `param()` block creates `$Mode`, `$Apply`, ... in the caller's scope.
- `WDB_NO_SYSTEM_CHANGES=1`: the real Start menu is refused (needs `-InputRoot`), and `-ReportPath` (and
  `-BackupRoot` for Apply/Restore) must be explicit.
- Target user: `-TargetUser` SID or account -> `ProfileList\<SID>\ProfileImagePath` -> the user's
  `User Shell Folders\Start Menu` when the hive is loaded (folder redirection), else
  `<profile>\AppData\Roaming\Microsoft\Windows\Start Menu`. Without `-TargetUser` and not SYSTEM: the
  current user. A root under `config\systemprofile` is refused.

## 2. Configuration and rules fields

Configuration (contracts section 3), all optional: `mode`, `options` (14 booleans, unknown names ignored
with a warning), `grouping` (`category` | `publisher`), `sortPrefix` (max 5 characters, no `*`, `.`, `/` or
invalid file-name characters; `!` is fine), `categories` (key -> folder name; invalid names fall back to
`rules.categoryNames` with a warning; unknown keys ignored), `rootApps` (rule ids or catalog ids),
`catalog[]` (`id`, `displayName`, `publisher`, `packageIdentifier`, `category`, `detectNames`, optional
`homepage` for publisher-website detection). Catalog match: `packageIdentifier` in the rule's `wingetIds`,
catalog `id` = rule id, or `detectNames`/`displayName` = the shortcut name (or its leading words).

Rules: see `rules.md` (sections, classification order, collections, alternate launch modes, naming).

## 3. Report (contracts section 4, plus additions)

`<ReportPath>\start-menu-organizer.json` / `.txt`, `start-menu-before.json/.txt`,
`start-menu-after.json/.txt` (projected in a preview, re-read after Apply). Restore writes
`start-menu-organizer-restore.json/.txt` (the main report is kept).

Contract fields: `version, mode, preview, startedUtc, durationMs, targetUser{name,sid,profile},
roots[{scope,path}], counts{inspected, uninstallers, documentation, websites, promotional, duplicates,
flattened, emptyFolders, renamed, categorized, collectionsPreserved, protected, unresolved,
systemProfileTargets, errors}, actions[], packagedApps{count,note}, systemProfileTargets[], collisions[],
backup{id,path,manifest}|null, restore{command}`.

Additions: `status` (`completed` | `completedWithWarnings` | `refused`), `exitCode`, `message` (refused),
`options`, `grouping`, `rulesVersion`, `warnings[]`, `timings{inventoryMs, planMs, backupMs, applyMs}`,
`reparsePoints[]`, `packagedApps.apps[]`; extra counts `alternateLaunch, removed, moved, collisions,
reparsePoints, outsidePrograms, packagedApps`. `counts.documentation` includes readme/license and release
notes. Actions carry the inventory too: `name, folder, workingDirectory, icon, description, targetExists,
publisher, appId, catalogId, wingetId, category, collection, newName`. `kind` values: `app, uninstaller,
documentation, licenseReadme, releaseNotes, website, promotional, duplicate, alternateLaunch, pwa, userUrl,
userDocument, folderLink, unresolved, systemProfileTarget, protected, startup, outsidePrograms, other,
emptyFolder`. A refusal writes a minimal report (`status: refused`, `counts: null`) to the report folder
when it is known and not inside a `Start Menu` folder.

Backup: `<BackupRoot>\<yyyyMMdd-HHmmss-xxxxxx>\files\<scope>\<path>` + `backup-manifest.json`
(`files[]` with `originalPath, relativePath, scope, backupPath, backupRelativePath, sha256, attributes,
proposedAction, appliedAction, newPath, result, error`; `folders[]` removed folders with `desktop.ini`
copies and attributes; `createdFolders[]`; `structure[]` every folder of both roots; `roots[]`; `status`
`prepared` -> `applied`). No change is made before every copy is verified. Nothing to change -> no backup.

## 4. Tests run and results (development computer, 2026-12-03)

`powershell -NoProfile -ExecutionPolicy Bypass -File tests\powershell\StartMenu.Tests.ps1`:
**33 passed, 0 failed** (about 75 s). `npx vitest run tests/unit/powershell.test.ts -t "Start Menu Organizer"`:
passed (80 s). Covered: uninstallers (target, msiexec, publisher-specific, name+evidence), Revo/BCU/Geek
exceptions, documentation + separate readme/release-notes options, websites/promotional, user URL and PWA
kept, nested and single-app flatten, duplicates (same scope, cross scope, different arguments kept),
collections, Python versions, architecture labels, empty folders, protected Windows/WDB/Startup/pinned Edge,
localized names, unresolved/advertised/shell/SYSTEM-profile targets, outside-Programs report only, junction
skipped and its target untouched, backup failure (exit 20, nothing changed), naming collision, byte-identical
restore, restore collision never overwritten, idempotent Apply (Flatten, Categorize, publisher grouping),
Categorize with catalog/sortPrefix/rootApps and no empty categories, publisher grouping, options alone,
`-MachineOnly`/`-UserOnly`, SYSTEM refusal, path traversal (helper, config names, tampered manifest,
`-BackupId`, outputs inside a Start menu), standalone process exit codes 10/20, `-WhatIf`, dot-source safety,
and a check that the real Start menus and `ProgramData\WindowsDeploymentBuilder` were not written.

Measured timings: fixture (243 shortcuts) preview 2.2 s, apply 2.6 s, restore 0.9 s. Large catalog
(500 shortcuts): preview 2.5 s (inventory 1.4 s, plan 0.7 s), apply 4.4 s, restore 1.7 s.

Additional sanity check: a **read-only preview of the development computer's own Start menu** (not the
owner's test PC, nothing committed): 498 shortcuts, inventory 1.5 s, plan 0.7 s, no errors. It revealed and
fixed three gaps now covered by fixtures: a `.lnk` to a web address has an empty `TargetPath` (URL read from
the file bytes); a `.lnk` to a `website.url` file; shortcuts to folders (`Saved Games`, SDK `Samples`) and
context-less helpers (`Some Game [GOG.com]\Tools\Graphic Mode Setup`) must not be flattened. It also
confirmed the real name `ScummVM (with console)`.

**No archive-based results exist**: the fifth-deployment archives are not on this computer. The owner runs
`physical-test.md` on the test PC.

## 5. Limitations

- Packaged (Store/MSIX) apps cannot be placed in folders by file-system means; they are listed only
  (`Get-StartApps` for the current user; `Get-AppxPackage -User <SID>` as SYSTEM, which needs admin).
- Windows 11 Start shows one folder level: collections stay at the top level in Categorize mode.
- A promoted or flattened collection loses its folder's `desktop.ini` localized name (the old folder's
  `desktop.ini` is backed up and removed with the folder).
- Duplicates in one scope keep the shallowest copy: when a user already copied launchers to the top level,
  the folder copies go (seen on the development computer: PuTTY, Git copies), which can split a collection.
- File symbolic links in the fixture are not created (needs Developer Mode); file reparse points are
  skipped by the same code path as junctions.
- Antivirus can scan shortcuts that start `powershell.exe -File ...` for many seconds when they are first
  read (seen once: 21 s); the fixture avoids it, a real Start menu may show it in `timings.inventoryMs`.
- Rule knowledge comes from the shortcut names in the owner's prompt; targets and some names (ScummVM,
  REAPER variants, SABnzbd, SUPERAntiSpyware alternate start) need confirmation on the test PC.

## 6. Decisions the lead must confirm

1. Categorize keeps collections (PuTTY, Git, Python 3.x, ...) at the top level, not inside categories.
2. No configuration -> `CleanOnly`; a configuration without `mode` -> `Flatten`.
3. `removeEmptyFolders` also applies in CleanOnly (only folders left empty by the removals).
4. Exit 10 for unresolved targets / collisions / reparse points; Restore exits 20 when entries were
   rejected or failed, 10 for collisions.
5. Names: `Microsoft Edge` never renamed or moved (WDB pins its path); `Microsoft Teams`,
   `Microsoft Store`, `Microsoft To Do`, `Microsoft 365`, `Google Earth (Pro)` keep their prefixes.
6. Categories: Private Internet Access -> `security`, NoMachine -> `networking`, browsers ->
   `applications`, KDE Connect -> `communication`, Ollama -> `development`, Autodesk Access -> `utilities`.
7. Aggressive classifications in `rules.md` section 8, notably: SUPERAntiSpyware alternate start
   **kept**; TreeSize administrator mode, Playnite/SABnzbd safe modes, Viber compatibility mode **removed**.
8. Single-application folders flatten only when the name keeps its context (rule or shared word);
   folder links, PWAs, user URLs and desktop.ini-localized shortcuts are never moved.
9. Cross-scope duplicates: the machine copy stays; a broken (unresolved) target is never deduplicated.
10. The report additions in section 3 (and the separate restore report file).
11. Backup id format `yyyyMMdd-HHmmss-xxxxxx` (UTC); "latest" = highest id.
