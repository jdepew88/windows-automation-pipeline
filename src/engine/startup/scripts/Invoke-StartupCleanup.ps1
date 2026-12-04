#Requires -Version 5.1
<#
.SYNOPSIS
    Windows Deployment Builder - Startup Application Cleanup 1.0.0.

.DESCRIPTION
    Disables every ordinary application startup entry of the computer and of ONE target user, exactly
    as Task Manager / Settings > Apps > Startup do it, and preserves only the genuinely necessary ones
    (Windows Security and the installed antivirus' own components, required hardware/driver helpers,
    accessibility, update mechanisms, WDB components, the configuration's exceptions).

    Disable, never delete:
      Run (HKCU/HKLM)          -> ...\Explorer\StartupApproved\Run            03 00 00 00 + FILETIME (UTC)
      Run (HKLM WOW6432Node)   -> ...\Explorer\StartupApproved\Run32
      Startup folders (.lnk)   -> ...\Explorer\StartupApproved\StartupFolder  (the file stays)
      Packaged startup tasks   -> <user classes>\Local Settings\...\AppModel\SystemAppData\<family>\<task> State = 1
      Logon scheduled tasks    -> reported only, unless a rule in startup-rules.json names a UI launcher task
    RunOnce, policy Run keys, services, drivers, \Microsoft\ tasks, Winlogon, Active Setup and shell
    extensions are never changed. Nothing is deleted, nothing is started, nothing is downloaded.

    Preview (the default) changes nothing. Apply makes a verified backup first (fail closed, exit 20),
    then writes. Restore is an undo stack: -Restore undoes the newest Apply, -Restore -All every one,
    newest first; -BackupId one backup. A second Apply changes nothing and makes no backup.

    As SYSTEM, -TargetUser <name|SID> is required. The user's registry is HKU\<SID> when Windows has
    loaded it; otherwise NTUSER.DAT (and UsrClass.dat for packaged tasks) is loaded with reg.exe under a
    unique HKU\WDB_SUC_<id> key and always unloaded. When that is impossible the user's entries are
    reported as skipped (exit 10). SYSTEM's own hive is never used.

    -Simulation <file> (tests): a JSON "computer" replaces the registry, the Startup folders, the
    packaged tasks, the scheduled tasks and the identity; nothing real is read or written, and the file
    is updated with the simulated result. With WDB_NO_SYSTEM_CHANGES=1 every real adapter throws.

    Dot-sourcing the script defines the functions only. Running it exits with 0 (success), 10
    (completed with warnings) or 20 (refused or failed). Contracts: docs/startup-cleanup/contracts.md.

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File Invoke-StartupCleanup.ps1 -ReportPath C:\WDB-SC\preview
    powershell -NoProfile -ExecutionPolicy Bypass -File Invoke-StartupCleanup.ps1 -Apply -TargetUser S-1-5-21-...-1001
    powershell -NoProfile -ExecutionPolicy Bypass -File Invoke-StartupCleanup.ps1 -Restore -All -TargetUser S-1-5-21-...-1001
#>
[CmdletBinding()]
param(
    [switch] $Preview,
    [switch] $Apply,
    [switch] $Restore,
    [switch] $All,
    [string] $BackupId,
    [string] $TargetUser,
    [string] $ConfigPath,
    [string] $RulesPath,
    [string] $ReportPath,
    [string] $BackupRoot,
    [string] $Simulation
)

$script:WscVersion = '1.0.0'
$script:WscScriptPath = $PSCommandPath
$script:WscScriptRoot = $PSScriptRoot
$script:WscSim = $null
$script:WscSimPath = ''
$script:WscSimLog = $null
$script:WscShell = $null
$script:WscRxOptions = [Text.RegularExpressions.RegexOptions] 'IgnoreCase, CultureInvariant'
$script:WscApprovedSub = 'Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved'
$script:WscSystemAppDataSub = 'Local Settings\Software\Microsoft\Windows\CurrentVersion\AppModel\SystemAppData'
$script:WscSystemSids = @('S-1-5-18', 'S-1-5-19', 'S-1-5-20')

# ------------------------------------------------------------------------------------------------
# Small helpers (pure)
# ------------------------------------------------------------------------------------------------

<# JSON objects -> Hashtable (case-insensitive keys), arrays -> object[] (StrictMode-safe access). #>
function ConvertTo-WscData {
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [Management.Automation.PSCustomObject]) {
        $h = @{}
        foreach ($p in $Value.PSObject.Properties) { $h[$p.Name] = ConvertTo-WscData $p.Value }
        return $h
    }
    if ($Value -is [Collections.IList] -and $Value -isnot [string]) {
        $l = New-Object Collections.Generic.List[object]
        foreach ($i in $Value) { $l.Add((ConvertTo-WscData $i)) }
        return , $l.ToArray()
    }
    return $Value
}

function Read-WscJsonFile {
    param([string] $Path)
    return ConvertTo-WscData (ConvertFrom-Json ([IO.File]::ReadAllText($Path)))
}

function Write-WscJson {
    param([string] $Path, $Data)
    [IO.File]::WriteAllText($Path, (ConvertTo-Json -InputObject $Data -Depth 12), (New-Object Text.UTF8Encoding($false)))
}

function Get-WscList {
    param($Table, [string] $Key)
    # Unrolled on purpose: callers collect with @(Get-WscList ...).
    if ($null -eq $Table -or -not $Table.Contains($Key) -or $null -eq $Table[$Key]) { return }
    return @($Table[$Key])
}

function Get-WscText {
    param($Table, [string] $Key, [string] $Default = '')
    if ($null -eq $Table -or -not $Table.Contains($Key) -or $null -eq $Table[$Key]) { return $Default }
    return [string] $Table[$Key]
}

function New-WscSet {
    param([object[]] $Items)
    $s = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($i in @($Items)) { if ($null -ne $i -and [string] $i) { [void] $s.Add([string] $i) } }
    return , $s
}

function New-WscRegex {
    param([string] $Pattern)
    if (-not $Pattern) { return $null }
    return New-Object Text.RegularExpressions.Regex($Pattern, $script:WscRxOptions)
}

function New-WscRefusal {
    param([string] $Message)
    $ex = New-Object InvalidOperationException("REFUSED: $Message")
    $ex.Data['wscRefused'] = $true
    return $ex
}

<# Lower-case letters and digits only: 'Google Drive' = 'googledrive'. #>
function Get-WscNorm {
    param([string] $Text)
    if (-not $Text) { return '' }
    return ($Text.ToLowerInvariant() -replace '[^a-z0-9]', '')
}

function ConvertTo-WscHex {
    param([byte[]] $Bytes)
    if ($null -eq $Bytes -or $Bytes.Length -eq 0) { return '' }
    return ([BitConverter]::ToString($Bytes) -replace '-', '')
}

function ConvertFrom-WscHex {
    param([string] $Hex)
    $h = ([string] $Hex) -replace '[\s-]', ''
    if ($h.Length % 2) { throw "Invalid hexadecimal value: $Hex" }
    $b = New-Object byte[] ($h.Length / 2)
    for ($i = 0; $i -lt $b.Length; $i++) { $b[$i] = [Convert]::ToByte($h.Substring($i * 2, 2), 16) }
    return , $b
}

function Get-WscSha256 {
    param([byte[]] $Bytes)
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash($Bytes)) -replace '-', '') } finally { $sha.Dispose() }
}

<# The value Task Manager writes to disable an entry: 03 00 00 00 + FILETIME (UTC, little-endian). #>
function New-WscDisabledBytes {
    param([datetime] $Utc)
    $b = New-Object byte[] 12
    $b[0] = 3
    $ft = [BitConverter]::GetBytes([int64] $Utc.ToFileTimeUtc())
    [Array]::Copy($ft, 0, $b, 4, 8)
    return , $b
}

