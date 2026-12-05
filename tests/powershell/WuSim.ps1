#Requires -Version 5.1
<#
    Simulated Windows Update Agent, device inventory, services and restarts for the Windows Update
    engine scenario suites (Engine.Tests.ps1, WindowsUpdateLifecycle.Tests.ps1). Dot-source it after
    the engine: every function here replaces one that touches the system. Nothing is scanned,
    installed or restarted.
#>

# Simulated machine
# ------------------------------------------------------------------------------------------------

function New-SimUpdate {
    param([string] $Kb, [string] $Behavior = 'ok', [switch] $Driver, [switch] $Upgrade, [switch] $Optional, [switch] $Interactive, [int] $AppearsAfterReboot = 0, [string] $Title = '', [string] $Supersedes = '')
    $u = @{ Id = "id-$Kb"; Revision = 1; Title = $(if ($Title) { $Title } else { "Update $Kb" }); Kbs = @($Kb); IsDriver = [bool] $Driver; IsUpgrade = [bool] $Upgrade
       IsOptional = [bool] $Optional; NeedsUserInput = [bool] $Interactive; IsDownloaded = $false; Native = $null
       Behavior = $Behavior; AppearsAfterReboot = $AppearsAfterReboot; Installed = $false; InstallCalls = 0; Gone = $false; Supersedes = $Supersedes }
    # Engine 2.0.0: a driver update carries the device it is for.
    if ($Driver) { $u.Driver = [ordered]@{ hardwareID = "PCI\VEN_8086&DEV_$Kb"; model = "Device for $Kb"; manufacturer = 'Contoso'; class = 'System' } }
    $u
}

function Reset-Sim {
    param([object[]] $Updates = @(), [bool] $Online = $true, [int] $OnlineAfterBoot = 0)
    $script:Sim = @{
        Now = [DateTime]::new(2026, 10, 19, 12, 0, 0, [DateTimeKind]::Utc)
        Updates = @($Updates); Boots = 0; Online = $Online; OnlineAfterBoot = $OnlineAfterBoot
        RebootPending = $false; RebootRequested = $false; Resets = 0; Events = @(); TaskRemoved = $false
        ScanThrows = 0; InstallThrows = $false; UnexpectedThrows = $false; Busy = 0; LockPolls = 0; RebootFirst = 0; MsiBusy = 0; BusyInstall = 0
        DownloadCalls = @(); InstallBatches = @()
        # Engine 2.0.0: HRESULT of a simulated search failure (default WU_E_NOT_APPLICABLE: not a data-store error),
        # simulated engine exceptions / failed batch calls, devices with problems, disabled services.
        ScanHResult = -2145124329; EngineException = 0; BatchCallFails = $false; Devices = @(); Disabled = @(); Searches = 0
        # Engine 2.1.0: the simulated Update Orchestrator (Settings refresh). The real one is never called.
        HistoryIds = @{}
        OrchestratorRestarts = 0; Pnp = @(); PnpUnavailable = $false
        OrchestratorAvailable = $true; OrchestratorScans = 0; OrchestratorCompletes = $true; OrchestratorRefuses = $false
        OrchestratorTime = [DateTime]::new(2026, 10, 19, 6, 0, 0, [DateTimeKind]::Utc)
    }
}

