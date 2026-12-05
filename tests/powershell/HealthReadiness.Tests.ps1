#Requires -Version 5.1
<#
    Post-deployment 5 scenario tests: system readiness, security verification and the reports
    (Complete-Deployment.ps1, contract section 5).
      - device classification: missing driver (code 28, unknown device), driver signature (code 52),
        hardware failure (code 43, USB descriptor), restart pending (code 14), disabled, generic display;
        "No device problems detected" only when verified;
      - graphics readiness: Microsoft Basic Display Adapter vs a vendor driver, and where the driver came
        from (Windows Update during the deployment, not from the deployment, installed outside WDB);
      - security verification states (Windows Security Center productState);
      - the primary report written before the security software and never overwritten; the final
        report's wording while the security stage has no outcome.

    The deployment-5 devices are SIMULATED from the owner's description (reported by the owner, not
    re-verified from logs). Every Windows boundary is simulated (ProvisioningSim.ps1, HealthSim.ps1 and
    the Windows Security registrations below); nothing on this computer is read or changed.

    Run: powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests\powershell\HealthReadiness.Tests.ps1 -Fixture <dir>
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
$script:MutexName = "Global\WDD-Readiness-Test-$([guid]::NewGuid().ToString('N'))"
$script:MainFixture = $Fixture
$script:SecurityFixture = Join-Path $Fixture 'security'

. (Join-Path $PSScriptRoot 'ProvisioningSim.ps1')
. (Join-Path $PSScriptRoot 'HealthSim.ps1')

# Windows Security registrations (root\SecurityCenter2), simulated for these scenarios only.
$script:SimAv = $null
$script:SimAvThrows = $false
function Get-WddAntivirusProducts {
    if ($script:SimAvThrows) { throw 'Invalid namespace (simulated)' }
    $list = @(@($(if ($null -ne $script:SimAv) { $script:SimAv } else { @(@{ name = 'Windows Defender'; productState = 397568 }) })) | ForEach-Object {
        $d = ConvertFrom-WddProductState ([int] $_.productState)
        [ordered]@{ name = [string] $_.name; enabled = $d.enabled; upToDate = $d.upToDate; productState = $d.productState; scanner = $d.scanner }
    })
    return , $list
}

Write-Output "Post-deployment 5 readiness, security and report scenarios (fixture $Fixture)"

function Get-Readiness { $r = Get-WddDeviceReadiness $script:Paths; return $r }
function Set-OneDisplay { param([int] $W, [int] $H, [int] $Wcm, [int] $Hcm, [string] $Name = 'Panel') $script:SimDisplays = @(@{ id = "DISPLAY\$Name\1"; name = $Name; width = $W; height = $H; widthCm = $Wcm; heightCm = $Hcm }) }
function Find-Problem { param($R, [string] $Name) @(@($R.problems) + @($R.pendingRestart) + @($R.generic) | Where-Object { $_.name -eq $Name }) | Select-Object -First 1 }

# The fifth deployment's unresolved devices as the owner described them (i7-7700K, Gigabyte Z170, GTX 1080), simulated.
function Set-Deployment5Devices {
    $script:SimDevices = @(
        @{ name = 'SM Bus Controller'; class = ''; problemCode = 28; hardwareIds = @('PCI\VEN_8086&DEV_A123&SUBSYS_50011458&REV_31', 'PCI\VEN_8086&DEV_A123'); service = ''; deviceId = 'PCI\VEN_8086&DEV_A123&SUBSYS_50011458&REV_31\3&11583659&0&FC' }
        @{ name = 'PCI Memory Controller'; class = ''; problemCode = 28; hardwareIds = @('PCI\VEN_8086&DEV_A121&SUBSYS_50011458&REV_31'); service = '' }
        @{ name = 'Unknown device'; class = ''; problemCode = 28; hardwareIds = @('ACPI\VEN_INT&DEV_3F0D', 'ACPI\INT3F0D'); service = '' }
        @{ name = 'SASKUTIL'; class = 'LegacyDriver'; problemCode = 52; hardwareIds = @(); service = 'SASKUTIL'; deviceId = 'ROOT\LEGACY_SASKUTIL\0000' }
        @{ name = 'SASDIFSV'; class = 'LegacyDriver'; problemCode = 52; hardwareIds = @(); service = 'SASDIFSV'; deviceId = 'ROOT\LEGACY_SASDIFSV\0000' }
        @{ name = 'Microsoft Basic Display Adapter'; class = 'Display'; problemCode = 0; hardwareIds = @('PCI\VEN_10DE&DEV_1B80&SUBSYS_37311458&REV_A1'); service = 'BasicDisplay' }
        @{ name = 'Intel(R) Ethernet Connection (2) I219-V'; class = 'Net'; problemCode = 0; hardwareIds = @('PCI\VEN_8086&DEV_15B8'); service = 'e1dexpress' }
    )
}

