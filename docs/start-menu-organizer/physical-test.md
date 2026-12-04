# Start Menu Organizer: test on the owner's test PC

The development computer does not have the fifth-deployment Start menu archives. Every automated result
comes from **synthetic fixtures** (`tests/powershell/StartMenuFixture.ps1`). The real preview, and the
first real Apply / Restore, must run on the test PC with the commands below. Nothing here needs the website.

The reports contain the user name, the profile path and the list of installed applications: keep them
private (send them directly; never commit them).

## 0. Prepare

1. Copy the two files from branch `feature/smo-engine` to the test PC, keeping the layout (the script finds
   the rules in `..\rules`):

   ```
   C:\WDB-SMO\scripts\Organize-StartMenu.ps1      (src/engine/start-menu/scripts/)
   C:\WDB-SMO\rules\start-menu-rules.json         (src/engine/start-menu/rules/)
   ```

2. Open **Windows PowerShell 5.1** (not PowerShell 7). Check that the test switch is not set:
   `$env:WDB_NO_SYSTEM_CHANGES` must print nothing.
3. Find the deployment user's SID: `whoami /user` (as that user), for example `S-1-5-21-...-1001`.
4. Optional, for the byte-for-byte comparison after Restore (step 6):

   ```powershell
   $roots = "$env:ProgramData\Microsoft\Windows\Start Menu", "$env:APPDATA\Microsoft\Windows\Start Menu"
   Get-ChildItem $roots -Recurse -Force -File | Get-FileHash | Select-Object Path, Hash | Export-Csv C:\WDB-SMO\hashes-before.csv -NoTypeInformation
   ```

## 1. Previews (read-only, as the deployment user; no administrator rights needed)

```powershell
cd C:\WDB-SMO
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Organize-StartMenu.ps1 -Mode CleanOnly  -ReportPath C:\WDB-SMO\preview-cleanonly ; $LASTEXITCODE
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Organize-StartMenu.ps1 -Mode Flatten    -ReportPath C:\WDB-SMO\preview-flatten   ; $LASTEXITCODE
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Organize-StartMenu.ps1 -Mode Categorize -ConfigPath C:\WDB-SMO\start-menu-config.json -ReportPath C:\WDB-SMO\preview-categorize ; $LASTEXITCODE
```

Expected exit code: `0` or `10` (10 = warnings: unresolved targets, collisions, junctions). Nothing in the
Start menu changes. Each folder holds `start-menu-organizer.txt` (read this first), `.json`,
`start-menu-before.txt/.json` and `start-menu-after.txt/.json` (the projected layout).

`C:\WDB-SMO\start-menu-config.json` for the Categorize preview (until the website generates it):

```json
{
  "schemaVersion": 1,
  "mode": "Categorize",
  "grouping": "category",
  "sortPrefix": "",
  "categories": { "applications": "Applications", "communication": "Communication", "development": "Development",
                  "games": "Games", "graphics": "Graphics", "hardware": "Hardware", "media": "Media",
                  "networking": "Networking", "office": "Office", "security": "Security", "storage": "Storage",
                  "utilities": "Utilities" },
  "rootApps": ["chrome", "firefox", "edge"]
}
```

Also preview publisher grouping: copy the file with `"grouping": "publisher"` and run it to
`C:\WDB-SMO\preview-publisher`.

## 2. Preview as administrator for the deployment user (both scopes, as the hook sees them)

In an **elevated** Windows PowerShell:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File C:\WDB-SMO\scripts\Organize-StartMenu.ps1 -Mode Flatten -TargetUser S-1-5-21-...-1001 -ReportPath C:\WDB-SMO\preview-admin ; $LASTEXITCODE
```

Check in the report: `targetUser.profile` is the deployment user's profile, both roots are listed, and the
packaged-app count is plausible.

## 3. Preview as SYSTEM (exactly how Complete-Deployment runs it)

Create `C:\WDB-SMO\preview-system.cmd`:

```
powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\WDB-SMO\scripts\Organize-StartMenu.ps1 -Mode Flatten -TargetUser S-1-5-21-...-1001 -ReportPath C:\WDB-SMO\preview-system
echo %ERRORLEVEL% > C:\WDB-SMO\preview-system\exitcode.txt
powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\WDB-SMO\scripts\Organize-StartMenu.ps1 -Mode Flatten -ReportPath C:\WDB-SMO\preview-system-refused
echo %ERRORLEVEL% > C:\WDB-SMO\preview-system-refused-exitcode.txt
```

Then, elevated:

```powershell
schtasks /Create /TN WDB-SMO-Preview /SC ONCE /ST 23:59 /RU SYSTEM /RL HIGHEST /TR "C:\WDB-SMO\preview-system.cmd" /F
schtasks /Run /TN WDB-SMO-Preview
# wait ~30 seconds
schtasks /Delete /TN WDB-SMO-Preview /F
```

Expected: `preview-system\exitcode.txt` = 0 or 10 with the same plan as step 2; the second run (no
`-TargetUser`) is refused: `preview-system-refused-exitcode.txt` = 20 and
`preview-system-refused\start-menu-organizer.json` has `status: refused`. SYSTEM's own Start menu is never
read or changed.

## 4. Apply (elevated; after the previews look right)

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File C:\WDB-SMO\scripts\Organize-StartMenu.ps1 -Apply -Mode Flatten -TargetUser S-1-5-21-...-1001 -BackupRoot C:\WDB-SMO\Backups -ReportPath C:\WDB-SMO\apply-flatten ; $LASTEXITCODE
```

