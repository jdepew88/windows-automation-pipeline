#Requires -Version 5.1
<#
.SYNOPSIS
    Deployment monitor: follows the stages, keeps status.json current and finishes the deployment.

.DESCRIPTION
    Runs as SYSTEM from \WindowsDeploymentBuilder\Deployment (registered by
    Initialize-Deployment.ps1) at startup and every monitorIntervalMinutes (5 for packages from
    orchestrator 1.2.0, 15 before), so it survives every restart. Each run is short and idempotent:

      1. Single instance (mutex shared with Initialize and Resume).
      2. Verifies the staged package against its manifest before doing anything else. A modified
         or missing file stops the deployment monitor (IntegrityFailed); nothing is executed.
      3. Reads what each engine wrote (result.json, status.json, its task) and writes
         <dataRoot>\Deployment\status.json. Completion markers are not trusted on their own:
         the final status always comes from result.json.
      4. Once the windowsUpdate stage is final, applies the ongoing update policy if the package
         carries one (Set-UpdatePolicy.ps1, Phase 4.3).
      5. When every enabled stage is final, or the deadline has passed, runs
         Complete-Deployment.ps1 (report, marker, event, cleanup).

    Orchestrator 1.2.0 (watchdog, startup reconciliation; the same monitor, not a second one):
      - Restart detection: a new boot is recorded as planned (an engine scheduled it: restart
        marker, a stage that was Rebooting or whose restart count grew) or unexpected, in the
        state (restarts) and the activity feed, and the deployment shows "recovering" while the
        unfinished stages are checked.
      - Bounded automatic recovery, at most autoRecoveries times per stage (2 by default):
          SYSTEM stage whose task is gone without a result  -> its installer runs again
                                                               (Invoke-WddLaunchStage, as Resume does)
          stage with no progress whose task is not running -> its task is started again
        A stage of the signed-in user is never started from SYSTEM: it is reported with what to do.
        When the budget is used up the stage stays Stalled and needs a technician; no loop.
      - Stage changes, recoveries and restarts go to the activity feed.
      - The progress window and LAN monitor tasks are registered again if they are missing.
    Engines keep their own single-instance guards, so a recovery never runs an engine twice.

    Orchestrator 1.3.0 (bare-metal review):
      - Restart coordination (Step-WddRestartCoordinator): a restart Windows still needs (servicing
        indicators, devices with code 14, applications that need one) is announced, then done
        when nothing installs, under the install lock, after saving the state; at most
        coordinatedRestarts per deployment, never twice in one boot.
      - The deployment finishes only after that restart: Windows Update is searched again
        (one more run of its stage when it offers more) and Device Manager is checked in the new
        boot.
      - Finalization never hangs: an error is logged and retried; after finalizeAttempts a
        minimal report ends the deployment with a follow-up.

    Phase 5: a damaged deployment.json is replaced by its last good copy; if neither is usable the
    monitor stops (StateCorrupt) instead of acting on a guess, and the recovery tool rebuilds it.
    status.json carries the machine-readable outcome (outcome, outcomeCode, outcomeDetail).

    Schema 12: every terminal exit (finished, minimal report, integrity failure, damaged state, no
    state) undoes the temporary deployment settings (DeploymentPower.ps1: original power plan back,
    deployment-only automatic sign-in off); status.json carries the power mode (power).
#>
[CmdletBinding()]
param()

$script:MonitorMain = $MyInvocation.InvocationName -ne '.'
. (Join-Path $PSScriptRoot '..\common\DeploymentCommon.ps1')
. (Join-Path $PSScriptRoot '..\finalization\Complete-Deployment.ps1')
# Orchestrator 1.2.0: the launch and task functions used by the watchdog (functions only when dot-sourced).
. (Join-Path $PSScriptRoot '..\bootstrap\Initialize-Deployment.ps1')

<#
    Records a new boot: planned when an engine scheduled it (restart marker of the previous boot, a
    stage that was Rebooting, or a stage whose restart count grew since the last run), otherwise
    unexpected. Returns the record, or $null when Windows has not restarted since the last run.
#>
function Step-WddRestartCheck {
    param([hashtable] $Paths, [hashtable] $State, [hashtable] $Manifest)
    try { $boot = Get-WddBootTime } catch { return $null }
    $prev = ConvertTo-WddDate $State['lastBootUtc']
    $State.lastBootUtc = $boot.ToString('o')
    if (-not $prev -or [Math]::Abs(($boot - $prev).TotalSeconds) -le 2) { return $null }
    $planned = $false; $by = ''; $reason = ''
    $m = Read-WddJson $Paths.RestartMarker
    if ($m -is [hashtable]) {
        $mb = ConvertTo-WddDate $m['bootTimeUtc']
        if ($mb -and [Math]::Abs(($mb - $prev).TotalSeconds) -le 2) { $planned = $true; $by = [string] $m['owner']; $reason = [string] $m['reason'] }
    }
    if (-not $planned -and (Get-Command Get-WddRestartRequests -ErrorAction SilentlyContinue)) {
        $all = Get-WddRestartRequests $Paths
        $req = @(@($all) | Where-Object { $_ -is [System.Collections.IDictionary] -and -not $_['valid'] } | Select-Object -First 1)
        if ($req.Count) { $planned = $true; $by = $req[0].owner; $reason = $req[0].reason }
    }
    $seen = $(if ($State['seenReboots'] -is [hashtable]) { $State['seenReboots'] } else { @{} })
    $phases = $(if ($State['seenPhases'] -is [hashtable]) { $State['seenPhases'] } else { @{} })
    foreach ($s in Get-WddEngineStages $Manifest) {
        if ($planned) { break }
        $st = Read-WddJson (Join-Path $Paths.Root $s.status)
        $now = $(if ($st -is [hashtable] -and $st.ContainsKey('reboots')) { [int] $st['reboots'] } else { 0 })
        if ($now -gt [int] $seen[$s.id] -or [string] $phases[$s.id] -in 'Rebooting', 'RebootDeferred') { $planned = $true; $by = $s.name; $reason = $(if ($st -is [hashtable]) { [string] $st['detail'] } else { '' }) }
    }
    $rec = [ordered]@{ bootUtc = $boot.ToString('o'); previousBootUtc = $prev.ToString('o'); detectedUtc = (Get-WddNow).ToString('o'); planned = $planned; by = $by; reason = $reason }
    $State.restarts = @(@(@($State['restarts']) | Where-Object { $_ }) + @($rec) | Select-Object -Last 50)
    $State.recoveringUntilUtc = (Get-WddNow).AddMinutes(10).ToString('o')
    # Schema 16: restart requests of the previous boot were satisfied by this restart.
    if (Get-Command Clear-WddStaleRestartRequests -ErrorAction SilentlyContinue) { Clear-WddStaleRestartRequests $Paths }
    $msg = $(if ($planned) { "Windows restarted (scheduled by $(if ($by) { $by } else { 'the deployment' })$(if ($reason) { ": $reason" })). Restoring deployment progress and checking unfinished tasks." }
             else { 'Windows restarted unexpectedly (the deployment had not scheduled a restart). Restoring deployment progress and checking unfinished tasks; interrupted operations are resumed or reported.' })
    Add-WddActivity $Paths $msg $(if ($planned) { 'info' } else { 'warning' })
    Write-WddEvent 3007 $msg $(if ($planned) { 'Information' } else { 'Warning' })
    return $rec
}

