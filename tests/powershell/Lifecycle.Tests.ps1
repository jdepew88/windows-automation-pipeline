#Requires -Version 5.1
<#
    Scenario tests for schema 16 (post-deployment 5): the orchestrator side of the Windows Update
    lifecycle and the shared restart coordination (docs/post-deployment-5/contracts.md).
      - the manifest carries the lifecycle, the shared files and restartOwner = orchestrator;
      - a Windows Update stage that is Monitoring is waiting, never stalled, and safe to restart;
      - the finalization signal is written once, only when the applications (and Office) are final,
        or when the deadline is near; the Windows Update task is started at once;
      - restart requests of the engines: a reason for the coordinator in their own boot only, the boot
        that follows is planned, stale requests are removed;
      - the primary report is written before the security software is released;
      - closing the monitor is no signal: only the orchestrator writes finalize-requested.json.

    Runs the REAL generated package (deployment-fixture.ts, owner defaults) against the simulated
    computer of ProvisioningSim.ps1. Nothing on the computer running the tests is read or changed.

    Run: powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests\powershell\Lifecycle.Tests.ps1 -Fixture <dir>
#>
param([Parameter(Mandatory = $true)] [string] $Fixture)

$ErrorActionPreference = 'Stop'
$env:WDB_NO_SYSTEM_CHANGES = '1'
$pkgScripts = Join-Path $Fixture 'usb\WindowsDeployment\scripts'
. (Join-Path $pkgScripts 'common\DeploymentCommon.ps1')
. (Join-Path $pkgScripts 'bootstrap\Stage-Deployment.ps1')
. (Join-Path $pkgScripts 'bootstrap\Initialize-Deployment.ps1')
. (Join-Path $pkgScripts 'finalization\Complete-Deployment.ps1')
. (Join-Path $pkgScripts 'orchestrator\DeploymentOrchestrator.ps1')
$ErrorActionPreference = 'Stop'
Set-StrictMode -Off

$script:Failures = 0
$script:Passed = 0
$script:MutexName = "Global\WDD-Lifecycle-Test-$([guid]::NewGuid().ToString('N'))"

. (Join-Path $PSScriptRoot 'ProvisioningSim.ps1')
. (Join-Path $PSScriptRoot 'HealthSim.ps1')

Write-Output "Schema 16 lifecycle scenarios (fixture $Fixture)"

function Get-State { (Read-WddDeploymentState $script:Paths).State }
function Get-Snap { param($St) Get-WddSnapshot $script:Manifest $script:Paths $St }
function Set-UpdateMonitoring {
    param([string] $Next = '')
    $f = Join-Path $script:Paths.Root 'Updates\status.json'
    Write-WddJson $f @{ phase = 'Monitoring'; lifecycle = 'Monitoring'; detail = 'No additional applicable updates were found during this search.'; updatedUtc = $script:SimNow.ToString('o'); reboots = 0
                       lastSearchUtc = $script:SimNow.ToString('o'); lastSuccessfulSearchUtc = $script:SimNow.ToString('o'); nextSearchUtc = $Next; finalVerification = 'NotStarted'
                       counts = @{ installed = 4; drivers = 2; optional = 1; previews = 0; excludedByPolicy = 0; failed = 0; unresolved = 0 } }
    Write-WddJson $script:Paths.UpdatesReady @{ writtenUtc = $script:SimNow.ToString('o'); reason = 'prerequisites and missing drivers handled'; driversInstalled = 2; devicesStillMissing = 0 }
}
function New-RestartRequest {
    param([string] $Owner, [string] $Reason, [datetime] $Boot)
    New-Item -ItemType Directory -Force -Path $script:Paths.RestartRequests | Out-Null
    Write-WddJson (Join-Path $script:Paths.RestartRequests "$Owner.json") @{ owner = $Owner; reason = $Reason; requestedUtc = $script:SimNow.ToString('o'); bootTimeUtc = $Boot.ToString('o'); resume = 'search' }
}

