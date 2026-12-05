#Requires -Version 5.1
<#
.SYNOPSIS
    Windows Deployment Builder - Start Menu Organizer 1.0.1.

    1.0.1 (after deployment 6): run as SYSTEM, a per-user shortcut whose target WScript.Shell resolves
    into SYSTEM's profile is read from the path stored in the link (LinkInfo); only a link whose stored
    path is itself in SYSTEM's profile is a "SYSTEM-profile target".

.DESCRIPTION
    Cleans and organizes the Start menu shortcuts (.lnk/.url) and their folders of the all-users
    Start menu and of ONE target user. Inventory first, then one plan; Preview (the default) shows the
    plan and changes nothing, Apply executes the same plan after a verified backup, Restore puts the
    backed-up shortcuts back.

    Never: uninstalls applications, deletes targets/executables/uninstallers/manuals/configuration,
    touches the registry, MSI, services, antivirus, startup registrations, the Startup folder,
    packaged apps (WindowsApps), the pins, personal files or anything outside the permitted
    Start menu roots. Shortcuts are read with WScript.Shell (parsing only; nothing is started).
    Junctions, symbolic links and other reparse points are never followed.

    Application knowledge lives in start-menu-rules.json; the owner's choices and the catalog in
    start-menu-config.json. Contracts: docs/start-menu-organizer/contracts.md.

    Dot-sourcing the script defines the functions only (the tests do this); running it executes
    Invoke-WsmOrganizer and exits with 0 (success), 10 (warnings) or 20 (refused or failed).

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File Organize-StartMenu.ps1 -Mode Flatten
    powershell -ExecutionPolicy Bypass -File Organize-StartMenu.ps1 -Apply -ConfigPath start-menu-config.json -TargetUser S-1-5-21-...
    powershell -ExecutionPolicy Bypass -File Organize-StartMenu.ps1 -Restore
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [ValidateSet('', 'CleanOnly', 'Flatten', 'Categorize')] [string] $Mode = '',
    [switch] $Preview,
    [switch] $Apply,
    [switch] $Restore,
    [switch] $All,
    [string] $BackupId,
    [string] $TargetUser,
    [switch] $MachineOnly,
    [switch] $UserOnly,
    [string] $RulesPath,
    [string] $ConfigPath,
    [string] $ReportPath,
    [string] $BackupRoot,
    [string] $InputRoot
)

$script:WsmVersion = '1.0.1'
$script:WsmScriptPath = $PSCommandPath
$script:WsmScriptRoot = $PSScriptRoot
$script:WsmShell = $null
$script:WsmRxOptions = [Text.RegularExpressions.RegexOptions] 'IgnoreCase, CultureInvariant'
$script:WsmDriveTypes = @{}

# ------------------------------------------------------------------------------------------------
# Adapters (the ONLY places that read the computer outside the Start menu roots; replaced by tests)
# ------------------------------------------------------------------------------------------------

<# @{ sid; name; isSystem } of the account running the organizer. #>
function Get-WsmCurrentIdentity {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return @{ sid = [string] $id.User.Value; name = [string] $id.Name; isSystem = ([string] $id.User.Value -eq 'S-1-5-18') }
}

function Resolve-WsmAccountSid {
    param([string] $Name)
    return [string] (New-Object Security.Principal.NTAccount($Name)).Translate([Security.Principal.SecurityIdentifier]).Value
}

function Resolve-WsmSidName {
    param([string] $Sid)
    try { return [string] (New-Object Security.Principal.SecurityIdentifier($Sid)).Translate([Security.Principal.NTAccount]).Value } catch { return '' }
}

<# ProfileImagePath of a SID (HKLM ProfileList); '' when unknown. #>
function Get-WsmProfilePath {
    param([string] $Sid)
    try {
        $v = (Get-ItemProperty -LiteralPath "Registry::HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$Sid" -ErrorAction Stop).ProfileImagePath
        return [Environment]::ExpandEnvironmentVariables([string] $v)
    } catch { return '' }
}

<# The target user's Start Menu folder (honours folder redirection when the user's hive is loaded). #>
function Get-WsmUserStartMenuPath {
    param([string] $Sid, [string] $ProfilePath)
    $default = Join-Path $ProfilePath 'AppData\Roaming\Microsoft\Windows\Start Menu'
    try {
        $k = Get-Item -LiteralPath "Registry::HKEY_USERS\$Sid\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders" -ErrorAction Stop
        $appData = [string] $k.GetValue('AppData', '', 'DoNotExpandEnvironmentNames')
        $sm = [string] $k.GetValue('Start Menu', '', 'DoNotExpandEnvironmentNames')
        if (-not $sm) { return $default }
        if ($appData -like '%USERPROFILE%*') { $appData = $ProfilePath + $appData.Substring(13) }
        if ($sm -like '%USERPROFILE%*') { $sm = $ProfilePath + $sm.Substring(13) }
        if ($sm -like '%APPDATA%*' -and $appData -and $appData -notmatch '%') { $sm = $appData + $sm.Substring(9) }
        if ($sm -match '%') { return $default }
        return $sm
    } catch { return $default }
}

