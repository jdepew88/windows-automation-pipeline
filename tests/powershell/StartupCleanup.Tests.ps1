#Requires -Version 5.1
<#
    Startup Application Cleanup scenarios (Invoke-StartupCleanup.ps1 + startup-rules.json).

    Every scenario runs on -Simulation: a JSON "computer" (StartupFixture.ps1) replaces the registry, the
    Startup folders, the packaged startup tasks, the scheduled tasks and the identity. Backups and reports
    go to a temporary folder. WDB_NO_SYSTEM_CHANGES=1 is set: every real adapter throws, so the real
    registry and the real Startup folders are never read or written (asserted below).

    Run: powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests\powershell\StartupCleanup.Tests.ps1
#>
param()

$ErrorActionPreference = 'Stop'
$env:WDB_NO_SYSTEM_CHANGES = '1'
$script:EnginePath = (Resolve-Path (Join-Path $PSScriptRoot '..\..\src\engine\startup\scripts\Invoke-StartupCleanup.ps1')).Path
$script:RulesFile = (Resolve-Path (Join-Path $PSScriptRoot '..\..\src\engine\startup\rules\startup-rules.json')).Path
. $script:EnginePath
. (Join-Path $PSScriptRoot 'StartupFixture.ps1')
Set-StrictMode -Off