# ------------------------------------------------------------------------------------------------
# Device readiness
# ------------------------------------------------------------------------------------------------

Test-Scenario 'deployment 5 devices (simulated): missing chipset drivers with Intel chipset guidance, unknown device by hardware ID, SUPERAntiSpyware signature failures, Basic Display' {
    Set-Deployment5Devices
    $r = Get-Readiness
    Assert-Equal "$($r.inventory) $($r.devices) $($r.ok) $(@($r.problems).Count)" 'ok 7 2 5' 'inventory, devices, without problems, problems'
    Assert-Equal "$($r.counts.missingDriver) $($r.counts.signature) $($r.counts.hardwareFailure) $($r.counts.generic)" '3 2 0 1' 'counts by kind'
    Assert-Equal "$($r.problemCodes['28']) $($r.problemCodes['52'])" '3 2' 'problem codes'
    $sm = Find-Problem $r 'SM Bus Controller'
    Assert-Equal "$($sm.kind) $($sm.detail) $($sm.vendor)" 'missingDriver noDriver Intel' 'SM Bus: a missing driver'
    Assert-True ($sm.driverSource -match 'Intel Chipset Device Software' -and $sm.driverSource -match 'motherboard') "official sources: $($sm.driverSource)"
    Assert-Equal (@($sm.hardwareIds) -join ',') 'PCI\VEN_8086&DEV_A123&SUBSYS_50011458&REV_31,PCI\VEN_8086&DEV_A123' 'hardware IDs (no instance id)'
    Assert-True ((Find-Problem $r 'PCI Memory Controller').driverSource -match 'Intel Chipset Device Software') 'PCI Memory Controller: chipset'
    $u = Find-Problem $r 'Unknown device'
    Assert-Equal "$($u.kind) $($u.detail) [$($u.vendor)]" 'missingDriver unknownDevice []' 'unknown device: no vendor guessed from an ACPI id'
    Assert-True ($u.driverSource -match 'hardware ID' -and $u.driverSource -match 'no driver is guessed') $u.driverSource
    $sas = Find-Problem $r 'SASKUTIL'
    Assert-Equal "$($sas.kind) $($sas.problemCode)" 'signature 52' 'code 52 is a signature failure, not a missing driver'
    Assert-Equal (@($sas.hardwareIds) -join ',') 'ROOT\LEGACY_SASKUTIL\0000' 'a ROOT software device is identified by its instance id'
    Assert-True ($sas.driverSource -match 'SUPERAntiSpyware' -and $sas.guidance -match 'Do not turn off driver signature enforcement, Secure Boot or memory integrity') $sas.guidance
    Assert-Equal @($r.signatureFailures).Count 2 'signature failures listed'
    $g = Find-Problem $r 'Microsoft Basic Display Adapter'
    Assert-Equal "$($g.detail) $($g.vendor)" 'basicDisplay NVIDIA' 'generic display driver, NVIDIA by the PCI vendor ID'
    Assert-True ($r.summary -notmatch 'No device problems') "summary: $($r.summary)"
    Assert-True ($r.summary -match 'missing driver 3' -and $r.summary -match 'driver signature not verified 2') $r.summary
}

