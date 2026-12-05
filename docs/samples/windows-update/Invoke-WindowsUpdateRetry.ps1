#Requires -Version 5.1
<#
.SYNOPSIS
    Retry Windows Update - Windows Deployment Builder recovery tool for an installed computer.

.DESCRIPTION
    Runs the corrected Windows Update engine (WindowsUpdateEngine.ps1, 2.0.0 or later, from the same
    folder) again on a computer that is already installed, without reinstalling Windows and without
    running the deployment again. Written for the spare-computer case: a deployment whose updates
    all failed with 0x80131508 because of the engine defect fixed in 2.0.0.

    Every retry is a separate run with its own folder, log, state, result and scheduled task:
        <dataRoot>\UpdateRetry\<runId>\   (engine.log, state.json, status.json, result.json, config.json)
        task \WindowsDeploymentBuilder\WindowsUpdateRetry  (SYSTEM; removed by the engine when final)
    The original deployment's files (<dataRoot>\Updates, reports) are only read, never changed.

    Modes
      Status             Read-only. Elevation, services, pending restart, installer busy, the original
                         deployment's update result (and whether it shows the engine defect), earlier
                         retries, devices with problems. Nothing is searched or changed.
      Scan               Read-only search: what would be installed now, by pass (A/B/C), with drivers
                         and the device each is for. Nothing is installed; no state is written.
      RetryUpdates       Installs every Windows update the deployment's policy allows, without drivers:
                         servicing prerequisites, cumulative, security, Defender, MSRT, .NET, and the
                         Windows and .NET previews and other optional updates when the policy allows
                         them (tool 1.1.0; 1.0.0 left optional updates and previews out).
      RetryDrivers       Installs drivers offered by Windows Update, optional driver updates
                         included. Tool 1.2.0: by default only drivers for present devices that need
                         one (problem code, unknown device, Microsoft Basic Display Adapter or another
                         generic fallback driver): -DriverPolicy resolveMissing. -DriverPolicy include
                         installs every applicable Windows Update driver.
      RetryAll           Everything the deployment's policy allows (normally drivers and optional
                         updates included; feature updates and Insider builds never). The deployment's
                         driver policy applies unless -DriverPolicy is given.
      ExportDiagnostics  Read-only. Copies logs, states, results and reports of the original run and
                         every retry, the Windows Update history and event log, services, devices, and
                         a before/after comparison into a ZIP on the desktop (or -OutputPath).
      HealthAudit        Read-only system health audit (DeploymentHealth.ps1 -Mode Verify -ScanUpdates):
                         from this folder's health\ when present (the recovery download), otherwise the
                         one installed with the deployment package. Writes only its reports.

    A Retry* mode needs elevation. If an earlier retry of the same kind is unfinished it is resumed
    (its task is started again) unless -Fresh is given; -Fresh starts a new run with a fresh search,
    so updates given up earlier are tried again. Updates Windows already installed are not offered
    and are never reinstalled. The engine restarts the computer when an update requires it (with the
    usual warning) and continues after the restart through the task.

    Recovery results stay apart from the deployment's: every retry run has its own result.json whose
    search records carry reason "recovery"; the deployment's Updates\result.json, its ready marker
    and its finalize signal are never written by a retry (single run, no ready marker).

    Tool 1.3.0 (engine 2.5.0): Status also shows, for an engine 2.5.0 result, how many runs of the
    Windows Update stage it covers (a relaunched stage continues the record), the verification parts
    (WUA verification, Settings refresh, remaining updates, pending restart) and where the time went.
    A retry run gets the bounded Settings refresh and the timings of engine 2.5.0.

.EXAMPLE
    powershell.exe -ExecutionPolicy Bypass -File .\Invoke-WindowsUpdateRetry.ps1 -Mode Status
.EXAMPLE
    powershell.exe -ExecutionPolicy Bypass -File .\Invoke-WindowsUpdateRetry.ps1 -Mode RetryUpdates -Wait
.EXAMPLE
    powershell.exe -ExecutionPolicy Bypass -File .\Invoke-WindowsUpdateRetry.ps1 -Mode RetryDrivers -Wait
.EXAMPLE
    powershell.exe -ExecutionPolicy Bypass -File .\Invoke-WindowsUpdateRetry.ps1 -Mode RetryDrivers -DriverPolicy include -Wait
.EXAMPLE
    powershell.exe -ExecutionPolicy Bypass -File .\Invoke-WindowsUpdateRetry.ps1 -Mode ExportDiagnostics
