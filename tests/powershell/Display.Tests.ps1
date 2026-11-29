#Requires -Version 5.1
<#
    Scenario tests for schema 13 display scaling after the graphics drivers (DisplayScaling.ps1) and
    for the application engine 1.7.0 progress evidence the monitor reads (breakdown, heartbeat).

    Runs the REAL generated package (see deployment-fixture.ts) against the simulated computer of
    ProvisioningSim.ps1. Displays, graphics adapters and the deployment user's registry are simulated:
    this suite never reads or changes the display settings of the computer it runs on (last scenario).

    Run: powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests\powershell\Display.Tests.ps1 -Fixture <dir>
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
$script:MutexName = "Global\WDD-Display-Test-$([guid]::NewGuid().ToString('N'))"
$usb = Join-Path $Fixture 'usb'
$pkgRoot = Join-Path $usb 'WindowsDeployment'
$manifestPath = Join-Path $pkgRoot 'deployment-manifest.json'
$script:DisplaySource = Join-Path $pkgScripts 'common\DisplayScaling.ps1'

. (Join-Path $PSScriptRoot 'ProvisioningSim.ps1')
. (Join-Path $PSScriptRoot 'HealthSim.ps1')

Write-Output "Display scaling and application progress scenarios (fixture $Fixture)"

function Complete-Stages {
    Set-EngineResult 'windowsUpdate' 'Succeeded'
    Set-EngineResult 'applications' 'Succeeded'
}
function Get-DisplayReport { Read-WddJson (Join-Path $script:Paths.Root 'reports\display-scaling.json') }
function Set-OneDisplay { param([int] $W, [int] $H, [int] $Wcm, [int] $Hcm, [string] $Name = 'Panel') $script:SimDisplays = @(@{ id = "DISPLAY\$Name\1"; name = $Name; width = $W; height = $H; widthCm = $Wcm; heightCm = $Hcm }) }
function Get-Rules { Get-WdscRuleSet $script:Manifest }

# ------------------------------------------------------------------------------------------------
# Contract and rules
# ------------------------------------------------------------------------------------------------

Test-Scenario 'manifest contract: display block with the rules, DisplayScaling.ps1 shipped and embedded' {
    $d = $script:Manifest.display
    Assert-True ($d -is [hashtable]) 'display block present (owner defaults: on)'
    Assert-Equal $d.rule 'recommended' 'rule'
    Assert-Equal (@($d.resolutionRules | ForEach-Object { "$($_.maxShortSide):$($_.percent)" }) -join ' ') '800:100 1200:125 1600:125 2160:150 :200' 'resolution rules'
    Assert-Equal "$($d.densityRules.lowDensityBelowPpi) $($d.densityRules.small1080pFromPpi) $($d.densityRules.small1440pFromPpi) $($d.densityRules.small4kFromPpi)" '105 160 180 200' 'density rules'
    $f = @($script:Manifest.files | Where-Object { $_.path -eq 'scripts/common/DisplayScaling.ps1' })
    Assert-Equal $f.Count 1 'listed in the manifest'
    Assert-True $f[0].embedded 'embedded in the answer file'
}

Test-Scenario 'rules: the requested initial values by resolution (no physical size reported)' {
    $r = Get-Rules
    foreach ($c in @(@(1280, 720, 100), @(1366, 768, 100), @(1920, 1080, 125), @(1920, 1200, 125), @(2560, 1440, 125), @(3840, 2160, 150), @(5120, 2880, 200), @(1080, 1920, 125))) {
        $s = Get-WdscScale @{ width = $c[0]; height = $c[1]; widthCm = 0; heightCm = 0 } $r
        Assert-Equal "$($s.percent) $($s.basis)" "$($c[2]) resolution" "$($c[0]) x $($c[1])"
    }
}

