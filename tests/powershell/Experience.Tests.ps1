#Requires -Version 5.1
<#
    Scenario tests for schema 14: the Start menu and virtual printers at the end of the deployment
    (WindowsExperience.ps1): one-time Start pins, the All apps view on the redesigned Start menu
    (build-gated), Microsoft Print to PDF and the OneNote print queues.

    Runs the REAL generated package (see deployment-fixture.ts, owner defaults) against the simulated
    computer of ProvisioningSim.ps1. The Windows build, the pin policy value, the user's Start settings,
    the optional feature and the print queues are simulated: this suite never reads or changes the
    printers, optional features or Start settings of the computer it runs on (last scenario).

    Run: powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests\powershell\Experience.Tests.ps1 -Fixture <dir>
#>
param([Parameter(Mandatory = $true)] [string] $Fixture)

$ErrorActionPreference = 'Stop'
$pkgScripts = Join-Path $Fixture 'usb\WindowsDeployment\scripts'
. (Join-Path $pkgScripts 'common\DeploymentCommon.ps1')
. (Join-Path $pkgScripts 'bootstrap\Stage-Deployment.ps1')
. (Join-Path $pkgScripts 'bootstrap\Initialize-Deployment.ps1')
. (Join-Path $pkgScripts 'finalization\Complete-Deployment.ps1')
. (Join-Path $pkgScripts 'orchestrator\DeploymentOrchestrator.ps1')
. (Join-Path $pkgScripts 'orchestrator\Show-DeploymentStatus.ps1')
. (Join-Path $pkgScripts 'monitor\DeploymentStatusServer.ps1')
$ErrorActionPreference = 'Stop'
Set-StrictMode -Off

$script:Failures = 0
$script:Passed = 0
$script:MutexName = "Global\WDD-Experience-Test-$([guid]::NewGuid().ToString('N'))"
$usb = Join-Path $Fixture 'usb'
$pkgRoot = Join-Path $usb 'WindowsDeployment'
$manifestPath = Join-Path $pkgRoot 'deployment-manifest.json'
$script:ExperienceSource = Join-Path $pkgScripts 'common\WindowsExperience.ps1'

. (Join-Path $PSScriptRoot 'ProvisioningSim.ps1')
. (Join-Path $PSScriptRoot 'HealthSim.ps1')

Write-Output "Start menu and printer scenarios (fixture $Fixture)"

function Complete-Stages {
    Set-EngineResult 'windowsUpdate' 'Succeeded'
    Set-EngineResult 'applications' 'Succeeded'
}
function Get-ExperienceReport { Read-WddJson (Join-Path $script:Paths.Root 'reports\windows-experience.json') }
function Invoke-Finish { Initialize-Embedded | Out-Null; Complete-Stages; Invoke-WddMonitor $script:Paths }

# ------------------------------------------------------------------------------------------------
# Contract
# ------------------------------------------------------------------------------------------------

Test-Scenario 'manifest contract: experience block from the owner defaults, WindowsExperience.ps1 shipped and embedded' {
    $x = $script:Manifest.experience
    Assert-True ($x -is [hashtable]) 'experience block present'
    Assert-True $x.startPinsOneTime 'one-time pins (minimal layout)'
    Assert-Equal "$($x.allAppsView.mode) $($x.allAppsView.value)" 'list 2' 'All apps view: List'
    Assert-True ($x.removePrintToPdf -and $x.removeOneNotePrinter) 'both printers'
    $f = @($script:Manifest.files | Where-Object { $_.path -eq 'scripts/common/WindowsExperience.ps1' })
    Assert-Equal $f.Count 1 'listed in the manifest'
    Assert-True $f[0].embedded 'embedded in the answer file'
}

