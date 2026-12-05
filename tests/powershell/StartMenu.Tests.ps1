#Requires -Version 5.1
<#
    Start Menu Organizer scenarios (Organize-StartMenu.ps1 + start-menu-rules.json).

    Every scenario runs against a synthetic fixture of REAL .lnk/.url/desktop.ini files under a temporary
    folder (StartMenuFixture.ps1) with -InputRoot, a temporary -BackupRoot and a temporary -ReportPath.
    WDB_NO_SYSTEM_CHANGES=1 is set: the organizer refuses the real Start menu and the default
    ProgramData folders. The suite checks that the real Start menu folders and
    C:\ProgramData\WindowsDeploymentBuilder are not touched.

    Run: powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests\powershell\StartMenu.Tests.ps1 [-WritePreviewDoc <file.md>]
#>
param([string] $WritePreviewDoc = '')

$ErrorActionPreference = 'Stop'
$env:WDB_NO_SYSTEM_CHANGES = '1'
$script:OrganizerPath = (Resolve-Path (Join-Path $PSScriptRoot '..\..\src\engine\start-menu\scripts\Organize-StartMenu.ps1')).Path
$script:RulesFile = (Resolve-Path (Join-Path $PSScriptRoot '..\..\src\engine\start-menu\rules\start-menu-rules.json')).Path
. $script:OrganizerPath
. (Join-Path $PSScriptRoot 'StartMenuFixture.ps1')
Set-StrictMode -Off

$script:Failures = 0
$script:Passed = 0
$script:Work = Join-Path ([IO.Path]::GetTempPath()) ('wdb-smo-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
[void] [IO.Directory]::CreateDirectory($script:Work)
$script:Timings = [ordered]@{}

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

function New-Fx {
    $b = Join-Path $script:Work ([guid]::NewGuid().ToString('N').Substring(0, 8))
    return New-StartMenuFixture $b
}

function Invoke-Org {
    param($Fx, [hashtable] $Extra = @{})
    $p = @{ InputRoot = $Fx.inputRoot; ReportPath = (Join-Path $Fx.base 'Reports'); BackupRoot = (Join-Path $Fx.base 'Backups'); RulesPath = $script:RulesFile }
    foreach ($k in $Extra.Keys) { $p[$k] = $Extra[$k] }
    return Invoke-WsmOrganizer @p
}

function Write-TestConfig {
    param($Fx, [string] $Json)
    $p = Join-Path $Fx.base ('config-' + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.json')
    [IO.File]::WriteAllText($p, $Json)
    return $p
}

function Find-Act {
    param($Rep, [string] $Rel, [string] $Scope = 'machine')
    $a = @($Rep.actions | Where-Object { $_.scope -eq $Scope -and $_.relativePath -eq "Programs\$Rel" })
    if ($a.Count -ne 1) { throw "ASSERT: action for [$Scope] Programs\$Rel not found ($($a.Count))." }
    return $a[0]
}

function Get-RelDest {
    param($Act, $Fx)
    $root = $(if ($Act.scope -eq 'machine') { $Fx.machine } else { $Fx.user })
    if (-not $Act.destination) { return '' }
    return $Act.destination.Substring($root.Length + 1)
}

function Get-FxState {
    param($Fx)
    return @{ machine = (Get-StartMenuTreeState $Fx.machine); user = (Get-StartMenuTreeState $Fx.user); outside = (Get-StartMenuTreeState $Fx.outside) }
}

function Assert-SameState {
    param($A, $B, [string] $What)
    foreach ($k in 'machine', 'user', 'outside') {
        $d = Compare-StartMenuTreeState $A[$k] $B[$k]
        Assert-True ($d.Count -eq 0) "$What ($k): $(@($d | Select-Object -First 6) -join '; ')"
    }
}

function Get-Changes {
    param($Rep)
    return @($Rep.actions | Where-Object { $_.action -in 'remove', 'move', 'rename' })
}

<# The real Start menu folders and WDB's ProgramData folder: count + newest write time (read only). #>
function Get-RealSnapshot {
    $s = @{}
    foreach ($p in @([Environment]::GetFolderPath('CommonStartMenu'), [Environment]::GetFolderPath('StartMenu'))) {
        $items = @(Get-ChildItem -LiteralPath $p -Recurse -Force -ErrorAction SilentlyContinue)
        $s[$p] = "$($items.Count)|$((@($items | ForEach-Object { $_.LastWriteTimeUtc.Ticks }) | Measure-Object -Maximum).Maximum)"
    }
    $wdb = Join-Path $env:ProgramData 'WindowsDeploymentBuilder'
    $s['wdbExists'] = [IO.Directory]::Exists($wdb)
    $s['wdbStartMenu'] = [IO.Directory]::Exists((Join-Path $wdb 'StartMenu'))
    return $s
}

Write-Output 'Start Menu Organizer scenarios (synthetic fixture, temporary roots)'
$script:RealBefore = Get-RealSnapshot

# One shared Flatten preview for the classification scenarios.
$sw = [Diagnostics.Stopwatch]::StartNew()
$script:Fx = New-Fx
$script:Timings.fixtureMs = $sw.ElapsedMilliseconds
$script:FxBefore = Get-FxState $script:Fx
$sw.Restart()
$script:PreviewRun = Invoke-Org $script:Fx @{ Mode = 'Flatten' }
$script:Timings.previewMs = $sw.ElapsedMilliseconds
$script:P = $script:PreviewRun.report
if (-not $script:P -or -not $script:P.Contains('actions')) { Write-Output "Preview failed: $($script:PreviewRun.message) $($script:PreviewRun.detail)"; exit 1 }
$script:Timings.previewInspected = $script:P.counts.inspected

Test-Scenario 'preview changes nothing and writes the report files (JSON, TXT, before/after)' {
    Assert-Equal $script:PreviewRun.exitCode 10 'exit 10 (warnings: unresolved, collision, junction)'
    Assert-True $script:P.preview 'preview flag'
    Assert-SameState $script:FxBefore (Get-FxState $script:Fx) 'preview changed the fixture'
    foreach ($f in 'start-menu-organizer.json', 'start-menu-organizer.txt', 'start-menu-before.json', 'start-menu-before.txt', 'start-menu-after.json', 'start-menu-after.txt') {
        Assert-True (Test-Path -LiteralPath (Join-Path $script:Fx.base "Reports\$f")) "$f written"
    }
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $script:Fx.base 'Backups'))) 'no backup in preview'
    $j = ConvertFrom-Json ([IO.File]::ReadAllText((Join-Path $script:Fx.base 'Reports\start-menu-organizer.json')))
    foreach ($k in 'version', 'mode', 'preview', 'startedUtc', 'durationMs', 'targetUser', 'roots', 'counts', 'actions', 'packagedApps', 'systemProfileTargets', 'collisions', 'backup', 'restore') { Assert-True ($j.PSObject.Properties.Name -contains $k) "report has $k" }
    foreach ($k in 'inspected', 'uninstallers', 'documentation', 'websites', 'promotional', 'duplicates', 'flattened', 'emptyFolders', 'renamed', 'categorized', 'collectionsPreserved', 'protected', 'unresolved', 'systemProfileTargets', 'errors') { Assert-True ($j.counts.PSObject.Properties.Name -contains $k) "counts.$k" }
    Assert-True ($j.durationMs -gt 0) 'duration measured'
    Assert-True ([IO.File]::ReadAllText((Join-Path $script:Fx.base 'Reports\start-menu-organizer.txt')) -match 'PREVIEW \(nothing was changed\)') 'text summary'
    Assert-Equal $j.counts.errors 0 'no errors'
    Assert-True (-not @($script:P.actions | Where-Object { $_.name -eq 'desktop' -or $_.path -like '*desktop.ini' }).Count) 'desktop.ini never an entry'
}

Test-Scenario 'uninstallers: target-based (unins000, uninst, Uninstall.exe, vcd-uninst), msiexec /x, publisher-specific, name plus evidence' {
    foreach ($r in 'qBittorrent\Uninstall qBittorrent.lnk', 'CPUID\CPU-Z\Uninstall CPU-Z.lnk', 'Ubisoft\Ubisoft Connect\Uninstall Ubisoft Connect.lnk', 'Elaborate Bytes\VirtualCloneDrive\Uninstall.lnk',
                     'Total Commander\Uninstall or Repair Total Commander.lnk', 'VeraCrypt\Uninstall VeraCrypt.lnk', 'Mp3tag\Uninstall Mp3tag.lnk', 'BCUninstaller\Uninstall BCUninstaller.lnk') {
        $a = Find-Act $script:P $r
        Assert-Equal "$($a.kind) $($a.action)" 'uninstaller remove' $r
    }
    Assert-Equal (Find-Act $script:P 'VeraCrypt\Uninstall VeraCrypt.lnk').rule 'uninstaller.app:veracrypt' 'VeraCrypt Setup /u via the app rule'
    Assert-Equal (Find-Act $script:P 'Some MSI App\Uninstall Some MSI App.lnk' 'user').rule 'uninstaller.msiexec' 'msiexec /x'
    Assert-Equal (Find-Act $script:P 'Zoom\Uninstall Zoom.lnk' 'user').rule 'uninstaller.name+evidence' 'name + /uninstall'
    Assert-Equal (Find-Act $script:P 'Some MSI App\Some MSI App.lnk' 'user').kind 'app' 'the application stays'
}

Test-Scenario 'Revo Uninstaller, BCUninstaller and Geek Uninstaller are never removed (identity exceptions)' {
    foreach ($r in 'Revo Uninstaller Pro\Revo Uninstaller Pro.lnk', 'BCUninstaller\BCUninstaller.lnk', 'Geek Uninstaller.lnk') {
        $a = Find-Act $script:P $r
        Assert-True ($a.action -ne 'remove') "$r kept ($($a.action))"
        Assert-True ($a.rule -like 'appManagement:*') "$r app-management rule"
    }
    Assert-Equal (Find-Act $script:P 'Revo Uninstaller Pro\Uninstall Revo Uninstaller Pro.lnk').action 'remove' 'Revo''s own uninstaller goes'
    Assert-Equal (Find-Act $script:P 'Revo Uninstaller Pro\Revo Uninstaller Help.lnk').kind 'documentation' 'Revo help is documentation'
}

