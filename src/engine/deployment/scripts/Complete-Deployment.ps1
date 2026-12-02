#Requires -Version 5.1
<#
.SYNOPSIS
    Writes the final deployment report and cleans up the deployment monitor.

.DESCRIPTION
    Called by DeploymentOrchestrator.ps1 when every enabled stage has a final result, or when the
    deployment deadline has passed. Run by hand (elevated) it writes the report for the current
    state without ending the deployment (-Preview), or ends it now (-Finish).

    Writes <dataRoot>\reports\deployment-report.json and deployment-report.txt, the marker
    <dataRoot>\state\deployment.done (with the overall status; a marker is never proof of success
    on its own), an Application event, and a "Deployment report" shortcut on the public desktop.
    It removes only the monitor task. Logs, state and the engines' results are kept.

    Phase 9: when the package carries DeploymentHealth.ps1, the deployment is then verified against
    Windows itself (read-only), the result is added to the report, and the "Windows Deployment -
    Health Report" shortcut opens the technician dashboard. A pending restart registers a startup
    re-check that removes itself.

    Orchestrator 1.2.0: the report also contains
      - a Device Manager check (read-only): devices with a problem code, without a driver, or
        unknown to Windows, with friendly names, hardware IDs and the problem in words. A USB
        descriptor or reset failure is reported as a likely hardware or connection problem, not
        as a missing driver. Unresolved devices make a successful deployment CompletedWithFollowUp.
      - how each application was confirmed: Verified (WinGet finds the exact package ID
        installed), EngineReported (the installer reported success, not independently confirmed),
        NotVerified (reported success, but WinGet does not find it), Failed, Deferred (manual,
        deselected, needs a person or a restart) or Incomplete;
      - Windows Update counts for optional updates and drivers, and the updates needing a person;
      - the restart history (planned or unexpected) and every recovery.
    The progress window task is removed; the LAN monitor ends itself (see its script).

    Schema 12: before the report (and the health check) the temporary deployment settings are
    undone whatever the result (DeploymentPower.ps1): the original power plan is made active again
    and the deployment-only automatic sign-in is switched off. The report says how (power,
    autoLogon) and lists a technician action when something could not be undone.

    Schema 13: when the manifest has a display block, display scaling is set after the drivers and
    the last restart (DisplayScaling.ps1), before the report; the report's "display" section says
    what was measured and set, and anything a person should check is a remaining task.
#>
[CmdletBinding()]
param(
    [switch] $Preview,
    [switch] $Finish
)

$script:CompleteMain = $MyInvocation.InvocationName -ne '.'
$script:CompleteArgs = @{ Preview = [bool] $Preview; Finish = [bool] $Finish }
. (Join-Path $PSScriptRoot '..\common\DeploymentCommon.ps1')
# Phase 4.3: present only when the ongoing update policy is applied after the initial updates.
$script:PolicyScript = Join-Path $PSScriptRoot 'Set-UpdatePolicy.ps1'
if (Test-Path -LiteralPath $script:PolicyScript) { . $script:PolicyScript }
# Schema 9: present when the deployment activates Windows or Office (functions only).
$script:ActivationScript = Join-Path $PSScriptRoot 'Activation.ps1'
if (Test-Path -LiteralPath $script:ActivationScript) { . $script:ActivationScript }
# Phase 9: present when the deployment verifies itself (functions only).
$script:HealthScript = Join-Path $PSScriptRoot '..\health\DeploymentHealth.ps1'
if (Test-Path -LiteralPath $script:HealthScript) { . $script:HealthScript -Mode Library }
# Schema 12: the temporary deployment settings, undone when the deployment ends (functions only).
$script:PowerScript = Join-Path $PSScriptRoot '..\common\DeploymentPower.ps1'
if (Test-Path -LiteralPath $script:PowerScript) { . $script:PowerScript }
# Schema 13: present when the deployment optimizes display scaling (functions only).
$script:DisplayScript = Join-Path $PSScriptRoot '..\common\DisplayScaling.ps1'
if (Test-Path -LiteralPath $script:DisplayScript) { . $script:DisplayScript }
# Schema 14: present when the deployment finishes the Start menu or removes virtual printers (functions only).
$script:ExperienceScript = Join-Path $PSScriptRoot '..\common\WindowsExperience.ps1'
if (Test-Path -LiteralPath $script:ExperienceScript) { . $script:ExperienceScript }
# Schema 15: read-only Start menu and startup inventories (functions only).
$script:InventoryScript = Join-Path $PSScriptRoot '..\common\DeploymentInventory.ps1'
if (Test-Path -LiteralPath $script:InventoryScript) { . $script:InventoryScript -OutputDirectory '__dot_source__' }

<#
    Schema 15: performance of the application stage, derived from the engine's own timestamps in its
    state.json (read-only). Only what the engine recorded is reported; the rest is listed as not
    measured, never estimated.
#>
function Get-WddAppPerformance {
    param([string] $StateFile)
    $st = Read-WddJson $StateFile
    if (-not $st -or $st['packages'] -isnot [System.Collections.IDictionary]) { return $null }
    $e = @($st.packages.Values | Where-Object { $_ -is [System.Collections.IDictionary] -and $_['installStartedUtc'] })
    $rows = @($e | ForEach-Object {
        $dl = $(if ($_['download'] -is [System.Collections.IDictionary]) { $_['download'] } else { @{} })
        [pscustomobject]@{ name = [string] $_['name']; start = (ConvertTo-WddDate ([string] $_['installStartedUtc'])); end = (ConvertTo-WddDate ([string] $_['installEndedUtc'])); dlEnd = (ConvertTo-WddDate ([string] $dl['endUtc'])); method = [string] $_['installMethod']; attempts = [int] $_['attempts'] }
    } | Where-Object { $_.start } | Sort-Object start)
    $gapAll = 0.0; $prefetchWait = 0.0; $waits = @()
    for ($i = 1; $i -lt $rows.Count; $i++) {
        $prev = $rows[$i - 1]; $cur = $rows[$i]
        if (-not $prev.end) { continue }
        $gap = ($cur.start - $prev.end).TotalSeconds
        if ($gap -le 0) { continue }
        $gapAll += $gap
        # The next installer was still downloading when the previous installation ended: time spent waiting for the prefetch.
        if ($cur.dlEnd -and $cur.dlEnd -gt $prev.end) { $w = [Math]::Min($gap, ($cur.dlEnd - $prev.end).TotalSeconds); $prefetchWait += $w; if ($w -ge 30) { $waits += "$($cur.name) ($([Math]::Round($w)) s)" } }
    }
    return [ordered]@{
        source = 'Application engine state.json timestamps (derived after the stage; not a live measurement)'
        installations = $rows.Count
        gapsBetweenInstallationsMinutes = [Math]::Round($gapAll / 60, 1)
        waitingForPrefetchMinutes = [Math]::Round($prefetchWait / 60, 1)
        longestPrefetchWaits = @($waits | Select-Object -First 10)
        installedFromVerifiedDownload = @($rows | Where-Object { $_.method -eq 'cache' }).Count
        installedOnline = @($rows | Where-Object { $_.method -eq 'online' }).Count
        retries = [int] (@($rows | ForEach-Object { [Math]::Max(0, $_.attempts - 1) }) | Measure-Object -Sum).Sum
        notMeasured = @('package resolution time', 'installer-lock wait', 'network wait', 'retry delay', 'verification time (part of the gaps between installations)')
    }
}

<#
    Schema 15: antivirus products registered with Windows Security (root\SecurityCenter2), for the
    security-software stage: name, enabled and up to date (decoded from productState). Read-only.
#>
function Get-WddAntivirusProducts {
    $list = @()
    foreach ($a in @(Get-CimInstance -Namespace 'root/SecurityCenter2' -ClassName AntiVirusProduct -ErrorAction Stop)) {
        $state = [int] $a.productState
        $list += , [ordered]@{ name = [string] $a.displayName; enabled = ((($state -shr 12) -band 0xF) -in 1, 3); upToDate = ((($state -shr 4) -band 0xF) -eq 0); productState = $state }
    }
    return , $list
}

<# Schema 15: where the report copies go (Public Documents\WDB Reports; an adapter so the tests never write there). #>
function Get-WddReportExportRoot { Join-Path ([Environment]::GetFolderPath('CommonDocuments')) 'WDB Reports' }

<#
    Schema 15: copies of the real report files (not shortcuts) in one folder that is easy to find and
    to copy to a USB drive: Public Documents\WDB Reports\<package id>. No passwords, keys or tokens are
    in these files. Returns the folder, or '' when nothing could be copied.
#>
function Export-WddReportFiles {
    param([hashtable] $Manifest, [hashtable] $Paths, [string] $HealthJson = '')
    $dest = Join-Path (Get-WddReportExportRoot) $Manifest.packageId
    $null = New-Item -ItemType Directory -Path $dest -Force -ErrorAction Stop
    $files = [ordered]@{
        'deployment-report.txt' = $Paths.ReportText; 'deployment-report.json' = $Paths.ReportJson
        'applications-audit.json' = (Join-Path $Paths.Root 'Applications\audit.json'); 'applications-audit.txt' = (Join-Path $Paths.Root 'Applications\audit.txt')
        'applications-result.json' = (Join-Path $Paths.Root 'Applications\result.json')
        'security-software-audit.txt' = (Join-Path $Paths.Root 'Security\Applications\audit.txt'); 'security-software-result.json' = (Join-Path $Paths.Root 'Security\Applications\result.json')
        'windows-update-result.json' = (Join-Path $Paths.Root 'Updates\result.json')
        'office-result.json' = (Join-Path $Paths.Root 'Office\result.json')
        'windows-experience.json' = (Join-Path $Paths.Root 'reports\windows-experience.json')
        'main-deployment.json' = (Join-Path $Paths.Root 'reports\main-deployment.json')
        'start-menu-inventory.json' = (Join-Path $Paths.Root 'reports\start-menu-inventory.json'); 'start-menu-inventory.txt' = (Join-Path $Paths.Root 'reports\start-menu-inventory.txt')
        'startup-inventory.json' = (Join-Path $Paths.Root 'reports\startup-inventory.json'); 'startup-inventory.txt' = (Join-Path $Paths.Root 'reports\startup-inventory.txt')
        'health-report.json' = $HealthJson
    }
    $copied = @()
    foreach ($k in $files.Keys) {
        $src = [string] $files[$k]
        if (-not $src -or -not (Test-Path -LiteralPath $src -PathType Leaf)) { continue }
        try { Copy-Item -LiteralPath $src -Destination (Join-Path $dest $k) -Force -ErrorAction Stop; $copied += $k } catch { }
    }
    $readme = "Windows Deployment Builder - deployment $($Manifest.packageId)`r`n`r`nThese are copies of the actual report files (not shortcuts). Copy this whole folder to keep or share the results.`r`nThe desktop item 'Deployment report' is only a shortcut (.lnk) that opens deployment-report.txt; a shortcut copied to another computer does not contain the report.`r`nNo passwords, product keys or access tokens are written to these files.`r`n`r`nFiles: $($copied -join ', ')`r`nOriginals: $($Paths.Root)`r`n"
    [IO.File]::WriteAllText((Join-Path $dest 'README.txt'), $readme, (New-Object System.Text.UTF8Encoding($true)))
    return $dest
}
$script:HealthShortcut = "Windows Deployment $([char] 0x2014) Health Report"