Test-Scenario 'manifest: lifecycle until finalization, shared files, the orchestrator owns restarts' {
    $l = $script:Manifest.updateLifecycle
    Assert-Equal "$($l.lifecycle) $($l.recheckIntervalHours) $($l.applications)" 'untilFinalization 3 concurrent' 'lifecycle'
    Assert-Equal "$($l.readyMarker)|$($l.finalizeSignal)|$($l.restartRequests)" 'state\windows-update.ready.json|state\finalize-requested.json|state\restart-requests' 'shared files'
    Assert-Equal $script:Manifest.failureHandling.orchestrator.restartOwner 'orchestrator' 'restart owner'
}

Test-Scenario 'Monitoring: waiting with the reason, never stalled after hours, safe for a restart' {
    Initialize-Embedded | Out-Null
    Set-UpdateMonitoring
    $script:SimNow = $script:SimNow.AddHours(5)
    $st = Get-State
    $snap = Get-Snap $st
    $wu = @($snap.stages | Where-Object { $_.id -eq 'windowsUpdate' })[0]
    Assert-True (-not $wu.stale) 'not stale after 5 hours of monitoring'
    Assert-Equal $wu.condition 'waiting' 'waiting'
    Assert-True ($wu.activity -match 'No additional applicable updates were found during the last search') "activity: $($wu.activity)"
    Assert-True ($script:RestartSafePhases -contains 'Monitoring') 'restart-safe phase'
}

Test-Scenario 'finalization: not while the applications install; then once, with the Windows Update task started' {
    Initialize-Embedded | Out-Null
    Set-UpdateMonitoring
    Set-EngineStatus 'applications' 'Installing' 'Installing 7-Zip' 3 10
    [void] (Invoke-WddMonitor $script:Paths)
    Assert-True (-not (Test-Path -LiteralPath $script:Paths.FinalizeSignal)) 'no signal while applications install'
    Assert-Equal (Read-WddJson $script:Paths.Status).finalization 'Waiting' 'status shows waiting'
    Set-EngineResult 'applications' 'Succeeded'
    $script:SimNow = $script:SimNow.AddMinutes(5)
    $before = $script:StartedTasks.Count
    $out = Invoke-WddMonitor $script:Paths
    Assert-Equal $out 'InProgress' 'the deployment is not finished: Windows Update still verifies'
    $sig = Read-WddJson $script:Paths.FinalizeSignal
    Assert-Equal "$($sig.by)" 'orchestrator' 'written by the orchestrator'
    Assert-True ($sig.reason -match 'applications, Office and the other stages are final') "reason: $($sig.reason)"
    Assert-True ($script:StartedTasks.Count -gt $before) 'Windows Update task started at once'
    $s = Read-WddJson $script:Paths.Status
    Assert-Equal "$($s.updateLifecycle.lifecycle) $($s.updateLifecycle.state) $($s.updateLifecycle.ready) $($s.updateLifecycle.counts.drivers)" 'untilFinalization Monitoring True 2' 'lifecycle view in status.json'
    $first = $sig.requestedUtc
    $script:SimNow = $script:SimNow.AddMinutes(5)
    [void] (Invoke-WddMonitor $script:Paths)
    Assert-Equal (Read-WddJson $script:Paths.FinalizeSignal).requestedUtc $first 'written once'
    Assert-True (@(Get-Content -LiteralPath $script:Paths.Activity | Where-Object { $_ -match 'entering finalization' }).Count -eq 1) 'one activity entry'
    # Windows Update finishes its final verification: the deployment completes.
    Set-EngineResult 'windowsUpdate' 'Succeeded'
    $script:SimNow = $script:SimNow.AddMinutes(5)
    Assert-True ("$(Invoke-WddMonitor $script:Paths)" -like 'Completed:*') 'completed after the final verification'
}

