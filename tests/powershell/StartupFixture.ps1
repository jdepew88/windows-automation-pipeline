#Requires -Version 5.1
<#
    Synthetic, sanitized simulated computer for the Startup Application Cleanup tests.

    New-StartupComputer returns a hashtable in the -Simulation format of Invoke-StartupCleanup.ps1
    (registry, offline hives, Startup-folder files, packaged startup tasks, logon scheduled tasks,
    installed programs, Windows Security Center, users and the running identity). Save-StartupComputer
    writes it as JSON. NOTHING here touches the real registry or the real Startup folders: the entries
    only exist in the JSON file.

    The entries are modelled on the applications the owner named for the fifth deployment (the real
    startup inventory is not on the development computer); paths, users and SIDs are invented.
#>

$script:SfSid = 'S-1-5-21-1111111111-2222222222-3333333333-1001'
$script:SfUser = 'WDBTEST\Owner'
$script:SfProfile = 'C:\Users\Owner'
$script:SfApprovedSub = 'Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved'
$script:SfEnabledHex = '020000000000000000000000'
$script:SfOldDisabledHex = '0300000000D1F2A3B4C5D601'
$script:SfSad = 'Local Settings\Software\Microsoft\Windows\CurrentVersion\AppModel\SystemAppData'

function Get-SfKeys {
    $u = "HKU\$script:SfSid"
    return @{
        mRun = 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Run'
        m32Run = 'HKLM\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'
        mRunOnce = 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce'
        mPolicy = 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\Explorer\Run'
        mApproved = "HKLM\$script:SfApprovedSub"
        uRun = "$u\Software\Microsoft\Windows\CurrentVersion\Run"
        uRunOnce = "$u\Software\Microsoft\Windows\CurrentVersion\RunOnce"
        uApproved = "$u\$script:SfApprovedSub"
        uSad = "HKU\$($script:SfSid)_Classes\$script:SfSad"
        uninstall = 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
        userStartup = "$script:SfProfile\AppData\Roaming\Microsoft\Windows\Start Menu\Programs\Startup"
        commonStartup = 'C:\ProgramData\Microsoft\Windows\Start Menu\Programs\StartUp'
    }
}

function Add-SfValue {
    param($C, [string] $Key, [string] $Name, [string] $Type, $Data)
    $reg = $C['registry']
    if (-not $reg.Contains($Key)) { $reg[$Key] = @{} }
    $reg[$Key][$Name] = @{ type = $Type; data = $Data }
}

function Add-SfShortcut {
    param($C, [string] $Path, [string] $Target, [string] $Arguments = '')
    $bytes = [Text.Encoding]::ASCII.GetBytes("L`0`0`0 synthetic shortcut -> $Target $Arguments")
    $C['files'][$Path] = @{ target = $Target; arguments = $Arguments; bytes = [Convert]::ToBase64String($bytes) }
}

function Add-SfTask {
    param($C, [string] $Path, [string] $Name, [string] $Action, [bool] $Logon = $true, [bool] $Enabled = $true)
    $C['tasks'] = @($C['tasks']) + @(@{ path = $Path; name = $Name; action = $Action; author = 'fixture'; enabled = $Enabled; logon = $Logon })
}

<#
    The default computer: SYSTEM (elevated) runs the cleanup for WDBTEST\Owner, whose hive is loaded.
    Expected classification of every entry: see the tables in StartupCleanup.Tests.ps1.