Test-Scenario 'documentation, readme/license and release notes are removed; help applications stay' {
    $docs = @{
        '7-Zip\7-Zip Help.lnk' = 'documentation'; 'Bulk Rename Utility\Bulk Rename Utility Help File.lnk' = 'documentation'; 'Bulk Rename Utility\Bulk Rename Utility Help File (PDF).lnk' = 'documentation'
        'Advanced IP Scanner\Advanced IP Scanner Manual.lnk' = 'documentation'; 'CMake\CMake Documentation.lnk' = 'documentation'; 'HWiNFO64\HWiNFO Manual.lnk' = 'documentation'
        'ImgBurn\ImgBurn Read Me.lnk' = 'licenseReadme'; 'KeePassXC\KeePassXC Getting Started.lnk' = 'documentation'; 'KeePassXC\KeePassXC User Guide.lnk' = 'documentation'
        'Git\Git FAQs (online).url' = 'documentation'; 'Git\Git Release Notes.lnk' = 'releaseNotes'; 'Python 3.12\Python 3.12 Manuals (64-bit).lnk' = 'documentation'
        'Python 3.12\Python 3.12 Module Docs (64-bit).lnk' = 'documentation'; 'PostgreSQL 16\Documentation\PostgreSQL documentation.url' = 'documentation'; 'PuTTY (64-bit)\PuTTY Manual.lnk' = 'documentation'
        'WinRAR\WinRAR help.lnk' = 'documentation'; 'WinRAR\Console RAR manual.lnk' = 'documentation'; 'WinRAR\What is new in the latest version.lnk' = 'releaseNotes'
        "WinMerge\WinMerge User's Guide.url" = 'documentation'; 'WinMerge\Read Me.lnk' = 'licenseReadme'; 'Elaborate Bytes\VirtualCloneDrive\VirtualCloneDrive Manual.lnk' = 'documentation'
        'XnView MP\XnView MP Help.lnk' = 'documentation'; 'MKVToolNix\MKVToolNix documentation.lnk' = 'documentation'; 'OSFMount\OSFMount Documentation.lnk' = 'documentation'
        'Revo Uninstaller Pro\Revo Uninstaller Help.lnk' = 'documentation'; 'Oracle VirtualBox\License (English).lnk' = 'licenseReadme'; 'VideoLAN\Release Notes.lnk' = 'releaseNotes'
    }
    foreach ($k in $docs.Keys) { $a = Find-Act $script:P $k; Assert-Equal "$($a.kind) $($a.action)" "$($docs[$k]) remove" $k }
    Assert-Equal (Find-Act $script:P 'Accessibility\Magnify.lnk').action 'protect' 'accessibility tool stays'
    Assert-Equal (Find-Act $script:P 'Python 3.12\IDLE (Python 3.12 64-bit).lnk').kind 'app' 'IDLE stays'
}

Test-Scenario 'license/readme and release notes are separate options' {
    $cfg = Write-TestConfig $script:Fx '{ "mode": "Flatten", "options": { "removeLicenseReadme": false, "removeReleaseNotes": false } }'
    $r = (Invoke-Org $script:Fx @{ ConfigPath = $cfg; ReportPath = (Join-Path $script:Fx.base 'Reports-opt') }).report
    Assert-Equal (Find-Act $r 'ImgBurn\ImgBurn Read Me.lnk').action 'keep' 'readme kept'
    Assert-Equal (Find-Act $r 'Git\Git Release Notes.lnk').action 'keep' 'release notes kept'
    Assert-True ((Find-Act $r 'Git\Git Release Notes.lnk').reason -match 'removeReleaseNotes is off') 'reason names the option'
    Assert-Equal (Find-Act $r 'WinRAR\WinRAR help.lnk').action 'remove' 'manuals still removed'
    Assert-Equal (Find-Act $r 'ImgBurn\ImgBurn.lnk').action 'keep' 'ImgBurn folder keeps two shortcuts: no flatten'
}

Test-Scenario 'publisher websites and promotional links are removed' {
    $web = @('FreeCAD 1.0\FreeCAD Website.url', 'Steam\Steam Support Center.url', 'Mp3tag\Mp3tag Website.url', 'Speccy\Speccy Homepage.url', 'VeraCrypt\VeraCrypt Website.url', 'Kodi\Kodi Online.url',
             'MobaXterm\MobaXterm Website.url', 'VideoLAN\VideoLAN Website.url', 'XnView MP\XnView MP Homepage.url', 'Sunshine\LizardByte Support.url', 'Node.js\Node.js website.url', 'PuTTY (64-bit)\PuTTY Web Site.lnk')
    foreach ($w in $web) { $a = Find-Act $script:P $w; Assert-Equal "$($a.kind) $($a.action)" 'website remove' $w }
    foreach ($w in 'FreeCAD 1.0\FreeCAD Wiki.url', 'Mp3tag\Mp3tag Help.url', 'Sunshine\Sunshine Documentation.url', 'Node.js\Node.js documentation.url', 'calibre 64bit - E-book management\User Manual.url') {
        $a = Find-Act $script:P $w; Assert-Equal "$($a.kind) $($a.action)" 'documentation remove' "$w (online documentation)"
    }
    $a = Find-Act $script:P 'calibre 64bit - E-book management\Get Involved.url'
    Assert-Equal "$($a.kind) $($a.action)" 'promotional remove' 'calibre Get Involved'
}

Test-Scenario 'an unknown user URL and an installed web app (PWA) are preserved in place' {
    $u = Find-Act $script:P 'My Bank.url' 'user'
    Assert-Equal "$($u.kind) $($u.action) <$($u.destination)>" 'userUrl keep <>' 'user URL'
    $p = Find-Act $script:P 'Chrome Apps\YouTube.lnk' 'user'
    Assert-Equal "$($p.kind) $($p.action) <$($p.destination)>" 'pwa keep <>' 'PWA'
}

Test-Scenario 'nested publisher\product\app folders flatten to the top of Programs' {
    $map = @{ 'CPUID\CPU-Z\CPU-Z.lnk' = 'Programs\CPU-Z.lnk'; 'CPUID\HWMonitor\HWMonitor.lnk' = 'Programs\HWMonitor.lnk'; 'Ubisoft\Ubisoft Connect\Ubisoft Connect.lnk' = 'Programs\Ubisoft Connect.lnk'
              'Elaborate Bytes\VirtualCloneDrive\Virtual CloneDrive.lnk' = 'Programs\VirtualCloneDrive.lnk' }
    foreach ($k in $map.Keys) { $a = Find-Act $script:P $k; Assert-Equal "$($a.action) $(Get-RelDest $a $script:Fx)" "move $($map[$k])" $k }
    foreach ($f in 'CPUID', 'CPUID\CPU-Z', 'CPUID\HWMonitor', 'Ubisoft', 'Ubisoft\Ubisoft Connect', 'Elaborate Bytes', 'Elaborate Bytes\VirtualCloneDrive') {
        Assert-Equal (Find-Act $script:P $f).kind 'emptyFolder' "$f removed when empty"
    }
    Assert-Equal (Find-Act $script:P 'CPUID\CPU-Z\CPU-Z Edit Config File.lnk').kind 'alternateLaunch' 'CPU-Z Edit Config File (aggressive)'
}

Test-Scenario 'single-application folders flatten (7-Zip, qBittorrent) with their names simplified' {
    $a = Find-Act $script:P '7-Zip\7-Zip File Manager.lnk'
    Assert-Equal "$($a.action) $(Get-RelDest $a $script:Fx)" 'move Programs\7-Zip.lnk' '7-Zip'
    $a = Find-Act $script:P 'qBittorrent\qBittorrent.lnk'
    Assert-Equal "$($a.action) $(Get-RelDest $a $script:Fx)" 'move Programs\qBittorrent.lnk' 'qBittorrent'
    Assert-Equal (Find-Act $script:P '7-Zip').kind 'emptyFolder' '7-Zip folder (only desktop.ini left) removed'
    $a = Find-Act $script:P 'Some Vendor\Vendor Tool.lnk'
    Assert-Equal $a.action 'move' 'vendor tool flattened'
    Assert-True (-not @($script:P.actions | Where-Object { $_.relativePath -eq 'Programs\Some Vendor' }).Count) 'folder with a non-shortcut file stays'
}

Test-Scenario 'duplicates: same target, arguments and working folder (never by name); identical MPC-HC deduplicated' {
    $a = Find-Act $script:P 'Autodesk\Autodesk Access User Interface.lnk'
    Assert-Equal "$($a.kind) $($a.action) $($a.rule)" 'duplicate remove duplicate.sameScope' 'Autodesk Access twin'
    Assert-Equal (Find-Act $script:P 'Autodesk Access\Autodesk Access User Interface.lnk').action 'move' 'one Autodesk Access stays'
    Assert-Equal (Find-Act $script:P 'K-Lite Codec Pack\MPC-HC x64.lnk').kind 'duplicate' 'MPC-HC identical target'
    Assert-Equal (Find-Act $script:P 'K-Lite Codec Pack\MediaInfo.lnk').action 'keep' 'MediaInfo with a different target stays'
    Assert-Equal (Find-Act $script:P 'MediaInfo.lnk').action 'keep' 'root MediaInfo stays'
    Assert-Equal (Find-Act $script:P 'Viber\Viber.lnk' 'user').kind 'duplicate' 'Viber twin in the user scope'
}

Test-Scenario 'shortcuts to the same program with different arguments are all kept' {
    foreach ($r in 'MobaXterm\MobaXterm.lnk', 'MobaXterm\MobaDiff.lnk', 'MobaXterm\MobaTextEditor.lnk', 'Git\Git Bash.lnk', 'Git\Git CMD.lnk') { Assert-Equal (Find-Act $script:P $r).action 'keep' $r }
    Assert-Equal (Find-Act $script:P 'Google Chrome (Profile 2).lnk' 'user').kind 'app' 'Chrome profile 2 is not a duplicate of Chrome'
}

Test-Scenario 'cross-scope duplicates: the all-users shortcut stays, the user copy goes' {
    foreach ($r in 'Discord Inc\Discord.lnk', 'KDE Connect.lnk', 'ImgBurn.lnk', 'WinRAR\WinRAR.lnk') {
        $a = Find-Act $script:P $r 'user'
        Assert-Equal "$($a.kind) $($a.action) $($a.rule)" 'duplicate remove duplicate.crossScope' $r
    }
    Assert-Equal (Find-Act $script:P 'Discord.lnk').action 'keep' 'machine Discord kept'
    Assert-True ((Find-Act $script:P 'ImgBurn\ImgBurn.lnk').action -in 'keep', 'move') 'machine ImgBurn kept'
    Assert-Equal (Find-Act $script:P 'Ollama\Ollama.lnk' 'user').kind 'app' 'user Ollama differs from the SYSTEM-profile one: not a duplicate'
}