Test-Scenario 'finalization: the signal is rewritten if it was deleted; the deadline near forces it' {
    Initialize-Embedded | Out-Null
    Set-UpdateMonitoring
    Set-EngineStatus 'applications' 'Installing' 'Installing Steam' 50 60
    $st = Get-State
    Assert-Equal (Step-WddFinalizationSignal $script:Manifest $script:Paths $st (Get-Snap $st)) 'Waiting' 'waiting'
    Assert-Equal (Step-WddFinalizationSignal $script:Manifest $script:Paths $st (Get-Snap $st) -DeadlineNear) 'Requested' 'deadline near'
    Assert-True ((Read-WddJson $script:Paths.FinalizeSignal).reason -match 'deadline is near .*WinGet') 'reason names the open stage'
    Remove-Item -LiteralPath $script:Paths.FinalizeSignal
    Assert-Equal (Step-WddFinalizationSignal $script:Manifest $script:Paths $st (Get-Snap $st)) 'AlreadyRequested' 'remembered'
    Assert-True (Test-Path -LiteralPath $script:Paths.FinalizeSignal) 'rewritten'
}

Test-Scenario 'single-run packages: no signal (Windows Update finishes on its own)' {
    Initialize-Embedded | Out-Null
    $m = $script:Manifest; $saved = $m.updateLifecycle.lifecycle
    try {
        $m.updateLifecycle.lifecycle = 'singleRun'
        Set-EngineResult 'applications' 'Succeeded'
        $st = Get-State
        Assert-Equal (Step-WddFinalizationSignal $m $script:Paths $st (Get-Snap $st)) '' 'nothing to do'
        Assert-True (-not (Test-Path -LiteralPath $script:Paths.FinalizeSignal)) 'no file'
    } finally { $m.updateLifecycle.lifecycle = $saved }
}

Test-Scenario 'restart requests: a reason in their own boot; the next boot is planned; stale requests removed' {
    Initialize-Embedded | Out-Null
    Set-UpdateMonitoring
    Set-EngineStatus 'applications' 'WaitingForLock' 'Waiting for the install lock'
    New-RestartRequest 'windowsUpdate' 'KB5099999 requires a restart' $script:SimBoot
    $st = Get-State
    $need = Get-WddRestartNeed (Get-Snap $st) $script:Paths
    Assert-True ($need.Required -and (@($need.Reasons) -join ';') -match 'windowsUpdate requested a restart: KB5099999') "reasons: $(@($need.Reasons) -join ';')"
    Assert-Equal (Invoke-WddMonitor $script:Paths) 'InProgress' 'run 1'
    Assert-Equal (Read-WddJson $script:Paths.State).restartCoordinator.status 'Announced' 'announced first'
    $script:SimNow = $script:SimNow.AddMinutes(5)
    [void] (Invoke-WddMonitor $script:Paths)
    Assert-Equal $script:SimRestarts.Count 1 'restarted by the orchestrator (monitoring and waiting stages do not block)'
    Invoke-SimBoot
    [void] (Invoke-WddMonitor $script:Paths)
    $st = Read-WddJson $script:Paths.State
    Assert-True ($st.restarts[-1].planned) 'the boot is planned'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $script:Paths.RestartRequests 'windowsUpdate.json'))) 'request removed after the restart'
    $all = Get-WddRestartRequests $script:Paths
    Assert-Equal @($all).Count 0 'none left'
}

Test-Scenario 'restart requests: one from an earlier boot is no reason to restart again' {
    Initialize-Embedded | Out-Null
    New-RestartRequest 'applications' 'Visual C++ requires a restart' $script:SimBoot.AddHours(-3)
    $st = Get-State
    $need = Get-WddRestartNeed (Get-Snap $st) $script:Paths
    Assert-True (-not $need.Required) 'not required'
}