function Get-WduNow { $script:Sim.Now }
function Wait-Wdu { param([int] $Seconds) $script:Sim.Now = $script:Sim.Now.AddSeconds($Seconds) }
function Test-WduNetwork { $script:Sim.Online -or ($script:Sim.OnlineAfterBoot -gt 0 -and $script:Sim.Boots -ge $script:Sim.OnlineAfterBoot) }
function Test-WduInstallerBusy { if ($script:Sim.UnexpectedThrows) { throw 'Simulated unexpected engine error' }; if ($script:Sim.Busy -gt 0) { $script:Sim.Busy--; return $true }; $false }
function Test-WduRebootPending { $script:Sim.RebootPending }
# Engine 2.3.0: the other servicing indicators (the real installer object and the MSI mutex are never used).
function Test-WduRebootRequiredBeforeInstall { if ($script:Sim.RebootFirst -gt 0) { $script:Sim.RebootFirst--; $script:Sim.RebootPending = $true; return $true }; $false }
function Test-WduMsiInstallActive { if ($script:Sim.MsiBusy -gt 0) { $script:Sim.MsiBusy--; return $true }; $false }
function Write-WduEvent { param([int] $EventId, [string] $Message, [string] $EntryType = 'Information') $script:Sim.Events += $EventId }
function Unregister-WduTask { param([hashtable] $Config) $script:Sim.TaskRemoved = $true }
function Reset-WduComponents { $script:Sim.Resets++ }
function Invoke-WduReboot { param([int] $WarningSeconds, [string] $Reason) $script:Sim.RebootRequested = $true }
function Wait-WdbLockPoll { $script:Sim.LockPolls++ }
function Get-WdbBootTime { "boot-$($script:Sim.Boots)" }
# Engine 2.0.0 read-only probes (readiness, pass D): simulated.
function Get-WduServiceStates { $st = [ordered]@{}; foreach ($n in 'wuauserv', 'bits', 'cryptsvc', 'TrustedInstaller') { $st[$n] = [ordered]@{ status = 'Stopped'; startType = $(if ($script:Sim.ContainsKey('Disabled') -and $script:Sim.Disabled -contains $n) { 'Disabled' } else { 'Manual' }) } }; $st }
function Test-WduAgentEnabled { $true }
# Engine 2.2.0: Windows Update's own history (installed update IDs); the real one is never read.
function Get-WduHistoryInstalledIds { $script:Sim.HistoryIds }
# Engine 2.4.0: the device inventory (Win32_PnPEntity) is simulated; $null = inventory unavailable.
function Get-WduPnpDevices { if ($script:Sim.ContainsKey('PnpUnavailable') -and $script:Sim.PnpUnavailable) { return $null }; , @($(if ($script:Sim.ContainsKey('Pnp')) { $script:Sim.Pnp } else { @() })) }
function Get-WduDeviceProblems { , @($(if ($script:Sim.ContainsKey('Devices')) { $script:Sim.Devices } else { @() })) }
# Engine 2.1.0: Update Orchestrator boundary (Settings > Windows Update), simulated. A scan request
# completes by advancing the last successful scan time and makes AppearsAfterRefresh updates visible.
function Get-WduOrchestrator { if ($script:Sim.OrchestratorAvailable) { return 'sim-orchestrator' }; return $null }
function Get-WduOrchestratorScanTime {
    param($Manager)
    if ($Manager -ne 'sim-orchestrator') { throw 'not the simulated orchestrator' }
    # Engine 2.5.0: a check Windows finishes only OrchestratorDelaySeconds after the request is not visible before then.
    if ($script:Sim.ContainsKey('OrchestratorDoneAt') -and $script:Sim.OrchestratorDoneAt -and $script:Sim.Now -lt $script:Sim.OrchestratorDoneAt) { return $script:Sim.OrchestratorPrevious }
    $script:Sim.OrchestratorTime
}
function Start-WduOrchestratorScan {
    param($Manager)
    if ($Manager -ne 'sim-orchestrator') { throw 'not the simulated orchestrator' }
    $script:Sim.OrchestratorScans++
    if ($script:Sim.OrchestratorRefuses) { throw 'Simulated refusal' }
    foreach ($u in @($script:Sim.Updates)) { if ($u.ContainsKey('AppearsAfterRefresh')) { $u.AppearsAfterRefresh = $false } }
    if ($script:Sim.OrchestratorCompletes) {
        if ($script:Sim.ContainsKey('OrchestratorDelaySeconds')) {
            $script:Sim.OrchestratorPrevious = $script:Sim.OrchestratorTime
            $script:Sim.OrchestratorDoneAt = $script:Sim.Now.AddSeconds($script:Sim.OrchestratorDelaySeconds)
            $script:Sim.OrchestratorTime = $script:Sim.OrchestratorDoneAt
        } else { $script:Sim.OrchestratorTime = $script:Sim.Now.AddSeconds(30) }
    }
    # Windows' own installer starts after the check (an unmanaged computer installs by itself).
    if ($script:Sim.ContainsKey('BusyAfterScan')) { $script:Sim.Busy = $script:Sim.BusyAfterScan }
}
function Test-WduOrchestratorScanning { param($Manager) $false }

