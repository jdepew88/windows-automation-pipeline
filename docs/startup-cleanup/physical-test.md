# Startup Application Cleanup: test on the owner's test PC

Every automated result comes from a **simulated computer** (`tests/powershell/StartupFixture.ps1`). The
first real Apply / Restore must run on the test PC with the commands below (nothing here needs the
website). A read-only Preview was run once on the development computer to check the real adapters (52
entries, 2.3 s, nothing written).

The reports contain the user name, the SID, the profile path and the startup applications: keep them
private (send them directly; never commit them).

## 0. Prepare

1. Copy the two files from branch `feature/startup-engine`, keeping the layout (the script finds the rules
   in `..\rules`):

   ```
   C:\WDB-SC\scripts\Invoke-StartupCleanup.ps1      (src/engine/startup/scripts/)
   C:\WDB-SC\rules\startup-rules.json              (src/engine/startup/rules/)
   ```

2. Open **Windows PowerShell 5.1** (not PowerShell 7). `$env:WDB_NO_SYSTEM_CHANGES` must print nothing.
3. As the deployment user, note the SID: `whoami /user` (for example `S-1-5-21-...-1001`). Below,
   replace `<SID>` with it.
4. Optional configuration (until the website generates it), `C:\WDB-SC\startup-config.json`:

   ```json
   { "schemaVersion": 1, "enabled": true, "disableOrdinary": true, "exceptions": [],
     "catalog": [ { "id": "keepassxc", "displayName": "KeePassXC", "publisher": "KeePassXC Team",
                    "packageIdentifier": "KeePassXCTeam.KeePassXC", "detectNames": ["KeePassXC"], "conflictGroup": "" } ] }
   ```

5. **Byte-for-byte snapshot** (run in an **elevated** PowerShell; used again after Restore -All):

   ```powershell
   $sid = '<SID>'
   function Get-StartupSnapshot {
       $rows = @()
       $keys = @("HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run",
                 "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run32",
                 "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\StartupFolder",
                 "Registry::HKEY_USERS\$sid\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run",
                 "Registry::HKEY_USERS\$sid\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\StartupFolder")
       foreach ($k in $keys) { if (Test-Path $k) { $i = Get-Item $k; foreach ($n in $i.GetValueNames()) { $rows += [pscustomobject]@{ key = $k; name = $n; value = ([BitConverter]::ToString([byte[]] $i.GetValue($n))) } } } }
       $sad = "Registry::HKEY_USERS\${sid}_Classes\Local Settings\Software\Microsoft\Windows\CurrentVersion\AppModel\SystemAppData"
       if (Test-Path $sad) { foreach ($t in Get-ChildItem $sad | Get-ChildItem -ErrorAction SilentlyContinue) { $s = (Get-ItemProperty $t.PSPath -ErrorAction SilentlyContinue).State; if ($null -ne $s) { $rows += [pscustomobject]@{ key = $t.Name; name = 'State'; value = "$s" } } } }
       return $rows
   }
   Get-StartupSnapshot | Export-Csv C:\WDB-SC\snapshot-before.csv -NoTypeInformation
   ```

## 1. Preview (read-only; as the deployment user, no administrator rights needed)

```powershell
cd C:\WDB-SC
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Invoke-StartupCleanup.ps1 -ConfigPath C:\WDB-SC\startup-config.json -ReportPath C:\WDB-SC\preview ; $LASTEXITCODE
```

Expected: exit `0` (or `10` with warnings). Nothing changes. Read `C:\WDB-SC\preview\startup-cleanup.txt`:
"Would be disabled", "Already disabled", "Preserved" (each with its reason and rule), "Report only".
**Check every Preserved entry is genuinely necessary and every hardware helper you rely on (function keys,
touchpad gestures, pen, audio jack pop-ups) is Preserved.** `startup-before.txt` / `startup-after.txt`
show the projected states.

## 2. Apply (elevated PowerShell: "Run as administrator")