Test-Scenario 'hardware failures (code 43): a USB descriptor failure and a PCI device get no driver or motherboard advice; code 14 waits for a restart; code 22 disabled; code 10 is "other"' {
    $script:SimDevices = @(
        @{ name = 'Unknown USB Device (Device Descriptor Request Failed)'; class = 'USB'; problemCode = 43; hardwareIds = @('USB\DEVICE_DESCRIPTOR_FAILURE') }
        @{ name = 'Intel(R) USB 3.0 eXtensible Host Controller'; class = 'USB'; problemCode = 43; hardwareIds = @('PCI\VEN_8086&DEV_A12F') }
        @{ name = 'Realtek Audio'; class = 'MEDIA'; problemCode = 14; hardwareIds = @('HDAUDIO\FUNC_01&VEN_10EC&DEV_0892') }
        @{ name = 'Bluetooth Adapter'; class = 'Bluetooth'; problemCode = 22; hardwareIds = @('USB\VID_8087&PID_0A2B') }
        @{ name = 'Contoso Capture'; class = 'Media'; problemCode = 10; hardwareIds = @('USB\VID_1234&PID_0001') }
    )
    $r = Get-Readiness
    $usb = Find-Problem $r 'Unknown USB Device (Device Descriptor Request Failed)'
    Assert-Equal "$($usb.kind) $($usb.detail) [$($usb.driverSource)]" 'hardwareFailure usbEnumeration []' 'USB enumeration: hardware, no driver source'
    Assert-True ($usb.guidance -match 'another port' -and $usb.guidance -notmatch '(?i)chipset|motherboard') $usb.guidance
    $pci = Find-Problem $r 'Intel(R) USB 3.0 eXtensible Host Controller'
    Assert-Equal "$($pci.kind) [$($pci.driverSource)]" 'hardwareFailure []' 'code 43 on PCI: hardware failure, no driver source'
    Assert-True ($pci.guidance -match 'malfunction, not a missing driver' -and $pci.guidance -notmatch '(?i)chipset|motherboard') $pci.guidance
    Assert-Equal "$(@($r.pendingRestart).Count) $($r.restartPending) $($r.counts.pendingRestart)" '1 True 1' 'code 14 waits for a restart'
    Assert-Equal "$((Find-Problem $r 'Bluetooth Adapter').kind) $((Find-Problem $r 'Contoso Capture').kind)" 'disabled other' 'disabled and other'
    # The deployment report's device list (LAN monitor, remaining tasks) uses the same classification.
    $rep = Get-WddDeviceReport
    Assert-Equal (@($rep.unresolved | ForEach-Object { $_.kind }) -join ',') 'HardwareOrConnection,HardwareFailure,RestartRequired,Problem' 'device report kinds (disabled not listed)'
    Assert-True (-not (@($rep.unresolved | Where-Object { $_.kind -like 'Hardware*' -and $_.driverSource }).Count)) 'no driver source for a hardware failure'
}

Test-Scenario '"No device problems detected" only when the inventory succeeded and nothing is listed' {
    $script:SimDevices = @(@{ name = 'Intel(R) Ethernet Connection I219-V'; class = 'Net'; problemCode = 0; hardwareIds = @('PCI\VEN_8086&DEV_15B8') }, @{ name = 'Disconnected Phone'; class = 'WPD'; problemCode = 45; hardwareIds = @('USB\VID_04E8&PID_6860') })
    $r = Get-Readiness
    Assert-True ($r.summary -match '^No device problems detected \(2 devices\)') $r.summary
    $script:SimDevicesThrow = $true
    $r = Get-Readiness
    Assert-Equal $r.inventory 'failed' 'inventory failed'
    Assert-True ($r.summary -match 'unverified' -and $r.summary -notmatch 'No device problems') $r.summary
    $script:SimDevicesThrow = $false
    $script:SimDevices = @(@{ name = 'Realtek Audio'; class = 'MEDIA'; problemCode = 14; hardwareIds = @('HDAUDIO\FUNC_01') })
    Assert-True ((Get-Readiness).summary -match '^No device problems other than 1 device\(s\) waiting for a restart') 'restart pending is said'
}

# ------------------------------------------------------------------------------------------------
# Graphics readiness
# ------------------------------------------------------------------------------------------------

Test-Scenario 'graphics on the Microsoft Basic Display Adapter (deployment 5): basicDisplay, the current 1024 x 768 mode, the monitor''s recommended mode, NVIDIA guidance; WDB claims no driver' {
    $script:SimVideo = @(@{ name = 'Microsoft Basic Display Adapter'; pnpId = 'PCI\VEN_10DE&DEV_1B80&SUBSYS_37311458&REV_A1\4&1&0&0008'; basic = $true })
    Set-OneDisplay 2560 1440 60 34
    $g = (Get-Readiness).graphics
    Assert-Equal "$($g.state) $($g.basicDisplay) $($g.vendorId) $($g.driverSource)" 'basicDisplay True 10DE none' 'basic display'
    Assert-Equal "$($g.resolution) / $($g.recommended) / $($g.monitors)" '1024 x 768 / 2560 x 1440 / 1' 'current and recommended mode'
    Assert-True ($g.guidance -match '^NVIDIA graphics\. Graphics driver: nvidia\.com/drivers') $g.guidance
    Set-OneDisplay 0 0 0 0 'NoEdid'
    Assert-Equal "[$((Get-Readiness).graphics.recommended)]" '[]' 'no recommended mode without a reliable EDID'
}