function Get-WddSystemInfo {
    $os = Get-CimInstance -ClassName Win32_OperatingSystem
    $cs = Get-CimInstance -ClassName Win32_ComputerSystem
    $cv = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue
    [ordered]@{
        computerName   = $env:COMPUTERNAME
        windows        = [string] $os.Caption
        edition        = $(if ($cv) { [string] $cv.EditionID } else { '' })
        displayVersion = $(if ($cv -and $cv.PSObject.Properties['DisplayVersion']) { [string] $cv.DisplayVersion } else { '' })
        build          = $(if ($cv) { '{0}.{1}' -f $cv.CurrentBuildNumber, $cv.UBR } else { [string] $os.BuildNumber })
        installDateUtc = $os.InstallDate.ToUniversalTime().ToString('o')
        manufacturer   = [string] $cs.Manufacturer
        model          = [string] $cs.Model
    }
}

# Windows' documented Device Manager problem codes (CM_PROB_*), in words (same wording as the health check).
$script:WddProblemCodes = @{
    1 = 'not configured correctly'; 3 = 'driver may be corrupted or memory is low'; 10 = 'cannot start'; 12 = 'not enough free resources'; 14 = 'needs a restart to work'
    18 = 'drivers must be reinstalled'; 19 = 'configuration in the registry is damaged'; 21 = 'being removed'; 22 = 'disabled'; 24 = 'not present, not working or missing drivers'
    28 = 'no driver installed'; 29 = 'disabled by the firmware'; 31 = 'not working properly (driver could not be loaded)'; 32 = 'driver service disabled'; 37 = 'driver failed to initialize'
    39 = 'driver is corrupted or missing'; 40 = 'driver registry entry is damaged'; 41 = 'driver loaded but the hardware was not found'; 43 = 'the device reported a problem'
    45 = 'not connected'; 47 = 'prepared for safe removal'; 48 = 'driver blocked'; 52 = 'driver signature could not be verified'
}

<# Present Plug and Play devices (read-only): name, class, problem code and up to five hardware IDs. #>
function Get-WddPnpDevices {
    @(Get-CimInstance -ClassName Win32_PnPEntity -ErrorAction Stop | Where-Object { $_.Present -ne $false } | ForEach-Object {
        @{ name = [string] $_.Name; class = [string] $_.PNPClass; problemCode = $(if ($null -ne $_.ConfigManagerErrorCode) { [int] $_.ConfigManagerErrorCode } else { 0 })
           hardwareIds = @(@($_.HardwareID) | Where-Object { $_ } | Select-Object -First 5) }
    })
}

<#
    Devices that still need attention at the end of the deployment. Disabled (22) and disconnected
    (45) devices are not counted. Kinds: NoDriver, UnknownDevice, RestartRequired,
    HardwareOrConnection (USB descriptor/reset failures: usually a cable, hub, port or device fault,
    not a missing driver), Problem (any other problem code). Instance IDs are not reported (they can
    contain serial numbers).
#>
function Get-WddDeviceReport {
    $devices = $null
    # Each device is one pipeline object (a hashtable); an empty list is an empty array.
    try { $devices = @(Get-WddPnpDevices | Where-Object { $_ -is [System.Collections.IDictionary] }) } catch { return [ordered]@{ checked = $false; checkedUtc = (Get-WddNow).ToString('o'); error = "The device list could not be read: $($_.Exception.Message)"; devices = 0; unresolved = @() } }
    $out = @()
    foreach ($d in $devices) {
        $code = [int] $d['problemCode']
        $name = [string] $d['name']
        $class = [string] $d['class']
        $ids = @(@($d['hardwareIds']) | Where-Object { $_ })
        $unknown = (-not $class -or $class -eq 'Unknown' -or $name -match '(?i)^unknown device$' -or -not $name)
        if ($code -in 22, 45) { continue }
        # Orchestrator 1.3.0: a display adapter running on Windows' generic driver works, but without acceleration.
        $basicDisplay = $code -eq 0 -and $name -match '(?i)^Microsoft Basic Display Adapter$'
        if ($code -eq 0 -and -not $unknown -and -not $basicDisplay) { continue }
        $descriptor = (@($ids | Where-Object { $_ -match '(?i)(DEVICE_DESCRIPTOR_FAILURE|CONFIG_DESCRIPTOR_FAILURE|RESET_FAILURE|SET_ADDRESS_FAILURE)' }).Count -gt 0) -or $name -match '(?i)(Descriptor Request Failed|Port Reset Failed|Set Address Failed)'
        $problem = $(if ($code -and $script:WddProblemCodes.ContainsKey($code)) { $script:WddProblemCodes[$code] } elseif ($code) { "problem code $code" } else { 'no matching driver' })
        if ($descriptor) { $kind = 'HardwareOrConnection'; $note = 'The USB device did not answer Windows correctly (descriptor or reset failure). This usually means a hardware, cable, hub or port problem, not a missing driver: reconnect it, try another port, or check the device.' }
        elseif ($code -eq 28) { $kind = 'NoDriver'; $note = 'No driver is installed. Find the driver by the hardware ID (Windows Update optional updates, or the manufacturer''s support page).' }
        elseif ($unknown) { $kind = 'UnknownDevice'; $note = 'Windows does not recognise this device. Identify it by its hardware ID.' }
        elseif ($code -eq 14) { $kind = 'RestartRequired'; $note = 'Restart the computer to finish installing its driver.' }
        elseif ($basicDisplay) { $kind = 'GenericDriver'; $note = 'The graphics adapter runs on Windows'' generic display driver (no acceleration). Windows Update did not provide its driver.' }
        else { $kind = 'Problem'; $note = "Device Manager reports code ${code}: $problem. This is not necessarily a missing driver; check the device in Device Manager." }
        $hint = Get-WddDriverHint $name $class $ids $kind
        $out += , ([ordered]@{ name = $(if ($name) { $name } else { 'Unknown device' }); class = $class; problemCode = $code; problem = $problem; kind = $kind; hardwareIds = $ids; note = $note; vendor = $hint.vendor; driverSource = $hint.source })
    }
    return [ordered]@{ checked = $true; checkedUtc = (Get-WddNow).ToString('o'); devices = @($devices).Count; unresolved = $out }
}

<#
    Orchestrator 1.3.0: where a missing chipset or graphics driver officially comes from, by the PCI
    vendor ID in the hardware ID. Guidance for the technician only: nothing is downloaded, and no
    third-party driver site is ever suggested. A USB descriptor failure gets no driver hint.
#>
$script:WddPciVendors = @{ '8086' = 'Intel'; '1022' = 'AMD'; '1002' = 'AMD'; '10DE' = 'NVIDIA'; '10EC' = 'Realtek'; '14E4' = 'Broadcom'; '1B21' = 'ASMedia'; '168C' = 'Qualcomm Atheros'; '1969' = 'Qualcomm Atheros' }
function Get-WddDriverHint {
    param([string] $Name, [string] $Class, [object[]] $Ids, [string] $Kind)
    $o = [ordered]@{ vendor = ''; source = '' }
    if ($Kind -eq 'HardwareOrConnection') { return $o }
    foreach ($id in @($Ids)) { if ([string] $id -match '(?i)VEN_([0-9A-F]{4})') { $v = $Matches[1].ToUpperInvariant(); if ($script:WddPciVendors.ContainsKey($v)) { $o.vendor = $script:WddPciVendors[$v] } else { $o.vendor = "PCI vendor $v" }; break } }
    $chipset = $Name -match '(?i)(SM ?Bus Controller|PCI Memory Controller|PCI Simple Communications Controller|PCI Data Acquisition|Base System Device|PCI Encryption|Signal Processing Controller)'
    $graphics = $Class -eq 'Display' -or $Name -match '(?i)(Video Controller|Basic Display Adapter|3D Video Controller)'
    if ($chipset) {
        $o.source = switch ($o.vendor) {
            'Intel' { 'Chipset driver: Intel Chipset Device Software (Intel Driver & Support Assistant, intel.com) or the motherboard/computer manufacturer''s support page.' }
            'AMD' { 'Chipset driver: AMD Chipset Software (amd.com/support) or the motherboard/computer manufacturer''s support page.' }
            default { 'Chipset driver: the motherboard or computer manufacturer''s support page for this model.' }
        }
    } elseif ($graphics) {
        $o.source = switch ($o.vendor) {
            'NVIDIA' { 'Graphics driver: nvidia.com/drivers (or NVIDIA App), or the computer manufacturer''s support page for laptops.' }
            'AMD' { 'Graphics driver: AMD Software: Adrenalin Edition (amd.com/support), or the computer manufacturer''s support page for laptops.' }
            'Intel' { 'Graphics driver: Intel Driver & Support Assistant (intel.com), or the computer manufacturer''s support page for laptops.' }
            default { 'Graphics driver: the graphics card or computer manufacturer''s support page.' }
        }
    } elseif ($Kind -in 'NoDriver', 'UnknownDevice' -and $o.vendor) {
        $o.source = "Driver: $($o.vendor)'s support site or the computer/motherboard manufacturer's support page (search by the hardware ID)."
    }
    return $o
}

<#
    How an application result was confirmed (see the description). Verification is by the exact
    package ID (winget list --id <id> --exact), so a similarly named package or another version of
    a different product never counts.
#>
function Get-WddAppVerification {
    param($Package)
    $st = [string] $Package['status']
    $det = $(if ($Package.Contains('detection')) { [string] $Package['detection'] } else { '' })
    switch ($st) {
        'Succeeded' { if ($det -eq 'Installed') { return 'Verified' } elseif ($det -eq 'Unconfirmed') { return 'NotVerified' } else { return 'EngineReported' } }
        'AlreadyInstalled' { return 'Verified' }
        { $_ -in 'Failed', 'Unavailable' } { return 'Failed' }
        { $_ -in 'RequiresInteraction', 'RequiresRestart', 'SkippedByUser', 'Skipped' } { return 'Deferred' }
        # Application engine 1.8.0: left by the runtime limit (never a failure); the recovery tool finishes it.
        'NotAttempted' { return 'Incomplete' }
    }
    return 'Incomplete'
}