Test-Scenario 'restart requests have their own bound: more than three engine restarts are done; at the bound the engines are told to continue' {
    Initialize-Embedded | Out-Null
    Set-UpdateMonitoring
    $st = Get-State
    $st.restartCoordinator = @{ restarts = 5; ownRestarts = 0; requestRestarts = 5; status = 'NotRequired'; reasons = @(); blockers = @(); history = @() }
    Save-WddState $script:Paths $st
    New-RestartRequest 'windowsUpdate' 'KB5099998 requires a restart' $script:SimBoot
    [void] (Invoke-WddMonitor $script:Paths)
    $script:SimNow = $script:SimNow.AddMinutes(5)
    [void] (Invoke-WddMonitor $script:Paths)
    Assert-Equal $script:SimRestarts.Count 1 'sixth restart done (engine requests are not limited by coordinatedRestarts = 3)'
    $rc = (Read-WddJson $script:Paths.State).restartCoordinator
    Assert-Equal "$($rc.restarts) $($rc.requestRestarts) $($rc.ownRestarts)" '6 6 0' 'counted as a requested restart'
    # At the bound: LimitReached and the declined marker for this boot.
    Invoke-SimBoot
    $st = Get-State
    $st.restartCoordinator.requestRestarts = 15
    Save-WddState $script:Paths $st
    New-RestartRequest 'applications' 'Visual C++ requires a restart' $script:SimBoot
    [void] (Invoke-WddMonitor $script:Paths)
    Assert-Equal (Read-WddJson $script:Paths.State).restartCoordinator.status 'LimitReached' 'limit reached'
    $d = Read-WddJson $script:Paths.RestartDeclined
    Assert-Equal (ConvertTo-WddDate $d.bootTimeUtc) $script:SimBoot 'declined for this boot'
    Assert-Equal $script:SimRestarts.Count 1 'no further restart'
}

Test-Scenario 'deadline reached: the finalize signal is written so Windows Update does not keep its task' {
    Initialize-Embedded | Out-Null
    Set-UpdateMonitoring
    Set-EngineStatus 'applications' 'Installing' 'Installing Steam' 50 60
    $st = Get-State
    $script:SimNow = (ConvertTo-WddDate $st.deadlineUtc).AddMinutes(1)
    [void] (Invoke-WddMonitor $script:Paths)
    Assert-True (Test-Path -LiteralPath $script:Paths.FinalizeSignal) 'signal written at the deadline'
}

Test-Scenario 'schema 17 Start Menu Organizer: staged, run once for the deployment user before the report, backed up, restorable; desktop tool' {
    Initialize-Embedded | Out-Null
    $sm = $script:Manifest.startMenu
    Assert-Equal "$($sm.enabled) $($sm.mode) $($sm.shortcut)" 'True Flatten WDB Start Menu Organizer' 'manifest block'
    foreach ($f in 'Organize-StartMenu.ps1', 'start-menu-config.json', 'start-menu-rules.json', 'Start-Menu-Organizer.cmd') { Assert-True (Test-Path -LiteralPath (Join-Path $script:Paths.Package "scripts\start-menu\$f")) "$f staged" }
    Set-EngineResult 'windowsUpdate' 'Succeeded'
    Set-EngineResult 'applications' 'Succeeded'
    $out = Invoke-WddMonitor $script:Paths
    Assert-True ("$out" -like 'Completed:*') "completed ($out)"
    Assert-Equal $script:OrganizerCalls.Count 1 'run once'
    $call = $script:OrganizerCalls[0]
    Assert-True ($call -like '*scripts\start-menu\Organize-StartMenu.ps1|-Apply *') "apply mode ($call)"
    Assert-True ($call -like "*-TargetUser $($script:SimUserSid) *") 'the deployment user, never SYSTEM'
    Assert-True ($call -like "*-BackupRoot $(Join-Path $script:Paths.Root 'StartMenu\Backups')*") 'backups in the WDB data folder'
    Assert-True ($call -like "*-ReportPath $(Join-Path $script:Paths.Root 'reports\start-menu') *") 'report folder'
    $r = Read-WddJson $script:Paths.ReportJson
    $h = @($r.integrationHooks | Where-Object { $_.id -eq 'startMenuOrganizer' })[0]
    Assert-Equal "$($h.status) $($h.changed) $($h.mode)" 'completed True Flatten' 'recorded in the report'
    Assert-True ($h.summary -match '^42 shortcut\(s\) inspected: 5 uninstaller, 7 documentation') "summary ($($h.summary))"
    Assert-True ($h.backup -like '*StartMenu\Backups\20261020-080000') 'backup location reported'
    Assert-True ([IO.File]::ReadAllText($script:Paths.ReportText) -match 'startMenuOrganizer: completed\. Start menu organized \(Flatten\)') 'text report'
    Assert-True $script:Shortcuts.ContainsKey('WDB Start Menu Organizer') 'maintenance tool on the desktop'
    [void] (Invoke-WddPreSecurityHooks $script:Manifest $script:Paths (Read-WddDeploymentState $script:Paths).State)
    Assert-Equal $script:OrganizerCalls.Count 1 'never twice'
}

