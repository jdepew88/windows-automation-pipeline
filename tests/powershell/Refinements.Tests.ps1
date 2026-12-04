#Requires -Version 5.1
<#
    Scenario tests for schema 15 (final deployment refinements):
      - the five essential pins resolve to apps that exist; recent-activity preferences re-checked;
      - XPS Document Writer, optional Print and Document Services components and Windows optional
        features (changed at the first sign-in, verified at the end; capability fallback; not present);
      - the system drive label (HDD hint, never overriding the choice);
      - the read-only Start menu and startup inventories and the exported report files;
      - third-party security software installed last: registered disabled at the first sign-in,
        released by the monitor only when everything else is final, reported separately.

    Runs the REAL generated packages (deployment-fixture.ts: the main fixture and <fixture>\security)
    against the simulated computer of ProvisioningSim.ps1. Nothing on the computer running the tests
    is read or changed (optional features, volumes, Start menu, startup entries, tasks, antivirus).

    Run: powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests\powershell\Refinements.Tests.ps1 -Fixture <dir>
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
$script:MutexName = "Global\WDD-Refinements-Test-$([guid]::NewGuid().ToString('N'))"
$script:MainFixture = $Fixture
$script:SecurityFixture = Join-Path $Fixture 'security'

. (Join-Path $PSScriptRoot 'ProvisioningSim.ps1')
. (Join-Path $PSScriptRoot 'HealthSim.ps1')

Write-Output "Schema 15 refinement scenarios (fixture $Fixture)"

function Get-ExperienceReport { Read-WddJson (Join-Path $script:Paths.Root 'reports\windows-experience.json') }
function Invoke-Finish { Initialize-Embedded | Out-Null; Set-EngineResult 'windowsUpdate' 'Succeeded'; Set-EngineResult 'applications' 'Succeeded'; Invoke-WddMonitor $script:Paths }

# ------------------------------------------------------------------------------------------------
# Main fixture (owner defaults)
# ------------------------------------------------------------------------------------------------

Test-Scenario 'manifest contract: five pins, features, XPS, drive label, recent-activity values, inventory script' {
    $x = $script:Manifest.experience
    Assert-Equal (@($x.pins) -join ',') 'Microsoft Edge,Settings,Control Panel,Microsoft Store,File Explorer' 'five pins in order'
    $f = @{}; foreach ($c in @($x.features)) { $f[$c.key] = "$($c.featureName) $($c.action) $($c.group)" }
    Assert-Equal $f['virtualMachinePlatform'] 'VirtualMachinePlatform enable optional' 'VMP'
    Assert-Equal $f['windowsSubsystemForLinux'] 'Microsoft-Windows-Subsystem-Linux enable optional' 'WSL'
    Assert-Equal $f['lpdService'] 'Printing-Foundation-LPDPrintService disable printing' 'LPD'
    Assert-Equal $f['faxAndScan'] 'FaxServicesClientPackage disable printing' 'Fax and Scan'
    Assert-True (-not $f.ContainsKey('internetPrinting') -and -not $f.ContainsKey('remoteDifferentialCompression') -and -not $f.ContainsKey('smbDirect') -and -not $f.ContainsKey('workFoldersClient')) 'unchanged features are absent'
    Assert-True $x.removeXpsWriter 'XPS writer'
    Assert-Equal $x.systemDriveLabel 'Windows SSD' 'drive label'
    Assert-True (@($x.userValues | Where-Object { $_.name -eq 'Start_TrackDocs' -and $_.value -eq 0 }).Count -eq 1) 'recent files value'
    Assert-True (@($script:Manifest.files | Where-Object { $_.path -eq 'scripts/common/DeploymentInventory.ps1' -and $_.embedded }).Count -eq 1) 'inventory script shipped and embedded'
    Assert-True (-not @($script:Manifest.stages | Where-Object { $_.id -eq 'security' }).Count) 'no security stage without security software'
}

Test-Scenario 'optional features change at the first sign-in, before the stages start' {
    Initialize-Embedded | Out-Null
    $calls = @($script:SimExperienceCalls)
    Assert-True ($calls -contains 'Feature enable VirtualMachinePlatform') 'VMP enabled'
    Assert-True ($calls -contains 'Feature enable Microsoft-Windows-Subsystem-Linux') 'WSL enabled'
    Assert-True (-not ($calls -match 'Printing-|Capability')) 'printing components wait for the end'
    $st = (Read-WddDeploymentState $script:Paths).State
    Assert-True ($st.earlyFeatures.items['feature:virtualMachinePlatform'].restartNeeded) 'restart needed recorded'
    Assert-True (Test-Path -LiteralPath (Join-Path $script:Paths.Root 'reports\optional-features.json')) 'report written'
    Assert-True ($script:Installers.Count -ge 1) 'stages still launched'
    # A second Initialize run (sign-in again) does not service the features twice.
    $script:SimExperienceCalls.Clear()
    Initialize-Embedded | Out-Null
    Assert-True (-not (@($script:SimExperienceCalls) -match 'Feature enable')) 'idempotent'
}