<# @{ exePath; exe; arguments } of a command line ("quoted path" args | path.exe args | first token). #>
function Split-WscCommand {
    param([string] $Command)
    $c = ([string] $Command).Trim()
    $path = ''; $arguments = ''
    if ($c -match '^"([^"]*)"\s*(.*)$') { $path = $Matches[1]; $arguments = $Matches[2] }
    elseif ($c -match '(?i)^(.+?\.(?:exe|com|bat|cmd|lnk|vbs|ps1))(?:\s+(.*))?$') { $path = $Matches[1]; $arguments = [string] $Matches[2] }
    elseif ($c -match '^(\S+)\s*(.*)$') { $path = $Matches[1]; $arguments = $Matches[2] }
    $i = $path.LastIndexOfAny([char[]] @('\', '/'))
    $exe = $(if ($i -ge 0) { $path.Substring($i + 1) } else { $path })
    return @{ exePath = $path; exe = $exe; arguments = $arguments.Trim() }
}

# ------------------------------------------------------------------------------------------------
# Simulation (-Simulation <file>): a JSON computer, updated in place
# ------------------------------------------------------------------------------------------------

function Import-WscSimulation {
    param([string] $Path)
    $sim = Read-WscJsonFile $Path
    if ($null -eq $sim -or $sim -isnot [hashtable]) { throw 'The simulation file is not a JSON object.' }
    foreach ($k in 'registry', 'offlineHives', 'files', 'publishers', 'paths', 'identity') { if (-not $sim.Contains($k) -or $null -eq $sim[$k]) { $sim[$k] = @{} } }
    foreach ($k in 'users', 'tasks', 'securityCenter', 'failWrites') { if (-not $sim.Contains($k) -or $null -eq $sim[$k]) { $sim[$k] = @() } }
    $script:WscSimLog = New-Object Collections.Generic.List[object]
    foreach ($l in @(Get-WscList $sim 'log')) { $script:WscSimLog.Add($l) }
    $script:WscSim = $sim
    $script:WscSimPath = $Path
}

function Save-WscSimulation {
    if (-not $script:WscSim -or -not $script:WscSimPath) { return }
    $script:WscSim['log'] = $script:WscSimLog.ToArray()
    Write-WscJson $script:WscSimPath $script:WscSim
}

function Add-WscSimLog {
    param([string] $Op, [string] $Target, $Data)
    $script:WscSimLog.Add([ordered]@{ op = $Op; target = $Target; data = $Data })
}

function Get-WscSimKey {
    param([string] $Key, [bool] $Create)
    $reg = $script:WscSim['registry']
    $k = $Key.TrimEnd('\')
    if ($reg.Contains($k)) { return $reg[$k] }
    if ($Create) { $h = @{}; $reg[$k] = $h; return $h }
    return $null
}

function Find-WscSimUser {
    param([string] $SidOrName)
    foreach ($u in @($script:WscSim['users'])) {
        if (-not $u) { continue }
        $n = Get-WscText $u 'name'
        if ((Get-WscText $u 'sid') -ieq $SidOrName -or $n -ieq $SidOrName -or $n -like "*\$SidOrName") { return $u }
    }
    return $null
}

<# Moves an offline hive (relative keys) into the simulated registry below $Mount, or back. #>
function Move-WscSimHive {
    param([string] $Source, [string] $Mount, [bool] $Load)
    $reg = $script:WscSim['registry']
    $off = $script:WscSim['offlineHives']
    if ($Load) {
        $hive = $off[$Source]
        foreach ($rel in @($hive.Keys)) { $reg["$Mount\$rel"] = $hive[$rel] }
        [void] $off.Remove($Source)
    } else {
        $hive = @{}
        foreach ($k in @($reg.Keys)) {
            if ($k.StartsWith("$Mount\", [StringComparison]::OrdinalIgnoreCase)) { $hive[$k.Substring($Mount.Length + 1)] = $reg[$k]; [void] $reg.Remove($k) }
        }
        $off[$Source] = $hive
    }
}

# ------------------------------------------------------------------------------------------------
# Adapters (the ONLY places that read or write the computer; simulated with -Simulation)
# ------------------------------------------------------------------------------------------------

<# Second line of defence for the tests: the real computer is never used under WDB_NO_SYSTEM_CHANGES=1. #>
function Assert-WscRealSystem {
    param([string] $What)
    if ($env:WDB_NO_SYSTEM_CHANGES -eq '1') { throw "WDB_NO_SYSTEM_CHANGES=1: the real computer is never used ($What); pass -Simulation." }
}

function Get-WscCurrentIdentity {
    if ($script:WscSim) {
        $i = $script:WscSim['identity']
        return @{ sid = (Get-WscText $i 'sid'); name = (Get-WscText $i 'name'); isSystem = [bool] $i['isSystem']; elevated = [bool] $i['elevated'] }
    }
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $isSystem = ([string] $id.User.Value -eq 'S-1-5-18')
    $elevated = $isSystem -or (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    return @{ sid = [string] $id.User.Value; name = [string] $id.Name; isSystem = $isSystem; elevated = $elevated }
}

function Resolve-WscAccountSid {
    param([string] $Name)
    if ($script:WscSim) { $u = Find-WscSimUser $Name; if (-not $u) { throw "Unknown account $Name" }; return (Get-WscText $u 'sid') }
    return [string] (New-Object Security.Principal.NTAccount($Name)).Translate([Security.Principal.SecurityIdentifier]).Value
}

function Resolve-WscSidName {
    param([string] $Sid)
    if ($script:WscSim) { $u = Find-WscSimUser $Sid; if ($u) { return (Get-WscText $u 'name') }; return '' }
    try { return [string] (New-Object Security.Principal.SecurityIdentifier($Sid)).Translate([Security.Principal.NTAccount]).Value } catch { return '' }
}

<# ProfileImagePath of a SID (HKLM ProfileList); '' when unknown. #>
function Get-WscProfilePath {
    param([string] $Sid)
    if ($script:WscSim) { $u = Find-WscSimUser $Sid; if ($u) { return (Get-WscText $u 'profile') }; return '' }
    $v = Get-WscRegValue "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$Sid" 'ProfileImagePath'
    if ($null -eq $v) { return '' }
    return [Environment]::ExpandEnvironmentVariables([string] $v.data)
}

function Open-WscRealKey {
    param([string] $Key, [bool] $Writable = $false, [bool] $Create = $false)
    Assert-WscRealSystem "registry $Key"
    $k = $Key.TrimEnd('\')
    $i = $k.IndexOf('\')
    if ($i -lt 1) { throw "A registry root is never opened directly: $Key" }
    $hive = switch ($k.Substring(0, $i).ToUpperInvariant()) {
        'HKLM' { [Microsoft.Win32.RegistryHive]::LocalMachine }
        'HKU' { [Microsoft.Win32.RegistryHive]::Users }
        default { throw "Unsupported registry root: $Key" }
    }
    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey($hive, [Microsoft.Win32.RegistryView]::Registry64)
    try {
        if ($Create) { return $base.CreateSubKey($k.Substring($i + 1)) }
        return $base.OpenSubKey($k.Substring($i + 1), $Writable)
    } finally { $base.Dispose() }
}

function Test-WscRegKey {
    param([string] $Key)
    if ($script:WscSim) {
        $k = $Key.TrimEnd('\')
        foreach ($x in @($script:WscSim['registry'].Keys)) { if ($x -ieq $k -or $x.StartsWith("$k\", [StringComparison]::OrdinalIgnoreCase)) { return $true } }
        return $false
    }
    $h = Open-WscRealKey $Key
    if ($null -eq $h) { return $false }
    $h.Dispose()
    return $true
}

<# Value names of a key (sorted); empty when the key is absent. #>
function Get-WscRegValueNames {
    param([string] $Key)
    $list = New-Object Collections.Generic.List[string]
    if ($script:WscSim) {
        $k = Get-WscSimKey $Key $false
        if ($k) { foreach ($n in @($k.Keys)) { if ($n) { $list.Add([string] $n) } } }
    } else {
        $h = Open-WscRealKey $Key
        if ($h) { try { foreach ($n in $h.GetValueNames()) { if ($n) { $list.Add($n) } } } finally { $h.Dispose() } }
    }
    $list.Sort([StringComparer]::OrdinalIgnoreCase)
    return , $list.ToArray()
}

<# Subkey names of a key (sorted); empty when the key is absent. #>
function Get-WscRegSubKeyNames {
    param([string] $Key)
    $list = New-Object Collections.Generic.List[string]
    if ($script:WscSim) {
        $k = $Key.TrimEnd('\') + '\'
        $seen = New-WscSet @()
        foreach ($x in @($script:WscSim['registry'].Keys)) {
            if (-not $x.StartsWith($k, [StringComparison]::OrdinalIgnoreCase)) { continue }
            $seg = $x.Substring($k.Length).Split('\')[0]
            if ($seg -and $seen.Add($seg)) { $list.Add($seg) }
        }
    } else {
        $h = Open-WscRealKey $Key
        if ($h) { try { foreach ($n in $h.GetSubKeyNames()) { $list.Add($n) } } finally { $h.Dispose() } }
    }
    $list.Sort([StringComparer]::OrdinalIgnoreCase)
    return , $list.ToArray()
}

<# @{ kind; data } (data: string | byte[] | int) or $null when the value is absent. Never expands environment names. #>
function Get-WscRegValue {
    param([string] $Key, [string] $Name)
    if ($script:WscSim) {
        $k = Get-WscSimKey $Key $false
        if (-not $k -or -not $k.Contains($Name)) { return $null }
        $v = $k[$Name]
        $kind = Get-WscText $v 'type' 'String'
        $data = $v['data']
        if ($kind -eq 'Binary') { $data = ConvertFrom-WscHex ([string] $data) } elseif ($kind -eq 'DWord') { $data = [int] $data } else { $data = [string] $data }
        return @{ kind = $kind; data = $data }
    }
    $h = Open-WscRealKey $Key
    if ($null -eq $h) { return $null }
    try {
        if (@($h.GetValueNames()) -notcontains $Name) { return $null }
        return @{ kind = [string] $h.GetValueKind($Name); data = $h.GetValue($Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames) }
    } finally { $h.Dispose() }
}

<#
    The ONLY writes the engine makes: StartupApproved\Run|Run32|StartupFolder values (HKLM and the
    target user's hive) and the State value of a packaged startup task in the target user's classes hive.
#>
function Assert-WscWriteAllowed {
    param($Ctx, [string] $Key, [string] $Name)
    $k = $Key.TrimEnd('\')
    $ok = $false
    if ($Name) {
        if ($k -match ('(?i)^HKLM\\' + [regex]::Escape($script:WscApprovedSub) + '\\(Run|Run32|StartupFolder)$')) { $ok = $true }
        elseif ($Ctx.userKey -and $k -match ('(?i)^' + [regex]::Escape("$($Ctx.userKey)\$script:WscApprovedSub") + '\\(Run|StartupFolder)$')) { $ok = $true }
        elseif ($Ctx.classesKey -and $Name -eq 'State' -and $k -match ('(?i)^' + [regex]::Escape("$($Ctx.classesKey)\$script:WscSystemAppDataSub") + '\\[^\\]+\\[^\\]+$')) { $ok = $true }
    }
    if (-not $ok) { throw "Write refused (outside the StartupApproved and packaged-task State values): $k\$Name" }
}

function Set-WscRegValue {
    param($Ctx, [string] $Key, [string] $Name, [string] $Kind, $Data)
    Assert-WscWriteAllowed $Ctx $Key $Name
    if ($script:WscSim) {
        if (@($script:WscSim['failWrites']) -contains "$($Key.TrimEnd('\'))\$Name") { throw "Simulated write failure: $Key\$Name" }
        $d = $(if ($Kind -eq 'Binary') { ConvertTo-WscHex ([byte[]] $Data) } elseif ($Kind -eq 'DWord') { [int] $Data } else { [string] $Data })
        (Get-WscSimKey $Key $true)[$Name] = @{ type = $Kind; data = $d }
        Add-WscSimLog 'setValue' "$($Key.TrimEnd('\'))\$Name" $d
        return
    }
    $h = Open-WscRealKey $Key $true $true
    try {
        $rk = [Microsoft.Win32.RegistryValueKind] $Kind
        if ($Kind -eq 'Binary') { $h.SetValue($Name, [byte[]] $Data, $rk) }
        elseif ($Kind -eq 'DWord') { $h.SetValue($Name, [int] $Data, $rk) }
        else { $h.SetValue($Name, [string] $Data, $rk) }
    } finally { $h.Dispose() }
}

function Remove-WscRegValue {
    param($Ctx, [string] $Key, [string] $Name)
    Assert-WscWriteAllowed $Ctx $Key $Name
    if ($script:WscSim) {
        $k = Get-WscSimKey $Key $false
        if ($k -and $k.Contains($Name)) { [void] $k.Remove($Name) }
        Add-WscSimLog 'deleteValue' "$($Key.TrimEnd('\'))\$Name" $null
        return
    }
    $h = Open-WscRealKey $Key $true
    if ($null -eq $h) { return }
    try { $h.DeleteValue($Name, $false) } finally { $h.Dispose() }
}

function Invoke-WscRegExe {
    param([string[]] $Arguments)
    Assert-WscRealSystem 'reg.exe'
    $ErrorActionPreference = 'Continue'
    $out = & (Join-Path $env:SystemRoot 'System32\reg.exe') @Arguments 2>&1
    return @{ exitCode = $LASTEXITCODE; output = ((@($out) | ForEach-Object { [string] $_ }) -join ' ').Trim() }
}

<#
    Sets $Ctx.userKey / $Ctx.classesKey (HKU\<SID>[_Classes] when Windows loaded them, else a unique
    HKU\WDB_SUC_<id>[_Classes] loaded here) or the reasons they are not available. Never SYSTEM's hive.
#>
function Mount-WscUserHive {
    param($Ctx)
    $sid = $Ctx.targetUser.sid
    $mountName = 'WDB_SUC_' + [guid]::NewGuid().ToString('N').Substring(0, 8)
    $parts = @(
        @{ which = 'user'; loaded = "HKU\$sid"; mount = "HKU\$mountName"; source = $sid; file = 'NTUSER.DAT'; label = 'NTUSER.DAT' }
        @{ which = 'classes'; loaded = "HKU\${sid}_Classes"; mount = "HKU\${mountName}_Classes"; source = "${sid}_Classes"; file = 'AppData\Local\Microsoft\Windows\UsrClass.dat'; label = 'UsrClass.dat' }
    )
    foreach ($p in $parts) {
        $key = ''; $reason = ''; $how = ''
        if ($script:WscSim) {
            $u = Find-WscSimUser $sid
            if ($u -and [bool] $u['hiveLoaded']) { $key = $p.loaded; $how = 'loaded by Windows' }
            elseif (-not $u -or [bool] $u[$(if ($p.which -eq 'user') { 'loadFails' } else { 'classesLoadFails' })] -or -not $script:WscSim['offlineHives'].Contains($p.source)) {
                $reason = "The user's $($p.label) could not be loaded (reg load failed)."
            } else {
                Move-WscSimHive $p.source $p.mount $true
                Add-WscSimLog 'loadHive' $p.mount $p.source
                $Ctx.mounted.Add(@{ key = $p.mount; source = $p.source })
                $key = $p.mount; $how = 'loaded by the cleanup'
            }
        } else {
            if (Test-WscRegKey $p.loaded) { $key = $p.loaded; $how = 'loaded by Windows' }
            elseif (-not $Ctx.targetUser.profile) { $reason = "No profile folder for $sid." }
            else {
                $file = Join-Path $Ctx.targetUser.profile $p.file
                Assert-WscRealSystem "hive $file"
                if (-not [IO.File]::Exists($file)) { $reason = "$file does not exist." }
                else {
                    $r = Invoke-WscRegExe @('load', $p.mount, $file)
                    if ($r.exitCode -eq 0) { $Ctx.mounted.Add(@{ key = $p.mount; source = $p.source }); $key = $p.mount; $how = 'loaded by the cleanup' }
                    else { $reason = "reg load $file failed ($($r.exitCode)): $($r.output)" }
                }
            }
        }
        if ($p.which -eq 'user') { $Ctx.userKey = $key; $Ctx.userReason = $reason; $Ctx.userHive = $how }
        else { $Ctx.classesKey = $key; $Ctx.classesReason = $reason; $Ctx.classesHive = $how }
    }
}

<# Unloads every hive this run loaded (newest first). A failure is a warning, never silent. #>
function Dismount-WscUserHive {
    param($Ctx)
    for ($i = $Ctx.mounted.Count - 1; $i -ge 0; $i--) {
        $m = $Ctx.mounted[$i]
        if ($script:WscSim) {
            Move-WscSimHive $m.source $m.key $false
            Add-WscSimLog 'unloadHive' $m.key $m.source
        } else {
            $ok = $false; $last = ''
            for ($try = 0; $try -lt 5 -and -not $ok; $try++) {
                [GC]::Collect(); [GC]::WaitForPendingFinalizers()
                $r = Invoke-WscRegExe @('unload', $m.key)
                if ($r.exitCode -eq 0) { $ok = $true } else { $last = $r.output; Start-Sleep -Milliseconds 200 }
            }
            if (-not $ok) { $Ctx.warnings.Add("The user's registry hive $($m.key) could not be unloaded: $last") }
        }
        $Ctx.mounted.RemoveAt($i)
    }
}

function Get-WscCommonStartupPath {
    if ($script:WscSim) { return (Get-WscText $script:WscSim['paths'] 'commonStartup' 'C:\ProgramData\Microsoft\Windows\Start Menu\Programs\StartUp') }
    Assert-WscRealSystem 'Startup folder'
    return [Environment]::GetFolderPath('CommonStartup')
}

<# Files of a Startup folder (desktop.ini excluded): @( @{ name; path } ). #>
function Get-WscFolderFiles {
    param([string] $Folder)
    $list = New-Object Collections.Generic.List[object]
    $f = $Folder.TrimEnd('\')
    if ($script:WscSim) {
        foreach ($p in @($script:WscSim['files'].Keys)) {
            $i = $p.LastIndexOf('\')
            if ($i -lt 0 -or -not $p.Substring(0, $i).Equals($f, [StringComparison]::OrdinalIgnoreCase)) { continue }
            $n = $p.Substring($i + 1)
            if ($n -ine 'desktop.ini') { $list.Add(@{ name = $n; path = $p }) }
        }
    } else {
        Assert-WscRealSystem "folder $Folder"
        if ([IO.Directory]::Exists($f)) {
            foreach ($p in [IO.Directory]::GetFiles($f)) { $n = [IO.Path]::GetFileName($p); if ($n -ine 'desktop.ini') { $list.Add(@{ name = $n; path = $p }) } }
        }
    }
    return , @($list | Sort-Object { $_.name })
}

<# @{ target; arguments } of a Startup folder file. CreateShortcut on an existing .lnk parses it; nothing is saved or started. #>
function Read-WscShortcut {
    param([string] $Path)
    if ($script:WscSim) {
        $f = $script:WscSim['files'][$Path]
        return @{ target = (Get-WscText $f 'target' $Path); arguments = (Get-WscText $f 'arguments') }
    }
    Assert-WscRealSystem "shortcut $Path"
    if ($Path -notmatch '(?i)\.lnk$') { return @{ target = $Path; arguments = '' } }
    if (-not $script:WscShell) { $script:WscShell = New-Object -ComObject WScript.Shell }
    $s = $script:WscShell.CreateShortcut($Path)
    return @{ target = [string] $s.TargetPath; arguments = [string] $s.Arguments }
}

function Test-WscFile {
    param([string] $Path)
    if ($script:WscSim) { return $script:WscSim['files'].Contains($Path) }
    Assert-WscRealSystem "file $Path"
    return [IO.File]::Exists($Path)
}

function Read-WscFileBytes {
    param([string] $Path)
    if ($script:WscSim) {
        $f = $script:WscSim['files'][$Path]
        $b64 = Get-WscText $f 'bytes'
        if ($b64) { return , [Convert]::FromBase64String($b64) }
        return , [Text.Encoding]::UTF8.GetBytes("simulated shortcut $Path")
    }
    Assert-WscRealSystem "file $Path"
    return , [IO.File]::ReadAllBytes($Path)
}

<# Company name of an executable's version resource; '' when unknown. #>
function Get-WscPublisher {
    param($Ctx, [string] $Path, [string] $Scope)
    if (-not $Path) { return '' }
    if ($script:WscSim) { $p = $script:WscSim['publishers']; if ($p.Contains($Path)) { return [string] $p[$Path] }; return '' }
    Assert-WscRealSystem "file $Path"
    $full = $Path
    $prof = [string] $Ctx.targetUser.profile
    if ($Scope -eq 'user' -and $prof) {
        foreach ($pair in @(@('%USERPROFILE%', $prof), @('%LOCALAPPDATA%', "$prof\AppData\Local"), @('%APPDATA%', "$prof\AppData\Roaming"))) {
            $full = [regex]::Replace($full, [regex]::Escape($pair[0]), $pair[1].Replace('$', '$$'), 'IgnoreCase')
        }
    }
    try {
        $full = [Environment]::ExpandEnvironmentVariables($full)
        if ([IO.File]::Exists($full)) { return [string] [Diagnostics.FileVersionInfo]::GetVersionInfo($full).CompanyName }
    } catch { }
    return ''
}

<# Antivirus products registered with Windows Security Center: @( @{ name; path } ) (path = the signed product executable, may be ''). #>
function Get-WscSecurityCenterProducts {
    $list = New-Object Collections.Generic.List[object]
    if ($script:WscSim) {
        foreach ($p in @($script:WscSim['securityCenter'])) {
            if ($null -eq $p) { continue }
            if ($p -is [hashtable]) { $list.Add(@{ name = (Get-WscText $p 'displayName'); path = (Get-WscText $p 'path') }) } else { $list.Add(@{ name = [string] $p; path = '' }) }
        }
        return , $list.ToArray()
    }
    Assert-WscRealSystem 'Security Center'
    foreach ($p in @(Get-CimInstance -Namespace 'root/SecurityCenter2' -ClassName 'AntiVirusProduct' -ErrorAction Stop)) {
        $path = ''
        foreach ($n in 'pathToSignedProductExe', 'pathToSignedReportingExe') { if (-not $path -and $p.PSObject.Properties[$n] -and [string] $p.$n) { $path = [Environment]::ExpandEnvironmentVariables([string] $p.$n) } }
        $list.Add(@{ name = [string] $p.displayName; path = $path })
    }
    return , $list.ToArray()
}

<# Backup-folder trust: '' when trusted, else the problem. Simulation: paths listed in untrustedPaths are untrusted. #>
function Get-WscPathTrust {
    param($Ctx, [string] $Path)
    if ($script:WscSim) {
        if (@($script:WscSim['untrustedPaths']) -contains $Path) { return 'writable by S-1-5-32-545 (simulated)' }
        return ''
    }
    if (-not $Ctx.elevated) { return '' }
    return Test-WscTrustedAcl $Path
}

<# SYSTEM + Administrators only (see Set-WscProtectedAcl). Simulation: logged, the path becomes trusted. #>
function Protect-WscPath {
    param($Ctx, [string] $Path)
    if ($script:WscSim) {
        $script:WscSim['untrustedPaths'] = @(@($script:WscSim['untrustedPaths']) | Where-Object { $_ -and $_ -ne $Path })
        Add-WscSimLog 'protectAcl' $Path $null
        return
    }
    if ($Ctx.elevated) { Set-WscProtectedAcl $Path }
}

<# Test hook (-Simulation only): throws when the simulated computer asks for a fault at this point. #>
function Assert-WscSimFault {
    param([string] $Point)
    if ($script:WscSim -and @($script:WscSim['faults']) -contains $Point) { throw "Simulated failure: $Point" }
}

<# Scheduled tasks with a logon trigger outside \Microsoft\: @( @{ path; name; author; action; enabled } ). #>
function Get-WscLogonTasks {
    $list = New-Object Collections.Generic.List[object]
    if ($script:WscSim) {
        foreach ($t in @($script:WscSim['tasks'])) {
            if (-not $t -or (Get-WscText $t 'path') -like '\Microsoft\*' -or -not [bool] $t['logon']) { continue }
            $list.Add(@{ path = (Get-WscText $t 'path' '\'); name = (Get-WscText $t 'name'); author = (Get-WscText $t 'author'); action = (Get-WscText $t 'action'); enabled = [bool] $t['enabled'] })
        }
        return , $list.ToArray()
    }
    Assert-WscRealSystem 'scheduled tasks'
    foreach ($t in @(Get-ScheduledTask -ErrorAction Stop)) {
        if ([string] $t.TaskPath -like '\Microsoft\*') { continue }
        $logon = @($t.Triggers | Where-Object { $_ -and $_.CimClass.CimClassName -eq 'MSFT_TaskLogonTrigger' })
        if (-not $logon.Count) { continue }
        $a = @($t.Actions | Select-Object -First 1)
        $action = $(if ($a.Count -and $a[0].PSObject.Properties['Execute']) { (('"' + ([string] $a[0].Execute).Trim().Trim('"') + '" ') + [string] $a[0].Arguments).Trim() } else { '' })
        $list.Add(@{ path = [string] $t.TaskPath; name = [string] $t.TaskName; author = [string] $t.Author; action = $action; enabled = ([string] $t.State -ne 'Disabled') })
    }
    return , $list.ToArray()
}

<# $true / $false, or $null when the task does not exist. #>
function Get-WscTaskEnabled {
    param([string] $TaskPath, [string] $TaskName)
    if ($script:WscSim) {
        foreach ($t in @($script:WscSim['tasks'])) { if ($t -and (Get-WscText $t 'path' '\') -ieq $TaskPath -and (Get-WscText $t 'name') -ieq $TaskName) { return [bool] $t['enabled'] } }
        return $null
    }
    Assert-WscRealSystem 'scheduled tasks'
    $t = Get-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -ErrorAction SilentlyContinue
    if (-not $t) { return $null }
    return ([string] $t.State -ne 'Disabled')
}

<# Enables or disables ONE third-party logon task named by a rule (never \Microsoft\, never an updater). #>
function Set-WscTaskEnabled {
    param($Ctx, [string] $TaskPath, [string] $TaskName, [bool] $Enabled)
    if ($TaskPath -like '\Microsoft\*') { throw "Write refused: \Microsoft\ tasks are never changed ($TaskPath$TaskName)." }
    if ($Ctx.rules.taskUpdaterRx -and $Ctx.rules.taskUpdaterRx.IsMatch("$TaskPath$TaskName")) { throw "Write refused: updater tasks are never changed ($TaskPath$TaskName)." }
    if ($script:WscSim) {
        foreach ($t in @($script:WscSim['tasks'])) {
            if ($t -and (Get-WscText $t 'path' '\') -ieq $TaskPath -and (Get-WscText $t 'name') -ieq $TaskName) {
                $t['enabled'] = $Enabled
                Add-WscSimLog $(if ($Enabled) { 'enableTask' } else { 'disableTask' }) "$TaskPath$TaskName" $null
                return
            }
        }
        throw "Task not found: $TaskPath$TaskName"
    }
    Assert-WscRealSystem 'scheduled tasks'
    if ($Enabled) { [void] (Enable-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -ErrorAction Stop) }
    else { [void] (Disable-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -ErrorAction Stop) }
}

<# SYSTEM and Administrators only, inheritance off, owner Administrators (the backup root the cleanup creates). #>
function Set-WscProtectedAcl {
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
function Test-WscTrustedAcl {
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

# ------------------------------------------------------------------------------------------------
# Rules and configuration
# ------------------------------------------------------------------------------------------------

function Import-WscRules {
    param([string] $Path)
    $raw = Read-WscJsonFile $Path
    $R = @{ version = (Get-WscText $raw 'version'); path = $Path; rules = (New-Object Collections.Generic.List[object]); taskDisable = (New-Object Collections.Generic.List[object]) }
    $R.wdbRx = New-WscRegex (Get-WscText $raw 'wdbPattern' 'WindowsDeploymentBuilder|Windows Deployment Builder')
    $ids = New-WscSet @()
    foreach ($rd in @(Get-WscList $raw 'rules')) {
        $id = Get-WscText $rd 'id'
        if (-not $id -or -not $ids.Add($id)) { throw "Rule without an id or with a duplicate id: '$id'." }
        $cls = Get-WscText $rd 'classification'
        if ($cls -notin 'essential', 'ordinary') { throw "Rule '$id': classification must be essential or ordinary." }
        $c = @{
            id = $id; app = (Get-WscText $rd 'app' $id); catalogId = (Get-WscText $rd 'catalogId'); classification = $cls; group = (Get-WscText $rd 'group'); reason = (Get-WscText $rd 'reason'); note = (Get-WscText $rd 'note')
            exe = (New-WscSet (Get-WscList $rd 'exe')); commandRx = (New-WscRegex (Get-WscText $rd 'commandPattern')); packageRx = (New-WscRegex (Get-WscText $rd 'packageFamilyPattern'))
            pathRx = (New-WscRegex (Get-WscText $rd 'pathPattern')); argumentsRx = (New-WscRegex (Get-WscText $rd 'argumentsPattern')); publisherRx = (New-WscRegex (Get-WscText $rd 'publisherPattern'))
            installedRx = (New-WscRegex (Get-WscText $rd 'requiresInstalled')); sources = (New-WscSet (Get-WscList $rd 'sources'))
        }
        if (-not $c.exe.Count -and -not $c.commandRx -and -not $c.packageRx) { throw "Rule '$id' has no identity (exe, commandPattern or packageFamilyPattern): keyword rules are not allowed." }
        if (-not $c.reason) { throw "Rule '$id' has no reason." }
        $R.rules.Add($c)
    }
    $lt = $raw['logonTasks']
    $R.taskUpdaterRx = New-WscRegex (Get-WscText $lt 'updaterPattern' '(?i)update|upgrade|maintenance')
    $R.taskUpdaterReason = Get-WscText $lt 'updaterReason' 'Update mechanism: never touched.'
    foreach ($t in @(Get-WscList $lt 'disable')) {
        $id = Get-WscText $t 'id'
        $nameRx = New-WscRegex (Get-WscText $t 'taskNamePattern')
        if (-not $id -or -not $nameRx -or -not (Get-WscText $t 'reason')) { throw "Logon task rule '$id' needs id, taskNamePattern and reason." }
        $R.taskDisable.Add(@{ id = $id; app = (Get-WscText $t 'app' $id); nameRx = $nameRx; pathRx = (New-WscRegex (Get-WscText $t 'taskPathPattern')); actionExe = (New-WscSet (Get-WscList $t 'actionExe')); reason = (Get-WscText $t 'reason') })
    }
    return $R
}

function Import-WscConfig {
    param([string] $Path, [Collections.Generic.List[string]] $Warnings)
    $C = @{ present = $false; enabled = $true; disableOrdinary = $true; exceptions = (New-WscSet @()); exceptionList = @(); catalog = (New-Object Collections.Generic.List[object]) }
    if (-not $Path) { return $C }
    $raw = Read-WscJsonFile $Path
    if ($raw -isnot [hashtable]) { throw 'The configuration is not a JSON object.' }
    $C.present = $true
    $sv = Get-WscText $raw 'schemaVersion' '1'
    if ($sv -ne '1') { $Warnings.Add("Configuration schemaVersion ${sv}: read as version 1.") }
    if ($raw.Contains('enabled') -and $null -ne $raw['enabled']) { $C.enabled = [bool] $raw['enabled'] }
    if ($raw.Contains('disableOrdinary') -and $null -ne $raw['disableOrdinary']) { $C.disableOrdinary = [bool] $raw['disableOrdinary'] }
    $C.exceptionList = @(@(Get-WscList $raw 'exceptions') | Where-Object { $_ } | ForEach-Object { [string] $_ })
    $C.exceptions = New-WscSet @($C.exceptionList | ForEach-Object { Get-WscNorm $_ })
    foreach ($ce in @(Get-WscList $raw 'catalog')) {
        if (-not $ce) { continue }
        $names = New-WscSet @()
        foreach ($n in @(@(Get-WscList $ce 'detectNames') + @(Get-WscText $ce 'displayName') + @(Get-WscText $ce 'id'))) { $x = Get-WscNorm ([string] $n); if ($x) { [void] $names.Add($x) } }
        $pkgId = Get-WscText $ce 'packageIdentifier'
        if ($pkgId -match '\.([^.]+)$') { $x = Get-WscNorm $Matches[1]; if ($x.Length -ge 4) { [void] $names.Add($x) } }
        $C.catalog.Add(@{ id = (Get-WscText $ce 'id'); displayName = (Get-WscText $ce 'displayName'); publisher = (Get-WscText $ce 'publisher'); packageIdentifier = $pkgId; conflictGroup = (Get-WscText $ce 'conflictGroup'); names = $names })
    }
    return $C
}

# ------------------------------------------------------------------------------------------------
# Inventory
# ------------------------------------------------------------------------------------------------

function New-WscEntry {
    param([hashtable] $P)
    $e = [ordered]@{
        id = ''; source = ''; scope = ''; name = ''; displayName = ''; command = ''; exePath = ''; exe = ''; arguments = ''; publisher = ''; location = ''
        approvedKey = ''; approvedName = ''; packageFamily = ''; taskId = ''; taskPath = ''; taskName = ''; state = 'enabled'; stateDetail = ''
        app = ''; catalogId = ''; classification = ''; group = ''; rule = ''; reason = ''; note = ''; action = 'none'; result = ''; error = ''; skipReason = ''; filePath = ''
    }
    foreach ($k in $P.Keys) { $e[$k] = $P[$k] }
    if ($e.command -and -not $e.exePath) { $s = Split-WscCommand $e.command; $e.exePath = $s.exePath; $e.exe = $s.exe; $e.arguments = $s.arguments }
    if (-not $e.displayName) { $e.displayName = $e.name }
    $e.id = "$($e.source)|$($e.scope)|$($e.location)|$($e.name)"
    return $e
}

<# Task Manager's StartupApproved state: absent or bytes[0] even = enabled, odd = disabled; anything else = unknown. #>
function Get-WscApprovedState {
    param([string] $Key, [string] $Name)
    $v = Get-WscRegValue $Key $Name
    if ($null -eq $v) { return @{ state = 'enabled'; present = $false; kind = ''; hex = '' } }
    if ($v.kind -ne 'Binary' -or $null -eq $v.data -or ([byte[]] $v.data).Length -lt 1) { return @{ state = 'unknown'; present = $true; kind = [string] $v.kind; hex = '' } }
    $b = [byte[]] $v.data
    return @{ state = $(if (($b[0] % 2) -eq 0) { 'enabled' } else { 'disabled' }); present = $true; kind = 'Binary'; hex = (ConvertTo-WscHex $b) }
}

<#
    Packaged startup task State (DWORD). 2 = enabled -> the only state the cleanup changes (to 1).
    0 (disabled) and 1 (disabled by the user) = already disabled. Any other value is set by policy
    (owner's table: 4 disabled by policy, 5 enabled by policy; the WinRT StartupTaskState enum uses
    3 / 4): reported only, never changed.
#>
function Get-WscPackagedState {
    param([int] $State)
    switch ($State) {
        2 { return @{ state = 'enabled'; policy = $false; label = 'enabled' } }
        1 { return @{ state = 'disabled'; policy = $false; label = 'disabledByUser' } }
        0 { return @{ state = 'disabled'; policy = $false; label = 'disabled' } }
        5 { return @{ state = 'enabled'; policy = $true; label = 'enabledByPolicy' } }
        4 { return @{ state = 'disabled'; policy = $true; label = 'disabledByPolicy' } }
        default { return @{ state = 'disabled'; policy = $true; label = "otherPolicy($State)" } }
    }
}

function Get-WscUserStartupPath {
    param($Ctx)
    $prof = [string] $Ctx.targetUser.profile
    if (-not $prof) { return '' }
    $default = $prof.TrimEnd([char] 92) + '\AppData\Roaming\Microsoft\Windows\Start Menu\Programs\Startup'
    if (-not $Ctx.userKey) { return $default }
    try {
        $usf = "$($Ctx.userKey)\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders"
        $v = Get-WscRegValue $usf 'Startup'
        if ($null -eq $v -or -not $v.data) { return $default }
        $p = [string] $v.data
        $ad = Get-WscRegValue $usf 'AppData'
        $appData = $(if ($ad -and $ad.data) { [string] $ad.data } else { '%USERPROFILE%\AppData\Roaming' })
        if ($appData -like '%USERPROFILE%*') { $appData = $prof + $appData.Substring(13) }
        if ($p -like '%USERPROFILE%*') { $p = $prof + $p.Substring(13) }
        if ($p -like '%APPDATA%*' -and $appData -notmatch '%') { $p = $appData + $p.Substring(9) }
        if ($p -match '%') { return $default }
        return $p
    } catch { return $default }
}

function Get-WscInventory {
    param($Ctx)
    $list = New-Object Collections.Generic.List[object]
    $warn = New-Object Collections.Generic.List[string]
    $hklmApproved = "HKLM\$script:WscApprovedSub"
    $userApproved = $(if ($Ctx.userKey) { "$($Ctx.userKey)\$script:WscApprovedSub" } else { '' })
    $u = $Ctx.userKey
    $runKeys = New-Object Collections.Generic.List[object]
    $runKeys.Add(@{ source = 'Run'; scope = 'machine'; key = 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Run'; approved = "$hklmApproved\Run" })
    $runKeys.Add(@{ source = 'Run32'; scope = 'machine'; key = 'HKLM\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'; approved = "$hklmApproved\Run32" })
    $runKeys.Add(@{ source = 'RunOnce'; scope = 'machine'; key = 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce'; approved = '' })
    $runKeys.Add(@{ source = 'RunOnce'; scope = 'machine'; key = 'HKLM\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\RunOnce'; approved = '' })
    $runKeys.Add(@{ source = 'PolicyRun'; scope = 'machine'; key = 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\Explorer\Run'; approved = '' })
    if ($u) {
        $runKeys.Add(@{ source = 'Run'; scope = 'user'; key = "$u\Software\Microsoft\Windows\CurrentVersion\Run"; approved = "$userApproved\Run" })
        $runKeys.Add(@{ source = 'RunOnce'; scope = 'user'; key = "$u\Software\Microsoft\Windows\CurrentVersion\RunOnce"; approved = '' })
        $runKeys.Add(@{ source = 'PolicyRun'; scope = 'user'; key = "$u\Software\Microsoft\Windows\CurrentVersion\Policies\Explorer\Run"; approved = '' })
    } else {
        $list.Add((New-WscEntry @{ source = 'Run'; scope = 'user'; name = '(user Run key not read)'; location = 'HKCU\Software\Microsoft\Windows\CurrentVersion\Run'; skipReason = "User registry not available: $($Ctx.userReason)" }))
    }
    foreach ($r in $runKeys) {
        try {
            foreach ($n in (Get-WscRegValueNames $r.key)) {
                $v = Get-WscRegValue $r.key $n
                $cmd = $(if ($null -ne $v -and $v.data -isnot [byte[]]) { [string] $v.data } else { '' })
                $p = @{ source = $r.source; scope = $r.scope; name = $n; command = $cmd; location = $r.key }
                if ($r.approved) {
                    $st = Get-WscApprovedState $r.approved $n
                    $p.approvedKey = $r.approved; $p.approvedName = $n; $p.state = $st.state; $p.stateDetail = $st.hex
                }
                $list.Add((New-WscEntry $p))
            }
        } catch { $warn.Add("Not read: $($r.key): $($_.Exception.Message)") }
    }
    # Startup folders: the .lnk stays; the StartupApproved\StartupFolder value disables it.
    $folders = @(@{ scope = 'machine'; path = (Get-WscCommonStartupPath); approved = "$hklmApproved\StartupFolder" })
    $up = Get-WscUserStartupPath $Ctx
    if ($up) { $folders += @{ scope = 'user'; path = $up; approved = $(if ($userApproved) { "$userApproved\StartupFolder" } else { '' }) } }
    else { $list.Add((New-WscEntry @{ source = 'StartupFolder'; scope = 'user'; name = '(user Startup folder not read)'; location = ''; skipReason = "No profile folder for $($Ctx.targetUser.sid)." })) }
    foreach ($f in $folders) {
        try {
            foreach ($x in (Get-WscFolderFiles $f.path)) {
                $cmd = $x.path
                $readErr = ''
                try { $s = Read-WscShortcut $x.path; if ($s.target) { $cmd = ("`"$($s.target)`" $($s.arguments)").Trim() } } catch { $readErr = $_.Exception.Message }
                $p = @{ source = 'StartupFolder'; scope = $f.scope; name = $x.name; displayName = [IO.Path]::GetFileNameWithoutExtension($x.name); command = $cmd; location = $f.path; filePath = $x.path; error = $readErr }
                if ($f.approved) { $st = Get-WscApprovedState $f.approved $x.name; $p.approvedKey = $f.approved; $p.approvedName = $x.name; $p.state = $st.state; $p.stateDetail = $st.hex }
                else { $p.skipReason = "User registry not available: $($Ctx.userReason)" }
                $list.Add((New-WscEntry $p))
            }
        } catch { $warn.Add("Not read: $($f.path): $($_.Exception.Message)") }
    }
    # Packaged (MSIX/Store) startup tasks: per user, in the user's classes hive.
    if ($Ctx.classesKey) {
        $root = "$($Ctx.classesKey)\$script:WscSystemAppDataSub"
        try {
            foreach ($fam in (Get-WscRegSubKeyNames $root)) {
                foreach ($task in (Get-WscRegSubKeyNames "$root\$fam")) {
                    $k = "$root\$fam\$task"
                    $v = Get-WscRegValue $k 'State'
                    if ($null -eq $v -or $v.kind -ne 'DWord') { continue }
                    $ps = Get-WscPackagedState ([int] $v.data)
                    $i = $fam.LastIndexOf('_')
                    $dn = $(if ($i -gt 0) { $fam.Substring(0, $i) } else { $fam })
                    $list.Add((New-WscEntry @{ source = 'PackagedTask'; scope = 'user'; name = "$fam\$task"; displayName = $dn; location = $k; packageFamily = $fam; taskId = $task; state = $ps.state; stateDetail = "State=$([int] $v.data) ($($ps.label))" }))
                }
            }
        } catch { $warn.Add("Not read: packaged startup tasks: $($_.Exception.Message)") }
    } else {
        $list.Add((New-WscEntry @{ source = 'PackagedTask'; scope = 'user'; name = '(packaged startup tasks not read)'; location = "HKCU\Software\Classes\$script:WscSystemAppDataSub"; skipReason = "User classes registry not available: $($Ctx.classesReason)" }))
    }
    try {
        foreach ($t in (Get-WscLogonTasks)) {
            $list.Add((New-WscEntry @{ source = 'ScheduledTask'; scope = 'machine'; name = "$($t.path)$($t.name)"; command = $t.action; location = $t.path; taskPath = $t.path; taskName = $t.name; state = $(if ($t.enabled) { 'enabled' } else { 'disabled' }) }))
        }
    } catch { $warn.Add("Not read: scheduled tasks: $($_.Exception.Message)") }
    foreach ($e in $list) { if ($e.exePath -and -not $e.skipReason) { $e.publisher = Get-WscPublisher $Ctx $e.exePath $e.scope } }
    return @{ entries = $list; warnings = $warn }
}

# ------------------------------------------------------------------------------------------------
# Classification
# ------------------------------------------------------------------------------------------------

function Test-WscRuleMatch {
    param($Rule, $Entry)
    if ($Rule.sources.Count -and -not $Rule.sources.Contains($Entry.source)) { return $false }
    $id = $false
    if ($Rule.exe.Count -and $Entry.exe -and $Rule.exe.Contains($Entry.exe)) { $id = $true }
    if (-not $id -and $Rule.commandRx -and $Entry.command -and $Rule.commandRx.IsMatch($Entry.command)) { $id = $true }
    if (-not $id -and $Rule.packageRx -and $Entry.packageFamily -and $Rule.packageRx.IsMatch($Entry.packageFamily)) { $id = $true }
    if (-not $id) { return $false }
    if ($Rule.pathRx -and -not $Rule.pathRx.IsMatch([string] $Entry.exePath)) { return $false }
    if ($Rule.argumentsRx -and -not $Rule.argumentsRx.IsMatch([string] $Entry.arguments)) { return $false }
    if ($Rule.publisherRx -and $Entry.publisher -and -not $Rule.publisherRx.IsMatch($Entry.publisher)) { return $false }
    return $true
}

<# The installed product a rule requires ('' = not installed). Uninstall entries and Windows Security Center. #>
function Get-WscInstalledMatch {
    param($Ctx, $Rule)
    if (-not $Rule.installedRx) { return 'n/a' }
    if ($null -eq $Ctx.installed) { $Ctx.installed = Get-WscInstalledProducts $Ctx }
    foreach ($n in $Ctx.installed) { if ($Rule.installedRx.IsMatch($n)) { return $n } }
    return ''
}

function Get-WscInstalledProducts {
    param($Ctx)
    $names = New-Object Collections.Generic.List[string]
    $roots = @('HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall', 'HKLM\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall')
    if ($Ctx.userKey) { $roots += "$($Ctx.userKey)\Software\Microsoft\Windows\CurrentVersion\Uninstall" }
    foreach ($root in $roots) {
        try {
            foreach ($sk in (Get-WscRegSubKeyNames $root)) {
                $v = Get-WscRegValue "$root\$sk" 'DisplayName'
                if ($v -and $v.data -isnot [byte[]] -and [string] $v.data) { $names.Add([string] $v.data) }
            }
        } catch { $Ctx.warnings.Add("Installed programs not read from $root : $($_.Exception.Message)") }
    }
    $sc = New-Object Collections.Generic.List[object]
    try { foreach ($p in (Get-WscSecurityCenterProducts)) { if ($p -and $p.name) { $names.Add("$($p.name) (Windows Security Center)"); $sc.Add($p) } } }
    catch { $Ctx.warnings.Add("Windows Security Center not read: $($_.Exception.Message)") }
    $Ctx.securityProducts = $sc
    return , $names.ToArray()
}

<# 'Gen Digital Inc.' -> 'gendigital': a company name without its legal suffixes. #>
function Get-WscCompanyNorm {
    param([string] $Name)
    $n = ([string] $Name) -replace '(?i)\b(inc|incorporated|ltd|limited|llc|corp|corporation|co|gmbh|ag|sa|srl|s\.r\.o|oy|oyj|bv|plc|software|technologies|technology|group|holdings)\b\.?', ' '
    return Get-WscNorm $n
}

<#
    The Windows Security Center antivirus product (other than Microsoft Defender) that an entry belongs to:
    its executable is in the product's vendor folder (Program Files / Program Files (x86) / ProgramData),
    or its file publisher is the product's company. '' when none.
#>
function Find-WscSecurityProduct {
    param($Ctx, $Entry)
    if ($null -eq $Ctx.installed) { $Ctx.installed = Get-WscInstalledProducts $Ctx }
    $prodRx = '(?i)(\\Program Files(?: \(x86\))?|%ProgramFiles(?:\(x86\))?%|%ProgramW6432%|\\ProgramData|%ProgramData%)\\'
    if ($null -eq $Ctx.securityProducts) { return '' }
    # (no @() around the list: PowerShell 5.1 fails on @() of a List of hashtables)
    foreach ($p in $Ctx.securityProducts) {
        if (-not $p -or $p.name -match '(?i)\b(Windows|Microsoft) Defender\b') { continue }
        if ($p.path -and $Entry.exePath -and $p.path -match ($prodRx + '([^\\]+)\\')) {
            $vendor = $Matches[2]
            if ($vendor -notmatch '(?i)^(Common Files|Microsoft|Windows Defender|WindowsApps|Microsoft\.NET)$' -and $Entry.exePath -match ($prodRx + [regex]::Escape($vendor) + '\\')) { return "$($p.name) (folder $vendor)" }
        }
        $pub = Get-WscCompanyNorm $Entry.publisher
        $prod = Get-WscNorm $p.name
        if ($pub.Length -ge 4 -and $prod.StartsWith($pub)) { return "$($p.name) (publisher $($Entry.publisher))" }
    }
    return ''
}

function Find-WscCatalog {
    param($Ctx, $Entry)
    if (-not $Ctx.config.catalog.Count) { return $null }
    $nName = Get-WscNorm ([string] $Entry.displayName)
    if ($Entry.source -eq 'PackagedTask') { $nName = Get-WscNorm (($Entry.displayName -split '\.')[-1]) }
    $nExe = Get-WscNorm (([string] $Entry.exe) -replace '\.[^.]*$', '')
    foreach ($c in $Ctx.config.catalog) {
        if (($nName -and $c.names.Contains($nName)) -or ($nExe -and $c.names.Contains($nExe))) { return $c }
    }
    if ($nExe.Length -ge 5) {
        foreach ($c in $Ctx.config.catalog) { foreach ($n in $c.names) { if ($n.Length -ge 5 -and $nExe.StartsWith($n)) { return $c } } }
    }
    return $null
}

<# Sets app, catalogId, classification, group, rule, reason and note of one entry (first match wins, see rules.md). #>
function Set-WscClassification {
    param($Ctx, $Entry)
    $e = $Entry
    $rules = $Ctx.rules
    $cat = Find-WscCatalog $Ctx $e
    if ($cat) { $e.catalogId = $cat.id; $e.app = $cat.displayName }
    # The first rule whose identity matches; a rule that needs an installed product that is absent is passed over.
    $rule = $null; $passed = ''
    foreach ($r in $rules.rules) {
        if (-not (Test-WscRuleMatch $r $e)) { continue }
        $inst = Get-WscInstalledMatch $Ctx $r
        if (-not $inst) { if (-not $passed) { $passed = "Rule '$($r.id)' ($($r.app)) matches, but $($r.app) is not installed." }; continue }
        $rule = $r
        if ($inst -ne 'n/a') { $e.reason = "installed: $inst" }
        break
    }
    if ($rule) { $e.app = $rule.app; if ($rule.catalogId) { $e.catalogId = $rule.catalogId } elseif (-not $e.catalogId) { $e.catalogId = $(if (@($Ctx.config.catalog | Where-Object { $_.id -eq $rule.id }).Count) { $rule.id } else { '' }) } }
    if (-not $e.app) { $e.app = $e.displayName }
    $text = "$($e.name) $($e.command) $($e.exePath) $($e.taskPath)"
    $ruleTag = $(if ($rule) { "rule:$($rule.id)" } else { '-' })
    $set = { param([string] $Cls, [string] $Group, [string] $RuleId, [string] $Reason) $e.classification = $Cls; $e.group = $Group; $e.rule = $RuleId; $e.reason = $(if ($e.reason -and $RuleId -eq $ruleTag) { "$Reason ($($e.reason))" } else { $Reason }) }
    # 1. Sources that are never changed.
    if ($e.source -eq 'RunOnce') { & $set 'reportOnly' 'source' 'source:RunOnce' 'RunOnce runs once and removes itself: reported only, never changed.'; return }
    if ($e.source -eq 'PolicyRun') { & $set 'reportOnly' 'source' 'source:PolicyRun' 'Configured by policy (Policies\Explorer\Run): reported only, never changed.'; return }
    if ($e.skipReason -and -not $e.command) { & $set 'reportOnly' 'source' 'source:unavailable' $e.skipReason; return }
    if ($e.source -eq 'PackagedTask' -and $e.stateDetail -match 'Policy') { & $set 'reportOnly' 'source' 'source:policy' "Packaged startup task controlled by policy ($($e.stateDetail)): reported only, never changed."; return }
    if ($e.state -eq 'unknown') { & $set 'reportOnly' 'source' 'source:unexpectedValue' 'The StartupApproved value is not the binary value Task Manager writes: reported only, never changed.'; return }
    # 2. WDB components.
    if ($rules.wdbRx -and $rules.wdbRx.IsMatch($text)) { & $set 'essential' 'wdb' 'wdb' 'Windows Deployment Builder component (deployment, recovery or reports): preserved.'; return }
    # 3. The configuration's exceptions (catalog ids or display names).
    $ex = $Ctx.config.exceptions
    if ($ex.Count) {
        $keys = New-Object Collections.Generic.List[string]
        if ($rule) { $keys.Add($rule.id); $keys.Add($rule.catalogId) }
        foreach ($x in @($e.catalogId, $e.app, $e.displayName, $e.name)) { $keys.Add([string] $x) }
        foreach ($k in $keys) {
            $nk = Get-WscNorm ([string] $k)
            if ($nk -and $ex.Contains($nk)) { & $set 'essential' 'exception' "exception:$k" "Explicit exception in the configuration ('$k'): preserved."; return }
        }
    }
    # 4. Logon scheduled tasks: updaters never touched; disabled only by an explicit UI-launcher rule; else reported.
    if ($e.source -eq 'ScheduledTask') {
        if ($rules.taskUpdaterRx -and $rules.taskUpdaterRx.IsMatch("$($e.taskPath)$($e.taskName) $($e.exe)")) { & $set 'essential' 'updates' 'updater-task' $rules.taskUpdaterReason; return }
        foreach ($t in $rules.taskDisable) {
            if (-not $t.nameRx.IsMatch($e.taskName)) { continue }
            if ($t.pathRx -and -not $t.pathRx.IsMatch($e.taskPath)) { continue }
            if ($t.actionExe.Count -and -not $t.actionExe.Contains($e.exe)) { continue }
            $e.app = $t.app
            & $set 'ordinary' 'launcherTask' "task:$($t.id)" $t.reason; return
        }
        if ($rule -and $rule.classification -eq 'essential') { & $set 'essential' $rule.group "rule:$($rule.id)" $rule.reason; return }
        & $set 'reportOnly' 'source' 'source:ScheduledTask' 'Third-party logon task: reported only (only a rule naming a UI launcher task disables one).'; return
    }
    # 5. Application rules.
    if ($rule) {
        & $set $rule.classification $rule.group "rule:$($rule.id)" $rule.reason
        if ($rule.note) { $e.note = $rule.note.Replace('{app}', $e.app) }
        return
    }
    $why = $(if ($passed) { " $passed" } else { '' })
    # 6. No rule: the active antivirus registered with Windows Security Center keeps its own entries.
    $av = Find-WscSecurityProduct $Ctx $e
    if ($av) { & $set 'essential' 'antivirus' 'securityCenter' "Registered antivirus product ($av): its own protection/notification component is preserved."; return }
    # 7. No rule: a helper that runs from a driver package (DriverStore / System32\drivers) belongs to a device driver.
    if ($e.exePath -match '(?i)\\System32\\DriverStore\\|\\System32\\drivers\\') { & $set 'essential' 'hardware' 'driverPackage' 'Driver package helper (runs from the Windows driver store): part of a device driver, preserved.'; return }
    # 8. Catalog applications, then every other entry: ordinary.
    if ($cat) { & $set 'ordinary' 'catalog' "catalog:$($cat.id)" "Catalog application $($cat.displayName): ordinary startup entry; it starts when it is opened.$why"; return }
    & $set 'ordinary' 'default' 'default' "Ordinary application startup entry: no essential rule applies.$why"
}

<# action / result per mode. #>
function Set-WscAction {
    param($Ctx, $Entry, [string] $Mode)
    $e = $Entry
    if ($e.skipReason) { $e.action = 'none'; $e.result = 'skipped'; $e.error = $e.skipReason; return }
    switch ($e.classification) {
        'essential' { $e.action = 'keep'; $e.result = 'preserved' }
        'reportOnly' { $e.action = 'none'; $e.result = 'reportOnly' }
        default {
            if ($e.state -eq 'disabled') { $e.action = 'none'; $e.result = 'alreadyDisabled' }
            elseif (-not $Ctx.config.enabled -or -not $Ctx.config.disableOrdinary) { $e.action = 'none'; $e.result = 'keptByConfiguration' }
            else { $e.action = 'disable'; $e.result = $(if ($Mode -eq 'apply') { 'pending' } else { 'wouldDisable' }) }
        }
    }
}

# ------------------------------------------------------------------------------------------------
# Backup, Apply, Restore
# ------------------------------------------------------------------------------------------------

<# 'USER\...' / 'USERCLASSES\...' / 'HKLM\...': manifests never depend on where the user's hive was mounted. #>
function ConvertTo-WscLogicalKey {
    param($Ctx, [string] $Key)
    if ($Ctx.classesKey -and $Key.StartsWith("$($Ctx.classesKey)\", [StringComparison]::OrdinalIgnoreCase)) { return 'USERCLASSES\' + $Key.Substring($Ctx.classesKey.Length + 1) }
    if ($Ctx.userKey -and $Key.StartsWith("$($Ctx.userKey)\", [StringComparison]::OrdinalIgnoreCase)) { return 'USER\' + $Key.Substring($Ctx.userKey.Length + 1) }
    if ($Key -like 'HKLM\*') { return $Key }
    throw "Unexpected key: $Key"
}

function Resolve-WscLogicalKey {
    param($Ctx, [string] $Key)
    if ($Key -like 'USERCLASSES\*') { if (-not $Ctx.classesKey) { throw "User classes registry not available: $($Ctx.classesReason)" }; return "$($Ctx.classesKey)\$($Key.Substring(12))" }
    if ($Key -like 'USER\*') { if (-not $Ctx.userKey) { throw "User registry not available: $($Ctx.userReason)" }; return "$($Ctx.userKey)\$($Key.Substring(5))" }
    if ($Key -like 'HKLM\*') { return $Key }
    throw "Invalid key in the backup: $Key"
}

function Write-WscManifest {
    param([string] $Dir, $Manifest)
    $p = Join-Path $Dir 'backup.json'
    Write-WscJson $p $Manifest
    [IO.File]::WriteAllText("$p.sha256", (Get-WscSha256 ([IO.File]::ReadAllBytes($p))), (New-Object Text.UTF8Encoding($false)))
}

function Read-WscManifest {
    param([string] $Dir)
    $p = Join-Path $Dir 'backup.json'
    $bytes = [IO.File]::ReadAllBytes($p)
    $h = $(if ([IO.File]::Exists("$p.sha256")) { ([IO.File]::ReadAllText("$p.sha256")).Trim() } else { '' })
    if ($h -ne (Get-WscSha256 $bytes)) { throw "The backup manifest $p does not match its recorded hash: not used." }
    return Read-WscJsonFile $p
}

<#
    Records, before anything is written, every value the run will change: the original StartupApproved
    bytes or 'absent', the packaged State, the task state, the value that will be written, and a copy of
    each affected Startup-folder file (SHA-256). Throws a refusal (exit 20) on any failure.
#>
function New-WscBackup {
    param($Ctx, $Entries, [byte[]] $Disabled)
    $id = (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmssfff') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6)
    $dir = Join-Path $Ctx.backupRoot $id
    $created = $false
    try {
        if ([IO.File]::Exists($Ctx.backupRoot)) { throw "The backup folder is a file: $($Ctx.backupRoot)" }
        if (-not [IO.Directory]::Exists($Ctx.backupRoot)) {
            [void] [IO.Directory]::CreateDirectory($Ctx.backupRoot)
            Protect-WscPath $Ctx $Ctx.backupRoot
        } else {
            # An existing root that others can write: re-protect it when it holds only this engine's backups
            # (or nothing); otherwise refuse before any change (Restore would refuse such a root anyway).
            $why = Get-WscPathTrust $Ctx $Ctx.backupRoot
            if ($why) {
                $foreign = @([IO.Directory]::GetFiles($Ctx.backupRoot)) + @([IO.Directory]::GetDirectories($Ctx.backupRoot) | Where-Object { -not [IO.File]::Exists((Join-Path $_ 'backup.json')) })
                if ($foreign.Count) { throw "The backup folder $($Ctx.backupRoot) is $why and holds files this engine did not write ($([IO.Path]::GetFileName([string] $foreign[0])))." }
                Protect-WscPath $Ctx $Ctx.backupRoot
                $again = Get-WscPathTrust $Ctx $Ctx.backupRoot
                if ($again) { throw "The backup folder $($Ctx.backupRoot) is $again and could not be protected." }
                $Ctx.backupRootProtected = $true
                $Ctx.warnings.Add("The backup folder $($Ctx.backupRoot) was $why; it was re-protected (SYSTEM and Administrators only).")
            }
        }
        [void] [IO.Directory]::CreateDirectory($dir)
        $created = $true
        $items = New-Object Collections.Generic.List[object]
        $n = 0
        foreach ($e in $Entries) {
            $n++
            $item = [ordered]@{ entryId = $e.id; source = $e.source; scope = $e.scope; name = $e.name; app = $e.app; kind = ''; key = ''; valueName = ''; original = $null; written = $null; taskPath = ''; taskName = ''; file = $null; result = 'pending'; error = '' }
            if ($e.source -eq 'PackagedTask') {
                $cur = Get-WscRegValue $e.location 'State'
                if ($null -eq $cur) { throw "The State value of $($e.name) disappeared." }
                $item.kind = 'packagedState'; $item.key = ConvertTo-WscLogicalKey $Ctx $e.location; $item.valueName = 'State'; $item.original = [int] $cur.data; $item.written = 1
            } elseif ($e.source -eq 'ScheduledTask') {
                $item.kind = 'task'; $item.taskPath = $e.taskPath; $item.taskName = $e.taskName; $item.original = $true; $item.written = $false
            } else {
                $cur = Get-WscRegValue $e.approvedKey $e.approvedName
                $orig = [ordered]@{ present = ($null -ne $cur); kind = ''; hex = '' }
                if ($cur) { if ($cur.kind -ne 'Binary') { throw "Unexpected value type for $($e.approvedName)." }; $orig.kind = 'Binary'; $orig.hex = ConvertTo-WscHex ([byte[]] $cur.data) }
                $item.kind = 'approved'; $item.key = ConvertTo-WscLogicalKey $Ctx $e.approvedKey; $item.valueName = $e.approvedName; $item.original = $orig; $item.written = ConvertTo-WscHex $Disabled
                if ($e.source -eq 'StartupFolder' -and $e.filePath -and (Test-WscFile $e.filePath)) {
                    $bytes = Read-WscFileBytes $e.filePath
                    $rel = "files\$('{0:D3}' -f $n)-$($e.scope)-$($e.name)"
                    $dest = Join-Path $dir $rel
                    [void] [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($dest))
                    [IO.File]::WriteAllBytes($dest, $bytes)
                    $h = Get-WscSha256 $bytes
                    if ((Get-WscSha256 ([IO.File]::ReadAllBytes($dest))) -ne $h) { throw "Backup copy differs from the original: $($e.filePath)" }
                    $item.file = [ordered]@{ path = $e.filePath; backupRelativePath = $rel; sha256 = $h; length = $bytes.Length }
                }
            }
            $items.Add($item)
        }
        $manifest = [ordered]@{
            manifestVersion = 1; engineVersion = $script:WscVersion; id = $id; createdUtc = (Get-Date).ToUniversalTime().ToString('o'); status = 'prepared'; simulation = [bool] $Ctx.sim
            targetUser = [ordered]@{ name = $Ctx.targetUser.name; sid = $Ctx.targetUser.sid }; items = $items.ToArray()
        }
        Write-WscManifest $dir $manifest
        $check = Read-WscManifest $dir
        if ((Get-WscText $check 'id') -ne $id -or @(Get-WscList $check 'items').Count -ne $items.Count) { throw 'The backup manifest could not be verified.' }
        return @{ id = $id; path = $dir; manifest = $manifest; items = $items }
    } catch {
        $msg = $_.Exception.Message
        if ($created) { try { [IO.Directory]::Delete($dir, $true) } catch { } }
        throw (New-WscRefusal "Backup failed, nothing was changed: $msg")
    }
}

function Invoke-WscApply {
    param($Ctx, $Entries, $Backup, [byte[]] $Disabled)
    for ($i = 0; $i -lt $Entries.Count; $i++) {
        $e = $Entries[$i]; $item = $Backup.items[$i]
        try {
            if ($item.kind -eq 'approved') {
                $cur = Get-WscApprovedState $e.approvedKey $e.approvedName
                if ($cur.present -ne $item.original.present -or $cur.hex -ne $item.original.hex) { throw 'The entry changed after the backup: left as it is.' }
                Set-WscRegValue $Ctx $e.approvedKey $e.approvedName 'Binary' $Disabled
                if ((Get-WscApprovedState $e.approvedKey $e.approvedName).hex -ne $item.written) { throw 'The value read back differs from the value written.' }
            } elseif ($item.kind -eq 'packagedState') {
                $cur = Get-WscRegValue $e.location 'State'
                if ($null -eq $cur -or [int] $cur.data -ne [int] $item.original) { throw 'The task state changed after the backup: left as it is.' }
                Set-WscRegValue $Ctx $e.location 'State' 'DWord' 1
                if ([int] (Get-WscRegValue $e.location 'State').data -ne 1) { throw 'The value read back differs from the value written.' }
            } else {
                if ((Get-WscTaskEnabled $e.taskPath $e.taskName) -ne $true) { throw 'The task changed after the backup: left as it is.' }
                Set-WscTaskEnabled $Ctx $e.taskPath $e.taskName $false
                if ((Get-WscTaskEnabled $e.taskPath $e.taskName) -ne $false) { throw 'The task is still enabled.' }
            }
            $e.result = 'disabled'; $item.result = 'disabled'
        } catch { $e.result = 'failed'; $e.error = $_.Exception.Message; $item.result = 'failed'; $item.error = $_.Exception.Message }
    }
    $Backup.manifest.status = 'applied'
    $Backup.manifest['appliedUtc'] = (Get-Date).ToUniversalTime().ToString('o')
    try {
        Assert-WscSimFault 'manifestUpdate'
        Write-WscManifest $Backup.path $Backup.manifest
    } catch {
        # The 'prepared' manifest on disk already records every original and written value: Restore still works.
        $Ctx.warnings.Add("The backup manifest could not be marked 'applied' ($($_.Exception.Message)); it stays 'prepared' and Restore still puts every value back.")
    }
}

function Test-WscBackupTrust {
    param($Ctx, [string] $Dir)
    foreach ($p in @($Ctx.backupRoot, $Dir, (Join-Path $Dir 'backup.json'))) {
        $why = Get-WscPathTrust $Ctx $p
        if ($why) { return "Backup not trusted, not restored: $p is $why." }
    }
    return ''
}

<#
    Undo stack: -Restore undoes the newest backup not restored yet, -All every one (newest first),
    -BackupId that backup. Only values still holding what the cleanup wrote are put back; anything
    changed since is a collision and is left as it is.
#>
function Invoke-WscRestore {
    param($Ctx, [string] $Id, [bool] $All)
    $res = @{ restored = 0; alreadyRestored = 0; collisions = (New-Object Collections.Generic.List[object]); errors = (New-Object Collections.Generic.List[string])
              items = (New-Object Collections.Generic.List[object]); backups = (New-Object Collections.Generic.List[object]); notes = (New-Object Collections.Generic.List[string]); note = ''; skippedOtherUsers = 0 }
    if (-not [IO.Directory]::Exists($Ctx.backupRoot)) { throw (New-WscRefusal "No backups in $($Ctx.backupRoot).") }
    $why = Get-WscPathTrust $Ctx $Ctx.backupRoot
    if ($why) { throw (New-WscRefusal "The backup folder $($Ctx.backupRoot) is ${why}: nothing restored.") }
    if ($Id) {
        if ($Id -notmatch '^[A-Za-z0-9_-]+$') { throw (New-WscRefusal "Invalid backup id '$Id'.") }
        $dirs = @(Join-Path $Ctx.backupRoot $Id)
        if (-not [IO.File]::Exists((Join-Path $dirs[0] 'backup.json'))) { throw (New-WscRefusal "Backup not found: $($dirs[0])") }
        try { $m = Read-WscManifest $dirs[0] } catch { throw (New-WscRefusal $_.Exception.Message) }
        if ((Get-WscText $m['targetUser'] 'sid') -ne $Ctx.targetUser.sid) { throw (New-WscRefusal "Backup $Id belongs to $(Get-WscText $m['targetUser'] 'sid'); use -TargetUser with that SID.") }
    } else {
        $cand = @([IO.Directory]::GetDirectories($Ctx.backupRoot) | Where-Object { [IO.File]::Exists((Join-Path $_ 'backup.json')) } | Sort-Object -Descending)
        if (-not $cand.Count) { throw (New-WscRefusal "No backups in $($Ctx.backupRoot).") }
        $open = New-Object Collections.Generic.List[string]
        foreach ($c in $cand) {
            try { $m = Read-WscManifest $c } catch { $res.errors.Add("$c : $($_.Exception.Message)"); continue }
            if ((Get-WscText $m['targetUser'] 'sid') -ne $Ctx.targetUser.sid) { $res.skippedOtherUsers++; continue }
            if ((Get-WscText $m 'status') -ne 'restored') { $open.Add($c) }
        }
        $dirs = @($open | Select-Object -First $(if ($All) { [Math]::Max(1, $open.Count) } else { 1 }))
        if (-not $dirs.Count) { $res.note = 'Nothing to restore: every backup of this user was already restored.' }
    }
    foreach ($dir in $dirs) {
        $before = $res.errors.Count
        $one = Restore-WscBackup $Ctx $dir $res
        $res.backups.Add([ordered]@{ id = $one.id; path = $dir; errors = $res.errors.Count - $before })
    }
    return $res
}

function Restore-WscBackup {
    param($Ctx, [string] $Dir, $Res)
    $res = $Res
    $errorsBefore = $res.errors.Count
    $trust = Test-WscBackupTrust $Ctx $Dir
    if ($trust) { $res.errors.Add("$Dir : $trust"); return @{ id = (Split-Path -Leaf $Dir) } }
    try { $man = Read-WscManifest $Dir } catch { $res.errors.Add("$Dir : $($_.Exception.Message)"); return @{ id = (Split-Path -Leaf $Dir) } }
    $prepared = ((Get-WscText $man 'status') -eq 'prepared')
    $items = @(Get-WscList $man 'items')
    for ($i = $items.Count - 1; $i -ge 0; $i--) {
        $it = $items[$i]
        if (-not $prepared -and (Get-WscText $it 'result') -ne 'disabled') { continue }
        $kind = Get-WscText $it 'kind'
        $out = [ordered]@{ backupId = (Get-WscText $man 'id'); source = (Get-WscText $it 'source'); scope = (Get-WscText $it 'scope'); name = (Get-WscText $it 'name'); app = (Get-WscText $it 'app'); result = ''; detail = ''; error = '' }
        try {
            if ($kind -eq 'approved') {
                $key = Resolve-WscLogicalKey $Ctx (Get-WscText $it 'key')
                $vn = Get-WscText $it 'valueName'
                $orig = $it['original']
                $cur = Get-WscApprovedState $key $vn
                if ($cur.present -and $cur.hex -eq (Get-WscText $it 'written')) {
                    if ([bool] $orig['present']) { Set-WscRegValue $Ctx $key $vn 'Binary' (ConvertFrom-WscHex (Get-WscText $orig 'hex')) }
                    else { Remove-WscRegValue $Ctx $key $vn }
                    $chk = Get-WscApprovedState $key $vn
                    if ($chk.present -ne [bool] $orig['present'] -or $chk.hex -ne (Get-WscText $orig 'hex')) { throw 'The value read back differs from the original.' }
                    $res.restored++; $out.result = 'restored'; $out.detail = $(if ([bool] $orig['present']) { "original bytes $(Get-WscText $orig 'hex')" } else { 'StartupApproved value deleted (it was absent)' })
                } elseif ((-not $cur.present -and -not [bool] $orig['present']) -or ($cur.present -and [bool] $orig['present'] -and $cur.hex -eq (Get-WscText $orig 'hex'))) {
                    $res.alreadyRestored++; $out.result = 'alreadyRestored'
                } elseif (-not [bool] $orig['present'] -and $cur.present -and $cur.state -eq 'enabled') {
                    # 'absent' and an enabled value (first byte even, e.g. 02 ... after the user re-enabled it, or put
                    # back by undoing a later run) mean the same to Windows: the entry starts. Deleting the value ends
                    # a Restore -All chain exactly at the original 'absent' and cannot disable anything.
                    Remove-WscRegValue $Ctx $key $vn
                    if ((Get-WscApprovedState $key $vn).present) { throw 'The value could not be deleted.' }
                    $res.restored++; $out.result = 'restored'; $out.detail = "enabled value $($cur.hex) deleted: the original was absent (equivalent, enabled)"
                } else {
                    $res.collisions.Add([ordered]@{ name = $out.name; source = $out.source; scope = $out.scope; reason = "Changed since the cleanup (now $(if ($cur.present) { $cur.hex } else { 'absent' })): left as it is." })
                    $out.result = 'collision'
                }
                $f = $it['file']
                if ($f -and -not (Test-WscFile (Get-WscText $f 'path'))) { $res.notes.Add("$(Get-WscText $f 'path') no longer exists; a copy is in $(Join-Path $Dir (Get-WscText $f 'backupRelativePath')) (not put back automatically).") }
            } elseif ($kind -eq 'packagedState') {
                $key = Resolve-WscLogicalKey $Ctx (Get-WscText $it 'key')
                $cur = Get-WscRegValue $key 'State'
                $origState = [int] $it['original']
                if ($cur -and [int] $cur.data -eq [int] $it['written']) {
                    Set-WscRegValue $Ctx $key 'State' 'DWord' $origState
                    $res.restored++; $out.result = 'restored'; $out.detail = "State=$origState"
                } elseif ($cur -and [int] $cur.data -eq $origState) { $res.alreadyRestored++; $out.result = 'alreadyRestored' }
                else {
                    $res.collisions.Add([ordered]@{ name = $out.name; source = $out.source; scope = $out.scope; reason = "Changed since the cleanup (now $(if ($cur) { "State=$($cur.data)" } else { 'absent' })): left as it is." })
                    $out.result = 'collision'
                }
            } elseif ($kind -eq 'task') {
                $tp = Get-WscText $it 'taskPath'; $tn = Get-WscText $it 'taskName'
                $cur = Get-WscTaskEnabled $tp $tn
                if ($cur -eq $false) { Set-WscTaskEnabled $Ctx $tp $tn $true; $res.restored++; $out.result = 'restored'; $out.detail = 'task enabled' }
                elseif ($cur -eq $true) { $res.alreadyRestored++; $out.result = 'alreadyRestored' }
                else { $res.collisions.Add([ordered]@{ name = $out.name; source = $out.source; scope = $out.scope; reason = 'The task no longer exists.' }); $out.result = 'collision' }
            } else { throw "Unknown backup item kind '$kind'." }
        } catch { $out.result = 'failed'; $out.error = $_.Exception.Message; $res.errors.Add("$($out.name) : $($_.Exception.Message)") }
        $res.items.Add($out)
    }
    if ($res.errors.Count -eq $errorsBefore) {
        $man['status'] = 'restored'
        $man['restoredUtc'] = (Get-Date).ToUniversalTime().ToString('o')
        Write-WscManifest $Dir $man
    }
    return @{ id = (Get-WscText $man 'id') }
}

# ------------------------------------------------------------------------------------------------
# Report
# ------------------------------------------------------------------------------------------------

function Get-WscInventoryList {
    param($Entries, [switch] $Projected)
    $list = New-Object Collections.Generic.List[object]
    foreach ($e in $Entries) {
        $st = $e.state
        if ($Projected -and $e.action -eq 'disable') { $st = 'disabled' }
        $list.Add([ordered]@{ source = $e.source; scope = $e.scope; name = $e.name; command = $e.command; state = $st; detail = $e.stateDetail })
    }
    return , $list.ToArray()
}

function Format-WscInventoryText {
    param($List, [string] $Title)
    $l = New-Object Collections.Generic.List[string]
    $l.Add($Title); $l.Add('')
    foreach ($x in $List) { $l.Add(("{0,-9} {1,-14} {2,-8} {3} -> {4}" -f $x.state, $x.source, $x.scope, $x.name, $x.command).TrimEnd()) }
    return ($l -join "`r`n")
}

function Get-WscRestoreCommand {
    param($Ctx, [string] $Which)
    $cmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$($script:WscScriptPath)`" -Restore $Which -TargetUser $($Ctx.targetUser.sid)"
    if ($Ctx.backupRoot) { $cmd += " -BackupRoot `"$($Ctx.backupRoot)`"" }
    $cmd += " -ReportPath `"$($Ctx.reportPath)`""
    if ($Ctx.sim) { $cmd += " -Simulation `"$($script:WscSimPath)`"" }
    return $cmd
}

function Format-WscReportText {
    param($Rep)
    $l = New-Object Collections.Generic.List[string]
    $l.Add("WDB Startup Application Cleanup $($Rep.version) - $(if ($Rep.mode -eq 'apply') { 'APPLY' } else { 'PREVIEW (nothing was changed)' })")
    $l.Add("Started (UTC): $($Rep.startedUtc); duration: $($Rep.durationMs) ms; status: $($Rep.status) (exit $($Rep.exitCode))")
    $l.Add("Target user: $($Rep.targetUser.name) $($Rep.targetUser.sid) $($Rep.targetUser.profile)")
    $l.Add("User registry: $($Rep.userRegistry.user); packaged tasks: $($Rep.userRegistry.classes)")
    $l.Add('')
    $l.Add('Counts:')
    foreach ($k in $Rep.counts.Keys) { $l.Add(("  {0,-20} {1}" -f $k, $Rep.counts[$k])) }
    $l.Add('')
    if ($Rep.backup) { $l.Add("Backup: $($Rep.backup.path)"); $l.Add("Restore (undo this run): $($Rep.restore.command)") } else { $l.Add('Backup: none (preview, or nothing to change)') }
    $l.Add("Restore every run (original state): $($Rep.restore.allCommand)")
    $l.Add('Re-enable a single entry: Settings > Apps > Startup, or Task Manager > Startup apps.')
    $sections = @(
        @{ t = 'Disabled'; r = 'disabled' }, @{ t = 'Would be disabled (preview)'; r = 'wouldDisable' }, @{ t = 'Already disabled (not changed)'; r = 'alreadyDisabled' },
        @{ t = 'Preserved'; r = 'preserved' }, @{ t = 'Report only (never changed)'; r = 'reportOnly' }, @{ t = 'Kept by the configuration'; r = 'keptByConfiguration' },
        @{ t = 'FAILED'; r = 'failed' }, @{ t = 'Skipped'; r = 'skipped' }
    )
    foreach ($s in $sections) {
        $items = @($Rep.entries | Where-Object { $_.result -eq $s.r })
        if (-not $items.Count) { continue }
        $l.Add(''); $l.Add("$($s.t) ($($items.Count)):")
        foreach ($e in $items) { $l.Add(("  [{0} {1}] {2} ({3}) -> {4} | {5}{6}" -f $e.scope, $e.source, $e.name, $e.app, $e.command, $e.reason, $(if ($e.error) { " | ERROR $($e.error)" } else { '' })).TrimEnd()) }
    }
    if (@($Rep.notes).Count) { $l.Add(''); $l.Add('Notes:'); foreach ($n in $Rep.notes) { $l.Add("  $n") } }
    foreach ($w in @($Rep.warnings)) { $l.Add("Warning: $w") }
    return ($l -join "`r`n")
}

# ------------------------------------------------------------------------------------------------
# Entry point
# ------------------------------------------------------------------------------------------------

function Initialize-WscContext {
    param([hashtable] $P)
    $noSys = ($env:WDB_NO_SYSTEM_CHANGES -eq '1')
    $warnings = New-Object Collections.Generic.List[string]
    if ($P.Apply -and $P.Restore) { throw (New-WscRefusal '-Apply and -Restore cannot be combined.') }
    if (($P.All -or $P.BackupId) -and -not $P.Restore) { throw (New-WscRefusal '-All and -BackupId are used with -Restore only.') }
    if ($P.All -and $P.BackupId) { throw (New-WscRefusal '-All and -BackupId cannot be combined.') }
    $sim = $false
    if ($P.Simulation) {
        try { $simFull = [IO.Path]::GetFullPath($P.Simulation) } catch { throw (New-WscRefusal "Invalid -Simulation '$($P.Simulation)'.") }
        if (-not [IO.File]::Exists($simFull)) { throw (New-WscRefusal "-Simulation file not found: $simFull") }
        try { Import-WscSimulation $simFull } catch { throw (New-WscRefusal "-Simulation file not valid: $($_.Exception.Message)") }
        $sim = $true
    } elseif ($noSys) { throw (New-WscRefusal 'WDB_NO_SYSTEM_CHANGES=1: the real computer is never used; pass -Simulation.') }
    $mode = $(if ($P.Restore) { 'restore' } elseif ($P.Apply) { 'apply' } else { 'preview' })
    $identity = Get-WscCurrentIdentity
    $tu = [ordered]@{ name = ''; sid = ''; profile = '' }
    if ($P.TargetUser) {
        $t = [string] $P.TargetUser
        if ($t -match '(?i)^(nt authority\\)?(system|local ?service|network ?service)$') { throw (New-WscRefusal "Never SYSTEM's own startup entries: -TargetUser $t.") }
        if ($t -match '^S-1-') { $tu.sid = $t; $tu.name = Resolve-WscSidName $t }
        else { $tu.name = $t; try { $tu.sid = Resolve-WscAccountSid $t } catch { throw (New-WscRefusal "Unknown target user '$t'.") } }
        if ($tu.sid -in $script:WscSystemSids) { throw (New-WscRefusal "Never SYSTEM's own startup entries: -TargetUser $t.") }
    } elseif ($identity.isSystem) {
        throw (New-WscRefusal 'Running as SYSTEM requires -TargetUser <name|SID> (SYSTEM''s own hive is never used).')
    } else { $tu.sid = $identity.sid; $tu.name = $identity.name }
    if ($tu.sid -in $script:WscSystemSids) { throw (New-WscRefusal "Never SYSTEM's own startup entries ($($tu.sid)).") }
    if ($mode -ne 'preview' -and -not $identity.elevated) { throw (New-WscRefusal "-$(if ($mode -eq 'apply') { 'Apply' } else { 'Restore' }) needs SYSTEM or an elevated administrator (machine entries and the protected backup folder).") }
    $tu.profile = Get-WscProfilePath $tu.sid
    if ($tu.profile -match '(?i)\\config\\systemprofile(\\|$)') { throw (New-WscRefusal "Never SYSTEM's own profile: $($tu.profile)") }
    if (-not $tu.profile) { $warnings.Add("No profile folder is registered for $($tu.sid): the user's Startup folder is not read.") }
    if (-not $P.BackupRoot) {
        if ($noSys -and $mode -ne 'preview') { throw (New-WscRefusal 'WDB_NO_SYSTEM_CHANGES=1: pass -BackupRoot.') }
        $P.BackupRoot = $(if ($noSys) { '' } else { Join-Path $env:ProgramData 'WindowsDeploymentBuilder\Startup\Backups' })
    }
    if (-not $P.ReportPath) {
        if ($noSys) { throw (New-WscRefusal 'WDB_NO_SYSTEM_CHANGES=1: pass -ReportPath.') }
        $P.ReportPath = Join-Path $env:ProgramData 'WindowsDeploymentBuilder\Startup\Reports'
    }
    $backupFull = $(if ($P.BackupRoot) { [IO.Path]::GetFullPath($P.BackupRoot).TrimEnd('\') } else { '' })
    $reportFull = [IO.Path]::GetFullPath($P.ReportPath).TrimEnd('\')
    $rulesPath = $P.RulesPath
    if (-not $rulesPath) {
        foreach ($c in @((Join-Path $script:WscScriptRoot '..\rules\startup-rules.json'), (Join-Path $script:WscScriptRoot 'startup-rules.json'))) { if ([IO.File]::Exists($c)) { $rulesPath = [IO.Path]::GetFullPath($c); break } }
    }
    if (-not $rulesPath -or -not [IO.File]::Exists($rulesPath)) { throw (New-WscRefusal "Rules file not found: $rulesPath") }
    try { $rules = Import-WscRules $rulesPath } catch { throw (New-WscRefusal "Rules file not valid: $($_.Exception.Message)") }
    if ($P.ConfigPath -and -not [IO.File]::Exists($P.ConfigPath)) { throw (New-WscRefusal "Configuration not found: $($P.ConfigPath)") }
    try { $config = Import-WscConfig $P.ConfigPath $warnings } catch { throw (New-WscRefusal "Configuration not valid: $($_.Exception.Message)") }
    return @{
        mode = $mode; sim = $sim; identity = $identity; elevated = [bool] $identity.elevated; targetUser = $tu; backupRoot = $backupFull; reportPath = $reportFull
        rules = $rules; config = $config; warnings = $warnings; installed = $null; securityProducts = $null; backupRootProtected = $false
        userKey = ''; classesKey = ''; userReason = 'not mounted'; classesReason = 'not mounted'; userHive = ''; classesHive = ''; mounted = (New-Object Collections.Generic.List[object])
    }
}

function ConvertTo-WscReportEntry {
    param($e)
    return [ordered]@{
        source = $e.source; scope = $e.scope; name = $e.name; command = $e.command; app = $e.app; classification = $e.classification; reason = $e.reason
        before = $(if ($e.state -eq 'disabled') { 'disabled' } else { 'enabled' }); action = $e.action; result = $e.result; error = $e.error
        rule = $e.rule; group = $e.group; catalogId = $e.catalogId; note = $e.note; location = $e.location; valueName = $e.approvedName; stateDetail = $e.stateDetail; publisher = $e.publisher
    }
}

<#
    Runs the cleanup. Returns @{ exitCode; report; reportPath; message }.
    -Preview (default) changes nothing; -Apply disables after a verified backup; -Restore puts a backup back.
#>
function Invoke-WscStartupCleanup {
    [CmdletBinding()]
    param([switch] $Preview, [switch] $Apply, [switch] $Restore, [switch] $All, [string] $BackupId, [string] $TargetUser,
          [string] $ConfigPath, [string] $RulesPath, [string] $ReportPath, [string] $BackupRoot, [string] $Simulation)
    Set-StrictMode -Version 2.0
    $ErrorActionPreference = 'Stop'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $started = (Get-Date).ToUniversalTime().ToString('o')
    $out = @{ exitCode = 20; report = $null; reportPath = ''; message = ''; timings = [ordered]@{} }
    $P = @{ Apply = [bool] $Apply; Restore = [bool] $Restore; All = [bool] $All; BackupId = $BackupId; TargetUser = $TargetUser; ConfigPath = $ConfigPath
            RulesPath = $RulesPath; ReportPath = $ReportPath; BackupRoot = $BackupRoot; Simulation = $Simulation }
    $ctx = $null
    $script:WscSim = $null; $script:WscSimPath = ''
    $enc = New-Object Text.UTF8Encoding($false)
    $work = @{ applied = $false; backup = $null; entries = $null }
    try {
        $ctx = Initialize-WscContext $P
        if (-not [IO.Directory]::Exists($ctx.reportPath)) { [void] [IO.Directory]::CreateDirectory($ctx.reportPath) }
        try {
            $t0 = $sw.ElapsedMilliseconds
            Mount-WscUserHive $ctx
            $out.timings.hiveMs = $sw.ElapsedMilliseconds - $t0
            if ($ctx.mode -eq 'restore') {
                $work.restore = Invoke-WscRestore $ctx $BackupId $All
            } else {
                $t0 = $sw.ElapsedMilliseconds
                $inv = Get-WscInventory $ctx
                foreach ($w in $inv.warnings) { $ctx.warnings.Add($w) }
                $out.timings.inventoryMs = $sw.ElapsedMilliseconds - $t0
                $t0 = $sw.ElapsedMilliseconds
                foreach ($e in $inv.entries) { Set-WscClassification $ctx $e; Set-WscAction $ctx $e $ctx.mode }
                $out.timings.classifyMs = $sw.ElapsedMilliseconds - $t0
                $work.entries = $inv.entries
                $work.before = Get-WscInventoryList $inv.entries
                $todo = @($inv.entries | Where-Object { $_.action -eq 'disable' })
                $work.backup = $null
                if ($ctx.mode -eq 'apply' -and $todo.Count) {
                    $disabled = New-WscDisabledBytes ((Get-Date).ToUniversalTime())
                    $t0 = $sw.ElapsedMilliseconds
                    $work.backup = New-WscBackup $ctx $todo $disabled
                    $out.timings.backupMs = $sw.ElapsedMilliseconds - $t0
                    $t0 = $sw.ElapsedMilliseconds
                    # From here on the computer may be changed: a later failure is a warning (exit 10), never 'refused'.
                    $work.applied = $true
                    Invoke-WscApply $ctx $todo $work.backup $disabled
                    $out.timings.applyMs = $sw.ElapsedMilliseconds - $t0
                }
                if ($ctx.mode -eq 'apply') { $work.after = Get-WscInventoryList (Get-WscInventory $ctx).entries }
                else { $work.after = Get-WscInventoryList $inv.entries -Projected }
            }
        } finally {
            Dismount-WscUserHive $ctx
            if ($script:WscSim) { Save-WscSimulation }
        }
        $userReg = [ordered]@{ user = $(if ($ctx.userKey) { "$($ctx.userKey) ($($ctx.userHive))" } else { "not available: $($ctx.userReason)" }); classes = $(if ($ctx.classesKey) { "$($ctx.classesKey) ($($ctx.classesHive))" } else { "not available: $($ctx.classesReason)" }) }
        if ($ctx.mode -eq 'restore') {
            $r = $work.restore
            $rep = [ordered]@{
                version = $script:WscVersion; operation = 'restore'; mode = 'restore'; all = [bool] $All; startedUtc = $started; durationMs = 0; status = ''; exitCode = 0
                targetUser = [ordered]@{ name = $ctx.targetUser.name; sid = $ctx.targetUser.sid }; userRegistry = $userReg
                restored = $r.restored; alreadyRestored = $r.alreadyRestored; backups = $r.backups.ToArray(); note = $r.note; skippedOtherUsers = $r.skippedOtherUsers
                collisions = $r.collisions.ToArray(); errors = $r.errors.ToArray(); items = $r.items.ToArray(); notes = $r.notes.ToArray(); warnings = $ctx.warnings.ToArray()
            }
            $rep.exitCode = $(if ($r.errors.Count) { 20 } elseif ($r.collisions.Count -or $ctx.warnings.Count) { 10 } else { 0 })
            $rep.status = $(switch ($rep.exitCode) { 0 { 'completed' } 10 { 'completedWithWarnings' } default { 'failed' } })
            $rep.durationMs = [int] $sw.ElapsedMilliseconds
            $out.reportPath = Join-Path $ctx.reportPath 'startup-cleanup-restore.json'
            Write-WscJson $out.reportPath $rep
            $txt = New-Object Collections.Generic.List[string]
            $txt.Add("WDB Startup Application Cleanup $($script:WscVersion) - RESTORE$(if ($All) { ' -All (original state)' }) of $($r.backups.Count) backup(s): $(($r.backups | ForEach-Object { $_.id }) -join ', ') $($r.note)")
            $txt.Add("Restored: $($r.restored); already restored: $($r.alreadyRestored); collisions: $($r.collisions.Count); errors: $($r.errors.Count)")
            $txt.Add("Duration: $($rep.durationMs) ms; exit $($rep.exitCode)")
            foreach ($i in $r.items) { $txt.Add("  $($i.result): [$($i.scope) $($i.source)] $($i.name) $($i.detail) $($i.error)".TrimEnd()) }
            foreach ($c in $r.collisions) { $txt.Add("Collision: [$($c.scope) $($c.source)] $($c.name) - $($c.reason)") }
            foreach ($x in $r.errors) { $txt.Add("Error: $x") }
            foreach ($x in $r.notes) { $txt.Add("Note: $x") }
            foreach ($x in $ctx.warnings) { $txt.Add("Warning: $x") }
            [IO.File]::WriteAllText((Join-Path $ctx.reportPath 'startup-cleanup-restore.txt'), ($txt -join "`r`n"), $enc)
            $out.exitCode = $rep.exitCode; $out.report = $rep
            return $out
        }
        $entries = $work.entries
        $cnt = { param([string] $R) @($entries | Where-Object { $_.result -eq $R }).Count }
        $counts = [ordered]@{
            discovered = $entries.Count; disabled = (& $cnt 'disabled'); alreadyDisabled = (& $cnt 'alreadyDisabled'); preserved = (& $cnt 'preserved'); reportOnly = (& $cnt 'reportOnly')
            failed = (& $cnt 'failed'); skipped = (& $cnt 'skipped'); wouldDisable = (& $cnt 'wouldDisable'); keptByConfiguration = (& $cnt 'keptByConfiguration')
        }
        $exit = $(if ($counts.failed -or $counts.skipped -or $ctx.warnings.Count) { 10 } else { 0 })
        $notes = New-Object Collections.Generic.List[string]
        foreach ($e in $entries) { if ($e.note -and $e.result -in 'disabled', 'wouldDisable', 'alreadyDisabled' -and -not $notes.Contains($e.note)) { $notes.Add($e.note) } }
        if (-not $ctx.config.enabled) { $notes.Add('Startup cleanup is turned off in the configuration (enabled: false): nothing was disabled.') }
        elseif (-not $ctx.config.disableOrdinary) { $notes.Add('The configuration keeps ordinary entries (disableOrdinary: false): nothing was disabled.') }
        $bk = $work.backup
        $rep = [ordered]@{
            version = $script:WscVersion; status = $(if ($exit -eq 0) { 'completed' } else { 'completedWithWarnings' }); exitCode = $exit; mode = $ctx.mode; startedUtc = $started; durationMs = 0
            targetUser = [ordered]@{ name = $ctx.targetUser.name; sid = $ctx.targetUser.sid; profile = $ctx.targetUser.profile }; userRegistry = $userReg
            counts = $counts; entries = @($entries | ForEach-Object { ConvertTo-WscReportEntry $_ })
            backup = $(if ($bk) { [ordered]@{ id = $bk.id; path = $bk.path } } else { $null })
            restore = [ordered]@{ command = $(if ($bk) { Get-WscRestoreCommand $ctx "-BackupId $($bk.id)" } else { '' }); allCommand = (Get-WscRestoreCommand $ctx '-All') }
            notes = $notes.ToArray(); warnings = $ctx.warnings.ToArray(); rulesVersion = $ctx.rules.version; configuration = [ordered]@{ present = $ctx.config.present; enabled = $ctx.config.enabled; disableOrdinary = $ctx.config.disableOrdinary; exceptions = @($ctx.config.exceptionList) }
            installedProducts = $(if ($null -ne $ctx.installed) { @($ctx.installed) } else { @() }); timings = $out.timings; before = $work.before; after = $work.after
        }
        $rep.durationMs = [int] $sw.ElapsedMilliseconds
        $out.reportPath = Join-Path $ctx.reportPath 'startup-cleanup.json'
        Assert-WscSimFault 'reportWrite'
        Write-WscJson $out.reportPath $rep
        [IO.File]::WriteAllText((Join-Path $ctx.reportPath 'startup-cleanup.txt'), (Format-WscReportText $rep), $enc)
        [IO.File]::WriteAllText((Join-Path $ctx.reportPath 'startup-before.txt'), (Format-WscInventoryText $work.before 'Startup entries before the cleanup'), $enc)
        [IO.File]::WriteAllText((Join-Path $ctx.reportPath 'startup-after.txt'), (Format-WscInventoryText $work.after $(if ($ctx.mode -eq 'apply') { 'Startup entries after the cleanup' } else { 'Startup entries after the cleanup (PROJECTED by the preview)' })), $enc)
        $out.exitCode = $exit; $out.report = $rep
        return $out
    } catch {
        $msg = $_.Exception.Message
        $out.exitCode = 20; $out.message = $msg; $out.detail = $_.ScriptStackTrace
        if ($work.applied -and $work.backup) {
            # Changes were written: report them with the backup (exit 10), not as a refusal.
            $out.exitCode = 10
            $bk = $work.backup
            $entries = @(); if ($work.entries) { $entries = @($work.entries | ForEach-Object { $_ }) }
            $cnt = { param([string] $R) @($entries | Where-Object { $_.result -eq $R }).Count }
            $rep = [ordered]@{
                version = $script:WscVersion; status = 'completedWithWarnings'; exitCode = 10; mode = 'apply'; startedUtc = $started; durationMs = [int] $sw.ElapsedMilliseconds
                message = "The cleanup changed the computer, then failed: $msg"
                targetUser = [ordered]@{ name = $ctx.targetUser.name; sid = $ctx.targetUser.sid; profile = $ctx.targetUser.profile }
                counts = [ordered]@{ discovered = $entries.Count; disabled = (& $cnt 'disabled'); alreadyDisabled = (& $cnt 'alreadyDisabled'); preserved = (& $cnt 'preserved'); reportOnly = (& $cnt 'reportOnly')
                                     failed = (& $cnt 'failed'); skipped = (& $cnt 'skipped'); wouldDisable = (& $cnt 'wouldDisable'); keptByConfiguration = (& $cnt 'keptByConfiguration') }
                entries = @($entries | ForEach-Object { ConvertTo-WscReportEntry $_ })
                backup = [ordered]@{ id = $bk.id; path = $bk.path }
                restore = [ordered]@{ command = (Get-WscRestoreCommand $ctx "-BackupId $($bk.id)"); allCommand = (Get-WscRestoreCommand $ctx '-All') }
                notes = @(); warnings = @($ctx.warnings.ToArray() + @("Failure after the changes: $msg"))
            }
            $out.report = $rep
            try {
                $out.reportPath = Join-Path $ctx.reportPath 'startup-cleanup.json'
                Write-WscJson $out.reportPath $rep
                [IO.File]::WriteAllText((Join-Path $ctx.reportPath 'startup-cleanup.txt'), "WDB Startup Application Cleanup $($script:WscVersion) - APPLY completed with warnings (exit 10): $($rep.message)`r`nDisabled: $($rep.counts.disabled); failed: $($rep.counts.failed)`r`nBackup: $($bk.path)`r`nRestore (undo this run): $($rep.restore.command)", $enc)
            } catch { }
            return $out
        }
        $rp = $(if ($ctx -and $ctx.reportPath) { $ctx.reportPath } elseif ($P.ReportPath) { $P.ReportPath } else { '' })
        if ($rp) {
            try {
                $rpFull = [IO.Path]::GetFullPath($rp)
                if (-not [IO.Directory]::Exists($rpFull)) { [void] [IO.Directory]::CreateDirectory($rpFull) }
                $rep = [ordered]@{ version = $script:WscVersion; status = 'refused'; exitCode = 20; mode = $(if ($P.Restore) { 'restore' } elseif ($P.Apply) { 'apply' } else { 'preview' }); startedUtc = $started; durationMs = [int] $sw.ElapsedMilliseconds
                                   message = $msg; targetUser = $(if ($ctx) { [ordered]@{ name = $ctx.targetUser.name; sid = $ctx.targetUser.sid } } else { $null }); counts = $null; entries = @(); backup = $null; restore = $null }
                $out.reportPath = Join-Path $rpFull $(if ($P.Restore) { 'startup-cleanup-restore.json' } else { 'startup-cleanup.json' })
                Write-WscJson $out.reportPath $rep
                [IO.File]::WriteAllText([IO.Path]::ChangeExtension($out.reportPath, '.txt'), "WDB Startup Application Cleanup $($script:WscVersion) - REFUSED (exit 20): $msg", $enc)
                $out.report = $rep
            } catch { }
        }
        return $out
    } finally {
        $script:WscSim = $null; $script:WscSimPath = ''
    }
}

# Run directly (not dot-sourced): execute and exit with the contract's exit code.
if ($MyInvocation.InvocationName -ne '.') {
    $r = Invoke-WscStartupCleanup -Preview:$Preview -Apply:$Apply -Restore:$Restore -All:$All -BackupId $BackupId -TargetUser $TargetUser -ConfigPath $ConfigPath `
        -RulesPath $RulesPath -ReportPath $ReportPath -BackupRoot $BackupRoot -Simulation $Simulation
    if ($r.exitCode -eq 20) { Write-Output "Startup cleanup refused or failed: $($r.message) Report: $($r.reportPath)" }
    elseif ($r.report -and $r.report.Contains('counts')) {
        $c = $r.report.counts
        Write-Output ("Startup cleanup {0} ({1}): {2} discovered, {3} disabled, {4} would be disabled, {5} already disabled, {6} preserved, {7} report only, {8} failed, {9} skipped. Report: {10}" -f $script:WscVersion, $r.report.mode, $c.discovered, $c.disabled, $c.wouldDisable, $c.alreadyDisabled, $c.preserved, $c.reportOnly, $c.failed, $c.skipped, $r.reportPath)
    } elseif ($r.report) { Write-Output ("Startup cleanup restore: {0} restored, {1} already restored, {2} collisions, {3} errors. Report: {4}" -f $r.report.restored, $r.report.alreadyRestored, @($r.report.collisions).Count, @($r.report.errors).Count, $r.reportPath) }
    exit $r.exitCode
}
