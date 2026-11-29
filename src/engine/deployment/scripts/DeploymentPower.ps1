#Requires -Version 5.1
<#
.SYNOPSIS
    Windows Deployment Builder - temporary deployment settings (schema 12): no automatic sleep while
    the deployment runs, and the deployment-only automatic sign-in switched off at its end.

.DESCRIPTION
    Dot-sourced by Initialize-Deployment.ps1, Complete-Deployment.ps1 (and through them the monitor
    and the recovery tool) and Resume-Deployment.ps1: defines functions only. Run by itself with
    -WdpMode Guard it is the crash-safe guard (\WindowsDeploymentBuilder\PowerGuard, SYSTEM, at
    startup and hourly).

    What the manifest asks for (temporaryOverrides; older manifests have none, which means both off):
      preventSleep  The active power plan is recorded (GUID, name, and for the record the AC/DC
                    sleep, hibernate and display timeouts), copied (powercfg /duplicatescheme) to
                    "WDB Deployment (temporary)" with sleep and hibernate after idle set to Never
                    (AC and DC) in that copy only, and the copy is made active. The original plan,
                    the firmware, thermal and critical-battery settings are never changed (the copy
                    inherits the original's critical battery action). The display timeout is left as
                    it is. Everything is written to <dataRoot>\Deployment\power.json BEFORE the plan
                    is switched.
                    At the end the original plan is made active again and checked, and the copy is
                    deleted. If the original plan no longer exists, Balanced
                    (381b4222-f694-41f0-9685-ff5bb260df2e) is made active and the record says that
                    exact restoration was unavailable. A plan the user chose by hand during the
                    deployment is kept (never fought); only the temporary copy is removed.
      autoLogon     The answer file signs in automatically while the deployment runs (Windows
                    Setup's counted AutoLogon). At the end AutoAdminLogon is set to 0 and
                    AutoLogonCount and DefaultPassword are removed (DefaultUserName stays), recorded
                    in <dataRoot>\Deployment\autologon.json. Never done for packages that do not ask
                    for it (persistent, firstLogonOnly, none keep their behaviour).

    Every terminal path undoes them (Restore-WddTemporaryOverrides; idempotent, safe to call many
    times): the end of the deployment (success, follow-up, failures, deadline), the minimal-report
    fallback, the monitor's terminal exits (finished, integrity failure, damaged state, no state).
    A recovery that reopens the deployment turns the power mode on again; the monitor's end undoes it.

    Crash and power-loss safety does not rely on "finally": while anything is in effect the guard
    task runs at every startup and hourly. It classifies the deployment from the orchestrator's own
    state (Running, AwaitingRestart, ResumePending, Terminal, Orphaned) and undoes the settings only
    when the deployment is terminal or orphaned (no state; the monitor task gone and no monitor run
    for 6 hours; 12 hours past the deadline; or older than the deadline plus 48 hours), never during
    a restart or resume the deployment is waiting for. Then it removes itself.

    Every powercfg call goes through Invoke-WdpPowerCfg and every Winlogon registry access through
    Invoke-WdpWinlogon, so the tests replace exactly those; with WDB_NO_SYSTEM_CHANGES set in the
    environment both refuse to touch the real computer.
#>
[CmdletBinding()]
param(
    [string] $WdpMode = ''
)

$script:WdpMain = $MyInvocation.InvocationName -ne '.'
$script:WdpArgs = @{ Mode = $WdpMode }
Set-StrictMode -Version 2.0

$script:WdpVersion = '1.0.0'
$script:WdpTempName = 'WDB Deployment (temporary)'
$script:WdpTempDescription = 'Created by Windows Deployment Builder while the deployment runs: no automatic sleep or hibernation. Removed when the deployment finishes; the original plan is made active again.'
$script:WdpBalanced = '381b4222-f694-41f0-9685-ff5bb260df2e'
$script:WdpGuardTask = @{ path = '\WindowsDeploymentBuilder\'; name = 'PowerGuard' }
$script:WdpWinlogonKey = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
# Guard limits: hours without a monitor run (task gone), hours past the deadline, hours added to the deadline as the absolute bound.
$script:WdpGuardLimits = @{ monitorStaleHours = 6; deadlineMarginHours = 12; maxAgeExtraHours = 48; maxRestoreAttempts = 5 }
$script:WdpGuidPattern = '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'

# ------------------------------------------------------------------------------------------------
# Adapters (the ONLY places that touch the computer; replaced by the tests)
# ------------------------------------------------------------------------------------------------

<# Runs powercfg.exe with these arguments: @{ ExitCode; Output (lines) }. #>
function Invoke-WdpPowerCfg {
    param([string[]] $Arguments)
    if ($env:WDB_NO_SYSTEM_CHANGES) { throw "powercfg $($Arguments -join ' ') refused: WDB_NO_SYSTEM_CHANGES is set (test run)." }
    $exe = Join-Path $env:SystemRoot 'System32\powercfg.exe'
    # Windows PowerShell 5.1 turns a native stderr line into a terminating error under 'Stop'.
    $ErrorActionPreference = 'Continue'
    $out = @(& $exe @Arguments 2>&1 | ForEach-Object { [string] $_ })
    return @{ ExitCode = [int] $LASTEXITCODE; Output = $out }
}

<#
    The Winlogon values of the automatic sign-in. Get returns @{ AutoAdminLogon; AutoLogonCount;
    DefaultUserName; PasswordStored } (the password itself is never read); Set writes a string
    value; Remove deletes a value if it exists.
#>
function Invoke-WdpWinlogon {
    param([ValidateSet('Get', 'Set', 'Remove')] [string] $Operation, [string] $Name = '', [string] $Value = '')
    if ($env:WDB_NO_SYSTEM_CHANGES) { throw "Winlogon $Operation $Name refused: WDB_NO_SYSTEM_CHANGES is set (test run)." }
    $key = $script:WdpWinlogonKey
    switch ($Operation) {
        'Get' {
            $item = Get-Item -LiteralPath $key -ErrorAction Stop
            $names = @($item.GetValueNames())
            $count = $item.GetValue('AutoLogonCount', $null)
            return @{ AutoAdminLogon = [string] $item.GetValue('AutoAdminLogon', ''); AutoLogonCount = $(if ($null -ne $count) { [int] $count } else { $null })
                      DefaultUserName = [string] $item.GetValue('DefaultUserName', ''); PasswordStored = ($names -contains 'DefaultPassword') }
        }
        'Set' { Set-ItemProperty -LiteralPath $key -Name $Name -Value $Value -Type String -ErrorAction Stop }
        'Remove' {
            $item = Get-Item -LiteralPath $key -ErrorAction Stop
            if (@($item.GetValueNames()) -contains $Name) { Remove-ItemProperty -LiteralPath $key -Name $Name -ErrorAction Stop }
        }
    }
}

<# The guard task (SYSTEM): at every startup (after 10 minutes) and hourly, while a temporary setting is in effect. #>
function Register-WdpGuardTask {
    param([hashtable] $Paths, [hashtable] $Manifest)
    if ($env:WDB_NO_SYSTEM_CHANGES) { throw 'Registering the power guard task refused: WDB_NO_SYSTEM_CHANGES is set (test run).' }
    $script = Join-Path $Paths.Package 'scripts\common\DeploymentPower.ps1'
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $action = New-ScheduledTaskAction -Execute $ps -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$script`" -WdpMode Guard"
    $atStartup = New-ScheduledTaskTrigger -AtStartup
    $atStartup.Delay = 'PT10M'
    $days = [Math]::Ceiling((Get-WdpDeadlineHours $Manifest) / 24) + 7
    $every = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(60) -RepetitionInterval (New-TimeSpan -Hours 1) -RepetitionDuration (New-TimeSpan -Days $days)
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 15)
    Register-ScheduledTask -TaskName $script:WdpGuardTask.name -TaskPath $script:WdpGuardTask.path -Action $action -Trigger @($atStartup, $every) -Principal $principal -Settings $settings -Force `
        -Description 'Windows Deployment Builder: restores the original power plan and switches off the deployment-only automatic sign-in if the deployment ends without doing it (crash, power loss, abandoned deployment). Removes itself.' | Out-Null
}

<# True when the process that holds the power mode (a recovery tool run) still runs. #>
function Test-WdpProcessAlive {
    param([int] $ProcessId)
    return [bool] (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue)
}

# ------------------------------------------------------------------------------------------------
# Records
# ------------------------------------------------------------------------------------------------

function Get-WdpRecordPath {
    param([hashtable] $Paths, [string] $Kind)
    if ($Paths.ContainsKey($Kind)) { return $Paths[$Kind] }
    return (Join-Path $Paths.Deployment $(if ($Kind -eq 'Power') { 'power.json' } else { 'autologon.json' }))
}

function Save-WdpRecord {
    param([hashtable] $Paths, [string] $Kind, $Record)
    $Record.updatedUtc = (Get-WddNow).ToString('o')
    Write-WddJson (Get-WdpRecordPath $Paths $Kind) $Record -Backup
}

function Add-WdpHistory {
    param($Record, [string] $Event)
    $Record.history = @(@(@($Record['history']) | Where-Object { $_ }) + @([ordered]@{ utc = (Get-WddNow).ToString('o'); event = $Event }) | Select-Object -Last 40)
}

function Get-WdpDeadlineHours {
    param([hashtable] $Manifest)
    $o = $(if ($Manifest -and $Manifest['failureHandling'] -is [hashtable]) { $Manifest.failureHandling['orchestrator'] } else { $null })
    if ($o -is [hashtable] -and $o['deadlineHours']) { return [double] $o['deadlineHours'] }
    return 72
}

<# What this package asks for (temporaryOverrides). An older manifest asks for nothing. #>
function Get-WddOverrideRequest {
    param([hashtable] $Manifest)
    $t = $(if ($Manifest -and $Manifest.ContainsKey('temporaryOverrides')) { $Manifest['temporaryOverrides'] } else { $null })
    $auto = $(if ($t -is [hashtable] -and $t['autoLogon'] -is [hashtable]) { $t['autoLogon'] } else { $null })
    return @{ PreventSleep = [bool] ($t -is [hashtable] -and $t['preventSleep']); AutoLogon = $auto }
}

<#
    True while a temporary setting is (or may still be) in effect: the power mode is on (or was being
    switched on), its restoration failed and may be retried, or the automatic sign-in is not
    switched off yet.
#>
function Test-WddOverridesPending {
    param([hashtable] $Paths)
    $p = Read-WddOverrideRecord $Paths 'Power'
    $a = Read-WddOverrideRecord $Paths 'AutoLogon'
    $max = $script:WdpGuardLimits.maxRestoreAttempts
    if ($p -and ([string] $p['status'] -in 'Active', 'Activating' -or ([string] $p['status'] -eq 'RestoreFailed' -and [int] $p['restoreAttempts'] -lt $max))) { return $true }
    if ($a -and ([string] $a['status'] -eq 'Active' -or ([string] $a['status'] -eq 'Failed' -and [int] $a['attempts'] -lt $max))) { return $true }
    return $false
}

# ------------------------------------------------------------------------------------------------
# powercfg (read)
# ------------------------------------------------------------------------------------------------

function Invoke-WdpPowerCfgChecked {
    param([string[]] $Arguments)
    $r = Invoke-WdpPowerCfg $Arguments
    if ($r.ExitCode -ne 0) { throw "powercfg $($Arguments -join ' ') failed (exit code $($r.ExitCode)): $((@($r.Output) | Where-Object { $_ }) -join ' ')".Trim() }
    return $r
}

<# The active plan: @{ guid; name } (the label text is localized; the GUID and the name in brackets are not). #>
function Get-WdpActiveScheme {
    $r = Invoke-WdpPowerCfgChecked @('/getactivescheme')
    $text = (@($r.Output) -join ' ')
    if ($text -notmatch "($($script:WdpGuidPattern))\s*(?:\((.*)\))?") { throw "powercfg /getactivescheme returned no plan: $text" }
    $name = $(if ($Matches.Count -gt 2 -and $Matches[2]) { $Matches[2].Trim() } else { '' })
    return @{ guid = $Matches[1].ToLowerInvariant(); name = $name }
}

<# Every power plan's GUID (lower case). #>
function Get-WdpSchemes {
    $r = Invoke-WdpPowerCfgChecked @('/list')
    return @(@($r.Output) | ForEach-Object { if ($_ -match "($($script:WdpGuidPattern))") { $Matches[1].ToLowerInvariant() } })
}

<# One setting's AC and DC value in seconds (the last two hexadecimal values of powercfg /query), or $null. #>
function Get-WdpSettingValue {
    param([string] $Scheme, [string] $SubGroup, [string] $Setting)
    try {
        $r = Invoke-WdpPowerCfgChecked @('/query', $Scheme, $SubGroup, $Setting)
        $hex = @([regex]::Matches((@($r.Output) -join "`n"), '0x([0-9a-fA-F]{8})') | ForEach-Object { $_.Groups[1].Value })
        if ($hex.Count -lt 2) { return $null }
        return [ordered]@{ ac = [Convert]::ToInt64($hex[$hex.Count - 2], 16); dc = [Convert]::ToInt64($hex[$hex.Count - 1], 16) }
    } catch { return $null }
}

function Get-WdpCapturedValues {
    param([string] $Scheme)
    [ordered]@{
        sleepIdle     = Get-WdpSettingValue $Scheme 'SUB_SLEEP' 'STANDBYIDLE'
        hibernateIdle = Get-WdpSettingValue $Scheme 'SUB_SLEEP' 'HIBERNATEIDLE'
        displayIdle   = Get-WdpSettingValue $Scheme 'SUB_VIDEO' 'VIDEOIDLE'
    }
}

# ------------------------------------------------------------------------------------------------
# Power mode
# ------------------------------------------------------------------------------------------------

<#
    Turns the deployment power mode on (idempotent). Returns the record. A plan the user selected
    while it is on is recorded and left alone. Never throws.
#>
function Enable-WdpPreventSleep {
    param([hashtable] $Paths, [string] $Reason, [switch] $HoldForProcess)
    $rec = Read-WddOverrideRecord $Paths 'Power'
    $prev = $(if ($rec) { [string] $rec['status'] } else { '' })
    if ($prev -eq 'Active') {
        # Already on: check it is still the active plan; a different plan is the user's choice.
        try {
            $active = Get-WdpActiveScheme
            $temp = [string] $rec['temporaryScheme']['guid']
            if ($active.guid -ne $temp -and -not ($rec['userChangedScheme'] -is [hashtable] -and [string] $rec['userChangedScheme']['guid'] -eq $active.guid)) {
                $rec.userChangedScheme = [ordered]@{ guid = $active.guid; name = $active.name; seenUtc = (Get-WddNow).ToString('o') }
                Add-WdpHistory $rec "The power plan $($active.name) ($($active.guid)) was selected during the deployment; it is left as it is."
                Save-WdpRecord $Paths 'Power' $rec
                Add-WddActivity $Paths "The power plan was changed to $($active.name) during the deployment. The deployment does not change it back; automatic sleep may apply again." 'warning'
            }
        } catch { Write-WddLog "Power mode: could not check the active plan: $($_.Exception.Message)" 'WARN' }
        return $rec
    }
    $now = (Get-WddNow).ToString('o')
    $new = [ordered]@{
        format = 'windows-deployment-builder/deployment-power'; version = 1; engine = $script:WdpVersion
        status = 'Activating'; requestedUtc = $now; requestedBy = $Reason
        originalScheme = $null; temporaryScheme = $null; captured = $null
        temporaryValues = [ordered]@{ sleepIdle = [ordered]@{ ac = 0; dc = 0 }; hibernateIdle = [ordered]@{ ac = 0; dc = 0 } }
        activatedUtc = $null; restoredUtc = $null; restoreAttempts = 0; restoreReason = ''; verification = $null
        userChangedScheme = $null; tempSchemeRemoved = $null; message = ''; technicianAction = ''; holder = $null
        history = @(if ($rec) { @($rec['history']) | Where-Object { $_ } })
    }
    try {
        $active = Get-WdpActiveScheme
        $schemes = @(Get-WdpSchemes)
        $orig = $active
        $known = $(if ($rec -and $rec['originalScheme'] -is [hashtable]) { $rec['originalScheme'] } else { $null })
        $oldTemp = $(if ($rec -and $rec['temporaryScheme'] -is [hashtable]) { [string] $rec['temporaryScheme']['guid'] } else { '' })
        # An interrupted earlier run (Activating, RestoreFailed): its original stays the original.
        if ($known -and $prev -in 'Activating', 'RestoreFailed') { $orig = @{ guid = [string] $known['guid']; name = [string] $known['name'] } }
        elseif ($active.name -eq $script:WdpTempName -or ($oldTemp -and $active.guid -eq $oldTemp)) {
            # A temporary plan without its record: the original is unknown, Balanced is restored.
            $orig = @{ guid = $script:WdpBalanced; name = 'Balanced' }
            $new.message = "The active plan was a leftover temporary deployment plan ($($active.guid)); the original is unknown, so Balanced is restored at the end."
        }
        $new.originalScheme = [ordered]@{ guid = [string] $orig.guid; name = [string] $orig.name }
        $new.captured = Get-WdpCapturedValues ([string] $orig.guid)
        # Leftovers of an interrupted run are removed first (never the active plan).
        foreach ($g in @($oldTemp) | Where-Object { $_ -and $_ -ne $active.guid -and $schemes -contains $_ }) { [void] (Invoke-WdpPowerCfg @('/delete', $g)) }
        $tempGuid = [guid]::NewGuid().ToString().ToLowerInvariant()
        $new.temporaryScheme = [ordered]@{ guid = $tempGuid; name = $script:WdpTempName }
        if ($HoldForProcess) { $new.holder = [ordered]@{ pid = $PID; bootUtc = $(try { (Get-WddBootTime).ToString('o') } catch { '' }); reason = $Reason } }
        Add-WdpHistory $new "Turning on ($Reason): original plan $($orig.name) ($($orig.guid))."
        # Durable before anything changes: a crash from here on is undone by the guard.
        Save-WdpRecord $Paths 'Power' $new
        [void] (Invoke-WdpPowerCfgChecked @('/duplicatescheme', [string] $orig.guid, $tempGuid))
        [void] (Invoke-WdpPowerCfgChecked @('/changename', $tempGuid, $script:WdpTempName, $script:WdpTempDescription))
        foreach ($setting in 'STANDBYIDLE', 'HIBERNATEIDLE') {
            [void] (Invoke-WdpPowerCfgChecked @('/setacvalueindex', $tempGuid, 'SUB_SLEEP', $setting, '0'))
            [void] (Invoke-WdpPowerCfgChecked @('/setdcvalueindex', $tempGuid, 'SUB_SLEEP', $setting, '0'))
        }
        [void] (Invoke-WdpPowerCfgChecked @('/setactive', $tempGuid))
        $check = Get-WdpActiveScheme
        $new.verification = [ordered]@{ checkedUtc = (Get-WddNow).ToString('o'); activeScheme = $check.guid; expected = $tempGuid; ok = ($check.guid -eq $tempGuid) }
        if ($check.guid -ne $tempGuid) { throw "the temporary plan is not active after switching (active: $($check.name) $($check.guid))" }
        # A temporary plan of an interrupted earlier run that was still active is no longer needed.
        if ($oldTemp -and $oldTemp -ne $tempGuid -and $schemes -contains $oldTemp) { try { [void] (Invoke-WdpPowerCfg @('/delete', $oldTemp)); Add-WdpHistory $new "Removed the temporary plan of an interrupted run ($oldTemp)." } catch { } }
        $new.status = 'Active'; $new.activatedUtc = (Get-WddNow).ToString('o')
        Add-WdpHistory $new 'On: automatic sleep and hibernation are off while the deployment runs.'
        Save-WdpRecord $Paths 'Power' $new
        Add-WddActivity $Paths "Deployment power mode on: automatic sleep is temporarily disabled (a copy of the power plan $($orig.name) without sleep or hibernation). The original plan is restored at the end."
        return $new
    } catch {
        $err = $_.Exception.Message
        Write-WddLog "Power mode could not be turned on: $err" 'WARN'
        # Undo what was done: the original stays (or becomes again) the active plan.
        $undo = ''
        if ($new.temporaryScheme -is [System.Collections.IDictionary]) {
            try {
                $now2 = Get-WdpActiveScheme
                if ($now2.guid -eq [string] $new.temporaryScheme['guid'] -and $new.originalScheme) { [void] (Invoke-WdpPowerCfgChecked @('/setactive', [string] $new.originalScheme['guid'])) }
                if (@(Get-WdpSchemes) -contains [string] $new.temporaryScheme['guid']) { [void] (Invoke-WdpPowerCfg @('/delete', [string] $new.temporaryScheme['guid'])) }
            } catch { $undo = " Undoing it failed too: $($_.Exception.Message)" }
        }
        $new.status = $(if ($undo) { 'RestoreFailed' } else { 'EnableFailed' })
        $new.message = "$err.$undo"
        if ($undo) { $new.technicianAction = "Open Control Panel > Power Options, choose the plan $(if ($new.originalScheme) { $new.originalScheme['name'] }) and delete '$($script:WdpTempName)'." }
        Add-WdpHistory $new "Could not be turned on: $err$undo"
        try { Save-WdpRecord $Paths 'Power' $new } catch { Write-WddLog "Power mode record: $($_.Exception.Message)" 'WARN' }
        Add-WddActivity $Paths "Deployment power mode could not be turned on ($err). The deployment continues; Windows may sleep after its usual idle time." 'warning'
        return $new
    }
}

<#
    Makes the original plan active again, checks it, deletes the temporary plan. Idempotent: a
    record that is already restored is returned unchanged. Never throws.
#>
function Restore-WdpPreventSleep {
    param([hashtable] $Paths, [string] $Reason)
    $rec = Read-WddOverrideRecord $Paths 'Power'
    if (-not $rec -or [string] $rec['status'] -notin 'Active', 'Activating', 'RestoreFailed') { return $rec }
    $rec.restoreAttempts = [int] $rec['restoreAttempts'] + 1
    $rec.restoreReason = $Reason
    $rec.holder = $null
    $orig = $(if ($rec['originalScheme'] -is [hashtable]) { $rec['originalScheme'] } else { @{ guid = $script:WdpBalanced; name = 'Balanced' } })
    $origGuid = ([string] $orig['guid']).ToLowerInvariant()
    $temp = $(if ($rec['temporaryScheme'] -is [hashtable]) { ([string] $rec['temporaryScheme']['guid']).ToLowerInvariant() } else { '' })
    try {
        $schemes = @(Get-WdpSchemes)
        $active = Get-WdpActiveScheme
        $exact = $schemes -contains $origGuid
        $target = $(if ($exact) { $origGuid } elseif ($schemes -contains $script:WdpBalanced) { $script:WdpBalanced } else { '' })
        $userChoice = $active.guid -ne $temp -and $active.guid -ne $origGuid -and $active.guid -ne $target -and $active.name -ne $script:WdpTempName
        if ($userChoice) {
            # Chosen by a person during the deployment: kept, never fought.
            $rec.userChangedScheme = [ordered]@{ guid = $active.guid; name = $active.name; seenUtc = (Get-WddNow).ToString('o') }
            $rec.verification = [ordered]@{ checkedUtc = (Get-WddNow).ToString('o'); activeScheme = $active.guid; expected = $active.guid; ok = $true }
            $rec.status = 'Restored'
            $rec.message = "The power plan $($active.name) was selected during the deployment and was kept; the original plan $($orig['name']) was not made active again."
        } elseif (-not $target) {
            throw "neither the original plan $($orig['name']) ($origGuid) nor Balanced exists any more"
        } else {
            if ($active.guid -ne $target) { [void] (Invoke-WdpPowerCfgChecked @('/setactive', $target)) }
            $check = Get-WdpActiveScheme
            $rec.verification = [ordered]@{ checkedUtc = (Get-WddNow).ToString('o'); activeScheme = $check.guid; expected = $target; ok = ($check.guid -eq $target) }
            if ($check.guid -ne $target) { throw "after switching back, the active plan is $($check.name) ($($check.guid)), not $target" }
            $rec.status = $(if ($exact) { 'Restored' } else { 'Fallback' })
            $rec.message = $(if ($exact) { "The original power plan $($orig['name']) is active again (verified)." } else { "The original power plan $($orig['name']) ($origGuid) no longer exists; Balanced was made active instead (exact restoration unavailable)." })
            if (-not $exact) { $rec.technicianAction = 'Check Control Panel > Power Options and choose the power plan the customer should use.' }
        }
        # The temporary plan is removed (never while it is the active one).
        $rec.tempSchemeRemoved = $true
        if ($temp -and $schemes -contains $temp) {
            $d = Invoke-WdpPowerCfg @('/delete', $temp)
            if ($d.ExitCode -ne 0) {
                $rec.tempSchemeRemoved = $false
                $rec.message = "$($rec.message) The temporary plan could not be deleted (exit code $($d.ExitCode))."
                $rec.technicianAction = "Delete the leftover power plan '$($script:WdpTempName)' (powercfg /delete $temp)."
            }
        }
        $rec.restoredUtc = (Get-WddNow).ToString('o')
        if ($rec.status -eq 'Restored' -and -not $rec['technicianAction']) { $rec.technicianAction = '' }
        Add-WdpHistory $rec "Restored ($Reason): $($rec.message)"
        Save-WdpRecord $Paths 'Power' $rec
        Add-WddActivity $Paths "Deployment power mode off: $($rec.message)" $(if ($rec.status -eq 'Restored') { 'info' } else { 'warning' })
    } catch {
        $err = $_.Exception.Message
        $rec.status = 'RestoreFailed'
        $rec.message = "The original power plan could not be restored: $err"
        $rec.technicianAction = "Open Control Panel > Power Options, choose the plan $($orig['name']) and delete '$($script:WdpTempName)'$(if ($temp) { " (powercfg /setactive $origGuid, then powercfg /delete $temp)" })."
        Add-WdpHistory $rec "Restore failed ($Reason, attempt $($rec.restoreAttempts)): $err"
        try { Save-WdpRecord $Paths 'Power' $rec } catch { Write-WddLog "Power mode record: $($_.Exception.Message)" 'WARN' }
        Write-WddLog $rec.message 'ERROR'
        Add-WddActivity $Paths "$($rec.message) Technician: $($rec.technicianAction)" 'error'
    }
    return $rec
}

# ------------------------------------------------------------------------------------------------
# Deployment-only automatic sign-in
# ------------------------------------------------------------------------------------------------

<# Records that the deployment-only automatic sign-in is in effect (the answer file set it up). Never re-arms one that was switched off. #>
function Enable-WdpAutoLogonRecord {
    param([hashtable] $Paths, [hashtable] $Request, [string] $Reason)
    $rec = Read-WddOverrideRecord $Paths 'AutoLogon'
    if ($rec) { return $rec }
    $rec = [ordered]@{ format = 'windows-deployment-builder/deployment-autologon'; version = 1; status = 'Active'
                       activatedUtc = (Get-WddNow).ToString('o'); requestedBy = $Reason; disabledUtc = $null; reason = ''; attempts = 0
                       before = $null; after = $null; message = 'Automatic sign-in is on while the deployment runs; it is switched off at the end.'; technicianAction = ''; history = @() }
    Add-WdpHistory $rec "Recorded ($Reason)."
    Save-WdpRecord $Paths 'AutoLogon' $rec
    return $rec
}

<#
    Switches the deployment-only automatic sign-in off: AutoAdminLogon 0, AutoLogonCount and
    DefaultPassword removed, DefaultUserName kept. Only when this package recorded it (autologon.json).
    Idempotent; never throws.
#>
function Disable-WdpDeploymentAutoLogon {
    param([hashtable] $Paths, [string] $Reason)
    $rec = Read-WddOverrideRecord $Paths 'AutoLogon'
    if (-not $rec -or [string] $rec['status'] -notin 'Active', 'Failed') { return $rec }
    $rec.attempts = [int] $rec['attempts'] + 1
    $rec.reason = $Reason
    try {
        $before = Invoke-WdpWinlogon 'Get'
        $rec.before = [ordered]@{ autoAdminLogon = [string] $before.AutoAdminLogon; autoLogonCount = $before.AutoLogonCount; passwordStored = [bool] $before.PasswordStored; userName = [string] $before.DefaultUserName }
        Invoke-WdpWinlogon 'Set' 'AutoAdminLogon' '0'
        Invoke-WdpWinlogon 'Remove' 'AutoLogonCount'
        Invoke-WdpWinlogon 'Remove' 'DefaultPassword'
        $after = Invoke-WdpWinlogon 'Get'
        $rec.after = [ordered]@{ autoAdminLogon = [string] $after.AutoAdminLogon; autoLogonCount = $after.AutoLogonCount; passwordStored = [bool] $after.PasswordStored; userName = [string] $after.DefaultUserName }
        if ([string] $after.AutoAdminLogon -ne '0' -or $null -ne $after.AutoLogonCount -or $after.PasswordStored) { throw "after the change Winlogon still reports AutoAdminLogon=$($after.AutoAdminLogon), AutoLogonCount=$($after.AutoLogonCount), password stored=$($after.PasswordStored)" }
        $rec.status = 'Disabled'; $rec.disabledUtc = (Get-WddNow).ToString('o'); $rec.technicianAction = ''
        $rec.message = "Automatic sign-in was switched off at the end of the deployment ($Reason); the stored sign-in password was removed."
        Add-WdpHistory $rec "Switched off ($Reason)."
        Save-WdpRecord $Paths 'AutoLogon' $rec
        Add-WddActivity $Paths 'Automatic sign-in switched off: it was only for the deployment.'
    } catch {
        $err = $_.Exception.Message
        $rec.status = 'Failed'
        $rec.message = "Automatic sign-in could not be switched off: $err"
        $rec.technicianAction = 'Switch automatic sign-in off by hand: netplwiz, tick "Users must enter a user name and password", or set AutoAdminLogon to 0 and delete DefaultPassword under HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon.'
        Add-WdpHistory $rec "Switch-off failed ($Reason, attempt $($rec.attempts)): $err"
        try { Save-WdpRecord $Paths 'AutoLogon' $rec } catch { Write-WddLog "Automatic sign-in record: $($_.Exception.Message)" 'WARN' }
        Write-WddLog $rec.message 'ERROR'
        Add-WddActivity $Paths "$($rec.message) Technician: $($rec.technicianAction)" 'error'
    }
    return $rec
}

# ------------------------------------------------------------------------------------------------
# Entry points
# ------------------------------------------------------------------------------------------------

<#
    Turns on what the manifest asks for and registers the guard while anything is in effect.
    -HoldForProcess: the power mode belongs to this process (a recovery tool run after the
    deployment finished); the guard keeps it while the process runs. Never throws.
#>
function Enable-WddTemporaryOverrides {
    param([hashtable] $Manifest, [hashtable] $Paths, [string] $Reason, [switch] $HoldForProcess)
    $req = Get-WddOverrideRequest $Manifest
    if (-not $req.PreventSleep -and -not $req.AutoLogon) { return $null }
    $out = @{ Power = $null; AutoLogon = $null; Guard = '' }
    if ($req.PreventSleep) { try { $out.Power = Enable-WdpPreventSleep $Paths $Reason -HoldForProcess:$HoldForProcess } catch { Write-WddLog "Power mode: $($_.Exception.Message)" 'WARN' } }
    # A recovery tool run after the end never records an automatic sign-in (there is none to switch off then).
    if ($req.AutoLogon -and -not $HoldForProcess) { try { $out.AutoLogon = Enable-WdpAutoLogonRecord $Paths $req.AutoLogon $Reason } catch { Write-WddLog "Automatic sign-in record: $($_.Exception.Message)" 'WARN' } }
    if (Test-WddOverridesPending $Paths) {
        try { Register-WdpGuardTask $Paths $Manifest; $out.Guard = 'Registered' }
        catch { $out.Guard = "Failed: $($_.Exception.Message)"; Write-WddLog "The power guard task could not be registered (the deployment's own end still restores the settings): $($_.Exception.Message)" 'WARN' }
    }
    return $out
}

<#
    Undoes the temporary settings (terminal paths; idempotent). -OnlyIfTerminal: only when the
    deployment state says it has ended (or there is none); otherwise only this process's hold on
    the power mode is released. The guard task is removed once nothing is left to undo.
#>
function Restore-WddTemporaryOverrides {
    param([hashtable] $Paths, [string] $Reason, [switch] $OnlyIfTerminal)
    if (-not (Read-WddOverrideRecord $Paths 'Power') -and -not (Read-WddOverrideRecord $Paths 'AutoLogon')) { return $null }
    if ($OnlyIfTerminal) {
        $read = Read-WddDeploymentState $Paths
        $st = $(if ($read.State) { [string] $read.State['status'] } else { '' })
        if ($read.Source -ne 'missing' -and $st -notin 'Completed', 'IntegrityFailed', 'StagingFailed') {
            $p = Read-WddOverrideRecord $Paths 'Power'
            if ($p -and $p['holder']) { $p.holder = $null; try { Save-WdpRecord $Paths 'Power' $p } catch { } }
            return $null
        }
    }
    $out = @{ Power = $null; AutoLogon = $null }
    try { $out.Power = Restore-WdpPreventSleep $Paths $Reason } catch { Write-WddLog "Power mode restore: $($_.Exception.Message)" 'WARN' }
    try { $out.AutoLogon = Disable-WdpDeploymentAutoLogon $Paths $Reason } catch { Write-WddLog "Automatic sign-in: $($_.Exception.Message)" 'WARN' }
    if (-not (Test-WddOverridesPending $Paths)) { try { Unregister-WddTask $script:WdpGuardTask.path $script:WdpGuardTask.name } catch { Write-WddLog "Could not remove the power guard task: $($_.Exception.Message)" 'WARN' } }
    return $out
}

# ------------------------------------------------------------------------------------------------
# Guard
# ------------------------------------------------------------------------------------------------

<#
    Where the deployment stands, for the guard (from the orchestrator's own state):
      Running          stages run, or a recovery tool run holds the power mode
      AwaitingRestart  the deployment announced or started a restart (it continues after it)
      ResumePending    recovering after a restart or a recovery, or the monitor task is missing
                       for less than monitorStaleHours (a resume may register it again)
      Terminal         finished, integrity failure, staging failure, damaged state
      Orphaned         no state; the monitor task gone and no monitor run for monitorStaleHours;
                       deadlineMarginHours past the deadline; older than the deadline plus maxAgeExtraHours
    Returns @{ Verdict; Reason }.
#>
function Get-WdpGuardVerdict {
    param([hashtable] $Manifest, [hashtable] $Paths)
    $now = Get-WddNow
    $lim = $script:WdpGuardLimits
    $p = Read-WddOverrideRecord $Paths 'Power'
    $a = Read-WddOverrideRecord $Paths 'AutoLogon'
    $v = { param([string] $Verdict, [string] $Reason) @{ Verdict = $Verdict; Reason = $Reason } }
    if ($p -and $p['holder'] -is [hashtable] -and [string] $p['status'] -in 'Active', 'Activating') {
        $sameBoot = $false
        try { $hb = ConvertTo-WddDate $p['holder']['bootUtc']; $sameBoot = $hb -and [Math]::Abs(($hb - (Get-WddBootTime)).TotalSeconds) -le 2 } catch { }
        if ($sameBoot -and (Test-WdpProcessAlive ([int] $p['holder']['pid']))) { return & $v 'Running' "the recovery tool that turned the power mode on is still running (process $($p['holder']['pid']))" }
    }
    $read = Read-WddDeploymentState $Paths
    if ($read.Source -eq 'corrupt') { return & $v 'Terminal' "the deployment state is damaged ($($read.Problem)); the monitor has stopped" }
    $state = $read.State
    if (-not $state) { return & $v 'Orphaned' 'there is no deployment state' }
    $status = [string] $state['status']
    if ($status -in 'Completed', 'IntegrityFailed', 'StagingFailed') { return & $v 'Terminal' "the deployment has ended ($status)" }
    # Age of the temporary settings, measured from the latest (re)start of this deployment: only records
    # still pending count, and a deployment reopened by the recovery tool or Resume-Deployment (which set
    # a new deadline) starts a new window, so a long-finished first run never makes a reopened one look orphaned.
    $deadlineH = Get-WdpDeadlineHours $Manifest
    $pending = @()
    if ($p -and [string] $p['status'] -in 'Active', 'Activating', 'RestoreFailed') { $pending += @($p['activatedUtc'], $p['requestedUtc']) }
    if ($a -and [string] $a['status'] -in 'Active', 'Failed') { $pending += @($a['activatedUtc']) }
    # A reopen sets deadline = now + the deployment's limit, so its window start is never in the future; a
    # deadline pushed further out by other means does not count (the absolute age bound still applies).
    $windowStart = $(if (ConvertTo-WddDate $state['deadlineUtc']) { (ConvertTo-WddDate $state['deadlineUtc']).AddHours(-$deadlineH) } else { $null })
    if ($windowStart -and $windowStart -gt $now.AddMinutes(5)) { $windowStart = $null }
    $since = @(@($pending + @($windowStart)) | ForEach-Object { if ($_ -is [datetime]) { $_ } else { ConvertTo-WddDate $_ } } | Where-Object { $_ } | Sort-Object -Descending | Select-Object -First 1)
    $maxAge = $deadlineH + $lim.maxAgeExtraHours
    if ($since.Count -and ($now - $since[0]).TotalHours -ge $maxAge) { return & $v 'Orphaned' "the temporary settings are older than $maxAge hours (the deployment's limit plus $($lim.maxAgeExtraHours) hours)" }
    $deadline = ConvertTo-WddDate $state['deadlineUtc']
    if ($deadline -and ($now - $deadline).TotalHours -ge $lim.deadlineMarginHours) { return & $v 'Orphaned' "the deployment deadline ($($state['deadlineUtc'])) passed more than $($lim.deadlineMarginHours) hours ago without the deployment finishing" }
    $rv = Get-WddRestartView $state
    if ($rv.status -in 'Announced', 'Restarting' -or (Test-WddRestartPending $Paths)) { return & $v 'AwaitingRestart' 'a restart is announced or in progress; the deployment continues after it' }
    if ($state['recoveringUntilUtc'] -and (ConvertTo-WddDate $state['recoveringUntilUtc']) -gt $now) { return & $v 'ResumePending' 'the deployment is checking unfinished work after a restart or a recovery' }
    $task = Get-WddTaskInfo '\WindowsDeploymentBuilder\' 'Deployment'
    if (-not $task.Exists) {
        $last = ConvertTo-WddDate $(if ($state['lastMonitorUtc']) { $state['lastMonitorUtc'] } else { $state['initializedUtc'] })
        if (-not $last -or ($now - $last).TotalHours -ge $lim.monitorStaleHours) { return & $v 'Orphaned' "the deployment monitor task is gone and the monitor has not run for $($lim.monitorStaleHours) hours" }
        return & $v 'ResumePending' 'the deployment monitor task is missing; a resume can register it again'
    }
    return & $v 'Running' "the deployment is $status"
}

<# One guard run: undoes the temporary settings when the deployment is terminal or orphaned, then removes the guard task. #>
function Invoke-WdpGuard {
    param([hashtable] $Manifest, [hashtable] $Paths)
    Initialize-WddLogging $Paths
    if (-not (Test-WddOverridesPending $Paths)) {
        try { Unregister-WddTask $script:WdpGuardTask.path $script:WdpGuardTask.name } catch { }
        Write-WddLog 'Power guard: nothing temporary is in effect; the guard task removed itself.'
        return @{ Verdict = 'Done'; Reason = 'nothing temporary is in effect'; Restored = $false }
    }
    $mutex = Enter-WddMutex 120
    if (-not $mutex) { Write-WddLog 'Power guard: another deployment process is running; checking again later.'; return @{ Verdict = 'Busy'; Reason = 'another deployment process is running'; Restored = $false } }
    try {
        $v = Get-WdpGuardVerdict $Manifest $Paths
        Write-WddLog "Power guard: $($v.Verdict) ($($v.Reason))."
        $restored = $false
        if ($v.Verdict -in 'Terminal', 'Orphaned') {
            Add-WddActivity $Paths "Temporary deployment settings are undone by the guard: $($v.Reason)." 'warning'
            [void] (Restore-WddTemporaryOverrides $Paths "guard: $($v.Verdict.ToLowerInvariant()), $($v.Reason)")
            $restored = $true
        } elseif ($v.Verdict -eq 'Running') {
            # Records a plan the user selected meanwhile (never switches it back).
            $p = Read-WddOverrideRecord $Paths 'Power'
            if ($p -and [string] $p['status'] -eq 'Active') { [void] (Enable-WdpPreventSleep $Paths 'guard check') }
        }
        if (-not (Test-WddOverridesPending $Paths)) { try { Unregister-WddTask $script:WdpGuardTask.path $script:WdpGuardTask.name } catch { } }
        return @{ Verdict = $v.Verdict; Reason = $v.Reason; Restored = $restored }
    } finally {
        Exit-WddMutex $mutex
    }
}

if ($script:WdpMain) {
    . (Join-Path $PSScriptRoot 'DeploymentCommon.ps1')
    if ($script:WdpArgs.Mode -ne 'Guard') { Write-Output 'DeploymentPower.ps1 defines functions; run it with -WdpMode Guard (the PowerGuard task does).'; exit 2 }
    $package = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
    try { $manifest = Read-WddManifest (Join-Path $package 'deployment-manifest.json') } catch { Write-Output "ERROR: $($_.Exception.Message)"; exit 2 }
    $r = Invoke-WdpGuard $manifest (Get-WddPaths $manifest.dataRoot)
    Write-Output "Power guard: $($r.Verdict). $($r.Reason)"
    exit 0
}