function Get-WduAvailableUpdates {
    param([hashtable] $Config)
    $script:Sim.Searches++
    # Engine 2.5.0 timings: a search, download or installation may take simulated time.
    if ($script:Sim.ContainsKey('SearchSeconds')) { $script:Sim.Now = $script:Sim.Now.AddSeconds($script:Sim.SearchSeconds) }
    if ($script:Sim.ScanThrows -gt 0) { $script:Sim.ScanThrows--; throw (New-Object System.Runtime.InteropServices.COMException('Simulated scan failure', [int] $script:Sim.ScanHResult)) }
    $list = @($script:Sim.Updates | Where-Object {
        -not $_.Installed -and -not $_.Gone -and $script:Sim.Boots -ge $_.AppearsAfterReboot -and ($Config.drivers -ne 'exclude' -or -not $_.IsDriver) -and
        -not ($_.ContainsKey('AppearsAfterRefresh') -and $_.AppearsAfterRefresh)
    })
    return , $list
}

function Invoke-WduDownload {
    param([object[]] $Updates)
    $out = @{}
    $script:Sim.DownloadCalls += , @($Updates | ForEach-Object { $_.Kbs[0] })
    if ($script:Sim.ContainsKey('DownloadSeconds')) { $script:Sim.Now = $script:Sim.Now.AddSeconds($script:Sim.DownloadSeconds) }
    foreach ($u in $Updates) {
        if (-not $u.ContainsKey('DownloadCalls')) { $u.DownloadCalls = 0 }
        $u.DownloadCalls++
        # 0x8024402C WU_E_PT_WINHTTP_NAME_NOT_RESOLVED (transient)
        $fail = $u.Behavior -eq 'download-fail' -or ($u.Behavior -eq 'download-fail-once' -and $u.DownloadCalls -eq 1)
        $out[$u.Id] = @{ Result = $(if ($fail) { 'Failed' } else { 'Succeeded' }); HResult = $(if ($fail) { -2145107924 } else { 0 }) }
    }
    $out
}

