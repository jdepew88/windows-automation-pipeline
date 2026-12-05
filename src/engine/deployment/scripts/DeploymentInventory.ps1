#Requires -Version 5.1
<#
.SYNOPSIS
    Windows Deployment Builder - read-only Start menu and startup inventories (schema 15).

.DESCRIPTION
    Evidence for the future Start Menu Organizer and startup cleanup. READ-ONLY: nothing is moved,
    renamed, deleted, disabled or executed. Shortcuts are read with WScript.Shell (which parses the
    .lnk file; it never starts the target).

    Start menu: every .lnk/.url under the All Users and the deployment user's Start Menu\Programs,
    with target, arguments, working folder, icon, scope, folder, duplicates, uninstall shortcuts,
    architecture suffixes, a proposed category and a proposed action (PROPOSAL ONLY); plus the
    packaged (AppX/MSIX/Store) apps registered for the user, which have no .lnk file.

    Startup: the All Users and user Startup folders, HKLM/HKCU Run and RunOnce (64- and 32-bit),
    the StartupApproved state (enabled/disabled as Task Manager shows it), packaged-app startup tasks
    and scheduled tasks with a logon trigger outside \Microsoft\. Windows services are deliberately
    not listed: they are not startup applications. Each entry gets a risk class and a proposed action
    with its reason (PROPOSAL ONLY).

    Run by Complete-Deployment.ps1 at the end of the deployment (after the security software), and
    by hand on any computer:  powershell -ExecutionPolicy Bypass -File DeploymentInventory.ps1 -OutputDirectory <folder>
    Writes start-menu-inventory.json/.txt and startup-inventory.json/.txt.
#>
param(
    [string] $OutputDirectory,
    [string] $UserSid
)
Set-StrictMode -Version 2.0

$script:WdiVersion = '1.0.0'

# ------------------------------------------------------------------------------------------------
# Adapters (the ONLY places that read the computer; replaced by the tests)
# ------------------------------------------------------------------------------------------------

