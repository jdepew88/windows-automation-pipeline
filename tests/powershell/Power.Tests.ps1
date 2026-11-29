#Requires -Version 5.1
<#
    Scenario tests for the schema 12 temporary deployment settings (DeploymentPower.ps1): no
    automatic sleep while the deployment runs (a temporary copy of the power plan, the original
    restored at every end), and the deployment-only automatic sign-in switched off at the end.

    Runs the REAL generated package (see deployment-fixture.ts) against the simulated computer of
    ProvisioningSim.ps1. powercfg, the Winlogon registry values, the guard task and every other
    Windows boundary are simulated: this suite never changes the power settings, the registry or the
    scheduled tasks of the computer it runs on (see the last scenario).

    Run: powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests\powershell\Power.Tests.ps1 -Fixture <dir>
#>
param([Parameter(Mandatory = $true)] [string] $Fixture)

$ErrorActionPreference = 'Stop'
$pkgScripts = Join-Path $Fixture 'usb\WindowsDeployment\scripts'
. (Join-Path $pkgScripts 'common\DeploymentCommon.ps1')
. (Join-Path $pkgScripts 'bootstrap\Stage-Deployment.ps1')
. (Join-Path $pkgScripts 'bootstrap\Initialize-Deployment.ps1')
. (Join-Path $pkgScripts 'finalization\Complete-Deployment.ps1')
. (Join-Path $pkgScripts 'orchestrator\DeploymentOrchestrator.ps1')
. (Join-Path $pkgScripts 'orchestrator\Show-DeploymentStatus.ps1')
. (Join-Path $pkgScripts 'orchestrator\Resume-Deployment.ps1')
. (Join-Path $pkgScripts 'recovery\DeploymentRecovery.ps1')
$ErrorActionPreference = 'Stop'
Set-StrictMode -Off

$script:Failures = 0
$script:Passed = 0
$script:MutexName = "Global\WDD-Power-Test-$([guid]::NewGuid().ToString('N'))"
$usb = Join-Path $Fixture 'usb'
$pkgRoot = Join-Path $usb 'WindowsDeployment'
$manifestPath = Join-Path $pkgRoot 'deployment-manifest.json'
$script:PowerSource = Join-Path $pkgScripts 'common\DeploymentPower.ps1'

# The simulated computer (also simulates powercfg and Winlogon, and sets WDB_NO_SYSTEM_CHANGES).
. (Join-Path $PSScriptRoot 'ProvisioningSim.ps1')
. (Join-Path $PSScriptRoot 'HealthSim.ps1')

Write-Output "Temporary deployment settings scenarios (fixture $Fixture)"

$script:TempName = 'WDB Deployment (temporary)'
function Get-Power { Read-WddJson $script:Paths.Power }
function Get-AutoLogon { Read-WddJson $script:Paths.AutoLogon }
function Get-TempSchemes { @($script:SimPower.Schemes.Keys | Where-Object { $script:SimPower.Schemes[$_].name -eq $script:TempName }) }
function Get-SimValue { param([string] $Guid, [string] $Key) $script:SimPower.Schemes[$Guid].values[$Key] }
<# A second, fresh computer inside one scenario (the first one's folder is removed). #>
function Restart-Sim { Remove-Item -LiteralPath $script:Tmp -Recurse -Force -ErrorAction SilentlyContinue; Reset-Sim }
function Complete-Stages {
    param([string] $Updates = 'Succeeded', [string] $Apps = 'Succeeded')
    Set-EngineResult 'windowsUpdate' $Updates
    Set-EngineResult 'applications' $Apps
}
function Assert-Restored {
    param([string] $Expected = $script:SimBalanced, [string] $Status = 'Restored')
    $p = Get-Power
    Assert-Equal $p.status $Status 'power record status'
    Assert-Equal $script:SimPower.Active $Expected 'the expected plan is active again'
    Assert-Equal (Get-TempSchemes).Count 0 'the temporary plan is deleted'
    Assert-True $p.restoredUtc 'restoration time recorded'
    Assert-True $p.verification.ok 'restoration verified with /getactivescheme'
    Assert-True (-not $script:SimTasks.ContainsKey('\WindowsDeploymentBuilder\PowerGuard')) 'guard task removed'
}
function Assert-AutoLogonOff {
    Assert-Equal (Get-AutoLogon).status 'Disabled' 'automatic sign-in record'
    Assert-Equal $script:SimWinlogon['AutoAdminLogon'] '0' 'AutoAdminLogon 0'
    Assert-True (-not $script:SimWinlogon.ContainsKey('AutoLogonCount')) 'AutoLogonCount removed'
    Assert-True (-not $script:SimWinlogon.ContainsKey('DefaultPassword')) 'DefaultPassword removed'
    Assert-Equal $script:SimWinlogon['DefaultUserName'] 'Alex' 'DefaultUserName kept'
}

