#Requires -Version 5.1
<#
.SYNOPSIS
    Shows the deployment progress in the console (read-only; no elevation needed).

.DESCRIPTION
    Reads the deployment state and what each engine wrote, live (it does not wait for the monitor):
    current stage, what each stage is doing and why it waits, when it last made progress, the
    application being installed, applications remaining, pending restart, recent activity
    (restarts, retries, failures, recoveries), whether a person needs to act, and the address of
    the LAN monitor when the package enables it.

    Orchestrator 1.3.0: the window runs without elevation and cannot see the SYSTEM tasks, so it
    never reports a task as missing itself (the SYSTEM monitor's own view is used); it shows the
    restart Windows still needs and when the monitor last ran (overdue: needs attention).

    -Watch refreshes every 7 seconds until the deployment has finished. Orchestrator 1.2.0: the
    task \WindowsDeploymentBuilder\Progress opens it with -Watch -AutoStarted at every sign-in of
    the deployment user while the deployment runs. Only one window runs per session (a second one
    exits at once). It is a viewer: closing it never affects the deployment, and it stops opening
    once the deployment has finished (the task is removed then; -AutoStarted also exits at once
    when the deployment is already complete).

    Phase 9: when the deployment verifies itself and its configuration asks for it, the watching
    window opens the technician health report once, when verification has written it (never at a
    later sign-in).
#>
[CmdletBinding()]
param(
    [switch] $Watch,
    [int] $IntervalSeconds = 7,
    [switch] $AutoStarted
)

$script:ShowMain = $MyInvocation.InvocationName -ne '.'
$script:ShowArgs = @{ Watch = [bool] $Watch; Interval = [Math]::Max(2, $IntervalSeconds); AutoStarted = [bool] $AutoStarted }
. (Join-Path $PSScriptRoot '..\common\DeploymentCommon.ps1')

$script:ProgressMutexName = 'Local\WindowsDeploymentBuilder-Progress'
$script:ConditionText = @{ active = 'Working'; waiting = 'Waiting'; idle = 'Idle'; blocked = 'NEEDS ATTENTION'; finished = 'Finished' }

<# The LAN monitor's address and token as the status server wrote them (state\monitor.json), or $null. #>
function Get-WddMonitorInfo {
    param([hashtable] $Paths)
    if (-not $Paths.ContainsKey('MonitorInfo')) { return $null }
    $m = Read-WddJson $Paths.MonitorInfo
    if ($m -is [hashtable] -and $m['token'] -and $m['port']) { return $m }
    return $null
}

<# Lines describing how to reach the LAN monitor (empty when the package has none). #>
function Format-WddMonitorLines {
    param([hashtable] $Manifest, [hashtable] $Paths)
    $l = @()
    if (-not $Manifest.ContainsKey('monitor') -or $Manifest.monitor -isnot [hashtable] -or -not $Manifest.monitor['enabled']) { return }
    $m = Get-WddMonitorInfo $Paths
    if (-not $m) { return 'Monitor        : starting (the address appears here once it runs)' }
    if ([string] $m['mode'] -in 'stopped', 'error') { return "Monitor        : $($m['mode']). $($m['message'])" }
    $fragment = "/#t=$($m['token'])"
    $lan = @(@($m['urls']) | Where-Object { $_ -and $_ -notmatch '127\.0\.0\.1|localhost' })
    if ($m['lanAccess'] -and $lan.Count) {
        $l += "Monitor        : $($lan[0])$fragment"
        foreach ($u in @($lan | Select-Object -Skip 1)) { $l += "                 $u$fragment" }
        $l += '                 Open it in a browser on another computer, phone or tablet on this network (read-only).'
    } else {
        $l += "Monitor        : http://127.0.0.1:$($m['port'])$fragment  (this computer only)"
    }
    if ($m['message']) { $l += "                 $($m['message'])" }
    return $l
}

<#
    Spec 24: what an application-engine stage (applications, or the security software installed last)
    is doing now, from evidence only: the engine phase and its installation audit. Same mapping as
    Get-WddApplicationActivity in DeploymentStatusServer.ps1 (the monitor is not in every package);
    Monitor.Tests.ps1 checks that both agree.
#>
$script:WddShowPhaseActivity = @{
    Starting = 'Preparing WinGet (App Installer, sources and package information)'; Preparing = 'Preparing WinGet (App Installer, sources and package information)'
    WaitingForUpdates = 'Waiting for Windows Update to finish'; WaitingForDrivers = 'Waiting for the driver stage to finish'; WaitingForApplications = 'Waiting for the main deployment to finish'
    WaitingForNetwork = 'Waiting for a network connection'; WaitingForLock = 'Waiting for the installation lock (another installation is running)'
    WaitingForRetry = 'Waiting before retrying a temporary failure'; RebootDeferred = 'Waiting for a required restart (after the current installation)'
    WaitingForRestart = 'Waiting for a required restart'; WaitingForReboot = 'Waiting for a required restart'; Rebooting = 'Restarting Windows; the deployment continues after the restart'
    RestoringSettings = 'Restoring application settings'; Error = 'The engine hit an unexpected error and tries again at its next run'
}
function Get-WddShowAppActivity {
    param($Stage, $Audit)
    if (-not $Stage) { return 'Not part of this deployment' }
    $phase = [string] $Stage.status
    if ([string] $Stage.state -eq 'Final') {
        $np = $(if ($Stage.result -is [System.Collections.IDictionary] -and $Stage.result['counts'] -is [System.Collections.IDictionary]) { [int] $Stage.result['counts']['requiresInteraction'] } else { 0 })
        if ($np -gt 0) { return "Finished; $np application(s) need a person (see the follow-up list)" }
        return 'Finished'
    }
    $pk = @(if ($Audit) { @($Audit.packages) })
    $installing = @($pk | Where-Object { [string] $_.phase -eq 'Installing' } | Select-Object -First 1)
    $downloading = @($pk | Where-Object { [string] $_.download.status -eq 'Downloading' }).Count
    $verifying = @($pk | Where-Object { [string] $_.phase -eq 'Verification pending' }).Count
    $current = $(if ($installing.Count) { [string] $installing[0].name } elseif ($Stage.current) { [string] $Stage.current } else { '' })
    if ($phase -eq 'Installing') {
        if ($current) { return "Installing $current" }
        if ($verifying) { return "Verifying installed applications ($verifying waiting for evidence)" }
        if ($downloading) { return "Downloading installers ($downloading running; each SHA-256 is checked when its download completes)" }
        return 'Installing applications'
    }
    if ($script:WddShowPhaseActivity.ContainsKey($phase)) { return $script:WddShowPhaseActivity[$phase] }
    $counts = $(if ($Stage.counts -is [System.Collections.IDictionary]) { $Stage.counts } else { @{} })
    if ([int] $counts['needsPerson'] -gt 0 -and -not $current) { return "$([int] $counts['needsPerson']) application(s) need a person" }
    if (-not $phase) { if ($Stage.waitingReason) { return [string] $Stage.waitingReason } elseif ($Stage.activity) { return [string] $Stage.activity } else { return 'Not started yet' } }
    if ($downloading) { return "Downloading installers ($downloading running)" }
    if ($Stage.activity) { return [string] $Stage.activity }
    return $phase
}

<# Spec 25: the real report files (same list and ids as the LAN monitor's Get-WddReportFileList). #>
function Get-WddShowReportFiles {
    param([hashtable] $Paths)
    $root = [string] $Paths.Root
    $fixed = @(
        @('Deployment report (text)', $Paths.ReportText), @('Deployment report (JSON)', $Paths.ReportJson),
        @('Application installation audit (text)', $Paths.AppAuditText), @('Application installation audit (JSON)', $Paths.AppAudit),
        @('Security software audit (text)', (Join-Path $root 'Security\Applications\audit.txt')), @('Security software audit (JSON)', (Join-Path $root 'Security\Applications\audit.json')),
        @('Windows Update results (JSON)', (Join-Path $root 'Updates\result.json')), @('Health verification (JSON)', (Join-Path $root 'reports\health\deployment-health.json'))
    )
    $out = @()
    $seen = @{}
    foreach ($x in $fixed) { if (-not $x[1]) { continue }; $seen[([string] $x[1]).ToLowerInvariant()] = $true; if (Test-Path -LiteralPath $x[1] -PathType Leaf) { $out += , @{ label = $x[0]; path = [string] $x[1] } } }
    if ($Paths['Reports'] -and (Test-Path -LiteralPath $Paths.Reports -PathType Container)) {
        foreach ($fi in @(Get-ChildItem -LiteralPath $Paths.Reports -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^[A-Za-z0-9._-]{1,80}\.(json|txt)$' } | Sort-Object Name | Select-Object -First 30)) {
            if (-not $seen.ContainsKey($fi.FullName.ToLowerInvariant())) { $out += , @{ label = "Report $($fi.Name)"; path = $fi.FullName } }
        }
    }
    return $out
}

function Format-WddStatus {
    param([hashtable] $Manifest, [hashtable] $Paths, [hashtable] $State)
    $s = Get-WddSnapshot $Manifest $Paths $State
    $l = New-Object System.Collections.Generic.List[string]
    $l.Add('Windows Deployment Builder - deployment progress')
    $l.Add('================================================')
    $overall = if ($State -and $State.status -eq 'Completed') { "Finished: $($State.overall)" } elseif ($State) { $State.status } else { 'Not started' }
    $cond = $(if ($s.Contains('condition')) { [string] $s.condition } else { '' })
    $l.Add("Deployment     : $overall$(if ($cond -and $cond -ne 'complete') { " ($cond)" })")
    $l.Add("Outcome        : $($s.outcome) (code $($s.outcomeCode)) $($s.outcomeDetail)")
    if ($State -and $State.message) { $l.Add("                 $($State.message)") }
    if ($State) { $l.Add("Started (UTC)  : $($State.initializedUtc)   deadline: $($State.deadlineUtc)") }
    $l.Add("Current stage  : $(if ($s.currentStage) { $s.currentStage } else { '-' })")
    # Orchestrator 1.4.0: what is happening now (the same lines as the LAN monitor), timestamped, with
    # how long the current phase has lasted. Windows Update and downloads running together get a line each.
    $now = @(Get-WddActivityLines $s $State)
    if ($now.Count) {
        $l.Add('')
        $l.Add('NOW')
        $tag = @{ working = '>>'; waiting = '..'; stalled = '!! STALLED'; attention = '!!'; done = 'OK' }
        foreach ($a in $now) {
            $t = ConvertTo-WddDate $a.atUtc
            $for = $(if ($a.sinceUtc -and $a.kind -ne 'done' -and (ConvertTo-WddDate $a.sinceUtc)) { " (for $([int] ((Get-WddNow) - (ConvertTo-WddDate $a.sinceUtc)).TotalMinutes) min)" } else { '' })
            $l.Add(('  {0}  {1,-2} {2}{3}' -f $(if ($t) { $t.ToLocalTime().ToString('HH:mm:ss') } else { '        ' }), $tag[[string] $a.kind], $a.text, $for))
        }
        $l.Add('')
    }
    $l.Add("Last activity  : $(if ($s.Contains('lastActivityUtc') -and $s.lastActivityUtc) { "$(Format-WddAge $s.lastActivityUtc) ($($s.lastActivityUtc))" } else { 'none reported yet' })")
    # Orchestrator 1.3.0: the restart Windows needs, and whether the SYSTEM monitor still runs.
    $rv = $(if ($s.Contains('restart')) { $s.restart } else { $null })
    if ($rv -and $rv.status -in 'Announced', 'Blocked', 'Restarting', 'LimitReached', 'Failed') { $l.Add("Restart        : $($rv.status). $($rv.message)") }
    else { $l.Add("Restart pending: $(if ($s.restartPending) { 'yes (a restart has been scheduled)' } else { 'no' })") }
    if ($s.Contains('monitorLastRunUtc') -and $State -and $State.status -ne 'Completed') {
        $l.Add("Monitor checks : $(if ($s.monitorLastRunUtc) { "last $(Format-WddAge $s.monitorLastRunUtc)" } else { 'not run yet' }), every $(Get-WddMonitorInterval $Manifest) min$(if ($s.monitorOverdue) { ' - OVERDUE (see NEEDS ATTENTION)' })")
    }
    # Schema 12: the temporary deployment power mode, and how it was restored.
    if ($s.Contains('power') -and $s.power) { $l.Add("Power          : $($s.power.text)$(if ($s.power.technicianAction) { " $($s.power.technicianAction)" })") }
    if ($script:WddTaskVisibility -eq 'Limited') { $l.Add('Task view      : this window runs without administrator rights, so task problems are taken from the deployment monitor.') }
    # Schema 9: activation, reported apart from the installation results (never a key).
    if ($s.Contains('activation') -and $s.activation) {
        $l.Add("Activation     : Windows $($s.activation['windows']['status']); Office $($s.activation['office']['status'])")
        foreach ($k in 'windows', 'office') { $e = $s.activation[$k]; if ($e -and [string] $e['status'] -notin 'NotRequested', 'Waiting') { $l.Add("  $($k.PadRight(13)): $($e['message'])") } }
    }
    if ($s.Contains('recovering') -and $s.recovering) { $l.Add('Recovering     : Windows restarted or a stage was recovered; unfinished tasks are being checked.') }
    foreach ($m in Format-WddMonitorLines $Manifest $Paths) { $l.Add($m) }
    $l.Add('')
    $l.Add(('{0,-22} {1,-16} {2}' -f 'Stage', 'State', 'What is happening'))
    foreach ($st in @($s.stages)) {
        $c = $(if ($st.Contains('condition') -and $script:ConditionText.ContainsKey([string] $st.condition)) { $script:ConditionText[[string] $st.condition] } else { $st.state })
        $what = $(if ($st.Contains('activity') -and $st.activity) { $st.activity } else { "$($st.status) $($st.detail)".Trim() })
        $l.Add(('{0,-22} {1,-16} {2}' -f $st.name, $c, $what))
        if ($st.id -in 'applications', 'security') {
            # Spec 24: what the stage does now, the downloads running apart from the installation, and what prefetching gained.
            $auditFile = $(if ($st.id -eq 'security') { Join-Path $Paths.Root 'Security\Applications\audit.json' } else { $Paths.AppAudit })
            $audit = $null
            if ($st.state -ne 'Final') { try { $audit = Get-WddApplicationAudit @{ AppAudit = $auditFile } } catch { $audit = $null } }
            $l.Add("  now: $(Get-WddShowAppActivity $st $audit)")
            $dls = @(if ($audit) { @($audit.packages) | Where-Object { [string] $_.download.status -eq 'Downloading' } | Select-Object -First 5 })
            if ($dls.Count) { $l.Add("  downloading now (apart from the installation): $((@($dls | ForEach-Object { $_.name })) -join ', ')") }
            $ahead = @(if ($audit) { @($audit.packages) | Where-Object { [string] $_.phase -eq 'Hash verified, waiting for installation' } }).Count
            if ($ahead) { $l.Add("  ready: $ahead verified download(s) waiting for their installation (prefetched)") }
            # Application engine 1.9.0: the plain summary first ("Installing applications - 80 of 160").
            if ($st.Contains('counts') -and $st.counts.Contains('breakdown') -and $st.counts['breakdown'] -is [System.Collections.IDictionary] -and [int] $st.counts['breakdown']['total']) {
                $hb = $st.counts['breakdown']
                $open = [int] $hb['pending'] + [int] $hb['installing'] + [int] $hb['waitingDependency']
                $pos = [Math]::Min([int] $hb['total'], [int] $hb['total'] - $open + $(if ([int] $hb['installing']) { 1 } else { 0 }))
                $l.Add("  $(if ($st.current) { 'Installing applications' } else { 'Applications' }) - $pos of $([int] $hb['total']): current $(if ($st.current) { $st.current } else { '-' }); verified $([int] $hb['installed']), failed $([int] $hb['failed']), waiting $([int] $hb['pending'] + [int] $hb['waitingDependency'])")
            }
            if ($st.current) { $l.Add("  installing now: $($st.current) (progress unavailable: WinGet does not report it)") }
            if ($null -ne $st.total -and [int] $st.total -gt 0) { $l.Add("  applications: $($st.done) of $($st.total) done, $([int] $st.total - [int] $st.done) remaining$(if ($st.Contains('counts') -and $st.counts.Contains('failed') -and [int] $st.counts.failed) { ", $($st.counts.failed) failed" })") }
            # Application engine 1.7.0: the groups add up to the number of applications.
            if ($st.Contains('counts') -and $st.counts.Contains('breakdown') -and $st.counts['breakdown'] -is [System.Collections.IDictionary]) {
                $b = $st.counts['breakdown']
                $parts = @(foreach ($k in @(@('installed', 'verified'), @('installing', 'installing'), @('pending', 'pending'), @('waitingDependency', 'waiting for another stage'), @('pendingRestart', 'after a restart'), @('unverified', 'not verified yet'), @('skipped', 'skipped'), @('failed', 'failed'), @('needsPerson', 'need a person'), @('notAttempted', 'not attempted (runtime limit)'))) { if ($b.Contains($k[0]) -and [int] $b[$k[0]]) { "$([int] $b[$k[0]]) $($k[1])" } })
                if ($parts.Count) { $l.Add("  $($parts -join ', ')") }
            }
            # Application engine 1.8.0: downloads apart from installations, and the runtime budget (active work only).
            if ($st.Contains('counts') -and $st.counts.Contains('pipeline') -and $st.counts['pipeline'] -is [System.Collections.IDictionary]) {
                $pl = $st.counts['pipeline']
                if ([int] $pl['downloading'] -or [int] $pl['downloaded'] -or [int] $pl['fromCache']) {
                    $l.Add("  downloads: $([int] $pl['downloading']) running, $([int] $pl['downloaded']) verified and waiting$(if ([int64] $pl['downloadedBytes']) { " ($([Math]::Round([int64] $pl['downloadedBytes'] / 1MB)) MB)" }); installed with the verified download $([int] $pl['fromCache']), downloaded by WinGet $([int] $pl['online'])")
                }
                if ([string] $pl['downloadBlocked']) { $l.Add("  downloads paused: $($pl['downloadBlocked'])") }
            }
            if ($st.Contains('counts') -and $st.counts.Contains('runtime') -and $st.counts['runtime'] -is [System.Collections.IDictionary] -and $st.counts['runtime']['limitMinutes']) {
                $rt = $st.counts['runtime']
                $l.Add("  runtime: $([Math]::Round([double] $rt['usedMinutes'])) of $([Math]::Round([double] $rt['limitMinutes'])) min of active work used$(if ($rt['deadlineReachedUtc']) { ' (limit reached: the rest is not attempted, retry it with the recovery tool)' })")
            }
        }
        if ($st.Contains('lastError') -and $st.lastError -and $st.state -ne 'Final') { $l.Add("  last problem ($(Format-WddAge $st.lastErrorUtc)): $($st.lastError)") }
        if ($st.reboots) { $l.Add("  restarts so far: $($st.reboots)") }
        if ($st.outstanding) { $l.Add("  outstanding operations: $($st.outstanding) (retry them with the deployment recovery tool)") }
    }
    if ($s.drivers.state -eq 'NotPartOfDeployment') { $l.Add(('{0,-22} {1,-16} {2}' -f 'Hardware & drivers', 'Off', 'Not part of this deployment')) }
    elseif ($s.drivers.state -eq 'NotImplemented') { $l.Add(('{0,-22} {1,-16} {2}' -f 'Manufacturer drivers', 'NotImplemented', 'Not part of this version')) }
    if ($s.Contains('networkDriverMissing') -and $s.networkDriverMissing) { $l.Add("NETWORK: $($s.networkDriverMissing)") }
    $l.Add('')
    $recent = @(Read-WddActivity $Paths 6)
    if ($recent.Count) {
        $l.Add('Recent activity')
        foreach ($e in $recent) {
            $t = ConvertTo-WddDate $e['utc']
            $l.Add(('  {0}  {1}' -f $(if ($t) { $t.ToLocalTime().ToString('HH:mm:ss') } else { '--:--:--' }), $e['message']))
        }
        $l.Add('')
    }
    if (@($s.needsAttention).Count) {
        $l.Add('NEEDS ATTENTION')
        foreach ($n in $s.needsAttention) { $l.Add("  - $n") }
        $l.Add("  Recovery: run (elevated) $(Join-Path $Paths.Package 'scripts\orchestrator\Resume-Deployment.ps1')")
        $l.Add('')
    }
    if ($State -and $State.status -in 'StagingFailed', 'IntegrityFailed') { $l.Add("FAILED: $($State.message)"); $l.Add('') }
    if (Test-Path -LiteralPath $Paths.ReportText) { $l.Add("Report: $($Paths.ReportText)") }
    # Spec 25: the actual files (not the desktop shortcut) once the deployment has finished.
    if ($State -and $State.status -eq 'Completed') {
        $files = @(Get-WddShowReportFiles $Paths)
        if ($files.Count) {
            $l.Add('')
            $l.Add('REPORT FILES (the "Deployment report" item on the desktop is only a shortcut (.lnk) to the first file; copy these files to keep or share a report)')
            foreach ($x in $files) { $l.Add("  $($x.label): $($x.path)") }
        }
    }
    $l.Add("Logs  : $($Paths.Log)")
    # Application engine 1.9.0: per-application details on request (D), the installation report path.
    if ($script:WddShowDetails) { foreach ($x in @(Format-WddApplicationDetails $Paths)) { $l.Add($x) } }
    if (Test-Path -LiteralPath $Paths.AppAuditText) { $l.Add("Installation report: $($Paths.AppAuditText)") }
    [pscustomobject]@{ Text = ($l -join "`r`n"); Done = [bool] ($State -and $State.status -in 'Completed', 'StagingFailed', 'IntegrityFailed') }
}

$script:WddShowDetails = $false

<# The applications that changed most recently, with their evidence and latest events (the full list is in the saved report). #>
function Format-WddApplicationDetails {
    param([hashtable] $Paths, [int] $Count = 6)
    $a = Get-WddApplicationAudit $Paths
    $l = New-Object System.Collections.Generic.List[string]
    $l.Add('')
    $l.Add('APPLICATION DETAILS (D hides them; L saves the full report to the desktop)')
    if (-not $a) { $l.Add('  The application engine has not written its installation report yet.'); return $l }
    $v = $a.engine.verification
    $l.Add("  Application engine $($a.engine.version)$(if ($v) { ": $($v.message)" })")
    $latest = { param($p) $t = @($p.events | ForEach-Object { $_.atUtc }) | Sort-Object | Select-Object -Last 1; [string] $t }
    $index = @{}; $i = 0; foreach ($p in @($a.packages)) { $i++; $index[$p.key] = $i }
    foreach ($p in @($a.packages | Sort-Object { & $latest $_ } -Descending | Select-Object -First $Count)) {
        $d = $p.download
        $l.Add("  [$($index[$p.key])/$($a.summary.total)] $($p.name) - $($p.phase)")
        $l.Add("      $($p.source) $($p.packageIdentifier)$(if ($p.publisher) { ", $($p.publisher)" }); requested $($p.planned.version)$(if ($p.resolvedVersion) { ", resolved $($p.resolvedVersion)" })")
        if ($d.recorded) {
            $l.Add("      URL $(if ($d.installerUrl) { $d.installerUrl } else { 'not stated in the manifest' })")
            $l.Add("      file $($d.fileName); SHA-256 $($d.hashStatus) $($d.actualSha256)$(if ($d.signature) { "; signature $($d.signature.status)" })")
        }
        foreach ($e in @($p.events | Select-Object -Last 4)) { $t = ConvertTo-WddDate $e.atUtc; $l.Add("      $(if ($t) { $t.ToLocalTime().ToString('HH:mm:ss') } else { '--:--:--' })  $($e.text)") }
    }
    return $l
}

<# Copies the installation report (TXT and JSON) to the desktop. Returns what happened, in one line. #>
function Save-WddApplicationReport {
    param([hashtable] $Paths)
    $t = Get-WddApplicationAuditText $Paths
    $a = Get-WddApplicationAudit $Paths
    if (-not $t -or -not $a) { return 'The application engine has not written its installation report yet.' }
    $desk = [Environment]::GetFolderPath('Desktop')
    $name = "Installation report $((Get-Date).ToString('yyyy-MM-dd HHmmss'))"
    try {
        [System.IO.File]::WriteAllText((Join-Path $desk "$name.txt"), $t, (New-Object System.Text.UTF8Encoding $true))
        [System.IO.File]::WriteAllText((Join-Path $desk "$name.json"), ($a | ConvertTo-Json -Depth 10), (New-Object System.Text.UTF8Encoding $false))
        return "Saved to the desktop: $name.txt and $name.json"
    } catch { return "The report could not be saved: $($_.Exception.Message)" }
}

<# Waits for the next refresh; D toggles the details, L saves the report (an interactive console only). #>
function Wait-WddRefresh {
    param([hashtable] $Paths, [int] $Seconds)
    $until = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $until) {
        $key = $null
        try { if ([Console]::KeyAvailable) { $key = [Console]::ReadKey($true).Key } } catch { Start-Sleep -Seconds ([Math]::Max(1, [int] ($until - (Get-Date)).TotalSeconds)); return '' }
        if ($key -eq [ConsoleKey]::D) { $script:WddShowDetails = -not $script:WddShowDetails; return '' }
        if ($key -eq [ConsoleKey]::L) { return (Save-WddApplicationReport $Paths) }
        Start-Sleep -Milliseconds 250
    }
    return ''
}

<# Phase 9: the technician report, once it has been written for the finished deployment. #>
function Get-WddHealthReportToOpen {
    param([hashtable] $Paths, $State)
    $cfg = Read-WddJson (Join-Path $Paths.Package 'scripts\health\health-config.json')
    if (-not $cfg -or -not ($cfg['options'] -is [hashtable]) -or -not $cfg['options']['openReportAfterDeployment'] -or -not $cfg['options']['technicianReport']) { return '' }
    $html = Join-Path (Join-Path $Paths.Root ([string] $cfg['reportDir'])) 'technician-report.html'
    $done = ConvertTo-WddDate $(if ($State) { $State['completedUtc'] } else { $null })
    if ((Test-Path -LiteralPath $html) -and (-not $done -or (Get-Item -LiteralPath $html).LastWriteTimeUtc -ge $done.AddSeconds(-5))) { return $html }
    return ''
}

<#
    Orchestrator 1.2.0: one progress window per session. Returns the held mutex, or $null when
    another window already shows the progress.
#>
function Enter-WddProgressWindow {
    $created = $false
    $m = New-Object System.Threading.Mutex($false, $script:ProgressMutexName, [ref] $created)
    try { if ($m.WaitOne(0)) { return $m } } catch [System.Threading.AbandonedMutexException] { return $m }
    $m.Dispose()
    return $null
}

<# What an automatically opened window does: $true = show the progress, $false = exit (finished or not started). #>
function Test-WddShowAutomatically {
    param($State)
    return [bool] ($State -and [string] $State.status -notin 'Completed', 'StagingFailed')
}

if ($script:ShowMain) {
    $package = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
    $manifest = Read-WddManifest (Join-Path $package 'deployment-manifest.json')
    $paths = Get-WddPaths $manifest.dataRoot
    # Orchestrator 1.3.0: without elevation the SYSTEM tasks are invisible; never report them as missing.
    $script:WddTaskVisibility = Get-WddTaskVisibility
    $state = (Read-WddDeploymentState $paths).State
    # Opened at sign-in: nothing to show once the deployment has finished.
    if ($script:ShowArgs.AutoStarted -and -not (Test-WddShowAutomatically $state)) { exit 0 }
    $window = $null
    if ($script:ShowArgs.Watch) {
        $window = Enter-WddProgressWindow
        if (-not $window) { Write-Output 'The deployment progress window is already open.'; exit 0 }
        try { $Host.UI.RawUI.WindowTitle = 'Deployment Progress - Windows Deployment Builder' } catch { }
    }
    $saved = ''
    try {
        do {
            $state = (Read-WddDeploymentState $paths).State
            $out = Format-WddStatus $manifest $paths $state
            if ($script:ShowArgs.Watch) { Clear-Host }
            Write-Output $out.Text
            if (-not $script:ShowArgs.Watch -or $out.Done) { break }
            Write-Output ''
            if ($saved) { Write-Output $saved; $saved = '' }
            Write-Output "Refreshing every $($script:ShowArgs.Interval) s ($((Get-Date).ToString('HH:mm:ss'))). D: $(if ($script:WddShowDetails) { 'hide' } else { 'show' }) application details. L: save the detailed log to the desktop. You can close this window; the deployment continues."
            $saved = Wait-WddRefresh $paths $script:ShowArgs.Interval
        } while ($true)
        if ($script:ShowArgs.Watch -and $state -and $state.status -eq 'Completed') {
            # Verification runs right after completion: wait for its report (at most 5 minutes), open it once.
            $html = ''
            for ($i = 0; $i -lt 20 -and -not $html; $i++) { $html = Get-WddHealthReportToOpen $paths $state; if (-not $html) { Start-Sleep -Seconds 15; $state = (Read-WddDeploymentState $paths).State } }
            if ($html) {
                Write-Output ''
                Write-Output "Health report: $html"
                try { Start-Process -FilePath (Join-Path $env:SystemRoot 'explorer.exe') -ArgumentList "`"$html`"" } catch { Write-Output "Open it by hand: $($_.Exception.Message)" }
            }
        }
        if ($script:ShowArgs.Watch) { Write-Output ''; Read-Host 'Press Enter to close' | Out-Null }
    } finally {
        if ($window) { try { $window.ReleaseMutex() } catch { }; $window.Dispose() }
    }
    exit 0
}