<# @( @{ path; scope; root } ) for the .lnk / .url files below the Start Menu\Programs folders. #>
function Get-WdiShortcutFiles {
    param([string] $UserProfile)
    $roots = @(@{ scope = 'machine'; root = (Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs') })
    if ($UserProfile) { $roots += @{ scope = 'user'; root = (Join-Path $UserProfile 'AppData\Roaming\Microsoft\Windows\Start Menu\Programs') } }
    $list = @()
    foreach ($r in $roots) {
        if (-not (Test-Path -LiteralPath $r.root)) { continue }
        foreach ($f in @(Get-ChildItem -LiteralPath $r.root -Recurse -Force -File -Include '*.lnk', '*.url' -ErrorAction SilentlyContinue)) {
            $list += , @{ path = $f.FullName; scope = $r.scope; root = $r.root }
        }
    }
    return , $list
}

<# The properties of one shortcut (read only: CreateShortcut on an existing file parses it; nothing is saved or started). #>
function Read-WdiShortcut {
    param([string] $Path)
    if ($Path -like '*.url') {
        $url = ''
        foreach ($line in @(Get-Content -LiteralPath $Path -ErrorAction Stop)) { if ($line -match '^URL=(.*)$') { $url = $Matches[1] } }
        return @{ target = $url; arguments = ''; workingDirectory = ''; icon = '' }
    }
    $shell = New-Object -ComObject WScript.Shell
    $s = $shell.CreateShortcut($Path)
    $target = [string] $s.TargetPath
    # After deployment 6: as SYSTEM a per-user shortcut resolves into SYSTEM's profile; the path stored in the link is the real one.
    if ($target -match '(?i)\\(System32|SysWOW64|Sysnative)\\config\\systemprofile\\') {
        $stored = Get-WdiLinkInfoPath ([IO.File]::ReadAllBytes($Path))
        if ($stored -and $stored -notmatch '(?i)\\(System32|SysWOW64|Sysnative)\\config\\systemprofile\\') { $target = $stored }
    }
    return @{ target = $target; arguments = [string] $s.Arguments; workingDirectory = [string] $s.WorkingDirectory; icon = [string] $s.IconLocation }
}

<#
    After deployment 6: the absolute target path stored in the .lnk file itself (MS-SHLLINK LinkInfo:
    LocalBasePath + CommonPathSuffix, the Unicode fields when present), or ''. Read-only parsing of the
    file's bytes. Run as SYSTEM, WScript.Shell resolves a per-user shortcut's item ID list (a known
    folder such as Local AppData) against SYSTEM's own profile and reports
    C:\Windows\System32\config\systemprofile\...; the path the installer stored in the link is the
    user's. Nothing is rewritten: this is what the shortcut file itself says.
#>
function Get-WdiLinkInfoPath {
    param([byte[]] $Bytes)
    try {
        if ($null -eq $Bytes -or $Bytes.Length -lt 80 -or [BitConverter]::ToUInt32($Bytes, 0) -ne 0x4C) { return '' }
        $flags = [BitConverter]::ToUInt32($Bytes, 20)
        $o = 76
        if ($flags -band 0x1) { $o += 2 + [BitConverter]::ToUInt16($Bytes, 76) }
        if (-not ($flags -band 0x2) -or $o + 28 -gt $Bytes.Length) { return '' }
        $size = [int] [BitConverter]::ToUInt32($Bytes, $o); $hdr = [BitConverter]::ToUInt32($Bytes, $o + 4); $liFlags = [BitConverter]::ToUInt32($Bytes, $o + 8)
        if (-not ($liFlags -band 0x1) -or $size -lt 28 -or $o + $size -gt $Bytes.Length) { return '' }
        $end = $o + $size
        $ansi = { param([int] $At) if ($At -lt $o -or $At -ge $end) { return '' }; $e = $At; while ($e -lt $end -and $Bytes[$e] -ne 0) { $e++ }; [Text.Encoding]::Default.GetString($Bytes, $At, $e - $At) }
        $uni = { param([int] $At) if ($At -lt $o -or $At -ge $end) { return '' }; $e = $At; while ($e + 1 -lt $end -and ($Bytes[$e] -ne 0 -or $Bytes[$e + 1] -ne 0)) { $e += 2 }; [Text.Encoding]::Unicode.GetString($Bytes, $At, $e - $At) }
        if ($hdr -ge 0x24 -and $size -ge 36) { $path = (& $uni ($o + [int] [BitConverter]::ToUInt32($Bytes, $o + 28))) + (& $uni ($o + [int] [BitConverter]::ToUInt32($Bytes, $o + 32))) }
        else { $path = (& $ansi ($o + [int] [BitConverter]::ToUInt32($Bytes, $o + 16))) + (& $ansi ($o + [int] [BitConverter]::ToUInt32($Bytes, $o + 24))) }
        if ($path -match '^[A-Za-z]:\\' -and $path.Length -le 400) { return $path }
        return ''
    } catch { return '' }
}


<# File publisher (version resource CompanyName) of a target; '' when unknown. #>
function Get-WdiPublisher {
    param([string] $Path)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
    try { return [string] (Get-Item -LiteralPath $Path -ErrorAction Stop).VersionInfo.CompanyName } catch { return '' }
}

<# Packaged apps of the user: @( @{ name; publisher; packageFamilyName; installLocation; isFramework } ). #>
function Get-WdiPackagedApps {
    param([string] $Sid)
    $list = @()
    $pk = $(if ($Sid) { @(Get-AppxPackage -User $Sid -ErrorAction Stop) } else { @(Get-AppxPackage -ErrorAction Stop) })
    foreach ($p in $pk) {
        if ($p.IsFramework -or $p.IsResourcePackage) { continue }
        $list += , @{ name = [string] $p.Name; publisher = [string] $p.Publisher; packageFamilyName = [string] $p.PackageFamilyName; installLocation = [string] $p.InstallLocation; signatureKind = [string] $p.SignatureKind }
    }
    return , $list
}

<# Values of a registry key: @( @{ name; value } ); empty when the key is absent. #>
function Get-WdiRegistryValues {
    param([string] $Key)
    $list = @()
    if (-not (Test-Path -LiteralPath $Key)) { return , $list }
    $item = Get-Item -LiteralPath $Key -ErrorAction Stop
    foreach ($n in @($item.GetValueNames())) {
        if (-not $n) { continue }
        $list += , @{ name = [string] $n; value = $item.GetValue($n, $null, 'DoNotExpandEnvironmentNames') }
    }
    return , $list
}

<# Files of a Startup folder. #>
function Get-WdiStartupFolderFiles {
    param([string] $Folder)
    $list = @()
    if (-not $Folder -or -not (Test-Path -LiteralPath $Folder)) { return , $list }
    foreach ($f in @(Get-ChildItem -LiteralPath $Folder -Force -File -ErrorAction SilentlyContinue)) { if ($f.Name -ne 'desktop.ini') { $list += , @{ name = $f.Name; path = $f.FullName } } }
    return , $list
}

<# Scheduled tasks with a logon trigger outside \Microsoft\: @( @{ path; name; author; action; enabled; principal } ). #>
function Get-WdiLogonTasks {
    $list = @()
    foreach ($t in @(Get-ScheduledTask -ErrorAction Stop)) {
        if ([string] $t.TaskPath -like '\Microsoft\*') { continue }
        $logon = @($t.Triggers | Where-Object { $_ -and $_.CimClass.CimClassName -eq 'MSFT_TaskLogonTrigger' })
        if (-not $logon.Count) { continue }
        $a = @($t.Actions | Select-Object -First 1)
        $list += , @{ path = [string] $t.TaskPath; name = [string] $t.TaskName; author = [string] $t.Author; enabled = ([string] $t.State -ne 'Disabled')
                      action = $(if ($a.Count -and $a[0].PSObject.Properties['Execute']) { (([string] $a[0].Execute) + ' ' + ([string] $a[0].Arguments)).Trim() } else { '' }); principal = [string] $t.Principal.UserId }
    }
    return , $list
}

<# The profile folder of a SID (ProfileList), '' when unknown. #>
function Get-WdiUserProfile {
    param([string] $Sid)
    if (-not $Sid) { return [Environment]::GetFolderPath('UserProfile') }
    try { return [string] (Get-ItemProperty -LiteralPath "Registry::HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$Sid" -ErrorAction Stop).ProfileImagePath } catch { return '' }
}

# ------------------------------------------------------------------------------------------------
# Rules (pure)
# ------------------------------------------------------------------------------------------------

$script:WdiCategories = [ordered]@{
    'Security'          = 'antivirus|malware|defender|bitwarden|keepass|veracrypt|password|vpn|firewall|avast|avira|avg |eset|kaspersky|norton|bitdefender'
    'Games'             = 'steam|epic games|gog galaxy|battle\.net|ubisoft|ea app|origin|rockstar|launchbox|playnite|retroarch|minecraft|xbox|emulat|dolphin|pcsx|ppsspp|game'
    'Development'       = 'visual studio|vs code|code|git|python|node|powershell|terminal|docker|jetbrains|intellij|pycharm|android studio|postman|sql|database|dbeaver|notepad\+\+|sublime|wsl|ubuntu|putty|winscp'
    'Office'            = 'word|excel|powerpoint|outlook|onenote|access|publisher|libreoffice|onlyoffice|pdf|acrobat|sumatra|foxit|thunderbird'
    'Networking'        = 'wireshark|nmap|angry ip|network|ftp|filezilla|remote|rustdesk|anydesk|teamviewer|parsec|vnc|ssh'
    'Media'             = 'vlc|mpc|media|music|spotify|itunes|audacity|obs|handbrake|k-lite|foobar|plex|kodi|video|audio|player|voicemeeter'
    'Graphics & Design' = 'gimp|inkscape|krita|paint|blender|photo|darktable|affinity|figma|irfanview|xnview|sharex|greenshot'
    'Communication'     = 'discord|teams|zoom|slack|telegram|signal|whatsapp|skype|element'
    'Utilities'         = '7-zip|winrar|peazip|everything|powertoys|treesize|wiztree|windirstat|teracopy|bulk rename|ccleaner|hwmonitor|cpu-z|gpu-z|crystaldisk|hwinfo|rufus|etcher|disk imager|ventoy|revo'
    'System Tools'      = 'control panel|administrative|computer management|disk cleanup|defragment|event viewer|services|task scheduler|registry|system configuration|system information|resource monitor|performance monitor|recovery|odbc|iscsi|print management|windows tools'
}

function Get-WdiCategory {
    param([string] $Name, [string] $Target)
    $text = "$Name $([IO.Path]::GetFileNameWithoutExtension([string] $Target))".ToLowerInvariant()
    foreach ($k in $script:WdiCategories.Keys) { if ($text -match $script:WdiCategories[$k]) { return $k } }
    return 'Uncategorized'
}

function Test-WdiUninstallShortcut {
    param([string] $Name, [string] $Target)
    return ($Name -match '(?i)^uninstall\b|\buninstall$|\buninstaller\b|^remove\b' -or [IO.Path]::GetFileName([string] $Target) -match '(?i)^(unins\d*|uninstall|uninst|uninstaller)\.exe$')
}

<# 'Name (64-bit)' -> 'Name', when the suffix is only an architecture label. #>
function Get-WdiNameWithoutArch {
    param([string] $Name)
    return ($Name -replace '(?i)\s*[\(\[]?\b(x64|64-bit|64 bit|x86_64|amd64)\b[\)\]]?\s*$', '').Trim()
}

<#
    The Start menu inventory: entries with proposals. Folder rules (PROPOSAL ONLY):
      a folder with exactly one application shortcut (uninstallers and documentation links aside) ->
      flatten (move the shortcut up to Programs); a folder with several tools -> keep.
#>
function Get-WdiStartMenuInventory {
    param([string] $Sid)
    $userProfile = Get-WdiUserProfile $Sid
    $files = Get-WdiShortcutFiles $userProfile
    $entries = @()
    foreach ($f in @($files)) {
        $props = @{ target = ''; arguments = ''; workingDirectory = ''; icon = '' }
        $err = ''
        try { $props = Read-WdiShortcut ([string] $f.path) } catch { $err = $_.Exception.Message }
        $rel = ([string] $f.path).Substring(([string] $f.root).Length).TrimStart('\')
        $folder = Split-Path -Parent $rel
        $name = [IO.Path]::GetFileNameWithoutExtension($rel)
        $entries += , [ordered]@{
            name = $name; path = [string] $f.path; scope = [string] $f.scope; folder = $folder; depth = $(if ($folder) { @($folder -split '\\').Count } else { 0 })
            target = [string] $props.target; arguments = [string] $props.arguments; workingDirectory = [string] $props.workingDirectory; icon = [string] $props.icon
            publisher = (Get-WdiPublisher ([string] $props.target)); targetExists = [bool] ($props.target -and ($props.target -match '^[a-z]+://' -or (Test-Path -LiteralPath ([string] $props.target))))
            uninstall = (Test-WdiUninstallShortcut $name ([string] $props.target)); nameWithoutArch = (Get-WdiNameWithoutArch $name)
            category = (Get-WdiCategory $name ([string] $props.target)); duplicateOf = ''; proposedAction = 'keep'; reason = ''; readError = $err
        }
    }
    # Duplicates: the same target and arguments in two places (for example All Users and the user).
    $seen = @{}
    foreach ($e in $entries) {
        if (-not $e.target) { continue }
        $k = "$($e.target.ToLowerInvariant())|$($e.arguments)"
        if ($seen.ContainsKey($k)) { $e.duplicateOf = $seen[$k] } else { $seen[$k] = $e.path }
    }
    # Folder sizes (application shortcuts only).
    $apps = @{}
    foreach ($e in $entries) { if ($e.folder -and -not $e.uninstall -and $e.target -notmatch '^[a-z]+://') { $k = "$($e.scope)|$($e.folder)"; $apps[$k] = 1 + $(if ($apps.ContainsKey($k)) { $apps[$k] } else { 0 }) } }
    foreach ($e in $entries) {
        $fk = "$($e.scope)|$($e.folder)"
        if ($e.uninstall) { $e.proposedAction = 'removeShortcut'; $e.reason = 'Uninstall shortcut: Settings > Apps uninstalls the application; the uninstaller itself and its registration stay.' }
        elseif ($e.duplicateOf) { $e.proposedAction = 'removeDuplicate'; $e.reason = "Same target as $($e.duplicateOf)." }
        elseif ($e.target -match '^[a-z]+://') { $e.proposedAction = 'review'; $e.reason = 'Web link or documentation shortcut.' }
        elseif ($e.folder -and $apps.ContainsKey($fk) -and $apps[$fk] -eq 1 -and $e.folder -notmatch '^(Windows Tools|Administrative Tools|Accessibility|Accessories|System Tools|Windows PowerShell|Startup|Maintenance|Windows Deployment Tools)$') { $e.proposedAction = 'flatten'; $e.reason = 'Only application shortcut in its folder.' }
        elseif ($e.folder -and $apps.ContainsKey($fk) -and $apps[$fk] -gt 1) { $e.proposedAction = 'keep'; $e.reason = "Part of a folder with $($apps[$fk]) tools." }
        if ($e.nameWithoutArch -ne $e.name -and $e.proposedAction -in 'keep', 'flatten') {
            $twin = @($entries | Where-Object { $_.nameWithoutArch -eq $e.nameWithoutArch -and $_.path -ne $e.path -and -not $_.uninstall })
            if (-not $twin.Count) { $e.reason = ("$($e.reason) Display name could drop its architecture label ('$($e.nameWithoutArch)').").Trim() }
        }
    }
    $packaged = @()
    $pkErr = ''
    try { $pkList = Get-WdiPackagedApps $Sid; $packaged = @(@($pkList) | ForEach-Object { [ordered]@{ name = $_.name; publisher = $_.publisher; packageFamilyName = $_.packageFamilyName; signatureKind = $_.signatureKind; category = (Get-WdiCategory $_.name '') } }) } catch { $pkErr = $_.Exception.Message }
    return [ordered]@{
        inventoryVersion = $script:WdiVersion; readOnly = $true; collectedUtc = (Get-Date).ToUniversalTime().ToString('o'); userProfile = $userProfile
        counts = [ordered]@{ shortcuts = $entries.Count; machine = @($entries | Where-Object { $_.scope -eq 'machine' }).Count; user = @($entries | Where-Object { $_.scope -eq 'user' }).Count
                             uninstallShortcuts = @($entries | Where-Object { $_.uninstall }).Count; duplicates = @($entries | Where-Object { $_.duplicateOf }).Count
                             singleAppFolders = @($entries | Where-Object { $_.proposedAction -eq 'flatten' }).Count; packagedApps = $packaged.Count }
        shortcuts = $entries; packagedApps = $packaged; packagedAppsError = $pkErr
        note = 'Proposals only. Nothing was changed. Reviewed inventories from real installations decide the Start Menu Organizer rules.'
    }
}

$script:WdiKeep = [ordered]@{
    security      = 'securityhealth|windows ?defender|msmpeng|malwarebytes|mbam|avira|avast|avg|bitdefender|eset|kaspersky|norton|sophos|webroot|trend ?micro|mcafee'
    hardware      = 'realtek|nvidia|nvcontainer|amd|radeon|intel|igfx|logitech|lghub|synaptics|elan|wacom|corsair|razer|steelseries|asus|armoury|msi |dolby|nahimic|waves|maxx|conexant|cirrus|hp |lenovo|dell|thunderbolt|bluetooth|touchpad|precision|hotkey'
    accessibility = 'narrator|magnify|osk|nvda|jaws|zoomtext|dragon'
    authentication = 'yubikey|authenticator|smart ?card|fingerprint|hello|1password|bitwarden|keepass|duo'
    backup        = 'backup|veeam|macrium|acronis|syncback|onedrive|dropbox|google drive|icloud|nextcloud|sync'
    management    = 'intune|sccm|ccmexec|configmgr|tanium|bigfix|kaseya|ninja|n-able|connectwise|datto'
    deployment    = 'windowsdeploymentbuilder|windows deployment builder|wdb'
}
$script:WdiOptional = 'steam|epicgameslauncher|epic games|galaxyclient|gog galaxy|battle\.net|ubisoft|eadesktop|ea app|rockstar|discord|spotify|teams|zoom|slack|skype|telegram|whatsapp|signal|update ?checker|updater|helper|launcher|tray|cortana|edge.*autolaunch|msedge.*--no-startup-window|ccleaner|utorrent|qbittorrent|obs'

<# risk: essential | review | optional; action: keep | review | disable (PROPOSAL ONLY). #>
function Get-WdiStartupProposal {
    param([string] $Name, [string] $Command)
    $text = "$Name $Command".ToLowerInvariant()
    foreach ($k in $script:WdiKeep.Keys) { if ($text -match $script:WdiKeep[$k]) { return @{ risk = 'essential'; category = $k; action = 'keep'; reason = "Matches a protected category ($k): kept." } } }
    if ($text -match $script:WdiOptional) { return @{ risk = 'optional'; category = 'convenience'; action = 'disable'; reason = 'A launcher, chat, store or updater interface that can start when it is opened.' } }
    return @{ risk = 'review'; category = 'unknown'; action = 'review'; reason = 'Not classified; review before deciding.' }
}

<# Task Manager's StartupApproved state: bytes[0] even = enabled, odd = disabled; absent = enabled. #>
function Get-WdiApproved {
    param([object[]] $Values, [string] $Name)
    $v = @($Values | Where-Object { $_.name -eq $Name } | Select-Object -First 1)
    if (-not $v.Count -or $v[0].value -isnot [byte[]] -or ([byte[]] $v[0].value).Length -lt 1) { return 'enabled' }
    if ((([byte[]] $v[0].value)[0] % 2) -eq 0) { return 'enabled' }
    return 'disabled'
}

function Get-WdiStartupInventory {
    param([string] $Sid)
    $entries = @()
    $add = {
        param([string] $Mechanism, [string] $Scope, [string] $Name, [string] $Command, [string] $State, [string] $Location)
        $p = Get-WdiStartupProposal $Name $Command
        $exe = $(if ($Command -match '^\s*"([^"]+)"') { $Matches[1] } elseif ($Command -match '^\s*(\S+\.(exe|cmd|bat|lnk))') { $Matches[1] } else { '' })
        $script:WdiEntries += , [ordered]@{ name = $Name; mechanism = $Mechanism; scope = $Scope; command = $Command; executable = $exe; publisher = (Get-WdiPublisher ([Environment]::ExpandEnvironmentVariables($exe)))
                                            state = $State; location = $Location; risk = $p.risk; category = $p.category; proposedAction = $p.action; reason = $p.reason }
    }
    $script:WdiEntries = @()
    $errors = @()
    $hku = $(if ($Sid) { "Registry::HKEY_USERS\$Sid" } else { 'Registry::HKEY_CURRENT_USER' })
    $approvedRoots = @{ machine = 'Registry::HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved'; user = "$hku\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved" }
    $runKeys = @(
        @{ scope = 'machine'; key = 'Registry::HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Run'; approved = 'Run'; mech = 'Run' }
        @{ scope = 'machine'; key = 'Registry::HKLM\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'; approved = 'Run32'; mech = 'Run (32-bit)' }
        @{ scope = 'machine'; key = 'Registry::HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce'; approved = ''; mech = 'RunOnce' }
        @{ scope = 'user'; key = "$hku\Software\Microsoft\Windows\CurrentVersion\Run"; approved = 'Run'; mech = 'Run' }
        @{ scope = 'user'; key = "$hku\Software\Microsoft\Windows\CurrentVersion\RunOnce"; approved = ''; mech = 'RunOnce' }
    )
    foreach ($r in $runKeys) {
        try {
            $vals = Get-WdiRegistryValues $r.key
            $appr = $(if ($r.approved) { Get-WdiRegistryValues (Join-Path $approvedRoots[$r.scope] $r.approved) } else { @() })
            foreach ($v in @($vals)) { & $add $r.mech $r.scope $v.name ([string] $v.value) $(if ($r.approved) { Get-WdiApproved $appr $v.name } else { 'enabled' }) $r.key }
        } catch { $errors += "$($r.key): $($_.Exception.Message)" }
    }
    $userProfile = Get-WdiUserProfile $Sid
    $folders = @(@{ scope = 'machine'; path = (Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs\StartUp') })
    if ($userProfile) { $folders += @{ scope = 'user'; path = (Join-Path $userProfile 'AppData\Roaming\Microsoft\Windows\Start Menu\Programs\Startup') } }
    foreach ($f in $folders) {
        try {
            $appr = Get-WdiRegistryValues (Join-Path $approvedRoots[$f.scope] 'StartupFolder')
            $files = Get-WdiStartupFolderFiles $f.path
            foreach ($x in @($files)) {
                $cmd = [string] $x.path
                if ($x.name -like '*.lnk') { try { $s = Read-WdiShortcut $x.path; $cmd = ("`"$($s.target)`" $($s.arguments)").Trim() } catch { } }
                & $add 'StartupFolder' $f.scope ([IO.Path]::GetFileNameWithoutExtension($x.name)) $cmd (Get-WdiApproved $appr $x.name) $f.path
            }
        } catch { $errors += "$($f.path): $($_.Exception.Message)" }
    }
    # Packaged apps declare startup tasks; their state is kept per user under AppModel\SystemAppData.
    try {
        $sad = "$hku\Software\Classes\Local Settings\Software\Microsoft\Windows\CurrentVersion\AppModel\SystemAppData"
        if (Test-Path -LiteralPath $sad) {
            foreach ($pkg in @(Get-ChildItem -LiteralPath $sad -ErrorAction Stop)) {
                foreach ($task in @(Get-ChildItem -LiteralPath $pkg.PSPath -ErrorAction SilentlyContinue)) {
                    $st = $null
                    try { $st = (Get-ItemProperty -LiteralPath $task.PSPath -ErrorAction Stop).State } catch { }
                    if ($null -eq $st) { continue }
                    # 0 disabled, 1 disabled by user, 2 enabled, 3 disabled by policy, 4 enabled by policy.
                    & $add 'PackagedStartupTask' 'user' "$($pkg.PSChildName) / $($task.PSChildName)" '' $(if ([int] $st -in 2, 4) { 'enabled' } else { 'disabled' }) $task.Name
                }
            }
        }
    } catch { $errors += "Packaged startup tasks: $($_.Exception.Message)" }
    try { $tasks = Get-WdiLogonTasks; foreach ($t in @($tasks)) { & $add 'ScheduledTask (logon)' $(if ($t.principal) { $t.principal } else { 'machine' }) "$($t.path)$($t.name)" $t.action $(if ($t.enabled) { 'enabled' } else { 'disabled' }) "$($t.path)$($t.name)" } }
    catch { $errors += "Scheduled tasks: $($_.Exception.Message)" }
    $entries = $script:WdiEntries
    return [ordered]@{
        inventoryVersion = $script:WdiVersion; readOnly = $true; collectedUtc = (Get-Date).ToUniversalTime().ToString('o')
        counts = [ordered]@{ entries = $entries.Count; enabled = @($entries | Where-Object { $_.state -eq 'enabled' }).Count
                             proposedDisable = @($entries | Where-Object { $_.proposedAction -eq 'disable' }).Count; essential = @($entries | Where-Object { $_.risk -eq 'essential' }).Count; review = @($entries | Where-Object { $_.risk -eq 'review' }).Count }
        entries = $entries; errors = $errors
        note = 'Proposals only. Nothing was disabled. Windows services are not startup applications and are not listed. Security, hardware, accessibility, authentication, backup, management and WDB entries are always kept.'
    }
}

function Format-WdiStartMenuText {
    param($Inv)
    $l = @("Start menu inventory (read-only, proposals only) - $($Inv.collectedUtc)", "Shortcuts: $($Inv.counts.shortcuts) ($($Inv.counts.machine) all users, $($Inv.counts.user) user); uninstall shortcuts: $($Inv.counts.uninstallShortcuts); duplicates: $($Inv.counts.duplicates); single-app folders: $($Inv.counts.singleAppFolders); packaged apps: $($Inv.counts.packagedApps)", '')
    foreach ($e in @($Inv.shortcuts | Sort-Object { $_.folder }, { $_.name })) { $l += ("[{0}] {1}{2} -> {3} {4} | {5} | proposed: {6} {7}" -f $e.scope, $(if ($e.folder) { "$($e.folder)\" } else { '' }), $e.name, $e.target, $e.arguments, $e.category, $e.proposedAction, $e.reason).Trim() }
    $l += ''; $l += 'Packaged apps (no .lnk file):'
    foreach ($p in @($Inv.packagedApps | Sort-Object { $_.name })) { $l += "  $($p.name) ($($p.publisher)) [$($p.category)]" }
    return ($l -join "`r`n")
}

function Format-WdiStartupText {
    param($Inv)
    $l = @("Startup inventory (read-only, proposals only) - $($Inv.collectedUtc)", "Entries: $($Inv.counts.entries); enabled: $($Inv.counts.enabled); proposed to disable: $($Inv.counts.proposedDisable); essential: $($Inv.counts.essential); to review: $($Inv.counts.review)", '')
    foreach ($e in @($Inv.entries)) { $l += ("{0,-9} {1,-22} {2,-8} {3} -> {4} | {5}: {6}" -f $e.state, $e.mechanism, $e.scope, $e.name, $e.command, $e.proposedAction, $e.reason) }
    foreach ($x in @($Inv.errors)) { $l += "Not read: $x" }
    return ($l -join "`r`n")
}

<# Collects both inventories into $Directory. Never throws; returns @{ startMenu; startup; errors }. #>
function Invoke-WdiInventory {
    param([string] $Directory, [string] $Sid)
    $res = @{ startMenu = $null; startup = $null; errors = @() }
    if (-not (Test-Path -LiteralPath $Directory)) { $null = New-Item -ItemType Directory -Path $Directory -Force }
    $enc = New-Object System.Text.UTF8Encoding($true)
    try {
        $sm = Get-WdiStartMenuInventory $Sid
        [IO.File]::WriteAllText((Join-Path $Directory 'start-menu-inventory.json'), ($sm | ConvertTo-Json -Depth 6), $enc)
        [IO.File]::WriteAllText((Join-Path $Directory 'start-menu-inventory.txt'), (Format-WdiStartMenuText $sm), $enc)
        $res.startMenu = $sm.counts
    } catch { $res.errors += "Start menu: $($_.Exception.Message)" }
    try {
        $su = Get-WdiStartupInventory $Sid
        [IO.File]::WriteAllText((Join-Path $Directory 'startup-inventory.json'), ($su | ConvertTo-Json -Depth 6), $enc)
        [IO.File]::WriteAllText((Join-Path $Directory 'startup-inventory.txt'), (Format-WdiStartupText $su), $enc)
        $res.startup = $su.counts
    } catch { $res.errors += "Startup: $($_.Exception.Message)" }
    return $res
}

# Run directly (not dot-sourced): collect into -OutputDirectory (default: a folder on the desktop).
if ($MyInvocation.InvocationName -ne '.' -and $OutputDirectory -ne '__dot_source__') {
    $dir = $(if ($OutputDirectory) { $OutputDirectory } else { Join-Path ([Environment]::GetFolderPath('Desktop')) "WDB inventory $(Get-Date -Format 'yyyy-MM-dd HHmm')" })
    $r = Invoke-WdiInventory $dir $UserSid
    Write-Output "Inventories written to $dir$(if (@($r.errors).Count) { " (not read: $($r.errors -join '; '))" })"
}