Test-Scenario 'end of the deployment: pins checked, XPS writer, printing components (capability fallback), features verified, label, recent activity' {
    Invoke-Finish | Out-Null
    $x = Get-ExperienceReport
    Assert-Equal $x.items.pinTargets.status 'Done' 'pinned items exist'
    Assert-Equal $x.items.xpsWriter.status 'Done' 'XPS writer off'
    Assert-True (-not @($script:SimPrinters | Where-Object { $_.name -eq 'Microsoft XPS Document Writer' }).Count) 'XPS queue gone'
    Assert-True (@($script:SimPrinters | Where-Object { $_.name -eq 'Office LaserJet' }).Count -eq 1) 'network printer kept'
    Assert-True (@($script:SimPrinters | Where-Object { $_.name -eq 'OneNote' -and $_.portName -eq 'USB001' }).Count -eq 1) 'USB printer named OneNote kept'
    Assert-Equal $x.items.'feature:lpdService'.status 'AlreadyDone' 'LPD already off'
    Assert-Equal $x.items.'feature:faxAndScan'.status 'Done' 'Fax and Scan removed through its capability'
    Assert-Equal $script:SimCapabilities['Print.Fax.Scan~~~~0.0.1.0'] 'NotPresent' 'capability removed'
    Assert-Equal $x.items.'feature:virtualMachinePlatform'.status 'AlreadyDone' 'VMP verified (enabled at the first sign-in)'
    Assert-True $x.restartNeeded 'restart still needed is reported'
    Assert-Equal $x.items.driveLabel.status 'Done' 'label set'
    Assert-Equal $script:SimVolume.label 'Windows SSD' 'label applied'
    Assert-Equal $x.items.recentActivity.status 'Done' 'reset values re-applied'
    Assert-Equal $script:SimUserValues['Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced\Start_TrackDocs'] 0 'Start_TrackDocs written for the user'
    Assert-True (-not (@($script:SimExperienceCalls) -match 'Feature (enable|disable) (MSRDC|SmbDirect|WorkFolders|Printing-Foundation-InternetPrinting)')) 'unchanged features never touched'
    $text = [IO.File]::ReadAllText($script:Paths.ReportText)
    Assert-True ($text -match 'System drive label: Done') 'report text'
}

Test-Scenario 'recent-activity values still in effect: AlreadyDone, nothing written' {
    foreach ($v in @($script:Manifest.experience.userValues)) { $script:SimUserValues["$($v.path)\$($v.name)"] = [int] $v.value }
    Invoke-Finish | Out-Null
    $x = Get-ExperienceReport
    Assert-Equal $x.items.recentActivity.status 'AlreadyDone' 'already in effect'
    Assert-True (-not (@($script:SimExperienceCalls) -match '^UserValue Set')) 'nothing written'
}

Test-Scenario 'a feature the build does not have is not a failure; a servicing error is reported and the deployment still finishes' {
    $script:SimFeatures.Remove('Printing-Foundation-LPRPortMonitor')
    $script:SimFeatureFail = @('Microsoft-Windows-Subsystem-Linux')
    $out = Invoke-Finish
    Assert-True ("$out" -like 'Completed:*') 'finished'
    $x = Get-ExperienceReport
    Assert-Equal $x.items.'feature:lprPortMonitor'.status 'NotApplicable' 'not present'
    Assert-Equal $x.items.'feature:windowsSubsystemForLinux'.status 'Failed' 'error reported'
    Assert-True ($x.items.'feature:windowsSubsystemForLinux'.followUp -match 'optionalfeatures') 'how to finish'
}

Test-Scenario 'drive label on a hard disk: the chosen label is kept, Windows HD suggested; a missing pin target is reported' {
    $script:SimVolume.mediaType = 'HDD'
    $script:SimPinTargets['Microsoft Store'] = $false
    Invoke-Finish | Out-Null
    $x = Get-ExperienceReport
    Assert-Equal $script:SimVolume.label 'Windows SSD' 'choice kept'
    Assert-True ($x.items.driveLabel.message -match 'Windows HD') 'suggested'
    Assert-Equal $x.items.pinTargets.status 'Failed' 'missing target'
    Assert-True ($x.items.pinTargets.message -match 'Microsoft Store') 'named'
}