$script:Failures = 0
$script:Passed = 0
$script:Work = Join-Path ([IO.Path]::GetTempPath()) ('wdb-suc-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
[void] [IO.Directory]::CreateDirectory($script:Work)
$script:Timings = [ordered]@{}
$script:K = Get-SfKeys
$script:UApproved = "HKU\$script:SfSid\$script:SfApprovedSub"
$script:MApproved = "HKLM\$script:SfApprovedSub"
$script:WdbData = Join-Path $env:ProgramData 'WindowsDeploymentBuilder\Startup'
$script:WdbDataBefore = [IO.Directory]::Exists($script:WdbData)

function Assert-Equal($Actual, $Expected, [string] $Message) { if ("$Actual" -ne "$Expected") { throw "ASSERT: $Message. Expected <$Expected>, got <$Actual>." } }
function Assert-True($Value, [string] $Message) { if (-not $Value) { throw "ASSERT: $Message" } }

function Test-Scenario {
    param([string] $Name, [scriptblock] $Body)
    try {
        & $Body
        $script:Passed++
        Write-Output "  ok    $Name"
    } catch {
        $script:Failures++
        Write-Output "  FAIL  $Name"
        Write-Output "        $($_.Exception.Message)"
        Write-Output "        $($_.InvocationInfo.PositionMessage -replace "`n", "`n        ")"
    }
}

<# A case folder with sim.json (the default computer, optionally modified), cfg.json, Reports, Backups. #>
function New-Case {
    param([scriptblock] $Modify = $null, [string[]] $Exceptions = @(), $Config = $null)
    $dir = Join-Path $script:Work ([guid]::NewGuid().ToString('N').Substring(0, 8))
    $c = New-StartupComputer
    if ($Modify) { & $Modify $c }
    $cfg = $(if ($Config) { $Config } else { New-StartupConfig -Exceptions $Exceptions })
    return @{ dir = $dir; sim = (Save-StartupJson $c "$dir\sim.json"); cfg = (Save-StartupJson $cfg "$dir\cfg.json"); rep = "$dir\Reports"; bk = "$dir\Backups" }
}

function Invoke-Sc {
    param($Case, [hashtable] $Extra = @{})
    $p = @{ Simulation = $Case.sim; TargetUser = $script:SfSid; ConfigPath = $Case.cfg; ReportPath = $Case.rep; BackupRoot = $Case.bk; RulesPath = $script:RulesFile }
    foreach ($k in $Extra.Keys) { if ($null -eq $Extra[$k]) { [void] $p.Remove($k) } else { $p[$k] = $Extra[$k] } }
    return Invoke-WscStartupCleanup @p
}

function Read-Sim { param($Case) return (Read-WscJsonFile $Case.sim) }

function Write-Sim { param($Case, $Sim) [void] (Save-StartupJson $Sim $Case.sim) }

function Get-SimData {
    param($Sim, [string] $Key, [string] $Name)
    $k = $Sim['registry'][$Key]
    if (-not $k -or -not $k.Contains($Name)) { return $null }
    return $k[$Name]['data']
}

function Find-Entry {
    param($Rep, [string] $Source, [string] $Scope, [string] $Name)
    $a = @($Rep.entries | Where-Object { $_.source -eq $Source -and $_.scope -eq $Scope -and $_.name -eq $Name })
    if ($a.Count -ne 1) { throw "ASSERT: entry [$Scope $Source] $Name found $($a.Count) times." }
    return $a[0]
}

function Assert-DisabledValue {
    param([string] $Hex, [string] $What)
    Assert-True ($Hex -and $Hex.Length -eq 24) "$What : 12-byte StartupApproved value ($Hex)"
    Assert-Equal $Hex.Substring(0, 8) '03000000' "$What : 03 00 00 00 prefix"
    $b = ConvertFrom-WscHex $Hex
    $t = [DateTime]::FromFileTimeUtc([BitConverter]::ToInt64($b, 4))
    Assert-True ([Math]::Abs(((Get-Date).ToUniversalTime() - $t).TotalMinutes) -lt 10) "$What : FILETIME is now (UTC), got $t"
}

function Get-Log { param($Sim, [string] $Op) return @(@($Sim['log']) | Where-Object { $_ -and $_['op'] -eq $Op }) }

function Get-BackupDirs { param($Case) if (-not [IO.Directory]::Exists($Case.bk)) { return @() }; return @([IO.Directory]::GetDirectories($Case.bk)) }

# Expected classification of the default computer.
$script:ExpectDisabled = @(
    @('Run', 'machine', 'Discord'), @('Run', 'machine', 'AvastUI.exe'), @('Run', 'machine', 'SUPERAntiSpyware'), @('Run', 'machine', 'Corsair iCUE5 Software'),
    @('Run', 'machine', 'Adobe Creative Cloud'), @('Run', 'machine', 'CCXProcess'), @('Run', 'machine', 'Autodesk Access'), @('Run', 'machine', 'ContosoAgent'),
    @('Run32', 'machine', 'AdobeGCInvoker-1.0'), @('Run32', 'machine', 'TeamsMachineInstaller'), @('Run32', 'machine', 'iTunesHelper'), @('Run32', 'machine', 'Dropbox'),
    @('Run', 'user', 'Discord'), @('Run', 'user', 'Steam'), @('Run', 'user', 'EpicGamesLauncher'), @('Run', 'user', 'GogGalaxy'), @('Run', 'user', 'EADM'), @('Run', 'user', 'Ubisoft Connect'),
    @('Run', 'user', 'Box'), @('Run', 'user', 'GoogleDriveFS'), @('Run', 'user', 'OneDrive'), @('Run', 'user', 'KeePassXC'), @('Run', 'user', '1Password'), @('Run', 'user', 'CiscoSpark'),
    @('Run', 'user', 'Zoom'), @('Run', 'user', 'com.squirrel.Teams.Teams'), @('Run', 'user', 'UniGetUI'), @('Run', 'user', 'Docker Desktop'), @('Run', 'user', 'Spotify'),
    @('Run', 'user', 'com.squirrel.slack.slack'), @('Run', 'user', 'LGHUB'), @('Run', 'user', 'MicrosoftEdgeAutoLaunch_0F1E2D3C'), @('Run', 'user', 'KDE Connect'), @('Run', 'user', 'ContosoChat'),
    @('StartupFolder', 'user', 'Greenshot.lnk'), @('StartupFolder', 'user', 'Ollama.lnk'), @('StartupFolder', 'user', 'ShareX.lnk'), @('StartupFolder', 'machine', 'Contoso Tray.lnk'),
    @('PackagedTask', 'user', 'SpotifyAB.SpotifyMusic_zpdnekdrzrea0\Spotify'), @('PackagedTask', 'user', 'MSTeams_8wekyb3d8bbwe\TeamsTfwStartupTask'), @('PackagedTask', 'user', 'B9ECED6F.ArmouryCrate_qmba6cd70vzyy\ArmouryCrateStartupTask')
)
$script:ExpectPreserved = @(
    @('Run', 'machine', 'SecurityHealth', 'rule:windows-security'), @('Run', 'machine', 'RtkAudUService', 'rule:realtek-audio'), @('Run', 'machine', 'SynTPEnh', 'rule:synaptics-touchpad'),
    @('Run', 'machine', 'Bitdefender Agent', 'rule:bitdefender-free'), @('Run', 'machine', 'VMware User Process', 'rule:vm-guest-tools'), @('Run', 'machine', 'WDB Recovery Notice', 'wdb'),
    @('Run32', 'machine', 'AdobeAAMUpdater-1.0', 'rule:adobe-aam-updater'), @('Run', 'user', 'WindowsDeploymentBuilder Report', 'wdb'), @('StartupFolder', 'machine', 'NVDA.lnk', 'rule:accessibility-screen-readers'),
    @('ScheduledTask', 'machine', '\GoogleUpdateTaskMachineUA{A1B2C3D4-0000-1111-2222-333344445555}', 'updater-task'), @('ScheduledTask', 'machine', '\MicrosoftEdgeUpdateTaskMachineUA', 'updater-task'),
    @('ScheduledTask', 'machine', "\OneDrive Standalone Update Task-$script:SfSid", 'updater-task'), @('ScheduledTask', 'machine', '\Adobe Acrobat Update Task', 'updater-task'),
    @('ScheduledTask', 'machine', '\Mozilla\Firefox Background Update 308046B0AF4A39CB', 'updater-task'), @('ScheduledTask', 'machine', '\WindowsDeploymentBuilder\Resume', 'wdb')
)
$script:ExpectReportOnly = @(
    @('RunOnce', 'machine', 'ContosoFinishSetup'), @('PolicyRun', 'machine', 'CorpPolicyAgent'), @('RunOnce', 'user', 'Delete Cached Installer'),
    @('PackagedTask', 'user', 'Contoso.PolicyApp_1a2b3c4d5e6f7\PolicyTask'), @('ScheduledTask', 'machine', '\Contoso\ContosoTrayLauncher')
)

Write-Output 'Startup Application Cleanup scenarios (simulated computer, temporary backup and report folders)'

# Shared: one preview and one apply of the default computer.
$script:Main = New-Case
$script:MainBefore = Get-StartupState (Read-Sim $script:Main)
$sw = [Diagnostics.Stopwatch]::StartNew()
$script:PreviewRun = Invoke-Sc $script:Main
$script:Timings.previewMs = $sw.ElapsedMilliseconds
$script:P = $script:PreviewRun.report
if (-not $script:P -or -not $script:P.Contains('entries')) { Write-Output "Preview failed: $($script:PreviewRun.message) $($script:PreviewRun.detail)"; exit 1 }
$script:AfterPreview = Get-StartupState (Read-Sim $script:Main)
$script:PreviewLog = (Read-Sim $script:Main)['log']
$script:BackupAfterPreview = [IO.Directory]::Exists($script:Main.bk)
$script:PreviewFiles = @('startup-cleanup.json', 'startup-cleanup.txt', 'startup-before.txt', 'startup-after.txt' | Where-Object { [IO.File]::Exists((Join-Path $script:Main.rep $_)) })
$script:PreviewAfterText = [IO.File]::ReadAllText((Join-Path $script:Main.rep 'startup-after.txt'))
$script:PreviewText = [IO.File]::ReadAllText((Join-Path $script:Main.rep 'startup-cleanup.txt'))
$sw.Restart()
$script:ApplyRun = Invoke-Sc $script:Main @{ Apply = $true }
$script:Timings.applyMs = $sw.ElapsedMilliseconds
$script:A = $script:ApplyRun.report
if (-not $script:A -or -not $script:A.Contains('entries')) { Write-Output "Apply failed: $($script:ApplyRun.message) $($script:ApplyRun.detail)"; exit 1 }
$script:SimA = Read-Sim $script:Main

Test-Scenario 'preview changes nothing (no write, no backup) and writes the report files' {
    Assert-Equal $script:PreviewRun.exitCode 0 'preview exit'
    Assert-Equal $script:P.mode 'preview' 'mode'
    $d = Compare-StartupState $script:MainBefore $script:AfterPreview
    Assert-True ($d.Count -eq 0) "preview changed the computer: $($d -join '; ')"
    Assert-Equal @(@($script:PreviewLog) | Where-Object { $_ -and $_['op'] -in 'setValue', 'deleteValue', 'disableTask', 'enableTask' }).Count 0 'no write operation logged'
    Assert-True (-not $script:BackupAfterPreview) 'no backup folder'
    Assert-True ($null -eq $script:P.backup) 'backup null'
    Assert-Equal $script:P.counts.wouldDisable 41 'would disable'
    Assert-Equal $script:P.counts.disabled 0 'disabled in preview'
    Assert-Equal $script:PreviewFiles.Count 4 'report files written (JSON, TXT, before, after)'
    Assert-True ($script:PreviewAfterText -match 'PROJECTED') 'after = projected'
    Assert-True ($script:PreviewText -match 'PREVIEW \(nothing was changed\)' -and $script:PreviewText -match 'Would be disabled \(preview\) \(41\)') 'preview TXT'
}

Test-Scenario 'every owner example is disabled (Discord HKCU + machine Update.exe bootstrap, stores, sync, passwords, Adobe CC, Autodesk, meetings, tray tools)' {
    Assert-Equal $script:ApplyRun.exitCode 0 'apply exit'
    foreach ($x in $script:ExpectDisabled) {
        $e = Find-Entry $script:A $x[0] $x[1] $x[2]
        Assert-Equal $e.classification 'ordinary' "$($x -join ' ') classification"
        Assert-Equal "$($e.action)/$($e.result)" 'disable/disabled' "$($x -join ' ') action/result"
        Assert-Equal $e.before 'enabled' "$($x -join ' ') before"
    }
    $d1 = Find-Entry $script:A 'Run' 'user' 'Discord'; $d2 = Find-Entry $script:A 'Run' 'machine' 'Discord'
    Assert-Equal "$($d1.rule)|$($d2.rule)" 'rule:discord|rule:discord' 'both Discord registrations by the Discord rule'
    Assert-True ($d2.command -match 'Program Files\\Discord\\Update\.exe" --processStart Discord\.exe') 'machine bootstrap command'
    Assert-DisabledValue (Get-SimData $script:SimA "$script:UApproved\Run" 'Discord') 'HKCU Discord'
    Assert-DisabledValue (Get-SimData $script:SimA "$script:MApproved\Run" 'Discord') 'HKLM Discord'
    foreach ($n in 'Steam', 'OneDrive', 'KeePassXC', '1Password', 'com.squirrel.Teams.Teams', 'Docker Desktop', 'Spotify', 'com.squirrel.slack.slack') { Assert-DisabledValue (Get-SimData $script:SimA "$script:UApproved\Run" $n) "HKCU $n" }
    foreach ($n in 'Adobe Creative Cloud', 'CCXProcess', 'SUPERAntiSpyware', 'Corsair iCUE5 Software', 'Autodesk Access') { Assert-DisabledValue (Get-SimData $script:SimA "$script:MApproved\Run" $n) "HKLM $n" }
    # The Run values themselves are never changed or deleted.
    Assert-Equal (Get-SimData $script:SimA $script:K.uRun 'Discord') '"C:\Users\Owner\AppData\Local\Discord\Update.exe" --processStart Discord.exe' 'Run value untouched'
    Assert-Equal (Get-SimData $script:SimA $script:K.mRun 'Discord') '"C:\Program Files\Discord\Update.exe" --processStart Discord.exe' 'machine Run value untouched'
}

Test-Scenario 'Run32 (HKLM WOW6432Node Run) is disabled through StartupApproved\Run32' {
    foreach ($n in 'AdobeGCInvoker-1.0', 'TeamsMachineInstaller', 'iTunesHelper', 'Dropbox') { Assert-DisabledValue (Get-SimData $script:SimA "$script:MApproved\Run32" $n) "Run32 $n" }
    Assert-Equal (Get-SimData $script:SimA "$script:MApproved\Run" 'iTunesHelper') '' 'not written to StartupApproved\Run'
    Assert-Equal (Find-Entry $script:A 'Run32' 'machine' 'TeamsMachineInstaller').rule 'rule:teams' 'machine-wide Teams installer bootstrap = Teams rule'
}

Test-Scenario 'Startup-folder shortcuts are disabled through StartupApproved\StartupFolder; the .lnk stays and is backed up' {
    foreach ($n in 'Greenshot.lnk', 'Ollama.lnk', 'ShareX.lnk') { Assert-DisabledValue (Get-SimData $script:SimA "$script:UApproved\StartupFolder" $n) "user $n" }
    Assert-DisabledValue (Get-SimData $script:SimA "$script:MApproved\StartupFolder" 'Contoso Tray.lnk') 'common Contoso Tray.lnk'
    $before = Read-WscJsonFile $script:Main.sim
    foreach ($n in 'Greenshot.lnk', 'Ollama.lnk', 'ShareX.lnk') { Assert-True ($script:SimA['files'].Contains("$($script:K.userStartup)\$n")) "$n still exists" }
    Assert-Equal (Get-Log $script:SimA 'deleteValue').Count 0 'nothing deleted during apply'
    $m = Read-WscJsonFile (Join-Path $script:A.backup.path 'backup.json')
    $g = @(@($m['items']) | Where-Object { $_['name'] -eq 'Greenshot.lnk' })[0]
    Assert-True ($g['file']) 'Greenshot.lnk copied into the backup'
    $copy = [IO.File]::ReadAllBytes((Join-Path $script:A.backup.path $g['file']['backupRelativePath']))
    Assert-Equal ([Convert]::ToBase64String($copy)) $script:SimA['files']["$($script:K.userStartup)\Greenshot.lnk"]['bytes'] 'backup copy = shortcut bytes'
    Assert-Equal (Get-WscSha256 $copy) $g['file']['sha256'] 'hash recorded'
    Assert-Equal (Find-Entry $script:A 'StartupFolder' 'user' 'Ollama.lnk').app 'Ollama' 'ollama app.exe = Ollama interface'
}

Test-Scenario 'packaged startup tasks: State 2 -> 1 (disabled by the user); State 0 and policy State 5 untouched' {
    Assert-Equal (Get-SimData $script:SimA "$($script:K.uSad)\SpotifyAB.SpotifyMusic_zpdnekdrzrea0\Spotify" 'State') 1 'Spotify packaged'
    Assert-Equal (Get-SimData $script:SimA "$($script:K.uSad)\MSTeams_8wekyb3d8bbwe\TeamsTfwStartupTask" 'State') 1 'new Teams'
    Assert-Equal (Get-SimData $script:SimA "$($script:K.uSad)\Microsoft.WindowsTerminal_8wekyb3d8bbwe\StartTerminalOnLoginTask" 'State') 0 'Terminal stays 0'
    Assert-Equal (Find-Entry $script:A 'PackagedTask' 'user' 'Microsoft.WindowsTerminal_8wekyb3d8bbwe\StartTerminalOnLoginTask').result 'alreadyDisabled' 'Terminal already disabled'
    Assert-Equal (Get-SimData $script:SimA "$($script:K.uSad)\Contoso.PolicyApp_1a2b3c4d5e6f7\PolicyTask" 'State') 5 'policy task untouched'
    $p = Find-Entry $script:A 'PackagedTask' 'user' 'Contoso.PolicyApp_1a2b3c4d5e6f7\PolicyTask'
    Assert-Equal "$($p.classification)/$($p.result)" 'reportOnly/reportOnly' 'policy task report only'
    Assert-True (-not @($script:A.entries | Where-Object { $_.name -like 'Microsoft.WindowsStore*' }).Count) 'subkeys without State are not tasks'
}

Test-Scenario 'an entry already disabled is reported alreadyDisabled and not written' {
    $e = Find-Entry $script:A 'Run' 'user' 'RetroTool'
    Assert-Equal "$($e.before)/$($e.action)/$($e.result)" 'disabled/none/alreadyDisabled' 'RetroTool'
    Assert-Equal (Get-SimData $script:SimA "$script:UApproved\Run" 'RetroTool') $script:SfOldDisabledHex 'bytes unchanged'
    Assert-True (-not @(Get-Log $script:SimA 'setValue' | Where-Object { $_['target'] -like '*\RetroTool' }).Count) 'no write logged'
}

Test-Scenario 'preserved: Windows Security, the installed antivirus (Bitdefender), hardware helpers, accessibility, updaters, WDB' {
    foreach ($x in $script:ExpectPreserved) {
        $e = Find-Entry $script:A $x[0] $x[1] $x[2]
        Assert-Equal "$($e.classification)/$($e.action)/$($e.result)/$($e.rule)" "essential/keep/preserved/$($x[3])" "$($x[0]) $($x[2])"
        Assert-True $e.reason "$($x[2]) has a reason"
    }
    Assert-Equal (Get-SimData $script:SimA "$script:MApproved\Run" 'SecurityHealth') $script:SfEnabledHex 'Windows Security value untouched'
    foreach ($n in 'RtkAudUService', 'SynTPEnh', 'Bitdefender Agent', 'VMware User Process', 'WDB Recovery Notice') { Assert-Equal (Get-SimData $script:SimA "$script:MApproved\Run" $n) '' "$n not written" }
    Assert-True ((Find-Entry $script:A 'Run' 'machine' 'Bitdefender Agent').reason -match 'installed: Bitdefender Antivirus Free') 'antivirus evidence recorded'
}

Test-Scenario 'active antivirus preserved only when installed; SUPERAntiSpyware interface and a leftover Avast tray are disabled' {
    $s = Find-Entry $script:A 'Run' 'machine' 'SUPERAntiSpyware'
    Assert-Equal "$($s.rule)/$($s.result)" 'rule:superantispyware/disabled' 'SUPERAntiSpyware'
    Assert-True ($s.reason -match 'not real-time protection') 'reason'
    $a = Find-Entry $script:A 'Run' 'machine' 'AvastUI.exe'
    Assert-Equal "$($a.classification)/$($a.result)" 'ordinary/disabled' 'Avast not installed'
    Assert-True ($a.reason -match "Rule 'avast'.*not installed") "reason says the product is not installed ($($a.reason))"
    # Same computer without Bitdefender: its agent is ordinary.
    $c = New-Case -Modify { param($C) $C['securityCenter'] = @('Windows Defender'); [void] $C['registry']["$((Get-SfKeys).uninstall)\{BD000001-0000-0000-0000-000000000001}"].Remove('DisplayName') }
    $r = Invoke-Sc $c
    Assert-Equal (Find-Entry $r.report 'Run' 'machine' 'Bitdefender Agent').classification 'ordinary' 'Bitdefender not installed = ordinary'
}

Test-Scenario 'gaming peripheral suites are not essential (iCUE, G HUB, Armoury Crate)' {
    foreach ($x in @(@('Run', 'machine', 'Corsair iCUE5 Software', 'rule:corsair-icue'), @('Run', 'user', 'LGHUB', 'rule:logitech-g-hub'), @('PackagedTask', 'user', 'B9ECED6F.ArmouryCrate_qmba6cd70vzyy\ArmouryCrateStartupTask', 'rule:armoury-crate'))) {
        $e = Find-Entry $script:A $x[0] $x[1] $x[2]
        Assert-Equal "$($e.rule)/$($e.result)/$($e.group)" "$($x[3])/disabled/peripherals" $x[2]
    }
}

Test-Scenario 'scheduled tasks: updaters untouched, third-party logon task report only, \Microsoft\ and non-logon tasks not listed' {
    foreach ($t in @($script:SimA['tasks'])) { Assert-True ([bool] $t['enabled'] -or $t['name'] -eq 'NightlyReport') "$($t['name']) still enabled" }
    Assert-Equal (@(Get-Log $script:SimA 'disableTask').Count + @(Get-Log $script:SimA 'enableTask').Count) 0 'no task change'
    $c = Find-Entry $script:A 'ScheduledTask' 'machine' '\Contoso\ContosoTrayLauncher'
    Assert-Equal "$($c.classification)/$($c.action)/$($c.result)" 'reportOnly/none/reportOnly' 'third-party logon task'
    Assert-True (-not @($script:A.entries | Where-Object { $_.name -like '\Microsoft\*' -or $_.name -like '*NightlyReport' }).Count) '\Microsoft\ and non-logon tasks absent'
}

Test-Scenario 'RunOnce and policy Run entries are reported only' {
    foreach ($x in $script:ExpectReportOnly) {
        $e = Find-Entry $script:A $x[0] $x[1] $x[2]
        Assert-Equal "$($e.classification)/$($e.action)/$($e.result)" 'reportOnly/none/reportOnly' "$($x -join ' ')"
    }
    Assert-True (-not $script:SimA['registry'].Contains('HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\RunOnce')) 'no StartupApproved\RunOnce key'
}

Test-Scenario 'explicit configuration exceptions (catalog id "keepassxc", display name "ShareX") are preserved' {
    $c = New-Case -Exceptions @('keepassxc', 'ShareX')
    $r = Invoke-Sc $c @{ Apply = $true }
    $k = Find-Entry $r.report 'Run' 'user' 'KeePassXC'
    Assert-Equal "$($k.classification)/$($k.result)/$($k.rule)" 'essential/preserved/exception:keepassxc' 'KeePassXC'
    $s = Find-Entry $r.report 'StartupFolder' 'user' 'ShareX.lnk'
    Assert-Equal "$($s.classification)/$($s.result)" 'essential/preserved' 'ShareX'
    $sim = Read-Sim $c
    Assert-Equal (Get-SimData $sim "$script:UApproved\Run" 'KeePassXC') '' 'KeePassXC not written'
    Assert-Equal (Get-SimData $sim "$script:UApproved\StartupFolder" 'ShareX.lnk') '' 'ShareX not written'
    Assert-Equal $r.report.counts.disabled 39 'the 39 others disabled'
    Assert-Equal (@($r.report.configuration.exceptions) -join ',') 'keepassxc,ShareX' 'exceptions echoed'
}

Test-Scenario 'catalog identities name entries (detectNames) without keyword matching' {
    $e = Find-Entry $script:A 'Run' 'user' 'ContosoChat'
    Assert-Equal "$($e.rule)/$($e.catalogId)/$($e.app)" 'catalog:contoso-chat/contoso-chat/Contoso Chat' 'catalog match'
    Assert-Equal (Find-Entry $script:A 'Run' 'user' 'Steam').catalogId 'steam' 'rule entry carries the catalog id'
    Assert-Equal (Find-Entry $script:A 'Run' 'machine' 'ContosoAgent').rule 'default' 'unknown app = default ordinary'
}

Test-Scenario 'SYSTEM without -TargetUser is refused (exit 20); SYSTEM as target is refused; non-elevated Apply is refused' {
    $c = New-Case
    $before = Get-StartupState (Read-Sim $c)
    $r = Invoke-Sc $c @{ Apply = $true; TargetUser = $null }
    Assert-Equal $r.exitCode 20 'exit'
    Assert-True ($r.message -match 'requires -TargetUser') "message ($($r.message))"
    Assert-Equal $r.report.status 'refused' 'refusal report written'
    foreach ($t in 'SYSTEM', 'NT AUTHORITY\SYSTEM', 'S-1-5-18', 'S-1-5-19') { Assert-Equal (Invoke-Sc $c @{ Apply = $true; TargetUser = $t }).exitCode 20 "-TargetUser $t" }
    $c2 = New-Case -Modify { param($C) $C['identity'] = @{ sid = 'S-1-5-21-1111111111-2222222222-3333333333-1002'; name = 'WDBTEST\Helper'; isSystem = $false; elevated = $false } }
    $r = Invoke-Sc $c2 @{ Apply = $true }
    Assert-Equal $r.exitCode 20 'non-elevated apply'
    Assert-Equal (Invoke-Sc $c2 @{ TargetUser = 'Owner' }).exitCode 0 'non-elevated preview by account name works'
    $d = Compare-StartupState $before (Get-StartupState (Read-Sim $c))
    Assert-True ($d.Count -eq 0) 'nothing changed by refusals'
    Assert-True (-not [IO.Directory]::Exists($c.bk)) 'no backup'
}

Test-Scenario 'user hive not loaded: loaded under a unique key, changed, ALWAYS unloaded; restore loads it again' {
    $c = New-Case -Modify { param($C) Set-StartupHiveUnloaded $C }
    $r = Invoke-Sc $c @{ Apply = $true }
    Assert-Equal $r.exitCode 0 "exit ($($r.message))"
    Assert-Equal $r.report.counts.disabled 41 'all disabled'
    Assert-True ($r.report.userRegistry.user -match '^HKU\\WDB_SUC_[0-9a-f]{8} \(loaded by the cleanup\)$') "user hive ($($r.report.userRegistry.user))"
    $sim = Read-Sim $c
    $loads = @(Get-Log $sim 'loadHive'); $unloads = @(Get-Log $sim 'unloadHive')
    Assert-Equal "$($loads.Count)/$($unloads.Count)" '2/2' 'NTUSER.DAT and UsrClass.dat loaded and unloaded'
    Assert-Equal (@($loads | ForEach-Object { $_['target'] }) | Sort-Object) (@($unloads | ForEach-Object { $_['target'] }) | Sort-Object) 'same keys unloaded'
    Assert-True (-not @($sim['registry'].Keys | Where-Object { $_ -like 'HKU\WDB_SUC_*' -or $_ -like "HKU\$script:SfSid*" }).Count) 'nothing left mounted'
    $off = $sim['offlineHives'][$script:SfSid]
    Assert-DisabledValue $off["$script:SfApprovedSub\Run"]['Steam']['data'] 'offline Steam'
    Assert-Equal $sim['offlineHives']["$($script:SfSid)_Classes"]["$script:SfSad\SpotifyAB.SpotifyMusic_zpdnekdrzrea0\Spotify"]['State']['data'] 1 'offline packaged task'
    $rr = Invoke-Sc $c @{ Restore = $true }
    Assert-Equal "$($rr.exitCode)/$($rr.report.restored)" '0/41' 'restore through a freshly loaded hive'
    $sim = Read-Sim $c
    Assert-Equal $sim['offlineHives'][$script:SfSid]["$script:SfApprovedSub\Run"]['Steam']['data'] $script:SfEnabledHex 'offline Steam restored'
    Assert-Equal "$(@(Get-Log $sim 'loadHive').Count)/$(@(Get-Log $sim 'unloadHive').Count)" '4/4' 'restore loaded and unloaded too'
}

Test-Scenario 'user hive cannot be loaded: user entries skipped (exit 10), machine entries still disabled, never SYSTEM''s hive' {
    $c = New-Case -Modify { param($C) Set-StartupHiveUnloaded $C; $C['users'][0]['loadFails'] = $true; $C['users'][0]['classesLoadFails'] = $true }
    $r = Invoke-Sc $c @{ Apply = $true }
    Assert-Equal $r.exitCode 10 'exit 10'
    Assert-Equal $r.report.status 'completedWithWarnings' 'status'
    $sk = @($r.report.entries | Where-Object { $_.result -eq 'skipped' })
    Assert-Equal $sk.Count 5 'skipped: user Run placeholder, 3 Startup-folder shortcuts, packaged placeholder'
    Assert-True (@($sk | Where-Object { $_.error -match 'could not be loaded' }).Count -eq 5) 'reason given'
    Assert-Equal $r.report.counts.disabled 13 'machine entries disabled (8 Run + 4 Run32 + 1 common Startup)'
    $sim = Read-Sim $c
    Assert-True (-not @($sim['registry'].Keys | Where-Object { $_ -like 'HKU\*' }).Count) 'no user key written anywhere (no guess, no SYSTEM hive)'
    Assert-Equal (Get-Log $sim 'loadHive').Count 0 'no load succeeded'
    Assert-True (-not @(Get-Log $sim 'setValue' | Where-Object { $_['target'] -notlike 'HKLM\*' }).Count) 'only HKLM written'
}

Test-Scenario 'backup failure (backup root is a file): exit 20, nothing changed' {
    $c = New-Case
    [void] [IO.Directory]::CreateDirectory($c.dir)
    [IO.File]::WriteAllText($c.bk, 'not a folder')
    $before = Get-StartupState (Read-Sim $c)
    $r = Invoke-Sc $c @{ Apply = $true }
    Assert-Equal $r.exitCode 20 'exit'
    Assert-True ($r.message -match 'Backup failed, nothing was changed') "message ($($r.message))"
    $sim = Read-Sim $c
    Assert-True ((Compare-StartupState $before (Get-StartupState $sim)).Count -eq 0) 'computer unchanged'
    Assert-Equal (@(Get-Log $sim 'setValue').Count) 0 'no write'
}

Test-Scenario 'a failed write is reported (exit 10); the other entries are disabled and restorable' {
    $c = New-Case -Modify { param($C) $C['failWrites'] = @("HKU\$script:SfSid\$script:SfApprovedSub\Run\Steam") }
    $r = Invoke-Sc $c @{ Apply = $true }
    Assert-Equal $r.exitCode 10 'exit 10'
    $s = Find-Entry $r.report 'Run' 'user' 'Steam'
    Assert-Equal $s.result 'failed' 'Steam failed'
    Assert-True ($s.error -match 'Simulated write failure') 'error recorded'
    Assert-Equal "$($r.report.counts.failed)/$($r.report.counts.disabled)" '1/40' 'counts'
    $rr = Invoke-Sc $c @{ Restore = $true }
    Assert-Equal "$($rr.exitCode)/$($rr.report.restored)" '0/40' 'restore of the 40'
}

Test-Scenario 'restore puts back the exact original bytes and deletes values that were absent' {
    $c = New-Case
    $before = Get-StartupState (Read-Sim $c)
    $a = Invoke-Sc $c @{ Apply = $true }
    $r = Invoke-Sc $c @{ Restore = $true }
    Assert-Equal "$($r.exitCode)/$($r.report.restored)/$(@($r.report.collisions).Count)" '0/41/0' 'restore result'
    $sim = Read-Sim $c
    $d = Compare-StartupState $before (Get-StartupState $sim)
    Assert-True ($d.Count -eq 0) "state identical to before the cleanup: $($d -join '; ')"
    Assert-Equal (Get-SimData $sim "$script:UApproved\Run" 'Steam') $script:SfEnabledHex 'Steam original 02 bytes'
    Assert-Equal (Get-SimData $sim "$script:MApproved\Run32" 'iTunesHelper') $script:SfEnabledHex 'iTunesHelper original bytes'
    Assert-True ($null -eq (Get-SimData $sim "$script:UApproved\Run" 'Discord')) 'Discord value deleted (was absent)'
    Assert-True (@(Get-Log $sim 'deleteValue').Count -ge 30) 'absent values deleted'
    $m = Read-WscJsonFile (Join-Path $a.report.backup.path 'backup.json')
    Assert-Equal $m['status'] 'restored' 'manifest marked restored'
    Assert-True (Test-Path -LiteralPath (Join-Path $c.rep 'startup-cleanup-restore.txt')) 'restore TXT'
}

Test-Scenario 'restore is an undo stack: -Restore undoes the newest run; -Restore -All undoes every run newest first' {
    $c = New-Case
    $orig = Read-Sim $c
    $a1 = Invoke-Sc $c @{ Apply = $true }
    Start-Sleep -Milliseconds 20
    $sim = Read-Sim $c
    $sim['registry'][$script:K.uRun]['NewApp'] = @{ type = 'String'; data = '"C:\Users\Owner\AppData\Local\NewApp\NewApp.exe" --tray' }
    Write-Sim $c $sim
    $a2 = Invoke-Sc $c @{ Apply = $true }
    Assert-Equal "$($a2.report.counts.disabled)/$($a2.report.counts.alreadyDisabled)" '1/43' 'second run disables only the new app'
    Assert-Equal (Get-BackupDirs $c).Count 2 'two backups'
    $r1 = Invoke-Sc $c @{ Restore = $true }
    Assert-Equal "$($r1.report.restored)/$($r1.report.backups[0].id)" "1/$($a2.report.backup.id)" '-Restore undid the newest run'
    $sim = Read-Sim $c
    Assert-True ($null -eq (Get-SimData $sim "$script:UApproved\Run" 'NewApp')) 'NewApp enabled again'
    Assert-DisabledValue (Get-SimData $sim "$script:UApproved\Run" 'Steam') 'Steam still disabled'
    # Again: a third run, then -All undoes run 3 and run 1 (run 2 is already restored).
    $a3 = Invoke-Sc $c @{ Apply = $true }
    $rAll = Invoke-Sc $c @{ Restore = $true; All = $true }
    Assert-Equal "$($rAll.exitCode)/$(@($rAll.report.backups).Count)/$($rAll.report.restored)" '0/2/42' '-All: two open backups, 42 values'
    Assert-Equal (@($rAll.report.backups | ForEach-Object { $_.id }) -join ',') "$($a3.report.backup.id),$($a1.report.backup.id)" 'newest first'
    $sim = Read-Sim $c
    [void] $sim['registry'][$script:K.uRun].Remove('NewApp')
    $d = Compare-StartupState (Get-StartupState $orig) (Get-StartupState $sim)
    Assert-True ($d.Count -eq 0) "original state: $($d -join '; ')"
    $again = Invoke-Sc $c @{ Restore = $true; All = $true }
    Assert-Equal "$($again.exitCode)/$($again.report.restored)" '0/0' 'nothing left to restore'
    Assert-True ($again.report.note -match 'already restored') 'note'
}

Test-Scenario 'restore never touches an entry changed since the cleanup (collision, exit 10)' {
    $c = New-Case
    $a = Invoke-Sc $c @{ Apply = $true }
    $sim = Read-Sim $c
    $userValue = '02000000A1B2C3D4E5F60708'
    $sim['registry']["$script:UApproved\Run"]['Steam']['data'] = $userValue
    $sim['registry']["$($script:K.uSad)\SpotifyAB.SpotifyMusic_zpdnekdrzrea0\Spotify"]['State']['data'] = 2
    Write-Sim $c $sim
    $r = Invoke-Sc $c @{ Restore = $true }
    Assert-Equal $r.exitCode 10 'exit 10'
    Assert-Equal @($r.report.collisions).Count 1 'Steam is a collision'
    Assert-Equal $r.report.alreadyRestored 1 'Spotify packaged already back at 2'
    Assert-Equal $r.report.restored 39 'the others restored'
    $sim = Read-Sim $c
    Assert-Equal (Get-SimData $sim "$script:UApproved\Run" 'Steam') $userValue 'user change kept'
}

Test-Scenario 'idempotent: a second Apply changes nothing and creates no backup' {
    $c = New-Case
    $a1 = Invoke-Sc $c @{ Apply = $true }
    $s1 = Get-StartupState (Read-Sim $c)
    $writes = @(Get-Log (Read-Sim $c) 'setValue').Count
    $a2 = Invoke-Sc $c @{ Apply = $true }
    Assert-Equal "$($a2.exitCode)/$($a2.report.counts.disabled)/$($a2.report.counts.alreadyDisabled)" '0/0/43' 'second run'
    Assert-True ($null -eq $a2.report.backup) 'no backup'
    Assert-Equal (Get-BackupDirs $c).Count 1 'one backup folder'
    Assert-Equal @(Get-Log (Read-Sim $c) 'setValue').Count $writes 'no write'
    Assert-True ((Compare-StartupState $s1 (Get-StartupState (Read-Sim $c))).Count -eq 0) 'unchanged'
}

Test-Scenario 'report: contract fields, counts, notes for sync clients, before/after, restore commands' {
    $rep = Read-WscJsonFile (Join-Path $script:Main.rep 'startup-cleanup.json')
    foreach ($k in 'version', 'status', 'exitCode', 'mode', 'startedUtc', 'durationMs', 'targetUser', 'counts', 'entries', 'backup', 'restore', 'before', 'after', 'notes') { Assert-True ($rep.Contains($k)) "field $k" }
    Assert-Equal "$($rep['version'])/$($rep['status'])/$($rep['mode'])/$($rep['targetUser']['sid'])" "1.0.0/completed/apply/$script:SfSid" 'header'
    $c = $rep['counts']
    Assert-Equal "$($c['discovered'])/$($c['disabled'])/$($c['alreadyDisabled'])/$($c['preserved'])/$($c['reportOnly'])/$($c['failed'])/$($c['skipped'])" '63/41/2/15/5/0/0' 'counts'
    Assert-Equal ($c['disabled'] + $c['alreadyDisabled'] + $c['preserved'] + $c['reportOnly'] + $c['failed'] + $c['skipped'] + $c['wouldDisable'] + $c['keptByConfiguration']) $c['discovered'] 'counts add up'
    foreach ($e in @($rep['entries'])) {
        foreach ($f in 'source', 'scope', 'name', 'command', 'app', 'classification', 'reason', 'before', 'action', 'result', 'error', 'rule') { Assert-True ($e.Contains($f)) "entry field $f" }
        Assert-True ($e['classification'] -in 'ordinary', 'essential', 'reportOnly') "classification of $($e['name'])"
        Assert-True ($e['before'] -in 'enabled', 'disabled') "before of $($e['name'])"
        Assert-True ($e['action'] -in 'disable', 'keep', 'none') "action of $($e['name'])"
        Assert-True ($e['rule']) "rule recorded for $($e['name'])"
    }
    foreach ($app in 'Box Drive', 'Google Drive', 'Microsoft OneDrive', 'Dropbox') { Assert-True (@($rep['notes']) -contains "Automatic synchronization resumes when you start $app or re-enable it in Settings > Apps > Startup.") "sync note for $app" }
    Assert-Equal (Find-Entry $script:A 'Run' 'user' 'OneDrive').note 'Automatic synchronization resumes when you start Microsoft OneDrive or re-enable it in Settings > Apps > Startup.' 'entry note'
    Assert-Equal @($rep['before']).Count 63 'before inventory'
    Assert-Equal @(@($rep['after']) | Where-Object { $_['state'] -eq 'disabled' }).Count 43 'after inventory: 41 + 2 disabled'
    Assert-True ($rep['backup']['id'] -and [IO.Directory]::Exists($rep['backup']['path'])) 'backup id/path'
    Assert-True ($rep['restore']['command'] -match "-Restore -BackupId $($rep['backup']['id']) -TargetUser $script:SfSid") 'restore command'
    Assert-True ($rep['restore']['allCommand'] -match '-Restore -All') 'restore -All command'
    $txt = Get-Content -LiteralPath (Join-Path $script:Main.rep 'startup-cleanup.txt') -Raw
    foreach ($s in 'Disabled (41)', 'Already disabled (not changed) (2)', 'Preserved (15)', 'Report only (never changed) (5)', 'Automatic synchronization resumes when you start Dropbox') { Assert-True ($txt.Contains($s)) "TXT contains '$s'" }
    Assert-True ([IO.File]::Exists((Join-Path $rep['backup']['path'] 'backup.json.sha256'))) 'manifest hash'
}

Test-Scenario 'safety: only StartupApproved values and packaged State values are ever written' {
    $all = @(Get-Log $script:SimA 'setValue') + @(Get-Log $script:SimA 'deleteValue')
    Assert-True ($all.Count -eq 41) "41 writes ($($all.Count))"
    $ok = '(?i)^(HKLM\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\StartupApproved\\(Run|Run32|StartupFolder)\\[^\\]+|HKU\\' + [regex]::Escape($script:SfSid) + '\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\StartupApproved\\(Run|StartupFolder)\\[^\\]+|HKU\\' + [regex]::Escape($script:SfSid) + '_Classes\\Local Settings\\Software\\Microsoft\\Windows\\CurrentVersion\\AppModel\\SystemAppData\\[^\\]+\\[^\\]+\\State)$'
    foreach ($w in $all) { Assert-True ($w['target'] -match $ok) "write target $($w['target'])" }
    $ctx = @{ userKey = "HKU\$script:SfSid"; classesKey = "HKU\$($script:SfSid)_Classes" }
    foreach ($bad in @(@($script:K.mRun, 'Discord'), @($script:K.uRun, 'Steam'), @("$script:MApproved\RunOnce", 'X'), @('HKLM\SYSTEM\CurrentControlSet\Services\Foo', 'Start'), @("$($script:K.uSad)\Fam_x\Task", 'Other'), @("HKU\S-1-5-18\$script:SfApprovedSub\Run", 'X'))) {
        $threw = $false
        try { Assert-WscWriteAllowed $ctx $bad[0] $bad[1] } catch { $threw = $true }
        Assert-True $threw "write to $($bad[0])\$($bad[1]) refused"
    }
}

Test-Scenario 'the real computer is never used: real adapters throw under WDB_NO_SYSTEM_CHANGES=1; a run without -Simulation is refused' {
    $script:WscSim = $null
    foreach ($call in @(
            { Get-WscRegValueNames 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Run' },
            { Get-WscRegValue 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Run' 'SecurityHealth' },
            { Get-WscFolderFiles 'C:\ProgramData\Microsoft\Windows\Start Menu\Programs\StartUp' },
            { Get-WscCommonStartupPath },
            { Get-WscLogonTasks },
            { Get-WscSecurityCenterProducts },
            { Read-WscShortcut 'C:\x.lnk' },
            { Invoke-WscRegExe @('query', 'HKU') },
            { Set-WscRegValue @{ userKey = ''; classesKey = '' } "$script:MApproved\Run" 'X' 'Binary' (New-WscDisabledBytes (Get-Date)) })) {
        $msg = ''
        try { [void] (& $call) } catch { $msg = $_.Exception.Message }
        Assert-True ($msg -match 'WDB_NO_SYSTEM_CHANGES=1') "real adapter refused: $call ($msg)"
    }
    $c = New-Case
    $r = Invoke-Sc $c @{ Simulation = $null; Apply = $true }
    Assert-Equal $r.exitCode 20 'no -Simulation = refused'
    Assert-True ($r.message -match 'never used') 'message'
}

Test-Scenario 'logon task disabled only by an explicit UI-launcher rule; never an updater; restore re-enables it' {
    $c = New-Case
    $rules = (Get-Content -LiteralPath $script:RulesFile -Raw).Replace('"disable": []', '"disable": [ { "id": "contoso-tray-task", "app": "Contoso Tray", "taskNamePattern": "^ContosoTrayLauncher$", "actionExe": ["tray.exe"], "reason": "UI launcher task (test rule)." }, { "id": "bad-updater", "app": "Google Update", "taskNamePattern": "^GoogleUpdateTaskMachineUA", "reason": "must never apply" } ]')
    $rf = "$($c.dir)\rules-test.json"
    [IO.File]::WriteAllText($rf, $rules)
    $r = Invoke-Sc $c @{ Apply = $true; RulesPath = $rf }
    $t = Find-Entry $r.report 'ScheduledTask' 'machine' '\Contoso\ContosoTrayLauncher'
    Assert-Equal "$($t.classification)/$($t.result)/$($t.rule)" 'ordinary/disabled/task:contoso-tray-task' 'UI launcher task disabled'
    $g = Find-Entry $r.report 'ScheduledTask' 'machine' '\GoogleUpdateTaskMachineUA{A1B2C3D4-0000-1111-2222-333344445555}'
    Assert-Equal "$($g.result)/$($g.rule)" 'preserved/updater-task' 'updater never disabled even when a rule names it'
    $sim = Read-Sim $c
    Assert-Equal (@($sim['tasks']) | Where-Object { $_['name'] -eq 'ContosoTrayLauncher' })['enabled'] $false 'task disabled'
    $rr = Invoke-Sc $c @{ Restore = $true; RulesPath = $rf }
    Assert-Equal "$($rr.exitCode)/$($rr.report.restored)" '0/42' 'restore'
    Assert-Equal (@((Read-Sim $c)['tasks']) | Where-Object { $_['name'] -eq 'ContosoTrayLauncher' })['enabled'] $true 'task enabled again'
    $threw = $false
    try { $script:WscSim = $sim; Set-WscTaskEnabled @{ rules = (Import-WscRules $script:RulesFile) } '\' 'GoogleUpdateTaskMachineUA{x}' $false } catch { $threw = $true } finally { $script:WscSim = $null }
    Assert-True $threw 'Set-WscTaskEnabled refuses updater tasks'
}

Test-Scenario 'a tampered backup manifest is not used (restore exit 20)' {
    $c = New-Case
    $a = Invoke-Sc $c @{ Apply = $true }
    $mp = Join-Path $a.report.backup.path 'backup.json'
    [IO.File]::WriteAllText($mp, ([IO.File]::ReadAllText($mp)).Replace('"Steam"', '"Steam2"'))
    $before = Get-StartupState (Read-Sim $c)
    $r = Invoke-Sc $c @{ Restore = $true }
    Assert-Equal $r.exitCode 20 'exit 20'
    Assert-True (@($r.report.errors) -join ' ' -match 'does not match its recorded hash') 'hash error'
    Assert-True ((Compare-StartupState $before (Get-StartupState (Read-Sim $c))).Count -eq 0) 'nothing restored'
}

Test-Scenario 'configuration: disableOrdinary false or enabled false disables nothing' {
    $cfg = New-StartupConfig; $cfg['disableOrdinary'] = $false
    $c = New-Case -Config $cfg
    $r = Invoke-Sc $c @{ Apply = $true }
    Assert-Equal "$($r.exitCode)/$($r.report.counts.disabled)/$($r.report.counts.keptByConfiguration)" '0/0/41' 'disableOrdinary false'
    Assert-True ($null -eq $r.report.backup) 'no backup'
    $cfg = New-StartupConfig; $cfg['enabled'] = $false
    $c = New-Case -Config $cfg
    $r = Invoke-Sc $c @{ Apply = $true }
    Assert-Equal "$($r.report.counts.disabled)/$($r.report.counts.keptByConfiguration)" '0/41' 'enabled false'
    Assert-True (@($r.report.notes) -join ' ' -match 'turned off') 'note'
    $r = Invoke-Sc $c @{ ConfigPath = "$($c.dir)\missing.json" }
    Assert-Equal $r.exitCode 20 'missing configuration refused'
    $r = Invoke-Sc $c @{ ConfigPath = $null }
    Assert-Equal "$($r.exitCode)/$($r.report.counts.wouldDisable)" '0/41' 'no configuration = defaults'
}

Test-Scenario 'backup trust: a user-writable folder is flagged untrusted (restore refuses such roots on real runs)' {
    $d = Join-Path $script:Work 'acl-check'
    [void] [IO.Directory]::CreateDirectory($d)
    $why = Test-WscTrustedAcl $d
    Assert-True ($why -match 'owned by|writable by') "untrusted ($why)"
}

Test-Scenario 'the script runs standalone (exit codes 0 / 20) and defines functions only when dot-sourced' {
    $c = New-Case
    $out = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $script:EnginePath -Simulation $c.sim -TargetUser $script:SfSid -ConfigPath $c.cfg -ReportPath $c.rep 2>&1
    Assert-Equal $LASTEXITCODE 0 "preview exit ($out)"
    Assert-True ("$out" -match '63 discovered, 0 disabled, 41 would be disabled') "summary ($out)"
    $out = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $script:EnginePath -Apply -Simulation $c.sim -ReportPath $c.rep -BackupRoot $c.bk 2>&1
    Assert-Equal $LASTEXITCODE 20 "SYSTEM without -TargetUser ($out)"
    $out = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $script:EnginePath -Apply -Simulation $c.sim -TargetUser $script:SfSid -ConfigPath $c.cfg -ReportPath $c.rep -BackupRoot $c.bk 2>&1
    Assert-Equal $LASTEXITCODE 0 "apply exit ($out)"
    $out = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $script:EnginePath -Restore -All -Simulation $c.sim -TargetUser $script:SfSid -ReportPath $c.rep -BackupRoot $c.bk 2>&1
    Assert-Equal $LASTEXITCODE 0 "restore -All exit ($out)"
    Assert-True ("$out" -match '41 restored') "restore summary ($out)"
    $dot = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command ". '$($script:EnginePath)'; [bool] (Get-Command Invoke-WscStartupCleanup -ErrorAction SilentlyContinue); 'end'" 2>&1
    Assert-Equal ("$dot" -replace '\s+', ' ').Trim() 'True end' 'dot-sourcing defines functions and runs nothing'
}

Test-Scenario 'review 3: an antivirus registered with Windows Security Center but without a rule keeps its own entries (folder or publisher)' {
    $c = New-Case -Modify {
        param($C)
        $k = Get-SfKeys
        $C['securityCenter'] = @('Windows Defender',
            @{ displayName = 'Trend Micro Maximum Security'; path = 'C:\Program Files\Trend Micro\Titanium\TMBMSRV.exe' },
            @{ displayName = 'Webroot SecureAnywhere'; path = 'C:\Program Files\Webroot\WRSA.exe' },
            @{ displayName = "McAfee VirusScan$([char] 0xAE)"; path = '' })
        Add-SfValue $C $k.mRun 'Trend Micro Client Framework' 'String' '"C:\Program Files\Trend Micro\UniClient\UiFrmwrk\uiWinMgr.exe" /StartIcon'
        Add-SfValue $C $k.mRun 'WRSVC' 'String' '"C:\Program Files\Webroot\WRSA.exe" -ShowIcons'
        Add-SfValue $C $k.mRun 'VirusScanTray' 'String' '"C:\Tools\vstray\mctray.exe"'
        $C['publishers']['C:\Tools\vstray\mctray.exe'] = 'McAfee, LLC'
        Add-SfValue $C $k.mRun 'SophosUI' 'String' '"C:\Program Files\Sophos\Sophos UI\Sophos UI.exe" /autorun'
        Add-SfValue $C $k.mRun 'MsHelperTray' 'String' '"C:\Program Files\Microsoft\Helper\tray.exe"'
        $C['publishers']['C:\Program Files\Microsoft\Helper\tray.exe'] = 'Microsoft Corporation'
    }
    $r = Invoke-Sc $c
    foreach ($n in 'Trend Micro Client Framework', 'WRSVC', 'VirusScanTray') {
        $e = Find-Entry $r.report 'Run' 'machine' $n
        Assert-Equal "$($e.classification)/$($e.result)/$($e.rule)" 'essential/preserved/securityCenter' $n
        Assert-True ($e.reason -match 'Registered antivirus product') "$n reason"
    }
    Assert-True ((Find-Entry $r.report 'Run' 'machine' 'VirusScanTray').reason -match 'publisher McAfee') 'publisher evidence'
    Assert-Equal (Find-Entry $r.report 'Run' 'machine' 'SophosUI').result 'wouldDisable' 'Sophos not registered = ordinary'
    Assert-Equal (Find-Entry $r.report 'Run' 'machine' 'MsHelperTray').result 'wouldDisable' 'Microsoft Defender never makes Microsoft entries essential'
    Assert-Equal (Find-Entry $r.report 'Run' 'machine' 'SUPERAntiSpyware').result 'wouldDisable' 'an ordinary rule still wins'
}

Test-Scenario 'review 4: driver-package helpers (DriverStore) and the named audio/touchpad helpers are kept' {
    $c = New-Case -Modify {
        param($C)
        $k = Get-SfKeys
        Add-SfValue $C $k.mRun 'FooAudioHelper' 'String' '"C:\Windows\System32\DriverStore\FileRepository\fooaudio.inf_amd64_1234\FooHelper.exe" -tray'
        Add-SfValue $C $k.mRun 'BarDriverTool' 'ExpandString' '%SystemRoot%\System32\drivers\bar\bartray.exe'
        Add-SfValue $C $k.mRun 'AsusTPLoader' 'String' '"C:\Program Files (x86)\ASUS\ASUS Smart Gesture\AsTPCenter\x64\AsusTPLoader.exe"'
        Add-SfValue $C $k.mRun 'SmartAudio' 'String' '"C:\Program Files\CONEXANT\SAII\SmartAudio.exe" /tray'
        Add-SfValue $C $k.mRun 'SysTrayApp' 'String' '"C:\Program Files\IDT\WDM\sttray64.exe"'
        Add-SfValue $C $k.mRun 'DolbyDAX2TrayIcon' 'String' '"C:\Program Files\Dolby\Dolby DAX2\DAX2_APP\DolbyDAX2TrayIcon.exe" -startup'
    }
    $r = Invoke-Sc $c
    foreach ($x in @(@('FooAudioHelper', 'driverPackage'), @('BarDriverTool', 'driverPackage'), @('AsusTPLoader', 'rule:asus-smart-gesture'), @('SmartAudio', 'rule:conexant-audio'), @('SysTrayApp', 'rule:idt-audio'), @('DolbyDAX2TrayIcon', 'rule:dolby-audio'))) {
        $e = Find-Entry $r.report 'Run' 'machine' $x[0]
        Assert-Equal "$($e.classification)/$($e.result)/$($e.rule)" "essential/preserved/$($x[1])" $x[0]
    }
    Assert-Equal (Find-Entry $r.report 'Run' 'machine' 'RtkAudUService').rule 'rule:realtek-audio' 'a rule still decides before the DriverStore fallback'
}

Test-Scenario 'review 5: an untrusted existing backup root is re-protected when it only holds engine backups; otherwise Apply is refused before any change' {
    $c = New-Case
    $a1 = Invoke-Sc $c @{ Apply = $true }
    $sim = Read-Sim $c
    Assert-Equal @(Get-Log $sim 'protectAcl').Count 1 'new root protected'
    $sim['untrustedPaths'] = @($c.bk)
    $sim['registry'][$script:K.uRun]['NewApp'] = @{ type = 'String'; data = '"C:\Users\Owner\AppData\Local\NewApp\NewApp.exe"' }
    Write-Sim $c $sim
    $rr = Invoke-Sc $c @{ Restore = $true }
    Assert-Equal $rr.exitCode 20 'Restore refuses the untrusted root'
    $a2 = Invoke-Sc $c @{ Apply = $true }
    Assert-Equal "$($a2.exitCode)/$($a2.report.counts.disabled)" '10/1' 're-protected (warning), then applied'
    Assert-True (@($a2.report.warnings) -join ' ' -match 're-protected') 'warning names it'
    $sim = Read-Sim $c
    Assert-Equal "$(@(Get-Log $sim 'protectAcl').Count)/$(@($sim['untrustedPaths']).Count)" '2/0' 'protected again'
    Assert-Equal (Invoke-Sc $c @{ Restore = $true; All = $true }).exitCode 0 'restore -All works afterwards'
    # A foreign root: refused, nothing changed.
    $c2 = New-Case
    [void] [IO.Directory]::CreateDirectory($c2.bk)
    [IO.File]::WriteAllText("$($c2.bk)\notes.txt", 'not a backup')
    $sim = Read-Sim $c2; $sim['untrustedPaths'] = @($c2.bk); Write-Sim $c2 $sim
    $before = Get-StartupState (Read-Sim $c2)
    $r = Invoke-Sc $c2 @{ Apply = $true }
    Assert-Equal $r.exitCode 20 'foreign untrusted root refused'
    Assert-True ($r.message -match 'did not write') "message ($($r.message))"
    Assert-True ((Compare-StartupState $before (Get-StartupState (Read-Sim $c2))).Count -eq 0) 'nothing changed'
    Assert-Equal @([IO.Directory]::GetDirectories($c2.bk)).Count 0 'no backup made'
}

Test-Scenario 'review 6: a failure after the changes were written is exit 10 with the backup recorded, never refused' {
    $c = New-Case -Modify { param($C) $C['faults'] = @('manifestUpdate') }
    $r = Invoke-Sc $c @{ Apply = $true }
    Assert-Equal "$($r.exitCode)/$($r.report.status)/$($r.report.counts.disabled)" '10/completedWithWarnings/41' 'manifest update failure'
    Assert-True ($r.report.backup.id -and [IO.Directory]::Exists($r.report.backup.path)) 'backup recorded'
    Assert-Equal (Read-WscJsonFile (Join-Path $r.report.backup.path 'backup.json'))['status'] 'prepared' 'manifest stays prepared'
    $rr = Invoke-Sc $c @{ Restore = $true }
    Assert-Equal "$($rr.exitCode)/$($rr.report.restored)" '0/41' 'a prepared manifest restores everything'
    $c2 = New-Case -Modify { param($C) $C['faults'] = @('reportWrite') }
    $r = Invoke-Sc $c2 @{ Apply = $true }
    Assert-Equal "$($r.exitCode)/$($r.report.status)/$($r.report.counts.disabled)" '10/completedWithWarnings/41' 'report write failure'
    Assert-True ($r.report.backup.id) 'backup in the returned report'
    $j = Read-WscJsonFile (Join-Path $c2.rep 'startup-cleanup.json')
    Assert-Equal "$($j['status'])/$($j['exitCode'])/$($j['backup']['id'])" "completedWithWarnings/10/$($r.report.backup.id)" 'fallback report on disk'
    foreach ($f in 'discovered', 'disabled', 'alreadyDisabled', 'preserved', 'reportOnly', 'failed', 'skipped', 'wouldDisable') { Assert-True ($j['counts'].Contains($f)) "counts.$f" }
}

Test-Scenario 'review 8: Restore -All ends at the original absent value when a later run re-disabled an entry the user re-enabled' {
    $c = New-Case
    $orig = Get-StartupState (Read-Sim $c)
    $a1 = Invoke-Sc $c @{ Apply = $true }
    $sim = Read-Sim $c
    $sim['registry']["$script:UApproved\Run"]['Discord']['data'] = '02000000A1B2C3D4E5F60708'
    Write-Sim $c $sim
    Start-Sleep -Milliseconds 20
    $a2 = Invoke-Sc $c @{ Apply = $true }
    Assert-Equal $a2.report.counts.disabled 1 'second run disables Discord again'
    $r = Invoke-Sc $c @{ Restore = $true; All = $true }
    Assert-Equal "$($r.exitCode)/$(@($r.report.collisions).Count)/$($r.report.restored)" '0/0/42' 'no collision'
    $sim = Read-Sim $c
    Assert-True ($null -eq (Get-SimData $sim "$script:UApproved\Run" 'Discord')) 'Discord value deleted (original absent)'
    $d = Compare-StartupState $orig (Get-StartupState $sim)
    Assert-True ($d.Count -eq 0) "original state: $($d -join '; ')"
}

Test-Scenario 'timing: the cleanup runs in seconds' {
    Assert-True ($script:Timings.applyMs -lt 10000) "apply took $($script:Timings.applyMs) ms"
    Assert-True ($script:A.durationMs -lt 10000) "reported durationMs $($script:A.durationMs)"
    Assert-True ($script:A.durationMs -gt 0) 'durationMs recorded'
}

Test-Scenario 'safety: no default ProgramData folder was created (explicit temporary roots only)' {
    if (-not $script:WdbDataBefore) { Assert-True (-not [IO.Directory]::Exists($script:WdbData)) "$script:WdbData not created" }
    Assert-Equal $env:WDB_NO_SYSTEM_CHANGES '1' 'second line of defence set'
}

Remove-Item -LiteralPath $script:Work -Recurse -Force -ErrorAction SilentlyContinue
Write-Output ''
$script:Timings.applyReportedMs = $script:A.durationMs
Write-Output ('Timings (ms): ' + (($script:Timings.Keys | ForEach-Object { "$_=$($script:Timings[$_])" }) -join ', '))
Write-Output "StartupCleanup: $script:Passed passed, $script:Failures failed."
if ($script:Failures) { exit 1 }
exit 0