Test-Scenario 'multi-tool collections are preserved (PuTTY, Git, LibreOffice, calibre, PostgreSQL, MobaXterm, VeraCrypt, Inkscape, K-Lite, Voicemeeter)' {
    foreach ($r in 'PuTTY (64-bit)\PuTTY.lnk', 'PuTTY (64-bit)\PuTTYgen.lnk', 'PuTTY (64-bit)\Pageant.lnk', 'PuTTY (64-bit)\PSFTP.lnk', 'Git\Git GUI.lnk', 'LibreOffice\LibreOffice Writer.lnk', 'LibreOffice\LibreOffice Math.lnk',
                   'calibre 64bit - E-book management\E-book viewer.lnk', 'calibre 64bit - E-book management\LRF viewer.lnk', 'PostgreSQL 16\pgAdmin 4.lnk', 'PostgreSQL 16\Reload Configuration.lnk',
                   'VeraCrypt\VeraCrypt.lnk', 'VeraCrypt\VeraCryptExpander.lnk', 'Inkscape\Inkview.lnk', 'K-Lite Codec Pack\Codec Tweak Tool.lnk', 'VB Audio\Voicemeeter\Voicemeeter.lnk') {
        $a = Find-Act $script:P $r
        Assert-Equal $a.action 'keep' $r
        Assert-True $a.collection "$r is in a collection"
    }
    Assert-Equal (Find-Act $script:P 'LibreOffice\LibreOffice (Safe Mode).lnk').kind 'alternateLaunch' 'LibreOffice Safe Mode (aggressive)'
    $c = Find-Act $script:P 'calibre 64bit - E-book management\calibre 64bit - E-book management.lnk'
    Assert-Equal "$($c.action) $(Get-RelDest $c $script:Fx)" 'rename Programs\calibre 64bit - E-book management\calibre.lnk' 'calibre launcher renamed inside its collection'
    Assert-True ($script:P.counts.collectionsPreserved -ge 10) "collections counted ($($script:P.counts.collectionsPreserved))"
}

Test-Scenario 'Python versions stay separate (3.12 and 3.14); manuals and module docs go' {
    $map = @{ 'Python 3.12\Python 3.12 (64-bit).lnk' = 'Programs\Python 3.12\Python 3.12.lnk'; 'Python 3.12\IDLE (Python 3.12 64-bit).lnk' = 'Programs\Python 3.12\IDLE (Python 3.12).lnk'
              'Python 3.14\Python 3.14 (64-bit).lnk' = 'Programs\Python 3.14\Python 3.14.lnk'; 'Python 3.14\IDLE (Python 3.14 64-bit).lnk' = 'Programs\Python 3.14\IDLE (Python 3.14).lnk' }
    foreach ($k in $map.Keys) { $a = Find-Act $script:P $k; Assert-Equal "$($a.action) $(Get-RelDest $a $script:Fx)" "rename $($map[$k])" $k }
    Assert-Equal (Find-Act $script:P 'Python 3.14\Python 3.14 Manuals (64-bit).url').action 'remove' '3.14 online manuals'
    Assert-Equal (Find-Act $script:P 'Python 3.14\Python 3.14 Module Docs (64-bit).lnk').action 'remove' '3.14 module docs'
}

Test-Scenario 'architecture labels: removed when unique (Krita, REAPER, Total Commander, MPC-HC), kept when they distinguish (Voicemeeter, ODBC, PowerShell)' {
    $a = Find-Act $script:P 'Krita (x64)\Krita (x64).lnk'; Assert-Equal (Get-RelDest $a $script:Fx) 'Programs\Krita.lnk' 'Krita'
    $a = Find-Act $script:P 'REAPER (x64)\REAPER (x64).lnk'; Assert-Equal (Get-RelDest $a $script:Fx) 'Programs\REAPER.lnk' 'REAPER'
    $a = Find-Act $script:P 'Total Commander\Total Commander 64 bit.lnk'; Assert-Equal (Get-RelDest $a $script:Fx) 'Programs\Total Commander.lnk' 'Total Commander'
    $a = Find-Act $script:P ("HWiNFO64\HWiNFO$([char] 0x00AE) 64.lnk"); Assert-Equal (Get-RelDest $a $script:Fx) 'Programs\HWiNFO.lnk' 'HWiNFO (trademark and 64 removed by rule)'
    $a = Find-Act $script:P 'Image Writer\Win32DiskImager.lnk'; Assert-Equal (Get-RelDest $a $script:Fx) 'Programs\Win32 Disk Imager.lnk' 'Win32 Disk Imager'
    $a = Find-Act $script:P 'HandBrake\HandBrake 1.8.2.lnk'; Assert-Equal (Get-RelDest $a $script:Fx) 'Programs\HandBrake.lnk' 'redundant version suffix'
    Assert-Equal (Find-Act $script:P 'VB Audio\Voicemeeter\Voicemeeter x64.lnk').action 'keep' 'Voicemeeter x64 keeps its label (an x86 twin exists)'
    Assert-Equal (Find-Act $script:P 'Administrative Tools\ODBC Data Sources (64-bit).lnk').action 'protect' 'ODBC 64-bit'
    Assert-Equal (Find-Act $script:P 'Windows PowerShell\Windows PowerShell (x86).lnk' 'user').action 'protect' 'PowerShell x86'
    Assert-Equal (Find-Act $script:P 'FreeCAD 1.0\FreeCAD 1.0.lnk').newName 'FreeCAD 1.0' 'two-part versions are kept'
}

Test-Scenario 'protected: Windows folders, Startup, WDB shortcuts, pinned Edge, File Explorer; localized names' {
    foreach ($r in 'Accessibility\Narrator.lnk', 'Accessories\Remote Desktop Connection.lnk', 'Administrative Tools\Event Viewer.lnk', 'Windows Deployment Builder\WDB Deployment Status.lnk',
                   'Windows Deployment Builder\WDB Start Menu Organizer.lnk', 'WDB Report.lnk', 'Microsoft Edge.lnk', 'Startup\Machine Startup Helper.lnk') {
        $a = Find-Act $script:P $r
        Assert-Equal "$($a.action) <$($a.destination)>" 'protect <>' $r
    }
    foreach ($r in 'File Explorer.lnk', 'System Tools\Command Prompt.lnk', 'System Tools\Control Panel.lnk', 'Windows PowerShell\Windows PowerShell.lnk', 'Startup\User Startup App.lnk') { Assert-Equal (Find-Act $script:P $r 'user').action 'protect' $r }
    Assert-Equal (Find-Act $script:P 'Startup\User Startup App.lnk' 'user').kind 'startup' 'Startup is its own scope'
    Assert-Equal (Find-Act $script:P 'System Tools\Control Panel.lnk' 'user').targetExists 'shell' 'shell namespace target'
    $l = Find-Act $script:P 'Localized Tool x64.lnk'
    Assert-Equal "$($l.action) <$($l.destination)>" 'keep <>' 'desktop.ini-localized shortcut is not renamed'
    Assert-True (-not @($script:P.actions | Where-Object { $_.relativePath -like 'Programs\Accessibility*' -and $_.type -eq 'folder' }).Count) 'protected folders never removed'
}

Test-Scenario 'unresolved, advertised and SYSTEM-profile targets; outside-Programs shortcuts reported only' {
    $o = Find-Act $script:P 'Old Tool\Old Tool.lnk'
    Assert-Equal "$($o.kind) $($o.action) <$($o.destination)>" 'unresolved keep <>' 'unresolved kept in place'
    Assert-Equal $script:P.counts.unresolved 1 'one unresolved'
    Assert-Equal (Find-Act $script:P 'Advertised\Advertised Tool.lnk').targetExists 'advertised' 'MSI advertised target recognised'
    $s = Find-Act $script:P 'Ollama.lnk'
    Assert-Equal "$($s.kind) $($s.action)" 'systemProfileTarget keep' 'SYSTEM-profile target flagged'
    Assert-Equal @($script:P.systemProfileTargets).Count 1 'listed separately'
    Assert-True ($script:P.systemProfileTargets[0].target -like '*\config\systemprofile\*') 'target reported as is'
    $x = @($script:P.actions | Where-Object { $_.relativePath -eq 'Stray Shortcut.lnk' })
    Assert-Equal "$($x[0].kind) $($x[0].action)" 'outsidePrograms skip' 'Start menu root outside Programs: report only'
}

Test-Scenario 'aggressive alternate launch modes: each classified explicitly; SUPERAntiSpyware alternate start kept' {
    foreach ($r in 'VideoLAN\VLC media player skinned.lnk', 'VideoLAN\VLC media player - reset preferences and cache files.lnk', 'REAPER (x64)\REAPER (x64) (reset configuration to factory defaults).lnk',
                   'REAPER (x64)\REAPER (x64) (create new project).lnk', 'REAPER (x64)\REAPER (x64) (ReWire slave mode).lnk', 'REAPER (x64)\REAPER (x64) (show audio configuration on startup).lnk',
                   'BleachBit\BleachBit (Debugging terminal).lnk', 'Playnite\Playnite (Safe Mode).lnk', 'SABnzbd\SABnzbd - SafeMode.lnk', 'ScummVM\ScummVM (console).lnk', 'PeaZip\Add to archive.lnk',
                   'PeaZip\Extract here.lnk', 'TreeSize Free\TreeSize Free (Administrator).lnk', 'ONLYOFFICE\ONLYOFFICE Document.lnk', 'ONLYOFFICE\ONLYOFFICE Spreadsheet.lnk', 'ONLYOFFICE\ONLYOFFICE Presentation.lnk',
                   'Node.js\Install Additional Tools for Node.js.lnk', 'CPUID\CPU-Z\CPU-Z Edit Config File.lnk') {
        $a = Find-Act $script:P $r
        Assert-Equal "$($a.kind) $($a.action)" 'alternateLaunch remove' $r
        Assert-True ($a.rule -like 'variant:*' -and $a.reason) "$r has its rule and reason"
    }
    Assert-Equal "$((Find-Act $script:P 'Viber\Viber Compatibility Mode.lnk' 'user').kind)" 'alternateLaunch' 'Viber compatibility mode'
    $s = Find-Act $script:P 'SUPERAntiSpyware\SUPERAntiSpyware (Alternate Start).lnk'
    Assert-Equal "$($s.action) $($s.rule)" 'keep variant:superantispyware-alternate' 'kept on purpose'
    Assert-Equal (Find-Act $script:P 'Node.js\Node.js command prompt.lnk').action 'keep' 'Node.js command prompt stays'
    $cfg = Write-TestConfig $script:Fx '{ "mode": "Flatten", "options": { "aggressiveCleanup": false } }'
    $r = (Invoke-Org $script:Fx @{ ConfigPath = $cfg; ReportPath = (Join-Path $script:Fx.base 'Reports-ag') }).report
    Assert-Equal (Find-Act $r 'VideoLAN\VLC media player skinned.lnk').action 'keep' 'aggressive off keeps VLC skinned'
    Assert-Equal $r.counts.alternateLaunch 0 'nothing alternate removed'
}

