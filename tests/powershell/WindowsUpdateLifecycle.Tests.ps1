#Requires -Version 5.1
<#
    Engine 2.4.0 scenarios: the resolveMissing driver policy, the untilFinalization lifecycle (ready
    marker, Monitoring, scheduled searches, finalize signal), restart requests to the orchestrator and
    the install lock held per installation batch only. Everything that touches Windows is simulated
    (WuSim.ps1): the Windows Update Agent, the device inventory (Win32_PnPEntity), services and
    restarts. Nothing is scanned, installed or restarted; data lives in %TEMP%.

    The device fixtures are sanitized: generic PCI vendor/device IDs of the hardware class reported by
    the owner for the fifth deployment (figures reported by the owner, not re-verified from logs).

    Run: powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests\powershell\WindowsUpdateLifecycle.Tests.ps1
#>
$ErrorActionPreference = 'Stop'
$env:WDB_NO_SYSTEM_CHANGES = '1'
. (Join-Path $PSScriptRoot '..\..\src\engine\windows-update\scripts\WindowsUpdateEngine.ps1')

$script:Failures = 0
$script:Passed = 0
function Assert-Equal($Actual, $Expected, [string] $Message) { if ("$Actual" -ne "$Expected") { throw "ASSERT: $Message. Expected <$Expected>, got <$Actual>." } }
function Assert-True($Value, [string] $Message) { if (-not $Value) { throw "ASSERT: $Message" } }

. (Join-Path $PSScriptRoot 'WuSim.ps1')

# ------------------------------------------------------------------------------------------------
# Devices and driver updates
# ------------------------------------------------------------------------------------------------

function New-SimDevice {
    param([string] $Name, [string] $Class, [int] $Code = 0, [string] $HardwareId, [string] $Service = 'vendor', [string] $Manufacturer = 'Vendor', [string] $Provider = 'Vendor', [bool] $Present = $true, [string] $FixedBy = '', [string] $FixedName = '')
    $d = @{ name = $Name; deviceId = "$HardwareId\4&1"; class = $Class; problemCode = $Code; present = $Present; hardwareIds = @("$HardwareId&SUBSYS_00000000", $HardwareId); compatibleIds = @(); service = $Service; manufacturer = $Manufacturer; provider = $Provider; inf = '' }
    if ($FixedBy) { $d.FixedBy = $FixedBy; $d.FixedName = $(if ($FixedName) { $FixedName } else { "$Name (vendor driver)" }) }
    $d
}

function New-SimDriver {
    param([string] $Kb, [string] $HardwareId, [string] $Class = 'System', [switch] $Optional, [string] $Behavior = 'ok', [int] $AppearsAfterReboot = 0)
    $u = New-SimUpdate $Kb $Behavior -Driver -Optional:$Optional -AppearsAfterReboot $AppearsAfterReboot -Title "Driver $Kb ($Class)"
    $u.Driver = [ordered]@{ hardwareID = $HardwareId; model = "Model $Kb"; manufacturer = 'Vendor'; class = $Class }
    $u
}

<# The fifth deployment's situation (sanitized): GPU on the Basic Display Adapter, Code 28 SM Bus and memory controllers, an unknown device. #>
function Set-Deployment5Devices {
    $script:Sim.Pnp = @(
        (New-SimDevice 'Microsoft Basic Display Adapter' 'Display' 0 'PCI\VEN_10DE&DEV_1B80' -Service 'BasicDisplay' -Manufacturer '(Standard display types)' -Provider 'Microsoft' -FixedBy 'KB9100001' -FixedName 'NVIDIA GeForce GTX 1080'),
        (New-SimDevice 'SM Bus Controller' '' 28 'PCI\VEN_8086&DEV_A123' -Service '' -Manufacturer '' -Provider '' -FixedBy 'KB9100002'),
        (New-SimDevice 'PCI Memory Controller' '' 28 'PCI\VEN_8086&DEV_A121' -Service '' -Manufacturer '' -Provider '' -FixedBy 'KB9100003'),
        (New-SimDevice 'Unknown device' '' 0 'ACPI\VEN_INT&DEV_3F0D' -Service '' -Manufacturer '' -Provider '' -FixedBy 'KB9100004' -FixedName 'Sensor hub'),
        (New-SimDevice 'Intel Ethernet Connection I219-V' 'Net' 0 'PCI\VEN_8086&DEV_15B8' -Provider 'Intel'),
        (New-SimDevice 'Base System Device' '' 28 'PCI\VEN_1B21&DEV_1242' -Service '' -Manufacturer '' -Provider ''),
        (New-SimDevice 'Logitech receiver' 'HIDClass' 0 'USB\VID_046D&PID_C52B' -Present $false),
        (New-SimDevice 'Unknown USB Device (Device Descriptor Request Failed)' 'USB' 43 'USB\DEVICE_DESCRIPTOR_FAILURE' -Service '' -Manufacturer '(Standard USB Host Controller)' -Provider 'Microsoft')
    )
}

function Get-Deployment5Updates {
    @(
        (New-SimUpdate KB4052623 -Title 'Update for Microsoft Defender Antivirus antimalware platform'),
        (New-SimUpdate KB5007651 -Title 'Windows Security platform update'),
        (New-SimDriver KB9100004 'ACPI\VEN_INT&DEV_3F0D' 'Sensor' -Optional),
        (New-SimDriver KB9100003 'PCI\VEN_8086&DEV_A121' 'System' -Optional),
        (New-SimDriver KB9100002 'PCI\VEN_8086&DEV_A123' 'System' -Optional),
        (New-SimDriver KB9100001 'PCI\VEN_10DE&DEV_1B80' 'Display'),
        (New-SimDriver KB9100005 'PCI\VEN_8086&DEV_15B8' 'Net' -Optional),
        (New-SimDriver KB9100006 'PCI\VEN_10DE&DEV_2484' 'Display'),
        (New-SimDriver KB9100007 'USB\VID_046D&PID_C52B' 'HIDClass' -Optional)
    )
}

function Get-Status { param([hashtable] $Config) Get-Content -LiteralPath (Join-Path $Config.dataRoot 'Updates\status.json') -Raw | ConvertFrom-Json }
function Get-State { param([hashtable] $Config) Get-Content -LiteralPath (Join-Path $Config.dataRoot 'Updates\state.json') -Raw | ConvertFrom-Json }
function Get-Ready { param([hashtable] $Config) $p = Join-Path $Config.dataRoot 'state\windows-update.ready.json'; if (Test-Path -LiteralPath $p) { Get-Content -LiteralPath $p -Raw | ConvertFrom-Json } else { $null } }
function Get-Reasons { param($Searches) (@($Searches) | ForEach-Object { $_.reason }) -join ',' }
function Set-Finalize { param([hashtable] $Config) $d = Join-Path $Config.dataRoot 'state'; New-Item -ItemType Directory -Path $d -Force | Out-Null; Set-Content -LiteralPath (Join-Path $d 'finalize-requested.json') -Value ('{ "requestedUtc": "' + $script:Sim.Now.ToString('o') + '", "by": "orchestrator", "reason": "applications, Office and settings are final" }') }
function New-UntilConfig { param([hashtable] $Overrides = @{}) $o = @{ lifecycle = 'untilFinalization'; recheckIntervalHours = 3; restartOwner = 'orchestrator'; drivers = 'resolveMissing'; optionalUpdates = 'install' }; foreach ($k in $Overrides.Keys) { $o[$k] = $Overrides[$k] }; New-TestConfig $o }

$tests = [ordered]@{}