Test-Scenario 'virtualization off in the firmware: said with the Virtual Machine Platform result' {
    $script:SimVirtualizationFirmware = $false
    Initialize-Embedded | Out-Null
    $st = (Read-WddDeploymentState $script:Paths).State
    Assert-True ($st.earlyFeatures.items['feature:virtualMachinePlatform'].message -match 'firmware') 'firmware note'
}

Test-Scenario 'inventories (read-only proposals) and the report copies are written at the end' {
    Invoke-Finish | Out-Null
    $sm = Read-WddJson (Join-Path $script:Paths.Root 'reports\start-menu-inventory.json')
    Assert-True $sm.readOnly 'read-only'
    $un = @($sm.shortcuts | Where-Object { $_.name -eq 'Uninstall qBittorrent' })
    Assert-Equal $un[0].proposedAction 'removeShortcut' 'uninstall shortcut proposal'
    $z = @($sm.shortcuts | Where-Object { $_.name -eq '7-Zip File Manager' })
    Assert-Equal $z[0].proposedAction 'flatten' 'single-app folder proposal'
    $su = Read-WddJson (Join-Path $script:Paths.Root 'reports\startup-inventory.json')
    Assert-Equal (@($su.entries | Where-Object { $_.name -eq 'Steam' })[0].proposedAction) 'disable' 'launcher proposal'
    Assert-Equal (@($su.entries | Where-Object { $_.name -eq 'SecurityHealth' })[0].proposedAction) 'keep' 'security kept'
    $r = Read-WddJson $script:Paths.ReportJson
    Assert-True ($r.inventory.startMenu.shortcuts -eq 2) 'report has the counts'
    $dir = Join-Path (Join-Path $script:Paths.Root 'ExportedReports') $script:Manifest.packageId
    foreach ($f in 'deployment-report.txt', 'deployment-report.json', 'start-menu-inventory.txt', 'startup-inventory.json', 'README.txt') { Assert-True (Test-Path -LiteralPath (Join-Path $dir $f)) "exported $f" }
    Assert-True ([IO.File]::ReadAllText((Join-Path $dir 'README.txt')) -match 'shortcut \(\.lnk\)') 'explains the shortcut'
}

Test-Scenario 'performance diagnostics from the engine timestamps (waits for a prefetch are measured, not estimated)' {
    Initialize-Embedded | Out-Null
    Set-EngineResult 'windowsUpdate' 'Succeeded'
    $t0 = $script:SimNow
    $state = @{ packages = @{
        'winget:a' = @{ name = 'A'; installStartedUtc = $t0.ToString('o'); installEndedUtc = $t0.AddMinutes(2).ToString('o'); installMethod = 'cache'; attempts = 1; download = @{ endUtc = $t0.AddMinutes(-1).ToString('o') } }
        'winget:b' = @{ name = 'B'; installStartedUtc = $t0.AddMinutes(5).ToString('o'); installEndedUtc = $t0.AddMinutes(6).ToString('o'); installMethod = 'cache'; attempts = 2; download = @{ endUtc = $t0.AddMinutes(4).ToString('o') } }
    } }
    Write-WddJson (Join-Path $script:Paths.Root 'Applications\state.json') $state
    Set-EngineResult 'applications' 'Succeeded' @{ packages = @(@{ name = 'A'; packageIdentifier = 'A.A'; source = 'winget'; status = 'Succeeded'; attempts = 1 }); timing = @{ activeMinutes = 6; totalMinutes = 6 } }
    Invoke-WddMonitor $script:Paths | Out-Null
    $pf = (Read-WddJson $script:Paths.ReportJson).applications.performance
    Assert-Equal "$($pf.gapsBetweenInstallationsMinutes) $($pf.waitingForPrefetchMinutes) $($pf.retries) $($pf.installedFromVerifiedDownload)" '3 2 1 2' 'gap 3 min, of which 2 min waiting for B''s download; one retry'
    Assert-True (@($pf.notMeasured) -contains 'installer-lock wait') 'unmeasured items named'
}

# ------------------------------------------------------------------------------------------------
# Security software installed last (<fixture>\security: owner defaults + Malwarebytes)
# ------------------------------------------------------------------------------------------------

$Fixture = $script:SecurityFixture