Test-Scenario 'rules: adjusted for the display size (the same table as the website unit test)' {
    $r = Get-Rules
    # width, height, widthCm, heightCm, expected percent, what
    $cases = @(
        @(1920, 1080, 53, 30, 100, '24" desktop 1080p (92 ppi)'),
        @(1920, 1080, 48, 27, 100, '21.5" desktop 1080p (102 ppi)'),
        @(2560, 1440, 60, 34, 125, '27" 1440p (108 ppi)'),
        @(1920, 1080, 34, 19, 125, '15.6" laptop 1080p (141 ppi)'),
        @(1920, 1080, 29, 17, 150, '13.3" laptop 1080p (165 ppi)'),
        @(2560, 1600, 30, 19, 150, '14" 2560 x 1600 (213 ppi)'),
        @(3840, 2160, 71, 40, 150, '32" 4K (138 ppi)'),
        @(3840, 2160, 60, 34, 150, '27" 4K (163 ppi)'),
        @(3840, 2160, 34, 19, 200, '15.6" 4K laptop (283 ppi)'),
        @(1280, 720, 15, 9, 100, '7" 720p tablet: 100% (rule)')
    )
    foreach ($c in $cases) {
        $s = Get-WdscScale @{ width = $c[0]; height = $c[1]; widthCm = $c[2]; heightCm = $c[3] } $r
        Assert-Equal $s.percent $c[4] "$($c[5]): $($s.reason)"
        Assert-Equal $s.basis 'resolutionAndSize' "$($c[5]) basis"
    }
    $u = Get-WdscScale @{ width = 0; height = 0; widthCm = 0; heightCm = 0 } $r
    Assert-True ($null -eq $u.percent -and $u.basis -eq 'unknown') 'no EDID: unknown'
    $fixed = $r.Clone(); $fixed.rule = 'fixed'; $fixed.fixed = 175
    Assert-Equal (Get-WdscScale @{ width = 1920; height = 1080; widthCm = 53; heightCm = 30 } $fixed).percent 175 'fixed rule'
}

# ------------------------------------------------------------------------------------------------
# At the end of the deployment
# ------------------------------------------------------------------------------------------------

Test-Scenario 'single laptop display: 150% set for the deployment user (LogPixels 144, Win8DpiScaling 1), verified, reported' {
    Set-OneDisplay 1920 1080 29 17 'Laptop'
    Initialize-Embedded | Out-Null
    Complete-Stages
    Assert-Equal (Invoke-WddMonitor $script:Paths) 'Completed:Succeeded' 'finished (display scaling never changes the outcome)'
    $d = Get-DisplayReport
    Assert-Equal "$($d.status) $($d.percent) $($d.logPixels)" 'Applied 150 144' 'display report'
    Assert-Equal "$($script:SimUserDesktop['LogPixels']) $($script:SimUserDesktop['Win8DpiScaling'])" '144 1' 'user registry values'
    Assert-Equal (@($script:SimUserRegistryCalls) -join ', ') "Get $($script:SimUserSid) 0, Set $($script:SimUserSid) 144, Get $($script:SimUserSid) 0" 'read, write, read back'
    $r = Read-WddJson $script:Paths.ReportJson
    Assert-Equal "$($r.display.status) $($r.display.percent)" 'Applied 150' 'deployment report display section'
    Assert-True (-not (@($r.remainingTasks) -match 'Display scaling')) 'no remaining task'
    $text = [IO.File]::ReadAllText($script:Paths.ReportText)
    Assert-True ($text -match 'Display scaling \(after the graphics drivers\)') 'text report section'
    Assert-True ($text -match '1920 x 1080, 13\.2 in -> 150%') "text report display line"
    Assert-True ($text -match 'Turn off custom scaling and sign out') 'how to go back'
}