Test-Scenario 'graphics driver source: from Windows Update during the deployment, not from the deployment, or installed outside WDB after the primary report' {
    Initialize-Embedded | Out-Null
    $script:SimGraphics = @(@{ name = 'NVIDIA GeForce GTX 1080'; pnpId = 'PCI\VEN_10DE&DEV_1B80&SUBSYS_37311458\4&1&0&0008'; driverVersion = '32.0.15.6094'; provider = 'NVIDIA'; currentWidth = 2560; currentHeight = 1440 })
    $g = (Get-Readiness).graphics
    Assert-Equal "$($g.state) $($g.adapter) $($g.provider) $($g.version) $($g.driverSource)" 'ready NVIDIA GeForce GTX 1080 NVIDIA 32.0.15.6094 notByDeployment' 'vendor driver, not by the deployment'
    Assert-True ($g.driverSourceText -match 'Not installed by the deployment') $g.driverSourceText
    Write-WddJson (Join-Path $script:Paths.Root 'Updates\result.json') @{ status = 'Succeeded'; drivers = @(@{ title = 'NVIDIA - Display - 32.0.15.6094'; result = 'Succeeded'; device = @{ hardwareID = 'PCI\VEN_10DE&DEV_1B80&SUBSYS_37311458'; class = 'Display'; model = 'NVIDIA GeForce GTX 1080' } }) }
    $g = (Get-Readiness).graphics
    Assert-True ($g.driverSource -eq 'windowsUpdate' -and $g.driverSourceText -match 'NVIDIA - Display - 32\.0\.15\.6094') "Windows Update: $($g.driverSourceText)"
    # The primary report still showed the basic display; Windows Update installed no graphics driver: installed outside WDB.
    Write-WddJson (Join-Path $script:Paths.Root 'Updates\result.json') @{ status = 'Succeeded'; drivers = @() }
    Write-WddJson (Join-Path $script:Paths.Root 'reports\deployment-report-primary.json') @{ deviceReadiness = @{ graphics = @{ basicDisplay = $true } } }
    $g = (Get-Readiness).graphics
    Assert-True ($g.driverSource -eq 'outsideDeployment' -and $g.driverSourceText -match 'outside Windows Deployment Builder') "outside: $($g.driverSourceText)"
    $script:SimGraphicsThrows = $true
    $g = (Get-Readiness).graphics
    Assert-True ($g.state -eq 'unknown' -and @($g.errors).Count -and $null -eq $g.basicDisplay) 'unreadable adapters: unknown, never "ready"'
}

# ------------------------------------------------------------------------------------------------
# Security verification (Windows Security Center)
# ------------------------------------------------------------------------------------------------

Test-Scenario 'productState decode: only "on" is protection (expired and snoozed are not); definitions state' {
    $c = { param([int] $s) $d = ConvertFrom-WddProductState $s; "$($d.scanner) $($d.enabled) $($d.upToDate)" }
    Assert-Equal (& $c 397568) 'on True True' '0x061100 Defender on'
    Assert-Equal (& $c 397584) 'on True False' '0x061110 on, definitions out of date'
    Assert-Equal (& $c 393472) 'off False True' '0x060100 off'
    Assert-Equal (& $c 401664) 'snoozed False True' '0x062100 snoozed'
    Assert-Equal (& $c 405760) 'expired False True' '0x063100 expired (the earlier decode counted it as on)'
}

Test-Scenario 'no security software selected (main fixture): notSelected, Defender named from Windows Security' {
    Initialize-Embedded | Out-Null
    $st = (Read-WddDeploymentState $script:Paths).State
    $r = Get-WddSecurityResult $script:Manifest $script:Paths $st (Get-WddSnapshot $script:Manifest $script:Paths $st)
    Assert-Equal $r.state 'notSelected' 'not selected'
    Assert-True ($r.message -match 'Microsoft Defender Antivirus' -and $r.message -match 'protection on: Windows Defender') $r.message
}

$Fixture = $script:SecurityFixture

function Invoke-ToSecurity {
    Initialize-Embedded | Out-Null
    Set-EngineResult 'windowsUpdate' 'Succeeded'
    Set-EngineResult 'applications' 'Succeeded'
    Invoke-WddMonitor $script:Paths | Out-Null
}
function Get-SecurityNow { $st = (Read-WddDeploymentState $script:Paths).State; Get-WddSecurityResult $script:Manifest $script:Paths $st (Get-WddSnapshot $script:Manifest $script:Paths $st) }
function Set-SecurityDone { param([string] $Status = 'Succeeded', [string] $Name = 'Malwarebytes') Set-EngineResult 'security' $(if ($Status -in 'Succeeded', 'AlreadyInstalled') { 'Succeeded' } else { 'CompletedWithFailures' }) @{ packages = @(@{ name = $Name; packageIdentifier = 'Malwarebytes.Malwarebytes'; source = 'winget'; status = $Status; attempts = 1; message = "sim $Status" }) } }