<# What the next restart check compares against: each stage's restart count and phase. #>
function Save-WddSeenStages {
    param([hashtable] $State, $Snapshot)
    $r = @{}; $p = @{}
    foreach ($s in @($Snapshot.stages)) { $r[$s.id] = [int] $s.reboots; $p[$s.id] = [string] $s.status }
    $State.seenReboots = $r; $State.seenPhases = $p
}

<#
    Bounded automatic recovery of stalled stages (see the description). Returns the number of
    recoveries attempted in this run.
#>
function Invoke-WddWatchdog {
    param([hashtable] $Manifest, [hashtable] $Paths, [hashtable] $State, $Snapshot)
    $o = $Manifest.failureHandling.orchestrator
    $max = $(if ($o -is [hashtable] -and $o.ContainsKey('autoRecoveries')) { [int] $o.autoRecoveries } else { 2 })
    $acted = 0
    foreach ($s in @($Snapshot.stages)) {
        if ($s.state -eq 'Final' -or -not $State.stages.ContainsKey($s.id)) { continue }
        $stage = Get-WddStage $Manifest $s.id
        $rec = $State.stages[$s.id]
        $action = $null; $why = ''
        if ($s.state -eq 'Stalled') { $action = 'Relaunch'; $why = 'its scheduled task is missing and it has no result' }
        elseif ($s.state -eq 'LaunchFailed' -and [string] $rec['message'] -notlike '*must be started by the signed-in user*') { $action = 'Relaunch'; $why = "it could not be started ($($rec['message']))" }
        elseif ($s.stale) {
            $info = Get-WddTaskInfo $stage.task.path $stage.task.name
            if ($info.Exists -and $info.State -ne 'Running') { $action = 'StartTask'; $why = "no progress for $($s.staleMinutes) minutes and its task is not running (last result 0x$('{0:X8}' -f ([int64] $info.LastResult -band 4294967295)))" }
            elseif ($info.Exists) {
                if (-not $rec['staleReported']) {
                    $rec.staleReported = $true
                    Add-WddActivity $Paths "$($s.name): no progress detected for $($s.staleMinutes) minutes while its task is still running. Waiting; technician attention may be required if this continues." 'warning'
                }
                continue
            }
        }
        if (-not $action) { if ($rec['staleReported'] -and -not $s.stale) { $rec.staleReported = $false }; continue }
        if ($stage.context -eq 'user') {
            # WinGet runs only as the signed-in user: never started from SYSTEM.
            if (-not $rec['userActionReported']) {
                $rec.userActionReported = $true
                $who = $(if ($rec['user']) { [string] $rec['user'] } else { 'the deployment user' })
                Add-WddActivity $Paths "$($s.name): $why. It must be restarted by $who`: sign in and run Resume-Deployment.ps1 -RestartStage $($s.id) as administrator. Technician attention required." 'error'
            }
            continue
        }
        $used = [int] $rec['autoRecoveries']
        if ($used -ge $max) {
            if (-not $rec['autoRecoveryExhausted']) {
                $rec.autoRecoveryExhausted = $true
                $msg = "$($s.name): $why. Automatic recovery was already attempted $max time(s). Technician attention required: see the log, then run Resume-Deployment.ps1 -RestartStage $($s.id)."
                Add-WddActivity $Paths $msg 'error'
                Write-WddEvent 3008 $msg 'Error'
            }
            continue
        }
        $rec.autoRecoveries = $used + 1
        $ok = $false; $err = ''
        if ($action -eq 'Relaunch') {
            $rec.launchResult = ''; $rec.attempts = 0
            $r = Invoke-WddLaunchStage $stage $Paths $State (Get-WddIdentity) ([int] $o.launchAttempts)
            $ok = $r.launchResult -eq 'Launched'
            if (-not $ok) { $err = [string] $r.message }
        } else {
            try { Start-WddTask $stage.task.path $stage.task.name; $ok = $true } catch { $err = $_.Exception.Message }
        }
        $State.recoveries = @(@($State['recoveries']) + @(@{ atUtc = (Get-WddNow).ToString('o'); by = 'monitor (automatic)'; action = "Automatic$action"; stage = $s.id; reason = $why
                                                            accepted = @(if ($ok) { "stage:$($s.id)" }); refused = @(if (-not $ok) { "stage:$($s.id)" }); attempt = $rec.autoRecoveries; message = $err }))
        $State.recoveringUntilUtc = (Get-WddNow).AddMinutes(10).ToString('o')
        $msg = "$($s.name): no progress ($why). Automatic recovery attempted ($(if ($action -eq 'Relaunch') { 'stage started again' } else { 'task started again' }), $($rec.autoRecoveries) of $max): $(if ($ok) { 'done; technician attention may be required if it still does not progress.' } else { "it failed: $err Technician attention may be required." })"
        Add-WddActivity $Paths $msg $(if ($ok) { 'warning' } else { 'error' })
        Write-WddEvent 3008 $msg $(if ($ok) { 'Warning' } else { 'Error' })
        $acted++
    }
    return $acted
}

<# One activity entry for every stage whose state or phase changed since the last run. #>
function Step-WddStageActivity {
    param([hashtable] $Paths, [hashtable] $State, $Snapshot)
    $seen = $(if ($State['seenStages'] -is [hashtable]) { $State['seenStages'] } else { @{} })
    foreach ($s in @($Snapshot.stages)) {
        $sig = "$($s.state)|$($s.status)"
        if ([string] $seen[$s.id] -eq $sig) { continue }
        $seen[$s.id] = $sig
        $level = $(if ($s.condition -eq 'blocked') { 'warning' } elseif ($s.state -eq 'Final') { $(if ($s.outcome -eq 'ok') { 'info' } elseif ($s.outcome -eq 'failed') { 'error' } else { 'warning' }) } else { 'info' })
        Add-WddActivity $Paths "$($s.name): $($s.activity)" $level
    }
    $State.seenStages = $seen
}

# ------------------------------------------------------------------------------------------------
# Orchestrator 1.3.0: restart coordination, update re-check, safe finalization
# ------------------------------------------------------------------------------------------------

# Stage phases during which a restart interrupts nothing (the engine is not working; it continues after the boot).
$script:RestartSafePhases = @('RebootDeferred', 'WaitingForRestart', 'WaitingForReboot', 'WaitingForLock', 'WaitingForNetwork', 'WaitingForUpdates', 'WaitingForDrivers', 'WaitingForApplications', 'Error', 'Monitoring', 'UpToDate')