Test-Scenario 'security fixture: the stage, its configuration and the main queue without the security software' {
    $s = @($script:Manifest.stages | Where-Object { $_.id -eq 'security' })[0]
    Assert-True $s 'security stage'
    Assert-Equal $s.launcher 'scripts/security/Install-ApplicationEngine.ps1' 'launcher'
    Assert-Equal "$($s.task.path)$($s.task.name)" '\WindowsDeploymentBuilder\SecuritySoftware' 'task'
    Assert-Equal (@($s.packages) -join ',') 'Malwarebytes' 'packages'
    $cfg = Read-WddJson (Join-Path $script:pkgRoot 'scripts\security\applications-config.json')
    Assert-Equal "$($cfg.dataRoot)|$($cfg.taskName)|$($cfg.mutexName)|$($cfg.coordination.windowsUpdate.enabled)" 'C:\ProgramData\WindowsDeploymentBuilder\Security|SecuritySoftware|Global\WindowsDeploymentBuilder-SecuritySoftware|False' 'own data folder, task, mutex; waits for nothing itself'
    $main = Read-WddJson (Join-Path $script:pkgRoot 'scripts\applications\applications-config.json')
    Assert-True (-not @($main.packages | Where-Object { $_.packageIdentifier -eq 'Malwarebytes.Malwarebytes' }).Count) 'not in the main queue'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $script:pkgRoot 'scripts\security\ApplicationEngine.ps1'))) 'no second copy of the engine in the package (copied from the verified files)'
}

Test-Scenario 'the REAL signed installer accepts the security data folder (inside the deployment''s data folder) and still refuses others' {
    # The simulation replaces Invoke-WddInstaller, so this runs the installer's own data-folder check,
    # taken verbatim from the packaged (signed) Install-ApplicationEngine.ps1.
    $text = [IO.File]::ReadAllText((Join-Path $script:pkgRoot 'scripts\applications\Install-ApplicationEngine.ps1'))
    $lines = @($text -split "`r?`n" | Where-Object { $_ -match '^\s*\$own = \(\[string\] \$dm\.dataRoot\)' -or $_ -match '^\s*if \(\[string\] \$dataRoot -ne \$own' })
    Assert-Equal $lines.Count 2 'check found in the signed installer'
    $check = [scriptblock]::Create($lines -join "`n")
    $dm = [pscustomobject] @{ dataRoot = 'C:\ProgramData\WindowsDeploymentBuilder' }
    foreach ($case in @(
        @('C:\ProgramData\WindowsDeploymentBuilder', 'accepted'),
        @('C:\ProgramData\WindowsDeploymentBuilder\Security', 'accepted'),
        @('C:\ProgramData\WindowsDeploymentBuilderEvil', 'refused'),
        @('C:\Temp\Other', 'refused'))) {
        $dataRoot = $case[0]
        Assert-Equal (. { try { . $check; 'accepted' } catch { 'refused' } }) $case[1] $case[0]
    }
    $cfg = Read-WddJson (Join-Path $script:pkgRoot 'scripts\security\applications-config.json')
    $dataRoot = $cfg.dataRoot
    Assert-Equal (. { try { . $check; 'accepted' } catch { 'refused' } }) 'accepted' 'the generated security configuration passes'
}

Test-Scenario 'first sign-in: the security software is registered with the verified engine and held (task disabled)' {
    Initialize-Embedded | Out-Null
    Assert-True (@($script:Installers) -contains 'security/Install-ApplicationEngine.ps1 -NoStart') 'registered without starting'
    Assert-Equal $script:SimTaskEnabled['\WindowsDeploymentBuilder\SecuritySoftware'] $false 'task disabled'
    $st = (Read-WddDeploymentState $script:Paths).State
    Assert-Equal $st.stages['security'].launchResult 'Launched' 'launched'
    Assert-True (-not $st.stages['security']['releasedUtc']) 'not released'
    foreach ($f in 'ApplicationEngine.ps1', 'WinGetBootstrap.ps1', 'Install-ApplicationEngine.ps1') {
        $a = Get-FileHash -LiteralPath (Join-Path $script:Paths.Package "scripts\applications\$f") -Algorithm SHA256
        $b = Get-FileHash -LiteralPath (Join-Path $script:Paths.Package "scripts\security\$f") -Algorithm SHA256
        Assert-Equal $b.Hash $a.Hash "$f copied byte for byte"
    }
}