# ------------------------------------------------------------------------------------------------
# Contract and activation
# ------------------------------------------------------------------------------------------------

Test-Scenario 'manifest contract: the package asks for both temporary settings and ships DeploymentPower.ps1 (embedded)' {
    $t = $script:Manifest.temporaryOverrides
    Assert-True ($t -is [hashtable]) 'temporaryOverrides present'
    Assert-Equal $t.preventSleep $true 'preventSleep (owner defaults)'
    Assert-True ($t.autoLogon -is [hashtable] -and $t.autoLogon.deploymentOnly -and -not $t.autoLogon.ContainsKey('user')) 'deployment-only automatic sign-in, without the user name'
    Assert-Equal $t.guardTask '\WindowsDeploymentBuilder\PowerGuard' 'guard task'
    $f = @($script:Manifest.files | Where-Object { $_.path -eq 'scripts/common/DeploymentPower.ps1' })
    Assert-Equal $f.Count 1 'listed in the manifest'
    Assert-True $f[0].embedded 'embedded in the answer file (staged with the orchestrator)'
}

Test-Scenario 'start: the original plan and its AC/DC values are recorded, a temporary copy without sleep/hibernate is made active; nothing else changes' {
    $orig = $script:SimPower.Schemes[$script:SimBalanced]
    $before = @{}; foreach ($k in $orig.values.Keys) { $before[$k] = "$($orig.values[$k].ac)/$($orig.values[$k].dc)" }
    Assert-Equal (Initialize-Embedded) 'Initialized' 'initialized'
    $p = Get-Power
    Assert-Equal $p.status 'Active' 'record status'
    Assert-Equal "$($p.originalScheme.guid) $($p.originalScheme.name)" "$($script:SimBalanced) Balanced" 'original plan'
    Assert-Equal "$($p.captured.sleepIdle.ac)/$($p.captured.sleepIdle.dc)" '1800/900' 'sleep idle captured (AC/DC seconds)'
    Assert-Equal "$($p.captured.hibernateIdle.ac)/$($p.captured.hibernateIdle.dc)" '10800/3600' 'hibernate idle captured'
    Assert-Equal "$($p.captured.displayIdle.ac)/$($p.captured.displayIdle.dc)" '600/300' 'display idle captured'
    $temp = [string] $p.temporaryScheme.guid
    Assert-Equal $script:SimPower.Active $temp 'temporary plan active'
    Assert-Equal $script:SimPower.Schemes[$temp].name $script:TempName 'temporary plan name'
    foreach ($k in 'SUB_SLEEP/STANDBYIDLE', 'SUB_SLEEP/HIBERNATEIDLE') { $v = Get-SimValue $temp $k; Assert-Equal "$($v.ac)/$($v.dc)" '0/0' "$k never (AC and DC) in the temporary plan" }
    $v = Get-SimValue $temp 'SUB_VIDEO/VIDEOIDLE'; Assert-Equal "$($v.ac)/$($v.dc)" '600/300' 'display timeout unchanged'
    $v = Get-SimValue $temp 'SUB_BATTERY/BATACTIONCRIT'; Assert-Equal "$($v.ac)/$($v.dc)" '2/2' 'critical battery action inherited'
    foreach ($k in $orig.values.Keys) { Assert-Equal "$($orig.values[$k].ac)/$($orig.values[$k].dc)" $before[$k] "original plan untouched: $k" }
    $writes = @($script:SimPower.Calls | Where-Object { $_ -match '^/(setacvalueindex|setdcvalueindex|changename)' })
    Assert-True (@($writes | Where-Object { $_ -notmatch [regex]::Escape($temp) }).Count -eq 0) 'only the temporary plan is ever modified'
    Assert-True $p.verification.ok 'activation verified'
    Assert-True $script:SimTasks.ContainsKey('\WindowsDeploymentBuilder\PowerGuard') 'guard task registered'
    Assert-Equal (Get-AutoLogon).status 'Active' 'deployment-only automatic sign-in recorded'
    Assert-Equal $script:SimWinlogonCalls.Count 0 'Winlogon not touched while the deployment runs'
    $s = Read-WddJson $script:Paths.Status
    Assert-True ($s.power.active -and $s.power.text -match '^Deployment power mode active .* automatic sleep temporarily disabled\.$') "status.json: $($s.power.text)"
    Assert-True ((Format-WddStatus $script:Manifest $script:Paths (Read-WddJson $script:Paths.State)).Text -match 'Power          : Deployment power mode active') 'progress window'
}