Test-Scenario 'security states: pending before an outcome; protectionActive only when Windows Security reports it on; setup pending; not registered; failed; unverifiable' {
    Invoke-ToSecurity
    $r = Get-SecurityNow
    Assert-Equal "$($r.state) $(@($r.products)[0].state)" 'pending pending' 'released, no outcome yet'
    Assert-True ($r.message -match '^Final security installation pending: Malwarebytes') $r.message
    Set-SecurityDone
    $script:SimAv = @(@{ name = 'Windows Defender'; productState = 393472 }, @{ name = 'Malwarebytes'; productState = 266240 })
    $r = Get-SecurityNow
    Assert-Equal "$($r.state) $(@($r.products)[0].registeredAs) $(@($r.products)[0].scanner)" 'protectionActive Malwarebytes on' 'active (registered and on)'
    $script:SimAv = @(@{ name = 'Windows Defender'; productState = 397568 }, @{ name = 'Malwarebytes'; productState = 262144 })
    $r = Get-SecurityNow
    Assert-True ($r.state -eq 'installedPendingSetup' -and @($r.products)[0].message -match 'protection is off') "registered, off: $($r.state)"
    $script:SimAv = @(@{ name = 'Windows Defender'; productState = 397568 }, @{ name = 'Malwarebytes'; productState = 274432 })
    Assert-Equal (Get-SecurityNow).state 'installedPendingSetup' 'expired licence is not protection'
    $script:SimAv = @(@{ name = 'Windows Defender'; productState = 397568 })
    $script:SimDefenderThrows = $true
    $r = Get-SecurityNow
    Assert-True ($r.state -eq 'installedNotRegistered' -and $r.message -match 'protection on: Windows Defender') "not registered, Defender not verifiable: $($r.message)"
    Assert-True ($r.defender.state -eq 'unknown' -and $r.message -match 'status not readable') "Defender status unknown: $($r.defender.message)"
    $script:SimDefenderThrows = $false
    $script:SimAvThrows = $true
    Assert-Equal (Get-SecurityNow).state 'unverifiable' 'Windows Security unreadable: never "active"'
    $script:SimAvThrows = $false
    Set-SecurityDone 'Failed'
    $r = Get-SecurityNow
    Assert-True ($r.state -eq 'failed' -and @($r.products)[0].message -match 'Not installed \(Failed\)') "failed: $(@($r.products)[0].message)"
}