function Get-WddOrchestratorLimit {
    param([hashtable] $Manifest, [string] $Name, [int] $Default)
    $o = $Manifest.failureHandling['orchestrator']
    if ($o -is [hashtable] -and $o.ContainsKey($Name) -and $null -ne $o[$Name]) { return [int] $o[$Name] }
    return $Default
}

<#
    Why Windows needs a restart now (empty: it does not): its own servicing indicators, devices
    whose driver needs a restart (Device Manager code 14) and applications that finished with
    "restart required". Device problems that a restart does not fix are not reasons.
#>
function Get-WddRestartNeed {
    param($Snapshot, [hashtable] $Paths)
    $reasons = @(Get-WddServicingRestart | Where-Object { $_ })
    try {
        $dev = @(Get-WddPnpDevices | Where-Object { $_ -is [System.Collections.IDictionary] -and [int] $_['problemCode'] -eq 14 })
        if ($dev.Count) { $reasons += "$($dev.Count) device(s) need a restart to finish installing their driver ($((@($dev | ForEach-Object { [string] $_['name'] }) | Select-Object -First 3) -join ', '))" }
    } catch { }
    # Schema 16: restart requests of the engines (valid in this boot only).
    $requested = $false
    if ($Paths) {
        $all = Get-WddRestartRequests $Paths
        foreach ($r in @(@($all) | Where-Object { $_ -is [System.Collections.IDictionary] -and $_['valid'] })) { $reasons += "$($r.owner) requested a restart$(if ($r.reason) { ": $($r.reason)" })"; $requested = $true }
    }
    foreach ($s in @($Snapshot.stages)) {
        if ($s.state -ne 'Final' -or $s.result -isnot [hashtable] -or -not $s.result.ContainsKey('packages')) { continue }
        $apps = @(@($s.result['packages']) | Where-Object { $_ -is [hashtable] -and [string] $_['status'] -eq 'RequiresRestart' })
        if ($apps.Count) { $reasons += "$($apps.Count) application(s) need a restart to finish ($((@($apps | ForEach-Object { [string] $_['name'] }) | Select-Object -First 3) -join ', '))" }
    }
    return @{ Required = ($reasons.Count -gt 0); Reasons = $reasons; Requested = $requested }
}

<#
    Restarts the computer when Windows needs it and nothing is being installed. The engines restart
    for themselves while they run; this covers what they cannot: a restart still required when a
    stage (or every stage) has finished, and a restart an engine had to defer.
      1. A restart is needed (Get-WddRestartNeed) and no engine has scheduled one in this boot.
      2. First sighting: announced (activity feed, progress window); the restart happens at the
         next run at the earliest, so an engine that is about to restart itself goes first.
      3. Blockers, re-checked at every run: a stage that is working (installing, downloading,
         scanning ...), the Windows Update installer busy, an MSI installation running, a stage
         task that would not resume after the boot, the install lock held by an engine.
      4. Then: install lock taken (and held through the warning), restart marker written, state
         saved, shutdown /r with a warning; the restart is recorded and expected at the next boot.
    Loop prevention: at most coordinatedRestarts per deployment, never twice in the same boot; when
    the limit is reached Windows' pending restart is reported for the technician instead.
    Returns the restart view status: NotRequired, EngineRestartScheduled, Announced, Blocked,
    Restarting, LimitReached, Failed.