Test-Scenario 'schema 17 Start Menu Organizer: a refusal (exit 20) or a process that cannot start is reported; the deployment still finishes' {
    Initialize-Embedded | Out-Null
    $script:SimOrganizerExit = 20
    $st = Get-State
    $h = Invoke-WddStartMenuOrganizerHook $script:Manifest $script:Paths $st
    Assert-Equal $h.status 'failed' 'refused'
    Assert-True ($h.message -match 'did not change the Start menu \(exit code 20') "message ($($h.message))"
    $script:SimOrganizerThrows = $true
    $h2 = Invoke-WddStartMenuOrganizerHook $script:Manifest $script:Paths $st
    Assert-True ($h2.status -eq 'failed' -and $h2.message -match 'could not be started.*Nothing was changed') 'cannot start'
    $script:SimOrganizerThrows = $false
    $script:SimOrganizerExit = 30
    $h4 = Invoke-WddStartMenuOrganizerHook $script:Manifest $script:Paths $st
    Assert-True ($h4.status -eq 'failed' -and $h4.message -match 'did not finish within its time limit') 'a hung organizer is stopped and reported'
    $script:SimOrganizerExit = 0
    $script:SimUserSid = ''
    $h3 = Invoke-WddStartMenuOrganizerHook $script:Manifest $script:Paths $st
    Assert-True ($h3.status -eq 'skipped' -and $h3.message -match 'never works on SYSTEM') 'no deployment user: skipped'
}

Test-Scenario 'schema 18 startup cleanup: automatic, after the Start Menu Organizer, for the deployment user; recorded; desktop tool' {
    Initialize-Embedded | Out-Null
    $sc = $script:Manifest.startupCleanup
    Assert-Equal "$($sc.enabled) $($sc.shortcut)" 'True WDB Startup Apps Cleanup' 'manifest block'
    foreach ($f in 'Invoke-StartupCleanup.ps1', 'startup-config.json', 'startup-rules.json', 'Startup-Apps-Cleanup.cmd') { Assert-True (Test-Path -LiteralPath (Join-Path $script:Paths.Package "scripts\startup\$f")) "$f staged" }
    Set-EngineResult 'windowsUpdate' 'Succeeded'
    Set-EngineResult 'applications' 'Succeeded'
    $out = Invoke-WddMonitor $script:Paths
    Assert-True ("$out" -like 'Completed:*') "completed ($out)"
    Assert-Equal @($script:StartupCalls | Where-Object { $_ -like '*|-Apply *' }).Count 1 'applied once (plus the read-only re-check at the end)'
    $call = $script:StartupCalls[0]
    Assert-True ($call -like '*scripts\startup\Invoke-StartupCleanup.ps1|-Apply *') "apply, no preview ($call)"
    Assert-True ($call -like "*-TargetUser $($script:SimUserSid) *") 'the deployment user'
    Assert-True ($call -like "*-BackupRoot $(Join-Path $script:Paths.Root 'Startup\Backups')*") 'backups in the WDB data folder'
    $r = Read-WddJson $script:Paths.ReportJson
    $ids = @($r.integrationHooks | ForEach-Object { $_.id }) -join ','
    Assert-Equal $ids 'startMenuOrganizer,startupCleanup' 'organizer first, then startup cleanup'
    $h = @($r.integrationHooks | Where-Object { $_.id -eq 'startupCleanup' })[0]
    Assert-Equal "$($h.status) $($h.changed)" 'completed True' 'recorded'
    Assert-True ($h.summary -match '^14 startup entr\(ies\) found: 11 disabled, 1 already disabled, 2 essential kept') "summary ($($h.summary))"
    Assert-True ($h.message -match 'Settings > Apps > Startup') 'how to re-enable'
    Assert-True $script:Shortcuts.ContainsKey('WDB Startup Apps Cleanup') 'maintenance tool on the desktop'
}