<# TRUE for SYSTEM or an elevated administrator. #>
function Test-WsmElevated {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    if ($id.User.Value -eq 'S-1-5-18') { return $true }
    return (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

<# SYSTEM and Administrators only, inheritance off, owner Administrators (the backup root the organizer creates). #>
function Set-WsmProtectedAcl {
    param([string] $Path)
    $acl = New-Object Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sid in 'S-1-5-18', 'S-1-5-32-544') {
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier($sid)), 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow')))
    }
    $acl.SetOwner((New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')))
    [IO.Directory]::SetAccessControl($Path, $acl)
}

<# '' when only SYSTEM, Administrators or TrustedInstaller own and can write $Path; else the problem. #>
function Test-WsmTrustedAcl {
    param([string] $Path)
    $trusted = 'S-1-5-18', 'S-1-5-32-544', 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'
    $acl = $(if ([IO.Directory]::Exists($Path)) { [IO.Directory]::GetAccessControl($Path) } else { [IO.File]::GetAccessControl($Path) })
    $owner = [string] $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value
    if ($owner -notin $trusted) { return "owned by $owner, not by SYSTEM or Administrators" }
    $writeMask = 2 -bor 4 -bor 16 -bor 64 -bor 256 -bor 65536 -bor 262144 -bor 524288 -bor 0x40000000 -bor 0x10000000
    foreach ($r in $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
        if ($r.AccessControlType -ne 'Allow') { continue }
        $sid = [string] $r.IdentityReference.Value
        if ($sid -in $trusted -or $sid -eq 'S-1-3-0') { continue }
        if (([int64] $r.FileSystemRights -band $writeMask) -ne 0) { return "writable by $sid" }
    }
    return ''
}

<#
    Restore trusts only backups that non-administrators cannot have written: in a real (not -InputRoot) run
    by SYSTEM or an elevated administrator, the backup root, the backup folder and its manifest must be
    owned and writable only by SYSTEM / Administrators / TrustedInstaller. Fixture runs (-InputRoot, the
    tests' temporary roots) and non-elevated runs (which can only write where the user can write anyway)
    skip this check.
#>
function Test-WsmBackupTrust {
    param($Ctx, [string] $Dir)
    if ($Ctx.inputRoot -or -not $Ctx.elevated) { return '' }
    foreach ($p in @($Ctx.backupRoot, $Dir, (Join-Path $Dir 'backup-manifest.json'))) {
        $why = Test-WsmTrustedAcl $p
        if ($why) { return "Backup not trusted, not restored: $p is $why." }
    }
    return ''
}

function Get-WsmCommonStartMenuPath { return [Environment]::GetFolderPath('CommonStartMenu') }
function Get-WsmCurrentUserStartMenuPath { return [Environment]::GetFolderPath('StartMenu') }

<# The properties of one shortcut. CreateShortcut on an existing file parses it; nothing is saved or started. #>
function Read-WsmShortcutFile {
    param([string] $Path)
    if ($Path -match '(?i)\.url$') {
        $url = ''; $icon = ''; $inSection = $false
        foreach ($line in [IO.File]::ReadAllLines($Path)) {
            if ($line -match '^\s*\[(.+)\]\s*$') { $inSection = ($Matches[1] -eq 'InternetShortcut'); continue }
            if (-not $inSection) { continue }
            if ($line -match '^\s*URL\s*=\s*(.*)$' -and -not $url) { $url = $Matches[1].Trim() }
            elseif ($line -match '^\s*IconFile\s*=\s*(.*)$') { $icon = $Matches[1].Trim() }
        }
        return @{ target = $url; arguments = ''; workingDirectory = ''; icon = $icon; description = '' }
    }
    if (-not $script:WsmShell) { $script:WsmShell = New-Object -ComObject WScript.Shell }
    $s = $script:WsmShell.CreateShortcut($Path)
    $target = [string] $s.TargetPath
    $targetSource = 'shell'
    # After deployment 6: a target in SYSTEM's profile is how a per-user shortcut reads when the reader
    # runs as SYSTEM; the path stored in the link (LinkInfo) is the real one, when it is outside SYSTEM's profile.
    if ($target -match '(?i)\\(System32|SysWOW64|Sysnative)\\config\\systemprofile\\') {
        $stored = Get-WsmLinkInfoPath ([IO.File]::ReadAllBytes($Path))
        if ($stored -and $stored -notmatch '(?i)\\(System32|SysWOW64|Sysnative)\\config\\systemprofile\\') { $target = $stored; $targetSource = 'linkInfo' }
    }
    if (-not $target) {
        # A .lnk to a web address keeps it in its item ID list (TargetPath is empty): read the URL text from the file bytes.
        $bytes = [IO.File]::ReadAllBytes($Path)
        $texts = @([Text.Encoding]::Unicode.GetString($bytes), [Text.Encoding]::ASCII.GetString($bytes))
        if ($bytes.Length -gt 1) { $texts += [Text.Encoding]::Unicode.GetString($bytes, 1, $bytes.Length - 1) }
        foreach ($text in $texts) {
            if ($text -match '(?i)\bhttps?://[^\x00-\x20"<>]+') { $target = $Matches[0]; break }
        }
    }
    return @{ target = $target; arguments = [string] $s.Arguments; workingDirectory = [string] $s.WorkingDirectory; icon = [string] $s.IconLocation; description = [string] $s.Description; targetSource = $targetSource }
}

<#
    After deployment 6: the absolute target path stored in the .lnk file itself (MS-SHLLINK LinkInfo:
    LocalBasePath + CommonPathSuffix, the Unicode fields when present), or ''. Read-only parsing of the
    file's bytes. Run as SYSTEM, WScript.Shell resolves a per-user shortcut's item ID list (a known
    folder such as Local AppData) against SYSTEM's own profile and reports
    C:\Windows\System32\config\systemprofile\...; the path the installer stored in the link is the
    user's. Nothing is rewritten: this is what the shortcut file itself says.
#>
function Get-WsmLinkInfoPath {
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


<# Packaged (AppX/MSIX/Store) apps: @( @{ name; appId } ). Fixture mode reads <InputRoot>\packaged-apps.json. #>
function Get-WsmPackagedApps {
    param([string] $Sid, [bool] $OtherUser, [string] $InputRoot)
    $list = New-Object Collections.Generic.List[object]
    if ($InputRoot) {
        $f = Join-Path $InputRoot 'packaged-apps.json'
        if ([IO.File]::Exists($f)) { foreach ($a in @((ConvertFrom-Json ([IO.File]::ReadAllText($f))).apps)) { $list.Add(@{ name = [string] $a.name; appId = [string] $a.appId }) } }
        return , $list
    }
    if ($OtherUser) {
        foreach ($p in @(Get-AppxPackage -User $Sid -ErrorAction Stop)) {
            if ($p.IsFramework -or $p.IsResourcePackage) { continue }
            $list.Add(@{ name = [string] $p.Name; appId = [string] $p.PackageFamilyName })
        }
    } else {
        foreach ($a in @(Get-StartApps -ErrorAction Stop)) { if ([string] $a.AppID -like '*!*') { $list.Add(@{ name = [string] $a.Name; appId = [string] $a.AppID }) } }
    }
    return , $list
}

# ------------------------------------------------------------------------------------------------
# Small helpers (pure)
# ------------------------------------------------------------------------------------------------

<# JSON objects -> ordered hashtables, arrays -> object[] (StrictMode-safe access with ['key']). #>
function ConvertTo-WsmData {
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [Management.Automation.PSCustomObject]) {
        $h = [ordered]@{}
        foreach ($p in $Value.PSObject.Properties) { $h[$p.Name] = ConvertTo-WsmData $p.Value }
        return $h
    }
    if ($Value -is [Collections.IList] -and $Value -isnot [string]) {
        $l = New-Object Collections.Generic.List[object]
        foreach ($i in $Value) { $l.Add((ConvertTo-WsmData $i)) }
        return , $l.ToArray()
    }
    return $Value
}

function Read-WsmJsonFile {
    param([string] $Path)
    return ConvertTo-WsmData (ConvertFrom-Json ([IO.File]::ReadAllText($Path)))
}

function Get-WsmList {
    param($Table, [string] $Key)
    # Unrolled on purpose: callers collect with @(Get-WsmList ...).
    if ($null -eq $Table -or -not $Table.Contains($Key) -or $null -eq $Table[$Key]) { return }
    return @($Table[$Key])
}

function Get-WsmText {
    param($Table, [string] $Key, [string] $Default = '')
    if ($null -eq $Table -or -not $Table.Contains($Key) -or $null -eq $Table[$Key]) { return $Default }
    return [string] $Table[$Key]
}

function New-WsmSet {
    param([object[]] $Items)
    $s = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($i in @($Items)) { if ($null -ne $i -and [string] $i) { [void] $s.Add([string] $i) } }
    return , $s
}

function New-WsmRegex {
    param([string] $Pattern)
    if (-not $Pattern) { return $null }
    return New-Object Text.RegularExpressions.Regex($Pattern, $script:WsmRxOptions)
}

function New-WsmRegexFromList {
    param([object[]] $Patterns)
    $p = @(@($Patterns) | Where-Object { $_ } | ForEach-Object { "(?:$_)" })
    if (-not $p.Count) { return $null }
    return New-WsmRegex ($p -join '|')
}

function Test-WsmRx {
    param($Regex, [string] $Text)
    return ($null -ne $Regex -and $null -ne $Text -and $Regex.IsMatch($Text))
}

function New-WsmRefusal {
    param([string] $Message)
    $ex = New-Object InvalidOperationException("REFUSED: $Message")
    $ex.Data['wsmRefused'] = $true
    return $ex
}

function Get-WsmHash {
    param([string] $Path)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        try { return ([BitConverter]::ToString($sha.ComputeHash($fs)) -replace '-', '') } finally { $fs.Dispose() }
    } finally { $sha.Dispose() }
}

<#
    TRUE when $Path is $Root or below it. Rejects '..' segments outright, device and long-path
    prefixes and alternate data streams; then compares the normalized full paths (GetFullPath),
    case-insensitively, with a trailing separator (so C:\Root2 is not inside C:\Root).
#>
function Test-WsmInsideRoot {
    param([string] $Path, [string] $Root)
    if (-not $Path -or -not $Root) { return $false }
    if ($Path -match '(^|[\\/])\.\.([\\/]|$)') { return $false }
    if ($Path -match '^[\\/]{2}[?.][\\/]' -or $Path -match '^.{2,}:') { return $false }
    try {
        $full = [IO.Path]::GetFullPath($Path).TrimEnd('\')
        $r = [IO.Path]::GetFullPath($Root).TrimEnd('\')
    } catch { return $false }
    if ($full.Equals($r, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    return $full.StartsWith($r + '\', [StringComparison]::OrdinalIgnoreCase)
}

<# TRUE when an existing folder between $Root (exclusive) and $Path is a reparse point. #>
function Test-WsmReparseOnPath {
    param([string] $Path, [string] $Root)
    $r = [IO.Path]::GetFullPath($Root).TrimEnd('\')
    $p = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    while ($p.Length -gt $r.Length) {
        if ([IO.Directory]::Exists($p) -or [IO.File]::Exists($p)) {
            if (([IO.File]::GetAttributes($p) -band [IO.FileAttributes]::ReparsePoint) -ne 0) { return $true }
        }
        $p = [IO.Path]::GetDirectoryName($p)
        if (-not $p) { break }
    }
    return $false
}

<# A path the organizer may change: inside the scope's Programs folder, never Startup, no reparse point on the way. #>
function Assert-WsmPermitted {
    param([string] $Path, $Root)
    if (-not (Test-WsmInsideRoot $Path $Root.programs) -or [IO.Path]::GetFullPath($Path).TrimEnd('\').Equals($Root.programs.TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase)) { throw "Outside the permitted Start menu root: $Path" }
    if ((Test-WsmInsideRoot $Path (Join-Path $Root.programs 'Startup'))) { throw "The Startup folder is never changed: $Path" }
    if (Test-WsmReparseOnPath $Path $Root.programs) { throw "A junction or symbolic link is on the path: $Path" }
}

function Get-WsmRelative {
    param([string] $Root, [string] $Path)
    if ($Path.Length -le $Root.Length) { return '' }
    return $Path.Substring($Root.Length).TrimStart('\')
}

function Get-WsmParentFolder {
    param([string] $Rel)
    $i = $Rel.LastIndexOf('\')
    if ($i -lt 0) { return '' }
    return $Rel.Substring(0, $i)
}

function Get-WsmLeaf {
    param([string] $Rel)
    $i = $Rel.LastIndexOf('\')
    if ($i -lt 0) { return $Rel }
    return $Rel.Substring($i + 1)
}

function Join-WsmRel {
    param([string] $A, [string] $B)
    if (-not $A) { return $B }
    if (-not $B) { return $A }
    return "$A\$B"
}

function Test-WsmValidName {
    param([string] $Name)
    if (-not $Name -or $Name.Trim() -ne $Name -or $Name.EndsWith('.') -or $Name -in '.', '..') { return $false }
    if ($Name.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -ge 0 -or $Name.Contains('*') -or $Name.Contains('\') -or $Name.Contains('/')) { return $false }
    if ($Name -match '(?i)^(con|prn|aux|nul|com\d|lpt\d)$' -or $Name.Length -gt 120) { return $false }
    return $true
}

# ------------------------------------------------------------------------------------------------
# Rules and configuration
# ------------------------------------------------------------------------------------------------

function Get-WsmOptionDefaults {
    return [ordered]@{
        removeUninstallers = $true; removeDocumentation = $true; removeWebsiteLinks = $true; removePromotional = $true
        removeLicenseReadme = $true; removeReleaseNotes = $true; removeDuplicates = $true; flattenSingleAppFolders = $true
        flattenPublisherFolders = $true; removeEmptyFolders = $true; simplifyNames = $true; removePublisherPrefixes = $true
        preserveCollections = $true; aggressiveCleanup = $true
    }
}

function Import-WsmRules {
    param([string] $Path)
    $raw = Read-WsmJsonFile $Path
    $R = @{ version = (Get-WsmText $raw 'version'); path = $Path }
    $p = $raw['protected']
    $R.protectedFolders = New-WsmSet (Get-WsmList $p 'folders')
    $R.protectedNames = New-WsmSet (Get-WsmList $p 'names')
    $R.pinnedLinks = New-WsmSet (Get-WsmList $p 'pinnedLinks')
    $R.protectedNameRx = New-WsmRegexFromList (Get-WsmList $p 'namePatterns')
    $R.protectedTargetRx = New-WsmRegexFromList (Get-WsmList $p 'targetPatterns')
    $R.systemProfileRx = New-WsmRegex (Get-WsmText $raw 'systemProfilePattern')
    $u = $raw['uninstaller']
    $R.uninstTargetRx = New-WsmRegex (Get-WsmText $u 'targetFilePattern')
    $R.msiexecRx = New-WsmRegex (Get-WsmText $u 'msiexecPattern')
    $R.msiexecArgsRx = New-WsmRegex (Get-WsmText $u 'msiexecUninstallArguments')
    $R.uninstNameRx = New-WsmRegex (Get-WsmText $u 'namePattern')
    $R.uninstArgRx = New-WsmRegex (Get-WsmText $u 'argumentEvidence')
    $R.uninstTargetEvidenceRx = New-WsmRegex (Get-WsmText $u 'targetEvidence')
    $d = $raw['documentation']
    $R.docExt = New-WsmSet (Get-WsmList $d 'extensions')
    $R.docViewers = New-WsmSet (Get-WsmList $d 'viewers')
    $R.docViewerArgsRx = New-WsmRegex (Get-WsmText $d 'viewerArgumentPattern')
    $R.licenseRx = New-WsmRegex (Get-WsmText $d 'licenseReadmePattern')
    $R.releaseRx = New-WsmRegex (Get-WsmText $d 'releaseNotesPattern')
    $R.manualRx = New-WsmRegex (Get-WsmText $d 'manualPattern')
    $w = $raw['website']
    $R.browsers = New-WsmSet (Get-WsmList $w 'browsers')
    $R.pwaExe = New-WsmSet (Get-WsmList $w 'pwaExecutables')
    $R.pwaArgsRx = New-WsmRegex (Get-WsmText $w 'pwaArgumentPattern')
    $R.linkNameRx = New-WsmRegex (Get-WsmText $w 'publisherLinkNamePattern')
    $R.promoRx = New-WsmRegex (Get-WsmText $w 'promotionalNamePattern')
    $n = $raw['naming']
    $R.trademarkRx = New-WsmRegex (Get-WsmText $n 'trademarkPattern')
    $arch = Get-WsmText $n 'architectureStripPattern'
    $R.archParenRx = New-WsmRegex "\s*[\(\[]\s*(?:$arch)\s*[\)\]]\s*$"
    $R.archTailRx = New-WsmRegex "\s+(?:$arch)\s*$"
    $R.archInParenRx = New-WsmRegex "\s+(?:$arch)\s*\)\s*$"
    $R.versionRx = New-WsmRegex (Get-WsmText $n 'versionSuffixPattern')
    $R.publisherSuffixRx = New-WsmRegex (Get-WsmText $n 'publisherSuffixPattern')
    $R.genericWords = New-WsmSet (Get-WsmList $n 'genericFolderWords')
    $R.publisherPrefixes = New-Object Collections.Generic.List[object]
    foreach ($pp in @(Get-WsmList $raw 'publisherPrefixes')) {
        $R.publisherPrefixes.Add(@{ prefix = (Get-WsmText $pp 'prefix'); publishers = (New-WsmSet (Get-WsmList $pp 'publishers')); keep = (New-WsmSet (Get-WsmList $pp 'keep')) })
    }
    $R.categoryNames = @{}
    $cn = $raw['categoryNames']
    if ($cn) { foreach ($k in @($cn.Keys)) { $R.categoryNames[$k] = [string] $cn[$k] } }
    $R.publisherCategories = @{}
    $pc = $raw['publisherCategories']
    if ($pc) { foreach ($k in @($pc.Keys)) { $R.publisherCategories[$k] = [string] $pc[$k] } }
    $R.categoryHints = New-Object Collections.Generic.List[object]
    foreach ($h in @(Get-WsmList $raw 'categoryHints')) { $R.categoryHints.Add(@{ rx = (New-WsmRegex (Get-WsmText $h 'targetPattern')); category = (Get-WsmText $h 'category') }) }
    # Applications.
    $R.apps = @{}
    $R.appList = New-Object Collections.Generic.List[object]
    $R.exeIndex = @{}
    $R.hosts = New-Object Collections.Generic.List[object]
    $apps = $raw['apps']
    foreach ($id in @($apps.Keys)) {
        $a = $apps[$id]
        $m = $a['match']
        $app = @{
            id = $id; displayName = (Get-WsmText $a 'displayName' $id); publisher = (Get-WsmText $a 'publisher'); category = (Get-WsmText $a 'category')
            wingetIds = (New-WsmSet (Get-WsmList $a 'wingetIds')); appManagement = [bool] ($a.Contains('appManagement') -and $a['appManagement'])
            nameRx = (New-WsmRegexFromList (Get-WsmList $m 'names')); folderRx = (New-WsmRegexFromList (Get-WsmList $m 'folders'))
            rename = @{}; websites = @(Get-WsmList $a 'websites'); variants = (New-Object Collections.Generic.List[object]); uninstallers = (New-Object Collections.Generic.List[object])
            collection = $a['collection']
        }
        $rn = $a['rename']
        if ($rn) { foreach ($k in @($rn.Keys)) { $app.rename[$k] = [string] $rn[$k] } }
        foreach ($t in @(Get-WsmList $m 'targets')) { if (-not $R.exeIndex.Contains($t)) { $R.exeIndex[$t] = $app } }
        foreach ($h in $app.websites) { $R.hosts.Add(@{ host = ([string] $h).ToLowerInvariant(); app = $app }) }
        foreach ($v in @(Get-WsmList $a 'variants')) {
            $app.variants.Add(@{ id = (Get-WsmText $v 'id'); nameRx = (New-WsmRegex (Get-WsmText $v 'name')); argsRx = (New-WsmRegex (Get-WsmText $v 'arguments'))
                                 kind = (Get-WsmText $v 'kind' 'alternateLaunch'); action = (Get-WsmText $v 'action' 'remove'); reason = (Get-WsmText $v 'reason') })
        }
        foreach ($x in @(Get-WsmList $a 'uninstallers')) { $app.uninstallers.Add(@{ targetRx = (New-WsmRegex (Get-WsmText $x 'target')); argsRx = (New-WsmRegex (Get-WsmText $x 'arguments')) }) }
        $R.apps[$id] = $app
        $R.appList.Add($app)
    }
    return $R
}

<# The configuration with defaults; warnings for anything ignored. #>
function Import-WsmConfig {
    param([string] $Path, $Rules, [Collections.Generic.List[string]] $Warnings)
    $C = @{ present = $false; mode = ''; options = (Get-WsmOptionDefaults); grouping = 'category'; sortPrefix = ''; categories = @{}; rootApps = (New-WsmSet @()); catalog = (New-Object Collections.Generic.List[object]) }
    if (-not $Path) { return $C }
    $raw = Read-WsmJsonFile $Path
    $C.present = $true
    $C.mode = Get-WsmText $raw 'mode'
    if ($C.mode -and $C.mode -notin 'CleanOnly', 'Flatten', 'Categorize') { $Warnings.Add("Unknown mode '$($C.mode)' in the configuration: Flatten used."); $C.mode = 'Flatten' }
    $o = $raw['options']
    if ($o) {
        foreach ($k in @($o.Keys)) {
            if ($C.options.Contains($k)) { $C.options[$k] = [bool] $o[$k] } else { $Warnings.Add("Unknown option '$k' ignored.") }
        }
    }
    $g = Get-WsmText $raw 'grouping' 'category'
    if ($g -notin 'category', 'publisher') { $Warnings.Add("Unknown grouping '$g': category used."); $g = 'category' }
    $C.grouping = $g
    $sp = Get-WsmText $raw 'sortPrefix'
    if ($sp -and ($sp.Length -gt 5 -or $sp.Contains('*') -or $sp.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -ge 0 -or $sp.Contains('.'))) { $Warnings.Add("sortPrefix '$sp' is not a valid folder-name prefix: ignored."); $sp = '' }
    $C.sortPrefix = $sp
    $cats = $raw['categories']
    if ($cats) {
        foreach ($k in @($cats.Keys)) {
            $v = [string] $cats[$k]
            if (-not $Rules.categoryNames.Contains($k)) { $Warnings.Add("Unknown category key '$k' ignored."); continue }
            if (-not (Test-WsmValidName ($sp + $v))) { $Warnings.Add("Category folder name '$v' ($k) is not a valid folder name: '$($Rules.categoryNames[$k])' used."); continue }
            $C.categories[$k] = $v
        }
    }
    $C.rootApps = New-WsmSet (Get-WsmList $raw 'rootApps')
    foreach ($ce in @(Get-WsmList $raw 'catalog')) {
        if (-not $ce) { continue }
        $C.catalog.Add(@{ id = (Get-WsmText $ce 'id'); displayName = (Get-WsmText $ce 'displayName'); publisher = (Get-WsmText $ce 'publisher'); packageIdentifier = (Get-WsmText $ce 'packageIdentifier')
                          category = (Get-WsmText $ce 'category'); detectNames = @(Get-WsmList $ce 'detectNames'); homepage = (Get-WsmText $ce 'homepage') })
    }
    return $C
}

# ------------------------------------------------------------------------------------------------
# Inventory
# ------------------------------------------------------------------------------------------------

<# Walks one Start Menu root without following reparse points. #>
function Get-WsmTree {
    param($Root, [Collections.Generic.List[string]] $Errors)
    $res = @{ files = (New-Object Collections.Generic.List[object]); folders = @{}; reparse = (New-Object Collections.Generic.List[object]) }
    if (-not [IO.Directory]::Exists($Root.path)) { return $res }
    $stack = New-Object Collections.Generic.Stack[string]
    $stack.Push($Root.path)
    $res.folders[''] = @{ rel = ''; path = $Root.path; desktopIni = ''; other = 0; reparse = 0; attributes = [int] [IO.File]::GetAttributes($Root.path); localized = (New-WsmSet @()) }
    while ($stack.Count) {
        $dir = $stack.Pop()
        $rel = Get-WsmRelative $Root.path $dir
        $info = $res.folders[$rel]
        $di = New-Object IO.DirectoryInfo($dir)
        try { $subs = $di.GetDirectories(); $files = $di.GetFiles() } catch { $Errors.Add("Not read: $dir ($($_.Exception.Message))"); continue }
        foreach ($sub in $subs) {
            $srel = Join-WsmRel $rel $sub.Name
            if (($sub.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                $res.reparse.Add([ordered]@{ scope = $Root.scope; path = $sub.FullName; relativePath = $srel; type = 'folder'; action = 'skip'; reason = 'Junction, symbolic link or other reparse point: never followed, never changed.' })
                $info.reparse++
                continue
            }
            $res.folders[$srel] = @{ rel = $srel; path = $sub.FullName; desktopIni = ''; other = 0; reparse = 0; attributes = [int] $sub.Attributes; localized = (New-WsmSet @()) }
            $stack.Push($sub.FullName)
        }
        foreach ($f in $files) {
            $frel = Join-WsmRel $rel $f.Name
            if (($f.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                $res.reparse.Add([ordered]@{ scope = $Root.scope; path = $f.FullName; relativePath = $frel; type = 'file'; action = 'skip'; reason = 'Symbolic link or other reparse point: never followed, never changed.' })
                $info.reparse++
                continue
            }
            if ($f.Name -ieq 'desktop.ini') {
                $info.desktopIni = $f.FullName
                try {
                    $inLoc = $false
                    foreach ($line in [IO.File]::ReadAllLines($f.FullName)) {
                        if ($line -match '^\s*\[(.+)\]\s*$') { $inLoc = ($Matches[1] -eq 'LocalizedFileNames'); continue }
                        if ($inLoc -and $line -match '^\s*([^=]+?)\s*=') { [void] $info.localized.Add($Matches[1]) }
                    }
                } catch { }
                continue
            }
            $res.files.Add(@{ path = $f.FullName; rel = $frel; folderRel = $rel; name = $f.Name; ext = $f.Extension.ToLowerInvariant(); attributes = [int] $f.Attributes })
        }
    }
    return $res
}

<# 'yes' | 'no' | 'advertised' | 'shell' | 'url' | 'unknown' (not reliably verifiable: network paths). #>
function Get-WsmTargetState {
    param([string] $Target, [string] $Type)
    if ($Type -eq 'url' -or $Target -match '^[a-zA-Z][a-zA-Z0-9+.-]+:') { return 'url' }
    if (-not $Target -or $Target.StartsWith('::{') -or $Target -match '(?i)^shell:') { return 'shell' }
    if ($Target -match '(?i)\\Installer\\\{[0-9A-F-]{36}\}\\') { return 'advertised' }
    $t = [Environment]::ExpandEnvironmentVariables($Target)
    if ($t.StartsWith('\\')) { return 'unknown' }
    if ($t -match '^([a-zA-Z]):') {
        $letter = $Matches[1].ToUpperInvariant()
        if (-not $script:WsmDriveTypes.Contains($letter)) {
            $dt = 'Unknown'
            try { $dt = [string] (New-Object IO.DriveInfo($letter)).DriveType } catch { }
            $script:WsmDriveTypes[$letter] = $dt
        }
        if ($script:WsmDriveTypes[$letter] -in 'Network', 'NoRootDirectory', 'CDRom') { return 'unknown' }
    }
    try { if ([IO.File]::Exists($t) -or [IO.Directory]::Exists($t)) { return 'yes' } } catch { return 'unknown' }
    return 'no'
}

function New-WsmEntry {
    param($Root, $File, [Collections.Generic.List[string]] $Errors)
    $type = $(if ($File.ext -eq '.lnk') { 'lnk' } elseif ($File.ext -eq '.url') { 'url' } else { 'other' })
    $inPrograms = ($File.rel -like 'Programs\*')
    $folder = ''
    if ($inPrograms) { $folder = Get-WsmParentFolder ($File.rel.Substring(9)) }
    $e = [ordered]@{
        id = ''; name = [IO.Path]::GetFileNameWithoutExtension($File.name); fileName = $File.name; ext = $File.ext; type = $type; scope = $Root.scope
        path = $File.path; relativePath = $File.rel; folder = $folder; inPrograms = $inPrograms; attributes = $File.attributes
        target = ''; targetSource = 'shell'; arguments = ''; workingDirectory = ''; icon = ''; description = ''; targetExists = ''
        publisher = ''; appId = ''; folderAppId = ''; catalogId = ''; wingetId = ''; displayName = ''; category = ''; categorySource = ''; collection = ''
        kind = ''; action = 'keep'; destination = ''; newName = ''; reason = ''; rule = ''; result = ''; error = ''
        movable = $false; loose = $false; flattened = $false; renamed = $false; categorized = $false; localized = $false; readError = ''
    }
    if ($type -ne 'other') {
        try {
            $p = Read-WsmShortcutFile $File.path
            $e.target = [string] $p.target; $e.arguments = [string] $p.arguments; $e.workingDirectory = [string] $p.workingDirectory; $e.icon = [string] $p.icon; $e.description = [string] $p.description
            # After deployment 6: where the target came from (shell = WScript.Shell, linkInfo = the path stored in the link, read as SYSTEM).
            if ($p.ContainsKey('targetSource') -and $p.targetSource -eq 'linkInfo') { $e.targetSource = 'linkInfo' }
        } catch { $e.readError = $_.Exception.Message; $Errors.Add("Not read: $($File.path) ($($_.Exception.Message))") }
        $e.targetExists = $(if ($e.readError) { 'unknown' } else { Get-WsmTargetState $e.target $type })
    }
    return $e
}

<# One pass over the permitted roots: entries, folders, reparse points. #>
function Get-WsmInventory {
    param($Ctx)
    $inv = @{ entries = (New-Object Collections.Generic.List[object]); trees = @{}; reparse = (New-Object Collections.Generic.List[object]); errors = (New-Object Collections.Generic.List[string]) }
    foreach ($root in $Ctx.roots) {
        $tree = Get-WsmTree $root $inv.errors
        $inv.trees[$root.scope] = $tree
        foreach ($r in $tree.reparse) { $inv.reparse.Add($r) }
        foreach ($f in $tree.files) {
            $e = New-WsmEntry $root $f $inv.errors
            if ($e.inPrograms) {
                $fk = Join-WsmRel 'Programs' $e.folder
                if ($tree.folders.Contains($fk) -and $tree.folders[$fk].localized.Contains($e.fileName)) { $e.localized = $true }
            }
            $inv.entries.Add($e)
        }
    }
    $i = 0
    foreach ($e in @($inv.entries | Sort-Object { $_.scope }, { $_.relativePath })) { $i++; $e.id = 'e{0:D4}' -f $i }
    return $inv
}

# ------------------------------------------------------------------------------------------------
# Classification (pure: rules + configuration + inventory)
# ------------------------------------------------------------------------------------------------

function Get-WsmExeName {
    param([string] $Target)
    if (-not $Target -or $Target -match '^[a-zA-Z][a-zA-Z0-9+.-]+:(?!\\)') { return '' }
    try { return [IO.Path]::GetFileName($Target) } catch { return '' }
}

function Get-WsmUrl {
    param($E, $R)
    if ($E.target -match '(?i)^https?://') { return $E.target }
    $exe = Get-WsmExeName $E.target
    if ($exe -and $R.browsers.Contains($exe) -and $E.arguments -match '(?i)(https?://\S+)') { return $Matches[1].Trim('"') }
    if ($exe -like '*.url') {
        # A .lnk to an Internet shortcut file (PuTTY's website.url): its URL, read without opening it.
        $t = [Environment]::ExpandEnvironmentVariables($E.target)
        try { if ([IO.File]::Exists($t)) { $u = [string] (Read-WsmShortcutFile $t).target; if ($u -match '(?i)^https?://') { return $u } } } catch { }
        return $E.target
    }
    return ''
}

function Get-WsmHost {
    param([string] $Url)
    try { $h = ([Uri] $Url).Host.ToLowerInvariant() } catch { return '' }
    if ($h.StartsWith('www.')) { $h = $h.Substring(4) }
    return $h
}

function Get-WsmNormalPublisher {
    param([string] $Publisher, $R)
    $p = ([string] $Publisher).Trim()
    for ($i = 0; $i -lt 3; $i++) { $q = $R.publisherSuffixRx.Replace($p, '').Trim(); if ($q -eq $p) { break }; $p = $q }
    return $p
}

<# Identity by target executable, then by name rule. #>
function Set-WsmIdentity {
    param($E, $R)
    $exe = Get-WsmExeName $E.target
    if ($exe -and $R.exeIndex.Contains($exe)) { $E.appId = $R.exeIndex[$exe].id; return }
    foreach ($a in $R.appList) { if ($a.nameRx -and $a.nameRx.IsMatch($E.name)) { $E.appId = $a.id; return } }
}

<# 'Name' without trademarks and 64-bit labels (32-bit and other distinguishing labels stay). #>
function Get-WsmArchStripped {
    param([string] $Name, $R)
    $n = $Name
    if ($R.archParenRx.IsMatch($n)) { $n = $R.archParenRx.Replace($n, '') }
    elseif ($R.archInParenRx.IsMatch($n)) { $n = $R.archInParenRx.Replace($n, ')') }
    elseif ($R.archTailRx.IsMatch($n)) { $n = $R.archTailRx.Replace($n, '') }
    return $n.Trim()
}

function Get-WsmCleanName {
    param([string] $Name, $R)
    $n = $Name
    if ($R.trademarkRx) { $n = $R.trademarkRx.Replace($n, '') }
    return ($n -replace '\s{2,}', ' ').Trim()
}

function Test-WsmProtected {
    param($E, $R)
    $top = $E.folder.Split('\')[0]
    if ($E.folder -and $R.protectedFolders.Contains($top)) { return "Windows or WDB folder '$top' is protected." }
    if (-not $E.folder -and $R.pinnedLinks.Contains($E.fileName) -and $E.scope -eq 'machine') { return 'Pinned by WDB (desktopAppLink): never renamed or moved.' }
    if ($R.protectedNames.Contains($E.name)) { return 'Windows shortcut protected by name.' }
    if ((Test-WsmRx $R.protectedNameRx $E.name) -or (Test-WsmRx $R.protectedTargetRx $E.target) -or (Test-WsmRx $R.protectedTargetRx $E.arguments)) { return 'Windows Deployment Builder shortcut: protected.' }
    return ''
}

function Get-WsmUninstallerRule {
    param($E, $R, $FolderApp)
    $exe = Get-WsmExeName $E.target
    if (-not $exe) { return '' }
    if ($R.uninstTargetRx.IsMatch($exe)) { return 'uninstaller.target' }
    if ($R.msiexecRx.IsMatch($exe) -and (Test-WsmRx $R.msiexecArgsRx $E.arguments)) { return 'uninstaller.msiexec' }
    foreach ($a in @($FolderApp, $(if ($E.appId) { $R.apps[$E.appId] } else { $null }))) {
        if (-not $a) { continue }
        foreach ($u in $a.uninstallers) {
            if ((Test-WsmRx $u.targetRx $exe) -and (-not $u.argsRx -or (Test-WsmRx $u.argsRx $E.arguments))) { return "uninstaller.app:$($a.id)" }
        }
    }
    if ((Test-WsmRx $R.uninstNameRx $E.name) -and ((Test-WsmRx $R.uninstArgRx $E.arguments) -or (Test-WsmRx $R.uninstTargetEvidenceRx ([IO.Path]::GetFileNameWithoutExtension($exe))))) { return 'uninstaller.name+evidence' }
    return ''
}

function Get-WsmDocKind {
    param([string] $Text, $R)
    if (Test-WsmRx $R.releaseRx $Text) { return 'releaseNotes' }
    if (Test-WsmRx $R.licenseRx $Text) { return 'licenseReadme' }
    return 'documentation'
}

function Set-WsmKind {
    param($E, [string] $Kind, [string] $Rule, [string] $Reason, [string] $Option, $O)
    $E.kind = $Kind; $E.rule = $Rule
    if ($Option) {
        if ($O[$Option]) { $E.action = 'remove'; $E.reason = $Reason }
        else { $E.action = 'keep'; $E.reason = "$Reason Kept: option $Option is off." }
    } else { $E.reason = $Reason }
}

function Get-WsmKindOption {
    param([string] $Kind)
    switch ($Kind) {
        'uninstaller' { return 'removeUninstallers' }
        'documentation' { return 'removeDocumentation' }
        'licenseReadme' { return 'removeLicenseReadme' }
        'releaseNotes' { return 'removeReleaseNotes' }
        'website' { return 'removeWebsiteLinks' }
        'promotional' { return 'removePromotional' }
        'alternateLaunch' { return 'aggressiveCleanup' }
        'duplicate' { return 'removeDuplicates' }
    }
    return ''
}

function Invoke-WsmClassify {
    param($E, $Ctx, $FolderApp)
    $R = $Ctx.rules; $O = $Ctx.options
    if (-not $E.inPrograms) { $E.kind = 'outsidePrograms'; $E.action = 'skip'; $E.reason = 'In the Start Menu folder outside Programs: reported only, never changed.'; return }
    if ($E.relativePath -like 'Programs\Startup\*' -or $E.relativePath -like 'Programs\StartUp\*') { $E.kind = 'startup'; $E.action = 'protect'; $E.reason = 'Startup folder: a separate, protected scope; never changed.'; return }
    if ($E.type -eq 'other') { $E.kind = 'other'; $E.action = 'skip'; $E.reason = 'Not a shortcut: never counted as an application, never changed.'; return }
    $prot = Test-WsmProtected $E $R
    if ($prot) { $E.kind = 'protected'; $E.action = 'protect'; $E.reason = $prot; $E.rule = 'protected'; return }
    if ($E.target -and (Test-WsmRx $R.systemProfileRx $E.target)) { $E.kind = 'systemProfileTarget'; $E.action = 'keep'; $E.rule = 'systemProfile'; $E.reason = "The path stored in the shortcut is in the SYSTEM profile (the application was installed as SYSTEM): kept as is and reported; never rewritten."; return }
    $app = $(if ($E.appId) { $R.apps[$E.appId] } else { $null })
    # Explicit variant classifications (alternate launch modes, app-specific documentation).
    foreach ($a in @($app, $FolderApp)) {
        if (-not $a) { continue }
        foreach ($v in $a.variants) {
            if (-not $v.nameRx -and -not $v.argsRx) { continue }
            $hit = ($v.nameRx -and $v.nameRx.IsMatch($E.name)) -or ($v.argsRx -and $v.argsRx.IsMatch($E.arguments))
            if (-not $hit) { continue }
            if ($v.action -eq 'keep') { $E.kind = 'app'; $E.rule = "variant:$($v.id)"; $E.reason = $v.reason; return }
            Set-WsmKind $E $v.kind "variant:$($v.id)" $v.reason (Get-WsmKindOption $v.kind) $O
            return
        }
    }
    $isManager = ($app -and $app.appManagement)
    if (-not $isManager) {
        $u = Get-WsmUninstallerRule $E $R $FolderApp
        if ($u) { Set-WsmKind $E 'uninstaller' $u 'Uninstaller shortcut: Settings > Apps uninstalls the application; the uninstaller itself and its registration stay.' 'removeUninstallers' $O; return }
    }
    $exe = Get-WsmExeName $E.target
    # Web links, PWAs, promotional links.
    if ($exe -and $R.pwaExe.Contains($exe) -and (Test-WsmRx $R.pwaArgsRx $E.arguments)) { $E.kind = 'pwa'; $E.rule = 'website.pwa'; $E.reason = 'Installed web app (PWA): kept in place; the browser manages it.'; return }
    if ($exe -and $R.browsers.Contains($exe) -and $E.arguments -match '(?i)--app=') { $E.kind = 'pwa'; $E.rule = 'website.app-window'; $E.reason = 'Web app window: kept in place.'; return }
    $url = Get-WsmUrl $E $R
    if ($url) {
        $h = Get-WsmHost $url
        $hostApp = $null
        foreach ($x in $R.hosts) { if ($h -eq $x.host -or $h.EndsWith('.' + $x.host)) { $hostApp = $x.app; break } }
        if (-not $hostApp) { foreach ($c in $Ctx.config.catalog) { if ($c.homepage) { $ch = Get-WsmHost $c.homepage; if ($ch -and ($h -eq $ch -or $h.EndsWith('.' + $ch))) { $hostApp = @{ id = $c.id; displayName = $c.displayName; publisher = $c.publisher }; break } } } }
        $provided = ''
        if ($hostApp) {
            $mentions = ($hostApp.displayName -and $E.name.IndexOf($hostApp.displayName, [StringComparison]::OrdinalIgnoreCase) -ge 0) -or ($hostApp.publisher -and $E.name.IndexOf((Get-WsmNormalPublisher $hostApp.publisher $R), [StringComparison]::OrdinalIgnoreCase) -ge 0)
            $linkName = (Test-WsmRx $R.linkNameRx $E.name) -or (Test-WsmRx $R.manualRx $E.name) -or (Test-WsmRx $R.promoRx $E.name)
            if (($FolderApp -and $FolderApp.id -eq $hostApp.id) -or ($mentions -and $linkName)) { $provided = "website.host:$($hostApp.id)" }
        }
        $appFolder = $E.folder -and ($FolderApp -or ($Ctx.appFolders -and $Ctx.appFolders.Contains("$($E.scope)|$($E.folder.Split('\')[0])")))
        if (-not $provided -and $appFolder -and ((Test-WsmRx $R.linkNameRx $E.name) -or (Test-WsmRx $R.manualRx $E.name) -or (Test-WsmRx $R.promoRx $E.name))) { $provided = 'website.name' }
        if (-not $provided) { $E.kind = 'userUrl'; $E.rule = 'website.unknown'; $E.reason = "Web link not provided by an application's publisher ($h): kept."; return }
        if (Test-WsmRx $R.promoRx $E.name) { Set-WsmKind $E 'promotional' $provided "Publisher promotional link ($h)." 'removePromotional' $O; return }
        if (Test-WsmRx $R.manualRx $E.name) { Set-WsmKind $E 'documentation' $provided "Publisher online documentation ($h)." 'removeDocumentation' $O; return }
        Set-WsmKind $E 'website' $provided "Publisher website link ($h)." 'removeWebsiteLinks' $O
        return
    }
    # Local documentation (documents, not help applications).
    $docExt = ''
    if ($exe) { $docExt = [IO.Path]::GetExtension($exe).ToLowerInvariant() }
    $isDoc = ($docExt -and $R.docExt.Contains($docExt))
    if (-not $isDoc -and $exe -and $R.docViewers.Contains($exe) -and (Test-WsmRx $R.docViewerArgsRx $E.arguments)) { $isDoc = $true }
    if (-not $isDoc -and $exe -and $R.browsers.Contains($exe) -and $E.arguments -notmatch '(?i)https?://' -and (Test-WsmRx $R.docViewerArgsRx $E.arguments)) { $isDoc = $true }
    if ($isDoc) {
        $text = "$($E.name) $exe $($E.arguments)"
        $named = (Test-WsmRx $R.manualRx $text) -or (Test-WsmRx $R.licenseRx $text) -or (Test-WsmRx $R.releaseRx $text)
        if (-not $named -and -not $E.folder) { $E.kind = 'userDocument'; $E.rule = 'documentation.unknown'; $E.reason = 'A document at the top of Programs that is not named as documentation: kept.'; return }
        $k = Get-WsmDocKind $text $R
        $label = @{ documentation = 'Documentation or help file'; licenseReadme = 'Readme or license file'; releaseNotes = 'Release notes or change log' }[$k]
        Set-WsmKind $E $k "documentation.$k" "$label shortcut; the file stays in the application folder." (Get-WsmKindOption $k) $O
        return
    }
    if ($E.targetExists -eq 'no') { $E.kind = 'unresolved'; $E.rule = 'target.missing'; $E.reason = 'Target not found: kept in place and reported (never repaired).'; return }
    if ($E.targetExists -eq 'yes' -and [IO.Directory]::Exists([Environment]::ExpandEnvironmentVariables($E.target))) { $E.kind = 'folderLink'; $E.rule = 'target.folder'; $E.reason = 'Shortcut to a folder (saved games, samples, data): kept in place with its application.'; return }
    $E.kind = 'app'
    if ($isManager) { $E.rule = "appManagement:$($app.id)"; $E.reason = 'Application-management tool: never treated as an uninstaller.' }
    elseif (Test-WsmRx $R.uninstNameRx $E.name) { $E.rule = 'uninstaller.nameOnly'; $E.reason = 'Name suggests an uninstaller but the target does not confirm it: kept.' }
}

function Get-WsmFolderApp {
    param($E, $Ctx, $FolderIdentity)
    if (-not $E.folder) { return $null }
    $R = $Ctx.rules
    $f = $E.folder
    while ($f) {
        if (-not $f.Contains('\') -and $Ctx.managedFolders -and $Ctx.managedFolders.Contains($f)) { break }
        $leaf = Get-WsmLeaf $f
        foreach ($a in $R.appList) { if ($a.folderRx -and $a.folderRx.IsMatch($leaf)) { return $a } }
        $k = "$($E.scope)|$f"
        if ($FolderIdentity.Contains($k)) { return $R.apps[$FolderIdentity[$k]] }
        $f = Get-WsmParentFolder $f
    }
    return $null
}

function Find-WsmCatalog {
    param($E, $Ctx)
    $cfg = $Ctx.config
    if (-not $cfg.catalog.Count) { return $null }
    if ($E.appId) {
        $a = $Ctx.rules.apps[$E.appId]
        foreach ($c in $cfg.catalog) { if ($c.packageIdentifier -and $a.wingetIds.Contains($c.packageIdentifier)) { return $c } }
        foreach ($c in $cfg.catalog) { if ($c.id -and $c.id -eq $E.appId) { return $c } }
    }
    $names = New-Object Collections.Generic.List[string]
    $cleanName = Get-WsmCleanName $E.name $Ctx.rules
    $names.Add($E.name); $names.Add($cleanName); $names.Add((Get-WsmArchStripped $cleanName $Ctx.rules))
    $words = @($cleanName -split '\s+')
    for ($k = $words.Count - 1; $k -ge 1; $k--) { $cand = ($words[0..($k - 1)] -join ' '); if ($cand.Length -ge 3) { $names.Add($cand) } }
    foreach ($n in $names) { if ($Ctx.catalogIndex.Contains($n)) { return $Ctx.catalogIndex[$n] } }
    return $null
}

function Set-WsmCatalogAndCategory {
    param($E, $Ctx)
    $R = $Ctx.rules
    $c = Find-WsmCatalog $E $Ctx
    $app = $(if ($E.appId) { $R.apps[$E.appId] } elseif ($E.folderAppId) { $R.apps[$E.folderAppId] } else { $null })
    if ($c) { $E.catalogId = $c.id; $E.wingetId = $c.packageIdentifier; $E.displayName = $c.displayName }
    $pub = ''
    if ($c -and $c.publisher) { $pub = Get-WsmNormalPublisher $c.publisher $R }
    elseif ($app) { $pub = Get-WsmNormalPublisher $app.publisher $R }
    $E.publisher = $pub
    $cat = ''; $src = ''
    if ($c -and $c.category -and $R.categoryNames.Contains($c.category)) { $cat = $c.category; $src = 'catalog' }
    elseif ($app -and $app.category) { $cat = $app.category; $src = $(if ($E.appId) { 'rule' } else { 'folderRule' }) }
    elseif ($pub -and $R.publisherCategories.Contains($pub)) { $cat = $R.publisherCategories[$pub]; $src = 'publisher' }
    else { foreach ($h in $R.categoryHints) { if (Test-WsmRx $h.rx $E.target) { $cat = $h.category; $src = 'hint'; break } } }
    if (-not $cat) { $cat = 'applications'; $src = 'fallback' }
    $E.category = $cat
    $E.categorySource = $src
}

# ------------------------------------------------------------------------------------------------
# The plan (one planner for Preview and Apply)
# ------------------------------------------------------------------------------------------------

function Get-WsmCategoryFolder {
    param([string] $Key, $Ctx)
    $name = $(if ($Ctx.config.categories.Contains($Key)) { $Ctx.config.categories[$Key] } else { $Ctx.rules.categoryNames[$Key] })
    return ($Ctx.config.sortPrefix + $name)
}

function Get-WsmNewName {
    param($E, $Ctx, [string] $GroupPublisher, $ArchTwins)
    $R = $Ctx.rules; $O = $Ctx.options
    $n = $E.name
    $app = $(if ($E.appId) { $R.apps[$E.appId] } else { $null })
    if ($O.simplifyNames) {
        $n = Get-WsmCleanName $n $R
        if ($app -and $app.rename.Contains($n)) { $n = $app.rename[$n] }
        elseif ($app -and $app.rename.Contains($E.name)) { $n = $app.rename[$E.name] }
        $s = Get-WsmArchStripped $n $R
        if ($s -ne $n -and $s) {
            $twins = $ArchTwins[$s]
            if (-not $twins -or $twins.Count -le 1) { $n = $s }
        }
        if ($R.versionRx -and $R.versionRx.IsMatch($n)) {
            $v = $R.versionRx.Replace($n, '').Trim()
            if ($v -and -not $ArchTwins.Contains($v)) { $n = $v }
        }
    }
    if ($O.removePublisherPrefixes -and $E.publisher) {
        foreach ($pp in $R.publisherPrefixes) {
            if ($n.StartsWith($pp.prefix + ' ', [StringComparison]::OrdinalIgnoreCase) -and $pp.publishers.Contains($E.publisher) -and -not $pp.keep.Contains($n) -and -not $pp.keep.Contains($E.name)) {
                $rest = $n.Substring($pp.prefix.Length + 1).Trim()
                if ($rest.Length -ge 2) { $n = $rest }
                break
            }
        }
    }
    $keepName = $false
    foreach ($pp in $R.publisherPrefixes) { if ($pp.keep.Contains($n) -or $pp.keep.Contains($E.name)) { $keepName = $true } }
    if ($GroupPublisher -and -not $keepName -and $n.StartsWith($GroupPublisher + ' ', [StringComparison]::OrdinalIgnoreCase)) {
        $rest = $n.Substring($GroupPublisher.Length + 1).Trim()
        if ($rest.Length -ge 2) { $n = $rest }
    }
    if (-not (Test-WsmValidName $n)) { return $E.name }
    return $n
}

function New-WsmPlan {
    param($Ctx, $Inv)
    $R = $Ctx.rules; $O = $Ctx.options; $mode = $Ctx.mode
    $plan = @{ entries = $Inv.entries; folderActions = (New-Object Collections.Generic.List[object]); collisions = (New-Object Collections.Generic.List[object]); createdFolders = (New-Object Collections.Generic.List[object])
               systemProfileTargets = (New-Object Collections.Generic.List[object]); collectionsPreserved = 0; warnings = (New-Object Collections.Generic.List[string]) }
    $entries = $Inv.entries
    # Category / publisher folders the organizer manages (Categorize). They never give a shortcut a folder
    # identity: a second run must classify a shortcut the same way after it moved into one of them.
    $managed = New-WsmSet @()
    if ($mode -eq 'Categorize') {
        if ($Ctx.config.grouping -eq 'publisher') {
            foreach ($a in $R.appList) { if ($a.publisher) { [void] $managed.Add($Ctx.config.sortPrefix + (Get-WsmNormalPublisher $a.publisher $R)) } }
            foreach ($c in $Ctx.config.catalog) { if ($c.publisher) { [void] $managed.Add($Ctx.config.sortPrefix + (Get-WsmNormalPublisher $c.publisher $R)) } }
        } else { foreach ($k in @($R.categoryNames.Keys)) { [void] $managed.Add((Get-WsmCategoryFolder $k $Ctx)) } }
    }
    $Ctx.managedFolders = $managed
    $appFolders = New-WsmSet @()
    foreach ($e in $entries) {
        if ($e.inPrograms -and $e.folder -and $e.type -eq 'lnk' -and $e.targetExists -in 'yes', 'advertised' -and ([IO.Path]::GetExtension($e.target)) -match '(?i)^\.(exe|com|bat|cmd|msc|cpl)$') { [void] $appFolders.Add("$($e.scope)|$($e.folder.Split('\')[0])") }
    }
    $Ctx.appFolders = $appFolders
    # 1. Identity, folder identity, classification.
    foreach ($e in $entries) { if ($e.type -ne 'other') { Set-WsmIdentity $e $R } }
    $folderIdentity = @{}
    foreach ($e in $entries) { if ($e.inPrograms -and $e.appId -and $e.folder) { $k = "$($e.scope)|$($e.folder)"; if (-not $folderIdentity.Contains($k)) { $folderIdentity[$k] = $e.appId } } }
    foreach ($e in $entries) {
        $fa = $null
        if ($e.inPrograms -and $e.type -ne 'other') { $fa = Get-WsmFolderApp $e $Ctx $folderIdentity; if ($fa) { $e.folderAppId = $fa.id } }
        Invoke-WsmClassify $e $Ctx $fa
        if ($e.type -ne 'other') { Set-WsmCatalogAndCategory $e $Ctx }
        if ($e.kind -eq 'systemProfileTarget') { $plan.systemProfileTargets.Add([ordered]@{ scope = $e.scope; path = $e.path; target = $e.target; arguments = $e.arguments; note = 'Installed for the SYSTEM account; kept, never rewritten. Reinstall the application for the user if it does not start.' }) }
    }
    # 2. Duplicates: same target, arguments and working folder (never by name).
    $groups = @{}
    foreach ($e in $entries) {
        if ($e.action -eq 'remove' -or $e.kind -notin 'app', 'protected' -or $e.targetExists -notin 'yes', 'url' -or -not $e.target) { continue }
        $k = ([Environment]::ExpandEnvironmentVariables($e.target).TrimEnd('\').ToLowerInvariant()) + '|' + (($e.arguments -replace '\s+', ' ').Trim().ToLowerInvariant()) + '|' + ([Environment]::ExpandEnvironmentVariables($e.workingDirectory).TrimEnd('\').ToLowerInvariant())
        if (-not $groups.Contains($k)) { $groups[$k] = New-Object Collections.Generic.List[object] }
        $groups[$k].Add($e)
    }
    foreach ($k in @($groups.Keys)) {
        $g = $groups[$k]
        if ($g.Count -lt 2) { continue }
        $keepers = @{}
        foreach ($scope in 'machine', 'user') {
            $inScope = @($g | Where-Object { $_.scope -eq $scope } | Sort-Object { if ($_.kind -eq 'protected') { 0 } else { 1 } }, { @($_.folder.Split('\') | Where-Object { $_ }).Count }, { $_.relativePath })
            if (-not $inScope.Count) { continue }
            $keepers[$scope] = $inScope[0]
            for ($i = 1; $i -lt $inScope.Count; $i++) {
                $d = $inScope[$i]
                if ($d.kind -eq 'protected') { continue }
                Set-WsmKind $d 'duplicate' 'duplicate.sameScope' "Same target, arguments and working folder as $($inScope[0].relativePath)." 'removeDuplicates' $O
            }
        }
        if ($keepers.Contains('machine') -and $keepers.Contains('user') -and $keepers['user'].kind -ne 'protected') {
            Set-WsmKind $keepers['user'] 'duplicate' 'duplicate.crossScope' "Also in the all-users Start menu ($($keepers['machine'].relativePath)), which every user sees." 'removeDuplicates' $O
        }
    }
    # 3. Structure: what stays, what moves where.
    foreach ($e in $entries) {
        $e.movable = ($e.inPrograms -and $e.type -in 'lnk', 'url' -and $e.action -ne 'remove' -and $e.kind -in 'app', 'duplicate', 'uninstaller', 'documentation', 'licenseReadme', 'releaseNotes', 'website', 'promotional', 'alternateLaunch' -and -not $e.localized)
        if ($e.localized -and $e.action -ne 'remove' -and $e.kind -eq 'app') { $e.reason = ("$($e.reason) Localized display name (desktop.ini): never renamed or moved.").Trim() }
    }
    foreach ($root in $Ctx.roots) {
        $scope = $root.scope
        $tree = $Inv.trees[$scope]
        $progFolders = @{}
        foreach ($fk in @($tree.folders.Keys)) { if ($fk -like 'Programs\*') { $progFolders[$fk.Substring(9)] = $tree.folders[$fk] } }
        $scoped = @($entries | Where-Object { $_.scope -eq $scope -and $_.inPrograms -and $_.kind -notin 'startup' })
        $remaining = @($scoped | Where-Object { $_.action -ne 'remove' -and $_.type -ne 'other' })
        $subtree = @{}; $direct = @{}
        foreach ($e in $remaining) {
            if (-not $e.folder) { continue }
            if (-not $direct.Contains($e.folder)) { $direct[$e.folder] = New-Object Collections.Generic.List[object] }
            $direct[$e.folder].Add($e)
            $f = $e.folder
            while ($f) { if (-not $subtree.Contains($f)) { $subtree[$f] = New-Object Collections.Generic.List[object] }; $subtree[$f].Add($e); $f = Get-WsmParentFolder $f }
        }
        $children = @{}
        foreach ($f in @($progFolders.Keys)) { $p = Get-WsmParentFolder $f; if (-not $children.Contains($p)) { $children[$p] = New-Object Collections.Generic.List[string] }; $children[$p].Add($f) }
        $rootFolderNames = New-WsmSet @(@($progFolders.Keys) | Where-Object { $_ -notmatch '\\' })
        $promoted = New-WsmSet @()
        $unit = {
            param([string] $U, [bool] $Promotable)
            # (PS 5.1: @() over a List[object] of dictionaries throws; ToArray() assigned directly stays an array.)
            $members = @()
            if ($subtree.Contains($U)) { $members = $subtree[$U].ToArray() }
            if (-not $members.Count) { return }
            $leaf = Get-WsmLeaf $U
            $canPromote = $Promotable -and -not $rootFolderNames.Contains($leaf) -and -not $promoted.Contains($leaf)
            if ($members.Count -eq 1) {
                $one = $members[0]
                if ($O.flattenSingleAppFolders -and $one.movable -and -not (Test-WsmRelated $one $R)) {
                    $one.reason = ("$($one.reason) Kept in its folder: alone, the name would lose its context ('$($one.folder)').").Trim()
                    $one.rule = $(if ($one.rule) { $one.rule } else { 'flatten.context' })
                }
                elseif ($O.flattenSingleAppFolders) { $one.loose = $true; $one.flattened = $true }
                elseif ($canPromote) { [void] $promoted.Add($leaf); foreach ($m in $members) { if ($m.movable) { $m.destination = Join-WsmRel $leaf $m.folder.Substring($U.Length).TrimStart('\') } } }
                return
            }
            if ($O.preserveCollections) {
                $plan.collectionsPreserved++
                foreach ($m in $members) { if (-not $m.collection) { $m.collection = $leaf } }
                if ($canPromote) { [void] $promoted.Add($leaf); foreach ($m in $members) { if ($m.movable) { $m.destination = Join-WsmRel $leaf $m.folder.Substring($U.Length).TrimStart('\') } } }
                elseif ($Promotable -and $rootFolderNames.Contains($leaf)) { $plan.collisions.Add([ordered]@{ scope = $scope; path = (Join-Path $root.programs $U); destination = (Join-Path $root.programs $leaf); reason = 'A folder with this name already exists at the top of Programs: the collection stays where it is.' }) }
                return
            }
            # preserveCollections off: a multi-tool folder is flattened like a single-application folder (needs flattenSingleAppFolders).
            if ($O.flattenSingleAppFolders) { foreach ($m in $members) { if (Test-WsmRelated $m $R) { $m.loose = $true; $m.flattened = $true } } }
        }
        if ($mode -ne 'CleanOnly') {
            foreach ($t in @($rootFolderNames)) {
                if ($R.protectedFolders.Contains($t)) { continue }
                $kids = $(if ($children.Contains($t)) { @($children[$t]) } else { @() })
                if ($managed.Contains($t)) {
                    if ($direct.Contains($t)) { foreach ($e in $direct[$t]) { $e.loose = $true } }
                    foreach ($c in $kids) { & $unit $c $false }
                    continue
                }
                $withLaunchers = @($kids | Where-Object { $subtree.Contains($_) })
                if ($O.flattenPublisherFolders -and -not $direct.Contains($t) -and $subtree.Contains($t) -and $subtree[$t].Count -ge 2 -and $withLaunchers.Count -ge 2) {
                    foreach ($c in $withLaunchers) { & $unit $c $true }
                } else { & $unit $t $false }
            }
            foreach ($e in $remaining) { if (-not $e.folder) { $e.loose = $true } }
        }
        # Loose launchers: Programs root (Flatten) or a category / publisher folder (Categorize).
        $pubCount = @{}
        if ($mode -eq 'Categorize' -and $Ctx.config.grouping -eq 'publisher') {
            foreach ($e in $remaining) { if ($e.loose -and $e.movable -and $e.publisher) { $pubCount[$e.publisher] = 1 + $(if ($pubCount.Contains($e.publisher)) { $pubCount[$e.publisher] } else { 0 }) } }
        }
        foreach ($e in $remaining) {
            if (-not $e.loose -or -not $e.movable) { continue }
            $dest = ''
            if ($mode -eq 'Categorize' -and -not ($Ctx.config.rootApps.Contains($e.appId) -or ($e.catalogId -and $Ctx.config.rootApps.Contains($e.catalogId)))) {
                if ($Ctx.config.grouping -eq 'publisher') {
                    if ($e.publisher -and $pubCount[$e.publisher] -ge 2 -and (Test-WsmValidName ($Ctx.config.sortPrefix + $e.publisher))) { $dest = $Ctx.config.sortPrefix + $e.publisher }
                } elseif ($e.categorySource -eq 'fallback' -and $e.folder -and -not $e.folder.Contains('\') -and $managed.Contains($e.folder)) {
                    # Not catalog- or rule-backed: a shortcut already in a configured category folder stays there.
                    $dest = $e.folder
                } else { $dest = Get-WsmCategoryFolder $e.category $Ctx }
            }
            $e.destination = $dest
            if ($dest) { $e.categorized = ($dest -ne $e.folder) }
        }
        # Names and collisions.
        $occupied = New-WsmSet @()
        foreach ($e in $scoped) { [void] $occupied.Add($e.relativePath.Substring(9)) }
        foreach ($f in @($progFolders.Keys)) { [void] $occupied.Add($f) }
        foreach ($rp in @($Inv.reparse | Where-Object { $_.scope -eq $scope -and $_.relativePath -like 'Programs\*' })) { [void] $occupied.Add($rp.relativePath.Substring(9)) }
        $archTwins = $Ctx.archTwins
        foreach ($e in @($remaining | Sort-Object { $_.relativePath })) {
            if (-not $e.movable) { $e.destination = ''; continue }
            $destFolder = $(if ($e.loose) { $e.destination } elseif ($e.destination) { $e.destination } else { $e.folder })
            $grp = $(if ($mode -eq 'Categorize' -and $Ctx.config.grouping -eq 'publisher' -and $destFolder -and $e.publisher -and $destFolder -eq ($Ctx.config.sortPrefix + $e.publisher)) { $e.publisher } else { '' })
            $newName = Get-WsmNewName $e $Ctx $grp $archTwins
            $cur = $e.relativePath.Substring(9)
            $want = Join-WsmRel $destFolder ($newName + $e.ext)
            if ($want.Equals($cur, [StringComparison]::OrdinalIgnoreCase)) { $e.destination = ''; continue }
            if ($occupied.Contains($want)) {
                $alt = Join-WsmRel $destFolder $e.fileName
                $plan.collisions.Add([ordered]@{ scope = $scope; path = $e.path; destination = (Join-Path $root.programs $want); reason = 'A shortcut or folder with this name already exists: the original name is kept.' })
                if ($alt.Equals($cur, [StringComparison]::OrdinalIgnoreCase) -or $occupied.Contains($alt)) { $e.destination = ''; $e.reason = ("$($e.reason) Collision: stays as it is.").Trim(); continue }
                $want = $alt
            }
            [void] $occupied.Add($want)
            $e.destination = Join-Path $root.programs $want
            $e.newName = [IO.Path]::GetFileNameWithoutExtension($want)
            $e.renamed = -not $e.newName.Equals($e.name, [StringComparison]::Ordinal)
            $e.action = $(if ((Get-WsmParentFolder $want).Equals($e.folder, [StringComparison]::OrdinalIgnoreCase)) { 'rename' } else { 'move' })
            $df = Get-WsmParentFolder $want
            if ($df -and -not $progFolders.Contains($df)) {
                $acc = ''
                foreach ($seg in $df.Split('\')) {
                    $acc = Join-WsmRel $acc $seg
                    if (-not $progFolders.Contains($acc) -and -not @($plan.createdFolders | Where-Object { $_.scope -eq $scope -and $_.relativePath -eq $acc }).Count) {
                        $plan.createdFolders.Add([ordered]@{ scope = $scope; relativePath = $acc; path = (Join-Path $root.programs $acc) })
                    }
                }
            }
            $why = @()
            if ($e.flattened -and $e.action -eq 'move') { $why += $(if ($destFolder) { "single-application folder flattened into '$destFolder'" } else { 'single-application folder flattened to the top of Programs' }) }
            if ($e.categorized -and -not $e.flattened) { $why += "grouped into '$destFolder'" }
            elseif ($e.action -eq 'move' -and -not $e.flattened) { $why += "collection folder moved up to '$destFolder'" }
            if ($e.renamed) { $why += "renamed to '$($e.newName)'" }
            $txt = ($why -join '; ') + '.'
            $txt = $txt.Substring(0, 1).ToUpperInvariant() + $txt.Substring(1)
            $e.reason = $(if ($e.reason) { "$($e.reason) $txt" } else { $txt })
        }
        foreach ($e in $remaining) { if ($e.action -notin 'move', 'rename') { $e.flattened = $false; $e.categorized = $false } }
        # Empty folders (after the plan): no remaining file, no arrival, no reparse point, not protected.
        if ($O.removeEmptyFolders) {
            $stay = @{}
            foreach ($e in $scoped) {
                $final = $e.folder
                if ($e.action -eq 'remove') { continue }
                if ($e.action -in 'move', 'rename') { $final = Get-WsmParentFolder ($e.destination.Substring($root.programs.Length).TrimStart('\')) }
                $stay[$final] = 1 + $(if ($stay.Contains($final)) { $stay[$final] } else { 0 })
            }
            $empty = New-WsmSet @()
            foreach ($f in @(@($progFolders.Keys) | Sort-Object { $_.Split('\').Count } -Descending)) {
                $top = $f.Split('\')[0]
                if ($R.protectedFolders.Contains($top)) { continue }
                $info = $progFolders[$f]
                if ($stay.Contains($f) -or $info.reparse -gt 0) { continue }
                $kids = $(if ($children.Contains($f)) { @($children[$f]) } else { @() })
                if (@($kids | Where-Object { -not $empty.Contains($_) }).Count) { continue }
                [void] $empty.Add($f)
                $plan.folderActions.Add([ordered]@{ id = ''; scope = $scope; path = $info.path; relativePath = "Programs\$f"; type = 'folder'; kind = 'emptyFolder'; action = 'remove'
                                                    desktopIni = $info.desktopIni; attributes = $info.attributes; depth = $f.Split('\').Count; reason = $(if ($info.desktopIni) { 'Empty after the plan (only desktop.ini left): removed.' } else { 'Empty after the plan: removed.' }); result = ''; error = '' })
            }
        }
    }
    $i = 0
    foreach ($fa in $plan.folderActions) { $i++; $fa.id = 'f{0:D4}' -f $i }
    return $plan
}

function Get-WsmTokens {
    param([string] $Text, $R)
    $t = New-Object Collections.Generic.List[string]
    foreach ($w in ($Text.ToLowerInvariant() -split '[^a-z0-9]+')) { if ($w.Length -ge 3 -and -not $R.genericWords.Contains($w)) { $t.Add($w) } }
    return , $t
}

<#
    TRUE when a shortcut's name still makes sense without its folder: the application rule names the
    folder, or the name and a folder level share a significant word ('7-Zip File Manager' in '7-Zip',
    'Win32DiskImager' in 'Image Writer'). 'Graphic Mode Setup' in 'Some Game [GOG.com]\Tools' is not.
#>
function Test-WsmRelated {
    param($E, $R)
    if (-not $E.folder) { return $true }
    if ($E.appId -and $E.folderAppId -eq $E.appId) { return $true }
    $n = $E.name.ToLowerInvariant() -replace '[^a-z0-9]', ''
    $nt = Get-WsmTokens $E.name $R
    foreach ($seg in $E.folder.Split('\')) {
        $s = $seg.ToLowerInvariant() -replace '[^a-z0-9]', ''
        if (-not $s) { continue }
        foreach ($w in $nt) { if ($s.Contains($w)) { return $true } }
        foreach ($w in (Get-WsmTokens $seg $R)) { if ($n.Contains($w)) { return $true } }
    }
    return $false
}

<# Names that would become the same after the architecture label is removed (twins keep their labels). #>
function Get-WsmArchTwins {
    param($Entries, $R)
    $t = @{}
    foreach ($e in $Entries) {
        if ($e.type -eq 'other' -or -not $e.inPrograms) { continue }
        $cleanName = Get-WsmCleanName $e.name $R
        foreach ($k in @((Get-WsmArchStripped $cleanName $R), $cleanName)) {
            if (-not $t.Contains($k)) { $t[$k] = New-WsmSet @() }
            [void] $t[$k].Add($cleanName)
        }
    }
    return $t
}

# ------------------------------------------------------------------------------------------------
# Backup, Apply, Restore
# ------------------------------------------------------------------------------------------------

function Get-WsmRootByScope {
    param($Ctx, [string] $Scope)
    foreach ($r in $Ctx.roots) { if ($r.scope -eq $Scope) { return $r } }
    return $null
}

<# Copies every affected shortcut and desktop.ini (verified by SHA-256) and writes backup-manifest.json. Throws a refusal on any failure. #>
function New-WsmBackup {
    param($Ctx, $Plan)
    $id = (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6)
    $dir = Join-Path $Ctx.backupRoot $id
    $created = $false
    try {
        if ([IO.File]::Exists($Ctx.backupRoot)) { throw "The backup folder is a file: $($Ctx.backupRoot)" }
        if (-not [IO.Directory]::Exists($Ctx.backupRoot)) {
            [void] [IO.Directory]::CreateDirectory($Ctx.backupRoot)
            # Real runs as SYSTEM / elevated administrator: the new backup root is SYSTEM + Administrators only.
            if (-not $Ctx.inputRoot -and $Ctx.elevated) { Set-WsmProtectedAcl $Ctx.backupRoot }
        } elseif (-not $Ctx.inputRoot -and $Ctx.elevated) {
            $why = Test-WsmTrustedAcl $Ctx.backupRoot
            if ($why) { $Ctx.warnings.Add("The backup folder $($Ctx.backupRoot) is $why; Restore will refuse backups there.") }
        }
        [void] [IO.Directory]::CreateDirectory($dir)
        $created = $true
        $files = New-Object Collections.Generic.List[object]
        foreach ($e in $Plan.entries) {
            if ($e.action -notin 'remove', 'move', 'rename') { continue }
            $rel = Join-Path (Join-Path 'files' $e.scope) $e.relativePath
            $dest = Join-Path $dir $rel
            [void] [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($dest))
            [IO.File]::Copy($e.path, $dest, $false)
            $h1 = Get-WsmHash $e.path; $h2 = Get-WsmHash $dest
            if ($h1 -ne $h2) { throw "Backup copy differs from the original: $($e.path)" }
            $files.Add([ordered]@{ id = $e.id; scope = $e.scope; originalPath = $e.path; relativePath = $e.relativePath; backupPath = $dest; backupRelativePath = $rel; sha256 = $h1; attributes = $e.attributes
                                   proposedAction = $e.action; appliedAction = ''; newPath = $e.destination; result = 'pending'; error = '' })
        }
        $folders = New-Object Collections.Generic.List[object]
        foreach ($fa in $Plan.folderActions) {
            $bk = ''; $hash = ''
            if ($fa.desktopIni) {
                $bk = Join-Path (Join-Path 'files' $fa.scope) (Join-Path $fa.relativePath 'desktop.ini')
                $dest = Join-Path $dir $bk
                [void] [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($dest))
                [IO.File]::Copy($fa.desktopIni, $dest, $false)
                $hash = Get-WsmHash $fa.desktopIni
                if ($hash -ne (Get-WsmHash $dest)) { throw "Backup copy differs from the original: $($fa.desktopIni)" }
            }
            $folders.Add([ordered]@{ id = $fa.id; scope = $fa.scope; path = $fa.path; relativePath = $fa.relativePath; attributes = $fa.attributes; desktopIniBackup = $bk; desktopIniSha256 = $hash
                                     desktopIniAttributes = $(if ($fa.desktopIni) { [int] [IO.File]::GetAttributes($fa.desktopIni) } else { 0 }); proposedAction = 'remove'; appliedAction = ''; result = 'pending'; error = '' })
        }
        $structure = New-Object Collections.Generic.List[object]
        foreach ($root in $Ctx.roots) {
            $tree = $Ctx.inventory.trees[$root.scope]
            foreach ($k in @($tree.folders.Keys | Sort-Object)) { $structure.Add([ordered]@{ scope = $root.scope; relativePath = $k; attributes = $tree.folders[$k].attributes; desktopIni = [bool] $tree.folders[$k].desktopIni }) }
        }
        $manifest = [ordered]@{
            manifestVersion = 1; organizerVersion = $script:WsmVersion; id = $id; createdUtc = (Get-Date).ToUniversalTime().ToString('o'); mode = $Ctx.mode; status = 'prepared'
            targetUser = $Ctx.targetUser; roots = @($Ctx.roots | ForEach-Object { [ordered]@{ scope = $_.scope; path = $_.path; programs = $_.programs } })
            files = $files.ToArray(); folders = $folders.ToArray(); createdFolders = @(); structure = $structure.ToArray()
        }
        $mPath = Join-Path $dir 'backup-manifest.json'
        Write-WsmJson $mPath $manifest
        $check = Read-WsmJsonFile $mPath
        if ((Get-WsmText $check 'id') -ne $id -or @(Get-WsmList $check 'files').Count -ne $files.Count) { throw 'The backup manifest could not be verified.' }
        return @{ id = $id; path = $dir; manifestPath = $mPath; manifest = $manifest; files = $files; folders = $folders }
    } catch {
        $msg = $_.Exception.Message
        if ($created) { try { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction Stop } catch { } }
        throw (New-WsmRefusal "Backup failed, nothing was changed: $msg")
    }
}

<# Sets attributes (the Directory flag is implied, never set; 0 = Normal). #>
function Set-WsmAttributes {
    param([string] $Path, [int] $Attributes)
    $a = $Attributes -band (-bnot 16)
    if ($a -eq 0) { $a = 128 }
    [IO.File]::SetAttributes($Path, [IO.FileAttributes] $a)
}

function Write-WsmJson {
    param([string] $Path, $Data)
    $enc = New-Object Text.UTF8Encoding($false)
    [IO.File]::WriteAllText($Path, (ConvertTo-Json -InputObject $Data -Depth 10), $enc)
}

function Invoke-WsmApply {
    param($Ctx, $Plan, $Backup)
    $byId = @{}
    foreach ($f in $Backup.files) { $byId[$f.id] = $f }
    $ordered = @(@($Plan.entries | Where-Object { $_.action -eq 'remove' }) + @($Plan.entries | Where-Object { $_.action -in 'move', 'rename' } | Sort-Object { $_.relativePath }))
    foreach ($e in $ordered) {
        $m = $byId[$e.id]
        $root = Get-WsmRootByScope $Ctx $e.scope
        try {
            Assert-WsmPermitted $e.path $root
            if (-not [IO.File]::Exists($e.path)) { throw 'The shortcut is gone.' }
            if ((Get-WsmHash $e.path) -ne $m.sha256) { throw 'The shortcut changed after the backup: left as it is.' }
            if ($e.action -eq 'remove') {
                if (([IO.File]::GetAttributes($e.path) -band [IO.FileAttributes]::ReadOnly) -ne 0) { [IO.File]::SetAttributes($e.path, ([IO.File]::GetAttributes($e.path) -band -bnot [IO.FileAttributes]::ReadOnly)) }
                [IO.File]::Delete($e.path)
                $e.result = 'removed'; $m.appliedAction = 'remove'; $m.result = 'removed'
            } else {
                Assert-WsmPermitted $e.destination $root
                $dDir = [IO.Path]::GetDirectoryName($e.destination)
                if (-not [IO.Directory]::Exists($dDir)) {
                    $acc = $root.programs
                    foreach ($seg in (Get-WsmRelative $root.programs $dDir).Split('\')) {
                        $acc = Join-Path $acc $seg
                        if (-not [IO.Directory]::Exists($acc)) {
                            Assert-WsmPermitted $acc $root
                            [void] [IO.Directory]::CreateDirectory($acc)
                            $Backup.manifest.createdFolders = @(@($Backup.manifest.createdFolders) + @([ordered]@{ scope = $e.scope; path = $acc }))
                        }
                    }
                }
                if ([IO.File]::Exists($e.destination) -or [IO.Directory]::Exists($e.destination)) { throw "Destination exists: $($e.destination)" }
                [IO.File]::Move($e.path, $e.destination)
                $e.result = $(if ($e.action -eq 'move') { 'moved' } else { 'renamed' }); $m.appliedAction = $e.action; $m.result = $e.result
            }
        } catch {
            $e.result = 'failed'; $e.error = $_.Exception.Message; $m.result = 'failed'; $m.error = $_.Exception.Message
        }
    }
    $fById = @{}
    foreach ($f in $Backup.folders) { $fById[$f.id] = $f }
    foreach ($fa in @($Plan.folderActions | Sort-Object { $_.depth } -Descending)) {
        $m = $fById[$fa.id]
        $root = Get-WsmRootByScope $Ctx $fa.scope
        try {
            Assert-WsmPermitted $fa.path $root
            if (-not [IO.Directory]::Exists($fa.path)) { throw 'The folder is gone.' }
            $left = @([IO.Directory]::GetFileSystemEntries($fa.path) | Where-Object { [IO.Path]::GetFileName($_) -ine 'desktop.ini' })
            if ($left.Count) { throw 'The folder is not empty: left as it is.' }
            $ini = Join-Path $fa.path 'desktop.ini'
            if ([IO.File]::Exists($ini)) {
                if ($m.desktopIniSha256 -and (Get-WsmHash $ini) -ne $m.desktopIniSha256) { throw 'desktop.ini changed after the backup: left as it is.' }
                [IO.File]::SetAttributes($ini, [IO.FileAttributes]::Normal)
                [IO.File]::Delete($ini)
            }
            Set-WsmAttributes $fa.path 0
            [IO.Directory]::Delete($fa.path, $false)
            $fa.result = 'removed'; $m.appliedAction = 'remove'; $m.result = 'removed'
        } catch { $fa.result = 'failed'; $fa.error = $_.Exception.Message; $m.result = 'failed'; $m.error = $_.Exception.Message }
    }
    $Backup.manifest.status = 'applied'
    $Backup.manifest.appliedUtc = (Get-Date).ToUniversalTime().ToString('o')
    Write-WsmJson $Backup.manifestPath $Backup.manifest
}

<#
    Restore works like an undo stack. Each backup is one Apply; a restored backup is marked 'restored' in its
    manifest. -Restore undoes the newest backup that is not restored yet ("the layout before the last change");
    -Restore -All undoes every one of them, newest first ("the original layout"); -BackupId restores that
    backup only. Files that appeared since (new shortcuts) are never overwritten or removed.
#>
function Invoke-WsmRestore {
    param($Ctx, [string] $Id, [bool] $All)
    $res = @{ id = ''; path = ''; restored = 0; alreadyPresent = 0; collisions = (New-Object Collections.Generic.List[object]); errors = (New-Object Collections.Generic.List[string]); removedCopies = 0; foldersRecreated = 0; foldersRemoved = 0
              items = (New-Object Collections.Generic.List[object]); backups = (New-Object Collections.Generic.List[object]); note = ''; skipped = 0 }
    if (-not [IO.Directory]::Exists($Ctx.backupRoot)) { throw (New-WsmRefusal "No backups in $($Ctx.backupRoot).") }
    if (-not $Ctx.inputRoot -and $Ctx.elevated) { $why = Test-WsmTrustedAcl $Ctx.backupRoot; if ($why) { throw (New-WsmRefusal "The backup folder $($Ctx.backupRoot) is ${why}: nothing restored.") } }
    if ($Id) {
        if ($Id -notmatch '^[A-Za-z0-9_-]+$') { throw (New-WsmRefusal "Invalid backup id '$Id'.") }
        $dirs = @(Join-Path $Ctx.backupRoot $Id)
        if (-not [IO.File]::Exists((Join-Path $dirs[0] 'backup-manifest.json'))) { throw (New-WsmRefusal "Backup not found: $($dirs[0])") }
    } else {
        $cand = @([IO.Directory]::GetDirectories($Ctx.backupRoot) | Where-Object { [IO.File]::Exists((Join-Path $_ 'backup-manifest.json')) } | Sort-Object -Descending)
        if (-not $cand.Count) { throw (New-WsmRefusal "No backups in $($Ctx.backupRoot).") }
        $open = New-Object Collections.Generic.List[string]
        foreach ($c in $cand) {
            try { $m = Read-WsmJsonFile (Join-Path $c 'backup-manifest.json') } catch { $res.errors.Add("$c : manifest not readable: skipped."); continue }
            if (-not (Test-WsmManifestRoots $Ctx $m)) { $res.skipped++; continue }
            if ((Get-WsmText $m 'status') -ne 'restored') { $open.Add($c) }
        }
        $dirs = @($open | Select-Object -First $(if ($All) { [Math]::Max(1, $open.Count) } else { 1 }))
        if (-not $dirs.Count) { $res.note = 'Nothing to restore: every backup was already restored (the layout is the original one).' }
    }
    foreach ($dir in $dirs) {
        $before = $res.errors.Count
        $one = Restore-WsmBackup $Ctx $dir $res
        if (-not $res.id) { $res.id = $one.id; $res.path = $dir }
        $res.backups.Add([ordered]@{ id = $one.id; path = $dir; errors = $res.errors.Count - $before })
    }
    return $res
}

<# TRUE when every root recorded in a manifest that this run also handles is the same folder. #>
function Test-WsmManifestRoots {
    param($Ctx, $Manifest)
    foreach ($mr in @(Get-WsmList $Manifest 'roots')) {
        $cur = Get-WsmRootByScope $Ctx (Get-WsmText $mr 'scope')
        if (-not $cur) { continue }
        try { $mp = [IO.Path]::GetFullPath((Get-WsmText $mr 'path')).TrimEnd('\') } catch { return $false }
        if (-not $mp.Equals([IO.Path]::GetFullPath($cur.path).TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase)) { return $false }
    }
    return $true
}

<# Puts one backup back (see Invoke-WsmRestore). A 'prepared' manifest (Apply interrupted) is restored from its proposed actions, guarded by the hashes. #>
function Restore-WsmBackup {
    param($Ctx, [string] $Dir, $Res)
    $dir = $Dir; $res = $Res
    $mPath = Join-Path $dir 'backup-manifest.json'
    $man = Read-WsmJsonFile $mPath
    $prepared = ((Get-WsmText $man 'status') -eq 'prepared')
    $errorsBefore = $res.errors.Count
    if (-not (Test-WsmManifestRoots $Ctx $man)) { throw (New-WsmRefusal "Backup $(Split-Path -Leaf $dir) belongs to another Start menu; use the same -TargetUser / -InputRoot.") }
    $trust = Test-WsmBackupTrust $Ctx $dir
    if ($trust) { $res.errors.Add("$dir : $trust"); return @{ id = (Get-WsmText $man 'id') } }
    # 1. Folders that were removed.
    foreach ($f in @(@(Get-WsmList $man 'folders') | Sort-Object { ([string] $_['relativePath']).Split('\').Count })) {
        if ((Get-WsmText $f 'appliedAction') -ne 'remove' -and -not $prepared) { continue }
        $root = Get-WsmRootByScope $Ctx (Get-WsmText $f 'scope')
        if (-not $root) { continue }
        $p = Get-WsmText $f 'path'
        try {
            Assert-WsmPermitted $p $root
            if (-not [IO.Directory]::Exists($p)) { [void] [IO.Directory]::CreateDirectory($p); $res.foldersRecreated++ }
            $bk = Get-WsmText $f 'desktopIniBackup'
            if ($bk) {
                $src = Join-Path $dir $bk
                if (-not (Test-WsmInsideRoot $src $dir)) { throw "Backup path outside the backup: $bk" }
                $ini = Join-Path $p 'desktop.ini'
                if (-not [IO.File]::Exists($ini)) { [IO.File]::Copy($src, $ini, $false); Set-WsmAttributes $ini ([int] $f['desktopIniAttributes']) }
            }
            Set-WsmAttributes $p ([int] $f['attributes'])
        } catch { $res.errors.Add("$p : $($_.Exception.Message)") }
    }
    # 2. Shortcuts.
    foreach ($f in @(Get-WsmList $man 'files')) {
        $applied = Get-WsmText $f 'appliedAction'
        if (-not $applied -and $prepared) { $applied = Get-WsmText $f 'proposedAction' }
        if ($applied -notin 'remove', 'move', 'rename') { continue }
        $root = Get-WsmRootByScope $Ctx (Get-WsmText $f 'scope')
        $orig = Get-WsmText $f 'originalPath'; $newPath = Get-WsmText $f 'newPath'; $hash = Get-WsmText $f 'sha256'
        $item = [ordered]@{ path = $orig; newPath = $newPath; action = $applied; result = ''; error = '' }
        try {
            if (-not $root) { throw 'Scope not selected for this restore.' }
            Assert-WsmPermitted $orig $root
            $src = Join-Path $dir (Get-WsmText $f 'backupRelativePath')
            if (-not (Test-WsmInsideRoot $src $dir) -or -not [IO.File]::Exists($src)) { throw 'Backup copy missing or outside the backup.' }
            if ((Get-WsmHash $src) -ne $hash) { throw 'Backup copy does not match its recorded hash.' }
            $placed = $false
            if ([IO.File]::Exists($orig)) {
                if ((Get-WsmHash $orig) -eq $hash) { $res.alreadyPresent++; $item.result = 'alreadyPresent'; $placed = $true }
                else { $res.collisions.Add([ordered]@{ path = $orig; reason = 'A different file now has this name: not overwritten.' }); $item.result = 'collision' }
            } else {
                $pd = [IO.Path]::GetDirectoryName($orig)
                if (-not [IO.Directory]::Exists($pd)) { Assert-WsmPermitted $pd $root; [void] [IO.Directory]::CreateDirectory($pd); $res.foldersRecreated++ }
                [IO.File]::Copy($src, $orig, $false)
                Set-WsmAttributes $orig ([int] $f['attributes'])
                if ((Get-WsmHash $orig) -ne $hash) { throw 'Restored copy does not match the recorded hash.' }
                $res.restored++; $item.result = 'restored'; $placed = $true
            }
            if ($placed -and $applied -in 'move', 'rename' -and $newPath -and -not $newPath.Equals($orig, [StringComparison]::OrdinalIgnoreCase)) {
                Assert-WsmPermitted $newPath $root
                if ([IO.File]::Exists($newPath)) {
                    if ((Get-WsmHash $newPath) -eq $hash) {
                        if (([IO.File]::GetAttributes($newPath) -band [IO.FileAttributes]::ReadOnly) -ne 0) { [IO.File]::SetAttributes($newPath, [IO.FileAttributes]::Normal) }
                        [IO.File]::Delete($newPath); $res.removedCopies++
                    } else { $res.collisions.Add([ordered]@{ path = $newPath; reason = 'The organized copy changed since Apply: kept.' }) }
                }
            }
        } catch { $item.result = 'failed'; $item.error = $_.Exception.Message; $res.errors.Add("$orig : $($_.Exception.Message)") }
        $res.items.Add($item)
    }
    # 3. Folders the organizer created, when empty again.
    foreach ($c in @(@(Get-WsmList $man 'createdFolders') | Sort-Object { ([string] $_['path']).Length } -Descending)) {
        $root = Get-WsmRootByScope $Ctx (Get-WsmText $c 'scope')
        $p = Get-WsmText $c 'path'
        if (-not $root) { continue }
        try {
            Assert-WsmPermitted $p $root
            if ([IO.Directory]::Exists($p) -and -not @([IO.Directory]::GetFileSystemEntries($p)).Count) { [IO.Directory]::Delete($p, $false); $res.foldersRemoved++ }
        } catch { $res.errors.Add("$p : $($_.Exception.Message)") }
    }
    if ($res.errors.Count -eq $errorsBefore) {
        $man['status'] = 'restored'
        $man['restoredUtc'] = (Get-Date).ToUniversalTime().ToString('o')
        Write-WsmJson $mPath $man
    }
    return @{ id = (Get-WsmText $man 'id') }
}

# ------------------------------------------------------------------------------------------------
# Report
# ------------------------------------------------------------------------------------------------

function Get-WsmInventoryList {
    param($Entries, [switch] $Projected, $Ctx)
    $list = New-Object Collections.Generic.List[object]
    foreach ($e in $Entries) {
        if ($Projected -and $e.action -eq 'remove') { continue }
        $path = $e.path; $rel = $e.relativePath
        if ($Projected -and $e.action -in 'move', 'rename') {
            $path = $e.destination
            $root = Get-WsmRootByScope $Ctx $e.scope
            $rel = Get-WsmRelative $root.path $path
        }
        $list.Add([ordered]@{ scope = $e.scope; relativePath = $rel; path = $path; type = $e.type; target = $e.target; arguments = $e.arguments; workingDirectory = $e.workingDirectory; icon = $e.icon; description = $e.description; targetExists = $e.targetExists })
    }
    return , @($list | Sort-Object { $_.scope }, { $_.relativePath })
}

function Format-WsmInventoryText {
    param($List, [string] $Title)
    $l = New-Object Collections.Generic.List[string]
    $l.Add($Title); $l.Add('')
    foreach ($x in $List) { $l.Add(("[{0}] {1} -> {2} {3}" -f $x.scope, $x.relativePath, $x.target, $x.arguments).TrimEnd()) }
    return ($l -join "`r`n")
}

function Format-WsmReportText {
    param($Rep)
    $l = New-Object Collections.Generic.List[string]
    $l.Add("WDB Start Menu Organizer $($Rep.version) - $(if ($Rep.preview) { 'PREVIEW (nothing was changed)' } else { 'APPLY' }) - mode $($Rep.mode)")
    $l.Add("Started (UTC): $($Rep.startedUtc); duration: $($Rep.durationMs) ms; status: $($Rep.status) (exit $($Rep.exitCode))")
    $l.Add("Target user: $($Rep.targetUser.name) $($Rep.targetUser.sid)")
    foreach ($r in $Rep.roots) { $l.Add("Root ($($r.scope)): $($r.path)") }
    $l.Add('')
    $l.Add('Counts:')
    foreach ($k in $Rep.counts.Keys) { $l.Add(("  {0,-22} {1}" -f $k, $Rep.counts[$k])) }
    $l.Add('')
    if ($Rep.backup) { $l.Add("Backup: $($Rep.backup.path)"); $l.Add("Restore (undo this run): $($Rep.restore.command)"); $l.Add("Restore the original layout (every run): $($Rep.restore.originalLayoutCommand)") } else { $l.Add('Backup: none (preview, or nothing to change)') }
    $sections = @(
        @{ t = 'Removals'; f = { $_.action -eq 'remove' } }, @{ t = 'Moves'; f = { $_.action -eq 'move' } }, @{ t = 'Renames (same folder)'; f = { $_.action -eq 'rename' } },
        @{ t = 'Protected'; f = { $_.action -eq 'protect' } }, @{ t = 'Unresolved targets (kept)'; f = { $_.kind -eq 'unresolved' } }, @{ t = 'Kept (with a note)'; f = { $_.action -eq 'keep' -and $_.reason -and $_.kind -ne 'unresolved' } },
        @{ t = 'Skipped (reported only)'; f = { $_.action -eq 'skip' } }
    )
    foreach ($s in $sections) {
        $items = @($Rep.actions | Where-Object $s.f)
        if (-not $items.Count) { continue }
        $l.Add(''); $l.Add("$($s.t) ($($items.Count)):")
        foreach ($a in $items) {
            $dest = $(if ($a.destination) { " -> $($a.destination)" } else { '' })
            $l.Add("  [$($a.scope)] $($a.relativePath)$dest | $($a.kind) | $($a.reason)$(if ($a.result) { " | $($a.result)" })$(if ($a.error) { " | ERROR $($a.error)" })")
        }
    }
    foreach ($pair in @(@{ t = 'Collisions'; v = $Rep.collisions }, @{ t = 'SYSTEM-profile targets (kept, never rewritten)'; v = $Rep.systemProfileTargets }, @{ t = 'Reparse points (skipped)'; v = $Rep.reparsePoints })) {
        if (-not @($pair.v).Count) { continue }
        $l.Add(''); $l.Add("$($pair.t) ($(@($pair.v).Count)):")
        foreach ($x in @($pair.v)) { $l.Add("  $(($x.Values | ForEach-Object { [string] $_ }) -join ' | ')") }
    }
    $l.Add(''); $l.Add("Packaged apps: $($Rep.packagedApps.count). $($Rep.packagedApps.note)")
    foreach ($w in @($Rep.warnings)) { $l.Add("Warning: $w") }
    return ($l -join "`r`n")
}

function Get-WsmRestoreCommand {
    param($Ctx, [string] $Id)
    $which = $(if ($Id -eq '-All') { '-All' } else { "-BackupId $Id" })
    $cmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$($script:WsmScriptPath)`" -Restore $which -BackupRoot `"$($Ctx.backupRoot)`""
    if ($Ctx.targetUser.sid) { $cmd += " -TargetUser $($Ctx.targetUser.sid)" }
    if ($Ctx.inputRoot) { $cmd += " -InputRoot `"$($Ctx.inputRoot)`"" }
    $cmd += " -ReportPath `"$($Ctx.reportPath)`""
    return $cmd
}

# ------------------------------------------------------------------------------------------------
# Entry point
# ------------------------------------------------------------------------------------------------

function Initialize-WsmContext {
    param([hashtable] $P)
    $noSys = ($env:WDB_NO_SYSTEM_CHANGES -eq '1')
    $warnings = New-Object Collections.Generic.List[string]
    if ($P.Apply -and $P.Restore) { throw (New-WsmRefusal '-Apply and -Restore cannot be combined.') }
    if ($P.MachineOnly -and $P.UserOnly) { throw (New-WsmRefusal '-MachineOnly and -UserOnly cannot be combined.') }
    $identity = Get-WsmCurrentIdentity
    $tu = [ordered]@{ name = ''; sid = ''; profile = '' }
    $systemSids = 'S-1-5-18', 'S-1-5-19', 'S-1-5-20'
    if ($P.TargetUser) {
        $t = [string] $P.TargetUser
        if ($t -match '(?i)^(nt authority\\)?(system|local ?service|network ?service)$') { throw (New-WsmRefusal "Never SYSTEM's own Start menu: -TargetUser $t.") }
        if ($t -match '^S-1-') { $tu.sid = $t; $tu.name = Resolve-WsmSidName $t }
        else {
            $tu.name = $t
            try { $tu.sid = Resolve-WsmAccountSid $t } catch { if (-not $P.InputRoot) { throw (New-WsmRefusal "Unknown target user '$t'.") } }
        }
        if ($tu.sid -in $systemSids) { throw (New-WsmRefusal "Never SYSTEM's own Start menu: -TargetUser $t.") }
    } elseif ($identity.isSystem) {
        throw (New-WsmRefusal 'Running as SYSTEM requires -TargetUser <name|SID> (SYSTEM''s own Start menu is never organized).')
    } else { $tu.sid = $identity.sid; $tu.name = $identity.name }
    $inputFull = ''
    if ($P.InputRoot) {
        try { $inputFull = [IO.Path]::GetFullPath($P.InputRoot).TrimEnd('\') } catch { throw (New-WsmRefusal "Invalid -InputRoot '$($P.InputRoot)'.") }
        if (-not [IO.Directory]::Exists($inputFull)) { throw (New-WsmRefusal "-InputRoot not found: $inputFull") }
        $machinePath = Join-Path $inputFull 'Machine\Start Menu'
        $userPath = Join-Path $inputFull 'User\Start Menu'
    } else {
        if ($noSys) { throw (New-WsmRefusal 'WDB_NO_SYSTEM_CHANGES=1: the real Start menu is never used; pass -InputRoot.') }
        $machinePath = Get-WsmCommonStartMenuPath
        if ($P.TargetUser -or $identity.isSystem) {
            if (-not $tu.sid) { throw (New-WsmRefusal 'The target user has no SID.') }
            $tu.profile = Get-WsmProfilePath $tu.sid
            if (-not $tu.profile -or -not [IO.Directory]::Exists($tu.profile)) { throw (New-WsmRefusal "No profile folder for $($tu.sid).") }
            $userPath = Get-WsmUserStartMenuPath $tu.sid $tu.profile
        } else {
            $tu.profile = [Environment]::GetFolderPath('UserProfile')
            $userPath = Get-WsmCurrentUserStartMenuPath
        }
        if ($userPath -match '(?i)\\config\\systemprofile(\\|$)') { throw (New-WsmRefusal "Never SYSTEM's own Start menu: $userPath") }
    }
    $roots = New-Object Collections.Generic.List[object]
    foreach ($x in @(@{ scope = 'machine'; path = $machinePath; on = -not $P.UserOnly }, @{ scope = 'user'; path = $userPath; on = -not $P.MachineOnly })) {
        $full = [IO.Path]::GetFullPath($x.path).TrimEnd('\')
        if (-not $x.on) { continue }
        if ([IO.Directory]::Exists($full) -and ([IO.File]::GetAttributes($full) -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw (New-WsmRefusal "The $($x.scope) Start menu root is a junction or symbolic link: $full") }
        if (-not [IO.Directory]::Exists($full)) { $warnings.Add("The $($x.scope) Start menu does not exist: $full") }
        $roots.Add(@{ scope = $x.scope; path = $full; programs = (Join-Path $full 'Programs') })
    }
    $mFull = [IO.Path]::GetFullPath($machinePath).TrimEnd('\'); $uFull = [IO.Path]::GetFullPath($userPath).TrimEnd('\')
    if ((Test-WsmInsideRoot $mFull $uFull) -or (Test-WsmInsideRoot $uFull $mFull)) { throw (New-WsmRefusal 'The user and all-users Start menu roots overlap.') }
    # Output folders: explicit, never inside a Start menu.
    $needBackup = $P.Apply -or $P.Restore
    if (-not $P.BackupRoot) { if ($noSys -and $needBackup) { throw (New-WsmRefusal 'WDB_NO_SYSTEM_CHANGES=1: pass -BackupRoot.') }; $P.BackupRoot = Join-Path $env:ProgramData 'WindowsDeploymentBuilder\StartMenu\Backups' }
    if (-not $P.ReportPath) { if ($noSys) { throw (New-WsmRefusal 'WDB_NO_SYSTEM_CHANGES=1: pass -ReportPath.') }; $P.ReportPath = Join-Path $env:ProgramData 'WindowsDeploymentBuilder\StartMenu\Reports' }
    $backupFull = [IO.Path]::GetFullPath($P.BackupRoot).TrimEnd('\')
    $reportFull = [IO.Path]::GetFullPath($P.ReportPath).TrimEnd('\')
    foreach ($o in @($backupFull, $reportFull)) {
        foreach ($s in @($mFull, $uFull)) { if ((Test-WsmInsideRoot $o $s) -or (Test-WsmInsideRoot $s $o)) { throw (New-WsmRefusal "Output folder inside a Start menu root: $o") } }
    }
    # Rules and configuration.
    $rulesPath = $P.RulesPath
    if (-not $rulesPath) {
        foreach ($c in @((Join-Path $script:WsmScriptRoot '..\rules\start-menu-rules.json'), (Join-Path $script:WsmScriptRoot 'start-menu-rules.json'))) { if ([IO.File]::Exists($c)) { $rulesPath = [IO.Path]::GetFullPath($c); break } }
    }
    if (-not $rulesPath -or -not [IO.File]::Exists($rulesPath)) { throw (New-WsmRefusal "Rules file not found: $rulesPath") }
    try { $rules = Import-WsmRules $rulesPath } catch { throw (New-WsmRefusal "Rules file not valid: $($_.Exception.Message)") }
    if ($P.ConfigPath -and -not [IO.File]::Exists($P.ConfigPath)) { throw (New-WsmRefusal "Configuration not found: $($P.ConfigPath)") }
    try { $config = Import-WsmConfig $P.ConfigPath $rules $warnings } catch { throw (New-WsmRefusal "Configuration not valid: $($_.Exception.Message)") }
    $mode = $(if ($P.Mode) { $P.Mode } elseif ($config.mode) { $config.mode } elseif ($config.present) { 'Flatten' } else { 'CleanOnly' })
    $catalogIndex = @{}
    foreach ($c in $config.catalog) {
        foreach ($n in @(@($c.detectNames) + @($c.displayName))) { if ($n -and -not $catalogIndex.Contains($n)) { $catalogIndex[$n] = $c } }
    }
    return @{
        mode = $mode; options = $config.options; config = $config; rules = $rules; roots = $roots; targetUser = $tu; identity = $identity
        backupRoot = $backupFull; reportPath = $reportFull; inputRoot = $inputFull; warnings = $warnings; catalogIndex = $catalogIndex; archTwins = @{}; inventory = $null; managedFolders = $null; appFolders = $null; elevated = $(if ($inputFull) { $false } else { Test-WsmElevated })
    }
}

<#
    Runs the organizer. Returns @{ exitCode; report; reportPath; message }.
    -Preview (default) changes nothing; -Apply executes the same plan after a verified backup; -Restore puts a backup back.
#>
function Invoke-WsmOrganizer {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param([string] $Mode, [switch] $Preview, [switch] $Apply, [switch] $Restore, [switch] $All, [string] $BackupId, [string] $TargetUser, [switch] $MachineOnly, [switch] $UserOnly,
          [string] $RulesPath, [string] $ConfigPath, [string] $ReportPath, [string] $BackupRoot, [string] $InputRoot)
    Set-StrictMode -Version 2.0
    $ErrorActionPreference = 'Stop'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $started = (Get-Date).ToUniversalTime().ToString('o')
    $out = @{ exitCode = 20; report = $null; reportPath = ''; message = ''; timings = [ordered]@{} }
    $P = @{ Mode = $Mode; Apply = [bool] $Apply; Restore = [bool] $Restore; TargetUser = $TargetUser; MachineOnly = [bool] $MachineOnly; UserOnly = [bool] $UserOnly
            RulesPath = $RulesPath; ConfigPath = $ConfigPath; ReportPath = $ReportPath; BackupRoot = $BackupRoot; InputRoot = $InputRoot }
    $whatIf = $false
    if ($P.Apply -and -not $PSCmdlet.ShouldProcess('Start menu shortcuts', 'Apply the organizer plan')) { $P.Apply = $false; $whatIf = $true }
    if ($P.Restore -and -not $PSCmdlet.ShouldProcess('Start menu shortcuts', 'Restore a backup')) { $P.Restore = $false; $whatIf = $true }
    $ctx = $null
    try {
        $ctx = Initialize-WsmContext $P
        if ($whatIf) { $ctx.warnings.Add('-WhatIf: run as a preview; nothing was changed.') }
        if (-not [IO.Directory]::Exists($ctx.reportPath)) { [void] [IO.Directory]::CreateDirectory($ctx.reportPath) }
        $enc = New-Object Text.UTF8Encoding($false)
        if ($P.Restore) {
            $r = Invoke-WsmRestore $ctx $BackupId ([bool] $All)
            $rep = [ordered]@{
                version = $script:WsmVersion; operation = 'restore'; startedUtc = $started; durationMs = [int] $sw.ElapsedMilliseconds; backupId = $r.id; backupPath = $r.path
                restored = $r.restored; alreadyPresent = $r.alreadyPresent; removedCopies = $r.removedCopies; foldersRecreated = $r.foldersRecreated; foldersRemoved = $r.foldersRemoved
                all = [bool] $All; backups = $r.backups.ToArray(); note = $r.note; skippedOtherStartMenus = $r.skipped
                collisions = $r.collisions.ToArray(); errors = $r.errors.ToArray(); items = $r.items.ToArray()
                exitCode = $(if ($r.errors.Count) { 20 } elseif ($r.collisions.Count) { 10 } else { 0 })
            }
            $out.exitCode = $rep.exitCode
            $out.reportPath = Join-Path $ctx.reportPath 'start-menu-organizer-restore.json'
            Write-WsmJson $out.reportPath $rep
            $txt = @("WDB Start Menu Organizer - RESTORE$(if ($All) { ' -All (original layout)' }) of $($r.backups.Count) backup(s): $(($r.backups | ForEach-Object { $_.id }) -join ', ') $($r.note)", "Restored: $($r.restored); already present: $($r.alreadyPresent); organized copies removed: $($r.removedCopies); folders recreated: $($r.foldersRecreated); created folders removed: $($r.foldersRemoved)", "Duration: $($rep.durationMs) ms; exit $($rep.exitCode)")
            foreach ($c in $r.collisions) { $txt += "Collision: $($c.path) - $($c.reason)" }
            foreach ($x in $r.errors) { $txt += "Error: $x" }
            [IO.File]::WriteAllText((Join-Path $ctx.reportPath 'start-menu-organizer-restore.txt'), ($txt -join "`r`n"), $enc)
            $out.report = $rep
            return $out
        }
        $t0 = $sw.ElapsedMilliseconds
        $inv = Get-WsmInventory $ctx
        $ctx.inventory = $inv
        $out.timings.inventoryMs = $sw.ElapsedMilliseconds - $t0
        $t0 = $sw.ElapsedMilliseconds
        $ctx.archTwins = Get-WsmArchTwins $inv.entries $ctx.rules
        $plan = New-WsmPlan $ctx $inv
        $out.timings.planMs = $sw.ElapsedMilliseconds - $t0
        $packaged = @{ count = 0; apps = @(); note = '' }
        try {
            $pk = Get-WsmPackagedApps $ctx.targetUser.sid ($ctx.identity.isSystem -or ($ctx.targetUser.sid -and $ctx.targetUser.sid -ne $ctx.identity.sid)) $ctx.inputRoot
            $packaged.count = $pk.Count; $packaged.apps = @($pk | ForEach-Object { [ordered]@{ name = $_.name; appId = $_.appId } })
        } catch { $ctx.warnings.Add("Packaged apps not listed: $($_.Exception.Message)") }
        $packaged.note = 'Packaged (Store/MSIX) apps have no shortcut file: they cannot be placed in folders by file-system means and are never changed (WindowsApps is never touched, nothing is unregistered).'
        $backup = $null
        $changes = @($plan.entries | Where-Object { $_.action -in 'remove', 'move', 'rename' }).Count + $plan.folderActions.Count
        $before = Get-WsmInventoryList $inv.entries -Ctx $ctx
        if ($P.Apply -and $changes -gt 0) {
            $t0 = $sw.ElapsedMilliseconds
            $backup = New-WsmBackup $ctx $plan
            $out.timings.backupMs = $sw.ElapsedMilliseconds - $t0
            $t0 = $sw.ElapsedMilliseconds
            Invoke-WsmApply $ctx $plan $backup
            $out.timings.applyMs = $sw.ElapsedMilliseconds - $t0
        }
        if ($P.Apply) {
            $afterInv = Get-WsmInventory $ctx
            $after = Get-WsmInventoryList $afterInv.entries -Ctx $ctx
        } else { $after = Get-WsmInventoryList $inv.entries -Projected -Ctx $ctx }
        # Report.
        $acts = New-Object Collections.Generic.List[object]
        foreach ($e in @($plan.entries | Sort-Object { $_.id })) {
            $acts.Add([ordered]@{
                id = $e.id; name = $e.name; path = $e.path; relativePath = $e.relativePath; scope = $e.scope; type = $e.type; folder = $e.folder; target = $e.target; arguments = $e.arguments
                workingDirectory = $e.workingDirectory; icon = $e.icon; description = $e.description; targetExists = $e.targetExists; publisher = $e.publisher; appId = $e.appId
                catalogId = $e.catalogId; wingetId = $e.wingetId; category = $e.category; categorySource = $e.categorySource; collection = $e.collection; kind = $e.kind; action = $e.action; destination = $e.destination
                newName = $e.newName; reason = $e.reason; rule = $e.rule; result = $e.result; error = $(if ($e.error) { $e.error } else { $e.readError })
            })
        }
        foreach ($fa in $plan.folderActions) {
            $acts.Add([ordered]@{ id = $fa.id; name = (Get-WsmLeaf $fa.relativePath); path = $fa.path; relativePath = $fa.relativePath; scope = $fa.scope; type = 'folder'; folder = ''; target = ''; arguments = ''
                                  workingDirectory = ''; icon = ''; description = ''; targetExists = ''; publisher = ''; appId = ''; catalogId = ''; wingetId = ''; category = ''; collection = ''
                                  kind = 'emptyFolder'; action = 'remove'; destination = ''; newName = ''; reason = $fa.reason; rule = 'emptyFolder'; result = $fa.result; error = $fa.error })
        }
        $planEntries = $plan.entries
        $rm = { param([string[]] $Kinds) @($planEntries | Where-Object { $_.action -eq 'remove' -and $_.kind -in $Kinds }).Count }
        $errs = @($planEntries | Where-Object { $_.result -eq 'failed' -or $_.readError }).Count + @($plan.folderActions | Where-Object { $_.result -eq 'failed' }).Count + $inv.errors.Count
        $counts = [ordered]@{
            inspected = @($planEntries | Where-Object { $_.type -ne 'other' }).Count
            uninstallers = (& $rm 'uninstaller'); documentation = (& $rm 'documentation', 'licenseReadme', 'releaseNotes'); websites = (& $rm 'website'); promotional = (& $rm 'promotional')
            duplicates = (& $rm 'duplicate'); flattened = @($planEntries | Where-Object { $_.flattened }).Count; emptyFolders = $plan.folderActions.Count
            renamed = @($planEntries | Where-Object { $_.renamed -and $_.action -in 'move', 'rename' }).Count; categorized = @($planEntries | Where-Object { $_.categorized }).Count
            collectionsPreserved = $plan.collectionsPreserved; protected = @($planEntries | Where-Object { $_.action -eq 'protect' }).Count
            unresolved = @($planEntries | Where-Object { $_.kind -eq 'unresolved' }).Count; systemProfileTargets = $plan.systemProfileTargets.Count; errors = $errs
            alternateLaunch = (& $rm 'alternateLaunch'); removed = @($planEntries | Where-Object { $_.action -eq 'remove' }).Count; moved = @($planEntries | Where-Object { $_.action -eq 'move' }).Count
            collisions = $plan.collisions.Count; reparsePoints = $inv.reparse.Count; outsidePrograms = @($planEntries | Where-Object { $_.kind -eq 'outsidePrograms' }).Count; packagedApps = $packaged.count
        }
        $exit = $(if ($counts.errors -or $counts.unresolved -or $counts.collisions -or $counts.reparsePoints) { 10 } else { 0 })
        $rep = [ordered]@{
            version = $script:WsmVersion; mode = $ctx.mode; preview = (-not $P.Apply); startedUtc = $started; durationMs = 0
            status = $(if ($exit -eq 0) { 'completed' } else { 'completedWithWarnings' }); exitCode = $exit
            targetUser = [ordered]@{ name = $ctx.targetUser.name; sid = $ctx.targetUser.sid; profile = $ctx.targetUser.profile }
            roots = @($ctx.roots | ForEach-Object { [ordered]@{ scope = $_.scope; path = $_.path } })
            options = $ctx.options; grouping = $ctx.config.grouping; rulesVersion = $ctx.rules.version
            counts = $counts; actions = $acts.ToArray()
            packagedApps = [ordered]@{ count = $packaged.count; note = $packaged.note; apps = $packaged.apps }
            systemProfileTargets = $plan.systemProfileTargets.ToArray(); collisions = $plan.collisions.ToArray(); reparsePoints = $inv.reparse.ToArray()
            backup = $(if ($backup) { [ordered]@{ id = $backup.id; path = $backup.path; manifest = $backup.manifestPath } } else { $null })
            restore = [ordered]@{ command = $(if ($backup) { Get-WsmRestoreCommand $ctx $backup.id } else { '' }); originalLayoutCommand = (Get-WsmRestoreCommand $ctx '-All') }
            warnings = @($ctx.warnings) + @($inv.errors); timings = $out.timings
        }
        $rep.durationMs = [int] $sw.ElapsedMilliseconds
        $out.reportPath = Join-Path $ctx.reportPath 'start-menu-organizer.json'
        Write-WsmJson $out.reportPath $rep
        [IO.File]::WriteAllText((Join-Path $ctx.reportPath 'start-menu-organizer.txt'), (Format-WsmReportText $rep), $enc)
        Write-WsmJson (Join-Path $ctx.reportPath 'start-menu-before.json') $before
        [IO.File]::WriteAllText((Join-Path $ctx.reportPath 'start-menu-before.txt'), (Format-WsmInventoryText $before 'Start menu before the organizer'), $enc)
        Write-WsmJson (Join-Path $ctx.reportPath 'start-menu-after.json') $after
        [IO.File]::WriteAllText((Join-Path $ctx.reportPath 'start-menu-after.txt'), (Format-WsmInventoryText $after $(if ($P.Apply) { 'Start menu after the organizer' } else { 'Start menu after the organizer (PROJECTED by the preview)' })), $enc)
        $out.exitCode = $exit
        $out.report = $rep
        return $out
    } catch {
        $msg = $_.Exception.Message
        $out.exitCode = 20
        $out.message = $msg
        $out.detail = $_.ScriptStackTrace
        # The refusal is reported too: in the validated report folder, or (refused before validation) in an
        # explicit -ReportPath that is not inside any 'Start Menu' folder.
        $rp = ''
        if ($ctx -and $ctx.reportPath) { $rp = $ctx.reportPath }
        elseif ($P.ReportPath) { try { $full = [IO.Path]::GetFullPath($P.ReportPath).TrimEnd('\'); if ($full -notmatch '(?i)\\Start Menu(\\|$)' -and -not [IO.File]::Exists($full)) { $rp = $full } } catch { } }
        if ($rp) {
            try {
                if (-not [IO.Directory]::Exists($rp)) { [void] [IO.Directory]::CreateDirectory($rp) }
                $rep = [ordered]@{ version = $script:WsmVersion; mode = $(if ($ctx) { $ctx.mode } else { $P.Mode }); preview = (-not $P.Apply); startedUtc = $started; durationMs = [int] $sw.ElapsedMilliseconds; status = 'refused'; exitCode = 20; message = $msg; counts = $null; actions = @(); backup = $null }
                $out.reportPath = Join-Path $rp $(if ($P.Restore) { 'start-menu-organizer-restore.json' } else { 'start-menu-organizer.json' })
                Write-WsmJson $out.reportPath $rep
                $out.report = $rep
            } catch { }
        }
        return $out
    }
}

# Run directly (not dot-sourced): execute and exit with the contract's exit code.
if ($MyInvocation.InvocationName -ne '.') {
    $r = Invoke-WsmOrganizer -Mode $Mode -Preview:$Preview -Apply:$Apply -Restore:$Restore -All:$All -BackupId $BackupId -TargetUser $TargetUser -MachineOnly:$MachineOnly -UserOnly:$UserOnly `
        -RulesPath $RulesPath -ConfigPath $ConfigPath -ReportPath $ReportPath -BackupRoot $BackupRoot -InputRoot $InputRoot
    if ($r.exitCode -eq 20) { Write-Output "Start Menu Organizer refused or failed: $($r.message)" }
    elseif ($r.report -and $r.report.Contains('counts') -and $r.report.counts) {
        $c = $r.report.counts
        Write-Output ("Start Menu Organizer {0} ({1}, {2}): {3} inspected, {4} removed, {5} moved, {6} renamed, {7} protected, {8} unresolved. Report: {9}" -f $script:WsmVersion, $r.report.mode, $(if ($r.report.preview) { 'preview' } else { 'applied' }), $c.inspected, $c.removed, $c.moved, $c.renamed, $c.protected, $c.unresolved, $r.reportPath)
    } else { Write-Output "Start Menu Organizer: done. Report: $($r.reportPath)" }
    exit $r.exitCode
}