#>
function Step-WddRestartCoordinator {
    param([hashtable] $Manifest, [hashtable] $Paths, [hashtable] $State, $Snapshot)
    $max = Get-WddOrchestratorLimit $Manifest 'coordinatedRestarts' 3
    $warn = Get-WddOrchestratorLimit $Manifest 'restartWarningSeconds' 120
    $rc = $(if ($State['restartCoordinator'] -is [hashtable]) { $State['restartCoordinator'] } else { @{ restarts = 0; status = 'NotRequired'; reasons = @(); blockers = @(); history = @() } })
    $State.restartCoordinator = $rc
    $boot = $(try { (Get-WddBootTime).ToString('o') } catch { '' })
    if ($rc['lastRestartBoot'] -and [string] $rc['lastRestartBoot'] -eq $boot -and $rc['status'] -eq 'Restarting') { return 'Restarting' }
    if ($Snapshot.restartPending) { $rc.status = 'EngineRestartScheduled'; $rc.message = 'An engine has scheduled a restart.'; return $rc.status }
    $need = Get-WddRestartNeed $Snapshot $Paths
    if (-not $need.Required) {
        if ($rc['status'] -in 'Announced', 'Blocked') { Add-WddActivity $Paths 'Windows no longer reports a pending restart; no restart is needed.' }
        $rc.status = 'NotRequired'; $rc.reasons = @(); $rc.blockers = @(); $rc.message = ''; $rc.pendingSinceUtc = $null
        return $rc.status
    }
    $rc.reasons = @($need.Reasons)
    # Schema 16: restarts an engine requested (each engine enforces its own maxReboots before asking)
    # have their own bound, requestedRestarts; coordinatedRestarts limits the restarts the monitor
    # decides on its own (Windows still pending after the stages).
    $reqMax = Get-WddOrchestratorLimit $Manifest 'requestedRestarts' 15
    $overLimit = $(if ($need.Requested) { [int] $rc['requestRestarts'] -ge $reqMax } else { [int] $rc['ownRestarts'] -ge $max -or ([int] $rc['restarts'] -ge $max -and -not $rc.ContainsKey('ownRestarts')) })
    if ($overLimit) {
        if ($need.Requested) { $max = $reqMax }
        if ($rc['status'] -ne 'LimitReached') {
            $rc.message = "Windows still needs a restart ($(@($need.Reasons) -join '; ')) after $max automatic restart(s); no further automatic restart (restart-loop protection). Restart the computer once by hand, then check the report."
            Add-WddActivity $Paths $rc.message 'error'
            Write-WddEvent 3010 $rc.message 'Error'
        }
        # Schema 16: engines waiting for their requested restart stop waiting (they report it as a follow-up).
        if ($need.Requested -and $Paths['RestartDeclined']) {
            $b = $(try { (Get-WddBootTime).ToString('o') } catch { '' })
            $d = Read-WddJson $Paths.RestartDeclined
            if ($d -isnot [hashtable] -or [string] $d['bootTimeUtc'] -ne $b) { try { Write-WddJson $Paths.RestartDeclined ([ordered]@{ declinedUtc = (Get-WddNow).ToString('o'); bootTimeUtc = $b; reason = "restart limit reached ($max)"; reasons = @($need.Reasons) }) } catch { } }
        }
        $rc.status = 'LimitReached'
        return $rc.status
    }
    $blockers = @()
    foreach ($s in @($Snapshot.stages)) {
        if ($s.state -eq 'Final') { continue }
        if ($s.state -eq 'Running' -and [string] $s.status -notin $script:RestartSafePhases) { $blockers += "$($s.name) is working ($($s.status))" }
        $stage = Get-WddStage $Manifest $s.id
        if ($stage -and $s.state -in 'Running', 'Pending' -and -not (Get-WddTask $stage.task.path $stage.task.name)) { $blockers += "the task of $($s.name) is missing, so it would not continue after the restart" }
        if ($s.state -in 'Stalled', 'LaunchFailed') { $blockers += "$($s.name) is $($s.state) and would not continue after the restart" }
    }
    $inst = Test-WddInstallerActive
    if ($inst) { $blockers += $inst }
    $now = Get-WddNow
    if ($rc['status'] -notin 'Announced', 'Blocked' -or -not $rc['pendingSinceUtc']) {
        $rc.pendingSinceUtc = $now.ToString('o'); $rc.status = 'Announced'; $rc.blockers = @($blockers)
        $rc.message = "Windows needs a restart: $(@($need.Reasons) -join '; '). The deployment restarts the computer automatically at its next check (in about $(Get-WddMonitorInterval $Manifest) minutes) when nothing is being installed."
        Add-WddActivity $Paths $rc.message
        return $rc.status
    }
    if ($blockers.Count) {
        $sig = ($blockers -join '|')
        if ([string] $rc['blockedBy'] -ne $sig) {
            $rc.blockedBy = $sig
            Add-WddActivity $Paths "A restart is needed but waits: $($blockers -join '; '). It happens automatically once this clears." 'warning'
        }
        $rc.status = 'Blocked'; $rc.blockers = @($blockers)
        $rc.message = "A restart is needed ($(@($need.Reasons) -join '; ')) but waits: $($blockers -join '; ')."
        return $rc.status
    }
    $lock = Enter-WddInstallLock $Paths
    if (-not $lock) {
        $rc.status = 'Blocked'; $rc.blockers = @('another installation holds the install lock')
        $rc.message = "A restart is needed ($(@($need.Reasons) -join '; ')) but an installation holds the install lock; it waits for it to finish."
        return $rc.status
    }
    try {
        $reason = "Windows needs a restart ($(@($need.Reasons) -join '; '))"
        $rc.restarts = [int] $rc['restarts'] + 1
        if ($need.Requested) { $rc.requestRestarts = [int] $rc['requestRestarts'] + 1; if (-not $rc.ContainsKey('ownRestarts')) { $rc.ownRestarts = 0 } } else { $rc.ownRestarts = [int] $rc['ownRestarts'] + 1 }
        $rc.status = 'Restarting'; $rc.blockers = @(); $rc.blockedBy = ''; $rc.lastRestartBoot = $boot; $rc.lastRestartUtc = $now.ToString('o'); $rc.pendingSinceUtc = $null
        $rc.history = @(@(@($rc['history']) | Where-Object { $_ }) + @([ordered]@{ atUtc = $now.ToString('o'); reasons = @($need.Reasons); restart = [int] $rc.restarts }) | Select-Object -Last 20)
        $rc.message = "$reason. Restarting the computer (automatic restart $($rc.restarts) of at most $max); the deployment continues after the restart."
        # Durable before anything else: the next boot is recognised as planned, the engines start nothing new.
        Set-WddRestartMarker $Paths $reason
        Save-WddState $Paths $State
        Add-WddActivity $Paths $rc.message
        Write-WddEvent 3009 $rc.message 'Information'
        Write-WddLog $rc.message 'WARN'
        Invoke-WddRestart $warn $reason
        Wait-WddRestart ($warn + 60)
    } catch {
        $rc.status = 'Failed'; $rc.message = "The automatic restart could not be started: $($_.Exception.Message) Restart the computer by hand."
        Add-WddActivity $Paths $rc.message 'error'
        Write-WddLog $rc.message 'ERROR'
        Remove-Item -LiteralPath $Paths.RestartMarker -Force -ErrorAction SilentlyContinue
    } finally {
        Exit-WddInstallLock $lock
    }
    return $rc.status
}

<#
    Schema 16: the Windows Update lifecycle (lifecycle = untilFinalization). The Windows Update stage
    stays open while the deployment runs (Monitoring between searches) and finishes only after a final
    search. The orchestrator owns the deployment lifecycle, so it tells the stage when the deployment
    enters finalization: once every other stage that does not wait for Windows Update is final
    (applications, Office ...; the security software and the opt-in driver engine come after it),
    it writes state\finalize-requested.json once. Closing a browser or the monitor window is never a
    signal. Returns '', Waiting, Requested or AlreadyRequested.
#>
function Step-WddFinalizationSignal {
    param([hashtable] $Manifest, [hashtable] $Paths, [hashtable] $State, $Snapshot, [switch] $DeadlineNear)
    $lc = $Manifest['updateLifecycle']
    if ($lc -isnot [hashtable] -or [string] $lc['lifecycle'] -ne 'untilFinalization') { return '' }
    $wu = @(@($Snapshot.stages) | Where-Object { $_.id -eq 'windowsUpdate' } | Select-Object -First 1)
    if (-not $wu.Count -or $wu[0].state -eq 'Final') { return '' }
    if ($State['finalizationRequestedUtc']) {
        if (-not (Test-Path -LiteralPath $Paths.FinalizeSignal)) { try { Write-WddJson $Paths.FinalizeSignal ([ordered]@{ requestedUtc = [string] $State['finalizationRequestedUtc']; by = 'orchestrator'; reason = [string] $State['finalizationReason'] }) } catch { } }
        return 'AlreadyRequested'
    }
    $after = @('windowsUpdate', 'security', 'drivers')
    $open = @(@($Snapshot.stages) | Where-Object { $_.id -notin $after -and $_.state -ne 'Final' })
    if ($open.Count -and -not $DeadlineNear) { return 'Waiting' }
    $reason = $(if ($open.Count) { "the deployment deadline is near ($(@($open | ForEach-Object { $_.name }) -join ', ') not final yet)" } else { 'the applications, Office and the other stages are final' })
    $now = (Get-WddNow).ToString('o')
    Write-WddJson $Paths.FinalizeSignal ([ordered]@{ requestedUtc = $now; by = 'orchestrator'; reason = $reason })
    $State.finalizationRequestedUtc = $now; $State.finalizationReason = $reason
    $msg = "The deployment is entering finalization ($reason): Windows Update runs its final search, installs what remains (drivers included, per the policy) and verifies."
    Add-WddActivity $Paths $msg
    Write-WddLog $msg
    # Start the Windows Update task now instead of waiting for its hourly trigger.
    $stage = Get-WddStage $Manifest 'windowsUpdate'
    if ($stage) { try { $info = Get-WddTaskInfo $stage.task.path $stage.task.name; if ($info.Exists -and $info.State -ne 'Running') { Start-WddTask $stage.task.path $stage.task.name } } catch { Write-WddLog "Windows Update task: $($_.Exception.Message)" 'WARN' } }
    return 'Requested'
}