Test-Scenario 'the order: scaling runs after the power plan is restored and before the report and the health check' {
    Set-OneDisplay 3840 2160 34 19 'UHD'
    Initialize-Embedded | Out-Null
    Complete-Stages
    $script:Order = New-Object System.Collections.Generic.List[string]
    $real = ${function:Invoke-WddDisplayScaling}
    function Invoke-WddDisplayScaling { param($Manifest, $Paths, $State) $script:Order.Add("display after power=$((Read-WddJson $Paths.Power).status) report=$(Test-Path -LiteralPath $Paths.ReportJson)"); & $real $Manifest $Paths $State }
    Invoke-WddMonitor $script:Paths | Out-Null
    Assert-Equal ($script:Order -join '') 'display after power=Restored report=False' 'after the power restoration, before the report'
    Assert-Equal (Get-DisplayReport).percent 200 'small 4K: 200%'
}

Test-Scenario '100% expected (24" desktop): Windows keeps its own choice, no custom scaling is switched on' {
    Initialize-Embedded | Out-Null
    Complete-Stages
    Invoke-WddMonitor $script:Paths | Out-Null
    $d = Get-DisplayReport
    Assert-Equal "$($d.status) $($d.percent)" 'KeptWindowsRecommendation 100' 'kept'
    Assert-Equal $script:SimUserRegistryCalls.Count 0 'registry not touched'
}

Test-Scenario 'mixed displays (laptop 150% + external 24" 100%): each keeps Windows'' per-display recommendation' {
    $script:SimDisplays = @(@{ id = 'A'; name = 'Built-in'; width = 1920; height = 1080; widthCm = 29; heightCm = 17 }, @{ id = 'B'; name = 'External'; width = 1920; height = 1080; widthCm = 53; heightCm = 30 })
    Initialize-Embedded | Out-Null
    Complete-Stages
    Invoke-WddMonitor $script:Paths | Out-Null
    $d = Get-DisplayReport
    Assert-Equal $d.status 'KeptWindowsRecommendation' 'not forced'
    Assert-Equal (@($d.displays | ForEach-Object { $_.percent }) -join ',') '150,100' 'both measured'
    Assert-Equal $script:SimUserRegistryCalls.Count 0 'registry not touched'
}

Test-Scenario 'two identical 1440p 24" displays: one value for both is applied' {
    $script:SimDisplays = @(@{ id = 'A'; name = 'Left'; width = 2560; height = 1440; widthCm = 53; heightCm = 30 }, @{ id = 'B'; name = 'Right'; width = 2560; height = 1440; widthCm = 53; heightCm = 30 })
    Initialize-Embedded | Out-Null
    Complete-Stages
    Invoke-WddMonitor $script:Paths | Out-Null
    Assert-Equal "$((Get-DisplayReport).status) $((Get-DisplayReport).percent)" 'Applied 125' 'applied'
}

Test-Scenario 'basic display driver only: nothing set, manual follow-up in the report' {
    $script:SimVideo = @(@{ name = 'Microsoft Basic Display Adapter'; pnpId = 'ROOT\BASICDISPLAY\0000'; basic = $true })
    Set-OneDisplay 3840 2160 34 19
    Initialize-Embedded | Out-Null
    Complete-Stages
    Invoke-WddMonitor $script:Paths | Out-Null
    $d = Get-DisplayReport
    Assert-Equal $d.status 'ManualFollowUp' 'follow-up'
    Assert-True ($d.message -match 'graphics driver is not installed') $d.message
    Assert-Equal $script:SimUserRegistryCalls.Count 0 'registry not touched'
    Assert-True (@((Read-WddJson $script:Paths.ReportJson).remainingTasks) -match '^Display scaling: ') 'remaining task'
}

Test-Scenario 'no EDID (virtual display) and WMI failure: manual follow-up, never a failed deployment' {
    Set-OneDisplay 0 0 0 0 'Virtual'
    Initialize-Embedded | Out-Null
    Complete-Stages
    Assert-Equal (Invoke-WddMonitor $script:Paths) 'Completed:Succeeded' 'finished'
    Assert-Equal (Get-DisplayReport).status 'ManualFollowUp' 'unknown resolution'
    Reset-Sim
    $script:SimDisplayThrows = $true
    Initialize-Embedded | Out-Null
    Complete-Stages
    Assert-Equal (Invoke-WddMonitor $script:Paths) 'Completed:Succeeded' 'finished'
    $d = Get-DisplayReport
    Assert-True ($d.status -eq 'ManualFollowUp' -and $d.message -match 'could not be read') $d.message
}