Test-Scenario 'publisher prefixes removed through identity (never the first word); Edge, Earth and Teams keep theirs' {
    $map = @{ 'Google Chrome.lnk' = 'Chrome'; 'Google Drive.lnk' = 'Drive'; 'Mozilla Firefox.lnk' = 'Firefox'; 'Mozilla Thunderbird.lnk' = 'Thunderbird'; 'Microsoft Word.lnk' = 'Word'; 'Microsoft Excel.lnk' = 'Excel'
              'Microsoft PowerPoint.lnk' = 'PowerPoint'; 'Adobe Acrobat Reader.lnk' = 'Acrobat Reader'; 'Adobe Creative Cloud.lnk' = 'Creative Cloud'; 'TechPowerUp GPU-Z.lnk' = 'GPU-Z'; 'Oracle VirtualBox\Oracle VirtualBox.lnk' = 'VirtualBox' }
    foreach ($k in $map.Keys) { Assert-Equal (Find-Act $script:P $k).newName $map[$k] $k }
    foreach ($k in @{ 'Google Chrome Canary.lnk' = 'Chrome Canary'; 'Google Quick Share.lnk' = 'Quick Share'; 'Google Chrome (Profile 2).lnk' = 'Chrome (Profile 2)' }.GetEnumerator()) { Assert-Equal (Find-Act $script:P $k.Key 'user').newName $k.Value $k.Key }
    Assert-Equal (Find-Act $script:P 'Google Earth Pro.lnk').action 'keep' 'Google Earth Pro keeps its name'
    Assert-Equal (Find-Act $script:P 'Microsoft Edge.lnk').action 'protect' 'Edge stays Microsoft Edge (pinned)'
    Assert-Equal (Find-Act $script:P 'Some Vendor\Vendor Tool.lnk').newName 'Vendor Tool' 'unknown publisher: no prefix stripped'
}

Test-Scenario 'web .lnk read from its item list; folder links and context-less helpers stay in their folders' {
    $w = Find-Act $script:P 'Total Commander\Total Commander Website.lnk'
    Assert-Equal "$($w.kind) $($w.action) $($w.target)" 'website remove https://www.ghisler.com/' 'URL of a .lnk with an empty TargetPath'
    $w = Find-Act $script:P 'PuTTY (64-bit)\PuTTY Web Site.lnk'
    Assert-Equal "$($w.kind) $($w.action) $($w.rule)" 'website remove website.host:putty' '.lnk to website.url: the URL is read from the .url file'
    $f = Find-Act $script:P 'ScummVM\Saved Games\Saved Games.lnk'
    Assert-Equal "$($f.kind) $($f.action) <$($f.destination)>" 'folderLink keep <>' 'shortcut to a folder'
    Assert-Equal (Find-Act $script:P 'ScummVM\ScummVM.lnk').action 'keep' 'ScummVM stays with its saved games'
    $g = Find-Act $script:P 'Retro Racer [GOG.com]\Tools\Graphic Mode Setup.lnk'
    Assert-Equal "$($g.action) <$($g.destination)> $($g.rule)" 'keep <> flatten.context' 'a helper without context is not flattened'
    Assert-True ($g.reason -match 'lose its context') 'reason'
    Assert-Equal (Find-Act $script:P 'Retro Racer [GOG.com]\Documents\Support.url').kind 'website' 'GOG support link'
    Assert-Equal (Find-Act $script:P 'Retro Racer [GOG.com]\Documents\Manual.lnk').kind 'documentation' 'game manual'
    Assert-Equal (Find-Act $script:P 'Retro Racer [GOG.com]\Documents').kind 'emptyFolder' 'Documents folder removed'
    Assert-True (-not @($script:P.actions | Where-Object { $_.relativePath -eq 'Programs\Retro Racer [GOG.com]' }).Count) 'game folder stays'
}

Test-Scenario 'review regressions: advertised shortcuts are never duplicates; uninstall managers stay; user bookmarks in their own folders stay' {
    foreach ($r in 'Contoso Suite\Contoso Editor.lnk', 'Contoso Suite\Contoso Viewer.lnk') {
        $a = Find-Act $script:P $r
        Assert-Equal "$($a.kind) $($a.action) $($a.targetExists)" 'app keep advertised' "$r (shared MSI product icon is not a target)"
    }
    foreach ($r in 'IObit Uninstaller\IObit Uninstaller.lnk', 'HiBit Uninstaller.lnk', 'Wise Program Uninstaller\Wise Program Uninstaller.lnk') {
        $a = Find-Act $script:P $r
        Assert-True ($a.kind -eq 'app' -and $a.action -ne 'remove' -and $a.rule -like 'appManagement:*') "$r kept ($($a.kind) $($a.action) $($a.rule))"
    }
    $a = Find-Act $script:P 'Acme Uninstaller.lnk'
    Assert-Equal "$($a.kind) $($a.action)" 'app keep' 'a name ending in the noun Uninstaller never counts'
    foreach ($r in 'Dev links\MDN Web Docs.url', 'Dev links\Stack Overflow.url', 'Social\My Discord Server.url') {
        $a = Find-Act $script:P $r 'user'
        Assert-Equal "$($a.kind) $($a.action)" 'userUrl keep' "$r is a user bookmark"
    }
}

Test-Scenario 'naming collision: the original name is kept and the collision reported' {
    $a = Find-Act $script:P 'Audacity\Audacity.lnk'
    Assert-Equal "$($a.action) <$($a.destination)>" 'keep <>' 'Audacity stays in its folder'
    Assert-True (@($script:P.collisions | Where-Object { $_.path -like '*Audacity\Audacity.lnk' }).Count -eq 1) 'collision reported'
    Assert-Equal (Find-Act $script:P 'Audacity.lnk').action 'keep' 'the existing root Audacity untouched'
}

Test-Scenario 'packaged apps are listed with the folder limitation; junctions are skipped and reported' {
    Assert-Equal $script:P.packagedApps.count 3 'three packaged apps'
    Assert-True ($script:P.packagedApps.note -match 'cannot be placed in folders') 'limitation'
    Assert-Equal @($script:P.reparsePoints).Count 1 'junction reported'
    Assert-Equal $script:P.reparsePoints[0].relativePath 'Programs\Linked Apps' 'junction path'
    Assert-True (-not @($script:P.actions | Where-Object { $_.path -like '*Linked Apps*' -or $_.path -like "$($script:Fx.outside)*" }).Count) 'nothing behind the junction inventoried'
}

Test-Scenario 'apply: backup first (bytes, SHA-256, manifest), changes as planned, junction target and Startup untouched' {
    $fx = New-Fx
    try {
        $before = Get-FxState $fx
        $plan = (Invoke-Org $fx @{ Mode = 'Flatten'; ReportPath = (Join-Path $fx.base 'R0') }).report
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $run = Invoke-Org $fx @{ Mode = 'Flatten'; Apply = $true }
        $script:Timings.fixtureApplyMs = $sw.ElapsedMilliseconds
        $r = $run.report
        Assert-Equal $run.exitCode 10 "exit ($($run.message))"
        Assert-True (-not $r.preview) 'apply'
        Assert-Equal (@(Get-Changes $r).Count) (@(Get-Changes $plan).Count) 'same plan as the preview'
        Assert-Equal $r.counts.errors 0 'no errors'
        Assert-True (-not @($r.actions | Where-Object { $_.result -eq 'failed' }).Count) 'nothing failed'
        foreach ($a in @($r.actions | Where-Object { $_.action -in 'remove', 'move', 'rename' })) {
            $want = @{ remove = 'removed'; move = 'moved'; rename = 'renamed' }[$a.action]
            Assert-Equal $a.result $want "stable result string for $($a.relativePath)"
        }
        $m = ConvertFrom-Json ([IO.File]::ReadAllText($r.backup.manifest))
        Assert-Equal $m.status 'applied' 'manifest applied'
        Assert-Equal @($m.files).Count @($r.actions | Where-Object { $_.type -ne 'folder' -and $_.action -in 'remove', 'move', 'rename' }).Count 'every affected shortcut backed up'
        foreach ($f in @($m.files)) {
            Assert-True ([IO.File]::Exists($f.backupPath)) "backup copy $($f.relativePath)"
            Assert-Equal (Get-WsmHash $f.backupPath) $f.sha256 "backup hash $($f.relativePath)"
            Assert-True ($f.backupPath.StartsWith((Join-Path $fx.base 'Backups'))) 'backup under the temporary BackupRoot'
            foreach ($k in 'originalPath', 'scope', 'backupPath', 'sha256', 'proposedAction', 'appliedAction', 'newPath', 'result', 'error') { Assert-True ($f.PSObject.Properties.Name -contains $k) "manifest field $k" }
        }
        Assert-True (@($m.folders | Where-Object { $_.relativePath -eq 'Programs\7-Zip' -and $_.desktopIniBackup }).Count -eq 1) '7-Zip desktop.ini backed up'
        Assert-True (@($m.structure).Count -gt 50) 'folder structure recorded'
        Assert-True ([IO.File]::Exists((Join-Path $fx.machinePrograms '7-Zip.lnk'))) '7-Zip flattened'
        Assert-True (-not [IO.Directory]::Exists((Join-Path $fx.machinePrograms '7-Zip'))) '7-Zip folder removed'
        Assert-True (-not [IO.Directory]::Exists((Join-Path $fx.machinePrograms 'CPUID'))) 'CPUID removed'
        Assert-True ([IO.File]::Exists((Join-Path $fx.machinePrograms 'Old Tool\Old Tool.lnk'))) 'unresolved untouched'
        Assert-True ([IO.File]::Exists((Join-Path $fx.machinePrograms 'Microsoft Edge.lnk'))) 'pinned Edge in place'
        $after = Get-FxState $fx
        Assert-True ((Compare-StartMenuTreeState $before.outside $after.outside).Count -eq 0) 'junction target untouched'
        Assert-True ([IO.File]::Exists((Join-Path $fx.outside 'Uninstall Outside.lnk'))) 'uninstaller behind the junction untouched'
        foreach ($k in @($before.machine.Keys | Where-Object { $_ -like '\Programs\Startup*' -or $_ -like '\Programs\Accessibility*' -or $_ -like '\Programs\Windows Deployment Builder*' -or $_ -like '\Stray*' -or $_ -eq '\Programs\Ollama.lnk' -or $_ -eq '\Programs\desktop.ini' })) {
            Assert-Equal $after.machine[$k] $before.machine[$k] "protected $k unchanged"
        }
        foreach ($k in @($before.user.Keys | Where-Object { $_ -like '\Programs\Startup*' })) { Assert-Equal $after.user[$k] $before.user[$k] "user Startup $k unchanged" }
        # Renames change only the file name: target, arguments, working folder and icon are identical.
        $orig = Read-WsmShortcutFile (Join-Path $script:Fx.machinePrograms 'REAPER (x64)\REAPER (x64).lnk')
        $moved = Read-WsmShortcutFile (Join-Path $fx.machinePrograms 'REAPER.lnk')
        foreach ($k in 'arguments', 'workingDirectory', 'icon', 'description') { Assert-Equal $moved[$k] $orig[$k] "REAPER $k unchanged" }
        Assert-Equal ($moved.target -replace [regex]::Escape($fx.base), '') ($orig.target -replace [regex]::Escape($script:Fx.base), '') 'REAPER target unchanged'
        Assert-True ($r.restore.command -match '-Restore -BackupId') 'restore command reported'
        Assert-True ([IO.File]::ReadAllText((Join-Path $fx.base 'Reports\start-menu-organizer.txt')) -match [regex]::Escape($r.backup.path)) 'text names the backup'
    } finally { Remove-StartMenuFixture $fx.base }
}