<# Schema 16: what the Windows Update stage reports about its lifecycle (status.json), for the monitor and the report. #>
function Get-WddUpdateLifecycleView {
    param([hashtable] $Manifest, [hashtable] $Paths, [hashtable] $State)
    $lc = $Manifest['updateLifecycle']
    if ($lc -isnot [hashtable]) { return $null }
    $stage = Get-WddStage $Manifest 'windowsUpdate'
    $st = $(if ($stage -and $stage['status']) { Read-WddJson (Join-Path $Paths.Root $stage.status) } else { $null })
    $v = [ordered]@{ lifecycle = [string] $lc['lifecycle']; recheckIntervalHours = $lc['recheckIntervalHours']; ready = (Test-Path -LiteralPath $Paths.UpdatesReady)
                     finalizationRequestedUtc = $State['finalizationRequestedUtc']; state = $null; currentActivity = $null; lastSearchUtc = $null; lastSuccessfulSearchUtc = $null; nextSearchUtc = $null
                     lastProgressUtc = $null; pendingRestart = $null; finalVerification = $null; counts = $null }
    if ($st -is [hashtable]) {
        $v.state = $st['lifecycle']; $v.currentActivity = $st['currentActivity']
        foreach ($k in 'lastSearchUtc', 'lastSuccessfulSearchUtc', 'nextSearchUtc', 'lastProgressUtc', 'pendingRestart', 'finalVerification', 'counts') { if ($st.ContainsKey($k)) { $v[$k] = $st[$k] } }
    }
    return $v
}

<#
    Schema 15: releases the security-software stage (third-party real-time antivirus) once every other
    stage is final and no restart is announced or running. First the Windows settings of the end of
    the deployment (printers, optional features, Start; WindowsExperience.ps1), then the main
    deployment's stage results are saved (reports\main-deployment.json, never overwritten), then the
    task registered disabled at the first sign-in is enabled and started.
    Returns '', Waiting, WaitingForRestart, Released or Failed.
#>
function Step-WddSecurityRelease {
    param([hashtable] $Manifest, [hashtable] $Paths, [hashtable] $State, $Snapshot, [string] $Restart)
    $stage = Get-WddStage $Manifest 'security'
    if (-not $stage -or -not $State.stages.ContainsKey('security')) { return '' }
    $rec = $State.stages['security']
    if ([string] $rec['launchResult'] -ne 'Launched') { return '' }
    if ($rec['releasedUtc']) { return 'Released' }
    $others = @(@($Snapshot.stages) | Where-Object { $_.id -ne 'security' })
    if (@($others | Where-Object { $_.state -ne 'Final' }).Count) { return 'Waiting' }
    if ($Restart -notin 'NotRequired', 'LimitReached', 'Failed') { return 'WaitingForRestart' }
    if ($Manifest.ContainsKey('experience') -and $Manifest.experience -and -not $State['experience'] -and (Get-Command Invoke-WddWindowsExperience -ErrorAction SilentlyContinue)) {
        try { [void] (Invoke-WddWindowsExperience $Manifest $Paths $State); $State.experience['beforeSecurity'] = $true } catch { Write-WddLog "Windows settings before the security software: $($_.Exception.Message)" 'WARN' }
    }
    $now = (Get-WddNow).ToString('o')
    # Schema 18: device and graphics readiness and the final display scaling before the primary report and
    # the security software (the finalization re-checks the display for drift; it never fails the deployment).
    if (-not $rec['displayUtc'] -and $Manifest.ContainsKey('display') -and $Manifest.display -and (Get-Command Invoke-WddDisplayScaling -ErrorAction SilentlyContinue)) {
        try {
            $rd = $(if (Get-Command Get-WddDeviceReadiness -ErrorAction SilentlyContinue) { Get-WddDeviceReadiness $Paths } else { $null })
            $Snapshot.display = Invoke-WddDisplayScaling $Manifest $Paths $State $(if ($rd) { $rd.graphics } else { $null })
            $rec.displayUtc = $now
        } catch { Write-WddLog "Display scaling before the security software: $($_.Exception.Message)" 'WARN' }
    }
    # Schema 16: the primary deployment report (every result of the main deployment) is written and
    # kept before the security software can scan, quarantine or restart anything. Never overwritten.
    if (-not $rec['primaryReportUtc'] -and (Get-Command Write-WddPrimaryReport -ErrorAction SilentlyContinue)) {
        try { [void] (Write-WddPrimaryReport $Manifest $Paths $State $Snapshot); $rec.primaryReportUtc = $now }
        catch { Write-WddLog "Primary report before the security software: $($_.Exception.Message)" 'WARN'; Add-WddActivity $Paths "The primary deployment report could not be written before the security software: $($_.Exception.Message)" 'warning' }
    }
    $main = Join-Path $Paths.Root 'reports\main-deployment.json'
    if (-not (Test-Path -LiteralPath $main)) {
        try { Write-WddJson $main ([ordered]@{ packageId = $Manifest.packageId; savedUtc = $now; note = 'Stage results of the main deployment, saved before the security software was installed.'; stages = @($others | ForEach-Object { [ordered]@{ id = $_.id; name = $_.name; status = $_.status; outcome = $_.outcome; detail = $_.detail; reboots = $_.reboots } }) }) } catch { Write-WddLog "Main deployment results: $($_.Exception.Message)" 'WARN' }
    }
    try {
        Set-WddTaskEnabled $stage.task.path $stage.task.name $true
        Start-WddTask $stage.task.path $stage.task.name
    } catch {
        $rec.releaseError = $_.Exception.Message
        if (-not $rec['releaseErrorReported']) { $rec.releaseErrorReported = $true; Add-WddActivity $Paths "The security software could not be started: $($_.Exception.Message) Run Resume-Deployment.ps1 -RestartStage security as the deployment user." 'error' }
        return 'Failed'
    }
    $rec.releasedUtc = $now; $rec.launchedUtc = $now
    Add-WddActivity $Paths "The main deployment has finished; installing the security software last: $(@($stage['packages']) -join ', '). Microsoft Defender stays on until the product registers with Windows Security."
    Write-WddLog "Security software released ($(@($stage['packages']) -join ', '))."
    return 'Released'
}

<#
    After the stages have finished and Windows needs no further restart: a read-only Windows Update
    search under the deployment's own policy. Updates Windows offers only now (often after a
    restart) get one more run of the Windows Update stage (updateRechecks, 1 by default); after
    that, what is still offered is reported, never hidden behind "no updates remain".
    Deployment 6 refinement (Windows Update engine 2.5.0): the re-check stays one read-only search and
    never starts a full update cycle without a reason:
      - Only Microsoft Defender security intelligence (definition) updates offered: they are published
        several times a day and Windows installs them by itself; nothing is relaunched
        (DefinitionUpdatesOnly, informational, not a follow-up). Deployment 6 relaunched the whole
        stage (19.3 minutes) for one such update after the security software.
      - untilFinalization stage whose final verification already completed (result.json
        lifecycleMode untilFinalization, finalVerification Completed): report only, never relaunched
        (Remaining lists the other updates; definition updates are left out).
      - Otherwise (older singleRun results) as before: one more run for updates other than definitions.
    Returns Relaunched, NothingOffered, DefinitionUpdatesOnly, Remaining, CheckFailed or Skipped.