function Invoke-WduInstall {
    param([object[]] $Updates)
    if ($script:Sim.InstallThrows) { throw 'Simulated unexpected engine error' }
    $out = @{ RebootRequired = $false; Results = @{} }
    $script:Sim.InstallBatches += , @($Updates | ForEach-Object { $_.Kbs[0] })
    if ($script:Sim.ContainsKey('InstallSeconds')) { $script:Sim.Now = $script:Sim.Now.AddSeconds($script:Sim.InstallSeconds) }
    # Engine 2.0.0: the adapter's own call failed (what engines 1.0-1.3 did on every call: 0x80131508 at the Updates setter).
    if ($script:Sim.EngineException -gt 0) {
        $script:Sim.EngineException--
        $info = [ordered]@{ operation = 'install: assign updates to installer'; type = 'System.IndexOutOfRangeException'; hresult = '0x80131508'; message = 'Index was outside the bounds of the array.'; chain = @(); line = 777; statement = '$inst.Updates = $coll'; script = 'WindowsUpdateEngine.ps1'; stack = 'at Invoke-WduInstall'; engineVersion = 'sim'; atUtc = '' }
        foreach ($u in $Updates) { $out.Results[$u.Id] = @{ Result = 'Failed'; HResult = -2146233080; Source = 'engine'; Exception = (Format-WduException $info); ExceptionInfo = $info } }
        $out.CallFailed = $true
        return $out
    }
    # A WUA COMException for the whole call when several updates are installed together (0x8024000B WU_E_CALL_CANCELLED).
    if ($script:Sim.BatchCallFails -and @($Updates).Count -gt 1) {
        $info = [ordered]@{ operation = 'install: IUpdateInstaller.Install'; type = 'System.Runtime.InteropServices.COMException'; hresult = '0x8024000B'; message = 'Simulated call failure'; chain = @(); line = 1; statement = ''; script = ''; stack = ''; engineVersion = 'sim'; atUtc = '' }
        foreach ($u in $Updates) { $out.Results[$u.Id] = @{ Result = 'Failed'; HResult = -2145124341; Source = 'engine'; Exception = (Format-WduException $info); ExceptionInfo = $info } }
        $out.CallFailed = $true
        return $out
    }
    foreach ($u in $Updates) {
        $u.InstallCalls++
        # Engine 2.3.0: Windows refuses with 0x80240016 WU_E_INSTALL_NOT_ALLOWED while servicing is busy.
        if ($script:Sim.BusyInstall -gt 0) { $script:Sim.BusyInstall--; $out.Results[$u.Id] = @{ Result = 'Failed'; HResult = -2145124330 }; continue }
        switch ($u.Behavior) {
            'ok'        { $u.Installed = $true; $out.Results[$u.Id] = @{ Result = 'Succeeded'; HResult = 0 } }
            'download-fail-once' { $u.Installed = $true; $out.Results[$u.Id] = @{ Result = 'Succeeded'; HResult = 0 } }
            # 0x80240020 WU_E_NO_INTERACTIVE_USER: Windows says a person is needed.
            'needs-person' { $out.Results[$u.Id] = @{ Result = 'Failed'; HResult = -2145124320 } }
            # 0x80240017 WU_E_NOT_APPLICABLE: permanent.
            'not-applicable' { $out.Results[$u.Id] = @{ Result = 'Failed'; HResult = -2145124329 } }
            'ok-reboot' { $u.Installed = $true; $out.RebootRequired = $true; $script:Sim.RebootPending = $true; $out.Results[$u.Id] = @{ Result = 'Succeeded'; HResult = 0 } }
            'reoffer'   { $out.Results[$u.Id] = @{ Result = 'Succeeded'; HResult = 0 } }
            # 0x800F0922 CBS_E_INSTALLERS_FAILED: the update's installer fails (not a data-store error).
            'fail'      { $out.Results[$u.Id] = @{ Result = 'Failed'; HResult = -2146498270 } }
            # Engine 2.3.0: 0x80240016 WU_E_INSTALL_NOT_ALLOWED on every call (servicing never idle for it).
            'fail-busy' { $out.Results[$u.Id] = @{ Result = 'Failed'; HResult = -2145124330 } }
            # 0x80246007 WU_E_DM_NOTDOWNLOADED: a download-cache problem, the kind a component reset repairs.
            'fail-store' { if ($script:Sim.Resets -gt 0) { $u.Installed = $true; $out.Results[$u.Id] = @{ Result = 'Succeeded'; HResult = 0 } } else { $out.Results[$u.Id] = @{ Result = 'Failed'; HResult = -2145099769 } } }
            # Installing it makes another update unnecessary (superseded): Windows stops offering that one.
            'ok-supersedes' { $u.Installed = $true; foreach ($o in $script:Sim.Updates) { if ($o.Kbs[0] -eq $u.Supersedes) { $o.Gone = $true } }; $out.Results[$u.Id] = @{ Result = 'Succeeded'; HResult = 0 } }
            'fail-once' { if ($u.InstallCalls -ge 2) { $u.Installed = $true; $out.Results[$u.Id] = @{ Result = 'Succeeded'; HResult = 0 } } else { $out.Results[$u.Id] = @{ Result = 'Failed'; HResult = -2145124330 } } }
            # Engine 1.3.0: fails while Windows waits for a restart (like KB890830/KB4052623 in the field), installs after it.
            'fail-pending' { if ($script:Sim.RebootPending) { $out.Results[$u.Id] = @{ Result = 'Failed'; HResult = -2146233080 } } else { $u.Installed = $true; $out.Results[$u.Id] = @{ Result = 'Succeeded'; HResult = 0 } } }
        }
        # Engine 2.4.0: an installed driver gives its simulated device a working vendor driver.
        if ($u.Installed) { foreach ($d in @($script:Sim.Pnp)) { if ($d.ContainsKey('FixedBy') -and $d.FixedBy -eq $u.Kbs[0]) { $d.problemCode = 0; $d.service = 'vendor'; if (-not $d.class) { $d.class = 'System' }; $d.name = $d.FixedName; $d.manufacturer = 'Vendor'; $d.provider = 'Vendor' } } }
    }
    $out
}

function New-TestConfig {
    param([hashtable] $Overrides = @{})
    $root = Join-Path ([IO.Path]::GetTempPath()) ("wdu-test-" + [Guid]::NewGuid().ToString('N'))
    $c = @{
        dataRoot = $root; taskPath = '\WdbTest\'; taskName = 'WindowsUpdate'; mutexName = "Local\wdu-test-$([Guid]::NewGuid().ToString('N'))"
        drivers = 'exclude'; featureUpdates = 'skip'; optionalUpdates = 'skip'; microsoftUpdate = $false
        maxReboots = 10; maxAttemptsPerUpdate = 2; maxRuntimeHours = 6; maxErrors = 5; networkWaitMinutes = 15
        confirmationScans = 1; confirmationDelaySeconds = 60; resetComponentsOnce = $true; rebootWarningSeconds = 60
        initialDelaySeconds = 60; excludedKbs = @(); lockWaitMinutes = 1; retryDelaySeconds = 120
        readinessSearchAttempts = 4; readinessSearchDelaySeconds = 90; readinessRestart = $true; maxEngineExceptions = 2; verifyDevices = $true
    }
    foreach ($k in $Overrides.Keys) { $c[$k] = $Overrides[$k] }
    $c
}