Test-Scenario 'rules: the redesigned Start menu by build and UBR; OneNote queues only by name AND driver or port' {
    Assert-True (Test-WdxNewStartMenu @{ build = 26200; ubr = 7019 }) '25H2 7019'
    Assert-True (Test-WdxNewStartMenu @{ build = 26100; ubr = 7171 }) '24H2 7171'
    Assert-True (Test-WdxNewStartMenu @{ build = 26220; ubr = 1 }) 'later build'
    Assert-True (-not (Test-WdxNewStartMenu @{ build = 26200; ubr = 6899 })) '25H2 before KB5067036'
    Assert-True (-not (Test-WdxNewStartMenu @{ build = 22631; ubr = 9999 })) '23H2'
    $yes = @(
        @{ name = 'OneNote (Desktop)'; driverName = 'Send to Microsoft OneNote 16 Driver'; portName = 'nul:'; type = 'Local' }
        @{ name = 'Send To OneNote 2016'; driverName = 'Send to Microsoft OneNote 16 Driver'; portName = 'nul:'; type = 'Local' }
        @{ name = 'OneNote for Windows 10'; driverName = 'Microsoft Software Printer Driver'; portName = 'Microsoft.Office.OneNote_16001.14326.22094.0_x64__8wekyb3d8bbwe_microsoft.onenoteim_S-1-5-21-1'; type = 'Local' }
    )
    foreach ($p in $yes) { Assert-True (Test-WdxOneNoteQueue $p) "OneNote: $($p.name)" }
    $no = @(
        @{ name = 'OneNote'; driverName = 'HP Universal Printing PCL 6'; portName = 'USB001'; type = 'Local' }
        @{ name = 'OneNote'; driverName = 'HP Universal Printing PCL 6'; portName = 'IP_10.0.0.5'; type = 'Local' }
        @{ name = 'OneNote (Desktop)'; driverName = 'Send to Microsoft OneNote 16 Driver'; portName = '\\server\OneNote'; type = 'Connection' }
        @{ name = 'Office LaserJet'; driverName = 'OneNote lookalike'; portName = 'nul:'; type = 'Local' }
        @{ name = 'Microsoft Print to PDF'; driverName = 'Microsoft Print To PDF'; portName = 'PORTPROMPT:'; type = 'Local' }
        @{ name = 'OneNote Printer'; driverName = 'Send to Microsoft OneNote 16 Driver'; portName = 'nul:'; type = 'Local' }
        @{ name = 'OneNote (Desktop)'; driverName = 'Send to Microsoft OneNote 16 Driver'; portName = 'nul:'; type = 'Local'; shared = $true }
    )
    foreach ($p in $no) { Assert-True (-not (Test-WdxOneNoteQueue $p)) "not OneNote: $($p.name) / $($p.portName)" }
}

# ------------------------------------------------------------------------------------------------
# At the end of the deployment
# ------------------------------------------------------------------------------------------------

Test-Scenario 'redesigned Start menu: pins become a plain layout, List set and verified, Print to PDF off, OneNote queue removed; report and text' {
    Assert-Equal (Invoke-Finish) 'Completed:Succeeded' 'finished (never changes the outcome)'
    $x = Get-ExperienceReport
    Assert-Equal $x.windowsBuild '26200.7171' 'build recorded'
    Assert-Equal "$($x.items.startPins.status) $($x.items.allAppsView.status) $($x.items.printToPdf.status) $($x.items.oneNotePrinter.status)" 'NotApplicable Done Done Done' 'every step done'
    Assert-True ($x.items.startPins.message -match 'applies the pins only once \(applyOnce\)') 'applyOnce honoured: nothing to remove'
    Assert-True ($null -ne $script:SimPinsPolicy) 'pin policy value kept (later accounts get the same pins)'
    Assert-Equal $script:SimStartView 2 'AllAppsViewMode 2 (List)'
    Assert-Equal $script:SimPdfState 'Disabled' 'Print to PDF feature off'
    Assert-Equal ((@($script:SimPrinters) | ForEach-Object { $_.name }) -join ', ') 'Office LaserJet, OneNote' 'physical printers (even one named OneNote) kept'
    Assert-Equal (@($x.items.oneNotePrinter.removed) -join ',') 'OneNote (Desktop)' 'only the OneNote queue removed'
    $r = Read-WddJson $script:Paths.ReportJson
    Assert-Equal $r.experience.status 'Done' 'report section'
    Assert-True (-not (@($r.remainingTasks) -match 'Windows settings')) 'no remaining task'
    $text = [IO.File]::ReadAllText($script:Paths.ReportText)
    Assert-True ($text -match 'Start menu, printers and Windows features \(Windows build 26200\.7171\)') 'text section'
    Assert-True ($text -match 'All apps view: Done') 'text line'
}

Test-Scenario 'backward compatibility: an earlier Start menu gets nothing written (alphabetical already), reported as a fallback' {
    $script:SimOs = @{ build = 26200; ubr = 6899 }
    Invoke-Finish | Out-Null
    $x = Get-ExperienceReport
    Assert-Equal $x.items.allAppsView.status 'NotApplicable' 'not applicable'
    Assert-True ($x.items.allAppsView.message -match 'Compatibility fallback: build 26200\.6899 has the earlier Start menu') 'explained'
    Assert-True (-not (@($script:SimExperienceCalls) -match '^StartView Set')) 'no Start value written'
    Assert-Equal $x.status 'Done' 'not a follow-up'
}

