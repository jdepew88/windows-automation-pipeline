#Requires -Version 5.1
<#
.SYNOPSIS
    Windows Deployment Builder - unattended Windows Update engine.

.DESCRIPTION
    Installs applicable Windows updates through the documented Windows Update Agent (WUA) COM API,
    reboots when required, resumes after each reboot through a SYSTEM scheduled task, and repeats
    until nothing applicable remains. Written independently for this project; no third-party code
    or modules.

    Modes:
      Run   (default) Full engine. Must run elevated (normally as SYSTEM from the scheduled task).
      Scan  Read-only: searches for updates and prints how each one would be handled. Installs
            nothing, writes no state, needs no elevation.

    Final states (result.json, Application event log source "WindowsDeploymentBuilder"):
      Succeeded               Nothing applicable remains.
      CompletedWithFollowUp   Everything else is installed; some updates need a person to
                              finish them (Windows reported that they need an interactive user).
      CompletedWithFailures   Everything else is installed, but some updates failed repeatedly
                              and were given up.
      Failed                  A limit was reached (reboots, runtime, errors) or scanning failed.
      Offline                 No network was available before the runtime limit.

    On Succeeded, CompletedWithFollowUp and CompletedWithFailures the marker <dataRoot>\state\windows-update.done is
    written for the deployment orchestrator. The scheduled task is removed on every final state.

    Coordination (1.1.0, Phase 3): updates are installed and restarts are scheduled only while
    holding the machine-wide install lock shared with the application engine, so Windows Update
    never restarts the computer during an application installation. When the lock stays busy the
    engine exits with WaitingForLock or RebootDeferred (not final) and tries again at the next
    start or hourly trigger. The final states above are unchanged.

    Engine 1.2.0 (deployment reliability):
      - Selection: everything Windows Update offers as applicable (IsInstalled=0, IsHidden=0) is
        installed: recommended updates, and with optionalUpdates=install the optional ones
        (IUpdate.BrowseOnly: optional cumulative previews and optional driver updates). Feature
        updates (category Upgrades, "Feature update to Windows ..." enablement packages) and Insider
        builds are never installed unless featureUpdates=install (Insider: never).
      - An update that CAN request user input (InstallationBehavior.CanRequestUserInput) is no
        longer skipped on that flag alone: it is installed on its own, quietly (ForceQuiet). Only
        when Windows answers that it needs an interactive user, or aborts it, is it reported as
        requiring interaction (CompletedWithFollowUp), and never retried in a loop.
      - Each update is downloaded on its own, so a failed download does not hold back the others
        and the status names the update being downloaded. A transient failure is retried after a
        delay, up to maxAttemptsPerUpdate attempts in total (download and installation count);
        a permanent failure (for example WU_E_NOT_APPLICABLE) is not retried. The HRESULT and its
        name are kept.
      - status.json carries the current update, the attempt, the last error and the counts.
        Download progress (bytes, speed) is not reported: the synchronous WUA calls used here do
        not expose it, and nothing is estimated.
    New final state: CompletedWithFollowUp (only updates that need a person remain).

    Engine 1.3.0 (bare-metal review):
      - An error raised by the engine's own WUA call (an exception, for example a .NET
        0x80131508) is recorded apart from Windows Update's per-update result (errorSource,
        exception), and the next attempt uses a new WUA session.
      - An update whose last attempt fails while Windows has a restart pending is retried once
        after the restart (the engine restarts for it); a second failure is final.

    Engine 2.0.0 (0x80131508 repair, readiness, passes):
      - ROOT CAUSE of the field failures "0x80131508 IndexOutOfRangeException: Index was outside
        the bounds of the array" on every update: New-WduCollection returned its
        Microsoft.Update.UpdateColl through the PowerShell pipeline, which enumerates COM
        collections. The caller therefore received the bare IUpdate (one update), an Object[]
        (several) or $null (none) instead of the collection, and PowerShell's COM property setter
        `$downloader.Updates = ...` / `$installer.Updates = ...` throws IndexOutOfRangeException for
        any value that is not an IUpdateCollection. Reproduced read-only on Windows 11 / PowerShell
        5.1. Every download and installation since engine 1.0.0 failed this way before Windows
        Update was called, so the engine itself never installed anything; Windows' own automatic
        updates installed what was installed, and optional drivers (which Windows does not install
        automatically) were all reported as failed. Retries and component resets could not help.
        Fixed by returning the collection with the unary comma, verifying its type and count
        before every assignment (Assert-WduCollection), and mapping results by update identity.
      - Every Windows Update call runs as a named operation; an exception records the operation,
        exception type, HRESULT, message, script line and stack trace (engineExceptions in
        state.json and result.json). An exception in the engine's own code is ONE engine error,
        not one installer failure per update: the updates' attempts are not used up by it, a batch
        is retried one update at a time to isolate it, and the same exception at the same line
        twice stops the stage (EngineException, technician action) instead of looping, resetting
        components or holding the applications back.
      - Failure categories (category on every failed/attempted update, see Get-WduCategory).
      - First-start readiness (readiness in result.json): network, service start types, Windows
        Update agent enabled, installer/servicing busy, restart already pending (one restart
        before installing anything), a successful search as the proof that the agent is ready
        (bounded retries, never an arbitrary wait), prerequisite classification.
      - Ordered passes: A servicing prerequisites (servicing stack, Defender platform) alone
        first, restart if required, new session, search again; B normal updates (cumulative,
        security, .NET, Defender intelligence, MSRT); C optional updates and drivers, each driver
        on its own with the device it is for (hardware ID, model, class); D verification: search
        again, installed updates must no longer be offered, updates that disappeared are recorded
        as no longer offered (superseded or no longer applicable), devices with problems listed.
      - Components are reset only when the failures point at the update data store or download
        cache (Test-WduResetWarranted), never for engine exceptions, network or not-applicable.

    Engine 2.2.0 (reconciled counts): result.json "ledger" puts every update ever offered in exactly
    one group: installed (drivers, optional, previews counted apart), superseded, installed by
    Windows itself (only when Windows Update's own history says so; QueryHistory, read-only),
    excluded by policy (by reason), failed, needs a person, still applicable. "reconciled" confirms
    the groups add up. It is the WDB search through the Windows Update Agent, not the list Settings
    shows. status.json names its counters (discovered, attempted, installedDrivers,
    installedOptional, installedPreviews) and when the current phase began (phaseSinceUtc).

    Engine 2.3.0 (servicing coordination): before every installation call the engine checks, with
    supported interfaces only, whether Windows can install now: IUpdateInstaller.IsBusy (another
    Windows Update installation, for example Windows' own automatic updates), a Windows Installer
    (MSI) installation in progress (the Global\_MSIExecute mutex) and
    IUpdateInstaller.RebootRequiredBeforeInstallation. While servicing is busy it waits (bounded by
    servicingWaitMinutes, status WaitingForInstaller with the reason) instead of starting an
    installation Windows would refuse with 0x80240016 WU_E_INSTALL_NOT_ALLOWED; updates not tried
    keep their attempt. When Windows needs a restart first, the ordinary restart path runs. A
    ServicingBusy failure that still happens uses at most one attempt of the update in total (later
    ones, up to servicingBusyRetries, are retried after the wait without counting).

    Engine 2.4.0 (post-deployment 5: drivers, lifecycle, restart coordination):
      - Driver policy resolveMissing (drivers=resolveMissing): a Windows Update driver (Type 2) is
        installed only when its DriverHardwareID matches a hardware or compatible ID of a PRESENT
        device (Win32_PnPEntity, read-only) that has a problem code, is an unknown device, or runs on a
        generic fallback driver (Microsoft Basic Display Adapter / Basic Render, Standard VGA, an inbox
        "Standard"/"Generic" driver for display, system, storage, net or media). Optional (BrowseOnly)
        drivers are allowed for such devices. Every other offered driver is recorded as
        "excluded: policy resolveMissing (...)" with its device. Drivers for absent hardware are never
        installed. The search does not add Type='Software' for resolveMissing (only for exclude).
        drivers=include installs every applicable Windows Update driver, optional ones included.
      - Pass M (missing and necessary drivers) runs after pass A, in the order net, display,
        system/chipset, storage, audio, other. Afterwards (in both lifecycles) the ready marker
        <dataRoot>\state\windows-update.ready.json tells the application engine that it may start;
        it is also written when readiness cannot finish (offline, an engine error, a final state).
      - lifecycle=untilFinalization: when a search finds nothing eligible the stage is not final. It
        enters Monitoring (status.json phase Monitoring, restart-safe) and searches again after a
        restart, after a device change and every recheckIntervalHours; a run before nextSearchUtc
        only checks the finalize signal and writes a heartbeat (no Windows Update search). When
        <dataRoot>\state\finalize-requested.json appears the engine makes the final search, installs
        what remains, restarts if needed, searches again and writes the final result. An empty search
        means "no additional applicable updates were found during this search", never that nothing
        can become applicable. maxRuntimeHours bounds active installation time, not monitoring
        (bounded by maxMonitoringHours and the finalize signal). lifecycle=singleRun behaves as 2.3.0.
      - Every search is a record (searches[] in state.json, status.json and result.json) with its
        reason: initial, readiness, afterInstall, afterRestart, afterDriverChange, scheduled, final,
        recovery. Searches never use up an update's attempts; an update that keeps failing becomes
        unresolved and never stops later searches; failing searches back off (bounded).
      - restartOwner=orchestrator: instead of shutdown.exe the engine saves its state, writes
        <dataRoot>\state\restart-requests\windowsUpdate.json and stops at a safe point with phase
        WaitingForRestart; it continues after the restart. Without restartOwner it restarts itself.
      - Searches and downloads never hold the install lock; only each installation batch does, so
        the application engine can install in between.

    Engine 2.5.0 (deployment 6: cumulative record, bounded Settings refresh, timings):
      - Cumulative record: a run started again in the same deployment (the orchestrator's re-check,
        Resume-Deployment -RestartStage, the recovery tool's stage restart) continues the record of
        the earlier runs instead of starting from zero. Install-UpdateEngine.ps1 still archives
        state.json/result.json/status.json (*.bak) and also keeps state.json as previous-state.json;
        the new run imports it when both belong to the same deployment (packageId and
        initializedUtc of <dataRoot>\state\deployment.json, read-only). installed[], restarts[],
        passes[], searches[], the offered updates and the ledger are then cumulative; every record
        carries its run number; result.json adds run, runs[] (one summary per run), runStartedUtc,
        earlierRunFailures[] and counts.installedThisRun. reboots and starts in result.json and
        status.json are cumulative; the reboot limit still counts the current run. Without a
        deployment identity (a manual installation, tests) nothing is carried over. A continuation
        run skips initialDelaySeconds (the session is long settled).
      - Settings refresh: the Update Orchestrator scan is requested without waiting at the first
        empty search of the final verification, so it runs while the confirmation search runs; the
        bounded check afterwards (settingsRefreshMinutes, now 3; polled every
        settingsRefreshPollSeconds) waits only for what is left. A last successful orchestrator scan
        that is newer than the last installation (and not older than settingsRefreshFreshMinutes) is
        AlreadyCurrent: no request, no wait. settingsRefresh.status is Confirmed, AlreadyCurrent,
        Unconfirmed, Refused or NotAvailable. Deployment 6 waited 12.9 and 15.0 minutes here.
      - result.json verificationStatus separates what is known: the WUA verification (final search),
        the Settings refresh, remaining applicable updates and a pending restart; fullyVerified is
        true only when all four are good. An "up to date" updateStateText says when Settings did not
        confirm a check.
      - Timings (result.json timings, seconds): per run and in total, time spent searching,
        downloading, installing, waiting for the install lock, waiting for Windows servicing,
        confirmation waits, verification, the Settings refresh, restarts (request to resume), idle
        monitoring, the initial delay and the network wait; per pass (download, install, lock and
        servicing seconds in passes[]) and per search (durationSeconds in searches[]).
#>
[CmdletBinding()]
param(
    [ValidateSet('Run', 'Scan')]
    [string] $Mode = 'Run',
    [string] $ConfigPath = ''
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$script:EngineVersion = '2.5.0'
# Engine 2.4.0: when this run began, and whether it did active work (searching or installing).
$script:WduRunStart = $null
$script:WduActiveRun = $false
$script:WduFinalizing = $false
$script:WduLifecycleMode = 'singleRun'
# Engine 2.2.0: the phase the status shows and when it began (Set-WduStatus).
$script:WduPhase = ''
$script:WduPhaseSince = ''
# Engine 2.1.0: why the Update Orchestrator API could not be used, and where the state is saved during a refresh.
$script:WduOrchestratorError = ''
$script:WduStatePaths = $null
$script:UpgradeCategoryId = '3689bdc8-b205-4af4-8d4b-a63924c5e9d5'   # WUA category "Upgrades"
$script:MicrosoftUpdateServiceId = '7971f918-a847-4430-9279-4a52d1efe18d'
$script:EventSource = 'WindowsDeploymentBuilder'
$script:Session = $null
$script:LogFile = $null
$script:StatusFile = $null
# What the engine is doing right now, added to every status.json (current update, attempt, last error).
$script:Activity = @{}

<#
    Windows Update Agent and Win32 results (wuerror.h, winerror.h, winhttp.h) that appear when
    downloading or installing, with their documented names. Permanent ones are never retried: the
    update is not applicable, or it can only be finished by a person.
#>
$script:HResults = @{
    # name, meaning, permanent (never retried), category (engine 2.0.0, see Get-WduCategory)
    '0x80240016' = @('WU_E_INSTALL_NOT_ALLOWED', 'another installation is in progress or a restart is pending', $false, 'ServicingBusy')
    '0x80240017' = @('WU_E_NOT_APPLICABLE', 'the update is not applicable to this computer', $true, 'NotApplicable')
    '0x80240020' = @('WU_E_NO_INTERACTIVE_USER', 'the update needs a signed-in user to finish', $true, 'TechnicianRequired')
    '0x80240022' = @('WU_E_ALL_UPDATES_FAILED', 'every update in the operation failed', $false, 'InstallerFailure')
    '0x8024000B' = @('WU_E_CALL_CANCELLED', 'the operation was cancelled', $false, 'ComApiException')
    '0x8024001E' = @('WU_E_SERVICE_STOP', 'the operation stopped because the service or Windows was shutting down', $false, 'NotReady')
    '0x8024001F' = @('WU_E_NO_CONNECTION', 'there is no network connection', $false, 'TransientNetwork')
    '0x8024200D' = @('WU_E_UH_NEEDANOTHERDOWNLOAD', 'more content must be downloaded', $false, 'DownloadFailure')
    '0x8024401C' = @('WU_E_PT_HTTP_STATUS_REQUEST_TIMEOUT', 'the update server did not answer in time', $false, 'TransientNetwork')
    '0x8024402C' = @('WU_E_PT_WINHTTP_NAME_NOT_RESOLVED', 'the update server name could not be resolved', $false, 'TransientNetwork')
    '0x80244022' = @('WU_E_PT_HTTP_STATUS_SERVICE_UNAVAIL', 'the update service was temporarily unavailable (HTTP 503)', $false, 'TransientNetwork')
    '0x80246007' = @('WU_E_DM_NOTDOWNLOADED', 'the update has not been downloaded', $false, 'DownloadFailure')
    '0x80246008' = @('WU_E_DM_FAILTOCONNECTTOBITS', 'the Background Intelligent Transfer Service could not be reached', $false, 'DownloadFailure')
    '0x80070422' = @('ERROR_SERVICE_DISABLED', 'a required service is disabled', $false, 'NotReady')
    '0x80070BC9' = @('ERROR_FAIL_REBOOT_REQUIRED', 'a restart is required before the update can be installed', $false, 'RebootRequired')
    '0x80072EE2' = @('ERROR_INTERNET_TIMEOUT', 'the connection timed out', $false, 'TransientNetwork')
    '0x80072EFD' = @('ERROR_INTERNET_CANNOT_CONNECT', 'the server could not be reached', $false, 'TransientNetwork')
    '0x80072F8F' = @('ERROR_INTERNET_SECURE_FAILURE', 'the secure connection failed (check the date and time)', $false, 'TransientNetwork')
    '0x80092004' = @('CRYPT_E_NOT_FOUND', 'a signature catalog entry was not found (catalog database)', $false, 'DownloadFailure')
    '0x800F0922' = @('CBS_E_INSTALLERS_FAILED', 'the servicing stack could not apply the update', $false, 'InstallerFailure')
    '0x800F081F' = @('CBS_E_SOURCE_MISSING', 'the servicing stack could not find source files (component store repair: DISM /RestoreHealth)', $false, 'InstallerFailure')
    '0x80073701' = @('ERROR_SXS_ASSEMBLY_MISSING', 'a component the update needs is missing (component store repair: DISM /RestoreHealth)', $false, 'InstallerFailure')
    '0x80073712' = @('ERROR_SXS_COMPONENT_STORE_CORRUPT', 'the component store is damaged (component store repair: DISM /RestoreHealth)', $false, 'InstallerFailure')
    # .NET errors (facility 0x13) are raised by code, never by Windows Update's own result. Engine
    # 2.0.0: up to 1.3.0 every 0x80131508 came from the engine itself (see the header); a .NET code
    # in a per-update result would come from that update's own command-line installer.
    '0x80131508' = @('COR_E_INDEXOUTOFRANGE', '.NET "index out of range" exception: raised by code, not a Windows Update result', $false, 'EngineException')
    '0x80131509' = @('COR_E_INVALIDOPERATION', '.NET "invalid operation" exception: raised by code, not a Windows Update result', $false, 'EngineException')
    '0x80004003' = @('E_POINTER', 'null reference raised by code, not a Windows Update result', $false, 'EngineException')
}

<#
    Failure categories (engine 2.0.0). Every failure is recorded with exactly one:
      EngineException     an exception in this engine's own PowerShell code around a WUA call
      ComApiException     the WUA COM call itself raised an error (COMException, WU_E_* code)
      NativeResultFailure Windows Update returned Failed/Aborted for the update (not otherwise known)
      NotApplicable       Windows says the update does not apply (never retried)
      Superseded          offered earlier, no longer offered and not installed (superseded or no
                          longer applicable; WUA does not say which)
      TransientNetwork    the network or the update service was temporarily unavailable
      DownloadFailure     the download failed (BITS, download cache, catalog database)
      InstallerFailure    the update's installer or the servicing stack failed
      RebootRequired      Windows needs a restart before it can install it
      ServicingBusy       another installation or servicing operation is running
      NotReady            the Windows Update service is disabled, stopping or not initialised
      SearchFailure       searching for updates failed
      TechnicianRequired  Windows says a signed-in person is needed
#>
$script:Categories = @('EngineException', 'ComApiException', 'NativeResultFailure', 'NotApplicable', 'Superseded', 'TransientNetwork', 'DownloadFailure', 'InstallerFailure', 'RebootRequired', 'ServicingBusy', 'NotReady', 'SearchFailure', 'TechnicianRequired')

# Categories whose repeated failures point at the data store / download cache, the only problems a
# reset of SoftwareDistribution and catroot2 can fix.
$script:ResetCategories = @('DownloadFailure')
$script:ResetHResultPrefixes = @('0x80246', '0x80248')

# ------------------------------------------------------------------------------------------------
# Small helpers (time, waiting, JSON) - kept as functions so tests can replace them.
# ------------------------------------------------------------------------------------------------

function Get-WduNow { [DateTime]::UtcNow }

function Wait-Wdu { param([int] $Seconds) if ($Seconds -gt 0) { Start-Sleep -Seconds $Seconds } }

function ConvertTo-WduDate {
    param($Value)
    if ($Value -is [DateTime]) { return $Value.ToUniversalTime() }
    [DateTime]::Parse([string] $Value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
}

function Format-WduHResult {
    param($HResult)
    if ($null -eq $HResult) { return '' }
    '0x{0:X8}' -f ([int64] $HResult -band [int64] 4294967295)
}

<# "0x80240017 WU_E_NOT_APPLICABLE (the update is not applicable to this computer)", or the code alone. #>
function Get-WduHResultText {
    param([string] $Hex)
    if (-not $Hex) { return '' }
    $m = $script:HResults[$Hex]
    if ($m) { return "$Hex $($m[0]) ($($m[1]))" }
    return $Hex
}

<# A failure that another attempt cannot fix. #>
function Test-WduPermanentHResult {
    param([string] $Hex)
    $m = $script:HResults[$Hex]
    return [bool] ($m -and $m[2])
}

<#
    Engine 2.0.0: one category for a failure.
      Step       'download', 'install' or 'search'
      Source     'engine' (an exception in this engine's call) or 'windowsUpdate' (WUA's own result)
      Exception  the recorded exception (hashtable from ConvertFrom-WduError), if any
#>
function Get-WduCategory {
    param([string] $Hex, [string] $Step = 'install', [string] $Source = 'windowsUpdate', $Exception = $null, [string] $Result = '')
    if ($Source -eq 'engine') {
        # A COMException carrying a WUA/Win32 code is the API's answer; any other .NET exception is ours.
        $isCom = $Exception -is [System.Collections.IDictionary] -and [string] $Exception['type'] -match 'COMException$'
        if (-not $isCom) { return 'EngineException' }
        $m = $script:HResults[$Hex]
        if ($m -and $m[3] -notin 'EngineException', 'InstallerFailure', 'NativeResultFailure') { return $m[3] }
        if ($Step -eq 'search') { return 'SearchFailure' }
        return 'ComApiException'
    }
    $m = $script:HResults[$Hex]
    if ($m) {
        # A .NET code in a per-update result comes from that update's own command-line installer.
        if ($m[3] -eq 'EngineException') { return 'InstallerFailure' }
        return $m[3]
    }
    if ($Step -eq 'search') { return 'SearchFailure' }
    if ($Step -eq 'download') { return 'DownloadFailure' }
    if ($Result -eq 'Aborted') { return 'TechnicianRequired' }
    return 'NativeResultFailure'
}

<#
    Engine 2.0.0: everything known about an exception, for the log and state.json: the operation
    that was running, exception type, HRESULT, message, inner exceptions, script line and stack.
#>
function ConvertFrom-WduError {
    param($ErrorRecord, [string] $Operation)
    $ex = $ErrorRecord
    $inv = $null
    $stack = ''
    if ($ErrorRecord -is [System.Management.Automation.ErrorRecord]) {
        $ex = $ErrorRecord.Exception
        $inv = $ErrorRecord.InvocationInfo
        $stack = [string] $ErrorRecord.ScriptStackTrace
    }
    # PowerShell wraps exceptions raised by a COM property setter or method call; report the real one.
    $root = $ex
    $wrappers = @('System.Management.Automation.MethodInvocationException', 'System.Management.Automation.SetValueInvocationException',
                  'System.Management.Automation.GetValueInvocationException', 'System.Reflection.TargetInvocationException', 'System.Management.Automation.RuntimeException')
    while ($root -and $root.InnerException -and ($wrappers -contains $root.GetType().FullName)) { $root = $root.InnerException }
    $chain = @()
    $e = $ex
    while ($e) { $chain += ('{0} ({1}): {2}' -f $e.GetType().FullName, (Format-WduHResult $e.HResult), $e.Message); $e = $e.InnerException }
    [ordered]@{
        operation  = $Operation
        type       = $(if ($root) { $root.GetType().FullName } else { '' })
        hresult    = $(if ($root) { Format-WduHResult $root.HResult } else { '' })
        message    = $(if ($root) { [string] $root.Message } else { '' })
        chain      = @($chain)
        line       = $(if ($inv) { [int] $inv.ScriptLineNumber } else { 0 })
        statement  = $(if ($inv -and $inv.Line) { ([string] $inv.Line).Trim() } else { '' })
        script     = $(if ($inv -and $inv.ScriptName) { Split-Path -Leaf $inv.ScriptName } else { '' })
        stack      = $stack
        engineVersion = $script:EngineVersion
        atUtc      = (Get-WduNow).ToString('o')
    }
}

<# Identity of an exception for "the same failure again": operation, type and line. #>
function Get-WduExceptionSignature {
    param($Info)
    if (-not $Info) { return '' }
    '{0}|{1}|{2}' -f $Info['operation'], $Info['type'], $Info['line']
}

function Format-WduException {
    param($Info)
    if (-not $Info) { return '' }
    $where = $(if ([int] $Info['line'] -gt 0) { " at $($Info['script']) line $($Info['line']): $($Info['statement'])" } else { '' })
    "$($Info['operation']) raised $($Info['type']) $($Info['hresult']): $($Info['message'])$where"
}

function ConvertTo-WduHashtable {
    param($InputObject)
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        $h = @{}
        foreach ($k in $InputObject.Keys) { $h[$k] = ConvertTo-WduHashtable $InputObject[$k] }
        return $h
    }
    if ($InputObject -is [System.Management.Automation.PSCustomObject]) {
        $h = @{}
        foreach ($p in $InputObject.PSObject.Properties) { $h[$p.Name] = ConvertTo-WduHashtable $p.Value }
        return $h
    }
    if ($InputObject -is [System.Collections.IEnumerable] -and $InputObject -isnot [string]) {
        return , @($InputObject | ForEach-Object { ConvertTo-WduHashtable $_ })
    }
    return $InputObject
}

function Write-WduJson {
    param([string] $Path, $Value)
    $json = $Value | ConvertTo-Json -Depth 10
    $tmp = "$Path.tmp"
    [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Read-WduJson {
    param([string] $Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    ConvertTo-WduHashtable (Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json)
}

# ------------------------------------------------------------------------------------------------
# Configuration, paths, logging, status
# ------------------------------------------------------------------------------------------------

# Every configuration value and its default (engine 2.0.0: also applied by Invoke-WduMain).
$script:ConfigDefaults = @{
    dataRoot             = 'C:\ProgramData\WindowsDeploymentBuilder'
    taskPath             = '\WindowsDeploymentBuilder\'
    taskName             = 'WindowsUpdate'
    mutexName            = 'Global\WindowsDeploymentBuilder-WindowsUpdate'
    drivers              = 'exclude'
    featureUpdates       = 'skip'
    optionalUpdates      = 'skip'
    # Engine 2.1.0: $null = follow optionalUpdates (a configuration written before schema 10).
    previewUpdates       = $null
    settingsRefresh      = $true
    # Engine 2.5.0: a bounded check (was 15 minutes of waiting); the request is made earlier, without waiting.
    settingsRefreshMinutes = 3
    settingsRefreshPollSeconds = 10
    settingsRefreshFreshMinutes = 180    # an orchestrator scan newer than the last installation and this recent needs no new request
    microsoftUpdate      = $false
    maxReboots           = 10
    maxAttemptsPerUpdate = 3
    retryDelaySeconds    = 120
    maxRuntimeHours      = 6
    maxErrors            = 5
    networkWaitMinutes   = 15
    confirmationScans    = 1
    confirmationDelaySeconds = 60
    resetComponentsOnce  = $true
    rebootWarningSeconds = 60
    initialDelaySeconds  = 60
    lockWaitMinutes      = 60
    # Engine 2.3.0: how long to wait for busy servicing before an installation call, and how many
    # further ServicingBusy failures of one update are retried without using an attempt.
    servicingWaitMinutes = 30
    servicingBusyRetries = 3
    excludedKbs          = @()
    # Engine 2.0.0
    readinessSearchAttempts     = 4     # searches that may fail while the agent initialises
    readinessSearchDelaySeconds = 90    # between them (bounded; readiness = a search succeeding)
    readinessRestart            = $true # restart once before installing when a restart is already pending
    maxEngineExceptions         = 2     # the same engine exception this often stops the stage
    verifyDevices               = $true # pass D lists devices with problems
    # Retry Windows Update (Invoke-WindowsUpdateRetry.ps1) runs the same engine with its own folder,
    # marker and task, so the original deployment's records are never overwritten.
    workFolder                  = 'Updates'              # below dataRoot
    markerName                  = 'windows-update.done'  # in dataRoot\state
    selection                   = 'configured'           # configured | normal (no drivers/optional) | drivers
    # Engine 2.4.0
    lifecycle                   = 'singleRun'            # singleRun | untilFinalization
    recheckIntervalHours        = 3                      # scheduled searches while Monitoring
    maxMonitoringHours          = 168                    # Monitoring without a finalize signal (the task's hourly trigger lasts 7 days)
    searchBackoffMinutes        = 15                     # first backoff after a search that keeps failing (doubles, at most recheckIntervalHours)
    maxSearchFailureRuns        = 3                      # final search: runs whose search kept failing before the stage stops
    maxSearchRecords            = 100                    # search records kept in state.json
    finalizeSignal              = ''                     # '' = <dataRoot>\state\finalize-requested.json (untilFinalization only)
    readyMarker                 = ''                     # '' = <dataRoot>\state\windows-update.ready.json for the deployment run; 'none' = never
    restartRequests             = ''                     # '' = <dataRoot>\state\restart-requests
    restartOwner                = ''                     # 'orchestrator' = request restarts instead of restarting
    searchReason                = ''                     # forces the reason of every search record (Retry Windows Update: recovery)
    restartRequestWaitMinutes   = 120                    # a restart request not honoured in this boot after this long ends the wait
    restartRequestFinalizeWaitMinutes = 30               # the same while the deployment finalizes (0 = at once)
    # Engine 2.5.0
    carryOverRuns               = $true                  # a run started again in the same deployment continues the earlier record
}

function Get-WduConfig {
    param([string] $Path)
    if (-not $Path) { $Path = Join-Path $PSScriptRoot 'config.json' }
    $raw = Read-WduJson $Path
    if (-not $raw) { throw "Configuration file not found: $Path" }
    $defaults = $script:ConfigDefaults
    foreach ($k in @($defaults.Keys)) { if (-not $raw.ContainsKey($k)) { $raw[$k] = $defaults[$k] } }
    $raw.excludedKbs = @($raw.excludedKbs | Where-Object { $_ } | ForEach-Object { ([string] $_).ToUpperInvariant() })
    return $raw
}

function Get-WduPaths {
    param([hashtable] $Config)
    $folder = $(if ($Config.ContainsKey('workFolder') -and $Config.workFolder) { [string] $Config.workFolder } else { 'Updates' })
    $marker = $(if ($Config.ContainsKey('markerName') -and $Config.markerName) { [string] $Config.markerName } else { 'windows-update.done' })
    $root = Join-Path $Config.dataRoot $folder
    $stateDir = Join-Path $Config.dataRoot 'state'
    # Engine 2.4.0: the ready marker belongs to the deployment's own run (Retry Windows Update has none).
    # Lead integration: the shared files always live in <dataRoot>\state (only their names come from the
    # configuration), so a run with another data folder (a test, a copy) never writes anywhere else.
    $ready = $(if ($Config.ContainsKey('readyMarker') -and $Config.readyMarker) { [string] $Config.readyMarker } else { '' })
    if ($ready -eq 'none') { $ready = '' }
    elseif ($ready) { $ready = Join-Path $stateDir (Split-Path -Leaf $ready) }
    elseif ($folder -eq 'Updates') { $ready = Join-Path $stateDir 'windows-update.ready.json' }
    $finalize = Join-Path $stateDir $(if ($Config.ContainsKey('finalizeSignal') -and $Config.finalizeSignal) { Split-Path -Leaf ([string] $Config.finalizeSignal) } else { 'finalize-requested.json' })
    $requests = Join-Path $stateDir $(if ($Config.ContainsKey('restartRequests') -and $Config.restartRequests) { Split-Path -Leaf ([string] $Config.restartRequests) } else { 'restart-requests' })
    @{
        Root     = $root
        Logs     = Join-Path $root 'logs'
        Log      = Join-Path (Join-Path $root 'logs') 'engine.log'
        State    = Join-Path $root 'state.json'
        Status   = Join-Path $root 'status.json'
        Result   = Join-Path $root 'result.json'
        MarkerDir = $stateDir
        Marker   = Join-Path $stateDir $marker
        Ready    = $ready
        Finalize = $finalize
        RestartRequests = $requests
        RestartRequest = Join-Path $requests 'windowsUpdate.json'
    }
}

function Write-WduLog {
    param([string] $Message, [ValidateSet('INFO', 'WARN', 'ERROR')] [string] $Level = 'INFO')
    $line = '{0}  {1,-5}  {2}' -f (Get-WduNow).ToString('yyyy-MM-dd HH:mm:ss'), $Level, $Message
    Write-Verbose $line
    if (-not $script:LogFile) { return }
    for ($i = 0; $i -lt 3; $i++) {
        try { [System.IO.File]::AppendAllText($script:LogFile, $line + "`r`n"); return }
        catch { Start-Sleep -Milliseconds 200 }
    }
}

function Limit-WduLogSize {
    param([string] $Path, [int64] $MaxBytes = 5MB)
    if ((Test-Path -LiteralPath $Path) -and (Get-Item -LiteralPath $Path).Length -gt $MaxBytes) {
        Move-Item -LiteralPath $Path -Destination "$Path.1" -Force
    }
}

function Set-WduStatus {
    param([string] $Phase, [string] $Detail = '', [hashtable] $State)
    if (-not $script:StatusFile) { return }
    $o = [ordered]@{
        phase      = $Phase
        detail     = $Detail
        updatedUtc = (Get-WduNow).ToString('o')
        computer   = $env:COMPUTERNAME
        version    = $script:EngineVersion
    }
    # Engine 2.2.0: when this phase began (unchanged while the phase stays the same).
    if ($script:WduPhase -ne $Phase -or -not $script:WduPhaseSince) { $script:WduPhase = $Phase; $script:WduPhaseSince = (Get-WduNow).ToString('o') }
    $o.phaseSinceUtc = $script:WduPhaseSince
    if ($State) {
        # Engine 2.5.0: cumulative over the runs of this deployment (the current run apart).
        $o.starts = [int] $State['priorStarts'] + [int] $State.starts
        $o.reboots = [int] $State['priorReboots'] + [int] $State.reboots
        $o.run = [Math]::Max(1, [int] $State['run'])
        $o.installed = @($State.installed).Count
        # Engine 2.2.0: separate, named counters (never "x / y" of different sets).
        $o.discovered = @($State.offered.Keys).Count
        $o.attempted = @($State.attempts.Keys).Count
        $o.installedDrivers = @($State.installed | Where-Object { $_ -is [hashtable] -and $_['driver'] }).Count
        $o.installedOptional = @($State.installed | Where-Object { $_ -is [hashtable] -and $_['optional'] -and -not $_['driver'] -and -not $_['preview'] }).Count
        $o.installedPreviews = @($State.installed | Where-Object { $_ -is [hashtable] -and $_['preview'] }).Count
        # Given up so far (permanent or out of attempts), and updates that need a person.
        $o.failed = @($State.attempts.Values | Where-Object { $_ -and $_['gaveUp'] }).Count
        # Engine 2.4.0: lifecycle telemetry for the deployment monitor and the orchestrator.
        $o.lifecycle = Get-WduLifecycle $Phase $State
        $o.lifecycleMode = $script:WduLifecycleMode
        $o.currentActivity = $Detail
        $o.heartbeatUtc = $o.updatedUtc
        $o.lastSearchUtc = $State['lastSearchUtc']
        $o.lastSuccessfulSearchUtc = $State['lastSuccessfulSearchUtc']
        $o.nextSearchUtc = $(if ($State['monitoring']) { $State['nextSearchUtc'] } else { $null })
        $o.lastProgressUtc = $State['lastProgressUtc']
        $o.counts = Get-WduCounts $State
        $o.pendingRestart = [bool] ($State['pendingRestart'] -or $Phase -in 'Rebooting', 'RebootDeferred', 'WaitingForRestart')
        $o.finalVerification = Get-WduFinalVerification $State
        $o.readyMarkerWritten = [bool] $State['readyMarker']
        $o.hardware = Get-WduHardwareSummary $State
        $o.searches = @(@($State['searches']) | Where-Object { $_ } | Select-Object -Last 10)
    }
    # Engine 1.2.0: what it is doing now. Download progress is never estimated (not exposed by the calls used).
    foreach ($k in 'current', 'attempt', 'maxAttempts', 'lastError', 'lastErrorUtc', 'queued') { if ($script:Activity.ContainsKey($k)) { $o[$k] = $script:Activity[$k] } }
    $o.progress = 'unavailable'
    try { Write-WduJson $script:StatusFile $o } catch { Write-WduLog "Could not write status: $($_.Exception.Message)" 'WARN' }
}

function Write-WduEvent {
    param([int] $EventId, [string] $Message, [ValidateSet('Information', 'Warning', 'Error')] [string] $EntryType = 'Information')
    try {
        if (-not [System.Diagnostics.EventLog]::SourceExists($script:EventSource)) {
            New-EventLog -LogName Application -Source $script:EventSource
        }
        Write-EventLog -LogName Application -Source $script:EventSource -EventId $EventId -EntryType $EntryType -Message $Message
    } catch {
        Write-WduLog "Could not write event $EventId to the Application log: $($_.Exception.Message)" 'WARN'
    }
}

# ------------------------------------------------------------------------------------------------
# State
# ------------------------------------------------------------------------------------------------

function New-WduState {
    @{
        version         = 1
        firstStartUtc   = $null
        starts          = 0
        reboots         = 0
        errors          = 0
        offlineStarts   = 0
        everOnline      = $false
        componentReset  = $false
        attempts        = @{}
        installed       = @()
        final           = $null
        # Engine 2.0.0
        readiness       = $null   # first-start readiness checks (Get-WduReadiness)
        pass            = ''      # A, B, C or D: the pass the last installation belonged to
        passes          = @()     # history: { pass, startedUtc, updates }
        engineExceptions = @()    # every exception in the engine's own calls, with line and stack
        offered         = @{}     # every update ever offered: id -> { title, kbs, kind, pass, firstSeenUtc }
        restarts        = @()     # restart history: { atUtc, reason, pass }
        stopReason      = ''      # why processing stopped
        # Engine 2.1.0
        settingsRefresh = $null   # the last Update Orchestrator scan request (what Settings shows)
        settingsRefreshes = 0     # how many were made (at most 2 per run)
        installedAtRefresh = -1   # installed count when the last one was made
        # Engine 2.4.0
        searches        = @()     # search records { id, reason, startedUtc, completedUtc, found, ... }
        lastSearchUtc   = $null
        lastSuccessfulSearchUtc = $null
        lastSearchBoot  = ''      # boot in which the last search ran (a new boot means afterRestart)
        nextSearchUtc   = $null   # Monitoring: when the next scheduled search is due
        nextSearchReason = ''     # reason of the next search (afterRestart after a requested restart)
        searchFailureRuns = 0     # consecutive runs whose search kept failing (bounded backoff)
        monitoring      = $false  # untilFinalization: nothing eligible was left after a search
        monitoringSinceUtc = $null
        finalization    = $null   # { status NotStarted|Running|Completed, requestedUtc, by, reason, seenUtc }
        pendingRestart  = $null   # restart request written for the orchestrator (restartOwner)
        readyMarker     = $null   # content of the ready marker once written
        activeSeconds   = 0       # untilFinalization: time spent searching and installing (maxRuntimeHours)
        lastProgressUtc = $null
        lastHeartbeatUtc = $null
        devices         = $null   # latest device report { atUtc, inventoryAvailable, count, stillMissing[] }
        deviceSignature = ''      # devices that need a driver, as of the last search
        driverDecisions = @{}     # driver update id -> { title, hardwareID, device, need, decision }
        # Engine 2.5.0: the runs of this deployment (cumulative record) and timings
        run             = 1       # this run's number in the deployment (2 and more: continued after a relaunch)
        deploymentId    = ''      # packageId|initializedUtc of <dataRoot>\state\deployment.json ('' = none)
        history         = @()     # summaries of the earlier runs of this deployment
        priorReboots    = 0       # restarts of the earlier runs
        priorStarts     = 0
        deploymentFirstStartUtc = $null
        runTrigger      = $null   # why this run started { kind first|continuation, message }
        runInstalledStart = 0     # installed[] entries carried over from earlier runs
        timings         = @{}     # seconds of this run by activity (Add-WduTime)
        idleSinceUtc    = $null   # Monitoring began (idle until the next active run)
        settingsRequest = $null   # an Update Orchestrator scan requested without waiting { requestedUtc, before, when }
        settingsRequests = 0      # scan requests made in this run (bounded)
        finishedUtc     = $null   # when this run wrote its final result
    }
}

function Read-WduState {
    param([hashtable] $Paths)
    $s = $null
    try { $s = Read-WduJson $Paths.State }
    catch {
        Write-WduLog "State file unreadable ($($_.Exception.Message)); keeping a copy and starting over." 'WARN'
        Copy-Item -LiteralPath $Paths.State -Destination "$($Paths.State).corrupt" -Force -ErrorAction SilentlyContinue
    }
    $fresh = New-WduState
    if (-not $s) { return $fresh }
    foreach ($k in @($fresh.Keys)) { if (-not $s.ContainsKey($k)) { $s[$k] = $fresh[$k] } }
    if ($null -eq $s.attempts) { $s.attempts = @{} }
    if ($null -eq $s.offered -or $s.offered -isnot [hashtable]) { $s.offered = @{} }
    $s.installed = @($s.installed | Where-Object { $_ })
    foreach ($k in 'passes', 'engineExceptions', 'restarts', 'searches', 'history') { $s[$k] = @($s[$k] | Where-Object { $_ }) }
    if ($s.driverDecisions -isnot [hashtable]) { $s.driverDecisions = @{} }
    if ($s.timings -isnot [hashtable]) { $s.timings = @{} }
    return $s
}

function Save-WduState { param([hashtable] $State, [hashtable] $Paths) Write-WduJson $Paths.State $State }

# ------------------------------------------------------------------------------------------------
# Windows Update Agent adapter. Everything that touches the system lives here.
# Update objects returned to the engine are hashtables:
#   Id, Revision, Title, Kbs[], IsDriver, IsUpgrade, IsOptional, NeedsUserInput, IsDownloaded, Native
# ------------------------------------------------------------------------------------------------

function Get-WduSession {
    if (-not $script:Session) {
        $script:Session = New-Object -ComObject 'Microsoft.Update.Session'
        $script:Session.ClientApplicationID = 'Windows Deployment Builder'
    }
    $script:Session
}

function Get-WduAvailableUpdates {
    param([hashtable] $Config)
    $searcher = (Get-WduSession).CreateUpdateSearcher()
    if ($Config.microsoftUpdate) {
        $sm = New-Object -ComObject 'Microsoft.Update.ServiceManager'
        $sm.ClientApplicationID = 'Windows Deployment Builder'
        # 7 = asfAllowPendingRegistration + asfAllowOnlineRegistration + asfRegisterServiceWithAU
        [void] $sm.AddService2($script:MicrosoftUpdateServiceId, 7, '')
        $searcher.ServerSelection = 3   # ssOthers
        $searcher.ServiceID = $script:MicrosoftUpdateServiceId
    }
    $criteria = "IsInstalled=0 and IsHidden=0"
    # Engine 2.4.0: only "exclude" leaves drivers out of the search; include and resolveMissing need them.
    if ($Config.drivers -eq 'exclude') { $criteria += " and Type='Software'" }
    $result = $searcher.Search($criteria)
    if ($result.ResultCode -notin 2, 3) { throw "Windows Update search returned result code $($result.ResultCode)." }
    $list = @()
    foreach ($u in $result.Updates) {
        $cats = @()
        foreach ($c in $u.Categories) { $cats += ([string] $c.CategoryID).ToLowerInvariant() }
        $kbs = @()
        foreach ($k in $u.KBArticleIDs) { $kbs += "KB$k" }
        $title = [string] $u.Title
        $isDriver = ([int] $u.Type -eq 2)
        # Engine 2.0.0: which device a driver update is for (IWindowsDriverUpdate), when Windows says.
        $driver = $null
        if ($isDriver) {
            $driver = [ordered]@{}
            foreach ($p in 'DriverHardwareID', 'DriverModel', 'DriverManufacturer', 'DriverClass', 'DriverProvider') {
                try { $v = $u.$p; if ($null -ne $v -and "$v") { $driver[$p.Substring(6, 1).ToLowerInvariant() + $p.Substring(7)] = [string] $v } } catch { }
            }
            try { if ($u.DriverVerDate) { $driver.verDate = ([DateTime] $u.DriverVerDate).ToString('yyyy-MM-dd') } } catch { }
        }
        $list += @{
            Id             = [string] $u.Identity.UpdateID
            Revision       = [int] $u.Identity.RevisionNumber
            Title          = $title
            Kbs            = $kbs
            IsDriver       = $isDriver
            Driver         = $driver
            Categories     = $cats
            # A feature update by category, or an enablement package that switches the Windows version.
            IsUpgrade      = ($cats -contains $script:UpgradeCategoryId) -or (Test-WduFeatureTitle $title)
            IsInsider      = ($title -match '(?i)\bInsider Preview\b')
            IsOptional     = [bool] $u.BrowseOnly
            AutoSelect     = $(try { [bool] $u.AutoSelectOnWebSites } catch { $false })
            NeedsUserInput = [bool] $u.InstallationBehavior.CanRequestUserInput
            IsDownloaded   = [bool] $u.IsDownloaded
            SizeBytes      = $(try { [int64] $u.MaxDownloadSize } catch { [int64] 0 })
            Native         = $u
        }
    }
    return , $list
}

<#
    Engine 2.1.0: what kind of update this is, for the policy and the report.
      servicingStack, defenderPlatform, defenderIntelligence, msrt, cumulative, security, dotnet,
      windowsPreview, dotnetPreview (optional non-security previews), driver, firmware, feature,
      insider, other
    Titles are Microsoft's own naming ("2026-11 Cumulative Update Preview for Windows 11 ...",
    "... Cumulative Update Preview for .NET Framework ...", "Security Intelligence Update for
    Microsoft Defender Antivirus ...", "Windows Malicious Software Removal Tool ..."); categories
    and the driver class are used where Windows gives them.
#>
function Get-WduUpdateClass {
    param([hashtable] $U)
    $t = [string] $U['Title']
    $cats = @($U['Categories'])
    if ($U['IsDriver']) {
        $dc = $(if ($U['Driver'] -is [System.Collections.IDictionary]) { [string] $U['Driver']['class'] } else { '' })
        if ($dc -match '(?i)firmware' -or $t -match '(?i)\bfirmware\b') { return 'firmware' }
        return 'driver'
    }
    if ($U['IsUpgrade']) { return 'feature' }
    if ($U['IsInsider']) { return 'insider' }
    if ($t -match '(?i)\bServicing Stack Update\b') { return 'servicingStack' }
    if ($t -match '(?i)antimalware platform' -or @($U['Kbs']) -contains 'KB4052623') { return 'defenderPlatform' }
    if ($t -match '(?i)Security Intelligence Update|Definition Update' -or $cats -contains 'e0789628-ce08-4437-be74-2495b842f43b') { return 'defenderIntelligence' }
    if ($t -match '(?i)Malicious Software Removal Tool') { return 'msrt' }
    if ($t -match '(?i)\bPreview\b') { return $(if ($t -match '(?i)\.NET') { 'dotnetPreview' } else { 'windowsPreview' }) }
    if ($t -match '(?i)\.NET') { return 'dotnet' }
    if ($t -match '(?i)\bCumulative Update\b') { return 'cumulative' }
    if ($t -match '(?i)\bSecurity Update\b' -or $cats -contains '0fa1201d-4330-4fa8-8ae9-b877473b6441') { return 'security' }
    return 'other'
}

<# Adds Class, IsPreview and IsFirmware to an update (also to simulated ones in the tests). #>
function Set-WduUpdateClass {
    param([hashtable] $U)
    $U.Class = Get-WduUpdateClass $U
    $U.IsPreview = $U.Class -in 'windowsPreview', 'dotnetPreview'
    $U.IsFirmware = $U.Class -eq 'firmware'
}

<# Titles of updates that move Windows to another version, whatever their category. #>
function Test-WduFeatureTitle {
    param([string] $Title)
    return ($Title -match '(?i)^\s*(Feature update to Windows|Upgrade to Windows)\b')
}

<#
    Engine 2.0.0: the pass an update belongs to.
      A  servicing prerequisites installed on their own first: servicing stack updates and the
         Microsoft Defender antimalware platform (KB4052623, needed before security intelligence)
      B  normal updates: cumulative, security, .NET, Defender intelligence, MSRT, other software
      C  optional updates (BrowseOnly: optional cumulative previews) and every driver
#>
function Get-WduPass {
    param([hashtable] $U)
    # Engine 2.4.0: M = drivers for present devices that need one (after A, before B).
    if (Test-WduNeededDriver $U) { return 'M' }
    if ($U.IsDriver -or $U.IsOptional -or $U['IsPreview']) { return 'C' }
    $kbs = @($U.Kbs)
    if ($U.Title -match '(?i)\bServicing Stack Update\b' -or $U.Title -match '(?i)antimalware platform' -or $kbs -contains 'KB4052623') { return 'A' }
    return 'B'
}

function Get-WduPassName {
    param([string] $Pass)
    switch ($Pass) { 'A' { 'Pass A - servicing prerequisites' } 'M' { 'Pass M - missing and necessary drivers' } 'B' { 'Pass B - normal updates' } 'C' { 'Pass C - optional updates and drivers' } 'D' { 'Pass D - final verification' } default { '' } }
}

<# Why an update is a prerequisite (pass A), for the readiness record. #>
function Get-WduPrerequisiteReason {
    param([hashtable] $U)
    if ($U.Title -match '(?i)\bServicing Stack Update\b') { return 'servicing stack update: installed before other updates' }
    return 'Microsoft Defender antimalware platform: installed before security intelligence updates'
}

<# Start type and status of the services Windows Update needs (read-only). #>
function Get-WduServiceStates {
    $out = [ordered]@{}
    foreach ($n in 'wuauserv', 'bits', 'cryptsvc', 'TrustedInstaller') {
        try {
            $s = Get-Service -Name $n -ErrorAction Stop
            $out[$n] = [ordered]@{ status = [string] $s.Status; startType = $(try { [string] $s.StartType } catch { 'Unknown' }) }
        } catch { $out[$n] = [ordered]@{ status = 'Missing'; startType = 'Missing' } }
    }
    $out
}

<# IAutomaticUpdates2.ServiceEnabled: whether the components Windows Update needs are available. #>
function Test-WduAgentEnabled {
    try { return [bool] (New-Object -ComObject 'Microsoft.Update.AutoUpdate').ServiceEnabled } catch { return $null }
}

<# Devices Device Manager reports a problem for (ConfigManagerErrorCode other than 0), read-only. #>
function Get-WduDeviceProblems {
    $list = @()
    try {
        foreach ($d in @(Get-CimInstance -ClassName Win32_PnPEntity -ErrorAction Stop)) {
            $code = 0
            try { $code = [int] $d.ConfigManagerErrorCode } catch { }
            if ($code -ne 0) { $list += [ordered]@{ name = [string] $d.Name; deviceId = [string] $d.DeviceID; problemCode = $code; hardwareIds = @($d.HardwareID | Where-Object { $_ }) } }
        }
    } catch { Write-WduLog "Device check failed: $($_.Exception.Message)" 'WARN' }
    return , $list
}

# ------------------------------------------------------------------------------------------------
# Engine 2.4.0: devices and the resolveMissing driver policy (read-only)
# ------------------------------------------------------------------------------------------------

<#
    Every device Windows knows now (Win32_PnPEntity), with its driver provider when Windows reports
    one (Win32_PnPSignedDriver). Read-only. Returns $null when the inventory cannot be read, so the
    caller never mistakes "unknown" for "no device needs a driver".
#>
function Get-WduPnpDevices {
    $providers = @{}
    try {
        foreach ($s in @(Get-CimInstance -ClassName Win32_PnPSignedDriver -ErrorAction Stop)) {
            if ($s.DeviceID) { $providers[([string] $s.DeviceID).ToUpperInvariant()] = @{ provider = [string] $s.DriverProviderName; inf = [string] $s.InfName } }
        }
    } catch { Write-WduLog "Driver provider inventory unavailable: $($_.Exception.Message)" 'WARN' }
    $list = @()
    try {
        foreach ($d in @(Get-CimInstance -ClassName Win32_PnPEntity -ErrorAction Stop)) {
            $id = [string] $d.DeviceID
            $code = 0
            try { $code = [int] $d.ConfigManagerErrorCode } catch { }
            $present = $true
            try { if ($null -ne $d.Present) { $present = [bool] $d.Present } } catch { }
            $p = $providers[$id.ToUpperInvariant()]
            $list += @{
                name = [string] $d.Name; deviceId = $id; class = [string] $d.PNPClass; problemCode = $code; present = $present
                hardwareIds = @($d.HardwareID | Where-Object { $_ } | ForEach-Object { [string] $_ })
                compatibleIds = @($d.CompatibleID | Where-Object { $_ } | ForEach-Object { [string] $_ })
                service = [string] $d.Service; manufacturer = [string] $d.Manufacturer
                provider = $(if ($p) { [string] $p.provider } else { '' }); inf = $(if ($p) { [string] $p.inf } else { '' })
            }
        }
    } catch {
        Write-WduLog "Device inventory failed: $($_.Exception.Message)" 'WARN'
        return $null
    }
    return , $list
}

# Problem codes that do not mean "this device needs a driver": disabled (22, 29), not present
# (24, 45), being removed (21, 47) and waiting for a restart to finish its driver (14).
$script:NotDriverProblemCodes = @(14, 21, 22, 24, 29, 45, 47)
# Classes whose inbox "Standard"/"Generic" drivers count as a fallback for resolveMissing.
# Lead decision (PD5): storage controllers (HDC, SCSIAdapter) are not replaced while their inbox driver works
# (a Standard AHCI controller boots Windows; a replacement is a risk, not a necessity). A storage device
# with a problem code is still resolved.
$script:FallbackClasses = @('Display', 'System', 'Net', 'MEDIA')

<#
    Why a device needs a driver, or '' when it has a working one.
      absent   not present (never gets a driver)
      problem  a Device Manager problem code (28 = no driver installed, 1, 10, 18, 31, 37, 39, 43 ...)
      unknown  an unknown device (no class)
      generic  runs on a generic fallback driver
#>
function Get-WduDeviceNeed {
    param([System.Collections.IDictionary] $Device)
    $code = [int] $Device['problemCode']
    if (-not $Device['present'] -or $code -in 24, 45) { return @{ need = 'absent'; why = 'not present' } }
    if ($script:NotDriverProblemCodes -contains $code) { return @{ need = ''; why = "problem code $code (not a missing driver)" } }
    $class = [string] $Device['class']
    $name = [string] $Device['name']
    # A USB device that did not answer Windows (descriptor or reset failure) is a hardware, cable or
    # port problem; no driver exists for these placeholder IDs.
    if (@($Device['hardwareIds']) -match '(?i)^USB\\(DEVICE_DESCRIPTOR_FAILURE|RESET_FAILURE|SET_ADDRESS_FAILURE|CONFIG_DESCRIPTOR_FAILURE)') { return @{ need = ''; why = "problem code $code (the USB device did not answer Windows; hardware, not a missing driver)" } }
    if ($code -ne 0) { return @{ need = 'problem'; why = $(if ($code -eq 28) { 'problem code 28: no driver installed' } else { "problem code $code" }) } }
    if (-not $class -or $class -eq 'Unknown' -or $name -match '(?i)^Unknown device') { return @{ need = 'unknown'; why = 'unknown device' } }
    $service = [string] $Device['service']
    if ($service -in 'BasicDisplay', 'BasicRender', 'VgaSave' -or $name -match '(?i)Microsoft Basic (Display Adapter|Render Driver)|Standard VGA') {
        return @{ need = 'generic'; why = "generic fallback driver ($name)" }
    }
    $provider = [string] $Device['provider']
    $inbox = (-not $provider -or $provider -match '(?i)^Microsoft')
    $standard = ([string] $Device['manufacturer'] -match '(?i)^\(?\s*(Standard|Generic)\b' -or $name -match '(?i)^(Standard|Generic)\b')
    if ($inbox -and $standard -and $script:FallbackClasses -contains $class) { return @{ need = 'generic'; why = "inbox generic driver ($name, $([string] $Device['manufacturer']))" } }
    return @{ need = ''; why = 'working driver' }
}

<# Priority of a device class in the missing-driver pass: net, display, system/chipset, storage, audio, other. #>
function Get-WduDriverPriority {
    param([string] $Class)
    switch -Regex ($Class) {
        '^(?i)Net$' { return @(0, 'net') }
        '^(?i)Display$' { return @(1, 'display') }
        '^(?i)System$' { return @(2, 'system') }
        '^(?i)(HDC|SCSIAdapter)$' { return @(3, 'storage') }
        '^(?i)(MEDIA|AudioEndpoint)$' { return @(4, 'audio') }
    }
    return @(5, 'other')
}

<#
    Devices that still need a driver (present, and Get-WduDeviceNeed says why), for the ready marker,
    the status and the result. $null when the inventory could not be read.
#>
function Get-WduDevicesNeedingDrivers {
    param($Devices)
    if ($null -eq $Devices) { return $null }
    $out = @()
    foreach ($d in @($Devices)) {
        if ($d -isnot [System.Collections.IDictionary]) { continue }
        $n = Get-WduDeviceNeed $d
        if ($n.need -in 'problem', 'unknown', 'generic') {
            $pr = Get-WduDriverPriority ([string] $d['class'])
            $out += [ordered]@{ name = [string] $d['name']; deviceId = [string] $d['deviceId']; class = [string] $d['class']; problemCode = [int] $d['problemCode']; need = $n.need; why = $n.why; group = $pr[1]; hardwareIds = @(@($d['hardwareIds']) | Select-Object -First 3) }
        }
    }
    return , $out
}

<# The device report kept in state.devices (read-only inventory; refreshed after every driver pass). #>
function Update-WduDeviceReport {
    param([hashtable] $State, $Devices = 'read')
    if ($Devices -is [string] -and $Devices -eq 'read') { $Devices = Get-WduPnpDevices }
    $need = Get-WduDevicesNeedingDrivers $Devices
    $State.devices = [ordered]@{ atUtc = (Get-WduNow).ToString('o'); inventoryAvailable = ($null -ne $need); count = $(if ($null -ne $need) { @($need).Count } else { $null }); stillMissing = @($need | Where-Object { $_ }) }
    $State.deviceSignature = Get-WduDeviceSignature $need
    return $State.devices
}

<# Identity of "which devices need a driver" (a change triggers an afterDriverChange search). #>
function Get-WduDeviceSignature {
    param($Need)
    if ($null -eq $Need) { return 'unavailable' }
    if (@($Need | Where-Object { $_ }).Count -eq 0) { return 'none' }
    return ((@($Need | ForEach-Object { "$([string] $_['deviceId'])|$([string] $_['need'])" }) | Sort-Object) -join ';')
}

<#
    Matches every driver update to the present device it is for (DriverHardwareID against the
    device's hardware and compatible IDs, case-insensitive) and records whether that device needs a
    driver: $u.Match = { need, why, device, deviceId, class, problemCode, priority, group }.
      need = problem | unknown | generic  the device needs it (pass M)
      need = working                      the device has a working driver
      need = absent                       no present device has this hardware ID
      need = inventoryUnavailable         the device inventory could not be read
#>
function Add-WduDriverMatches {
    param([object[]] $Updates, $Devices)
    $index = @{}
    if ($null -ne $Devices) {
        foreach ($d in @($Devices)) {
            if ($d -isnot [System.Collections.IDictionary]) { continue }
            foreach ($h in @(@($d['hardwareIds']) + @($d['compatibleIds']))) {
                if (-not $h) { continue }
                $k = ([string] $h).ToUpperInvariant()
                if (-not $index.ContainsKey($k)) { $index[$k] = @() }
                $index[$k] += , $d
            }
        }
    }
    foreach ($u in @($Updates)) {
        if ($u -isnot [hashtable] -or -not $u['IsDriver']) { continue }
        $hw = $(if ($u['Driver'] -is [System.Collections.IDictionary]) { [string] $u['Driver']['hardwareID'] } else { '' })
        $dc = $(if ($u['Driver'] -is [System.Collections.IDictionary]) { [string] $u['Driver']['class'] } else { '' })
        if ($null -eq $Devices) { $u.Match = @{ need = 'inventoryUnavailable'; why = 'the device inventory could not be read'; hardwareID = $hw; priority = 5; group = 'other' }; continue }
        $cands = @()
        if ($hw -and $index.ContainsKey($hw.ToUpperInvariant())) { $cands = @($index[$hw.ToUpperInvariant()]) }
        $best = $null; $bestNeed = $null
        foreach ($d in $cands) {
            $n = Get-WduDeviceNeed $d
            if ($n.need -eq 'absent') { continue }
            if (-not $best -or ($n.need -and -not $bestNeed.need)) { $best = $d; $bestNeed = $n }
        }
        if (-not $best) { $u.Match = @{ need = 'absent'; why = 'no present device has this hardware ID'; hardwareID = $hw; priority = 5; group = 'other' }; continue }
        $cls = $(if ([string] $best['class']) { [string] $best['class'] } else { $dc })
        $pr = Get-WduDriverPriority $cls
        $u.Match = @{ need = $(if ($bestNeed.need) { $bestNeed.need } else { 'working' }); why = $bestNeed.why; device = [string] $best['name']; deviceId = [string] $best['deviceId']; class = $cls
            problemCode = [int] $best['problemCode']; hardwareID = $hw; priority = [int] $pr[0]; group = [string] $pr[1] }
    }
}

<# A driver update the missing-driver pass installs (its device needs a driver). #>
function Test-WduNeededDriver {
    param([hashtable] $U)
    return [bool] ($U['IsDriver'] -and $U['Match'] -is [System.Collections.IDictionary] -and [string] $U['Match']['need'] -in 'problem', 'unknown', 'generic')
}

<# Install order: drivers by device priority (net, display, system, storage, audio, other), stable. #>
function Sort-WduUpdatesByPriority {
    param([object[]] $Updates)
    $rows = @()
    $i = 0
    foreach ($u in @($Updates)) {
        $p = 9
        if ($u -is [hashtable] -and $u['IsDriver']) { $p = $(if ($u['Match'] -is [System.Collections.IDictionary] -and $null -ne $u['Match']['priority']) { [int] $u['Match']['priority'] } else { 5 }) }
        $rows += [pscustomobject]@{ P = $p; I = $i; U = $u }
        $i++
    }
    $out = @()
    foreach ($r in @($rows | Sort-Object P, I)) { $out += , $r.U }
    return , $out
}

<#
    Engine 2.0.0: records one exception raised in the engine's own call. Returns $true when the
    same exception (operation, type, line) has now happened maxEngineExceptions times: it is
    deterministic and the stage stops instead of looping.
#>
function Register-WduEngineException {
    param([hashtable] $State, $Info, [object[]] $Updates, [hashtable] $Config)
    $sig = Get-WduExceptionSignature $Info
    $entry = [ordered]@{}
    foreach ($k in $Info.Keys) { $entry[$k] = $Info[$k] }
    $entry.signature = $sig
    $entry.category = 'EngineException'
    $entry.updates = @($Updates | ForEach-Object { Get-WduLabel $_ })
    $entry.pass = $State.pass
    $State.engineExceptions = @(@($State.engineExceptions) + @($entry) | Select-Object -Last 50)
    $same = @($State.engineExceptions | Where-Object { $_ -and [string] $_['signature'] -eq $sig }).Count
    $msg = "Engine exception ($same of at most $($Config.maxEngineExceptions)): $(Format-WduException $Info). This is an error in the update engine's own call, not an update installation failure; it is recorded once for $(@($Updates).Count) update(s)."
    $script:Activity.lastError = $msg
    $script:Activity.lastErrorUtc = (Get-WduNow).ToString('o')
    Write-WduLog "  $msg" 'ERROR'
    Add-WdbActivity $Config.dataRoot 'windowsUpdate' $msg 'error'
    return ($same -ge [int] $Config.maxEngineExceptions)
}

<#
    Engine 2.0.0: a reset of SoftwareDistribution and catroot2 is done only when the failures point
    at what it repairs: the download cache / update data store (WU_E_DM_*, WU_E_DS_*) or the
    signature catalog database. Never for engine exceptions, network, not-applicable or busy.
#>
function Test-WduResetWarranted {
    param([string[]] $HResults, [string[]] $Categories)
    foreach ($h in @($HResults)) {
        if (-not $h) { continue }
        foreach ($p in $script:ResetHResultPrefixes) { if ($h.StartsWith($p, [StringComparison]::OrdinalIgnoreCase)) { return $true } }
        if ($h -eq '0x80092004') { return $true }
    }
    foreach ($c in @($Categories)) { if ($script:ResetCategories -contains $c) { return $true } }
    return $false
}

function ConvertTo-WduResultCode {
    param([int] $Code)
    switch ($Code) { 0 { 'NotStarted' } 1 { 'InProgress' } 2 { 'Succeeded' } 3 { 'SucceededWithErrors' } 4 { 'Failed' } 5 { 'Aborted' } default { "Unknown$Code" } }
}

<#
    Builds the Microsoft.Update.UpdateColl for a download or installation.

    Engine 2.0.0: the collection is returned with the unary comma. Without it PowerShell enumerates
    the COM collection on output and the caller receives the bare IUpdate (one update), Object[]
    (several) or $null (none); assigning that to IUpdateDownloader.Updates / IUpdateInstaller.Updates
    throws IndexOutOfRangeException 0x80131508 inside PowerShell's COM binder. That was the field
    failure of engines 1.0.0-1.3.0 (header). Do not remove the comma.
#>
function New-WduCollection {
    param([object[]] $Updates)
    $coll = New-Object -ComObject 'Microsoft.Update.UpdateColl'
    foreach ($u in @($Updates)) {
        if (-not $u.Native.EulaAccepted) { $u.Native.AcceptEula() }
        [void] $coll.Add($u.Native)
    }
    return , $coll
}

<#
    Engine 2.0.0: proves that $Collection is a real update collection holding $Expected updates
    before it is handed to WUA. Anything else is an engine defect and is reported as one, with the
    type that was received, instead of surfacing as an IndexOutOfRangeException from the setter.
#>
function Assert-WduCollection {
    param($Collection, [int] $Expected)
    if ($null -eq $Collection) { throw (New-Object System.InvalidOperationException("Engine defect: the update collection is null (expected $Expected update(s)).")) }
    if ($Collection -is [array]) { throw (New-Object System.InvalidOperationException("Engine defect: the update collection was unrolled into $($Collection.GetType().FullName) with $(@($Collection).Count) item(s).")) }
    $count = $null
    try { $count = [int] $Collection.Count } catch { }
    $isColl = $false
    try { $isColl = [bool] ($Collection.PSObject.Methods['Add'] -and $Collection.PSObject.Methods['Item'] -and $null -ne $count) } catch { }
    if (-not $isColl) { throw (New-Object System.InvalidOperationException("Engine defect: expected an update collection, received $($Collection.GetType().FullName).")) }
    if ($count -ne $Expected) { throw (New-Object System.InvalidOperationException("Engine defect: the update collection holds $count update(s), expected $Expected.")) }
}

<# Update identity of item $Index of a WUA update collection (results are mapped by identity, not position). #>
function Get-WduCollectionId {
    param($Collection, [int] $Index)
    [string] $Collection.Item($Index).Identity.UpdateID
}

<#
    Engine 2.0.0: runs one named WUA operation. An exception is recorded with everything known
    about it (ConvertFrom-WduError) and rethrown as the operation's failure; the session is renewed.
#>
function Invoke-WduOperation {
    param([string] $Operation, [scriptblock] $Action)
    try {
        $value = & $Action
        # The comma keeps a collection (or any enumerable COM object) intact through the return.
        return , $value
    } catch {
        $info = ConvertFrom-WduError $_ $Operation
        $script:LastWduException = $info
        Write-WduLog ("{0}`r`n    chain: {1}`r`n    stack: {2}" -f (Format-WduException $info), ($info.chain -join ' <- '), ($info.stack -replace "`r?`n", ' | ')) 'ERROR'
        $script:Session = $null
        throw
    }
}

<# Per-update results of a download or installation, keyed by update identity. #>
function Read-WduResults {
    param($Collection, $OperationResult, [object[]] $Updates)
    $map = @{}
    $n = [int] $Collection.Count
    for ($i = 0; $i -lt $n; $i++) {
        $ur = $OperationResult.GetUpdateResult($i)
        $id = Get-WduCollectionId $Collection $i
        $map[$id] = @{ Result = (ConvertTo-WduResultCode $ur.ResultCode); HResult = $ur.HResult }
    }
    foreach ($u in @($Updates)) {
        # Never invent a result: an update without one is reported as missing.
        if (-not $map.ContainsKey($u.Id)) { $map[$u.Id] = @{ Result = 'Missing'; HResult = $null; Source = 'engine'; Category = 'EngineException'; Exception = 'Windows Update returned no result for this update' } }
    }
    $map
}

function Invoke-WduDownload {
    param([object[]] $Updates)
    $out = @{}
    $pending = @($Updates | Where-Object { -not $_.IsDownloaded })
    foreach ($u in $Updates) { if ($u.IsDownloaded) { $out[$u.Id] = @{ Result = 'Succeeded'; HResult = 0 } } }
    if ($pending.Count -eq 0) { return $out }
    $script:LastWduException = $null
    try {
        $coll = Invoke-WduOperation 'download: build update collection' { New-WduCollection $pending }
        $null = Invoke-WduOperation 'download: verify update collection' { Assert-WduCollection $coll $pending.Count }
        $dl = Invoke-WduOperation 'download: create downloader' { (Get-WduSession).CreateUpdateDownloader() }
        $null = Invoke-WduOperation 'download: assign updates to downloader' { $dl.Updates = $coll }
        $r = Invoke-WduOperation 'download: IUpdateDownloader.Download' { $dl.Download() }
        $res = Invoke-WduOperation 'download: read per-update results' { Read-WduResults $coll $r $pending }
        foreach ($k in $res.Keys) { $out[$k] = $res[$k] }
    } catch {
        # The call itself failed (not a per-update result): one engine/API error for the operation.
        $info = $script:LastWduException
        if (-not $info) { $info = ConvertFrom-WduError $_ 'download' }
        foreach ($u in $pending) { $out[$u.Id] = @{ Result = 'Failed'; HResult = $_.Exception.HResult; Source = 'engine'; Exception = (Format-WduException $info); ExceptionInfo = $info } }
        $script:Session = $null
    }
    return $out
}

function Invoke-WduInstall {
    param([object[]] $Updates)
    $out = @{ RebootRequired = $false; Results = @{} }
    $script:LastWduException = $null
    try {
        $coll = Invoke-WduOperation 'install: build update collection' { New-WduCollection $Updates }
        $null = Invoke-WduOperation 'install: verify update collection' { Assert-WduCollection $coll @($Updates).Count }
        $inst = Invoke-WduOperation 'install: create installer' { (Get-WduSession).CreateUpdateInstaller() }
        try { $inst.ForceQuiet = $true } catch { }
        $null = Invoke-WduOperation 'install: assign updates to installer' { $inst.Updates = $coll }
        $r = Invoke-WduOperation 'install: IUpdateInstaller.Install' { $inst.Install() }
        $out.RebootRequired = [bool] $r.RebootRequired
        $out.Results = Invoke-WduOperation 'install: read per-update results' { Read-WduResults $coll $r $Updates }
    } catch {
        $info = $script:LastWduException
        if (-not $info) { $info = ConvertFrom-WduError $_ 'install' }
        foreach ($u in $Updates) { $out.Results[$u.Id] = @{ Result = 'Failed'; HResult = $_.Exception.HResult; Source = 'engine'; Exception = (Format-WduException $info); ExceptionInfo = $info } }
        $out.CallFailed = $true
        $script:Session = $null
    }
    return $out
}

function Test-WduRebootPending {
    try { if ((New-Object -ComObject 'Microsoft.Update.SystemInfo').RebootRequired) { return $true } } catch { }
    foreach ($key in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired',
                     'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') {
        if (Test-Path -LiteralPath $key) { return $true }
    }
    return $false
}

function Test-WduInstallerBusy {
    try { return [bool] (New-Object -ComObject 'Microsoft.Update.Installer').IsBusy } catch { return $false }
}

<# Engine 2.3.0: IUpdateInstaller.RebootRequiredBeforeInstallation (Windows must restart before it installs more). #>
function Test-WduRebootRequiredBeforeInstall {
    try { return [bool] (New-Object -ComObject 'Microsoft.Update.Installer').RebootRequiredBeforeInstallation } catch { return $false }
}

<# Engine 2.3.0: a Windows Installer (MSI) installation is running (the documented Global\_MSIExecute mutex exists). #>
function Test-WduMsiInstallActive {
    $m = $null
    try { $m = [System.Threading.Mutex]::OpenExisting('Global\_MSIExecute'); return $true } catch { return $false } finally { if ($m) { $m.Dispose() } }
}

function Test-WduNetwork {
    # Managed (WSUS) clients only need their update server; everyone else needs the Internet.
    $wsus = $null
    try {
        $au = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU' -ErrorAction Stop
        if ($au.UseWUServer -eq 1) {
            $wsus = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' -ErrorAction Stop).WUServer
        }
    } catch { }
    if ($wsus) {
        $uri = [Uri] $wsus
        return (Test-WduTcp $uri.Host $uri.Port)
    }
    try {
        # Network Connectivity Status Indicator probe documented by Microsoft.
        $r = Invoke-WebRequest -Uri 'http://www.msftconnecttest.com/connecttest.txt' -UseBasicParsing -TimeoutSec 10
        if ($r.Content -eq 'Microsoft Connect Test') { return $true }
    } catch { }
    return (Test-WduTcp 'fe3.delivery.mp.microsoft.com' 443)
}

function Test-WduTcp {
    param([string] $HostName, [int] $Port)
    $tcp = New-Object System.Net.Sockets.TcpClient
    try {
        $iar = $tcp.BeginConnect($HostName, $Port, $null, $null)
        return ($iar.AsyncWaitHandle.WaitOne(5000) -and $tcp.Connected)
    } catch { return $false } finally { $tcp.Close() }
}

function Invoke-WduReboot {
    param([int] $WarningSeconds, [string] $Reason)
    # p:2:17 = planned, Operating System: Hot fix
    & "$env:SystemRoot\System32\shutdown.exe" /r /t $WarningSeconds /d p:2:17 /c "Windows Deployment Builder: $Reason. The computer restarts in $WarningSeconds seconds; updating resumes automatically."
    if ($LASTEXITCODE -ne 0) { throw "shutdown.exe failed with exit code $LASTEXITCODE" }
}

function Reset-WduComponents {
    # Microsoft's documented manual reset: stop the services, rename the data stores, restart.
    $services = 'wuauserv', 'bits', 'cryptsvc'
    foreach ($s in $services) { try { Stop-Service -Name $s -Force -ErrorAction Stop } catch { Write-WduLog "Could not stop ${s}: $($_.Exception.Message)" 'WARN' } }
    $stamp = (Get-WduNow).ToString('yyyyMMddHHmmss')
    foreach ($dir in "$env:SystemRoot\SoftwareDistribution", "$env:SystemRoot\System32\catroot2") {
        if (Test-Path -LiteralPath $dir) {
            try { Rename-Item -LiteralPath $dir -NewName ("{0}.{1}.old" -f (Split-Path $dir -Leaf), $stamp) -ErrorAction Stop; Write-WduLog "Renamed $dir." }
            catch { Write-WduLog "Could not rename ${dir}: $($_.Exception.Message)" 'WARN' }
        }
    }
    foreach ($s in $services) { try { Start-Service -Name $s -ErrorAction Stop } catch { Write-WduLog "Could not start ${s}: $($_.Exception.Message)" 'WARN' } }
    $script:Session = $null
}

function Unregister-WduTask {
    param([hashtable] $Config)
    try {
        $t = Get-ScheduledTask -TaskName $Config.taskName -TaskPath $Config.taskPath -ErrorAction Stop
        $t | Unregister-ScheduledTask -Confirm:$false
        Write-WduLog "Removed scheduled task $($Config.taskPath)$($Config.taskName)."
    } catch {
        Write-WduLog "Scheduled task $($Config.taskPath)$($Config.taskName) not removed: $($_.Exception.Message)" 'WARN'
    }
}

# ------------------------------------------------------------------------------------------------
# Coordination with the application engine
# ------------------------------------------------------------------------------------------------

# region WDB coordination
# Shared by WindowsUpdateEngine.ps1 and ApplicationEngine.ps1; both copies must stay identical
# (tests/unit/applications-engine.test.ts checks this).
#
# install.lock         Machine-wide installation lock: a file opened exclusively. Windows releases
#                      it when the owning process ends, so a crash can never leave a stale lock.
#                      Whoever installs something or restarts the computer holds it.
# restart-pending.json Written just before an engine schedules a restart. Valid only in the boot
#                      it was written in (and for 30 minutes), so it disappears with the restart.

function Get-WdbBootTime {
    try { return (Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop).LastBootUpTime.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }
    catch { return 'unknown' }
}

function Wait-WdbLockPoll { Start-Sleep -Seconds 5 }

function Get-WdbCoordinationPaths {
    param([string] $DataRoot)
    $dir = Join-Path $DataRoot 'state'
    @{ Dir = $dir; Lock = (Join-Path $dir 'install.lock'); Restart = (Join-Path $dir 'restart-pending.json') }
}

function Enter-WdbInstallLock {
    param([string] $DataRoot, [string] $Owner, [int] $TimeoutSeconds = 0)
    $p = Get-WdbCoordinationPaths $DataRoot
    if (-not (Test-Path -LiteralPath $p.Dir)) { New-Item -ItemType Directory -Path $p.Dir -Force | Out-Null }
    $polls = [int] [Math]::Ceiling([Math]::Max(0, $TimeoutSeconds) / 5)
    for ($i = 0; ; $i++) {
        try {
            $fs = [System.IO.File]::Open($p.Lock, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::Read)
            $bytes = [System.Text.Encoding]::UTF8.GetBytes(('{{"owner":"{0}","pid":{1},"sinceUtc":"{2}"}}' -f $Owner, $PID, [DateTime]::UtcNow.ToString('o')))
            $fs.SetLength(0)
            $fs.Write($bytes, 0, $bytes.Length)
            $fs.Flush()
            return $fs
        } catch [System.IO.IOException] {
            if ($i -ge $polls) { return $null }
            Wait-WdbLockPoll
        }
    }
}

function Exit-WdbInstallLock {
    param($Lock)
    if ($Lock) { try { $Lock.Dispose() } catch { } }
}

function Get-WdbInstallLockOwner {
    param([string] $DataRoot)
    $p = Get-WdbCoordinationPaths $DataRoot
    try {
        $fs = [System.IO.File]::Open($p.Lock, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try { return (New-Object System.IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() }
    } catch { return '' }
}

function Set-WdbRestartPending {
    param([string] $DataRoot, [string] $Owner, [string] $Reason)
    $p = Get-WdbCoordinationPaths $DataRoot
    if (-not (Test-Path -LiteralPath $p.Dir)) { New-Item -ItemType Directory -Path $p.Dir -Force | Out-Null }
    $o = [ordered]@{ owner = $Owner; reason = $Reason; requestedUtc = [DateTime]::UtcNow.ToString('o'); bootTimeUtc = (Get-WdbBootTime) }
    [System.IO.File]::WriteAllText($p.Restart, ($o | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))
}

function Test-WdbRestartPending {
    param([string] $DataRoot)
    $p = Get-WdbCoordinationPaths $DataRoot
    if (-not (Test-Path -LiteralPath $p.Restart)) { return $false }
    $m = $null
    try { $m = Get-Content -LiteralPath $p.Restart -Raw | ConvertFrom-Json } catch { }
    if ($m -and ([string] $m.bootTimeUtc) -eq (Get-WdbBootTime)) {
        $age = [DateTime]::UtcNow - [DateTime]::Parse([string] $m.requestedUtc, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
        if ($age.TotalMinutes -lt 30) { return $true }
    }
    # Written before the last restart, unreadable or abandoned: the restart is no longer pending.
    Remove-Item -LiteralPath $p.Restart -Force -ErrorAction SilentlyContinue
    return $false
}

<#
    Appends one event to the deployment's activity feed <dataRoot>\Deployment\activity.jsonl
    (retries, failures and restarts, for the progress window and the LAN monitor). Best effort:
    the feed is information, never a reason for an installation to fail.
#>
function Add-WdbActivity {
    param([string] $DataRoot, [string] $Source, [string] $Message, [string] $Level = 'info')
    try {
        $dir = Join-Path $DataRoot 'Deployment'
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $line = ([ordered]@{ utc = [DateTime]::UtcNow.ToString('o'); level = $Level; source = $Source; message = $Message } | ConvertTo-Json -Compress)
        [System.IO.File]::AppendAllText((Join-Path $dir 'activity.jsonl'), $line + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}

# endregion WDB coordination

<#
    Engine 2.4.0 (integration review): two boot times are the same boot when they are within
    BootToleranceSeconds (240 s) of each other, compared as parsed dates. LastBootUpTime moves when
    Windows corrects its clock after starting, so string equality is not reliable. Values that are not
    dates (tests, 'unknown') are compared as text.
#>
$script:BootToleranceSeconds = 240
function Test-WduSameBoot {
    param([string] $A, [string] $B)
    if (-not $A -or -not $B) { return $false }
    $da = [DateTime]::MinValue; $db = [DateTime]::MinValue
    $styles = [Globalization.DateTimeStyles]::RoundtripKind
    $ci = [Globalization.CultureInfo]::InvariantCulture
    $okA = [DateTime]::TryParse($A, $ci, $styles, [ref] $da)
    $okB = [DateTime]::TryParse($B, $ci, $styles, [ref] $db)
    if ($okA -and $okB) { return ([Math]::Abs(($da.ToUniversalTime() - $db.ToUniversalTime()).TotalSeconds) -le $script:BootToleranceSeconds) }
    return ($A -eq $B)
}

<#
    Engine 2.4.0 (integration review): install-lock fairness. The lock is tried at once; when another
    engine holds it, <dataRoot>\state\install-lock.waiting\windowsUpdate.json { owner, sinceUtc,
    bootTimeUtc } announces the wait (the application engine pauses before taking the lock again while
    another owner's file of this boot exists) and is deleted as soon as the lock is taken or the wait
    ends. The time spent waiting is kept in $script:WduLockWaitSeconds: it is not active runtime.
#>
$script:WduLockWaitSeconds = 0
function Get-WduLockWaitingPath { param([hashtable] $Config) Join-Path (Join-Path (Join-Path $Config.dataRoot 'state') 'install-lock.waiting') 'windowsUpdate.json' }

function Enter-WduInstallLockFair {
    param([hashtable] $Config, [int] $TimeoutSeconds)
    $lock = Enter-WdbInstallLock $Config.dataRoot 'WindowsUpdate' 0
    if ($lock) { return $lock }
    $file = Get-WduLockWaitingPath $Config
    $from = Get-WduNow
    try {
        try {
            $dir = Split-Path -Parent $file
            if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
            Write-WduJson $file ([ordered]@{ owner = 'windowsUpdate'; sinceUtc = $from.ToString('o'); bootTimeUtc = (Get-WdbBootTime) })
        } catch { Write-WduLog "Could not announce the wait for the install lock: $($_.Exception.Message)" 'WARN' }
        $lock = Enter-WdbInstallLock $Config.dataRoot 'WindowsUpdate' $TimeoutSeconds
    } finally {
        Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
        $script:WduLockWaitSeconds = [double] $script:WduLockWaitSeconds + ((Get-WduNow) - $from).TotalSeconds
    }
    return $lock
}

<#
    Engine 2.4.0 (integration review): the orchestrator declined further restarts (its restart limit):
    <dataRoot>\state\restart-declined.json { declinedUtc, bootTimeUtc, reason } of this boot.
#>
function Get-WduRestartDeclined {
    param([hashtable] $Paths, [string] $Boot)
    $f = Join-Path $Paths.MarkerDir 'restart-declined.json'
    if (-not (Test-Path -LiteralPath $f)) { return $null }
    $d = $null
    try { $d = Read-WduJson $f } catch { }
    if ($d -is [hashtable] -and (Test-WduSameBoot ([string] $d['bootTimeUtc']) $Boot)) { return $d }
    return $null
}

# ------------------------------------------------------------------------------------------------
# Single instance
# ------------------------------------------------------------------------------------------------

function Enter-WduMutex {
    param([string] $Name)
    $m = New-Object System.Threading.Mutex($false, $Name)
    try {
        if ($m.WaitOne([TimeSpan]::FromSeconds(10))) { return $m }
    } catch [System.Threading.AbandonedMutexException] {
        return $m   # previous owner died; we own it now
    }
    $m.Dispose()
    return $null
}

function Exit-WduMutex {
    param($Mutex)
    if ($Mutex) { try { $Mutex.ReleaseMutex() } catch { }; $Mutex.Dispose() }
}

# ------------------------------------------------------------------------------------------------
# Planning
# ------------------------------------------------------------------------------------------------

<#
    Why an offered update is not installed now, or $null. "Can request user input" is deliberately
    not a reason: such an update is tried quietly on its own, and only Windows' own answer
    (WU_E_NO_INTERACTIVE_USER, Aborted) marks it as needing a person.
#>
function Get-WduSkipReason {
    param([hashtable] $Update, [hashtable] $Config, [hashtable] $State)
    if ($Update.ContainsKey('IsInsider') -and $Update.IsInsider) { return 'Insider Preview build (never installed)' }
    if ($Update.IsUpgrade -and $Config.featureUpdates -ne 'install') { return 'feature update (policy: skip)' }
    # Engine 2.1.0: firmware is never installed automatically, whatever the driver policy.
    if ($Update['IsFirmware']) { return 'firmware (never installed automatically)' }
    if ($Update.IsDriver) {
        # Engine 2.4.0: include = every applicable driver, optional ones included; resolveMissing =
        # only drivers for present devices that need one (Add-WduDriverMatches), optional ones included.
        switch ([string] $Config.drivers) {
            'include' { }
            'resolveMissing' {
                $m = $Update['Match']
                if ($m -isnot [System.Collections.IDictionary] -or $m['need'] -eq 'inventoryUnavailable') { return 'excluded: policy resolveMissing (the device inventory could not be read)' }
                if ($m['need'] -eq 'absent') { return 'excluded: policy resolveMissing (no present device has this hardware ID; drivers for absent hardware are never installed)' }
                if ($m['need'] -notin 'problem', 'unknown', 'generic') { return "excluded: policy resolveMissing (device has a working driver)" }
            }
            default { return 'driver (policy: exclude)' }
        }
    }
    # Engine 2.1.0: Windows and .NET Framework previews follow "Install preview updates" only.
    if ($Update['IsPreview']) {
        if (-not $Config['previewUpdates']) { return 'preview update (policy: preview updates excluded)' }
    } elseif ($Update.IsOptional -and -not $Update.IsDriver -and $Config.optionalUpdates -ne 'install') { return 'optional update (policy: skip)' }
    # Retry Windows Update: only the chosen kind is retried; the rest stays for another run.
    $sel = $(if ($Config.ContainsKey('selection')) { [string] $Config.selection } else { 'configured' })
    if ($sel -eq 'normal' -and $Update.IsDriver) { return 'not selected for this retry (Windows updates only, no drivers)' }
    if ($sel -eq 'drivers' -and -not $Update.IsDriver) { return 'not selected for this retry (drivers only)' }
    foreach ($kb in $Update.Kbs) { if ($Config.excludedKbs -contains $kb.ToUpperInvariant()) { return "excluded by configuration ($kb)" } }
    $a = $State.attempts[$Update.Id]
    if ($a -and $a['interaction']) { return 'gave up: Windows reported that it needs a signed-in person to install it' }
    if ($a -and $a['permanent']) { return "gave up: $(Get-WduHResultText ([string] $a.lastHResult)) (not retried)" }
    if ($a -and [int] $a.count -ge [int] $Config.maxAttemptsPerUpdate) { return "gave up after $($a.count) attempt(s)" }
    return $null
}

<# "Driver", "Optional driver", "Optional", "Feature update" or "Update": how the report groups an update. #>
function Get-WduKind {
    param([hashtable] $U)
    $optional = [bool] $U.IsOptional
    if ($U.IsDriver) { return $(if ($optional) { 'Optional driver' } else { 'Driver' }) }
    if ($U.IsUpgrade) { return 'Feature update' }
    if ($optional) { return 'Optional' }
    return 'Update'
}

function Get-WduPlan {
    param([object[]] $Updates, [hashtable] $Config, [hashtable] $State)
    # Deferred: a failed download or installation waiting for its retry delay (not given up).
    # AfterRestart (engine 1.3.0): failed while a restart was pending; retried once in the next boot.
    $plan = @{ Install = @(); Skipped = @(); GaveUp = @(); Interaction = @(); Deferred = @(); AfterRestart = @() }
    foreach ($u in $Updates) {
        $a = $State.attempts[$u.Id]
        if ($a -and $a['restartChance'] -eq 'waiting') {
            if (Test-WduSameBoot ([string] $a['restartChanceBoot']) (Get-WdbBootTime)) {
                $plan.AfterRestart += @{ id = $u.Id; title = $u.Title; kbs = @($u.Kbs); kind = (Get-WduKind $u); attempts = $a.count; lastResult = $a.lastResult; lastHResult = $a.lastHResult; error = (Get-WduHResultText ([string] $a.lastHResult)); reason = 'failed while a restart was pending; retried after the restart' }
                continue
            }
            # A new boot: the one extra attempt.
            $a.restartChance = 'used'; $a.count = [int] $Config.maxAttemptsPerUpdate - 1; $a.nextAttemptUtc = $null
        }
        $reason = Get-WduSkipReason $u $Config $State
        if (-not $reason) {
            $a = $State.attempts[$u.Id]
            $due = $(if ($a -and $a['nextAttemptUtc']) { ConvertTo-WduDate $a['nextAttemptUtc'] } else { $null })
            if ($due -and $due -gt (Get-WduNow)) { $plan.Deferred += @{ Update = $u; Due = $due }; continue }
            $plan.Install += $u
            continue
        }
        $entry = @{ id = $u.Id; title = $u.Title; kbs = @($u.Kbs); reason = $reason; kind = (Get-WduKind $u); pass = (Get-WduPass $u); class = [string] $u['Class'] }
        if ($u.ContainsKey('Driver') -and $u.Driver) { $entry.device = $u.Driver }
        if ($u['Match'] -is [System.Collections.IDictionary]) { $entry.match = Get-WduMatchRecord $u }
        if ($reason -like 'gave up*') {
            $a = $State.attempts[$u.Id]
            $entry.attempts = $a.count; $entry.lastResult = $a.lastResult; $entry.lastHResult = $a.lastHResult
            $entry.error = Get-WduHResultText ([string] $a.lastHResult)
            # Engine 1.3.0: an exception in the engine's own call, or Windows Update's result for this update.
            $entry.errorSource = $(if ($a['lastErrorSource']) { [string] $a['lastErrorSource'] } else { 'windowsUpdate' })
            if ($a['lastException']) { $entry.exception = [string] $a['lastException'] }
            if ($a['restartChance'] -eq 'used') { $entry.retriedAfterRestart = $true }
            $entry.category = $(if ($a['lastCategory']) { [string] $a['lastCategory'] } else { Get-WduCategory ([string] $a.lastHResult) 'install' $entry.errorSource })
            if ($a['interaction']) { $plan.Interaction += $entry } else { $plan.GaveUp += $entry }
        } else {
            $plan.Skipped += $entry
        }
    }
    # Engine 2.0.0: install one pass at a time, in order (A prerequisites, B normal, C optional and
    # drivers). The others wait for the next scan, which follows any restart the pass needs.
    $plan.Pass = ''
    $plan.Later = @()
    if (@($plan.Install).Count) {
        $plan.Pass = @($plan.Install | ForEach-Object { Get-WduPass $_ } | Sort-Object { Get-WduPassOrder $_ })[0]
        $plan.Later = @($plan.Install | Where-Object { (Get-WduPass $_) -ne $plan.Pass })
        $plan.Install = @($plan.Install | Where-Object { (Get-WduPass $_) -eq $plan.Pass })
        # Engine 2.4.0: drivers in device priority order (net, display, system, storage, audio, other).
        $sorted = Sort-WduUpdatesByPriority @($plan.Install)
        $plan.Install = @($sorted)
    }
    $plan
}

<# Engine 2.4.0: the order of the passes (A, M, B, C, D). #>
function Get-WduPassOrder { param([string] $Pass) switch ($Pass) { 'A' { 1 } 'M' { 2 } 'B' { 3 } 'C' { 4 } 'D' { 5 } default { 9 } } }

<# Engine 2.4.0: pass A or M still has something to install, retry or finish after a restart. #>
function Test-WduEarlyWorkLeft {
    param($Plan)
    foreach ($u in @(@($Plan.Install) + @($Plan.Later))) { if ($u -is [hashtable] -and (Get-WduPass $u) -in 'A', 'M') { return $true } }
    foreach ($d in @($Plan.Deferred)) { if ($d -is [hashtable] -and $d.Update -is [hashtable] -and (Get-WduPass $d.Update) -in 'A', 'M') { return $true } }
    return $false
}

function Get-WduLabel { param([hashtable] $U) $kb = if (@($U.Kbs).Count) { ($U.Kbs -join ',') + ' ' } else { '' }; "$kb$($U.Title)" }

<#
    Records a failed download or installation of one update and decides what happens next:
      permanent HRESULT or Windows needs a person -> given up now, not retried
      attempts used up                             -> given up (one more chance after a component reset)
      otherwise                                    -> retried after retryDelaySeconds x attempt
    The other updates and the application stage carry on either way.
#>
function Register-WduFailure {
    param([hashtable] $U, [hashtable] $A, [hashtable] $Config, [string] $Step, [string] $Result, $HResult, $Raw = $null)
    $hex = Format-WduHResult $HResult
    $A.lastResult = $Result
    $A.lastHResult = $hex
    $A.lastErrorUtc = (Get-WduNow).ToString('o')
    # Engine 1.3.0: who reported the error: Windows Update for this update, or an exception in the call.
    $A.lastErrorSource = $(if ($Raw -is [hashtable] -and $Raw['Source'] -eq 'engine') { 'engine' } else { 'windowsUpdate' })
    $A.lastException = $(if ($Raw -is [hashtable] -and $Raw['Exception']) { [string] $Raw['Exception'] } else { '' })
    # Engine 2.0.0: one category per failure (Get-WduCategory).
    $A.lastCategory = Get-WduCategory $hex $Step $A.lastErrorSource $(if ($Raw -is [hashtable]) { $Raw['ExceptionInfo'] } else { $null }) $Result
    if ($A.lastCategory -eq 'TechnicianRequired' -and -not $A['interaction'] -and $hex -eq '0x80240020') { $A.interaction = $true }
    # Engine 2.3.0: Windows refused because servicing was busy (0x80240016). All such refusals of one
    # update use at most one attempt together; later ones (up to servicingBusyRetries) are retried
    # after the servicing wait without counting.
    $busyNote = ''
    if ($A.lastCategory -eq 'ServicingBusy' -and -not $A['interaction']) {
        $A.servicingBusy = [int] $A['servicingBusy'] + 1
        if ([int] $A.servicingBusy -gt 1 -and [int] $A.servicingBusy -le (1 + [int] $Config.servicingBusyRetries)) {
            $A.count = [Math]::Max(0, [int] $A.count - 1)
            $busyNote = ' Windows servicing was busy, so this attempt is not counted again; it is retried once servicing is idle.'
        }
    }
    $max = [int] $Config.maxAttemptsPerUpdate
    $what = $(if ($Step -eq 'download') { 'download' } else { 'install' })
    $why = $(if ($hex) { Get-WduHResultText $hex } else { $Result })
    if ($A.lastErrorSource -eq 'engine') { $why = "the Windows Update call failed ($($A.lastCategory): $why; $($A.lastException))" } else { $why = "$why [$($A.lastCategory)]" }
    $label = Get-WduLabel $U
    # Engine 1.3.0: an update failing while Windows waits for a restart often installs after it.
    # Its last attempt is not used up now: it is retried once after the restart.
    $pendingRestart = $false
    if (-not $A['interaction'] -and -not (Test-WduPermanentHResult $hex) -and [int] $A.count -ge $max -and -not $A['restartChance']) { $pendingRestart = [bool] (Test-WduRebootPending) }
    if ($pendingRestart) {
        $A.restartChance = 'waiting'; $A.restartChanceBoot = Get-WdbBootTime; $A.nextAttemptUtc = $null
        $msg = "Unable to $what ${label}: $why. Attempt $($A.count) of $max while Windows has a restart pending; retried once more after the restart. Other operations continue."
    } elseif ($A['interaction']) {
        $A.gaveUp = $true
        $msg = "$label needs a person to install it ($why). Recorded for follow-up; the other updates continue."
    } elseif (Test-WduPermanentHResult $hex) {
        $A.permanent = $true; $A.gaveUp = $true
        $msg = "Unable to $what ${label}: $why. Not retried; the other updates continue."
    } elseif ([int] $A.count -ge $max) {
        $A.gaveUp = $true
        $msg = "Unable to $what ${label}: $why. Attempt $($A.count) of $max; given up. Other operations continue."
    } else {
        $delay = [int] $Config.retryDelaySeconds * [Math]::Max(1, [int] $A.count)
        $A.nextAttemptUtc = (Get-WduNow).AddSeconds($delay).ToString('o')
        $msg = "Unable to $what ${label}: $why. Attempt $($A.count) of $max; retrying in $delay s.$busyNote Other operations will continue where possible."
    }
    $script:Activity.lastError = $msg
    $script:Activity.lastErrorUtc = $A.lastErrorUtc
    Write-WduLog "  $msg" 'WARN'
    Add-WdbActivity $Config.dataRoot 'windowsUpdate' $msg 'warning'
}

# ------------------------------------------------------------------------------------------------
# Engine 2.4.0: lifecycle, search records, telemetry, ready marker, finalization, restart requests
# ------------------------------------------------------------------------------------------------

<# The match of a driver update, as recorded in plans, results and driverDecisions. #>
function Get-WduMatchRecord {
    param([hashtable] $U)
    $m = $U['Match']
    if ($m -isnot [System.Collections.IDictionary]) { return $null }
    [ordered]@{ need = [string] $m['need']; why = [string] $m['why']; device = [string] $m['device']; deviceId = [string] $m['deviceId']; class = [string] $m['class']; problemCode = $m['problemCode']; hardwareID = [string] $m['hardwareID']; group = [string] $m['group'] }
}

<#
    The lifecycle state of status.json (contract section 2.1). Monitoring and UpToDate are not final;
    Completed, CompletedWithWarnings and Failed are.
#>
function Get-WduLifecycle {
    param([string] $Phase, $State)
    $fin = ($State -is [System.Collections.IDictionary] -and $State['finalization'] -is [System.Collections.IDictionary] -and [string] $State['finalization']['status'] -eq 'Running')
    $mon = ($State -is [System.Collections.IDictionary] -and [bool] $State['monitoring'])
    switch ($Phase) {
        'Succeeded' { return 'Completed' }
        'CompletedWithFollowUp' { return 'CompletedWithWarnings' }
        'CompletedWithFailures' { return 'CompletedWithWarnings' }
        'Failed' { return 'Failed' }
        'Offline' { return 'Failed' }
        'Monitoring' { return $(if ($fin) { 'FinalVerification' } else { 'Monitoring' }) }
        'UpToDate' { return 'UpToDate' }
        'Downloading' { return 'Downloading' }
        'WaitingForLock' { return 'WaitingForLock' }
    }
    if ($Phase -in 'Scanning', 'Confirming') { return $(if ($fin) { 'FinalVerification' } else { 'Searching' }) }
    if ($Phase -in 'Verifying', 'RefreshingSettings') { return $(if ($fin) { 'FinalVerification' } else { 'Verifying' }) }
    if ($Phase -in 'Installing', 'WaitingForInstaller', 'WaitingForRetry', 'ResettingComponents') { return 'Installing' }
    if ($Phase -in 'Rebooting', 'RebootDeferred', 'WaitingForRestart') { return 'RestartRequired' }
    if ($fin) { return 'FinalVerification' }
    if ($mon) { return 'Monitoring' }
    return 'Initializing'
}

<# Named counts for status.json and result.json (failed = still being retried; unresolved = given up). #>
function Get-WduCounts {
    param($State)
    $inst = @($State['installed'] | Where-Object { $_ -is [System.Collections.IDictionary] })
    $att = @(@($State['attempts'].Values) | Where-Object { $_ -is [System.Collections.IDictionary] })
    $lastOk = @(@($State['searches']) | Where-Object { $_ -is [System.Collections.IDictionary] -and -not $_['error'] -and $_['completedUtc'] } | Select-Object -Last 1)
    [ordered]@{
        installed = $inst.Count
        drivers = @($inst | Where-Object { $_['driver'] }).Count
        optional = @($inst | Where-Object { $_['optional'] -and -not $_['driver'] -and -not $_['preview'] }).Count
        previews = @($inst | Where-Object { $_['preview'] }).Count
        excludedByPolicy = $(if ($lastOk.Count) { [int] $lastOk[0]['excludedByPolicy'] } else { 0 })
        failed = @($att | Where-Object { $_['lastResult'] -and [string] $_['lastResult'] -notin 'Succeeded', 'SucceededWithErrors' -and -not $_['gaveUp'] }).Count
        unresolved = @($att | Where-Object { $_['gaveUp'] }).Count
        searches = @(@($State['searches']) | Where-Object { $_ }).Count
    }
}

function Get-WduFinalVerification {
    param($State)
    if ($State['final']) { return 'Completed' }
    $fin = $State['finalization']
    if ($fin -is [System.Collections.IDictionary] -and [string] $fin['status'] -eq 'Running') { return 'Running' }
    if ([string] $State['pass'] -eq 'D') { return 'Running' }
    return 'NotStarted'
}

<#
    Hardware view: an empty driver search is not the same as every device having a driver. States:
    NotChecked, InventoryUnavailable, NoDeviceNeedsADriver, DevicesStillNeedDrivers.
#>
function Get-WduHardwareSummary {
    param($State)
    $d = $State['devices']
    if ($d -isnot [System.Collections.IDictionary]) { return [ordered]@{ state = 'NotChecked'; devicesNeedingDrivers = $null; text = 'Devices not checked yet.'; devices = @() } }
    if (-not $d['inventoryAvailable']) { return [ordered]@{ state = 'InventoryUnavailable'; devicesNeedingDrivers = $null; atUtc = $d['atUtc']; text = 'The device inventory (Win32_PnPEntity) could not be read; device health is unknown.'; devices = @() } }
    $list = @(@($d['stillMissing']) | Where-Object { $_ })
    if ($list.Count -eq 0) { return [ordered]@{ state = 'NoDeviceNeedsADriver'; devicesNeedingDrivers = 0; atUtc = $d['atUtc']; text = 'No present device reports a problem code, an unknown device or a generic fallback driver.'; devices = @() } }
    $names = @($list | Select-Object -First 5 | ForEach-Object { "$($_['name']) ($($_['why']))" }) -join '; '
    [ordered]@{ state = 'DevicesStillNeedDrivers'; devicesNeedingDrivers = $list.Count; atUtc = $d['atUtc']
        text = "$($list.Count) device(s) still have no working driver or only a generic one: $names. Windows Update offered no eligible driver for them in the last search; an empty search does not mean every device has its driver."
        devices = @($list | ForEach-Object { [ordered]@{ name = $_['name']; class = $_['class']; problemCode = $_['problemCode']; need = $_['need']; why = $_['why']; group = $_['group']; hardwareIds = @($_['hardwareIds']) } }) }
}

<# Starts a search record (contract section 2.4); returns it (the same object is kept in State.searches). #>
function Start-WduSearchRecord {
    param([hashtable] $State, [hashtable] $Config, [string] $Reason)
    if ($Config.ContainsKey('searchReason') -and $Config.searchReason) { $Reason = [string] $Config.searchReason }
    $ids = @(@($State.searches) | Where-Object { $_ -is [System.Collections.IDictionary] } | ForEach-Object { [int] $_['id'] })
    $id = 1 + $(if ($ids.Count) { [int] ($ids | Measure-Object -Maximum).Maximum } else { 0 })
    $rec = [ordered]@{ id = $id; reason = $Reason; startedUtc = (Get-WduNow).ToString('o'); completedUtc = $null; found = 0; eligible = 0; installed = 0; drivers = 0
        optional = 0; previews = 0; excludedByPolicy = 0; failed = 0; restartRequired = $false; error = ''; boot = (Get-WdbBootTime); run = (Get-WduRunNumber $State); durationSeconds = $null }
    $keep = [Math]::Max(10, [int] $Config.maxSearchRecords)
    $State.searches = @(@(@($State.searches) | Where-Object { $_ }) + @($rec) | Select-Object -Last $keep)
    $State.lastSearchUtc = $rec.startedUtc
    $script:WduSearch = $rec
    return $rec
}

function Complete-WduSearchRecord {
    param([hashtable] $State, $Record, [object[]] $Updates, $Plan, [string] $ErrorText = '')
    if (-not $Record) { return }
    $now = (Get-WduNow).ToString('o')
    $Record.completedUtc = $now
    # Engine 2.5.0: how long the search took (timings.searching, searches[].durationSeconds).
    try { $d = Get-WduSecondsSince (ConvertTo-WduDate $Record['startedUtc']); $Record.durationSeconds = [Math]::Round($d, 1); Add-WduTime $State 'searching' $d } catch { }
    if ($ErrorText) { $Record.error = $ErrorText; return }
    $Record.found = @($Updates | Where-Object { $_ }).Count
    if ($Plan) {
        $Record.eligible = @($Plan.Install).Count + @($Plan.Later).Count + @($Plan.Deferred).Count
        $Record.excludedByPolicy = @($Plan.Skipped).Count
    }
    $State.lastSuccessfulSearchUtc = $now
    $State.lastSearchBoot = [string] $Record['boot']
    $State.lastProgressUtc = $now
    $State.searchFailureRuns = 0
}

<# Adds what an installation round did to the search record that found the updates. #>
function Add-WduSearchRoundResult {
    param($Record, [object[]] $Installed, [int] $Failed, [bool] $RestartRequired)
    if (-not $Record) { return }
    $list = @($Installed | Where-Object { $_ })
    $Record.installed = [int] $Record['installed'] + $list.Count
    $Record.drivers = [int] $Record['drivers'] + @($list | Where-Object { $_['driver'] }).Count
    $Record.optional = [int] $Record['optional'] + @($list | Where-Object { $_['optional'] -and -not $_['driver'] -and -not $_['preview'] }).Count
    $Record.previews = [int] $Record['previews'] + @($list | Where-Object { $_['preview'] }).Count
    $Record.failed = [int] $Record['failed'] + $Failed
    if ($RestartRequired) { $Record.restartRequired = $true }
}

<#
    The ready marker (contract section 2.2): written once, after readiness, pass A (with its restart)
    and the missing-driver pass; also when readiness cannot finish, so applications never wait for a
    broken stage. Best effort: a failure to write it is logged, never fatal.
#>
function Write-WduReadyMarker {
    param([hashtable] $Config, [hashtable] $Paths, [hashtable] $State, [string] $Reason, [switch] $Degraded)
    if (-not $Paths['Ready'] -or $State['readyMarker']) { return }
    try { [void] (Update-WduDeviceReport $State) } catch { }
    $o = [ordered]@{
        writtenUtc = (Get-WduNow).ToString('o')
        reason = $Reason
        driversInstalled = @($State.installed | Where-Object { $_ -is [System.Collections.IDictionary] -and $_['driver'] }).Count
        devicesStillMissing = $(if ($State['devices'] -is [System.Collections.IDictionary]) { $State.devices['count'] } else { $null })
        degraded = [bool] $Degraded
        engineVersion = $script:EngineVersion
        lifecycle = [string] $Config.lifecycle
    }
    try {
        $dir = Split-Path -Parent $Paths.Ready
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        Write-WduJson $Paths.Ready $o
        $State.readyMarker = $o
        Write-WduLog "Ready marker written: $Reason (drivers installed $($o.driversInstalled), devices still needing a driver $(if ($null -ne $o.devicesStillMissing) { $o.devicesStillMissing } else { 'unknown' }))."
        Add-WdbActivity $Config.dataRoot 'windowsUpdate' "Windows Update readiness done ($Reason); applications may install now." $(if ($Degraded) { 'warning' } else { 'info' })
    } catch { Write-WduLog "Could not write the ready marker: $($_.Exception.Message)" 'WARN' }
}

<# The orchestrator's finalize signal (contract section 2.5), or $null. #>
function Get-WduFinalizeSignal {
    param([hashtable] $Paths)
    if (-not $Paths['Finalize'] -or -not (Test-Path -LiteralPath $Paths.Finalize)) { return $null }
    $s = $null
    try { $s = Read-WduJson $Paths.Finalize } catch { }
    if ($s -isnot [hashtable]) { $s = @{} }
    return $s
}

function Start-WduFinalization {
    param([hashtable] $Config, [hashtable] $State, [hashtable] $Signal, [string] $By = '', [string] $Why = '')
    $State.finalization = [ordered]@{
        status = 'Running'
        requestedUtc = $(if ($Signal -and $Signal['requestedUtc']) { [string] $Signal['requestedUtc'] } else { (Get-WduNow).ToString('o') })
        by = $(if ($By) { $By } elseif ($Signal -and $Signal['by']) { [string] $Signal['by'] } else { 'orchestrator' })
        reason = $(if ($Why) { $Why } elseif ($Signal -and $Signal['reason']) { [string] $Signal['reason'] } else { '' })
        seenUtc = (Get-WduNow).ToString('o')
    }
    $State.monitoring = $false
    $State.searchFailureRuns = 0
    Write-WduLog "Finalization requested by $($State.finalization.by)$(if ($State.finalization.reason) { ": $($State.finalization.reason)" }). Final search, remaining installations, restarts, then the final result."
    Add-WdbActivity $Config.dataRoot 'windowsUpdate' 'Windows Update final verification started: final search, remaining updates and drivers, then the final result.' 'info'
}

function Test-WduFinalizing {
    param($State)
    return ($State['finalization'] -is [System.Collections.IDictionary] -and [string] $State['finalization']['status'] -eq 'Running')
}

<#
    untilFinalization: whether this run searches, and why. Returns @{ Run; Reason }. A run before
    nextSearchUtc only checks the finalize signal (and devices) and writes a heartbeat.
#>
function Get-WduRunDecision {
    param([hashtable] $Config, [hashtable] $Paths, [hashtable] $State, [string] $Boot)
    $now = Get-WduNow
    if (-not (Test-WduFinalizing $State)) {
        $sig = Get-WduFinalizeSignal $Paths
        if ($null -ne $sig) { Start-WduFinalization $Config $State $sig }
        elseif ($State.monitoring -and $State.firstStartUtc -and ($now - (ConvertTo-WduDate $State.firstStartUtc)).TotalHours -ge [double] $Config.maxMonitoringHours) {
            Start-WduFinalization $Config $State $null 'engine' "no finalize signal within $($Config.maxMonitoringHours) h (maxMonitoringHours)"
        }
    }
    $due = (-not $State.nextSearchUtc) -or $now -ge (ConvertTo-WduDate $State.nextSearchUtc)
    if (Test-WduFinalizing $State) {
        if ([int] $State.searchFailureRuns -gt 0 -and -not $due) { return @{ Run = $false; Reason = '' } }
        return @{ Run = $true; Reason = $(if ($State.nextSearchReason -eq 'afterRestart') { 'afterRestart' } else { 'final' }) }
    }
    if (-not $State.monitoring) { return @{ Run = $true; Reason = [string] $State.nextSearchReason } }
    if ($State.nextSearchReason -eq 'afterRestart' -or ($State.lastSearchBoot -and -not (Test-WduSameBoot ([string] $State.lastSearchBoot) $Boot))) { return @{ Run = $true; Reason = 'afterRestart' } }
    if ($Config.drivers -ne 'exclude' -and $State.deviceSignature -and $State.deviceSignature -ne 'unavailable') {
        $sig = Get-WduDeviceSignature (Get-WduDevicesNeedingDrivers (Get-WduPnpDevices))
        if ($sig -ne 'unavailable' -and $sig -ne [string] $State.deviceSignature) { return @{ Run = $true; Reason = 'afterDriverChange' } }
    }
    if ($due) { return @{ Run = $true; Reason = 'scheduled' } }
    return @{ Run = $false; Reason = '' }
}

<#
    untilFinalization: nothing eligible after a search. The stage stays open (not final) and searches
    again later; the wording never claims that nothing can become applicable.
#>
function Enter-WduMonitoring {
    param([hashtable] $Config, [hashtable] $Paths, [hashtable] $State, $Plan)
    $now = Get-WduNow
    if (-not $State.monitoring) { $State.monitoringSinceUtc = $now.ToString('o') }
    $State.monitoring = $true
    # Engine 2.5.0: idle until the next active run (timings.monitoringIdle).
    if (-not $State['idleSinceUtc']) { $State.idleSinceUtc = $now.ToString('o') }
    $State.nextSearchUtc = $now.AddHours([double] $Config.recheckIntervalHours).ToString('o')
    $State.nextSearchReason = ''
    $State.pass = ''
    try { [void] (Update-WduDeviceReport $State) } catch { }
    $unresolved = @($Plan.GaveUp).Count + @($Plan.Interaction).Count
    $hw = Get-WduHardwareSummary $State
    $text = "No additional applicable updates were found during this search$(if ($unresolved) { " ($unresolved update(s) unresolved after their attempts)" }). Windows Update stays open while the deployment runs: next search at $($State.nextSearchUtc) (earlier after a restart or a device change), final search when the deployment finalizes."
    if ($hw.state -eq 'DevicesStillNeedDrivers') { $text += " $($hw.devicesNeedingDrivers) device(s) still need a driver; Windows Update offered none for them in this search." }
    Set-WduStatus 'UpToDate' $text $State
    Save-WduState $State $Paths
    Write-WduLog "Monitoring: $text"
    Add-WdbActivity $Config.dataRoot 'windowsUpdate' $text 'info'
    Set-WduStatus 'Monitoring' $text $State
    return 'Monitoring'
}

<#
    restartOwner=orchestrator (contract section 4): the state is saved first, then the request is
    written; the engine stops at a safe point (WaitingForRestart) and continues after the restart.
#>
function Request-WduOrchestratorRestart {
    param([hashtable] $Config, [hashtable] $Paths, [hashtable] $State, [string] $Reason)
    $req = [ordered]@{ owner = 'windowsUpdate'; reason = $Reason; requestedUtc = (Get-WduNow).ToString('o'); bootTimeUtc = (Get-WdbBootTime); resume = 'search' }
    $State.pendingRestart = $req
    $State.nextSearchReason = 'afterRestart'
    # Engine 2.5.0: numbered over the deployment, with its run and the boot it was requested in (restart timing).
    $State.restarts = @(@($State.restarts) + @([ordered]@{ atUtc = $req.requestedUtc; reason = $Reason; pass = $State.pass; number = [int] $State['priorReboots'] + [int] $State.reboots + 1; requestedFrom = 'orchestrator'; run = (Get-WduRunNumber $State); boot = $req.bootTimeUtc }))
    if ($script:WduSearch) { $script:WduSearch.restartRequired = $true }
    Save-WduState $State $Paths
    try {
        if (-not (Test-Path -LiteralPath $Paths.RestartRequests)) { New-Item -ItemType Directory -Path $Paths.RestartRequests -Force | Out-Null }
        Write-WduJson $Paths.RestartRequest $req
    } catch {
        Write-WduLog "Could not write the restart request: $($_.Exception.Message)" 'ERROR'
        throw
    }
    $text = "A restart is required ($Reason). The deployment restarts the computer when nothing is being installed; Windows Update continues after the restart."
    Write-WduLog "Restart requested from the deployment orchestrator: $Reason."
    Add-WdbActivity $Config.dataRoot 'windowsUpdate' $text 'info'
    Set-WduStatus 'WaitingForRestart' $text $State
    return 'WaitingForRestart'
}

# ------------------------------------------------------------------------------------------------
# Engine 2.5.0: cumulative record across the runs of one deployment, timings, verification status
# ------------------------------------------------------------------------------------------------

# Activities timed in every run (seconds), in report order.
$script:WduTimingKeys = @('initialDelay', 'networkWait', 'searching', 'downloading', 'waitingForLock', 'waitingForServicing', 'installing', 'retryWait', 'confirmationWait', 'verification', 'settingsRefresh', 'restarts', 'monitoringIdle')

<# The run a record (installed, pass, restart, search) belongs to; records written before 2.5.0 belong to run 1. #>
function Get-WduRecordRun { param($Record) if ($Record -is [System.Collections.IDictionary] -and $Record['run']) { return [int] $Record['run'] }; return 1 }

function Get-WduRunNumber { param($State) return [Math]::Max(1, [int] $State['run']) }

function Get-WduSecondsSince { param([DateTime] $Since) return [Math]::Max(0, ((Get-WduNow) - $Since).TotalSeconds) }

<# Adds seconds to an activity of this run; with -PassKey also to the record of the current pass. #>
function Add-WduTime {
    param([hashtable] $State, [string] $Key, [double] $Seconds, [string] $PassKey = '')
    if ($Seconds -le 0) { return }
    if ($State['timings'] -isnot [hashtable]) { $State.timings = @{} }
    $State.timings[$Key] = [Math]::Round([double] $State.timings[$Key] + $Seconds, 1)
    if ($PassKey -and $State['pass']) {
        $run = Get-WduRunNumber $State
        $p = @(@($State.passes) | Where-Object { $_ -is [System.Collections.IDictionary] -and [string] $_['pass'] -eq [string] $State.pass -and (Get-WduRecordRun $_) -eq $run } | Select-Object -Last 1)
        if ($p.Count) { $p[0][$PassKey] = [Math]::Round([double] $p[0][$PassKey] + $Seconds, 1) }
    }
}

<# The timings of one run in report order, with the wall clock and what no activity accounts for. #>
function ConvertTo-WduTimingRecord {
    param($Timings, [string] $StartedUtc, [string] $FinishedUtc)
    $o = [ordered]@{}
    $sum = 0.0
    foreach ($k in $script:WduTimingKeys) {
        $v = [Math]::Round([double] $(if ($Timings -is [System.Collections.IDictionary]) { $Timings[$k] } else { 0 }), 1)
        $o[$k] = $v; $sum += $v
    }
    $wall = $null
    try { if ($StartedUtc -and $FinishedUtc) { $wall = [Math]::Round(((ConvertTo-WduDate $FinishedUtc) - (ConvertTo-WduDate $StartedUtc)).TotalSeconds, 1) } } catch { }
    $o.wallClock = $wall
    $o.unaccounted = $(if ($null -ne $wall) { [Math]::Round([Math]::Max(0, $wall - $sum), 1) } else { $null })
    return $o
}

<#
    result.json timings: this run, every run and the total (seconds by activity, wall clock and what
    no activity accounts for), per pass (download, install, install lock, servicing) and the searches.
#>
function Get-WduTimingsView {
    param([hashtable] $State, $Current)
    $keys = @($script:WduTimingKeys) + 'wallClock'
    $total = [ordered]@{}
    foreach ($k in $keys) { $total[$k] = 0.0 }
    $perRun = @()
    foreach ($r in @(@(@($State['history']) | Where-Object { $_ }) + @($Current))) {
        $t = $r['timings']
        $rec = [ordered]@{ run = $r['run']; status = $r['status'] }
        foreach ($k in $keys + 'unaccounted') {
            $v = $(if ($t -is [System.Collections.IDictionary]) { $t[$k] } else { $null })
            $rec[$k] = $v
            if ($k -ne 'unaccounted' -and $null -ne $v) { $total[$k] = [Math]::Round([double] $total[$k] + [double] $v, 1) }
        }
        $perRun += $rec
    }
    $sum = 0.0
    foreach ($k in $script:WduTimingKeys) { $sum += [double] $total[$k] }
    $total.unaccounted = [Math]::Round([Math]::Max(0, [double] $total.wallClock - $sum), 1)
    $perPass = @(@($State.passes) | Where-Object { $_ -is [System.Collections.IDictionary] -and [string] $_['pass'] -ne 'D' } | ForEach-Object {
        [ordered]@{ run = (Get-WduRecordRun $_); pass = [string] $_['pass']; updates = @($_['updates']).Count; downloadSeconds = [double] $_['downloadSeconds']; installSeconds = [double] $_['installSeconds']; lockWaitSeconds = [double] $_['lockWaitSeconds']; servicingWaitSeconds = [double] $_['servicingWaitSeconds'] } })
    $durations = @(@($State.searches) | Where-Object { $_ -is [System.Collections.IDictionary] -and $null -ne $_['durationSeconds'] } | ForEach-Object { [double] $_['durationSeconds'] })
    [ordered]@{
        unit = 'seconds'
        note = 'Measured by the engine: searching, downloading and installing are the Windows Update calls; waitingForLock is the install lock shared with the application engine; waitingForServicing is Windows installing by itself or a Windows Installer (MSI) installation; restarts run from the request to the engine resuming after the restart; monitoringIdle is the time between searches while the deployment works on other stages.'
        thisRun = $Current['timings']
        total = $total
        perRun = @($perRun)
        perPass = @($perPass)
        searches = [ordered]@{ count = @(@($State.searches) | Where-Object { $_ }).Count; timed = $durations.Count; totalSeconds = [Math]::Round([double] ($durations | Measure-Object -Sum).Sum, 1); longestSeconds = $(if ($durations.Count) { [Math]::Round([double] ($durations | Measure-Object -Maximum).Maximum, 1) } else { 0 }) }
    }
}

<# The last time this engine installed an update (all runs of the deployment), or $null. #>
function Get-WduLastInstallUtc {
    param([hashtable] $State)
    $last = $null
    foreach ($i in @($State.installed | Where-Object { $_ -is [System.Collections.IDictionary] -and $_['atUtc'] })) {
        try { $t = ConvertTo-WduDate $i['atUtc']; if (-not $last -or $t -gt $last) { $last = $t } } catch { }
    }
    return $last
}

<#
    A summary of one run for runs[] (result.json) and the history carried to the next run: when it
    ran, its final status (Interrupted when it never finished), why it started, what it installed,
    restarts, searches, what was given up, the Settings refresh and its timings.
#>
function New-WduRunSummary {
    param([hashtable] $State, [string] $Status, [string] $FinishedUtc)
    $run = Get-WduRunNumber $State
    $mine = @(@($State.installed) | Where-Object { $_ -is [System.Collections.IDictionary] -and (Get-WduRecordRun $_) -eq $run })
    $failed = @()
    foreach ($id in @($State.attempts.Keys)) {
        $a = $State.attempts[$id]
        if ($a -isnot [System.Collections.IDictionary]) { continue }
        if (-not ($a['gaveUp'] -or $a['interaction']) -or [string] $a['lastResult'] -in 'Succeeded', 'SucceededWithErrors') { continue }
        $failed += [ordered]@{ id = [string] $id; title = [string] $a['title']; kbs = @($a['kbs']); attempts = [int] $a['count']; lastResult = [string] $a['lastResult']; lastHResult = [string] $a['lastHResult']; category = [string] $a['lastCategory']; needsPerson = [bool] $a['interaction'] }
    }
    $sr = $State['settingsRefresh']
    [ordered]@{
        run = $run
        startedUtc = $State.firstStartUtc
        finishedUtc = $FinishedUtc
        status = $(if ($Status) { $Status } else { 'Interrupted' })
        trigger = $State['runTrigger']
        starts = [int] $State.starts
        reboots = [int] $State.reboots
        installed = $mine.Count
        drivers = @($mine | Where-Object { $_['driver'] }).Count
        installedUpdates = @($mine | ForEach-Object { "$((@($_['kbs']) -join ',')) $($_['title'])".Trim() })
        failed = @($failed)
        searches = @(@($State.searches) | Where-Object { $_ -is [System.Collections.IDictionary] -and (Get-WduRecordRun $_) -eq $run }).Count
        finalization = $(if ($State['finalization'] -is [System.Collections.IDictionary]) { [string] $State.finalization['status'] } else { '' })
        settingsRefresh = $(if ($sr -is [System.Collections.IDictionary]) { $(if ($sr['status']) { [string] $sr['status'] } elseif ($sr['completed']) { 'Confirmed' } elseif ($sr['requested']) { 'Unconfirmed' } else { 'NotAvailable' }) } else { '' })
        timings = (ConvertTo-WduTimingRecord $State['timings'] ([string] $State.firstStartUtc) $FinishedUtc)
    }
}

<# The deployment this run belongs to (<dataRoot>\state\deployment.json, read-only): Id = packageId|initializedUtc ('' = none), and the stage's launch message. #>
function Get-WduDeploymentInfo {
    param([hashtable] $Config)
    $out = @{ Id = ''; StageMessage = '' }
    $f = Join-Path (Join-Path $Config.dataRoot 'state') 'deployment.json'
    if (-not (Test-Path -LiteralPath $f)) { return $out }
    $d = $null
    try { $d = Read-WduJson $f } catch { return $out }
    if ($d -isnot [hashtable] -or -not $d['packageId']) { return $out }
    $out.Id = "$($d['packageId'])|$($d['initializedUtc'])"
    try { if ($d['stages'] -is [hashtable] -and $d.stages['windowsUpdate'] -is [hashtable]) { $out.StageMessage = [string] $d.stages.windowsUpdate['message'] } } catch { }
    return $out
}

<#
    Engine 2.5.0: at the first start of a run, continues the record of an earlier run of the same
    deployment (Install-UpdateEngine.ps1 keeps its state as previous-state.json). Carried over:
    installed updates, offered updates and driver decisions (the ledger), the attempts of installed
    updates, restarts, passes and searches (each tagged with its run), the restart and start counts
    and the summaries of the earlier runs. Not carried over: attempts of failed updates (a new run
    tries them again; the earlier failures stay in the run summaries), readiness, engine exceptions,
    finalization, the reboot limit. The file is consumed once (the *.bak archive keeps a copy).
    Returns $true when the record was continued.
#>
function Import-WduPreviousRun {
    param([hashtable] $Config, [hashtable] $Paths, [hashtable] $State)
    $info = Get-WduDeploymentInfo $Config
    $State.deploymentId = $info.Id
    $State.runTrigger = [ordered]@{ kind = 'first'; message = '' }
    $file = Join-Path $Paths.Root 'previous-state.json'
    if (-not (Test-Path -LiteralPath $file)) { return $false }
    try {
        $prev = $null
        try { $prev = Read-WduJson $file } catch { Write-WduLog "The earlier run's state (previous-state.json) is unreadable ($($_.Exception.Message)); this run starts a new record." 'WARN'; return $false }
        if ($prev -isnot [hashtable] -or -not $prev['firstStartUtc']) { return $false }
        if (-not $Config['carryOverRuns']) { Write-WduLog 'carryOverRuns is off: this run starts a new record (the earlier one stays in the *.bak archive).'; return $false }
        if (-not $info.Id -or [string] $prev['deploymentId'] -ne $info.Id) {
            Write-WduLog "The earlier Windows Update record belongs to $(if (-not $info.Id) { 'no known deployment' } else { 'another deployment' }); this run starts a new record (the earlier one stays in the *.bak archive)."
            return $false
        }
        $fresh = New-WduState
        foreach ($k in @($fresh.Keys)) { if (-not $prev.ContainsKey($k) -or $null -eq $prev[$k]) { $prev[$k] = $fresh[$k] } }
        if ($prev.attempts -isnot [hashtable]) { $prev.attempts = @{} }
        $prevRun = Get-WduRunNumber $prev
        $prevFinished = $(foreach ($k in 'finishedUtc', 'lastHeartbeatUtc', 'lastProgressUtc', 'lastSearchUtc') { if ($prev[$k]) { [string] $prev[$k]; break } })
        $tag = { param($List, [int] $N) , @(@($List) | Where-Object { $_ -is [System.Collections.IDictionary] } | ForEach-Object { if (-not $_['run']) { $_['run'] = $N }; $_ }) }
        $State.run = $prevRun + 1
        $State.history = @(@(@($prev['history']) | Where-Object { $_ }) + @(New-WduRunSummary $prev ([string] $prev['final']) ([string] $prevFinished)))
        $list = & $tag $prev['installed'] $prevRun; $State.installed = @($list)
        $State.runInstalledStart = @($State.installed).Count
        $list = & $tag $prev['restarts'] $prevRun; $State.restarts = @($list)
        $list = & $tag $prev['passes'] $prevRun; $State.passes = @($list)
        $list = & $tag $prev['searches'] $prevRun; $State.searches = @($list)
        if ($prev['offered'] -is [hashtable]) { $State.offered = $prev.offered }
        if ($prev['driverDecisions'] -is [hashtable]) { $State.driverDecisions = $prev.driverDecisions }
        foreach ($id in @($prev.attempts.Keys)) {
            $a = $prev.attempts[$id]
            if ($a -is [hashtable] -and [string] $a['lastResult'] -in 'Succeeded', 'SucceededWithErrors') { $State.attempts[$id] = $a }
        }
        $State.priorReboots = [int] $prev['priorReboots'] + [int] $prev['reboots']
        $State.priorStarts = [int] $prev['priorStarts'] + [int] $prev['starts']
        $State.deploymentFirstStartUtc = $(if ($prev['deploymentFirstStartUtc']) { $prev['deploymentFirstStartUtc'] } else { $prev['firstStartUtc'] })
        $State.lastSuccessfulSearchUtc = $prev['lastSuccessfulSearchUtc']
        $State.runTrigger = [ordered]@{ kind = 'continuation'; previousRun = $prevRun; previousStatus = $(if ($prev['final']) { [string] $prev['final'] } else { 'Interrupted' }); message = $(if ($info.StageMessage) { $info.StageMessage } else { 'The Windows Update stage was started again.' }) }
        Write-WduLog ("Continuing this deployment's Windows Update record: run {0} (earlier runs: {1}; installed so far {2}, restarts so far {3}). Started again: {4}" -f $State.run, @($State.history).Count, @($State.installed).Count, $State.priorReboots, $State.runTrigger.message)
        return $true
    } finally {
        Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
    }
}

<# A restart this engine asked for has happened (a new boot): when it resumed, and how long it took (request to resume). #>
function Complete-WduRestartTiming {
    param([hashtable] $State, [string] $Boot)
    $list = @(@($State.restarts) | Where-Object { $_ -is [System.Collections.IDictionary] })
    if (-not $list.Count) { return }
    $last = $list[-1]
    if ($last['resumedUtc'] -or -not $last['boot'] -or (Test-WduSameBoot ([string] $last['boot']) $Boot)) { return }
    $last['resumedUtc'] = (Get-WduNow).ToString('o')
    try {
        $s = Get-WduSecondsSince (ConvertTo-WduDate $last['atUtc'])
        $last['seconds'] = [Math]::Round($s, 1)
        Add-WduTime $State 'restarts' $s
    } catch { }
}

<#
    Engine 2.5.0: what the final verification established, kept apart (contract: never "fully
    updated" when one part is missing): the WUA verification (the engine's final search), the
    Settings refresh, remaining applicable updates and a pending restart.
#>
function Get-WduVerificationStatus {
    param([hashtable] $Config, [string] $Status, [System.Collections.IDictionary] $Result)
    $v = $(if ($Result.Contains('verification')) { $Result['verification'] } else { $null })
    $sm = $Result['summary']
    $sr = $Result['settingsRefresh']
    $wua = $(if ($v) { 'Succeeded' } elseif ($Status -in 'Failed', 'Offline') { 'Incomplete' } else { 'NotRun' })
    $srs = $(if (-not $Config['settingsRefresh']) { 'Disabled' } elseif ($sr -isnot [System.Collections.IDictionary]) { 'NotRequested' } elseif ($sr['status']) { [string] $sr['status'] } elseif ($sr['completed']) { 'Confirmed' } elseif ($sr['requested']) { 'Unconfirmed' } else { 'NotAvailable' })
    # Given up or needing a person, of another kind (a retry's selection), and applicable but not installed.
    $remaining = $(if ($sm -is [System.Collections.IDictionary]) { [int] $sm['remaining'] + [int] $sm['notSelected'] } else { 0 })
    $remaining += $(if ($v -and $v['ledger'] -is [System.Collections.IDictionary]) { [int] $v['ledger']['remaining'] } elseif ($sm -is [System.Collections.IDictionary]) { [int] $sm['notAttempted'] } else { 0 })
    $pending = [bool] (($sm -is [System.Collections.IDictionary] -and $sm['awaitingRestart']) -or $Result.Contains('restartRequired'))
    $settingsOk = $srs -in 'Confirmed', 'AlreadyCurrent'
    $full = ($wua -eq 'Succeeded' -and $remaining -eq 0 -and -not $pending -and $settingsOk -and $Status -eq 'Succeeded')
    $srText = switch ($srs) {
        'Confirmed' { 'Settings refresh confirmed (Windows Update completed a check after the request)' }
        'AlreadyCurrent' { 'Settings refresh not needed (Windows Update had already checked after the last installation)' }
        'Unconfirmed' { 'Settings refresh unconfirmed (requested; Windows did not report a completed check within the bounded wait)' }
        'Refused' { 'Settings refresh refused by Windows' }
        'NotAvailable' { 'Settings refresh not available on this Windows version' }
        'Disabled' { 'Settings refresh turned off' }
        default { 'Settings refresh not requested (the final verification did not reach it)' }
    }
    $text = "$(if ($wua -eq 'Succeeded') { 'WUA verification succeeded (the final search through the Windows Update Agent)' } else { "WUA verification $($wua.ToLowerInvariant()) (no final search result)" }); $srText; remaining applicable updates: $remaining; restart pending: $(if ($pending) { 'yes' } else { 'no' })."
    $text += $(if ($full) { ' Fully verified.' } else { ' Not fully verified: see the parts above.' })
    [ordered]@{ wuaVerification = $wua; wuaVerifiedUtc = $(if ($v) { $v['atUtc'] } else { $null }); settingsRefresh = $srs
        settingsLastCheckUtc = $(if ($sr -is [System.Collections.IDictionary]) { $(if ($sr['lastSuccessfulScanAfter']) { $sr['lastSuccessfulScanAfter'] } else { $sr['lastSuccessfulScanBefore'] }) } else { $null })
        remainingApplicable = $remaining; pendingRestart = $pending; fullyVerified = $full; text = $text }
}

# ------------------------------------------------------------------------------------------------
# Outcomes
# ------------------------------------------------------------------------------------------------

function Complete-Wdu {
    param([hashtable] $Config, [hashtable] $Paths, [hashtable] $State, [string] $Status, [string] $Reason, $Plan = $null)
    # Engine 2.0.0: a plan built for one purpose (readiness, engine stop) may lack the lists.
    if ($Plan -is [hashtable]) { foreach ($k in 'GaveUp', 'Skipped', 'Interaction', 'AfterRestart') { if (-not $Plan.ContainsKey($k) -or $null -eq $Plan[$k]) { $Plan[$k] = @() } } }
    $now = (Get-WduNow).ToString('o')
    $result = [ordered]@{
        status        = $Status
        reason        = $Reason
        engineVersion = $script:EngineVersion
        computer      = $env:COMPUTERNAME
        # Engine 2.5.0: cumulative over the runs of this deployment (the first run's start, every
        # start and restart, every installed update with its run); runStartedUtc is this run's start.
        startedUtc    = $(if ($State['deploymentFirstStartUtc']) { $State.deploymentFirstStartUtc } else { $State.firstStartUtc })
        finishedUtc   = $now
        starts        = [int] $State['priorStarts'] + [int] $State.starts
        reboots       = [int] $State['priorReboots'] + [int] $State.reboots
        run           = (Get-WduRunNumber $State)
        runStartedUtc = $State.firstStartUtc
        installed     = @($State.installed)
        failed        = @(if ($Plan) { @($Plan.GaveUp) + @(if ($Plan.ContainsKey('AfterRestart')) { $Plan.AfterRestart }) })
        skipped       = @(if ($Plan) { $Plan.Skipped })
        # Engine 1.2.0: updates Windows said need a person, and the counts by kind.
        requiresInteraction = @(if ($Plan -and $Plan.ContainsKey('Interaction')) { $Plan.Interaction })
        counts        = [ordered]@{
            installed         = @($State.installed).Count
            installedOptional = @($State.installed | Where-Object { $_ -is [hashtable] -and $_['optional'] }).Count
            installedDrivers  = @($State.installed | Where-Object { $_ -is [hashtable] -and $_['driver'] }).Count
            failed            = @(if ($Plan) { @($Plan.GaveUp) + @(if ($Plan.ContainsKey('AfterRestart')) { $Plan.AfterRestart }) }).Count
            requiresInteraction = @(if ($Plan -and $Plan.ContainsKey('Interaction')) { $Plan.Interaction }).Count
            skipped           = @(if ($Plan) { $Plan.Skipped }).Count
        }
        policy        = [ordered]@{ optionalUpdates = $Config.optionalUpdates; previewUpdates = [bool] $Config['previewUpdates']; drivers = $Config.drivers; featureUpdates = $Config.featureUpdates; maxAttemptsPerUpdate = $Config.maxAttemptsPerUpdate }
    }
    # Engine 2.0.0: why processing stopped, readiness, passes, restarts, engine exceptions, verification.
    $State.stopReason = $Reason
    $result.stopReason = $Reason
    $result.readiness = $State.readiness
    $result.passes = @($State.passes)
    $result.restarts = @($State.restarts)
    # Engine 2.3.0: how often and how long the engine waited for busy servicing before installing.
    $result.servicingWaits = $(if ($State['servicing'] -is [System.Collections.IDictionary]) { [ordered]@{ waits = [int] $State.servicing['waits']; waitedSeconds = [int] $State.servicing['waitedSeconds']; lastReason = [string] $State.servicing['lastReason'] } } else { [ordered]@{ waits = 0; waitedSeconds = 0; lastReason = '' } })
    $result.engineExceptions = @($State.engineExceptions | ForEach-Object { $e = [ordered]@{}; foreach ($k in $_.Keys) { if ($k -ne 'stack') { $e[$k] = $_[$k] } }; $e })
    $result.counts.engineExceptions = @($State.engineExceptions).Count
    $byCategory = [ordered]@{}
    foreach ($f in $result.failed) { $c = $(if ($f -is [System.Collections.IDictionary] -and $f['category']) { [string] $f['category'] } else { 'NativeResultFailure' }); $byCategory[$c] = 1 + [int] $byCategory[$c] }
    $result.failedByCategory = $byCategory
    $result.drivers = @($State.installed | Where-Object { $_ -is [hashtable] -and $_['driver'] } | ForEach-Object { [ordered]@{ title = $_.title; device = $_['device']; result = $_.result } })
    if ($Plan -and $Plan.ContainsKey('NotAttempted')) { $result.notAttempted = @($Plan.NotAttempted) }
    if ($Plan -and $Plan.ContainsKey('Verification')) { $result.verification = $Plan.Verification }
    # Engine 2.2.0: the reconciled ledger; without a final search only what this engine itself knows.
    $result.ledger = $(if ($Plan -and $Plan.ContainsKey('Verification') -and $Plan.Verification['ledger']) { $Plan.Verification['ledger'] }
                       else { $lg = Get-WduLedger $State @() $Config $null; $lg.source = 'No final search ran (the stage stopped early): only what this engine recorded. Superseded, excluded and remaining are not known.'; $lg.superseded = $null; $lg.alreadySatisfied = $null; $lg.excludedTotal = $null; $lg.excluded = $null; $lg.failed = $null; $lg.needsPerson = $null; $lg.remaining = $null; $lg.stillOffered = $null; $lg.reconciled = $false; $lg })
    if ($Plan -and $Plan.ContainsKey('Category')) { $result.category = $Plan.Category }
    if ($Plan -and $Plan.ContainsKey('TechnicianAction')) { $result.technicianAction = $Plan.TechnicianAction }
    # Engine 2.1.0: the final Settings refresh and the truthful update state with its counts.
    $result.settingsRefresh = $State['settingsRefresh']
    $us = Get-WduUpdateState $Status $result
    $result.updateState = $us.state
    $result.updateStateText = $us.text
    $result.summary = $us.summary
    # Integration review: the requested restart did not happen (Complete-WduWithoutRestart).
    if ($Plan -is [hashtable] -and $Plan.ContainsKey('RestartRequired') -and $Plan.RestartRequired) {
        $result.restartRequired = $Plan.RestartRequired
        $result.updateState = 'RestartRequired'
        $result.updateStateText = "A restart is still required to finish installing updates ($($Plan.RestartRequired['reason'])); the engine did not restart the computer."
        $result.summary.awaitingRestart = $true
    }
    # Engine 2.5.0: the parts of the verification apart; "up to date" never hides an unconfirmed Settings refresh.
    $result.verificationStatus = Get-WduVerificationStatus $Config $Status $result
    if ($result.updateState -in 'UpToDate', 'UpToDateUnderPolicy', 'PreviewUpdatesExcluded' -and $result.verificationStatus.settingsRefresh -notin 'Confirmed', 'AlreadyCurrent', 'Disabled') {
        $result.updateStateText += " Settings > Windows Update did not confirm a check after the last installation (Settings refresh: $($result.verificationStatus.settingsRefresh)), so it may show an older ""Last checked"" time; the WDB search through the Windows Update Agent is the verification."
    }
    # Engine 2.4.0: lifecycle, search records, device report, ready marker, finalization.
    if (-not $State['readyMarker']) {
        Write-WduReadyMarker $Config $Paths $State "Windows Update stage finished ($Status) before its readiness passes completed: $Reason" -Degraded:($Status -notin 'Succeeded', 'CompletedWithFollowUp', 'CompletedWithFailures')
    }
    if (Test-WduFinalizing $State) { $State.finalization.status = 'Completed'; $State.finalization.completedUtc = $now }
    $State.monitoring = $false
    $State.nextSearchUtc = $null
    try { [void] (Update-WduDeviceReport $State) } catch { }
    $result.lifecycle = Get-WduLifecycle $Status $State
    $result.lifecycleMode = [string] $Config.lifecycle
    $result.finalVerification = $(if ($Plan -and $Plan.ContainsKey('Verification')) { 'Completed' } else { 'NotStarted' })
    $result.finalization = $State['finalization']
    $result.lastSearchUtc = $State['lastSearchUtc']
    $result.lastSuccessfulSearchUtc = $State['lastSuccessfulSearchUtc']
    $result.searches = @(@($State['searches']) | Where-Object { $_ })
    $result.readyMarker = $State['readyMarker']
    $result.hardware = Get-WduHardwareSummary $State
    $result.driverDecisions = @(@($State.driverDecisions.Values) | Where-Object { $_ } | Sort-Object { [string] $_['title'] })
    $c2 = Get-WduCounts $State
    foreach ($k in 'drivers', 'optional', 'previews', 'excludedByPolicy', 'unresolved', 'searches') { $result.counts[$k] = $c2[$k] }
    $result.policy.lifecycle = [string] $Config.lifecycle
    $result.policy.recheckIntervalHours = $Config['recheckIntervalHours']
    $result.policy.restartOwner = [string] $Config['restartOwner']
    # Engine 2.5.0: every run of this deployment (earlier ones carried over), what failed in an earlier
    # run and was not installed since, and where the time went.
    $run = Get-WduRunNumber $State
    $State.finishedUtc = $now
    $current = New-WduRunSummary $State $Status $now
    $result.runs = @(@(@($State['history']) | Where-Object { $_ }) + @($current))
    $result.counts.runs = @($result.runs).Count
    $result.counts.installedThisRun = [int] $current.installed
    $installedIds = @{}
    foreach ($i in @($State.installed | Where-Object { $_ -is [System.Collections.IDictionary] })) { $installedIds[[string] $i['id']] = $true }
    $nowFailed = @{}
    foreach ($f in @($result.failed) + @($result.requiresInteraction)) { if ($f -is [System.Collections.IDictionary] -and $f['id']) { $nowFailed[[string] $f['id']] = $true } }
    $result.earlierRunFailures = @(foreach ($h in @($State['history'])) { foreach ($f in @($h['failed'])) { if ($f -is [System.Collections.IDictionary] -and -not $installedIds.ContainsKey([string] $f['id']) -and -not $nowFailed.ContainsKey([string] $f['id'])) { $o = [ordered]@{ run = $h['run'] }; foreach ($k in $f.Keys) { $o[$k] = $f[$k] }; $o } } })
    $result.timings = Get-WduTimingsView $State $current
    Write-WduJson $Paths.Result $result
    $State.final = $Status
    Save-WduState $State $Paths
    if ($Status -in 'Succeeded', 'CompletedWithFollowUp', 'CompletedWithFailures') {
        if (-not (Test-Path -LiteralPath $Paths.MarkerDir)) { New-Item -ItemType Directory -Path $Paths.MarkerDir -Force | Out-Null }
        Write-WduJson $Paths.Marker ([ordered]@{ status = $Status; finishedUtc = $now; result = $Paths.Result })
    }
    $level = switch ($Status) { 'Succeeded' { 'INFO' } 'CompletedWithFailures' { 'WARN' } 'CompletedWithFollowUp' { 'WARN' } default { 'ERROR' } }
    Write-WduLog ("UPDATE STATE: {0}. {1}" -f $result.updateState, $result.updateStateText)
    Write-WduLog ("FINISHED: {0}. {1} Installed {2} (optional {3}, drivers {4}), failed {5}, need a person {6}, skipped {7}, reboots {8}.{9}" -f $Status, $Reason, @($result.installed).Count, $result.counts.installedOptional, $result.counts.installedDrivers, @($result.failed).Count, @($result.requiresInteraction).Count, @($result.skipped).Count, $result.reboots, $(if ($run -gt 1) { " Over $run runs of this deployment; this run installed $($result.counts.installedThisRun) and restarted $($State.reboots) time(s)." } else { '' })) $level
    Write-WduLog ("VERIFICATION: {0}" -f $result.verificationStatus.text)
    $tt = $result.timings.thisRun
    Write-WduLog ("TIME (this run, s): searching {0}, downloading {1}, installing {2}, install lock {3}, servicing {4}, confirmation {5}, verification {6}, Settings refresh {7}, restarts {8}, monitoring {9}, wall clock {10}." -f $tt.searching, $tt.downloading, $tt.installing, $tt.waitingForLock, $tt.waitingForServicing, $tt.confirmationWait, $tt.verification, $tt.settingsRefresh, $tt.restarts, $tt.monitoringIdle, $tt.wallClock)
    foreach ($f in $result.failed) { Write-WduLog ("  FAILED   {0} {1} ({2} attempts, last {3} {4}) [{5}]" -f ($f.kbs -join ','), $f.title, $f.attempts, $f.lastResult, (Get-WduHResultText ([string] $f.lastHResult)), $f['category']) 'WARN' }
    foreach ($x in @($State.engineExceptions)) { Write-WduLog ("  ENGINE   {0}" -f (Format-WduException $x)) 'WARN' }
    foreach ($f in $result.requiresInteraction) { Write-WduLog ("  PERSON   {0} {1}: {2}" -f ($f.kbs -join ','), $f.title, $f.reason) 'WARN' }
    foreach ($s in $result.skipped) { Write-WduLog ("  SKIPPED  {0} {1}: {2}" -f ($s.kbs -join ','), $s.title, $s.reason) }
    $eventId = switch ($Status) { 'Succeeded' { 1100 } 'CompletedWithFailures' { 1101 } 'CompletedWithFollowUp' { 1104 } 'Failed' { 1102 } default { 1103 } }
    $entryType = switch ($Status) { 'Succeeded' { 'Information' } 'CompletedWithFailures' { 'Warning' } 'CompletedWithFollowUp' { 'Warning' } default { 'Error' } }
    Write-WduEvent $eventId "Windows Update automation finished: $Status. $Reason See $($Paths.Result)." $entryType
    Add-WdbActivity $Config.dataRoot 'windowsUpdate' ("Windows Update finished: {0}. {1} Installed {2} update(s) ({3} optional, {4} drivers)." -f $Status, $Reason, @($result.installed).Count, $result.counts.installedOptional, $result.counts.installedDrivers) $(if ($Status -eq 'Succeeded') { 'info' } elseif ($Status -in 'CompletedWithFollowUp', 'CompletedWithFailures') { 'warning' } else { 'error' })
    Set-WduStatus $Status $Reason $State
    Unregister-WduTask $Config
    return "Finished:$Status"
}

<#
    Engine 2.3.0: what would make Windows refuse an installation right now (supported interfaces
    only): Reboot (RebootRequiredBeforeInstallation), Busy (with the reason) or Idle.
#>
function Get-WduServicingState {
    if (Test-WduRebootRequiredBeforeInstall) { return @{ State = 'Reboot'; Reason = 'Windows needs a restart before it can install more updates (RebootRequiredBeforeInstallation)' } }
    if (Test-WduInstallerBusy) { return @{ State = 'Busy'; Reason = 'Windows Update is already installing (for example its own automatic updates)' } }
    if (Test-WduMsiInstallActive) { return @{ State = 'Busy'; Reason = 'a Windows Installer (MSI) installation is running' } }
    return @{ State = 'Idle'; Reason = '' }
}

<#
    Engine 2.3.0: waits (bounded by servicingWaitMinutes, polling every 30 s) until Windows can
    install. Returns Idle, Reboot or Busy (still busy when the wait ended). The wait is recorded in
    state.servicing (count, seconds, last reason) and shown as WaitingForInstaller.
#>
function Wait-WduServicingIdle {
    param([hashtable] $Config, [hashtable] $State, [string] $What)
    $limit = [Math]::Max(1, [int] $Config.servicingWaitMinutes) * 60
    $waited = 0
    if ($State['servicing'] -isnot [hashtable]) { $State.servicing = @{ waits = 0; waitedSeconds = 0; lastReason = ''; lastUtc = $null } }
    while ($true) {
        $s = Get-WduServicingState
        if ($s.State -eq 'Idle') {
            if ($waited -gt 0) { Write-WduLog "  Windows servicing is idle after $waited s; $What." }
            return 'Idle'
        }
        if ($s.State -eq 'Reboot') { Write-WduLog "  $($s.Reason); not installing now." 'WARN'; return 'Reboot' }
        if ($waited -eq 0) {
            $State.servicing.waits = [int] $State.servicing['waits'] + 1
            $State.servicing.lastReason = $s.Reason; $State.servicing.lastUtc = (Get-WduNow).ToString('o')
            Write-WduLog "  Waiting before installing: $($s.Reason) (at most $([int] ($limit / 60)) min)."
        }
        if ($waited -ge $limit) { Write-WduLog "  Windows servicing is still busy after $([int] ($limit / 60)) min ($($s.Reason)); installing later." 'WARN'; return 'Busy' }
        Set-WduStatus 'WaitingForInstaller' "Waiting before $What`: $($s.Reason). Installing now would be refused (0x80240016)." $State
        Wait-Wdu 30
        $waited += 30
        $State.servicing.waitedSeconds = [int] $State.servicing['waitedSeconds'] + 30
    }
}

function Request-WduReboot {
    param([hashtable] $Config, [hashtable] $Paths, [hashtable] $State, [string] $Reason, $Plan = $null)
    if ([int] $State.reboots -ge [int] $Config.maxReboots) {
        return Complete-Wdu $Config $Paths $State 'Failed' "Reboot limit ($($Config.maxReboots)) reached while a restart is still required ($Reason)." $Plan
    }
    # Engine 2.4.0: the deployment orchestrator owns restarts (schema 16 packages, untilFinalization).
    if ([string] $Config['restartOwner'] -eq 'orchestrator') { return Request-WduOrchestratorRestart $Config $Paths $State $Reason }
    # Never restart while an application is being installed.
    $t0 = Get-WduNow
    $lock = Enter-WduInstallLockFair $Config ([int] $Config.lockWaitMinutes * 60)
    Add-WduTime $State 'waitingForLock' (Get-WduSecondsSince $t0)
    if (-not $lock) {
        Write-WduLog "Restart deferred ($Reason): another installation holds the install lock. Trying again at the next start." 'WARN'
        Set-WduStatus 'RebootDeferred' $Reason $State
        return 'RebootDeferred'
    }
    try {
        $State.reboots = [int] $State.reboots + 1
        $State.restarts = @(@($State.restarts) + @([ordered]@{ atUtc = (Get-WduNow).ToString('o'); reason = $Reason; pass = $State.pass; number = [int] $State['priorReboots'] + [int] $State.reboots; run = (Get-WduRunNumber $State); boot = (Get-WdbBootTime) }))
        $State.nextSearchReason = 'afterRestart'
        if ($script:WduSearch) { $script:WduSearch.restartRequired = $true }
        Save-WduState $State $Paths
        Write-WduLog "Restart $($State.reboots)/$($Config.maxReboots): $Reason. Resuming after boot."
        Set-WduStatus 'Rebooting' $Reason $State
        Write-WduEvent 1001 "Restarting to continue Windows Update ($Reason)."
        Add-WdbActivity $Config.dataRoot 'windowsUpdate' "Windows Update restarts the computer ($Reason); updating continues after the restart (restart $($State.reboots) of at most $($Config.maxReboots))." 'info'
        Set-WdbRestartPending $Config.dataRoot 'WindowsUpdate' $Reason
        Invoke-WduReboot -WarningSeconds ([int] $Config.rebootWarningSeconds) -Reason $Reason
        # Hold the lock through the warning period so nothing starts installing before the restart.
        Wait-Wdu ([int] $Config.rebootWarningSeconds + 120)
    } finally {
        Exit-WdbInstallLock $lock
    }
    return 'Rebooting'
}

function Test-WduDeadline {
    param([hashtable] $Config, [hashtable] $State)
    # Engine 2.4.0: untilFinalization bounds the active time (searching and installing), not
    # monitoring; before the first successful search (readiness, offline) the wall clock counts.
    if ([string] $Config.lifecycle -eq 'untilFinalization' -and $State.readiness -and $State.readiness['searchSucceeded']) {
        $run = $(if ($script:WduRunStart) { [Math]::Max(0, ((Get-WduNow) - $script:WduRunStart).TotalSeconds - [double] $script:WduLockWaitSeconds) } else { 0 })
        return (([double] $State['activeSeconds'] + $run) / 3600) -ge [double] $Config.maxRuntimeHours
    }
    ((Get-WduNow) - (ConvertTo-WduDate $State.firstStartUtc)).TotalHours -ge [double] $Config.maxRuntimeHours
}

# ------------------------------------------------------------------------------------------------
# Main loop
# ------------------------------------------------------------------------------------------------

<#
    Engine 2.0.0: first-start readiness. Checks what can be checked without waiting (services,
    agent, pending restart); the proof that Windows Update is ready is the first successful search
    in the main loop (bounded by readinessSearchAttempts), never an arbitrary wait. Returns 'Ready'
    or the outcome that ends this start (a readiness restart, or a final state).
#>
function Invoke-WduReadiness {
    param([hashtable] $Config, [hashtable] $Paths, [hashtable] $State)
    if (-not $State.readiness) {
        $State.readiness = [ordered]@{ startedUtc = (Get-WduNow).ToString('o'); status = 'Checking'; services = $null; agentEnabled = $null
            rebootPendingAtStart = $null; restartDone = $false; installerBusySeconds = 0; searchSucceeded = $false; searchAttempts = 0
            lastSearchError = ''; prerequisites = @(); bootstrapNeeded = $null; readyUtc = $null }
    }
    $r = $State.readiness
    if ($r['status'] -eq 'Ready') { return 'Ready' }
    Set-WduStatus 'CheckingReadiness' 'Checking that Windows Update is ready (services, pending restart, first search).' $State
    $r.services = Get-WduServiceStates
    $r.agentEnabled = Test-WduAgentEnabled
    foreach ($n in 'wuauserv', 'bits') {
        $svc = $r.services[$n]
        if ($svc -and ($svc['startType'] -eq 'Disabled' -or $svc['status'] -eq 'Missing')) {
            $r.status = 'NotReady'
            Save-WduState $State $Paths
            $plan = @{ Category = 'NotReady'; TechnicianAction = "The $n service is $($svc['startType']). Set it back to Manual (the Windows default) or remove the policy or tool that disabled it, then run Retry Windows Update." }
            return Complete-Wdu $Config $Paths $State 'Failed' "Windows Update cannot run: the $n service is $($svc['startType'])." $plan
        }
    }
    $pending = [bool] (Test-WduRebootPending)
    if ($null -eq $r['rebootPendingAtStart']) { $r.rebootPendingAtStart = $pending }
    # Engine 2.5.0: "before installing anything" in this run (updates of earlier runs do not count).
    if ($pending -and $Config.readinessRestart -and -not $r['restartDone'] -and (@($State.installed).Count - [int] $State['runInstalledStart']) -le 0) {
        $r.restartDone = $true
        Save-WduState $State $Paths
        Write-WduLog 'Readiness: Windows already has a restart pending; restarting once before installing anything.'
        return Request-WduReboot $Config $Paths $State 'a restart was already pending before updating (readiness check)'
    }
    $r.status = 'WaitingForSearch'
    Save-WduState $State $Paths
    return 'Ready'
}

<#
    Engine 2.0.0, pass D: what the final search shows. Installed updates must no longer be offered;
    updates offered earlier that are neither offered nor installed by this engine are reported as no
    longer offered (WUA does not say whether they were superseded, became inapplicable, or were
    installed by Windows' own automatic updates); devices with problems are listed.
#>
<#
    Engine 2.2.0: update IDs that Windows Update's own history records as installed successfully
    (IUpdateSearcher.QueryHistory: read-only, it never searches, downloads or installs). Used only
    to tell "installed by Windows itself" from "superseded" for updates that stopped being offered.
    Returns a set of IDs, or $null when the history cannot be read.
#>
function Get-WduHistoryInstalledIds {
    param([int] $Max = 1000)
    try {
        $searcher = (New-Object -ComObject 'Microsoft.Update.Session').CreateUpdateSearcher()
        $ids = @{}
        $n = [Math]::Min($Max, [int] $searcher.GetTotalHistoryCount())
        if ($n -gt 0) {
            $h = $searcher.QueryHistory(0, $n)
            for ($i = 0; $i -lt [int] $h.Count; $i++) {
                $e = $h.Item($i)
                # Operation 1 = installation; ResultCode 2 = succeeded, 3 = succeeded with errors.
                if ([int] $e.Operation -eq 1 -and [int] $e.ResultCode -in 2, 3) { $ids[[string] $e.UpdateIdentity.UpdateID] = $true }
            }
        }
        return $ids
    } catch { return $null }
}

<# Engine 2.2.0: the policy group of a skip reason (Get-WduSkipReason). #>
function Get-WduExclusionGroup {
    param([string] $Reason)
    switch -Wildcard ($Reason) {
        'feature update*' { return 'featureUpdates' }
        'preview update*' { return 'previews' }
        'optional update*' { return 'optional' }
        'driver (policy*' { return 'drivers' }
        'excluded: policy resolveMissing*' { return 'drivers' }
        'firmware*' { return 'firmware' }
        'Insider*' { return 'insider' }
        'excluded by configuration*' { return 'excludedKbs' }
        'not selected for this retry*' { return 'notSelected' }
    }
    return 'other'
}

<#
    Engine 2.2.0: every update this engine was ever offered, in exactly one group, from the final
    search (the WDB scan through the Windows Update Agent; it is not what Settings > Windows Update
    lists, see settingsRefresh):
      installed            installed by this engine (by kind: drivers, optional, previews)
      superseded           no longer offered and not in Windows Update's history as installed
      alreadySatisfied     no longer offered, and the history shows Windows installed it itself
      excluded             still offered, left out by policy (by reason)
      failed / needsPerson still offered, given up (or Windows said a person must install it)
      remaining            still offered, applicable and not installed (not attempted, or waiting)
    discovered = installed + superseded + alreadySatisfied + stillOffered; "reconciled" says so.
#>
function Get-WduLedger {
    param([hashtable] $State, [object[]] $Updates, [hashtable] $Config, $History = $null)
    $installedIds = @{}
    foreach ($i in @($State.installed | Where-Object { $_ -is [hashtable] })) { $installedIds[[string] $i['id']] = $true }
    $now = @{}
    foreach ($u in @($Updates)) { $now[[string] $u.Id] = $u }
    $all = @{}
    foreach ($k in @($State.offered.Keys) + @($installedIds.Keys)) { $all[[string] $k] = $true }
    $excluded = [ordered]@{}
    $l = [ordered]@{ source = 'WDB search through the Windows Update Agent (IsInstalled=0 and IsHidden=0); not the list Settings > Windows Update shows'
        atUtc = (Get-WduNow).ToString('o'); discovered = $all.Count; attempted = @($State.attempts.Keys).Count
        installed = [ordered]@{ total = $installedIds.Count
                                drivers = @($State.installed | Where-Object { $_ -is [hashtable] -and $_['driver'] }).Count
                                optional = @($State.installed | Where-Object { $_ -is [hashtable] -and $_['optional'] -and -not $_['driver'] -and -not $_['preview'] }).Count
                                previews = @($State.installed | Where-Object { $_ -is [hashtable] -and $_['preview'] }).Count }
        superseded = 0; alreadySatisfied = 0; historyAvailable = ($History -is [hashtable]); excluded = $excluded; excludedTotal = 0; failed = 0; needsPerson = 0; remaining = 0
        stillOffered = 0; installedStillOffered = 0; reconciled = $false }
    foreach ($id in @($all.Keys)) {
        if ($installedIds.ContainsKey($id)) { if ($now.ContainsKey($id)) { $l.installedStillOffered++ }; continue }
        if (-not $now.ContainsKey($id)) {
            if ($History -is [hashtable] -and $History.ContainsKey($id)) { $l.alreadySatisfied++ } else { $l.superseded++ }
            continue
        }
        $l.stillOffered++
        $u = $now[$id]
        $reason = Get-WduSkipReason $u $Config $State
        if (-not $reason) { $l.remaining++ }
        elseif ($reason -like 'gave up: Windows reported that it needs a signed-in person*') { $l.needsPerson++ }
        elseif ($reason -like 'gave up*') { $l.failed++ }
        else { $g = Get-WduExclusionGroup $reason; $excluded[$g] = 1 + [int] $excluded[$g]; $l.excludedTotal++ }
    }
    $l.reconciled = ($l.discovered -eq ($l.installed.total + $l.superseded + $l.alreadySatisfied + $l.stillOffered))
    return $l
}

function Get-WduVerification {
    param([hashtable] $State, [object[]] $Updates, [hashtable] $Config)
    $now = @{}
    foreach ($u in @($Updates)) { $now[$u.Id] = $u }
    $installedIds = @($State.installed | Where-Object { $_ -is [hashtable] } | ForEach-Object { [string] $_['id'] })
    $history = Get-WduHistoryInstalledIds
    $still = @($State.installed | Where-Object { $_ -is [hashtable] -and $now.ContainsKey([string] $_['id']) } | ForEach-Object { [ordered]@{ title = $_['title']; kbs = @($_['kbs']) } })
    $gone = @()
    foreach ($id in @($State.offered.Keys)) {
        if ($now.ContainsKey($id) -or $installedIds -contains $id) { continue }
        $o = $State.offered[$id]
        $a = $State.attempts[$id]
        $gone += [ordered]@{ title = $o['title']; kbs = @($o['kbs']); kind = $o['kind']; category = $(if ($history -is [hashtable] -and $history.ContainsKey([string] $id)) { 'InstalledByWindows' } else { 'Superseded' }); attempted = [bool] $a
            reason = 'offered earlier, no longer offered and not installed by this engine (superseded, no longer applicable, or installed by Windows itself)' }
    }
    $devices = @()
    if ($Config.verifyDevices) { $devices = @(Get-WduDeviceProblems) }
    [ordered]@{
        atUtc = (Get-WduNow).ToString('o')
        # Engine 2.2.0: every update ever offered, reconciled against this final search.
        ledger = (Get-WduLedger $State $Updates $Config $history)
        remainingOffered = @($Updates).Count
        installedStillOffered = @($still)
        noLongerOffered = @($gone)
        rebootPending = [bool] (Test-WduRebootPending)
        devicesWithProblems = @($devices)
    }
}

# ------------------------------------------------------------------------------------------------
# Engine 2.1.0: final check through the Update Orchestrator (Settings > Windows Update)
# ------------------------------------------------------------------------------------------------
<#
    A search through the Windows Update Agent (Microsoft.Update.Session) does not change what
    Settings > Windows Update shows ("Last checked", the list of updates). The documented WinRT API
    Windows.Management.Update.WindowsUpdateManager (Windows 11 24H2 and later) asks the Update
    Orchestrator, which Settings uses, to scan, and reports its last successful scan time. The engine
    records the request, whether that time advanced (the scan completed), and never claims that the
    Settings page itself was seen to refresh. No registry value or timestamp is ever written.
    Replaceable boundary (the tests simulate it): Get-WduOrchestrator, Get-WduOrchestratorScanTime,
    Start-WduOrchestratorScan, Test-WduOrchestratorScanning.
#>
function Get-WduOrchestrator {
    $script:WduOrchestratorError = ''
    try { $null = [Windows.Management.Update.WindowsUpdateManager, Windows.Management.Update, ContentType = WindowsRuntime] }
    catch { $script:WduOrchestratorError = 'missing'; return $null }
    try { return (New-Object Windows.Management.Update.WindowsUpdateManager 'WindowsDeploymentBuilder') }
    catch { $script:WduOrchestratorError = "$($_.Exception.GetType().Name): $($_.Exception.Message)"; return $null }
}

function Get-WduOrchestratorScanTime {
    param($Manager)
    try { $t = $Manager.LastSuccessfulScanTimestamp; if ($null -ne $t) { return ([DateTimeOffset] $t).UtcDateTime } } catch { }
    return $null
}

function Start-WduOrchestratorScan { param($Manager) $Manager.StartScan($false) }

function Test-WduOrchestratorScanning { param($Manager) try { return [bool] $Manager.IsScanning } catch { return $false } }

function Test-WduSettingsRefreshDue {
    param([hashtable] $Config, [hashtable] $State)
    if (-not $Config['settingsRefresh']) { return $false }
    $n = [int] $State['settingsRefreshes']
    if ($n -eq 0) { return $true }
    # A second one only when the first made more updates applicable and they were installed.
    return ($n -lt 2 -and @($State.installed).Count -gt [int] $State['installedAtRefresh'])
}

<#
    Engine 2.5.0: whether the Update Orchestrator's last successful scan already reflects this
    deployment: newer than the last installation by this engine (all runs), not before the
    deployment's first start, and not older than settingsRefreshFreshMinutes. Settings then shows a
    "Last checked" time after everything WDB installed, so no new request is needed.
#>
function Test-WduSettingsCurrent {
    param([hashtable] $Config, [hashtable] $State, $ScanTime)
    if ($ScanTime -isnot [DateTime]) { return $false }
    $fresh = [double] $Config['settingsRefreshFreshMinutes']
    if ($fresh -gt 0 -and ((Get-WduNow) - $ScanTime).TotalMinutes -gt $fresh) { return $false }
    $last = Get-WduLastInstallUtc $State
    if ($last -and $ScanTime -le $last) { return $false }
    $start = $(if ($State['deploymentFirstStartUtc']) { $State.deploymentFirstStartUtc } else { $State['firstStartUtc'] })
    try { if ($start -and $ScanTime -lt (ConvertTo-WduDate $start)) { return $false } } catch { }
    return $true
}

<#
    Engine 2.5.0: asks the Update Orchestrator to scan WITHOUT waiting (at the first empty search of
    the final verification), so the scan runs while the engine's confirmation search runs. Nothing is
    requested when the orchestrator's last scan is already current, when a request made after the
    last installation is still pending, or after 4 requests in this run. Invoke-WduSettingsRefresh
    later checks the result, bounded.
#>
function Request-WduSettingsRefresh {
    param([hashtable] $Config, [hashtable] $State, [string] $When)
    if (-not $Config['settingsRefresh'] -or [int] $State['settingsRequests'] -ge 4) { return }
    $m = Get-WduOrchestrator
    if (-not $m) { return }
    $before = Get-WduOrchestratorScanTime $m
    if (Test-WduSettingsCurrent $Config $State $before) { return }
    $pending = $State['settingsRequest']
    $last = Get-WduLastInstallUtc $State
    if ($pending -is [System.Collections.IDictionary] -and $pending['requestedUtc']) {
        $at = $(try { ConvertTo-WduDate $pending['requestedUtc'] } catch { $null })
        # A request made after the last installation (or in the same instant, after it) is still pending.
        if ($at -and (-not $last -or $at -ge $last)) { return }
    }
    $State.settingsRequests = 1 + [int] $State['settingsRequests']
    try {
        Start-WduOrchestratorScan $m
        $State.settingsRequest = [ordered]@{ requestedUtc = (Get-WduNow).ToString('o'); before = $(if ($before) { $before.ToString('o') } else { $null }); when = $When }
        Write-WduLog "Settings refresh requested without waiting ($When); its result is checked after the confirmation search (at most $($Config.settingsRefreshMinutes) min)."
    } catch {
        $State.settingsRequest = [ordered]@{ requestedUtc = $null; before = $(if ($before) { $before.ToString('o') } else { $null }); when = $When; refused = "$($_.Exception.Message)" }
        Write-WduLog "Settings refresh request refused by Windows ($When): $($_.Exception.Message)" 'WARN'
    }
}

<#
    Engine 2.5.0: the bounded Settings refresh check before the last search. Confirmed when the
    orchestrator's last successful scan time advanced past the time before the request (an earlier
    request without waiting, or one made now); AlreadyCurrent when it was already newer than the last
    installation (no request, no wait); otherwise it polls every settingsRefreshPollSeconds for at
    most settingsRefreshMinutes and reports Unconfirmed (Windows may still finish the check later;
    the engine's own final search is the verification). Refused and NotAvailable are reported as such.
#>
function Invoke-WduSettingsRefresh {
    param([hashtable] $Config, [hashtable] $State)
    $t0 = Get-WduNow
    $State.settingsRefreshes = 1 + [int] $State['settingsRefreshes']
    $State.installedAtRefresh = @($State.installed).Count
    $rec = [ordered]@{
        api = 'Windows.Management.Update.WindowsUpdateManager (Update Orchestrator)'; status = ''; available = $false; requested = $false; completed = $false
        requestedUtc = $null; completedUtc = $null; lastSuccessfulScanBefore = $null; lastSuccessfulScanAfter = $null
        settingsDisplayVerified = $false; attempt = [int] $State.settingsRefreshes; requestedWithoutWaiting = $false; waitedSeconds = 0
        boundSeconds = [Math]::Max(1, [int] ([double] $Config.settingsRefreshMinutes * 60)); message = ''
    }
    Set-WduStatus 'RefreshingSettings' 'Checking that Windows Update (Settings) has checked for updates (bounded).' $State
    # Saved before the wait: a restart or a stop during it never repeats the request (bounded at two).
    if ($script:WduStatePaths) { Save-WduState $State $script:WduStatePaths }
    $pending = $State['settingsRequest']
    $State.settingsRequest = $null
    $m = Get-WduOrchestrator
    if (-not $m) {
        $rec.status = 'NotAvailable'
        $why = $(if ($script:WduOrchestratorError -and $script:WduOrchestratorError -ne 'missing') { "Windows Update's orchestrator API could not be used ($($script:WduOrchestratorError))." } else { 'Not available on this Windows version (Windows.Management.Update needs Windows 11 24H2 or later).' })
        $rec.message = "$why The engine's own final search is the verification; Settings may show an older ""Last checked"" time until Windows checks by itself."
    } else {
        $rec.available = $true
        $now = Get-WduOrchestratorScanTime $m
        $last = Get-WduLastInstallUtc $State
        $usable = ($pending -is [System.Collections.IDictionary] -and $pending['requestedUtc'] -and -not $pending['refused'])
        if ($usable) {
            $at = $(try { ConvertTo-WduDate $pending['requestedUtc'] } catch { $null })
            if (-not $at -or ($last -and $at -lt $last)) { $usable = $false }
        }
        $baseline = $null
        if ($usable) {
            $rec.requested = $true; $rec.requestedWithoutWaiting = $true; $rec.requestedUtc = [string] $pending['requestedUtc']
            if ($pending['before']) { $baseline = ConvertTo-WduDate $pending['before']; $rec.lastSuccessfulScanBefore = $baseline.ToString('o') }
        } elseif (Test-WduSettingsCurrent $Config $State $now) {
            $rec.status = 'AlreadyCurrent'; $rec.completed = $true
            $rec.lastSuccessfulScanBefore = $now.ToString('o'); $rec.lastSuccessfulScanAfter = $now.ToString('o')
            $rec.message = "Windows Update (the Update Orchestrator that Settings uses) last checked for updates at $($now.ToString('o')), after the last installation; no new check was needed. Whether the Settings page shows it is not observed by the engine."
        } else {
            if ($now) { $baseline = $now; $rec.lastSuccessfulScanBefore = $now.ToString('o') }
            try {
                Start-WduOrchestratorScan $m
                $rec.requested = $true
                $rec.requestedUtc = (Get-WduNow).ToString('o')
                $State.settingsRequests = 1 + [int] $State['settingsRequests']
            } catch { $rec.status = 'Refused'; $rec.message = "Windows refused the scan request: $($_.Exception.Message)" }
        }
        if ($pending -is [System.Collections.IDictionary] -and $pending['refused'] -and -not $rec.requested -and -not $rec.status) {
            $rec.status = 'Refused'; $rec.message = "Windows refused the scan request: $($pending['refused'])"
        }
        if ($rec.requested) {
            $poll = [Math]::Max(1, [int] $Config.settingsRefreshPollSeconds)
            $waited = 0
            while ($true) {
                $after = Get-WduOrchestratorScanTime $m
                if ($after -and (-not $baseline -or $after -gt $baseline)) {
                    $rec.status = 'Confirmed'; $rec.completed = $true
                    $rec.completedUtc = (Get-WduNow).ToString('o')
                    $rec.lastSuccessfulScanAfter = $after.ToString('o')
                    $rec.scanningAtCompletion = [bool] (Test-WduOrchestratorScanning $m)
                    break
                }
                if ($waited -ge $rec.boundSeconds) { break }
                Wait-Wdu $poll
                $waited += $poll
            }
            $rec.waitedSeconds = $waited
            if ($rec.completed) {
                $rec.message = "Windows Update (the Update Orchestrator that Settings uses) completed a check for updates; its last successful check time advanced$(if ($rec.requestedWithoutWaiting) { ' (requested earlier, without waiting)' }). Whether the Settings page shows it is not observed by the engine."
            } else {
                $rec.status = 'Unconfirmed'
                $rec.message = "Requested at $($rec.requestedUtc), but Windows did not report a completed check within $($Config.settingsRefreshMinutes) minutes (bounded wait; Windows may still finish it later). The engine's own final search is the verification."
            }
        }
    }
    if ($rec.requested) {
        $busyPolls = 0
        $maxBusy = [Math]::Max(1, [int] $Config.servicingWaitMinutes * 2)
        while ((Test-WduInstallerBusy) -and $busyPolls -lt $maxBusy) { $busyPolls++; Set-WduStatus 'WaitingForInstaller' 'Windows Update is installing on its own after the check; waiting before searching again.' $State; Wait-Wdu 30 }
        if ($busyPolls) { $rec.waitedForWindowsInstallerSeconds = $busyPolls * 30 }
    }
    $State.settingsRefresh = $rec
    Add-WduTime $State 'settingsRefresh' (Get-WduSecondsSince $t0)
    Write-WduLog ("Settings refresh {0}: available {1}, requested {2}, completed {3} ({4}; waited {5} s). {6}" -f $rec.attempt, $rec.available, $rec.requested, $rec.completed, $rec.status, $rec.waitedSeconds, $rec.message) $(if ($rec.completed -or -not $rec.available) { 'INFO' } else { 'WARN' })
    Add-WdbActivity $Config.dataRoot 'windowsUpdate' $(switch ($rec.status) { 'Confirmed' { 'Windows Update check for Settings completed; searching once more.' } 'AlreadyCurrent' { 'Windows Update (Settings) had already checked after the last installation; searching once more.' } 'NotAvailable' { 'Settings refresh not available on this Windows version; final search follows.' } default { "Windows Update check for Settings not confirmed within $($Config.settingsRefreshMinutes) min; searching once more (the search is the verification)." } }) 'info'
}

<#
    Engine 2.1.0: the truthful final state of the computer's updates (never "up to date" just because
    an installation command finished), and the counts behind it.
#>
function Get-WduUpdateState {
    param([string] $Status, [System.Collections.IDictionary] $Result)
    $v = $(if ($Result.Contains('verification')) { $Result['verification'] } else { $null })
    $failed = @(@($Result['failed']) | Where-Object { $_ -is [System.Collections.IDictionary] })
    $skipped = @(@($Result['skipped']) | Where-Object { $_ -is [System.Collections.IDictionary] })
    $person = @(@($Result['requiresInteraction']) | Where-Object { $_ })
    $cat = { param($f) [string] $f['category'] }
    $previews = @($skipped | Where-Object { [string] $_['reason'] -like 'preview update (policy*' }).Count
    $notSelected = @($skipped | Where-Object { [string] $_['reason'] -like 'not selected for this retry*' }).Count
    $summary = [ordered]@{
        installed        = @($Result['installed'] | Where-Object { $_ }).Count
        superseded       = $(if ($v) { @(@($v['noLongerOffered']) | Where-Object { $_ }).Count } else { 0 })
        notApplicable    = @($failed | Where-Object { (& $cat $_) -eq 'NotApplicable' }).Count
        excluded         = $skipped.Count - $notSelected
        previewsExcluded = $previews
        notSelected      = $notSelected
        downloadFailed   = @($failed | Where-Object { (& $cat $_) -in 'DownloadFailure', 'TransientNetwork' }).Count
        installFailed    = @($failed | Where-Object { (& $cat $_) -notin 'NotApplicable', 'DownloadFailure', 'TransientNetwork' }).Count
        awaitingRestart  = $(if ($v) { [bool] $v['rebootPending'] } else { $false })
        remaining        = $failed.Count + $person.Count
        notAttempted     = @($Result['notAttempted'] | Where-Object { $_ }).Count
    }
    $state = $(
        if ($Status -in 'Failed', 'Offline' -or $summary.notAttempted) { 'InstallationIncomplete' }
        elseif (-not $v) { 'VerificationUnavailable' }
        elseif ($summary.awaitingRestart) { 'RestartRequired' }
        elseif ($failed.Count) { 'CompletedWithFailures' }
        elseif ($person.Count -or $notSelected) { 'UpdatesRemaining' }
        elseif ($previews) { 'PreviewUpdatesExcluded' }
        elseif ($skipped.Count - $notSelected) { 'UpToDateUnderPolicy' }
        else { 'UpToDate' })
    $text = switch ($state) {
        'UpToDate' { 'Up to date: the final search found nothing applicable left.' }
        'UpToDateUnderPolicy' { "Up to date under the selected policy: $($skipped.Count) offered update(s) are excluded by policy (see skipped)." }
        'PreviewUpdatesExcluded' { "Up to date; $previews preview update(s) are offered but intentionally excluded (Install preview updates is off)." }
        'RestartRequired' { 'A restart is still required to finish installing updates.' }
        'UpdatesRemaining' { $(if ($person.Count) { "$($person.Count) selected update(s) remain: Windows reported that they need a signed-in person." } else { "$notSelected update(s) of another kind remain offered: this retry did not select them (run the other retry mode or RetryAll)." }) }
        'CompletedWithFailures' { "$($failed.Count) selected update(s) could not be installed." }
        'InstallationIncomplete' { 'Installation did not finish (stopped by a limit, an engine error or no network); updates may remain.' }
        default { 'The final verification search did not run, so the update state is not verified.' }
    }
    [ordered]@{ state = $state; text = $text; summary = $summary }
}

<# Ends the stage after a deterministic engine exception (never loops, never resets components). #>
function Stop-WduForEngineException {
    param([hashtable] $Config, [hashtable] $Paths, [hashtable] $State, [hashtable] $Plan)
    $last = @($State.engineExceptions)[-1]
    $n = @($State.engineExceptions | Where-Object { $_ -and [string] $_['signature'] -eq [string] $last['signature'] }).Count
    $installedIds = @($State.installed | Where-Object { $_ -is [hashtable] } | ForEach-Object { [string] $_['id'] })
    $Plan.NotAttempted = @(@($Plan.Install) + @($Plan.Later) | Where-Object { $_ -and $installedIds -notcontains $_.Id } | ForEach-Object { Get-WduLabel $_ })
    $Plan.Category = 'EngineException'
    $Plan.TechnicianAction = "The update engine stopped because the same exception happened $n times ($(Format-WduException $last)). It is an error in the engine's own call, so the updates were not reported as failed installations and Windows Update components were not reset. Install the remaining updates from Settings > Windows Update, or run Retry Windows Update with a corrected engine; send $($Paths.Result) and $($Paths.Log) with the report."
    return Complete-Wdu $Config $Paths $State 'Failed' "Stopped after the same engine exception $n times: $(Format-WduException $last). $(@($Plan.NotAttempted).Count) update(s) not attempted." $Plan
}

function Invoke-WduRun {
    param([hashtable] $Config, [hashtable] $Paths)
    $State = Read-WduState $Paths
    if ($State.final) {
        Write-WduLog "Already finished with status $($State.final); nothing to do."
        Unregister-WduTask $Config
        return 'AlreadyFinished'
    }
    $script:WduRunStart = Get-WduNow
    $script:WduActiveRun = $false
    $script:WduSearch = $null
    $until = ([string] $Config.lifecycle -eq 'untilFinalization')
    $boot = Get-WdbBootTime

    # Engine 2.4.0: a restart requested from the deployment orchestrator (restartOwner). In the same
    # boot the engine only waits; in a new boot the restart happened and the run searches again.
    $script:WduLockWaitSeconds = 0
    if ($State['pendingRestart'] -is [System.Collections.IDictionary]) {
        if (Test-WduSameBoot ([string] $State.pendingRestart['bootTimeUtc']) $boot) {
            # Integration review: the wait is bounded. A finalize signal is recorded at once (and
            # shortens the wait); the orchestrator declining restarts, or the wait running out, ends it:
            # the final verification runs as far as it can without the restart, and the result says
            # RestartRequired. The engine never restarts the computer itself here.
            if ($until -and -not (Test-WduFinalizing $State)) {
                $sig = Get-WduFinalizeSignal $Paths
                if ($null -ne $sig) { Start-WduFinalization $Config $State $sig }
            }
            $requested = $(try { ConvertTo-WduDate $State.pendingRestart['requestedUtc'] } catch { $null })
            $waited = $(if ($requested) { ((Get-WduNow) - $requested).TotalMinutes } else { 0 })
            $limit = $(if (Test-WduFinalizing $State) { [double] $Config.restartRequestFinalizeWaitMinutes } else { [double] $Config.restartRequestWaitMinutes })
            $declined = Get-WduRestartDeclined $Paths $boot
            if ($declined -or $waited -ge $limit) {
                $why = $(if ($declined) { "the deployment declined further restarts$(if ($declined['reason']) { " ($($declined['reason']))" })" }
                         else { "the restart requested at $($State.pendingRestart['requestedUtc']) ($($State.pendingRestart['reason'])) did not happen within $([int] $limit) min$(if (Test-WduFinalizing $State) { ' while the deployment finalizes' })" })
                return Complete-WduWithoutRestart $Config $Paths $State $why
            }
            $State.lastHeartbeatUtc = (Get-WduNow).ToString('o')
            Save-WduState $State $Paths
            Set-WduStatus 'WaitingForRestart' "Waiting for the deployment to restart the computer ($($State.pendingRestart['reason'])); Windows Update continues after the restart." $State
            return 'WaitingForRestart'
        }
        $State.reboots = [int] $State.reboots + 1
        Write-WduLog "The requested restart happened ($($State.pendingRestart['reason'])); continuing (restart $([int] $State['priorReboots'] + [int] $State.reboots))."
        $State.pendingRestart = $null
        $State.nextSearchReason = 'afterRestart'
        try {
            $old = Read-WduJson $Paths.RestartRequest
            if ($old -and -not (Test-WduSameBoot ([string] $old['bootTimeUtc']) $boot)) { Remove-Item -LiteralPath $Paths.RestartRequest -Force -ErrorAction SilentlyContinue }
        } catch { }
        Save-WduState $State $Paths
    }

    # Engine 2.4.0 untilFinalization: a run before the next search is due only checks the finalize
    # signal (and the devices) and writes a heartbeat; it never searches Windows Update.
    $reason = [string] $State['nextSearchReason']
    if ($until -and $State.firstStartUtc) {
        $decision = Get-WduRunDecision $Config $Paths $State $boot
        if (-not $decision.Run) {
            $State.lastHeartbeatUtc = (Get-WduNow).ToString('o')
            Save-WduState $State $Paths
            Set-WduStatus 'Monitoring' $(if (Test-WduFinalizing $State) { "Final search: the last search failed; it is tried again at $($State.nextSearchUtc)." } else { "Monitoring: no additional applicable updates were found during the last search; next search at $($State.nextSearchUtc) (earlier after a restart or a device change)." }) $State
            return 'Monitoring'
        }
        $reason = [string] $decision.Reason
        Save-WduState $State $Paths
    }
    $script:WduActiveRun = $true
    # Engine 2.5.0: a restart this engine asked for is over (timings.restarts); idle monitoring ends.
    Complete-WduRestartTiming $State $boot
    if ($State['idleSinceUtc']) {
        try { Add-WduTime $State 'monitoringIdle' (Get-WduSecondsSince (ConvertTo-WduDate $State.idleSinceUtc)) } catch { }
        $State.idleSinceUtc = $null
    }

    $first = -not $State.firstStartUtc
    $continued = $false
    if ($first) {
        $State.firstStartUtc = (Get-WduNow).ToString('o')
        # Engine 2.5.0: an earlier run of the same deployment (a relaunched stage) is continued.
        try { $continued = Import-WduPreviousRun $Config $Paths $State } catch { Write-WduLog "The earlier run's record could not be carried over: $($_.Exception.Message)" 'WARN' }
    }
    $State.starts = [int] $State.starts + 1
    Save-WduState $State $Paths
    Write-WduLog "==== Engine $($script:EngineVersion) start $([int] $State['priorStarts'] + [int] $State.starts) (reboots so far: $([int] $State['priorReboots'] + [int] $State.reboots))$(if ((Get-WduRunNumber $State) -gt 1) { ", run $(Get-WduRunNumber $State) of this deployment" })$(if ($until) { ', lifecycle untilFinalization' }) ===="
    Set-WduStatus 'Starting' "Start $($State.starts)" $State
    if ($first) {
        Write-WduEvent 1000 'Windows Update automation started.'
        Write-WduLog ("Policy: drivers={0}, feature updates={1}, optional={2}, Microsoft Update={3}, lifecycle={7} (searches every {8} h while monitoring); limits: {4} reboots, {5} attempts/update, {6} h." -f $Config.drivers, $Config.featureUpdates, $Config.optionalUpdates, $Config.microsoftUpdate, $Config.maxReboots, $Config.maxAttemptsPerUpdate, $Config.maxRuntimeHours, $Config.lifecycle, $Config.recheckIntervalHours)
        # Lets the first sign-in settle. Not readiness: readiness is checked below. Engine 2.5.0: not
        # when an earlier run of this deployment is continued (the session settled long ago).
        if (-not $continued) {
            Wait-Wdu ([int] $Config.initialDelaySeconds)
            Add-WduTime $State 'initialDelay' ([double] $Config.initialDelaySeconds)
        }
    }

    if (Test-WduDeadline $Config $State) {
        if ($State.everOnline) { return Complete-Wdu $Config $Paths $State 'Failed' "Runtime limit ($($Config.maxRuntimeHours) h) reached." }
        return Complete-Wdu $Config $Paths $State 'Offline' "No network connection before the runtime limit ($($Config.maxRuntimeHours) h)."
    }

    # Network
    Set-WduStatus 'WaitingForNetwork' '' $State
    $deadline = (Get-WduNow).AddMinutes([double] $Config.networkWaitMinutes)
    $online = $false
    $t0 = Get-WduNow
    while ($true) {
        if (Test-WduNetwork) { $online = $true; break }
        if ((Get-WduNow) -ge $deadline) { break }
        Wait-Wdu 15
    }
    Add-WduTime $State 'networkWait' (Get-WduSecondsSince $t0)
    if (-not $online) {
        $State.offlineStarts = [int] $State.offlineStarts + 1
        Save-WduState $State $Paths
        Write-WduLog "No network after $($Config.networkWaitMinutes) min. The task retries at the next start or within the hour." 'WARN'
        # Engine 2.4.0: applications never wait for a stage that cannot search.
        if (-not $State['readyMarker']) { Write-WduReadyMarker $Config $Paths $State "offline: no network within $($Config.networkWaitMinutes) minutes; Windows Update retries later and applications need not wait" -Degraded; Save-WduState $State $Paths }
        Set-WduStatus 'WaitingForNetwork' 'No network; will retry' $State
        if ($until -and $State.everOnline) {
            # Offline after readiness: not active installation time; bounded by maxMonitoringHours.
            $script:WduActiveRun = $false
            if (((Get-WduNow) - (ConvertTo-WduDate $State.firstStartUtc)).TotalHours -ge [double] $Config.maxMonitoringHours) {
                return Complete-Wdu $Config $Paths $State 'Failed' "No network for the final search before the monitoring limit ($($Config.maxMonitoringHours) h)."
            }
        }
        if (Test-WduDeadline $Config $State) {
            if ($State.everOnline) { return Complete-Wdu $Config $Paths $State 'Failed' "Runtime limit ($($Config.maxRuntimeHours) h) reached while offline." }
            return Complete-Wdu $Config $Paths $State 'Offline' "No network connection before the runtime limit ($($Config.maxRuntimeHours) h)."
        }
        return 'WaitingForNetwork'
    }
    if (-not $State.everOnline) { $State.everOnline = $true; Save-WduState $State $Paths }
    Write-WduLog 'Network available.'

    # Engine 2.0.0: readiness (services, pending restart); the first successful search completes it.
    $ready = Invoke-WduReadiness $Config $Paths $State
    if ($ready -ne 'Ready') { return $ready }

    # Another update operation (for example Windows' own automatic updates) may be installing.
    for ($i = 0; $i -lt 60 -and (Test-WduInstallerBusy); $i++) {
        if ($i -eq 0) { Write-WduLog 'Windows Update installer is busy; waiting (max 30 min).' }
        Set-WduStatus 'WaitingForInstaller' 'Windows is already installing updates (for example its own automatic updates); waiting for it to finish.' $State
        Wait-Wdu 30
        Add-WduTime $State 'waitingForServicing' 30
        if ($State.readiness) { $State.readiness.installerBusySeconds = [int] $State.readiness['installerBusySeconds'] + 30 }
    }

    $emptyScans = 0
    $scanFailures = 0
    # Engine 2.4.0: why the next search runs (search records, contract section 2.4). Engine 2.5.0: the
    # first search of a continued run is its initial search.
    $runNo = Get-WduRunNumber $State
    if (-not $reason) { $reason = $(if (@(@($State.searches) | Where-Object { $_ -is [System.Collections.IDictionary] -and (Get-WduRecordRun $_) -eq $runNo }).Count -eq 0) { 'initial' } elseif ($State.lastSearchBoot -and -not (Test-WduSameBoot ([string] $State.lastSearchBoot) $boot)) { 'afterRestart' } else { 'scheduled' }) }
    $State.nextSearchReason = ''
    for ($pass = 1; $pass -le 50; $pass++) {
        if (Test-WduDeadline $Config $State) { return Complete-Wdu $Config $Paths $State 'Failed' "Runtime limit ($($Config.maxRuntimeHours) h) reached." }
        # Engine 2.4.0: the finalize signal is honoured as soon as it appears.
        if ($until -and -not (Test-WduFinalizing $State)) {
            $sig = Get-WduFinalizeSignal $Paths
            if ($null -ne $sig) { Start-WduFinalization $Config $State $sig; $reason = 'final'; Save-WduState $State $Paths }
        }
        $script:WduFinalizing = Test-WduFinalizing $State

        $initialising = [bool] ($State.readiness -and -not $State.readiness['searchSucceeded'])
        Set-WduStatus 'Scanning' $(if ($initialising) { "Readiness: first search for updates (attempt $([int] $State.readiness['searchAttempts'] + 1))" } else { "Search $pass ($reason)" }) $State
        Write-WduLog "Scan pass $pass ($reason)."
        $script:LastWduException = $null
        if ($initialising) { $State.readiness.searchAttempts = [int] $State.readiness['searchAttempts'] + 1 }
        $rec = Start-WduSearchRecord $State $Config $(if ($initialising -and [int] $State.readiness['searchAttempts'] -gt 1) { 'readiness' } else { $reason })
        try {
            $updates = Invoke-WduOperation 'search: IUpdateSearcher.Search' { Get-WduAvailableUpdates $Config }
            foreach ($x in @($updates)) { if ($x -is [hashtable] -and -not $x.ContainsKey('Class')) { Set-WduUpdateClass $x } }
            # Engine 2.4.0: the present device each driver update is for (resolveMissing, pass M).
            if ($Config.drivers -ne 'exclude' -and @($updates | Where-Object { $_ -is [hashtable] -and $_['IsDriver'] }).Count) { Add-WduDriverMatches @($updates) (Get-WduPnpDevices) }
            $scanFailures = 0
        } catch {
            $info = $script:LastWduException
            if (-not $info) { $info = ConvertFrom-WduError $_ 'search' }
            $cat = Get-WduCategory ([string] $info['hresult']) 'search' 'engine' $info
            Complete-WduSearchRecord $State $rec @() $null "[$cat] $(Format-WduException $info)"
            $scanFailures++
            $limit = $(if ($initialising) { [int] $Config.readinessSearchAttempts } else { 3 })
            $delay = $(if ($initialising) { [int] $Config.readinessSearchDelaySeconds } else { 60 })
            Write-WduLog "Scan failed ($scanFailures/$limit) [$cat]: $(Format-WduException $info)" 'ERROR'
            if ($initialising) { $State.readiness.lastSearchError = "[$cat] $(Format-WduException $info)" }
            if ($cat -eq 'EngineException') {
                $stop = Register-WduEngineException $State $info @() $Config
                Save-WduState $State $Paths
                if ($stop) { return Stop-WduForEngineException $Config $Paths $State @{ Install = @(); Later = @() } }
            }
            Save-WduState $State $Paths
            if ($scanFailures -lt $limit) { Wait-Wdu $delay; Add-WduTime $State 'retryWait' $delay; continue }
            if ($cat -ne 'EngineException' -and $Config.resetComponentsOnce -and -not $State.componentReset -and (Test-WduResetWarranted @([string] $info['hresult']) @($cat))) {
                Write-WduLog "Resetting Windows Update components once: repeated search failures point at the update data store ($($info['hresult']))." 'WARN'
                Set-WduStatus 'ResettingComponents' 'Search failures (update data store)' $State
                Reset-WduComponents
                $State.componentReset = $true
                Save-WduState $State $Paths
                $scanFailures = 0
                continue
            }
            # Engine 2.4.0: after readiness, a search that keeps failing ends this run with a bounded
            # backoff, not the stage (it never uses up an update's attempts).
            if ($until -and -not $initialising -and $cat -ne 'EngineException') {
                $State.searchFailureRuns = [int] $State['searchFailureRuns'] + 1
                $fin = Test-WduFinalizing $State
                if ($fin -and [int] $State.searchFailureRuns -ge [int] $Config.maxSearchFailureRuns) {
                    return Complete-Wdu $Config $Paths $State 'Failed' "The final Windows Update search kept failing in $($State.searchFailureRuns) runs [$cat]: $(Format-WduException $info)" @{ Category = $cat; TechnicianAction = 'Check the network, the date and time and the Windows Update services, then run Retry Windows Update (-Mode Status first).' }
                }
                $mins = [Math]::Min([double] $Config.recheckIntervalHours * 60, [double] $Config.searchBackoffMinutes * [Math]::Pow(2, [int] $State.searchFailureRuns - 1))
                $State.nextSearchUtc = (Get-WduNow).AddMinutes($mins).ToString('o')
                if (-not $fin) {
                    if (-not $State.monitoring) { $State.monitoringSinceUtc = (Get-WduNow).ToString('o') }
                    $State.monitoring = $true
                }
                $State.nextSearchReason = ''
                Save-WduState $State $Paths
                $msg = "Windows Update search failed $scanFailures times [$cat]; searching again at $($State.nextSearchUtc) (backoff $([int] $mins) min). Search failures never use up an update's attempts."
                Write-WduLog $msg 'WARN'
                Add-WdbActivity $Config.dataRoot 'windowsUpdate' $msg 'warning'
                Set-WduStatus 'Monitoring' $msg $State
                return 'Monitoring'
            }
            $reason = $(if ($initialising) { "Windows Update did not become ready: $limit searches failed [$cat]: $(Format-WduException $info)" } else { "Windows Update search keeps failing [$cat]: $(Format-WduException $info)" })
            return Complete-Wdu $Config $Paths $State 'Failed' $reason @{ Category = $(if ($initialising -and $cat -ne 'EngineException') { 'NotReady' } else { $cat }); TechnicianAction = 'Check the network, the date and time and the Windows Update services, then run Retry Windows Update (-Mode Status first).' }
        }

        # Every update ever offered (pass D reports those that disappear).
        foreach ($u in @($updates)) {
            if (-not $State.offered.ContainsKey($u.Id)) {
                $State.offered[$u.Id] = [ordered]@{ title = $u.Title; kbs = @($u.Kbs); kind = (Get-WduKind $u); pass = (Get-WduPass $u); firstSeenUtc = (Get-WduNow).ToString('o') }
            }
        }
        if ($initialising) {
            $r = $State.readiness
            $r.searchSucceeded = $true; $r.status = 'Ready'; $r.readyUtc = (Get-WduNow).ToString('o')
            $pre = @($updates | Where-Object { (Get-WduPass $_) -eq 'A' -and -not (Get-WduSkipReason $_ $Config $State) })
            $r.prerequisites = @($pre | ForEach-Object { [ordered]@{ title = $_.Title; kbs = @($_.Kbs); reason = (Get-WduPrerequisiteReason $_) } })
            $r.bootstrapNeeded = [bool] $pre.Count
            Write-WduLog ("Readiness: Windows Update answered after {0} search(es); {1} prerequisite update(s) to install first." -f $r.searchAttempts, $pre.Count)
            Add-WdbActivity $Config.dataRoot 'windowsUpdate' ("Windows Update is ready ({0} update(s) offered; {1} servicing prerequisite(s) installed first)." -f @($updates).Count, $pre.Count) 'info'
        }
        Save-WduState $State $Paths

        $plan = Get-WduPlan $updates $Config $State
        Complete-WduSearchRecord $State $rec $updates $plan
        # Engine 2.4.0: what the driver policy decided for every offered driver, with its device.
        foreach ($u in @($updates | Where-Object { $_ -is [hashtable] -and $_['IsDriver'] })) {
            $why = Get-WduSkipReason $u $Config $State
            $m = Get-WduMatchRecord $u
            $State.driverDecisions[[string] $u.Id] = [ordered]@{ title = $u.Title; hardwareID = $(if ($u['Driver'] -is [System.Collections.IDictionary]) { [string] $u['Driver']['hardwareID'] } else { '' }); optional = [bool] $u.IsOptional
                device = $(if ($m) { $m.device } else { '' }); need = $(if ($m) { $m.need } else { '' }); why = $(if ($m) { $m.why } else { '' }); decision = $(if ($why) { $why } else { 'install' }); atUtc = (Get-WduNow).ToString('o') }
        }
        Save-WduState $State $Paths
        Write-WduLog ("Found {0} update(s): {1} to install now ({2}), {3} in later passes, {4} skipped by policy, {5} given up, {6} need a person, {7} waiting to retry." -f @($updates).Count, @($plan.Install).Count, $(if ($plan.Pass) { Get-WduPassName $plan.Pass } else { 'none' }), @($plan.Later).Count, @($plan.Skipped).Count, @($plan.GaveUp).Count, @($plan.Interaction).Count, @($plan.Deferred).Count)
        foreach ($s in @($plan.Skipped | Where-Object { [string] $_['reason'] -like 'excluded: policy resolveMissing*' })) { Write-WduLog ("  driver   {0}: {1}{2}" -f $s.title, $s.reason, $(if ($s['match'] -and $s['match']['device']) { " [$($s['match']['device'])]" } else { '' })) }
        # Engine 2.4.0: the ready marker, once pass A (servicing prerequisites) and pass M (missing
        # drivers) have nothing left to install; written in both lifecycles.
        if (-not $State['readyMarker'] -and -not (Test-WduEarlyWorkLeft $plan)) {
            Write-WduReadyMarker $Config $Paths $State 'prerequisites and missing drivers handled'
            Save-WduState $State $Paths
        }

        if (@($plan.Install).Count -eq 0) {
            if (@($plan.Deferred).Count -gt 0) {
                # A failed download or installation is retried after its delay; nothing else is waiting.
                $next = @($plan.Deferred | Sort-Object { $_.Due })[0]
                $wait = [int] [Math]::Max(1, [Math]::Ceiling(($next.Due - (Get-WduNow)).TotalSeconds))
                Set-WduStatus 'WaitingForRetry' "Retrying $(Get-WduLabel $next.Update) in $wait s." $State
                Write-WduLog "Waiting $wait s before retrying $(Get-WduLabel $next.Update)."
                Wait-Wdu $wait
                Add-WduTime $State 'retryWait' $wait
                $emptyScans = 0
                continue
            }
            if (@($plan.AfterRestart).Count -gt 0) { return Request-WduReboot $Config $Paths $State "$(@($plan.AfterRestart).Count) update(s) failed while a restart was pending and are retried after it" $plan }
            if (Test-WduRebootPending) { return Request-WduReboot $Config $Paths $State 'a restart is pending to finish installed updates' $plan }
            # Engine 2.4.0: untilFinalization keeps the stage open (Monitoring) until the final search.
            if ($until -and -not (Test-WduFinalizing $State)) { return Enter-WduMonitoring $Config $Paths $State $plan }
            $emptyScans++
            # Engine 2.5.0: the Update Orchestrator scan (Settings) is requested now, without waiting, so
            # it runs during the confirmation search; Invoke-WduSettingsRefresh checks it, bounded.
            if ($emptyScans -eq 1 -and (Test-WduSettingsRefreshDue $Config $State)) { Request-WduSettingsRefresh $Config $State 'nothing left to install; before the confirmation search' }
            if ($emptyScans -le [int] $Config.confirmationScans) {
                Write-WduLog "Nothing to install; confirmation scan $emptyScans/$($Config.confirmationScans) after $($Config.confirmationDelaySeconds) s."
                Set-WduStatus 'Confirming' "$(Get-WduPassName 'D'): confirmation search $emptyScans" $State
                Wait-Wdu ([int] $Config.confirmationDelaySeconds)
                Add-WduTime $State 'confirmationWait' ([double] $Config.confirmationDelaySeconds)
                continue
            }
            # Engine 2.1.0: once nothing selected remains, ask the Update Orchestrator (what Settings >
            # Windows Update shows) to check for updates, then search again: whatever that check makes
            # applicable is installed before the final verification. At most twice per run. Engine
            # 2.5.0: a bounded check of the request made without waiting (or AlreadyCurrent).
            if (Test-WduSettingsRefreshDue $Config $State) {
                $script:WduStatePaths = $Paths
                Invoke-WduSettingsRefresh $Config $State
                Save-WduState $State $Paths
                $emptyScans = 0
                $reason = 'final'
                continue
            }
            # Pass D: final verification.
            Set-WduStatus 'Verifying' "$(Get-WduPassName 'D'): checking installed updates and devices." $State
            $State.pass = 'D'
            $t0 = Get-WduNow
            $plan.Verification = Get-WduVerification $State $updates $Config
            Add-WduTime $State 'verification' (Get-WduSecondsSince $t0)
            $State.passes = @(@($State.passes) + @([ordered]@{ pass = 'D'; name = (Get-WduPassName 'D'); startedUtc = (Get-WduNow).ToString('o'); updates = @(); run = (Get-WduRunNumber $State) }))
            $v = $plan.Verification
            Write-WduLog ("Verification: {0} still offered, {1} installed update(s) offered again, {2} no longer offered, {3} device(s) with problems, restart pending: {4}." -f $v.remainingOffered, @($v.installedStillOffered).Count, @($v.noLongerOffered).Count, @($v.devicesWithProblems).Count, $v.rebootPending)
            if (@($plan.GaveUp).Count -gt 0) {
                return Complete-Wdu $Config $Paths $State 'CompletedWithFailures' "$(@($plan.GaveUp).Count) update(s) could not be installed and were given up.$(if (@($plan.Interaction).Count) { " $(@($plan.Interaction).Count) update(s) need a person to install them." })" $plan
            }
            if (@($plan.Interaction).Count -gt 0) {
                return Complete-Wdu $Config $Paths $State 'CompletedWithFollowUp' "$(@($plan.Interaction).Count) update(s) need a person to install them (Windows reported that they need a signed-in user); everything else is installed." $plan
            }
            return Complete-Wdu $Config $Paths $State 'Succeeded' 'No applicable updates remain.' $plan
        }
        $emptyScans = 0

        if ($State.pass -ne $plan.Pass) {
            $State.pass = $plan.Pass
            $State.passes = @(@($State.passes) + @([ordered]@{ pass = $plan.Pass; name = (Get-WduPassName $plan.Pass); startedUtc = (Get-WduNow).ToString('o'); updates = @($plan.Install | ForEach-Object { Get-WduLabel $_ }); run = (Get-WduRunNumber $State); downloadSeconds = 0; installSeconds = 0; lockWaitSeconds = 0; servicingWaitSeconds = 0 }))
            Write-WduLog "Starting $(Get-WduPassName $plan.Pass) with $(@($plan.Install).Count) update(s)."
            Add-WdbActivity $Config.dataRoot 'windowsUpdate' "$(Get-WduPassName $plan.Pass): $(@($plan.Install).Count) update(s)." 'info'
        }
        $script:Activity.pass = Get-WduPassName $plan.Pass

        # Engine 2.4.0: searches and downloads never hold the install lock; each installation batch
        # takes it on its own (below), so the application engine can install in between.
        $rebootRequired = $false
        $stopForEngine = $false
        $lockMissed = $false
        $roundFailed = 0
        $installedBefore = @($State.installed).Count
        $max = [int] $Config.maxAttemptsPerUpdate
        $ready = @()
        $i = 0
        foreach ($u in $plan.Install) {
            $i++
            # Count the attempt before acting, so a crash or hang mid-download or mid-install still counts.
            $a = $State.attempts[$u.Id]
            if (-not $a) { $a = @{ count = 0; title = $u.Title; kbs = @($u.Kbs); kind = (Get-WduKind $u); lastResult = ''; lastHResult = '' }; $State.attempts[$u.Id] = $a }
            $a.count = [int] $a.count + 1
            $a.nextAttemptUtc = $null
            $a.pass = $plan.Pass
            $label = Get-WduLabel $u
            Write-WduLog ("  queued   {0} [{1}, pass {2}] (attempt {3}/{4})" -f $label, (Get-WduKind $u), $plan.Pass, $a.count, $max)
            Save-WduState $State $Paths
            $script:Activity.current = $label; $script:Activity.attempt = [int] $a.count; $script:Activity.maxAttempts = $max; $script:Activity.queued = @($plan.Install).Count
            $size = $(if ($u.ContainsKey('SizeBytes') -and [int64] $u.SizeBytes -gt 0) { " ($([Math]::Round([double] $u.SizeBytes / 1MB, 1)) MB)" } else { '' })
            Set-WduStatus 'Downloading' "$(Get-WduPassName $plan.Pass): downloading $label$size, update $i of $(@($plan.Install).Count), attempt $($a.count) of $max. Progress unavailable." $State
            # One update per call: a failed download never holds back the others.
            $t0 = Get-WduNow
            $r = (Invoke-WduDownload @($u))[$u.Id]
            Add-WduTime $State 'downloading' (Get-WduSecondsSince $t0) 'downloadSeconds'
            if ($r -and $r.Result -in 'Succeeded', 'SucceededWithErrors') { $ready += $u; continue }
            if ($r -and $r['Source'] -eq 'engine' -and (Get-WduCategory (Format-WduHResult $r.HResult) 'download' 'engine' $r['ExceptionInfo']) -eq 'EngineException') {
                # An exception in the engine's own call: not this update's failure; its attempt is not used up.
                $a.count = [Math]::Max(0, [int] $a.count - 1)
                $a.lastErrorSource = 'engine'; $a.lastCategory = 'EngineException'; $a.lastException = [string] $r['Exception']
                $a.nextAttemptUtc = (Get-WduNow).AddSeconds([int] $Config.retryDelaySeconds).ToString('o')
                if (Register-WduEngineException $State $r['ExceptionInfo'] @($u) $Config) { $stopForEngine = $true; break }
                continue
            }
            Register-WduFailure $u $a $Config 'download' $(if ($r) { "Download$($r.Result)" } else { 'DownloadMissing' }) $(if ($r) { $r.HResult } else { $null }) $r
            $roundFailed++
        }
        Save-WduState $State $Paths

        # Ordinary updates are installed together; one that can ask for input, and (pass C) every
        # driver, is installed on its own so its result belongs to one update and one device.
        $queue = New-Object System.Collections.ArrayList
        if (-not $stopForEngine) {
            $normal = @($ready | Where-Object { -not $_.NeedsUserInput -and -not $_.IsDriver })
            if ($normal.Count) { [void] $queue.Add(@($normal)) }
            foreach ($u in @($ready | Where-Object { $_.NeedsUserInput -or $_.IsDriver })) { [void] $queue.Add(@($u)) }
        }
        $isolated = $false
        $recount = @{}   # isolated updates whose attempt is counted again only when actually tried
        $tried = @{}     # engine 2.3.0: updates an installation call was made for
        $servicing = 'Idle'
        for ($q = 0; $q -lt $queue.Count -and -not $stopForEngine; $q++) {
            $batch = @($queue[$q])
            # Engine 2.3.0: never start an installation Windows would refuse (0x80240016).
            $t0 = Get-WduNow
            $servicing = Wait-WduServicingIdle $Config $State "installing $(@($batch).Count) update(s)"
            Add-WduTime $State 'waitingForServicing' (Get-WduSecondsSince $t0) 'servicingWaitSeconds'
            $lock = $null
            if ($servicing -eq 'Idle') {
                # Coordination: no update installation while an application is being installed.
                Set-WduStatus 'WaitingForLock' "Waiting for the install lock before installing $(@($batch).Count) update(s)." $State
                $t0 = Get-WduNow
                $lock = Enter-WduInstallLockFair $Config ([int] $Config.lockWaitMinutes * 60)
                Add-WduTime $State 'waitingForLock' (Get-WduSecondsSince $t0) 'lockWaitSeconds'
                if (-not $lock) { $lockMissed = $true }
            }
            if (-not $lock) {
                # Not tried in this round: the attempts counted for them go back.
                Restore-WduUntriedAttempts $State $queue $q $tried $recount
                Save-WduState $State $Paths
                break
            }
            try {
                foreach ($u in $batch) {
                    if ($recount.ContainsKey($u.Id)) { $recount.Remove($u.Id); $State.attempts[$u.Id].count = [int] $State.attempts[$u.Id].count + 1; $State.attempts[$u.Id].nextAttemptUtc = $null }
                    $tried[$u.Id] = $true
                }
                $labels = @($batch | ForEach-Object { Get-WduLabel $_ })
                $script:Activity.current = ($labels -join '; ')
                Set-WduStatus 'Installing' "$(Get-WduPassName $plan.Pass): installing $(@($batch).Count) update(s): $($labels -join '; ')" $State
                $t0 = Get-WduNow
                $in = Invoke-WduInstall $batch
                Add-WduTime $State 'installing' (Get-WduSecondsSince $t0) 'installSeconds'
                if ($in.RebootRequired) { $rebootRequired = $true }
                if ($in.ContainsKey('CallFailed') -and $in.CallFailed) {
                    $first0 = $in.Results[$batch[0].Id]
                    $info = $first0['ExceptionInfo']
                    $cat = Get-WduCategory (Format-WduHResult $first0.HResult) 'install' 'engine' $info
                    if ($cat -eq 'EngineException') {
                        foreach ($u in $batch) {
                            $a = $State.attempts[$u.Id]
                            $a.count = [Math]::Max(0, [int] $a.count - 1)
                            $a.lastErrorSource = 'engine'; $a.lastCategory = 'EngineException'; $a.lastException = [string] $first0['Exception']
                            $a.nextAttemptUtc = (Get-WduNow).AddSeconds([int] $Config.retryDelaySeconds).ToString('o')
                        }
                        if (Register-WduEngineException $State $info $batch $Config) { $stopForEngine = $true; break }
                    }
                    if ($batch.Count -gt 1 -and -not $isolated) {
                        # The call failed for the whole batch: isolate it, one update at a time, once.
                        $isolated = $true
                        Write-WduLog "  The installation call failed for $($batch.Count) update(s) together [$cat]; installing them one at a time to isolate the failure." 'WARN'
                        if ($cat -eq 'EngineException') { foreach ($u in $batch) { $recount[$u.Id] = $true } }
                        foreach ($u in $batch) { [void] $queue.Add(@($u)) }
                        Save-WduState $State $Paths
                        continue
                    }
                    if ($cat -eq 'EngineException') { Save-WduState $State $Paths; continue }
                }
                foreach ($u in $batch) {
                    $r = $in.Results[$u.Id]
                    $a = $State.attempts[$u.Id]
                    if ($r -and $r.Result -in 'Succeeded', 'SucceededWithErrors') {
                        $a.lastResult = $r.Result; $a.lastHResult = Format-WduHResult $r.HResult; $a.lastCategory = ''
                        $irec = @{ id = $u.Id; title = $u.Title; kbs = @($u.Kbs); kind = (Get-WduKind $u); optional = [bool] $u.IsOptional; driver = [bool] $u.IsDriver; result = $r.Result; atUtc = (Get-WduNow).ToString('o'); pass = $plan.Pass; class = [string] $u['Class']; preview = [bool] $u['IsPreview']; run = (Get-WduRunNumber $State); search = $(if ($rec) { $rec['id'] } else { $null }) }
                        if ($u.ContainsKey('Driver') -and $u.Driver) { $irec.device = $u.Driver }
                        if ($u['Match'] -is [System.Collections.IDictionary]) { $irec.match = Get-WduMatchRecord $u }
                        $State.installed += $irec
                        $State.lastProgressUtc = $irec.atUtc
                        Write-WduLog ("  installed {0} ({1})" -f (Get-WduLabel $u), $r.Result)
                        continue
                    }
                    $hex = $(if ($r) { Format-WduHResult $r.HResult } else { '' })
                    # Windows' own answer that a person is needed (never the CanRequestUserInput flag alone).
                    if ($u.NeedsUserInput -and $r -and ($hex -eq '0x80240020' -or $r.Result -eq 'Aborted')) { $a.interaction = $true }
                    Register-WduFailure $u $a $Config 'install' $(if ($r) { $r.Result } else { 'Missing' }) $(if ($r) { $r.HResult } else { $null }) $r
                    $roundFailed++
                }
                Save-WduState $State $Paths
            } finally {
                Exit-WdbInstallLock $lock
            }
        }
        $script:Activity.current = ''
        # Engine 2.4.0: what this round did belongs to the search that found the updates; after a
        # driver pass the devices are checked again (read-only).
        $newlyInstalled = @(@($State.installed) | Select-Object -Skip $installedBefore)
        $driversInstalled = @($newlyInstalled | Where-Object { $_ -is [System.Collections.IDictionary] -and $_['driver'] }).Count
        Add-WduSearchRoundResult $rec $newlyInstalled $roundFailed ([bool] $rebootRequired)
        if ($driversInstalled -gt 0) {
            try {
                $dr = Update-WduDeviceReport $State
                Write-WduLog ("Driver pass: {0} driver(s) installed; devices still needing a driver: {1}." -f $driversInstalled, $(if ($dr['inventoryAvailable']) { "$($dr['count'])$(if ($dr['count']) { ' (' + ((@($dr['stillMissing']) | ForEach-Object { $_['name'] }) -join ', ') + ')' })" } else { 'unknown (inventory unavailable)' }))
            } catch { }
        }
        Save-WduState $State $Paths
        if ($stopForEngine) { return Stop-WduForEngineException $Config $Paths $State $plan }
        # Engine 2.3.0: Windows needs a restart before installing more (the ordinary restart path), or
        # servicing stayed busy for servicingWaitMinutes (not final; tried again at the next start).
        if ($servicing -eq 'Reboot') { return Request-WduReboot $Config $Paths $State 'Windows needs a restart before it can install more updates' $plan }
        if ($servicing -eq 'Busy') {
            Set-WduStatus 'WaitingForInstaller' "Windows servicing stayed busy for $($Config.servicingWaitMinutes) min ($($State.servicing['lastReason'])); installing at the next start." $State
            return 'WaitingForInstaller'
        }
        if ($lockMissed) {
            Write-WduLog 'Another installation holds the install lock; trying again at the next start.' 'WARN'
            Set-WduStatus 'WaitingForLock' 'Waiting for an application installation to finish before installing updates.' $State
            return 'WaitingForLock'
        }

        # An update about to be given up gets one more chance after a component reset, but only when
        # its failures point at what a reset repairs (Test-WduResetWarranted).
        $exhausted = @($plan.Install | Where-Object {
            $a = $State.attempts[$_.Id]
            $a['gaveUp'] -and -not $a['permanent'] -and -not $a['interaction'] -and $a.lastResult -notin 'Succeeded', 'SucceededWithErrors'
        })
        $warranted = $exhausted.Count -gt 0 -and (Test-WduResetWarranted @($exhausted | ForEach-Object { [string] $State.attempts[$_.Id].lastHResult }) @($exhausted | ForEach-Object { [string] $State.attempts[$_.Id]['lastCategory'] }))
        if ($exhausted.Count -gt 0 -and -not $warranted -and -not $State.componentReset) {
            Write-WduLog "$($exhausted.Count) update(s) given up; their failures do not point at the update data store, so Windows Update components are not reset." 'WARN'
        }
        if ($warranted -and $Config.resetComponentsOnce -and -not $State.componentReset) {
            Write-WduLog "$($exhausted.Count) update(s) keep failing with download/data-store errors; resetting Windows Update components once." 'WARN'
            Set-WduStatus 'ResettingComponents' 'Repeated download or data-store failures' $State
            Reset-WduComponents
            $State.componentReset = $true
            foreach ($u in $exhausted) { $a = $State.attempts[$u.Id]; $a.count = [int] $Config.maxAttemptsPerUpdate - 1; $a.gaveUp = $false; $a.nextAttemptUtc = $null }
            Save-WduState $State $Paths
            return Request-WduReboot $Config $Paths $State 'Windows Update components were reset'
        }

        if ($rebootRequired -or (Test-WduRebootPending)) {
            return Request-WduReboot $Config $Paths $State "installed updates require a restart ($(Get-WduPassName $plan.Pass))"
        }
        # Next scan: a new session, so the next pass sees what this one installed.
        $script:Session = $null
        $reason = $(if ($driversInstalled -gt 0) { 'afterDriverChange' } else { 'afterInstall' })
    }
    return Complete-Wdu $Config $Paths $State 'Failed' 'Safety limit of 50 passes without a restart reached.'
}

<#
    Engine 2.4.0 (integration review): the requested restart did not happen (declined by the
    orchestrator, or not within restartRequestWaitMinutes). The engine never restarts by itself here:
    it searches once more (nothing is installed: Windows waits for the restart), verifies as far as it
    can and finishes CompletedWithFollowUp with updateState RestartRequired. The request file stays,
    so the orchestrator may still restart in this boot.
#>
function Complete-WduWithoutRestart {
    param([hashtable] $Config, [hashtable] $Paths, [hashtable] $State, [string] $Why)
    $script:WduActiveRun = $true
    Write-WduLog "The requested restart did not happen: $Why. Finishing the final verification without it; the engine does not restart the computer." 'WARN'
    Add-WdbActivity $Config.dataRoot 'windowsUpdate' "Windows Update stops waiting for its restart ($Why) and finishes; a restart is still required." 'warning'
    if ([string] $Config.lifecycle -eq 'untilFinalization' -and -not (Test-WduFinalizing $State) -and $State['finalization'] -isnot [System.Collections.IDictionary]) {
        Start-WduFinalization $Config $State $null 'engine' "restart not available: $Why"
    }
    $plan = @{ Install = @(); Later = @(); Skipped = @(); GaveUp = @(); Interaction = @(); AfterRestart = @(); Deferred = @() }
    $script:LastWduException = $null
    $rec = Start-WduSearchRecord $State $Config 'final'
    try {
        Set-WduStatus 'Scanning' "Final search without the requested restart ($Why)." $State
        $updates = Invoke-WduOperation 'search: IUpdateSearcher.Search' { Get-WduAvailableUpdates $Config }
        foreach ($x in @($updates)) { if ($x -is [hashtable] -and -not $x.ContainsKey('Class')) { Set-WduUpdateClass $x } }
        if ($Config.drivers -ne 'exclude' -and @($updates | Where-Object { $_ -is [hashtable] -and $_['IsDriver'] }).Count) { Add-WduDriverMatches @($updates) (Get-WduPnpDevices) }
        $plan = Get-WduPlan $updates $Config $State
        Complete-WduSearchRecord $State $rec $updates $plan
        $State.pass = 'D'
        Set-WduStatus 'Verifying' "$(Get-WduPassName 'D'): checking installed updates and devices (a restart is still required)." $State
        $plan.Verification = Get-WduVerification $State $updates $Config
    } catch {
        Complete-WduSearchRecord $State $rec @() $null "$($_.Exception.Message)"
        Write-WduLog "The final search without the restart failed: $($_.Exception.Message)" 'WARN'
    }
    $remaining = @(@(@($plan.Install) + @($plan.Later) + @($plan.AfterRestart)) | Where-Object { $_ } | ForEach-Object { if ($_ -is [hashtable] -and $_.ContainsKey('Title')) { Get-WduLabel $_ } else { [string] $_['title'] } })
    $plan.RestartRequired = [ordered]@{ reason = $Why; request = $State['pendingRestart']; remainingAfterRestart = @($remaining) }
    $plan.TechnicianAction = 'Restart the computer once so Windows can finish installing; then check Retry Windows Update -Mode Status (and -Mode RetryUpdates if updates remain).'
    return Complete-Wdu $Config $Paths $State 'CompletedWithFollowUp' "A restart is still required: $Why. The final verification ran without it$(if ($remaining.Count) { "; $($remaining.Count) update(s) wait for the restart" }). Restart the computer to finish." $plan
}

<#
    Engine 2.4.0: gives back the attempts counted for updates of queue entries $From.. that no
    installation call was made for (servicing busy, install lock busy). An attempt record that was
    created only for this round, never tried, is removed again.
#>
function Restore-WduUntriedAttempts {
    param([hashtable] $State, $Queue, [int] $From, [hashtable] $Tried, [hashtable] $Recount)
    for ($r2 = $From; $r2 -lt $Queue.Count; $r2++) {
        foreach ($u in @($Queue[$r2])) {
            if ($Tried.ContainsKey($u.Id)) { continue }
            $Tried[$u.Id] = $true
            if ($Recount.ContainsKey($u.Id)) { $Recount.Remove($u.Id); continue }
            $a = $State.attempts[$u.Id]
            if (-not $a) { continue }
            $a.count = [Math]::Max(0, [int] $a.count - 1); $a.nextAttemptUtc = $null
            if ([int] $a.count -eq 0 -and -not $a['lastResult']) { $State.attempts.Remove($u.Id) }
        }
    }
}

function Invoke-WduMain {
    param([hashtable] $Config)
    # Engine 2.0.0: a configuration written by an older package (or a test) gets the newer defaults.
    foreach ($k in @($script:ConfigDefaults.Keys)) { if (-not $Config.ContainsKey($k)) { $Config[$k] = $script:ConfigDefaults[$k] } }
    $script:WduLifecycleMode = [string] $Config.lifecycle
    # Engine 2.1.0: up to schema 9 "optional updates" also covered the Windows and .NET previews.
    if ($null -eq $Config.previewUpdates) { $Config.previewUpdates = ([string] $Config.optionalUpdates -eq 'install') }
    $paths = Get-WduPaths $Config
    foreach ($d in $paths.Root, $paths.Logs) { if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null } }
    $script:LogFile = $paths.Log
    $script:StatusFile = $paths.Status
    $script:Activity = @{}
    Limit-WduLogSize $paths.Log

    $mutex = Enter-WduMutex $Config.mutexName
    if (-not $mutex) {
        Write-WduLog 'Another engine instance is running; exiting.'
        return 'AlreadyRunning'
    }
    try {
        $outcome = Invoke-WduRun -Config $Config -Paths $paths
        # Engine 2.4.0: untilFinalization counts active time (searching, installing) toward
        # maxRuntimeHours; heartbeat runs and monitoring do not count.
        if ($script:WduActiveRun -and $script:WduRunStart -and [string] $Config.lifecycle -eq 'untilFinalization' -and [string] $outcome -notlike 'Finished:*') {
            try {
                $st = Read-WduState $paths
                $st.activeSeconds = [double] $st['activeSeconds'] + [Math]::Max(0, ((Get-WduNow) - $script:WduRunStart).TotalSeconds - [double] $script:WduLockWaitSeconds)
                Save-WduState $st $paths
            } catch { }
        }
        return $outcome
    } catch {
        $err = $_
        Write-WduLog "Unhandled error: $($err.Exception.Message) $(Format-WduHResult $err.Exception.HResult)`r`n$($err.ScriptStackTrace)" 'ERROR'
        $state = Read-WduState $paths
        $state.errors = [int] $state.errors + 1
        # Engine 2.4.0: applications never wait for a broken stage.
        if (-not $state.final -and -not $state['readyMarker']) { Write-WduReadyMarker $Config $paths $state "engine error: $($err.Exception.Message) (Windows Update retries; applications need not wait)" -Degraded }
        Save-WduState $state $paths
        if ($state.errors -ge [int] $Config.maxErrors -and -not $state.final) {
            return Complete-Wdu $Config $paths $state 'Failed' "Stopped after $($state.errors) unexpected errors. Last: $($err.Exception.Message)"
        }
        Set-WduStatus 'Error' "$($err.Exception.Message) (will retry)" $state
        return 'Error'
    } finally {
        Exit-WduMutex $mutex
    }
}

function Invoke-WduScan {
    param([hashtable] $Config)
    $state = New-WduState
    $updates = Get-WduAvailableUpdates $Config
    foreach ($x in @($updates)) { if ($x -is [hashtable] -and -not $x.ContainsKey('Class')) { Set-WduUpdateClass $x } }
    # Engine 2.4.0: drivers matched to the present devices (read-only), as the run would.
    $devices = $null
    if ($Config.drivers -ne 'exclude') { $devices = Get-WduPnpDevices; Add-WduDriverMatches @($updates) $devices }
    $plan = Get-WduPlan $updates $Config $state
    $rows = @()
    foreach ($u in @($plan.Install) + @($plan.Later)) {
        $why = ''
        if ($u.IsDriver -and $u.Driver) { $why = "driver for $($u.Driver['model']) [$($u.Driver['hardwareID'])]" }
        if ($u['Match'] -is [System.Collections.IDictionary] -and $u['Match']['device']) { $why += "; device $($u['Match']['device']): $($u['Match']['why'])" }
        $rows += [pscustomobject]@{ Action = 'Install'; Pass = (Get-WduPass $u); Class = [string] $u['Class']; KB = ($u.Kbs -join ','); Title = $u.Title; Reason = $why }
    }
    foreach ($s in $plan.Skipped) { $rows += [pscustomobject]@{ Action = 'Skip'; Pass = $s['pass']; Class = [string] $s['class']; KB = ($s.kbs -join ','); Title = $s.title; Reason = "$($s.reason)$(if ($s['match'] -and $s['match']['device']) { " [$($s['match']['device'])]" })" } }
    $rows = @($rows | Sort-Object Action, @{ Expression = { Get-WduPassOrder $_.Pass } }, Title)
    $need = $(if ($Config.drivers -ne 'exclude') { Get-WduDevicesNeedingDrivers $devices } else { Get-WduDevicesNeedingDrivers (Get-WduPnpDevices) })
    [pscustomobject]@{
        Updates       = $rows
        RebootPending = Test-WduRebootPending
        InstallerBusy = Test-WduInstallerBusy
        DevicesNeedingDrivers = $(if ($null -ne $need) { @($need) } else { $null })
    }
}

# Dot-sourcing (tests) only defines the functions.
if ($MyInvocation.InvocationName -ne '.') {
    $cfg = Get-WduConfig $ConfigPath
    if ($Mode -eq 'Scan') {
        $scan = Invoke-WduScan $cfg
        $scan.Updates | Format-Table -AutoSize -Wrap | Out-String -Width 200
        "Reboot pending: $($scan.RebootPending). Installer busy: $($scan.InstallerBusy)."
        if ($null -eq $scan.DevicesNeedingDrivers) { 'Devices needing a driver: unknown (the device inventory could not be read).' }
        else {
            "Devices needing a driver: $(@($scan.DevicesNeedingDrivers).Count)."
            foreach ($d in @($scan.DevicesNeedingDrivers)) { "  $($d['name']) [$($d['class'])]: $($d['why'])" }
        }
        exit 0
    }
    $outcome = Invoke-WduMain $cfg
    Write-Output $outcome
    if ($outcome -eq 'Error' -or $outcome -eq 'Finished:Failed') { exit 1 }
    exit 0
}