<# Runs the engine like the scheduled task would: once per boot, until it stops asking for restarts. #>
function Invoke-Boots {
    param([hashtable] $Config, [int] $MaxBoots = 40, [int] $HoursBetweenOfflineStarts = 1)
    $outcomes = @()
    for ($i = 0; $i -lt $MaxBoots; $i++) {
        $script:Sim.RebootRequested = $false
        $o = Invoke-WduMain $Config
        $outcomes += $o
        if ($o -eq 'Rebooting') {
            Assert-True $script:Sim.RebootRequested 'engine returned Rebooting without requesting a restart'
            $script:Sim.Boots++; $script:Sim.RebootPending = $false; $script:Sim.Now = $script:Sim.Now.AddMinutes(5)
            continue
        }
        # Engine 2.4.0: restartOwner=orchestrator; the simulated orchestrator restarts the computer.
        if ($o -eq 'WaitingForRestart') {
            $script:Sim.OrchestratorRestarts++
            $script:Sim.Boots++; $script:Sim.RebootPending = $false; $script:Sim.Now = $script:Sim.Now.AddMinutes(5)
            continue
        }
        if ($o -eq 'WaitingForNetwork' -or $o -eq 'Error') { $script:Sim.Now = $script:Sim.Now.AddHours($HoursBetweenOfflineStarts); continue }
        break
    }
    , $outcomes
}

function Get-Result { param([hashtable] $Config) Get-Content -LiteralPath (Join-Path $Config.dataRoot 'Updates\result.json') -Raw | ConvertFrom-Json }

<# Engine 2.5.0: the deployment identity the engine reads (<dataRoot>\state\deployment.json), simulated. #>
function Set-SimDeployment {
    param([hashtable] $Config, [string] $PackageId = 'SIMPACKAGE0001', [string] $InitializedUtc = '2026-10-19T11:00:00.0000000Z', [string] $StageMessage = '')
    $d = Join-Path $Config.dataRoot 'state'
    New-Item -ItemType Directory -Path $d -Force | Out-Null
    $o = [ordered]@{ packageId = $PackageId; initializedUtc = $InitializedUtc; stages = [ordered]@{ windowsUpdate = [ordered]@{ message = $StageMessage } } }
    Set-Content -LiteralPath (Join-Path $d 'deployment.json') -Value ($o | ConvertTo-Json -Depth 5)
}

<#
    Engine 2.5.0: what Install-UpdateEngine.ps1 does to the files when a stage is launched again (step
    2): state.json is kept as previous-state.json, state/result/status are archived, the done marker,
    the ready marker and the restart request are removed. No task is registered (simulated).
#>
function Invoke-SimReinstall {
    param([hashtable] $Config)
    $dir = Join-Path $Config.dataRoot 'Updates'
    $stamp = $script:Sim.Now.ToString('yyyyMMddHHmmss')
    foreach ($name in 'state.json', 'result.json', 'status.json') {
        $p = Join-Path $dir $name
        if (Test-Path -LiteralPath $p) {
            if ($name -eq 'state.json') { Copy-Item -LiteralPath $p -Destination (Join-Path $dir 'previous-state.json') -Force }
            Move-Item -LiteralPath $p -Destination (Join-Path $dir "$name.$stamp.bak") -Force
        }
    }
    foreach ($f in 'windows-update.done', 'windows-update.ready.json', 'restart-requests\windowsUpdate.json') { $q = Join-Path (Join-Path $Config.dataRoot 'state') $f; if (Test-Path -LiteralPath $q) { Remove-Item -LiteralPath $q -Force } }
    $script:Sim.TaskRemoved = $false
}
function Test-Marker { param([hashtable] $Config) Test-Path -LiteralPath (Join-Path $Config.dataRoot 'state\windows-update.done') }