#>
function Step-WddUpdateRecheck {
    param([hashtable] $Manifest, [hashtable] $Paths, [hashtable] $State, $Snapshot)
    $wu = @(@($Snapshot.stages) | Where-Object { $_.id -eq 'windowsUpdate' } | Select-Object -First 1)
    if (-not $wu.Count -or $wu[0].state -ne 'Final' -or $wu[0].status -eq 'Offline') { return 'Skipped' }
    $rk = $(if ($State['updateRecheck'] -is [hashtable]) { $State['updateRecheck'] } else { @{ relaunches = 0; status = '' } })
    $State.updateRecheck = $rk
    # Once per final result of the stage: a relaunched stage that finishes again is checked again.
    $sig = "$($wu[0].status)|$($wu[0].updatedUtc)"
    if ([string] $rk['checkedFor'] -eq $sig) { return [string] $rk['status'] }
    $cfg = Read-WddJson (Join-Path $Paths.Root 'Updates\config.json')
    $list = $null
    try { $list = @(Get-WddOfferedUpdates $cfg | Where-Object { $_ -is [System.Collections.IDictionary] }) }
    catch {
        $rk.checkedFor = $sig; $rk.status = 'CheckFailed'; $rk.checkedUtc = (Get-WddNow).ToString('o'); $rk.message = "Windows Update could not be searched again: $($_.Exception.Message)"
        Add-WddActivity $Paths $rk.message 'warning'
        return $rk.status
    }
    $rk.checkedFor = $sig; $rk.checkedUtc = (Get-WddNow).ToString('o'); $rk.remaining = @($list)
    if (-not $list.Count) { $rk.status = 'NothingOffered'; $rk.message = 'Windows Update was searched again after the stages finished: nothing the deployment installs is offered.'; Add-WddActivity $Paths $rk.message; return $rk.status }
    # Deployment 6 refinement: definition updates never start another cycle; a completed final verification is reported, not repeated.
    $isDefinition = { param($u) [bool] $u['definition'] -or ([string] $u['title']) -match '(?i)Security Intelligence Update|Definition Update' }
    $definitions = @($list | Where-Object { & $isDefinition $_ })
    $rk.definitionUpdates = @($definitions | ForEach-Object { "$((@($_['kbs']) -join ',')) $($_['title'])".Trim() })
    $list = @($list | Where-Object { -not (& $isDefinition $_) })
    $rk.remaining = @($list)
    if (-not $list.Count) {
        $rk.status = 'DefinitionUpdatesOnly'
        $rk.message = "Windows Update was searched again after the stages finished: only Microsoft Defender security intelligence (definition) updates are offered ($(@($rk.definitionUpdates) -join '; ')). They are published several times a day and Windows installs them by itself, so the Windows Update stage is not run again."
        Add-WddActivity $Paths $rk.message
        return $rk.status
    }
    $names = (@($list | ForEach-Object { "$((@($_['kbs']) -join ',')) $($_['title'])".Trim() }) | Select-Object -First 5) -join '; '
    $res = $wu[0].result
    if ($res -is [System.Collections.IDictionary] -and [string] $res['lifecycleMode'] -eq 'untilFinalization' -and [string] $res['finalVerification'] -eq 'Completed') {
        $rk.status = 'Remaining'
        $rk.message = "Windows Update offers $($list.Count) update(s) the deployment would install ($names) after the Windows Update stage completed its final verification ($($res['finishedUtc'])); the stage is not run again (report only). Install them from Settings > Windows Update."
        Add-WddActivity $Paths $rk.message 'warning'
        return $rk.status
    }
    $max = Get-WddOrchestratorLimit $Manifest 'updateRechecks' 1
    $stage = Get-WddStage $Manifest 'windowsUpdate'
    if ([int] $rk['relaunches'] -lt $max -and $stage) {
        $rk.relaunches = [int] $rk['relaunches'] + 1
        $State.stages['windowsUpdate'] = @{ launchResult = ''; attempts = 0; launchedUtc = $null; exitCode = $null; message = "Run again: Windows Update offered $($list.Count) more update(s) after the stage finished."; user = 'SYSTEM' }
        $r = Invoke-WddLaunchStage $stage $Paths $State (Get-WddIdentity) ([int] $Manifest.failureHandling.orchestrator.launchAttempts)
        if ($r.launchResult -eq 'Launched') {
            $rk.status = 'Relaunched'
            $rk.message = "Windows Update offers $($list.Count) more update(s) ($names); the Windows Update stage runs once more ($($rk.relaunches) of $max)."
            Add-WddActivity $Paths $rk.message
            return $rk.status
        }
        Add-WddActivity $Paths "Windows Update offers $($list.Count) more update(s), but its stage could not be started again: $($r.message)" 'warning'
    }
    $rk.status = 'Remaining'
    $rk.message = "Windows Update still offers $($list.Count) update(s) the deployment would install ($names). Install them from Settings > Windows Update."
    Add-WddActivity $Paths $rk.message 'warning'
    return $rk.status
}

<#
    Finishes the deployment and never leaves it hanging: an error while writing the report is
    logged with its location and retried at the next run; after finalizeAttempts failures a minimal
    report is written and the deployment ends with a follow-up (the error is in the report).