Test-Scenario 'schema 18 startup re-check at the end: an app that turned itself back on is named in the final report (never changed silently)' {
    Initialize-Embedded | Out-Null
    $script:SimStartupReEnabled = @('Discord')
    Set-EngineResult 'windowsUpdate' 'Succeeded'
    Set-EngineResult 'applications' 'Succeeded'
    Assert-True ("$(Invoke-WddMonitor $script:Paths)" -like 'Completed:*') 'completed'
    Assert-Equal $script:StartupCalls.Count 2 'apply once, then one read-only preview'
    Assert-True ($script:StartupCalls[1] -like '*|-Preview *') 'the re-check is a preview'
    $r = Read-WddJson $script:Paths.ReportJson
    Assert-Equal "$($r.startupRecheck.status) $(@($r.startupRecheck.reEnabled) -join ',')" 'reEnabled Discord' 'named'
    Assert-True (@($r.remainingTasks) -match 'Startup: 1 ordinary application\(s\) start with Windows at the end of the deployment \(enabled again since the cleanup: Discord\)') 'follow-up'
}

Test-Scenario 'schema 18 startup cleanup: a refusal is reported, nothing claimed; off = not run' {
    Initialize-Embedded | Out-Null
    $script:SimStartupExit = 20
    $h = Invoke-WddStartupCleanupHook $script:Manifest $script:Paths (Get-State)
    Assert-True ($h.status -eq 'failed' -and $h.message -match 'did not change anything \(exit code 20') "refused ($($h.message))"
    $m = $script:Manifest; $saved = $m['startupCleanup']
    try { $m.Remove('startupCleanup'); $calls = $script:StartupCalls.Count; Assert-Equal (Invoke-WddStartupCleanupHook $m $script:Paths (Get-State)).status 'notConfigured' 'off'; Assert-Equal $script:StartupCalls.Count $calls 'not run' } finally { $m['startupCleanup'] = $saved }
}

Test-Scenario 'schema 17 Start Menu Organizer off: not run, recorded as off' {
    Initialize-Embedded | Out-Null
    $m = $script:Manifest
    $saved = $m['startMenu']
    try {
        $m.Remove('startMenu')
        $h = Invoke-WddStartMenuOrganizerHook $m $script:Paths (Get-State)
        Assert-Equal $h.status 'notConfigured' 'off'
        Assert-Equal $script:OrganizerCalls.Count 0 'not run'
    } finally { $m['startMenu'] = $saved }
}

Test-Scenario 'security last: the primary report is written before the security software is released' {
    $script:Fixture2 = Join-Path $Fixture 'security'
    $script:Manifest = Read-WddManifest (Join-Path $script:Fixture2 'usb\WindowsDeployment\deployment-manifest.json')
    $script:PrimaryCalls = New-Object System.Collections.Generic.List[string]
    function global:Write-WddPrimaryReport { param($Manifest, $Paths, $State, $Snapshot) $script:PrimaryCalls.Add("primary:$(@($Snapshot.stages).Count)"); return 'written' }
    try {
        $stage = Get-WddStage $script:Manifest 'security'
        $script:SimTasks["$($stage.task.path)$($stage.task.name)"] = $true
        $st = @{ stages = @{ security = @{ launchResult = 'Launched' } } }
        $snap = @{ stages = @(@{ id = 'windowsUpdate'; name = 'Windows Update'; state = 'Final'; status = 'Succeeded' }, @{ id = 'applications'; name = 'WinGet'; state = 'Final'; status = 'Succeeded' }, @{ id = 'security'; name = 'Security'; state = 'Pending'; status = '' }) }
        $r = Step-WddSecurityRelease $script:Manifest $script:Paths $st $snap 'NotRequired'
        Assert-Equal $r 'Released' 'released'
        Assert-Equal $script:PrimaryCalls.Count 1 'primary report first'
        Assert-True $st.stages.security.primaryReportUtc 'recorded'
    } finally { Remove-Item function:global:Write-WddPrimaryReport -ErrorAction SilentlyContinue }
}

Write-Output ''
Write-Output "Lifecycle: $script:Passed passed, $script:Failures failed."
if ($script:Failures) { exit 1 }
exit 0