# ------------------------------------------------------------------------------------------------
# resolveMissing
# ------------------------------------------------------------------------------------------------

$tests['resolveMissing: GPU on the Basic Display Adapter, Code 28 SM Bus and memory controller and an unknown device get drivers (optional ones too), in priority order, before normal updates'] = {
    Reset-Sim (Get-Deployment5Updates)
    Set-Deployment5Devices
    # optionalUpdates=skip: optional drivers are still allowed for devices that need them.
    $c = New-TestConfig @{ drivers = 'resolveMissing'; optionalUpdates = 'skip' }
    $o = Invoke-Boots $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'outcome'
    $b = @($script:Sim.InstallBatches | ForEach-Object { (@($_) | Sort-Object) -join '+' })
    Assert-Equal ($b -join ' | ') 'KB4052623 | KB9100001 | KB9100003 | KB9100002 | KB9100004 | KB5007651' 'pass A, then pass M (display, then system in the order offered, then other), then pass B'
    $r = Get-Result $c
    Assert-Equal (@($r.passes | ForEach-Object { $_.pass }) -join '') 'AMBD' 'pass history'
    Assert-Equal "$($r.counts.installedDrivers) $($r.counts.drivers)" '4 4' 'four drivers installed'
    $d = @($r.drivers | Where-Object { $_.title -like '*KB9100001*' })[0]
    Assert-True ($d) 'display driver recorded'
    $inst = @($r.installed | Where-Object { $_.kbs[0] -eq 'KB9100001' })[0]
    Assert-Equal "$($inst.match.need) $($inst.match.group) $($inst.match.device)" 'generic display Microsoft Basic Display Adapter' 'installed for the generic display adapter'
    $sk = @{}
    foreach ($s in @($r.skipped)) { $sk[$s.kbs[0]] = $s.reason }
    Assert-Equal $sk['KB9100005'] 'excluded: policy resolveMissing (device has a working driver)' 'working network adapter keeps its driver'
    Assert-True ($sk['KB9100006'] -like 'excluded: policy resolveMissing (no present device*absent hardware are never installed)') "absent hardware never selected: $($sk['KB9100006'])"
    Assert-True ($sk['KB9100007'] -like 'excluded: policy resolveMissing (no present device*') 'a device that is not present is never selected'
    $net = @($r.skipped | Where-Object { $_.kbs[0] -eq 'KB9100005' })[0]
    Assert-Equal $net.match.device 'Intel Ethernet Connection I219-V' 'exclusion recorded with its device'
    Assert-Equal (@($script:Sim.Updates | Where-Object { $_.Kbs[0] -in 'KB9100005', 'KB9100006', 'KB9100007' -and $_.InstallCalls -gt 0 }).Count) 0 'excluded drivers never installed'
    # The ready marker: after pass A and pass M, before pass B; it counts the drivers and what is still missing.
    $m = Get-Ready $c
    Assert-Equal "$($m.reason) $($m.driversInstalled) $($m.devicesStillMissing) $($m.degraded)" 'prerequisites and missing drivers handled 4 1 False' 'ready marker'
    Assert-Equal "$($r.hardware.state) $($r.hardware.devicesNeedingDrivers) $($r.hardware.devices[0].name)" 'DevicesStillNeedDrivers 1 Base System Device' 'an empty driver search is not complete hardware health'
    Assert-True (-not (@($r.hardware.devices | Where-Object { $_.name -like 'Unknown USB Device*' }).Count)) 'a USB descriptor failure is hardware, not a missing driver'
    Assert-Equal (@($r.driverDecisions).Count) 7 'every offered driver has a recorded decision'
}