Test-Scenario 'durability: the record (original + temporary GUID) is on disk before the plan is switched' {
    $sim = ${function:Invoke-WdpPowerCfg}
    $script:AtSwitch = $null
    function Invoke-WdpPowerCfg { param([string[]] $Arguments) if ($Arguments[0] -eq '/setactive' -and -not $script:AtSwitch) { $script:AtSwitch = Read-WddJson $script:Paths.Power }; & $sim $Arguments }
    Initialize-Embedded | Out-Null
    Assert-Equal $script:AtSwitch.status 'Activating' 'record written before /setactive'
    Assert-Equal $script:AtSwitch.originalScheme.guid $script:SimBalanced 'original known before the switch'
    Assert-Equal $script:AtSwitch.temporaryScheme.guid (Get-Power).temporaryScheme.guid 'temporary GUID known before it is created'
}

Test-Scenario 'enabling is idempotent: a second start or a guard check creates no second plan' {
    Initialize-Embedded | Out-Null
    $temp = (Get-Power).temporaryScheme.guid
    $n = $script:SimPower.Calls.Count
    Assert-Equal (Initialize-Embedded) 'Initialized' 'second run'
    [void] (Enable-WddTemporaryOverrides $script:Manifest $script:Paths 'again')
    Assert-Equal (Get-TempSchemes).Count 1 'one temporary plan'
    Assert-Equal (Get-Power).temporaryScheme.guid $temp 'same plan'
    Assert-True (@($script:SimPower.Calls | Select-Object -Skip $n | Where-Object { $_ -match '^/(duplicatescheme|setactive)' }).Count -eq 0) 'no new plan, no switch'
}

Test-Scenario 'a failure while switching on is undone: original stays active, no leftover plan, the deployment continues' {
    $script:SimPower.FailOn = '^/setactive'
    Assert-Equal (Initialize-Embedded) 'Initialized' 'the deployment starts anyway'
    $p = Get-Power
    Assert-Equal $p.status 'EnableFailed' 'recorded'
    Assert-Equal $script:SimPower.Active $script:SimBalanced 'original active'
    Assert-Equal (Get-TempSchemes).Count 0 'temporary plan removed'
    Assert-True ((Read-WddJson $script:Paths.Status).power.text -match 'could not be turned on') 'reported'
}

# ------------------------------------------------------------------------------------------------
# No premature restore: restarts and resume
# ------------------------------------------------------------------------------------------------

Test-Scenario 'restart and resume: the power mode stays on across restarts; the guard never restores a running or restarting deployment' {
    Initialize-Embedded | Out-Null
    $temp = (Get-Power).temporaryScheme.guid
    Set-EngineStatus 'windowsUpdate' 'Rebooting' 'Restarting for updates'
    Assert-Equal (Invoke-WddMonitor $script:Paths) 'InProgress' 'run 1'
    Invoke-SimBoot
    $g = Invoke-WdpGuard $script:Manifest $script:Paths
    Assert-Equal $g.Verdict 'Running' "after the boot: $($g.Reason)"
    Assert-Equal (Invoke-WddMonitor $script:Paths) 'InProgress' 'monitor after the restart'
    $g = Invoke-WdpGuard $script:Manifest $script:Paths
    Assert-True ($g.Verdict -in 'Running', 'ResumePending') "after the monitor run: $($g.Verdict) ($($g.Reason))"
    Assert-Equal (Get-Power).status 'Active' 'still on'
    Assert-Equal $script:SimPower.Active $temp 'temporary plan still active'
    # The coordinated restart at the end: announced, then restarting.
    Complete-Stages
    $script:SimServicingRestart = @('Windows Update reports that a restart is required to finish installed updates')
    Assert-Equal (Invoke-WddMonitor $script:Paths) 'WaitingForRestart' 'announced'
    Assert-Equal (Invoke-WdpGuard $script:Manifest $script:Paths).Verdict 'AwaitingRestart' 'guard waits for the restart'
    $script:SimNow = $script:SimNow.AddMinutes(5)
    Assert-Equal (Invoke-WddMonitor $script:Paths) 'WaitingForRestart' 'restarting'
    Assert-Equal (Invoke-WdpGuard $script:Manifest $script:Paths).Verdict 'AwaitingRestart' 'guard waits while restarting'
    Assert-Equal (Get-Power).status 'Active' 'not restored before the restart'
    Invoke-SimBoot
    Assert-Equal (Invoke-WddMonitor $script:Paths) 'Completed:Succeeded' 'finished after the restart'
    Assert-Restored
}

Test-Scenario 'a missing monitor task for a short time is a pending resume, not an orphan' {
    Initialize-Embedded | Out-Null
    [void] (Invoke-WddMonitor $script:Paths)
    $script:SimTasks.Remove('\WindowsDeploymentBuilder\Deployment')
    $script:SimNow = $script:SimNow.AddHours(2)
    $g = Invoke-WdpGuard $script:Manifest $script:Paths
    Assert-Equal $g.Verdict 'ResumePending' $g.Reason
    Assert-Equal (Get-Power).status 'Active' 'kept'
    Assert-Equal (Invoke-WddResume $script:Paths '') 'Resumed' 'resume'
    Assert-Equal (Invoke-WdpGuard $script:Manifest $script:Paths).Verdict 'Running' 'running again'
}