Test-Scenario 'restore puts byte-identical originals back; a second apply is a no-op; restore never overwrites an unrelated file' {
    $fx = New-Fx
    try {
        $before = Get-FxState $fx
        $r1 = (Invoke-Org $fx @{ Mode = 'Flatten'; Apply = $true }).report
        $mid = Get-FxState $fx
        $run2 = Invoke-Org $fx @{ Mode = 'Flatten'; Apply = $true; ReportPath = (Join-Path $fx.base 'R2') }
        Assert-Equal @(Get-Changes $run2.report).Count 0 'second apply: no actions'
        Assert-True ($null -eq $run2.report.backup) 'second apply: no backup needed'
        Assert-SameState $mid (Get-FxState $fx) 'second apply changed something'
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $rs = Invoke-Org $fx @{ Restore = $true; BackupId = $r1.backup.id; ReportPath = (Join-Path $fx.base 'R3') }
        $script:Timings.fixtureRestoreMs = $sw.ElapsedMilliseconds
        Assert-Equal $rs.exitCode 0 "restore exit ($($rs.message))"
        Assert-SameState $before (Get-FxState $fx) 'restore is not byte-identical'
        Assert-True ($rs.report.restored -gt 100) "restored count ($($rs.report.restored))"
        Assert-True ([IO.File]::Exists((Join-Path $fx.base 'R3\start-menu-organizer-restore.json'))) 'restore report'
        $rs2 = Invoke-Org $fx @{ Restore = $true; ReportPath = (Join-Path $fx.base 'R4') }
        Assert-Equal $rs2.exitCode 0 'restore again (latest backup): idempotent'
        Assert-Equal $rs2.report.restored 0 'nothing to restore twice'
        Assert-SameState $before (Get-FxState $fx) 'second restore changed something'
        # Apply again, put an unrelated file where a removed shortcut was: restore keeps it and reports the collision.
        $r5 = (Invoke-Org $fx @{ Mode = 'Flatten'; Apply = $true; ReportPath = (Join-Path $fx.base 'R5') }).report
        $p = Join-Path $fx.machinePrograms 'qBittorrent.lnk'
        $orig = Join-Path $fx.machinePrograms 'qBittorrent\qBittorrent.lnk'
        [void] [IO.Directory]::CreateDirectory((Split-Path $orig))
        [IO.File]::WriteAllText($orig, 'unrelated newer file')
        $rs3 = Invoke-Org $fx @{ Restore = $true; BackupId = $r5.backup.id; ReportPath = (Join-Path $fx.base 'R6') }
        Assert-Equal $rs3.exitCode 10 'collision is a warning'
        Assert-Equal ([IO.File]::ReadAllText($orig)) 'unrelated newer file' 'unrelated file not overwritten'
        Assert-True ([IO.File]::Exists($p)) 'the organized copy is kept when the original place is taken'
        Assert-True (@($rs3.report.collisions | Where-Object { $_.path -eq $orig }).Count -eq 1) 'collision reported'
    } finally { Remove-StartMenuFixture $fx.base }
}

Test-Scenario 'backup failure (BackupRoot is a file): exit 20 and nothing changed' {
    $fx = New-Fx
    try {
        $before = Get-FxState $fx
        $blocker = Join-Path $fx.base 'blocker.txt'
        [IO.File]::WriteAllText($blocker, 'not a folder')
        $run = Invoke-Org $fx @{ Mode = 'Flatten'; Apply = $true; BackupRoot = $blocker }
        Assert-Equal $run.exitCode 20 'refused'
        Assert-True ($run.message -match 'Backup failed, nothing was changed') "message ($($run.message))"
        Assert-SameState $before (Get-FxState $fx) 'a failed backup changed the Start menu'
        Assert-Equal $run.report.status 'refused' 'refusal report'
    } finally { Remove-StartMenuFixture $fx.base }
}

Test-Scenario 'running as SYSTEM: refused without -TargetUser; SYSTEM''s own Start menu never organized' {
    function Get-WsmCurrentIdentity { return @{ sid = 'S-1-5-18'; name = 'NT AUTHORITY\SYSTEM'; isSystem = $true } }
    $before = Get-FxState $script:Fx
    $r = Invoke-Org $script:Fx @{ Mode = 'Flatten'; Apply = $true; ReportPath = (Join-Path $script:Fx.base 'Rsys') }
    Assert-Equal $r.exitCode 20 'refused'
    Assert-True ($r.message -match 'requires -TargetUser') $r.message
    Assert-Equal $r.report.status 'refused' 'the refusal is reported in -ReportPath'
    Assert-True ([IO.File]::Exists((Join-Path $script:Fx.base 'Rsys\start-menu-organizer.json'))) 'refusal report file'
    foreach ($t in 'S-1-5-18', 'NT AUTHORITY\SYSTEM', 'SYSTEM', 'S-1-5-19') {
        Assert-Equal (Invoke-Org $script:Fx @{ TargetUser = $t; ReportPath = (Join-Path $script:Fx.base 'Rsys') }).exitCode 20 "-TargetUser $t refused"
    }
    $ok = Invoke-Org $script:Fx @{ TargetUser = 'S-1-5-21-1000000000-2000000000-3000000000-1001'; Mode = 'Flatten'; ReportPath = (Join-Path $script:Fx.base 'Rsys2') }
    Assert-Equal $ok.exitCode 10 "SYSTEM with a target user previews ($($ok.message))"
    Assert-Equal $ok.report.targetUser.sid 'S-1-5-21-1000000000-2000000000-3000000000-1001' 'target user recorded'
    Assert-SameState $before (Get-FxState $script:Fx) 'refusal changed something'
}

Test-Scenario 'path traversal rejected: helper, configuration folder names, a tampered backup manifest, output inside a Start menu' {
    $root = 'C:\Fixture\Start Menu\Programs'
    Assert-True (Test-WsmInsideRoot 'C:\Fixture\Start Menu\Programs\A\b.lnk' $root) 'inside'
    Assert-True (-not (Test-WsmInsideRoot 'C:\Fixture\Start Menu\Programs\..\..\evil.lnk' $root)) '..'
    Assert-True (-not (Test-WsmInsideRoot 'C:\Fixture\Start Menu\Programs\A\..\..\x.lnk' $root)) 'nested ..'
    Assert-True (-not (Test-WsmInsideRoot 'C:\Fixture\Start Menu\ProgramsEvil\x.lnk' $root)) 'prefix trick'
    Assert-True (-not (Test-WsmInsideRoot '\\?\C:\Fixture\Start Menu\Programs\x.lnk' $root)) 'device prefix'
    Assert-True (-not (Test-WsmInsideRoot 'C:\Fixture\Start Menu\Programs\x.lnk:ads' $root)) 'alternate data stream'
    Assert-True (-not (Test-WsmInsideRoot 'D:\Fixture\Start Menu\Programs\x.lnk' $root)) 'other drive'
    $fx = New-Fx
    try {
        $cfg = Write-TestConfig $fx '{ "mode": "Categorize", "categories": { "utilities": "..\\..\\Escape", "office": "Off*ce" }, "sortPrefix": "../" }'
        $r = (Invoke-Org $fx @{ ConfigPath = $cfg; Apply = $true }).report
        Assert-True (@($r.warnings | Where-Object { $_ -match 'not a valid folder name' }).Count -ge 1) 'invalid category names reported'
        Assert-True (@($r.warnings | Where-Object { $_ -match 'sortPrefix' }).Count -eq 1) 'invalid prefix reported'
        Assert-True (-not [IO.Directory]::Exists((Join-Path $fx.base 'Escape'))) 'nothing escaped the root'
        Assert-True (-not [IO.Directory]::Exists((Join-Path $fx.inputRoot 'Machine\Escape'))) 'nothing escaped Programs'
        Assert-True ([IO.Directory]::Exists((Join-Path $fx.machinePrograms 'Utilities'))) 'default folder name used'
        # A tampered manifest that points outside the Start menu: rejected, nothing written there.
        $mPath = $r.backup.manifest
        $text = [IO.File]::ReadAllText($mPath)
        $evil = Join-Path $fx.base 'evil.lnk'
        $m = ConvertFrom-Json $text
        $m.files[0].originalPath = (Join-Path $fx.machinePrograms '..\..\..\evil.lnk')
        $m.files[1].originalPath = $evil
        [IO.File]::WriteAllText($mPath, ($m | ConvertTo-Json -Depth 10))
        $rs = Invoke-Org $fx @{ Restore = $true; ReportPath = (Join-Path $fx.base 'Rr') }
        Assert-Equal $rs.exitCode 20 'restore with rejected entries reports errors'
        Assert-True (@($rs.report.errors | Where-Object { $_ -match 'permitted' }).Count -ge 2) "rejections ($(@($rs.report.errors) -join '; '))"
        Assert-True (-not [IO.File]::Exists($evil)) 'nothing written outside'
        Assert-True (-not [IO.File]::Exists((Join-Path $fx.base 'evil.lnk'))) 'nothing written by the .. path'
        # Output folders inside a Start menu root are refused.
        Assert-Equal (Invoke-Org $fx @{ ReportPath = (Join-Path $fx.machinePrograms 'Reports') }).exitCode 20 'report inside Programs refused'
        Assert-Equal (Invoke-Org $fx @{ Apply = $true; BackupRoot = (Join-Path $fx.user 'Backups') }).exitCode 20 'backup inside the user Start menu refused'
        Assert-True (-not [IO.Directory]::Exists((Join-Path $fx.machinePrograms 'Reports'))) 'no report folder created inside Programs'
        Assert-Equal (Invoke-Org $fx @{ Restore = $true; BackupId = '..\..\x'; ReportPath = (Join-Path $fx.base 'Rr') }).exitCode 20 'traversal in -BackupId refused'
    } finally { Remove-StartMenuFixture $fx.base }
}