$tests['resolveMissing: the search keeps drivers (no Type=Software); exclude adds it'] = {
    $script:Criteria = @()
    $u = New-SimDriver KB9200001 'PCI\VEN_10DE&DEV_1B80' 'Display'
    Assert-True ((Get-WduSkipReason $u @{ drivers = 'exclude'; optionalUpdates = 'install'; excludedKbs = @(); maxAttemptsPerUpdate = 3 } (New-WduState)) -eq 'driver (policy: exclude)') 'exclude skips drivers'
    $src = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\..\src\engine\windows-update\scripts\WindowsUpdateEngine.ps1') -Raw
    Assert-True ($src -match [regex]::Escape("if (`$Config.drivers -eq 'exclude') { `$criteria += `" and Type='Software'`" }")) 'only exclude narrows the search to software'
}

$tests['resolveMissing: device inventory unavailable: no driver is installed, the reason says why; updates still install'] = {
    Reset-Sim @((New-SimUpdate KB9300001), (New-SimDriver KB9300002 'PCI\VEN_10DE&DEV_1B80' 'Display'))
    $script:Sim.PnpUnavailable = $true
    $c = New-TestConfig @{ drivers = 'resolveMissing' }
    $o = Invoke-Boots $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'outcome'
    $r = Get-Result $c
    Assert-Equal "$($r.counts.installed) $($r.skipped[0].reason)" '1 excluded: policy resolveMissing (the device inventory could not be read)' 'driver excluded with the reason'
    Assert-Equal $r.hardware.state 'InventoryUnavailable' 'device health is unknown, not healthy'
}

$tests['include: every applicable driver, optional ones included even with optional updates skipped'] = {
    Reset-Sim (Get-Deployment5Updates)
    Set-Deployment5Devices
    $c = New-TestConfig @{ drivers = 'include'; optionalUpdates = 'skip' }
    $o = Invoke-Boots $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'outcome'
    Assert-Equal (Get-Result $c).counts.installedDrivers 7 'all seven offered drivers'
    # Needed drivers still go first (pass M), the others in pass C.
    $b = @($script:Sim.InstallBatches | ForEach-Object { (@($_) | Sort-Object) -join '+' })
    Assert-Equal ($b[1..4] -join ' | ') 'KB9100001 | KB9100003 | KB9100002 | KB9100004' 'missing drivers first'
}

$tests['exclude: Windows native behaviour, no driver searched or installed; the ready marker is still written'] = {
    Reset-Sim (Get-Deployment5Updates)
    Set-Deployment5Devices
    $c = New-TestConfig @{ drivers = 'exclude' }
    $o = Invoke-Boots $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'outcome'
    Assert-Equal (Get-Result $c).counts.installedDrivers 0 'no drivers'
    $m = Get-Ready $c
    Assert-Equal "$($m.driversInstalled) $($m.devicesStillMissing)" '0 5' 'marker reports the devices still missing drivers'
}

# ------------------------------------------------------------------------------------------------
# untilFinalization
# ------------------------------------------------------------------------------------------------

$tests['untilFinalization: empty first search -> Monitoring (not final) with the ready marker; a run before the next search only writes a heartbeat; updates after a restart are installed'] = {
    Reset-Sim @((New-SimUpdate KB9400001 'ok' -AppearsAfterReboot 1))
    $c = New-UntilConfig
    Assert-Equal (Invoke-WduMain $c) 'Monitoring' 'empty first search: monitoring, not final'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $c.dataRoot 'Updates\result.json'))) 'no result.json before a final state'
    Assert-True (-not $script:Sim.TaskRemoved) 'task kept'
    Assert-Equal (Get-Ready $c).reason 'prerequisites and missing drivers handled' 'ready marker in untilFinalization'
    $s = Get-Status $c
    Assert-Equal "$($s.phase) $($s.lifecycle) $($s.finalVerification)" 'Monitoring Monitoring NotStarted' 'status'
    Assert-True ($s.currentActivity -like 'No additional applicable updates were found during this search*') "wording: $($s.currentActivity)"
    Assert-True ($s.currentActivity -notmatch 'No applicable updates remain|nothing can') 'never claims nothing can become applicable'
    Assert-Equal ([DateTime]::Parse($s.nextSearchUtc).ToUniversalTime() - [DateTime]::Parse($s.lastSearchUtc).ToUniversalTime()).TotalHours 3 'next search in recheckIntervalHours'
    foreach ($f in 'lastSuccessfulSearchUtc', 'lastProgressUtc', 'heartbeatUtc', 'counts', 'pendingRestart', 'searches') { Assert-True ($s.PSObject.Properties.Name -contains $f) "status has $f" }
    # The hourly trigger an hour later: no search, a heartbeat only.
    $n = $script:Sim.Searches
    $script:Sim.Now = $script:Sim.Now.AddHours(1)
    Assert-Equal (Invoke-WduMain $c) 'Monitoring' 'heartbeat run'
    Assert-Equal $script:Sim.Searches $n 'no Windows Update search before nextSearchUtc'
    Assert-Equal (Get-Status $c).heartbeatUtc $script:Sim.Now.ToString('o') 'heartbeat written'
    # A restart (by anyone): the next run searches again and installs what became applicable.
    $script:Sim.Boots++
    Assert-Equal (Invoke-WduMain $c) 'Monitoring' 'installed, then monitoring again'
    Assert-Equal $script:Sim.Updates[0].InstallCalls 1 'installed after the restart'
    $st = Get-State $c
    Assert-Equal (Get-Reasons $st.searches) 'initial,afterRestart,afterInstall' 'search records'
    Assert-Equal "$($st.searches[1].found) $($st.searches[1].installed) $($st.searches[2].found)" '1 1 0' 'search record counts'
}

$tests['untilFinalization: an optional driver that appears later is found by a scheduled search; a new problem device triggers an afterDriverChange search'] = {
    Reset-Sim @()
    $script:Sim.Pnp = @((New-SimDevice 'Microsoft Basic Display Adapter' 'Display' 0 'PCI\VEN_10DE&DEV_1B80' -Service 'BasicDisplay' -Manufacturer '(Standard display types)' -Provider 'Microsoft' -FixedBy 'KB9500001' -FixedName 'NVIDIA GeForce GTX 1080'))
    $c = New-UntilConfig
    Assert-Equal (Invoke-WduMain $c) 'Monitoring' 'nothing offered yet'
    Assert-Equal (Get-Status $c).hardware.state 'DevicesStillNeedDrivers' 'the generic display adapter is reported, not hidden by the empty search'
    $script:Sim.Updates = @((New-SimDriver KB9500001 'PCI\VEN_10DE&DEV_1B80' 'Display' -Optional))
    $script:Sim.Now = $script:Sim.Now.AddHours(1)
    Assert-Equal (Invoke-WduMain $c) 'Monitoring' 'before the interval: heartbeat'
    Assert-Equal $script:Sim.Updates[0].InstallCalls 0 'not searched yet'
    $script:Sim.Now = $script:Sim.Now.AddHours(2)
    Assert-Equal (Invoke-WduMain $c) 'Monitoring' 'scheduled search installs it'
    Assert-Equal $script:Sim.Updates[0].InstallCalls 1 'optional display driver installed'
    $st = Get-State $c
    Assert-Equal (Get-Reasons $st.searches) 'initial,scheduled,afterDriverChange' 'a driver installation is followed by an afterDriverChange search'
    Assert-Equal $st.devices.count 0 'no device needs a driver any more'
    # A device appears with a problem before the next scheduled search: searched at once.
    $script:Sim.Pnp += (New-SimDevice 'Multimedia Audio Controller' '' 28 'HDAUDIO\FUNC_01&VEN_10EC&DEV_0887' -Service '' -Manufacturer '' -Provider '' -FixedBy 'KB9500002')
    $script:Sim.Updates += (New-SimDriver KB9500002 'HDAUDIO\FUNC_01&VEN_10EC&DEV_0887' 'MEDIA' -Optional)
    $script:Sim.Now = $script:Sim.Now.AddHours(1)
    Assert-Equal (Invoke-WduMain $c) 'Monitoring' 'device change'
    Assert-Equal $script:Sim.Updates[1].InstallCalls 1 'audio driver installed'
    Assert-True ((Get-Reasons (Get-State $c).searches) -like 'initial,scheduled,afterDriverChange,afterDriverChange*') 'device change search recorded'
}

$tests['untilFinalization: a failing update becomes unresolved after its attempts; scheduled searches continue without new attempts'] = {
    Reset-Sim @((New-SimUpdate KB9600001 'fail'), (New-SimUpdate KB9600002 'ok' -AppearsAfterReboot 1))
    $c = New-UntilConfig @{ maxAttemptsPerUpdate = 2; resetComponentsOnce = $false }
    Assert-Equal (Invoke-WduMain $c) 'Monitoring' 'monitoring after giving up'
    Assert-Equal $script:Sim.Updates[0].InstallCalls 2 'two attempts'
    $s = Get-Status $c
    Assert-Equal "$($s.counts.unresolved) $($s.counts.failed)" '1 0' 'unresolved, not failed-and-retrying'
    $n = $script:Sim.Searches
    foreach ($h in 1..2) { $script:Sim.Now = $script:Sim.Now.AddHours(3); Assert-Equal (Invoke-WduMain $c) 'Monitoring' "scheduled search $h" }
    Assert-Equal $script:Sim.Searches ($n + 2) 'searches continue'
    Assert-Equal $script:Sim.Updates[0].InstallCalls 2 'a successful search never uses up or renews attempts'
    $script:Sim.Boots++
    Assert-Equal (Invoke-WduMain $c) 'Monitoring' 'after a restart'
    Assert-Equal $script:Sim.Updates[1].InstallCalls 1 'the unresolved update does not block other updates'
    Set-Finalize $c
    $o = Invoke-Boots $c
    Assert-Equal $o[-1] 'Finished:CompletedWithFailures' 'final result'
    $r = Get-Result $c
    Assert-Equal "$($r.counts.unresolved) $($r.lifecycle) $($r.finalVerification) $($r.finalization.status)" '1 CompletedWithWarnings Completed Completed' 'result'
}

$tests['untilFinalization: transient search errors back off (bounded) and never use update attempts'] = {
    Reset-Sim @((New-SimUpdate KB9700001 'ok' -AppearsAfterReboot 1))
    $c = New-UntilConfig
    Assert-Equal (Invoke-WduMain $c) 'Monitoring' 'monitoring'
    $script:Sim.Now = $script:Sim.Now.AddHours(3)
    $script:Sim.ScanThrows = 3
    $script:Sim.ScanHResult = -2145107924   # 0x8024402C WU_E_PT_WINHTTP_NAME_NOT_RESOLVED
    $t0 = $script:Sim.Now
    Assert-Equal (Invoke-WduMain $c) 'Monitoring' 'not final after failing searches'
    $st = Get-State $c
    Assert-Equal $st.searchFailureRuns 1 'one failing run'
    $next = [DateTime]::Parse($st.nextSearchUtc).ToUniversalTime()
    Assert-True (($next - $script:Sim.Now).TotalMinutes -le 15.1 -and ($next - $script:Sim.Now).TotalMinutes -ge 14.9) "backoff 15 min: $next"
    Assert-True (@($st.searches | Where-Object { $_.error }).Count -eq 3) 'failed searches recorded with their error'
    $n = $script:Sim.Searches
    $script:Sim.Now = $script:Sim.Now.AddMinutes(5)
    Assert-Equal (Invoke-WduMain $c) 'Monitoring' 'within the backoff: heartbeat'
    Assert-Equal $script:Sim.Searches $n 'no search during the backoff'
    $script:Sim.Boots++
    $script:Sim.Now = $script:Sim.Now.AddMinutes(15)
    Assert-Equal (Invoke-WduMain $c) 'Monitoring' 'searches again and installs'
    Assert-Equal $script:Sim.Updates[0].InstallCalls 1 'installed'
    Assert-Equal (Get-State $c).searchFailureRuns 0 'reset after a successful search'
    $a = (Get-State $c).attempts.'id-KB9700001'
    Assert-Equal $a.count 1 'only the installation used an attempt'
}

$tests['untilFinalization: finalize signal -> final search, remaining updates, restart request, search after the restart, final result, marker, task removed'] = {
    Reset-Sim @()
    $c = New-UntilConfig
    Assert-Equal (Invoke-WduMain $c) 'Monitoring' 'monitoring'
    $script:Sim.Updates = @((New-SimUpdate KB9800001 'ok-reboot'))
    $script:Sim.Now = $script:Sim.Now.AddMinutes(30)
    Set-Finalize $c
    Assert-Equal (Invoke-WduMain $c) 'WaitingForRestart' 'final search installs and requests a restart'
    $s = Get-Status $c
    Assert-Equal "$($s.phase) $($s.lifecycle) $($s.pendingRestart) $($s.finalVerification)" 'WaitingForRestart RestartRequired True Running' 'status while waiting'
    Assert-True (-not $script:Sim.RebootRequested) 'the engine never calls shutdown itself'
    $script:Sim.Boots++; $script:Sim.RebootPending = $false
    $o = Invoke-Boots $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'final'
    $r = Get-Result $c
    Assert-Equal (Get-Reasons $r.searches) 'initial,final,afterRestart,afterRestart,final,final' 'final search, after the restart, confirmation and after the Settings refresh'
    Assert-Equal "$($r.finalization.status) $($r.finalization.by) $($r.finalVerification) $($r.lifecycle) $($r.reboots)" 'Completed orchestrator Completed Completed 1' 'finalization recorded'
    Assert-True (Test-Marker $c) 'done marker'
    Assert-True $script:Sim.TaskRemoved 'task removed'
}

$tests['untilFinalization: without a finalize signal the engine finalizes itself after maxMonitoringHours'] = {
    Reset-Sim @()
    $c = New-UntilConfig @{ maxMonitoringHours = 24 }
    Assert-Equal (Invoke-WduMain $c) 'Monitoring' 'monitoring'
    $o = @()
    for ($h = 0; $h -lt 12 -and $o[-1] -notlike 'Finished:*'; $h++) { $script:Sim.Now = $script:Sim.Now.AddHours(3); $o += Invoke-WduMain $c }
    Assert-Equal ($o -join ',') 'Monitoring,Monitoring,Monitoring,Monitoring,Monitoring,Monitoring,Monitoring,Finished:Succeeded' 'monitoring until the limit, then finalized'
    $r = Get-Result $c
    Assert-Equal $r.finalization.by 'engine' 'by the engine'
    Assert-True ($r.finalization.reason -like '*maxMonitoringHours*') 'reason'
}

$tests['untilFinalization: maxRuntimeHours bounds active installation time, not monitoring'] = {
    Reset-Sim @()
    $c = New-UntilConfig @{ maxRuntimeHours = 1 }
    Assert-Equal (Invoke-WduMain $c) 'Monitoring' 'monitoring'
    for ($h = 0; $h -lt 5; $h++) { $script:Sim.Now = $script:Sim.Now.AddHours(3); Assert-Equal (Invoke-WduMain $c) 'Monitoring' "still monitoring after $(3 * ($h + 1)) h" }
    Assert-True ((Get-State $c).activeSeconds -lt 3600) 'monitoring is not active time'
}

$tests['restartOwner=orchestrator: the state is saved, the restart request written and the engine waits; it continues in the next boot'] = {
    Reset-Sim @((New-SimUpdate KB9900001 'ok-reboot'), (New-SimUpdate KB9900002 'ok' -AppearsAfterReboot 1))
    $c = New-UntilConfig
    Assert-Equal (Invoke-WduMain $c) 'WaitingForRestart' 'restart requested'
    Assert-True (-not $script:Sim.RebootRequested) 'shutdown.exe is not called'
    $req = Get-Content -LiteralPath (Join-Path $c.dataRoot 'state\restart-requests\windowsUpdate.json') -Raw | ConvertFrom-Json
    Assert-Equal "$($req.owner) $($req.bootTimeUtc) $($req.resume)" 'windowsUpdate boot-0 search' 'request'
    Assert-True ($req.reason -like '*require a restart*') 'reason'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $c.dataRoot 'state\restart-pending.json'))) 'no restart scheduled by the engine'
    Assert-Equal (Get-State $c).pendingRestart.owner 'windowsUpdate' 'state saved with the request'
    $n = $script:Sim.Searches
    $script:Sim.Now = $script:Sim.Now.AddHours(1)
    Assert-Equal (Invoke-WduMain $c) 'WaitingForRestart' 'same boot: still waiting'
    Assert-Equal $script:Sim.Searches $n 'no search while waiting'
    $script:Sim.Boots++; $script:Sim.RebootPending = $false
    Assert-Equal (Invoke-WduMain $c) 'Monitoring' 'continues after the restart'
    Assert-Equal $script:Sim.Updates[1].InstallCalls 1 'follow-up update installed'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $c.dataRoot 'state\restart-requests\windowsUpdate.json'))) 'the previous boot''s request is removed'
    $st = Get-State $c
    Assert-Equal "$($st.reboots) $($st.searches[1].reason) $($st.searches[0].restartRequired)" '1 afterRestart True' 'restart counted, search after it recorded'
}

$tests['singleRun keeps restarting itself (no restartOwner) and finishes as before; the ready marker is written'] = {
    Reset-Sim @((New-SimUpdate KB9910001 'ok-reboot'), (New-SimUpdate KB9910002 'ok' -AppearsAfterReboot 1))
    $c = New-TestConfig
    $o = Invoke-Boots $c
    Assert-Equal ($o -join ',') 'Rebooting,Finished:Succeeded' 'outcomes'
    Assert-Equal $script:Sim.OrchestratorRestarts 0 'no orchestrator restart'
    Assert-True ((Get-Ready $c)) 'ready marker in singleRun'
    $r = Get-Result $c
    Assert-Equal "$($r.lifecycleMode) $($r.lifecycle)" 'singleRun Completed' 'lifecycle in the result'
    Assert-Equal (Get-Reasons $r.searches) 'initial,afterRestart,afterInstall,afterInstall,final,final' 'search records in singleRun'
}

$tests['install lock: searches and downloads never hold it; installation waits for it per batch'] = {
    Reset-Sim @((New-SimUpdate KB9920001 'ok'))
    $c = New-UntilConfig
    $held = Enter-WdbInstallLock $c.dataRoot 'Applications' 0
    try {
        Assert-Equal (Invoke-WduMain $c) 'WaitingForLock' 'waits for the lock to install'
        Assert-Equal (@($script:Sim.DownloadCalls).Count) 1 'downloaded while the application engine held the lock'
        Assert-Equal $script:Sim.Updates[0].InstallCalls 0 'not installed while locked'
        Assert-Equal (Get-Status $c).lifecycle 'WaitingForLock' 'lifecycle'
    } finally { Exit-WdbInstallLock $held }
    # The lock is free during searches and downloads (another engine could take it).
    $script:LockFreeDuring = @()
    function Get-WduAvailableUpdates { param([hashtable] $Config) $l = Enter-WdbInstallLock $c.dataRoot 'Applications' 0; $script:LockFreeDuring += [bool] $l; Exit-WdbInstallLock $l; $script:Sim.Searches++; , @($script:Sim.Updates | Where-Object { -not $_.Installed }) }
    Assert-Equal (Invoke-WduMain $c) 'Monitoring' 'installed once the lock is free'
    Assert-True (@($script:LockFreeDuring | Where-Object { -not $_ }).Count -eq 0 -and @($script:LockFreeDuring).Count -ge 2) 'lock free during every search'
}

$tests['ready marker: written (degraded) when offline, so applications never wait for a stage that cannot search'] = {
    Reset-Sim @((New-SimUpdate KB9930001)) -Online $false
    $c = New-UntilConfig @{ networkWaitMinutes = 1 }
    Assert-Equal (Invoke-WduMain $c) 'WaitingForNetwork' 'offline'
    $m = Get-Ready $c
    Assert-True ($m.reason -like 'offline:*' -and $m.degraded) "marker: $($m.reason)"
}

$tests['Scan mode lists the device each driver is for and the devices still needing a driver'] = {
    Reset-Sim (Get-Deployment5Updates)
    Set-Deployment5Devices
    $c = New-TestConfig @{ drivers = 'resolveMissing' }
    foreach ($k in @($script:ConfigDefaults.Keys)) { if (-not $c.ContainsKey($k)) { $c[$k] = $script:ConfigDefaults[$k] } }
    $s = Invoke-WduScan $c
    $gpu = @($s.Updates | Where-Object { $_.KB -eq 'KB9100001' })[0]
    Assert-Equal "$($gpu.Action) $($gpu.Pass)" 'Install M' 'GPU driver in pass M'
    Assert-True ($gpu.Reason -like '*Microsoft Basic Display Adapter*') 'device named'
    Assert-Equal (@($s.DevicesNeedingDrivers).Count) 5 'devices needing a driver listed'
}

$tests['recovery: a RetryDrivers run (Invoke-WindowsUpdateRetry.ps1 configuration) resolves missing drivers incl. optional ones, in its own folder with "recovery" search records; the deployment results and ready marker are untouched'] = {
    . (Join-Path $PSScriptRoot '..\..\src\engine\windows-update\scripts\Invoke-WindowsUpdateRetry.ps1')
    Reset-Sim (Get-Deployment5Updates)
    Set-Deployment5Devices
    $c = New-TestConfig
    $orig = Join-Path $c.dataRoot 'Updates'
    New-Item -ItemType Directory -Path $orig -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $orig 'result.json') -Value '{ "status": "Succeeded", "engineVersion": "2.3.0", "installed": [], "failed": [] }'
    Set-Content -LiteralPath (Join-Path $orig 'config.json') -Value '{ "drivers": "exclude", "optionalUpdates": "install", "featureUpdates": "skip" }'
    $before = Get-Content -LiteralPath (Join-Path $orig 'result.json') -Raw
    $run = New-WurRunConfig $c.dataRoot 'drivers' 'r1'
    foreach ($k in $run.Keys) { if ($k -notin 'mutexName', 'taskPath') { $c[$k] = $run[$k] } }
    $o = Invoke-Boots $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'outcome'
    $r = Get-Content -LiteralPath (Join-Path $c.dataRoot 'UpdateRetry\r1\result.json') -Raw | ConvertFrom-Json
    Assert-Equal "$($r.policy.drivers) $($r.counts.installedDrivers)" 'resolveMissing 4' 'drivers for the devices that need one (optional ones included)'
    Assert-Equal ((@($r.searches) | ForEach-Object { $_.reason } | Select-Object -Unique) -join ',') 'recovery' 'every search record is tagged recovery'
    Assert-Equal (Get-Content -LiteralPath (Join-Path $orig 'result.json') -Raw) $before 'the deployment result is untouched'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $c.dataRoot 'state\windows-update.ready.json'))) 'a retry never writes the deployment ready marker'
    Assert-True (Test-Path -LiteralPath (Join-Path $c.dataRoot 'state\windows-update-retry.done')) 'its own marker'
}

$tests['resolveMissing: a working inbox storage controller (Standard SATA AHCI) is never replaced; one with a problem code is resolved (lead decision)'] = {
    $ahci = New-SimDevice 'Standard SATA AHCI Controller' 'HDC' 0 'PCI\VEN_8086&DEV_A102' -Service 'storahci' -Manufacturer '(Standard SATA AHCI controller)' -Provider 'Microsoft'
    Assert-Equal (Get-WduDeviceNeed $ahci).need '' 'working inbox AHCI driver kept'
    $broken = New-SimDevice 'SATA Controller' 'HDC' 28 'PCI\VEN_8086&DEV_A102'
    Assert-Equal (Get-WduDeviceNeed $broken).need 'problem' 'Code 28 storage controller resolved'
    $vga = New-SimDevice 'Microsoft Basic Display Adapter' 'Display' 0 'PCI\VEN_10DE&DEV_1B80' -Service 'BasicDisplay' -Manufacturer '(Standard display types)' -Provider 'Microsoft'
    Assert-Equal (Get-WduDeviceNeed $vga).need 'generic' 'generic display still resolved'
}

# ------------------------------------------------------------------------------------------------
# Integration review fixes: bounded restart waits, declined restarts, boot tolerance, lock fairness
# ------------------------------------------------------------------------------------------------

$tests['boot times are compared as dates with 240 s tolerance (clock corrections after boot), not as strings'] = {
    Assert-True (Test-WduSameBoot '2026-12-04T01:57:00Z' '2026-12-04T01:59:30Z') '150 s apart: the same boot'
    Assert-True (Test-WduSameBoot '2026-12-04T01:57:00Z' '2026-12-04T01:57:00.0000000Z') 'the orchestrator''s o format matches'
    Assert-True (-not (Test-WduSameBoot '2026-12-04T01:57:00Z' '2026-12-04T02:02:01Z')) '301 s apart: another boot'
    Assert-True ((Test-WduSameBoot 'boot-1' 'boot-1') -and -not (Test-WduSameBoot 'boot-1' 'boot-2') -and -not (Test-WduSameBoot '' 'boot-1')) 'non-dates compared as text'
}

$tests['restart request not honoured within 120 min: the engine stops waiting, verifies without the restart and reports RestartRequired (never restarts itself)'] = {
    Reset-Sim @((New-SimUpdate KB9940001 'ok-reboot'), (New-SimUpdate KB9940002 'ok' -AppearsAfterReboot 1))
    $c = New-UntilConfig
    Assert-Equal (Invoke-WduMain $c) 'WaitingForRestart' 'restart requested'
    $script:Sim.Now = $script:Sim.Now.AddMinutes(119)
    Assert-Equal (Invoke-WduMain $c) 'WaitingForRestart' 'still waiting before the limit'
    $script:Sim.Now = $script:Sim.Now.AddMinutes(2)
    Assert-Equal (Invoke-WduMain $c) 'Finished:CompletedWithFollowUp' 'finished without the restart'
    Assert-True (-not $script:Sim.RebootRequested) 'no self-restart'
    $r = Get-Result $c
    Assert-Equal "$($r.updateState) $($r.lifecycle) $($r.finalVerification)" 'RestartRequired CompletedWithWarnings Completed' 'result'
    Assert-True ($r.restartRequired.reason -like '*did not happen within 120 min*') "reason: $($r.restartRequired.reason)"
    Assert-Equal $r.searches[-1].reason 'final' 'a final search ran'
    Assert-True ((Test-Marker $c) -and $script:Sim.TaskRemoved) 'final: marker written, task removed'
    Assert-True (Test-Path -LiteralPath (Join-Path $c.dataRoot 'state\restart-requests\windowsUpdate.json')) 'the request stays for the orchestrator'
}

$tests['restart-declined.json of this boot ends the wait at once; one from an earlier boot is ignored'] = {
    Reset-Sim @((New-SimUpdate KB9950001 'ok-reboot'))
    $c = New-UntilConfig
    Assert-Equal (Invoke-WduMain $c) 'WaitingForRestart' 'restart requested'
    $d = Join-Path $c.dataRoot 'state\restart-declined.json'
    Set-Content -LiteralPath $d -Value '{ "declinedUtc": "2026-10-19T12:10:00Z", "bootTimeUtc": "boot-7", "reason": "an earlier boot" }'
    $script:Sim.Now = $script:Sim.Now.AddMinutes(10)
    Assert-Equal (Invoke-WduMain $c) 'WaitingForRestart' 'declined in another boot: still waiting'
    Set-Content -LiteralPath $d -Value '{ "declinedUtc": "2026-10-19T12:20:00Z", "bootTimeUtc": "boot-0", "reason": "restart limit reached" }'
    Assert-Equal (Invoke-WduMain $c) 'Finished:CompletedWithFollowUp' 'declined in this boot: finished'
    $r = Get-Result $c
    Assert-Equal $r.updateState 'RestartRequired' 'RestartRequired reported'
    Assert-True ($r.restartRequired.reason -like '*declined further restarts (restart limit reached)*') "reason: $($r.restartRequired.reason)"
    Assert-True (-not $script:Sim.RebootRequested) 'no self-restart'
}

$tests['finalize signal while waiting for a restart: finalization is recorded at once and the wait is bounded at 30 min'] = {
    Reset-Sim @()
    $c = New-UntilConfig
    Assert-Equal (Invoke-WduMain $c) 'Monitoring' 'monitoring'
    $script:Sim.Updates = @((New-SimUpdate KB9960001 'ok-reboot'))
    $script:Sim.Now = $script:Sim.Now.AddHours(3)
    Assert-Equal (Invoke-WduMain $c) 'WaitingForRestart' 'scheduled search installs, restart requested'
    Set-Finalize $c
    $script:Sim.Now = $script:Sim.Now.AddMinutes(10)
    Assert-Equal (Invoke-WduMain $c) 'WaitingForRestart' 'waits for the restart a little longer'
    Assert-Equal "$((Get-State $c).finalization.status) $((Get-Status $c).finalVerification)" 'Running Running' 'finalization recorded while waiting'
    $script:Sim.Now = $script:Sim.Now.AddMinutes(25)
    Assert-Equal (Invoke-WduMain $c) 'Finished:CompletedWithFollowUp' 'finalized without the restart'
    $r = Get-Result $c
    Assert-Equal "$($r.updateState) $($r.finalization.status)" 'RestartRequired Completed' 'result'
}

$tests['install lock: the wait is announced in state\install-lock.waiting\windowsUpdate.json, removed afterwards, and not counted as active time'] = {
    Reset-Sim @()
    $c = New-UntilConfig
    Assert-Equal (Invoke-WduMain $c) 'Monitoring' 'monitoring'
    $before = [double] (Get-State $c).activeSeconds
    $script:Sim.Updates = @((New-SimUpdate KB9970001 'ok'))
    $script:Sim.Now = $script:Sim.Now.AddHours(3)
    $script:SeenWaiting = @()
    $waitFile = Join-Path $c.dataRoot 'state\install-lock.waiting\windowsUpdate.json'
    function Wait-WdbLockPoll { $script:Sim.LockPolls++; $script:Sim.Now = $script:Sim.Now.AddSeconds(5); if (Test-Path -LiteralPath $waitFile) { $script:SeenWaiting += (Get-Content -LiteralPath $waitFile -Raw | ConvertFrom-Json) } }
    $held = Enter-WdbInstallLock $c.dataRoot 'Applications' 0
    try { Assert-Equal (Invoke-WduMain $c) 'WaitingForLock' 'waited for the lock' } finally { Exit-WdbInstallLock $held }
    Assert-True (@($script:SeenWaiting).Count -ge 12) 'the waiting file existed while polling'
    Assert-Equal "$($script:SeenWaiting[0].owner) $($script:SeenWaiting[0].bootTimeUtc)" 'windowsUpdate boot-0' 'waiting file content'
    Assert-True (-not (Test-Path -LiteralPath $waitFile)) 'removed when the wait ended'
    $added = [double] (Get-State $c).activeSeconds - $before
    Assert-True ($added -lt 30) "a 60 s lock wait is not active time (added $added s)"
    Assert-Equal (Invoke-WduMain $c) 'Monitoring' 'installed once the lock is free'
    Assert-True (-not (Test-Path -LiteralPath $waitFile)) 'no waiting file when the lock was free at once'
}

# ------------------------------------------------------------------------------------------------
# Engine 2.5.0 (deployment 6): cumulative record, bounded Settings refresh, timings. Sanitized
# synthetic fixtures shaped like the sixth deployment: missing chipset drivers and Defender updates in
# the first run, a restart at finalization, then a relaunched stage that installs one newer Defender
# security intelligence update.
# ------------------------------------------------------------------------------------------------

function Get-Deployment6FirstRun {
    @(
        (New-SimUpdate KB9600001 'ok-reboot' -Title 'Missing chipset driver (simulated)'),
        (New-SimUpdate KB9600002 -Title 'Update for Microsoft Defender Antivirus antimalware platform (simulated)' -AppearsAfterReboot 1),
        (New-SimUpdate KB9600003 -Title 'Windows Malicious Software Removal Tool x64 (simulated)' -AppearsAfterReboot 1)
    )
}

$tests['engine 2.5.0 cumulative record: a relaunched stage of the same deployment continues the earlier runs (installed, restarts, passes, searches, ledger)'] = {
    Reset-Sim (Get-Deployment6FirstRun)
    $c = New-UntilConfig
    Set-SimDeployment $c -StageMessage 'Run again: Windows Update offered 1 more update(s) after the stage finished.'
    $o = Invoke-Boots $c
    Assert-Equal $o[-1] 'Monitoring' 'first run monitors after its updates'
    $script:Sim.Now = $script:Sim.Now.AddMinutes(50)
    Set-Finalize $c
    $o = Invoke-Boots $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'first run final'
    $r1 = Get-Result $c
    Assert-Equal "$(@($r1.installed).Count) $($r1.reboots) $($r1.run) $(@($r1.runs).Count)" '3 1 1 1' 'first run: three installed, one restart, one run'
    # The orchestrator's re-check launches the stage again (Install-UpdateEngine.ps1): a newer
    # security intelligence update is offered after the security software.
    $script:Sim.Now = $script:Sim.Now.AddMinutes(20)
    $script:Sim.Updates = @($script:Sim.Updates) + @((New-SimUpdate KB2267602 -Title 'Security Intelligence Update for Microsoft Defender Antivirus - KB2267602 (Version 1.0.2)'))
    Invoke-SimReinstall $c
    $t2 = $script:Sim.Now
    $o = Invoke-Boots $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'second run final'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $c.dataRoot 'Updates\previous-state.json'))) 'previous-state.json consumed once'
    $r = Get-Result $c
    Assert-Equal (@($r.installed | ForEach-Object { "$($_.kbs[0])@$($_.run)" }) -join ',') 'KB9600001@1,KB9600002@1,KB9600003@1,KB2267602@2' 'every update of the deployment with its run'
    Assert-Equal "$($r.counts.installed) $($r.counts.installedThisRun) $($r.counts.runs) $($r.reboots) $($r.run)" '4 1 2 1 2' 'cumulative counts, this run apart'
    Assert-Equal $r.startedUtc $r1.startedUtc 'started when the first run started'
    Assert-Equal ([DateTime] $r.runStartedUtc).ToUniversalTime().ToString('o') $t2.ToString('o') 'this run started at the relaunch'
    Assert-Equal "$($r.runs[0].run) $($r.runs[0].status) $($r.runs[0].installed) $($r.runs[0].reboots)" '1 Succeeded 3 1' 'first run summary'
    Assert-Equal "$($r.runs[1].run) $($r.runs[1].status) $($r.runs[1].installed) $($r.runs[1].trigger.kind) $($r.runs[1].trigger.previousRun)" '2 Succeeded 1 continuation 1' 'second run summary'
    Assert-True ($r.runs[1].trigger.message -like 'Run again: Windows Update offered 1 more update*') 'why it ran again'
    Assert-True ($r.runs[1].installedUpdates[0] -like 'KB2267602 Security Intelligence Update*') 'what the second run installed'
    Assert-Equal "$(@($r.restarts).Count) $($r.restarts[0].run) $($r.restarts[0].number)" '1 1 1' 'restart of the first run kept'
    Assert-Equal (@($r.passes | ForEach-Object { "$($_.pass)$($_.run)" }) -join ',') 'B1,A1,B1,D1,B2,D2' 'passes of both runs'
    $ids = @($r.searches | ForEach-Object { [int] $_.id })
    Assert-Equal (@($ids | Sort-Object -Unique).Count) $ids.Count 'search ids stay unique across runs'
    $s2 = @($r.searches | Where-Object { $_.run -eq 2 })
    Assert-Equal $s2[0].reason 'final' 'the relaunched run starts with the final search'
    Assert-True ($r.ledger.reconciled -and $r.ledger.installed.total -eq 4 -and $r.ledger.discovered -eq 4) "the ledger covers both runs: $($r.ledger | ConvertTo-Json -Compress -Depth 4)"
    Assert-Equal "$($r.timings.perRun[0].initialDelay) $($r.timings.perRun[1].initialDelay)" '60 0' 'no initial delay when a run is continued'
    $log = Get-Content -LiteralPath (Join-Path $c.dataRoot 'Updates\logs\engine.log') -Raw
    Assert-True ($log -match "Continuing this deployment's Windows Update record: run 2 \(earlier runs: 1; installed so far 3, restarts so far 1\)") 'logged'
    Assert-True ($log -match 'FINISHED: Succeeded\. No applicable updates remain\. Installed 4 .*reboots 1\. Over 2 runs of this deployment; this run installed 1') 'final line counts the deployment'
    $st = Get-Status $c
    Assert-Equal "$($st.installed) $($st.reboots) $($st.run)" '4 1 2' 'status counts are cumulative too'
}

$tests['engine 2.5.0 cumulative record: never carried into another deployment, without a deployment identity, or after a failed earlier run without its failures being retried'] = {
    # Another deployment (initialized again): a new record.
    Reset-Sim @((New-SimUpdate KB9610001))
    $c = New-TestConfig
    Set-SimDeployment $c
    Assert-Equal (Invoke-WduMain $c) 'Finished:Succeeded' 'first'
    Set-SimDeployment $c -InitializedUtc '2026-10-20T08:00:00.0000000Z'
    $script:Sim.Updates = @((New-SimUpdate KB9610002))
    Invoke-SimReinstall $c
    Assert-Equal (Invoke-WduMain $c) 'Finished:Succeeded' 'second'
    $r = Get-Result $c
    Assert-Equal "$(@($r.installed).Count) $($r.run) $(@($r.runs).Count) $($r.installed[0].kbs[0])" '1 1 1 KB9610002' 'another deployment: a new record'
    Assert-True ((Get-Content -LiteralPath (Join-Path $c.dataRoot 'Updates\logs\engine.log') -Raw) -match 'belongs to another deployment') 'logged'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $c.dataRoot 'Updates\previous-state.json'))) 'removed'
    # No deployment.json (a manual installation): a new record.
    Reset-Sim @((New-SimUpdate KB9610003))
    $c = New-TestConfig
    Assert-Equal (Invoke-WduMain $c) 'Finished:Succeeded' 'manual first'
    $script:Sim.Updates = @((New-SimUpdate KB9610004))
    Invoke-SimReinstall $c
    Assert-Equal (Invoke-WduMain $c) 'Finished:Succeeded' 'manual second'
    Assert-Equal "$(@((Get-Result $c).installed).Count) $((Get-Result $c).run)" '1 1' 'no identity: nothing carried over'
    # A failed update of the first run is tried again in the continued run; its earlier failure stays in the run summary.
    Reset-Sim @((New-SimUpdate KB9610005 'fail'), (New-SimUpdate KB9610006))
    $c = New-TestConfig @{ maxAttemptsPerUpdate = 1 }
    Set-SimDeployment $c
    Assert-Equal (Invoke-WduMain $c) 'Finished:CompletedWithFailures' 'first run with a failure'
    $script:Sim.Updates[0].Behavior = 'ok'
    Invoke-SimReinstall $c
    Assert-Equal (Invoke-WduMain $c) 'Finished:Succeeded' 'the continued run installs it'
    $r = Get-Result $c
    Assert-Equal (@($r.installed | ForEach-Object { "$($_.kbs[0])@$($_.run)" } | Sort-Object) -join ',') 'KB9610005@2,KB9610006@1' 'installed in the run that installed it'
    Assert-Equal "$($r.runs[0].status) $(@($r.runs[0].failed).Count) $($r.runs[0].failed[0].kbs[0]) $(@($r.earlierRunFailures).Count) $(@($r.failed).Count)" 'CompletedWithFailures 1 KB9610005 0 0' 'the earlier failure is history, not a remaining failure'
}

$tests['engine 2.5.0 Settings refresh: requested without waiting, confirmed during the confirmation search, no fixed 15-minute wait'] = {
    Reset-Sim @((New-SimUpdate KB9620001))
    # Windows needs 45 s for its check: the request was made at the first empty search, so the
    # 60 s confirmation search covers it and the bounded check does not wait at all.
    $script:Sim.OrchestratorDelaySeconds = 45
    $c = New-TestConfig
    Assert-Equal (Invoke-WduMain $c) 'Finished:Succeeded' 'outcome'
    $r = Get-Result $c
    $sr = $r.settingsRefresh
    Assert-Equal "$($sr.status) $($sr.requested) $($sr.requestedWithoutWaiting) $($sr.completed) $($sr.waitedSeconds) $($sr.settingsDisplayVerified)" 'Confirmed True True True 0 False' 'confirmed without waiting'
    Assert-Equal $script:Sim.OrchestratorScans 1 'one request'
    Assert-Equal "$($r.timings.thisRun.settingsRefresh) $($r.timings.thisRun.confirmationWait)" '0 120' 'no time spent on the Settings refresh'
    Assert-Equal "$($r.verificationStatus.wuaVerification) $($r.verificationStatus.settingsRefresh) $($r.verificationStatus.remainingApplicable) $($r.verificationStatus.pendingRestart) $($r.verificationStatus.fullyVerified)" 'Succeeded Confirmed 0 False True' 'fully verified'
    # Windows needs 100 s: the check waits for what is left (40 s), polling every 10 s.
    Reset-Sim @((New-SimUpdate KB9620001))
    $script:Sim.OrchestratorDelaySeconds = 100
    $c = New-TestConfig
    Assert-Equal (Invoke-WduMain $c) 'Finished:Succeeded' 'outcome (slower Windows)'
    $sr = (Get-Result $c).settingsRefresh
    Assert-Equal "$($sr.status) $($sr.waitedSeconds)" 'Confirmed 40' 'bounded polling found the completed check'
}

$tests['engine 2.5.0 Settings refresh: unconfirmed after the bounded wait (3 minutes by default), honest state, never "fully verified"'] = {
    Reset-Sim @((New-SimUpdate KB9630001))
    $script:Sim.OrchestratorCompletes = $false
    $c = New-TestConfig
    Assert-Equal (Invoke-WduMain $c) 'Finished:Succeeded' 'the WUA verification still decides'
    $r = Get-Result $c
    $sr = $r.settingsRefresh
    Assert-Equal "$($sr.status) $($sr.requested) $($sr.completed) $($sr.waitedSeconds) $($sr.boundSeconds)" 'Unconfirmed True False 180 180' 'bounded at 3 minutes (deployment 6 waited 15)'
    Assert-True ($sr.message -like '*did not report a completed check within 3 minutes*') $sr.message
    Assert-Equal $script:Sim.OrchestratorScans 1 'one request'
    Assert-True ([double] $r.timings.thisRun.settingsRefresh -le 180) "at most 3 minutes: $($r.timings.thisRun.settingsRefresh)"
    Assert-Equal $r.updateState 'UpToDate' 'the WUA search found nothing'
    Assert-True ($r.updateStateText -like 'Up to date: the final search found nothing applicable left. Settings > Windows Update did not confirm a check after the last installation (Settings refresh: Unconfirmed)*') $r.updateStateText
    Assert-Equal "$($r.verificationStatus.wuaVerification) $($r.verificationStatus.settingsRefresh) $($r.verificationStatus.fullyVerified)" 'Succeeded Unconfirmed False' 'not fully verified'
    Assert-True ($r.verificationStatus.text -like 'WUA verification succeeded*Settings refresh unconfirmed*remaining applicable updates: 0; restart pending: no. Not fully verified*') $r.verificationStatus.text
}

$tests['engine 2.5.0 Settings refresh: already current (Windows checked after the last installation) needs no request and no wait'] = {
    Reset-Sim @()
    # Nothing installed, and Windows' own check ran after this deployment started.
    $script:Sim.OrchestratorTime = $script:Sim.Now.AddSeconds(30)
    $c = New-TestConfig
    Assert-Equal (Invoke-WduMain $c) 'Finished:Succeeded' 'outcome'
    $r = Get-Result $c
    Assert-Equal "$($r.settingsRefresh.status) $($r.settingsRefresh.requested) $($r.settingsRefresh.completed) $($script:Sim.OrchestratorScans)" 'AlreadyCurrent False True 0' 'no request'
    Assert-Equal "$($r.verificationStatus.settingsRefresh) $($r.verificationStatus.fullyVerified)" 'AlreadyCurrent True' 'counts as current'
    Assert-True ($r.updateStateText -notlike '*did not confirm*') 'nothing to qualify'
    # An older check (before the installation) is not current: a request is made.
    Reset-Sim @((New-SimUpdate KB9640001))
    $script:Sim.OrchestratorTime = $script:Sim.Now.AddSeconds(30)
    $c = New-TestConfig
    [void] (Invoke-WduMain $c)
    Assert-Equal "$((Get-Result $c).settingsRefresh.status) $($script:Sim.OrchestratorScans)" 'Confirmed 1' 'requested after the installation'
}

$tests['engine 2.5.0 timings: searching, downloading, installing, install lock, restarts and idle monitoring are measured per run, per pass and per search'] = {
    Reset-Sim @((New-SimUpdate KB9650001 'ok-reboot'))
    $script:Sim.SearchSeconds = 8; $script:Sim.DownloadSeconds = 20; $script:Sim.InstallSeconds = 30
    $c = New-UntilConfig
    $o = Invoke-Boots $c
    Assert-Equal ($o -join ',') 'WaitingForRestart,Monitoring' 'install, restart, monitoring'
    # 50 minutes of monitoring while the applications install, then finalization with one update
    # that waits 30 s for the install lock held by the application engine.
    $script:Sim.Now = $script:Sim.Now.AddMinutes(50)
    $script:Sim.Updates = @($script:Sim.Updates) + @((New-SimUpdate KB9650002))
    Set-Finalize $c
    function Wait-WdbLockPoll { $script:Sim.LockPolls++; $script:Sim.Now = $script:Sim.Now.AddSeconds(5); if ($script:Sim.LockPolls -ge 6 -and $script:HeldLock) { Exit-WdbInstallLock $script:HeldLock; $script:HeldLock = $null } }
    $script:HeldLock = Enter-WdbInstallLock $c.dataRoot 'Applications' 0
    try { $o = Invoke-Boots $c } finally { if ($script:HeldLock) { Exit-WdbInstallLock $script:HeldLock } }
    Assert-Equal $o[-1] 'Finished:Succeeded' 'final'
    $r = Get-Result $c
    $t = $r.timings.thisRun
    Assert-Equal "$($t.downloading) $($t.installing) $($t.restarts) $($t.monitoringIdle) $($t.initialDelay)" '40 60 300 3000 60' 'download, install, restart (request to resume), idle monitoring, initial delay'
    Assert-True ([double] $t.waitingForLock -ge 30) "install lock wait measured: $($t.waitingForLock)"
    Assert-Equal $t.searching ((@($r.searches) | Measure-Object -Property durationSeconds -Sum).Sum) 'searching = the search durations'
    Assert-Equal "$($r.searches[0].durationSeconds) $($r.timings.searches.longestSeconds)" '8 8' 'per search'
    Assert-True ($null -ne $t.wallClock -and [double] $t.unaccounted -ge 0) 'wall clock and unaccounted'
    # Pass B before the restart, and pass B again at finalization.
    $pb = @($r.timings.perPass | Where-Object { $_.pass -eq 'B' })
    Assert-Equal "$($pb.Count) $($pb[0].downloadSeconds) $($pb[0].installSeconds) $($pb[1].downloadSeconds) $($pb[1].installSeconds)" '2 20 30 20 30' 'per pass'
    Assert-True ([double] $pb[1].lockWaitSeconds -ge 30 -and [double] $pb[0].lockWaitSeconds -eq 0) 'lock wait in its pass'
    Assert-Equal "$($r.restarts[0].seconds)" '300' 'the restart record has its duration'
    Assert-Equal "$($r.timings.total.restarts) $(@($r.timings.perRun).Count)" '300 1' 'totals'
    $log = Get-Content -LiteralPath (Join-Path $c.dataRoot 'Updates\logs\engine.log') -Raw
    Assert-True ($log -match 'TIME \(this run, s\): searching \d') 'logged'
}

foreach ($name in $tests.Keys) {
    try { & $tests[$name]; $script:Passed++; Write-Output "  ok    $name" }
    catch { $script:Failures++; Write-Output "  FAIL  $name`n        $($_.Exception.Message)`n        $($_.InvocationInfo.PositionMessage -replace "`n", "`n        ")" }
}
Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Filter 'wdu-test-*' -Directory -ErrorAction SilentlyContinue | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
Write-Output "$($script:Passed) passed, $($script:Failures) failed"
if ($script:Failures -gt 0) { exit 1 }
exit 0