Test-Scenario 'registry write refused: Failed with the manual step; already set: AlreadySet without a write' {
    Set-OneDisplay 1920 1080 29 17
    $script:SimUserRegistryFail = $true
    Initialize-Embedded | Out-Null
    Complete-Stages
    Invoke-WddMonitor $script:Paths | Out-Null
    $d = Get-DisplayReport
    Assert-True ($d.status -eq 'Failed' -and $d.followUp -match 'Scale to 150%') "$($d.status): $($d.followUp)"
    Reset-Sim
    Set-OneDisplay 1920 1080 29 17
    $script:SimUserDesktop = @{ LogPixels = 144; Win8DpiScaling = 1 }
    Initialize-Embedded | Out-Null
    Complete-Stages
    Invoke-WddMonitor $script:Paths | Out-Null
    Assert-Equal (Get-DisplayReport).status 'AlreadySet' 'already set'
    Assert-True (-not (@($script:SimUserRegistryCalls) -match '^Set ')) 'no write'
}

Test-Scenario 'review fix: the user is not signed in: Skipped (no hive is loaded); exception text never reaches the remaining tasks' {
    Set-OneDisplay 1920 1080 29 17
    $script:SimUserRegistryFail = 'NotSignedIn'
    Initialize-Embedded | Out-Null
    Complete-Stages
    Invoke-WddMonitor $script:Paths | Out-Null
    $d = Get-DisplayReport
    Assert-True ($d.status -eq 'Skipped' -and $d.message -match 'not signed in') "$($d.status): $($d.message)"
    Reset-Sim
    Set-OneDisplay 1920 1080 29 17
    $script:SimUserRegistryFail = $true
    Initialize-Embedded | Out-Null
    Complete-Stages
    Invoke-WddMonitor $script:Paths | Out-Null
    $d = Get-DisplayReport
    Assert-True ($d.detail -match 'NTUSER') 'the exception is kept in the local detail'
    $tasks = @((Read-WddJson $script:Paths.ReportJson).remainingTasks) -join ' '
    Assert-True ($tasks -match 'Display scaling: Scaling 150% could not be set\.' -and $tasks -notmatch 'NTUSER|Users\\') "remaining tasks: $tasks"
    Assert-True ($d.message -notmatch 'Alex') 'no account name in the message'
}

Test-Scenario 'no deployment user known (started as SYSTEM): Skipped, the value is reported for a person' {
    Set-OneDisplay 1920 1080 29 17
    $script:SimUserSid = ''
    Initialize-Embedded | Out-Null
    Complete-Stages
    Invoke-WddMonitor $script:Paths | Out-Null
    $d = Get-DisplayReport
    Assert-True ($d.status -eq 'Skipped' -and $d.followUp -match '150%') "$($d.status): $($d.followUp)"
}

Test-Scenario 'the user SID comes from the deployment state; SYSTEM or no user gives none' {
    $sid = & { . $script:DisplaySource; @((Get-WdscUserSid @{ initializedBy = 'NT AUTHORITY\SYSTEM' }), (Get-WdscUserSid @{}), (Get-WdscUserSid @{ initializedBy = 'NoSuchMachine\no-such-user-wdb' })) }
    Assert-Equal (@($sid) -join '|') '||' 'none for SYSTEM, missing and unknown accounts'
}

Test-Scenario 'deadline reached: scaling still runs at the end; a second finalization run is idempotent' {
    Set-OneDisplay 1920 1080 29 17
    Initialize-Embedded | Out-Null
    $st = Read-WddJson $script:Paths.State
    [void] (Complete-WddDeployment $script:Manifest $script:Paths $st (Get-WddSnapshot $script:Manifest $script:Paths $st) -DeadlineReached)
    Assert-Equal (Get-DisplayReport).status 'Applied' 'applied at the deadline end'
    [void] (Invoke-WddDisplayScaling $script:Manifest $script:Paths $st)
    Assert-Equal (Get-DisplayReport).status 'AlreadySet' 'second run: already set'
}

