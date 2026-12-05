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

    Post-deployment 5 (contract section 5; functions called by the orchestrator):
      - Get-WddDeviceReadiness: read-only device readiness (missing drivers, hardware failures,
        signature failures, disabled, other; generic drivers; restart pending; hardware IDs and the
        official source of a driver) and graphics readiness (adapter, provider, version, Microsoft
        Basic Display Adapter, monitors, current and recommended mode, where the driver came from).
      - Write-WddPrimaryReport: reports\deployment-report-primary.txt/.json before the security
        software, never overwritten, copied to Public Documents\WDB Reports\<package id>.
      - Invoke-WddSecurityVerification: reports\security-result.json, verified with Windows Security
        Center; the final report never calls the deployment complete while that stage has no outcome.
      - Invoke-WddPreSecurityHooks: no-op placeholders for the future Start Menu Organizer and
        startup cleanup stages.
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
        $d = ConvertFrom-WddProductState ([int] $a.productState)
        $list += , [ordered]@{ name = [string] $a.displayName; enabled = $d.enabled; upToDate = $d.upToDate; productState = $d.productState; scanner = $d.scanner }
    }
    return , $list
}

<#
    Post-deployment 5: the SecurityCenter2 productState value in words. Microsoft does not document
    this WMI value; the decode is the widely used one (bits 12-15: scanner 0 off, 1 on, 2 snoozed,
    3 expired; bits 4-7: definitions 0 up to date). Only "on" counts as protection; an expired or
    snoozed product is NOT protecting (the earlier decode counted "expired" as on). Windows Security
    itself stays the authority; the report says so.