Test-Scenario 'after deployment 6: Malwarebytes is a supplement next to Microsoft Defender, which is verified with its own status (active, passive, off); registered in its place, the documented manual step is reported' {
    Invoke-ToSecurity
    Set-SecurityDone
    # Free (or registration off): not registered, Defender active (Get-MpComputerStatus: Normal, real-time on).
    $script:SimAv = @(@{ name = 'Windows Defender'; productState = 397568 })
    $script:SimDefender = $null
    $r = Get-SecurityNow
    $p = @($r.products)[0]
    Assert-Equal "$($r.state) $($p.state) $($p.role) $($p.edition) $($r.defender.state) $($r.defender.amRunningMode)" 'installedSupplementary installedSupplementary supplementary freeOrNotRegistered active Normal' 'supplement next to an active Defender'
    Assert-Equal @($r.manualSteps).Count 0 'nothing to do while Defender is active'
    Assert-True ($p.message -match 'Always register Malwarebytes in the Windows Security Center' -and $p.message -match 'Premium trial') "the possible later registration and the setting are explained: $($p.message)"
    Assert-True ($r.message -match 'Microsoft Defender Antivirus: active \(running mode Normal, real-time protection on\)') $r.message
    # Premium trial registered in Windows Security: Malwarebytes on (397312 = 0x061000), Defender off in Windows Security and passive by its own status.
    $script:SimAv = @(@{ name = 'Malwarebytes'; productState = 397312 }, @{ name = 'Windows Defender'; productState = 393472 })
    $script:SimDefender = [ordered]@{ amServiceEnabled = $true; antivirusEnabled = $false; realTimeProtectionEnabled = $false; amRunningMode = 'Passive Mode' }
    $r = Get-SecurityNow
    $p = @($r.products)[0]
    Assert-Equal "$($r.state) $($p.edition) $($r.defender.state) $(@($r.manualSteps).Count)" 'protectionActive premiumOrTrial passive 1' 'Malwarebytes protects, Defender passive, one manual step'
    Assert-True (@($r.manualSteps)[0].step -match 'Settings > Security' -and @($r.manualSteps)[0].step -match 'Always register Malwarebytes in the Windows Security Center') 'the documented setting'
    foreach ($mode in @(@('Not running', 'off'), @('SxS Passive Mode', 'periodicScanning'), @('EDR Block Mode', 'passive'))) {
        $script:SimDefender = [ordered]@{ amServiceEnabled = $true; antivirusEnabled = $false; realTimeProtectionEnabled = $false; amRunningMode = $mode[0] }
        Assert-Equal (Get-SecurityNow).defender.state $mode[1] "running mode $($mode[0])"
    }
    $script:SimDefender = [ordered]@{ amServiceEnabled = $true; antivirusEnabled = $true; realTimeProtectionEnabled = $false; amRunningMode = 'Normal' }
    Assert-Equal (Get-SecurityNow).defender.state 'realTimeOff' 'Normal mode with real-time protection off is not "active"'
    # Not registered while Defender is off: nobody is confirmed protecting, never a supplement.
    $script:SimAv = @(@{ name = 'Windows Defender'; productState = 393472 })
    $script:SimDefender = [ordered]@{ amServiceEnabled = $false; antivirusEnabled = $false; realTimeProtectionEnabled = $false; amRunningMode = 'Not running' }
    Assert-Equal (Get-SecurityNow).state 'installedNotRegistered' 'not a supplement without an active Defender'
    # The final report: Defender's line and the manual step as a remaining task (a follow-up, not "Succeeded").
    $script:SimAv = @(@{ name = 'Malwarebytes'; productState = 397312 }, @{ name = 'Windows Defender'; productState = 393472 })
    $script:SimDefender = [ordered]@{ amServiceEnabled = $true; antivirusEnabled = $false; realTimeProtectionEnabled = $false; amRunningMode = 'Passive Mode' }
    Assert-Equal (Invoke-WddMonitor $script:Paths) 'Completed:CompletedWithFollowUp' 'a manual step is a follow-up'
    $j = Read-WddJson $script:Paths.ReportJson
    Assert-True (@($j.remainingTasks) -match '^Security \(Malwarebytes\): Registered in Windows Security') 'remaining task'
    $text = [IO.File]::ReadAllText($script:Paths.ReportText)
    Assert-True ($text -match 'Microsoft Defender Antivirus \(Get-MpComputerStatus\): passive, running mode Passive Mode, real-time protection off' -and $text -match 'MANUAL STEP \(Malwarebytes\)') 'report text'
    $script:SimDefender = $null
}

Test-Scenario 'after deployment 6: a supplement next to an active Defender completes the deployment as Succeeded' {
    Invoke-ToSecurity
    Set-SecurityDone
    $script:SimAv = @(@{ name = 'Windows Defender'; productState = 397568 })
    $script:SimDefender = $null
    Assert-Equal (Invoke-WddMonitor $script:Paths) 'Completed:Succeeded' 'supplement + active Defender'
    $j = Read-WddJson $script:Paths.ReportJson
    Assert-Equal "$($j.securityResult.state) $(@($j.remainingTasks | Where-Object { $_ -match '^Security' }).Count)" 'installedSupplementary 0' 'no security task'
}

Test-Scenario 'account or activation required by the vendor (Bitdefender): installed but not registered is setup pending, never active; a product that needs a restart asks the coordinator' {
    Invoke-ToSecurity
    $stage = @($script:Manifest.stages | Where-Object { $_.id -eq 'security' })[0]
    $stage.packages = @('Bitdefender Antivirus Free')
    Set-SecurityDone 'Succeeded' 'Bitdefender Antivirus Free'
    $script:SimAv = @(@{ name = 'Windows Defender'; productState = 397568 })
    $r = Get-SecurityNow
    Assert-True ($r.state -eq 'installedPendingSetup' -and @($r.products)[0].message -match 'account sign-in or activation') "$($r.state): $(@($r.products)[0].message)"
    $stage.packages = @('Malwarebytes')
    Set-SecurityDone 'RequiresRestart'
    $st = (Read-WddDeploymentState $script:Paths).State
    $v = Invoke-WddSecurityVerification $script:Manifest $script:Paths $st (Get-WddSnapshot $script:Manifest $script:Paths $st) -RequestRestart
    Assert-Equal "$($v.state) $($v.restartRequested)" 'installedPendingSetup True' 'restart needed'
    $req = Read-WddJson (Join-Path $script:Paths.Root 'state\restart-requests\security.json')
    Assert-Equal "$($req.owner) $($req.resume) $($req.bootTimeUtc)" "security verify $($script:SimBoot.ToString('o'))" 'restart request (contract section 4), valid in this boot'
    Assert-Equal (@($script:SimRestarts).Count) 0 'never restarts by itself'
    Assert-Equal (Read-WddJson (Join-Path $script:Paths.Root 'reports\security-result.json')).state 'installedPendingSetup' 'security-result.json written'
}