# ------------------------------------------------------------------------------------------------
# Every end restores
# ------------------------------------------------------------------------------------------------

Test-Scenario 'success: original plan restored and verified, temporary plan deleted, automatic sign-in off, reported' {
    Initialize-Embedded | Out-Null
    Complete-Stages
    Assert-Equal (Invoke-WddMonitor $script:Paths) 'Completed:Succeeded' 'finished'
    Assert-Restored
    Assert-AutoLogonOff
    $r = Read-WddJson $script:Paths.ReportJson
    Assert-Equal "$($r.power.status) $($r.power.restoration.attempted) $($r.power.restoration.succeeded) $($r.power.restoration.exact)" 'Restored True True True' 'report power section'
    Assert-Equal $r.power.originalScheme.name 'Balanced' 'original plan in the report'
    Assert-Equal $r.power.technicianAction '' 'no technician action'
    Assert-Equal "$($r.autoLogon.status) $($r.autoLogon.before.autoAdminLogon) $($r.autoLogon.after.autoAdminLogon) $($r.autoLogon.after.passwordStored)" 'Disabled 1 0 False' 'report automatic sign-in section'
    Assert-True (-not ((Get-Content -LiteralPath $script:Paths.ReportJson -Raw) -match 'sim-not-a-real-password')) 'no password in the report'
    $text = [IO.File]::ReadAllText($script:Paths.ReportText)
    Assert-True ($text -match 'Power plan during the deployment') 'text report section'
    Assert-True ($text -match 'Restoration   : succeeded \(verified\)') 'text report restoration'
    Assert-True ($text -match 'Automatic sign-in \(only for the deployment\)') 'text report automatic sign-in'
    $s = Read-WddJson $script:Paths.Status
    Assert-True (-not $s.power.active -and $s.power.text -match 'original power plan \(Balanced\) is active again') "status.json: $($s.power.text)"
}

Test-Scenario 'completed with failures: restored' {
    Initialize-Embedded | Out-Null
    Complete-Stages 'CompletedWithFailures'
    Assert-Equal (Invoke-WddMonitor $script:Paths) 'Completed:CompletedWithFailures' 'finished'
    Assert-Restored
    Assert-AutoLogonOff
}

Test-Scenario 'deadline (maximum runtime) reached with unfinished stages: restored' {
    Initialize-Embedded | Out-Null
    Set-EngineResult 'windowsUpdate' 'Succeeded'
    Set-EngineStatus 'applications' 'Installing' 'Git' 1 3
    $script:SimNow = $script:SimNow.AddHours(500)
    Assert-Equal (Invoke-WddMonitor $script:Paths) 'Completed:Incomplete' 'deadline'
    Assert-Restored
    Assert-True ((Get-Power).restoreReason -match 'deadline') 'reason recorded'
    Assert-AutoLogonOff
}

Test-Scenario 'ended by the technician (Complete-Deployment.ps1 -Finish) while stages run: restored' {
    Initialize-Embedded | Out-Null
    Set-EngineStatus 'applications' 'Installing' 'Git' 1 3
    $st = Read-WddJson $script:Paths.State
    Assert-Equal (Complete-WddDeployment $script:Manifest $script:Paths $st (Get-WddSnapshot $script:Manifest $script:Paths $st) -DeadlineReached) 'Incomplete' 'ended now'
    Assert-Restored
    Assert-AutoLogonOff
}

Test-Scenario 'integrity failure and a damaged state stop the monitor: restored (Resume turns it on again)' {
    Reset-AppSim
    Initialize-Embedded | Out-Null
    Add-Content -LiteralPath (Join-Path $script:Paths.Package 'scripts\finalization\Complete-Deployment.ps1') -Value '# tampered'
    Assert-Equal (Invoke-WddMonitor $script:Paths) 'IntegrityFailed' 'stopped'
    Assert-Restored
    Assert-AutoLogonOff
    Assert-Equal (Read-WddJson $script:Paths.Status).power.status 'Restored' 'status.json'
    Restart-Sim
    Reset-AppSim
    Initialize-Embedded | Out-Null
    [IO.File]::WriteAllText($script:Paths.State, 'garbage')
    [IO.File]::WriteAllText("$($script:Paths.State).bak", 'garbage')
    Assert-Equal (Invoke-WddMonitor $script:Paths) 'StateCorrupt' 'stopped'
    Assert-Restored
    $r = Invoke-WdrRecovery $script:Manifest $script:Paths 'Resume'
    Assert-Equal $r.Outcome 'Done' "rebuilt: $($r.Message)"
    Assert-Equal (Get-Power).status 'Active' 'on again for the resumed deployment'
    Assert-Equal (Get-AutoLogon).status 'Disabled' 'automatic sign-in is never re-armed'
}