#>
function New-StartupComputer {
    $k = Get-SfKeys
    $C = @{
        identity = @{ sid = 'S-1-5-18'; name = 'NT AUTHORITY\SYSTEM'; isSystem = $true; elevated = $true }
        users = @(@{ sid = $script:SfSid; name = $script:SfUser; profile = $script:SfProfile; hiveLoaded = $true; loadFails = $false; classesLoadFails = $false })
        paths = @{ commonStartup = $k.commonStartup }
        registry = @{}; offlineHives = @{}; files = @{}; publishers = @{}; tasks = @(); failWrites = @(); log = @()
        securityCenter = @('Bitdefender Antivirus Free', 'Windows Defender')
    }
    # HKLM Run (64-bit)
    Add-SfValue $C $k.mRun 'SecurityHealth' 'ExpandString' '%windir%\system32\SecurityHealthSystray.exe'
    Add-SfValue $C $k.mRun 'RtkAudUService' 'String' '"C:\Windows\System32\DriverStore\FileRepository\realtekservice.inf_amd64_0123\RtkAudUService64.exe" -background'
    Add-SfValue $C $k.mRun 'SynTPEnh' 'ExpandString' '%ProgramFiles%\Synaptics\SynTP\SynTPEnh.exe'
    Add-SfValue $C $k.mRun 'Discord' 'String' '"C:\Program Files\Discord\Update.exe" --processStart Discord.exe'
    Add-SfValue $C $k.mRun 'Bitdefender Agent' 'String' '"C:\Program Files\Bitdefender\Bitdefender Security App\bdagent.exe"'
    Add-SfValue $C $k.mRun 'AvastUI.exe' 'String' '"C:\Program Files\Avast Software\Avast\AvastUI.exe" /nogui'
    Add-SfValue $C $k.mRun 'SUPERAntiSpyware' 'String' 'C:\Program Files\SUPERAntiSpyware\SUPERAntiSpyware.exe'
    Add-SfValue $C $k.mRun 'Corsair iCUE5 Software' 'String' '"C:\Program Files\Corsair\Corsair iCUE5 Software\iCUE Launcher.exe" --autorun'
    Add-SfValue $C $k.mRun 'Adobe Creative Cloud' 'String' '"C:\Program Files\Adobe\Adobe Creative Cloud\ACC\Creative Cloud.exe" --showwindow=false --onOSstartup=true'
    Add-SfValue $C $k.mRun 'CCXProcess' 'String' '"C:\Program Files\Adobe\Adobe Creative Cloud Experience\CCXProcess.exe"'
    Add-SfValue $C $k.mRun 'Autodesk Access' 'String' '"C:\Program Files\Autodesk\Autodesk Access\UI\AdskAccessUIHost.exe" --silent'
    Add-SfValue $C $k.mRun 'VMware User Process' 'String' '"C:\Program Files\VMware\VMware Tools\vmtoolsd.exe" -n vmusr'
    Add-SfValue $C $k.mRun 'WDB Recovery Notice' 'String' '"C:\ProgramData\WindowsDeploymentBuilder\Recovery\Notice.exe"'
    Add-SfValue $C $k.mRun 'ContosoAgent' 'String' 'C:\Program Files\Contoso\agent.exe /tray'
    Add-SfValue $C "$($k.mApproved)\Run" 'SecurityHealth' 'Binary' $script:SfEnabledHex
    # HKLM WOW6432Node Run (Run32)
    Add-SfValue $C $k.m32Run 'AdobeAAMUpdater-1.0' 'String' '"C:\Program Files (x86)\Common Files\Adobe\OOBE\PDApp\UWA\UpdaterStartupUtility.exe"'
    Add-SfValue $C $k.m32Run 'AdobeGCInvoker-1.0' 'String' '"C:\Program Files (x86)\Common Files\Adobe\AdobeGCClient\AGCInvokerUtility.exe"'
    Add-SfValue $C $k.m32Run 'TeamsMachineInstaller' 'ExpandString' '%ProgramFiles%\Teams Installer\Teams.exe --checkInstall --source=default'
    Add-SfValue $C $k.m32Run 'iTunesHelper' 'String' '"C:\Program Files\iTunes\iTunesHelper.exe"'
    Add-SfValue $C $k.m32Run 'Dropbox' 'String' '"C:\Program Files (x86)\Dropbox\Client\Dropbox.exe" /systemstartup'
    Add-SfValue $C "$($k.mApproved)\Run32" 'iTunesHelper' 'Binary' $script:SfEnabledHex
    # RunOnce and policy Run: reported only
    Add-SfValue $C $k.mRunOnce 'ContosoFinishSetup' 'String' '"C:\Windows\Temp\contoso-finish.exe" /quiet'
    Add-SfValue $C $k.mPolicy 'CorpPolicyAgent' 'String' '"C:\Program Files\Corp\policyagent.exe"'
    # User Run
    $uRun = @(
        @('Discord', '"C:\Users\Owner\AppData\Local\Discord\Update.exe" --processStart Discord.exe'),
        @('Steam', '"C:\Program Files (x86)\Steam\steam.exe" -silent'),
        @('EpicGamesLauncher', '"C:\Program Files (x86)\Epic Games\Launcher\Portal\Binaries\Win64\EpicGamesLauncher.exe" -silent'),
        @('GogGalaxy', '"C:\Program Files (x86)\GOG Galaxy\GalaxyClient.exe" /launchViaAutostart'),
        @('EADM', '"C:\Program Files\Electronic Arts\EA Desktop\EA Desktop\EADesktop.exe"'),
        @('Ubisoft Connect', '"C:\Program Files (x86)\Ubisoft\Ubisoft Game Launcher\UbisoftConnect.exe"'),
        @('Box', '"C:\Program Files\Box\Box\Box.exe"'),
        @('GoogleDriveFS', '"C:\Program Files\Google\Drive File Stream\97.0.1.0\GoogleDriveFS.exe" --startup_mode'),
        @('OneDrive', '"C:\Program Files\Microsoft OneDrive\OneDrive.exe" /background'),
        @('KeePassXC', '"C:\Program Files\KeePassXC\KeePassXC.exe"'),
        @('1Password', '"C:\Users\Owner\AppData\Local\1Password\app\8\1Password.exe" --silent'),
        @('CiscoSpark', '"C:\Users\Owner\AppData\Local\CiscoSparkLauncher\CiscoCollabHost.exe" /minimized'),
        @('Zoom', '"C:\Users\Owner\AppData\Roaming\Zoom\bin\Zoom.exe" --autostart'),
        @('com.squirrel.Teams.Teams', 'C:\Users\Owner\AppData\Local\Microsoft\Teams\Update.exe --processStart "Teams.exe" --process-start-args "--profile=AAD --system-initiated"'),
        @('UniGetUI', '"C:\Users\Owner\AppData\Local\Programs\UniGetUI\UniGetUI.exe" --daemon'),
        @('Docker Desktop', 'C:\Program Files\Docker\Docker\Docker Desktop.exe -Autostart'),
        @('Spotify', '"C:\Users\Owner\AppData\Roaming\Spotify\Spotify.exe" --autostart --minimized'),
        @('com.squirrel.slack.slack', '"C:\Users\Owner\AppData\Local\slack\slack.exe" --process-start-args --startup'),
        @('LGHUB', '"C:\Program Files\LGHUB\lghub.exe" --background'),
        @('MicrosoftEdgeAutoLaunch_0F1E2D3C', '"C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe" --no-startup-window --win-session-start'),
        @('KDE Connect', '"C:\Program Files\KDE Connect\bin\kdeconnect-indicator.exe"'),
        @('ContosoChat', '"C:\Users\Owner\AppData\Local\ContosoChat\ContosoChat.exe" --hidden'),
        @('RetroTool', '"C:\Tools\RetroTool\RetroTool.exe"'),
        @('WindowsDeploymentBuilder Report', '"C:\ProgramData\WindowsDeploymentBuilder\Tools\ShowReport.exe"')
    )
    foreach ($r in $uRun) { Add-SfValue $C $k.uRun $r[0] 'String' $r[1] }
    Add-SfValue $C "$($k.uApproved)\Run" 'Steam' 'Binary' $script:SfEnabledHex
    Add-SfValue $C "$($k.uApproved)\Run" 'RetroTool' 'Binary' $script:SfOldDisabledHex
    Add-SfValue $C $k.uRunOnce 'Delete Cached Installer' 'String' 'cmd.exe /c del "C:\Users\Owner\AppData\Local\Temp\setup.tmp"'
    Add-SfValue $C "HKU\$script:SfSid\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders" 'Startup' 'ExpandString' '%USERPROFILE%\AppData\Roaming\Microsoft\Windows\Start Menu\Programs\Startup'
    # Startup folders (the .lnk files stay; only StartupApproved\StartupFolder changes)
    Add-SfShortcut $C "$($k.userStartup)\Greenshot.lnk" 'C:\Program Files\Greenshot\Greenshot.exe'
    Add-SfShortcut $C "$($k.userStartup)\Ollama.lnk" 'C:\Users\Owner\AppData\Local\Programs\Ollama\ollama app.exe'
    Add-SfShortcut $C "$($k.userStartup)\ShareX.lnk" 'C:\Program Files\ShareX\ShareX.exe' '-silent'
    $C['files']["$($k.userStartup)\desktop.ini"] = @{ target = ''; arguments = ''; bytes = '' }
    Add-SfShortcut $C "$($k.commonStartup)\NVDA.lnk" 'C:\Program Files (x86)\NVDA\nvda.exe' '-m'
    Add-SfShortcut $C "$($k.commonStartup)\Contoso Tray.lnk" 'C:\Program Files\Contoso\ContosoTray.exe'
    # Packaged startup tasks (State: 2 enabled, 0 disabled, 5 enabled by policy)
    Add-SfValue $C "$($k.uSad)\SpotifyAB.SpotifyMusic_zpdnekdrzrea0\Spotify" 'State' 'DWord' 2
    Add-SfValue $C "$($k.uSad)\MSTeams_8wekyb3d8bbwe\TeamsTfwStartupTask" 'State' 'DWord' 2
    Add-SfValue $C "$($k.uSad)\Microsoft.WindowsTerminal_8wekyb3d8bbwe\StartTerminalOnLoginTask" 'State' 'DWord' 0
    Add-SfValue $C "$($k.uSad)\B9ECED6F.ArmouryCrate_qmba6cd70vzyy\ArmouryCrateStartupTask" 'State' 'DWord' 2
    Add-SfValue $C "$($k.uSad)\Contoso.PolicyApp_1a2b3c4d5e6f7\PolicyTask" 'State' 'DWord' 5
    Add-SfValue $C "$($k.uSad)\Microsoft.WindowsStore_8wekyb3d8bbwe\Schemas" 'PackageFullName' 'String' 'Microsoft.WindowsStore_22410.1401.3.0_x64__8wekyb3d8bbwe'
    # Logon scheduled tasks
    Add-SfTask $C '\' 'GoogleUpdateTaskMachineUA{A1B2C3D4-0000-1111-2222-333344445555}' '"C:\Program Files (x86)\Google\Update\GoogleUpdate.exe" /ua /installsource scheduler'
    Add-SfTask $C '\' 'MicrosoftEdgeUpdateTaskMachineUA' '"C:\Program Files (x86)\Microsoft\EdgeUpdate\MicrosoftEdgeUpdate.exe" /ua /installsource scheduler'
    Add-SfTask $C '\' "OneDrive Standalone Update Task-$script:SfSid" '"C:\Program Files\Microsoft OneDrive\OneDriveStandaloneUpdater.exe"'
    Add-SfTask $C '\' 'Adobe Acrobat Update Task' '"C:\Program Files (x86)\Common Files\Adobe\ARM\Acrobat\AdobeARM.exe"'
    Add-SfTask $C '\Mozilla\' 'Firefox Background Update 308046B0AF4A39CB' '"C:\Program Files\Mozilla Firefox\firefox.exe" --backgroundtask backgroundupdate'
    Add-SfTask $C '\Contoso\' 'ContosoTrayLauncher' '"C:\Program Files\Contoso\tray.exe"'
    Add-SfTask $C '\WindowsDeploymentBuilder\' 'Resume' 'powershell.exe -File "C:\ProgramData\WindowsDeploymentBuilder\Resume.ps1"'
    Add-SfTask $C '\Microsoft\Windows\Shell\' 'CreateObjectTask' 'C:\Windows\System32\sihclient.exe'
    Add-SfTask $C '\Contoso\' 'NightlyReport' '"C:\Program Files\Contoso\report.exe"' $false
    # Installed programs (Uninstall) and publishers
    Add-SfValue $C "$($k.uninstall)\{BD000001-0000-0000-0000-000000000001}" 'DisplayName' 'String' 'Bitdefender Antivirus Free'
    Add-SfValue $C "$($k.uninstall)\SUPERAntiSpyware" 'DisplayName' 'String' 'SUPERAntiSpyware'
    Add-SfValue $C "$($k.uninstall)\Greenshot_is1" 'DisplayName' 'String' 'Greenshot 1.3.300'
    $C['publishers']['C:\Program Files\Bitdefender\Bitdefender Security App\bdagent.exe'] = 'Bitdefender'
    $C['publishers']['C:\Program Files (x86)\Steam\steam.exe'] = 'Valve Corporation'
    return $C
}