# ------------------------------------------------------------------------------------------------
# Primary report and final report
# ------------------------------------------------------------------------------------------------

Test-Scenario 'primary report before the security software: written once with "final security installation pending", readiness, hooks, inventories, Office; copied to the public folder; never overwritten' {
    Set-Deployment5Devices
    Invoke-ToSecurity
    $st = (Read-WddDeploymentState $script:Paths).State
    $snap = Get-WddSnapshot $script:Manifest $script:Paths $st
    # The monitor writes it itself when it releases the security software (Step-WddSecurityRelease).
    Assert-True $st.stages['security']['primaryReportUtc'] 'written by the monitor before the release'
    $w = Write-WddPrimaryReport $script:Manifest $script:Paths $st $snap
    Assert-Equal $w.status 'AlreadyWritten' "never written twice ($($w.message))"
    $j = Read-WddJson $w.json
    Assert-Equal "$($j.reportKind) $($j.final) $($j.overall) $($j.outcome) $($j.mainDeploymentOverall)" 'primary False SecurityInstallationPending InProgress Succeeded' 'never called complete'
    Assert-Equal $j.securityResult.state 'pending' 'security pending'
    Assert-Equal "$($j.deviceReadiness.counts.missingDriver) $($j.deviceReadiness.counts.signature) $($j.deviceReadiness.graphics.state)" '3 2 ready' 'device readiness'
    Assert-Equal (@($j.integrationHooks | ForEach-Object { "$($_.id)=$($_.status)" }) -join ',') 'startMenuOrganizer=completed,startupCleanup=completed' 'schema 18: the organizer and the startup cleanup ran (simulated)'
    Assert-True ($j.inventory.startMenu.shortcuts -ge 1 -and $j.inventory.startup.entries -ge 1) 'Start and startup inventories'
    Assert-True (@($j.remainingTasks) -match '^Security software: final installation pending') 'outstanding task'
    if ($script:Manifest.ContainsKey('office') -and $script:Manifest.office) { Assert-True ($j.officeDetails.activation.status -in 'NotRequested', 'NotAttempted') "activation never assumed: $($j.officeDetails.activation.status)" }
    $text = [IO.File]::ReadAllText($w.text)
    Assert-True ($text -match 'PRIMARY deployment report' -and $text -match 'THE DEPLOYMENT IS NOT COMPLETE: the final security installation is pending') 'text header'
    Assert-True ($text -match 'Device readiness' -and $text -match 'SASKUTIL' -and $text -match 'hardware ID: PCI\\VEN_8086&DEV_A123') 'text device readiness'
    $pub = Join-Path (Join-Path (Join-Path $script:Paths.Root 'ExportedReports') $script:Manifest.packageId) 'deployment-report-primary.txt'
    Assert-True (Test-Path -LiteralPath $pub) 'copied to the public report folder'
    $hash = (Get-FileHash -LiteralPath $w.text).Hash
    $st.overall = 'changed'; $script:SimDevices = @()
    $again = Write-WddPrimaryReport $script:Manifest $script:Paths $st $snap
    Assert-Equal $again.status 'AlreadyWritten' 'second call'
    Assert-Equal (Get-FileHash -LiteralPath $w.text).Hash $hash 'never overwritten'
}