function New-WddReport {
    param([hashtable] $Manifest, [hashtable] $Paths, [hashtable] $State, $Snapshot, [string] $Overall, [string] $Reason)
    $system = try { Get-WddSystemInfo } catch { [ordered]@{ computerName = $env:COMPUTERNAME; error = $_.Exception.Message } }
    $wu = @($Snapshot.stages | Where-Object { $_.id -eq 'windowsUpdate' }) | Select-Object -First 1
    $apps = @($Snapshot.stages | Where-Object { $_.id -eq 'applications' }) | Select-Object -First 1
    $drv = @($Snapshot.stages | Where-Object { $_.id -eq 'drivers' }) | Select-Object -First 1
    $sec = @($Snapshot.stages | Where-Object { $_.id -eq 'security' }) | Select-Object -First 1
    $remaining = @(); $errors = @(); $incomplete = @()
    $wuReport = $null
    if ($wu) {
        $r = $wu.result
        $failed = @(if ($r) { @($r.failed) | Where-Object { $_ } | ForEach-Object { [ordered]@{ kbs = @($_.kbs); title = $_.title; attempts = $_.attempts; lastResult = $_.lastResult; lastHResult = $_.lastHResult } } })
        $person = @(if ($r -and $r.ContainsKey('requiresInteraction')) { @($r.requiresInteraction) | Where-Object { $_ } | ForEach-Object { [ordered]@{ kbs = @($_.kbs); title = $_.title; reason = $_.reason } } })
        $counts = $(if ($r -and $r.ContainsKey('counts')) { $r.counts } else { $null })
        $wuReport = [ordered]@{ state = $wu.state; status = $wu.status; reason = $wu.detail; reboots = $wu.reboots
                                installed = $(if ($r) { @($r.installed).Count } else { $null }); skipped = $(if ($r) { @($r.skipped).Count } else { $null }); failedUpdates = $failed
                                installedOptional = $(if ($counts) { $counts['installedOptional'] } else { $null }); installedDrivers = $(if ($counts) { $counts['installedDrivers'] } else { $null })
                                # Update engine 2.2.0: the separate sets, from its ledger (optional = not drivers, not previews).
                                installed2 = $(if ($r -and $r['ledger'] -is [System.Collections.IDictionary] -and $r['ledger']['installed'] -is [System.Collections.IDictionary]) { $r['ledger']['installed'] } else { $null })
                                requiresInteraction = $person; policy = $(if ($r -and $r.ContainsKey('policy')) { $r.policy } else { $null }) }
        # Engine 2.0.0: engine version, failure categories, engine exceptions (never counted as update
        # failures), readiness, passes, restarts, drivers with their devices and the final verification.
        if ($r) {
            foreach ($k in 'engineVersion', 'category', 'technicianAction', 'stopReason', 'readiness', 'passes', 'restarts', 'failedByCategory', 'drivers', 'verification', 'notAttempted', 'updateState', 'updateStateText', 'summary', 'settingsRefresh', 'ledger', 'startedUtc', 'finishedUtc') { if ($r.ContainsKey($k)) { $wuReport[$k] = $r[$k] } }
            $wuReport.engineExceptions = @(@($r['engineExceptions']) | Where-Object { $_ } | ForEach-Object { [ordered]@{ operation = $_['operation']; type = $_['type']; hresult = $_['hresult']; message = $_['message']; line = $_['line']; statement = $_['statement']; updates = @($_['updates']) } })
            if ($r['technicianAction']) { $remaining += "Windows Update: $($r['technicianAction'])" }
            if ($r['verification'] -and $r['verification']['devicesWithProblems']) { $wuReport.devicesAfterUpdates = @($r['verification']['devicesWithProblems']).Count }
        }
        $failed = @($failed | ForEach-Object { $f = $_; $src = @(@($r['failed']) | Where-Object { $_ -and $_['title'] -eq $f.title }) | Select-Object -First 1; if ($src -and $src['category']) { $f.category = $src['category'] }; $f })
        $wuReport.failedUpdates = $failed
        foreach ($f in $failed) { $remaining += "Windows Update: $((@($f.kbs) -join ', ')) $($f.title) failed after $($f.attempts) attempt(s) ($($f.lastHResult)$(if ($f.Contains('category') -and $f.category) { ", $($f.category)" }))." }
        foreach ($f in $person) { $remaining += "Windows Update: $((@($f.kbs) -join ', ')) $($f.title) needs a person to install it (Settings > Windows Update)." }
        if ($wu.state -ne 'Final') { $incomplete += "Windows Update ($($wu.state))" }
        elseif ($wu.status -eq 'Offline') { $incomplete += 'Windows Update (Offline: no network before its runtime limit)' }
        elseif ($wu.status -eq 'Failed') { $errors += "Windows Update failed: $($wu.detail)" }
    }
    $appsReport = $null
    if ($apps) {
        $r = $apps.result
        # Phase 5: lifecycle, failure class and attempt totals come from result schema 2 (absent in schema 1).
        $pk = @(if ($r) { @($r.packages) | Where-Object { $_ } | ForEach-Object {
            $x = [ordered]@{ name = $_.name; packageIdentifier = $_.packageIdentifier; source = $_.source; status = $_.status; attempts = $_.attempts; exitCode = $_.exitCode; message = $_.message }
            foreach ($k in 'operationId', 'lifecycle', 'failureClass', 'retryable', 'detection', 'totalAttempts', 'manualRetries', 'installerExitCode', 'installMethod', 'timing') { if ($_.ContainsKey($k)) { $x[$k] = $_[$k] } }
            $x.verification = Get-WddAppVerification $x
            $x
        } })
        $verification = [ordered]@{}
        foreach ($v in 'Verified', 'EngineReported', 'NotVerified', 'Failed', 'Deferred', 'Incomplete') { $verification[$v] = @($pk | Where-Object { $_.verification -eq $v }).Count }
        $add = @(if ($r) { @($r.additionalSoftware) | Where-Object { $_ } })
        $appsReport = [ordered]@{ state = $apps.state; status = $apps.status; reason = $apps.detail; reboots = $apps.reboots
                                  timing = $(if ($r -and $r.ContainsKey('timing')) { $r.timing } else { $null }); runtime = $(if ($r -and $r.ContainsKey('runtime')) { $r.runtime } else { $null })
                                  counts = $(if ($r) { $r.counts } else { $null }); packages = $pk; additionalSoftware = $add
                                  requiresInteraction = @($pk | Where-Object { $_.status -eq 'RequiresInteraction' } | ForEach-Object { $_.name })
                                  verification = $verification
                                  bootstrap = $(if ($r) { $r.bootstrap } else { $null }) }
        # Schema 14: one line of numbers for a whole-catalog test (selected, attempted, verified, failed...).
        $by = { param([string[]] $S) @($pk | Where-Object { [string] $_.status -in $S }).Count }
        $tmA = $appsReport.timing
        $appsReport.summary = [ordered]@{
            selected = @($pk).Count
            attempted = @($pk | Where-Object { [string] $_.status -notin 'NotAttempted', 'Pending', 'SkippedByUser', 'Skipped' }).Count
            installedVerified = @($pk | Where-Object { $_.verification -eq 'Verified' }).Count
            installedReported = (& $by @('Succeeded', 'AlreadyInstalled'))
            alreadyInstalled = (& $by @('AlreadyInstalled'))
            failed = (& $by @('Failed')) + @($pk | Where-Object { [string] $_.status -ne 'Failed' -and $_.verification -eq 'Failed' }).Count
            requiresInteraction = (& $by @('RequiresInteraction'))
            requiresRestart = (& $by @('RequiresRestart'))
            unavailable = (& $by @('Unavailable'))
            notAttempted = (& $by @('NotAttempted', 'Pending'))
            skippedByPolicy = (& $by @('Skipped', 'SkippedByUser'))
            activeMinutes = $(if ($tmA -is [System.Collections.IDictionary]) { $tmA['activeMinutes'] } else { $null })
            stageMinutes = $(if ($tmA -is [System.Collections.IDictionary]) { $tmA['totalMinutes'] } else { $null })
            reboots = $apps.reboots
            # Schema 15: what the numbers count (the monitor, the report and the health check use the same words).
            denominator = 'Unique packages of the main application stage (each package once, dependencies included as packages). Office and the security software installed last are reported separately; the health report re-checks every package independently later.'
        }
        $appsReport.performance = $(try { Get-WddAppPerformance (Join-Path $Paths.Root 'Applications\state.json') } catch { $null })
        foreach ($p in @($pk | Where-Object { $_.verification -eq 'NotVerified' })) { $remaining += "Application $($p.name): reported installed, but WinGet does not find $($p.packageIdentifier); check it by hand." }
        foreach ($p in $pk) { if ($p.status -in 'RequiresInteraction', 'RequiresRestart', 'Failed', 'Unavailable', 'Pending', 'NotAttempted') { $remaining += "Application $($p.name) ($($p.source):$($p.packageIdentifier)): $($p.status). $($p.message)" } }
        # Application engine 1.8.0: not attempted because of the runtime limit: one line that says how to finish them.
        $na = @($pk | Where-Object { $_.status -eq 'NotAttempted' })
        if ($na.Count) { $remaining += "Applications not attempted ($($na.Count)): the application runtime limit was reached before their turn. None of them failed; finish them with the Deployment recovery tool (Resume or RetryFailed), which reuses installers already downloaded." }
        foreach ($a in $add) { if ($a.status -ne 'Succeeded') { $remaining += "Additional Software $($a.name): $($a.status). $($a.message)" } }
        if ($apps.state -ne 'Final') { $incomplete += "Applications ($($apps.state))" }
        elseif ($apps.status -eq 'Offline') { $incomplete += 'Applications (Offline)' }
        elseif ($apps.status -eq 'Failed') { $errors += "Application setup failed: $($apps.detail)" }
    }
    foreach ($n in @($Snapshot.needsAttention)) { $errors += $n }
    # Phase 4.3: written by Add-WifiProfile.ps1 when the answer file adds a Wi-Fi profile (never contains the key).
    $wifi = Read-WddJson (Join-Path $Paths.Root 'Network\wifi-result.json')
    if ($wifi -and $wifi.status -notin 'Added', 'ConnectRequested', 'ConnectFailed') { $remaining += "Wi-Fi: $($wifi.status). $($wifi.message)" }
    $policy = $(if ($State.ContainsKey('updatePolicy')) { $State.updatePolicy } else { $null })
    if ($Manifest.ContainsKey('updatePolicy') -and $Manifest.updatePolicy) {
        if (-not $policy) { $remaining += 'Ongoing Windows Update policy: not applied. Set it under Settings > Windows Update or re-run the deployment.' }
        elseif ($policy.status -notin 'Applied', 'AlreadyApplied') { $remaining += "Ongoing Windows Update policy: $($policy.status). $($policy.message)" }
    }
    # Phase 8: the driver stage's own result (reports\drivers.json); without it, say plainly that nothing handled drivers.
    $driversReport = $null
    $drvStage = Get-WddStage $Manifest 'drivers'
    $drvPolicy = $(if ($Manifest.ContainsKey('drivers') -and $Manifest.drivers -is [hashtable] -and $Manifest.drivers.ContainsKey('policy')) { $Manifest.drivers.policy } else { $null })
    if ($drv) {
        $dr = Read-WddJson (Join-Path $Paths.Root 'reports\drivers.json')
        $listUnresolved = -not ($drvPolicy -and $drvPolicy.ContainsKey('reportUnresolved') -and -not $drvPolicy.reportUnresolved)
        $driversReport = [ordered]@{ state = $drv.state; status = $drv.status; reason = $drv.detail; reboots = $drv.reboots
                                     health = $(if ($dr) { $dr['health'] } else { $null }); summary = $(if ($dr) { $dr['summary'] } else { $null })
                                     installed = @(if ($dr) { @($dr['operations']) | Where-Object { $_ -and $_['status'] -eq 'Succeeded' } | ForEach-Object { [ordered]@{ device = $_['device']; source = $_['source']; package = $_['package'] } } })
                                     manualActions = @(if ($dr) { @($dr['manualActions']) | Where-Object { $_ } })
                                     optionalApplications = @(if ($dr) { @($dr['optionalApplications']) | Where-Object { $_ } | ForEach-Object { $_['name'] } })
                                     networkBootstrap = $(if ($dr) { $dr['networkBootstrap'] } else { $null }); report = (Join-Path $Paths.Root 'reports\drivers.json') }
        if ($dr -and $listUnresolved) {
            foreach ($m in @($dr['manualActions']) | Where-Object { $_ }) { $remaining += "Driver: $($m['text'])$(if ($m['url']) { " ($($m['url']))" })" }
            foreach ($o in @($dr['operations']) | Where-Object { $_ -and $_['status'] -eq 'WaitingForReboot' }) { $remaining += "Driver: $($o['device']): restart the computer to start the new driver." }
        }
        if ($drv.state -ne 'Final') { $incomplete += "Hardware & drivers ($($drv.state))" }
        elseif ($drv.status -eq 'Failed') { $errors += "Driver setup failed: $($drv.detail)" }
    } elseif ($drvStage -and $drvStage['implemented']) {
        $remaining += 'Manufacturer drivers: hardware-aware driver provisioning was not part of this deployment. Install chipset, graphics and OEM drivers manually if Windows Update did not provide them.'
    } else {
        $remaining += 'Manufacturer drivers: not part of this deployment (driver stage not implemented). Install chipset, graphics and OEM drivers manually if Windows Update did not provide them.'
    }
    # Phase 5: what is still open and how to recover it, kept after the deployment ends.
    $tool = Join-Path $Paths.Package 'scripts\recovery\DeploymentRecovery.ps1'
    $hasTool = Test-Path -LiteralPath $tool
    $outstanding = @()
    if ($apps -and $apps.result -and $apps.result.ContainsKey('outstanding')) {
        foreach ($x in @($apps.result.outstanding) | Where-Object { $_ }) {
            $how = switch ([string] $x.lifecycle) {
                'FailedRetryable' { 'retry (automatic retries used up)' } 'BlockedByDependency' { 'retry (with its dependency)' }
                'WaitingForNetwork' { 'resume when the network is back' } 'Pending' { 'resume' } 'FailedPermanent' { 'correct the cause, then retry with -IncludePermanent' }
                'ManualActionRequired' { 'install or finish it by hand' } 'WaitingForReboot' { 'restart the computer' } default { 'check' }
            }
            $outstanding += [ordered]@{ operationId = $x.operationId; name = $x.name; lifecycle = $x.lifecycle; failureClass = $x.failureClass; retryable = $x.retryable; action = $how; message = $x.message }
        }
    } elseif ($apps -and $apps.state -ne 'Final') {
        $outstanding += [ordered]@{ operationId = 'stage:applications'; name = 'Applications'; lifecycle = 'Pending'; failureClass = ''; retryable = $true; action = 'resume'; message = "The application stage is $($apps.state)." }
    }
    if ($drv -and $drv.result -and $drv.result.ContainsKey('outstanding')) {
        foreach ($x in @($drv.result.outstanding) | Where-Object { $_ }) {
            $how = switch ([string] $x.status) {
                'FailedRetryable' { 'retry (RetryFailed)' } 'WaitingForNetwork' { 'resume when the network is back' } 'Pending' { 'resume' }
                'FailedPermanent' { $(if ([string] $x.failureClass -eq 'HashMismatch') { 'the publisher''s installer no longer matches WinGet''s manifest (hash check kept); retry after the manifest is updated (winget source update), or install it from the publisher' } elseif ([string] $x.failureClass -in 'Integrity', 'Signature') { 'replace the package with a correctly signed, unmodified one' } else { 'correct the cause, then retry with -IncludePermanent' }) }
                'ManualActionRequired' { 'install the driver by hand (see the device in drivers.json) or supply one with -Action AddDrivers' } 'WaitingForReboot' { 'restart the computer' } 'Unsupported' { 'check the device' } default { 'check' }
            }
            $outstanding += [ordered]@{ operationId = $x.operationId; name = $x.name; lifecycle = $x.status; failureClass = $x.failureClass; retryable = ($x.status -eq 'FailedRetryable'); action = $how; message = $x.message }
        }
    } elseif ($drv -and $drv.state -ne 'Final') {
        $outstanding += [ordered]@{ operationId = 'stage:drivers'; name = 'Hardware & drivers'; lifecycle = 'Pending'; failureClass = ''; retryable = $true; action = 'resume'; message = "The driver stage is $($drv.state)." }
    }
    if ($wu -and $wu.state -eq 'Final' -and $wu.status -in 'CompletedWithFailures', 'Failed', 'Offline') {
        $outstanding += [ordered]@{ operationId = 'stage:windowsUpdate'; name = 'Windows Update'; lifecycle = 'FailedRetryable'; failureClass = $(if ($wu.status -eq 'Offline') { 'Network' } else { 'Transient' }); retryable = $true; action = 'retry the update stage (installed updates are never offered again)'; message = [string] $wu.detail }
    }
    $recoveryCommands = [ordered]@{
        status      = "powershell.exe -ExecutionPolicy Bypass -File `"$tool`" -Action Status"
        retryFailed = "powershell.exe -ExecutionPolicy Bypass -File `"$tool`" -Action RetryFailed"
        retryOne    = "powershell.exe -ExecutionPolicy Bypass -File `"$tool`" -Action Retry -Operation <operationId>"
        resume      = "powershell.exe -ExecutionPolicy Bypass -File `"$tool`" -Action Resume"
        diagnostics = "powershell.exe -ExecutionPolicy Bypass -File `"$tool`" -Action ExportDiagnostics"
    }
    # Phase 6: the application stage's restoration result (inventory migration and settings restore).
    $restorationFile = Join-Path $Paths.Root 'Applications\restoration.json'
    $restoration = Read-WddJson $restorationFile
    $restorationReport = $null
    if ($restoration -and $restoration['format'] -eq 'windows-deployment-builder/restoration-result') {
        $restorationReport = [ordered]@{ file = $restorationFile; inventoryId = [string] $restoration['inventoryId']; backupId = [string] $restoration['backupId']
                                         backup = $restoration['backup']; counts = $restoration['counts']
                                         settings = @(@($restoration['settings']) | Where-Object { $_ } | ForEach-Object { [ordered]@{ adapterId = $_['adapterId']; name = $_['name']; outcome = $_['outcome']; detail = $_['detail'] } }) }
        if (@($restoration['settings']).Count) { $recoveryCommands.restoreSettings = "powershell.exe -ExecutionPolicy Bypass -File `"$tool`" -Action RestoreSettings -BackupPath <backup folder>" }
    }
    # Orchestrator 1.2.0: Device Manager at the end (read-only), restarts and recoveries.
    $devices = $(if ($State.ContainsKey('deviceReport') -and $State.deviceReport) { $State.deviceReport } else { Get-WddDeviceReport })
    foreach ($d in @($devices.unresolved)) { $remaining += "Device: $($d.name)$(if (@($d.hardwareIds).Count) { " [$(@($d.hardwareIds)[0])]" }): $($d.note)$(if ($d.Contains('driverSource') -and $d.driverSource) { " $($d.driverSource)" })" }
    if (-not $devices.checked) { $remaining += "Device Manager: $($devices.error)" }
    # Orchestrator 1.3.0: a restart Windows still needs, and what Windows Update still offers after the last run.
    $restartView = Get-WddRestartView $State
    $rcState = $(if ($State['restartCoordinator'] -is [hashtable]) { $State['restartCoordinator'] } else { @{} })
    $restartReport = [ordered]@{ status = $restartView.status; outstanding = (Test-WddRestartOutstanding $State); reasons = @($restartView.reasons); blockers = @($restartView.blockers)
                                 automaticRestarts = $restartView.restarts; message = $restartView.message; history = @(@($rcState['history']) | Where-Object { $_ }) }
    if ($restartReport.outstanding) { $remaining += "Restart: Windows still needs a restart ($(@($restartView.reasons) -join '; ')). $(if ($restartView.status -eq 'LimitReached') { 'The automatic restart limit was reached.' } elseif (@($restartView.blockers).Count) { "It was blocked: $(@($restartView.blockers) -join '; ')." }) Restart the computer, then check Device Manager." }
    $recheck = $(if ($State['updateRecheck'] -is [hashtable]) { $State['updateRecheck'] } else { $null })
    if ($recheck -and $recheck['status'] -eq 'Remaining') { foreach ($u in @($recheck['remaining']) | Where-Object { $_ }) { $remaining += "Windows Update: $((@($u['kbs']) -join ', ')) $($u['title']) is still offered after the deployment's last update run." } }
    if ($recheck -and $recheck['status'] -eq 'CheckFailed') { $remaining += "Windows Update: $($recheck['message'])" }
    # Schema 9: Office LTSC (installation) and activation, reported separately.
    $officeReport = $null
    $off = @($Snapshot.stages | Where-Object { $_.id -eq 'office' }) | Select-Object -First 1
    if ($off) {
        $r = $off.result
        $officeReport = [ordered]@{ product = $(if ($Manifest.ContainsKey('office')) { [string] $Manifest.office.displayName } else { $off.name }); state = $off.state; status = $off.status; detail = $off.detail
                                    verified = [bool] ($r -and $r['verified']); alreadyInstalled = [bool] ($r -and $r['alreadyInstalled']); category = $(if ($r) { [string] $r['category'] } else { '' })
                                    version = $(if ($r -and $r['installed']) { [string] $r['installed']['version'] } else { '' }); attempts = $(if ($r) { @($r['attempts']).Count } else { 0 })
                                    source = $(if ($Manifest.ContainsKey('office')) { $Manifest.office.source } else { $null }); activated = $false; log = (Join-Path $Paths.Root 'Office\logs') }
        if ($off.state -ne 'Final') { $incomplete += "Microsoft Office ($($off.state))" }
        elseif ($off.status -eq 'Failed') { $errors += "Microsoft Office was not installed: $($off.detail)" }
        elseif ($off.status -in 'CompletedWithFollowUp', 'Offline') { $remaining += "Microsoft Office: $($off.detail)" }
    }
    $activationReport = $null
    if ($Manifest.ContainsKey('activation') -and $Manifest.activation) {
        $act = $(if ($State['activation'] -is [hashtable]) { $State.activation } else { @{} })
        $activationReport = [ordered]@{ windows = $act['windows']; office = $act['office']; plan = $Manifest.activation; log = (Join-Path $Paths.Root 'Activation\activation.log'); containsSecrets = $false }
        foreach ($k in 'windows', 'office') {
            $e = $act[$k]
            if (-not $e) { if ([string] $Manifest.activation[$k]['action'] -ne 'none') { $remaining += "Activation ($k): not attempted; the deployment ended before its activation step." }; continue }
            # No key characters in the remaining tasks (they also reach the LAN monitor's final view).
            $note = [string] $e['message'] -replace '\s*\(key ending [A-Za-z0-9]*\)', ''
            if ([string] $e['status'] -in 'AwaitingTechnician', 'Failed', 'Deferred', 'Blocked', 'Unavailable') { $remaining += "Activation ($k): $($e['status']). $note" }
        }
    }
    # Schema 12: the temporary power mode and the deployment-only automatic sign-in, and how they were undone.
    $overrides = Get-WddOverridesReport $Paths
    if ($overrides.power -and $overrides.power.technicianAction) { $remaining += "Power plan: $($overrides.power.message) $($overrides.power.technicianAction)" }
    if ($overrides.autoLogon -and [string] $overrides.autoLogon.status -ne 'Disabled' -and $overrides.autoLogon.technicianAction) { $remaining += "Automatic sign-in: $($overrides.autoLogon.message) $($overrides.autoLogon.technicianAction)" }
    # Schema 13: display scaling (only when the deployment set it).
    $display = $(if ($Snapshot -and $Snapshot.Contains('display') -and $Snapshot.display) { $Snapshot.display } else { $null })
    if ($display -and [string] $display.status -in 'ManualFollowUp', 'Failed', 'Skipped') { $remaining += "Display scaling: $($display.message) $($display.followUp)".Trim() }
    # Schema 14: Start menu and virtual printers (only when the deployment changed them).
    # Schema 15: the security software installed last, reported on its own (the main results are kept in reports\main-deployment.json).
    $secReport = $null
    if ($sec) {
        $r = $sec.result
        $spk = @(if ($r) { @($r.packages) | Where-Object { $_ } | ForEach-Object { $x = [ordered]@{ name = $_.name; packageIdentifier = $_.packageIdentifier; source = $_.source; status = $_.status; attempts = $_.attempts; exitCode = $_.exitCode; message = $_.message }; $x.verification = Get-WddAppVerification $x; $x } })
        $av = $null; $avError = ''
        try { $av = Get-WddAntivirusProducts } catch { $avError = $_.Exception.Message }
        $secReport = [ordered]@{ state = $sec.state; status = $sec.status; reason = $sec.detail; reboots = $sec.reboots; packages = $spk
                                 releasedUtc = $(if ($State.stages.ContainsKey('security')) { $State.stages['security']['releasedUtc'] } else { $null })
                                 registeredAntivirus = @($av); registrationError = $avError
                                 note = 'Installed after the rest of the deployment. Microsoft Defender was not turned off and no exclusions were added; Windows Security switches providers when the product registers.' }
        foreach ($p in @($spk | Where-Object { $_.status -in 'RequiresInteraction', 'RequiresRestart', 'Failed', 'Unavailable', 'Pending', 'NotAttempted' })) { $remaining += "Security software $($p.name) ($($p.source):$($p.packageIdentifier)): $($p.status). $($p.message)" }
        if ($sec.state -ne 'Final') { $incomplete += "Security software ($($sec.state))" }
        elseif ($sec.status -eq 'Failed') { $errors += "Security software setup failed: $($sec.detail)" }
    }
    $experience = $(if ($Snapshot -and $Snapshot.Contains('experience') -and $Snapshot.experience) { $Snapshot.experience } else { $null })
    if ($experience) { foreach ($k in @($experience.items.Keys)) { $it = $experience.items[$k]; if ([string] $it.status -in 'Failed', 'Skipped', 'Unverifiable') { $remaining += "Windows settings ($k): $($it.message) $($it.followUp)".Trim() } } }
    $outcome = Get-WddDeploymentOutcome @{ status = 'Completed'; overall = $Overall; message = $Reason } $null
    $report = [ordered]@{
        format             = 'windows-deployment-builder/deployment-report'
        reportVersion      = 2
        overall            = $Overall
        outcome            = $outcome.outcome
        outcomeCode        = $outcome.exitCode
        reason             = $Reason
        generatedUtc       = (Get-WddNow).ToString('o')
        packageId          = $Manifest.packageId
        packageVersion     = $Manifest.packageVersion
        orchestratorVersion = $script:DeployVersion
        startedUtc         = $State.initializedUtc
        deadlineUtc        = $State.deadlineUtc
        system             = $system
        windowsUpdate      = $wuReport
        applications       = $appsReport
        updatePolicy       = $policy
        wifi               = $wifi
        drivers            = $(if ($driversReport) { $driversReport } elseif ($drvStage -and $drvStage['implemented']) { [ordered]@{ state = 'NotPartOfDeployment'; note = 'Hardware-aware driver provisioning was off; no driver was installed or changed by this deployment.' } } else { [ordered]@{ state = 'NotImplemented'; note = 'No driver was installed or changed by this deployment.' } })
        restarts           = [ordered]@{ windowsUpdate = $(if ($wu) { $wu.reboots } else { 0 }); applications = $(if ($apps) { $apps.reboots } else { 0 }); drivers = $(if ($drv) { $drv.reboots } else { 0 }) }
        restartHistory     = @(if ($State.ContainsKey('restarts')) { @($State.restarts) | Where-Object { $_ } })
        restartCoordination = $restartReport
        updateRecheck      = $recheck
        devices            = $devices
        incompleteStages   = $incomplete
        errors             = $errors
        remainingTasks     = $remaining
        outstanding        = $outstanding
        recoveries         = @(if ($State.ContainsKey('recoveries')) { @($State.recoveries) })
        logs               = $(if ($drv) { [ordered]@{ deployment = $Paths.Log; windowsUpdate = (Join-Path $Paths.Root 'Updates\logs\engine.log'); applications = (Join-Path $Paths.Root 'Applications\logs\engine.log'); attempts = (Join-Path $Paths.Root 'Applications\logs\attempts.jsonl'); drivers = (Join-Path $Paths.Root 'Drivers\logs\engine.log') } } else { [ordered]@{ deployment = $Paths.Log; windowsUpdate = (Join-Path $Paths.Root 'Updates\logs\engine.log'); applications = (Join-Path $Paths.Root 'Applications\logs\engine.log'); attempts = (Join-Path $Paths.Root 'Applications\logs\attempts.jsonl') } })
        recovery           = "$(if ($hasTool) { "Recovery tool (as administrator; status, retry, resume, diagnostics): $($recoveryCommands.status). " })Resume only: powershell.exe -ExecutionPolicy Bypass -File `"$(Join-Path $Paths.Package 'scripts\orchestrator\Resume-Deployment.ps1')`""
        recoveryCommands   = $(if ($hasTool) { $recoveryCommands } else { $null })
        restoration        = $restorationReport
    }
    # Application engine 1.9.0: the verification of the signed engine release and the installation audit.
    $ev = $(if ($State.ContainsKey('stages') -and $State.stages['applications'] -is [hashtable] -and $State.stages.applications['engineVerification'] -is [hashtable]) { $State.stages.applications.engineVerification } else { $null })
    if ($ev) { $report.engineVerification = [ordered]@{ status = [string] $ev['status']; reason = [string] $ev['reason']; message = [string] $ev['message']; releaseTag = [string] $ev['releaseTag']; keyFingerprint = [string] $ev['keyFingerprint'] } }
    if (Test-Path -LiteralPath $Paths.AppAuditText) { $report.logs['installationReport'] = $Paths.AppAuditText; $report.logs['installationReportJson'] = $Paths.AppAudit }
    if ($officeReport) { $report.office = $officeReport; $report.logs['office'] = (Join-Path $Paths.Root 'Office\logs\engine.log') }
    if ($activationReport) { $report.activation = $activationReport; $report.logs['activation'] = $activationReport.log }
    if ($overrides.power) { $report.power = $overrides.power }
    if ($overrides.autoLogon) { $report.autoLogon = $overrides.autoLogon }
    if ($display) { $report.display = $display }
    if ($experience) { $report.experience = $experience }
    if ($secReport) { $report.securitySoftware = $secReport }
    if ($Snapshot -and $Snapshot.Contains('inventory') -and $Snapshot.inventory) { $report.inventory = $Snapshot.inventory }
    return $report
}

function Format-WddReport {
    param($Report)
    $l = New-Object System.Collections.Generic.List[string]
    $l.Add('Windows Deployment Builder - deployment report')
    $l.Add('==============================================')
    $l.Add("Overall result : $($Report.overall)")
    if ($Report.Contains('outcome')) { $l.Add("Outcome        : $($Report.outcome) (exit code $($Report.outcomeCode))") }
    if ($Report.reason) { $l.Add("               : $($Report.reason)") }
    $l.Add("Generated (UTC): $($Report.generatedUtc)")
    $l.Add("Package        : $($Report.packageId) (package $($Report.packageVersion), orchestrator $($Report.orchestratorVersion))")
    $l.Add('')
    $l.Add('Computer')
    foreach ($k in $Report.system.Keys) { $l.Add(('  {0,-15} {1}' -f $k, $Report.system[$k])) }
    $l.Add('')
    $l.Add('Windows Update')
    if ($Report.windowsUpdate) {
        $w = $Report.windowsUpdate
        $l.Add("  Result: $($w.status) ($($w.state)). $($w.reason)")
        $l.Add("  Installed: $($w.installed)  Skipped by policy: $($w.skipped)  Restarts: $($w.reboots)")
        # Update engine 2.2.0: the reconciled ledger (every offered update in one group); older results: the two counters, named.
        if ($w.Contains('ledger') -and $w.ledger) {
            $lg = $w.ledger; $in = $lg['installed']
            $l.Add("  Ledger (WDB search, not Settings): discovered $($lg['discovered']), attempted $($lg['attempted']), installed $($in['total']) (drivers $($in['drivers']), optional $($in['optional']), previews $($in['previews'])), superseded $($lg['superseded']), installed by Windows itself $($lg['alreadySatisfied']), excluded by policy $($lg['excludedTotal']), failed $($lg['failed']), need a person $($lg['needsPerson']), still applicable $($lg['remaining']); reconciled: $($lg['reconciled'])")
        } elseif ($w.Contains('installedOptional') -and $null -ne $w.installedOptional) { $l.Add("  Of these: drivers $($w.installedDrivers); updates Windows marks optional (drivers and previews included) $($w.installedOptional)") }
        foreach ($f in @($w.failedUpdates)) { $l.Add("  FAILED  $((@($f.kbs) -join ', ')) $($f.title) ($($f.attempts) attempts, $($f.lastHResult)$(if ($f.Contains('category') -and $f.category) { ", $($f.category)" }))") }
        # Engine 2.0.0: version, readiness, passes, categories, engine exceptions, drivers and devices.
        if ($w.Contains('engineVersion') -and $w.engineVersion) { $l.Add("  Engine: $($w.engineVersion)$(if ($w.Contains('stopReason') -and $w.stopReason) { "; stopped because: $($w.stopReason)" })") }
        if ($w.Contains('readiness') -and $w.readiness) { $rd = $w.readiness; $l.Add("  Readiness: $($rd['status']) after $($rd['searchAttempts']) search(es); restart before updating: $([bool] $rd['restartDone']); prerequisites installed first: $(@($rd['prerequisites']).Count)") }
        if ($w.Contains('passes') -and @($w.passes).Count) { $l.Add('  Passes: ' + ((@($w.passes) | ForEach-Object { "$($_['pass']) ($(@($_['updates']).Count))" }) -join ', ')) }
        if ($w.Contains('failedByCategory') -and $w.failedByCategory -and @($w.failedByCategory.Keys).Count) { $l.Add('  Failures by category: ' + ((@($w.failedByCategory.Keys) | ForEach-Object { "$_ $($w.failedByCategory[$_])" }) -join ', ')) }
        if ($w.Contains('engineExceptions')) { foreach ($x in @($w.engineExceptions)) { $l.Add("  ENGINE  $($x.operation): $($x.type) $($x.hresult) at line $($x.line) ($(@($x.updates).Count) update(s); not an update failure)") } }
        if ($w.Contains('notAttempted') -and @($w.notAttempted).Count) { $l.Add("  Not attempted after the engine stopped: $(@($w.notAttempted).Count) update(s)") }
        if ($w.Contains('drivers')) { foreach ($d in @($w.drivers)) { $dev = $d['device']; $l.Add("  DRIVER  $($d['title'])$(if ($dev) { " -> $($dev['model']) [$($dev['hardwareID'])]" })") } }
        if ($w.Contains('verification') -and $w.verification) { $v = $w.verification; $l.Add("  Final check: $($v['remainingOffered']) still offered, $(@($v['noLongerOffered']).Count) no longer offered (superseded or no longer applicable), $(@($v['devicesWithProblems']).Count) device(s) with problems, restart pending: $($v['rebootPending'])") }
        if ($w.Contains('technicianAction') -and $w.technicianAction) { $l.Add("  ACTION  $($w.technicianAction)") }
        # Engine 2.1.0: the truthful final state and the Settings refresh (never claimed as seen in Settings).
        if ($w.Contains('updateState') -and $w.updateState) { $l.Add("  Update state: $($w.updateState). $($w.updateStateText)") }
        if ($w.Contains('summary') -and $w.summary) { $sm = $w.summary; $l.Add("  Counts: installed $($sm['installed']), superseded $($sm['superseded']), not applicable $($sm['notApplicable']), excluded by policy $($sm['excluded']) (previews $($sm['previewsExcluded'])), download failed $($sm['downloadFailed']), install failed $($sm['installFailed']), remaining $($sm['remaining'])") }
        if ($w.Contains('settingsRefresh') -and $w.settingsRefresh) { $sr = $w.settingsRefresh; $l.Add("  Settings refresh: available $($sr['available']), requested $($sr['requested']), completed $($sr['completed']); Settings page display not verified. $($sr['message'])") }
        if ($w.Contains('requiresInteraction')) { foreach ($f in @($w.requiresInteraction)) { $l.Add("  PERSON  $((@($f.kbs) -join ', ')) $($f.title): needs a person to install it") } }
    } else { $l.Add('  Not part of this deployment.') }
    $l.Add('')
    $l.Add('Applications (WinGet)')
    if ($Report.applications) {
        $a = $Report.applications
        $l.Add("  Result: $($a.status) ($($a.state)). $($a.reason)")
        if ($Report.Contains('engineVerification') -and $Report.engineVerification) { $l.Add("  Engine: $($Report.engineVerification.message)") }
        if ($Report.logs.Contains('installationReport')) { $l.Add("  Installation report (URLs, SHA-256 values, timeline per application): $($Report.logs['installationReport'])") }
        $l.Add("  Restarts: $($a.reboots)")
        if ($a.Contains('verification') -and $a.verification) { $l.Add('  Confirmation: ' + (($a.verification.Keys | Where-Object { [int] $a.verification[$_] } | ForEach-Object { "$_ $($a.verification[$_])" }) -join ', ')) }
        foreach ($p in @($a.packages)) {
            $tries = $(if ($p.Contains('totalAttempts') -and [int] $p.totalAttempts -gt 1) { " [$($p.totalAttempts) attempts$(if ([int] $p.manualRetries) { ", $($p.manualRetries) manual retr$(if ([int] $p.manualRetries -eq 1) { 'y' } else { 'ies' })" })]" } else { '' })
            $how = $(if ($p.Contains('verification')) { " <$($p.verification)>" } else { '' })
            $l.Add(('  {0,-20} {1} ({2}:{3}){4}{5} {6}' -f $p.status, $p.name, $p.source, $p.packageIdentifier, $tries, $how, $p.message))
        }
        foreach ($s in @($a.additionalSoftware)) { $l.Add(('  {0,-20} {1} (Additional Software) {2}' -f $s.status, $s.name, $s.message)) }
    } else { $l.Add('  Not part of this deployment.') }
    # Application engine 1.8.0: measured timing for a physical comparison (never an estimate).
    $tm = $(if ($Report.applications -and $Report.applications.Contains('timing')) { $Report.applications.timing } else { $null })
    if ($tm -or ($Report.windowsUpdate -and $Report.windowsUpdate.Contains('startedUtc'))) {
        $l.Add('')
        if ($Report.applications -and $Report.applications.Contains('summary') -and $Report.applications.summary) {
            $sm = $Report.applications.summary
            $wall = $(if ($Report.Contains('startedUtc') -and $Report.Contains('generatedUtc')) { $x = ConvertTo-WddDate $Report.startedUtc; $y = ConvertTo-WddDate $Report.generatedUtc; if ($x -and $y) { "$([Math]::Round(($y - $x).TotalMinutes, 1)) min" } else { '-' } } else { '-' })
            $l.Add('Application summary')
            $l.Add("  Selected $($sm.selected), attempted $($sm.attempted), installed and verified $($sm.installedVerified) (engine reported $($sm.installedReported), already installed $($sm.alreadyInstalled)), failed $($sm.failed)")
            $l.Add("  Need a person $($sm.requiresInteraction), need a restart $($sm.requiresRestart), unavailable $($sm.unavailable), not attempted $($sm.notAttempted), skipped by policy $($sm.skippedByPolicy)")
            $l.Add("  Active installation time $(if ($null -ne $sm.activeMinutes) { "$($sm.activeMinutes) min" } else { '-' }); application stage $(if ($null -ne $sm.stageMinutes) { "$($sm.stageMinutes) min" } else { '-' }); whole deployment (wall clock) $wall; application restarts $($sm.reboots)")
            if ($sm.Contains('denominator')) { $l.Add("  Counted: $($sm.denominator)") }
            $pf = $(if ($Report.applications.Contains('performance')) { $Report.applications.performance } else { $null })
            if ($pf) {
                $l.Add("  Prefetch: $($pf.installedFromVerifiedDownload) installed from a verified download, $($pf.installedOnline) online; $($pf.waitingForPrefetchMinutes) min waiting for a download between installations (of $($pf.gapsBetweenInstallationsMinutes) min between installations); $($pf.retries) retries")
                if (@($pf.longestPrefetchWaits).Count) { $l.Add("  Longest waits for a download: $(@($pf.longestPrefetchWaits) -join ', ')") }
                $l.Add("  Not measured by this engine version: $(@($pf.notMeasured) -join ', ')")
            }
            $l.Add('')
        }
        $l.Add('Performance (measured on this computer; times in UTC)')
        $span = { param($a, $b) $x = ConvertTo-WddDate $a; $y = ConvertTo-WddDate $b; if ($x -and $y) { "$([Math]::Round(($y - $x).TotalMinutes, 1)) min" } else { '-' } }
        if ($Report.windowsUpdate -and $Report.windowsUpdate.Contains('startedUtc')) { $w = $Report.windowsUpdate; $l.Add("  Windows Update     : $($w.startedUtc) -> $($w['finishedUtc']) ($(& $span $w.startedUtc $w['finishedUtc'])), restarts $($w.reboots)") }
        if ($tm) {
            $l.Add("  Application stage  : $($tm['stageStartedUtc']) -> $($tm['stageFinishedUtc']) ($($tm['totalMinutes']) min in total, $($tm['activeMinutes']) min of active work)")
            $l.Add("  Waiting for updates: $($tm['waitForServicingMinutes']) min (from $($tm['waitForServicingStartedUtc']) until $($tm['servicingDoneUtc']))")
            $l.Add("  Downloads          : $($tm['downloadsStartedUtc']) -> $($tm['downloadsFinishedUtc']); $($tm['downloadedPackages']) package(s), $([Math]::Round([double] $tm['downloadedBytes'] / 1MB)) MB, $($tm['downloadSeconds']) s in total")
            $l.Add("  Installations      : $($tm['installationsStartedUtc']) -> $($tm['installationsFinishedUtc']); $($tm['installSeconds']) s in winget install")
            $l.Add("  Cache              : $($tm['cacheHits']) installed with their verified download, $($tm['cacheMisses']) downloaded again by WinGet, $($tm['notDownloadedAhead']) not downloaded ahead")
            $l.Add("  Restart downtime   : $($tm['restartDowntimeMinutes']) min")
            $l.Add("  Outcome            : $($tm['verified']) verified, $($tm['needsPerson']) need a person, $($tm['notAttempted']) not attempted, $($tm['failed']) failed")
            $slow = @(@($Report.applications.packages) | Where-Object { $_ -is [System.Collections.IDictionary] -and $_['timing'] -is [System.Collections.IDictionary] -and $null -ne $_['timing']['installSeconds'] } | Sort-Object { [double] $_['timing']['installSeconds'] } -Descending | Select-Object -First 15)
            if ($slow.Count) {
                $l.Add('  Slowest installations (install s / download s):')
                foreach ($p in $slow) { $l.Add(('    {0,8} / {1,-8} {2} ({3})' -f $p['timing']['installSeconds'], $(if ($null -ne $p['timing']['downloadSeconds']) { $p['timing']['downloadSeconds'] } else { '-' }), $p.name, $(if ($p['installMethod']) { $p['installMethod'] } else { '-' }))) }
            }
        }
    }
    $l.Add('')
    if ($Report.Contains('updatePolicy') -and $Report.updatePolicy) {
        $l.Add('Ongoing Windows Update policy (after the initial updates)')
        $l.Add("  $($Report.updatePolicy.status). $($Report.updatePolicy.message)")
        $l.Add('')
    }
    if ($Report.Contains('wifi') -and $Report.wifi) {
        $l.Add('Wi-Fi profile')
        $l.Add("  $($Report.wifi.status) ($($Report.wifi.profileName)). $($Report.wifi.message)")
        $l.Add('')
    }
    $l.Add('Hardware & drivers')
    $d = $Report.drivers
    if ($d -and $d.Contains('status')) {
        $l.Add("  Result: $($d.status) ($($d.state)). $($d.reason)")
        if ($d.health) { $l.Add("  Health: $($d.health.status)") }
        if ($d.summary) { $l.Add(('  Devices: {0}, healthy {1}, basic driver {2}, missing {3}, not working {4}, restart pending {5}, possible hardware issue {6}' -f $d.summary.devices, $d.summary.healthy, $d.summary.basicDriver, $d.summary.driverMissing, $d.summary.malfunctioning, $d.summary.restartPending, $d.summary.hardwareIssue)) }
        foreach ($x in @($d.installed)) { $l.Add("  INSTALLED  $($x.device) ($($x.source)$(if ($x.package) { " $($x.package.provider) $($x.package.version)" }))") }
        foreach ($x in @($d.manualActions)) { $l.Add("  MANUAL     $($x.text)") }
        if (@($d.optionalApplications).Count) { $l.Add("  Optional vendor applications (not installed by the driver stage): $(@($d.optionalApplications) -join ', ')") }
        $l.Add("  Details: $($d.report)")
    } elseif ($d -and $d.state -eq 'NotPartOfDeployment') {
        $l.Add('  Not part of this deployment; nothing was installed or changed.')
    } else {
        $l.Add('  Not implemented in this version; nothing was installed or changed.')
    }
    $l.Add('')
    if ($Report.Contains('devices') -and $Report.devices) {
        $dv = $Report.devices
        $l.Add('Device Manager (at the end of the deployment)')
        if (-not $dv.checked) { $l.Add("  Not checked: $($dv.error)") }
        elseif (-not @($dv.unresolved).Count) { $l.Add("  $($dv.devices) device(s); none reports a problem.") }
        else {
            $l.Add("  $($dv.devices) device(s); $(@($dv.unresolved).Count) need attention:")
            foreach ($d in @($dv.unresolved)) {
                $l.Add(('  {0,-20} {1} ({2}{3})' -f $d.kind, $d.name, $(if ($d.class) { "$($d.class), " }), $(if ($d.problemCode) { "code $($d.problemCode): $($d.problem)" } else { $d.problem })))
                if (@($d.hardwareIds).Count) { $l.Add("                       hardware ID: $(@($d.hardwareIds) -join '; ')") }
                $l.Add("                       $($d.note)")
                if ($d.Contains('driverSource') -and $d.driverSource) { $l.Add("                       $($d.driverSource)") }
            }
        }
        $l.Add('')
    }
    if ($Report.Contains('restartHistory') -and @($Report.restartHistory).Count) {
        $l.Add('Restarts during the deployment')
        foreach ($x in @($Report.restartHistory)) { $l.Add("  $($x.bootUtc)  $(if ($x.planned) { "planned ($($x.by)$(if ($x.reason) { ": $($x.reason)" }))" } else { 'UNEXPECTED (not scheduled by the deployment)' })") }
        $l.Add('')
    }
    if ($Report.Contains('office') -and $Report.office) {
        $o = $Report.office
        $l.Add("Microsoft Office: $($o.product)")
        $l.Add("  Installation: $($o.status) ($($o.state))$(if ($o.verified) { ', verified' })$(if ($o.alreadyInstalled) { ', was already installed' })$(if ($o.version) { ", version $($o.version)" }). $($o.detail)")
        if ($o.source) { $l.Add("  Installer: $($o.source.repository) commit $($o.source.installer.commit); configuration from branch $($o.source.configuration.branch) commit $($o.source.configuration.commit)") }
        $l.Add('  Installing Office does not activate it; see Activation.')
        $l.Add('')
    }
    if ($Report.Contains('activation') -and $Report.activation) {
        $a = $Report.activation
        $l.Add('Activation (separate from the installation results)')
        foreach ($k in 'windows', 'office') {
            $e = $a[$k]
            $label = $(if ($k -eq 'windows') { 'Windows' } else { 'Office ' })
            if ($e) { $l.Add("  ${label}: $($e['status'])$(if ($e['verified']) { ' (verified by the licensing service)' }). $($e['message'])") }
            elseif ([string] $a.plan[$k]['action'] -ne 'none') { $l.Add("  ${label}: not attempted.") }
            else { $l.Add("  ${label}: no activation was requested.") }
        }
        $l.Add('')
    }
    if ($Report.Contains('restartCoordination') -and $Report.restartCoordination) {
        $rc = $Report.restartCoordination
        $l.Add('Restart required by Windows (at the end of the deployment)')
        $l.Add("  $(if ($rc.outstanding) { "OUTSTANDING: $(@($rc.reasons) -join '; ')$(if ($rc.message) { " $($rc.message)" })" } else { 'None outstanding.' })  Automatic restarts by the deployment: $($rc.automaticRestarts).")
        foreach ($h in @($rc.history)) { $l.Add("  $($h.atUtc)  automatic restart $($h.restart): $(@($h.reasons) -join '; ')") }
        $l.Add('')
    }
    if ($Report.Contains('updateRecheck') -and $Report.updateRecheck) {
        $l.Add('Windows Update re-check (after the stages finished)')
        $l.Add("  $($Report.updateRecheck['status']): $($Report.updateRecheck['message'])")
        $l.Add('')
    }
    if ($Report.Contains('recoveries') -and @($Report.recoveries).Count) {
        $l.Add('Recoveries')
        foreach ($x in @($Report.recoveries)) { $l.Add("  $($x.atUtc)  $($x.action) by $($x.by)$(if ($x.Contains('stage')) { ": $($x.stage)" })$(if ($x.Contains('reason') -and $x.reason) { " ($($x.reason))" })$(if ([string] $x.action -like 'Automatic*' -and @($x.refused).Count) { ' - FAILED' })") }
        $l.Add('')
    }
    # Schema 12: temporary deployment settings.
    if ($Report.Contains('power') -and $Report.power) {
        $pw = $Report.power
        $l.Add('Power plan during the deployment (no automatic sleep)')
        $l.Add("  Original plan : $(if ($pw.originalScheme) { "$($pw.originalScheme['name']) ($($pw.originalScheme['guid']))" } else { 'not recorded' })")
        $l.Add("  Temporary plan: $(if ($pw.temporaryScheme) { "$($pw.temporaryScheme['name']) ($($pw.temporaryScheme['guid']))" } else { 'not created' }); turned on $(if ($pw.activatedUtc) { $pw.activatedUtc } else { 'never' })")
        $rs = $pw.restoration
        $l.Add("  Restoration   : $(if (-not $rs.attempted) { 'not attempted yet' } elseif ($rs.succeeded) { $(if ($rs.exact) { 'succeeded (verified)' } else { 'succeeded with a fallback' }) } else { 'FAILED' }) - $($pw.status). $($pw.message)")
        if ($pw.detail -and $pw.detail -ne $pw.message) { $l.Add("                  $($pw.detail)") }
        if ($pw.technicianAction) { $l.Add("  ACTION  $($pw.technicianAction)") }
        $l.Add('')
    }
    if ($Report.Contains('autoLogon') -and $Report.autoLogon) {
        $al = $Report.autoLogon
        $l.Add('Automatic sign-in (only for the deployment)')
        $l.Add("  $($al.status)$(if ($al.user) { " (account $($al.user))" }). $($al.message)")
        if ($al.technicianAction) { $l.Add("  ACTION  $($al.technicianAction)") }
        $l.Add('')
    }
    # Schema 13: display scaling.
    if ($Report.Contains('display') -and $Report.display) {
        $ds = $Report.display
        $l.Add('Display scaling (after the graphics drivers)')
        $l.Add("  $($ds.status). $($ds.message)")
        foreach ($d in @($ds.displays)) { $l.Add("  - $(if ($d.name) { $d.name } else { 'Display' }): $($d.width) x $($d.height)$(if ($d.diagonalInches) { ", $($d.diagonalInches) in" }) -> $(if ($null -ne $d.percent) { "$($d.percent)%" } else { 'unknown' })") }
        if ($ds.followUp) { $l.Add("  $($ds.followUp)") }
        $l.Add('')
    }
    # Schema 14: Start menu and virtual printers.
    if ($Report.Contains('experience') -and $Report.experience) {
        $ex = $Report.experience
        $l.Add("Start menu, printers and Windows features (Windows build $($ex.windowsBuild))")
        $names = @{ startPins = 'Start pins'; pinTargets = 'Pinned items'; allAppsView = 'All apps view'; recentActivity = 'Recent activity'; printToPdf = 'Microsoft Print to PDF'; xpsWriter = 'Microsoft XPS Document Writer'; oneNotePrinter = 'OneNote printer'; driveLabel = 'System drive label' }
        foreach ($k in @($ex.items.Keys)) { $it = $ex.items[$k]; $l.Add("  $(if ($names.ContainsKey($k)) { $names[$k] } else { $k }): $($it.status). $($it.message)$(if ($it.followUp) { " $($it.followUp)" })") }
        $l.Add('')
    }
    if ($Report.Contains('securitySoftware') -and $Report.securitySoftware) {
        $ss = $Report.securitySoftware
        $l.Add('Security software (installed last)')
        $l.Add("  $($ss.status) $(if ($ss.releasedUtc) { "(started $($ss.releasedUtc), after the main deployment)" })")
        foreach ($p in @($ss.packages)) { $l.Add("  $($p.name): $($p.status), $($p.verification). $($p.message)".TrimEnd()) }
        if (@($ss.registeredAntivirus).Count) { $l.Add("  Registered with Windows Security: $((@($ss.registeredAntivirus) | ForEach-Object { "$($_.name) ($(if ($_.enabled) { 'on' } else { 'off' })$(if (-not $_.upToDate) { ', definitions out of date' }))" }) -join '; ')") }
        elseif ($ss.registrationError) { $l.Add("  Windows Security registration not read: $($ss.registrationError)") }
        $l.Add('')
    }
    if ($Report.Contains('inventory') -and $Report.inventory) {
        $iv = $Report.inventory
        $l.Add('Inventories for the Start Menu Organizer (read-only, nothing changed)')
        if ($iv['startMenu']) { $l.Add("  Start menu: $($iv.startMenu['shortcuts']) shortcuts, $($iv.startMenu['uninstallShortcuts']) uninstall shortcuts, $($iv.startMenu['singleAppFolders']) single-app folders, $($iv.startMenu['packagedApps']) packaged apps (reports\start-menu-inventory.txt)") }
        if ($iv['startup']) { $l.Add("  Startup: $($iv.startup['entries']) entries, $($iv.startup['enabled']) enabled, $($iv.startup['proposedDisable']) proposed to disable (reports\startup-inventory.txt)") }
        foreach ($x in @($iv['errors'])) { if ($x) { $l.Add("  Not collected: $x") } }
        $l.Add('')
    }
    $l.Add('Incomplete stages')
    if (@($Report.incompleteStages).Count) { foreach ($x in $Report.incompleteStages) { $l.Add("  - $x") } } else { $l.Add('  None.') }
    $l.Add('')
    $l.Add('Errors')
    if (@($Report.errors).Count) { foreach ($x in $Report.errors) { $l.Add("  - $x") } } else { $l.Add('  None.') }
    $l.Add('')
    $l.Add('Remaining tasks')
    foreach ($x in $Report.remainingTasks) { $l.Add("  - $x") }
    $l.Add('')
    if ($Report.Contains('outstanding')) {
        $l.Add('Outstanding work (kept for recovery)')
        if (@($Report.outstanding).Count) {
            foreach ($x in $Report.outstanding) { $l.Add(('  {0,-22} {1} [{2}]: {3}' -f $x.lifecycle, $x.name, $x.operationId, $x.action)) }
        } else { $l.Add('  None.') }
        $l.Add('')
    }
    if ($Report.Contains('health') -and $Report.health) {
        $l.Add('Deployment verification (Phase 9, read-only)')
        $l.Add("  $($Report.health.status): $($Report.health.summary)")
        $l.Add("  Dashboard: $($Report.health.technicianReport)")
        $l.Add('')
    }
    if ($Report.Contains('restoration') -and $Report.restoration) {
        $x = $Report.restoration
        $l.Add('Application restoration')
        if ($x.counts) { $l.Add('  ' + (($x.counts.Keys | Sort-Object | ForEach-Object { "$_ $($x.counts[$_])" }) -join ', ')) }
        if ($x.backupId) { $l.Add("  Settings backup $($x.backupId): $($x.backup.status). $($x.backup.message)") }
        foreach ($s in @($x.settings)) { $l.Add(('  {0,-32} {1}: {2}' -f $s.name, $s.outcome, $s.detail)) }
        $l.Add("  Details: $($x.file)")
        $l.Add('')
    }
    $l.Add('Logs')
    foreach ($k in $Report.logs.Keys) { $l.Add(('  {0,-14} {1}' -f $k, $Report.logs[$k])) }
    $l.Add('')
    $l.Add("Recovery: $($Report.recovery)")
    if ($Report.Contains('recoveryCommands') -and $Report.recoveryCommands) {
        foreach ($k in $Report.recoveryCommands.Keys) { $l.Add(('  {0,-12} {1}' -f $k, $Report.recoveryCommands[$k])) }
    }
    return ($l -join "`r`n") + "`r`n"
}

function Write-WddReport {
    param($Report, [hashtable] $Paths)
    Write-WddJson $Paths.ReportJson $Report
    [System.IO.File]::WriteAllText($Paths.ReportText, (Format-WddReport $Report), (New-Object System.Text.UTF8Encoding($true)))
}

<#
    Ends the deployment: report, marker, event, shortcuts, monitor task removal. State is kept.
#>
function Complete-WddDeployment {
    param([hashtable] $Manifest, [hashtable] $Paths, [hashtable] $State, $Snapshot, [switch] $DeadlineReached)
    if (Get-Command Step-WddUpdatePolicy -ErrorAction SilentlyContinue) { $null = Step-WddUpdatePolicy $Manifest $Paths $State $Snapshot -Force }
    $overall = Get-WddOverall $Snapshot.stages -DeadlineReached:$DeadlineReached
    # A policy that could not be applied is a follow-up, never a silent success.
    if ($overall -eq 'Succeeded' -and $Manifest.ContainsKey('updatePolicy') -and $Manifest.updatePolicy -and -not ($State.ContainsKey('updatePolicy') -and $State.updatePolicy -and $State.updatePolicy.status -in 'Applied', 'AlreadyApplied')) { $overall = 'CompletedWithFollowUp' }
    # Orchestrator 1.2.0: devices that still need attention are a follow-up too.
    $State.deviceReport = Get-WddDeviceReport
    # Orchestrator 1.3.0: the check runs after the deployment's last restart (the boot it ran in is recorded).
    try { $State.deviceReport.bootUtc = (Get-WddBootTime).ToString('o') } catch { }
    if ($overall -eq 'Succeeded' -and (@($State.deviceReport.unresolved).Count -or -not $State.deviceReport.checked)) { $overall = 'CompletedWithFollowUp' }
    # A restart Windows still needs, or updates Windows still offers, is a follow-up too.
    if ($overall -eq 'Succeeded' -and ((Test-WddRestartOutstanding $State) -or ($State['updateRecheck'] -is [hashtable] -and [string] $State['updateRecheck']['status'] -in 'Remaining', 'CheckFailed'))) { $overall = 'CompletedWithFollowUp' }
    # Schema 9: activation that needs a person is a follow-up, never an installation failure.
    if ($overall -eq 'Succeeded' -and (Get-Command Test-WddActivationAttention -ErrorAction SilentlyContinue) -and (Test-WddActivationAttention $State)) { $overall = 'CompletedWithFollowUp' }
    if ($overall -eq 'Succeeded' -and $Manifest.ContainsKey('activation') -and $Manifest.activation -and $State['activation'] -isnot [hashtable]) { $overall = 'CompletedWithFollowUp' }
    $reason = if ($DeadlineReached -and -not $Snapshot.allFinal) { "The deployment deadline ($($State.deadlineUtc)) passed before every stage finished." } elseif (@($Snapshot.stages).Count -eq 0) { 'No post-installation stage was enabled.' } else { 'Every enabled stage has a final result.' }
    # Schema 12: the deployment has ended (whatever its result): the original power plan comes back and
    # the deployment-only automatic sign-in is switched off, before the report and the health check.
    if (Get-Command Restore-WddTemporaryOverrides -ErrorAction SilentlyContinue) {
        [void] (Restore-WddTemporaryOverrides $Paths $(if ($DeadlineReached -and -not $Snapshot.allFinal) { 'deployment ended at its deadline' } else { "deployment finished ($overall)" }))
        $pv = Get-WddPowerView $Paths
        if ($pv) { $Snapshot.power = $pv }
    }
    # Schema 13: display scaling after the drivers and the last restart (never fails the deployment).
    if ($Manifest.ContainsKey('display') -and $Manifest.display -and (Get-Command Invoke-WddDisplayScaling -ErrorAction SilentlyContinue)) {
        try { $Snapshot.display = Invoke-WddDisplayScaling $Manifest $Paths $State } catch { Write-WddLog "Display scaling could not run: $($_.Exception.Message)" 'WARN' }
    }
    # Schema 14: one-time Start pins, the All apps view and the virtual printers, after the applications
    # and Office (never fails the deployment).
    # Schema 15: already done before the security software was released: its saved result is used (not run twice).
    $exFile = Join-Path $Paths.Root 'reports\windows-experience.json'
    if ($Manifest.ContainsKey('experience') -and $Manifest.experience -and $State['experience'] -is [System.Collections.IDictionary] -and $State.experience['beforeSecurity'] -and (Test-Path -LiteralPath $exFile)) {
        $Snapshot.experience = Read-WddJson $exFile
    } elseif ($Manifest.ContainsKey('experience') -and $Manifest.experience -and (Get-Command Invoke-WddWindowsExperience -ErrorAction SilentlyContinue)) {
        try { $Snapshot.experience = Invoke-WddWindowsExperience $Manifest $Paths $State } catch { Write-WddLog "Start menu and printer settings could not run: $($_.Exception.Message)" 'WARN' }
    }
    # Schema 15: read-only inventories of the finished computer (after the security software).
    if (Get-Command Invoke-WdiInventory -ErrorAction SilentlyContinue) {
        $sid = $(if (Get-Command Get-WdxUserSid -ErrorAction SilentlyContinue) { Get-WdxUserSid $State } elseif ($State['initializedBy']) { try { ([Security.Principal.NTAccount] [string] $State['initializedBy']).Translate([Security.Principal.SecurityIdentifier]).Value } catch { '' } } else { '' })
        try { $Snapshot.inventory = Invoke-WdiInventory (Join-Path $Paths.Root 'reports') $sid } catch { Write-WddLog "Inventories could not be collected: $($_.Exception.Message)" 'WARN' }
    }
    $report = New-WddReport $Manifest $Paths $State $Snapshot $overall $reason
    Write-WddReport $report $Paths
    $now = (Get-WddNow).ToString('o')
    Write-WddJson $Paths.Marker ([ordered]@{ status = $overall; finishedUtc = $now; report = $Paths.ReportJson })
    $State.status = 'Completed'; $State.overall = $overall; $State.completedUtc = $now; $State.message = $reason
    Save-WddState $Paths $State
    $Snapshot.deploymentState = 'Completed'
    $Snapshot.overall = $overall
    Set-WddSnapshotOutcome $Snapshot $State
    Write-WddJson $Paths.Status $Snapshot
    Write-WddLog "FINISHED: $overall. $reason Report: $($Paths.ReportText)" $(if ($overall -eq 'Succeeded') { 'INFO' } else { 'WARN' })
    $eventId = switch ($overall) { 'Succeeded' { 3100 } 'CompletedWithFollowUp' { 3101 } 'CompletedWithFailures' { 3102 } 'Failed' { 3103 } default { 3104 } }
    Write-WddEvent $eventId "Deployment $($Manifest.packageId) finished: $overall. $reason Report: $($Paths.ReportText)" $(if ($overall -eq 'Succeeded') { 'Information' } elseif ($overall -eq 'Failed') { 'Error' } else { 'Warning' })
    Add-WddActivity $Paths "Deployment finished: $overall. $reason$(if (@($report.devices.unresolved).Count) { " $(@($report.devices.unresolved).Count) device(s) need attention." }) Report: $($Paths.ReportText)" $(if ($overall -eq 'Succeeded') { 'info' } elseif ($overall -eq 'Failed') { 'error' } else { 'warning' })
    # Phase 9: verify what the stages reported against Windows itself, now that the state says Completed.
    $health = $null
    if (Get-Command Invoke-WdhAfterDeployment -ErrorAction SilentlyContinue) {
        try { $health = Invoke-WdhAfterDeployment $Manifest $Paths } catch { Write-WddLog "Deployment verification could not run: $($_.Exception.Message)" 'WARN' }
        if ($health) {
            $report.health = [ordered]@{ status = $health.Status; summary = [string] $health.Report.overall.summary; readyForDelivery = [bool] $health.Report.overall.readyForDelivery; verificationId = [string] $health.Report.verificationId
                                         report = $health.Path; technicianReport = (Join-Path $health.Directory 'technician-report.html'); customerReport = (Join-Path $health.Directory 'customer-handoff.html') }
            Write-WddReport $report $Paths
        }
    }
    # Schema 15: copies of the real report files in one folder (not shortcuts).
    try { $exported = Export-WddReportFiles $Manifest $Paths $(if ($health) { [string] $health.Path } else { '' }); $report.exportedReports = $exported; Write-WddReport $report $Paths; Copy-Item -LiteralPath $Paths.ReportText -Destination (Join-Path $exported 'deployment-report.txt') -Force -ErrorAction SilentlyContinue; Copy-Item -LiteralPath $Paths.ReportJson -Destination (Join-Path $exported 'deployment-report.json') -Force -ErrorAction SilentlyContinue }
    catch { Write-WddLog "Could not copy the report files: $($_.Exception.Message)" 'WARN' }
    try {
        Remove-WddShortcut 'Deployment progress'
        New-WddShortcut 'Deployment report' (Join-Path $env:SystemRoot 'System32\notepad.exe') "`"$($Paths.ReportText)`"" 'Windows Deployment Builder: deployment report'
        if ($health) {
            $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
            New-WddShortcut $script:HealthShortcut $ps "-NoProfile -ExecutionPolicy Bypass -File `"$([IO.Path]::GetFullPath($script:HealthScript))`" -Mode Dashboard -Elevate" 'Windows Deployment Builder: verify the deployment (read-only) and open the health report'
        }
    } catch { Write-WddLog "Could not update the desktop shortcuts: $($_.Exception.Message)" 'WARN' }
    try { Unregister-WddTask '\WindowsDeploymentBuilder\' 'Deployment' } catch { Write-WddLog "Could not remove the monitor task: $($_.Exception.Message)" 'WARN' }
    # Orchestrator 1.2.0: the progress window no longer opens at sign-in.
    try { Unregister-WddTask '\WindowsDeploymentBuilder\' 'Progress' } catch { Write-WddLog "Could not remove the progress window task: $($_.Exception.Message)" 'WARN' }
    return $overall
}

if ($script:CompleteMain) {
    $package = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
    $manifest = Read-WddManifest (Join-Path $package 'deployment-manifest.json')
    $paths = Get-WddPaths $manifest.dataRoot
    Initialize-WddLogging $paths
    $state = (Read-WddDeploymentState $paths).State
    if (-not $state) { Write-Output 'No deployment state found.'; exit 1 }
    $snapshot = Get-WddSnapshot $manifest $paths $state
    if ($script:CompleteArgs.Finish) {
        $overall = Complete-WddDeployment $manifest $paths $state $snapshot -DeadlineReached
        Write-Output "Deployment ended: $overall. Report: $($paths.ReportText)"
    } else {
        $report = New-WddReport $manifest $paths $state $snapshot $snapshot.overall 'Preview of the current state (the deployment continues).'
        Format-WddReport $report
    }
    exit 0
}