Test-Scenario 'minimal-report fallback (the final report cannot be written): restored and reported' {
    Initialize-Embedded | Out-Null
    Complete-Stages
    function New-WddReport { throw 'Simulated report failure' }
    Assert-Equal (Invoke-WddMonitor $script:Paths) 'FinalizeFailed' 'run 1'
    # Every stage is final: the plan comes back at the first attempt (before the report), the minimal report keeps it so.
    Assert-Equal (Get-Power).status 'Restored' 'restored before the report is written'
    Assert-Equal (Invoke-WddMonitor $script:Paths) 'FinalizeFailed' 'run 2'
    Assert-Equal (Invoke-WddMonitor $script:Paths) 'Completed:CompletedWithFollowUp' 'run 3: minimal report'
    Assert-Restored
    Assert-AutoLogonOff
    $r = Read-WddJson $script:Paths.ReportJson
    Assert-True $r.minimal 'minimal report'
    Assert-Equal "$($r.power.status) $($r.autoLogon.status)" 'Restored Disabled' 'both in the minimal report'
    Assert-True ([IO.File]::ReadAllText($script:Paths.ReportText) -match 'Power plan: ') 'text'
    # Finalization failing before it reaches the restore: the minimal-report fallback restores.
    Restart-Sim
    Initialize-Embedded | Out-Null
    Complete-Stages
    function Test-WddRestartOutstanding { param($State) throw 'Simulated early failure' }
    Assert-Equal (Invoke-WddMonitor $script:Paths) 'FinalizeFailed' 'run 1'
    Assert-Equal (Get-Power).status 'Active' 'not restored by a finalization that failed first'
    [void] (Invoke-WddMonitor $script:Paths)
    Assert-Equal (Invoke-WddMonitor $script:Paths) 'Completed:CompletedWithFollowUp' 'run 3: minimal report'
    Assert-Restored
    Assert-AutoLogonOff
    Assert-True ((Get-Power).restoreReason -match 'minimal report') 'restored by the fallback'
    Assert-Equal (Read-WddJson $script:Paths.ReportJson).power.status 'Restored' 'in the minimal report'
}

# ------------------------------------------------------------------------------------------------
# Guard: orphaned deployments
# ------------------------------------------------------------------------------------------------