Test-Scenario 'while the rest of the deployment runs it waits by design (never stale, never restarted by the watchdog)' {
    Initialize-Embedded | Out-Null
    $script:SimNow = $script:SimNow.AddHours(6)
    Set-EngineStatus 'applications' 'Installing' 'Example'
    $snap = Get-WddSnapshot $script:Manifest $script:Paths ((Read-WddDeploymentState $script:Paths).State)
    $sec = @($snap.stages | Where-Object { $_.id -eq 'security' })[0]
    Assert-Equal "$($sec.state) $($sec.status)" 'Pending WaitingForDeployment' 'waiting'
    Assert-True (-not $sec.stale) 'not stale'
    Assert-True ($sec.waitingReason -match 'installs after') 'reason'
    Invoke-WddMonitor $script:Paths | Out-Null
    Assert-True (-not (@($script:StartedTasks) -contains '\WindowsDeploymentBuilder\SecuritySoftware')) 'not started'
}

Test-Scenario 'released when everything else is final: Windows settings first, main results saved, then the task enabled and started' {
    Initialize-Embedded | Out-Null
    Set-EngineResult 'windowsUpdate' 'Succeeded'
    Set-EngineResult 'applications' 'Succeeded'
    $out = Invoke-WddMonitor $script:Paths
    Assert-Equal $out 'InProgress' 'not finished yet'
    $st = (Read-WddDeploymentState $script:Paths).State
    Assert-True $st.stages['security']['releasedUtc'] 'released'
    Assert-True $st.experience['beforeSecurity'] 'Windows settings done before'
    Assert-Equal $script:SimTaskEnabled['\WindowsDeploymentBuilder\SecuritySoftware'] $true 'task enabled'
    Assert-True (@($script:StartedTasks) -contains '\WindowsDeploymentBuilder\SecuritySoftware') 'task started'
    $main = Read-WddJson (Join-Path $script:Paths.Root 'reports\main-deployment.json')
    Assert-Equal (@($main.stages | ForEach-Object { "$($_.id)=$($_.status)" }) -join ',') 'windowsUpdate=Succeeded,applications=Succeeded' 'main results saved'
    # The security engine runs, then finishes: the deployment completes and reports it separately.
    $calls = $script:SimExperienceCalls.Count
    Set-EngineResult 'security' 'Succeeded' @{ packages = @(@{ name = 'Malwarebytes'; packageIdentifier = 'Malwarebytes.Malwarebytes'; source = 'winget'; status = 'Succeeded'; attempts = 1 }) }
    $out = Invoke-WddMonitor $script:Paths
    Assert-True ("$out" -like 'Completed:*') "completed ($out)"
    $r = Read-WddJson $script:Paths.ReportJson
    Assert-Equal $r.securitySoftware.status 'Succeeded' 'reported separately'
    Assert-Equal (@($r.securitySoftware.registeredAntivirus)[0].name) 'Windows Defender' 'registration read'
    Assert-True (-not (@($script:SimExperienceCalls)[$calls..($script:SimExperienceCalls.Count)] -match 'Feature (enable|disable)|Label ')) 'Windows settings not run twice'
    Assert-True ([IO.File]::ReadAllText($script:Paths.ReportText) -match 'Security software \(installed last\)') 'text section'
}

Test-Scenario 'not released while a restart is announced' {
    Initialize-Embedded | Out-Null
    Set-EngineResult 'windowsUpdate' 'Succeeded'
    Set-EngineResult 'applications' 'Succeeded'
    $st = (Read-WddDeploymentState $script:Paths).State
    $snap = Get-WddSnapshot $script:Manifest $script:Paths $st
    Assert-Equal (Step-WddSecurityRelease $script:Manifest $script:Paths $st $snap 'Announced') 'WaitingForRestart' 'waits'
    Assert-True (-not $st.stages['security']['releasedUtc']) 'not released'
}

Test-Scenario 'safety: every new adapter is simulated in these tests' {
    foreach ($n in 'Get-WdxFeatureState', 'Set-WdxFeature', 'Set-WdxCapability', 'Get-WdxSystemVolume', 'Set-WdxVolumeLabel', 'Invoke-WdxUserValue', 'Test-WdxPinTarget', 'Get-WdiShortcutFiles', 'Get-WdiRegistryValues', 'Get-WdiLogonTasks', 'Get-WddAntivirusProducts', 'Get-WddReportExportRoot', 'Set-WddTaskEnabled', 'Invoke-WddOrganizerProcess', 'Invoke-WddStartupProcess') {
        Assert-True ((Get-Command $n).ScriptBlock.File -like '*ProvisioningSim.ps1') "$n is the simulation"
    }
    Assert-Equal $env:WDB_NO_SYSTEM_CHANGES '1' 'second line of defence set'
}

Write-Output ''
Write-Output "Refinements: $script:Passed passed, $script:Failures failed."
if ($script:Failures) { exit 1 }
exit 0