Test-Scenario 'a build before KB5062660 ignores applyOnce: the pin value is removed at the end (pins stay, the user can change them), then nothing more' {
    $script:SimOs = @{ build = 26100; ubr = 4652 }
    Invoke-Finish | Out-Null
    $x = Get-ExperienceReport
    Assert-Equal $x.items.startPins.status 'Done' 'removed'
    Assert-Equal $script:SimPinsPolicy $null 'pin policy value removed'
    Assert-True ($x.items.startPins.message -match 'accounts created later start with the Windows default pins') 'consequence said'
    Assert-Equal $x.items.allAppsView.status 'NotApplicable' '26100.4652 has the earlier Start menu'
    $again = Invoke-WddWindowsExperience $script:Manifest $script:Paths (Read-WddJson $script:Paths.State)
    Assert-Equal $again.items.startPins.status 'AlreadyDone' 'second run'
}

Test-Scenario 'Print to PDF: DisabledWithPayloadRemoved counts as off; an image without the feature is not applicable' {
    $script:SimPdfState = 'DisabledWithPayloadRemoved'
    Invoke-Finish | Out-Null
    Assert-Equal (Get-ExperienceReport).items.printToPdf.status 'AlreadyDone' 'payload removed'
    Assert-True (-not (@($script:SimExperienceCalls) -contains 'Pdf Disable')) 'not disabled again'
    $script:SimPdfState = 'NotPresent'
    $x = Invoke-WddWindowsExperience $script:Manifest $script:Paths (Read-WddJson $script:Paths.State)
    Assert-Equal $x.items.printToPdf.status 'NotApplicable' 'no feature'
}

Test-Scenario 'idempotent: a second run finds everything done and changes nothing' {
    Invoke-Finish | Out-Null
    $script:SimExperienceCalls.Clear()
    $x = Invoke-WddWindowsExperience $script:Manifest $script:Paths (Read-WddJson $script:Paths.State)
    Assert-Equal "$($x.items.startPins.status) $($x.items.allAppsView.status) $($x.items.printToPdf.status) $($x.items.oneNotePrinter.status)" 'NotApplicable AlreadyDone AlreadyDone AlreadyDone' 'second run'
    # Every call is "<area> <operation> ..."; schema 15 adds reads of features, capabilities and the user's values.
    $changes = @(@($script:SimExperienceCalls) | Where-Object { $_ -like 'Label *' -or (@($_ -split ' ')[1] -cin 'Set', 'Remove', 'Disable', 'enable', 'disable') })
    Assert-True (-not $changes.Count) "no change: $($changes -join ', ')"
}

Test-Scenario 'failures are reported, never hidden: the view does not read back, a queue is in use, the feature stays enabled' {
    $script:SimStartViewSticky = $true
    $script:SimPrinterRemoveFail = @('OneNote (Desktop)')
    $script:SimPdfAfterDisable = 'Enabled'
    Assert-Equal (Invoke-Finish) 'Completed:Succeeded' 'the deployment result is unchanged'
    $x = Get-ExperienceReport
    Assert-Equal "$($x.status) $($x.items.allAppsView.status) $($x.items.printToPdf.status) $($x.items.oneNotePrinter.status)" 'FollowUp Failed Failed Failed' 'each failure reported'
    $r = Read-WddJson $script:Paths.ReportJson
    Assert-True (@($r.remainingTasks) -match 'Windows settings \(allAppsView\)') 'remaining task: view'
    Assert-True (@($r.remainingTasks) -match 'Windows settings \(oneNotePrinter\): OneNote print queue\(s\) still present: OneNote \(Desktop\)') 'remaining task: queue'
    Assert-True (@($r.remainingTasks) -match 'optionalfeatures\.exe') 'remaining task: how to finish'
}

Test-Scenario 'the deployment user is not signed in: the view is skipped and said; DisablePending counts as done' {
    $script:SimStartViewFail = 'NotSignedIn'
    $script:SimPdfAfterDisable = 'DisablePending'
    Invoke-Finish | Out-Null
    $x = Get-ExperienceReport
    Assert-Equal $x.items.allAppsView.status 'Skipped' 'skipped'
    Assert-True ($x.items.allAppsView.message -match 'not signed in') 'explained'
    Assert-Equal $x.items.printToPdf.status 'Done' 'pending restart is done'
    Assert-True ($x.items.printToPdf.message -match 'next restart') 'restart said'
}

Test-Scenario 'the order: after the applications and Office (finalization), before the report' {
    Initialize-Embedded | Out-Null
    Complete-Stages
    $script:Order = New-Object System.Collections.Generic.List[string]
    $real = ${function:Invoke-WddWindowsExperience}
    function Invoke-WddWindowsExperience { param($Manifest, $Paths, $State) $script:Order.Add("experience report=$(Test-Path -LiteralPath $Paths.ReportJson)"); & $real $Manifest $Paths $State }
    Invoke-WddMonitor $script:Paths | Out-Null
    Assert-Equal ($script:Order -join '') 'experience report=False' 'before the report'
}