```powershell
cd C:\WDB-SC
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Invoke-StartupCleanup.ps1 -Apply -TargetUser <SID> -ConfigPath C:\WDB-SC\startup-config.json -ReportPath C:\WDB-SC\apply ; $LASTEXITCODE
```

Expected: exit `0`. The backup is in `C:\ProgramData\WindowsDeploymentBuilder\Startup\Backups\<id>`
(`backup.json`, `backup.json.sha256`, `files\` with copies of the affected Startup-folder shortcuts). Check:

- Task Manager > Startup apps and Settings > Apps > Startup show the disabled entries as **Disabled**;
  Windows Security, the antivirus, audio/touchpad helpers are still **Enabled**.
- The Startup folders still contain every `.lnk` (`shell:startup`, `shell:common startup`).
- `icacls C:\ProgramData\WindowsDeploymentBuilder\Startup\Backups` shows only SYSTEM and Administrators
  (inheritance off) when the folder was created by this run.

**Second Apply (idempotent):** the same command to `-ReportPath C:\WDB-SC\apply2`: `disabled 0`,
`Backup: none`, no new backup folder.

## 3. Sign out and in (or restart)

The disabled applications do not start; Windows Security, the antivirus and the hardware helpers do. Then
re-enable one application in Settings > Apps > Startup (for example Spotify) for step 5.

## 4. As SYSTEM, the way the deployment runs it

```powershell
schtasks /create /tn WDB-SC-Test /sc once /st 23:59 /ru SYSTEM /rl HIGHEST /f /tr "powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\WDB-SC\scripts\Invoke-StartupCleanup.ps1 -TargetUser <SID> -ReportPath C:\WDB-SC\system-preview"
schtasks /run /tn WDB-SC-Test ; Start-Sleep 20 ; schtasks /delete /tn WDB-SC-Test /f
Get-Content C:\WDB-SC\system-preview\startup-cleanup.txt -TotalCount 6
```

Expected: `User registry: HKU\<SID> (loaded by Windows)`, the same entries as the user preview.
Without `-TargetUser` the run must refuse (exit 20, `startup-cleanup.json` status `refused`).

**Hive not loaded** (needs a second local account that is signed out, `<SID2>`): run the same task with
`-TargetUser <SID2> -ReportPath C:\WDB-SC\system-offline`. Expected: `User registry: HKU\WDB_SUC_xxxxxxxx
(loaded by the cleanup)`, and afterwards `reg query HKU` lists **no** `WDB_SUC_` key.

## 5. Restore the last run, then everything

```powershell
cd C:\WDB-SC
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Invoke-StartupCleanup.ps1 -Restore -TargetUser <SID> -ReportPath C:\WDB-SC\restore ; $LASTEXITCODE
```

Expected: exit `10` if you re-enabled an application in step 3 (`Collision: ... left as it is`, your change
is kept), otherwise `0`. `startup-cleanup-restore.txt` lists each value `restored` (original bytes, or the
value deleted when it was absent before).

To test the undo stack: Apply again (step 2 command, `-ReportPath C:\WDB-SC\apply3`), then:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Invoke-StartupCleanup.ps1 -Restore -All -TargetUser <SID> -ReportPath C:\WDB-SC\restore-all ; $LASTEXITCODE
```

Expected: every open backup undone, newest first (`backups[]` in the JSON). Compare with the snapshot
(elevated, after defining `Get-StartupSnapshot` and `$sid` again):

```powershell
Compare-Object (Import-Csv C:\WDB-SC\snapshot-before.csv | ForEach-Object { "$($_.key)|$($_.name)|$($_.value)" }) (Get-StartupSnapshot | ForEach-Object { "$($_.key)|$($_.name)|$($_.value)" })
```

Expected: no output, except the application you re-enabled yourself in step 3 (a collision is never
overwritten). A second `-Restore -All` reports "Nothing to restore".

## 6. Send back

`C:\WDB-SC\preview`, `apply`, `apply2`, `system-preview`, `restore`, `restore-all` (the `.txt` and `.json`
files) and a note of anything that stopped working after step 3.