#>
function Invoke-WddFinalize {
    param([hashtable] $Manifest, [hashtable] $Paths, [hashtable] $State, $Snapshot, [switch] $DeadlineReached)
    try {
        $overall = Complete-WddDeployment $Manifest $Paths $State $Snapshot -DeadlineReached:$DeadlineReached
        return "Completed:$overall"
    } catch {
        $err = $_
        $State.finalizeFailures = [int] $State['finalizeFailures'] + 1
        $State.lastFinalizeError = "$($err.Exception.Message) ($(@($err.ScriptStackTrace -split "`n")[0]))"
        Write-WddLog "Finishing the deployment failed ($($State.finalizeFailures)): $($err.Exception.Message)`r`n$($err.ScriptStackTrace)" 'ERROR'
        $max = Get-WddOrchestratorLimit $Manifest 'finalizeAttempts' 3
        if ([int] $State.finalizeFailures -lt $max) {
            Add-WddActivity $Paths "Writing the final report failed (attempt $($State.finalizeFailures) of $max): $($err.Exception.Message). Tried again at the next check." 'error'
            Save-WddState $Paths $State
            $Snapshot.finalizeError = $State.lastFinalizeError
            Set-WddSnapshotOutcome $Snapshot $State
            Write-WddJson $Paths.Status $Snapshot
            return 'FinalizeFailed'
        }
        $overall = Get-WddOverall $Snapshot.stages -DeadlineReached:$DeadlineReached
        if ($overall -eq 'Succeeded') { $overall = 'CompletedWithFollowUp' }
        # Schema 12: the deployment ends here too: original power plan back, deployment-only automatic sign-in off.
        $overrides = [ordered]@{ power = $null; autoLogon = $null }
        if (Get-Command Restore-WddTemporaryOverrides -ErrorAction SilentlyContinue) {
            try { [void] (Restore-WddTemporaryOverrides $Paths 'deployment ended with a minimal report') } catch { Write-WddLog "Temporary settings: $($_.Exception.Message)" 'WARN' }
            try { $overrides = Get-WddOverridesReport $Paths; $pv = Get-WddPowerView $Paths; if ($pv) { $Snapshot.power = $pv } } catch { }
        }
        $now = (Get-WddNow).ToString('o')
        $msg = "The final report could not be written after $max attempts ($($State.lastFinalizeError)); this minimal report lists the stage results. See $($Paths.Log)."
        $report = [ordered]@{ packageId = $Manifest.packageId; generatedUtc = $now; overall = $overall; reason = $msg; minimal = $true
                              stages = @(@($Snapshot.stages) | ForEach-Object { [ordered]@{ id = $_.id; name = $_.name; state = $_.state; status = $_.status; detail = $_.detail } }) }
        if ($overrides.power) { $report.power = $overrides.power }
        if ($overrides.autoLogon) { $report.autoLogon = $overrides.autoLogon }
        $extra = @(if ($overrides.power) { "Power plan: $($overrides.power.message) $($overrides.power.technicianAction)".Trim() }; if ($overrides.autoLogon) { "Automatic sign-in: $($overrides.autoLogon.status). $($overrides.autoLogon.message) $($overrides.autoLogon.technicianAction)".Trim() })
        try { Write-WddJson $Paths.ReportJson $report; [IO.File]::WriteAllText($Paths.ReportText, "Windows Deployment Builder - deployment report (minimal)`r`nOverall: $overall`r`n$msg`r`n" + ((@(@($report.stages) | ForEach-Object { "$($_.name): $($_.state) $($_.status) $($_.detail)" }) + $extra) -join "`r`n"), (New-Object System.Text.UTF8Encoding($true))) } catch { }
        Write-WddJson $Paths.Marker ([ordered]@{ status = $overall; finishedUtc = $now; report = $Paths.ReportJson })
        $State.status = 'Completed'; $State.overall = $overall; $State.completedUtc = $now; $State.message = $msg
        Save-WddState $Paths $State
        $Snapshot.deploymentState = 'Completed'; $Snapshot.overall = $overall
        Set-WddSnapshotOutcome $Snapshot $State
        Write-WddJson $Paths.Status $Snapshot
        Add-WddActivity $Paths "Deployment finished: $overall. $msg" 'error'
        Write-WddEvent 3105 $msg 'Error'
        try { Unregister-WddTask '\WindowsDeploymentBuilder\' 'Deployment'; Unregister-WddTask '\WindowsDeploymentBuilder\' 'Progress' } catch { }
        return "Completed:$overall"
    }
}

<#
    Schema 12: undoes the temporary deployment settings at a terminal exit of the monitor
    (DeploymentPower.ps1; idempotent, nothing to do for packages without them). Never throws.
#>
function Restore-WddMonitorOverrides {
    param([hashtable] $Paths, [string] $Reason)
    if (-not (Get-Command Restore-WddTemporaryOverrides -ErrorAction SilentlyContinue)) { return }
    try { [void] (Restore-WddTemporaryOverrides $Paths $Reason) } catch { Write-WddLog "Temporary settings: $($_.Exception.Message)" 'WARN' }
}

<# The progress window and LAN monitor tasks, registered again if they were removed while the deployment runs. #>
function Confirm-WddHelperTasks {
    param([hashtable] $Manifest, [hashtable] $Paths, [hashtable] $State)
    $user = [string] $State['initializedBy']
    $missing = (-not (Get-WddTask $script:ProgressTask.path $script:ProgressTask.name) -and $user -and $user -notmatch '(?i)^(NT AUTHORITY\\)?SYSTEM$') -or
               ((Get-WddMonitorConfig $Manifest) -and -not (Get-WddTask $script:StatusServerTask.path $script:StatusServerTask.name))
    if (-not $missing) { return }
    $problems = @(Register-WddHelperTasks $Manifest $Paths $user)
    Add-WddActivity $Paths $(if ($problems.Count) { "A helper task could not be registered again: $($problems -join '; ')" } else { 'The progress window and monitor tasks were registered again.' }) $(if ($problems.Count) { 'warning' } else { 'info' })
}

function Invoke-WddMonitor {
    param([hashtable] $Paths)
    Initialize-WddLogging $Paths
    $mutex = Enter-WddMutex 30
    if (-not $mutex) { Write-WddLog 'Monitor: another deployment process is running; skipping this run.'; return 'Busy' }
    try {
        $read = Read-WddDeploymentState $Paths
        $state = $read.State
        if ($read.Source -eq 'corrupt') {
            $msg = "The deployment state is damaged and its backup is unusable ($($read.Problem)). The monitor stopped; nothing is run. Run DeploymentRecovery.ps1 -Action Resume to rebuild it."
            Write-WddLog $msg 'ERROR'
            # Schema 12: nothing follows the deployment any more; its temporary settings are undone (Resume turns them on again).
            Restore-WddMonitorOverrides $Paths 'the deployment state is damaged; the monitor stopped'
            $snap = [ordered]@{ updatedUtc = (Get-WddNow).ToString('o'); deploymentState = 'StateCorrupt'; overall = 'Failed'; message = $msg }
            $pv = Get-WddPowerView $Paths
            if ($pv) { $snap.power = $pv }
            Set-WddSnapshotOutcome $snap $null $read.Problem
            Write-WddJson $Paths.Status $snap
            Write-WddEvent 3004 $msg 'Error'
            return 'StateCorrupt'
        }
        # Schema 12: temporary settings left behind by a deployment that is gone (orphaned) are undone.
        if (-not $state) { Write-WddLog 'Monitor: no deployment state; nothing to follow.' 'WARN'; Restore-WddMonitorOverrides $Paths 'no deployment state (orphaned)'; return 'NoState' }
        if ($state.status -eq 'Completed') { Restore-WddMonitorOverrides $Paths 'deployment already finished'; Unregister-WddTask '\WindowsDeploymentBuilder\' 'Deployment'; return 'AlreadyCompleted' }
        if ($state.status -eq 'IntegrityFailed') { Restore-WddMonitorOverrides $Paths 'the staged package failed its integrity check; the monitor stopped'; return 'IntegrityFailed' }

        $manifestPath = Join-Path $Paths.Package 'deployment-manifest.json'
        try { $manifest = Read-WddManifest $manifestPath } catch { $manifest = $null; $err = $_.Exception.Message }
        $check = if ($manifest) { Test-WddFiles $Paths.Package $manifest 'Text' @($state.stagedFiles) } else { @{ Ok = $false; Missing = @('deployment-manifest.json'); Mismatched = @() } }
        if (-not $check.Ok -or ($manifest -and $manifest.packageId -ne $state.packageId)) {
            $state.status = 'IntegrityFailed'
            $state.message = "The staged package was modified or is incomplete ($($check.Missing.Count) missing, $($check.Mismatched.Count) modified). The monitor stopped; nothing more is run by it."
            Save-WddState $Paths $state
            Write-WddLog $state.message 'ERROR'
            foreach ($m in @($check.Missing) + @($check.Mismatched)) { Write-WddLog "  $m" 'ERROR' }
            Restore-WddMonitorOverrides $Paths 'the staged package failed its integrity check; the monitor stopped'
            $snap = [ordered]@{ packageId = $state.packageId; updatedUtc = (Get-WddNow).ToString('o'); deploymentState = 'IntegrityFailed'; overall = 'Failed'; message = $state.message }
            $pv = Get-WddPowerView $Paths
            if ($pv) { $snap.power = $pv }
            Set-WddSnapshotOutcome $snap $state
            Write-WddJson $Paths.Status $snap
            Write-WddEvent 3003 $state.message 'Error'
            return 'IntegrityFailed'
        }

        $state.monitorRuns = [int] $state.monitorRuns + 1
        $state.lastMonitorUtc = (Get-WddNow).ToString('o')
        Limit-WddActivity $Paths
        # Orchestrator 1.2.0: restart detection, bounded recovery, activity feed, helper tasks.
        [void] (Step-WddRestartCheck $Paths $state $manifest)
        $snapshot = Get-WddSnapshot $manifest $Paths $state
        if ((Invoke-WddWatchdog $manifest $Paths $state $snapshot) -gt 0) { $snapshot = Get-WddSnapshot $manifest $Paths $state }
        Step-WddStageActivity $Paths $state $snapshot
        Save-WddSeenStages $state $snapshot
        if (-not $snapshot.allFinal) { try { Confirm-WddHelperTasks $manifest $Paths $state } catch { Write-WddLog "Helper tasks: $($_.Exception.Message)" 'WARN' } }
        # Phase 4.3: the ongoing update policy, once the initial Windows Update stage is final.
        if (Get-Command Step-WddUpdatePolicy -ErrorAction SilentlyContinue) {
            $policy = Step-WddUpdatePolicy $manifest $Paths $state $snapshot
            if ($policy) { $snapshot.updatePolicy = $policy }
        }
        $deadline = ConvertTo-WddDate $state.deadlineUtc
        $deadlineReached = [bool] ($deadline -and (Get-WddNow) -ge $deadline)
        # Schema 16: tell the Windows Update lifecycle when the deployment enters finalization (also
        # 3 hours before the deadline, so the final search still fits).
        # At the deadline itself too: a Windows Update stage never told to finish would keep its task.
        & {
            $near = [bool] ($deadline -and (Get-WddNow) -ge $deadline.AddHours(-3))
            try { $fin = Step-WddFinalizationSignal $manifest $Paths $state $snapshot -DeadlineNear:$near; if ($fin) { $snapshot.finalization = $fin } } catch { Write-WddLog "Finalization signal: $($_.Exception.Message)" 'WARN' }
        }
        try { $ul = Get-WddUpdateLifecycleView $manifest $Paths $state; if ($ul) { $snapshot.updateLifecycle = $ul } } catch { }
        # Orchestrator 1.3.0: a restart Windows needs, before finishing and whenever no stage is working.
        $restart = 'NotRequired'
        if (-not $deadlineReached) {
            try { $restart = Step-WddRestartCoordinator $manifest $Paths $state $snapshot } catch { Write-WddLog "Restart coordination: $($_.Exception.Message)" 'WARN' }
            $snapshot.restart = Get-WddRestartView $state
        }
        # After the stages and any restart: Windows Update is searched again (one more run if it offers more).
        $recheck = ''
        if ($snapshot.allFinal -and $restart -in 'NotRequired', 'LimitReached', 'Failed') {
            try { $recheck = Step-WddUpdateRecheck $manifest $Paths $state $snapshot } catch { Write-WddLog "Windows Update re-check: $($_.Exception.Message)" 'WARN' }
            if ($recheck -eq 'Relaunched') { $snapshot = Get-WddSnapshot $manifest $Paths $state }
        }
        # Schema 15: the security software, last: released once everything else is final and no restart waits.
        $security = ''
        if (-not $snapshot.allFinal -and -not $deadlineReached) {
            try { $security = Step-WddSecurityRelease $manifest $Paths $state $snapshot $restart } catch { Write-WddLog "Security software: $($_.Exception.Message)" 'WARN' }
            if ($security -eq 'Released') { $snapshot = Get-WddSnapshot $manifest $Paths $state }
        }
        Set-WddSnapshotOutcome $snapshot $state
        $snapshot.condition = Get-WddCondition $snapshot $state
        Save-WddState $Paths $state
        Write-WddJson $Paths.Status $snapshot
        $summary = (@($snapshot.stages) | ForEach-Object { "$($_.id)=$($_.state)$(if ($_.status) { "/$($_.status)" })" }) -join ', '
        Write-WddLog "Monitor run $($state.monitorRuns): $summary; restart: $restart$(if ($recheck) { "; update re-check: $recheck" })"

        if ($snapshot.allFinal) {
            # Finished only when no restart is still to be done (a blocked one waits at most restartWaitMinutes).
            $hold = $restart -in 'Announced', 'Restarting', 'EngineRestartScheduled'
            if ($restart -eq 'Blocked') {
                $since = ConvertTo-WddDate $state.restartCoordinator['pendingSinceUtc']
                $hold = -not $since -or ((Get-WddNow) - $since).TotalMinutes -lt (Get-WddOrchestratorLimit $manifest 'restartWaitMinutes' 120)
            }
            if ($hold) { return 'WaitingForRestart' }
            # Schema 9: the optional activation stage, last, once (never holds the deployment).
            if (Get-Command Step-WddActivation -ErrorAction SilentlyContinue) {
                try { [void] (Step-WddActivation $manifest $Paths $state $snapshot $restart); $snapshot.activation = Get-WddActivationView $manifest $state } catch { Write-WddLog "Activation: $($_.Exception.Message)" 'WARN' }
            }
            return (Invoke-WddFinalize $manifest $Paths $state $snapshot)
        }
        if ($deadlineReached) {
            Write-WddLog "Deadline $($state.deadlineUtc) reached with unfinished stages." 'WARN'
            return (Invoke-WddFinalize $manifest $Paths $state $snapshot -DeadlineReached)
        }
        return 'InProgress'
    } finally {
        Exit-WddMutex $mutex
    }
}

if ($script:MonitorMain) {
    # The monitor lives in <dataRoot>\Package\scripts\orchestrator; dataRoot comes from the manifest.
    $package = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
    $manifest = Read-WddManifest (Join-Path $package 'deployment-manifest.json')
    $outcome = Invoke-WddMonitor (Get-WddPaths $manifest.dataRoot)
    Write-Output $outcome
    if ($outcome -in 'IntegrityFailed', 'StateCorrupt') { exit 1 }
    exit 0
}