Test-Scenario 'final report: the security outcome verified with Windows Security; the primary report is kept unchanged; protection active only when reported on' {
    Invoke-ToSecurity
    $st = (Read-WddDeploymentState $script:Paths).State
    $w = Write-WddPrimaryReport $script:Manifest $script:Paths $st (Get-WddSnapshot $script:Manifest $script:Paths $st)
    Save-WddState $script:Paths $st
    $hash = (Get-FileHash -LiteralPath $w.text).Hash
    Set-SecurityDone
    $script:SimAv = @(@{ name = 'Windows Defender'; productState = 393472 }, @{ name = 'Malwarebytes'; productState = 266240 })
    $out = Invoke-WddMonitor $script:Paths
    Assert-Equal $out 'Completed:Succeeded' 'completed'
    $r = Read-WddJson $script:Paths.ReportJson
    Assert-Equal "$($r.reportKind) $($r.securityResult.state)" 'final protectionActive' 'final report'
    Assert-Equal (Read-WddJson (Join-Path $script:Paths.Root 'reports\security-result.json')).state 'protectionActive' 'security-result.json'
    $text = [IO.File]::ReadAllText($script:Paths.ReportText)
    Assert-True ($text -match 'Security \(verified with Windows Security\): protectionActive' -and $text -notmatch 'NOT COMPLETE') 'text'
    Assert-True ($r.logs.primaryReport -like '*deployment-report-primary.txt') 'final report points to the primary one'
    Assert-Equal (Get-FileHash -LiteralPath $w.text).Hash $hash 'primary report unchanged'
    $dir = Join-Path (Join-Path $script:Paths.Root 'ExportedReports') $script:Manifest.packageId
    foreach ($f in 'deployment-report.txt', 'deployment-report-primary.txt', 'security-result.json') { Assert-True (Test-Path -LiteralPath (Join-Path $dir $f)) "exported $f" }
}

Test-Scenario 'final report: installed but not registered is a follow-up (never "Succeeded"); at the deadline without a security outcome the report says the deployment is NOT complete' {
    Invoke-ToSecurity
    Set-SecurityDone
    $script:SimAv = @(@{ name = 'Windows Defender'; productState = 397568 })
    # Not registered and Microsoft Defender not verified active (after deployment 6 a supplement next to an active Defender is a success).
    $script:SimDefenderThrows = $true
    Assert-Equal (Invoke-WddMonitor $script:Paths) 'Completed:CompletedWithFollowUp' 'follow-up'
    Assert-True (@((Read-WddJson $script:Paths.ReportJson).remainingTasks) -match '^Security: installedNotRegistered') 'remaining task'
    $script:SimDefenderThrows = $false
    Reset-Sim
    Invoke-ToSecurity
    $st = (Read-WddDeploymentState $script:Paths).State
    $overall = Complete-WddDeployment $script:Manifest $script:Paths $st (Get-WddSnapshot $script:Manifest $script:Paths $st) -DeadlineReached
    Assert-Equal $overall 'Incomplete' 'incomplete at the deadline'
    $r = Read-WddJson $script:Paths.ReportJson
    Assert-True ($r.reason -match 'final security installation has not reached an outcome' -and $r.securityResult.state -eq 'pending') $r.reason
    Assert-True ([IO.File]::ReadAllText($script:Paths.ReportText) -match 'THE DEPLOYMENT IS NOT COMPLETE: the final security installation has not reached an outcome') 'text says NOT complete'
}

Test-Scenario 'safety: every Windows boundary of these scenarios is simulated' {
    foreach ($n in 'Get-WddGraphicsAdapters', 'Get-WddMonitors') { Assert-True ((Get-Command $n).ScriptBlock.File -like '*HealthSim.ps1') "$n is the simulation" }
    Assert-True ((Get-Command Get-WddPnpDevices).ScriptBlock.File -like '*ProvisioningSim.ps1') 'devices simulated'
    Assert-True ((Get-Command Get-WddAntivirusProducts).ScriptBlock.File -like '*HealthReadiness.Tests.ps1') 'Windows Security simulated'
    Assert-True ((Get-Command Get-WddDefenderStatus).ScriptBlock.File -like '*ProvisioningSim.ps1') 'Microsoft Defender status simulated'
    Assert-Equal $env:WDB_NO_SYSTEM_CHANGES '1' 'second line of defence set'
    $refused = & {
        . (Join-Path $pkgScripts 'finalization\Complete-Deployment.ps1')
        $o = @()
        foreach ($n in 'Get-WddGraphicsAdapters', 'Get-WddMonitors') { try { [void] (& $n); $o += "$n read" } catch { if ($_.Exception.Message -notmatch 'refused') { $o += "$n`: $($_.Exception.Message)" } } }
        , $o
    }
    Assert-Equal (@($refused) -join '; ') '' 'the real adapters refuse under WDB_NO_SYSTEM_CHANGES'
}

Write-Output ''
Write-Output "$($script:Passed) passed, $($script:Failures) failed"
if ($script:Failures -gt 0) { exit 1 }
exit 0