# ------------------------------------------------------------------------------------------------
# Application engine 1.7.0 progress evidence (monitor, progress window)
# ------------------------------------------------------------------------------------------------

function Set-AppStatus {
    param([hashtable] $Extra)
    $file = Join-Path $script:Paths.Root 'Applications\status.json'
    $o = @{ phase = 'Installing'; detail = 'Visual Studio Code'; current = 'Visual Studio Code'; updatedUtc = $script:SimNow.AddMinutes(-150).ToString('o'); done = 2; total = 10; installed = 2; failed = 0; selected = 10; needsPerson = 0
            breakdown = @{ total = 10; installed = 2; installing = 1; pending = 4; waitingDependency = 0; pendingRestart = 1; unverified = 1; skipped = 1; failed = 0; needsPerson = 0 } }
    foreach ($k in $Extra.Keys) { $o[$k] = $Extra[$k] }
    Write-WddJson $file $o
}

Test-Scenario 'a slow installer with a fresh heartbeat is active, not stalled; without a heartbeat it is stale' {
    Initialize-Embedded | Out-Null
    Set-EngineResult 'windowsUpdate' 'Succeeded'
    $script:SimTasks['\WindowsDeploymentBuilder\Applications'] = @{ state = 'Running' }
    $st = Read-WddJson $script:Paths.State
    if (-not $st.stages.ContainsKey('applications')) { $st.stages['applications'] = @{ launchResult = 'Launched'; launchedUtc = $script:SimNow.AddMinutes(-200).ToString('o'); attempts = 1; user = 'PC\Alex' } }
    Set-AppStatus @{ heartbeatUtc = $script:SimNow.AddMinutes(-1).ToString('o'); currentStartedUtc = $script:SimNow.AddMinutes(-150).ToString('o'); currentTimeoutUtc = $script:SimNow.AddMinutes(30).ToString('o') }
    $snap = Get-WddSnapshot $script:Manifest $script:Paths $st
    $a = @($snap.stages | Where-Object { $_.id -eq 'applications' })[0]
    Assert-True (-not $a.stale -and $a.condition -eq 'active') "heartbeat: $($a.condition) $($a.activity)"
    Assert-True ($a.activity -match '^Installing Visual Studio Code \(started 2 hours ago; the engine stops it at \d\d:\d\d') $a.activity
    Set-AppStatus @{}
    $snap = Get-WddSnapshot $script:Manifest $script:Paths $st
    $a = @($snap.stages | Where-Object { $_.id -eq 'applications' })[0]
    Assert-True ($a.stale -and $a.condition -eq 'blocked') "no heartbeat for 150 minutes: $($a.condition)"
}