#>
[CmdletBinding()]
param(
    [ValidateSet('Status', 'Scan', 'RetryUpdates', 'RetryDrivers', 'RetryAll', 'ExportDiagnostics', 'HealthAudit')]
    [string] $Mode = 'Status',
    [string] $DataRoot = 'C:\ProgramData\WindowsDeploymentBuilder',
    [switch] $Fresh,
    [switch] $Wait,
    [int] $WaitMinutes = 240,
    [string] $OutputPath = '',
    [switch] $Json,
    # Tool 1.2.0: driver selection for RetryDrivers (default resolveMissing) and RetryAll (default: the deployment's policy).
    [ValidateSet('', 'resolveMissing', 'include')]
    [string] $DriverPolicy = ''
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$script:ToolVersion = '1.3.0'
$script:TaskPath = '\WindowsDeploymentBuilder\'
$script:TaskName = 'WindowsUpdateRetry'
$script:EngineFile = 'WindowsUpdateEngine.ps1'

# ------------------------------------------------------------------------------------------------
# Replaceable system access (tests replace these)
# ------------------------------------------------------------------------------------------------

function Test-WurAdmin {
    $p = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-WurNow { [DateTime]::UtcNow }

function Get-WurTask {
    try { return (Get-ScheduledTask -TaskName $script:TaskName -TaskPath $script:TaskPath -ErrorAction Stop) } catch { return $null }
}

function Register-WurTask {
    param([string] $EnginePath, [string] $ConfigPath, [int] $MaxRuntimeHours)
    $powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $action = New-ScheduledTaskAction -Execute $powershell -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$EnginePath`" -ConfigPath `"$ConfigPath`""
    $atStartup = New-ScheduledTaskTrigger -AtStartup
    $atStartup.Delay = 'PT2M'
    $hourly = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(30) -RepetitionInterval (New-TimeSpan -Hours 1) -RepetitionDuration (New-TimeSpan -Days 2)
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
        -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours ($MaxRuntimeHours + 1)) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 5)
    Register-ScheduledTask -TaskName $script:TaskName -TaskPath $script:TaskPath -Action $action -Trigger @($atStartup, $hourly) `
        -Principal $principal -Settings $settings -Force -Description 'Windows Deployment Builder: Retry Windows Update (removes itself when finished).' | Out-Null
}

function Start-WurTask { Start-ScheduledTask -TaskName $script:TaskName -TaskPath $script:TaskPath }

function Wait-WurPoll { param([int] $Seconds) Start-Sleep -Seconds $Seconds }

function Get-WurServices {
    $out = [ordered]@{}
    foreach ($n in 'wuauserv', 'bits', 'cryptsvc', 'TrustedInstaller', 'UsoSvc', 'WaaSMedicSvc') {
        try { $s = Get-Service -Name $n -ErrorAction Stop; $out[$n] = [ordered]@{ status = [string] $s.Status; startType = $(try { [string] $s.StartType } catch { 'Unknown' }) } }
        catch { $out[$n] = [ordered]@{ status = 'Missing'; startType = 'Missing' } }
    }
    $out
}

function Get-WurRestartPending {
    $why = @()
    try { if ((New-Object -ComObject 'Microsoft.Update.SystemInfo').RebootRequired) { $why += 'Windows Update' } } catch { }
    if (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') { $why += 'Component Based Servicing' }
    if (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') { $why += 'Windows Update (registry)' }
    , @($why)
}

function Test-WurInstallerBusy { try { return [bool] (New-Object -ComObject 'Microsoft.Update.Installer').IsBusy } catch { return $null } }

function Get-WurDevices {
    $list = @()
    try {
        foreach ($d in @(Get-CimInstance -ClassName Win32_PnPEntity -ErrorAction Stop)) {
            $code = 0; try { $code = [int] $d.ConfigManagerErrorCode } catch { }
            # Tool 1.2.0: a display adapter on the Microsoft Basic Display Adapter has no problem code but needs a driver.
            $basic = ([string] $d.Service -in 'BasicDisplay', 'BasicRender') -or ([string] $d.Name -match '(?i)Microsoft Basic Display Adapter')
            if ($code -ne 0 -or $basic) { $list += [ordered]@{ name = [string] $d.Name; deviceId = [string] $d.DeviceID; problemCode = $code; kind = $(if ($code -ne 0) { 'problem' } else { 'genericDriver' }) } }
        }
    } catch { }
    , @($list)
}

<# Windows Update history (read-only, IUpdateSearcher.QueryHistory), newest first. #>
function Get-WurHistory {
    param([int] $Max = 200)
    $rows = @()
    try {
        $searcher = (New-Object -ComObject 'Microsoft.Update.Session').CreateUpdateSearcher()
        $n = [Math]::Min($Max, [int] $searcher.GetTotalHistoryCount())
        if ($n -gt 0) {
            $h = $searcher.QueryHistory(0, $n)
            for ($i = 0; $i -lt [int] $h.Count; $i++) {
                $e = $h.Item($i)
                $rows += [ordered]@{ date = ([DateTime] $e.Date).ToUniversalTime().ToString('o'); title = [string] $e.Title; operation = [int] $e.Operation; resultCode = [int] $e.ResultCode; hresult = ('0x{0:X8}' -f ([int64] $e.HResult -band 4294967295)); client = [string] $e.ClientApplicationID }
            }
        }
    } catch { $rows += [ordered]@{ error = $_.Exception.Message } }
    , @($rows)
}

function Get-WurEvents {
    try { return @(Get-WinEvent -LogName 'Microsoft-Windows-WindowsUpdateClient/Operational' -MaxEvents 300 -ErrorAction Stop | ForEach-Object { [ordered]@{ time = $_.TimeCreated.ToUniversalTime().ToString('o'); id = $_.Id; level = [string] $_.LevelDisplayName; message = [string] $_.Message } }) }
    catch { return @() }
}

# ------------------------------------------------------------------------------------------------
# Helpers
# ------------------------------------------------------------------------------------------------

function ConvertTo-WurHashtable {
    param($InputObject)
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) { $h = @{}; foreach ($k in $InputObject.Keys) { $h[$k] = ConvertTo-WurHashtable $InputObject[$k] }; return $h }
    if ($InputObject -is [System.Management.Automation.PSCustomObject]) { $h = @{}; foreach ($p in $InputObject.PSObject.Properties) { $h[$p.Name] = ConvertTo-WurHashtable $p.Value }; return $h }
    if ($InputObject -is [System.Collections.IEnumerable] -and $InputObject -isnot [string]) { return , @($InputObject | ForEach-Object { ConvertTo-WurHashtable $_ }) }
    return $InputObject
}

function Read-WurJson {
    param([string] $Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try { return ConvertTo-WurHashtable (Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json) } catch { return $null }
}

function Write-WurJson {
    param([string] $Path, $Value)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $tmp = "$Path.tmp"
    [System.IO.File]::WriteAllText($tmp, ($Value | ConvertTo-Json -Depth 12), (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Get-WurCount { param($Value) if ($null -eq $Value) { return 0 }; return @($Value | Where-Object { $null -ne $_ }).Count }

<#
    Summary of one engine result.json: status, counts, failures by category and HRESULT, engine
    exceptions, and whether it shows the 1.x collection defect (every failure 0x80131508 and nothing
    installed by the engine).
#>
function Get-WurResultSummary {
    param($Result, [string] $Label)
    if (-not $Result) { return $null }
    $failed = @($Result['failed'] | Where-Object { $_ })
    $codes = [ordered]@{}
    foreach ($f in $failed) { $c = [string] $f['lastHResult']; if (-not $c) { $c = 'none' }; $codes[$c] = 1 + [int] $codes[$c] }
    $installed = Get-WurCount $Result['installed']
    $engine = [string] $Result['engineVersion']
    $defect = $failed.Count -gt 0 -and $installed -eq 0 -and (@($failed | Where-Object { [string] $_['lastHResult'] -eq '0x80131508' }).Count -eq $failed.Count) -and ($engine -match '^1\.')
    [ordered]@{
        label = $Label
        status = [string] $Result['status']
        reason = [string] $Result['reason']
        engineVersion = $engine
        finishedUtc = [string] $Result['finishedUtc']
        installed = $installed
        failed = $failed.Count
        requiresInteraction = Get-WurCount $Result['requiresInteraction']
        failedByHResult = $codes
        failedByCategory = $(if ($Result['failedByCategory']) { $Result['failedByCategory'] } else { [ordered]@{} })
        engineExceptions = Get-WurCount $Result['engineExceptions']
        reboots = [int] $Result['reboots']
        # Tool 1.2.0 (engine 2.4.0 results): search records and the device view.
        searches = Get-WurCount $Result['searches']
        searchReasons = @(@($Result['searches']) | Where-Object { $_ } | ForEach-Object { [string] $_['reason'] } | Select-Object -Unique)
        driverPolicy = $(if ($Result['policy']) { [string] $Result['policy']['drivers'] } else { '' })
        hardwareState = $(if ($Result['hardware']) { [string] $Result['hardware']['state'] } else { '' })
        collectionDefect = [bool] $defect
        devicesWithProblems = $(if ($Result['verification']) { Get-WurCount $Result['verification']['devicesWithProblems'] } else { $null })
        # Engine 2.1.0 (absent from older results).
        updateState = [string] $Result['updateState']
        updateStateText = [string] $Result['updateStateText']
        failedTitles = @($failed | ForEach-Object { "$((@($_['kbs']) -join ',')) $($_['title'])".Trim() })
        # Tool 1.3.0 (engine 2.5.0 results; absent from older ones): the runs of the stage (a relaunch
        # continues the record), the parts of the verification and where the time went (minutes).
        runs = $(if ($Result['runs']) { Get-WurCount $Result['runs'] } else { 1 })
        settingsRefresh = $(if ($Result['settingsRefresh']) { [string] $Result['settingsRefresh']['status'] } else { '' })
        verification = $(if ($Result['verificationStatus']) { [string] $Result['verificationStatus']['text'] } else { '' })
        fullyVerified = $(if ($Result['verificationStatus']) { [bool] $Result['verificationStatus']['fullyVerified'] } else { $null })
        minutes = $(if ($Result['timings'] -and $Result['timings']['total']) { $t = $Result['timings']['total']; $o = [ordered]@{}; foreach ($k in @($t.Keys)) { if ($null -ne $t[$k]) { $o[$k] = [Math]::Round([double] $t[$k] / 60, 1) } }; $o } else { $null })
    }
}

function Get-WurRuns {
    param([string] $DataRoot)
    $root = Join-Path $DataRoot 'UpdateRetry'
    # Returns the runs as plain pipeline output: callers wrap the call in @().
    if (-not (Test-Path -LiteralPath $root)) { return }
    $runs = @()
    foreach ($d in @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue | Sort-Object Name)) {
        $cfg = Read-WurJson (Join-Path $d.FullName 'config.json')
        $res = Read-WurJson (Join-Path $d.FullName 'result.json')
        $st = Read-WurJson (Join-Path $d.FullName 'state.json')
        $runs += [ordered]@{ runId = $d.Name; path = $d.FullName; selection = $(if ($cfg) { [string] $cfg['selection'] } else { '' }); final = $(if ($st) { [string] $st['final'] } else { '' }); result = (Get-WurResultSummary $res $d.Name) }
    }
    $runs
}

function Get-WurEnginePath {
    $p = Join-Path $PSScriptRoot $script:EngineFile
    if (-not (Test-Path -LiteralPath $p)) { throw "The corrected engine $script:EngineFile is not next to this tool ($PSScriptRoot)." }
    $text = Get-Content -LiteralPath $p -Raw
    $m = [regex]::Match($text, "\`$script:EngineVersion = '([0-9.]+)'")
    if (-not $m.Success -or [version] $m.Groups[1].Value -lt [version] '2.0.0') { throw "The engine next to this tool is $($m.Groups[1].Value); Retry Windows Update needs engine 2.0.0 or later (the 0x80131508 fix)." }
    [ordered]@{ path = $p; version = $m.Groups[1].Value }
}

<# The deployment's own update policy (config.json of the original engine), or safe defaults. #>
function Get-WurBaseConfig {
    param([string] $DataRoot)
    $cfg = Read-WurJson (Join-Path (Join-Path $DataRoot 'Updates') 'config.json')
    if (-not $cfg) { $cfg = @{ drivers = 'resolveMissing'; optionalUpdates = 'install'; featureUpdates = 'skip'; microsoftUpdate = $false; excludedKbs = @() } }
    $cfg
}

<# Configuration for a retry run: the deployment's policy, the chosen selection, its own folder, marker and task. #>
function New-WurRunConfig {
    param([string] $DataRoot, [string] $Selection, [string] $RunId, [string] $DriverPolicy = '')
    $base = Get-WurBaseConfig $DataRoot
    $c = @{}
    foreach ($k in 'featureUpdates', 'microsoftUpdate', 'excludedKbs', 'maxAttemptsPerUpdate', 'rebootWarningSeconds') { if ($base.ContainsKey($k)) { $c[$k] = $base[$k] } }
    if (-not $c.ContainsKey('featureUpdates') -or $c.featureUpdates -ne 'install') { $c.featureUpdates = 'skip' }
    # Tool 1.1.0: the deployment's optional-update and preview policy applies to Windows updates too
    # (a configuration written before schema 10 has no previewUpdates: previews follow optionalUpdates).
    $optional = $(if ($base['optionalUpdates']) { [string] $base['optionalUpdates'] } else { 'install' })
    $c.previewUpdates = $(if ($base.ContainsKey('previewUpdates') -and $null -ne $base['previewUpdates']) { [bool] $base['previewUpdates'] } else { $optional -eq 'install' })
    switch ($Selection) {
        'normal'  { $c.drivers = 'exclude'; $c.optionalUpdates = $optional }
        # Tool 1.2.0: optional driver updates are always considered; resolveMissing selects the drivers
        # of devices that need one unless -DriverPolicy include asks for every applicable driver.
        'drivers' { $c.drivers = $(if ($DriverPolicy) { $DriverPolicy } else { 'resolveMissing' }); $c.optionalUpdates = 'install' }
        default   {
            $c.drivers = $(if ($DriverPolicy) { $DriverPolicy } elseif ([string] $base['drivers'] -in 'exclude', 'resolveMissing', 'include') { [string] $base['drivers'] } else { 'include' })
            $c.optionalUpdates = $optional
        }
    }
    $c.selection = $(if ($Selection -eq 'all') { 'configured' } else { $Selection })
    $c.dataRoot = $DataRoot
    $c.workFolder = "UpdateRetry\$RunId"
    $c.markerName = 'windows-update-retry.done'
    $c.taskPath = $script:TaskPath
    $c.taskName = $script:TaskName
    $c.mutexName = 'Global\WindowsDeploymentBuilder-WindowsUpdate'
    $c.maxReboots = 5
    $c.maxRuntimeHours = 8
    $c.initialDelaySeconds = 0
    $c.resetComponentsOnce = $true
    $c.lockWaitMinutes = 10
    $c.retryRunId = $RunId
    # Tool 1.2.0 (engine 2.4.0): a retry is one run that restarts by itself; it never writes the
    # deployment's ready marker, never waits for a finalize signal, and its searches are "recovery".
    $c.lifecycle = 'singleRun'
    $c.readyMarker = 'none'
    $c.restartOwner = ''
    $c.searchReason = 'recovery'
    $c
}

# ------------------------------------------------------------------------------------------------
# Modes
# ------------------------------------------------------------------------------------------------

function Get-WurStatus {
    param([string] $DataRoot)
    $original = Read-WurJson (Join-Path (Join-Path $DataRoot 'Updates') 'result.json')
    $origSummary = Get-WurResultSummary $original 'original deployment'
    $pending = Get-WurRestartPending
    $task = Get-WurTask
    $s = [ordered]@{
        tool = $script:ToolVersion
        computer = $env:COMPUTERNAME
        atUtc = (Get-WurNow).ToString('o')
        elevated = [bool] (Test-WurAdmin)
        services = Get-WurServices
        restartPending = (@($pending).Count -gt 0)
        restartPendingBecause = @($pending)
        installerBusy = Test-WurInstallerBusy
        original = $origSummary
        retries = (Get-WurRunsWithPhase $DataRoot $task)
        retryTask = $(if ($task) { [string] $task.State } else { 'not registered' })
        devicesWithProblems = Get-WurDevices
        advice = @()
    }
    if (-not $s.elevated) { $s.advice += 'Run the Retry modes from an elevated Windows PowerShell (Run as administrator).' }
    foreach ($n in 'wuauserv', 'bits') { if ($s.services[$n]['startType'] -eq 'Disabled') { $s.advice += "The $n service is disabled; set it back to Manual before retrying." } }
    if ($s.restartPending) { $s.advice += 'Windows has a restart pending; the retry restarts once before installing (or restart now).' }
    # Tool 1.2.0: devices still without a working driver point at RetryDrivers (resolveMissing).
    if (@($s.devicesWithProblems | Where-Object { $_ -and ($_['kind'] -eq 'genericDriver' -or [int] $_['problemCode'] -eq 28) }).Count) { $s.advice += "$(@($s.devicesWithProblems | Where-Object { $_ -and ($_['kind'] -eq 'genericDriver' -or [int] $_['problemCode'] -eq 28) }).Count) device(s) have no driver or only the Microsoft Basic Display Adapter: -Mode RetryDrivers searches Windows Update for their drivers (optional driver updates included; -Mode Scan shows them first)." }
    foreach ($a in @(Get-WurAdvice $s.original @($s.retries) $task $DataRoot)) { $s.advice += $a }
    $s
}

<# Tool 1.1.0: the mode that runs a selection again. #>
function Get-WurModeName { param([string] $Selection) switch ($Selection) { 'normal' { 'RetryUpdates' } 'drivers' { 'RetryDrivers' } default { 'RetryAll' } } }

<#
    Tool 1.1.0: where an unfinished run is. Only the newest unfinished run can own the one retry task:
    Running (the task is running), AwaitingRestart (it asked for a restart and continues after it),
    Resuming (its task is registered and starts it again), or Stopped (no task, or an older run that
    a newer one replaced: it will not continue by itself).
#>
function Get-WurRunPhase {
    param($Run, $Task, [bool] $Newest = $true)
    if ($Run.final) { return 'Finished' }
    if (-not $Task -or -not $Newest) { return 'Stopped' }
    $st = Read-WurJson (Join-Path $Run.path 'status.json')
    $phase = $(if ($st) { [string] $st['phase'] } else { '' })
    if ([string] $Task.State -eq 'Running') { return $(if ($phase -eq 'Rebooting') { 'AwaitingRestart' } else { 'Running' }) }
    if ($phase -eq 'Rebooting') { return 'AwaitingRestart' }
    return 'Resuming'
}

<# Tool 1.1.0: the runs with their phase (only the newest unfinished one is matched to the task). #>
function Get-WurRunsWithPhase {
    param([string] $DataRoot, $Task)
    $runs = @(Get-WurRuns $DataRoot)
    $open = @($runs | Where-Object { -not $_.final })
    $newestOpen = $(if ($open.Count) { $open[-1].runId } else { '' })
    foreach ($r in $runs) { $r.phase = Get-WurRunPhase $r $Task ($r.runId -eq $newestOpen) }
    return , $runs
}

<#
    Tool 1.1.0: advice from what actually happened (tool 1.0.0 kept suggesting RetryUpdates and
    RetryDrivers after both had succeeded). "Recovery complete" only when the latest run of every
    kind succeeded and no run reports updates still to do; never without a result.
#>
function Get-WurAdvice {
    param($Original, [object[]] $Retries, $Task, [string] $DataRoot)
    $out = @()
    $ok = 'Succeeded', 'CompletedWithFollowUp'
    $all = @($Retries | Where-Object { $_ })
    # Only the newest run decides while it is unfinished; an older unfinished run that later runs
    # replaced is listed by Status but gets no advice.
    $open = @(if ($all.Count -and -not $all[-1].final) { $all[-1] })
    foreach ($r in $open) {
        $mode = Get-WurModeName $r.selection
        switch ([string] $r.phase) {
            'Running' { $out += "Retry $($r.runId) ($mode) is running. Follow it with -Mode $mode -Wait; start nothing else meanwhile." }
            'AwaitingRestart' { $out += "Retry $($r.runId) ($mode) is waiting for a restart and continues by itself after it. Afterwards run -Mode Status." }
            'Resuming' { $out += "Retry $($r.runId) ($mode) is unfinished and continues by itself (its task is registered). Follow it with -Mode $mode -Wait." }
            default { $out += "Retry $($r.runId) ($mode) stopped before finishing (it will not continue by itself). Run -Mode $mode again to resume it, or add -Fresh for a new run." }
        }
    }
    if ($open.Count) { return , $out }
    $done = @($Retries | Where-Object { $_ -and $_.final })
    # The deployment's driver policy: when it excluded drivers, no driver retry is suggested.
    $base = Get-WurBaseConfig $DataRoot
    $driversExcluded = [string] $base['drivers'] -eq 'exclude'
    # The latest finished run that covered each kind (RetryAll covers both).
    $latest = @{}
    foreach ($kind in 'normal', 'drivers') {
        $runs = @($done | Where-Object { $_.selection -eq $kind -or $_.selection -eq 'configured' })
        $latest[$kind] = $(if ($runs.Count) { $runs[-1] } else { $null })
    }
    $kindOk = { param($k) $latest[$k] -and $latest[$k].final -in $ok -and -not ($latest[$k].result -and $latest[$k].result.updateState -in 'CompletedWithFailures', 'InstallationIncomplete', 'VerificationUnavailable') }
    $normalOk = & $kindOk 'normal'
    $driversOk = $driversExcluded -or (& $kindOk 'drivers')
    $needsRecovery = $Original -and ($Original.collectionDefect -or $Original.failed -gt 0 -or $Original.status -in 'Failed', 'Offline')
    $todo = @()
    if (-not $normalOk -and ($needsRecovery -or $latest['normal'])) { $todo += '-Mode RetryUpdates' }
    if (-not $driversOk -and ($needsRecovery -or $latest['drivers'])) { $todo += '-Mode RetryDrivers' }
    if ($todo.Count) {
        $why = $(
            if ($Original -and $Original.collectionDefect -and -not $done.Count) { "The original deployment used engine $($Original.engineVersion): its $($Original.failed) failure(s) with 0x80131508 are the engine's collection defect (fixed in 2.0.0), not update failures." }
            elseif (-not $done.Count) { "The original deployment reported $($Original.failed) failed update(s) ($($Original.status))." }
            else { 'Not every kind of update has been retried successfully yet: ' + ((@('normal', 'drivers') | Where-Object { $latest[$_] } | ForEach-Object { "$(Get-WurModeName $_) last finished $($latest[$_].final)$(if ($latest[$_].result -and $latest[$_].result.updateState) { " ($($latest[$_].result.updateState))" })" }) -join ', ') + '.' })
        $out += "$why Run $($todo -join ', then ')$(if ($normalOk -or ($driversOk -and -not $driversExcluded)) { ' (the other part already succeeded)' })."
        return , $out
    }
    if (-not $done.Count) { return , $out }
    $last = $done[-1]
    if ($last.result -and $last.result.updateState -in 'UpdatesRemaining', 'RestartRequired') {
        $out += "The last retry $($last.runId) ($(Get-WurModeName $last.selection)) finished $($last.final) and reports $($last.result.updateState): $($last.result.updateStateText) Run the health audit (-Mode HealthAudit) to see the current state."
        return , $out
    }
    if (-not $last.result) {
        $out += "The last retry $($last.runId) left no result; nothing is confirmed. Run -Mode ExportDiagnostics and the health audit (-Mode HealthAudit)."
        return , $out
    }
    $out += "Recovery complete: $(@($done | ForEach-Object { "$(Get-WurModeName $_.selection) $($_.final)" }) -join ', ')$(if ($driversExcluded) { ' (drivers excluded by the deployment)' }). No further retry is needed; run the health audit: -Mode HealthAudit (read-only)."
    return , $out
}


function Show-WurStatus {
    param($S)
    $l = New-Object System.Collections.Generic.List[string]
    $l.Add("Retry Windows Update $($S.tool) - $($S.computer) - $($S.atUtc)")
    $l.Add("  Elevated: $($S.elevated). Restart pending: $($S.restartPending)$(if ($S.restartPending) { " ($(@($S.restartPendingBecause) -join ', '))" }). Installer busy: $($S.installerBusy).")
    $l.Add('  Services: ' + ((@($S.services.Keys) | ForEach-Object { "$_ $($S.services[$_]['status'])/$($S.services[$_]['startType'])" }) -join ', '))
    if ($S.original) {
        $o = $S.original
        $l.Add("  Original deployment: $($o.status) (engine $($o.engineVersion)), installed $($o.installed), failed $($o.failed), engine exceptions $($o.engineExceptions).")
        if (@($o.failedByHResult.Keys).Count) { $l.Add('    failures by code: ' + ((@($o.failedByHResult.Keys) | ForEach-Object { "$_ x$($o.failedByHResult[$_])" }) -join ', ')) }
        if ($o.collectionDefect) { $l.Add('    -> engine 1.x collection defect (0x80131508): these updates were never offered to Windows Update by the engine.') }
        # Tool 1.3.0: engine 2.5.0 results.
        if ($o.Contains('runs') -and [int] $o.runs -gt 1) { $l.Add("    $($o.runs) runs of the Windows Update stage (it was started again); the counts cover all of them.") }
        if ($o.Contains('verification') -and $o.verification) { $l.Add("    verification: $($o.verification)") }
        if ($o.Contains('minutes') -and $o.minutes) { $m = $o.minutes; $l.Add("    time (min): searching $($m['searching']), downloading $($m['downloading']), installing $($m['installing']), install lock $($m['waitingForLock']), Settings refresh $($m['settingsRefresh']), restarts $($m['restarts']), monitoring $($m['monitoringIdle']), wall clock $($m['wallClock'])") }
    } else { $l.Add('  Original deployment: no update result found.') }
    foreach ($r in @($S.retries)) { $l.Add("  Retry $($r.runId) [$($r.selection)]: $(if ($r.final) { $r.final } else { "unfinished ($($r.phase))" })$(if ($r.result) { ", installed $($r.result.installed), failed $($r.result.failed)$(if ($r.result.updateState) { ", $($r.result.updateState)" })" })") }
    $l.Add("  Retry task: $($S.retryTask). Devices with problems: $(@($S.devicesWithProblems).Count).")
    foreach ($d in @($S.devicesWithProblems)) { $l.Add($(if ($d['kind'] -eq 'genericDriver') { "    generic  $($d.name) (Microsoft Basic Display Adapter: no vendor display driver)" } else { "    code $($d.problemCode)  $($d.name)" })) }
    foreach ($a in @($S.advice)) { $l.Add("  NEXT: $a") }
    $l -join "`r`n"
}

function Invoke-WurScan {
    param([string] $DataRoot, [string] $DriverPolicy = '')
    $engine = Get-WurEnginePath
    . $engine.path
    $cfg = New-WurRunConfig $DataRoot 'all' 'scan' $DriverPolicy
    foreach ($k in @($script:ConfigDefaults.Keys)) { if (-not $cfg.ContainsKey($k)) { $cfg[$k] = $script:ConfigDefaults[$k] } }
    $scan = Invoke-WduScan $cfg
    # Tool 1.2.0 (engine 2.4.0): the devices that still need a driver ($null: inventory unavailable; older engines do not report it).
    $need = $(if ($scan.PSObject.Properties.Name -contains 'DevicesNeedingDrivers') { $scan.DevicesNeedingDrivers } else { $null })
    [ordered]@{ engineVersion = $engine.version; driverPolicy = [string] $cfg.drivers; rebootPending = $scan.RebootPending; installerBusy = $scan.InstallerBusy; updates = @($scan.Updates); devicesNeedingDrivers = $need }
}

function Start-WurRetry {
    param([string] $DataRoot, [string] $Selection, [switch] $Fresh, [string] $DriverPolicy = '')
    if (-not (Test-WurAdmin)) { throw 'Retry modes must run elevated (Run as administrator).' }
    $engine = Get-WurEnginePath
    $status = Get-WurStatus $DataRoot
    foreach ($n in 'wuauserv', 'bits') { if ($status.services[$n]['startType'] -eq 'Disabled') { throw "The $n service is disabled. Set it back to Manual first; nothing was changed." } }
    $runs = @(Get-WurRuns $DataRoot)
    $open = @($runs | Where-Object { -not $_.final -and $_.selection -eq $(if ($Selection -eq 'all') { 'configured' } else { $Selection }) })
    # Every run uses the one task \WindowsDeploymentBuilder\WindowsUpdateRetry, and the engine removes
    # that task when its run finishes. Starting another kind while a run still owns the task would
    # leave one of the two runs unfinished for good, so it is refused before anything changes.
    $task = Get-WurTask
    $other = @($runs | Where-Object { -not $_.final -and $_.selection -ne $(if ($Selection -eq 'all') { 'configured' } else { $Selection }) })
    if ($task -and $other.Count) {
        $o = $other[-1]
        $oMode = switch ($o.selection) { 'normal' { 'RetryUpdates' } 'drivers' { 'RetryDrivers' } default { 'RetryAll' } }
        if ([string] $task.State -eq 'Running') {
            throw "Retry $($o.runId) is running now. Wait until it finishes: follow it with -Mode $oMode -Wait, or check -Mode Status. Nothing was changed."
        }
        if (-not $Fresh) {
            throw "Retry $($o.runId) is unfinished (it continues after a restart). Finish it first with -Mode $oMode -Wait, or add -Fresh to abandon it. Nothing was changed."
        }
    }
    $installDir = Join-Path $DataRoot 'UpdateRetry'
    $engineCopy = Join-Path $installDir $script:EngineFile
    if (-not (Test-Path -LiteralPath $installDir)) { New-Item -ItemType Directory -Path $installDir -Force | Out-Null }
    # The data root is already protected by the deployment (SYSTEM/Administrators full, Users read); the
    # retry folder inherits that. The engine copy runs as SYSTEM from there.
    Copy-Item -LiteralPath $engine.path -Destination $engineCopy -Force
    if ($open.Count -and -not $Fresh) {
        $run = $open[-1]
        $cfgPath = Join-Path $run.path 'config.json'
        $resumed = $true
    } else {
        $runId = '{0}-{1}' -f (Get-WurNow).ToString('yyyyMMdd-HHmmss'), $Selection
        $cfg = New-WurRunConfig $DataRoot $Selection $runId $DriverPolicy
        $cfgPath = Join-Path (Join-Path $installDir $runId) 'config.json'
        Write-WurJson $cfgPath $cfg
        $run = [ordered]@{ runId = $runId; path = (Split-Path -Parent $cfgPath) }
        $resumed = $false
    }
    Register-WurTask $engineCopy $cfgPath 8
    Start-WurTask
    [ordered]@{ runId = $run.runId; folder = $run.path; config = $cfgPath; resumed = $resumed; engineVersion = $engine.version; task = "$script:TaskPath$script:TaskName"
        log = (Join-Path (Join-Path $run.path 'logs') 'engine.log'); result = (Join-Path $run.path 'result.json') }
}

function Wait-WurRetry {
    param($Run, [int] $Minutes)
    $statusFile = Join-Path $Run.folder 'status.json'
    $resultFile = Join-Path $Run.folder 'result.json'
    $deadline = (Get-WurNow).AddMinutes($Minutes)
    $last = ''
    while ((Get-WurNow) -lt $deadline) {
        $r = Read-WurJson $resultFile
        if ($r) { return $r }
        $s = Read-WurJson $statusFile
        if ($s) {
            $line = "$($s['phase']): $($s['detail'])"
            if ($line -ne $last) { Write-Output ('{0}  {1}' -f (Get-Date -Format 'HH:mm:ss'), $line); $last = $line }
            if ($s['phase'] -eq 'Rebooting') { Write-Output 'The computer restarts now; the retry continues automatically after the restart. Run -Mode Status afterwards.'; return $null }
        }
        Wait-WurPoll 10
    }
    Write-Output "Still running after $Minutes minutes; it continues in the background. Check with -Mode Status."
    return $null
}

<#
    Tool 1.1.0: the read-only health audit. The copy beside this tool (recovery download: health\ and
    common\) is preferred, then the one in the installed deployment package.
#>
function Get-WurHealthScript {
    param([string] $DataRoot)
    foreach ($p in (Join-Path $PSScriptRoot 'health\DeploymentHealth.ps1'), (Join-Path $PSScriptRoot '..\health\DeploymentHealth.ps1'), (Join-Path $DataRoot 'Package\scripts\health\DeploymentHealth.ps1')) {
        if (Test-Path -LiteralPath $p) { return (Resolve-Path -LiteralPath $p).Path }
    }
    return $null
}

function Invoke-WurHealthAudit {
    param([string] $DataRoot)
    $script = Get-WurHealthScript $DataRoot
    if (-not $script) { return @{ Text = @('The health audit (DeploymentHealth.ps1) is not on this computer: use the recovery download, which includes it.'); Exit = 1 } }
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    # Windows PowerShell 5.1 turns a native stderr line into a terminating error under 'Stop'.
    $eap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $text = @(& $ps -NoProfile -ExecutionPolicy Bypass -File $script -Mode Verify -ScanUpdates 2>&1 | ForEach-Object { [string] $_ })
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $eap }
    @{ Text = @("Health audit: $script") + $text; Exit = $code }
}

<# Before/after comparison of the original deployment and every retry (also in the diagnostics ZIP). #>
function Get-WurComparison {
    param([string] $DataRoot)
    $orig = Get-WurResultSummary (Read-WurJson (Join-Path (Join-Path $DataRoot 'Updates') 'result.json')) 'original deployment'
    $runs = @(Get-WurRuns $DataRoot | Where-Object { $_.result })
    $rows = @()
    if ($orig) { $rows += $orig }
    foreach ($r in $runs) { $rows += $r.result }
    $fixed = @()
    if ($orig) {
        $later = @($runs | ForEach-Object { $_.result.failedTitles })
        $installedLater = @()
        foreach ($r in $runs) {
            $res = Read-WurJson (Join-Path $r.path 'result.json')
            $installedLater += @($res['installed'] | Where-Object { $_ } | ForEach-Object { "$((@($_['kbs']) -join ',')) $($_['title'])".Trim() })
        }
        $fixed = @($orig.failedTitles | Where-Object { $installedLater -contains $_ })
        $stillFailing = @($orig.failedTitles | Where-Object { $later -contains $_ })
    } else { $stillFailing = @() }
    [ordered]@{ runs = @($rows); originalFailuresInstalledByRetry = @($fixed); originalFailuresStillFailing = @($stillFailing); devicesNow = Get-WurDevices }
}

function Format-WurComparison {
    param($C)
    $l = New-Object System.Collections.Generic.List[string]
    $l.Add('Windows Update: original deployment versus retries')
    $l.Add(('{0,-34} {1,-22} {2,9} {3,7} {4,7} {5,8}' -f 'Run', 'Status', 'Installed', 'Failed', 'Engine', 'Devices'))
    foreach ($r in @($C.runs)) { $l.Add(('{0,-34} {1,-22} {2,9} {3,7} {4,7} {5,8}' -f $r.label, $r.status, $r.installed, $r.failed, $r.engineVersion, $(if ($null -ne $r.devicesWithProblems) { $r.devicesWithProblems } else { '-' }))) }
    $l.Add("Original failures installed by a retry: $(@($C.originalFailuresInstalledByRetry).Count)")
    foreach ($t in @($C.originalFailuresInstalledByRetry)) { $l.Add("  fixed  $t") }
    $l.Add("Original failures that still fail: $(@($C.originalFailuresStillFailing).Count)")
    foreach ($t in @($C.originalFailuresStillFailing)) { $l.Add("  still  $t") }
    $l.Add("Devices with problems now: $(@($C.devicesNow).Count)")
    foreach ($d in @($C.devicesNow)) { $l.Add("  code $($d.problemCode)  $($d.name)  [$($d.deviceId)]") }
    $l -join "`r`n"
}

function Export-WurDiagnostics {
    param([string] $DataRoot, [string] $OutputPath)
    $stamp = (Get-WurNow).ToString('yyyyMMdd-HHmmss')
    if (-not $OutputPath) { $OutputPath = Join-Path ([Environment]::GetFolderPath('Desktop')) "WDB-WindowsUpdate-diagnostics-$env:COMPUTERNAME-$stamp.zip" }
    $work = Join-Path ([IO.Path]::GetTempPath()) "wdb-wu-diag-$stamp"
    New-Item -ItemType Directory -Path $work -Force | Out-Null
    try {
        # Copies only: the originals stay where they are.
        foreach ($rel in 'Updates', 'UpdateRetry', 'reports', 'Deployment') {
            $src = Join-Path $DataRoot $rel
            if (Test-Path -LiteralPath $src) {
                $dst = Join-Path $work $rel
                New-Item -ItemType Directory -Path $dst -Force | Out-Null
                Get-ChildItem -LiteralPath $src -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension -in '.json', '.log', '.txt', '.jsonl', '.1', '.bak', '.corrupt' -and $_.Name -notlike '*.ps1' } | ForEach-Object {
                    $relPath = $_.FullName.Substring($src.Length).TrimStart('\')
                    $target = Join-Path $dst $relPath
                    $tdir = Split-Path -Parent $target
                    if (-not (Test-Path -LiteralPath $tdir)) { New-Item -ItemType Directory -Path $tdir -Force | Out-Null }
                    Copy-Item -LiteralPath $_.FullName -Destination $target -ErrorAction SilentlyContinue
                }
            }
        }
        Write-WurJson (Join-Path $work 'status.json') (Get-WurStatus $DataRoot)
        $cmp = Get-WurComparison $DataRoot
        Write-WurJson (Join-Path $work 'comparison.json') $cmp
        [System.IO.File]::WriteAllText((Join-Path $work 'comparison.txt'), (Format-WurComparison $cmp), (New-Object System.Text.UTF8Encoding($false)))
        Write-WurJson (Join-Path $work 'windows-update-history.json') (Get-WurHistory)
        Write-WurJson (Join-Path $work 'windows-update-events.json') (Get-WurEvents)
        Write-WurJson (Join-Path $work 'devices-with-problems.json') (Get-WurDevices)
        if (Test-Path -LiteralPath $OutputPath) { Remove-Item -LiteralPath $OutputPath -Force }
        Compress-Archive -Path (Join-Path $work '*') -DestinationPath $OutputPath -Force
    } finally {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
    [ordered]@{ zip = $OutputPath; comparison = $cmp }
}

# ------------------------------------------------------------------------------------------------
# Entry point (dot-sourcing only defines the functions)
# ------------------------------------------------------------------------------------------------

if ($MyInvocation.InvocationName -ne '.') {
    try {
        switch ($Mode) {
            'Status' {
                $s = Get-WurStatus $DataRoot
                if ($Json) { $s | ConvertTo-Json -Depth 10 } else { Show-WurStatus $s }
                exit 0
            }
            'Scan' {
                $r = Invoke-WurScan $DataRoot $DriverPolicy
                if ($Json) { $r | ConvertTo-Json -Depth 8 } else {
                    @($r.updates) | Format-Table -AutoSize -Wrap | Out-String -Width 220
                    "Engine $($r.engineVersion), driver policy $($r.driverPolicy). Restart pending: $($r.rebootPending). Installer busy: $($r.installerBusy). Nothing was installed."
                    if ($null -ne $r.devicesNeedingDrivers) {
                        "Devices needing a driver: $(@($r.devicesNeedingDrivers).Count)."
                        foreach ($d in @($r.devicesNeedingDrivers)) { "  $($d['name']) [$($d['class'])]: $($d['why'])" }
                    }
                }
                exit 0
            }
            'HealthAudit' {
                $r = Invoke-WurHealthAudit $DataRoot
                $r.Text
                exit $r.Exit
            }
            'ExportDiagnostics' {
                $r = Export-WurDiagnostics $DataRoot $OutputPath
                "Diagnostics: $($r.zip)"
                Format-WurComparison $r.comparison
                exit 0
            }
            default {
                $sel = switch ($Mode) { 'RetryUpdates' { 'normal' } 'RetryDrivers' { 'drivers' } default { 'all' } }
                $run = Start-WurRetry $DataRoot $sel -Fresh:$Fresh -DriverPolicy $DriverPolicy
                "$(if ($run.resumed) { 'Resumed' } else { 'Started' }) retry $($run.runId) with engine $($run.engineVersion) (task $($run.task))."
                "Log: $($run.log)"
                "Result (when finished): $($run.result)"
                if ($Wait) {
                    $res = Wait-WurRetry $run $WaitMinutes
                    if ($res) { "Finished: $($res['status']). $($res['reason'])"; Format-WurComparison (Get-WurComparison $DataRoot) }
                }
                exit 0
            }
        }
    } catch {
        Write-Output "ERROR: $($_.Exception.Message)"
        exit 1
    }
}