<# The configuration the lead generates (contracts section 3). #>
function New-StartupConfig {
    param([string[]] $Exceptions = @())
    return @{
        schemaVersion = 1; enabled = $true; disableOrdinary = $true; exceptions = @($Exceptions)
        catalog = @(
            @{ id = 'discord'; displayName = 'Discord'; publisher = 'Discord Inc.'; packageIdentifier = 'Discord.Discord'; detectNames = @(); conflictGroup = '' },
            @{ id = 'steam'; displayName = 'Steam'; publisher = 'Valve Corporation'; packageIdentifier = 'Valve.Steam'; detectNames = @(); conflictGroup = '' },
            @{ id = 'keepassxc'; displayName = 'KeePassXC'; publisher = 'KeePassXC Team'; packageIdentifier = 'KeePassXCTeam.KeePassXC'; detectNames = @(); conflictGroup = '' },
            @{ id = 'sharex'; displayName = 'ShareX'; publisher = 'ShareX Team'; packageIdentifier = 'ShareX.ShareX'; detectNames = @(); conflictGroup = '' },
            @{ id = 'bitdefender-free'; displayName = 'Bitdefender Antivirus Free'; publisher = 'Bitdefender'; packageIdentifier = ''; detectNames = @(); conflictGroup = 'realtime-antivirus' },
            @{ id = 'contoso-chat'; displayName = 'Contoso Chat'; publisher = 'Contoso'; packageIdentifier = 'Contoso.Chat'; detectNames = @('ContosoChat'); conflictGroup = '' }
        )
    }
}