Test-Scenario 'full-catalog test summary: selected, attempted, verified, failed, interaction, not attempted, skipped, times and restarts in one place' {
    Initialize-Embedded | Out-Null
    Set-EngineResult 'windowsUpdate' 'Succeeded'
    $pk = @(
        @{ name = 'A'; packageIdentifier = 'A.A'; source = 'winget'; status = 'Succeeded'; attempts = 1 }
        @{ name = 'B'; packageIdentifier = 'B.B'; source = 'winget'; status = 'AlreadyInstalled'; attempts = 0 }
        @{ name = 'C'; packageIdentifier = 'C.C'; source = 'winget'; status = 'Failed'; attempts = 3 }
        @{ name = 'D'; packageIdentifier = 'D.D'; source = 'msstore'; status = 'RequiresInteraction'; attempts = 1 }
        @{ name = 'E'; packageIdentifier = 'E.E'; source = 'winget'; status = 'NotAttempted'; attempts = 0 }
        @{ name = 'F'; packageIdentifier = 'F.F'; source = 'winget'; status = 'Skipped'; attempts = 0 }
    )
    Set-EngineResult 'applications' 'CompletedWithFailures' @{ packages = $pk; timing = @{ activeMinutes = 95; totalMinutes = 140 } }
    Invoke-WddMonitor $script:Paths | Out-Null
    $s = (Read-WddJson $script:Paths.ReportJson).applications.summary
    Assert-Equal "$($s.selected) $($s.attempted) $($s.installedReported) $($s.alreadyInstalled) $($s.failed) $($s.requiresInteraction) $($s.notAttempted) $($s.skippedByPolicy)" '6 4 2 1 1 1 1 1' 'counts'
    Assert-Equal "$($s.activeMinutes) $($s.stageMinutes)" '95 140' 'active and stage minutes'
    $text = [IO.File]::ReadAllText($script:Paths.ReportText)
    Assert-True ($text -match 'Application summary') 'text section'
    Assert-True ($text -match 'Selected 6, attempted 4') 'text counts'
    Assert-True ($text -match 'Active installation time 95 min; application stage 140 min; whole deployment \(wall clock\)') 'text times'
}

# ------------------------------------------------------------------------------------------------
# Safety
# ------------------------------------------------------------------------------------------------

Test-Scenario 'safety: the tests never read or change the real printers, optional features or Start settings' {
    Assert-True ((Get-Command Get-WdxPrinters).ScriptBlock.ToString() -match 'SimPrinters') 'printers are simulated'
    Assert-True ((Get-Command Disable-WdxPrintToPdf).ScriptBlock.ToString() -match 'SimPdf') 'optional feature is simulated'
    Assert-Equal $env:WDB_NO_SYSTEM_CHANGES '1' 'second line of defence set'
    $refused = & {
        . $script:ExperienceSource
        $o = @()
        try { [void] (Get-WdxPrinters); $o += 'printers read' } catch { if ($_.Exception.Message -notmatch 'refused') { $o += "printers: $($_.Exception.Message)" } }
        try { Remove-WdxPrinter -Name 'OneNote (Desktop)'; $o += 'printer removed' } catch { if ($_.Exception.Message -notmatch 'refused') { $o += "remove: $($_.Exception.Message)" } }
        try { Disable-WdxPrintToPdf; $o += 'feature disabled' } catch { if ($_.Exception.Message -notmatch 'refused') { $o += "feature: $($_.Exception.Message)" } }
        try { [void] (Get-WdxPrintToPdfState); $o += 'feature read' } catch { if ($_.Exception.Message -notmatch 'refused') { $o += "feature read: $($_.Exception.Message)" } }
        try { [void] (Invoke-WdxStartPinsPolicy -Operation Remove); $o += 'pins removed' } catch { if ($_.Exception.Message -notmatch 'refused') { $o += "pins: $($_.Exception.Message)" } }
        try { [void] (Invoke-WdxUserStartValue -Operation Set -Sid 'S-1-5-21-1-2-3-1001' -Value 2); $o += 'start written' } catch { if ($_.Exception.Message -notmatch 'refused') { $o += "start: $($_.Exception.Message)" } }
        try { [void] (Get-WdxOsBuild); $o += 'build read' } catch { if ($_.Exception.Message -notmatch 'refused') { $o += "build: $($_.Exception.Message)" } }
        , $o
    }
    Assert-Equal (@($refused) -join '; ') '' 'every real adapter refused'
}

Write-Output ''
Write-Output "$($script:Passed) passed, $($script:Failures) failed"
if ($script:Failures -gt 0) { exit 1 }
exit 0