Test-Scenario 'guard: no deployment state left (orphaned): restored and the guard removes itself' {
    Initialize-Embedded | Out-Null
    foreach ($f in $script:Paths.State, "$($script:Paths.State).bak") { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
    $g = Invoke-WdpGuard $script:Manifest $script:Paths
    Assert-Equal "$($g.Verdict) $($g.Restored)" 'Orphaned True' $g.Reason
    Assert-Restored
    Assert-AutoLogonOff
    Assert-Equal (Invoke-WdpGuard $script:Manifest $script:Paths).Verdict 'Done' 'nothing left: done'
}

Test-Scenario 'guard: monitor task gone and no monitor run for hours (orphaned): restored' {
    Initialize-Embedded | Out-Null
    [void] (Invoke-WddMonitor $script:Paths)
    $script:SimTasks.Remove('\WindowsDeploymentBuilder\Deployment')
    $script:SimNow = $script:SimNow.AddHours(7)
    Assert-Equal (Invoke-WdpGuard $script:Manifest $script:Paths).Verdict 'Orphaned' 'orphaned'
    Assert-Restored
}

Test-Scenario 'guard: past the deadline with a monitor that never finished (orphaned), and the absolute age bound' {
    Initialize-Embedded | Out-Null
    $st = Read-WddJson $script:Paths.State
    $script:SimNow = (ConvertTo-WddDate $st.deadlineUtc).AddHours(13)
    $g = Invoke-WdpGuard $script:Manifest $script:Paths
    Assert-Equal $g.Verdict 'Orphaned' $g.Reason
    Assert-True ($g.Reason -match 'deadline') 'reason'
    Assert-Restored
    # The absolute bound applies even when the deadline was pushed out.
    Restart-Sim
    Initialize-Embedded | Out-Null
    $st = Read-WddJson $script:Paths.State
    $st.deadlineUtc = $script:SimNow.AddDays(30).ToString('o'); Save-WddState $script:Paths $st
    $script:SimNow = $script:SimNow.AddHours([double] $script:Manifest.failureHandling.orchestrator.deadlineHours + 49)
    $g = Invoke-WdpGuard $script:Manifest $script:Paths
    Assert-True ($g.Verdict -eq 'Orphaned' -and $g.Reason -match 'older than') $g.Reason
}

Test-Scenario 'guard: the monitor busy (mutex held) means try later, never a restore' {
    Initialize-Embedded | Out-Null
    foreach ($f in $script:Paths.State, "$($script:Paths.State).bak") { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
    function Enter-WddMutex { param([int] $TimeoutSeconds = 0) $null }
    Assert-Equal (Invoke-WdpGuard $script:Manifest $script:Paths).Verdict 'Busy' 'busy'
    Assert-Equal (Get-Power).status 'Active' 'not restored'
}

# ------------------------------------------------------------------------------------------------
# Fallbacks and failures
# ------------------------------------------------------------------------------------------------

Test-Scenario 'original plan deleted during the deployment: Balanced is made active and the report says exact restoration was unavailable' {
    $script:SimPower.Active = $script:SimHighPerformance
    Initialize-Embedded | Out-Null
    Assert-Equal (Get-Power).originalScheme.name 'High performance' 'original recorded'
    $script:SimPower.Schemes.Remove($script:SimHighPerformance)
    Complete-Stages
    Assert-True ((Invoke-WddMonitor $script:Paths) -like 'Completed:*') 'finished'
    Assert-Restored $script:SimBalanced 'Fallback'
    $r = Read-WddJson $script:Paths.ReportJson
    Assert-Equal "$($r.power.restoration.succeeded) $($r.power.restoration.exact)" 'True False' 'fallback, not exact'
    Assert-True ($r.power.message -match 'exact restoration unavailable') $r.power.message
    Assert-True ($r.power.technicianAction) 'technician asked to check the plan'
    Assert-True (@($r.remainingTasks) -match '^Power plan: ').Count 'remaining task'
}

Test-Scenario 'a plan chosen by a person during the deployment is kept, only the temporary plan is removed' {
    Initialize-Embedded | Out-Null
    $script:SimPower.Active = $script:SimHighPerformance
    Complete-Stages
    Assert-Equal (Invoke-WddMonitor $script:Paths) 'Completed:Succeeded' 'finished'
    $p = Get-Power
    Assert-Equal "$($p.status) $($p.userChangedScheme.name)" 'Restored High performance' 'user choice recorded'
    Assert-Equal $script:SimPower.Active $script:SimHighPerformance 'kept'
    Assert-Equal (Get-TempSchemes).Count 0 'temporary plan removed'
}

Test-Scenario 'restoration that fails is reported with a technician action and retried by the guard' {
    Initialize-Embedded | Out-Null
    Complete-Stages
    $script:SimPower.ActivateIgnored = $true
    Assert-Equal (Invoke-WddMonitor $script:Paths) 'Completed:Succeeded' 'finished (the result itself is unchanged)'
    $p = Get-Power
    Assert-Equal $p.status 'RestoreFailed' 'failure recorded'
    Assert-True ($p.technicianAction -match 'Power Options') 'technician action'
    Assert-True $script:SimTasks.ContainsKey('\WindowsDeploymentBuilder\PowerGuard') 'guard kept for a retry'
    $r = Read-WddJson $script:Paths.ReportJson
    Assert-True ("$($r.power.restoration.succeeded)" -eq 'False' -and @($r.remainingTasks) -match '^Power plan: ') 'report: failed, remaining task'
    Assert-True ([IO.File]::ReadAllText($script:Paths.ReportText) -match 'Restoration   : FAILED') 'text report'
    $script:SimPower.ActivateIgnored = $false
    Assert-Equal (Invoke-WdpGuard $script:Manifest $script:Paths).Verdict 'Terminal' 'guard retries'
    Assert-Restored
}

Test-Scenario 'restore is idempotent: repeated calls change nothing' {
    Initialize-Embedded | Out-Null
    Complete-Stages
    [void] (Invoke-WddMonitor $script:Paths)
    $n = $script:SimPower.Calls.Count; $w = $script:SimWinlogonCalls.Count
    foreach ($i in 1..3) { [void] (Restore-WddTemporaryOverrides $script:Paths "again $i") }
    Assert-Equal (Invoke-WddMonitor $script:Paths) 'AlreadyCompleted' 'monitor again'
    Assert-Equal $script:SimPower.Calls.Count $n 'no powercfg call'
    Assert-Equal $script:SimWinlogonCalls.Count $w 'no Winlogon call'
    Assert-Equal ((Get-Power).restoreAttempts) 1 'one restoration'
}

# ------------------------------------------------------------------------------------------------
# Automatic sign-in only for deploymentOnly; older packages unchanged
# ------------------------------------------------------------------------------------------------

Test-Scenario 'automatic sign-in: never touched for packages that do not ask for it (persistent, firstLogonOnly, none)' {
    $script:Manifest.temporaryOverrides.autoLogon = $null
    Initialize-Embedded | Out-Null
    Complete-Stages
    Assert-Equal (Invoke-WddMonitor $script:Paths) 'Completed:Succeeded' 'finished'
    Assert-True (-not (Test-Path -LiteralPath $script:Paths.AutoLogon)) 'no record'
    Assert-Equal $script:SimWinlogonCalls.Count 0 'Winlogon never touched'
    Assert-Equal $script:SimWinlogon['AutoAdminLogon'] '1' 'automatic sign-in as configured'
    Assert-True (-not (Read-WddJson $script:Paths.ReportJson).ContainsKey('autoLogon')) 'not in the report'
    Assert-Restored
}

Test-Scenario 'older package (no temporaryOverrides) and preventSleep off: nothing is changed, recorded or registered' {
    $script:Manifest.Remove('temporaryOverrides')
    Initialize-Embedded | Out-Null
    Complete-Stages
    Assert-Equal (Invoke-WddMonitor $script:Paths) 'Completed:Succeeded' 'finished'
    Assert-Equal $script:SimPower.Calls.Count 0 'no powercfg call'
    Assert-Equal $script:SimWinlogonCalls.Count 0 'no Winlogon call'
    Assert-True (-not (Test-Path -LiteralPath $script:Paths.Power) -and -not (Test-Path -LiteralPath $script:Paths.AutoLogon)) 'no records'
    Assert-True (-not $script:SimTasks.ContainsKey('\WindowsDeploymentBuilder\PowerGuard')) 'no guard'
    $r = Read-WddJson $script:Paths.ReportJson
    Assert-True (-not $r.ContainsKey('power') -and -not (Read-WddJson $script:Paths.Status).ContainsKey('power')) 'report and status unchanged'
    Restart-Sim
    $script:Manifest.temporaryOverrides.preventSleep = $false
    Initialize-Embedded | Out-Null
    Assert-Equal $script:SimPower.Calls.Count 0 'preventSleep off: no powercfg call'
    Assert-Equal (Get-AutoLogon).status 'Active' 'the automatic sign-in is still switched off at the end'
    Assert-True $script:SimTasks.ContainsKey('\WindowsDeploymentBuilder\PowerGuard') 'guarded'
    Complete-Stages
    [void] (Invoke-WddMonitor $script:Paths)
    Assert-AutoLogonOff
}

# ------------------------------------------------------------------------------------------------
# Recovery tool after the end
# ------------------------------------------------------------------------------------------------

Test-Scenario 'RetryFailed after the end: the power mode is on again while the reopened stages run and restored at their end' {
    Reset-AppSim
    Initialize-Embedded | Out-Null
    Complete-Stages 'CompletedWithFailures'
    Assert-Equal (Invoke-WddMonitor $script:Paths) 'Completed:CompletedWithFailures' 'finished'
    Assert-Restored
    $r = Invoke-WdrRecovery $script:Manifest $script:Paths 'RetryFailed'
    Assert-True ($r.Outcome -in 'Done', 'Partial') "reopened: $($r.Message)"
    $p = Get-Power
    Assert-Equal "$($p.status) $($p.originalScheme.guid)" "Active $($script:SimBalanced)" 'on again; the current plan is the original'
    Assert-Equal (Get-AutoLogon).status 'Disabled' 'automatic sign-in stays off'
    Assert-True $script:SimTasks.ContainsKey('\WindowsDeploymentBuilder\PowerGuard') 'guarded'
    Set-EngineResult 'windowsUpdate' 'Succeeded'
    Assert-True ((Invoke-WddMonitor $script:Paths) -like 'Completed:*') 'finished again'
    Assert-Restored
    Assert-Equal (Get-Power).restoreAttempts 1 'a new record per activation'
}

Test-Scenario 'Retry Windows Update (install modes) after the end: held while the tool runs (the guard keeps it), restored afterwards' {
    Initialize-Embedded | Out-Null
    Complete-Stages
    [void] (Invoke-WddMonitor $script:Paths)
    Assert-Restored
    New-Item -ItemType File -Path (Join-Path $script:Paths.Package 'scripts\windows-update\Invoke-WindowsUpdateRetry.ps1') -Force | Out-Null
    $script:DuringRetry = $null
    function Invoke-WdrUpdateRetryTool {
        param([string] $Tool, [string] $Mode, [string] $DataRoot, [bool] $Json, [string] $OutputPath)
        $script:SimAlive = @($PID)
        $script:DuringRetry = @{ Status = (Read-WddJson $script:Paths.Power).status; Guard = (Get-WdpGuardVerdict $script:Manifest $script:Paths).Verdict }
        @{ Text = @("simulated $Mode"); Exit = 0 }
    }
    $out = Invoke-WdrAction $script:Manifest $script:Paths 'RetryWindowsUpdate' -UpdateMode 'RetryAll'
    Assert-Equal $out.Exit 0 'tool ran'
    Assert-Equal "$($script:DuringRetry.Status) $($script:DuringRetry.Guard)" 'Active Running' 'on while it runs; the guard sees the holding process'
    Assert-Restored
    # Read-only modes never touch the power plan.
    $n = $script:SimPower.Calls.Count
    [void] (Invoke-WdrAction $script:Manifest $script:Paths 'RetryWindowsUpdate' -UpdateMode 'Scan')
    Assert-Equal $script:SimPower.Calls.Count $n 'scan: no powercfg call'
    # The tool restarted the computer (finally never ran): the guard restores in the next boot.
    function Invoke-WdrUpdateRetryTool { param([string] $Tool, [string] $Mode, [string] $DataRoot, [bool] $Json, [string] $OutputPath) throw 'simulated: the computer restarts' }
    try { [void] (Invoke-WdrAction $script:Manifest $script:Paths 'RetryWindowsUpdate' -UpdateMode 'RetryUpdates') } catch { }
    Assert-Restored
    & {
        function Restore-WddTemporaryOverrides { param([hashtable] $Paths, [string] $Reason, [switch] $OnlyIfTerminal) $null }
        try { [void] (Invoke-WdrAction $script:Manifest $script:Paths 'RetryWindowsUpdate' -UpdateMode 'RetryUpdates') } catch { }
    }
    Assert-Equal (Get-Power).status 'Active' 'left on by the interrupted run'
    Invoke-SimBoot
    $script:SimAlive = @()
    Assert-Equal (Invoke-WdpGuard $script:Manifest $script:Paths).Verdict 'Terminal' 'new boot: the holder is gone, the deployment has ended'
    Assert-Restored
}

# ------------------------------------------------------------------------------------------------
# Safety of this suite
# ------------------------------------------------------------------------------------------------

Test-Scenario 'review fix: a deployment reopened long after its first run is not mistaken for an orphan' {
    Reset-AppSim
    Initialize-Embedded | Out-Null
    Complete-Stages 'CompletedWithFailures'
    Assert-Equal (Invoke-WddMonitor $script:Paths) 'Completed:CompletedWithFailures' 'finished'
    # Days later (beyond the age bound of the first run) the technician retries the failed stages.
    $script:SimNow = $script:SimNow.AddHours([double] $script:Manifest.failureHandling.orchestrator.deadlineHours + 60)
    $r = Invoke-WdrRecovery $script:Manifest $script:Paths 'RetryFailed'
    Assert-True ($r.Outcome -in 'Done', 'Partial') "reopened: $($r.Message)"
    Assert-Equal (Get-Power).status 'Active' 'the power mode is on again'
    $g = Invoke-WdpGuard $script:Manifest $script:Paths
    Assert-True ($g.Verdict -notin 'Orphaned', 'Terminal') "the reopened deployment keeps its power mode: $($g.Verdict) ($($g.Reason))"
    Assert-Equal (Get-Power).status 'Active' 'still on'
}

Test-Scenario 'review fix: a deployment that cannot start (damaged state) switches the deployment-only sign-in off' {
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $script:Paths.State) | Out-Null
    foreach ($f in @($script:Paths.State, "$($script:Paths.State).bak")) { [IO.File]::WriteAllText($f, '{ not json') }
    Assert-Equal (Initialize-Embedded) 'StateCorrupt' 'refused'
    Assert-AutoLogonOff
    Assert-Equal (Get-AutoLogon).status 'Disabled' 'recorded as switched off'
}

Test-Scenario 'safety: the tests never reach the real powercfg, Winlogon registry or Task Scheduler' {
    Assert-True ((Get-Command Invoke-WdpPowerCfg).ScriptBlock.ToString() -match 'SimPower') 'powercfg is simulated in this suite'
    Assert-True ((Get-Command Invoke-WdpWinlogon).ScriptBlock.ToString() -match 'SimWinlogon') 'Winlogon is simulated'
    Assert-True ((Get-Command Register-WdpGuardTask).ScriptBlock.ToString() -match 'SimTasks') 'guard task is simulated'
    Assert-Equal $env:WDB_NO_SYSTEM_CHANGES '1' 'second line of defence set'
    # The real adapters, loaded in a child scope, refuse to run while it is set.
    $refused = & {
        . $script:PowerSource
        $o = @()
        try { [void] (Invoke-WdpPowerCfg @('/list')); $o += 'powercfg ran' } catch { if ($_.Exception.Message -notmatch 'refused') { $o += "powercfg: $($_.Exception.Message)" } }
        try { [void] (Invoke-WdpWinlogon 'Get'); $o += 'winlogon ran' } catch { if ($_.Exception.Message -notmatch 'refused') { $o += "winlogon: $($_.Exception.Message)" } }
        try { Register-WdpGuardTask @{ Package = 'C:\nowhere' } @{}; $o += 'task registered' } catch { if ($_.Exception.Message -notmatch 'refused') { $o += "task: $($_.Exception.Message)" } }
        , $o
    }
    Assert-Equal (@($refused) -join '; ') '' 'every real adapter refused'
    Assert-True ((Get-Command Invoke-WdpPowerCfg).ScriptBlock.ToString() -match 'SimPower') 'the simulation is still in place afterwards'
}

Write-Output ''
Write-Output "$($script:Passed) passed, $($script:Failures) failed"
if ($script:Failures -gt 0) { exit 1 }
exit 0