#>
function ConvertFrom-WddProductState {
    param([int] $State)
    $scan = ($State -shr 12) -band 0xF
    $names = @{ 0 = 'off'; 1 = 'on'; 2 = 'snoozed'; 3 = 'expired' }
    [ordered]@{ productState = $State; hex = ('0x{0:X6}' -f $State); scanner = $(if ($names.ContainsKey($scan)) { $names[$scan] } else { "unknown ($scan)" }); enabled = ($scan -eq 1); upToDate = ((($State -shr 4) -band 0xF) -eq 0) }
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
        # Post-deployment 5: the primary report (unchanged copy), the security result and the display result.
        'deployment-report-primary.txt' = (Join-Path $Paths.Root 'reports\deployment-report-primary.txt'); 'deployment-report-primary.json' = (Join-Path $Paths.Root 'reports\deployment-report-primary.json')
        'security-result.json' = (Join-Path $Paths.Root 'reports\security-result.json'); 'display-scaling.json' = (Join-Path $Paths.Root 'reports\display-scaling.json')
        'health-report.json' = $HealthJson
        # Schema 18: the Start Menu Organizer and startup cleanup reports, and the readable health reports.
        'start-menu-organizer.txt' = (Join-Path $Paths.Root 'reports\start-menu\start-menu-organizer.txt'); 'start-menu-organizer.json' = (Join-Path $Paths.Root 'reports\start-menu\start-menu-organizer.json')
        'startup-cleanup.txt' = (Join-Path $Paths.Root 'reports\startup\startup-cleanup.txt'); 'startup-cleanup.json' = (Join-Path $Paths.Root 'reports\startup\startup-cleanup.json')
        'health-technician-report.html' = $(if ($HealthJson) { Join-Path (Split-Path -Parent $HealthJson) 'technician-report.html' } else { '' })
        'health-customer-handoff.html' = $(if ($HealthJson) { Join-Path (Split-Path -Parent $HealthJson) 'customer-handoff.html' } else { '' })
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

<#
    Present Plug and Play devices (read-only): name, class, problem code, up to five hardware IDs, the
    driver service and manufacturer, and the instance id. The instance id is reported only for ROOT\
    software devices (legacy drivers have no hardware ID); a hardware instance id can contain a serial
    number and never leaves this function's callers.
#>
function Get-WddPnpDevices {
    @(Get-CimInstance -ClassName Win32_PnPEntity -ErrorAction Stop | Where-Object { $_.Present -ne $false } | ForEach-Object {
        @{ name = [string] $_.Name; class = [string] $_.PNPClass; problemCode = $(if ($null -ne $_.ConfigManagerErrorCode) { [int] $_.ConfigManagerErrorCode } else { 0 })
           hardwareIds = @(@($_.HardwareID) | Where-Object { $_ } | Select-Object -First 5); service = [string] $_.Service; manufacturer = [string] $_.Manufacturer; deviceId = [string] $_.PNPDeviceID }
    })
}

<#
    Post-deployment 5: graphics adapters (read-only, Win32_VideoController and the signed-driver record
    of the display class): name, PnP id, driver version, the INF provider and the current mode. The
    tests simulate it; under WDB_NO_SYSTEM_CHANGES it refuses to read the computer.
#>
function Get-WddGraphicsAdapters {
    if ($env:WDB_NO_SYSTEM_CHANGES) { throw 'Reading the graphics adapters refused: WDB_NO_SYSTEM_CHANGES is set (test run).' }
    $signed = @{}
    foreach ($s in @(Get-CimInstance -ClassName Win32_PnPSignedDriver -Filter "DeviceClass='DISPLAY'" -ErrorAction SilentlyContinue)) { if ($s.DeviceID) { $signed[([string] $s.DeviceID).ToUpperInvariant()] = $s } }
    $list = @()
    foreach ($v in @(Get-CimInstance -ClassName Win32_VideoController -ErrorAction Stop)) {
        $pnp = [string] $v.PNPDeviceID
        $sd = $(if ($pnp -and $signed.ContainsKey($pnp.ToUpperInvariant())) { $signed[$pnp.ToUpperInvariant()] } else { $null })
        $list += , @{ name = ([string] $v.Name).Trim(); pnpId = $pnp; driverVersion = [string] $v.DriverVersion
                      provider = $(if ($sd -and $sd.DriverProviderName) { [string] $sd.DriverProviderName } else { [string] $v.AdapterCompatibility })
                      currentWidth = [int] $v.CurrentHorizontalResolution; currentHeight = [int] $v.CurrentVerticalResolution }
    }
    return , $list
}

<# Post-deployment 5: active monitors (read-only, WMI root\wmi): name and the EDID preferred mode (0 x 0 when not reported). Refused under WDB_NO_SYSTEM_CHANGES. #>
function Get-WddMonitors {
    if ($env:WDB_NO_SYSTEM_CHANGES) { throw 'Reading the monitors refused: WDB_NO_SYSTEM_CHANGES is set (test run).' }
    $basic = @(Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorBasicDisplayParams -ErrorAction Stop)
    $modes = @(Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorListedSupportedSourceModes -ErrorAction SilentlyContinue)
    $list = @()
    foreach ($b in $basic) {
        if (-not $b.Active) { continue }
        $m = @($modes | Where-Object { [string] $_.InstanceName -eq [string] $b.InstanceName } | Select-Object -First 1)
        $w = 0; $h = 0
        if ($m.Count -and $m[0].MonitorSourceModes) {
            $all = @($m[0].MonitorSourceModes); $i = [int] $m[0].PreferredMonitorSourceModeIndex
            if ($i -ge 0 -and $i -lt $all.Count) { $w = [int] $all[$i].HorizontalActivePixels; $h = [int] $all[$i].VerticalActivePixels }
        }
        $list += , @{ id = [string] $b.InstanceName; name = ''; width = $w; height = $h }
    }
    return , $list
}

# Post-deployment 5: device classification (contract section 5). Kinds of a problem: missingDriver,
# hardwareFailure, signature, disabled, other. A problem code alone rarely proves a missing driver.
$script:WddUsbEnumerationPattern = '(?i)(DEVICE_DESCRIPTOR_FAILURE|CONFIG_DESCRIPTOR_FAILURE|RESET_FAILURE|SET_ADDRESS_FAILURE)'
$script:WddHardwareCodes = @(12, 24, 29, 41, 43)
$script:WddDriverFaultCodes = @(1, 3, 10, 18, 19, 31, 32, 37, 39, 40, 48)
$script:WddGenericDisplayPattern = '(?i)^(Microsoft Basic Display Adapter|Standard VGA Graphics Adapter)$'
$script:WddUsbEnumerationNote = 'The USB device did not answer Windows correctly (descriptor or reset failure). This usually means a hardware, cable, hub or port problem, not a missing driver: reconnect it, try another port (preferably one directly on the computer), another cable, or check the device. No driver is recommended for this error.'
$script:WddSignatureNote = 'Windows could not verify the digital signature of this driver (code 52), so it was not loaded. This is not a missing driver. Update the software or device that installed it to a version with a correctly signed driver (from its publisher), or uninstall that software. Do not turn off driver signature enforcement, Secure Boot or memory integrity.'

<#
    One device in words: state ok | problem | pendingRestart | generic | notConnected; kind (for a
    problem); detail (unknownDevice, usbEnumeration, driverProblem, basicDisplay, genericAudio ...).
#>
function Get-WddDeviceVerdict {
    param($Device)
    $code = [int] $Device['problemCode']; $name = [string] $Device['name']; $class = [string] $Device['class']
    $ids = @(@($Device['hardwareIds']) | Where-Object { $_ })
    $unknown = ($class -eq 'Unknown' -or -not $name -or $name -match '(?i)^unknown device$')
    $usb = (@($ids | Where-Object { [string] $_ -match $script:WddUsbEnumerationPattern }).Count -gt 0) -or $name -match '(?i)(Descriptor Request Failed|Port Reset Failed|Set Address Failed)'
    $v = { param([string] $State, [string] $Kind, [string] $Detail) [ordered]@{ state = $State; kind = $Kind; detail = $Detail } }
    if ($code -in 45, 47) { return & $v 'notConnected' '' '' }
    if ($code -eq 22) { return & $v 'problem' 'disabled' 'disabledByUser' }
    if ($usb -and ($code -ne 0 -or $unknown)) { return & $v 'problem' 'hardwareFailure' 'usbEnumeration' }
    if ($code -eq 14) { return & $v 'pendingRestart' '' 'restartRequired' }
    if ($code -eq 52) { return & $v 'problem' 'signature' 'signatureNotVerified' }
    if ($code -eq 28) { return & $v 'problem' 'missingDriver' $(if ($unknown) { 'unknownDevice' } else { 'noDriver' }) }
    if ($unknown -and $code -in 0, 1, 18, 39) { return & $v 'problem' 'missingDriver' 'unknownDevice' }
    if ($code -in $script:WddHardwareCodes) { return & $v 'problem' 'hardwareFailure' $(if ($code -in 12, 29) { 'firmwareOrResources' } else { 'deviceReportedProblem' }) }
    if ($code -in $script:WddDriverFaultCodes) { return & $v 'problem' 'other' 'driverProblem' }
    if ($code -ne 0) { return & $v 'problem' 'other' "code$code" }
    if (($class -eq 'Display' -or -not $class) -and ($name -match $script:WddGenericDisplayPattern -or [string] $Device['service'] -ieq 'BasicDisplay')) { return & $v 'generic' '' 'basicDisplay' }
    if ($class -eq 'MEDIA' -and $name -match '(?i)^High Definition Audio Device$') { return & $v 'generic' '' 'genericAudio' }
    return & $v 'ok' '' ''
}

<# The hardware IDs to report; a ROOT\ software device without one is reported by its instance id (no serial numbers in those). #>
function Get-WddReportableIds {
    param($Device)
    $ids = @(@($Device['hardwareIds']) | Where-Object { $_ } | ForEach-Object { [string] $_ })
    if (-not $ids.Count -and [string] $Device['deviceId'] -match '(?i)^ROOT\\') { $ids = @([string] $Device['deviceId']) }
    return , $ids
}

<# What to do about one device, from evidence only (verdict, hardware ID, PCI class name); never a driver guessed from a display name. #>
function Get-WddDeviceGuidance {
    param($Device, $Verdict)
    $name = [string] $Device['name']; $class = [string] $Device['class']; $code = [int] $Device['problemCode']
    $ids = Get-WddReportableIds $Device; $ids = @($ids)
    $words = $(if ($code -and $script:WddProblemCodes.ContainsKey($code)) { $script:WddProblemCodes[$code] } elseif ($code) { "problem code $code" } else { '' })
    $o = [ordered]@{ vendor = ''; source = ''; note = '' }
    switch ($Verdict.kind) {
        'hardwareFailure' {
            if ($Verdict.detail -eq 'usbEnumeration') { $o.note = $script:WddUsbEnumerationNote }
            elseif ($Verdict.detail -eq 'firmwareOrResources') { $o.note = "Device Manager reports code ${code}: $words. Check the device's setting in the UEFI/BIOS setup; Windows Deployment Builder never changes firmware settings. No driver is recommended for it." }
            else { $o.note = "The device reported a hardware problem (code ${code}: $words). This is a malfunction, not a missing driver: check the device, its seating, cables and power. No driver is recommended for it." }
            return $o
        }
        'signature' {
            $o.note = $script:WddSignatureNote
            if ($name -match '(?i)^SAS(KUTIL|DIFSV|ENUM|WINLO)' -or (@($ids) -join ' ') -match '(?i)LEGACY_SAS(KUTIL|DIFSV|ENUM|WINLO)') { $o.source = 'Installed by SUPERAntiSpyware (SASKUTIL and SASDIFSV are its kernel drivers): update it from superantispyware.com, or uninstall it if it is not needed.' }
            else { $o.source = 'Update or uninstall the software or device that installed this driver (its publisher''s support page).' }
            return $o
        }
        'disabled' { $o.note = 'Disabled in Device Manager (code 22). A disabled device is not treated as broken; enable it only if it should be used.'; return $o }
    }
    if ($Verdict.state -eq 'pendingRestart') { $o.note = 'Restart the computer to finish installing its driver.'; return $o }
    foreach ($id in $ids) { if ([string] $id -match '(?i)VEN_([0-9A-F]{4})') { $v = $Matches[1].ToUpperInvariant(); $o.vendor = $(if ($script:WddPciVendors.ContainsKey($v)) { $script:WddPciVendors[$v] } else { "PCI vendor $v" }); break } }
    $chipset = $name -match '(?i)(SM ?Bus Controller|PCI Memory Controller|PCI Simple Communications Controller|PCI Data Acquisition|Base System Device|PCI Encryption|Signal Processing Controller)'
    $graphics = $class -eq 'Display' -or $name -match '(?i)(Video Controller|Basic Display Adapter|3D Video Controller)'
    if ($chipset) {
        $o.source = switch ($o.vendor) {
            'Intel' { 'Chipset driver: Intel Chipset Device Software (Intel''s chipset INF files, intel.com) or the motherboard/computer manufacturer''s support page for this model.' }
            'AMD' { 'Chipset driver: AMD Chipset Software (amd.com/support) or the motherboard/computer manufacturer''s support page for this model.' }
            default { 'Chipset driver: the motherboard or computer manufacturer''s support page for this model.' }
        }
    } elseif ($graphics) {
        $o.source = switch ($o.vendor) {
            'NVIDIA' { 'Graphics driver: nvidia.com/drivers (or NVIDIA App), or the computer manufacturer''s support page for laptops.' }
            'AMD' { 'Graphics driver: AMD Software: Adrenalin Edition (amd.com/support), or the computer manufacturer''s support page for laptops.' }
            'Intel' { 'Graphics driver: Intel Driver & Support Assistant (intel.com), or the computer manufacturer''s support page for laptops.' }
            default { 'Graphics driver: the graphics card or computer manufacturer''s support page.' }
        }
    } elseif ($Verdict.detail -eq 'genericAudio') {
        $o.source = 'Audio driver (optional): the motherboard or computer manufacturer''s support page, or Windows Update; the generic driver works without the codec''s own features.'
    } elseif ($Verdict.kind -eq 'missingDriver') {
        $o.source = $(if ($o.vendor) { "Driver: $($o.vendor)'s support site or the computer/motherboard manufacturer's support page (search by the hardware ID)." } else { 'Identify it by its hardware ID, then get the driver from the computer or motherboard manufacturer''s support page for this model (no driver is guessed from its name).' })
    }
    $o.note = switch ($Verdict.detail) {
        'noDriver' { 'No driver is installed. Find the driver by the hardware ID (Windows Update optional updates, or the manufacturer''s support page).' }
        'unknownDevice' { if ($ids.Count) { 'Windows does not recognise this device. Identify it by its hardware ID.' } else { 'Windows does not recognise this device and reports no hardware ID for it. Open it in Device Manager > Details (Hardware Ids, Device instance path, Parent) to identify it before installing anything.' } }
        'basicDisplay' { 'The graphics adapter runs on Windows'' generic display driver (no acceleration, limited resolutions). No vendor graphics driver was installed during the deployment.' }
        'genericAudio' { 'Works with Windows'' generic High Definition Audio driver.' }
        'driverProblem' { "A driver is installed but does not work (code ${code}: $words). Reinstall or update it from Windows Update or the device or computer manufacturer's support page." }
        default { if ($code) { "Device Manager reports code ${code}: $words. This is not necessarily a missing driver; check the device in Device Manager." } else { '' } }
    }
    return $o
}

<#
    Devices that still need attention at the end of the deployment (the report's "devices" section and
    the LAN monitor). Disabled (22), disconnected (45, 47) and working devices are not listed. Kinds:
    NoDriver, UnknownDevice, RestartRequired, HardwareOrConnection (USB descriptor/reset failures),
    HardwareFailure, SignatureFailure (code 52), GenericDriver (Microsoft Basic Display Adapter),
    Problem (any other problem code). Hardware instance IDs are not reported (they can contain serial numbers).
#>
function Get-WddDeviceReport {
    $devices = $null
    # Each device is one pipeline object (a hashtable); an empty list is an empty array.
    try { $devices = @(Get-WddPnpDevices | Where-Object { $_ -is [System.Collections.IDictionary] }) } catch { return [ordered]@{ checked = $false; checkedUtc = (Get-WddNow).ToString('o'); error = "The device list could not be read: $($_.Exception.Message)"; devices = 0; unresolved = @() } }
    $out = @()
    foreach ($d in $devices) {
        $code = [int] $d['problemCode']
        $name = [string] $d['name']
        $v = Get-WddDeviceVerdict $d
        if ($v.state -in 'ok', 'notConnected' -or $v.kind -eq 'disabled' -or $v.detail -eq 'genericAudio') { continue }
        $kind = switch ($v.detail) {
            'usbEnumeration' { 'HardwareOrConnection' } 'noDriver' { 'NoDriver' } 'unknownDevice' { 'UnknownDevice' } 'restartRequired' { 'RestartRequired' }
            'basicDisplay' { 'GenericDriver' } 'signatureNotVerified' { 'SignatureFailure' } 'deviceReportedProblem' { 'HardwareFailure' } 'firmwareOrResources' { 'HardwareFailure' } default { 'Problem' }
        }
        $problem = $(if ($code -and $script:WddProblemCodes.ContainsKey($code)) { $script:WddProblemCodes[$code] } elseif ($code) { "problem code $code" } else { 'no matching driver' })
        $g = Get-WddDeviceGuidance $d $v
        $ids = Get-WddReportableIds $d
        $out += , ([ordered]@{ name = $(if ($name) { $name } else { 'Unknown device' }); class = [string] $d['class']; problemCode = $code; problem = $problem; kind = $kind; hardwareIds = @($ids); note = $g.note; vendor = $g.vendor; driverSource = $g.source })
    }
    return [ordered]@{ checked = $true; checkedUtc = (Get-WddNow).ToString('o'); devices = @($devices).Count; unresolved = $out }
}

<# True when an adapter record is Windows' generic display driver (the Microsoft Basic Display Adapter or Standard VGA). #>
function Test-WddBasicDisplay { param($Adapter) ([string] $Adapter['name'] -match $script:WddGenericDisplayPattern) -or ([string] $Adapter['pnpId'] -like 'ROOT\BASICDISPLAY*') }

<#
    Post-deployment 5: graphics readiness (read-only). The adapter, its driver provider and version,
    whether Windows still uses the Microsoft Basic Display Adapter, the monitors, the current mode and
    the monitor's preferred (recommended) mode where the EDID reports it, and honestly where the driver
    came from: Windows Update during this deployment (its result's drivers list), or not from the
    deployment (already present, Plug and Play, or installed by hand). WDB never claims a driver it
    did not install.
#>
function Get-WddGraphicsReadiness {
    param([hashtable] $Paths = $null)
    $g = [ordered]@{ checked = $false; state = 'unknown'; adapter = ''; provider = ''; version = ''; vendorId = ''; basicDisplay = $null; adapters = @()
                     monitors = $null; resolution = ''; recommended = ''; recommendedSource = ''; driverSource = 'unknown'; driverSourceText = ''; guidance = ''; errors = @() }
    $adapters = $null
    try { $adapters = Get-WddGraphicsAdapters; $adapters = @($adapters | Where-Object { $_ -is [System.Collections.IDictionary] }) } catch { $g.errors += "Graphics adapters could not be read: $($_.Exception.Message)" }
    if ($null -ne $adapters) {
        $g.checked = $true
        $g.adapters = @($adapters | ForEach-Object {
            $vid = $(if ([string] $_['pnpId'] -match '(?i)VEN_([0-9A-F]{4})') { $Matches[1].ToUpperInvariant() } else { '' })
            [ordered]@{ name = [string] $_['name']; provider = [string] $_['provider']; version = [string] $_['driverVersion']; basicDisplay = [bool] (Test-WddBasicDisplay $_); vendorId = $vid
                        resolution = $(if ([int] $_['currentWidth'] -gt 0 -and [int] $_['currentHeight'] -gt 0) { "$([int] $_['currentWidth']) x $([int] $_['currentHeight'])" } else { '' }) }
        })
        $vendor = @($g.adapters | Where-Object { -not $_.basicDisplay })
        $primary = $(if ($vendor.Count) { $vendor[0] } elseif ($g.adapters.Count) { $g.adapters[0] } else { $null })
        if (-not $primary) { $g.state = 'noAdapter'; $g.basicDisplay = $null }
        else {
            $g.state = $(if ($vendor.Count) { 'ready' } else { 'basicDisplay' }); $g.basicDisplay = -not $vendor.Count
            $g.adapter = $primary.name; $g.provider = $primary.provider; $g.version = $primary.version; $g.vendorId = $primary.vendorId; $g.resolution = $primary.resolution
        }
    }
    try {
        $mons = Get-WddMonitors; $mons = @($mons | Where-Object { $_ -is [System.Collections.IDictionary] })
        $g.monitors = $mons.Count
        $pref = @($mons | Where-Object { [int] $_['width'] -gt 0 -and [int] $_['height'] -gt 0 }) | Select-Object -First 1
        if ($pref) { $g.recommended = "$([int] $pref['width']) x $([int] $pref['height'])"; $g.recommendedSource = 'the monitor''s preferred mode (EDID, WmiMonitorListedSupportedSourceModes)' }
    } catch { $g.errors += "Monitors could not be read: $($_.Exception.Message)" }
    # Where the driver came from: only what the deployment's own Windows Update result recorded.
    $wu = $(if ($Paths) { Read-WddJson (Join-Path $Paths.Root 'Updates\result.json') } else { $null })
    $hit = $null
    if ($wu -is [System.Collections.IDictionary] -and $g.state -eq 'ready') {
        $vd = $(if ($g.vendorId) { "VEN_$($g.vendorId)" } else { '' })
        foreach ($d in @($wu['drivers'])) {
            if ($d -isnot [System.Collections.IDictionary] -or [string] $d['result'] -match '(?i)fail') { continue }
            $dev = $(if ($d['device'] -is [System.Collections.IDictionary]) { $d['device'] } else { @{} })
            if ([string] $dev['class'] -ieq 'Display' -or ($vd -and [string] $dev['hardwareID'] -match [regex]::Escape($vd)) -or ($g.adapter -and [string] $dev['model'] -ieq $g.adapter)) { $hit = $d; break }
        }
    }
    $wasBasic = $false
    if ($Paths) { $prim = Read-WddJson (Join-Path $Paths.Root 'reports\deployment-report-primary.json'); if ($prim -is [System.Collections.IDictionary] -and $prim['deviceReadiness'] -is [System.Collections.IDictionary] -and $prim['deviceReadiness']['graphics'] -is [System.Collections.IDictionary]) { $wasBasic = [bool] $prim['deviceReadiness']['graphics']['basicDisplay'] } }
    $vendorName = $(if ($g.vendorId -and $script:WddPciVendors.ContainsKey($g.vendorId)) { $script:WddPciVendors[$g.vendorId] } elseif ($g.vendorId) { "PCI vendor $($g.vendorId)" } else { '' })
    switch ($g.state) {
        'ready' {
            if ($hit) { $g.driverSource = 'windowsUpdate'; $g.driverSourceText = "Installed by Windows Update during the deployment: $([string] $hit['title'])." }
            elseif ($wasBasic) { $g.driverSource = 'outsideDeployment'; $g.driverSourceText = 'Installed after the main deployment, outside Windows Deployment Builder (the primary report still showed the Microsoft Basic Display Adapter and the deployment''s Windows Update result lists no graphics driver).' }
            else { $g.driverSource = 'notByDeployment'; $g.driverSourceText = 'Not installed by the deployment''s Windows Update searches: it was already in Windows, came from Plug and Play, or was installed outside Windows Deployment Builder.' }
        }
        'basicDisplay' {
            $g.driverSource = 'none'; $g.driverSourceText = 'No vendor graphics driver is installed: Windows uses the Microsoft Basic Display Adapter (no acceleration, limited resolutions).'
            $g.guidance = (Get-WddDeviceGuidance @{ name = 'Microsoft Basic Display Adapter'; class = 'Display'; hardwareIds = @($(if ($g.vendorId) { "PCI\VEN_$($g.vendorId)" })); problemCode = 0 } ([ordered]@{ state = 'generic'; kind = ''; detail = 'basicDisplay' })).source
            if ($vendorName) { $g.guidance = "$vendorName graphics. $($g.guidance)" }
        }
        'noAdapter' { $g.driverSourceText = 'No graphics adapter was reported.' }
    }
    return $g
}

<#
    Post-deployment 5 (contract section 5): device readiness, read-only (Win32_PnPEntity, the graphics
    adapters and the monitors). Returns devices, ok, problems[{ name, class, problemCode, problem,
    hardwareIds, kind, detail, vendor, guidance, driverSource }], generic[], signatureFailures[],
    pendingRestart[] (and restartPending), counts, problemCodes, graphics{ ... }, summary. The summary
    says "No device problems detected" only when the inventory succeeded and nothing is listed.
    -Paths (optional): the deployment's folders, for where the graphics driver came from.
#>
function Get-WddDeviceReadiness {
    param([hashtable] $Paths = $null)
    $r = [ordered]@{ checkedUtc = (Get-WddNow).ToString('o'); inventory = 'ok'; error = ''; devices = 0; ok = 0; problems = @(); generic = @(); signatureFailures = @(); pendingRestart = @(); restartPending = $false
                     counts = [ordered]@{ missingDriver = 0; hardwareFailure = 0; signature = 0; disabled = 0; other = 0; pendingRestart = 0; generic = 0 }; problemCodes = [ordered]@{}; graphics = $null; summary = '' }
    $devices = $null
    try { $devices = Get-WddPnpDevices; $devices = @($devices | Where-Object { $_ -is [System.Collections.IDictionary] }) } catch { $r.inventory = 'failed'; $r.error = "The device list could not be read: $($_.Exception.Message)" }
    if ($null -ne $devices) {
        $r.devices = $devices.Count
        foreach ($d in $devices) {
            $v = Get-WddDeviceVerdict $d
            $code = [int] $d['problemCode']
            if ($code -and $v.state -ne 'notConnected') { $k = [string] $code; $r.problemCodes[$k] = [int] $r.problemCodes[$k] + 1 }
            if ($v.state -in 'ok', 'notConnected') { $r.ok++; continue }
            $g = Get-WddDeviceGuidance $d $v
            $ids = Get-WddReportableIds $d
            $e = [ordered]@{ name = $(if ([string] $d['name']) { [string] $d['name'] } else { 'Unknown device' }); class = [string] $d['class']; problemCode = $code
                             problem = $(if ($code -and $script:WddProblemCodes.ContainsKey($code)) { $script:WddProblemCodes[$code] } elseif ($code) { "problem code $code" } else { '' })
                             hardwareIds = @($ids); kind = [string] $v.kind; detail = [string] $v.detail; vendor = $g.vendor; guidance = $g.note; driverSource = $g.source }
            switch ($v.state) {
                'problem' { $r.problems += , $e; $r.counts[$v.kind] = [int] $r.counts[$v.kind] + 1; if ($v.kind -eq 'signature') { $r.signatureFailures += , $e } }
                'pendingRestart' { $r.pendingRestart += , $e; $r.counts.pendingRestart++ }
                'generic' { $r.generic += , $e; $r.counts.generic++; $r.ok++ }
            }
        }
    }
    $r.restartPending = @($r.pendingRestart).Count -gt 0
    $r.graphics = Get-WddGraphicsReadiness $Paths
    $r.summary = Get-WddReadinessSummary $r
    return $r
}

<# One sentence for the device readiness (no percentages, no estimates). #>
function Get-WddReadinessSummary {
    param($R)
    if ($R.inventory -ne 'ok') { $s = "Device health is unverified: $($R.error)" }
    elseif (-not @($R.problems).Count -and -not @($R.pendingRestart).Count) { $s = "No device problems detected ($($R.devices) devices$(if ($R.counts.generic) { "; $($R.counts.generic) on a generic Windows driver" }))." }
    elseif (-not @($R.problems).Count) { $s = "No device problems other than $(@($R.pendingRestart).Count) device(s) waiting for a restart to finish installing a driver ($($R.devices) devices)." }
    else {
        $parts = @()
        foreach ($k in 'missingDriver', 'hardwareFailure', 'signature', 'disabled', 'other') { if ([int] $R.counts[$k]) { $parts += "$(@{ missingDriver = 'missing driver'; hardwareFailure = 'hardware failure'; signature = 'driver signature not verified'; disabled = 'disabled'; other = 'other problem' }[$k]) $($R.counts[$k])" } }
        $s = "$(@($R.problems).Count) device problem(s) of $($R.devices) devices: $($parts -join ', ')$(if (@($R.pendingRestart).Count) { "; $(@($R.pendingRestart).Count) waiting for a restart" })."
    }
    $gr = $R.graphics
    if ($gr) {
        $s += switch ([string] $gr.state) {
            'ready' { " Graphics: $($gr.adapter) ($($gr.provider) $($gr.version))." }
            'basicDisplay' { ' Graphics: Microsoft Basic Display Adapter (no vendor driver).' }
            'noAdapter' { ' Graphics: no adapter reported.' }
            default { ' Graphics: not verified.' }
        }
    }
    return $s
}

<#
    Orchestrator 1.3.0: where a missing chipset or graphics driver officially comes from, by the PCI
    vendor ID in the hardware ID (Get-WddDeviceGuidance). Guidance for the technician only: nothing is
    downloaded, and no third-party driver site is ever suggested. A hardware failure (USB descriptor,
    code 43) gets no driver hint.
#>
$script:WddPciVendors = @{ '8086' = 'Intel'; '1022' = 'AMD'; '1002' = 'AMD'; '10DE' = 'NVIDIA'; '10EC' = 'Realtek'; '14E4' = 'Broadcom'; '1B21' = 'ASMedia'; '168C' = 'Qualcomm Atheros'; '1969' = 'Qualcomm Atheros' }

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

# ------------------------------------------------------------------------------------------------
# Post-deployment 5: the security stage's result (contract section 5)
# ------------------------------------------------------------------------------------------------

$script:WddSecurityStates = @('protectionActive', 'installedSupplementary', 'installedPendingSetup', 'installedNotRegistered', 'failed', 'notSelected', 'pending', 'unverifiable')
# Worst first: the overall state of several products.
$script:WddSecurityRank = @{ failed = 0; unverifiable = 1; installedNotRegistered = 2; installedPendingSetup = 3; pending = 4; protectionActive = 5; installedSupplementary = 5; notSelected = 6 }
# Products whose vendor documents an account sign-in or a licence activation before protection starts
# (see docs/post-deployment-5/security-products.md); not registered yet means setup pending, not a fault.
$script:WddAccountSetupBrands = @('bitdefender', 'eset')
# After deployment 6: supplementary scanners, meant to run next to Microsoft Defender Antivirus. Not
# registered in Windows Security while Defender is verified active is their intended state
# (installedSupplementary), never a fault. Registered (a Premium licence or trial with real-time
# protection) makes Windows switch Defender off; the documented manual step is reported then.
$script:WddSupplementaryBrands = @('malwarebytes')
# The vendor-documented setting (Malwarebytes for Windows > Settings > Security); Malwarebytes documents
# no installer option or managed setting for consumers, so WDB never changes it. docs/deployment-6/apps-security-findings.md
$script:WddMalwarebytesStep = 'To keep Microsoft Defender Antivirus active with Malwarebytes as a supplement: open Malwarebytes > Settings > Security and turn off "Always register Malwarebytes in the Windows Security Center", then restart and check Windows Security (Virus & threat protection). Ending the Premium trial (Free edition) has the same effect.'

<#
    After deployment 6 (adapter, replaced by the tests): Microsoft Defender Antivirus's own status
    (Get-MpComputerStatus, read-only): service, antivirus, real-time protection and running mode.
#>
function Get-WddDefenderStatus {
    $m = Get-MpComputerStatus -ErrorAction Stop
    [ordered]@{ amServiceEnabled = [bool] $m.AMServiceEnabled; antivirusEnabled = [bool] $m.AntivirusEnabled; realTimeProtectionEnabled = [bool] $m.RealTimeProtectionEnabled; amRunningMode = [string] $m.AMRunningMode }
}

<#
    After deployment 6: Microsoft Defender Antivirus verified by its own status, not only by its
    Windows Security registration. state: active (running mode Normal, antivirus and real-time
    protection on), realTimeOff (Normal, real-time protection off), passive (Passive Mode / EDR block:
    another antivirus is the active one), periodicScanning (SxS Passive: limited periodic scanning),
    off (service or antivirus disabled, or not running) or unknown (the status could not be read).
#>
function Get-WddDefenderResult {
    $r = [ordered]@{ read = $false; error = ''; state = 'unknown'; amRunningMode = ''; amServiceEnabled = $null; antivirusEnabled = $null; realTimeProtectionEnabled = $null; message = '' }
    try { $d = Get-WddDefenderStatus; $r.read = $true } catch { $r.error = [string] $_.Exception.Message; $r.message = "Microsoft Defender Antivirus: status not readable ($($r.error))."; return $r }
    $r.amRunningMode = [string] $d['amRunningMode']; $r.amServiceEnabled = [bool] $d['amServiceEnabled']; $r.antivirusEnabled = [bool] $d['antivirusEnabled']; $r.realTimeProtectionEnabled = [bool] $d['realTimeProtectionEnabled']
    $mode = $r.amRunningMode
    $r.state = $(if ($mode -match '^\s*Normal') { if ($r.amServiceEnabled -and $r.antivirusEnabled -and $r.realTimeProtectionEnabled) { 'active' } elseif ($r.amServiceEnabled -and $r.antivirusEnabled) { 'realTimeOff' } else { 'off' } }
                 elseif ($mode -match 'SxS') { 'periodicScanning' }
                 elseif ($mode -match 'Passive|EDR') { 'passive' }
                 elseif (-not $r.amServiceEnabled -or -not $r.antivirusEnabled -or $mode -match 'Not running') { 'off' }
                 else { 'unknown' })
    $words = @{ active = 'active (running mode Normal, real-time protection on)'; realTimeOff = 'running, but real-time protection is off'; passive = "passive (running mode $mode): another antivirus is the active one, Defender does not protect in real time"
                periodicScanning = 'limited periodic scanning only (another antivirus is registered)'; off = 'off (another antivirus is registered in Windows Security, or Defender is disabled)'; unknown = "state unknown (running mode '$mode')" }
    $r.message = "Microsoft Defender Antivirus: $($words[$r.state])."
    return $r
}

<# The brand word of a product name ('Avira Security' -> 'avira'), used to find it among the Windows Security registrations. #>
function Get-WddSecurityBrand { param([string] $Name) (([string] $Name).Trim() -split '\s+')[0].ToLowerInvariant() -replace '[^a-z0-9]', '' }

<#
    The outcome of the security stage, product by product, verified with Windows Security Center
    (root\SecurityCenter2 AntiVirusProduct, productState). "protectionActive" only when Windows
    Security reports the product's protection on; otherwise installedPendingSetup (registered but not
    on, or an account/activation the vendor requires), installedNotRegistered, failed, notSelected,
    pending (the stage has no outcome yet) or unverifiable (Windows Security could not be read).
    Read-only; returns the record written to reports\security-result.json.
#>
function Get-WddSecurityResult {
    param([hashtable] $Manifest, [hashtable] $Paths, [hashtable] $State, $Snapshot)
    $stage = Get-WddStage $Manifest 'security'
    $sec = @(@($Snapshot.stages) | Where-Object { $_.id -eq 'security' }) | Select-Object -First 1
    $res = [ordered]@{ format = 'windows-deployment-builder/security-result'; formatVersion = 1; generatedUtc = (Get-WddNow).ToString('o'); packageId = [string] $Manifest.packageId
                       state = ''; message = ''; stage = $null; products = @(); securityCenter = [ordered]@{ read = $false; error = ''; antivirus = @() }; activeProtection = @()
                       restartRequested = $false; defender = $null; manualSteps = @()
                       notes = @('Windows Security Center (SecurityCenter2) productState is decoded with the widely used, undocumented layout; Windows Security itself is the authority.',
                                 'Microsoft Defender was not turned off and no exclusion was added by Windows Deployment Builder; Windows Security switches providers when a product registers.',
                                 'Microsoft Defender Antivirus is verified with its own status (Get-MpComputerStatus: AMServiceEnabled, AntivirusEnabled, RealTimeProtectionEnabled, AMRunningMode), reported separately from the third-party product.') }
    # After deployment 6: Defender's own status, separately from any third-party product.
    $res.defender = Get-WddDefenderResult
    $av = $null
    try { $av = Get-WddAntivirusProducts; $av = @($av | Where-Object { $_ -is [System.Collections.IDictionary] }); $res.securityCenter.read = $true } catch { $res.securityCenter.error = [string] $_.Exception.Message }
    if ($null -ne $av) {
        $res.securityCenter.antivirus = @($av | ForEach-Object {
            $d = $(if ($_.Contains('scanner')) { $null } else { ConvertFrom-WddProductState ([int] $_['productState']) })
            [ordered]@{ name = [string] $_['name']; enabled = [bool] $_['enabled']; scanner = $(if ($d) { $d.scanner } else { [string] $_['scanner'] }); upToDate = [bool] $_['upToDate']; productState = [int] $_['productState'] }
        })
        $res.activeProtection = @($res.securityCenter.antivirus | Where-Object { $_.enabled } | ForEach-Object { $_.name })
    }
    $active = $(if (@($res.activeProtection).Count) { "Windows Security reports protection on: $(@($res.activeProtection) -join ', ')." } elseif ($res.securityCenter.read) { 'Windows Security reports no antivirus with protection on.' } else { "Windows Security could not be read ($($res.securityCenter.error))." })
    $active = "$active $($res.defender.message)"
    $manualAv = @(@($Manifest['securityManual']) | Where-Object { $_ } | ForEach-Object { [string] $_ })
    if (-not $stage -and $manualAv.Count) {
        $res.state = 'manualFollowUp'
        $res.manual = @($manualAv)
        $res.message = "$($manualAv -join ', ') was selected as a manual follow-up (it cannot be installed unattended): install it by hand after the deployment. Microsoft Defender Antivirus protects the computer until then. $active"
        return $res
    }
    if (-not $stage) {
        $res.state = 'notSelected'
        $res.message = "No third-party security software was selected; Microsoft Defender Antivirus (part of Windows) is the protection. $active"
        return $res
    }
    $names = @(@($stage['packages']) | Where-Object { $_ } | ForEach-Object { [string] $_ })
    $res.stage = [ordered]@{ state = $(if ($sec) { [string] $sec.state } else { 'Unknown' }); status = $(if ($sec) { [string] $sec.status } else { '' }); detail = $(if ($sec) { [string] $sec.detail } else { '' })
                             releasedUtc = $(if ($State -and $State['stages'] -is [hashtable] -and $State.stages['security'] -is [hashtable]) { $State.stages['security']['releasedUtc'] } else { $null }) }
    if (-not $sec -or $sec.state -ne 'Final') {
        $res.state = 'pending'
        $res.products = @($names | ForEach-Object { [ordered]@{ name = $_; packageIdentifier = ''; installStatus = ''; state = 'pending'; registeredAs = ''; scanner = ''; message = 'Not installed yet: the security stage runs last.' } })
        $res.message = "Final security installation pending: $($names -join ', ') $(if ($names.Count -eq 1) { 'is' } else { 'are' }) installed after the main deployment and $(if ($names.Count -eq 1) { 'has' } else { 'have' }) no outcome yet. $active"
        return $res
    }
    $pk = @(if ($sec.result) { @($sec.result['packages']) | Where-Object { $_ -is [System.Collections.IDictionary] } })
    foreach ($n in $names) {
        $brand = Get-WddSecurityBrand $n
        $p = @($pk | Where-Object { [string] $_['name'] -eq $n }) | Select-Object -First 1
        if (-not $p) { $p = @($pk | Where-Object { (Get-WddSecurityBrand ([string] $_['name'])) -eq $brand }) | Select-Object -First 1 }
        $st = $(if ($p) { [string] $p['status'] } else { '' })
        $reg = @(@($res.securityCenter.antivirus) | Where-Object { $brand -and ([string] $_.name).ToLowerInvariant() -match [regex]::Escape($brand) })
        $e = [ordered]@{ name = $n; packageIdentifier = $(if ($p) { [string] $p['packageIdentifier'] } else { '' }); installStatus = $st; state = ''; registeredAs = (@($reg | ForEach-Object { $_.name }) -join ', '); scanner = (@($reg | ForEach-Object { $_.scanner }) -join ', '); message = '' }
        $supplementary = $brand -in $script:WddSupplementaryBrands
        if ($supplementary) { $e.role = 'supplementary'; $e.edition = '' }
        if (-not $p) { $e.state = 'failed'; $e.message = 'Not in the security stage''s result: it was not attempted.' }
        elseif ($st -in 'Succeeded', 'AlreadyInstalled') {
            if (-not $res.securityCenter.read) { $e.state = 'unverifiable'; $e.message = 'Installed (the engine reported it), but Windows Security could not be read to confirm its protection.' }
            elseif ($supplementary -and @($reg | Where-Object { $_.enabled }).Count) {
                # Registered with real-time protection on: a Premium licence or the Premium trial (WDB never enters a licence; trial and paid cannot be told apart here).
                $e.state = 'protectionActive'; $e.edition = 'premiumOrTrial'
                $e.message = "Installed; Windows Security reports its real-time protection on ($($e.registeredAs)): the Premium trial or a Premium licence. $($res.defender.message)"
                if ($res.defender.state -ne 'active') {
                    $e.message += " Malwarebytes was meant as a supplement, but while it is registered in Windows Security, Windows keeps Microsoft Defender Antivirus switched off. $script:WddMalwarebytesStep"
                    $res.manualSteps += , [ordered]@{ product = $n; reason = 'Registered in Windows Security, so Microsoft Defender Antivirus is not active.'; step = $script:WddMalwarebytesStep }
                }
            }
            elseif ($supplementary -and -not $reg.Count -and $res.defender.state -eq 'active') {
                $e.state = 'installedSupplementary'; $e.edition = 'freeOrNotRegistered'
                $e.message = "Installed as a supplementary scanner next to Microsoft Defender Antivirus, which stays the active antivirus (verified: running mode Normal, real-time protection on). Malwarebytes is not registered in Windows Security (the Free edition, or its registration setting is off). If a Premium trial turns on its real-time protection later, Malwarebytes can register after its next start or a restart, and Windows then switches Defender off. $script:WddMalwarebytesStep"
            }
            elseif (@($reg | Where-Object { $_.enabled }).Count) { $e.state = 'protectionActive'; $e.message = "Installed; Windows Security reports its protection on ($($e.registeredAs))." }
            elseif ($reg.Count) { $e.state = 'installedPendingSetup'; $e.message = "Installed and registered with Windows Security ($($e.registeredAs)), but its protection is $($e.scanner): finish its setup (first start, account sign-in or activation) and check Windows Security." }
            elseif ($brand -in $script:WddAccountSetupBrands) { $e.state = 'installedPendingSetup'; $e.message = 'Installed, not registered with Windows Security yet: the vendor requires an account sign-in or activation before protection starts. Windows Deployment Builder never signs in or enters a licence.' }
            else { $e.state = 'installedNotRegistered'; $e.message = 'Installed (the engine reported it), but it is not registered with Windows Security, so its protection is not confirmed. Open the product and Windows Security to check.' }
        }
        elseif ($st -eq 'RequiresRestart') { $e.state = 'installedPendingSetup'; $e.message = 'Installed; it finishes after a restart. Protection is not confirmed until Windows Security reports it.'; $res.restartRequested = $true }
        else { $e.state = 'failed'; $e.message = "Not installed ($st). $([string] $p['message'])".Trim() }
        $res.products += , $e
    }
    $worst = @($res.products | Sort-Object { $script:WddSecurityRank[[string] $_.state] }) | Select-Object -First 1
    $res.state = $(if ($worst) { [string] $worst.state } else { 'failed' })
    $words = @{ protectionActive = 'protection active'; installedSupplementary = 'installed as a supplement, Microsoft Defender Antivirus active'; installedPendingSetup = 'installed, setup pending'; installedNotRegistered = 'installed, not registered with Windows Security'; failed = 'not installed'; unverifiable = 'installed, protection not verifiable' }
    $res.message = "Security software: $((@($res.products | ForEach-Object { "$($_.name) - $($words[[string] $_.state])" })) -join '; '). $active"
    return $res
}

<#
    Writes a restart request for the security stage (contract section 4: owner 'security', valid only in
    this boot). The orchestrator's restart coordinator decides when to restart. Returns the file.
#>
function Request-WddSecurityRestart {
    param([hashtable] $Paths, [string] $Reason)
    $dir = Join-Path $Paths.Root 'state\restart-requests'
    $file = Join-Path $dir 'security.json'
    $boot = $(try { (Get-WddBootTime).ToString('o') } catch { '' })
    $old = Read-WddJson $file
    if ($old -is [System.Collections.IDictionary] -and [string] $old['bootTimeUtc'] -eq $boot) { return $file }
    Write-WddJson $file ([ordered]@{ owner = 'security'; reason = $Reason; requestedUtc = (Get-WddNow).ToString('o'); bootTimeUtc = $boot; resume = 'verify' })
    return $file
}

<#
    Verifies the security stage and writes reports\security-result.json (rewritten on each call: the
    newest verification). With -RequestRestart a product that finishes after a restart gets a restart
    request (never a restart by this function). Never throws; returns the result.
#>
function Invoke-WddSecurityVerification {
    param([hashtable] $Manifest, [hashtable] $Paths, [hashtable] $State, $Snapshot, [switch] $RequestRestart)
    $res = $null
    try { $res = Get-WddSecurityResult $Manifest $Paths $State $Snapshot }
    catch { $res = [ordered]@{ format = 'windows-deployment-builder/security-result'; formatVersion = 1; generatedUtc = (Get-WddNow).ToString('o'); packageId = [string] $Manifest.packageId; state = 'unverifiable'; message = "The security verification could not run: $($_.Exception.Message)"; products = @(); restartRequested = $false } }
    if ($RequestRestart -and $res.restartRequested) { try { $res.restartRequest = Request-WddSecurityRestart $Paths 'Security software finishes its installation after a restart' } catch { Write-WddLog "Security restart request: $($_.Exception.Message)" 'WARN' } }
    try { Write-WddJson (Join-Path $Paths.Root 'reports\security-result.json') $res } catch { Write-WddLog "Security result: $($_.Exception.Message)" 'WARN' }
    if ($State) { $State['security'] = [ordered]@{ state = $res.state; checkedUtc = $res.generatedUtc; message = $res.message } }
    return $res
}

# ------------------------------------------------------------------------------------------------
# Post-deployment 5: the primary report (before the security software) and the integration hooks
# ------------------------------------------------------------------------------------------------

<#
    Adapter (replaced by the tests): runs the staged organizer as its own Windows PowerShell process and
    returns its exit code. Never runs a shortcut; the organizer only reads, backs up, moves, renames and
    removes Start menu shortcut files.
#>
function Invoke-WddOrganizerProcess {
    param([string] $Script, [string[]] $Arguments, [int] $TimeoutMinutes = 20)
    if ($env:WDB_NO_SYSTEM_CHANGES -eq '1') { throw 'WDB_NO_SYSTEM_CHANGES is set: the Start Menu Organizer is not run.' }
    $exe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $p = Start-Process -FilePath $exe -ArgumentList (@('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $Script)) + @($Arguments | ForEach-Object { if ($_ -match '\s') { '"{0}"' -f $_ } else { $_ } })) -WindowStyle Hidden -PassThru
    # Never block the deployment: a hung organizer is stopped (its backup stays; the report says so).
    if (-not $p.WaitForExit($TimeoutMinutes * 60 * 1000)) {
        try { $p.Kill() } catch { }
        return 30
    }
    return [int] $p.ExitCode
}

<#
    Schema 17: Start Menu Organizer 1.0 (Organize-StartMenu.ps1). Runs once, after the applications,
    Office and the Windows settings and before the security software (and before the primary report),
    for the deployment user's and the machine-wide Start menu. Everything it changes is backed up first
    (<dataRoot>\StartMenu\Backups); its own report goes to reports\start-menu. Returns the record kept
    in the primary and final reports. Never throws; a failure leaves the Start menu as it was.
#>
function Invoke-WddStartMenuOrganizerHook {
    param([hashtable] $Manifest, [hashtable] $Paths, [hashtable] $State)
    $sm = $(if ($Manifest.ContainsKey('startMenu')) { $Manifest['startMenu'] } else { $null })
    $rec = [ordered]@{ id = 'startMenuOrganizer'; status = 'notConfigured'; changed = $false; input = 'reports\start-menu-inventory.json'; message = 'The Start Menu Organizer is off for this deployment; nothing was moved, renamed or removed.' }
    if ($sm -isnot [System.Collections.IDictionary] -or -not $sm['enabled']) { return $rec }
    $dir = Join-Path $Paths.Package 'scripts\start-menu'
    $script = Join-Path $dir 'Organize-StartMenu.ps1'
    $reportDir = Join-Path $Paths.Root 'reports\start-menu'
    $backupRoot = Join-Path $Paths.Root 'StartMenu\Backups'
    $rec.report = Join-Path $reportDir 'start-menu-organizer.json'
    $rec.backupRoot = $backupRoot
    $rec.mode = [string] $sm['mode']
    $sid = Get-WddInventorySid $State
    if (-not $sid) { $rec.status = 'skipped'; $rec.message = 'The deployment user could not be determined, so the Start menu was not organized (the organizer never works on SYSTEM''s own Start menu). Run the WDB Start Menu Organizer tool as that user.'; return $rec }
    if (-not (Test-Path -LiteralPath $script)) { $rec.status = 'failed'; $rec.message = "The organizer script is missing from the staged package ($script); nothing was changed."; return $rec }
    $organizerArgs = @('-Apply', '-ConfigPath', (Join-Path $dir 'start-menu-config.json'), '-RulesPath', (Join-Path $dir 'start-menu-rules.json'), '-TargetUser', $sid, '-ReportPath', $reportDir, '-BackupRoot', $backupRoot)
    try { $code = Invoke-WddOrganizerProcess $script $organizerArgs }
    catch { $rec.status = 'failed'; $rec.message = "The Start Menu Organizer could not be started: $($_.Exception.Message) Nothing was changed."; return $rec }
    $rec.exitCode = $code
    $r = Read-WddJson $rec.report
    if ($r -is [System.Collections.IDictionary]) {
        $c = $r['counts']
        $rec.counts = $c
        if ($r['backup'] -is [System.Collections.IDictionary]) { $rec.backup = [string] $r['backup']['path']; $rec.backupId = [string] $r['backup']['id'] }
        if ($r['restore'] -is [System.Collections.IDictionary]) { $rec.restore = [string] $r['restore']['command'] }
        $applied = @(@($r['actions']) | Where-Object { $_ -is [System.Collections.IDictionary] -and [string] $_['action'] -in 'remove', 'move', 'rename' -and [string] $_['result'] -in 'removed', 'moved', 'renamed' }).Count
        $rec.changed = $applied -gt 0
        if ($c -is [System.Collections.IDictionary]) {
            $rec.summary = "{0} shortcut(s) inspected: {1} uninstaller, {2} documentation, {3} website and {4} promotional shortcut(s) removed, {5} duplicate(s) consolidated, {6} folder(s) flattened, {7} empty folder(s) removed, {8} renamed, {9} categorized; {10} protected, {11} unresolved." -f $c['inspected'], $c['uninstallers'], $c['documentation'], $c['websites'], $c['promotional'], $c['duplicates'], $c['flattened'], $c['emptyFolders'], $c['renamed'], $c['categorized'], $c['protected'], $c['unresolved']
        }
    }
    switch ($code) {
        0 { $rec.status = 'completed'; $rec.message = "Start menu organized ($($rec.mode)). $($rec.summary) Backup: $($rec.backup). Restore with the WDB Start Menu Organizer tool." }
        30 { $rec.status = 'failed'; $rec.message = "The Start Menu Organizer did not finish within its time limit and was stopped. Changes it made are in its backup ($backupRoot) and can be restored with the WDB Start Menu Organizer tool; see $($rec.report)." }
        10 { $rec.status = 'completedWithWarnings'; $rec.message = "Start menu organized ($($rec.mode)) with warnings (see the organizer report). $($rec.summary) Backup: $($rec.backup)." }
        default { $rec.status = 'failed'; $rec.message = "The Start Menu Organizer did not change the Start menu (exit code $code; see $($rec.report)). Nothing destructive happens without a verified backup." }
    }
    Write-WddLog "Start Menu Organizer: $($rec.status) (exit $code). $($rec.summary)"
    return $rec
}

<# Adapter (replaced by the tests): runs the staged startup cleanup engine as its own process; same rules as the organizer's. #>
function Invoke-WddStartupProcess {
    param([string] $Script, [string[]] $Arguments, [int] $TimeoutMinutes = 10)
    $code = Invoke-WddOrganizerProcess $Script $Arguments $TimeoutMinutes
    if ($code -eq 30) {
        # A stopped engine skips its own cleanup: a user hive it loaded (HKU\WDB_SUC_*) is unloaded here, so the next sign-in gets the real profile.
        foreach ($k in @(Get-ChildItem -LiteralPath 'Registry::HKEY_USERS' -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -like 'WDB_SUC_*' })) {
            [GC]::Collect(); [GC]::WaitForPendingFinalizers()
            try { & (Join-Path $env:SystemRoot 'System32\reg.exe') unload "HKU\$($k.PSChildName)" | Out-Null } catch { Write-WddLog "Could not unload HKU\$($k.PSChildName): $($_.Exception.Message)" 'WARN' }
        }
    }
    return $code
}

<#
    Schema 18: the startup re-check at the very end (after any restart and the security software): a
    read-only preview run of the same engine. Ordinary applications that turned their startup entry back
    on since the cleanup are listed (never changed silently here); the maintenance tool or Settings ›
    Apps › Startup turns them off again. Returns $null when the cleanup did not run.
#>
function Invoke-WddStartupRecheck {
    param([hashtable] $Manifest, [hashtable] $Paths, [hashtable] $State)
    $hook = @(@($State['preSecurityHooks']) | Where-Object { $_ -is [System.Collections.IDictionary] -and $_['id'] -eq 'startupCleanup' }) | Select-Object -First 1
    if (-not $hook -or [string] $hook['status'] -notin 'completed', 'completedWithWarnings') { return $null }
    $dir = Join-Path $Paths.Package 'scripts\startup'
    $reportDir = Join-Path $Paths.Root 'reports\startup\final-check'
    $sid = Get-WddInventorySid $State
    $out = [ordered]@{ status = 'notChecked'; reEnabled = @(); message = '' }
    if (-not $sid) { $out.message = 'The deployment user could not be determined; startup entries were not checked again.'; return $out }
    $checkArgs = @('-Preview', '-ConfigPath', (Join-Path $dir 'startup-config.json'), '-RulesPath', (Join-Path $dir 'startup-rules.json'), '-TargetUser', $sid, '-ReportPath', $reportDir, '-BackupRoot', (Join-Path $Paths.Root 'Startup\Backups'))
    $code = $null
    try { $code = Invoke-WddStartupProcess (Join-Path $dir 'Invoke-StartupCleanup.ps1') $checkArgs 5 } catch { $out.message = "Startup entries could not be checked again: $($_.Exception.Message)"; return $out }
    $r = Read-WddJson (Join-Path $reportDir 'startup-cleanup.json')
    # Only a preview that actually ran counts; a refusal (exit 20) or a missing report is "not checked", never "none".
    if ($r -isnot [System.Collections.IDictionary] -or [int] $code -notin 0, 10 -or [string] $r['status'] -notin 'completed', 'completedWithWarnings') { $out.message = "Startup entries could not be checked again (exit code $code). See $reportDir."; return $out }
    # Entries the cleanup itself disabled that are enabled again, apart from entries that are new or that it could not disable.
    $disabledByCleanup = @()
    $first = Read-WddJson (Join-Path $Paths.Root 'reports\startup\startup-cleanup.json')
    if ($first -is [System.Collections.IDictionary]) { $disabledByCleanup = @(@($first['entries']) | Where-Object { $_ -is [System.Collections.IDictionary] -and [string] $_['action'] -eq 'disable' } | ForEach-Object { [string] $_['name'] }) }
    $now = @(@($r['entries']) | Where-Object { $_ -is [System.Collections.IDictionary] -and [string] $_['classification'] -eq 'ordinary' -and [string] $_['action'] -eq 'disable' } | ForEach-Object { [string] $_['name'] } | Select-Object -Unique)
    $again = @($now | Where-Object { $disabledByCleanup -contains $_ })
    $new = @($now | Where-Object { $disabledByCleanup -notcontains $_ })
    $out.reEnabled = @($again); $out.newOrNotDisabled = @($new)
    $skipped = $(if ($r['counts'] -is [System.Collections.IDictionary]) { [int] $r['counts']['skipped'] } else { 0 })
    $partial = $(if ($skipped -gt 0) { " Only partly checked: $skipped entr(ies) could not be read (for example the user's settings were not available)." } else { '' })
    if ($now.Count) {
        $out.status = 'reEnabled'
        $parts = @(if ($again.Count) { "enabled again since the cleanup: $($again -join ', ')" }; if ($new.Count) { "new or not disabled: $($new -join ', ')" })
        $out.message = "$($now.Count) ordinary application(s) start with Windows at the end of the deployment ($($parts -join '; ')). Turn them off with the WDB Startup Apps Cleanup tool (option 2) or in Settings > Apps > Startup.$partial"
    } elseif ($skipped -gt 0) { $out.status = 'partiallyChecked'; $out.message = "Checked again at the end of the deployment: no ordinary application found among the entries that could be read.$partial" }
    else { $out.status = 'noneReEnabled'; $out.message = 'Checked again at the end of the deployment: no ordinary application starts with Windows.' }
    return $out
}

<#
    Schema 18: Startup Application Cleanup 1.0 (Invoke-StartupCleanup.ps1). Runs once, automatically, after
    the Start Menu Organizer and before the primary report and the security software, for the deployment
    user (by SID) and all users. Ordinary applications' startup entries are disabled the way Task Manager
    does it (never deleted); the original values are backed up first (<dataRoot>\Startup\Backups). Returns
    the record kept in the primary and final reports. Never throws; a failure leaves startup as it was.
#>
function Invoke-WddStartupCleanupHook {
    param([hashtable] $Manifest, [hashtable] $Paths, [hashtable] $State)
    $sc = $(if ($Manifest.ContainsKey('startupCleanup')) { $Manifest['startupCleanup'] } else { $null })
    $rec = [ordered]@{ id = 'startupCleanup'; status = 'notConfigured'; changed = $false; input = 'reports\startup-inventory.json'; message = 'Startup cleanup is off for this deployment; no startup entry was changed.' }
    if ($sc -isnot [System.Collections.IDictionary] -or -not $sc['enabled']) { return $rec }
    $dir = Join-Path $Paths.Package 'scripts\startup'
    $script = Join-Path $dir 'Invoke-StartupCleanup.ps1'
    $reportDir = Join-Path $Paths.Root 'reports\startup'
    $backupRoot = Join-Path $Paths.Root 'Startup\Backups'
    $rec.report = Join-Path $reportDir 'startup-cleanup.json'
    $rec.backupRoot = $backupRoot
    $sid = Get-WddInventorySid $State
    if (-not $sid) { $rec.status = 'skipped'; $rec.message = 'The deployment user could not be determined, so startup applications were not changed (the cleanup never works on SYSTEM''s own settings). Run the WDB Startup Apps Cleanup tool as that user.'; return $rec }
    if (-not (Test-Path -LiteralPath $script)) { $rec.status = 'failed'; $rec.message = "The startup cleanup script is missing from the staged package ($script); nothing was changed."; return $rec }
    $cleanupArgs = @('-Apply', '-ConfigPath', (Join-Path $dir 'startup-config.json'), '-RulesPath', (Join-Path $dir 'startup-rules.json'), '-TargetUser', $sid, '-ReportPath', $reportDir, '-BackupRoot', $backupRoot)
    try { $code = Invoke-WddStartupProcess $script $cleanupArgs }
    catch { $rec.status = 'failed'; $rec.message = "Startup cleanup could not be started: $($_.Exception.Message) Nothing was changed."; return $rec }
    $rec.exitCode = $code
    $r = Read-WddJson $rec.report
    if ($r -is [System.Collections.IDictionary]) {
        $c = $r['counts']
        $rec.counts = $c
        if ($r['backup'] -is [System.Collections.IDictionary]) { $rec.backup = [string] $r['backup']['path']; $rec.backupId = [string] $r['backup']['id'] }
        if ($c -is [System.Collections.IDictionary]) {
            $rec.changed = [int] $c['disabled'] -gt 0
            $rec.summary = "{0} startup entr(ies) found: {1} disabled, {2} already disabled, {3} essential kept, {4} report-only, {5} could not be changed, {6} skipped." -f $c['discovered'], $c['disabled'], $c['alreadyDisabled'], $c['preserved'], $c['reportOnly'], $c['failed'], $c['skipped']
        }
    }
    switch ($code) {
        0 { $rec.status = 'completed'; $rec.message = "Ordinary applications no longer start with Windows. $($rec.summary) Re-enable any app in Settings > Apps > Startup; the original settings are backed up ($($rec.backup))." }
        10 { $rec.status = 'completedWithWarnings'; $rec.message = "Startup applications cleaned up with warnings (see the startup report). $($rec.summary) Backup: $($rec.backup)." }
        30 { $rec.status = 'failed'; $rec.message = "Startup cleanup did not finish within its time limit and was stopped; changes it made are in its backup ($backupRoot) and can be undone with the WDB Startup Apps Cleanup tool." }
        default { $rec.status = 'failed'; $rec.message = "Startup cleanup did not change anything (exit code $code; see $($rec.report)). Nothing is changed without a verified backup." }
    }
    Write-WddLog "Startup cleanup: $($rec.status) (exit $code). $($rec.summary)"
    return $rec
}

<# Runs the integration hooks once (their records are kept in the state). Never throws. #>
function Invoke-WddPreSecurityHooks {
    param([hashtable] $Manifest, [hashtable] $Paths, [hashtable] $State)
    if ($State -and $State['preSecurityHooks']) { return @($State['preSecurityHooks']) }
    $out = @()
    foreach ($h in 'Invoke-WddStartMenuOrganizerHook', 'Invoke-WddStartupCleanupHook') {
        try { $out += , (& $h $Manifest $Paths $State) } catch { $out += , [ordered]@{ id = $h; status = 'failed'; changed = $false; input = ''; message = [string] $_.Exception.Message } }
    }
    if ($State) { $State['preSecurityHooks'] = $out }
    return , $out
}

<# The deployment user's SID for the inventories (WindowsExperience.ps1 when present, else the account that started the deployment). #>
function Get-WddInventorySid {
    param([hashtable] $State)
    if (Get-Command Get-WdxUserSid -ErrorAction SilentlyContinue) { return [string] (Get-WdxUserSid $State) }
    if ($State -and $State['initializedBy']) { try { return ([Security.Principal.NTAccount] [string] $State['initializedBy']).Translate([Security.Principal.SecurityIdentifier]).Value } catch { return '' } }
    return ''
}

<#
    Office as installed and, separately, its activation (never assumed): product, edition, the
    Click-to-Run products found, version, the applications left out (ExcludeApp, e.g. OneNote).
#>
function Get-WddOfficeDetails {
    param([hashtable] $Manifest, [hashtable] $State, $Snapshot)
    if (-not ($Manifest.ContainsKey('office') -and $Manifest.office)) { return $null }
    $o = $Manifest.office
    $st = @(@($Snapshot.stages) | Where-Object { $_.id -eq 'office' }) | Select-Object -First 1
    $r = $(if ($st) { $st.result } else { $null })
    $inst = $(if ($r -is [System.Collections.IDictionary] -and $r['installed'] -is [System.Collections.IDictionary]) { $r['installed'] } else { $null })
    $act = $(if ($State -and $State['activation'] -is [hashtable] -and $State.activation['office']) { $State.activation['office'] } else { $null })
    $plan = $(if ($Manifest.ContainsKey('activation') -and $Manifest.activation -is [hashtable] -and $Manifest.activation['office'] -is [hashtable]) { [string] $Manifest.activation['office']['action'] } else { 'none' })
    [ordered]@{
        product = [string] $o['displayName']; edition = [string] $o['edition']; productId = [string] $o['productId']
        installation = $(if ($st) { "$($st.status) ($($st.state))" } else { 'not started' }); verified = [bool] ($r -is [System.Collections.IDictionary] -and $r['verified'])
        clickToRunProducts = @(if ($inst) { @($inst['clickToRun']) | Where-Object { $_ } }); version = $(if ($inst) { [string] $inst['version'] } else { '' })
        excludedApps = @(@($o['excludedApps']) | Where-Object { $_ })
        activation = $(if ($act) { [ordered]@{ status = [string] $act['status']; verified = [bool] $act['verified']; message = ([string] $act['message'] -replace '\s*\(key ending [A-Za-z0-9]*\)', '') } } elseif ($plan -and $plan -ne 'none') { [ordered]@{ status = 'NotAttempted'; verified = $false; message = 'Activation was requested but has not run.' } } else { [ordered]@{ status = 'NotRequested'; verified = $false; message = 'No activation was requested; installing Office does not activate it.' } })
    }
}

<#
    Contract section 5: the primary report, written once by Step-WddSecurityRelease BEFORE the security
    task is enabled: reports\deployment-report-primary.txt and .json, plus copies in the public report
    folder (Public Documents\WDB Reports\<package id>). It holds the applications, Windows Update,
    driver acquisition, device readiness, Windows settings, display, Office (activation separately),
    the Start and startup inventories, the integration hooks and the outstanding tasks, and says that
    the final security installation is pending. Never overwritten: a second call returns the existing
    files. Never throws. Returns @{ status = Written | AlreadyWritten | Failed; json; text; exported; message }.
#>
function Write-WddPrimaryReport {
    param([hashtable] $Manifest, [hashtable] $Paths, [hashtable] $State, $Snapshot)
    $dir = Join-Path $Paths.Root 'reports'
    $json = Join-Path $dir 'deployment-report-primary.json'; $text = Join-Path $dir 'deployment-report-primary.txt'
    $out = [ordered]@{ status = ''; json = $json; text = $text; exported = ''; message = '' }
    # Both files written: never again. One missing (a failure between the two): only that one is created.
    if ((Test-Path -LiteralPath $json) -and (Test-Path -LiteralPath $text)) { $out.status = 'AlreadyWritten'; $out.message = 'The primary report exists and is never overwritten.'; return $out }
    try {
        if (-not (Test-Path -LiteralPath $dir)) { $null = New-Item -ItemType Directory -Path $dir -Force }
        $hooks = Invoke-WddPreSecurityHooks $Manifest $Paths $State
        if (-not ($Snapshot.Contains('inventory') -and $Snapshot.inventory) -and (Get-Command Invoke-WdiInventory -ErrorAction SilentlyContinue)) {
            try { $Snapshot.inventory = Invoke-WdiInventory $dir (Get-WddInventorySid $State) } catch { Write-WddLog "Inventories for the primary report: $($_.Exception.Message)" 'WARN' }
        }
        $readiness = Get-WddDeviceReadiness $Paths
        $main = @(@($Snapshot.stages) | Where-Object { $_.id -ne 'security' })
        $mainOverall = Get-WddOverall $main
        $hasSecurity = [bool] (Get-WddStage $Manifest 'security')
        $report = New-WddReport $Manifest $Paths $State $Snapshot $mainOverall $(if ($hasSecurity) { 'Primary report: the main deployment has finished; the final security installation is pending.' } else { 'Primary report: the main deployment has finished.' })
        $report.reportKind = 'primary'
        $report.final = $false
        $report.mainDeploymentOverall = $mainOverall
        if ($hasSecurity) { $report.overall = 'SecurityInstallationPending'; $report.outcome = 'InProgress'; $report.outcomeCode = $script:OutcomeCodes['InProgress'] }
        $report.deviceReadiness = $readiness
        $report.securityResult = Get-WddSecurityResult $Manifest $Paths $State $Snapshot
        $office = Get-WddOfficeDetails $Manifest $State $Snapshot
        if ($office) { $report.officeDetails = $office }
        $report.integrationHooks = @($hooks)
        if ($hasSecurity) { $report.remainingTasks = @(@($report.remainingTasks) + "Security software: final installation pending ($(@((Get-WddStage $Manifest 'security')['packages']) -join ', ')); see the final deployment report.") }
        # Write-once: CreateNew fails if another run wrote the file meanwhile.
        # JSON without a byte order mark (as Write-WddJson), the text with one (as Write-WddReport).
        foreach ($pair in @(@($json, ($report | ConvertTo-Json -Depth 12), $false), @($text, (Format-WddReport $report), $true))) {
            if (Test-Path -LiteralPath $pair[0]) { continue }
            $enc = New-Object System.Text.UTF8Encoding([bool] $pair[2])
            $pre = $enc.GetPreamble(); $b = $enc.GetBytes([string] $pair[1])
            $fs = [IO.File]::Open($pair[0], [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::Read)
            try { if ($pre.Length) { $fs.Write($pre, 0, $pre.Length) }; $fs.Write($b, 0, $b.Length) } finally { $fs.Dispose() }
        }
        $out.status = 'Written'
        try { $out.exported = Export-WddPrimaryReport $Manifest $Paths } catch { Write-WddLog "Could not copy the primary report: $($_.Exception.Message)" 'WARN' }
        if ($State) { $State['primaryReport'] = [ordered]@{ writtenUtc = (Get-WddNow).ToString('o'); json = $json; text = $text; exported = $out.exported } }
        Write-WddLog "Primary report written before the security software: $text"
    } catch {
        $out.status = $(if ((Test-Path -LiteralPath $json) -and (Test-Path -LiteralPath $text)) { 'AlreadyWritten' } else { 'Failed' }); $out.message = [string] $_.Exception.Message
        Write-WddLog "Primary report: $($_.Exception.Message)" 'WARN'
    }
    return $out
}

<# Copies the primary report and the inventories to the public report folder (an existing primary copy is kept). Returns the folder. #>
function Export-WddPrimaryReport {
    param([hashtable] $Manifest, [hashtable] $Paths)
    $dest = Join-Path (Get-WddReportExportRoot) $Manifest.packageId
    $null = New-Item -ItemType Directory -Path $dest -Force -ErrorAction Stop
    $files = [ordered]@{ 'deployment-report-primary.txt' = $true; 'deployment-report-primary.json' = $true; 'main-deployment.json' = $true
                         'start-menu-inventory.json' = $false; 'start-menu-inventory.txt' = $false; 'startup-inventory.json' = $false; 'startup-inventory.txt' = $false }
    foreach ($k in $files.Keys) {
        $src = Join-Path (Join-Path $Paths.Root 'reports') $k
        $to = Join-Path $dest $k
        if (-not (Test-Path -LiteralPath $src -PathType Leaf) -or ($files[$k] -and (Test-Path -LiteralPath $to))) { continue }
        try { Copy-Item -LiteralPath $src -Destination $to -Force -ErrorAction Stop } catch { }
    }
    $readme = Join-Path $dest 'README.txt'
    if (-not (Test-Path -LiteralPath $readme)) { [IO.File]::WriteAllText($readme, "Windows Deployment Builder - deployment $($Manifest.packageId)`r`n`r`ndeployment-report-primary.txt was written when the main deployment finished, before the security software was installed. The final deployment report (deployment-report.txt) is added here when the deployment ends.`r`nNo passwords, product keys or access tokens are written to these files.`r`n", (New-Object System.Text.UTF8Encoding($true))) }
    return $dest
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
            # Update engine 2.5.0: the cumulative record over every run of the stage (relaunches
            # included), every installed update with its run, pass and search, the parts of the
            # verification and where the time went.
            foreach ($k in 'run', 'runs', 'runStartedUtc', 'verificationStatus', 'timings', 'earlierRunFailures') { if ($r.ContainsKey($k)) { $wuReport[$k] = $r[$k] } }
            $wuReport.installedUpdates = @(@($r['installed']) | Where-Object { $_ -is [System.Collections.IDictionary] } | ForEach-Object { [ordered]@{ title = [string] $_['title']; kbs = @($_['kbs']); kind = [string] $_['kind']; pass = [string] $_['pass']; run = $(if ($_['run']) { [int] $_['run'] } else { 1 }); search = $_['search']; atUtc = [string] $_['atUtc']; driver = [bool] $_['driver'] } })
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
    if ($display -and [string] $display.status -in 'ManualFollowUp', 'Failed', 'Skipped', 'Deferred') { $remaining += "Display scaling: $($display.message) $($display.followUp)".Trim() }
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
    $primary = $Report.Contains('reportKind') -and [string] $Report.reportKind -eq 'primary'
    $l.Add($(if ($primary) { 'Windows Deployment Builder - PRIMARY deployment report (before the security software)' } else { 'Windows Deployment Builder - deployment report' }))
    $l.Add('==============================================')
    # Post-deployment 5: never "complete" while the security stage has no outcome.
    $secPending = $Report.Contains('securityResult') -and $Report.securityResult -and [string] $Report.securityResult.state -eq 'pending'
    if ($primary) {
        $l.Add('This report was written when the main deployment finished. It is kept unchanged (never overwritten).')
        if ($secPending) { $l.Add('THE DEPLOYMENT IS NOT COMPLETE: the final security installation is pending. The final report (deployment-report.txt) follows when it has an outcome.') }
        $l.Add("Main deployment: $($Report.mainDeploymentOverall)")
    } elseif ($secPending) {
        $l.Add('THE DEPLOYMENT IS NOT COMPLETE: the final security installation has not reached an outcome.')
    }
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
        # Update engine 2.5.0: every run of the stage and every update installed during the deployment.
        if ($w.Contains('runs') -and @($w.runs).Count -gt 1) { $l.Add("  Runs: $(@($w.runs).Count) (" + ((@($w.runs) | ForEach-Object { "run $($_['run']): $($_['status']), installed $($_['installed']), restarts $($_['reboots'])$(if ($_['trigger'] -and [string] $_['trigger']['kind'] -eq 'continuation') { ', started again' })" }) -join '; ') + ')') }
        if ($w.Contains('installedUpdates')) { foreach ($u in @($w.installedUpdates)) { $kb = (@($u.kbs) | Where-Object { $_ }) -join ', '; $l.Add("  INSTALLED  $(if ($kb) { "$kb " })$($u.title) [run $($u.run), pass $($u.pass)$(if ($null -ne $u.search -and "$($u.search)") { ", search $($u.search)" })]") } }
        if ($w.Contains('earlierRunFailures')) { foreach ($f in @($w.earlierRunFailures)) { $l.Add("  EARLIER FAILURE  $((@($f['kbs']) -join ', ')) $($f['title']) (run $($f['run']), $($f['lastHResult'])); not offered as applicable in the last run") } }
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
        if ($w.Contains('settingsRefresh') -and $w.settingsRefresh) { $sr = $w.settingsRefresh; $l.Add("  Settings refresh: $(if ($sr['status']) { "$($sr['status']); " })available $($sr['available']), requested $($sr['requested']), completed $($sr['completed'])$(if ($null -ne $sr['waitedSeconds']) { ", waited $($sr['waitedSeconds']) s" }); Settings page display not verified. $($sr['message'])") }
        if ($w.Contains('verificationStatus') -and $w.verificationStatus) { $l.Add("  Verification: $($w.verificationStatus['text'])") }
        if ($w.Contains('timings') -and $w.timings -and $w.timings['total']) {
            $tt = $w.timings['total']; $min = { param($v) if ($null -eq $v) { '-' } else { '{0:0.0}' -f ([double] $v / 60) } }
            $l.Add("  Time (min, all runs): searching $(& $min $tt['searching']), downloading $(& $min $tt['downloading']), installing $(& $min $tt['installing']), install lock $(& $min $tt['waitingForLock']), Windows servicing $(& $min $tt['waitingForServicing']), confirmation and verification $(& $min ([double] $tt['confirmationWait'] + [double] $tt['verification'])), Settings refresh $(& $min $tt['settingsRefresh']), restarts $(& $min $tt['restarts']), idle monitoring $(& $min $tt['monitoringIdle']), start delay and network $(& $min ([double] $tt['initialDelay'] + [double] $tt['networkWait'])), wall clock $(& $min $tt['wallClock'])")
        }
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
    # Post-deployment 5: device readiness by kind, and graphics readiness (read-only).
    if ($Report.Contains('deviceReadiness') -and $Report.deviceReadiness) {
        $rd = $Report.deviceReadiness
        $l.Add('Device readiness (read-only; checked ' + $rd.checkedUtc + ')')
        $l.Add("  $($rd.summary)")
        if ($rd.inventory -eq 'ok') {
            $c = $rd.counts
            $l.Add("  Devices $($rd.devices), without problems $($rd.ok); missing driver $($c.missingDriver), hardware failure $($c.hardwareFailure), signature not verified $($c.signature), disabled $($c.disabled), other $($c.other), waiting for a restart $($c.pendingRestart), generic Windows driver $($c.generic)")
            if (@($rd.problemCodes.Keys).Count) { $l.Add('  Problem codes: ' + ((@($rd.problemCodes.Keys) | ForEach-Object { "code $_ x$($rd.problemCodes[$_])" }) -join ', ')) }
            foreach ($d in @(@($rd.problems) + @($rd.pendingRestart) + @($rd.generic))) {
                if (-not $d) { continue }
                $l.Add(('  {0,-16} {1} ({2}{3})' -f $(if ($d.kind) { $d.kind } else { $d.detail }), $d.name, $(if ($d.class) { "$($d.class), " }), $(if ($d.problemCode) { "code $($d.problemCode): $($d.problem)" } else { 'working, generic driver' })))
                if (@($d.hardwareIds).Count) { $l.Add("                   hardware ID: $(@($d.hardwareIds) -join '; ')") }
                if ($d.guidance) { $l.Add("                   $($d.guidance)") }
                if ($d.driverSource) { $l.Add("                   $($d.driverSource)") }
            }
        }
        $gr = $rd.graphics
        if ($gr) {
            $l.Add("  Graphics: $(switch ([string] $gr.state) { 'ready' { "$($gr.adapter), driver $($gr.provider) $($gr.version)" } 'basicDisplay' { "Microsoft Basic Display Adapter$(if ($gr.vendorId) { " (PCI vendor $($gr.vendorId))" }), no vendor driver" } 'noAdapter' { 'no adapter reported' } default { 'not verified' } })")
            $l.Add("  Monitors: $(if ($null -eq $gr.monitors) { 'not read' } else { $gr.monitors }); current mode $(if ($gr.resolution) { $gr.resolution } else { 'not reported' }); recommended $(if ($gr.recommended) { "$($gr.recommended) ($($gr.recommendedSource))" } else { 'not reported reliably' })")
            if ($gr.driverSourceText) { $l.Add("  Graphics driver source: $($gr.driverSourceText)") }
            if ($gr.guidance) { $l.Add("  $($gr.guidance)") }
            foreach ($x in @($gr.errors)) { if ($x) { $l.Add("  Not read: $x") } }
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
        if ($Report.Contains('officeDetails') -and $Report.officeDetails) {
            $od = $Report.officeDetails
            $l.Add("  Edition: $($od.edition) ($($od.productId)); Click-to-Run products found: $(if (@($od.clickToRunProducts).Count) { @($od.clickToRunProducts) -join ', ' } else { 'none recorded' })$(if ($od.version) { ", version $($od.version)" })")
            $l.Add("  Left out: $(if (@($od.excludedApps).Count) { "$(@($od.excludedApps) -join ', ') (an existing copy is never uninstalled)" } else { 'nothing' })")
            $l.Add("  Activation (separate): $($od.activation.status)$(if ($od.activation.verified) { ' (verified by the licensing service)' }). $($od.activation.message)")
        }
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
        if ($ds.Contains('requested')) { $l.Add("  Requested $(if ($null -ne $ds.requested) { "$($ds.requested)%" } else { '-' }) ($($ds.rule)); actual $(if ($null -ne $ds.actual) { "$($ds.actual)%" } else { 'not read' }); verified $($ds.verified); sign-out required $($ds.signOutRequired)") }
        if ($ds.Contains('deferredReason') -and $ds.deferredReason) { $l.Add("  Deferred: $($ds.deferredReason)") }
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
    # Post-deployment 5: the security stage's verified outcome (reports\security-result.json).
    if ($Report.Contains('securityResult') -and $Report.securityResult) {
        $sr = $Report.securityResult
        $l.Add("Security (verified with Windows Security): $($sr.state)")
        $l.Add("  $($sr.message)")
        if ($sr.Contains('defender') -and $sr.defender) { $l.Add("  Microsoft Defender Antivirus (Get-MpComputerStatus): $($sr.defender.state)$(if ($sr.defender.amRunningMode) { ", running mode $($sr.defender.amRunningMode)" })$(if ($null -ne $sr.defender.realTimeProtectionEnabled) { ", real-time protection $(if ($sr.defender.realTimeProtectionEnabled) { 'on' } else { 'off' })" })$(if ($sr.defender.error) { " ($($sr.defender.error))" })") }
        foreach ($ms in @($sr['manualSteps'])) { if ($ms) { $l.Add("  MANUAL STEP ($($ms.product)): $($ms.step)") } }
        foreach ($p in @($sr.products)) { if ($p) { $l.Add("  - $($p.name): $($p.state)$(if ($p.installStatus) { " (installation $($p.installStatus))" })$(if ($p.registeredAs) { "; Windows Security: $($p.registeredAs) $($p.scanner)" }). $($p.message)") } }
        if ($sr.Contains('restartRequest') -and $sr.restartRequest) { $l.Add("  Restart requested from the deployment monitor: $($sr.restartRequest)") }
        $l.Add('')
    }
    if ($Report.Contains('integrationHooks') -and @($Report.integrationHooks).Count) {
        $l.Add('Stages before the security software (integration hooks)')
        foreach ($h in @($Report.integrationHooks)) { if ($h) { $l.Add("  $($h.id): $($h.status). $($h.message)") } }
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
    # Post-deployment 5: the security stage's outcome, verified with Windows Security (reports\security-result.json).
    # The deployment is never called complete while that stage has no outcome.
    $secResult = $null
    if (Get-WddStage $Manifest 'security') {
        $secResult = Invoke-WddSecurityVerification $Manifest $Paths $State $Snapshot
        if ($secResult.state -eq 'pending') { $reason = "$reason The final security installation has not reached an outcome, so the deployment is not complete." }
        # After deployment 6: a supplement next to a verified-active Defender is a success; a documented manual step is a follow-up.
        elseif ($overall -eq 'Succeeded' -and ($secResult.state -notin 'protectionActive', 'installedSupplementary' -or @($secResult['manualSteps'] | Where-Object { $_ }).Count)) { $overall = 'CompletedWithFollowUp' }
    }
    # Post-deployment 5: device and graphics readiness after the drivers and the last restart (read-only).
    $readiness = $null
    try { $readiness = Get-WddDeviceReadiness $Paths } catch { Write-WddLog "Device readiness could not be checked: $($_.Exception.Message)" 'WARN' }
    # Schema 13: display scaling after the drivers and the last restart (never fails the deployment);
    # post-deployment 5: after the graphics readiness check (deferred while Windows uses the basic display driver).
    if ($Manifest.ContainsKey('display') -and $Manifest.display -and (Get-Command Invoke-WddDisplayScaling -ErrorAction SilentlyContinue)) {
        try { $Snapshot.display = Invoke-WddDisplayScaling $Manifest $Paths $State $(if ($readiness) { $readiness.graphics } else { $null }) } catch { Write-WddLog "Display scaling could not run: $($_.Exception.Message)" 'WARN' }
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
    # Schema 17: without a security stage the pre-security hooks (Start Menu Organizer) run here, after the
    # Windows settings and before the inventories and the report (once; recorded in the state).
    if (-not $State['preSecurityHooks']) { try { [void] (Invoke-WddPreSecurityHooks $Manifest $Paths $State) } catch { Write-WddLog "Pre-security hooks: $($_.Exception.Message)" 'WARN' } }
    # Schema 18: the primary report also without a security stage (the default: Microsoft Defender), after
    # the display, the Windows settings, the Start menu and startup cleanup and before the power plan is
    # restored. Written once (a security stage writes it before its release).
    if (-not (Get-WddStage $Manifest 'security') -and -not (Test-Path -LiteralPath (Join-Path $Paths.Root 'reports\deployment-report-primary.json')) -and (Get-Command Write-WddPrimaryReport -ErrorAction SilentlyContinue)) {
        try { [void] (Write-WddPrimaryReport $Manifest $Paths $State $Snapshot) } catch { Write-WddLog "Primary report: $($_.Exception.Message)" 'WARN' }
    }
    # Schema 15: read-only inventories of the finished computer (after the security software).
    if (Get-Command Invoke-WdiInventory -ErrorAction SilentlyContinue) {
        $sid = $(if (Get-Command Get-WdxUserSid -ErrorAction SilentlyContinue) { Get-WdxUserSid $State } elseif ($State['initializedBy']) { try { ([Security.Principal.NTAccount] [string] $State['initializedBy']).Translate([Security.Principal.SecurityIdentifier]).Value } catch { '' } } else { '' })
        try { $Snapshot.inventory = Invoke-WdiInventory (Join-Path $Paths.Root 'reports') $sid } catch { Write-WddLog "Inventories could not be collected: $($_.Exception.Message)" 'WARN' }
    }
    # Schema 12: the deployment has ended (whatever its result): the original power plan comes back and
    # the deployment-only automatic sign-in is switched off. Schema 18: after the last configuration step
    # (display, settings, Start menu, startup cleanup, primary report), before the final report.
    if (Get-Command Restore-WddTemporaryOverrides -ErrorAction SilentlyContinue) {
        [void] (Restore-WddTemporaryOverrides $Paths $(if ($DeadlineReached -and -not $Snapshot.allFinal) { 'deployment ended at its deadline' } else { "deployment finished ($overall)" }))
        $pv = Get-WddPowerView $Paths
        if ($pv) { $Snapshot.power = $pv }
    }
    # Schema 18: startup entries checked again after the last restart and the security software (read-only).
    $startupRecheck = $null
    try { $startupRecheck = Invoke-WddStartupRecheck $Manifest $Paths $State } catch { Write-WddLog "Startup re-check: $($_.Exception.Message)" 'WARN' }
    $report = New-WddReport $Manifest $Paths $State $Snapshot $overall $reason
    $report.reportKind = 'final'
    if ($startupRecheck) {
        $report.startupRecheck = $startupRecheck
        if ($startupRecheck.status -eq 'reEnabled') { $report.remainingTasks = @(@($report.remainingTasks) + "Startup: $($startupRecheck.message)") }
    }
    if ($readiness) { $report.deviceReadiness = $readiness }
    if ($secResult) {
        $report.securityResult = $secResult
        if ($secResult.state -notin 'protectionActive', 'installedSupplementary', 'notSelected') { $report.remainingTasks = @(@($report.remainingTasks) + "Security: $($secResult.state). $($secResult.message)") }
        # After deployment 6: a documented manual step (for example Malwarebytes registered in place of Microsoft Defender).
        foreach ($ms in @($secResult['manualSteps'])) { if ($ms) { $report.remainingTasks = @(@($report.remainingTasks) + "Security ($($ms.product)): $($ms.reason) $($ms.step)") } }
    }
    $officeDetails = Get-WddOfficeDetails $Manifest $State $Snapshot
    if ($officeDetails) { $report.officeDetails = $officeDetails }
    if ($State['preSecurityHooks']) { $report.integrationHooks = @($State['preSecurityHooks']) }
    $prim = Join-Path $Paths.Root 'reports\deployment-report-primary.txt'
    if (Test-Path -LiteralPath $prim) { $report.logs['primaryReport'] = $prim }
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
        # Schema 17: the Start Menu Organizer maintenance tool (preview, apply, restore, report); no scheduled task.
        if ($Manifest.ContainsKey('startMenu') -and $Manifest.startMenu -and $Manifest.startMenu['enabled']) {
            $launcher = Join-Path $Paths.Package 'scripts\start-menu\Start-Menu-Organizer.cmd'
            if (Test-Path -LiteralPath $launcher) { New-WddShortcut ([string] $Manifest.startMenu['shortcut']) $launcher '' 'Windows Deployment Builder: preview, re-apply or restore the Start menu organization (installed applications are never removed)' }
        }
        # Schema 18: the Startup Apps Cleanup maintenance tool (preview, apply, undo, report); no scheduled task.
        if ($Manifest.ContainsKey('startupCleanup') -and $Manifest.startupCleanup -and $Manifest.startupCleanup['enabled']) {
            $launcher = Join-Path $Paths.Package 'scripts\startup\Startup-Apps-Cleanup.cmd'
            if (Test-Path -LiteralPath $launcher) { New-WddShortcut ([string] $Manifest.startupCleanup['shortcut']) $launcher '' 'Windows Deployment Builder: preview, re-apply or undo the startup application cleanup (entries are disabled, never deleted)' }
        }
        if ($health) {
            $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
            New-WddShortcut $script:HealthShortcut $ps "-NoProfile -ExecutionPolicy Bypass -File `"$([IO.Path]::GetFullPath($script:HealthScript))`" -Mode Dashboard -Elevate" 'Windows Deployment Builder: verify the deployment (read-only) and open the health report'
        }
    } catch { Write-WddLog "Could not update the desktop shortcuts: $($_.Exception.Message)" 'WARN' }
    try { Unregister-WddTask '\WindowsDeploymentBuilder\' 'Deployment' } catch { Write-WddLog "Could not remove the monitor task: $($_.Exception.Message)" 'WARN' }
    # Schema 18: a security-software task that was never released (deadline) is not left behind.
    $sec = Get-WddStage $Manifest 'security'
    if ($sec -and -not ($State['stages'] -is [hashtable] -and $State.stages['security'] -is [hashtable] -and $State.stages['security']['releasedUtc'])) {
        try { Unregister-WddTask $sec.task.path $sec.task.name } catch { Write-WddLog "Could not remove the unreleased security software task: $($_.Exception.Message)" 'WARN' }
    }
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