function Save-StartupJson {
    param($Data, [string] $Path)
    $dir = [IO.Path]::GetDirectoryName($Path)
    if (-not [IO.Directory]::Exists($dir)) { [void] [IO.Directory]::CreateDirectory($dir) }
    [IO.File]::WriteAllText($Path, (ConvertTo-Json -InputObject $Data -Depth 12), (New-Object Text.UTF8Encoding($false)))
    return $Path
}

<# Moves the user's keys (HKU\<SID> and HKU\<SID>_Classes) to offlineHives: the hive is "not loaded". #>
function Set-StartupHiveUnloaded {
    param($C)
    $sid = $script:SfSid
    $reg = $C['registry']
    $C['offlineHives'][$sid] = @{}
    $C['offlineHives']["${sid}_Classes"] = @{}
    foreach ($key in @($reg.Keys)) {
        foreach ($src in @("${sid}_Classes", $sid)) {
            $prefix = "HKU\$src\"
            if ($key.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { $C['offlineHives'][$src][$key.Substring($prefix.Length)] = $reg[$key]; [void] $reg.Remove($key); break }
        }
    }
    foreach ($u in $C['users']) { $u['hiveLoaded'] = $false }
}

<# A comparable snapshot of the parts the engine may change (registry, offline hives, files, tasks). #>
function Get-StartupState {
    param($Sim)
    $l = New-Object Collections.Generic.List[string]
    foreach ($section in @(@{ n = 'reg'; t = $Sim['registry'] })) {
        foreach ($key in @($section.t.Keys | Sort-Object)) {
            foreach ($v in @($section.t[$key].Keys | Sort-Object)) { $l.Add(("reg|{0}|{1}|{2}|{3}" -f $key.ToLowerInvariant(), $v.ToLowerInvariant(), $section.t[$key][$v]['type'], $section.t[$key][$v]['data'])) }
        }
    }
    foreach ($h in @($Sim['offlineHives'].Keys | Sort-Object)) {
        foreach ($key in @($Sim['offlineHives'][$h].Keys | Sort-Object)) {
            foreach ($v in @($Sim['offlineHives'][$h][$key].Keys | Sort-Object)) { $x = $Sim['offlineHives'][$h][$key][$v]; $l.Add(("off|{0}|{1}|{2}|{3}|{4}" -f $h, $key.ToLowerInvariant(), $v.ToLowerInvariant(), $x['type'], $x['data'])) }
        }
    }
    foreach ($f in @($Sim['files'].Keys | Sort-Object)) { $l.Add("file|$($f.ToLowerInvariant())|$($Sim['files'][$f]['bytes'])") }
    foreach ($t in @($Sim['tasks'])) { $l.Add("task|$($t['path'])$($t['name'])|$($t['enabled'])") }
    return , $l.ToArray()
}

function Compare-StartupState {
    param([string[]] $A, [string[]] $B)
    $d = @(Compare-Object -ReferenceObject @($A) -DifferenceObject @($B) | ForEach-Object { "$($_.SideIndicator) $($_.InputObject)" })
    return , $d
}