Test-Scenario 'Categorize with the catalog: category folders (sort prefix), root apps, collections at the root, no empty categories, idempotent' {
    $fx = New-Fx
    try {
        $cfg = Write-TestConfig $fx @'
{ "schemaVersion": 1, "mode": "Categorize", "sortPrefix": "!",
  "categories": { "utilities": "Utilities", "security": "Security", "networking": "Networking", "office": "Office", "games": "Games" },
  "rootApps": ["chrome", "firefox"],
  "catalog": [
    { "id": "pia", "displayName": "Private Internet Access", "publisher": "Private Internet Access", "packageIdentifier": "PrivateInternetAccess.PrivateInternetAccess", "category": "security", "detectNames": ["Private Internet Access"] },
    { "id": "nomachine", "displayName": "NoMachine", "publisher": "NoMachine S.a.r.l.", "packageIdentifier": "NoMachine.NoMachine", "category": "networking", "detectNames": ["NoMachine"] },
    { "id": "7zip", "displayName": "7-Zip", "publisher": "Igor Pavlov", "packageIdentifier": "7zip.7zip", "category": "utilities", "detectNames": ["7-Zip"] },
    { "id": "vendortool", "displayName": "Vendor Tool", "publisher": "Some Vendor", "packageIdentifier": "SomeVendor.VendorTool", "category": "office", "detectNames": ["Vendor Tool"] },
    { "id": "chrome", "displayName": "Google Chrome", "publisher": "Google LLC", "packageIdentifier": "Google.Chrome", "category": "applications", "detectNames": ["Google Chrome"] }
  ] }
'@
        $pv = (Invoke-Org $fx @{ ConfigPath = $cfg; ReportPath = (Join-Path $fx.base 'Rp') }).report
        Assert-Equal $pv.mode 'Categorize' 'mode from the configuration'
        $a = Find-Act $pv 'Private Internet Access\Private Internet Access.lnk'
        Assert-Equal "$(Get-RelDest $a $fx) $($a.wingetId)" 'Programs\!Security\Private Internet Access.lnk PrivateInternetAccess.PrivateInternetAccess' 'PIA -> Security (catalog), WinGet id reported'
        Assert-Equal (Get-RelDest (Find-Act $pv 'NoMachine\NoMachine.lnk') $fx) 'Programs\!Networking\NoMachine.lnk' 'NoMachine -> Networking'
        Assert-Equal (Get-RelDest (Find-Act $pv '7-Zip\7-Zip File Manager.lnk') $fx) 'Programs\!Utilities\7-Zip.lnk' '7-Zip -> Utilities'
        Assert-Equal (Get-RelDest (Find-Act $pv 'Some Vendor\Vendor Tool.lnk') $fx) 'Programs\!Office\Vendor Tool.lnk' 'catalog category wins over unknown'
        Assert-Equal (Get-RelDest (Find-Act $pv 'Steam\Steam.lnk') $fx) 'Programs\!Games\Steam.lnk' 'rule category without catalog'
        Assert-Equal (Get-RelDest (Find-Act $pv 'Google Chrome.lnk') $fx) 'Programs\Chrome.lnk' 'root app stays at the root (renamed)'
        Assert-Equal (Find-Act $pv 'PuTTY (64-bit)\PuTTY.lnk').action 'keep' 'collections stay at the top level'
        Assert-Equal (Find-Act $pv 'Microsoft Edge.lnk').action 'protect' 'Edge stays'
        Assert-True ((Find-Act $pv 'Ollama\Ollama.lnk' 'user').destination -like "$($fx.user)*") 'user shortcuts stay in the user scope'
        Assert-True ($pv.counts.categorized -gt 20) "categorized count ($($pv.counts.categorized))"
        $ap = Invoke-Org $fx @{ ConfigPath = $cfg; Apply = $true }
        Assert-Equal $ap.report.counts.errors 0 'no errors'
        foreach ($d in @(Get-ChildItem -LiteralPath $fx.machinePrograms -Directory -Force | Where-Object { $_.Name -like '!*' })) {
            Assert-True (@(Get-ChildItem -LiteralPath $d.FullName -File -Force).Count -ge 1) "category $($d.Name) not empty"
        }
        Assert-True (-not [IO.Directory]::Exists((Join-Path $fx.machinePrograms '!Hardware')) -or @(Get-ChildItem (Join-Path $fx.machinePrograms '!Hardware')).Count) 'no empty category'
        $again = Invoke-Org $fx @{ ConfigPath = $cfg; Apply = $true; ReportPath = (Join-Path $fx.base 'Ra') }
        Assert-Equal @(Get-Changes $again.report).Count 0 "categorize twice: no actions ($(@(Get-Changes $again.report | ForEach-Object { $_.relativePath }) -join ', '))"
        Assert-Equal @(Get-ChildItem -LiteralPath $fx.machinePrograms -Directory -Force | Where-Object { $_.Name -like '!Utilities*' }).Count 1 'no duplicate category folders'
    } finally { Remove-StartMenuFixture $fx.base }
}

Test-Scenario 'publisher grouping: publisher folders, prefixes dropped inside them, idempotent' {
    $fx = New-Fx
    try {
        $cfg = Write-TestConfig $fx '{ "mode": "Categorize", "grouping": "publisher" }'
        $pv = (Invoke-Org $fx @{ ConfigPath = $cfg; ReportPath = (Join-Path $fx.base 'Rp') }).report
        Assert-Equal (Get-RelDest (Find-Act $pv 'Google Chrome.lnk') $fx) 'Programs\Google\Chrome.lnk' 'Google\Chrome'
        Assert-Equal (Get-RelDest (Find-Act $pv 'Google Drive.lnk') $fx) 'Programs\Google\Drive.lnk' 'Google\Drive'
        Assert-Equal (Get-RelDest (Find-Act $pv 'Google Earth Pro.lnk') $fx) 'Programs\Google\Google Earth Pro.lnk' 'Earth keeps its name'
        Assert-Equal (Get-RelDest (Find-Act $pv 'Microsoft Word.lnk') $fx) 'Programs\Microsoft\Word.lnk' 'Microsoft\Word'
        Assert-Equal (Get-RelDest (Find-Act $pv 'CPUID\CPU-Z\CPU-Z.lnk') $fx) 'Programs\CPUID\CPU-Z.lnk' 'CPUID\CPU-Z'
        Assert-Equal (Find-Act $pv 'Microsoft Edge.lnk').action 'protect' 'Edge stays pinned at the root'
        Assert-Equal (Get-RelDest (Find-Act $pv 'Geek Uninstaller.lnk') $fx) '' 'single-publisher app stays at the root'
        [void] (Invoke-Org $fx @{ ConfigPath = $cfg; Apply = $true })
        Assert-True ([IO.File]::Exists((Join-Path $fx.machinePrograms 'Google\Chrome.lnk'))) 'applied'
        $again = Invoke-Org $fx @{ ConfigPath = $cfg; Apply = $true; ReportPath = (Join-Path $fx.base 'Ra') }
        Assert-Equal @(Get-Changes $again.report).Count 0 "publisher grouping twice: no actions ($(@(Get-Changes $again.report | ForEach-Object { $_.relativePath }) -join ', '))"
    } finally { Remove-StartMenuFixture $fx.base }
}