Test-Scenario 'monitor model: the application groups add up and carry the running installer''s start; no names beyond the current one' {
    Initialize-Embedded | Out-Null
    Set-EngineResult 'windowsUpdate' 'Succeeded'
    $script:SimTasks['\WindowsDeploymentBuilder\Applications'] = @{ state = 'Running' }
    $st = Read-WddJson $script:Paths.State
    if (-not $st.stages.ContainsKey('applications')) { $st.stages['applications'] = @{ launchResult = 'Launched'; launchedUtc = $script:SimNow.AddMinutes(-20).ToString('o'); attempts = 1; user = 'PC\Alex' } }
    Save-WddState $script:Paths $st
    Set-AppStatus @{ updatedUtc = $script:SimNow.AddMinutes(-3).ToString('o'); heartbeatUtc = $script:SimNow.AddMinutes(-1).ToString('o'); currentStartedUtc = $script:SimNow.AddMinutes(-3).ToString('o') }
    $snap = Get-WddSnapshot $script:Manifest $script:Paths $st
    Write-WddJson $script:Paths.Status $snap
    $m = Get-WddMonitorStatus $script:Manifest $script:Paths @{ refreshSeconds = 7 }
    $b = $m.applications.breakdown
    Assert-True ($b -is [System.Collections.IDictionary]) 'breakdown present'
    $sum = 0; foreach ($k in 'installed', 'installing', 'pending', 'waitingDependency', 'pendingRestart', 'unverified', 'skipped', 'failed', 'needsPerson') { $sum += [int] $b[$k] }
    Assert-Equal $sum $b.total 'the groups add up to the total'
    Assert-Equal "$($b.installed) $($b.installing) $($b.pendingRestart) $($b.unverified)" '2 1 1 1' 'groups'
    Assert-Equal $m.applications.currentStartedUtc $script:SimNow.AddMinutes(-3).ToString('o') 'start of the running installer'
    Assert-True $m.applications.heartbeatUtc 'heartbeat'
    Assert-Equal $m.deviceType 'desktop' 'device type (owner defaults: desktop)'
    $text = (Format-WddStatus $script:Manifest $script:Paths (Read-WddJson $script:Paths.State)).Text
    Assert-True ($text -match '2 verified, 1 installing, 4 pending, 1 after a restart, 1 not verified yet, 1 skipped') "progress window: $text"
}

Test-Scenario 'final monitor model: the groups come from the result counts' {
    Initialize-Embedded | Out-Null
    Set-EngineResult 'windowsUpdate' 'Succeeded'
    Set-EngineResult 'applications' 'CompletedWithFailures'
    $rf = Join-Path $script:Paths.Root 'Applications\result.json'
    $res = Read-WddJson $rf
    $res.counts = @{ total = 12; succeeded = 8; alreadyInstalled = 1; skipped = 0; skippedByUser = 1; requiresInteraction = 1; requiresRestart = 0; failed = 1; unavailable = 0; pending = 0; verificationPending = 0; verificationFailed = 0 }
    Write-WddJson $rf $res
    $st = Read-WddJson $script:Paths.State
    Write-WddJson $script:Paths.Status (Get-WddSnapshot $script:Manifest $script:Paths $st)
    $b = (Get-WddMonitorStatus $script:Manifest $script:Paths @{ refreshSeconds = 7 }).applications.breakdown
    Assert-Equal "$($b.total) $($b.installed) $($b.skipped) $($b.failed) $($b.needsPerson) $($b.installing)" '12 9 1 1 1 0' 'from result counts'
}

# ------------------------------------------------------------------------------------------------
# Safety
# ------------------------------------------------------------------------------------------------

Test-Scenario 'safety: the tests never read or change the real displays or user registry' {
    Assert-True ((Get-Command Get-WdscDisplays).ScriptBlock.ToString() -match 'SimDisplays') 'displays are simulated'
    Assert-True ((Get-Command Invoke-WdscUserRegistry).ScriptBlock.ToString() -match 'SimUserDesktop') 'user registry is simulated'
    Assert-Equal $env:WDB_NO_SYSTEM_CHANGES '1' 'second line of defence set'
    $refused = & {
        . $script:DisplaySource
        $o = @()
        try { [void] (Get-WdscDisplays); $o += 'displays read' } catch { if ($_.Exception.Message -notmatch 'refused') { $o += "displays: $($_.Exception.Message)" } }
        try { [void] (Get-WdscVideoControllers); $o += 'adapters read' } catch { if ($_.Exception.Message -notmatch 'refused') { $o += "adapters: $($_.Exception.Message)" } }
        try { [void] (Invoke-WdscUserRegistry -Operation Set -Sid 'S-1-5-21-1-2-3-1001' -LogPixels 144); $o += 'registry written' } catch { if ($_.Exception.Message -notmatch 'refused') { $o += "registry: $($_.Exception.Message)" } }
        , $o
    }
    Assert-Equal (@($refused) -join '; ') '' 'every real adapter refused'
}

Write-Output ''
Write-Output "$($script:Passed) passed, $($script:Failures) failed"
if ($script:Failures -gt 0) { exit 1 }
exit 0