The report names the backup (`C:\WDB-SMO\Backups\<id>\` with the shortcut copies and
`backup-manifest.json`) and the exact restore command. Then check, signed in as the deployment user:

- [ ] The pinned Microsoft Edge, Settings, Control Panel, Microsoft Store and File Explorer still work.
- [ ] The Startup folder is unchanged; apps that start at sign-in still do (sign out and in once).
- [ ] Every shortcut that moved or was renamed starts its application.
- [ ] Removed: uninstallers, manuals, readme/license/release notes, publisher web links, alternate modes.
- [ ] Kept: Revo Uninstaller / BCUninstaller / Geek Uninstaller, user web links, installed web apps (PWAs),
      collections (PuTTY, Git, LibreOffice, calibre, Python per version, PostgreSQL, ...).
- [ ] Windows folders (Accessibility, Windows Tools / Administrative Tools, System Tools, Windows
      PowerShell) and the WDB shortcuts are untouched.
- [ ] Shortcuts whose target is in `C:\Windows\System32\config\systemprofile\` are listed under
      "SYSTEM-profile targets" and untouched.

Run the same Apply a second time to `C:\WDB-SMO\apply-again`: expected **no** removals, moves or renames
and no new backup.

Repeat with `-Mode Categorize -ConfigPath C:\WDB-SMO\start-menu-config.json` if wanted (restore first, step 5).

## 5. Restore (elevated)

Restore works like an undo stack: every Apply that changes something makes one backup (an Apply that
changes nothing makes none); a restored backup is marked `restored` in its manifest.

```powershell
# The original layout (before the first Apply): undoes every Apply, newest first.
powershell -NoProfile -ExecutionPolicy Bypass -File C:\WDB-SMO\scripts\Organize-StartMenu.ps1 -Restore -All -TargetUser S-1-5-21-...-1001 -BackupRoot C:\WDB-SMO\Backups -ReportPath C:\WDB-SMO\restore-all ; $LASTEXITCODE
# Only the layout before the last change (the newest backup not restored yet). Run again to step further back.
powershell -NoProfile -ExecutionPolicy Bypass -File C:\WDB-SMO\scripts\Organize-StartMenu.ps1 -Restore -TargetUser S-1-5-21-...-1001 -BackupRoot C:\WDB-SMO\Backups -ReportPath C:\WDB-SMO\restore ; $LASTEXITCODE
```

(`-BackupId <id>` restores that one backup.) Expected exit 0 and `start-menu-organizer-restore.txt` naming
the backups restored. Shortcuts added since (new applications) are kept where they were added; a file that
appeared at an original place is never overwritten (exit 10, reported as a collision). With nothing left to
restore: exit 0, "Nothing to restore".

Test the chain once: Apply (Flatten), install or copy one new shortcut into a new folder, Apply again,
Apply a third time (no new backup), then `-Restore -All`: the original layout plus the new shortcut.

## 6. Byte-for-byte comparison (optional)

```powershell
Get-ChildItem $roots -Recurse -Force -File | Get-FileHash | Select-Object Path, Hash | Export-Csv C:\WDB-SMO\hashes-after-restore.csv -NoTypeInformation
Compare-Object (Import-Csv C:\WDB-SMO\hashes-before.csv) (Import-Csv C:\WDB-SMO\hashes-after-restore.csv) -Property Path, Hash
```

No output = identical (applications installed or updated in between would show up here).

## 7. Send back

The folders `preview-*`, `apply-*` and `restore` (zip them), plus anything that looked wrong in the Start
menu (a screenshot of All apps helps). The specialist then adjusts `start-menu-rules.json`; the engine
should not need changes for new applications.