Test-Scenario 'modes and options act independently: CleanOnly keeps the structure; every option off changes nothing; one option alone' {
    $r = (Invoke-Org $script:Fx @{ Mode = 'CleanOnly'; ReportPath = (Join-Path $script:Fx.base 'Rc') }).report
    Assert-Equal @($r.actions | Where-Object { $_.action -eq 'move' }).Count 0 'CleanOnly moves nothing'
    Assert-True (@($r.actions | Where-Object { $_.action -eq 'remove' -and $_.type -ne 'folder' }).Count -gt 50) 'CleanOnly removes'
    $none = Write-TestConfig $script:Fx ('{ "mode": "Flatten", "options": { ' + ((@((Get-WsmOptionDefaults).Keys) | ForEach-Object { "`"$_`": false" }) -join ', ') + ' } }')
    $r = (Invoke-Org $script:Fx @{ ConfigPath = $none; ReportPath = (Join-Path $script:Fx.base 'Rn') }).report
    Assert-Equal @(Get-Changes $r).Count 0 "every option off: no change ($(@(Get-Changes $r | Select-Object -First 3 | ForEach-Object { $_.relativePath }) -join ', '))"
    $one = Write-TestConfig $script:Fx ('{ "mode": "CleanOnly", "options": { ' + ((@((Get-WsmOptionDefaults).Keys) | ForEach-Object { "`"$_`": $(if ($_ -eq 'removeUninstallers') { 'true' } else { 'false' })" }) -join ', ') + ' } }')
    $r = (Invoke-Org $script:Fx @{ ConfigPath = $one; ReportPath = (Join-Path $script:Fx.base 'R1') }).report
    $ch = @(Get-Changes $r)
    Assert-True ($ch.Count -gt 10) 'uninstallers removed'
    Assert-Equal @($ch | Where-Object { $_.kind -ne 'uninstaller' }).Count 0 'only uninstallers'
    Assert-Equal $r.counts.uninstallers $ch.Count 'counted'
    $nocfg = (Invoke-Org $script:Fx @{ ReportPath = (Join-Path $script:Fx.base 'Rd') }).report
    Assert-Equal $nocfg.mode 'CleanOnly' 'no configuration: CleanOnly'
    $mo = (Invoke-Org $script:Fx @{ Mode = 'Flatten'; MachineOnly = $true; ReportPath = (Join-Path $script:Fx.base 'Rm') }).report
    Assert-True (@($mo.actions).Count -gt 100 -and -not @($mo.actions | Where-Object { $_.scope -ne 'machine' }).Count) '-MachineOnly'
    $uo = (Invoke-Org $script:Fx @{ Mode = 'Flatten'; UserOnly = $true; ReportPath = (Join-Path $script:Fx.base 'Ru') }).report
    Assert-True (@($uo.actions).Count -gt 10 -and -not @($uo.actions | Where-Object { $_.scope -ne 'user' }).Count) '-UserOnly'
    Assert-Equal (Find-Act $uo 'Discord Inc\Discord.lnk' 'user').kind 'app' 'without the machine scope there is no cross-scope duplicate'
}

Test-Scenario 'Categorize with a website-shaped configuration (catalog keys, "! " prefix, extra fields): idempotent, fallback shortcuts stay in their category' {
    $fx = New-Fx
    try {
        $opts = ((@((Get-WsmOptionDefaults).Keys) | ForEach-Object { "`"$_`": true" }) -join ', ')
        $cfg = Write-TestConfig $fx (@'
{ "schemaVersion": 1, "organizerVersion": "1.0.0", "mode": "Categorize", "options": { OPTIONS },
  "grouping": "category", "sortPrefix": "! ",
  "categories": { "applications": "Applications", "communication": "Communication", "development": "Development", "games": "Games",
                  "graphics": "Graphics & Design", "hardware": "Hardware", "media": "Media", "networking": "Networking", "office": "Office",
                  "security": "Security", "storage": "Storage & Backup", "utilities": "Utilities" },
  "rootApps": ["chrome", "7zip", "sumatrapdf"],
  "backupRoot": "C:\\ProgramData\\WindowsDeploymentBuilder\\StartMenu\\Backups",
  "reportRoot": "C:\\ProgramData\\WindowsDeploymentBuilder\\reports\\start-menu",
  "catalog": [
    { "id": "chrome", "displayName": "Google Chrome", "publisher": "Google LLC", "packageIdentifier": "Google.Chrome", "category": "applications", "detectNames": [] },
    { "id": "edge", "displayName": "Microsoft Edge", "publisher": "Microsoft Corporation", "packageIdentifier": "Microsoft.Edge", "category": "applications", "detectNames": [] },
    { "id": "7zip", "displayName": "7-Zip", "publisher": "Igor Pavlov", "packageIdentifier": "7zip.7zip", "category": "utilities", "detectNames": [] },
    { "id": "ollama", "displayName": "Ollama", "publisher": "Ollama", "packageIdentifier": "Ollama.Ollama", "category": "applications", "detectNames": [] },
    { "id": "krita", "displayName": "Krita", "publisher": "Krita Foundation", "packageIdentifier": "KDE.Krita", "category": "graphics", "detectNames": [] },
    { "id": "imgburn", "displayName": "ImgBurn", "publisher": "LIGHTNING UK!", "packageIdentifier": "LIGHTNINGUK.ImgBurn", "category": "storage", "detectNames": [] },
    { "id": "pia", "displayName": "Private Internet Access", "publisher": "Private Internet Access", "packageIdentifier": "PrivateInternetAccess.PrivateInternetAccess", "category": "security", "detectNames": [] }
  ] }
'@).Replace('OPTIONS', $opts)
        $ap = Invoke-Org $fx @{ ConfigPath = $cfg; Apply = $true }
        Assert-Equal $ap.report.counts.errors 0 "no errors ($($ap.message))"
        foreach ($p in '! Applications\Some MSI App.lnk', '! Applications\Ollama.lnk') { Assert-True ([IO.File]::Exists((Join-Path $fx.userPrograms $p))) "user $p" }
        foreach ($p in '! Graphics & Design\Krita.lnk', '! Storage & Backup\ImgBurn.lnk', '! Security\Private Internet Access.lnk', '7-Zip.lnk', 'Chrome.lnk') { Assert-True ([IO.File]::Exists((Join-Path $fx.machinePrograms $p))) "machine $p" }
        $mid = Get-FxState $fx
        $again = Invoke-Org $fx @{ ConfigPath = $cfg; Apply = $true; ReportPath = (Join-Path $fx.base 'R2') }
        Assert-Equal @(Get-Changes $again.report).Count 0 "second apply: no actions ($(@(Get-Changes $again.report | ForEach-Object { "$($_.relativePath) -> $($_.destination) [$($_.reason)]" }) -join '; '))"
        Assert-True ($null -eq $again.report.backup) 'second apply: no backup'
        Assert-SameState $mid (Get-FxState $fx) 'second apply changed something'
        $msi = Find-Act $again.report '! Applications\Some MSI App.lnk' 'user'
        Assert-Equal "$($msi.categorySource) $($msi.action)" 'fallback keep' 'fallback guess stays in its configured category folder'
        Assert-True (-not $msi.appId -and -not (Find-Act $again.report '! Applications\Some MSI App.lnk' 'user').collection) 'no identity borrowed from category-folder siblings'
        $rs = Invoke-Org $fx @{ Restore = $true; All = $true; ReportPath = (Join-Path $fx.base 'R3') }
        Assert-Equal $rs.exitCode 0 "restore -All ($($rs.message))"
    } finally { Remove-StartMenuFixture $fx.base }
}

Test-Scenario 'restore chain: no-change Apply makes no backup; Restore -All undoes every Apply newest first; a shortcut added in between is kept' {
    $fx = New-Fx
    try {
        $before = Get-FxState $fx
        $bk = Join-Path $fx.base 'Backups'
        $r1 = (Invoke-Org $fx @{ Mode = 'Flatten'; Apply = $true; ReportPath = (Join-Path $fx.base 'R1') }).report
        Assert-True ($r1.restore.originalLayoutCommand -match '-Restore -All') 'original-layout command reported'
        # The user installs something after the first run.
        $t = Join-Path $fx.targets 'Program Files\New Tool\newtool.exe'
        [void] [IO.Directory]::CreateDirectory((Split-Path $t)); [IO.File]::WriteAllText($t, 'x')
        New-SmfShortcut (Join-Path $fx.userPrograms 'New Tool\New Tool.lnk') $t
        $added = Get-StartMenuTreeState $fx.user
        $r2 = (Invoke-Org $fx @{ Mode = 'Flatten'; Apply = $true; ReportPath = (Join-Path $fx.base 'R2') }).report
        Assert-Equal (Get-RelDest (Find-Act $r2 'New Tool\New Tool.lnk' 'user') $fx) 'Programs\New Tool.lnk' 'second run flattens the new tool'
        Assert-True ($r2.backup -and $r2.backup.id -ne $r1.backup.id) 'second run with changes: a second backup'
        $r3 = (Invoke-Org $fx @{ Mode = 'Flatten'; Apply = $true; ReportPath = (Join-Path $fx.base 'R3') }).report
        Assert-True ($null -eq $r3.backup) 'an Apply that changes nothing creates no backup'
        Assert-Equal @(Get-ChildItem -LiteralPath $bk -Directory).Count 2 'two backups'
        $rs = Invoke-Org $fx @{ Restore = $true; All = $true; ReportPath = (Join-Path $fx.base 'R4') }
        Assert-Equal $rs.exitCode 0 "restore -All ($($rs.message))"
        Assert-Equal (@($rs.report.backups | ForEach-Object { $_.id }) -join ',') "$($r2.backup.id),$($r1.backup.id)" 'newest first'
        $after = Get-FxState $fx
        foreach ($k in 'machine', 'outside') { Assert-Equal (Compare-StartMenuTreeState $before[$k] $after[$k]).Count 0 "$k back to the original" }
        $expected = @{} + $before.user
        foreach ($k in '\Programs\New Tool', '\Programs\New Tool\New Tool.lnk') { $expected[$k] = $added[$k] }
        $d = Compare-StartMenuTreeState $expected $after.user
        Assert-True ($d.Count -eq 0) "user: original plus the new shortcut where it was added ($(@($d | Select-Object -First 5) -join '; '))"
        foreach ($m in @(Get-ChildItem -LiteralPath $bk -Recurse -Filter 'backup-manifest.json')) { Assert-Equal (ConvertFrom-Json ([IO.File]::ReadAllText($m.FullName))).status 'restored' "$($m.Directory.Name) marked restored" }
        $rs2 = Invoke-Org $fx @{ Restore = $true; ReportPath = (Join-Path $fx.base 'R5') }
        Assert-Equal "$($rs2.exitCode) $($rs2.report.restored)" '0 0' 'nothing left to restore'
        Assert-True ($rs2.report.note -match 'Nothing to restore') 'note'
        Assert-SameState $after (Get-FxState $fx) 'a restore with nothing to do changed something'
        # Undo stack: Apply twice (second run changes the new tool again), then -Restore undoes only the last run.
        $a1 = (Invoke-Org $fx @{ Mode = 'Flatten'; Apply = $true; ReportPath = (Join-Path $fx.base 'R6') }).report
        $s1 = Get-FxState $fx
        $a2 = (Invoke-Org $fx @{ Mode = 'Categorize'; Apply = $true; ReportPath = (Join-Path $fx.base 'R7') }).report
        Assert-True ($a2.backup) 'categorize after flatten changes something'
        $u = Invoke-Org $fx @{ Restore = $true; ReportPath = (Join-Path $fx.base 'R8') }
        Assert-Equal $u.report.backupId $a2.backup.id 'single -Restore = the last change'
        Assert-SameState $s1 (Get-FxState $fx) 'undo of the last run'
    } finally { Remove-StartMenuFixture $fx.base }
}

Test-Scenario 'shared backup root: backups of another Start menu are skipped by -Restore and -Restore -All, never an error' {
    $fx = New-Fx
    $other = Join-Path $script:Work ('other-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
    try {
        $bk = Join-Path $fx.base 'Backups'
        $before = Get-FxState $fx
        $ra = (Invoke-Org $fx @{ Mode = 'Flatten'; Apply = $true; ReportPath = (Join-Path $fx.base 'R1') }).report
        $ofx = New-StartMenuLargeFixture $other 3
        $rb = Invoke-WsmOrganizer -InputRoot $ofx.inputRoot -ReportPath (Join-Path $other 'R') -BackupRoot $bk -RulesPath $script:RulesFile -Mode Flatten -Apply
        Assert-True ($rb.report.backup -and $rb.report.backup.id -gt $ra.backup.id) 'the other Start menu made the newest backup'
        $rs = Invoke-Org $fx @{ Restore = $true; ReportPath = (Join-Path $fx.base 'R2') }
        Assert-Equal $rs.exitCode 0 "restore skips the other Start menu's backup ($($rs.message))"
        Assert-Equal $rs.report.backupId $ra.backup.id 'this Start menu''s backup restored'
        Assert-Equal $rs.report.skippedOtherStartMenus 1 'other backup skipped and counted'
        Assert-SameState $before (Get-FxState $fx) 'restored'
        $rs2 = Invoke-Org $fx @{ Restore = $true; All = $true; ReportPath = (Join-Path $fx.base 'R3') }
        Assert-Equal "$($rs2.exitCode) $($rs2.report.restored)" '0 0' '-All with only foreign backups left: nothing to do, no error'
        $ro = Invoke-WsmOrganizer -InputRoot $ofx.inputRoot -ReportPath (Join-Path $other 'R2') -BackupRoot $bk -RulesPath $script:RulesFile -Restore -All
        Assert-Equal "$($ro.exitCode) $($ro.report.backupId)" "0 $($rb.report.backup.id)" 'the other Start menu restores its own backup'
        Assert-Equal (Invoke-Org $fx @{ Restore = $true; BackupId = $rb.report.backup.id; ReportPath = (Join-Path $fx.base 'R4') }).exitCode 20 'an explicit foreign -BackupId is refused'
    } finally { Remove-StartMenuFixture $fx.base; Remove-StartMenuFixture $other }
}

Test-Scenario 'backup trust: ACL check (owner and writers), skipped for -InputRoot fixtures and non-elevated runs' {
    $tmp = Join-Path $script:Work ('acl-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
    [void] [IO.Directory]::CreateDirectory($tmp)
    try {
        Assert-True ((Test-WsmTrustedAcl $tmp) -match 'owned by|writable by') 'a folder owned and writable by a standard user is not trusted'
        Assert-Equal (Test-WsmTrustedAcl $env:SystemRoot) '' 'the Windows folder (TrustedInstaller, administrators) is trusted'
        Assert-True ((Test-WsmBackupTrust @{ inputRoot = ''; elevated = $true; backupRoot = $tmp } $tmp) -match 'Backup not trusted') 'a real elevated restore refuses it'
        Assert-Equal (Test-WsmBackupTrust @{ inputRoot = $tmp; elevated = $true; backupRoot = $tmp } $tmp) '' 'fixture runs (-InputRoot) skip the check'
        Assert-Equal (Test-WsmBackupTrust @{ inputRoot = ''; elevated = $false; backupRoot = $tmp } $tmp) '' 'non-elevated runs skip the check'
    } finally { Remove-StartMenuFixture $tmp }
}

Test-Scenario 'large Start menu (~500 generated shortcuts): one inventory, one plan; apply and restore timed' {
    $b = Join-Path $script:Work 'large'
    try {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $fx = New-StartMenuLargeFixture $b 100
        $script:Timings.largeFixtureMs = $sw.ElapsedMilliseconds
        $before = @{ machine = (Get-StartMenuTreeState $fx.machine); user = (Get-StartMenuTreeState $fx.user) }
        $args0 = @{ InputRoot = $fx.inputRoot; ReportPath = (Join-Path $b 'R'); BackupRoot = (Join-Path $b 'B'); RulesPath = $script:RulesFile; Mode = 'Flatten' }
        $sw.Restart(); $pv = Invoke-WsmOrganizer @args0; $script:Timings.largePreviewMs = $sw.ElapsedMilliseconds
        $script:Timings.largeInventoryMs = $pv.timings.inventoryMs; $script:Timings.largePlanMs = $pv.timings.planMs
        Assert-Equal $pv.report.counts.inspected 500 'inspected'
        Assert-Equal $pv.report.counts.uninstallers 100 'uninstallers'
        Assert-Equal $pv.report.counts.documentation 100 'help files'
        Assert-Equal $pv.report.counts.websites 100 'websites'
        Assert-Equal $pv.report.counts.renamed 100 'x64 labels removed'
        $sw.Restart(); $ap = Invoke-WsmOrganizer @args0 -Apply; $script:Timings.largeApplyMs = $sw.ElapsedMilliseconds
        Assert-Equal $ap.report.counts.errors 0 'apply without errors'
        $sw.Restart(); $rs = Invoke-WsmOrganizer -InputRoot $fx.inputRoot -ReportPath (Join-Path $b 'R') -BackupRoot (Join-Path $b 'B') -RulesPath $script:RulesFile -Restore; $script:Timings.largeRestoreMs = $sw.ElapsedMilliseconds
        Assert-Equal $rs.exitCode 0 'restore'
        foreach ($k in 'machine', 'user') { Assert-Equal (Compare-StartMenuTreeState $before[$k] (Get-StartMenuTreeState $fx[$k])).Count 0 "large $k restored byte-identical" }
        Assert-True ($script:Timings.largePreviewMs -lt 60000) "preview under 60 s ($($script:Timings.largePreviewMs) ms)"
    } finally { Remove-StartMenuFixture $b }
}

Test-Scenario 'after deployment 6: read as SYSTEM, a per-user shortcut that WScript.Shell resolves into the SYSTEM profile is read from the path stored in the link (organizer and inventory)' {
    $dir = Join-Path $script:Work ('lnk-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
    $exe = Join-Path $dir 'Users\Alex\AppData\Local\Discord\Discord.exe'
    [void] [IO.Directory]::CreateDirectory((Split-Path -Parent $exe))
    [IO.File]::WriteAllText($exe, 'MZ')
    $lnk = Join-Path $dir 'Discord.lnk'
    $sh = New-Object -ComObject WScript.Shell
    $l = $sh.CreateShortcut($lnk); $l.TargetPath = $exe; $l.Save()
    $bytes = [IO.File]::ReadAllBytes($lnk)
    Assert-Equal (Get-WsmLinkInfoPath $bytes) $exe 'the absolute path stored in the link (LinkInfo)'
    $own = Read-WsmShortcutFile $lnk
    Assert-Equal "$($own.target) $($own.targetSource)" "$exe shell" 'read as the user: the shell target, unchanged'
    # Simulated SYSTEM reader: the item ID list resolves against SYSTEM's own profile.
    $sysTarget = 'C:\WINDOWS\system32\config\systemprofile\AppData\Local\Discord\Discord.exe'
    $fake = New-Object PSObject
    $fake | Add-Member -MemberType ScriptMethod -Name CreateShortcut -Value { param($p) [pscustomobject]@{ TargetPath = $sysTarget; Arguments = ''; WorkingDirectory = ''; IconLocation = ''; Description = '' } }
    $saved = $script:WsmShell
    $script:WsmShell = $fake
    try { $asSystem = Read-WsmShortcutFile $lnk } finally { $script:WsmShell = $saved }
    Assert-Equal "$($asSystem.target) $($asSystem.targetSource)" "$exe linkInfo" 'read as SYSTEM: the stored path, not the SYSTEM profile'
    Assert-Equal (Get-WsmLinkInfoPath ([byte[]] @(1, 2, 3))) '' 'not a shell link: nothing'
    # A link whose stored path is itself in SYSTEM's profile stays a SYSTEM-profile target (fixture Ollama: see the scenario above).
    # The inventory (DeploymentInventory.ps1, also run as SYSTEM) parses the link the same way.
    $inv = (Resolve-Path (Join-Path $PSScriptRoot '..\..\src\engine\deployment\scripts\DeploymentInventory.ps1')).Path
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($inv, [ref] $null, [ref] $null)
    $fn = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-WdiLinkInfoPath' }, $true)
    Assert-True $fn 'the inventory has the same reader'
    . ([scriptblock]::Create($fn.Extent.Text))
    Assert-Equal (Get-WdiLinkInfoPath $bytes) $exe 'inventory: the stored path'
}

Test-Scenario 'the script runs standalone: exit codes 10 (preview warnings) and 20 (refused); -WhatIf changes nothing; functions only when dot-sourced' {
    $fx = New-Fx
    try {
        $before = Get-FxState $fx
        $out = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $script:OrganizerPath -Mode Flatten -InputRoot $fx.inputRoot -ReportPath (Join-Path $fx.base 'Rx') 2>&1
        Assert-Equal $LASTEXITCODE 10 "preview exit ($out)"
        Assert-True ("$out" -match 'preview') 'summary line'
        $out = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $script:OrganizerPath -Apply -WhatIf -Mode Flatten -InputRoot $fx.inputRoot -ReportPath (Join-Path $fx.base 'Ry') -BackupRoot (Join-Path $fx.base 'By') 2>&1
        Assert-Equal $LASTEXITCODE 10 "-WhatIf exit ($out)"
        Assert-SameState $before (Get-FxState $fx) '-WhatIf changed something'
        Assert-True (-not [IO.Directory]::Exists((Join-Path $fx.base 'By'))) '-WhatIf made no backup'
        $out = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $script:OrganizerPath -Apply -Mode Flatten -ReportPath (Join-Path $fx.base 'Rz') -BackupRoot (Join-Path $fx.base 'Bz') 2>&1
        Assert-Equal $LASTEXITCODE 20 "WDB_NO_SYSTEM_CHANGES without -InputRoot refused ($out)"
        $dot = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command ". '$($script:OrganizerPath)'; [bool] (Get-Command Invoke-WsmOrganizer -ErrorAction SilentlyContinue); 'end'" 2>&1
        Assert-Equal ("$dot" -replace '\s+', ' ').Trim() 'True end' 'dot-sourcing defines functions and runs nothing'
        Assert-SameState $before (Get-FxState $fx) 'standalone runs changed something'
    } finally { Remove-StartMenuFixture $fx.base }
}

Test-Scenario 'safety: nothing outside the temporary roots was written (real Start menus, ProgramData\WindowsDeploymentBuilder)' {
    $after = Get-RealSnapshot
    foreach ($k in $script:RealBefore.Keys) { Assert-Equal $after[$k] $script:RealBefore[$k] "real $k unchanged" }
    if (-not $script:RealBefore['wdbExists']) { Assert-True (-not $after['wdbExists']) 'ProgramData\WindowsDeploymentBuilder not created' }
    Assert-Equal $env:WDB_NO_SYSTEM_CHANGES '1' 'second line of defence set'
    Assert-True ((Get-Command Get-WsmCommonStartMenuPath).ScriptBlock.File -eq $script:OrganizerPath) 'real adapters exist but were never reached (InputRoot mode)'
}

if ($WritePreviewDoc) {
    [IO.File]::WriteAllText($WritePreviewDoc, (Format-StartMenuFixturePreview $script:P $script:Fx.inputRoot), (New-Object Text.UTF8Encoding($false)))
    Write-Output "Fixture preview written to $WritePreviewDoc"
}

Remove-StartMenuFixture $script:Fx.base
Remove-StartMenuFixture $script:Work
Write-Output ''
Write-Output ('Timings (ms): ' + (($script:Timings.Keys | ForEach-Object { "$_=$($script:Timings[$_])" }) -join ', '))
Write-Output "StartMenu: $script:Passed passed, $script:Failures failed."
if ($script:Failures) { exit 1 }
exit 0
