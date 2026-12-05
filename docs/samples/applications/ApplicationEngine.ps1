#Requires -Version 5.1
<#
.SYNOPSIS
    Windows Deployment Builder - WinGet application provisioning engine.

.DESCRIPTION
    Installs the selected WinGet packages after Windows setup, one at a time, with explicit
    identifiers and sources, and records a result for every package. Written independently for this
    project on documented interfaces (winget.exe, Appx cmdlets, Task Scheduler); no third-party code.

    Runs as the signed-in user with full (elevated) rights from the scheduled task
    \WindowsDeploymentBuilder\Applications. WinGet is a per-user packaged app and is not supported in
    the SYSTEM account, so this engine refuses to run as SYSTEM.

    Order of work on each start:
      1. Preparation (allowed while Windows Update runs): network, WinGet check (no repair),
         package availability ("winget show").
      2. Gate (coordination policy "updatesFirst"): waits until the Windows Update engine has a
         final result, or is not part of this deployment; and (Phase 8, only when the configuration
         names a driver stage) until the hardware-aware driver stage has a final result.
      3. WinGet repair when needed (under the install lock), then the queue: for each package
         "winget list" (already installed?) and "winget install" while holding the machine-wide
         install lock, so Windows Update cannot restart the computer meanwhile.
      4. Additional Software (manual follow-up entries; automatic only for reviewed installers).
         Catalog entries without an unattended installation are reported as manual follow-ups;
         portable packages get a Start menu shortcut after installation (engine 1.1.0).
      5. Restart when packages require it (policy), resume after sign-in, verify, finish.

    Package results: Pending, Installing, Succeeded, AlreadyInstalled, Skipped, SkippedByUser,
    RequiresInteraction, RequiresRestart, Failed, Unavailable. (SkippedByUser: deselected for this
    deployment, recorded so the report shows it; RequiresInteraction also covers manual follow-ups.)
    Final states (result.json): Succeeded, CompletedWithFollowUp, CompletedWithFailures, Failed,
    Offline. The marker <dataRoot>\state\applications.done is written for the first three.

    Resilience (engine 1.2.0, Phase 5): every failure is classified (Transient, Network, Timeout,
    Resource, Unknown are retried; Permanent, Integrity, Policy, User are not), retries wait with
    bounded exponential backoff and jitter, a network-class failure is checked against the network
    and the package source before it counts (lost connectivity defers the package instead of
    failing it), every attempt is recorded (state history and logs\attempts.jsonl), and the state
    file is replaced atomically with a backup of the last good copy. The status values above are
    unchanged; the lifecycle (Pending, Running, Succeeded, AlreadySatisfied, FailedRetryable,
    FailedPermanent, WaitingForNetwork, WaitingForReboot, ManualActionRequired, SkippedByUser,
    BlockedByDependency) is derived from them (Get-WdaLifecycle).

    Engine 1.4.0 (deployment reliability): a failed installer run keeps the installer's own exit
    code ("Installer failed with exit code: N" in WinGet's output) next to WinGet's result
    (SHELLEXEC_INSTALL_FAILED); a package whose installer may prompt and that times out is reported
    as needing a person instead of being retried for another full timeout; status.json names the
    application being installed, the installed/failed counts and the last failure. WinGet does not
    report download progress to a redirected process, so no percentage or speed is shown.

    Engine 1.5.0 (bare-metal review): a package whose installer refuses administrator rights
    (INSTALLER_PROHIBITS_ELEVATION) is run once as the same signed-in user without elevation (a
    one-time task, limited run level, the same validated arguments); an installer hash mismatch is
    retried once, integrityRetryMinutes later, after "winget source update" - the hash is still
    checked, and a second mismatch is final.

    Engine 1.6.0 (package-aware verification): an installer's exit code is never proof of an
    installation. Every package is verified from evidence, in this order: WinGet's own record
    ("winget list --id <id> --exact"), uninstall records (64-bit, 32-bit/WOW6432Node and the
    deployment user's hive) by display-name prefix, AppX packages (registered for the user, or
    provisioned), files under known roots (with their file version) and exact registry values, as
    the catalog's "verify" block names them (Test-WdaVerification; every probe is a small replaceable
    function). Each package carries verification (Verified | Pending | Failed | NotApplicable), its
    evidence, a note and an outcome (InstalledVerified, InstallerSucceededVerificationPending,
    InstallerSucceededVerificationFailed, InstallationFailed, PackageUnavailable,
    UnattendedUnsupported, Skipped, RestartOrSignInRequired, ManualSetupRequired). Only verified
    installations count as success. Pending verifications (after a sign-in or a restart, or while
    the user's profile is not available) are re-checked at the engine's next start; the task stays
    registered for that (bounded), and -Mode Verify re-checks everything without installing.
    Failure classes name the cause (Network, Download, Source, HashMismatch, Installer,
    Verification, Unavailable, RebootRequired, Blocked, ...). A hash mismatch records WinGet's exact
    message, refreshes that source, removes only that package's stale download folder and is tried
    once more; the hash check always applies. Get-WdaRuntimeInventory lists Visual C++ runtimes.

    Engine 1.8.0 (download-first, runtime accounting): maxRuntimeHours is a budget of active work
    (downloading, installing, verifying and retry pauses) that starts with the first package
    processed; waiting (Windows Update, network, install lock) and restarts are recorded per phase
    but never count, and the used time is saved with the state, so a restart neither resets the clock
    nor counts its downtime. Packages left when it runs out are NotAttempted (outcome
    NotAttemptedDeadline, or InterruptedRetryable for an interrupted attempt or a pending retry),
    never Failed; the recovery tool reopens them with a fresh budget. WinGet-source packages are
    downloaded ahead with "winget download" (a bounded number at a time, also while Windows Update
    runs) into a cache with a size limit and a free-space reserve; the SHA-256 is checked against
    WinGet's manifest after the download and again before use. The engine never runs an installer
    itself: before "winget install" it places the verified file where WinGet's install flow reuses
    an installer downloaded separately (%TEMP%\WinGet\<Id>.<Version>\<sha256>; WinGet checks the
    hash again), so every installer type installs exactly as WinGet installs it. Microsoft Store
    packages and packages that need a person are never downloaded ahead. One "winget export"
    replaces the per-package "winget list" of the pre-installation check. See
    docs/application-engine/download-first.md.

    Engine 1.11.0 (post-deployment 5, profile schema 16):
      - Coordination "concurrent": installation starts when Windows Update has written its ready
        marker (state\windows-update.ready.json: prerequisites and missing drivers handled), or its
        stage is final, disabled or Offline, or waitForUpdatesHours has passed. Availability checks,
        downloads and hash checks never wait. "updatesFirst" is unchanged.
      - Restart requests: with restartOwner = orchestrator the engine never restarts the computer
        itself. It writes state\restart-requests\<owner>.json (valid only in the boot it was written
        in) and stops at a safe point with phase WaitingForRestart; the orchestrator restarts.
      - The queue follows the installation tier of each package (0 runtimes ... 6 heavy, the order the
        configuration lists them in), dependencies first; downloads start with the packages that
        install next. A package installed with its verified download is pinned to the downloaded
        version, so a newer manifest published meanwhile cannot make WinGet download it again; why a
        download was not used is recorded (cacheMissReason).
      - Telemetry: status.json adds currentPackage, counts, downloads, lastProgressUtc, heartbeatUtc
        and stageElapsedSeconds; every package records its timing (resolution, lock wait, download
        wait, hash, staging, installation, verification, retry delay, gap before it).
      - Verification of per-user installations: a per-user package without evidence right after a
        successful installer is checked again a few times (registration can lag behind the
        installer's exit), then once more at the end of the queue before it is called unverified.
        The exit code alone is still never proof.

    Engine 1.12.0 (after physical deployment 6):
      - While the stage waits for Windows Update, finished downloads are collected and the next ones
        started every few seconds (before: once a minute, so a finished download kept its slot for
        up to a minute and short downloads were recorded as about 60 s).
      - prefetchOnly (main run only): installers of the security stage are downloaded and verified
        ahead, after every download of the main queue has started, and are never installed by the
        main run. The security run (data folder <dataRoot>\Security) takes such a verified download
        from the main cache instead of downloading it after its release; its SHA-256 is checked
        again against WinGet's manifest, and winget install checks it once more.
    Modes:
      Run    (default) Full engine.
      Plan   Read-only dry run: WinGet check, installed/available state and the exact command for
             every package. Installs nothing, writes nothing, needs no elevation.
      Retry  Technician recovery (called by DeploymentRecovery.ps1): reopens failed or unfinished
             operations of this deployment for another run. Installs nothing itself.
      Verify Engine 1.6.0: re-verifies every package from evidence. Installs nothing, registers no
             task and changes no package status: only verification, verificationEvidence,
             verificationNote, outcome and detection are updated in state.json, and result.json is
             rewritten when the stage has finished. Exit code 0 = everything verified (or not
             applicable), 10 = a verification is pending, 20 = a verification failed or a package
             is not installed, 1 = the engine is running or an error occurred.
#>
[CmdletBinding()]
param(
    [ValidateSet('Run', 'Plan', 'Retry', 'Verify')]
    [string] $Mode = 'Run',
    [string] $ConfigPath = '',
    # Retry mode only: operation ids ("app:winget:git.git", "additional:<id>") or -AllFailed / -PendingOnly.
    [string[]] $Operation = @(),
    [switch] $AllFailed,
    [switch] $PendingOnly,
    [switch] $IncludePermanent
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$script:EngineVersion = '1.12.0'
# Engine 1.11.0: the package being worked on (status.json currentPackage) and the time of the last status change of any package.
$script:WdaCurrentPackage = $null
$script:WdaLastProgressUtc = ''
$script:WdaLastInstallEndUtc = $null
# Engine 1.11.0: delayed registration of per-user installations (re-checks right after the installer, seconds apart).
$script:RegistrationChecks = 3
$script:RegistrationCheckSeconds = 20
# Engine 1.8.0: runtime accounting phases; only the counted ones consume the application runtime limit.
$script:RuntimePhases = @('waiting', 'downloading', 'installing', 'verifying', 'retryWait', 'restarting')
$script:CountedPhases = @('downloading', 'installing', 'verifying', 'retryWait')
# Engine 1.7.0: the installer running now (name, start, time limit) and the last status written for it (heartbeat).
$script:WdaCurrent = $null
$script:WdaLastStatus = $null
$script:StateVersion = 3
$script:EventSource = 'WindowsDeploymentBuilder'
$script:LogFile = $null
$script:StatusFile = $null
$script:WinGet = $null

$script:WingetId = '^(?=.{3,128}$)[A-Za-z0-9][A-Za-z0-9_+-]{0,31}(?:\.[A-Za-z0-9_+-]{1,32}){1,7}$'
$script:StoreId = '^(?:9[A-Z0-9]{11}|XP[A-Z0-9]{12})$'
$script:VersionPattern = '^[A-Za-z0-9][A-Za-z0-9._+-]{0,63}$'
$script:SafeToken = '^[A-Za-z0-9][A-Za-z0-9._+-]{0,127}$|^--[a-z][a-z-]{1,40}$|^(list|show|install)$'
# Portable packages: shortcut target pattern and name (plain names; see catalog.ts PORTABLE_EXE/SHORTCUT_NAME).
$script:PortableExe = '^[A-Za-z0-9][A-Za-z0-9._+*-]{0,79}\.exe$'
$script:ShortcutName = '^[A-Za-z0-9][A-Za-z0-9 ._()+-]{0,59}$'
$script:CatalogKey = '^catalog:[a-z0-9][a-z0-9-]{0,47}$'
# Engine 1.9.0: the configuration is data only. Package and Additional Software entries may carry
# exactly these fields; an entry with any other field is refused (never installed, never run).
$script:PackageFields = @('key', 'packageIdentifier', 'source', 'displayName', 'publisher', 'version', 'scope', 'interaction', 'after', 'method', 'portable', 'verify', 'tier', 'iconId')
# Engine 1.11.0: installation tiers (0 runtimes ... 6 heavy, 'security' = the separate final stage) and catalog icon ids.
$script:IconId = '^[a-z0-9][a-z0-9-]{0,47}$'
$script:AdditionalFields = @('id', 'name', 'publisher', 'downloadUrl', 'installerType', 'fileName', 'sha256', 'silentArgs', 'interaction', 'execution', 'prerequisites', 'license')
$script:InstallerFileName = '^[A-Za-z0-9][A-Za-z0-9 ._()+-]{0,119}\.(exe|msi)$'
# One installer argument: no quotes, no control characters, no shell metacharacters.
$script:InstallerArgument = '^[^\x00-\x1F"`$;|&<>'']{1,200}$'
# Engine 1.9.0: per-application activity (state changes only) and the audit view (allowlisted fields).
$script:WdaEventLimit = 40
$script:WdaAuditDirty = $false
$script:WdaAuditAt = [datetime]::MinValue
$script:WdaAuditIntervalSeconds = 15
$script:AuditFormat = 'windows-deployment-builder/application-audit'
$script:AuditSchemaVersion = 1
# Engine 1.6.0: the catalog's verify block (catalog.ts VERIFY_FILE / VERIFY_REGISTRY_KEY / appx names), validated again here.
$script:VerifyFile = '^%(ProgramFiles|ProgramFiles\(x86\)|ProgramData|LocalAppData|AppData)%(\\[A-Za-z0-9 ._()+-]{1,80}){1,6}$'
$script:VerifyRegistryKey = '^HKLM\\SOFTWARE(\\[A-Za-z0-9 ._+-]{1,80}){1,8}$'
$script:VerifyRegistryName = '^[A-Za-z0-9 ._-]{1,60}$'
$script:AppxName = '^[A-Za-z0-9][A-Za-z0-9.-]{2,99}$'
# Accounts with a profile: local/domain (S-1-5-21-...) and Microsoft Entra ID (S-1-12-1-...) users; never SYSTEM or a service.
$script:UserSid = '^S-1-(5-21|12-1)(-\d{1,10}){2,8}$'
$script:VerificationStates = @('Verified', 'Pending', 'Failed', 'NotApplicable')
$script:Outcomes = @('InstalledVerified', 'InstallerSucceededVerificationPending', 'InstallerSucceededVerificationFailed', 'InstallationFailed', 'PackageUnavailable', 'UnattendedUnsupported', 'Skipped', 'RestartOrSignInRequired', 'ManualSetupRequired', 'NotAttemptedDeadline', 'InterruptedRetryable')
# Re-verification after the stage has finished (sign-in, restart): bounded by starts and days.
$script:ReverifyMaxStarts = 48
$script:ReverifyMaxDays = 7

# WinGet HRESULTs (AppInstallerErrors.h) -> Status, Retry, Restart (none|later|now|initiated), Text, Class.
# Class (Phase 5, named by cause since engine 1.6.0): Success, RebootRequired; retried automatically
# while the budget lasts: Network, Download, Source, Installer, Transient, Resource (only where Retry
# is true), Unknown; never retried automatically: Unavailable, HashMismatch (one delayed retry from a
# refreshed source, the hash still checked), Blocked (policy), Permanent, User, Elevation. Engine
# 1.6.0 adds Verification (the installer reported success, but no evidence was found) on the package.
$script:ExitCodes = @{
    '0x00000000' = @('Succeeded', $false, 'none', 'Installed.', 'Success')
    '0x8A150061' = @('AlreadyInstalled', $false, 'none', 'Already installed (PACKAGE_ALREADY_INSTALLED).', 'Success')
    '0x8A15010D' = @('AlreadyInstalled', $false, 'none', 'Already installed (INSTALL_ALREADY_INSTALLED).', 'Success')
    '0x8A15002B' = @('AlreadyInstalled', $false, 'none', 'Installed; no applicable upgrade (UPDATE_NOT_APPLICABLE).', 'Success')
    '0x8A15010E' = @('AlreadyInstalled', $false, 'none', 'A newer version is already installed (INSTALL_DOWNGRADE).', 'Success')
    '0x8A150109' = @('RequiresRestart', $false, 'later', 'Installed; a restart is required to finish (INSTALL_REBOOT_REQUIRED_TO_FINISH).', 'RebootRequired')
    '0x8A15010A' = @('RequiresRestart', $true, 'now', 'A restart is required before it can install (INSTALL_REBOOT_REQUIRED_FOR_INSTALL).', 'RebootRequired')
    '0x8A15010B' = @('RequiresRestart', $false, 'initiated', 'The installer started a restart (INSTALL_REBOOT_INITIATED).', 'RebootRequired')
    '0x00000BC2' = @('RequiresRestart', $false, 'later', 'Installed; a restart is required to finish (3010).', 'RebootRequired')
    '0x00000669' = @('RequiresRestart', $false, 'initiated', 'The installer started a restart (1641).', 'RebootRequired')
    '0x8A150014' = @('Unavailable', $false, 'none', 'No package with this identifier in the source (NO_APPLICATIONS_FOUND).', 'Unavailable')
    '0x8A150113' = @('Unavailable', $false, 'none', 'The package does not support this system (INSTALL_SYSTEM_NOT_SUPPORTED).', 'Unavailable')
    '0x8A150016' = @('Failed', $false, 'none', 'More than one package matched (MULTIPLE_APPLICATIONS_FOUND).', 'Permanent')
    '0x8A15010C' = @('RequiresInteraction', $false, 'none', 'The installer was cancelled or needs a person (INSTALL_CANCELLED_BY_USER).', 'User')
    '0x8A150011' = @('Failed', $false, 'none', 'Installer hash mismatch; not installed for safety (INSTALLER_HASH_MISMATCH).', 'HashMismatch')
    '0x8A15003A' = @('Failed', $false, 'none', 'Blocked by policy (BLOCKED_BY_POLICY).', 'Blocked')
    '0x8A15010F' = @('Failed', $false, 'none', 'Blocked by policy (INSTALL_BLOCKED_BY_POLICY).', 'Blocked')
    '0x8A15001B' = @('Failed', $false, 'none', 'Microsoft Store blocked by policy (MSSTORE_BLOCKED_BY_POLICY).', 'Blocked')
    '0x8A15001C' = @('Failed', $false, 'none', 'App blocked by Store policy (MSSTORE_APP_BLOCKED_BY_POLICY).', 'Blocked')
    '0x8A150041' = @('Failed', $false, 'none', 'Package agreements not accepted (PACKAGE_AGREEMENTS_NOT_ACCEPTED).', 'Permanent')
    '0x8A150046' = @('Failed', $false, 'none', 'Source agreements not accepted (SOURCE_AGREEMENTS_NOT_ACCEPTED).', 'Permanent')
    '0x8A150105' = @('Failed', $false, 'none', 'Not enough disk space (INSTALL_DISK_FULL).', 'Resource')
    '0x8A150107' = @('Failed', $true, 'none', 'No network (INSTALL_NO_NETWORK).', 'Network')
    '0x8A150008' = @('Failed', $true, 'none', 'Download failed (DOWNLOAD_FAILED).', 'Download')
    '0x8A150045' = @('Failed', $true, 'none', 'The source could not be opened (SOURCE_OPEN_FAILED).', 'Source')
    '0x8A150101' = @('Failed', $true, 'none', 'The application is in use (INSTALL_PACKAGE_IN_USE).', 'Transient')
    '0x8A150102' = @('Failed', $true, 'none', 'Another installation is in progress (INSTALL_INSTALL_IN_PROGRESS).', 'Transient')
    '0x8A150103' = @('Failed', $true, 'none', 'A file is in use (INSTALL_FILE_IN_USE).', 'Transient')
    '0x8A150111' = @('Failed', $true, 'none', 'The application is in use (INSTALL_PACKAGE_IN_USE_BY_APPLICATION).', 'Transient')
    '0x8A150104' = @('Failed', $true, 'none', 'A dependency is missing (INSTALL_MISSING_DEPENDENCY).', 'Transient')
    '0x8A150110' = @('Failed', $true, 'none', 'Dependencies could not be installed (INSTALL_DEPENDENCIES).', 'Transient')
    '0x8A150106' = @('Failed', $true, 'none', 'Not enough memory (INSTALL_INSUFFICIENT_MEMORY).', 'Resource')
    # The package's own installer exited with an error; its exit code is taken from WinGet's output.
    '0x8A150006' = @('Failed', $true, 'none', 'The installer reported a failure (SHELLEXEC_INSTALL_FAILED).', 'Installer')
    # Engine 1.5.0: the package declares that its installer must not run elevated (for example
    # Spotify). It is run once more as the signed-in user without administrator rights.
    '0x8A150056' = @('Failed', $false, 'none', 'The installer refuses to run with administrator rights (INSTALLER_PROHIBITS_ELEVATION).', 'Elevation')
}

$script:Terminal = @('Succeeded', 'AlreadyInstalled', 'Skipped', 'SkippedByUser', 'RequiresInteraction', 'Failed', 'Unavailable', 'NotAttempted')

# ------------------------------------------------------------------------------------------------
# Small helpers (time, waiting, JSON) - kept as functions so tests can replace them.
# ------------------------------------------------------------------------------------------------

function Get-WdaNow { [DateTime]::UtcNow }

function Wait-Wda { param([int] $Seconds) if ($Seconds -gt 0) { Start-Sleep -Seconds $Seconds } }

function ConvertTo-WdaDate {
    param($Value)
    if ($Value -is [DateTime]) { return $Value.ToUniversalTime() }
    [DateTime]::Parse([string] $Value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
}

function Format-WdaHResult {
    param($Code)
    if ($null -eq $Code -or "$Code" -eq '') { return '' }
    '0x{0:X8}' -f ([int64] $Code -band [int64] 4294967295)
}

function ConvertTo-WdaHashtable {
    param($InputObject)
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        $h = @{}
        foreach ($k in $InputObject.Keys) { $h[$k] = ConvertTo-WdaHashtable $InputObject[$k] }
        return $h
    }
    if ($InputObject -is [System.Management.Automation.PSCustomObject]) {
        $h = @{}
        foreach ($p in $InputObject.PSObject.Properties) { $h[$p.Name] = ConvertTo-WdaHashtable $p.Value }
        return $h
    }
    if ($InputObject -is [System.Collections.IEnumerable] -and $InputObject -isnot [string]) {
        return , @($InputObject | ForEach-Object { ConvertTo-WdaHashtable $_ })
    }
    return $InputObject
}

<#
    Atomic write: the JSON goes to <Path>.tmp (written through to disk), then replaces <Path> in one
    file-system operation. -Backup keeps the replaced file as <Path>.bak (the last good copy), so a
    power loss can leave the old file, the new file or both, never a half-written one.
#>
function Write-WdaJson {
    param([string] $Path, $Value, [switch] $Backup)
    $json = $Value | ConvertTo-Json -Depth 12
    $tmp = "$Path.tmp"
    $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($json)
    $fs = New-Object System.IO.FileStream($tmp, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None, 4096, [System.IO.FileOptions]::WriteThrough)
    try { $fs.Write($bytes, 0, $bytes.Length); $fs.Flush($true) } finally { $fs.Dispose() }
    if (Test-Path -LiteralPath $Path) {
        try {
            [System.IO.File]::Replace($tmp, $Path, $(if ($Backup) { "$Path.bak" } else { $null }))
            return
        } catch {
            # Replace is unavailable on some file systems; fall back to copy-aside and move.
            if ($Backup) { Copy-Item -LiteralPath $Path -Destination "$Path.bak" -Force }
        }
    }
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Read-WdaJson {
    param([string] $Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    # UTF-8 explicitly: Get-Content would read a BOM-less file in the ANSI code page in PowerShell 5.1.
    ConvertTo-WdaHashtable ([System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json)
}

# ------------------------------------------------------------------------------------------------
# Configuration, paths, logging, status
# ------------------------------------------------------------------------------------------------

function Get-WdaConfig {
    param([string] $Path)
    if (-not $Path) { $Path = Join-Path $PSScriptRoot 'applications-config.json' }
    $raw = Read-WdaJson $Path
    if (-not $raw) { throw "Configuration file not found: $Path" }
    $defaults = @{
        dataRoot              = 'C:\ProgramData\WindowsDeploymentBuilder'
        taskPath              = '\WindowsDeploymentBuilder\'
        taskName              = 'Applications'
        mutexName             = 'Global\WindowsDeploymentBuilder-Applications'
        packagesFile          = 'winget-packages.json'
        restartPolicy         = 'whenRequired'
        registerAppInstaller  = $true
        onlineRepair          = $false
        minimumWinGetVersion  = '1.6.0'
        maxReboots            = 3
        maxAttemptsPerPackage = 2
        packageTimeoutMinutes = 30
        networkWaitMinutes    = 15
        maxRuntimeHours       = 4
        waitForUpdatesHours   = 8
        gatePollMinutes       = 50
        lockWaitMinutes       = 60
        maxErrors             = 5
        rebootWarningSeconds  = 60
        retryDelaySeconds     = 30
        # Engine 1.5.0: run an installer that refuses elevation once without it; one delayed retry
        # after a WinGet source refresh when the published installer hash does not match (the hash
        # check itself always applies).
        userContextFallback   = $true
        integrityRetryMinutes = 30
        # Engine 1.8.0: download-first pipeline (Get-WdaDownloadSettings clamps every value).
        downloadFirst         = @{ enabled = $true; prefetchDuringUpdates = $true; installFromCache = $true; concurrentDownloads = 3; maxCacheGB = 20; reserveFreeGB = 15; downloadTimeoutMinutes = 30 }
        packages              = @()
        unresolved            = @()
        additionalSoftware    = @()
        manual                = @()
        deselected            = @()
        # Engine 1.12.0: installers downloaded ahead for the security stage (never installed by this run).
        prefetchOnly          = @()
        coordination          = @{ policy = 'updatesFirst'; windowsUpdate = @{ enabled = $false } }
    }
    foreach ($k in @($defaults.Keys)) { if (-not $raw.ContainsKey($k) -or $null -eq $raw[$k]) { $raw[$k] = $defaults[$k] } }
    foreach ($k in 'packages', 'unresolved', 'additionalSoftware', 'manual', 'deselected', 'prefetchOnly') { $raw[$k] = @($raw[$k] | Where-Object { $_ }) }
    # Engine 1.9.0: where the engine keeps its state and which task runs it are data too, so they are
    # validated: a local folder only (never a network share or a path with ..), plain task names.
    Assert-WdaConfigLocation $raw
    $raw.configDirectory = Split-Path -Parent ([IO.Path]::GetFullPath($Path))
    return $raw
}

$script:LocalFolder = '^[A-Za-z]:\\[A-Za-z0-9 ._()+-]{1,100}(\\[A-Za-z0-9 ._()+-]{1,100}){0,12}$'

<# Throws when the configured data folder or task is not a plain local folder / task name. #>
function Assert-WdaConfigLocation {
    param([hashtable] $Config)
    $root = [string] $Config['dataRoot']
    if ($root -cnotmatch $script:LocalFolder -or $root -match '(^|\\)\.\.?(\\|$)') { throw "The configured data folder is not a plain local folder; the configuration is refused." }
    if ([string] $Config['taskPath'] -cnotmatch '^\\[A-Za-z][A-Za-z0-9]{0,40}\\$' -or [string] $Config['taskName'] -cnotmatch '^[A-Za-z][A-Za-z0-9]{0,40}$') { throw 'The configured task name is not a plain name; the configuration is refused.' }
}

function Get-WdaPaths {
    param([hashtable] $Config)
    $root = Join-Path $Config.dataRoot 'Applications'
    @{
        Root        = $root
        Logs        = Join-Path $root 'logs'
        Log         = Join-Path (Join-Path $root 'logs') 'engine.log'
        PackageLogs = Join-Path (Join-Path $root 'logs') 'packages'
        State       = Join-Path $root 'state.json'
        Status      = Join-Path $root 'status.json'
        Result      = Join-Path $root 'result.json'
        # Engine 1.9.0: the installation audit (what WinGet resolved, downloaded, verified and installed).
        Audit       = Join-Path $root 'audit.json'
        AuditText   = Join-Path $root 'audit.txt'
        FollowUp    = Join-Path $root 'follow-up.txt'
        Installers  = Join-Path $root 'installers'
        # Engine 1.8.0: verified downloads of packages still to install (one folder per package).
        Cache       = Join-Path $root 'cache'
        Offline     = Join-Path $root 'offline'
        MarkerDir   = Join-Path $Config.dataRoot 'state'
        Marker      = Join-Path (Join-Path $Config.dataRoot 'state') 'applications.done'
        # Phase 6: the structured restoration result (for people and the later health check) and the staged settings backup.
        Restoration = Join-Path $root 'restoration.json'
        Backup      = Join-Path $Config.dataRoot 'Backup'
    }
}

function Write-WdaLog {
    param([string] $Message, [ValidateSet('INFO', 'WARN', 'ERROR')] [string] $Level = 'INFO')
    $line = '{0}  {1,-5}  {2}' -f (Get-WdaNow).ToString('yyyy-MM-dd HH:mm:ss'), $Level, $Message
    Write-Verbose $line
    if (-not $script:LogFile) { return }
    for ($i = 0; $i -lt 3; $i++) {
        try { [System.IO.File]::AppendAllText($script:LogFile, $line + "`r`n"); return }
        catch { Start-Sleep -Milliseconds 200 }
    }
}

function Limit-WdaLogSize {
    param([string] $Path, [int64] $MaxBytes = 5MB)
    if ((Test-Path -LiteralPath $Path) -and (Get-Item -LiteralPath $Path).Length -gt $MaxBytes) {
        Move-Item -LiteralPath $Path -Destination "$Path.1" -Force
    }
}

<#
    Engine 1.7.0: every application in exactly one group, so the counts always add up (operations
    that restore settings are not applications and are left out):
      installed          installed and verified
      installing         the installer is running now
      pending            not started yet, or waiting before a retry
      waitingDependency  waiting for another stage or package (waitingFor)
      pendingRestart     installed, takes effect after a restart or sign-in
      unverified         the installer reported success; verification is pending or did not confirm it
      skipped            deselected or not applicable
      failed             failed or not available
      needsPerson        needs a person (manual or interactive installer)
#>
function Get-WdaBreakdown {
    param([hashtable] $State)
    $b = [ordered]@{ total = 0; installed = 0; installing = 0; pending = 0; waitingDependency = 0; pendingRestart = 0; unverified = 0; skipped = 0; failed = 0; needsPerson = 0; notAttempted = 0; downloading = 0; downloaded = 0 }
    if (-not $State -or -not $State.ContainsKey('packages') -or -not $State.packages) { return $b }
    foreach ($e in @($State.packages.Values)) {
        if ($e -isnot [System.Collections.IDictionary]) { continue }
        if ([string] $e['operationId'] -like 'settings:*') { continue }
        $b.total++
        $st = [string] $e['status']
        if ($st -eq 'Installing') { $b.installing++ }
        elseif ($st -in 'Skipped', 'SkippedByUser') { $b.skipped++ }
        elseif ($st -in 'Failed', 'Unavailable') { $b.failed++ }
        elseif ($st -eq 'RequiresInteraction') { $b.needsPerson++ }
        elseif ($st -eq 'NotAttempted') { $b.notAttempted++ }
        elseif ($st -eq 'RequiresRestart') { $b.pendingRestart++ }
        elseif ($st -in 'Succeeded', 'AlreadyInstalled') {
            $out = Get-WdaOutcome $e
            if ($out -eq 'InstalledVerified') { $b.installed++ }
            elseif ($out -eq 'RestartOrSignInRequired') { $b.pendingRestart++ }
            else { $b.unverified++ }
        }
        elseif ($e.Contains('waitingFor') -and $e['waitingFor']) { $b.waitingDependency++ }
        else { $b.pending++ }
        # Engine 1.8.0: download state of the packages still to install (a pending package can be both).
        if ($e['download'] -is [System.Collections.IDictionary] -and $st -in 'Pending', 'NotAttempted') {
            if ($e['download']['status'] -eq 'Downloading') { $b.downloading++ } elseif ($e['download']['status'] -eq 'Verified') { $b.downloaded++ }
        }
    }
    return $b
}

<#
    Engine 1.7.0: while an installer runs, the status file gets a heartbeat every minute (the engine
    is alive and waiting for that installer), so the monitor can tell a slow installer from a stopped
    engine. Never throws.
#>
function Update-WdaHeartbeat {
    if (-not $script:StatusFile -or -not $script:WdaLastStatus) { return }
    try {
        $script:WdaLastStatus.heartbeatUtc = (Get-WdaNow).ToString('o')
        Write-WdaJson $script:StatusFile $script:WdaLastStatus
    } catch { }
}

function Set-WdaStatus {
    param([string] $Phase, [string] $Detail = '', [hashtable] $State)
    if (-not $script:StatusFile) { return }
    $o = [ordered]@{
        phase      = $Phase
        detail     = $Detail
        updatedUtc = (Get-WdaNow).ToString('o')
        computer   = $env:COMPUTERNAME
        version    = $script:EngineVersion
    }
    if ($State) {
        $o.starts = $State.starts
        $o.reboots = $State.reboots
        $o.done = @($State.packages.Values | Where-Object { $_.status -in $script:Terminal }).Count
        $o.total = @($State.packages.Values).Count
        # Engine 1.4.0: counts and the last failure for the progress window and the LAN monitor.
        # Engine 1.6.0: installed = verified installations only.
        $o.installed = @($State.packages.Values | Where-Object { $_.status -in 'Succeeded', 'AlreadyInstalled' -and (Get-WdaOutcome $_) -eq 'InstalledVerified' }).Count
        $o.verificationPending = @($State.packages.Values | Where-Object { $_.status -in 'Succeeded', 'AlreadyInstalled' -and (Get-WdaOutcome $_) -in 'InstallerSucceededVerificationPending', 'RestartOrSignInRequired' }).Count
        $o.failed = @($State.packages.Values | Where-Object { $_.status -in 'Failed', 'Unavailable' }).Count
        $o.needsPerson = @($State.packages.Values | Where-Object { $_.status -eq 'RequiresInteraction' }).Count
        $o.selected = @($State.packages.Values | Where-Object { $_.status -ne 'SkippedByUser' }).Count
        # Engine 1.8.0: not attempted because of the runtime limit (never counted as failed), the download/installation pipeline and the runtime budget.
        $o.notAttempted = @($State.packages.Values | Where-Object { $_.status -eq 'NotAttempted' }).Count
        $o.pipeline = Get-WdaPipeline $State
        if ($State['runtime'] -is [System.Collections.IDictionary]) { $o.runtime = Get-WdaRuntimeSummary $State }
        if ($State.ContainsKey('lastFailure') -and $State.lastFailure) { $o.lastFailure = $State.lastFailure }
    }
    if ($State) { $o.breakdown = Get-WdaBreakdown $State }
    # Engine 1.11.0 (contracts 3): the package worked on, counts, downloads, progress and heartbeat times.
    $o.heartbeatUtc = $o.updatedUtc
    if ($State) {
        $t = Get-WdaTelemetry $State
        $o.counts = $t.counts
        $o.downloads = $t.downloads
        $o.lastProgressUtc = $t.lastProgressUtc
        $o.stageElapsedSeconds = $t.stageElapsedSeconds
    }
    $o.currentPackage = $(if ($script:WdaCurrentPackage) { $script:WdaCurrentPackage } else { $null })
    if ($Phase -eq 'Installing' -and $Detail) {
        $o.current = $Detail
        # Engine 1.7.0: when this installer started, and its time limit (the engine stops it then).
        if ($script:WdaCurrent -and $script:WdaCurrent.name -eq $Detail) { $o.currentStartedUtc = $script:WdaCurrent.startedUtc; $o.currentTimeoutUtc = $script:WdaCurrent.timeoutUtc }
        $o.workerPid = $PID
        $o.heartbeatUtc = $o.updatedUtc
    }
    # Engine 1.8.0: when this phase began (unchanged while it stays the same), for the progress window.
    if ($script:WdaStatusPhase -ne $Phase -or -not $script:WdaPhaseSince) { $script:WdaPhaseSince = $o.updatedUtc }
    $script:WdaStatusPhase = $Phase; $script:WdaStatusDetail = $Detail
    $o.phaseSinceUtc = $script:WdaPhaseSince
    $o.progress = 'unavailable'
    $script:WdaLastStatus = $(if ($Phase -eq 'Installing' -and $Detail) { $o } else { $null })
    try { Write-WdaJson $script:StatusFile $o } catch { Write-WdaLog "Could not write status: $($_.Exception.Message)" 'WARN' }
}

<#
    Engine 1.11.0: status.json telemetry (contracts 3). counts: processed (terminal), verified
    (installed with evidence), failed (failed or unavailable), unverified (reported success without
    evidence yet), pending (not finished). downloads: running and verified cached installers.
#>
function Get-WdaTelemetry {
    param([hashtable] $State)
    $c = [ordered]@{ processed = 0; verified = 0; failed = 0; unverified = 0; pending = 0 }
    $active = 0; $cached = 0
    foreach ($e in @($State.packages.Values)) {
        if ($e -isnot [System.Collections.IDictionary] -or [string] $e['status'] -eq 'SkippedByUser') { continue }
        $st = [string] $e['status']
        $out = Get-WdaOutcome $e
        if ($st -in $script:Terminal) { $c.processed++ } else { $c.pending++ }
        if ($out -eq 'InstalledVerified') { $c.verified++ }
        elseif ($st -in 'Failed', 'Unavailable') { $c.failed++ }
        elseif ($out -in 'InstallerSucceededVerificationPending', 'InstallerSucceededVerificationFailed') { $c.unverified++ }
        if ($e['download'] -is [System.Collections.IDictionary]) {
            if ([string] $e['download']['status'] -eq 'Downloading') { $active++ }
            elseif ([string] $e['download']['status'] -eq 'Verified' -and $st -in 'Pending', 'NotAttempted', 'Installing') { $cached++ }
        }
    }
    $start = [string] $(if ($State['originalStartUtc']) { $State['originalStartUtc'] } else { $State['firstStartUtc'] })
    $elapsed = $null
    if ($start) { try { $elapsed = [Math]::Round([Math]::Max(0.0, ((Get-WdaNow) - (ConvertTo-WdaDate $start)).TotalSeconds), 0) } catch { } }
    if (-not $script:WdaLastProgressUtc -and $State['lastProgressUtc']) { $script:WdaLastProgressUtc = [string] $State['lastProgressUtc'] }
    if ($script:WdaLastProgressUtc) { $State.lastProgressUtc = $script:WdaLastProgressUtc }
    @{ counts = $c; downloads = [ordered]@{ active = $active; verifiedCached = $cached }; lastProgressUtc = $(if ($script:WdaLastProgressUtc) { $script:WdaLastProgressUtc } else { $null }); stageElapsedSeconds = $elapsed }
}

<# Engine 1.11.0: the package the engine works on now (status.json currentPackage), or $null to clear it. #>
function Set-WdaCurrentPackage {
    param($P, [string] $Operation = '')
    if (-not $P) { $script:WdaCurrentPackage = $null; return }
    $script:WdaCurrentPackage = [ordered]@{ id = [string] $P.key; name = [string] $P.name; iconId = [string] $P['iconId']; tier = $(if ($P.ContainsKey('tier')) { $P['tier'] } else { 2 }); operation = $Operation; startedUtc = (Get-WdaNow).ToString('o') }
}

<# Engine 1.11.0: adds seconds to one timing field of a package (timing.<name>, rounded to 0.1 s). #>
function Add-WdaTime {
    param([hashtable] $Entry, [string] $Name, [double] $Seconds)
    if ($Entry['timing'] -isnot [System.Collections.IDictionary]) { $Entry['timing'] = @{} }
    $Entry.timing[$Name] = [Math]::Round([double] $Entry.timing[$Name] + [Math]::Max(0.0, $Seconds), 1)
}

function Write-WdaEvent {
    param([int] $EventId, [string] $Message, [ValidateSet('Information', 'Warning', 'Error')] [string] $EntryType = 'Information')
    try {
        if (-not [System.Diagnostics.EventLog]::SourceExists($script:EventSource)) {
            New-EventLog -LogName Application -Source $script:EventSource
        }
        Write-EventLog -LogName Application -Source $script:EventSource -EventId $EventId -EntryType $EntryType -Message $Message
    } catch {
        Write-WdaLog "Could not write event $EventId to the Application log: $($_.Exception.Message)" 'WARN'
    }
}

# ------------------------------------------------------------------------------------------------
# State
# ------------------------------------------------------------------------------------------------

function New-WdaState {
    @{
        version          = $script:StateVersion
        firstStartUtc    = $null
        installStartUtc  = $null
        starts           = 0
        reboots          = 0
        errors           = 0
        offlineStarts    = 0
        everOnline       = $false
        prepared         = $false
        restartForPending = $false
        bootstrap        = $null
        packages         = @{}
        additional       = @{}
        # Phase 6: settings restore operations (settings:<adapter>) and the staged backup.
        settings         = @{}
        backup           = $null
        final            = $null
        # Phase 5: technician recoveries (Retry mode) and where this state came from.
        recoveries       = @()
        recoveredFrom    = ''
        originalStartUtc = $null
        halted           = ''
        # Engine 1.6.0: re-verification after the stage finished (starts, since).
        reverify         = $null
        # Engine 1.8.0: active-work runtime accounting (Get-WdaRuntimeState) and why downloads are paused.
        runtime          = $null
        downloadBlocked  = ''
    }
}

$script:PackageStatuses = @('Pending', 'Installing', 'Succeeded', 'AlreadyInstalled', 'Skipped', 'SkippedByUser', 'RequiresInteraction', 'RequiresRestart', 'Failed', 'Unavailable', 'NotAttempted')

<# Fields every entry has since state version 2; older entries get them without changing status. #>
function Add-WdaEntryFields {
    param([hashtable] $Entry, [string] $Kind = 'app')
    $id = $(if ($Kind -eq 'additional') { "additional:$($Entry['id'])" } elseif ($Kind -eq 'settings') { "settings:$($Entry['id'])" } else { "app:$($Entry['key'])" })
    $defaults = @{ operationId = $id; failureClass = ''; retryable = $false; nextAttemptUtc = $null; waitingFor = ''; detection = ''
                   history = @(); networkDeferrals = 0; manualRetries = 0; totalAttempts = [int] $Entry['attempts']; interrupted = $false; restart = ''; restartBoot = '' }
    foreach ($k in @($defaults.Keys)) { if (-not $Entry.ContainsKey($k)) { $Entry[$k] = $defaults[$k] } }
    if ($null -eq $Entry.history) { $Entry.history = @() }
    $Entry.history = @($Entry.history | Where-Object { $_ -is [hashtable] })
    if ($Kind -eq 'settings') { return }
    # Engine 1.6.0: verification. Entries written by earlier engines get it from their detection,
    # so a resumed run neither forgets what winget list confirmed nor turns an unconfirmed success green.
    if (-not $Entry.ContainsKey('verification') -or [string] $Entry['verification'] -notin $script:VerificationStates) {
        $det = [string] $Entry['detection']
        $Entry.verification = $(if ($Kind -eq 'app' -and [string] $Entry['status'] -in 'Succeeded', 'AlreadyInstalled') {
            if ($det -eq 'Installed' -or ($det -eq '' -and $Entry['status'] -eq 'AlreadyInstalled')) { 'Verified' } elseif ($det -eq 'Unconfirmed') { 'Failed' } else { 'Pending' }
        } elseif ($Kind -eq 'app' -and [string] $Entry['status'] -eq 'RequiresRestart' -and $det -eq 'InstalledRequiresRestart') { 'Pending' } else { 'NotApplicable' })
        $Entry.verificationWait = $(if ($Entry.verification -eq 'Pending') { $(if ($det -eq 'InstalledRequiresRestart') { 'restart' } else { 'check' }) } else { '' })
    }
    foreach ($k in 'verificationNote', 'verificationWait', 'outcome', 'installedVersion') { if (-not $Entry.ContainsKey($k) -or $null -eq $Entry[$k]) { $Entry[$k] = '' } }
    if (-not $Entry.ContainsKey('verificationEvidence') -or $null -eq $Entry['verificationEvidence']) { $Entry.verificationEvidence = @() }
    $Entry.verificationEvidence = @($Entry.verificationEvidence | Where-Object { $_ -is [hashtable] })
    if (-not $Entry.ContainsKey('verifiedUtc')) { $Entry.verifiedUtc = $null }
}

<#
    Accepts a state only if its shape is sane: a version this engine understands, entry maps whose
    keys match their entries, known statuses and numeric attempt counts. Anything else is treated as
    corrupt (and never as "nothing installed yet", see Read-WdaState). Returns a reason or $null.
#>
function Test-WdaStateShape {
    param($S)
    if ($S -isnot [hashtable]) { return 'not an object' }
    if (-not $S.ContainsKey('version') -or "$($S.version)" -notmatch '^\d{1,3}$' -or [int] $S.version -lt 1 -or [int] $S.version -gt $script:StateVersion) { return "unsupported state version '$(if ($S.ContainsKey('version')) { $S.version })'" }
    foreach ($map in 'packages', 'additional', 'settings') {
        if (-not $S.ContainsKey($map) -or $null -eq $S[$map]) { continue }
        if ($S[$map] -isnot [hashtable]) { return "$map is not a map" }
        foreach ($k in @($S[$map].Keys)) {
            $e = $S[$map][$k]
            if ($e -isnot [hashtable]) { return "entry $k is not an object" }
            $own = $(if ($map -eq 'packages') { [string] $e['key'] } else { [string] $e['id'] })
            if ($own -ne $k) { return "entry $k does not match its key" }
            if ([string] $e['status'] -notin $script:PackageStatuses) { return "entry $k has an unknown status '$($e['status'])'" }
            if ("$($e['attempts'])" -notmatch '^\d{1,4}$') { return "entry $k has an invalid attempt count" }
        }
    }
    if ($S.ContainsKey('final') -and $S.final -and [string] $S.final -notin 'Succeeded', 'CompletedWithFollowUp', 'CompletedWithFailures', 'Failed', 'Offline') { return "unknown final status '$($S.final)'" }
    return $null
}

<#
    Reads the state. A missing file is a first start. An unreadable or malformed file is kept aside
    (state.json.corrupt) and the last good copy (state.json.bak, written by every save) is used
    instead; only when that is unusable too does the engine start over, and then every package is
    checked with "winget list" before anything is installed, so nothing completed is repeated.
    Version 1 states are upgraded in place without changing any status (completed work stays done).
#>
function Read-WdaState {
    param([hashtable] $Paths)
    $fresh = New-WdaState
    $s = $null
    $from = ''
    foreach ($candidate in @($Paths.State, "$($Paths.State).bak")) {
        if (-not (Test-Path -LiteralPath $candidate)) { continue }
        $reason = $null
        try { $s = Read-WdaJson $candidate; $reason = Test-WdaStateShape $s } catch { $reason = $_.Exception.Message }
        if (-not $reason) { if ($candidate -ne $Paths.State) { $from = 'backup' }; break }
        Write-WdaLog "State file $(Split-Path -Leaf $candidate) is unusable ($reason); keeping a copy." 'WARN'
        Copy-Item -LiteralPath $candidate -Destination "$candidate.corrupt" -Force -ErrorAction SilentlyContinue
        $s = $null
        $from = 'rebuilt'
    }
    if (-not $s) {
        if ($from) { $fresh.recoveredFrom = $from; Write-WdaLog 'Starting with a new state; every package is checked with winget list before any installation.' 'WARN' }
        return $fresh
    }
    if ($from) { $s.recoveredFrom = $from; Write-WdaLog 'Recovered the state from its last good copy (state.json.bak).' 'WARN' }
    foreach ($k in @($fresh.Keys)) { if (-not $s.ContainsKey($k)) { $s[$k] = $fresh[$k] } }
    if ($null -eq $s.packages) { $s.packages = @{} }
    if ($null -eq $s.additional) { $s.additional = @{} }
    if ($null -eq $s.settings) { $s.settings = @{} }
    if ($null -eq $s.recoveries) { $s.recoveries = @() }
    foreach ($e in @($s.packages.Values)) { Add-WdaEntryFields $e 'app' }
    foreach ($e in @($s.additional.Values)) { Add-WdaEntryFields $e 'additional' }
    foreach ($e in @($s.settings.Values)) { Add-WdaEntryFields $e 'settings' }
    $s.version = $script:StateVersion
    return $s
}

function Save-WdaState {
    param([hashtable] $State, [hashtable] $Paths)
    # Engine 1.6.0: the outcome is derived from status and verification, so it can never disagree with them.
    foreach ($e in @($State.packages.Values) + @($State.additional.Values)) { if ($e -is [hashtable] -and $e.ContainsKey('operationId')) { $e.outcome = Get-WdaOutcome $e } }
    # Engine 1.8.0: the used runtime is folded in at every save, so a crash or restart loses at most the time since the last save.
    if ($State['runtime'] -is [System.Collections.IDictionary] -and $State.runtime['segmentUtc']) { [void] (Update-WdaRuntimeClock $State) }
    Write-WdaJson $Paths.State $State -Backup
    Write-WdaAudit $State $Paths
}

# ------------------------------------------------------------------------------------------------
# Engine 1.9.0: installation audit (audit.json, schema docs/deployment-transparency/audit-schema.md,
# and audit.txt). Built from allowlisted state fields only, so nothing else (no secret, no command
# output, no user profile path) can reach it; text passes Protect-WdaText. Planned information
# (the configuration) and observations (what WinGet downloaded and installed) are kept apart.
# ------------------------------------------------------------------------------------------------

<# Where an application stands, in the words the progress views use. #>
function Get-WdaPhase {
    param([hashtable] $E)
    $st = [string] $E['status']; $v = [string] $E['verification']
    $d = $(if ($E['download'] -is [System.Collections.IDictionary]) { $E['download'] } else { @{} })
    switch ($st) {
        { $_ -in 'Succeeded', 'AlreadyInstalled' } { if ($v -eq 'Verified' -or $v -eq 'NotApplicable') { return 'Installed and verified' } elseif ($v -eq 'Failed') { return 'Verification failed' } else { return 'Verification pending' } }
        'RequiresRestart' { return 'Restart required' }
        { $_ -in 'Failed', 'Unavailable' } { return 'Failed' }
        'RequiresInteraction' { return 'Requires attention' }
        'NotAttempted' { return 'Not attempted' }
        { $_ -in 'SkippedByUser', 'Skipped' } { return 'Skipped' }
        'Installing' { return 'Installing' }
    }
    switch ([string] $d['status']) {
        'Downloading' { return 'Downloading' }
        'Verified' { return 'Hash verified, waiting for installation' }
        { $_ -in 'Failed', 'NotApplicable', 'Removed' } { return 'Waiting for installation' }
    }
    return 'Download not started'
}

function Get-WdaAuditEvents {
    param([hashtable] $E)
    @(@($E['events']) | Where-Object { $_ -is [System.Collections.IDictionary] } | ForEach-Object { [ordered]@{ atUtc = [string] $_['atUtc']; text = Protect-WdaText $_['text'] 300 } })
}

<# The audit document (an ordered map; the same data audit.txt shows). #>
function Get-WdaAudit {
    param([hashtable] $State, [hashtable] $Paths)
    $pk = @(@($State.packages.Values) | Where-Object { $_ -is [hashtable] -and [string] $_['status'] -ne 'SkippedByUser' } | Sort-Object { [string] $_['updatedUtc'] })
    # The engine's own release verification, as the orchestrator recorded it before starting it.
    $ver = $null
    try {
        $ds = Read-WdaJson (Join-Path $Paths.MarkerDir 'deployment.json')
        if ($ds -is [hashtable] -and $ds['stages'] -is [hashtable] -and $ds.stages['applications'] -is [hashtable] -and $ds.stages.applications['engineVerification'] -is [hashtable]) {
            $x = $ds.stages.applications.engineVerification
            $ver = [ordered]@{ status = Protect-WdaText $x['status'] 40; message = Protect-WdaText $x['message'] 400; releaseTag = Protect-WdaText $x['releaseTag'] 60; keyFingerprint = Protect-WdaText $x['keyFingerprint'] 80; atUtc = [string] $x['atUtc'] }
        }
    } catch { }
    $packages = @(foreach ($e in $pk) {
        $d = $(if ($e['download'] -is [System.Collections.IDictionary]) { $e['download'] } else { @{} })
        $sig = $(if ($d['signature'] -is [System.Collections.IDictionary]) { $d['signature'] } else { $null })
        $downloaded = [string] $d['status'] -in 'Verified', 'Removed' -or [string] $d['hashStatus']
        [ordered]@{
            key = Protect-WdaText $e['key'] 160; name = Protect-WdaText $e['name'] 120; publisher = Protect-WdaText $e['publisher'] 120
            packageIdentifier = Protect-WdaText $e['packageIdentifier'] 130; source = Protect-WdaText $e['source'] 20
            planned = [ordered]@{ version = $(if ([string] $e['requestedVersion']) { Protect-WdaText $e['requestedVersion'] 64 } else { 'latest' }); scope = Protect-WdaText $e['scope'] 10; method = Protect-WdaText $e['plannedMethod'] 20 }
            status = [string] $e['status']; phase = Get-WdaPhase $e; verification = [string] $e['verification']
            resolvedVersion = Protect-WdaText $(if ([string] $e['installedVersion']) { $e['installedVersion'] } else { $d['version'] }) 64
            installMethod = Protect-WdaText $e['installMethod'] 20; attempts = [int] $e['attempts']; exitCode = Protect-WdaText $e['exitCode'] 20
            message = Protect-WdaText $e['message'] 400; waitingReason = Protect-WdaText $(if ([string] $e['waitingFor']) { $e['waitingFor'] } else { $e['verificationWait'] }) 200
            download = [ordered]@{
                status = [string] $d['status']; recorded = [bool] $downloaded
                installerUrl = [string] $d['installerUrl']; fileName = Protect-WdaText $d['fileName'] 160
                cacheFile = $(if ([string] $d['installer']) { Protect-WdaText (Split-Path -Leaf ([string] $d['installer'])) 160 } else { '' })
                bytes = $(if ($d['bytes']) { [int64] $d['bytes'] } else { $null })
                expectedSha256 = $(if ([string] $d['expectedSha256'] -match '^[0-9A-F]{64}$') { [string] $d['expectedSha256'] } else { '' })
                actualSha256 = $(if ([string] $d['actualSha256'] -match '^[0-9A-F]{64}$') { [string] $d['actualSha256'] } elseif ([string] $d['sha256'] -match '^[0-9A-F]{64}$') { [string] $d['sha256'] } else { '' })
                hashStatus = $(if ([string] $d['hashStatus']) { [string] $d['hashStatus'] } elseif ([string] $d['status'] -in 'Verified', 'Removed') { 'Verified' } else { '' })
                signature = $(if ($sig) { [ordered]@{ status = Protect-WdaText $sig['status'] 30; signer = Protect-WdaText $sig['signer'] 120 } } else { $null })
                startedUtc = [string] $d['startedUtc']; endedUtc = [string] $d['endUtc']; seconds = $(if ($null -ne $d['seconds']) { [double] $d['seconds'] } else { $null })
            }
            install = [ordered]@{ startedUtc = [string] $e['installStartedUtc']; endedUtc = [string] $e['installEndedUtc']; seconds = $(if ($null -ne $e['installSeconds']) { [double] $e['installSeconds'] } else { $null }) }
            events = @(Get-WdaAuditEvents $e)
        }
    })
    $additional = @(foreach ($e in @($State.additional.Values | Where-Object { $_ -is [hashtable] })) {
        [ordered]@{ id = Protect-WdaText $e['id'] 64; name = Protect-WdaText $e['name'] 120; status = [string] $e['status']; message = Protect-WdaText $e['message'] 400; events = @(Get-WdaAuditEvents $e) }
    })
    $count = { param([string[]] $Phases) @($packages | Where-Object { $_.phase -in $Phases }).Count }
    [ordered]@{
        format = $script:AuditFormat; schemaVersion = $script:AuditSchemaVersion; generatedUtc = (Get-WdaNow).ToString('o')
        engine = [ordered]@{ component = 'application-engine'; version = $script:EngineVersion; verification = $ver }
        summary = [ordered]@{
            total = $packages.Count; installedAndVerified = (& $count @('Installed and verified')); installing = (& $count @('Installing'))
            failed = (& $count @('Failed', 'Verification failed')); attention = (& $count @('Requires attention', 'Restart required', 'Verification pending'))
            notAttempted = (& $count @('Not attempted')); skipped = (& $count @('Skipped'))
            waiting = (& $count @('Download not started', 'Downloading', 'Hash verified, waiting for installation', 'Waiting for installation'))
            current = $(if ($script:WdaCurrent -is [hashtable]) { Protect-WdaText $script:WdaCurrent['name'] 120 } else { '' })
        }
        packages = $packages
        additionalSoftware = $additional
        notes = @(
            'planned: what the deployment configuration asked for. Everything else was observed on this computer.',
            "download: recorded for applications WDB downloaded first with 'winget download'; the URL and the expected SHA-256 come from WinGet's manifest, the actual SHA-256 from the downloaded file. Applications WinGet downloaded during the installation itself are checked by WinGet; WDB records no URL or hash for them.",
            'signature: the publisher signature of exe and msi installers, recorded for information. Many legitimate installers are unsigned; the SHA-256 check is the integrity gate.'
        )
    }
}

<# The audit as plain text (audit.txt). #>
function Format-WdaAuditText {
    param($Audit)
    $time = { param([string] $Utc) $t = ConvertTo-WdaDate $Utc; if ($t) { $t.ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss') } else { '' } }
    $l = New-Object System.Collections.Generic.List[string]
    $s = $Audit.summary
    $l.Add('Windows Deployment Builder - application installation report')
    $l.Add('=============================================================')
    $l.Add("Generated        : $(& $time $Audit.generatedUtc)")
    $ev = $Audit.engine.verification
    $l.Add("Application engine: $($Audit.engine.version)$(if ($ev) { " - verification $($ev.status): $($ev.message)" } else { ' - release verification not recorded' })")
    $l.Add("Applications     : $($s.total); installed and verified $($s.installedAndVerified), failed $($s.failed), installing $($s.installing), waiting $($s.waiting), need attention $($s.attention), not attempted $($s.notAttempted), skipped $($s.skipped)")
    if ($s.current) { $l.Add("Installing now   : $($s.current)") }
    $l.Add('')
    $i = 0
    foreach ($p in @($Audit.packages)) {
        $i++
        $d = $p.download
        $l.Add("[$i/$($s.total)] $($p.name)")
        $l.Add("  Package        : $($p.source) $($p.packageIdentifier)$(if ($p.publisher) { " (publisher $($p.publisher))" })")
        $l.Add("  Planned        : version $($p.planned.version)$(if ($p.planned.scope) { ", scope $($p.planned.scope)" })")
        $l.Add("  Status         : $($p.phase)$(if ($p.resolvedVersion) { ", version $($p.resolvedVersion)" })$(if ($p.attempts) { ", attempts $($p.attempts)" })$(if ($p.exitCode) { ", code $($p.exitCode)" })")
        if ($p.waitingReason) { $l.Add("  Waiting for    : $($p.waitingReason)") }
        if ($d.recorded) {
            $l.Add("  Installer URL  : $(if ($d.installerUrl) { $d.installerUrl } else { 'not stated in the manifest' })")
            $l.Add("  File           : $($d.fileName)$(if ($d.bytes) { " ($([Math]::Round([double] $d.bytes / 1MB, 1)) MB)" })$(if ($d.cacheFile) { ", cached as $($d.cacheFile)" })")
            $l.Add("  SHA-256        : $($d.hashStatus); expected $(if ($d.expectedSha256) { $d.expectedSha256 } else { 'not recorded' }), actual $(if ($d.actualSha256) { $d.actualSha256 } else { 'not recorded' })")
            if ($d.signature) { $l.Add("  Signature      : $($d.signature.status)$(if ($d.signature.signer) { " ($($d.signature.signer))" })") }
        } elseif ($p.phase -notin 'Skipped', 'Download not started') {
            $l.Add('  Installer      : downloaded by WinGet during the installation (WinGet checked its hash; WDB recorded no URL or hash)')
        }
        if ($p.installMethod) { $l.Add("  Method         : $(if ($p.installMethod -eq 'cache') { 'winget install with the verified download' } else { 'winget install (WinGet downloaded the installer)' })") }
        if ($null -ne $d.seconds -or $null -ne $p.install.seconds) { $l.Add("  Timing         : $(if ($null -ne $d.seconds) { "download $($d.seconds) s" })$(if ($null -ne $d.seconds -and $null -ne $p.install.seconds) { ', ' })$(if ($null -ne $p.install.seconds) { "installation $($p.install.seconds) s" })") }
        if ($p.message) { $l.Add("  Message        : $($p.message)") }
        foreach ($x in @($p.events)) { $l.Add("    $(& $time $x.atUtc)  $($x.text)") }
        $l.Add('')
    }
    foreach ($a in @($Audit.additionalSoftware)) { $l.Add("Additional software: $($a.name) - $($a.status). $($a.message)") }
    $l.Add('')
    foreach ($n in @($Audit.notes)) { $l.Add("Note: $n") }
    return ($l -join "`r`n") + "`r`n"
}

<# Writes audit.json and audit.txt when something changed (at most every 15 s; about 0.5 s for 160 applications), or now with -Force. #>
function Write-WdaAudit {
    param([hashtable] $State, [hashtable] $Paths, [switch] $Force)
    if (-not $Paths.ContainsKey('Audit')) { return }
    if (-not $Force -and (-not $script:WdaAuditDirty -or ((Get-WdaNow) - $script:WdaAuditAt).TotalSeconds -lt $script:WdaAuditIntervalSeconds)) { return }
    try {
        $a = Get-WdaAudit $State $Paths
        Write-WdaJson $Paths.Audit $a
        $tmp = "$($Paths.AuditText).tmp"
        [IO.File]::WriteAllText($tmp, (Format-WdaAuditText $a), (New-Object System.Text.UTF8Encoding $true))
        Move-Item -LiteralPath $tmp -Destination $Paths.AuditText -Force
        $script:WdaAuditDirty = $false
        $script:WdaAuditAt = Get-WdaNow
    } catch { Write-WdaLog "The installation audit could not be written: $($_.Exception.Message)" 'WARN' }
}

# ------------------------------------------------------------------------------------------------
# Package queue. The native WinGet package list is the package specification; applications-config
# adds order and metadata. Every identifier is validated again here (defence in depth).
# ------------------------------------------------------------------------------------------------

function Get-WdaKey { param([string] $Source, [string] $Id) "$($Source.ToLowerInvariant()):$($Id.ToLowerInvariant())" }

function Test-WdaPackageSpec {
    param([hashtable] $P)
    if ($P.ContainsKey('invalid') -and $P['invalid']) { return [string] $P['invalid'] }
    $source = [string] $P.source
    $id = [string] $P.packageIdentifier
    if ($source -eq 'winget') { if ($id -cnotmatch $script:WingetId) { return "Invalid winget identifier '$id'." } }
    elseif ($source -eq 'msstore') { if ($id -cnotmatch $script:StoreId) { return "Invalid Microsoft Store identifier '$id'." } }
    else { return "Unsupported source '$source'." }
    if ($P.version -and ([string] $P.version) -cnotmatch $script:VersionPattern) { return "Invalid version '$($P.version)'." }
    if ($P.scope -and $P.scope -notin 'user', 'machine') { return "Invalid scope '$($P.scope)'." }
    if ($P.method -and $P.method -notin 'winget', 'msstore', 'portable') { return "Unsupported installation method '$($P.method)'." }
    if ($P.method -eq 'portable') {
        if ($source -ne 'winget' -or $P.scope -ne 'machine') { return 'Portable packages must come from winget with machine scope.' }
        if (-not $P.portable -or ([string] $P.portable.executable) -cnotmatch $script:PortableExe -or ([string] $P.portable.shortcut) -cnotmatch $script:ShortcutName) { return 'Invalid portable shortcut definition.' }
    }
    return $null
}

function Read-WdaNativePackages {
    param([string] $Path)
    $out = @()
    if (-not (Test-Path -LiteralPath $Path)) { return , $out }
    $doc = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    foreach ($s in @($doc.Sources)) {
        $d = $s.SourceDetails
        $source = switch -Regex ([string] $d.Identifier) {
            '^Microsoft\.Winget\.Source_8wekyb3d8bbwe$' { 'winget'; break }
            '^StoreEdgeFD$' { 'msstore'; break }
            default { [string] $d.Name }
        }
        foreach ($p in @($s.Packages)) {
            $id = [string] $p.PackageIdentifier
            if ($source -eq 'msstore') { $id = $id.ToUpperInvariant() }
            $version = ''; $scope = ''
            if ($p.PSObject.Properties['Version']) { $version = [string] $p.Version }
            if ($p.PSObject.Properties['Scope']) { $scope = [string] $p.Scope }
            $out += @{ packageIdentifier = $id; source = $source; version = $version; scope = $scope }
        }
    }
    return , $out
}

function Get-WdaQueue {
    param([hashtable] $Config)
    $native = Read-WdaNativePackages (Join-Path $Config.configDirectory $Config.packagesFile)
    $nativeKeys = @{}
    foreach ($n in $native) { $nativeKeys[(Get-WdaKey $n.source $n.packageIdentifier)] = $n }
    $queue = @()
    $seen = @{}
    foreach ($p in @($Config.packages)) {
        # Engine 1.9.0: every field is read by index (a missing optional field is empty, never an
        # error), and an entry that is not a map is skipped: one malformed entry never stops the stage.
        if ($p -isnot [hashtable]) { Write-WdaLog 'A package entry of the configuration is not an object; it is ignored.' 'WARN'; continue }
        $k = Get-WdaKey ([string] $p['source']) ([string] $p['packageIdentifier'])
        if ($seen.ContainsKey($k)) { continue }
        $seen[$k] = $true
        # Engine 1.9.0: an entry with fields the engine does not define is refused, not partly used.
        $unknown = @(@($p.Keys) | Where-Object { $script:PackageFields -notcontains [string] $_ } | Select-Object -First 3)
        $queue += @{
            invalid = $(if ($unknown.Count) { "Unknown configuration field(s) $(($unknown | ForEach-Object { "'$(([string] $_) -replace '[^A-Za-z0-9_-]', '?')'" }) -join ', '); the entry is refused." } else { '' })
            publisher = [string] $p['publisher']
            key = $k; packageIdentifier = [string] $p['packageIdentifier']; source = [string] $p['source']
            name = $(if ($p['displayName']) { [string] $p['displayName'] } else { [string] $p['packageIdentifier'] })
            version = [string] $p['version']; scope = [string] $p['scope']
            interaction = $(if ($p['interaction']) { [string] $p['interaction'] } else { 'unknown' })
            after = @(@($p['after']) | Where-Object { $_ }); inNative = $nativeKeys.ContainsKey($k)
            # Optional since engine 1.1.0: configs written for 1.0.0 have neither key (StrictMode
            # throws on a missing hashtable key, so test for it first).
            method = $(if ($p.ContainsKey('method') -and $p.method) { [string] $p.method } else { [string] $p.source })
            portable = $(if ($p.ContainsKey('portable') -and $p.portable -is [hashtable]) { @{ executable = [string] $p.portable['executable']; shortcut = [string] $p.portable['shortcut'] } } else { $null })
            # Engine 1.6.0: installation evidence from the catalog (validated in Get-WdaVerifySpec).
            verify = $(if ($p.ContainsKey('verify') -and $p.verify -is [hashtable]) { $p.verify } else { $null })
            # Engine 1.11.0: installation tier and catalog icon id (telemetry and ordering only).
            tier = (ConvertTo-WdaTier $p['tier'])
            iconId = $(if ([string] $p['iconId'] -cmatch $script:IconId) { [string] $p['iconId'] } else { '' })
            order = $queue.Count
        }
    }
    # Packages only in the native list (for example a WinGet export placed there by hand).
    foreach ($n in $native) {
        $k = Get-WdaKey $n.source $n.packageIdentifier
        if ($seen.ContainsKey($k)) { continue }
        $seen[$k] = $true
        $queue += @{ key = $k; packageIdentifier = $n.packageIdentifier; source = $n.source; name = $n.packageIdentifier; invalid = ''; publisher = ''
                     version = $n.version; scope = $n.scope; interaction = 'unknown'; after = @(); inNative = $true; method = $n.source; portable = $null; verify = $null
                     tier = 2; iconId = ''; order = $queue.Count }
    }
    # Engine 1.11.0: by tier, keeping the configuration's order inside a tier (an explicit, stable key:
    # Sort-Object is not stable in Windows PowerShell 5.1). Dependencies are still waited for in the queue.
    $sorted = @($queue | Sort-Object -Property @{ Expression = { Get-WdaTierRank $_.tier } }, @{ Expression = { [int] $_.order } })
    return , $sorted
}

<# Engine 1.11.0: a tier from the configuration (0-6 or 'security'); anything else is tier 2 (the default of packages outside the catalog). #>
function ConvertTo-WdaTier {
    param($Value)
    if ($Value -is [string] -and $Value -eq 'security') { return 'security' }
    $n = 0
    if ($null -ne $Value -and [int]::TryParse([string] $Value, [ref] $n) -and $n -ge 0 -and $n -le 6) { return $n }
    return 2
}

function Get-WdaTierRank { param($Tier) if ($Tier -is [string] -and $Tier -eq 'security') { 7 } else { [int] $Tier } }

function Get-WdaArguments {
    param([string] $Verb, [hashtable] $P)
    $a = @($Verb, '--id', $P.packageIdentifier, '--exact', '--source', $P.source)
    if ($Verb -eq 'install') {
        if ($P.version) { $a += @('--version', $P.version) }
        if ($P.scope) { $a += @('--scope', $P.scope) }
        $a += @('--silent', '--no-upgrade', '--accept-package-agreements')
    }
    $a += @('--accept-source-agreements', '--disable-interactivity')
    , $a
}

function ConvertFrom-WdaExitCode {
    param($Code)
    $hex = Format-WdaHResult $Code
    $m = $script:ExitCodes[$hex]
    if ($m) { return @{ Status = $m[0]; Retry = $m[1]; Restart = $m[2]; Message = $m[3]; Code = $hex; Class = $m[4] } }
    # Unknown codes: retried within the normal budget (never more), and recorded as Unknown.
    @{ Status = 'Failed'; Retry = $true; Restart = 'none'; Message = "WinGet exit code $hex (not a documented WinGet result)."; Code = $hex; Class = 'Unknown' }
}

<# The package installer's own exit code from WinGet's output ("Installer failed with exit code: 1603"), or ''. #>
function Get-WdaInstallerExitCode {
    param([string] $Output)
    if ($Output -match '(?im)Installer failed with exit code:\s*(-?\d+|0x[0-9A-F]+)') { return $Matches[1] }
    return ''
}

# ------------------------------------------------------------------------------------------------
# System adapters. Everything that touches WinGet, the network, tasks or restarts lives here.
# ------------------------------------------------------------------------------------------------

function Get-WdaContext {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($id)
    @{ User = $id.Name; IsSystem = ($id.User.Value -eq 'S-1-5-18'); IsElevated = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) }
}

<#
    Runs winget.exe with validated tokens only. Every argument must match a strict pattern (no
    spaces, quotes or shell characters), so joining them into one command line cannot inject.
#>
function Invoke-WdaWinGet {
    param([string[]] $Arguments, [int] $TimeoutMinutes = 10, [string] $LogFile = '')
    # Engine 1.8.0: a plain absolute path (no spaces or shell characters) is allowed too (download/export folders).
    foreach ($t in $Arguments) { if ($t -cnotmatch $script:SafeToken -and $t -cnotmatch $script:SafePath) { throw "Refusing unsafe WinGet argument '$t'." } }
    if (-not $script:WinGet) { throw 'WinGet path not resolved.' }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $script:WinGet
    $psi.Arguments = $Arguments -join ' '
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $proc = [System.Diagnostics.Process]::Start($psi)
    $stdout = $proc.StandardOutput.ReadToEndAsync()
    $stderr = $proc.StandardError.ReadToEndAsync()
    # Engine 1.7.0: wait in one-minute steps with a heartbeat in between (same time limit).
    $deadline = [DateTime]::UtcNow.AddMinutes($TimeoutMinutes)
    $timedOut = $false
    # Engine 1.8.0: 5-second steps, so downloads continue to be collected and started while WinGet installs.
    while (-not $proc.WaitForExit(5000)) {
        Invoke-WdaBackgroundWork
        if ([DateTime]::UtcNow -ge $deadline) { $timedOut = $true; break }
    }
    if ($timedOut) { try { $proc.Kill() } catch { } }
    $proc.WaitForExit()
    $text = ($stdout.Result + $stderr.Result) -replace '[\u2580-\u259F\u2800-\u28FF]', '' -replace "(?m)^\s*[-\\|/]\s*$", ''
    if ($LogFile) {
        try { [System.IO.File]::AppendAllText($LogFile, ("`r`n> winget {0}`r`n{1}`r`nexit {2}`r`n" -f $psi.Arguments, $text.Trim(), $(if ($timedOut) { 'timeout' } else { Format-WdaHResult $proc.ExitCode }))) } catch { }
    }
    @{ ExitCode = $(if ($timedOut) { $null } else { $proc.ExitCode }); TimedOut = $timedOut; Output = $text }
}

<# $true = installed, $false = not installed, $null = could not tell. #>
function Test-WdaInstalled {
    param([hashtable] $P, [string] $LogFile = '')
    $r = Invoke-WdaWinGet (Get-WdaArguments 'list' $P) 5 $LogFile
    if ($r.TimedOut) { return $null }
    if ($r.ExitCode -eq 0) { return $true }
    if ((Format-WdaHResult $r.ExitCode) -eq '0x8A150014') { return $false }
    return $null
}

<# Available, NotFound or Unknown. #>
function Test-WdaAvailable {
    param([hashtable] $P, [string] $LogFile = '')
    $r = Invoke-WdaWinGet (Get-WdaArguments 'show' $P) 5 $LogFile
    if ($r.TimedOut) { return 'Unknown' }
    if ($r.ExitCode -eq 0) { return 'Available' }
    if ((Format-WdaHResult $r.ExitCode) -eq '0x8A150014') { return 'NotFound' }
    return 'Unknown'
}

function Install-WdaPackage {
    param([hashtable] $P, [int] $TimeoutMinutes, [string] $LogFile = '')
    Invoke-WdaWinGet (Get-WdaArguments 'install' $P) $TimeoutMinutes $LogFile
}

<# Engine 1.5.0: "winget source update" for one source before a retry after a hash mismatch. #>
function Update-WdaSource {
    param([string] $Source, [string] $LogFile = '')
    if ($Source -cnotmatch $script:SafeToken) { return }
    try { [void] (Invoke-WdaWinGet @('source', 'update', '--name', $Source, '--disable-interactivity') 5 $LogFile) } catch { Write-WdaLog "WinGet source update failed: $($_.Exception.Message)" 'WARN' }
}

<# Engine 1.6.0: WinGet's download folder of the running account (%TEMP%\WinGet). #>
function Get-WdaWinGetTempRoot { Join-Path ([IO.Path]::GetTempPath()) 'WinGet' }

<#
    Engine 1.6.0, after a hash mismatch: removes that package's stale download folder, and nothing
    else. Only folders directly in %TEMP%\WinGet whose name is exactly the package identifier or
    "<identifier>.<version>" (the version WinGet reported or the configuration pins) are touched; a
    link, a folder outside the root or one with more than 200 entries is left alone. Returns the
    removed paths. WinGet's settings are never changed.
#>
function Remove-WdaStaleDownload {
    param([string] $PackageIdentifier, [string] $Version = '')
    $removed = @()
    if ($PackageIdentifier -cnotmatch $script:WingetId -and $PackageIdentifier -cnotmatch $script:StoreId) { return }
    $root = Get-WdaWinGetTempRoot
    if (-not $root -or -not (Test-Path -LiteralPath $root -PathType Container)) { return }
    $base = [IO.Path]::GetFullPath($root).TrimEnd('\') + '\'
    $names = @($PackageIdentifier)
    if ($Version -and $Version -cmatch $script:VersionPattern) { $names += "$PackageIdentifier.$Version" }
    foreach ($n in $names) {
        $dir = Join-Path $root $n
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) { continue }
        try {
            $item = Get-Item -LiteralPath $dir -Force
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
            $full = [IO.Path]::GetFullPath($item.FullName).TrimEnd('\')
            if (-not $full.StartsWith($base, [StringComparison]::OrdinalIgnoreCase)) { continue }
            $leaf = $full.Substring($base.Length)
            if ($leaf.Contains('\') -or -not $leaf.Equals($n, [StringComparison]::OrdinalIgnoreCase)) { continue }
            $inside = @(Get-ChildItem -LiteralPath $full -Recurse -Force -ErrorAction SilentlyContinue)
            if ($inside.Count -gt 200 -or @($inside | Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint }).Count) { continue }
            Remove-Item -LiteralPath $full -Recurse -Force
            $removed += $full
        } catch { Write-WdaLog "Stale download folder $dir not removed: $($_.Exception.Message)" 'WARN' }
    }
    return $removed
}

<# The version WinGet reports for a package ("Found <name> [<id>] Version <v>"), or ''. #>
function Get-WdaOutputVersion {
    param([string] $Output, [string] $PackageIdentifier)
    if ($Output -and $Output -match ('\[' + [regex]::Escape($PackageIdentifier) + '\]\s+Version\s+([A-Za-z0-9][A-Za-z0-9._+-]{0,63})')) { return $Matches[1] }
    return ''
}

<# WinGet's own words about a hash mismatch (the lines that mention the hash), at most 500 characters. #>
function Get-WdaHashMessage {
    param([string] $Output)
    $lines = @(([string] $Output) -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '(?i)hash|sha256' })
    $t = ($lines -join ' ').Trim()
    if ($t.Length -gt 500) { $t = $t.Substring(0, 500) }
    return $t
}

<#
    Engine 1.5.0: the same validated "winget install" run as the signed-in user WITHOUT elevation,
    for installers that refuse administrator rights. A one-time task of this user (interactive
    logon, limited run level: never more rights than the user's normal session) runs it; the exit
    code and output come back through a folder in the user's temp directory. The task is removed
    afterwards. Returns @{ ExitCode; TimedOut; Output; Error }.
#>
function Install-WdaPackageAsUser {
    param([hashtable] $P, [int] $TimeoutMinutes, [string] $LogFile = '')
    $arguments = Get-WdaArguments 'install' $P
    foreach ($t in $arguments) { if ($t -cnotmatch $script:SafeToken) { throw "Refusing unsafe WinGet argument '$t'." } }
    if (-not $script:WinGet) { throw 'WinGet path not resolved.' }
    $q = { param([string] $x) "'" + ($x -replace "'", "''") + "'" }
    $dir = Join-Path ([IO.Path]::GetTempPath()) ('wdb-user-install-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $out = Join-Path $dir 'output.txt'; $codeFile = Join-Path $dir 'exitcode.txt'; $runner = Join-Path $dir 'run.ps1'
    $body = @(
        "`$a = @($((@($arguments) | ForEach-Object { & $q $_ }) -join ', '))",
        "`$o = & $(& $q $script:WinGet) @a 2>&1 | Out-String",
        "[IO.File]::WriteAllText($(& $q $out), [string] `$o)",
        "[IO.File]::WriteAllText($(& $q $codeFile), [string] `$LASTEXITCODE)"
    ) -join "`r`n"
    [IO.File]::WriteAllText($runner, $body, (New-Object System.Text.UTF8Encoding($true)))
    $name = 'ApplicationAsUser-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
    $path = '\WindowsDeploymentBuilder\'
    $user = (Get-WdaContext).User
    $registered = $false
    try {
        $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $action = New-ScheduledTaskAction -Execute $ps -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$runner`""
        $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes ($TimeoutMinutes + 5))
        Register-ScheduledTask -TaskName $name -TaskPath $path -Action $action -Principal $principal -Settings $settings -Force -Description 'Windows Deployment Builder: one application installation without administrator rights (removed afterwards).' | Out-Null
        $registered = $true
        Start-ScheduledTask -TaskName $name -TaskPath $path
        $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
        $code = $null
        while ((Get-Date) -lt $deadline) {
            if (Test-Path -LiteralPath $codeFile) { $txt = ''; try { $txt = [IO.File]::ReadAllText($codeFile).Trim() } catch { }; $n = 0; if ([int]::TryParse($txt, [ref] $n)) { $code = $n; break } }
            Start-Sleep -Seconds 5
        }
        $text = $(if (Test-Path -LiteralPath $out) { try { [IO.File]::ReadAllText($out) } catch { '' } } else { '' })
        if ($LogFile) { try { [IO.File]::AppendAllText($LogFile, ("`r`n> (as $user, not elevated) winget {0}`r`n{1}`r`nexit {2}`r`n" -f ($arguments -join ' '), $text.Trim(), $(if ($null -eq $code) { 'timeout' } else { Format-WdaHResult $code }))) } catch { } }
        if ($null -eq $code) { try { Stop-ScheduledTask -TaskName $name -TaskPath $path } catch { }; return @{ ExitCode = $null; TimedOut = $true; Output = $text; Error = '' } }
        return @{ ExitCode = $code; TimedOut = $false; Output = $text; Error = '' }
    } catch {
        return @{ ExitCode = $null; TimedOut = $false; Output = ''; Error = $_.Exception.Message }
    } finally {
        if ($registered) { try { Unregister-ScheduledTask -TaskName $name -TaskPath $path -Confirm:$false } catch { } }
        Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

<# Folders where WinGet puts machine-scope portable packages (its documented defaults). #>
function Get-WdaPortableRoots {
    @($env:ProgramFiles, ${env:ProgramFiles(x86)}) | Where-Object { $_ } | ForEach-Object { Join-Path $_ 'WinGet\Packages' } | Select-Object -Unique
}

function Get-WdaShortcutFolder { Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs\Windows Deployment Tools' }

function New-WdaShortcutFile {
    param([string] $Path, [string] $Target)
    $shell = New-Object -ComObject WScript.Shell
    $lnk = $shell.CreateShortcut($Path)
    $lnk.TargetPath = $Target
    $lnk.WorkingDirectory = Split-Path -Parent $Target
    $lnk.Save()
}

<#
    Finds the executable of an installed portable package inside WinGet's package folder
    (<root>\<PackageIdentifier>_<source id>). Only plain files below that folder count: reparse
    points (links, junctions) are skipped and every match must resolve inside the folder, so a
    crafted archive cannot redirect the shortcut. The shortest path wins (top-level file first).
#>
function Find-WdaPortableExe {
    param([string[]] $Roots, [string] $PackageIdentifier, [string] $Pattern)
    if ($Pattern -cnotmatch $script:PortableExe -or $PackageIdentifier -cnotmatch $script:WingetId) { return $null }
    foreach ($root in $Roots) {
        if (-not $root -or -not (Test-Path -LiteralPath $root)) { continue }
        $dirs = @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name.StartsWith("$($PackageIdentifier)_", [StringComparison]::OrdinalIgnoreCase) -and -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) })
        foreach ($dir in $dirs) {
            $base = [IO.Path]::GetFullPath($dir.FullName).TrimEnd('\') + '\'
            $found = @()
            $level = @($dir)
            for ($depth = 0; $depth -lt 4 -and $level.Count; $depth++) {
                $next = @()
                foreach ($d in $level) {
                    foreach ($f in @(Get-ChildItem -LiteralPath $d.FullName -Filter $Pattern -File -ErrorAction SilentlyContinue)) {
                        $full = [IO.Path]::GetFullPath($f.FullName)
                        if (-not ($f.Attributes -band [IO.FileAttributes]::ReparsePoint) -and $full.StartsWith($base, [StringComparison]::OrdinalIgnoreCase)) { $found += $full }
                    }
                    $next += @(Get-ChildItem -LiteralPath $d.FullName -Directory -ErrorAction SilentlyContinue | Where-Object { -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) })
                }
                $level = $next
            }
            if ($found.Count) { return ($found | Sort-Object Length, { $_ } | Select-Object -First 1) }
        }
    }
    return $null
}

<# Creates (or replaces) the Start menu shortcut of a portable package. Never fails the package. #>
function Set-WdaPortableShortcut {
    param([hashtable] $P)
    try {
        $exe = Find-WdaPortableExe @(Get-WdaPortableRoots) $P.packageIdentifier $P.portable.executable
        if (-not $exe) { return @{ Ok = $false; Message = "Start menu shortcut not created: $($P.portable.executable) was not found in WinGet's machine package folder." } }
        $folder = Get-WdaShortcutFolder
        if (-not (Test-Path -LiteralPath $folder)) { New-Item -ItemType Directory -Path $folder -Force | Out-Null }
        $lnk = Join-Path $folder ($P.portable.shortcut + '.lnk')
        New-WdaShortcutFile $lnk $exe
        return @{ Ok = $true; Message = "Start menu shortcut: $lnk -> $exe." }
    } catch {
        return @{ Ok = $false; Message = "Start menu shortcut not created: $($_.Exception.Message)" }
    }
}

function Test-WdaNetwork {
    try {
        # Network Connectivity Status Indicator probe documented by Microsoft.
        $r = Invoke-WebRequest -Uri 'http://www.msftconnecttest.com/connecttest.txt' -UseBasicParsing -TimeoutSec 10
        if ($r.Content -eq 'Microsoft Connect Test') { return $true }
    } catch { }
    $tcp = New-Object System.Net.Sockets.TcpClient
    try {
        $iar = $tcp.BeginConnect('cdn.winget.microsoft.com', 443, $null, $null)
        return ($iar.AsyncWaitHandle.WaitOne(5000) -and $tcp.Connected)
    } catch { return $false } finally { $tcp.Close() }
}

<#
    Phase 5: where connectivity breaks, checked after a network-class failure. Levels, in order:
    NoInterface (no adapter is up), NoLocalNetwork (no default route), DnsUnavailable (the package
    source's host name does not resolve), SourceUnavailable (the Internet is reachable but the
    package source is not), InternetUnavailable, Online. A check that cannot run (missing cmdlet)
    is skipped rather than reported as a failure. Nothing is changed: no adapter, DNS, proxy or
    firewall setting is ever touched.
#>
function Get-WdaNetworkDiagnosis {
    param([string] $Source = 'winget')
    $hosts = @{ winget = 'cdn.winget.microsoft.com'; msstore = 'storeedgefd.dsx.mp.microsoft.com' }
    $target = $(if ($hosts.ContainsKey($Source)) { $hosts[$Source] } else { $hosts.winget })
    try {
        if (Get-Command Get-NetAdapter -ErrorAction SilentlyContinue) {
            if (@(Get-NetAdapter -ErrorAction Stop | Where-Object { $_.Status -eq 'Up' }).Count -eq 0) { return @{ Level = 'NoInterface'; Detail = 'no network adapter is connected' } }
        }
        if (Get-Command Get-NetRoute -ErrorAction SilentlyContinue) {
            if (@(Get-NetRoute -DestinationPrefix '0.0.0.0/0', '::/0' -ErrorAction SilentlyContinue).Count -eq 0) { return @{ Level = 'NoLocalNetwork'; Detail = 'no default gateway' } }
        }
    } catch { }
    try { [void] [System.Net.Dns]::GetHostAddresses($target) } catch { return @{ Level = 'DnsUnavailable'; Detail = "$target does not resolve" } }
    $tcp = New-Object System.Net.Sockets.TcpClient
    $reachable = $false
    try { $iar = $tcp.BeginConnect($target, 443, $null, $null); $reachable = ($iar.AsyncWaitHandle.WaitOne(5000) -and $tcp.Connected) } catch { } finally { $tcp.Close() }
    if ($reachable) { return @{ Level = 'Online'; Detail = "$target reachable" } }
    $internet = $false
    try { $internet = ((Invoke-WebRequest -Uri 'http://www.msftconnecttest.com/connecttest.txt' -UseBasicParsing -TimeoutSec 10).Content -eq 'Microsoft Connect Test') } catch { }
    if ($internet) { return @{ Level = 'SourceUnavailable'; Detail = "$target (source $Source) is not reachable on port 443" } }
    return @{ Level = 'InternetUnavailable'; Detail = 'the Internet is not reachable' }
}

function Test-WdaRebootPending {
    try { if ((New-Object -ComObject 'Microsoft.Update.SystemInfo').RebootRequired) { return $true } } catch { }
    foreach ($key in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired',
                     'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') {
        if (Test-Path -LiteralPath $key) { return $true }
    }
    return $false
}

function Invoke-WdaReboot {
    param([int] $WarningSeconds, [string] $Reason)
    # p:4:2 = planned, Application: Installation
    & "$env:SystemRoot\System32\shutdown.exe" /r /t $WarningSeconds /d p:4:2 /c "Windows Deployment Builder: $Reason. The computer restarts in $WarningSeconds seconds; application setup resumes after sign-in."
    if ($LASTEXITCODE -ne 0) { throw "shutdown.exe failed with exit code $LASTEXITCODE" }
}

function Test-WdaUpdateTask {
    param([hashtable] $WU)
    try { [void] (Get-ScheduledTask -TaskName $WU.taskName -TaskPath $WU.taskPath -ErrorAction Stop); return $true } catch { return $false }
}

function Unregister-WdaTask {
    param([hashtable] $Config)
    try {
        $t = Get-ScheduledTask -TaskName $Config.taskName -TaskPath $Config.taskPath -ErrorAction Stop
        $t | Unregister-ScheduledTask -Confirm:$false
        Write-WdaLog "Removed scheduled task $($Config.taskPath)$($Config.taskName)."
    } catch {
        Write-WdaLog "Scheduled task $($Config.taskPath)$($Config.taskName) not removed: $($_.Exception.Message)" 'WARN'
    }
}

function Get-WdaFileHash { param([string] $Path) (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToUpperInvariant() }

function Test-WdaSignature { param([string] $Path) (Get-AuthenticodeSignature -LiteralPath $Path).Status -eq 'Valid' }

<# Runs a reviewed installer with an argument list (never through a shell). Returns the exit code. #>
function Start-WdaInstaller {
    param([string] $Path, [string] $Type, [string[]] $Arguments, [int] $TimeoutMinutes)
    $quoted = @($Arguments | ForEach-Object { if ($_ -match '\s') { '"' + $_ + '"' } else { $_ } })
    if ($Type -eq 'msi') {
        $file = Join-Path $env:SystemRoot 'System32\msiexec.exe'
        $quoted = @('/i', ('"' + $Path + '"')) + $quoted
    } else { $file = $Path }
    $proc = Start-Process -FilePath $file -ArgumentList $quoted -PassThru -WindowStyle Hidden
    if (-not $proc.WaitForExit([int] [Math]::Min([int]::MaxValue, $TimeoutMinutes * 60000))) { try { $proc.Kill() } catch { }; return $null }
    $proc.ExitCode
}

# ------------------------------------------------------------------------------------------------
# Engine 1.6.0: package-aware verification. Every probe is a small read-only function, so the tests
# replace each one; none of them changes anything on the computer, and none looks anything up on
# PATH (the PATH of a running process is stale right after an installation).
# ------------------------------------------------------------------------------------------------

<#
    The account per-user packages are verified for: the engine's own account, or, when this runs as
    SYSTEM (for example -Mode Verify from a SYSTEM task), the user signed in at the console. Its
    profile folder comes from the ProfileList (never the SYSTEM profile); its AppData folders from
    its own "User Shell Folders" when its hive is loaded. Returns Name, Sid, ProfilePath,
    LocalAppData, AppData, HiveLoaded and IsEngineAccount.
#>
<#
    Which account to verify per-user packages for: the account the installing run recorded
    (state.json engineUser) when it differs from the current one (-Mode Verify run by another
    administrator, or as SYSTEM), else the current account. Returns @{ Name; Sid; IsEngineAccount;
    Console } (Console: no user account here; the signed-in console user is looked up).
#>
function Select-WdaVerifyAccount {
    param([string] $CurrentName, [string] $CurrentSid, $Recorded)
    $rs = $(if ($Recorded -is [System.Collections.IDictionary]) { [string] $Recorded['sid'] } else { '' })
    if ($rs -match $script:UserSid -and $rs -ne $CurrentSid) { return @{ Name = [string] $Recorded['name']; Sid = $rs; IsEngineAccount = $false; Console = $false } }
    if ($CurrentSid -match $script:UserSid) { return @{ Name = $CurrentName; Sid = $CurrentSid; IsEngineAccount = $true; Console = $false } }
    return @{ Name = ''; Sid = ''; IsEngineAccount = $false; Console = $true }
}

function Get-WdaDeploymentUser {
    param($Recorded = $null)
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $a = Select-WdaVerifyAccount $id.Name $id.User.Value $Recorded
    $u = @{ Name = $a.Name; Sid = $a.Sid; ProfilePath = ''; LocalAppData = ''; AppData = ''; HiveLoaded = $false; IsEngineAccount = $a.IsEngineAccount }
    if ($a.Console) {
        $u.Name = ''; $u.Sid = ''; $u.IsEngineAccount = $false
        try { $u.Name = [string] (Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop).UserName } catch { }
        if ($u.Name) { try { $u.Sid = (New-Object Security.Principal.NTAccount($u.Name)).Translate([Security.Principal.SecurityIdentifier]).Value } catch { $u.Sid = '' } }
        if ($u.Sid -notmatch $script:UserSid) { $u.Sid = ''; return $u }
    }
    try {
        $p = [string] (Get-ItemProperty -LiteralPath "Registry::HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$($u.Sid)" -Name ProfileImagePath -ErrorAction Stop).ProfileImagePath
        if ($p -and [IO.Path]::IsPathRooted($p) -and $p -notmatch '(?i)\\system32\\config\\systemprofile') { $u.ProfilePath = $p.TrimEnd('\') }
    } catch { }
    $u.HiveLoaded = Test-Path -LiteralPath "Registry::HKEY_USERS\$($u.Sid)\Software"
    if ($u.ProfilePath) {
        $u.LocalAppData = Join-Path $u.ProfilePath 'AppData\Local'
        $u.AppData = Join-Path $u.ProfilePath 'AppData\Roaming'
        if ($u.HiveLoaded) {
            try {
                $k = Get-Item -LiteralPath "Registry::HKEY_USERS\$($u.Sid)\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders" -ErrorAction Stop
                foreach ($pair in @(@('Local AppData', 'LocalAppData'), @('AppData', 'AppData'))) {
                    $raw = [string] $k.GetValue($pair[0], '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
                    $v = $(if ($raw -match '(?i)^%USERPROFILE%') { $u.ProfilePath + $raw.Substring(13) } else { $raw })
                    if ($v -and $v -notmatch '%' -and [IO.Path]::IsPathRooted($v)) { $u[$pair[1]] = $v.TrimEnd('\') }
                }
            } catch { }
        }
    }
    return $u
}

<# Machine roots of the verify block: the 64-bit Program Files even from a 32-bit PowerShell. #>
function Get-WdaMachineRoots {
    @{ ProgramFiles = $(if ($env:ProgramW6432) { $env:ProgramW6432 } else { $env:ProgramFiles }); 'ProgramFiles(x86)' = ${env:ProgramFiles(x86)}; ProgramData = $env:ProgramData }
}

<#
    Uninstall records ("Apps & features") of one hive: Machine64 (HKLM, 64-bit view), Machine32
    (HKLM\SOFTWARE\WOW6432Node) or User (HKEY_USERS\<sid>, only when that hive is loaded). Returns
    @{ DisplayName; DisplayVersion; Publisher; KeyName } entries, or $null when the hive cannot be read.
#>
function Get-WdaUninstallEntries {
    param([ValidateSet('Machine64', 'Machine32', 'User')] [string] $Hive, [string] $Sid = '')
    $out = @()
    $path = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
    $base = $null
    try {
        if ($Hive -eq 'User') {
            if ($Sid -notmatch $script:UserSid) { return $null }
            $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::Users, [Microsoft.Win32.RegistryView]::Default)
            $path = "$Sid\$path"
        } else {
            $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, $(if ($Hive -eq 'Machine64') { [Microsoft.Win32.RegistryView]::Registry64 } else { [Microsoft.Win32.RegistryView]::Registry32 }))
        }
        $k = $base.OpenSubKey($path)
        if (-not $k) { return , $out }
        try {
            foreach ($n in $k.GetSubKeyNames()) {
                $s = $null
                try { $s = $k.OpenSubKey($n) } catch { }
                if (-not $s) { continue }
                try {
                    $dn = [string] $s.GetValue('DisplayName', '')
                    if ($dn) { $out += @{ DisplayName = $dn; DisplayVersion = [string] $s.GetValue('DisplayVersion', ''); Publisher = [string] $s.GetValue('Publisher', ''); KeyName = $n } }
                } finally { $s.Close() }
            }
        } finally { $k.Close() }
    } catch { return $null } finally { if ($base) { $base.Close() } }
    return , $out
}

<# AppX packages with exactly this name registered for the user, or $null when they cannot be queried. #>
function Get-WdaAppxRegistered {
    param([string] $Name, [hashtable] $User)
    if ($Name -cnotmatch $script:AppxName) { return , @() }
    try {
        if ($User['IsEngineAccount']) { $found = @(Get-AppxPackage -Name $Name -ErrorAction Stop) }
        elseif ($User['Sid']) { $found = @(Get-AppxPackage -Name $Name -User $User['Sid'] -ErrorAction Stop) }
        else { return $null }
        return , @($found | Where-Object { $_ -and $_.Name -eq $Name } | ForEach-Object { @{ Name = [string] $_.Name; Version = [string] $_.Version } })
    } catch { return $null }
}

<# Provisioned (all-users) AppX packages with exactly this name, or $null when they cannot be queried. #>
function Get-WdaAppxProvisioned {
    param([string] $Name)
    if ($Name -cnotmatch $script:AppxName) { return , @() }
    try { return , @(Get-AppxProvisionedPackage -Online -ErrorAction Stop | Where-Object { $_.DisplayName -eq $Name } | ForEach-Object { @{ Name = [string] $_.DisplayName; Version = [string] $_.Version } }) } catch { return $null }
}

<# One file: @{ Path; Version } (version from its FileVersionInfo), or $null. Links are not evidence. #>
function Get-WdaFileEvidence {
    param([string] $Path)
    try { $i = Get-Item -LiteralPath $Path -Force -ErrorAction Stop } catch { return $null }
    if ($i.PSIsContainer -or ($i.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return $null }
    $ver = ''
    try {
        $vi = [Diagnostics.FileVersionInfo]::GetVersionInfo($i.FullName)
        if ($vi.FileMajorPart -or $vi.FileMinorPart -or $vi.FileBuildPart -or $vi.FilePrivatePart) { $ver = '{0}.{1}.{2}.{3}' -f $vi.FileMajorPart, $vi.FileMinorPart, $vi.FileBuildPart, $vi.FilePrivatePart }
        elseif ($vi.ProductVersion) { $ver = ([string] $vi.ProductVersion).Trim() }
    } catch { }
    @{ Path = $i.FullName; Version = $ver }
}

<# One registry value under HKLM\SOFTWARE in the 64- or 32-bit view: @{ Found; Value }, or $null when it cannot be read. #>
function Get-WdaRegistryValue {
    param([string] $Key, [string] $Name, [string] $View = '64')
    if ($Key -cnotmatch $script:VerifyRegistryKey -or $Name -cnotmatch $script:VerifyRegistryName) { return $null }
    $base = $null
    try {
        $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, $(if ($View -eq '32') { [Microsoft.Win32.RegistryView]::Registry32 } else { [Microsoft.Win32.RegistryView]::Registry64 }))
        $k = $base.OpenSubKey($Key.Substring(5))
        if (-not $k) { return @{ Found = $false; Value = $null } }
        try {
            $v = $k.GetValue($Name, $null)
            if ($null -eq $v) { return @{ Found = $false; Value = $null } }
            return @{ Found = $true; Value = $v }
        } finally { $k.Close() }
    } catch { return $null } finally { if ($base) { $base.Close() } }
}

<# Who and where to verify for: the engine context, the deployment user, the machine roots, a pending restart. #>
function New-WdaVerifyContext {
    param([hashtable] $State = $null)
    $engine = Get-WdaContext
    $user = $null
    $recorded = $(if ($State -and $State['engineUser'] -is [System.Collections.IDictionary]) { $State['engineUser'] } else { $null })
    try { $user = Get-WdaDeploymentUser -Recorded $recorded } catch { }
    if ($user -isnot [hashtable]) { $user = @{ Name = ''; Sid = ''; ProfilePath = ''; LocalAppData = ''; AppData = ''; HiveLoaded = $false; IsEngineAccount = $false } }
    # The installing run records its account, so a later -Mode Verify by another administrator (or
    # as SYSTEM) still checks per-user packages in the deployment user's profile.
    if ($State -and -not $recorded -and $user['IsEngineAccount'] -and [string] $user['Sid'] -match $script:UserSid) { $State.engineUser = @{ name = [string] $user['Name']; sid = [string] $user['Sid'] } }
    $pending = $false
    try { $pending = [bool] (Test-WdaRebootPending) } catch { }
    @{ Engine = $engine; User = $user; Roots = (Get-WdaMachineRoots); CanRunAsUser = ((-not $engine.IsSystem) -and [bool] $user['IsEngineAccount']); RebootPending = $pending }
}

<# The verify block of a package, validated again (anything that does not match is dropped). #>
function Get-WdaVerifySpec {
    param($Raw)
    $s = @{ uninstall = @(); appx = @(); files = @(); registry = @(); perUser = $false; after = 'none' }
    if ($Raw -isnot [hashtable]) { return $s }
    $s.uninstall = @(@($Raw['uninstall']) | Where-Object { $_ -is [string] -and $_.Trim().Length -ge 3 -and $_.Length -le 100 } | ForEach-Object { $_.Trim() } | Select-Object -First 10)
    $s.appx = @(@($Raw['appx']) | Where-Object { $_ -is [string] -and $_ -cmatch $script:AppxName } | Select-Object -First 5)
    $s.files = @(@($Raw['files']) | Where-Object { $_ -is [string] -and $_ -cmatch $script:VerifyFile -and $_ -notmatch '\\\.+(\\|$)' } | Select-Object -First 5)
    foreach ($r in @($Raw['registry'])) {
        if ($r -isnot [hashtable] -or [string] $r['key'] -cnotmatch $script:VerifyRegistryKey -or [string] $r['name'] -cnotmatch $script:VerifyRegistryName) { continue }
        $eq = $(if ($r.ContainsKey('equals') -and $null -ne $r['equals']) { [string] $r['equals'] } else { $null })
        if ($null -ne $eq -and $eq.Length -gt 40) { continue }
        if ($s.registry.Count -lt 3) { $s.registry += , @{ key = [string] $r['key']; name = [string] $r['name']; equals = $eq; view = $(if ([string] $r['view'] -eq '32') { '32' } else { '64' }) } }
    }
    if ($Raw['perUser'] -is [bool]) { $s.perUser = $Raw['perUser'] }
    if ([string] $Raw['after'] -in 'signIn', 'restart') { $s.after = [string] $Raw['after'] }
    return $s
}

<# A verify path with its root resolved: machine roots, or the deployment user's AppData (never SYSTEM's). #>
function Resolve-WdaVerifyPath {
    param([string] $Spec, [hashtable] $Context)
    if ($Spec -cnotmatch $script:VerifyFile) { return @{ Path = $null; Where = ''; User = $false } }
    $root = $Matches[1]
    $rest = $Spec.Substring($root.Length + 2)
    $user = $root -in 'LocalAppData', 'AppData'
    $where = $(if ($user) { "user:$($Context.User['Name'])" } else { 'machine' })
    if (@($rest.Split('\') | Where-Object { $_ -match '^\.+$' }).Count) { return @{ Path = $null; Where = $where; User = $user } }
    $base = $(if ($user) { [string] $Context.User[$root] } else { [string] $Context.Roots[$root] })
    if (-not $base -or -not [IO.Path]::IsPathRooted($base)) { return @{ Path = $null; Where = $where; User = $user } }
    @{ Path = $base.TrimEnd('\') + $rest; Where = $where; User = $user }
}

<#
    Package-aware verification. Evidence, in this order: WinGet's own record (winget list --id
    --exact --source; for a per-user package only when this engine runs as that user), uninstall
    records by display-name prefix (never a substring anywhere) in the 64-bit and 32-bit machine
    hives and the deployment user's hive, AppX packages by exact name (registered for the user, or
    provisioned), files under resolved roots (with their file version) and exact registry values in
    the requested view. A package with registry checks is verified only when every one of them
    matches (so a 32-bit runtime is never taken for the 64-bit one, or the other way round).
    Returns @{ Result = Verified | NotFound | UserUnavailable | Unknown; Evidence; Note; Version; Spec }.
#>
function Test-WdaVerification {
    param([hashtable] $P, [hashtable] $Context, [string] $LogFile = '')
    $spec = Get-WdaVerifySpec $(if ($P.ContainsKey('verify')) { $P['verify'] } else { $null })
    $u = $Context.User
    $userWhere = "user:$($u['Name'])"
    $userReady = [bool] ($u['Sid'] -and $u['HiveLoaded'] -and $u['ProfilePath'])
    $ev = New-Object System.Collections.ArrayList
    $notes = New-Object System.Collections.ArrayList
    $userMissing = $false; $unknown = $false; $regUnknown = $false
    $add = { param($Kind, $Detail, $Where, $Version) if ($ev.Count -lt 12) { [void] $ev.Add(@{ kind = [string] $Kind; detail = [string] $Detail; where = [string] $Where; version = [string] $Version }) } }

    # 1. WinGet's own record.
    if ($spec.perUser -and -not $Context.CanRunAsUser) {
        [void] $notes.Add("winget list was not run: the engine runs as $($Context.Engine.User), not as $(if ($u['Name']) { $u['Name'] } else { 'the user' }) this package installs for.")
    } else {
        $w = $null
        try { $w = Test-WdaInstalledFast $P $LogFile } catch { [void] $notes.Add("winget list failed: $($_.Exception.Message)") }
        if ($w -eq $true) { & $add 'winget' "winget list --id $($P.packageIdentifier) --exact --source $($P.source)" $(if ($spec.perUser) { $userWhere } else { 'machine' }) '' }
        elseif ($null -eq $w) { $unknown = $true; [void] $notes.Add('winget list could not tell whether it is installed.') }
    }
    if ($spec.perUser -and -not $userReady) { $userMissing = $true; [void] $notes.Add("The profile or registry hive of $(if ($u['Name']) { $u['Name'] } else { 'the deployment user' }) is not available; its per-user evidence is checked again later.") }

    # 2. Uninstall records, by display-name prefix.
    if ($spec.uninstall.Count) {
        $hives = @(@{ Hive = 'Machine64'; Where = 'machine'; Label = '64-bit' }, @{ Hive = 'Machine32'; Where = 'machine'; Label = '32-bit' })
        if ($u['Sid'] -and $u['HiveLoaded']) { $hives += @{ Hive = 'User'; Where = $userWhere; Label = 'per-user' } }
        foreach ($h in $hives) {
            $entries = Get-WdaUninstallEntries $h.Hive ([string] $u['Sid'])
            if ($null -eq $entries) { [void] $notes.Add("The $($h.Label) uninstall records could not be read."); continue }
            foreach ($x in @($entries)) {
                if ($x -isnot [hashtable]) { continue }
                $dn = ([string] $x['DisplayName']).Trim()
                if (-not $dn) { continue }
                foreach ($prefix in $spec.uninstall) {
                    if ($dn.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
                        & $add 'uninstall' ("$dn$(if ($x['DisplayVersion']) { " $($x['DisplayVersion'])" }) ($($h.Label) uninstall record)") $h.Where ([string] $x['DisplayVersion'])
                        break
                    }
                }
            }
        }
    }

    # 3. AppX: registered for the user, or provisioned for every new user.
    foreach ($name in $spec.appx) {
        $reg = Get-WdaAppxRegistered $name $u
        $hit = @(@($reg) | Where-Object { $_ -is [hashtable] -and [string] $_['Name'] -eq $name } | Select-Object -First 1)
        if ($hit.Count) { & $add 'appx' "$name $($hit[0]['Version']) (registered)" $userWhere ([string] $hit[0]['Version']); continue }
        if ($null -eq $reg) { [void] $notes.Add("The AppX packages of the user could not be queried ($name)."); if ($spec.perUser) { $userMissing = $true } }
        $prov = Get-WdaAppxProvisioned $name
        $ph = @(@($prov) | Where-Object { $_ -is [hashtable] -and [string] $_['Name'] -eq $name } | Select-Object -First 1)
        if ($ph.Count) { & $add 'appx' "$name $($ph[0]['Version']) (provisioned)" 'provisioned' ([string] $ph[0]['Version']) }
    }

    # 4. Files under resolved roots (exact paths, never a search).
    foreach ($f in $spec.files) {
        $r = Resolve-WdaVerifyPath $f $Context
        if (-not $r.Path) {
            if ($r.User) { $userMissing = $true; [void] $notes.Add("$f cannot be checked: the deployment user's profile folder is not known.") }
            else { [void] $notes.Add("$f cannot be checked: its root folder is not known.") }
            continue
        }
        $fe = Get-WdaFileEvidence $r.Path
        if ($fe) { & $add 'file' ([string] $fe['Path']) $r.Where ([string] $fe['Version']) }
    }

    # 5. Registry values (every one must match).
    $regOk = $true
    foreach ($rs in $spec.registry) {
        $rv = Get-WdaRegistryValue $rs.key $rs.name $rs.view
        if ($rv -is [hashtable] -and $rv['Found'] -and ($null -eq $rs.equals -or ([string] $rv['Value']) -eq $rs.equals)) {
            & $add 'registry' "$($rs.key)\$($rs.name) = $($rv['Value']) ($($rs.view)-bit view)" 'machine' ''
            continue
        }
        $regOk = $false
        if ($rv -isnot [hashtable]) { $regUnknown = $true; [void] $notes.Add("$($rs.key)\$($rs.name) ($($rs.view)-bit view) could not be read.") }
        elseif (-not $rv['Found']) { [void] $notes.Add("$($rs.key)\$($rs.name) ($($rs.view)-bit view) is not present.") }
        else { [void] $notes.Add("$($rs.key)\$($rs.name) ($($rs.view)-bit view) is $($rv['Value']), expected $($rs.equals).") }
    }

    $result = $(if ($spec.registry.Count) { $(if ($regOk) { 'Verified' } elseif ($regUnknown) { 'Unknown' } else { 'NotFound' }) }
                elseif ($ev.Count) { 'Verified' } elseif ($userMissing) { 'UserUnavailable' } elseif ($unknown) { 'Unknown' } else { 'NotFound' })
    $version = ''
    foreach ($kind in 'file', 'uninstall', 'appx') { if (-not $version) { $version = [string] (@($ev | Where-Object { $_['kind'] -eq $kind -and $_['version'] } | Select-Object -First 1 | ForEach-Object { $_['version'] }) -join '') } }
    if ($result -ne 'Verified' -and -not $notes.Count) { [void] $notes.Add('No installation evidence was found.') }
    @{ Result = $result; Evidence = @($ev); Note = (@($notes) -join ' '); Version = $version; Spec = $spec }
}

<#
    Why a verification without evidence may still succeed later: the catalog says the evidence
    appears after a sign-in or a restart, the user's profile is not available yet, Windows reports
    a pending restart, or WinGet could not tell. '' = nothing explains it (verification failed).
#>
function Get-WdaVerificationWait {
    param([hashtable] $Spec, [hashtable] $V, [hashtable] $Context)
    if ($Spec.after -in 'signIn', 'restart') { return $Spec.after }
    if ($V.Result -eq 'UserUnavailable') { return 'user' }
    if ($Context.RebootPending) { return 'restart' }
    if ($V.Result -eq 'Unknown') { return 'check' }
    return ''
}

function Set-WdaVerification {
    param([hashtable] $Entry, [string] $Verification, [object[]] $Evidence = @(), [string] $Note = '', [string] $Wait = '', [string] $Version = '')
    if ([string] $Entry['verification'] -ne $Verification) {
        $what = @{ Verified = 'Installation verification passed'; Pending = 'Installation verification pending'; Failed = 'Installation verification failed'; NotApplicable = 'Installation verification not applicable' }
        Add-WdaEvent $Entry "$(if ($what.ContainsKey($Verification)) { $what[$Verification] } else { "Verification: $Verification" })$(if ($Note) { ": $Note" })"
    }
    $Entry.verification = $Verification
    $Entry.verificationEvidence = @(@($Evidence) | Where-Object { $_ -is [System.Collections.IDictionary] } | Select-Object -First 12 | ForEach-Object {
        $d = [string] $_['detail']; if ($d.Length -gt 500) { $d = $d.Substring(0, 500) }
        $w = [string] $_['where']; if ($w.Length -gt 200) { $w = $w.Substring(0, 200) }
        @{ kind = [string] $_['kind']; detail = $d; where = $w; version = [string] $_['version'] } })
    $Entry.verificationNote = $Note
    $Entry.verificationWait = $(if ($Verification -eq 'Pending') { $Wait } else { '' })
    $Entry.verifiedUtc = (Get-WdaNow).ToString('o')
    if ($Version) { $Entry.installedVersion = $Version }
    # detection keeps its earlier meaning for readers written before engine 1.6.0.
    switch ($Verification) {
        'Verified' { $Entry.detection = 'Installed' }
        'Failed' { $Entry.detection = 'Unconfirmed' }
        'Pending' { $Entry.detection = $(if ($Wait -eq 'restart') { 'InstalledRequiresRestart' } else { 'Unknown' }) }
    }
}

function Get-WdaEvidenceText {
    param([object[]] $Evidence)
    (@(@($Evidence) | Where-Object { $_ } | Select-Object -First 3 | ForEach-Object { if ($_['kind'] -eq 'winget') { 'winget list' } else { "$($_['kind']) $($_['detail'])" } }) -join '; ')
}

function Get-WdaWaitText {
    param([string] $Wait)
    switch ($Wait) { 'signIn' { 'the next sign-in of the user' } 'restart' { 'a restart' } 'user' { "the user's profile (sign-in)" } 'registration' { 'the end of the application queue (per-user registration)' } default { 'a later check' } }
}

<#
    The outcome of an operation, derived from its status and verification (never stored on its own):
    InstalledVerified, InstallerSucceededVerificationPending, InstallerSucceededVerificationFailed,
    InstallationFailed, PackageUnavailable, UnattendedUnsupported, Skipped, RestartOrSignInRequired,
    ManualSetupRequired. Only InstalledVerified is a success.
#>
function Get-WdaOutcome {
    param([hashtable] $Entry)
    $op = [string] $Entry['operationId']
    if ($op -like 'settings:*') { return '' }
    $status = [string] $Entry['status']
    $v = [string] $Entry['verification']
    $additional = $op -like 'additional:*'
    switch ($status) {
        'SkippedByUser' { return 'Skipped' }
        'Skipped' { return 'Skipped' }
        'Unavailable' { return 'PackageUnavailable' }
        'RequiresInteraction' { if ($additional -or ([string] $Entry['key']) -like 'catalog:*') { return 'ManualSetupRequired' }; return 'UnattendedUnsupported' }
        'RequiresRestart' { return 'RestartOrSignInRequired' }
        'NotAttempted' { if ([string] $Entry['deadlineState'] -in 'interrupted', 'retry') { return 'InterruptedRetryable' }; return 'NotAttemptedDeadline' }
    }
    if ($additional) {
        # Additional Software has no verify block: a reviewed installer's success is checked by a person.
        if ($status -eq 'Succeeded') { return 'InstallerSucceededVerificationPending' }
        if ($status -eq 'Failed') { return 'InstallationFailed' }
        return 'Skipped'
    }
    if ($status -in 'Succeeded', 'AlreadyInstalled') {
        switch ($v) {
            'Verified' { return 'InstalledVerified' }
            'Pending' { if ([string] $Entry['verificationWait'] -in 'signIn', 'restart') { return 'RestartOrSignInRequired' }; return 'InstallerSucceededVerificationPending' }
            'Failed' { return 'InstallerSucceededVerificationFailed' }
        }
        $det = [string] $Entry['detection']
        if ($det -eq 'Installed') { return 'InstalledVerified' }
        if ($det -eq 'Unconfirmed') { return 'InstallerSucceededVerificationFailed' }
        return 'InstallerSucceededVerificationPending'
    }
    # Failed, Pending (not attempted) or Installing: evidence found later (-Mode Verify) still says so.
    if ($v -eq 'Verified') { return 'InstalledVerified' }
    if ($status -eq 'Failed') { return 'InstallationFailed' }
    return 'Skipped'
}

<#
    Read-only inventory of the Visual C++ runtimes on this computer, for reports (and the health
    audit, which may dot-source this script): every "Microsoft Visual C++ <year> ... Redistributable"
    uninstall record (64- and 32-bit hives) and the 2015+ runtime keys (VC\Runtimes\X64 in the
    64-bit view, X86 in the 32-bit view, ARM64). Returns @( @{ family; architecture; version;
    displayName; source = uninstall|runtimeKey } ), sorted. Changes nothing.
#>
function Get-WdaRuntimeInventory {
    $out = @()
    $seen = @{}
    foreach ($h in 'Machine64', 'Machine32') {
        $entries = Get-WdaUninstallEntries $h
        foreach ($x in @($entries)) {
            if ($x -isnot [hashtable]) { continue }
            $dn = ([string] $x['DisplayName']).Trim()
            if ($dn -notmatch '^Microsoft Visual C\+\+ (\d{4}(?:-\d{4})?)\s.*Redistributable') { continue }
            $family = $Matches[1]
            $arch = $(if ($dn -match '(?i)\b(x64|amd64)\b') { 'x64' } elseif ($dn -match '(?i)\barm64\b') { 'arm64' } elseif ($dn -match '(?i)\bx86\b') { 'x86' } elseif ($family -eq '2005') { 'x86' } else { 'unknown' })
            $ver = [string] $x['DisplayVersion']
            if (-not $ver -and $dn -match '\s-\s(\d+(?:\.\d+){1,3})\s*$') { $ver = $Matches[1] }
            $id = "$family|$arch|$ver|$dn".ToLowerInvariant()
            if ($seen.ContainsKey($id)) { continue }
            $seen[$id] = $true
            $out += , @{ family = $family; architecture = $arch; version = $ver; displayName = $dn; source = 'uninstall' }
        }
    }
    foreach ($r in @(@('X64', '64', 'x64'), @('X86', '32', 'x86'), @('ARM64', '64', 'arm64'))) {
        $key = "HKLM\SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\$($r[0])"
        $inst = Get-WdaRegistryValue $key 'Installed' $r[1]
        if ($inst -isnot [hashtable] -or -not $inst['Found'] -or [string] $inst['Value'] -ne '1') { continue }
        $v = Get-WdaRegistryValue $key 'Version' $r[1]
        $ver = $(if ($v -is [hashtable] -and $v['Found']) { ([string] $v['Value']).TrimStart('v') } else { '' })
        $out += , @{ family = '2015+'; architecture = $r[2]; version = $ver; displayName = "Visual C++ 2015+ runtime ($($r[2])), $key ($($r[1])-bit view)"; source = 'runtimeKey' }
    }
    return @($out | Sort-Object { $_.family }, { $_.architecture }, { $_.source }, { $_.version })
}

<#
    After the installer reported success (or WinGet reported the package as already installed):
    evidence -> Verified (the reported status stays); no evidence but a reason it may still appear
    (after a sign-in or restart, the user's profile not available, a pending restart, WinGet could
    not tell) -> Pending, re-checked later (a package whose evidence needs a restart becomes
    RequiresRestart, so the restart policy applies); otherwise -> Failed (status Succeeded, failure
    class Verification: a follow-up, never a success). Returns @{ Status; Message }.
#>
function Complete-WdaVerification {
    param([hashtable] $P, [hashtable] $Entry, [hashtable] $Context, [string] $LogFile, [string] $Reported)
    $v = Test-WdaVerification $P $Context $LogFile
    # Engine 1.11.0: a per-user installer (Squirrel/Electron and similar) can exit before its
    # installation is registered (the uninstall record, the shortcut, the AppX registration). Such a
    # package is checked again a few times, seconds apart, before anything else is concluded; the
    # downloads continue meanwhile. Only evidence counts, never the exit code.
    if ($v.Result -eq 'NotFound' -and $v.Spec.perUser -and $Reported -eq 'Succeeded') {
        for ($i = 0; $i -lt $script:RegistrationChecks -and $v.Result -eq 'NotFound'; $i++) {
            Wait-WdaPumping $script:RegistrationCheckSeconds
            $v = Test-WdaVerification $P $Context $LogFile
        }
        if ($v.Result -eq 'NotFound') {
            # Not yet: checked once more at the end of the queue (Invoke-WdaRegistrationCheck) before it is called unverified.
            Set-WdaVerification $Entry 'Pending' $v.Evidence $v.Note 'registration'
            return @{ Status = 'Succeeded'; Message = "The installer reported success; its per-user registration did not appear within $($script:RegistrationChecks * $script:RegistrationCheckSeconds) s and is checked again at the end of the application queue." }
        }
    }
    if ($v.Result -eq 'Verified') {
        Set-WdaVerification $Entry 'Verified' $v.Evidence $v.Note '' $v.Version
        return @{ Status = $Reported; Message = '' }
    }
    $wait = Get-WdaVerificationWait $v.Spec $v $Context
    if ($wait) {
        Set-WdaVerification $Entry 'Pending' $v.Evidence $v.Note $wait
        $msg = "The installer reported success; its installation evidence is expected after $(Get-WdaWaitText $wait) and is checked again then."
        if ($wait -eq 'restart' -and $v.Spec.after -eq 'restart') {
            $Entry.restart = 'verify'; $Entry.restartBoot = ''; $Entry.verifyAfterRestart = $true; $Entry.installBoot = Get-WdbBootTime
            return @{ Status = 'RequiresRestart'; Message = $msg }
        }
        return @{ Status = 'Succeeded'; Message = $msg }
    }
    Set-WdaVerification $Entry 'Failed' $v.Evidence $v.Note
    $msg = $(if ($Reported -eq 'AlreadyInstalled') { "WinGet reported it as already installed, but no installation evidence was found; verify it manually. $($v.Note)" }
             else { "WinGet reported success, but winget list and the package's installation evidence do not show it; verify it manually. $($v.Note)" })
    return @{ Status = 'Succeeded'; Message = $msg.Trim() }
}

<#
    Re-checks verifications without installing anything: by default the pending ones (the engine's
    next start after a sign-in or restart), with -All every package of the queue (-Mode Verify).
    -UpdateStatus (engine runs only) lets a package that waited for a restart become Succeeded once
    verified; -Mode Verify never changes a status, only the verification fields, outcome and
    detection. Returns the number of packages checked.
#>
function Test-WdaRestartedSinceInstall {
    param([hashtable] $Entry)
    # installBoot: the boot the installer that asked for a restart ran in (engine 1.6.0). A state
    # from an earlier engine has none: then only "Windows reports no pending restart" counts.
    $ib = [string] $Entry['installBoot']
    if ($ib -and $ib -ne 'unknown') { $now = Get-WdbBootTime; return ($now -ne 'unknown' -and -not (Test-WdaSameBoot $now $ib)) }
    return -not (Test-WdaRebootPending)
}

function Invoke-WdaReverification {
    param([hashtable] $Config, [hashtable] $Paths, [hashtable] $State, [object[]] $Queue, [switch] $All, [switch] $UpdateStatus)
    $ctx = New-WdaVerifyContext $State
    $checked = 0
    foreach ($p in @($Queue)) {
        $e = $State.packages[$p.key]
        if (-not $e -or [string] $e.status -in 'SkippedByUser', 'Installing' -or $p.interaction -eq 'required' -or (Test-WdaPackageSpec $p)) { continue }
        if (-not $All -and [string] $e['verification'] -ne 'Pending') { continue }
        $log = Join-Path $Paths.PackageLogs (($p.key -replace '[^A-Za-z0-9._+-]', '_') + '.log')
        $v = Test-WdaVerification $p $ctx $log
        $checked++
        $claimed = ([string] $e.status -in 'Succeeded', 'AlreadyInstalled') -or ([string] $e.status -eq 'RequiresRestart' -and [string] $e['verification'] -eq 'Pending')
        if ($v.Result -eq 'Verified' -and [string] $e.status -eq 'RequiresRestart' -and -not ($UpdateStatus -and (Test-WdaRestartedSinceInstall $e))) {
            # Many installers write their evidence before the restart they asked for: evidence alone
            # never clears a restart. It stays RequiresRestart (and Pending) until the computer has
            # restarted since the installation; -Mode Verify never clears it.
            Set-WdaVerification $e 'Pending' $v.Evidence 'Installation evidence found; the restart the installer asked for is still outstanding.' 'restart' $v.Version
        } elseif ($v.Result -eq 'Verified') {
            Set-WdaVerification $e 'Verified' $v.Evidence $v.Note '' $v.Version
            if ($UpdateStatus) {
                if ($e.status -eq 'RequiresRestart') { $e.restart = ''; $e.verifyAfterRestart = $false; Set-WdaPackage $e 'Succeeded' "Installed (verified after the restart: $(Get-WdaEvidenceText $v.Evidence))." }
                if ($e.failureClass -in 'Verification', 'RebootRequired') { $e.failureClass = '' }
            }
        } elseif ($claimed) {
            $wait = Get-WdaVerificationWait $v.Spec $v $ctx
            if ($wait) { Set-WdaVerification $e 'Pending' $v.Evidence $v.Note $wait }
            else {
                Set-WdaVerification $e 'Failed' $v.Evidence $v.Note
                if ($UpdateStatus -and $e.status -in 'Succeeded', 'AlreadyInstalled') { $e.failureClass = 'Verification' }
            }
        } else {
            Set-WdaVerification $e 'NotApplicable' @() $v.Note
        }
        Write-WdaLog ("  verify {0}: {1} -> {2}{3}" -f $p.name, $v.Result, $e.verification, $(if (@($v.Evidence).Count) { " ($(Get-WdaEvidenceText $v.Evidence))" } else { " ($($v.Note))" }))
    }
    return $checked
}

<#
    Engine 1.11.0: the end-of-queue check of per-user installations whose registration had not
    appeared right after their installer (verificationWait 'registration'). Evidence now ->
    Verified; still none -> Failed (status stays Succeeded, failure class Verification: a follow-up,
    never a success). Returns the number of packages checked.
#>
function Invoke-WdaRegistrationCheck {
    param([hashtable] $Config, [hashtable] $Paths, [hashtable] $State, [object[]] $Queue)
    $todo = @($Queue | Where-Object { $e = $State.packages[$_.key]; $e -and [string] $e['verification'] -eq 'Pending' -and [string] $e['verificationWait'] -eq 'registration' })
    if (-not $todo.Count) { return 0 }
    $ctx = New-WdaVerifyContext $State
    foreach ($p in $todo) {
        $e = $State.packages[$p.key]
        $log = Join-Path $Paths.PackageLogs (($p.key -replace '[^A-Za-z0-9._+-]', '_') + '.log')
        $v0 = Get-WdaNow
        $v = Test-WdaVerification $p $ctx $log
        Add-WdaTime $e 'verificationSeconds' ((Get-WdaNow) - $v0).TotalSeconds
        if ($v.Result -eq 'Verified') {
            Set-WdaVerification $e 'Verified' $v.Evidence $v.Note '' $v.Version
            if ($e.failureClass -eq 'Verification') { $e.failureClass = '' }
            Set-WdaPackage $e $e.status "Installed (its per-user registration appeared later: $(Get-WdaEvidenceText $v.Evidence))."
        } else {
            $wait = Get-WdaVerificationWait $v.Spec $v $ctx
            if ($wait) { Set-WdaVerification $e 'Pending' $v.Evidence $v.Note $wait }
            else {
                Set-WdaVerification $e 'Failed' $v.Evidence $v.Note
                $e.failureClass = 'Verification'
                Set-WdaPackage $e $e.status ("WinGet reported success, but no per-user installation evidence appeared, also at the end of the application queue; verify it manually. $($v.Note)".Trim())
            }
        }
        Write-WdaLog ("  registration check {0}: {1} -> {2}" -f $p.name, $v.Result, $e.verification)
    }
    return $todo.Count
}

<# -Mode Verify exit code: 20 = a verification failed or a package is not installed, 10 = pending, 0 = verified or not applicable. #>
function Get-WdaVerifyExitCode {
    param([hashtable] $State)
    $code = 0
    foreach ($e in @($State.packages.Values)) {
        $o = Get-WdaOutcome $e
        if ($o -in 'InstallerSucceededVerificationFailed', 'InstallationFailed') { return 20 }
        if (($o -in 'InstallerSucceededVerificationPending', 'RestartOrSignInRequired', 'NotAttemptedDeadline', 'InterruptedRetryable') -or (([string] $e.status -in 'Pending', 'Installing', 'NotAttempted') -and $o -ne 'InstalledVerified')) { $code = 10 }
    }
    return $code
}

<# Resolves winget.exe read-only (Invoke-WgbBootstrap -CheckOnly), for verification outside a run. #>
function Resolve-WdaWinGetReadOnly {
    param([hashtable] $Config)
    if ($script:WinGet -or -not (Get-Command Invoke-WgbBootstrap -ErrorAction SilentlyContinue)) { return }
    try {
        $b = Invoke-WgbBootstrap -CheckOnly -MinimumVersion ([string] $Config.minimumWinGetVersion)
        if ($b.Status -eq 'Healthy') { $script:WinGet = $b.Path }
    } catch { Write-WdaLog "WinGet check for verification failed: $($_.Exception.Message)" 'WARN' }
}

# ------------------------------------------------------------------------------------------------
# Engine 1.8.0: application runtime accounting. The limit (maxRuntimeHours) is a budget of active
# application work, not a wall clock: the clock starts when the engine processes its first package
# (never while it waits for Windows Update, drivers or the network), and only downloading,
# installing, verifying and retry pauses consume it. Waiting (install lock, network, other stages)
# and restarts are recorded separately and never count. The used time is folded into state.json at
# every save, so a restart neither restarts the clock nor counts the time the computer was down.
# ------------------------------------------------------------------------------------------------

function Get-WdaRuntimeLimitHours { param([hashtable] $Config) [Math]::Min(48.0, [Math]::Max(1.0, [double] $Config.maxRuntimeHours)) }

function Get-WdaRuntimeState {
    param([hashtable] $State)
    $r = $State['runtime']
    if ($r -isnot [System.Collections.IDictionary]) {
        $r = @{ startedUtc = $null; activeSeconds = 0.0; segmentUtc = $null; phase = ''; phases = @{}; restartRequestedUtc = $null; deadlineReachedUtc = $null; limitHours = 0.0; migrated = $false; sessions = 0 }
        # A state written by engine 1.7.0 or earlier: its wall-clock start is kept for the record; the active time starts at zero.
        if ($State['installStartUtc']) { $r.startedUtc = [string] $State['installStartUtc']; $r.migrated = $true }
        $State['runtime'] = $r
    }
    foreach ($k in 'startedUtc', 'segmentUtc', 'restartRequestedUtc', 'deadlineReachedUtc') { if (-not $r.Contains($k)) { $r[$k] = $null } }
    foreach ($k in 'activeSeconds', 'limitHours') { if (-not $r.Contains($k) -or $null -eq $r[$k]) { $r[$k] = 0.0 } }
    if (-not $r.Contains('phase') -or $null -eq $r['phase']) { $r['phase'] = '' }
    if (-not $r.Contains('sessions')) { $r['sessions'] = 0 }
    if ($r['phases'] -isnot [System.Collections.IDictionary]) { $r['phases'] = @{} }
    foreach ($k in $script:RuntimePhases) { if (-not $r['phases'].Contains($k) -or $null -eq $r['phases'][$k]) { $r['phases'][$k] = 0.0 } }
    return $r
}

<# Adds the time since the open segment began to its phase (and to the budget when the phase counts). #>
function Update-WdaRuntimeClock {
    param([hashtable] $State)
    $r = Get-WdaRuntimeState $State
    if (-not $r['segmentUtc'] -or -not $r['phase']) { return $r }
    $now = Get-WdaNow
    $sec = [Math]::Max(0.0, ($now - (ConvertTo-WdaDate $r['segmentUtc'])).TotalSeconds)
    $r.phases[$r.phase] = [double] $r.phases[$r.phase] + $sec
    if ($r.phase -in $script:CountedPhases) { $r.activeSeconds = [double] $r.activeSeconds + $sec }
    $r.segmentUtc = $now.ToString('o')
    return $r
}

<#
    At every engine start: a segment left open by the previous process (a crash, a power loss or a
    restart) is closed without counting the time since its last save; the time since a restart was
    requested is recorded as "restarting". Accounting resumes in phase 'waiting' if the clock runs.
#>
function Open-WdaRuntimeSession {
    param([hashtable] $Config, [hashtable] $State)
    $r = Get-WdaRuntimeState $State
    $now = Get-WdaNow
    $r.limitHours = Get-WdaRuntimeLimitHours $Config
    $r.segmentUtc = $null; $r.phase = ''
    if ($r['restartRequestedUtc']) {
        $r.phases['restarting'] = [double] $r.phases['restarting'] + [Math]::Max(0.0, ($now - (ConvertTo-WdaDate $r.restartRequestedUtc)).TotalSeconds)
        $r.restartRequestedUtc = $null
    }
    if ($r['startedUtc']) { $r.sessions = [int] $r.sessions + 1; $r.phase = 'waiting'; $r.segmentUtc = $now.ToString('o') }
}

<# Starts the clock (first package actually processed); later calls only make sure a segment is open. #>
function Start-WdaRuntime {
    param([hashtable] $Config, [hashtable] $State, [string] $Phase = 'installing')
    $r = Get-WdaRuntimeState $State
    $now = Get-WdaNow
    $r.limitHours = Get-WdaRuntimeLimitHours $Config
    if (-not $r['startedUtc']) {
        $r.startedUtc = $now.ToString('o'); $r.sessions = 1
        Write-WdaLog ("Application runtime clock started: {0} h of active application work (downloading, installing, verifying); waiting and restarts do not count." -f $r.limitHours)
    }
    if (-not $State['installStartUtc']) { $State.installStartUtc = $r.startedUtc }
    if (-not $r['segmentUtc']) { $r.phase = $Phase; $r.segmentUtc = $now.ToString('o') }
    elseif ($r.phase -ne $Phase) { Set-WdaRuntimePhase $State $Phase }
}

function Set-WdaRuntimePhase {
    param([hashtable] $State, [string] $Phase)
    $r = Get-WdaRuntimeState $State
    if (-not $r['startedUtc']) { return }
    [void] (Update-WdaRuntimeClock $State)
    $r.phase = $Phase
    $r.segmentUtc = (Get-WdaNow).ToString('o')
}

function Get-WdaRuntimeUsedSeconds { param([hashtable] $State) [double] (Update-WdaRuntimeClock $State).activeSeconds }

function Test-WdaDeadline {
    param([hashtable] $Config, [hashtable] $State)
    $r = Get-WdaRuntimeState $State
    if (-not $r['startedUtc']) { return $false }
    (Get-WdaRuntimeUsedSeconds $State) -ge ((Get-WdaRuntimeLimitHours $Config) * 3600.0)
}

<# Recorded before a restart (requested or started by an installer); the next start books it as "restarting". #>
function Set-WdaRuntimeRestart {
    param([hashtable] $State)
    $r = Get-WdaRuntimeState $State
    Close-WdaRuntimeSegment $State
    $r.restartRequestedUtc = (Get-WdaNow).ToString('o')
}

<# Books the open segment and closes it (no phase runs until the next start opens one). #>
function Close-WdaRuntimeSegment {
    param([hashtable] $State)
    $r = Update-WdaRuntimeClock $State
    $r.segmentUtc = $null; $r.phase = ''
}

<# The runtime block of status.json and result.json (minutes, one decimal). #>
function Get-WdaRuntimeSummary {
    param([hashtable] $State)
    $r = Update-WdaRuntimeClock $State
    $m = { param($s) [Math]::Round([double] $s / 60.0, 1) }
    $phases = [ordered]@{}
    foreach ($k in $script:RuntimePhases) { $phases[$k] = & $m $r.phases[$k] }
    [ordered]@{
        startedUtc = $r['startedUtc']; usedMinutes = (& $m $r.activeSeconds); limitMinutes = [Math]::Round([double] $r.limitHours * 60.0, 1)
        remainingMinutes = $(if ([double] $r.limitHours -gt 0) { [Math]::Max(0.0, (& $m ([double] $r.limitHours * 3600.0 - [double] $r.activeSeconds))) } else { $null })
        phase = [string] $r.phase; phasesMinutes = $phases; sessions = [int] $r.sessions; deadlineReachedUtc = $r['deadlineReachedUtc']; migrated = [bool] $r['migrated']
    }
}

<#
    Engine 1.8.0: what to do with the packages left when the runtime budget is used up. Nothing is
    called a failure that did not fail: a package never started, or already downloaded, is
    NotAttempted (outcome NotAttemptedDeadline); one whose attempt was interrupted or that was
    waiting for an automatic retry is NotAttempted as well, with outcome InterruptedRetryable. Both
    are retryable by the recovery tool (RetryFailed / Resume), which reuses verified cached installers.
#>
function Set-WdaDeadlineReached {
    param([hashtable] $Config, [hashtable] $State, [object[]] $Pending)
    $r = Get-WdaRuntimeState $State
    if (-not $r['deadlineReachedUtc']) { $r.deadlineReachedUtc = (Get-WdaNow).ToString('o') }
    $h = Get-WdaRuntimeLimitHours $Config
    foreach ($p in $Pending) {
        $e = $State.packages[$p.key]
        $dl = Get-WdaDownload $e
        $kind = $(if ($e['interrupted']) { 'interrupted' } elseif ([int] $e.attempts -gt 0 -or $e['nextAttemptUtc']) { 'retry' } elseif ($dl.status -eq 'Verified') { 'downloaded' } else { 'notStarted' })
        $e.deadlineState = $kind
        $e.failureClass = 'Deadline'; $e.retryable = $true; $e.nextAttemptUtc = $null; $e.waitingFor = ''
        $msg = switch ($kind) {
            'interrupted' { "Not finished: its attempt was interrupted and the application runtime limit ($h h of active work) was reached before it could be checked again. Eligible for retry." }
            'retry' { "Not finished: attempt $($e.attempts) failed ($($e.message.TrimEnd('.'))) and the runtime limit ($h h of active work) was reached before the next automatic attempt. Eligible for retry." }
            'downloaded' { "Not attempted: the application runtime limit ($h h of active work) was reached. Its installer is downloaded and verified; the recovery tool installs it from the cache." }
            default { "Not attempted: the application runtime limit ($h h of active work) was reached before this package's turn. This is not an installation failure." }
        }
        Set-WdaPackage $e 'NotAttempted' $msg
    }
}

# ------------------------------------------------------------------------------------------------
# Engine 1.8.0: download-first pipeline. WinGet packages are downloaded ahead with "winget download"
# (WinGet resolves the package, selects the installer with the same arguments as "winget install"
# and verifies its SHA-256), a bounded number at a time, into a managed cache; the engine checks the
# hash against WinGet's manifest again before every use. The engine never runs an installer itself:
# before "winget install" it places the verified file where WinGet's own install flow looks for an
# installer that was downloaded separately (DownloadFlow.cpp CheckForExistingInstaller:
# %TEMP%\WinGet\<Id>.<Version>\<sha256>, hash checked again by WinGet). WinGet then installs it
# exactly as it installs anything (switches, MsiInstallProduct, dependencies, exit codes, its own
# records); when the file does not match (another version, another installer) WinGet simply
# downloads again. Installations stay one at a time under the machine-wide install lock.
# ------------------------------------------------------------------------------------------------

$script:WdaDownloads = @{}
$script:WdaPumpContext = $null
$script:WdaLastHeartbeat = [DateTime]::MinValue
$script:WdaInstalledIndex = $null
$script:WdaUseIndex = $false
$script:WdaStatusPhase = ''
$script:WdaStatusDetail = ''
$script:WdaPhaseSince = ''
$script:SafePath = '^[A-Za-z]:\\[A-Za-z0-9._\\-]{1,220}$'
function Get-WdaDownloadSettings {
    param([hashtable] $Config)
    $d = $(if ($Config.ContainsKey('downloadFirst') -and $Config['downloadFirst'] -is [System.Collections.IDictionary]) { $Config['downloadFirst'] } else { @{} })
    $num = { param($k, $def, $min, $max) $v = $(if ($d.Contains($k) -and $null -ne $d[$k]) { [double] $d[$k] } else { [double] $def }); [Math]::Min([double] $max, [Math]::Max([double] $min, $v)) }
    $flag = { param($k, $def) if ($d.Contains($k) -and $null -ne $d[$k]) { [bool] $d[$k] } else { [bool] $def } }
    @{
        enabled                = (& $flag 'enabled' $true)
        prefetchDuringUpdates  = (& $flag 'prefetchDuringUpdates' $true)
        installFromCache       = (& $flag 'installFromCache' $true)
        concurrentDownloads    = [int] (& $num 'concurrentDownloads' 3 1 6)
        maxCacheGB             = (& $num 'maxCacheGB' 20 1 500)
        reserveFreeGB          = (& $num 'reserveFreeGB' 15 2 200)
        downloadTimeoutMinutes = [int] (& $num 'downloadTimeoutMinutes' 30 5 180)
    }
}

function Get-WdaDownload {
    param([hashtable] $Entry)
    if ($Entry['download'] -isnot [System.Collections.IDictionary]) { $Entry['download'] = @{ status = ''; plan = ''; planReason = ''; attempts = 0; message = '' } }
    $d = $Entry['download']
    foreach ($k in 'status', 'plan', 'planReason', 'message') { if (-not $d.Contains($k) -or $null -eq $d[$k]) { $d[$k] = '' } }
    if (-not $d.Contains('attempts')) { $d['attempts'] = 0 }
    return $d
}

function Get-WdaCacheName { param([string] $Key) ($Key -replace '[^A-Za-z0-9._-]', '_') }

<# The WinGet version (major.minor) the bootstrap found, or $null. #>
function Get-WdaWinGetVersion {
    param([hashtable] $State)
    $v = $(if ($State['bootstrap'] -is [System.Collections.IDictionary]) { [string] $State.bootstrap['version'] } else { '' })
    if ($v -match '(\d+)\.(\d+)') { return [version] "$($Matches[1]).$($Matches[2])" }
    return $null
}

<# '' when the package can be downloaded ahead, otherwise the reason it is installed online. #>
function Test-WdaDownloadEligible {
    param([hashtable] $P, [hashtable] $Config, [hashtable] $State, [hashtable] $Paths)
    $s = Get-WdaDownloadSettings $Config
    if (-not $s.enabled) { return 'download-first is turned off' }
    if ($P.source -eq 'msstore') { return 'Microsoft Store packages install online (winget download needs Microsoft Entra ID for Store packages)' }
    if ($P.source -ne 'winget') { return "source $($P.source) installs online" }
    if ($P.interaction -eq 'required') { return 'needs a person' }
    $v = Get-WdaWinGetVersion $State
    if ($v -and $v -lt [version] '1.8') { return "WinGet $v has no download command (1.8 or later)" }
    if ([string] $Paths.Cache -cnotmatch $script:SafePath) { return 'the cache folder path contains characters WinGet arguments may not have' }
    return ''
}

function Get-WdaDownloadArguments {
    param([hashtable] $P, [string] $Directory)
    $a = @('download', '--id', $P.packageIdentifier, '--exact', '--source', $P.source)
    if ($P.version) { $a += @('--version', $P.version) }
    if ($P.scope) { $a += @('--scope', $P.scope) }
    # Dependencies are left to "winget install": a package that has any is installed online.
    $a += @('--download-directory', $Directory, '--skip-dependencies', '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity')
    , $a
}

<# Removes a folder inside the cache (never a link, never outside it). #>
function Remove-WdaCacheFolder {
    param([hashtable] $Paths, [string] $Dir)
    if (-not $Dir -or -not (Test-Path -LiteralPath $Dir -PathType Container)) { return }
    try {
        $base = [IO.Path]::GetFullPath($Paths.Cache).TrimEnd('\') + '\'
        $item = Get-Item -LiteralPath $Dir -Force
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { return }
        $full = [IO.Path]::GetFullPath($item.FullName).TrimEnd('\')
        if (-not $full.StartsWith($base, [StringComparison]::OrdinalIgnoreCase) -or $full.Substring($base.Length).Contains('\')) { return }
        Remove-Item -LiteralPath $full -Recurse -Force
    } catch { Write-WdaLog "Cache folder $Dir not removed: $($_.Exception.Message)" 'WARN' }
}

<#
    At every start: the cache folder exists; partial downloads (a download interrupted by a restart
    or a crash) are removed; a download recorded as running has no process any more and starts
    again; a verified download whose files are gone is forgotten; folders no package refers to are
    removed. Verified downloads of packages still to install are kept (they are re-hashed before use).
#>
function Initialize-WdaDownloadCache {
    param([hashtable] $Paths, [hashtable] $State)
    if (-not (Test-Path -LiteralPath $Paths.Cache)) { New-Item -ItemType Directory -Path $Paths.Cache -Force | Out-Null }
    $keep = @{}
    # Engine 1.12.0: the security stage's installers downloaded ahead (status Pending: never installed here) are kept the same way.
    foreach ($e in @($State.packages.Values) + @(Get-WdaPrefetchEntries $State)) {
        if ($e -isnot [hashtable] -or $e['download'] -isnot [System.Collections.IDictionary]) { continue }
        $dl = Get-WdaDownload $e
        if ($dl.status -eq 'Downloading') { $dl.status = ''; $dl.message = 'The previous download was interrupted; it starts again.' }
        if ($dl.status -eq 'Verified') {
            if ($dl['installer'] -and (Test-Path -LiteralPath ([string] $dl.installer) -PathType Leaf) -and $e.status -in 'Pending', 'NotAttempted') { $keep[(Split-Path -Leaf ([string] $dl.dir)).ToLowerInvariant()] = $true }
            elseif ($e.status -in 'Pending', 'NotAttempted') { $dl.status = ''; $dl.message = 'The cached installer is gone; it is downloaded again.' }
        }
    }
    foreach ($d in @(Get-ChildItem -LiteralPath $Paths.Cache -Directory -Force -ErrorAction SilentlyContinue)) {
        if (-not $keep.ContainsKey($d.Name.ToLowerInvariant())) { Remove-WdaCacheFolder $Paths $d.FullName }
    }
}

<# Exactly one installer and its manifest in a download folder, or $null. #>
function Find-WdaDownloadedFiles {
    param([string] $Dir)
    if (-not (Test-Path -LiteralPath $Dir -PathType Container)) { return $null }
    $all = @(Get-ChildItem -LiteralPath $Dir -Force -ErrorAction SilentlyContinue)
    if (@($all | Where-Object { $_.PSIsContainer -or ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) }).Count) { return $null }
    $yaml = @($all | Where-Object { $_.Extension -ieq '.yaml' })
    $other = @($all | Where-Object { $_.Extension -ine '.yaml' })
    if ($yaml.Count -ne 1 -or $other.Count -ne 1) { return $null }
    @{ Manifest = $yaml[0].FullName; Installer = $other[0].FullName; Bytes = [int64] $other[0].Length }
}

# --- WinGet's merged manifest (the YAML "winget download" writes next to the installer) ---------

function Get-WdaIndent { param([string] $Line) $Line.Length - $Line.TrimStart(' ').Length }

function ConvertFrom-WdaYamlScalar {
    param([string] $Value)
    $v = $Value.Trim()
    if ($v -match "^'(.*)'$") { return ($Matches[1] -replace "''", "'") }
    if ($v -match '^"(.*)"$') { return ($Matches[1] -replace '\\"', '"' -replace '\\\\', '\') }
    return $v
}

<# The lines that belong to the key on line $Index (deeper indentation, or "- " items at the same indentation). #>
function Get-WdaYamlChildren {
    param([string[]] $Lines, [int] $Index)
    $ind = Get-WdaIndent $Lines[$Index]
    $out = New-Object System.Collections.Generic.List[string]
    for ($i = $Index + 1; $i -lt $Lines.Count; $i++) {
        $l = $Lines[$i]
        if (-not $l.Trim()) { continue }
        $li = Get-WdaIndent $l
        if ($li -gt $ind -or ($li -eq $ind -and $l.Substring($li).StartsWith('- '))) { $out.Add($l) } else { break }
    }
    # Unrolled: every caller collects the lines with @() (or pipes them line by line).
    $out.ToArray()
}

<# Keys of one mapping level (exact indentation): name -> @{ Value; Index }. #>
function Get-WdaYamlKeys {
    param([string[]] $Lines, [int] $Indent)
    $map = @{}
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        $l = $Lines[$i]
        if ((Get-WdaIndent $l) -ne $Indent) { continue }
        if ($l.Substring($Indent) -match '^([A-Za-z][A-Za-z0-9]*):(\s+(.*))?$') {
            if (-not $map.ContainsKey($Matches[1])) { $map[$Matches[1]] = @{ Value = $(if ($Matches[3]) { ConvertFrom-WdaYamlScalar $Matches[3] } else { '' }); Index = $i } }
        }
    }
    $map
}

<#
    Reads what the engine needs from the merged WinGet manifest "winget download" writes next to the
    installer: identity and version (WinGet's folder name for the installer), the SHA-256 it verified,
    and installer type, scope and dependencies (recorded). Root-level installer fields are defaults.
    How the installer runs is never read from here: winget install decides that. Returns @{ Valid;
    Reason; InstallerCount; PackageIdentifier; PackageVersion; InstallerType; NestedInstallerType;
    Sha256; Scope; HasDependencies }.
#>
function Read-WdaInstallerManifest {
    param([string] $Path)
    $m = @{ Valid = $false; Reason = ''; InstallerCount = 0; PackageIdentifier = ''; PackageVersion = ''; InstallerType = ''; NestedInstallerType = ''; Sha256 = ''; Scope = ''; HasDependencies = $false; InstallerUrl = '' }
    try { $lines = @([IO.File]::ReadAllLines($Path, [Text.Encoding]::UTF8) | ForEach-Object { $_.TrimEnd() }) } catch { $m.Reason = "manifest unreadable: $($_.Exception.Message)"; return $m }
    $root = Get-WdaYamlKeys $lines 0
    if ($root.ContainsKey('PackageIdentifier')) { $m.PackageIdentifier = $root['PackageIdentifier'].Value }
    if ($root.ContainsKey('PackageVersion')) { $m.PackageVersion = $root['PackageVersion'].Value }
    if (-not $root.ContainsKey('Installers')) { $m.Reason = 'the manifest has no Installers section'; return $m }
    $items = @(Get-WdaYamlChildren $lines $root['Installers'].Index)
    $starts = @(for ($i = 0; $i -lt $items.Count; $i++) { if ((Get-WdaIndent $items[$i]) -eq 0 -and $items[$i].StartsWith('- ')) { $i } })
    $m.InstallerCount = $starts.Count
    if ($starts.Count -ne 1) { $m.Reason = "the manifest lists $($starts.Count) installers, not exactly one"; return $m }
    $item = @($items | ForEach-Object { if ((Get-WdaIndent $_) -eq 0 -and $_.StartsWith('- ')) { '  ' + $_.Substring(2) } else { $_ } })
    $inst = Get-WdaYamlKeys $item 2
    # Installer level first, then the root-level default.
    $field = {
        param([string] $Name)
        if ($inst.ContainsKey($Name)) { return @{ Lines = $item; At = $inst[$Name]; Indent = 2 } }
        if ($root.ContainsKey($Name)) { return @{ Lines = $lines; At = $root[$Name]; Indent = 0 } }
        return $null
    }
    $scalar = { param([string] $Name) $f = & $field $Name; if ($f) { [string] $f.At.Value } else { '' } }
    $m.InstallerType = (& $scalar 'InstallerType').ToLowerInvariant()
    $m.NestedInstallerType = (& $scalar 'NestedInstallerType').ToLowerInvariant()
    $m.Sha256 = (& $scalar 'InstallerSha256').ToUpperInvariant()
    # Engine 1.9.0: where WinGet downloaded it from (the manifest's own record; for the audit only).
    $m.InstallerUrl = ConvertTo-WdaSafeUrl (& $scalar 'InstallerUrl')
    $m.Scope = (& $scalar 'Scope').ToLowerInvariant()
    $dep = & $field 'Dependencies'
    if ($dep -and @(Get-WdaYamlChildren $dep.Lines $dep.At.Index).Count) { $m.HasDependencies = $true }
    if (& $field 'NestedInstallerFiles') { if (-not $m.NestedInstallerType) { $m.NestedInstallerType = 'nested' } }
    if (-not $m.InstallerType) { $m.Reason = 'the manifest names no installer type'; return $m }
    if ($m.Sha256 -notmatch '^[0-9A-F]{64}$') { $m.Reason = 'the manifest has no valid installer SHA-256'; return $m }
    $m.Valid = $true
    return $m
}

# --- System adapters of the pipeline (replaced by the tests) ----------------------------------------

<# Starts one "winget download" (validated tokens, no shell). Returns a handle for Get-WdaDownloadProcessResult. #>
function Start-WdaDownloadProcess {
    param([string[]] $Arguments, [string] $LogFile = '')
    foreach ($t in $Arguments) { if ($t -cnotmatch $script:SafeToken -and $t -cnotmatch $script:SafePath) { throw "Refusing unsafe WinGet argument '$t'." } }
    if (-not $script:WinGet) { throw 'WinGet path not resolved.' }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $script:WinGet; $psi.Arguments = $Arguments -join ' '
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $proc = [System.Diagnostics.Process]::Start($psi)
    @{ Process = $proc; Stdout = $proc.StandardOutput.ReadToEndAsync(); Stderr = $proc.StandardError.ReadToEndAsync(); Arguments = $psi.Arguments; Log = $LogFile }
}

<# $null while the download runs; then @{ ExitCode; Output }. #>
function Get-WdaDownloadProcessResult {
    param([hashtable] $Handle)
    if (-not $Handle.Process.HasExited) { return $null }
    $Handle.Process.WaitForExit()
    $text = ($Handle.Stdout.Result + $Handle.Stderr.Result) -replace '[\u2580-\u259F\u2800-\u28FF]', '' -replace "(?m)^\s*[-\\|/]\s*$", ''
    if ($Handle.Log) { try { [IO.File]::AppendAllText($Handle.Log, ("`r`n> winget {0}`r`n{1}`r`nexit {2}`r`n" -f $Handle.Arguments, $text.Trim(), (Format-WdaHResult $Handle.Process.ExitCode))) } catch { } }
    @{ ExitCode = $Handle.Process.ExitCode; Output = $text }
}

function Stop-WdaDownloadProcess { param([hashtable] $Handle) try { if (-not $Handle.Process.HasExited) { $Handle.Process.Kill(); [void] $Handle.Process.WaitForExit(10000) } } catch { } }

<# Free bytes on the drive of $Path, or $null when unknown. #>
function Get-WdaFreeBytes {
    param([string] $Path)
    try { return [int64] (New-Object IO.DriveInfo ([IO.Path]::GetPathRoot([IO.Path]::GetFullPath($Path)))).AvailableFreeSpace } catch { return $null }
}

<#
    One "winget export" for the whole queue: the packages WinGet already correlates with a source.
    Used only for the pre-installation check (a package in it is installed; one that is not still
    gets the other evidence probes), so 100+ packages do not each start "winget list". Returns a
    set of source:id keys, or $null (then every package is checked with winget list as before).
#>
function Get-WdaInstalledIndex {
    param([hashtable] $Paths)
    $file = Join-Path $Paths.Root 'installed-index.json'
    if ($file -cnotmatch $script:SafePath -or -not $script:WinGet) { return $null }
    try {
        if (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file -Force }
        $r = Invoke-WdaWinGet @('export', '--output', $file, '--accept-source-agreements', '--disable-interactivity') 10 (Join-Path $Paths.PackageLogs 'installed-index.log')
        if ($r.TimedOut -or -not (Test-Path -LiteralPath $file)) { return $null }
        $set = @{}
        foreach ($n in @(Read-WdaNativePackages $file)) { $set[(Get-WdaKey $n.source $n.packageIdentifier)] = $true }
        return $set
    } catch { Write-WdaLog "Installed-package index unavailable ($($_.Exception.Message)); checking packages one by one." 'WARN'; return $null }
}

<# WinGet's record for the verification: from the index during the pre-installation check, else winget list. #>
function Test-WdaInstalledFast {
    param([hashtable] $P, [string] $LogFile = '')
    if ($script:WdaUseIndex -and $script:WdaInstalledIndex -is [hashtable]) { return $script:WdaInstalledIndex.ContainsKey((Get-WdaKey $P.source $P.packageIdentifier)) }
    Test-WdaInstalled $P $LogFile
}

# --- The pipeline ---------------------------------------------------------------------------------

<#
    Engine 1.12.0: the security stage's installers downloaded ahead by the main run (configuration
    "prefetchOnly"; the security run's own configuration has none). One entry per package in
    $State.prefetch, keyed 'prefetch:<source>:<id>', with status Pending (never installed here) and
    the usual download record. Only WinGet-source packages with a valid identifier, version and scope.
    Without -Config: the entries already in the state (cache reconciliation). Callers collect with @().
#>
function Get-WdaPrefetchEntries {
    param([hashtable] $State, [hashtable] $Config = $null)
    if ($State['prefetch'] -isnot [System.Collections.IDictionary]) { $State['prefetch'] = @{} }
    # Unrolled output: callers collect it with @().
    if (-not $Config) { return @($State.prefetch.Values | Where-Object { $_ -is [hashtable] }) }
    $list = @()
    foreach ($p in @($Config['prefetchOnly'])) {
        if ($p -isnot [System.Collections.IDictionary]) { continue }
        $spec = @{ packageIdentifier = [string] $p['packageIdentifier']; source = [string] $p['source']; version = [string] $p['version']; scope = [string] $p['scope']; method = 'winget' }
        if ($spec.source -ne 'winget' -or (Test-WdaPackageSpec $spec)) { continue }
        $pk = Get-WdaKey $spec.source $spec.packageIdentifier
        $k = "prefetch:$pk"
        $e = $State.prefetch[$k]
        if ($e -isnot [hashtable]) { $e = @{ key = $k; status = 'Pending'; events = @() }; $State.prefetch[$k] = $e }
        $e['packageKey'] = $pk; $e['packageIdentifier'] = $spec.packageIdentifier; $e['source'] = 'winget'; $e['version'] = $spec.version; $e['scope'] = $spec.scope
        $e['interaction'] = 'silent'; $e['method'] = 'winget'
        $e['name'] = $(if ($p['displayName']) { Protect-WdaText ([string] $p['displayName']) 100 } else { $spec.packageIdentifier })
        $list += , $e
    }
    return $list
}

<# Engine 1.12.0: a download job's entry: a package of the queue, or a prefetch entry. #>
function Get-WdaDownloadEntry {
    param([hashtable] $State, [string] $Key)
    $e = $State.packages[$Key]
    if (-not $e -and $Key.StartsWith('prefetch:') -and $State['prefetch'] -is [System.Collections.IDictionary]) { $e = $State.prefetch[$Key] }
    return $e
}

<#
    Engine 1.12.0: for the security run (data folder <dataRoot>\Security, task SecuritySoftware) the
    main run's cache folder where it downloaded this package ahead; '' for any other run.
#>
function Get-WdaPrefetchSource {
    param([hashtable] $Config, [string] $Key)
    $root = [string] $Config.dataRoot
    if ((Split-Path -Leaf $root) -ne 'Security' -or [string] $Config.taskName -ne 'SecuritySoftware') { return '' }
    Join-Path (Join-Path (Join-Path (Split-Path -Parent $root) 'Applications') 'cache') (Get-WdaCacheName "prefetch:$Key")
}

<#
    Engine 1.12.0 (security run): takes the verified download the main run made ahead for this package
    (moved, never copied, so it exists once) and completes it like a download of its own: the SHA-256
    is checked again against WinGet's manifest, and winget install checks it once more. Only a folder
    with exactly one installer and its manifest, for this identifier (and the configured version, if
    any), not a link. Returns $true when the package's download was settled this way.
#>
function Invoke-WdaPrefetchAdoption {
    param([hashtable] $Config, [hashtable] $Paths, [hashtable] $P, [hashtable] $Entry, [string] $Partial, [string] $Final, [hashtable] $Settings)
    $src = Get-WdaPrefetchSource $Config ([string] $P.key)
    if (-not $src -or -not (Test-Path -LiteralPath $src -PathType Container)) { return $false }
    try { if ((Get-Item -LiteralPath $src -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { return $false } } catch { return $false }
    $f = Find-WdaDownloadedFiles $src
    if (-not $f) { return $false }
    $man = Read-WdaInstallerManifest $f.Manifest
    if (-not $man.Valid -or $man.PackageIdentifier -ne [string] $P.packageIdentifier -or ($P.version -and $man.PackageVersion -ne [string] $P.version)) { return $false }
    $dl = Get-WdaDownload $Entry
    try { Move-Item -LiteralPath $src -Destination $Partial -Force } catch { Write-WdaLog "  the installer downloaded ahead for $($Entry.name) could not be taken over ($($_.Exception.Message)); it is downloaded now." 'WARN'; return $false }
    $dl.status = 'Downloading'; $dl.startedUtc = (Get-WdaNow).ToString('o'); $dl.attempts = [int] $dl.attempts + 1; $dl.message = ''; $dl.prefetched = $true
    Add-WdaEvent $Entry 'Download not needed: the installer was downloaded ahead during the main deployment; its SHA-256 is checked again'
    Write-WdaLog "  $($Entry.name): using the installer downloaded ahead during the main deployment."
    Complete-WdaDownloadJob $Paths $Entry @{ Partial = $Partial; Final = $Final } @{ ExitCode = 0; Output = '' } $Settings
    return $true
}

<# Engine 1.12.0 (main run): running downloads of the security stage's installers finish (bounded) before the stage stops its downloads. #>
function Complete-WdaPrefetchDownloads {
    param([hashtable] $Config, [hashtable] $Paths, [hashtable] $State)
    $keys = @($script:WdaDownloads.Keys | Where-Object { ([string] $_).StartsWith('prefetch:') })
    if (-not $keys.Count) { return }
    $s = Get-WdaDownloadSettings $Config
    Write-WdaLog "Letting $($keys.Count) download(s) for the security software finish (at most $($s.downloadTimeoutMinutes) min); nothing is installed."
    $until = (Get-WdaNow).AddMinutes($s.downloadTimeoutMinutes)
    while ((Get-WdaNow) -lt $until) {
        $left = 0
        foreach ($k in $keys) {
            if (-not $script:WdaDownloads.ContainsKey($k)) { continue }
            $job = $script:WdaDownloads[$k]
            $res = Get-WdaDownloadProcessResult $job.Handle
            if ($null -eq $res) { $left++; continue }
            $script:WdaDownloads.Remove($k)
            $e = Get-WdaDownloadEntry $State $k
            if ($e) { Complete-WdaDownloadJob $Paths $e $job $res $s } else { Remove-WdaCacheFolder $Paths $job.Partial }
        }
        if (-not $left) { break }
        Update-WdaHeartbeat
        Wait-Wda 5
    }
}

function Get-WdaCachedBytes {
    param([hashtable] $State)
    [double] (@(@($State.packages.Values) + @(Get-WdaPrefetchEntries $State) | Where-Object { $_ -is [hashtable] -and $_['download'] -is [System.Collections.IDictionary] -and $_.download['status'] -eq 'Verified' } | ForEach-Object { [double] $_.download['bytes'] }) | Measure-Object -Sum).Sum
}

<# A finished (or overdue) download: verified and moved into place, or failed (the package then installs online). #>
function Complete-WdaDownloadJob {
    param([hashtable] $Paths, [hashtable] $Entry, [hashtable] $Job, [hashtable] $Result, [hashtable] $Settings)
    $dl = Get-WdaDownload $Entry
    $now = Get-WdaNow
    $dl.endUtc = $now.ToString('o')
    $dl.seconds = [Math]::Round([Math]::Max(0.0, ($now - (ConvertTo-WdaDate $dl.startedUtc)).TotalSeconds), 1)
    $fail = {
        param([string] $Why, [string] $Code = '')
        $dl.status = 'Failed'; $dl.plan = 'online'; $dl.planReason = 'the download did not complete'; $dl.message = $Why; $dl.exitCode = $Code
        Remove-WdaCacheFolder $Paths $Job.Partial
        Write-WdaLog "  download of $($Entry.name) failed: $Why It is installed with winget install instead." 'WARN'
        Add-WdaEvent $Entry "Download failed: $Why WinGet downloads it again during the installation (and checks the hash itself)."
    }
    if ($Result['TimedOut']) { & $fail "It did not finish within $($Settings.downloadTimeoutMinutes) min."; $dl.timedOut = $true; return }
    if ($null -eq $Result['ExitCode'] -or [int64] $Result.ExitCode -ne 0) {
        $m = ConvertFrom-WdaExitCode $Result['ExitCode']
        & $fail "$($m.Message)" $m.Code
        if ($m.Code -eq '0x8A150011') { $dl.hashMismatch = $true }
        return
    }
    $f = Find-WdaDownloadedFiles $Job.Partial
    if (-not $f) { & $fail 'The download folder does not hold exactly one installer and its manifest.'; return }
    $man = Read-WdaInstallerManifest $f.Manifest
    if (-not $man.Valid) { & $fail "WinGet's manifest is not usable: $($man.Reason)."; return }
    if ($Entry['packageIdentifier'] -and $man.PackageIdentifier -ne [string] $Entry['packageIdentifier']) { & $fail "The manifest is for $($man.PackageIdentifier), not $($Entry['packageIdentifier'])."; return }
    # Engine 1.9.0: what was downloaded, from where (the manifest's record), and both hashes.
    $dl.installerUrl = $man.InstallerUrl
    $dl.fileName = Protect-WdaText (Split-Path -Leaf $f.Installer) 160
    $dl.expectedSha256 = $man.Sha256
    $h0 = Get-WdaNow
    $hash = Get-WdaFileHash $f.Installer
    # Engine 1.11.0 (timing): the engine's own SHA-256 check of the download.
    $dl.hashSeconds = [Math]::Round([Math]::Max(0.0, ((Get-WdaNow) - $h0).TotalSeconds), 1)
    $dl.actualSha256 = $hash
    if ($hash -ne $man.Sha256) { $dl.hashStatus = 'Mismatch'; & $fail "The installer's SHA-256 ($hash) differs from WinGet's manifest ($($man.Sha256)); it was deleted and is never run."; return }
    $dl.hashStatus = 'Verified'
    $dl.signature = Get-WdaInstallerSignature $f.Installer
    Remove-WdaCacheFolder $Paths $Job.Final
    try { Move-Item -LiteralPath $Job.Partial -Destination $Job.Final -Force } catch { & $fail "The verified download could not be moved into the cache: $($_.Exception.Message)"; return }
    $dl.status = 'Verified'
    $dl.dir = $Job.Final
    $dl.installer = Join-Path $Job.Final (Split-Path -Leaf $f.Installer)
    $dl.manifest = Join-Path $Job.Final (Split-Path -Leaf $f.Manifest)
    $dl.bytes = $f.Bytes; $dl.sha256 = $hash; $dl.installerType = $man.InstallerType; $dl.version = $man.PackageVersion; $dl.verifiedUtc = $now.ToString('o')
    $dl.packageIdentifier = $man.PackageIdentifier; $dl.hasDependencies = [bool] $man.HasDependencies
    $stage = Get-WdaWinGetStagePath $man.PackageIdentifier $man.PackageVersion
    if (-not $Settings.installFromCache) { $dl.plan = 'online'; $dl.planReason = 'using the download for the installation is turned off' }
    elseif (-not $stage) { $dl.plan = 'online'; $dl.planReason = 'its identifier or version cannot be used as a WinGet folder name' }
    else { $dl.plan = 'cache'; $dl.planReason = "verified $($man.InstallerType) installer, handed to winget install" }
    $dl.message = "Downloaded and verified ($([Math]::Round($f.Bytes / 1MB, 1)) MB, $($man.InstallerType), SHA-256 matches WinGet's manifest)."
    Add-WdaEvent $Entry ("Download completed: {0} {1} ({2:N1} MB, {3} s)" -f $dl.fileName, $man.PackageVersion, ($f.Bytes / 1MB), $dl.seconds)
    Add-WdaEvent $Entry "SHA-256 verified against WinGet's manifest ($hash)$(if ($dl.signature.status -eq 'Valid') { "; publisher signature valid ($($dl.signature.signer))" } elseif ($dl.signature.status -ne 'NotChecked') { "; publisher signature: $($dl.signature.status)" })"
    Write-WdaLog ("  downloaded {0} {1} ({2:N1} MB, {3}, {4} s); install: {5}" -f $Entry.name, $man.PackageVersion, ($f.Bytes / 1MB), $man.InstallerType, $dl.seconds, $(if ($dl.plan -eq 'cache') { 'winget install with the verified download' } else { "winget install ($($dl.planReason))" }))
}

<#
    The download pump, called by the queue between and during installations (and while the stage
    waits for Windows Update when prefetching is on): collects finished downloads, then starts new
    ones in queue order while fewer than concurrentDownloads run, the cache holds less than
    maxCacheGB and the cache drive keeps reserveFreeGB free. Installed packages leave the cache, so a
    selection larger than the cache is downloaded and installed in batches. Returns the number of changes.
#>
function Update-WdaDownloads {
    param([hashtable] $Config, [hashtable] $Paths, [hashtable] $State, [object[]] $Queue)
    $s = Get-WdaDownloadSettings $Config
    if (-not $s.enabled -or -not $script:WinGet) { return 0 }
    $changed = 0
    foreach ($k in @($script:WdaDownloads.Keys)) {
        $job = $script:WdaDownloads[$k]
        $res = Get-WdaDownloadProcessResult $job.Handle
        if ($null -eq $res) {
            if (((Get-WdaNow) - $job.Started).TotalMinutes -lt $s.downloadTimeoutMinutes) { continue }
            Stop-WdaDownloadProcess $job.Handle
            $res = @{ ExitCode = $null; Output = ''; TimedOut = $true }
        }
        $script:WdaDownloads.Remove($k)
        $e = Get-WdaDownloadEntry $State $k
        if ($e) { Complete-WdaDownloadJob $Paths $e $job $res $s; $changed++ } else { Remove-WdaCacheFolder $Paths $job.Partial }
    }
    $active = $script:WdaDownloads.Count
    $limit = [double] $s.maxCacheGB * 1GB
    $reserve = [double] $s.reserveFreeGB * 1GB
    $blocked = ''
    # Engine 1.11.0: the installers that install next are downloaded first.
    $order = Get-WdaDownloadOrder $State $Queue
    # Engine 1.12.0: then the security stage's installers (prefetchOnly, main run), once every download of the queue has started.
    $ahead = @(Get-WdaPrefetchEntries $State $Config)
    $queueWaits = $false
    foreach ($p in @($order) + @($ahead)) {
        $isAhead = ([string] $p.key).StartsWith('prefetch:')
        if ($isAhead -and $queueWaits) { break }
        $e = $(if ($isAhead) { $p } else { $State.packages[$p.key] })
        if (-not $e -or $e.status -ne 'Pending') { continue }
        $dl = Get-WdaDownload $e
        if ($dl.status) { continue }
        if ($active -ge $s.concurrentDownloads) { $queueWaits = $true; break }
        # Already installed according to WinGet's own record: the pre-installation check confirms it; nothing to download.
        if ($script:WdaInstalledIndex -is [hashtable] -and $script:WdaInstalledIndex.ContainsKey($p.key) -and -not $e['interrupted'] -and [int] $e['attempts'] -eq 0) {
            $dl.status = 'NotApplicable'; $dl.plan = 'online'; $dl.planReason = 'already installed'; $changed++; continue
        }
        $why = Test-WdaDownloadEligible $p $Config $State $Paths
        if ($why) { $dl.status = 'NotApplicable'; $dl.plan = 'online'; $dl.planReason = $why; $changed++; continue }
        if ((Get-WdaCachedBytes $State) -ge $limit) { $blocked = "the download cache is full ($($s.maxCacheGB) GB); the next downloads start as installed packages leave it"; $queueWaits = $true; break }
        $free = Get-WdaFreeBytes $Paths.Cache
        if ($null -ne $free -and $free -lt $reserve) { $blocked = "less than $($s.reserveFreeGB) GB free on the cache drive; downloads wait for installed packages to leave the cache"; $queueWaits = $true; break }
        if (-not (Test-Path -LiteralPath $Paths.Cache)) { New-Item -ItemType Directory -Path $Paths.Cache -Force | Out-Null }
        $name = Get-WdaCacheName $p.key
        $final = Join-Path $Paths.Cache $name
        $partial = Join-Path $Paths.Cache "$name.partial"
        Remove-WdaCacheFolder $Paths $partial
        # Engine 1.12.0 (security run): the installer the main run downloaded ahead, when there is one.
        if (-not $isAhead -and (Invoke-WdaPrefetchAdoption $Config $Paths $p $e $partial $final $s)) { $changed++; continue }
        $log = Join-Path $Paths.PackageLogs (($p.key -replace '[^A-Za-z0-9._+-]', '_') + '.log')
        try {
            $h = Start-WdaDownloadProcess (Get-WdaDownloadArguments $p $partial) $log
        } catch {
            $dl.status = 'Failed'; $dl.plan = 'online'; $dl.planReason = 'the download could not start'; $dl.message = $_.Exception.Message; $changed++
            continue
        }
        $script:WdaDownloads[$p.key] = @{ Handle = $h; Started = (Get-WdaNow); Partial = $partial; Final = $final }
        $dl.status = 'Downloading'; $dl.startedUtc = (Get-WdaNow).ToString('o'); $dl.attempts = [int] $dl.attempts + 1; $dl.message = ''
        Add-WdaEvent $e "Download started (winget download $($p.source):$($p.packageIdentifier))"
        if ($isAhead) { Write-WdaLog "  downloading $($e.name) ahead for the security stage (installed only by that stage, after the main deployment)" }
        $active++; $changed++
    }
    if ([string] $State['downloadBlocked'] -ne $blocked) {
        $State.downloadBlocked = $blocked
        if ($blocked) { Write-WdaLog "Downloads paused: $blocked." 'WARN' }
        $changed++
    }
    return $changed
}

<#
    Engine 1.11.0: the order downloads start in. The queue is already in installation order (tier,
    then the configuration's order); packages that can install next (every dependency installed, no
    retry pause still running) come first, packages that still wait for a dependency or a retry after.
#>
function Get-WdaDownloadOrder {
    param([hashtable] $State, [object[]] $Queue)
    $now = Get-WdaNow
    $ready = New-Object System.Collections.ArrayList
    $later = New-Object System.Collections.ArrayList
    foreach ($p in @($Queue)) {
        $e = $State.packages[$p.key]
        $wait = $false
        foreach ($k in @($p.after)) { $d = $State.packages[$k]; if ($d -and [string] $d.status -notin 'Succeeded', 'AlreadyInstalled') { $wait = $true } }
        if ($e -and $e['nextAttemptUtc']) { try { if ((ConvertTo-WdaDate ([string] $e['nextAttemptUtc'])) -gt $now) { $wait = $true } } catch { } }
        if ($wait) { [void] $later.Add($p) } else { [void] $ready.Add($p) }
    }
    return , @(@($ready) + @($later))
}

<# Waits (pumping) until the download of $Key has finished; bounded by the download time limit. #>
function Wait-WdaDownload {
    param([hashtable] $Config, [hashtable] $Paths, [hashtable] $State, [object[]] $Queue, [string] $Key)
    $dl = Get-WdaDownload $State.packages[$Key]
    $s = Get-WdaDownloadSettings $Config
    $until = (Get-WdaNow).AddMinutes($s.downloadTimeoutMinutes + 1)
    while ($dl.status -eq 'Downloading' -and $script:WdaDownloads.ContainsKey($Key)) {
        [void] (Update-WdaDownloads $Config $Paths $State $Queue)
        if ($dl.status -ne 'Downloading') { break }
        if ((Get-WdaNow) -ge $until) { break }
        Update-WdaHeartbeat
        Wait-Wda 5
    }
    if ($dl.status -eq 'Downloading' -and -not $script:WdaDownloads.ContainsKey($Key)) { $dl.status = '' }
}

<# Lets running downloads finish (bounded), e.g. before the stage stops to wait for Windows Update. #>
function Complete-WdaActiveDownloads {
    param([hashtable] $Config, [hashtable] $Paths, [hashtable] $State, [object[]] $Queue, [int] $MaxMinutes = 0)
    $s = Get-WdaDownloadSettings $Config
    if ($MaxMinutes -le 0) { $MaxMinutes = $s.downloadTimeoutMinutes + 1 }
    $until = (Get-WdaNow).AddMinutes($MaxMinutes)
    while ($script:WdaDownloads.Count -and (Get-WdaNow) -lt $until) {
        foreach ($k in @($script:WdaDownloads.Keys)) {
            $job = $script:WdaDownloads[$k]
            $res = Get-WdaDownloadProcessResult $job.Handle
            if ($null -eq $res) { continue }
            $script:WdaDownloads.Remove($k)
            $e = Get-WdaDownloadEntry $State $k
            if ($e) { Complete-WdaDownloadJob $Paths $e $job $res $s }
        }
        if ($script:WdaDownloads.Count) { Wait-Wda 5 }
    }
}

<# At the end of a run: running downloads are stopped and their partial folders removed (they start again next time). #>
function Stop-WdaDownloads {
    param([hashtable] $Paths, [hashtable] $State = $null)
    foreach ($k in @($script:WdaDownloads.Keys)) {
        $job = $script:WdaDownloads[$k]
        Stop-WdaDownloadProcess $job.Handle
        Remove-WdaCacheFolder $Paths $job.Partial
        $e = $(if ($State) { Get-WdaDownloadEntry $State $k } else { $null })
        if ($e) { $dl = Get-WdaDownload $e; if ($dl.status -eq 'Downloading') { $dl.status = ''; $dl.message = 'Stopped with the engine; it starts again at the next run.' } }
        $script:WdaDownloads.Remove($k)
    }
}

<# A package that no longer needs its download: a running download is stopped, its cache folder removed. #>
function Clear-WdaPackageCache {
    param([hashtable] $Paths, [hashtable] $Entry, [string] $Reason = '')
    $k = [string] $Entry['key']
    if ($k -and $script:WdaDownloads.ContainsKey($k)) {
        $job = $script:WdaDownloads[$k]
        Stop-WdaDownloadProcess $job.Handle
        Remove-WdaCacheFolder $Paths $job.Partial
        $script:WdaDownloads.Remove($k)
    }
    if ($Entry['download'] -isnot [System.Collections.IDictionary]) { return }
    $dl = $Entry['download']
    if ($dl['dir']) { Remove-WdaCacheFolder $Paths ([string] $dl['dir']) }
    if ($dl['status'] -in 'Verified', 'Downloading') { $dl.status = 'Removed'; if ($Reason) { $dl.message = $Reason } }
}

<# Runs every few seconds while the queue waits: the download pump, then a short wait (the total stays $Seconds). #>
function Wait-WdaPumping {
    param([int] $Seconds)
    $c = $script:WdaPumpContext
    if (-not $c -or $script:WdaDownloads.Count -eq 0) { Wait-Wda $Seconds; return }
    $left = $Seconds
    while ($left -gt 0) {
        $step = [Math]::Min(5, $left)
        Wait-Wda $step
        $left -= $step
        Invoke-WdaBackgroundWork
        if ($script:WdaDownloads.Count -eq 0 -and $left -gt 0) { Wait-Wda $left; break }
    }
}

<#
    WinGet's own download folder for one package version: %TEMP%\WinGet\<Id>.<Version>
    (DownloadFlow.cpp GetInstallerBaseDownloadPath; Manifest.cpp GetPathPart). Only identifiers and
    versions WinGet keeps unchanged as a path part are used; anything else returns $null.
#>
function Get-WdaWinGetStagePath {
    param([string] $PackageIdentifier, [string] $Version)
    if ($PackageIdentifier -cnotmatch $script:WingetId -or $Version -cnotmatch $script:VersionPattern) { return $null }
    Join-Path (Get-WdaWinGetTempRoot) "$PackageIdentifier.$Version"
}

<#
    Puts the verified installer where "winget install" looks for one downloaded separately
    (CheckForExistingInstaller: <folder>\<sha256 in lower case>). WinGet checks the hash itself and
    deletes a file that does not match. Returns @{ Ok; Path; Reason }. Never follows a link.
#>
function Copy-WdaToWinGetStage {
    param([hashtable] $Download)
    $dir = Get-WdaWinGetStagePath ([string] $Download['packageIdentifier']) ([string] $Download['version'])
    if (-not $dir) { return @{ Ok = $false; Path = ''; Reason = 'its identifier or version cannot be used as a WinGet folder name' } }
    try {
        $root = Get-WdaWinGetTempRoot
        foreach ($d in $root, $dir) {
            if (Test-Path -LiteralPath $d) { if ((Get-Item -LiteralPath $d -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { return @{ Ok = $false; Path = ''; Reason = "$d is a link" } } }
            else { New-Item -ItemType Directory -Path $d -Force | Out-Null }
        }
        $target = Join-Path $dir ([string] $Download.sha256).ToLowerInvariant()
        Copy-Item -LiteralPath ([string] $Download.installer) -Destination $target -Force
        return @{ Ok = $true; Path = $target; Reason = '' }
    } catch { return @{ Ok = $false; Path = ''; Reason = "the download could not be handed to WinGet: $($_.Exception.Message)" } }
}

<#
    Removes the folder the engine staged a version into, and only that one: it must be exactly
    Get-WdaWinGetStagePath for the recorded identifier and version, a direct child of %TEMP%\WinGet,
    not a link, and hold at most 20 entries without links.
#>
function Remove-WdaWinGetStage {
    param([System.Collections.IDictionary] $Download)
    $want = Get-WdaWinGetStagePath ([string] $Download['packageIdentifier']) ([string] $Download['version'])
    $dir = [string] $Download['stagedDir']
    if (-not $want -or -not $dir -or -not $dir.Equals($want, [StringComparison]::OrdinalIgnoreCase) -or -not (Test-Path -LiteralPath $dir -PathType Container)) { return }
    try {
        $base = [IO.Path]::GetFullPath((Get-WdaWinGetTempRoot)).TrimEnd('\') + '\'
        $item = Get-Item -LiteralPath $dir -Force
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { return }
        $full = [IO.Path]::GetFullPath($item.FullName).TrimEnd('\')
        if (-not $full.StartsWith($base, [StringComparison]::OrdinalIgnoreCase) -or $full.Substring($base.Length).Contains('\')) { return }
        $inside = @(Get-ChildItem -LiteralPath $full -Recurse -Force -ErrorAction SilentlyContinue)
        if ($inside.Count -gt 20 -or @($inside | Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint }).Count) { return }
        Remove-Item -LiteralPath $full -Recurse -Force
    } catch { Write-WdaLog "WinGet download folder $dir not removed: $($_.Exception.Message)" 'WARN' }
}

<#
    Engine 1.11.0: why a package is installed without a verified download (evidence for the report's
    "downloaded again by WinGet" count): downloadFirstOff, notEligible (Store, needs a person, old
    WinGet...), notDownloadedYet, downloadTimedOut, downloadHashMismatch, downloadFailed,
    installFromCacheOff, forcedOnline, removed; '' when the verified download is used.
#>
function Get-WdaCacheMissReason {
    param([System.Collections.IDictionary] $Download, [hashtable] $Settings, [hashtable] $Entry)
    if (-not $Settings.enabled) { return 'downloadFirstOff' }
    switch ([string] $Download['status']) {
        '' { return 'notDownloadedYet' }
        'Downloading' { return 'notDownloadedYet' }
        'NotApplicable' { return 'notEligible' }
        'Removed' { return 'removed' }
        'Failed' { if ($Download['timedOut']) { return 'downloadTimedOut' }; if ($Download['hashMismatch'] -or [string] $Download['hashStatus'] -eq 'Mismatch') { return 'downloadHashMismatch' }; return 'downloadFailed' }
        'Verified' { if ($Entry['forceOnline']) { return 'forcedOnline' }; if (-not $Settings.installFromCache) { return 'installFromCacheOff' }; return 'notEligible' }
    }
    return 'notEligible'
}

<# The cached installer is still exactly the verified one (checked again before every use). #>
function Test-WdaCachedInstaller {
    param([hashtable] $Download)
    if (-not $Download['installer'] -or -not (Test-Path -LiteralPath ([string] $Download.installer) -PathType Leaf)) { return $false }
    try { return ((Get-WdaFileHash ([string] $Download.installer)) -eq [string] $Download.sha256) } catch { return $false }
}

<# Called while an installer or WinGet runs: the download pump and the status heartbeat (once a minute). #>
function Invoke-WdaBackgroundWork {
    $c = $script:WdaPumpContext
    if ($c) {
        try {
            if ((Update-WdaDownloads $c.Config $c.Paths $c.State $c.Queue) -gt 0) {
                Save-WdaState $c.State $c.Paths
                if ($script:WdaLastStatus) { Set-WdaStatus 'Installing' ([string] $script:WdaLastStatus['current']) $c.State }
                elseif ($script:WdaStatusPhase) { Set-WdaStatus $script:WdaStatusPhase $script:WdaStatusDetail $c.State }
            }
        } catch { Write-WdaLog "Download pump: $($_.Exception.Message)" 'WARN' }
    }
    if (((Get-WdaNow) - $script:WdaLastHeartbeat).TotalSeconds -ge 60) { Update-WdaHeartbeat; $script:WdaLastHeartbeat = Get-WdaNow }
}

<#
    Engine 1.8.0: the stage's timing for a physical test (measured, never estimated): when downloads
    and installations started and ended, how long the stage waited for Windows Update and drivers,
    restart downtime, total duration, cache hits and misses, and the outcome counts. Times are UTC.
#>
function Get-WdaTiming {
    param([hashtable] $State, [string] $NowUtc)
    $e = @($State.packages.Values | Where-Object { $_ -is [hashtable] -and $_['status'] -ne 'SkippedByUser' })
    $dl = @($e | Where-Object { $_['download'] -is [System.Collections.IDictionary] } | ForEach-Object { $_['download'] })
    $minOf = { param($v) $x = @($v | Where-Object { $_ } | ForEach-Object { ConvertTo-WdaDate ([string] $_) } | Where-Object { $_ } | Sort-Object); if ($x.Count) { $x[0].ToString('o') } else { $null } }
    $maxOf = { param($v) $x = @($v | Where-Object { $_ } | ForEach-Object { ConvertTo-WdaDate ([string] $_) } | Where-Object { $_ } | Sort-Object); if ($x.Count) { $x[-1].ToString('o') } else { $null } }
    $g = $(if ($State['gate'] -is [System.Collections.IDictionary]) { $State['gate'] } else { @{} })
    $rt = $(if ($State['runtime'] -is [System.Collections.IDictionary]) { Get-WdaRuntimeSummary $State } else { $null })
    $s0 = [string] $(if ($State['originalStartUtc']) { $State['originalStartUtc'] } else { $State['firstStartUtc'] })
    $start = $(if ($s0) { try { ConvertTo-WdaDate $s0 } catch { $null } } else { $null })
    $end = ConvertTo-WdaDate $NowUtc
    $hits = @($e | Where-Object { [string] $_['installMethod'] -eq 'cache' }).Count
    $downloaded = @($dl | Where-Object { [string] $_['verifiedUtc'] }).Count
    [ordered]@{
        stageStartedUtc          = $(if ($start) { $start.ToString('o') } else { $null })
        stageFinishedUtc         = $NowUtc
        totalMinutes             = $(if ($start -and $end) { [Math]::Round([Math]::Max(0.0, ($end - $start).TotalMinutes), 1) } else { $null })
        downloadsStartedUtc      = (& $minOf @($dl | ForEach-Object { $_['startedUtc'] }))
        downloadsFinishedUtc     = (& $maxOf @($dl | ForEach-Object { $_['endUtc'] }))
        installationsStartedUtc  = (& $minOf @($e | ForEach-Object { $_['installStartedUtc'] }))
        installationsFinishedUtc = (& $maxOf @($e | ForEach-Object { $_['installEndedUtc'] }))
        waitForServicingStartedUtc = $g['firstWaitUtc']
        servicingDoneUtc         = $g['openedUtc']
        # From the first wait until the gate opened (or until now): restarts by Windows Update included.
        waitForServicingMinutes  = $(if ($g['firstWaitUtc']) { $a = ConvertTo-WdaDate ([string] $g['firstWaitUtc']); $b = $(if ($g['openedUtc']) { ConvertTo-WdaDate ([string] $g['openedUtc']) } else { $end }); if ($a -and $b) { [Math]::Round([Math]::Max(0.0, ($b - $a).TotalMinutes), 1) } else { 0 } } else { 0 })
        restartDowntimeMinutes   = $(if ($rt) { [double] $rt.phasesMinutes['restarting'] } else { 0 })
        activeMinutes            = $(if ($rt) { [double] $rt.usedMinutes } else { 0 })
        downloadedPackages       = $downloaded
        downloadedBytes          = [int64] (@($dl | Where-Object { $_['bytes'] } | ForEach-Object { [double] $_['bytes'] }) | Measure-Object -Sum).Sum
        downloadSeconds          = [Math]::Round([double] (@($dl | Where-Object { $null -ne $_['seconds'] } | ForEach-Object { [double] $_['seconds'] }) | Measure-Object -Sum).Sum, 1)
        installSeconds           = [Math]::Round([double] (@($e | Where-Object { $null -ne $_['installSeconds'] } | ForEach-Object { [double] $_['installSeconds'] }) | Measure-Object -Sum).Sum, 1)
        cacheHits                = $hits
        cacheMisses              = @($e | Where-Object { [string] $_['installMethod'] -eq 'online' -and $_['download'] -is [System.Collections.IDictionary] -and [string] $_['download']['status'] -notin '', 'NotApplicable' }).Count
        notDownloadedAhead       = @($e | Where-Object { $_['download'] -isnot [System.Collections.IDictionary] -or [string] $_['download']['status'] -in '', 'NotApplicable' }).Count
        verified                 = @($e | Where-Object { (Get-WdaOutcome $_) -eq 'InstalledVerified' }).Count
        needsPerson              = @($e | Where-Object { $_['status'] -eq 'RequiresInteraction' }).Count
        notAttempted             = @($e | Where-Object { $_['status'] -eq 'NotAttempted' }).Count
        failed                   = @($e | Where-Object { $_['status'] -in 'Failed', 'Unavailable' }).Count
        # Engine 1.11.0: where the time went (seconds, summed over packages; measured, never estimated),
        # and why packages were installed without their verified download.
        breakdownSeconds         = (Get-WdaTimingBreakdown $State $e $dl)
        cacheMissReasons         = (Get-WdaCacheMissCounts $e)
    }
}

function Get-WdaTimingBreakdown {
    param([hashtable] $State, [object[]] $Entries, [object[]] $Downloads)
    $sum = { param([string] $Name) [Math]::Round([double] (@($Entries | Where-Object { $_['timing'] -is [System.Collections.IDictionary] -and $null -ne $_['timing'][$Name] } | ForEach-Object { [double] $_['timing'][$Name] }) | Measure-Object -Sum).Sum, 1) }
    $st = $(if ($State['stageTiming'] -is [System.Collections.IDictionary]) { $State['stageTiming'] } else { @{} })
    [ordered]@{
        wingetInit          = [Math]::Round([double] $st['wingetInitSeconds'], 1)
        resolution          = [Math]::Round([double] $st['resolutionSeconds'] + (& $sum 'resolutionSeconds'), 1)
        download            = [Math]::Round([double] (@($Downloads | Where-Object { $null -ne $_['seconds'] } | ForEach-Object { [double] $_['seconds'] }) | Measure-Object -Sum).Sum, 1)
        hash                = [Math]::Round([double] (@($Downloads | Where-Object { $null -ne $_['hashSeconds'] } | ForEach-Object { [double] $_['hashSeconds'] }) | Measure-Object -Sum).Sum, 1)
        waitingForDownload  = (& $sum 'downloadWaitSeconds')
        staging             = (& $sum 'stagingSeconds')
        waitingForLock      = (& $sum 'lockWaitSeconds')
        install             = (& $sum 'installSeconds')
        verification        = (& $sum 'verificationSeconds')
        retryDelay          = (& $sum 'retryDelaySeconds')
        gapBetweenInstalls  = (& $sum 'gapBeforeSeconds')
    }
}

function Get-WdaCacheMissCounts {
    param([object[]] $Entries)
    $c = [ordered]@{}
    foreach ($x in @($Entries)) {
        if ([string] $x['installMethod'] -ne 'online') { continue }
        $k = [string] $x['cacheMissReason']
        if (-not $k) { $k = 'unknown' }
        $c[$k] = [int] $c[$k] + 1
    }
    return $c
}

<# The download and installation counts of status.json (separate, so the monitor never looks frozen). #>
function Get-WdaPipeline {
    param([hashtable] $State)
    $p = [ordered]@{ selected = 0; alreadyInstalled = 0; downloaded = 0; downloading = 0; installing = 0; verified = 0; pendingRestart = 0; skipped = 0; failed = 0; needsPerson = 0
                     notAttempted = 0; interrupted = 0; downloadedBytes = [int64] 0; remainingDownloadBytes = $null; online = 0; fromCache = 0; notDownloadedYet = 0; downloadBlocked = [string] $State['downloadBlocked'] }
    foreach ($e in @($State.packages.Values)) {
        if ($e -isnot [System.Collections.IDictionary] -or [string] $e['status'] -eq 'SkippedByUser') { continue }
        $p.selected++
        $st = [string] $e['status']
        $dl = $(if ($e['download'] -is [System.Collections.IDictionary]) { $e['download'] } else { @{} })
        if ($dl['status'] -eq 'Downloading') { $p.downloading++ }
        if ($st -eq 'Pending' -and -not [string] $dl['status']) { $p.notDownloadedYet++ }
        if ($dl['status'] -eq 'Verified' -and $st -in 'Pending', 'NotAttempted', 'Installing') { $p.downloaded++; $p.downloadedBytes += [int64] $dl['bytes'] }
        if ([string] $e['installMethod'] -eq 'cache') { $p.fromCache++ } elseif ([string] $e['installMethod'] -eq 'online') { $p.online++ }
        switch ($st) {
            'Installing' { $p.installing++ }
            'AlreadyInstalled' { if ((Get-WdaOutcome $e) -eq 'InstalledVerified') { $p.alreadyInstalled++ } }
            'Succeeded' { if ((Get-WdaOutcome $e) -eq 'InstalledVerified') { $p.verified++ } elseif ((Get-WdaOutcome $e) -eq 'RestartOrSignInRequired') { $p.pendingRestart++ } }
            'RequiresRestart' { $p.pendingRestart++ }
            { $_ -in 'Skipped' } { $p.skipped++ }
            { $_ -in 'Failed', 'Unavailable' } { $p.failed++ }
            'RequiresInteraction' { $p.needsPerson++ }
            'NotAttempted' { if ([string] $e['deadlineState'] -in 'interrupted', 'retry') { $p.interrupted++ } else { $p.notAttempted++ } }
        }
    }
    return $p
}

# ------------------------------------------------------------------------------------------------
# Coordination with the Windows Update engine
# ------------------------------------------------------------------------------------------------

# region WDB coordination
# Shared by WindowsUpdateEngine.ps1 and ApplicationEngine.ps1; both copies must stay identical
# (tests/unit/applications-engine.test.ts checks this).
#
# install.lock         Machine-wide installation lock: a file opened exclusively. Windows releases
#                      it when the owning process ends, so a crash can never leave a stale lock.
#                      Whoever installs something or restarts the computer holds it.
# restart-pending.json Written just before an engine schedules a restart. Valid only in the boot
#                      it was written in (and for 30 minutes), so it disappears with the restart.

function Get-WdbBootTime {
    try { return (Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop).LastBootUpTime.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }
    catch { return 'unknown' }
}

function Wait-WdbLockPoll { Start-Sleep -Seconds 5 }

function Get-WdbCoordinationPaths {
    param([string] $DataRoot)
    $dir = Join-Path $DataRoot 'state'
    @{ Dir = $dir; Lock = (Join-Path $dir 'install.lock'); Restart = (Join-Path $dir 'restart-pending.json') }
}

function Enter-WdbInstallLock {
    param([string] $DataRoot, [string] $Owner, [int] $TimeoutSeconds = 0)
    $p = Get-WdbCoordinationPaths $DataRoot
    if (-not (Test-Path -LiteralPath $p.Dir)) { New-Item -ItemType Directory -Path $p.Dir -Force | Out-Null }
    $polls = [int] [Math]::Ceiling([Math]::Max(0, $TimeoutSeconds) / 5)
    for ($i = 0; ; $i++) {
        try {
            $fs = [System.IO.File]::Open($p.Lock, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::Read)
            $bytes = [System.Text.Encoding]::UTF8.GetBytes(('{{"owner":"{0}","pid":{1},"sinceUtc":"{2}"}}' -f $Owner, $PID, [DateTime]::UtcNow.ToString('o')))
            $fs.SetLength(0)
            $fs.Write($bytes, 0, $bytes.Length)
            $fs.Flush()
            return $fs
        } catch [System.IO.IOException] {
            if ($i -ge $polls) { return $null }
            Wait-WdbLockPoll
        }
    }
}

function Exit-WdbInstallLock {
    param($Lock)
    if ($Lock) { try { $Lock.Dispose() } catch { } }
}

function Get-WdbInstallLockOwner {
    param([string] $DataRoot)
    $p = Get-WdbCoordinationPaths $DataRoot
    try {
        $fs = [System.IO.File]::Open($p.Lock, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try { return (New-Object System.IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() }
    } catch { return '' }
}

function Set-WdbRestartPending {
    param([string] $DataRoot, [string] $Owner, [string] $Reason)
    $p = Get-WdbCoordinationPaths $DataRoot
    if (-not (Test-Path -LiteralPath $p.Dir)) { New-Item -ItemType Directory -Path $p.Dir -Force | Out-Null }
    $o = [ordered]@{ owner = $Owner; reason = $Reason; requestedUtc = [DateTime]::UtcNow.ToString('o'); bootTimeUtc = (Get-WdbBootTime) }
    [System.IO.File]::WriteAllText($p.Restart, ($o | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))
}

function Test-WdbRestartPending {
    param([string] $DataRoot)
    $p = Get-WdbCoordinationPaths $DataRoot
    if (-not (Test-Path -LiteralPath $p.Restart)) { return $false }
    $m = $null
    try { $m = Get-Content -LiteralPath $p.Restart -Raw | ConvertFrom-Json } catch { }
    if ($m -and ([string] $m.bootTimeUtc) -eq (Get-WdbBootTime)) {
        $age = [DateTime]::UtcNow - [DateTime]::Parse([string] $m.requestedUtc, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
        if ($age.TotalMinutes -lt 30) { return $true }
    }
    # Written before the last restart, unreadable or abandoned: the restart is no longer pending.
    Remove-Item -LiteralPath $p.Restart -Force -ErrorAction SilentlyContinue
    return $false
}

<#
    Appends one event to the deployment's activity feed <dataRoot>\Deployment\activity.jsonl
    (retries, failures and restarts, for the progress window and the LAN monitor). Best effort:
    the feed is information, never a reason for an installation to fail.
#>
function Add-WdbActivity {
    param([string] $DataRoot, [string] $Source, [string] $Message, [string] $Level = 'info')
    try {
        $dir = Join-Path $DataRoot 'Deployment'
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $line = ([ordered]@{ utc = [DateTime]::UtcNow.ToString('o'); level = $Level; source = $Source; message = $Message } | ConvertTo-Json -Compress)
        [System.IO.File]::AppendAllText((Join-Path $dir 'activity.jsonl'), $line + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}

# endregion WDB coordination

<#
    "updatesFirst": applications are installed only after the Windows Update engine finished (any
    final status), or when it is not part of this deployment, or after waitForUpdatesHours.
#>
function Get-WdaUpdatesGate {
    param([hashtable] $Config, [hashtable] $State)
    $wu = $Config.coordination.windowsUpdate
    if (-not $wu -or -not $wu.enabled) { return @{ Open = $true; Reason = 'Windows Update automation is not part of this deployment.' } }
    $s = $null
    try { $s = Read-WdaJson $wu.stateFile } catch { }
    if ($s -and $s.final) { return @{ Open = $true; Reason = "Windows Update finished: $($s.final)." } }
    if (Test-Path -LiteralPath $wu.resultFile) { return @{ Open = $true; Reason = 'Windows Update result found.' } }
    # Engine 1.11.0, "concurrent": the ready marker (prerequisites and missing drivers handled) or an
    # Offline Windows Update stage opens the gate; Windows Update keeps working meanwhile, and the
    # install lock keeps an installer and a Windows Update installation from overlapping.
    if (Test-WdaConcurrent $Config) {
        $ready = Get-WdaReadyMarker $Config
        if ($ready) { return @{ Open = $true; Reason = "Windows Update is ready for applications (ready marker: $ready); it continues in parallel." } }
        if ($s -and ([string] $s['phase'] -eq 'Offline' -or [string] $s['lifecycle'] -eq 'Offline')) { return @{ Open = $true; Reason = 'Windows Update is offline; applications do not wait for it.' } }
    }
    $waited = ((Get-WdaNow) - (ConvertTo-WdaDate $State.firstStartUtc)).TotalHours
    if ($waited -ge [double] $Config.waitForUpdatesHours) { return @{ Open = $true; Reason = "Windows Update still not finished after $($Config.waitForUpdatesHours) h; continuing anyway."; Warn = $true } }
    if (-not $s -and -not (Test-WdaUpdateTask $wu) -and $waited -ge 0.5) {
        return @{ Open = $true; Reason = 'The Windows Update engine is not installed (no task, no state); continuing.'; Warn = $true }
    }
    @{ Open = $false; Reason = $(if (Test-WdaConcurrent $Config) { 'Waiting for Windows Update to handle its prerequisites and missing drivers (its ready marker); downloads continue.' } else { 'Waiting for Windows Update to finish.' }) }
}

function Test-WdaConcurrent { param([hashtable] $Config) $c = $Config['coordination']; ($c -is [System.Collections.IDictionary] -and [string] $c['policy'] -eq 'concurrent') }

<#
    Engine 1.11.0: the Windows Update ready marker (contracts 2.2), or '' when it is absent. Its
    path is always <dataRoot>\state\windows-update.ready.json of the deployment
    (Get-WdaDeploymentStateDir; the configured readyMarker is informational). Returns its reason (or
    'present') when it exists.
#>
function Get-WdaReadyMarker {
    param([hashtable] $Config)
    # Always below the deployment's own data folder (never an absolute path from the configuration),
    # so a run with a relocated data folder (a test, a recovery copy) never reads another computer state.
    $path = Join-Path (Get-WdaDeploymentStateDir $Config) 'windows-update.ready.json'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return '' }
    $m = $null
    try { $m = Read-WdaJson $path } catch { }
    $why = $(if ($m -is [System.Collections.IDictionary] -and $m['reason']) { Protect-WdaText ([string] $m['reason']) 200 } else { 'present' })
    return $why
}

<#
    Phase 8: applications start after the driver stage, which itself waits for Windows Update. Only
    configurations that name a driver stage (coordination.drivers) wait; any final driver status
    opens the gate (a driver failure never blocks the applications), and so does
    waitForUpdatesHours, or a driver engine that was never installed.
#>
function Get-WdaDriversGate {
    param([hashtable] $Config, [hashtable] $State)
    $c = $Config.coordination
    $dv = $(if ($c -is [hashtable] -and $c.ContainsKey('drivers')) { $c['drivers'] } else { $null })
    if (-not $dv -or -not $dv.enabled) { return @{ Open = $true; Reason = 'The driver stage is not part of this deployment.' } }
    $s = $null
    try { $s = Read-WdaJson $dv.stateFile } catch { }
    if ($s -and $s['final']) { return @{ Open = $true; Reason = "Driver stage finished: $($s['final'])." } }
    if (Test-Path -LiteralPath $dv.resultFile) { return @{ Open = $true; Reason = 'Driver stage result found.' } }
    # Engine 1.11.0, "concurrent": the Windows Update ready marker says missing drivers were handled; the driver stage continues in parallel.
    if ((Test-WdaConcurrent $Config) -and (Get-WdaReadyMarker $Config)) { return @{ Open = $true; Reason = 'Windows Update has handled missing drivers (ready marker); the driver stage continues in parallel.' } }
    $waited = ((Get-WdaNow) - (ConvertTo-WdaDate $State.firstStartUtc)).TotalHours
    if ($waited -ge [double] $Config.waitForUpdatesHours) { return @{ Open = $true; Reason = "The driver stage is still not finished after $($Config.waitForUpdatesHours) h; continuing anyway."; Warn = $true } }
    if (-not $s -and -not (Test-WdaUpdateTask $dv) -and $waited -ge 0.5) { return @{ Open = $true; Reason = 'The driver engine is not installed (no task, no state); continuing.'; Warn = $true } }
    @{ Open = $false; Reason = 'Waiting for the driver stage to finish.' }
}

# ------------------------------------------------------------------------------------------------
# Single instance
# ------------------------------------------------------------------------------------------------

function Enter-WdaMutex {
    param([string] $Name)
    $m = New-Object System.Threading.Mutex($false, $Name)
    try {
        if ($m.WaitOne([TimeSpan]::FromSeconds(10))) { return $m }
    } catch [System.Threading.AbandonedMutexException] {
        return $m
    }
    $m.Dispose()
    return $null
}

function Exit-WdaMutex {
    param($Mutex)
    if ($Mutex) { try { $Mutex.ReleaseMutex() } catch { }; $Mutex.Dispose() }
}

# ------------------------------------------------------------------------------------------------
# Package bookkeeping
# ------------------------------------------------------------------------------------------------

function Set-WdaPackage {
    param([hashtable] $Entry, [string] $Status, [string] $Message = '', $Code = $null)
    $before = $(if ($Entry.ContainsKey('status')) { [string] $Entry['status'] } else { '' })
    $Entry.status = $Status
    if ($Message) { $Entry.message = $Message }
    if ($null -ne $Code) { $Entry.exitCode = [string] $Code }
    $Entry.updatedUtc = (Get-WdaNow).ToString('o')
    # Engine 1.9.0: the timeline records changes of state, never repeated heartbeats.
    if ($before -ne $Status) {
        # Engine 1.11.0: the last time any package changed state (status.json lastProgressUtc).
        $script:WdaLastProgressUtc = $Entry.updatedUtc
        $label = $(if ($script:StatusLabels.ContainsKey($Status)) { $script:StatusLabels[$Status] } else { $Status })
        Add-WdaEvent $Entry ("$label$(if ($Message) { ": $Message" })$(if ($null -ne $Code -and "$Code" -ne '') { " (code $Code)" })")
    }
}

$script:StatusLabels = @{
    Pending = 'Waiting'; Installing = 'Installing'; Succeeded = 'Installed'; AlreadyInstalled = 'Already installed'; Failed = 'Failed'
    Unavailable = 'Unavailable'; RequiresInteraction = 'Requires attention'; RequiresRestart = 'Restart required'; SkippedByUser = 'Left out by you'
    Skipped = 'Skipped'; NotAttempted = 'Not attempted'; Deferred = 'Deferred'
}

<# Text for logs, the audit and the monitor: one line, no control characters, secrets masked, bounded. #>
function Protect-WdaText {
    param($Text, [int] $Max = 300)
    if ($null -eq $Text) { return '' }
    $t = ([string] $Text) -replace '[\x00-\x1F\x7F-\x9F]', ' '
    # Invisible and direction-changing characters (they could make one text look like another).
    $t = $t -replace '[\u200B-\u200F\u202A-\u202E\u2060-\u2069\uFEFF]', ''
    $t = $t -replace '(?i)([?&][^=&\s#]*(?:token|sig|signature|key|secret|password|pwd|auth|credential|session|x-amz-[a-z-]+)=)[^&\s#]*', '$1[hidden]'
    $t = $t -replace '(?i)\b(password|passwd|pwd|passphrase|psk|token|secret|key|apikey|api_key|access_key|client_secret|productkey|credential)\b(\s*[:=]\s*)(?!\[hidden\])\S+', '$1$2[hidden]'
    $t = $t -replace '(?i)(https?://)[^/\s@]+@', '$1'
    $t = $t -replace '(?i)\b([A-Z]:\\Users\\)[^\\\s"]+', '$1<user>'
    $t = $t -replace '\b[A-Z0-9]{5}(-[A-Z0-9]{5}){4}\b', '[product key hidden]'
    $t = $t -replace '-----BEGIN [A-Z ]*PRIVATE KEY-----.*', '[private key hidden]'
    if ($t.Length -gt $Max) { $t = $t.Substring(0, $Max - 3) + '...' }
    return $t
}

<#
    An installer URL as recorded: http(s) only, without user name or password, credential-like query
    parameters masked, at most 500 characters. Anything else is recorded as unknown ('').
#>
function ConvertTo-WdaSafeUrl {
    param([string] $Url)
    if (-not $Url -or $Url -notmatch '^(?i)https?://[^\s"<>`\x00-\x1F]+$' -or $Url.Length -gt 2000) { return '' }
    $u = $Url -replace '^(?i)(https?://)[^/?#@]*@', '$1'
    $u = $u -replace '(?i)([?&](?:[^=&#]*(?:token|sig|signature|key|secret|password|pwd|auth|credential|session|x-amz-[a-z-]+))=)[^&#]*', '$1[hidden]'
    if ($u.Length -gt 500) { $u = $u.Substring(0, 497) + '...' }
    return $u
}

<# Adds one timestamped event to an application's timeline (bounded: the first 8 and the latest events). #>
function Add-WdaEvent {
    param([hashtable] $Entry, [string] $Text)
    if (-not $Entry) { return }
    $list = New-Object System.Collections.ArrayList
    if ($Entry.ContainsKey('events')) { foreach ($x in @($Entry['events'])) { if ($x -is [System.Collections.IDictionary]) { [void] $list.Add($x) } } }
    [void] $list.Add(@{ atUtc = (Get-WdaNow).ToString('o'); text = (Protect-WdaText $Text 300) })
    if ($list.Count -gt $script:WdaEventLimit) {
        $keep = @($list[0..7]) + @($list[($list.Count - ($script:WdaEventLimit - 8))..($list.Count - 1)])
        $list = New-Object System.Collections.ArrayList
        foreach ($x in $keep) { [void] $list.Add($x) }
    }
    $Entry['events'] = @($list)
    $script:WdaAuditDirty = $true
}

<#
    Publisher signature of a downloaded installer, for the record only: WinGet's SHA-256 check is the
    integrity gate, and many legitimate installers are unsigned. exe and msi only. System adapter.
#>
function Get-WdaInstallerSignature {
    param([string] $Path)
    if ($Path -notmatch '(?i)\.(exe|msi)$') { return @{ status = 'NotChecked'; signer = '' } }
    try {
        $s = Get-AuthenticodeSignature -LiteralPath $Path -ErrorAction Stop
        $subject = $(if ($s.SignerCertificate) { [string] $s.SignerCertificate.Subject } else { '' })
        $cn = $(if ($subject -match '(?:^|,\s*)CN=("?)([^",]+)\1') { $Matches[2] } else { '' })
        return @{ status = [string] $s.Status; signer = (Protect-WdaText $cn 120) }
    } catch { return @{ status = 'UnknownError'; signer = '' } }
}

<# Engine 1.9.0: an Additional Software entry is data; $null when it may be used, else why it is refused. #>
function Test-WdaAdditionalSpec {
    param([hashtable] $A)
    $unknown = @(@($A.Keys) | Where-Object { $script:AdditionalFields -notcontains [string] $_ })
    if ($unknown.Count) { return 'it has configuration fields the engine does not define' }
    if ([string] $A['id'] -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$') { return 'its identifier is not valid' }
    if ([string] $A['execution'] -notin 'manual', 'automatic') { return 'its execution mode is not valid' }
    if ([string] $A['execution'] -ne 'automatic') { return $null }
    if ([string] $A['installerType'] -notin 'exe', 'msi') { return 'only exe and msi installers can run automatically' }
    if ([string] $A['fileName'] -cnotmatch $script:InstallerFileName) { return 'its file name is not a plain installer name' }
    if ([string] $A['sha256'] -notmatch '^[0-9A-Fa-f]{64}$') { return 'it has no valid SHA-256' }
    $tokens = @(@($A['silentArgs']) | Where-Object { $null -ne $_ })
    if ($tokens.Count -gt 32) { return 'it has too many installer arguments' }
    foreach ($t in $tokens) { if ($t -isnot [string] -or $t -cnotmatch $script:InstallerArgument) { return 'an installer argument contains characters that are not allowed' } }
    if ([string] $A['downloadUrl'] -and (ConvertTo-WdaSafeUrl ([string] $A['downloadUrl'])) -ne [string] $A['downloadUrl']) { return 'its download address is not a plain http(s) address' }
    return $null
}

# ------------------------------------------------------------------------------------------------
# Retry policy, failure classes and the operation lifecycle (Phase 5)
# ------------------------------------------------------------------------------------------------

# Never retried automatically; a technician may retry them after fixing the cause (-IncludePermanent).
# Integrity and Policy: the names engines before 1.6.0 used for HashMismatch and Blocked (resumed states).
$script:PermanentClasses = @('Permanent', 'Integrity', 'Policy', 'User', 'Manual', 'Elevation', 'HashMismatch', 'Blocked', 'Unavailable')

<#
    Retry settings from applications-config.json "retry" (engine 1.2.0). Configurations written for
    earlier engines have no "retry" block and get these defaults. Every value is clamped, so no
    configuration can make retries unbounded.
#>
function Get-WdaRetryPolicy {
    param([hashtable] $Config)
    $r = @{ automatic = $true; baseDelaySeconds = 60; maxDelaySeconds = 900; jitterRatio = 0.2; continueAfterFailure = $true; maxNetworkDeferrals = 6 }
    if ($Config.ContainsKey('retry') -and $Config['retry'] -is [hashtable]) {
        foreach ($k in @($r.Keys)) { if ($Config['retry'].ContainsKey($k) -and $null -ne $Config['retry'][$k]) { $r[$k] = $Config['retry'][$k] } }
    }
    $r.automatic = [bool] $r.automatic
    $r.continueAfterFailure = [bool] $r.continueAfterFailure
    $r.baseDelaySeconds = [int] [Math]::Min(3600, [Math]::Max(0, [int] $r.baseDelaySeconds))
    $r.maxDelaySeconds = [int] [Math]::Min(3600, [Math]::Max([int] $r.baseDelaySeconds, [int] $r.maxDelaySeconds))
    $r.jitterRatio = [double] [Math]::Min(0.5, [Math]::Max(0.0, [double] $r.jitterRatio))
    $r.maxNetworkDeferrals = [int] [Math]::Min(24, [Math]::Max(0, [int] $r.maxNetworkDeferrals))
    # Automatic retry off: one attempt per run; failures stay retryable by the recovery tool.
    $r.maxAttempts = $(if ($r.automatic) { [int] [Math]::Min(10, [Math]::Max(1, [int] $Config.maxAttemptsPerPackage)) } else { 1 })
    return $r
}

function Get-WdaRandom { Get-Random -Minimum 0.0 -Maximum 1.0 }

<# Delay before attempt n+1: base * 2^(n-1), +/- jitter, never more than maxDelaySeconds. #>
function Get-WdaBackoffSeconds {
    param([hashtable] $Policy, [int] $Attempt)
    $exp = [Math]::Min(20, [Math]::Max(0, $Attempt - 1))
    $d = [Math]::Min([double] $Policy.maxDelaySeconds, [double] $Policy.baseDelaySeconds * [Math]::Pow(2, $exp))
    $j = 1 + [double] $Policy.jitterRatio * (2 * [double] (Get-WdaRandom) - 1)
    return [int] [Math]::Round([Math]::Min([double] $Policy.maxDelaySeconds, [Math]::Max(0, $d * $j)))
}

<# The lifecycle state of an operation, derived from its status (one model, no second copy). #>
function Get-WdaLifecycle {
    param([hashtable] $Entry)
    switch ([string] $Entry['status']) {
        'Pending' {
            if ($Entry['waitingFor']) { return 'WaitingForNetwork' }
            if ([int] $Entry['attempts'] -gt 0 -or $Entry['nextAttemptUtc']) { return 'FailedRetryable' }
            return 'Pending'
        }
        'Installing' { return 'Running' }
        'Succeeded' { return 'Succeeded' }
        'AlreadyInstalled' { return 'AlreadySatisfied' }
        'SkippedByUser' { return 'SkippedByUser' }
        'Skipped' { return 'BlockedByDependency' }
        'RequiresRestart' { return 'WaitingForReboot' }
        'RequiresInteraction' { return 'ManualActionRequired' }
        'Unavailable' { return 'FailedPermanent' }
        'NotAttempted' { return 'NotAttempted' }
        'Failed' { if ([string] $Entry['failureClass'] -in $script:PermanentClasses) { return 'FailedPermanent' }; return 'FailedRetryable' }
    }
    return 'Pending'
}

<#
    Records one attempt: in the entry's history (last 20) and as one JSON line in
    logs\attempts.jsonl (machine-readable, for diagnostics and the later health dashboard). Never
    contains secrets: only identifiers, codes, classes and the engine's own messages.
#>
function Add-WdaAttempt {
    param([hashtable] $Paths, [hashtable] $Entry, [hashtable] $Record)
    $rec = [ordered]@{ operationId = $Entry.operationId; name = $Entry.name }
    foreach ($k in 'trigger', 'attempt', 'startUtc', 'endUtc', 'result', 'exitCode', 'installerExitCode', 'class', 'countsTowardLimit', 'nextAction', 'nextAttemptUtc', 'rebootRequired', 'message', 'packageIdentifier', 'source') {
        if ($Record.ContainsKey($k)) { $rec[$k] = $Record[$k] }
    }
    $h = @{}
    foreach ($k in $rec.Keys) { if ($k -notin 'operationId', 'name') { $h[$k] = $rec[$k] } }
    $Entry.history = @(@(@($Entry.history) + @($h)) | Select-Object -Last 20)
    try { [System.IO.File]::AppendAllText((Join-Path $Paths.Logs 'attempts.jsonl'), (($rec | ConvertTo-Json -Compress -Depth 4) + "`r`n")) } catch { Write-WdaLog "Could not append to attempts.jsonl: $($_.Exception.Message)" 'WARN' }
}

function Initialize-WdaEntries {
    param([hashtable] $Config, [hashtable] $State, [object[]] $Queue)
    foreach ($p in $Queue) {
        if ($State.packages.ContainsKey($p.key)) {
            # Engine 1.9.0: the plan as configured, for the audit (also for state written by earlier engines).
            $x = $State.packages[$p.key]
            if ($x -is [hashtable]) { $x.publisher = [string] $p['publisher']; $x.requestedVersion = [string] $p.version; $x.scope = [string] $p.scope; $x.plannedMethod = [string] $p.method }
            continue
        }
        $e = @{ key = $p.key; name = $p.name; packageIdentifier = $p.packageIdentifier; source = $p.source; status = 'Pending'
                attempts = 0; exitCode = ''; message = ''; updatedUtc = (Get-WdaNow).ToString('o'); restart = ''; restartBoot = ''; interrupted = $false
                publisher = [string] $p['publisher']; requestedVersion = [string] $p.version; scope = [string] $p.scope; plannedMethod = [string] $p.method }
        Add-WdaEvent $e "Queued: $($p.source) package $($p.packageIdentifier)$(if ($p.version) { " version $($p.version)" } else { ' (latest available version)' })"
        $bad = Test-WdaPackageSpec $p
        if ($bad) { Set-WdaPackage $e 'Unavailable' "Not installed: $bad" }
        $State.packages[$p.key] = $e
    }
    foreach ($u in @($Config.unresolved)) {
        $k = Get-WdaKey ([string] $u.source) ([string] $u.packageIdentifier)
        if ($State.packages.ContainsKey($k)) { continue }
        # An app removed from the automated catalog (a saved profile still names it): never installed
        # and reported, but not a failure of this deployment (the website warned when it was built).
        $removed = ($u -is [hashtable] -and $u.ContainsKey('removed') -and $u['removed'] -eq $true)
        $State.packages[$k] = @{ key = $k; name = [string] $u.displayName; packageIdentifier = [string] $u.packageIdentifier; source = [string] $u.source
                                status = $(if ($removed) { 'Skipped' } else { 'Unavailable' }); attempts = 0; exitCode = ''; message = $(if ($removed) { "Not installed: $($u.reason)" } else { "Unresolved: $($u.reason)" }); updatedUtc = (Get-WdaNow).ToString('o')
                                restart = ''; restartBoot = ''; interrupted = $false }
    }
    foreach ($m in @($Config.manual)) {
        $k = ([string] $m.key).ToLowerInvariant()
        if ($k -cnotmatch $script:CatalogKey -or $State.packages.ContainsKey($k)) { continue }
        $how = [string] $m.instructions
        if ($m.ContainsKey('url') -and ([string] $m.url) -match '^https://[^\s"''<>]+$') { $how = "$how ($($m.url))" }
        $State.packages[$k] = @{ key = $k; name = [string] $m.displayName; packageIdentifier = $k.Substring(8); source = 'catalog'
                                status = 'RequiresInteraction'; attempts = 0; exitCode = ''; message = "Manual action required: $how"; updatedUtc = (Get-WdaNow).ToString('o')
                                restart = ''; restartBoot = ''; interrupted = $false }
    }
    foreach ($d in @($Config.deselected)) {
        $k = Get-WdaKey ([string] $d.source) ([string] $d.packageIdentifier)
        if ($State.packages.ContainsKey($k)) { continue }
        $State.packages[$k] = @{ key = $k; name = [string] $d.displayName; packageIdentifier = [string] $d.packageIdentifier; source = [string] $d.source
                                status = 'SkippedByUser'; attempts = 0; exitCode = ''; message = 'Deselected for this deployment; not installed.'; updatedUtc = (Get-WdaNow).ToString('o')
                                restart = ''; restartBoot = ''; interrupted = $false }
    }
    foreach ($a in @($Config.additionalSoftware)) {
        if ($State.additional.ContainsKey($a.id)) { continue }
        $State.additional[$a.id] = @{ id = $a.id; name = [string] $a.name; status = 'Pending'; attempts = 0; exitCode = ''; message = ''; updatedUtc = (Get-WdaNow).ToString('o') }
    }
    foreach ($e in @($State.packages.Values)) {
        $new = -not $e.ContainsKey('operationId')
        Add-WdaEntryFields $e 'app'
        if ($new -and $e.status -eq 'Unavailable') { $e.failureClass = 'Permanent' }
        elseif ($new -and $e.status -eq 'RequiresInteraction') { $e.failureClass = 'Manual' }
    }
    foreach ($e in @($State.additional.Values)) { Add-WdaEntryFields $e 'additional' }
    # Phase 6: one settings restore operation per adapter of the restoration plan.
    foreach ($a in @(Get-WdaSettingsPlan $Config)) {
        if ($State.settings.ContainsKey($a.id)) { continue }
        $State.settings[$a.id] = @{ id = $a.id; name = $a.name; status = 'Pending'; attempts = 0; exitCode = ''; message = ''; updatedUtc = (Get-WdaNow).ToString('o')
                                    restoreOutcome = 'Pending'; items = @(); followUps = @() }
    }
    foreach ($e in @($State.settings.Values)) { Add-WdaEntryFields $e 'settings' }
}

<#
    The settings restore plan of the configuration (engine 1.3.0, Phase 6), validated again here:
    adapter ids, conflict policies and dependency keys must match strict patterns. Returns @() when
    the configuration has no plan (every earlier configuration).
#>
function Get-WdaSettingsPlan {
    param([hashtable] $Config)
    $plan = $(if ($Config.ContainsKey('settingsRestore')) { $Config['settingsRestore'] } else { $null })
    if ($plan -isnot [hashtable] -or [string] $plan['backupId'] -notmatch '^[0-9a-f]{16}$' -or [string] $plan['manifestSha256'] -notmatch '^[0-9A-F]{64}$' -or [string] $plan['folderName'] -notmatch '^[A-Za-z0-9._-]{1,80}$') { return @() }
    $out = @()
    foreach ($a in @($plan['adapters'])) {
        if ($a -isnot [hashtable] -or [string] $a['id'] -cnotmatch '^[a-z0-9][a-z0-9-]{0,31}$' -or [string] $a['conflict'] -notin 'keepExisting', 'restoreBackup', 'skip') { continue }
        $after = @(@($a['after']) | Where-Object { [string] $_ -cmatch '^(winget|msstore):[a-z0-9][a-z0-9._+-]{0,127}$' })
        $out += , @{ id = [string] $a['id']; name = $(if ($a['name']) { [string] $a['name'] } else { [string] $a['id'] }); conflict = [string] $a['conflict']; after = $after; installExtensions = [bool] $a['installExtensions'] }
    }
    return $out
}

<#
    After a restart, packages waiting for one are verified or retried. An operation left Running
    (Installing) by a crash, a power loss or an installer-initiated restart is never assumed to have
    failed or succeeded: it goes back to Pending with "interrupted" set, and the queue checks with
    "winget list" whether it is installed before anything else happens.
#>
function Resume-WdaEntries {
    param([hashtable] $State, [hashtable] $Paths = $null)
    $boot = Get-WdbBootTime
    foreach ($e in @($State.packages.Values)) {
        if ($e.status -eq 'Installing') {
            $e.interrupted = $true
            Set-WdaPackage $e 'Pending' 'The previous attempt was interrupted; checking again.'
            if ($Paths) { Add-WdaAttempt $Paths $e @{ trigger = 'automatic'; attempt = [int] $e.totalAttempts; endUtc = (Get-WdaNow).ToString('o'); result = 'Interrupted'; class = 'Interrupted'; countsTowardLimit = $true; nextAction = 'reconcile with winget list'; message = 'The engine stopped during this attempt (crash, power loss or restart).' } }
            Write-WdaLog "  $($e.name): previous attempt was interrupted."  'WARN'
        } elseif ($e.status -eq 'RequiresRestart' -and $e.restart -and -not (Test-WdaSameBoot ([string] $e.restartBoot) $boot)) {
            $e.interrupted = $true
            Set-WdaPackage $e 'Pending' 'Checking again after the restart.'
        }
    }
    # A settings restore left Running is repeated: each item is compared with the backup first, so
    # what was already written is not written again.
    foreach ($e in @($State.settings.Values)) {
        if ($e.status -ne 'Installing') { continue }
        $e.interrupted = $true
        Set-WdaPackage $e 'Pending' 'The previous restore was interrupted; restoring again (items already restored are only verified).'
        if ($Paths) { Add-WdaAttempt $Paths $e @{ trigger = 'automatic'; attempt = [int] $e.totalAttempts; endUtc = (Get-WdaNow).ToString('o'); result = 'Interrupted'; class = 'Interrupted'; countsTowardLimit = $true; nextAction = 'restore again'; message = 'The engine stopped while restoring these settings.' } }
    }
}

<# Portable packages: (re)creates the Start menu shortcut; a failure is noted, the package stays installed. #>
function Complete-WdaPortable {
    param([hashtable] $P, [hashtable] $Entry)
    if ($P.method -ne 'portable' -or -not $P.portable) { return }
    $r = Set-WdaPortableShortcut $P
    $Entry.shortcutFailed = -not $r.Ok
    Set-WdaPackage $Entry $Entry.status ("$($Entry.message) $($r.Message)".Trim())
    Write-WdaLog "  $($P.name): $($r.Message)" $(if ($r.Ok) { 'INFO' } else { 'WARN' })
}

function Get-WdaCounts {
    param([hashtable] $State)
    # Engine 1.6.0: succeeded and alreadyInstalled count verified installations only; a reported
    # success without evidence is counted as verificationPending or verificationFailed instead.
    $c = [ordered]@{ total = 0; succeeded = 0; alreadyInstalled = 0; skipped = 0; skippedByUser = 0; requiresInteraction = 0; requiresRestart = 0; failed = 0; unavailable = 0; pending = 0; verificationPending = 0; verificationFailed = 0; notAttempted = 0 }
    foreach ($e in @($State.packages.Values) + @($State.additional.Values)) {
        $c.total++
        # Additional Software (a reviewed, hash- and signature-checked installer with no verify block)
        # counts as before 1.6.0: its success is the installer's; its outcome says nothing was verified.
        if ($e.status -in 'Succeeded', 'AlreadyInstalled' -and ([string] $e['operationId']) -notlike 'additional:*') {
            $out = Get-WdaOutcome $e
            if ($out -eq 'InstallerSucceededVerificationFailed') { $c.verificationFailed++; continue }
            if ($out -ne 'InstalledVerified') { $c.verificationPending++; continue }
        }
        switch ($e.status) {
            'Succeeded' { $c.succeeded++ } 'AlreadyInstalled' { $c.alreadyInstalled++ } 'Skipped' { $c.skipped++ } 'SkippedByUser' { $c.skippedByUser++ }
            'RequiresInteraction' { $c.requiresInteraction++ } 'RequiresRestart' { $c.requiresRestart++ }
            'Failed' { $c.failed++ } 'Unavailable' { $c.unavailable++ } 'NotAttempted' { $c.notAttempted++ } default { $c.pending++ }
        }
    }
    $c
}

# ------------------------------------------------------------------------------------------------
# Outcomes
# ------------------------------------------------------------------------------------------------

<#
    Writes result.json, follow-up.txt and the marker and marks the state final. Engine 1.6.0: -Quiet
    (a re-verification) writes no event; -KeepTask (-Mode Verify) never touches the task; otherwise
    the task is removed, unless pending verifications are still to be re-checked at a later start.
#>
function Complete-Wda {
    param([hashtable] $Config, [hashtable] $Paths, [hashtable] $State, [string] $Status, [string] $Reason, [object[]] $Queue = @(), [switch] $Quiet, [switch] $KeepTask)
    $now = (Get-WdaNow).ToString('o')
    # Engine 1.8.0: nothing downloads after the stage has finished, and no runtime phase stays open.
    # Engine 1.12.0: a running download for the security stage finishes first (bounded; nothing is installed).
    try { Complete-WdaPrefetchDownloads $Config $Paths $State } catch { Write-WdaLog "Downloads for the security software: $($_.Exception.Message)" 'WARN' }
    Stop-WdaDownloads $Paths $State
    if ($State['runtime'] -is [System.Collections.IDictionary]) { Close-WdaRuntimeSegment $State }
    # Engine 1.6.0: per-operation verification fields (packages and Additional Software).
    $verificationOf = {
        param($E)
        [ordered]@{ verification = $(if ([string] $E['verification'] -in $script:VerificationStates) { [string] $E['verification'] } else { 'NotApplicable' })
                    verificationEvidence = @(@($E['verificationEvidence']) | Where-Object { $_ -is [System.Collections.IDictionary] } | ForEach-Object { [ordered]@{ kind = [string] $_['kind']; detail = [string] $_['detail']; where = [string] $_['where']; version = [string] $_['version'] } })
                    verificationNote = [string] $E['verificationNote']; outcome = (Get-WdaOutcome $E) }
    }
    $order = @{}
    $i = 0
    foreach ($q in $Queue) { $order[$q.key] = $i++ }
    # Phase 5 (result schema 2): the lifecycle, failure class and attempt history of every operation.
    $resilience = {
        param($E)
        [ordered]@{ operationId = [string] $E['operationId']; lifecycle = (Get-WdaLifecycle $E); failureClass = [string] $E['failureClass']; retryable = [bool] $E['retryable']
                    detection = [string] $E['detection']; nextAttemptUtc = $E['nextAttemptUtc']; waitingFor = [string] $E['waitingFor']; totalAttempts = [int] $E['totalAttempts']
                    manualRetries = [int] $E['manualRetries']; history = @($E['history']) }
    }
    $packages = @($State.packages.Values | Sort-Object @{ Expression = { if ($order.ContainsKey($_.key)) { $order[$_.key] } else { 100000 } } }, key | ForEach-Object {
        $o = [ordered]@{ key = $_.key; name = $_.name; packageIdentifier = $_.packageIdentifier; source = $_.source; status = $_.status
                         attempts = [int] $_.attempts; exitCode = $_.exitCode; message = $_.message; timestampUtc = $_.updatedUtc }
        # Engine 1.4.0: the installer's own exit code (only when WinGet reported one).
        if ($_.ContainsKey('installerExitCode') -and $_.installerExitCode) { $o.installerExitCode = [string] $_.installerExitCode }
        $x = & $resilience $_
        foreach ($k in $x.Keys) { $o[$k] = $x[$k] }
        $x = & $verificationOf $_
        foreach ($k in $x.Keys) { $o[$k] = $x[$k] }
        if ($_['installedVersion']) { $o.installedVersion = [string] $_['installedVersion'] }
        # Engine 1.6.0: what WinGet said about a hash mismatch, and what was done about it.
        if ($_['hashMismatch'] -is [System.Collections.IDictionary]) {
            $h = $_['hashMismatch']
            $o.hashMismatch = [ordered]@{ packageIdentifier = [string] $h['packageIdentifier']; source = [string] $h['source']; version = [string] $h['version']; message = [string] $h['message']; occurrences = [int] $h['occurrences']
                                          sourceUpdated = [bool] $h['sourceUpdated']; staleDownloadsRemoved = @(@($h['staleDownloadsRemoved']) | Where-Object { $_ } | ForEach-Object { [string] $_ }); retried = [bool] $h['retried'] }
        }
        # Engine 1.8.0 (timing): seconds downloading and installing this package.
        if ($_['download'] -is [System.Collections.IDictionary] -or $null -ne $_['installSeconds']) {
            $o.timing = [ordered]@{ downloadSeconds = $(if ($_['download'] -is [System.Collections.IDictionary] -and $null -ne $_['download']['seconds']) { [double] $_['download']['seconds'] } else { $null }); installSeconds = $(if ($null -ne $_['installSeconds']) { [double] $_['installSeconds'] } else { $null }) }
        }
        # Engine 1.11.0 (timing): the rest of the package's time, phase by phase (only what was measured).
        if ($_['timing'] -is [System.Collections.IDictionary]) {
            if (-not $o.Contains('timing')) { $o.timing = [ordered]@{ downloadSeconds = $null; installSeconds = $null } }
            foreach ($k in 'resolutionSeconds', 'lockWaitSeconds', 'downloadWaitSeconds', 'stagingSeconds', 'verificationSeconds', 'retryDelaySeconds', 'gapBeforeSeconds') { if ($null -ne $_['timing'][$k]) { $o.timing[$k] = [double] $_['timing'][$k] } }
        }
        if ($o.Contains('timing') -and $_['download'] -is [System.Collections.IDictionary] -and $null -ne $_['download']['hashSeconds']) { $o.timing.hashSeconds = [double] $_['download']['hashSeconds'] }
        if ([string] $_['installMethod'] -eq 'online' -and [string] $_['cacheMissReason']) { $o.cacheMissReason = [string] $_['cacheMissReason'] }
        # Engine 1.8.0: how it was installed, what the runtime limit left, and its download (no local paths).
        if ([string] $_['installMethod']) { $o.installMethod = [string] $_['installMethod'] }
        if ([string] $_['deadlineState']) { $o.deadlineState = [string] $_['deadlineState'] }
        if ($_['cacheFallback'] -is [System.Collections.IDictionary]) { $o.cacheFallback = [ordered]@{ atUtc = [string] $_['cacheFallback']['atUtc']; message = [string] $_['cacheFallback']['message'] } }
        if ($_['download'] -is [System.Collections.IDictionary] -and [string] $_['download']['status']) {
            $d = $_['download']
            $o.download = [ordered]@{ status = [string] $d['status']; plan = [string] $d['plan']; planReason = [string] $d['planReason']; installerType = [string] $d['installerType']; version = [string] $d['version']
                                      bytes = $(if ($d['bytes']) { [int64] $d['bytes'] } else { $null }); seconds = $(if ($null -ne $d['seconds']) { [double] $d['seconds'] } else { $null }); attempts = [int] $d['attempts']; message = [string] $d['message'] }
        }
        $o
    })
    $additional = @($State.additional.Values | Sort-Object name | ForEach-Object {
        $o = [ordered]@{ id = $_.id; name = $_.name; status = $_.status; attempts = [int] $_.attempts; exitCode = $_.exitCode; message = $_.message; timestampUtc = $_.updatedUtc }
        $x = & $resilience $_
        foreach ($k in $x.Keys) { $o[$k] = $x[$k] }
        $x = & $verificationOf $_
        foreach ($k in $x.Keys) { $o[$k] = $x[$k] }
        $o
    })
    $settings = @($State.settings.Values | Sort-Object { $_.id } | ForEach-Object {
        $o = [ordered]@{ id = $_.id; name = $_.name; status = $_.status; restoreOutcome = [string] $_['restoreOutcome']; attempts = [int] $_.attempts; message = $_.message; timestampUtc = $_.updatedUtc
                         items = @($_['items'] | Where-Object { $_ }); followUps = @($_['followUps'] | Where-Object { $_ }) }
        $x = & $resilience $_
        foreach ($k in $x.Keys) { $o[$k] = $x[$k] }
        $o
    })
    $followUp = @()
    $outstanding = @()
    foreach ($e in $settings) {
        if ($e.status -notin 'Succeeded', 'AlreadyInstalled', 'SkippedByUser' -or $e.restoreOutcome -eq 'ConfigurationPartiallyRestored') { $followUp += ('{0} settings [{1}]: {2}' -f $e.name, $e.restoreOutcome, $e.message) }
        foreach ($f in @($e.followUps)) { $followUp += ('{0} settings: {1}' -f $e.name, $f) }
    }
    if ($Config.ContainsKey('migration') -and $Config['migration'] -is [hashtable]) { foreach ($f in @($Config['migration']['followUps'] | Where-Object { $_ } | Select-Object -First 300)) { $followUp += "Migration: $f" } }
    foreach ($e in $packages + $additional + $settings) {
        if ($e.status -in 'RequiresInteraction', 'RequiresRestart', 'Failed', 'Unavailable', 'Pending', 'Skipped', 'NotAttempted') { $followUp += ('{0} [{1}]: {2}' -f $e.name, $e.status, $e.message) }
        elseif ($e.Contains('key') -and $State.packages.ContainsKey($e.key) -and $State.packages[$e.key].ContainsKey('shortcutFailed') -and $State.packages[$e.key].shortcutFailed) { $followUp += ('{0} [shortcut]: {1}' -f $e.name, $e.message) }
        elseif ($e.status -eq 'Succeeded' -and $e.detection -eq 'Unconfirmed') { $followUp += ('{0} [unconfirmed]: {1}' -f $e.name, $e.message) }
        elseif ($e.status -in 'Succeeded', 'AlreadyInstalled' -and $e.Contains('key') -and $e.Contains('outcome') -and $e.outcome -ne 'InstalledVerified') { $followUp += ('{0} [{1}]: {2} {3}' -f $e.name, $e.outcome, $e.message, $e.verificationNote).Trim() }
        # Outstanding work survives the end of the run: the recovery tool reads it from here.
        if ($e.lifecycle -notin 'Succeeded', 'AlreadySatisfied', 'SkippedByUser') {
            $outstanding += [ordered]@{ operationId = $e.operationId; name = $e.name; status = $e.status; lifecycle = $e.lifecycle; failureClass = $e.failureClass; retryable = $e.retryable; message = $e.message }
        }
    }
    $policy = Get-WdaRetryPolicy $Config
    $b = $State.bootstrap
    $result = [ordered]@{
        schemaVersion      = 2
        stage              = 'applications'
        status             = $Status
        reason             = $Reason
        engineVersion      = $script:EngineVersion
        computer           = $env:COMPUTERNAME
        user               = $env:USERNAME
        startedUtc         = $State.firstStartUtc
        finishedUtc        = $now
        starts             = $State.starts
        reboots            = $State.reboots
        bootstrap          = [ordered]@{ status = $(if ($b) { $b.status } else { 'NotRun' }); method = $(if ($b) { $b.method } else { '' }); winGetVersion = $(if ($b) { $b.version } else { '' }); message = $(if ($b) { $b.message } else { '' }) }
        counts             = Get-WdaCounts $State
        # Engine 1.7.0: the same groups the status showed while the stage ran (the monitor's final view).
        breakdown          = Get-WdaBreakdown $State
        # Engine 1.8.0: the active-work runtime budget and the download/installation pipeline.
        runtime            = Get-WdaRuntimeSummary $State
        pipeline           = Get-WdaPipeline $State
        timing             = Get-WdaTiming $State $now
        packages           = $packages
        additionalSoftware = $additional
        followUp           = $followUp
        outstanding        = $outstanding
        retryPolicy        = [ordered]@{ automatic = $policy.automatic; maxAttempts = $policy.maxAttempts; baseDelaySeconds = $policy.baseDelaySeconds; maxDelaySeconds = $policy.maxDelaySeconds; jitterRatio = $policy.jitterRatio; continueAfterFailure = $policy.continueAfterFailure; maxNetworkDeferrals = $policy.maxNetworkDeferrals }
        recoveries         = @($State.recoveries)
        stateRecoveredFrom = [string] $State.recoveredFrom
    }
    # Engine 1.6.0: re-verification after the stage finished, and the Visual C++ runtimes found (read-only).
    if ($State['reverify'] -is [System.Collections.IDictionary]) { $result.reverification = [ordered]@{ starts = [int] $State.reverify['starts']; sinceUtc = [string] $State.reverify['sinceUtc']; lastUtc = [string] $State.reverify['lastUtc'] } }
    try { $result.runtimes = @(Get-WdaRuntimeInventory | ForEach-Object { [ordered]@{ family = [string] $_['family']; architecture = [string] $_['architecture']; version = [string] $_['version']; displayName = [string] $_['displayName']; source = [string] $_['source'] } }) } catch { $result.runtimes = @() }
    # Phase 6: only when the deployment restores settings or migrates applications, so earlier results keep their shape.
    if (@(Get-WdaSettingsPlan $Config).Count) {
        $result.settings = $settings
        $result.settingsBackup = [ordered]@{ status = $(if ($State.backup) { [string] $State.backup['status'] } else { 'NotSearched' }); message = $(if ($State.backup) { [string] $State.backup['message'] } else { '' }) }
    }
    Write-WdaJson $Paths.Result $result
    # Engine 1.9.0: the final installation audit, whatever changed last.
    Write-WdaAudit $State $Paths -Force
    if (@(Get-WdaSettingsPlan $Config).Count -or ($Config.ContainsKey('migration') -and $Config['migration'] -is [hashtable])) {
        try { Write-WdaJson $Paths.Restoration (Get-WdaRestoration $Config $State $Status $packages $settings) } catch { Write-WdaLog "Could not write restoration.json: $($_.Exception.Message)" 'WARN' }
    }
    $State.final = $Status
    # Engine 1.8.0: cached installers of finished packages are removed; those of NotAttempted ones stay for the recovery tool.
    foreach ($e in @($State.packages.Values)) {
        if ($e -isnot [hashtable] -or $e['download'] -isnot [System.Collections.IDictionary] -or $e.status -in 'Pending', 'NotAttempted') { continue }
        if ($e.download['dir']) { Remove-WdaCacheFolder $Paths ([string] $e.download['dir']) }
        if ($e.download['status'] -eq 'Verified') { $e.download.status = 'Removed' }
        # What WinGet left in the one folder the engine handed a version to (after a failed
        # installation WinGet keeps the file). Nothing else in %TEMP%\WinGet is touched.
        if ($e.download['stagedDir']) { Remove-WdaWinGetStage $e.download; $e.download.stagedDir = '' }
    }
    # Engine 1.6.0: pending verifications keep the task (bounded) so the next sign-in or restart re-checks them.
    $reverify = (-not $KeepTask) -and (Test-WdaReverifyWanted $State)
    if ($reverify -and $State['reverify'] -isnot [System.Collections.IDictionary]) { $State.reverify = @{ starts = 0; sinceUtc = $now; lastUtc = '' } }
    Save-WdaState $State $Paths
    $text = @("Windows Deployment Builder - application setup: $Status", $Reason, '') + @($followUp | ForEach-Object { "- $_" })
    try { [System.IO.File]::WriteAllText($Paths.FollowUp, ($text -join "`r`n") + "`r`n", (New-Object System.Text.UTF8Encoding($false))) } catch { }
    if ($Status -in 'Succeeded', 'CompletedWithFollowUp', 'CompletedWithFailures') {
        if (-not (Test-Path -LiteralPath $Paths.MarkerDir)) { New-Item -ItemType Directory -Path $Paths.MarkerDir -Force | Out-Null }
        Write-WdaJson $Paths.Marker ([ordered]@{ status = $Status; finishedUtc = $now; result = $Paths.Result })
    }
    $level = switch ($Status) { 'Succeeded' { 'INFO' } { $_ -in 'CompletedWithFollowUp', 'CompletedWithFailures' } { 'WARN' } default { 'ERROR' } }
    $c = $result.counts
    Write-WdaLog ("FINISHED: {0}. {1} Succeeded {2}, already installed {3}, follow-up {4}, failed {5}, unavailable {6}, pending {7}, restarts {8}." -f $Status, $Reason, $c.succeeded, $c.alreadyInstalled, ($c.requiresInteraction + $c.requiresRestart), $c.failed, $c.unavailable, $c.pending, $State.reboots) $level
    foreach ($e in $packages) { if ($e.status -notin 'Succeeded', 'AlreadyInstalled') { Write-WdaLog ("  {0,-19} {1} ({2}:{3}) {4}" -f $e.status.ToUpperInvariant(), $e.name, $e.source, $e.packageIdentifier, $e.message) } }
    $eventId = switch ($Status) { 'Succeeded' { 2100 } 'CompletedWithFailures' { 2101 } 'Failed' { 2102 } 'Offline' { 2103 } default { 2104 } }
    $entryType = switch ($Status) { 'Succeeded' { 'Information' } { $_ -in 'CompletedWithFollowUp', 'CompletedWithFailures' } { 'Warning' } default { 'Error' } }
    if (-not $Quiet) { Write-WdaEvent $eventId "Application setup finished: $Status. $Reason See $($Paths.Result)." $entryType }
    Set-WdaStatus $Status $Reason $State
    if ($KeepTask) { }
    elseif ($reverify) { Write-WdaLog "Verification of $(@($State.packages.Values | Where-Object { $_['verification'] -eq 'Pending' }).Count) package(s) is pending; the task stays registered to check again at the next sign-in or start." }
    else { Unregister-WdaTask $Config }
    return "Finished:$Status"
}

<#
    The structured restoration result (restoration.json, Phase 6): for every application of the
    migration plan and every settings adapter, one outcome from a fixed vocabulary:
      InstalledSuccessfully, AlreadyInstalled, ConfigurationRestored, ConfigurationPartiallyRestored,
      KeptExisting, ManualActionRequired, WaitingForUser, WaitingForBackup, BlockedByDependency,
      Unsupported, Failed, SkippedByUser, Pending.
    Read by people (follow-up), the deployment report and the later health verification.
#>
function Get-WdaRestoration {
    param([hashtable] $Config, [hashtable] $State, [string] $Status, [object[]] $Packages, [object[]] $Settings)
    $appOutcome = @{ Succeeded = 'InstalledSuccessfully'; AlreadyInstalled = 'AlreadyInstalled'; SkippedByUser = 'SkippedByUser'; RequiresInteraction = 'ManualActionRequired'
                     RequiresRestart = 'ManualActionRequired'; Skipped = 'BlockedByDependency'; Failed = 'Failed'; Unavailable = 'Failed'; Pending = 'Pending'; Installing = 'Pending' }
    $mig = $(if ($Config.ContainsKey('migration') -and $Config['migration'] -is [hashtable]) { $Config['migration'] } else { @{} })
    $apps = @()
    foreach ($m in @($mig['applications'])) {
        if ($m -isnot [hashtable]) { continue }
        $key = ([string] $m['key']).ToLowerInvariant()
        $decision = [string] $m['decision']
        $o = 'Unsupported'; $detail = ''
        if ($decision -eq 'exclude') { $o = 'SkippedByUser'; $detail = 'Excluded from this migration.' }
        elseif ($key -like 'additional:*' -and $State.additional.ContainsKey($key.Substring(11))) { $x = $State.additional[$key.Substring(11)]; $o = $(if ($appOutcome.ContainsKey($x.status)) { $appOutcome[$x.status] } else { 'Pending' }); $detail = [string] $x.message }
        elseif ($key -and $State.packages.ContainsKey($key)) { $x = $State.packages[$key]; $o = $(if ($appOutcome.ContainsKey($x.status)) { $appOutcome[$x.status] } else { 'Pending' }); $detail = [string] $x.message }
        elseif ($decision -eq 'optional') { $o = 'SkippedByUser'; $detail = 'Kept as optional and not selected for this deployment.' }
        elseif ($decision -eq 'manual') { $o = 'ManualActionRequired'; $detail = 'Install it by hand (no unattended installation is available).' }
        else { $detail = 'No supported installation method.' }
        $apps += , [ordered]@{ inventoryId = [string] $m['inventoryId']; displayName = [string] $m['displayName']; decision = $decision; key = $key; outcome = $o; detail = $detail }
    }
    $set = @($Settings | ForEach-Object { [ordered]@{ adapterId = $_.id; name = $_.name; outcome = $(if ($_.restoreOutcome) { $_.restoreOutcome } else { 'Pending' }); detail = $_.message; items = @($_.items); followUps = @($_.followUps); attempts = $_.totalAttempts } })
    $counts = [ordered]@{}
    foreach ($x in @($apps) + @($set)) { $k = [string] $x.outcome; if ($counts.Contains($k)) { $counts[$k]++ } else { $counts[$k] = 1 } }
    $plan = $(if ($Config.ContainsKey('settingsRestore')) { $Config['settingsRestore'] } else { $null })
    [ordered]@{
        format        = 'windows-deployment-builder/restoration-result'
        formatVersion = 1
        generatedUtc  = (Get-WdaNow).ToString('o')
        stageStatus   = $Status
        inventoryId   = [string] $mig['inventoryId']
        backupId      = $(if ($plan -is [hashtable]) { [string] $plan['backupId'] } else { '' })
        backup        = [ordered]@{ status = $(if ($State.backup) { [string] $State.backup['status'] } elseif ($plan) { 'NotSearched' } else { 'None' }); message = $(if ($State.backup) { [string] $State.backup['message'] } else { '' }) }
        applications  = @($apps)
        settings      = @($set)
        followUps     = @(@($mig['followUps']) | Where-Object { $_ } | ForEach-Object { [string] $_ } | Select-Object -First 300)
        counts        = $counts
    }
}

# --- Engine 1.11.0: install-lock fairness ---------------------------------------------------------
# An engine that waits for the install lock writes <dataRoot>\state\install-lock.waiting\<owner>.json
# { owner, sinceUtc, bootTimeUtc }. Between two packages this engine lets a waiting engine of another
# owner (this boot, waiting for less than 30 min) take the lock first: it pauses, checking every 2 s,
# for at most 5 min. While it waits for the lock itself, it writes its own waiting file.
$script:FairnessMaxSeconds = 300
$script:FairnessPollSeconds = 2
$script:FairnessStaleMinutes = 30

function Get-WdaLockWaitingDir { param([hashtable] $Config) Join-Path (Join-Path $Config.dataRoot 'state') 'install-lock.waiting' }
function Get-WdaLockOwner { param([hashtable] $Config) (Get-WdaRestartRequestPath $Config).Owner }

<# Owners (other than this engine) waiting for the install lock now: this boot, for less than 30 minutes. #>
function Get-WdaLockWaiters {
    param([hashtable] $Config)
    $dir = Get-WdaLockWaitingDir $Config
    $out = @()
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { return , $out }
    $me = Get-WdaLockOwner $Config
    $boot = Get-WdbBootTime
    foreach ($f in @(Get-ChildItem -LiteralPath $dir -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
        $m = $null
        try { $m = Read-WdaJson $f.FullName } catch { }
        if ($m -isnot [System.Collections.IDictionary]) { continue }
        $owner = $(if ($m['owner']) { [string] $m['owner'] } else { $f.BaseName })
        if ($owner -eq $me -or $f.BaseName -eq $me) { continue }
        if (-not (Test-WdaSameBoot ([string] $m['bootTimeUtc']) $boot)) { continue }
        $since = $null
        try { $since = ConvertTo-WdaDate ([string] $m['sinceUtc']) } catch { }
        if (-not $since -or ((Get-WdaNow) - $since).TotalMinutes -ge $script:FairnessStaleMinutes) { continue }
        $out += $owner
    }
    return , $out
}

function Set-WdaLockWaiting {
    param([hashtable] $Config, [bool] $On)
    $dir = Get-WdaLockWaitingDir $Config
    $file = Join-Path $dir ((Get-WdaLockOwner $Config) + '.json')
    try {
        if ($On) {
            if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
            Write-WdaJson $file ([ordered]@{ owner = (Get-WdaLockOwner $Config); sinceUtc = (Get-WdaNow).ToString('o'); bootTimeUtc = (Get-WdbBootTime) })
        } elseif (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }
    } catch { Write-WdaLog "Install-lock waiting file: $($_.Exception.Message)" 'WARN' }
}

<#
    Takes the install lock for the next package: first lets a waiting engine of another owner go
    (bounded), then tries the lock at once; if it is held, announces its own wait and waits up to
    lockWaitMinutes. Returns the lock, or $null.
#>
function Enter-WdaInstallLockFair {
    param([hashtable] $Config)
    $from = Get-WdaNow
    $waiters = Get-WdaLockWaiters $Config
    if (@($waiters).Count) {
        Write-WdaLog "  $(@($waiters) -join ', ') is waiting for the install lock; letting it go first (at most $($script:FairnessMaxSeconds / 60) min)."
        while (@($waiters).Count -and ((Get-WdaNow) - $from).TotalSeconds -lt $script:FairnessMaxSeconds) {
            Wait-Wda $script:FairnessPollSeconds
            Invoke-WdaBackgroundWork
            $waiters = Get-WdaLockWaiters $Config
        }
    }
    $lock = Enter-WdbInstallLock $Config.dataRoot 'Applications' 0
    if ($lock) { return $lock }
    Set-WdaLockWaiting $Config $true
    try { return (Enter-WdbInstallLock $Config.dataRoot 'Applications' ([int] $Config.lockWaitMinutes * 60)) }
    finally { Set-WdaLockWaiting $Config $false }
}

<# Engine 1.11.0: true when the orchestrator owns restarts (restartOwner = orchestrator); the engine then only requests them. #>
function Test-WdaOrchestratorRestarts { param([hashtable] $Config) ([string] $Config['restartOwner'] -eq 'orchestrator') }

<#
    Engine 1.11.0: the deployment's main state folder (<dataRoot>\state): for the security run, whose
    data folder is <dataRoot>\Security, the state folder of its parent. The ready marker and the
    orchestrator's restart refusal live there.
#>
function Get-WdaDeploymentStateDir {
    param([hashtable] $Config)
    $root = [string] $Config.dataRoot
    if ((Split-Path -Leaf $root) -eq 'Security' -and [string] $Config.taskName -eq 'SecuritySoftware') { $root = Split-Path -Parent $root }
    Join-Path $root 'state'
}

<# Engine 1.11.0: this engine's restart request file (contracts 4): <dataRoot>\state\restart-requests\<owner>.json. #>
function Get-WdaRestartRequestPath {
    param([hashtable] $Config)
    # <dataRoot>\state\restart-requests of this run (the security run: Security\state\restart-requests;
    # the orchestrator reads both). Derived from the data folder, never from an absolute configured path.
    $dir = Join-Path (Join-Path $Config.dataRoot 'state') 'restart-requests'
    $owner = ([string] $Config.taskName).Substring(0, 1).ToLowerInvariant() + ([string] $Config.taskName).Substring(1)
    @{ Dir = $dir; File = (Join-Path $dir "$owner.json"); Owner = $owner }
}

<# Writes the restart request (valid only in this boot). Returns $true when it was written. #>
function Write-WdaRestartRequest {
    param([hashtable] $Config, [string] $Reason)
    $r = Get-WdaRestartRequestPath $Config
    try {
        if (-not (Test-Path -LiteralPath $r.Dir)) { New-Item -ItemType Directory -Path $r.Dir -Force | Out-Null }
        Write-WdaJson $r.File ([ordered]@{ owner = $r.Owner; reason = $Reason; requestedUtc = (Get-WdaNow).ToString('o'); bootTimeUtc = (Get-WdbBootTime); resume = 'install' })
        return $true
    } catch { Write-WdaLog "The restart request could not be written: $($_.Exception.Message)" 'WARN'; return $false }
}

<#
    Engine 1.11.0: two boot times (Get-WdbBootTime, ISO 8601 UTC) name the same boot when they differ
    by at most 240 s (Windows can report the last boot time a few seconds apart). Values that are not
    dates (or 'unknown') are compared as text.
#>
function Test-WdaSameBoot {
    param([string] $A, [string] $B)
    if (-not $A -or -not $B -or $A -eq 'unknown' -or $B -eq 'unknown') { return ($A -and $A -eq $B -and $A -ne 'unknown') }
    $x = [DateTime]::MinValue; $y = [DateTime]::MinValue
    $st = [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal
    if ([DateTime]::TryParse($A, [Globalization.CultureInfo]::InvariantCulture, $st, [ref] $x) -and [DateTime]::TryParse($B, [Globalization.CultureInfo]::InvariantCulture, $st, [ref] $y)) {
        return ([Math]::Abs(($x - $y).TotalSeconds) -le 240)
    }
    return ($A -eq $B)
}

<# True while this engine's own restart request of the current boot is outstanding (the computer has not restarted yet). #>
function Test-WdaRestartRequested {
    param([hashtable] $Config)
    $r = Get-WdaRestartRequestPath $Config
    if (-not (Test-Path -LiteralPath $r.File -PathType Leaf)) { return $false }
    $m = $null
    try { $m = Read-WdaJson $r.File } catch { }
    return ($m -is [System.Collections.IDictionary] -and (Test-WdaSameBoot ([string] $m['bootTimeUtc']) (Get-WdbBootTime)))
}

<#
    Engine 1.11.0: the orchestrator's refusal of further restarts in this boot (restart limit reached):
    <dataRoot>\state\restart-declined.json { declinedUtc, bootTimeUtc, reason }, written in the main
    deployment's state folder (Get-WdaDeploymentStateDir), so the security run reads the same file. Returns the reason ('' when there is no refusal for the current boot).
#>
function Get-WdaRestartDeclined {
    param([hashtable] $Config)
    $file = Join-Path (Get-WdaDeploymentStateDir $Config) 'restart-declined.json'
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { return '' }
    $m = $null
    try { $m = Read-WdaJson $file } catch { }
    if ($m -isnot [System.Collections.IDictionary] -or -not (Test-WdaSameBoot ([string] $m['bootTimeUtc']) (Get-WdbBootTime))) { return '' }
    $why = [string] $m['reason']
    return $(if ($why) { Protect-WdaText $why 300 } else { 'the deployment restart limit was reached' })
}

<#
    Engine 1.11.0: the orchestrator declined further restarts. This engine's own request is withdrawn,
    the packages that waited for the restart become RequiresRestart follow-ups (nothing is restarted,
    nothing is assumed installed), and the run continues with the other packages. Returns $true when
    the refusal applies.
#>
function Resolve-WdaRestartDeclined {
    param([hashtable] $Config, [hashtable] $Paths, [hashtable] $State)
    if (-not (Test-WdaOrchestratorRestarts $Config)) { return $false }
    $why = Get-WdaRestartDeclined $Config
    if (-not $why) { return $false }
    $r = Get-WdaRestartRequestPath $Config
    if (Test-Path -LiteralPath $r.File) { Remove-Item -LiteralPath $r.File -Force -ErrorAction SilentlyContinue }
    foreach ($e in @($State.packages.Values)) {
        if ($e -isnot [hashtable] -or [string] $e['status'] -ne 'RequiresRestart' -or -not $e['restart']) { continue }
        $installed = ([string] $e['restart'] -eq 'verify')
        $e.restart = ''
        $e.failureClass = 'RebootRequired'
        Set-WdaPackage $e 'RequiresRestart' $(if ($installed) { "Installed; it finishes after a restart, which the deployment declined ($why). Restart the computer to finish it." } else { "Not installed: it needs a restart first, which the deployment declined ($why). Restart the computer, then retry it with the recovery tool." })
    }
    if (-not $State['restartDeclined']) {
        $State.restartDeclined = @{ atUtc = (Get-WdaNow).ToString('o'); reason = $why }
        Write-WdaLog "The deployment declined further restarts ($why); continuing without one. Packages that needed it are restart follow-ups." 'WARN'
    }
    Save-WdaState $State $Paths
    return $true
}

function Request-WdaReboot {
    param([hashtable] $Config, [hashtable] $Paths, [hashtable] $State, [string] $Reason)
    # Engine 1.11.0 (contracts 4): the orchestrator owns restarts. The engine records the restart as
    # before (counted, packages marked with this boot), saves that, then writes its request and stops
    # at this safe point; it never restarts the computer itself. The orchestrator restarts under the install lock.
    if (Test-WdaOrchestratorRestarts $Config) {
        $State.reboots = [int] $State.reboots + 1
        $boot = Get-WdbBootTime
        foreach ($e in @($State.packages.Values)) { if ($e.status -eq 'RequiresRestart') { $e.restartBoot = $boot } }
        Set-WdaRuntimeRestart $State
        # The state is saved before the request exists, so a restart right after the request never loses it.
        Save-WdaState $State $Paths
        if (-not (Write-WdaRestartRequest $Config $Reason)) {
            $State.reboots = [int] $State.reboots - 1
            Save-WdaState $State $Paths
            Set-WdaStatus 'RebootDeferred' $Reason $State
            return 'RebootDeferred'
        }
        Write-WdaLog "Restart $($State.reboots)/$($Config.maxReboots) requested from the orchestrator: $Reason. Stopping until after it."
        Set-WdaStatus 'WaitingForRestart' $Reason $State
        Write-WdaEvent 2001 "Restart requested to continue application setup ($Reason); the deployment orchestrator restarts the computer."
        return 'WaitingForRestart'
    }
    $lock = Enter-WdbInstallLock $Config.dataRoot 'Applications' ([int] $Config.lockWaitMinutes * 60)
    if (-not $lock) {
        Write-WdaLog "Restart deferred ($Reason): another installation holds the install lock." 'WARN'
        Set-WdaStatus 'RebootDeferred' $Reason $State
        return 'RebootDeferred'
    }
    try {
        $State.reboots = [int] $State.reboots + 1
        $boot = Get-WdbBootTime
        foreach ($e in @($State.packages.Values)) { if ($e.status -eq 'RequiresRestart') { $e.restartBoot = $boot } }
        Set-WdaRuntimeRestart $State
        Save-WdaState $State $Paths
        Write-WdaLog "Restart $($State.reboots)/$($Config.maxReboots): $Reason. Resuming after sign-in."
        Set-WdaStatus 'Rebooting' $Reason $State
        Write-WdaEvent 2001 "Restarting to continue application setup ($Reason)."
        Set-WdbRestartPending $Config.dataRoot 'Applications' $Reason
        Invoke-WdaReboot -WarningSeconds ([int] $Config.rebootWarningSeconds) -Reason $Reason
        Wait-Wda ([int] $Config.rebootWarningSeconds + 120)
    } finally {
        Exit-WdbInstallLock $lock
    }
    return 'Rebooting'
}

function Test-WdaCanRestart {
    param([hashtable] $Config, [hashtable] $State)
    # Engine 1.11.0: no restart once the orchestrator has declined further restarts in this boot.
    ($Config.restartPolicy -eq 'whenRequired') -and ([int] $State.reboots -lt [int] $Config.maxReboots) -and -not ((Test-WdaOrchestratorRestarts $Config) -and (Get-WdaRestartDeclined $Config))
}

function Get-WdaFinalStatus {
    param([hashtable] $State)
    $c = Get-WdaCounts $State
    if ($c.failed -gt 0 -or $c.unavailable -gt 0) { return 'CompletedWithFailures' }
    if ($c.requiresInteraction -gt 0 -or $c.requiresRestart -gt 0) { return 'CompletedWithFollowUp' }
    # Engine 1.8.0: packages the runtime limit left untouched are a follow-up (recovery tool), not a failure.
    if ($c.notAttempted -gt 0) { return 'CompletedWithFollowUp' }
    # Phase 5: a success WinGet reported but winget list cannot confirm is not a silent success.
    if (@($State.packages.Values | Where-Object { $_.status -eq 'Succeeded' -and $_['detection'] -eq 'Unconfirmed' }).Count) { return 'CompletedWithFollowUp' }
    # Phase 6: settings restore operations (counted on their own; the package counts are unchanged).
    $settings = @($State.settings.Values)
    if (@($settings | Where-Object { $_.status -eq 'Failed' }).Count) { return 'CompletedWithFailures' }
    if (@($settings | Where-Object { $_.status -notin 'Succeeded', 'AlreadyInstalled', 'SkippedByUser' -or $_['restoreOutcome'] -eq 'ConfigurationPartiallyRestored' }).Count) { return 'CompletedWithFollowUp' }
    # Engine 1.6.0: only verified installations are a success (pending or failed verification is a follow-up).
    if ($c.verificationPending -gt 0 -or $c.verificationFailed -gt 0) { return 'CompletedWithFollowUp' }
    return 'Succeeded'
}

<#
    Engine 1.6.0: true while a package's verification is pending and the re-verification budget
    ($script:ReverifyMaxStarts starts within $script:ReverifyMaxDays days of the first completion) lasts.
#>
function Test-WdaReverifyWanted {
    param([hashtable] $State)
    if (-not @($State.packages.Values | Where-Object { $_['verification'] -eq 'Pending' -and $_.status -ne 'SkippedByUser' }).Count) { return $false }
    $r = $State['reverify']
    if ($r -isnot [System.Collections.IDictionary]) { return $true }
    if ([int] $r['starts'] -ge $script:ReverifyMaxStarts) { return $false }
    if ($r['sinceUtc'] -and ((Get-WdaNow) - (ConvertTo-WdaDate $r['sinceUtc'])).TotalDays -ge $script:ReverifyMaxDays) { return $false }
    return $true
}

<# The reason text of a final status (shared by the run and by re-verification). #>
function Get-WdaFinalReason {
    param([hashtable] $Config, [hashtable] $State, [string] $Final)
    $reason = switch ($Final) {
        'Succeeded' { 'Every selected application is installed.' }
        'CompletedWithFollowUp' { 'Some applications need manual follow-up (interaction, a restart or a manual check).' }
        default { 'Some applications could not be installed.' }
    }
    if (@($State.packages.Values | Where-Object { $_['failureClass'] -eq 'Budget' }).Count) { $reason += " The runtime limit ($($Config.maxRuntimeHours) h) was reached." }
    $na = @($State.packages.Values | Where-Object { $_.status -eq 'NotAttempted' })
    if ($na.Count) {
        $int = @($na | Where-Object { [string] $_['deadlineState'] -in 'interrupted', 'retry' }).Count
        $reason += " The application runtime limit ($(Get-WdaRuntimeLimitHours $Config) h of active work) was reached: $($na.Count - $int) application(s) were not attempted$(if ($int) { " and $int interrupted attempt(s) are eligible for retry" }); none of them failed. Resume them with the deployment recovery tool (cached installers are reused)."
    }
    if ($State.halted) { $reason += " Stopped after $($State.halted) failed (continue after a failure is off)." }
    $pending = @($State.packages.Values | Where-Object { $_['verification'] -eq 'Pending' }).Count
    $failedV = @($State.packages.Values | Where-Object { $_.status -in 'Succeeded', 'AlreadyInstalled' -and $_['verification'] -eq 'Failed' }).Count
    if ($pending) { $reason += " The installation of $pending application(s) is verified again after the next sign-in or restart (or with -Mode Verify)." }
    if ($failedV) { $reason += " $failedV application(s) reported success but no installation evidence was found." }
    if ($Final -ne 'Succeeded') { $reason += ' Failed and unfinished applications can be retried with the deployment recovery tool.' }
    return $reason
}

# ------------------------------------------------------------------------------------------------
# Stages
# ------------------------------------------------------------------------------------------------

function Invoke-WdaBootstrapStep {
    param([hashtable] $Config, [hashtable] $Paths, [hashtable] $State, [switch] $CheckOnly)
    $t0 = Get-WdaNow
    $b = Invoke-WgbBootstrap -CheckOnly:$CheckOnly -AllowRegister ([bool] $Config.registerAppInstaller) -AllowOnlineRepair ([bool] $Config.onlineRepair) `
        -OfflinePath $Paths.Offline -MinimumVersion ([string] $Config.minimumWinGetVersion)
    # Engine 1.11.0 (timing): WinGet initialization (check, registration or repair).
    Add-WdaStageTime $State 'wingetInitSeconds' ((Get-WdaNow) - $t0).TotalSeconds
    foreach ($s in @($b.Steps)) { Write-WdaLog "  WinGet: $s" }
    $State.bootstrap = @{ status = $b.Status; method = $b.Method; version = $b.Version; message = $b.Message; path = $b.Path; atUtc = (Get-WdaNow).ToString('o') }
    if ($b.Status -in 'Healthy', 'Repaired') { $script:WinGet = $b.Path }
    $b
}

function Add-WdaStageTime {
    param([hashtable] $State, [string] $Name, [double] $Seconds)
    if ($State['stageTiming'] -isnot [System.Collections.IDictionary]) { $State['stageTiming'] = @{} }
    $State.stageTiming[$Name] = [Math]::Round([double] $State.stageTiming[$Name] + [Math]::Max(0.0, $Seconds), 1)
}

function Invoke-WdaAvailability {
    param([hashtable] $Config, [hashtable] $Paths, [hashtable] $State, [object[]] $Queue)
    $t0 = Get-WdaNow
    try { Invoke-WdaAvailabilityCore $Config $Paths $State $Queue }
    # Engine 1.11.0 (timing): metadata resolution of the whole queue ("winget show" per package).
    finally { Add-WdaStageTime $State 'resolutionSeconds' ((Get-WdaNow) - $t0).TotalSeconds }
}

function Invoke-WdaAvailabilityCore {
    param([hashtable] $Config, [hashtable] $Paths, [hashtable] $State, [object[]] $Queue)
    foreach ($p in $Queue) {
        $e = $State.packages[$p.key]
        if ($e.status -ne 'Pending' -or $e.attempts -gt 0) { continue }
        $a = Test-WdaAvailable $p (Join-Path $Paths.PackageLogs 'availability.log')
        # Engine 1.8.0: downloads already started keep being collected and new ones started meanwhile.
        Invoke-WdaBackgroundWork
        if ($a -eq 'NotFound') {
            Set-WdaPackage $e 'Unavailable' "No package $($p.packageIdentifier) in source $($p.source)." '0x8A150014'
            Write-WdaLog "  unavailable $($p.name) ($($p.source):$($p.packageIdentifier))" 'WARN'
        }
    }
    $State.prepared = $true
}

function Invoke-WdaAdditional {
    param([hashtable] $Config, [hashtable] $Paths, [hashtable] $State)
    foreach ($a in @($Config.additionalSoftware)) {
        $e = $State.additional[$a.id]
        if ($e.status -in $script:Terminal) { continue }
        # Engine 1.9.0: validated as data before anything is used; a refused entry is never run.
        $bad = $(if ($a -is [hashtable]) { Test-WdaAdditionalSpec $a } else { 'it is not a configuration entry' })
        if ($bad) {
            $e.failureClass = 'Integrity'
            Set-WdaPackage $e 'Failed' "Refused: $bad; nothing was downloaded or run."
            continue
        }
        if ($a.execution -ne 'automatic') {
            # Engine 1.9.0: the address as recorded (no user name, password or credential-like parameters).
            $safeUrl = ConvertTo-WdaSafeUrl ([string] $a.downloadUrl)
            $where = $(if ($safeUrl) { "official download $safeUrl" } else { 'the publisher' })
            $hash = $(if ($a.sha256) { "; verify SHA-256 $($a.sha256)" } else { '' })
            $e.failureClass = 'Manual'
            Set-WdaPackage $e 'RequiresInteraction' "Manual follow-up: install from $where$hash."
            continue
        }
        $file = Join-Path $Paths.Installers ([string] $a.fileName)
        if (-not $a.fileName -or -not (Test-Path -LiteralPath $file)) {
            $e.failureClass = 'Manual'
            Set-WdaPackage $e 'RequiresInteraction' "Installer not supplied: place $($a.fileName) in $($Paths.Installers) and run the installer again."
            continue
        }
        $actual = Get-WdaFileHash $file
        if ($actual -ne ([string] $a.sha256).ToUpperInvariant()) {
            $e.failureClass = 'Integrity'
            Set-WdaPackage $e 'Failed' "SHA-256 mismatch (expected $($a.sha256), found $actual); not executed."
            continue
        }
        if ($a.installerType -in 'exe', 'msi' -and -not (Test-WdaSignature $file)) {
            $e.failureClass = 'Integrity'
            Set-WdaPackage $e 'Failed' 'No valid Authenticode signature; not executed.'
            continue
        }
        $lock = Enter-WdbInstallLock $Config.dataRoot 'Applications' ([int] $Config.lockWaitMinutes * 60)
        if (-not $lock) { return 'WaitingForLock' }
        try {
            $e.attempts = [int] $e.attempts + 1
            $e.totalAttempts = [int] $e.totalAttempts + 1
            Set-WdaPackage $e 'Installing'
            Save-WdaState $State $Paths
            $started = (Get-WdaNow).ToString('o')
            $code = Start-WdaInstaller $file ([string] $a.installerType) @($a.silentArgs) ([int] $Config.packageTimeoutMinutes)
            $e.failureClass = ''
            if ($null -eq $code) { $e.failureClass = 'Timeout'; Set-WdaPackage $e 'Failed' 'Timed out.' }
            elseif ($code -eq 0) { Set-WdaPackage $e 'Succeeded' 'Installed.' $code }
            elseif ($code -in 3010, 1641) { Set-WdaPackage $e 'Succeeded' 'Installed; a restart is required to finish.' $code }
            else { $e.failureClass = 'Unknown'; Set-WdaPackage $e 'Failed' "Installer exit code $code." $code }
            $e.retryable = ($e.status -eq 'Failed')
            Add-WdaAttempt $Paths $e @{ trigger = 'automatic'; attempt = [int] $e.totalAttempts; startUtc = $started; endUtc = (Get-WdaNow).ToString('o'); result = $e.status; exitCode = [string] $e.exitCode
                class = [string] $e.failureClass; countsTowardLimit = $true; nextAction = $(if ($e.status -eq 'Failed') { 'manual retry (recovery tool)' } else { 'none' }); rebootRequired = [bool] ($code -in 3010, 1641); message = $e.message }
        } finally {
            Exit-WdbInstallLock $lock
        }
        Write-WdaLog "  additional $($a.name): $($e.status) $($e.message)"
    }
    return $null
}

# ------------------------------------------------------------------------------------------------
# Phase 6: application settings restore (after the applications they belong to)
# ------------------------------------------------------------------------------------------------

<# Where a settings backup may be: the drop folder under the data root, then every ready drive. #>
function Get-WdaBackupCandidates {
    param([hashtable] $Config, [string] $FolderName)
    $out = @(Join-Path (Join-Path (Join-Path $Config.dataRoot 'Backup') 'incoming') $FolderName)
    foreach ($d in [IO.DriveInfo]::GetDrives()) {
        try { if (-not $d.IsReady -or [string] $d.DriveType -notin 'Removable', 'Fixed', 'Network') { continue } } catch { continue }
        $out += Join-Path $d.RootDirectory.FullName "WindowsDeployment\backups\$FolderName"
        $out += Join-Path $d.RootDirectory.FullName $FolderName
    }
    return $out
}

<# The staged backup holds personal settings: SYSTEM, Administrators and this user only. #>
function Protect-WdaBackupFolder {
    param([string] $Path)
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    Protect-WdaFolder $Path @('*S-1-5-18:(OI)(CI)F', '*S-1-5-32-544:(OI)(CI)F', "*$($sid):(OI)(CI)F")
}

function Protect-WdaFolder {
    param([string] $Root, [string[]] $Grant = @('*S-1-5-18:(OI)(CI)F', '*S-1-5-32-544:(OI)(CI)F', '*S-1-5-32-545:(OI)(CI)RX'))
    # Only the folder itself gets explicit entries; Windows propagates them to everything below.
    # Never icacls /T with (OI)(CI) grants: on files those entries are dropped, which leaves every
    # file protected with no entries at all, unreadable even for SYSTEM and Administrators.
    # No /C either: with it icacls exits with 0 even when it fails.
    & icacls.exe $Root /inheritance:r /grant:r @Grant /Q | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "icacls failed with exit code $LASTEXITCODE on $Root; the folder is not protected." }
    # Repairs what an earlier version left below (files protected with no entries, folders with a
    # protected copy of these entries): they inherit again. Deliberately private folders (settings
    # backups) have other entries and keep them.
    function Get-Entries { param($Acl) (@($Acl.Access | ForEach-Object { "$($_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value)=$([int] $_.FileSystemRights)" }) | Sort-Object) -join ';' }
    $own = Get-Entries (Get-Acl -LiteralPath $Root)
    foreach ($item in @(Get-ChildItem -LiteralPath $Root -Recurse -Force -Attributes !ReparsePoint -ErrorAction SilentlyContinue)) {
        $damaged = $true
        try {
            $acl = Get-Acl -LiteralPath $item.FullName
            $e = Get-Entries $acl
            $damaged = $acl.AreAccessRulesProtected -and ($e -eq '' -or $e -eq $own)
        } catch { }
        if (-not $damaged) { continue }
        & icacls.exe $item.FullName /reset /Q | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "icacls /reset failed with exit code $LASTEXITCODE on $($item.FullName); the folder is not protected." }
    }
}

<#
    Finds the settings backup of the plan, identified only by its folder name and the SHA-256 of its
    manifest (pinned in the verified configuration), validates every file, copies it to
    <dataRoot>\Backup\<backupId> and validates the copy. A backup with any other hash, a modified
    file, a link or an unexpected path is rejected. Returns the validated staged backup or $null.
#>
function Invoke-WdaBackupStaging {
    param([hashtable] $Config, [hashtable] $Paths, [hashtable] $State)
    $plan = $Config['settingsRestore']
    if (-not @(Get-WdaSettingsPlan $Config).Count) { return $null }
    if (-not (Get-Command Test-WdbBackup -CommandType Function -ErrorAction SilentlyContinue)) {
        $State.backup = @{ status = 'LibraryMissing'; atUtc = (Get-WdaNow).ToString('o'); message = 'WdbMigration.ps1 is not among the engine files; settings cannot be restored.' }
        return $null
    }
    $target = Join-Path $Paths.Backup ([string] $plan['backupId'])
    if ($State.backup -and $State.backup['status'] -eq 'Staged' -and (Test-Path -LiteralPath $target)) {
        $v = Test-WdbBackup $target ([string] $plan['manifestSha256'])
        if ($v.Ok) { return $v }
        Write-WdaLog "The staged settings backup no longer validates ($($v.Problems -join ' ')); looking for it again." 'WARN'
    }
    $rejected = @()
    foreach ($c in @(Get-WdaBackupCandidates $Config ([string] $plan['folderName']))) {
        if (-not (Test-Path -LiteralPath (Join-Path $c 'backup-manifest.json'))) { continue }
        $v = Test-WdbBackup $c ([string] $plan['manifestSha256'])
        if (-not $v.Ok) { $rejected += $c; Write-WdaLog "Settings backup at $c rejected: $(@($v.Problems)[0])" 'WARN'; continue }
        try {
            $staged = Copy-WdbBackup $v $target
            Protect-WdaBackupFolder $target
        } catch { $rejected += $c; Write-WdaLog "Settings backup at $c could not be staged: $($_.Exception.Message)" 'WARN'; continue }
        $State.backup = @{ status = 'Staged'; source = $c; atUtc = (Get-WdaNow).ToString('o'); message = "Staged from $c and verified (manifest SHA-256 $($plan['manifestSha256']))." }
        Write-WdaLog "Settings backup $($plan['backupId']) staged from $c and verified."
        return $staged
    }
    $searches = $(if ($State.backup -and $State.backup.ContainsKey('searches')) { [int] $State.backup['searches'] + 1 } else { 1 })
    $State.backup = @{ status = $(if ($rejected.Count) { 'Invalid' } else { 'NotFound' }); atUtc = (Get-WdaNow).ToString('o'); searches = $searches
                       message = $(if ($rejected.Count) { "A backup named $($plan['folderName']) was found but did not validate (modified, incomplete or a different backup)." } else { "The settings backup $($plan['folderName']) was not found on any drive." }) }
    return $null
}

# Outcome of WdbMigration's Invoke-WdbAdapterRestore -> engine status, restoration outcome.
$script:SettingsOutcomes = @{
    Restored = @('Succeeded', 'ConfigurationRestored'); AlreadyRestored = @('Succeeded', 'ConfigurationRestored'); PartiallyRestored = @('Succeeded', 'ConfigurationPartiallyRestored')
    KeptExisting = @('AlreadyInstalled', 'KeptExisting'); SkippedByUser = @('SkippedByUser', 'SkippedByUser'); WaitingForUser = @('RequiresInteraction', 'WaitingForUser')
    ManualActionRequired = @('RequiresInteraction', 'ManualActionRequired'); Unsupported = @('Unavailable', 'Unsupported'); Failed = @('Failed', 'Failed')
}

<#
    Restores the settings of the plan, adapter by adapter, once their applications are installed:
      - an application that failed, was skipped or needs a person blocks its settings (retryable);
      - a missing or invalid backup is a manual action with instructions (recovery tool), never a guess;
      - "close the application" / "not registered yet" is retried a few times with backoff within the
        run, then becomes WaitingForUser (never retried indefinitely);
      - a restored operation is never repeated; an interrupted one only re-verifies what it wrote.
#>
function Invoke-WdaSettings {
    param([hashtable] $Config, [hashtable] $Paths, [hashtable] $State)
    $plan = @(Get-WdaSettingsPlan $Config)
    if (-not $plan.Count -or -not @($plan | Where-Object { $State.settings[$_.id].status -eq 'Pending' }).Count) { return $null }
    $policy = Get-WdaRetryPolicy $Config
    Set-WdaStatus 'RestoringSettings' '' $State
    $backup = Invoke-WdaBackupStaging $Config $Paths $State
    Save-WdaState $State $Paths
    $cfg = $Config['settingsRestore']
    $where = "the USB drive as WindowsDeployment\backups\$($cfg['folderName']) or to $(Join-Path $Paths.Backup 'incoming')"
    foreach ($a in $plan) {
        $e = $State.settings[$a.id]
        if ($e.status -ne 'Pending') { continue }
        $blocked = $null; $restart = $null
        foreach ($k in @($a.after)) {
            $d = $State.packages[$k]
            if (-not $d) { continue }
            if ($d.status -eq 'RequiresRestart') { $restart = $d.name }
            elseif ($d.status -notin 'Succeeded', 'AlreadyInstalled') { $blocked = $d.name }
        }
        if ($blocked -or $restart) {
            $e.failureClass = 'Dependency'; $e.retryable = $true; $e.restoreOutcome = 'BlockedByDependency'
            Set-WdaPackage $e 'Skipped' $(if ($blocked) { "Not restored: $blocked was not installed." } else { "Not restored yet: $restart needs a restart to finish." })
            continue
        }
        if (-not $backup) {
            $e.failureClass = 'User'; $e.retryable = $true; $e.restoreOutcome = $(if ($State.backup -and $State.backup['status'] -eq 'LibraryMissing') { 'Failed' } else { 'WaitingForBackup' })
            Set-WdaPackage $e 'RequiresInteraction' "$($State.backup['message']) Copy it to $where, then run Deployment recovery and choose Restore application settings (-Action RestoreSettings)."
            continue
        }
        for ($try = 1; ; $try++) {
            $e.attempts = [int] $e.attempts + 1
            $e.totalAttempts = [int] $e.totalAttempts + 1
            Set-WdaPackage $e 'Installing' "Restoring settings ($($a.conflict))."
            Save-WdaState $State $Paths
            $started = (Get-WdaNow).ToString('o')
            try {
                $r = Invoke-WdbAdapterRestore $backup $a.id $a.conflict -UndoRoot (Join-Path (Join-Path $Paths.Backup ([string] $cfg['backupId'])) 'before-restore') -InstallExtensions:$a.installExtensions
            } catch {
                $r = @{ Outcome = 'Failed'; Class = 'Transient'; Message = "Restore error: $($_.Exception.Message)"; Items = @(); FollowUps = @() }
            }
            $map = $script:SettingsOutcomes[[string] $r.Outcome]
            if (-not $map) { $map = @('Failed', 'Failed') }
            $e.items = @($r.Items); $e.followUps = @($r.FollowUps | Select-Object -First 20)
            $e.failureClass = $(if ($r.Class) { [string] $r.Class } elseif ($map[0] -eq 'RequiresInteraction') { 'Manual' } else { '' })
            $e.restoreOutcome = $map[1]
            $again = ($r.Outcome -eq 'WaitingForUser' -or ($r.Outcome -eq 'Failed' -and $e.failureClass -notin $script:PermanentClasses)) -and $policy.automatic -and $try -lt $policy.maxAttempts
            $e.retryable = ($map[0] -in 'Failed', 'RequiresInteraction') -and $e.restoreOutcome -ne 'ManualActionRequired' -and $e.failureClass -ne 'Integrity'
            Set-WdaPackage $e $(if ($again) { 'Pending' } else { $map[0] }) ([string] $r.Message)
            $wait = $(if ($again) { Get-WdaBackoffSeconds $policy $try } else { 0 })
            Add-WdaAttempt $Paths $e @{ trigger = 'automatic'; attempt = [int] $e.totalAttempts; startUtc = $started; endUtc = (Get-WdaNow).ToString('o'); result = [string] $r.Outcome; class = [string] $e.failureClass
                countsTowardLimit = $true; nextAction = $(if ($again) { "retry in $wait s" } elseif ($e.retryable) { 'recovery tool (RetryFailed)' } else { 'none' }); rebootRequired = $false; message = [string] $r.Message }
            Write-WdaLog "  settings $($a.name): $($r.Outcome). $($r.Message)" $(if ($map[0] -in 'Succeeded', 'AlreadyInstalled', 'SkippedByUser') { 'INFO' } else { 'WARN' })
            Save-WdaState $State $Paths
            if (-not $again) { break }
            Wait-Wda $wait
        }
    }
    return $null
}

<#
    Installs pending packages in queue order. Returns $null when the queue is done for this run, or
    an outcome string (Rebooting, WaitingForLock, WaitingForRestart, WaitingForNetwork, Finished:*)
    to stop.

    Phase 5: a failed attempt is classified (ConvertFrom-WdaExitCode). Retryable classes wait with
    bounded exponential backoff before the next attempt (nextAttemptUtc, kept across restarts); the
    loop waits for the earliest due retry within the run. A network-class failure is checked first
    (Get-WdaNetworkDiagnosis): if connectivity or the package source is really gone, the attempt is
    not held against the package; it is deferred (bounded by maxNetworkDeferrals) and the run stops
    with WaitingForNetwork, or, when only one source is unreachable, packages from other sources
    continue. Every iteration acts on a package or waits for one, and the loop has a hard bound.
#>
<# Engine 1.8.0: the queue with the download pump available to every wait inside it (Invoke-WdaBackgroundWork). #>
function Invoke-WdaQueue {
    param([hashtable] $Config, [hashtable] $Paths, [hashtable] $State, [object[]] $Queue)
    $script:WdaPumpContext = @{ Config = $Config; Paths = $Paths; State = $State; Queue = $Queue }
    try { return Invoke-WdaQueueCore $Config $Paths $State $Queue }
    finally {
        $script:WdaPumpContext = $null
        $script:WdaUseIndex = $false
        Set-WdaRuntimePhase $State 'waiting'
    }
}

function Invoke-WdaQueueCore {
    param([hashtable] $Config, [hashtable] $Paths, [hashtable] $State, [object[]] $Queue)
    $policy = Get-WdaRetryPolicy $Config
    $dlSettings = Get-WdaDownloadSettings $Config
    $blockedSources = @{}
    # Engine 1.6.0: who and where installations are verified for (once per queue run).
    $vctx = New-WdaVerifyContext $State
    $guardMax = 2 * ([int] $policy.maxAttempts + [int] $policy.maxNetworkDeferrals + 2) * [Math]::Max(1, @($Queue).Count) + 10
    for ($guard = 0; $guard -lt $guardMax; $guard++) {
        $pending = @($Queue | Where-Object { $State.packages[$_.key].status -eq 'Pending' })
        if ($pending.Count -eq 0) { return $null }
        # Engine 1.8.0: the limit is a budget of active work (downloading, installing, verifying, retry
        # pauses), not wall-clock time; what it leaves is NotAttempted (retryable), never Failed.
        if (Test-WdaDeadline $Config $State) {
            # A package installed before a restart it needed is only verified now (nothing is installed);
            # its pending verification keeps its outcome instead of being called not attempted.
            foreach ($p in @($pending | Where-Object { [string] $State.packages[$_.key]['restart'] -eq 'verify' })) {
                $e = $State.packages[$p.key]
                $log = Join-Path $Paths.PackageLogs (($p.key -replace '[^A-Za-z0-9._+-]', '_') + '.log')
                $pre = Test-WdaVerification $p $vctx $log
                $e.restart = ''; $e.interrupted = $false; $e.nextAttemptUtc = $null; $e.waitingFor = ''; $e.failureClass = ''; $e.retryable = $false
                if ($pre.Result -eq 'Verified') {
                    Set-WdaPackage $e 'Succeeded' "Installed (confirmed by $(Get-WdaEvidenceText $pre.Evidence) after the restart)."
                    Set-WdaVerification $e 'Verified' $pre.Evidence $pre.Note '' $pre.Version
                    Clear-WdaPackageCache $Paths $e
                } else {
                    Set-WdaPackage $e 'Succeeded' 'The installer reported success and asked for a restart. The runtime limit was reached before installation evidence appeared; it is checked again at the next sign-in.'
                    Set-WdaVerification $e 'Pending' $pre.Evidence $pre.Note 'restart'
                }
            }
            $pending = @($pending | Where-Object { $State.packages[$_.key].status -eq 'Pending' })
            Set-WdaDeadlineReached $Config $State $pending
            $int = @($pending | Where-Object { [string] $State.packages[$_.key]['deadlineState'] -in 'interrupted', 'retry' }).Count
            Write-WdaLog ("Application runtime limit reached ({0} h of active work); {1} package(s) not attempted and {2} interrupted, all retryable with the recovery tool. Nothing was marked failed." -f (Get-WdaRuntimeLimitHours $Config), ($pending.Count - $int), $int) 'WARN'
            Save-WdaState $State $Paths
            return $null
        }
        if ((Update-WdaDownloads $Config $Paths $State $Queue) -gt 0) { Save-WdaState $State $Paths }
        $acted = $false
        $soonest = $null
        foreach ($p in $pending) {
            $e = $State.packages[$p.key]
            if ($e.status -ne 'Pending' -or $State.halted) { continue }
            # Engine 1.8.0: the budget is checked before every package (the next pass classifies what is left).
            if (Test-WdaDeadline $Config $State) { $acted = $true; break }
            # Dependencies first; a dependency that did not install makes this one Skipped.
            $blocked = $null; $waiting = $false
            foreach ($k in @($p.after)) {
                $d = $State.packages[$k]
                if (-not $d) { continue }
                if ($d.status -in 'Failed', 'Unavailable', 'RequiresInteraction', 'Skipped') { $blocked = $d.name }
                elseif ($d.status -notin 'Succeeded', 'AlreadyInstalled') { $waiting = $true }
            }
            if ($blocked) { $e.failureClass = 'Dependency'; $e.retryable = $true; Set-WdaPackage $e 'Skipped' "Not attempted: it needs $blocked, which was not installed."; $acted = $true; continue }
            if ($waiting) { continue }
            if ($p.interaction -eq 'required') {
                $e.failureClass = 'Manual'
                Set-WdaPackage $e 'RequiresInteraction' 'Marked as needing interaction; install it manually (winget install --id ... --interactive).'
                $acted = $true
                continue
            }
            if ($blockedSources.ContainsKey($p.source)) { continue }
            if ($e.nextAttemptUtc) {
                $due = ConvertTo-WdaDate $e.nextAttemptUtc
                if ($due -gt (Get-WdaNow)) { if (-not $soonest -or $due -lt $soonest) { $soonest = $due }; continue }
            }
            if (Test-WdbRestartPending $Config.dataRoot) {
                Save-WdaState $State $Paths
                Write-WdaLog 'A restart has been scheduled by another engine; stopping until after it.' 'WARN'
                return 'WaitingForRestart'
            }
            # Engine 1.8.0: the runtime clock starts with the first package actually processed; waiting for the lock does not count.
            Start-WdaRuntime $Config $State 'waiting'
            Set-WdaCurrentPackage $p 'waitingForLock'
            $lockFrom = Get-WdaNow
            # Engine 1.11.0: another engine waiting for the lock goes first (bounded), then the lock is taken.
            $lock = Enter-WdaInstallLockFair $Config
            $lockWait = ((Get-WdaNow) - $lockFrom).TotalSeconds
            Add-WdaTime $e 'lockWaitSeconds' $lockWait
            if ($lockWait -ge 5) { Add-WdaEvent $e ("Waited {0:N0} s for the installation lock (another installation was running)" -f $lockWait) }
            if (-not $lock) {
                Save-WdaState $State $Paths
                Write-WdaLog 'Another installation holds the install lock; trying again later.' 'WARN'
                Set-WdaStatus 'WaitingForLock' '' $State
                return 'WaitingForLock'
            }
            $restartNow = $null
            $offline = $null
            $acted = $true
            try {
                $log = Join-Path $Paths.PackageLogs (($p.key -replace '[^A-Za-z0-9._+-]', '_') + '.log')
                # Idempotency: an application that is already there is never installed again. Engine
                # 1.6.0: "there" means installation evidence (Test-WdaVerification), never a guess.
                # Engine 1.8.0: a package never attempted is looked up in the run's WinGet export
                # instead of its own "winget list" (the other evidence probes still run).
                Set-WdaRuntimePhase $State 'verifying'
                Set-WdaCurrentPackage $p 'check'
                $script:WdaUseIndex = -not ($e.interrupted -or [int] $e.attempts -gt 0)
                $r0 = Get-WdaNow
                try { $pre = Test-WdaVerification $p $vctx $log } finally { $script:WdaUseIndex = $false; Add-WdaTime $e 'resolutionSeconds' ((Get-WdaNow) - $r0).TotalSeconds }
                if ($pre.Result -eq 'Verified') {
                    Clear-WdaPackageCache $Paths $e 'Already installed; the download is not needed.'
                    $how = Get-WdaEvidenceText $pre.Evidence
                    if ($e.interrupted -or $e.attempts -gt 0) { Set-WdaPackage $e 'Succeeded' $(if ($how -eq 'winget list') { 'Installed (confirmed by winget list).' } else { "Installed (confirmed by $how)." }) }
                    else { Set-WdaPackage $e 'AlreadyInstalled' $(if ($how -eq 'winget list') { 'Already installed before this run; left unchanged.' } else { "Already installed before this run ($how); left unchanged." }) }
                    Set-WdaVerification $e 'Verified' $pre.Evidence $pre.Note '' $pre.Version
                    $e.waitingFor = ''; $e.nextAttemptUtc = $null; $e.failureClass = ''; $e.retryable = $false; $e.verifyAfterRestart = $false
                    Complete-WdaPortable $p $e
                    Write-WdaLog "  $($e.status.ToLowerInvariant()) $($p.name) (evidence: $how)"
                    Save-WdaState $State $Paths
                    continue
                }
                if ($e.ContainsKey('verifyAfterRestart') -and $e.verifyAfterRestart -and $e.interrupted) {
                    # Installed before the restart its evidence needed; still no evidence: not installed again.
                    $e.verifyAfterRestart = $false; $e.interrupted = $false; $e.failureClass = 'Verification'; $e.retryable = $false
                    Set-WdaPackage $e 'Succeeded' 'The installer reported success, but no installation evidence was found, also after the restart; verify it manually.'
                    Set-WdaVerification $e 'Failed' $pre.Evidence $pre.Note
                    Write-WdaLog "  $($p.name): no installation evidence after the restart. $($pre.Note)" 'WARN'
                    Save-WdaState $State $Paths
                    continue
                }
                Set-WdaVerification $e 'NotApplicable' @() ''
                if ([int] $e.attempts -ge [int] $policy.maxAttempts) {
                    $e.retryable = ([string] $e.failureClass) -notin $script:PermanentClasses
                    Set-WdaPackage $e 'Failed' "Gave up after $($e.attempts) attempt(s). Last: $($e.message)"
                    Save-WdaState $State $Paths
                    continue
                }
                # Engine 1.8.0: its download starts now if it has not yet (room in the cache may only just
                # have been freed); the pump only starts downloads of Pending packages.
                [void] (Update-WdaDownloads $Config $Paths $State $Queue)
                # Count the attempt before acting, so a crash or hang mid-install still counts.
                $e.attempts = [int] $e.attempts + 1
                $e.totalAttempts = [int] $e.totalAttempts + 1
                $e.interrupted = $false; $e.waitingFor = ''; $e.nextAttemptUtc = $null
                Set-WdaPackage $e 'Installing' "Attempt $($e.attempts)."
                Save-WdaState $State $Paths
                $script:WdaCurrent = @{ name = [string] $p.name; startedUtc = (Get-WdaNow).ToString('o'); timeoutUtc = (Get-WdaNow).AddMinutes([int] $Config.packageTimeoutMinutes).ToString('o') }
                Set-WdaStatus 'Installing' $p.name $State
                $started = Get-WdaNow
                # Engine 1.5.0: the retry after a hash mismatch starts from a freshly updated source.
                # Engine 1.6.0: and without that package's stale download (nothing else is removed).
                if ($e.ContainsKey('refreshSource') -and $e.refreshSource) {
                    $e.refreshSource = $false
                    Update-WdaSource $p.source $log
                    $hm = $(if ($e['hashMismatch'] -is [System.Collections.IDictionary]) { $e.hashMismatch } else { @{} })
                    $hm.sourceUpdated = $true
                    $ver = $(if ($hm['version']) { [string] $hm['version'] } else { [string] $p.version })
                    $hm.staleDownloadsRemoved = @(@(@($hm['staleDownloadsRemoved']) + @(Remove-WdaStaleDownload $p.packageIdentifier $ver)) | Where-Object { $_ } | Select-Object -First 4)
                    $hm.retried = $true
                    $e.hashMismatch = $hm
                    Write-WdaLog "  $($p.name): WinGet source $($p.source) refreshed$(if (@($hm.staleDownloadsRemoved).Count) { "; removed $(@($hm.staleDownloadsRemoved) -join ', ')" }); trying once more (the hash is still checked)."
                }
                # Engine 1.8.0: a download still running for this package is waited for (bounded); then
                # the verified cached installer runs with WinGet's own silent switches, or WinGet installs online.
                $dl = Get-WdaDownload $e
                if ($dl.status -eq 'Downloading') {
                    Set-WdaRuntimePhase $State 'downloading'
                    Set-WdaCurrentPackage $p 'download'
                    Set-WdaStatus 'Installing' "Downloading $($p.name)" $State
                    $w0 = Get-WdaNow
                    Wait-WdaDownload $Config $Paths $State $Queue $p.key
                    Add-WdaTime $e 'downloadWaitSeconds' ((Get-WdaNow) - $w0).TotalSeconds
                    Save-WdaState $State $Paths
                    Set-WdaStatus 'Installing' $p.name $State
                }
                Set-WdaRuntimePhase $State 'installing'
                $method = 'online'
                $staged = ''
                $e.cacheFallback = $null
                $s0 = Get-WdaNow
                if ($dl.status -eq 'Verified' -and $dl.plan -eq 'cache' -and $dlSettings.installFromCache -and -not $e['forceOnline']) {
                    $fallback = ''
                    if (-not (Test-WdaCachedInstaller $dl)) {
                        $fallback = 'The cached installer no longer matches the SHA-256 verified at download; it was deleted and never used. winget install downloads it again (and checks the hash itself).'
                        Clear-WdaPackageCache $Paths $e $fallback
                        $dl.status = 'Failed'; $dl.plan = 'online'; $dl.planReason = 'the cached installer failed its re-check'
                        $e.cacheMissReason = 'cacheRecheckFailed'
                    } else {
                        $st = Copy-WdaToWinGetStage $dl
                        if ($st.Ok) { $staged = $st.Path; $method = 'cache' } else { $fallback = "The verified download was not used ($($st.Reason)); winget install downloads it."; $e.cacheMissReason = 'stagingFailed' }
                    }
                    if ($fallback) {
                        $e.cacheFallback = @{ atUtc = (Get-WdaNow).ToString('o'); message = $fallback }
                        Write-WdaLog "  $($p.name): $fallback" 'WARN'
                    }
                } else { $e.cacheMissReason = Get-WdaCacheMissReason $dl $dlSettings $e }
                # Engine 1.11.0 (timing): re-hash of the cached installer and hand-over to WinGet's folder.
                Add-WdaTime $e 'stagingSeconds' ((Get-WdaNow) - $s0).TotalSeconds
                # Engine 1.11.0: installed with its verified download, the package is pinned to the downloaded
                # version, so a newer manifest published meanwhile cannot make WinGet download another installer.
                $ip = $p
                if ($staged -and -not $p.version -and [string] $dl['version'] -cmatch $script:VersionPattern) { $ip = $p.Clone(); $ip.version = [string] $dl['version'] }
                Write-WdaLog ("  installing {0} ({1}:{2}) attempt {3}/{4}{5}" -f $p.name, $p.source, $p.packageIdentifier, $e.attempts, $policy.maxAttempts, $(if ($staged) { " with its verified download (winget install, version $($ip.version))" } else { '' }))
                $instStart = Get-WdaNow
                if ($script:WdaLastInstallEndUtc) { Add-WdaTime $e 'gapBeforeSeconds' ($instStart - $script:WdaLastInstallEndUtc).TotalSeconds }
                Set-WdaCurrentPackage $p 'install'
                Set-WdaStatus 'Installing' $p.name $State
                Add-WdaEvent $e "WinGet installation started$(if ($staged) { ' with the verified download' } else { ' (WinGet downloads the installer itself and checks its hash)' })"
                $r = Install-WdaPackage $ip ([int] $Config.packageTimeoutMinutes) $log
                if ($staged -and -not $r.TimedOut -and $null -ne $r.ExitCode -and (Format-WdaHResult $r.ExitCode) -eq '0x8A150014' -and $ip.version -ne $p.version) {
                    # The downloaded version has left the source meanwhile: installed online (latest version) instead.
                    try { if (Test-Path -LiteralPath $staged) { Remove-Item -LiteralPath $staged -Force } } catch { }
                    $e.cacheMissReason = 'versionLeftSource'
                    $method = 'online'
                    Add-WdaEvent $e "Version $($ip.version) of the verified download is no longer in the source; installing the current version online"
                    $r = Install-WdaPackage $p ([int] $Config.packageTimeoutMinutes) $log
                }
                $script:WdaLastInstallEndUtc = Get-WdaNow
                Add-WdaEvent $e ("WinGet installation ended: {0} after {1:N0} s" -f $(if ($r.TimedOut) { 'time limit reached' } elseif ($null -ne $r.ExitCode) { "exit code $($r.ExitCode)" } else { 'no exit code' }), [Math]::Max(0.0, ((Get-WdaNow) - $instStart).TotalSeconds))
                # Engine 1.8.0 (timing): seconds spent in winget install, over all attempts.
                $e.installSeconds = [Math]::Round([double] $e['installSeconds'] + [Math]::Max(0.0, ((Get-WdaNow) - $instStart).TotalSeconds), 1)
                Add-WdaTime $e 'installSeconds' ((Get-WdaNow) - $instStart).TotalSeconds
                if (-not $e['installStartedUtc']) { $e.installStartedUtc = $instStart.ToString('o') }
                $e.installEndedUtc = (Get-WdaNow).ToString('o')
                if ($staged) {
                    # WinGet takes the file (renames it, and removes it after a successful installation).
                    # Still there: WinGet resolved another version or installer and downloaded it itself.
                    if (Test-Path -LiteralPath $staged) {
                        $method = 'online'
                        if (-not $e['cacheMissReason']) { $e.cacheMissReason = 'notUsedByWinGet' }
                        $e.cacheFallback = @{ atUtc = (Get-WdaNow).ToString('o'); message = 'WinGet did not use the verified download (it resolved another version or installer, or stopped before its download step).' }
                        try { Remove-Item -LiteralPath $staged -Force } catch { }
                    } elseif ($e['cacheMissReason'] -ne 'versionLeftSource') { $e.cacheMissReason = '' }
                    $dl.stagedDir = Split-Path -Parent $staged
                }
                $e.installMethod = $method
                $script:WdaLastStatus = $null
                if ($r.TimedOut -and $p.interaction -eq 'mayPrompt') {
                    # An installer known to prompt that is still running after the timeout is most
                    # likely waiting for a person: another full timeout would not help.
                    $m = @{ Status = 'RequiresInteraction'; Retry = $false; Restart = 'none'; Message = "Did not finish within $($Config.packageTimeoutMinutes) min; this installer may wait for a person. Install it manually."; Code = 'timeout'; Class = 'User' }
                } elseif ($r.TimedOut) {
                    $m = @{ Status = 'Failed'; Retry = $true; Restart = 'none'; Message = "Timed out after $($Config.packageTimeoutMinutes) min."; Code = 'timeout'; Class = 'Timeout' }
                } else { $m = ConvertFrom-WdaExitCode $r.ExitCode }
                # Engine 1.5.0: an installer that refuses elevation runs once as the signed-in user without it.
                if ($m.Class -eq 'Elevation' -and $Config.userContextFallback -and -not ($e.ContainsKey('userContextTried') -and $e.userContextTried)) {
                    $e.userContextTried = $true
                    Write-WdaLog "  $($p.name): the installer refuses administrator rights; running it once as $((Get-WdaContext).User) without elevation."
                    $script:WdaCurrent = @{ name = "$($p.name) (without administrator rights)"; startedUtc = (Get-WdaNow).ToString('o'); timeoutUtc = (Get-WdaNow).AddMinutes([int] $Config.packageTimeoutMinutes).ToString('o') }
                    Set-WdaStatus 'Installing' "$($p.name) (without administrator rights)" $State
                    $r2 = Install-WdaPackageAsUser $p ([int] $Config.packageTimeoutMinutes) $log
                    $script:WdaLastStatus = $null
                    $e.installContext = 'user (not elevated)'
                    if ($r2.Error) {
                        $m = @{ Status = 'RequiresInteraction'; Retry = $false; Restart = 'none'; Message = "The installer refuses administrator rights, and running it without them failed ($($r2.Error)). Install it from a normal (non-administrator) session: winget install --id $($p.packageIdentifier) --exact."; Code = $m.Code; Class = 'Elevation' }
                    } elseif ($r2.TimedOut) {
                        $m = @{ Status = 'RequiresInteraction'; Retry = $false; Restart = 'none'; Message = "Run without administrator rights, it did not finish within $($Config.packageTimeoutMinutes) min; it may wait for a person. Install it from a normal session."; Code = 'timeout'; Class = 'User' }
                    } else {
                        $r = $r2
                        $m = ConvertFrom-WdaExitCode $r2.ExitCode
                        $m.Message = "$($m.Message) (run without administrator rights, as the installer requires)"
                        if ($m.Class -eq 'Elevation') { $m.Status = 'RequiresInteraction'; $m.Message = "$($m.Message). Install it from a normal (non-administrator) session." }
                    }
                }
                $installerCode = $(if ($r.ContainsKey('Output')) { Get-WdaInstallerExitCode ([string] $r.Output) } else { '' })
                if ($installerCode) { $e.installerExitCode = $installerCode; $m.Message = "$($m.Message) Installer exit code: $installerCode." }
                $status = $m.Status
                $counts = $true
                $next = ''
                if ($status -eq 'Failed' -and $m.Class -in 'Network', 'Download', 'Source') {
                    $diag = Get-WdaNetworkDiagnosis $p.source
                    if ($diag.Level -ne 'Online') {
                        $e.networkDeferrals = [int] $e.networkDeferrals + 1
                        if ([int] $e.networkDeferrals -le [int] $policy.maxNetworkDeferrals) {
                            # Not the package's fault: the attempt is not held against it.
                            $e.attempts = [int] $e.attempts - 1
                            $counts = $false
                            $status = 'Pending'
                            $e.waitingFor = $(if ($diag.Level -eq 'SourceUnavailable') { "source:$($p.source)" } else { 'network' })
                            $m.Message = "$($m.Message) Network check: $($diag.Level) ($($diag.Detail)); deferred until it is reachable ($($e.networkDeferrals)/$($policy.maxNetworkDeferrals))."
                            if ($diag.Level -eq 'SourceUnavailable') { $blockedSources[$p.source] = $diag; $next = "wait for source $($p.source)" } else { $offline = $diag; $next = 'wait for network' }
                        } else {
                            $m.Message = "$($m.Message) Network check: $($diag.Level); already deferred $($policy.maxNetworkDeferrals) time(s)."
                        }
                    }
                }
                if ($status -eq 'Failed' -and $m.Retry -and [int] $e.attempts -lt [int] $policy.maxAttempts) {
                    $delay = Get-WdaBackoffSeconds $policy ([int] $e.attempts)
                    $e.nextAttemptUtc = (Get-WdaNow).AddSeconds($delay).ToString('o')
                    Add-WdaTime $e 'retryDelaySeconds' $delay
                    $status = 'Pending'
                    $next = "retry after $delay s"
                }
                # Engine 1.5.0: an installer hash mismatch usually means the publisher replaced the installer
                # before the WinGet manifest was updated. One retry later, from a refreshed source; the hash
                # is still verified (WinGet's option to skip the hash check is never used). A second mismatch is final.
                if ($m.Code -eq '0x8A150011') {
                    # Engine 1.6.0: the evidence of a hash mismatch: package, source, version and WinGet's exact words.
                    $hm = $(if ($e['hashMismatch'] -is [System.Collections.IDictionary]) { $e.hashMismatch } else { @{ occurrences = 0; sourceUpdated = $false; staleDownloadsRemoved = @(); retried = $false } })
                    $out = $(if ($r.ContainsKey('Output')) { [string] $r.Output } else { '' })
                    $hm.packageIdentifier = $p.packageIdentifier; $hm.source = $p.source
                    $v = Get-WdaOutputVersion $out $p.packageIdentifier
                    $hm.version = $(if ($v) { $v } elseif ($p.version) { [string] $p.version } else { [string] $hm['version'] })
                    $said = Get-WdaHashMessage $out
                    if ($said) { $hm.message = $said } elseif (-not $hm['message']) { $hm.message = '' }
                    $hm.occurrences = [int] $hm['occurrences'] + 1
                    $hm.atUtc = (Get-WdaNow).ToString('o')
                    $e.hashMismatch = $hm
                    if ($said) { $m.Message = "$($m.Message) WinGet: $said" }
                    if ($hm.version) { $m.Message = "$($m.Message) (package $($p.packageIdentifier) $($hm.version) from $($p.source))" }
                }
                if ($status -eq 'Failed' -and $m.Code -eq '0x8A150011' -and [int] $Config.integrityRetryMinutes -gt 0 -and -not ($e.ContainsKey('integrityRetried') -and $e.integrityRetried) -and [int] $e.attempts -lt [int] $policy.maxAttempts) {
                    $e.integrityRetried = $true; $e.refreshSource = $true
                    $e.nextAttemptUtc = (Get-WdaNow).AddMinutes([int] $Config.integrityRetryMinutes).ToString('o')
                    Add-WdaTime $e 'retryDelaySeconds' ([int] $Config.integrityRetryMinutes * 60)
                    $status = 'Pending'
                    $next = "retry in $($Config.integrityRetryMinutes) min after refreshing the WinGet source"
                    $m.Message = "$($m.Message) The published hash often lags behind a new installer release: the source is refreshed and it is tried once more in $($Config.integrityRetryMinutes) min. The hash check still applies."
                }
                if ($status -in 'Succeeded', 'AlreadyInstalled') {
                    # Do not rely on the exit code alone (engine 1.6.0: package-aware evidence).
                    Set-WdaRuntimePhase $State 'verifying'
                    Set-WdaCurrentPackage $p 'verify'
                    $v0 = Get-WdaNow
                    $vr = Complete-WdaVerification $p $e $vctx $log $status
                    Add-WdaTime $e 'verificationSeconds' ((Get-WdaNow) - $v0).TotalSeconds
                    $status = $vr.Status
                    if ($vr.Message) { $m.Message = $vr.Message }
                }
                if ($status -eq 'RequiresRestart' -and $m.Status -eq 'RequiresRestart') {
                    $e.restart = $(if ($m.Restart -eq 'later') { 'verify' } else { 'retry' })
                    $e.installBoot = Get-WdbBootTime
                    if ($m.Restart -eq 'later') { Set-WdaVerification $e 'Pending' @() 'The installer needs a restart to finish; it is verified after the restart.' 'restart' }
                    else { Set-WdaVerification $e 'NotApplicable' @() '' }
                    $e.detection = $(if ($m.Restart -eq 'later') { 'InstalledRequiresRestart' } else { 'NotInstalled' })
                    if ($m.Restart -in 'now', 'initiated') { $restartNow = $m.Restart }
                }
                $e.failureClass = $(if ($status -in 'Succeeded', 'AlreadyInstalled') { $(if ($e.verification -eq 'Failed') { 'Verification' } else { '' }) } elseif ($status -eq 'RequiresRestart') { 'RebootRequired' } else { [string] $m.Class })
                $e.retryable = ($status -in 'Failed', 'Pending') -and ([string] $m.Class) -notin $script:PermanentClasses
                Set-WdaPackage $e $status $m.Message $m.Code
                if ($status -in 'Succeeded', 'AlreadyInstalled') { Complete-WdaPortable $p $e }
                # Engine 1.8.0: a finished package leaves the cache (so the cache works in batches); one still to retry keeps it.
                if ($status -in 'Succeeded', 'AlreadyInstalled', 'Unavailable', 'Failed', 'RequiresInteraction') { Clear-WdaPackageCache $Paths $e 'Removed after the installation finished.' }
                if (-not $next) {
                    $next = switch ($status) {
                        'Succeeded' { 'none' } 'AlreadyInstalled' { 'none' } 'RequiresRestart' { 'restart' }
                        'RequiresInteraction' { 'manual action' }
                        default { $(if ($e.retryable) { 'manual retry (recovery tool)' } else { 'none (permanent)' }) }
                    }
                }
                if ($status -in 'Failed', 'Unavailable', 'RequiresInteraction') {
                    # What the progress window and the LAN monitor show; the queue carries on.
                    $State.lastFailure = [ordered]@{ name = $p.name; status = $status; code = [string] $m.Code; installerExitCode = $installerCode; atUtc = (Get-WdaNow).ToString('o')
                        message = $(if ($status -eq 'RequiresInteraction') { "$($p.name) needs a person to install it. Recorded; deployment is continuing with the remaining applications." } else { "$($p.name) could not be installed ($($m.Message.TrimEnd('.'))). The failure was recorded; deployment is continuing with the remaining applications." }) }
                } elseif ($status -eq 'Pending' -and $e.nextAttemptUtc) {
                    $State.lastFailure = [ordered]@{ name = $p.name; status = 'Retrying'; code = [string] $m.Code; installerExitCode = $installerCode; atUtc = (Get-WdaNow).ToString('o')
                        message = "$($p.name): attempt $($e.attempts) of $($policy.maxAttempts) failed ($($m.Message.TrimEnd('.'))); $next. The other applications continue." }
                }
                if ($status -in 'Failed', 'Unavailable', 'RequiresInteraction' -or ($status -eq 'Pending' -and $e.nextAttemptUtc)) {
                    Add-WdbActivity $Config.dataRoot 'applications' ([string] $State.lastFailure['message']) $(if ($State.lastFailure['status'] -eq 'Retrying') { 'info' } else { 'warning' })
                }
                Add-WdaAttempt $Paths $e @{ trigger = 'automatic'; attempt = [int] $e.totalAttempts; startUtc = $started.ToString('o'); endUtc = (Get-WdaNow).ToString('o')
                    result = [string] $m.Status; exitCode = [string] $m.Code; installerExitCode = $installerCode; class = [string] $m.Class; countsTowardLimit = $counts; nextAction = $next
                    nextAttemptUtc = $e.nextAttemptUtc; rebootRequired = [bool] ($status -eq 'RequiresRestart'); message = $m.Message; packageIdentifier = $p.packageIdentifier; source = $p.source }
                $lvl = $(if ($status -in 'Succeeded', 'AlreadyInstalled') { 'INFO' } else { 'WARN' })
                Write-WdaLog ("  -> {0} {1} [{2}] {3} (class {4}; attempt {5}/{6}; next: {7})" -f $status, $p.name, $m.Code, $m.Message, $m.Class, $e.attempts, $policy.maxAttempts, $next) $lvl
                Save-WdaState $State $Paths
            } finally {
                Exit-WdbInstallLock $lock
                Set-WdaRuntimePhase $State 'waiting'
                Set-WdaCurrentPackage $null
            }
            if ($offline) {
                Write-WdaLog "Connectivity lost ($($offline.Level): $($offline.Detail)); progress is kept and the run continues when the network is back." 'WARN'
                Set-WdaStatus 'WaitingForNetwork' "Connectivity lost: $($offline.Level)" $State
                return 'WaitingForNetwork'
            }
            if ($e.status -eq 'Failed' -and -not $policy.continueAfterFailure) {
                $State.halted = $p.name
                Write-WdaLog "Stopping the queue after $($p.name) failed ('continue after a failure' is off)." 'WARN'
                Save-WdaState $State $Paths
            }
            if ($restartNow -eq 'initiated') {
                $State.reboots = [int] $State.reboots + 1
                $e.restartBoot = Get-WdbBootTime
                Set-WdaRuntimeRestart $State
                Save-WdaState $State $Paths
                Write-WdaLog "$($p.name) started a restart itself; resuming after sign-in." 'WARN'
                return 'Rebooting'
            }
            if ($restartNow -eq 'now') {
                if (Test-WdaCanRestart $Config $State) { return Request-WdaReboot $Config $Paths $State "$($p.name) needs a restart before it can install" }
                Set-WdaPackage $e 'RequiresRestart' "$($e.message) Not installed: restarts are not allowed (policy or limit)."
                $e.restart = ''
            }
        }
        if ($acted) { continue }
        if ($soonest) {
            $wait = [int] [Math]::Min([double] $policy.maxDelaySeconds, [Math]::Max(1, [Math]::Ceiling(($soonest - (Get-WdaNow)).TotalSeconds)))
            Write-WdaLog "Next retry in $wait s."
            Set-WdaStatus 'WaitingForRetry' "Next retry at $($soonest.ToString('o'))" $State
            # Engine 1.8.0: a retry pause counts as active work; downloads continue meanwhile.
            Set-WdaRuntimePhase $State 'retryWait'
            Wait-WdaPumping $wait
            Set-WdaRuntimePhase $State 'waiting'
            continue
        }
        break
    }
    $left = @($Queue | Where-Object { $State.packages[$_.key].status -eq 'Pending' })
    if ($left.Count -and ($blockedSources.Count -or @($left | Where-Object { $State.packages[$_.key].waitingFor }).Count)) {
        $names = ($blockedSources.Keys | Sort-Object) -join ', '
        Write-WdaLog "Package source(s) unreachable ($names); $($left.Count) package(s) wait for the next run." 'WARN'
        Set-WdaStatus 'WaitingForNetwork' "Package source unreachable: $names" $State
        Save-WdaState $State $Paths
        return 'WaitingForNetwork'
    }
    foreach ($p in $left) {
        $e = $State.packages[$p.key]
        if ($State.halted) { Set-WdaPackage $e 'Pending' "Not attempted: application setup stopped after $($State.halted) failed ('continue after a failure' is off). Retry it with the recovery tool." }
        else { $e.retryable = $true; Set-WdaPackage $e 'Failed' "Gave up after $($e.attempts) attempt(s). Last: $($e.message)" }
    }
    return $null
}

# ------------------------------------------------------------------------------------------------
# Technician recovery (Retry mode)
# ------------------------------------------------------------------------------------------------

<#
    Reopens operations for another run, under the engine's own mutex so it never races a running
    engine. Only operations of this deployment's configuration are eligible (the permitted set):
    queued WinGet/Store/portable packages and reviewed Additional Software. Never eligible:
    deselected apps, manual catalog entries, unresolved or invalid identifiers, anything already
    installed. Permanent failures (integrity, policy, cancelled, not found ...) need
    -IncludePermanent, i.e. a technician who has corrected the cause; their checks still apply on the
    next attempt because the engine installs exactly as before. Dependencies that did not install are
    reopened together with what needs them. Each reopened operation gets a fresh attempt budget; its
    history, total attempts and the previous result are kept.
#>
function Invoke-WdaRetry {
    param([hashtable] $Config, [string[]] $Operations = @(), [switch] $AllFailed, [switch] $PendingOnly, [switch] $IncludePermanent, [string] $RequestedBy = '')
    $paths = Get-WdaPaths $Config
    foreach ($d in $paths.Root, $paths.Logs, $paths.PackageLogs) { if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null } }
    $script:LogFile = $paths.Log
    $script:StatusFile = $paths.Status
    $mutex = Enter-WdaMutex $Config.mutexName
    if (-not $mutex) { return @{ Outcome = 'Busy'; Accepted = @(); Refused = @(); Message = 'The application engine is running; try again when it has stopped.' } }
    try {
        if (-not (Test-Path -LiteralPath $paths.State) -and -not (Test-Path -LiteralPath "$($paths.State).bak")) {
            return @{ Outcome = 'NoState'; Accepted = @(); Refused = @(); Message = 'The application stage has not run on this computer yet.' }
        }
        $State = Read-WdaState $paths
        $queue = Get-WdaQueue $Config
        Initialize-WdaEntries $Config $State $queue
        $byKey = @{}
        foreach ($p in $queue) { $byKey[$p.key] = $p }
        $automatic = @{}
        foreach ($a in @($Config.additionalSoftware)) { if ($a.execution -eq 'automatic') { $automatic[[string] $a.id] = $true } }

        # Eligibility of one operation id: $null (eligible) or a refusal reason.
        $why = {
            param([string] $Id)
            if ($Id -cmatch '^app:(winget|msstore):[a-z0-9][a-z0-9._+-]{0,127}$') {
                $k = $Id.Substring(4)
                $e = $State.packages[$k]
                if (-not $e) { return 'not part of this deployment' }
                if (-not $byKey.ContainsKey($k)) {
                    if ($e.status -eq 'SkippedByUser') { return 'explicitly deselected for this deployment' }
                    return "not installable by the engine ($($e.status): $($e.message))"
                }
                $bad = Test-WdaPackageSpec $byKey[$k]
                if ($bad) { return "invalid package definition: $bad" }
                if ($byKey[$k].interaction -eq 'required') { return 'needs interaction; install it manually' }
                $life = Get-WdaLifecycle $e
                if ($life -in 'Succeeded', 'AlreadySatisfied') { return 'already installed' }
                if ($life -eq 'Running') { return 'an installation is in progress' }
                if ($life -eq 'WaitingForReboot') { return 'waiting for a restart; restart the computer first' }
                if ($life -eq 'FailedPermanent' -and -not $IncludePermanent) { return "permanent failure ($($e.failureClass)): correct the cause, then retry with -IncludePermanent" }
                return $null
            }
            if ($Id -cmatch '^settings:[a-z0-9][a-z0-9-]{0,31}$') {
                $e = $State.settings[$Id.Substring(9)]
                if (-not $e) { return 'not part of this deployment' }
                if ($e.status -in 'Succeeded', 'AlreadyInstalled') { return 'already restored (or the existing settings were kept by the conflict policy)' }
                if ($e.status -eq 'SkippedByUser') { return 'skipped by the conflict policy' }
                if ($e.status -eq 'Unavailable') { return 'the backup has no settings for it' }
                if ($e.status -eq 'Installing') { return 'a restore is in progress' }
                if ($e['restoreOutcome'] -eq 'ManualActionRequired') { return 'needs manual action: review the restored files' }
                if ($e.failureClass -eq 'Integrity' -and -not $IncludePermanent) { return 'the backup failed verification: supply the correct backup, then retry with -IncludePermanent' }
                return $null
            }
            if ($Id -cmatch '^additional:[A-Za-z0-9][A-Za-z0-9._-]{0,63}$') {
                $k = $Id.Substring(11)
                $e = $State.additional[$k]
                if (-not $e) { return 'not part of this deployment' }
                if (-not $automatic.ContainsKey($k)) { return 'manual follow-up; install it by hand' }
                if ($e.status -eq 'Succeeded') { return 'already installed' }
                if ($e.status -eq 'Failed' -and ([string] $e.failureClass) -in $script:PermanentClasses -and -not $IncludePermanent) { return 'permanent failure (hash or signature): supply the correct installer, then retry with -IncludePermanent' }
                return $null
            }
            return 'not a valid operation id'
        }

        $targets = New-Object System.Collections.Generic.List[string]
        if ($AllFailed -or $PendingOnly) {
            foreach ($e in @($State.packages.Values)) {
                $life = Get-WdaLifecycle $e
                $want = $(if ($PendingOnly) { $e.status -in 'Pending', 'NotAttempted' } else { ($life -in @('FailedRetryable', 'BlockedByDependency', 'WaitingForNetwork', 'Pending', 'NotAttempted')) -or ($IncludePermanent -and $life -eq 'FailedPermanent') })
                if ($want -and $byKey.ContainsKey($e.key)) { $targets.Add($e.operationId) }
            }
            if (-not $PendingOnly) { foreach ($e in @($State.additional.Values)) { if ($e.status -in 'Failed', 'Pending' -and $automatic.ContainsKey([string] $e.id)) { $targets.Add($e.operationId) } } }
            foreach ($e in @($State.settings.Values)) {
                $want = $(if ($PendingOnly) { $e.status -eq 'Pending' } else { $e.status -in 'Pending', 'Skipped' -or ($e.status -eq 'Failed' -and ($IncludePermanent -or $e.failureClass -ne 'Integrity')) -or ($e.status -eq 'RequiresInteraction' -and $e['restoreOutcome'] -in 'WaitingForUser', 'WaitingForBackup') })
                if ($want) { $targets.Add($e.operationId) }
            }
        }
        foreach ($o in @($Operations | Where-Object { $_ })) {
            $id = ([string] $o).Trim()
            if ($id -notmatch '^(app|additional|settings):') { $id = "app:$id" }
            if ($id.StartsWith('app:')) { $id = $id.ToLowerInvariant() }
            if (-not $targets.Contains($id)) { $targets.Add($id) }
        }
        $accepted = New-Object System.Collections.Generic.List[string]
        $refused = @()
        # Unmet dependencies are reopened with the operations that need them (dependency first).
        for ($i = 0; $i -lt $targets.Count; $i++) {
            $id = $targets[$i]
            $reason = & $why $id
            if ($reason) { $refused += @{ operationId = $id; reason = $reason }; continue }
            if ($id.StartsWith('app:')) {
                foreach ($dep in @($byKey[$id.Substring(4)].after)) {
                    $d = $State.packages[$dep]
                    if (-not $d -or $d.status -in 'Succeeded', 'AlreadyInstalled') { continue }
                    $dr = & $why "app:$dep"
                    if ($dr) { $reason = "its dependency $($d.name) cannot be retried ($dr)"; break }
                    if (-not $targets.Contains("app:$dep")) { $targets.Add("app:$dep") }
                }
                if ($reason) { $refused += @{ operationId = $id; reason = $reason }; continue }
            }
            if (-not $accepted.Contains($id)) { $accepted.Add($id) }
        }
        if ($accepted.Count -eq 0) {
            return @{ Outcome = $(if ($targets.Count) { 'Refused' } else { 'NothingToRetry' }); Accepted = @(); Refused = $refused; Message = 'No operation was reopened.' }
        }
        $now = (Get-WdaNow).ToString('o')
        foreach ($id in $accepted) {
            $e = $(if ($id.StartsWith('app:')) { $State.packages[$id.Substring(4)] } elseif ($id.StartsWith('settings:')) { $State.settings[$id.Substring(9)] } else { $State.additional[$id.Substring(11)] })
            $previous = "$($e.status): $($e.message)"
            Add-WdaAttempt $paths $e @{ trigger = 'manual'; attempt = [int] $e.totalAttempts; startUtc = $now; endUtc = $now; result = 'Reopened'; exitCode = [string] $e.exitCode
                class = [string] $e.failureClass; countsTowardLimit = $false; nextAction = 'retry'; nextAttemptUtc = $null; rebootRequired = $false
                message = "Retry requested$(if ($RequestedBy) { " by $RequestedBy" }). Previous: $previous" }
            $e.manualRetries = [int] $e.manualRetries + 1
            $wasInterrupted = [bool] $e['interrupted'] -or [string] $e['deadlineState'] -eq 'interrupted'
            $e.attempts = 0; $e.networkDeferrals = 0; $e.nextAttemptUtc = $null; $e.waitingFor = ''; $e.interrupted = $wasInterrupted; $e.failureClass = ''; $e.retryable = $false; $e.deadlineState = ''
            if ($id.StartsWith('settings:')) { $e.restoreOutcome = 'Pending' }
            Set-WdaPackage $e 'Pending' "Retry requested$(if ($RequestedBy) { " by $RequestedBy" }) (previous: $previous)"
        }
        # The stage runs again with a fresh time budget; its previous result is kept in history\.
        if (Test-Path -LiteralPath $paths.Result) {
            $hist = Join-Path $paths.Root 'history'
            if (-not (Test-Path -LiteralPath $hist)) { New-Item -ItemType Directory -Path $hist -Force | Out-Null }
            Move-Item -LiteralPath $paths.Result -Destination (Join-Path $hist ("result-{0}.json" -f (Get-WdaNow).ToString('yyyyMMddHHmmss'))) -Force
        }
        if (Test-Path -LiteralPath $paths.Marker) { Remove-Item -LiteralPath $paths.Marker -Force }
        if (-not $State.originalStartUtc) { $State.originalStartUtc = $State.firstStartUtc }
        $State.final = $null
        $State.halted = ''
        $State.errors = 0
        $State.firstStartUtc = $now
        $State.installStartUtc = $null
        # Engine 1.8.0: a fresh runtime budget; the previous accounting is kept with the recovery record.
        $prevRuntime = $(if ($State['runtime'] -is [System.Collections.IDictionary]) { Get-WdaRuntimeSummary $State } else { $null })
        $State.runtime = $null
        $State.recoveries = @(@($State.recoveries) + @(@{ atUtc = $now; by = $RequestedBy; mode = $(if ($PendingOnly) { 'resume' } elseif ($AllFailed) { 'retryFailed' } else { 'retry' }); accepted = @($accepted); refused = @($refused | ForEach-Object { $_.operationId }); includePermanent = [bool] $IncludePermanent; previousRuntime = $prevRuntime }))
        Save-WdaState $State $paths
        Write-WdaLog ("Recovery: reopened {0} operation(s){1}: {2}. Refused: {3}." -f $accepted.Count, $(if ($RequestedBy) { " for $RequestedBy" }), ($accepted -join ', '), $(if ($refused.Count) { ($refused | ForEach-Object { "$($_.operationId) ($($_.reason))" }) -join '; ' } else { 'none' })) 'WARN'
        Set-WdaStatus 'Pending' "Recovery reopened $($accepted.Count) operation(s)" $State
        return @{ Outcome = 'Accepted'; Accepted = @($accepted); Refused = $refused; Message = "Reopened $($accepted.Count) operation(s)." }
    } finally {
        Exit-WdaMutex $mutex
    }
}

# ------------------------------------------------------------------------------------------------
# Main
# ------------------------------------------------------------------------------------------------

function Invoke-WdaRun {
    param([hashtable] $Config, [hashtable] $Paths)
    $State = Read-WdaState $Paths
    if ($State.final) {
        # Engine 1.6.0: a finished stage with pending verifications re-checks them at this start.
        if (Test-WdaReverifyWanted $State) { return Invoke-WdaAutoReverify $Config $Paths $State }
        Write-WdaLog "Already finished with status $($State.final); nothing to do."
        Unregister-WdaTask $Config
        return 'AlreadyFinished'
    }
    $ctx = Get-WdaContext
    $queue = Get-WdaQueue $Config
    $first = -not $State.firstStartUtc
    if ($first) { $State.firstStartUtc = (Get-WdaNow).ToString('o') }
    $State.starts = [int] $State.starts + 1
    Initialize-WdaEntries $Config $State $queue
    Resume-WdaEntries $State $Paths
    # Engine 1.8.0: the runtime clock resumes (a restart's downtime is recorded, never counted), and the download cache is reconciled.
    $script:WdaInstalledIndex = $null
    Open-WdaRuntimeSession $Config $State
    try { Initialize-WdaDownloadCache $Paths $State } catch { Write-WdaLog "Download cache check failed: $($_.Exception.Message)" 'WARN' }
    Save-WdaState $State $Paths
    Write-WdaLog "==== Application engine $($script:EngineVersion) start $($State.starts) as $($ctx.User) (restarts so far: $($State.reboots)) ===="
    Set-WdaStatus 'Starting' "Start $($State.starts)" $State
    if ($first) {
        Write-WdaEvent 2000 'Application setup started.'
        Write-WdaLog ("Queue: {0} package(s), {1} unresolved, {2} additional item(s). Policy: {3}, restarts {4} (max {5}), {6} attempt(s) per package." -f @($queue).Count, @($Config.unresolved).Count, @($Config.additionalSoftware).Count, $Config.coordination.policy, $Config.restartPolicy, $Config.maxReboots, $Config.maxAttemptsPerPackage)
    }
    if ($ctx.IsSystem) {
        return Complete-Wda $Config $Paths $State 'Failed' 'The application stage must run as the signed-in user: WinGet is not supported in the SYSTEM account.' $queue
    }
    if (-not $ctx.IsElevated) { Write-WdaLog 'Not elevated: machine-wide installers may fail. The scheduled task should run with highest privileges.' 'WARN' }
    # Engine 1.11.0: the orchestrator declined further restarts in this boot: stop waiting for one.
    [void] (Resolve-WdaRestartDeclined $Config $Paths $State)
    # Engine 1.11.0: a restart this engine requested from the orchestrator in this boot is still outstanding.
    if ((Test-WdaOrchestratorRestarts $Config) -and (Test-WdaRestartRequested $Config)) {
        Write-WdaLog 'The restart requested from the orchestrator has not happened yet; nothing is installed until after it.'
        Set-WdaStatus 'WaitingForRestart' 'Restart requested from the deployment orchestrator' $State
        Save-WdaState $State $Paths
        return 'WaitingForRestart'
    }

    # 1. Preparation (allowed while Windows Update is still working).
    Set-WdaStatus 'WaitingForNetwork' '' $State
    $deadline = (Get-WdaNow).AddMinutes([double] $Config.networkWaitMinutes)
    $online = $false
    while ($true) {
        if (Test-WdaNetwork) { $online = $true; break }
        if ((Get-WdaNow) -ge $deadline) { break }
        Wait-Wda 15
    }
    if (-not $online) {
        $State.offlineStarts = [int] $State.offlineStarts + 1
        Save-WdaState $State $Paths
        $limit = [double] $Config.waitForUpdatesHours + [double] $Config.maxRuntimeHours
        if (((Get-WdaNow) - (ConvertTo-WdaDate $State.firstStartUtc)).TotalHours -ge $limit) {
            if ($State.everOnline) { return Complete-Wda $Config $Paths $State 'Failed' "Runtime limit reached while offline." $queue }
            return Complete-Wda $Config $Paths $State 'Offline' "No network connection within $limit h; nothing was installed." $queue
        }
        Write-WdaLog "No network after $($Config.networkWaitMinutes) min; trying again at the next sign-in or within the hour." 'WARN'
        Set-WdaStatus 'WaitingForNetwork' 'No network; will retry' $State
        return 'WaitingForNetwork'
    }
    if (-not $State.everOnline) { $State.everOnline = $true; Save-WdaState $State $Paths }

    $boot = $null
    $dlSettings = Get-WdaDownloadSettings $Config
    if (-not $State.prepared) {
        Set-WdaStatus 'Preparing' 'Checking WinGet and package availability' $State
        $boot = Invoke-WdaBootstrapStep $Config $Paths $State -CheckOnly
        if ($boot.Status -eq 'Unsupported') { return Complete-Wda $Config $Paths $State 'Failed' $boot.Message $queue }
    }
    # Engine 1.8.0: as soon as the network and WinGet are ready, downloads start (bounded, never an
    # installation), alongside Windows Update and before the availability check of every package.
    if (-not $script:WinGet) { Resolve-WdaWinGetReadOnly $Config }
    if ($dlSettings.enabled -and $script:WinGet -and @($State.packages.Values | Where-Object { $_.status -eq 'Pending' -and [int] $_.attempts -eq 0 -and -not $_.interrupted }).Count -gt 1) {
        $script:WdaInstalledIndex = Get-WdaInstalledIndex $Paths
        if ($script:WdaInstalledIndex -is [hashtable]) { Write-WdaLog "WinGet export: $($script:WdaInstalledIndex.Count) package(s) already known to WinGet (used for the pre-installation check)." }
    }
    # Engine 1.11.0: with "concurrent" coordination downloads and hash checks never wait (contracts 3).
    $prefetch = $dlSettings.enabled -and ($dlSettings.prefetchDuringUpdates -or (Test-WdaConcurrent $Config))
    if ($prefetch -and $script:WinGet) {
        $script:WdaPumpContext = @{ Config = $Config; Paths = $Paths; State = $State; Queue = $queue }
        if (-not $State['downloadsStartedUtc']) { $State.downloadsStartedUtc = (Get-WdaNow).ToString('o') }
        if ((Update-WdaDownloads $Config $Paths $State $queue) -gt 0) { Save-WdaState $State $Paths }
    }
    if (-not $State.prepared) {
        if ($boot.Status -eq 'Healthy') { Invoke-WdaAvailability $Config $Paths $State $queue }
        Save-WdaState $State $Paths
    }
    # Phase 6: stage the settings backup early, while the installation drive is most likely attached.
    if (@(Get-WdaSettingsPlan $Config).Count -and -not ($State.backup -and $State.backup['status'] -eq 'Staged')) { [void] (Invoke-WdaBackupStaging $Config $Paths $State); Save-WdaState $State $Paths }

    # 2. Gate: Windows Update first.
    $polls = [int] $Config.gatePollMinutes
    for ($i = 0; ; $i++) {
        $gate = Get-WdaUpdatesGate $Config $State
        # Phase 8: then the driver stage (only when the configuration has one).
        if ($gate.Open) { $dg = Get-WdaDriversGate $Config $State; if (-not $dg.Open -or $dg.ContainsKey('Warn') -or $dg.Reason -notlike 'The driver stage is not part*') { $gate = $dg } }
        if ($gate.Open) {
            Write-WdaLog $gate.Reason $(if ($gate.ContainsKey('Warn')) { 'WARN' } else { 'INFO' })
            # Engine 1.8.0 (timing): when installation could begin, after Windows Update and drivers.
            if ($State['gate'] -isnot [System.Collections.IDictionary]) { $State.gate = @{ firstWaitUtc = $null; waitedSeconds = 0; openedUtc = $null } }
            if (-not $State.gate['openedUtc']) { $State.gate.openedUtc = (Get-WdaNow).ToString('o'); Save-WdaState $State $Paths }
            break
        }
        if ($State['gate'] -isnot [System.Collections.IDictionary]) { $State.gate = @{ firstWaitUtc = (Get-WdaNow).ToString('o'); waitedSeconds = 0; openedUtc = $null }; Save-WdaState $State $Paths }
        if ($i -eq 0) { Write-WdaLog $gate.Reason }
        if ($i -ge $polls) {
            # Engine 1.8.0: downloads already running finish (bounded) before the stage stops to wait.
            if ($script:WdaDownloads.Count) { Complete-WdaActiveDownloads $Config $Paths $State $queue }
            Save-WdaState $State $Paths
            Set-WdaStatus 'WaitingForUpdates' $gate.Reason $State
            return 'WaitingForUpdates'
        }
        Set-WdaStatus 'WaitingForUpdates' $gate.Reason $State
        # Engine 1.8.0: installers are downloaded and verified while Windows Update works (nothing is installed).
        if ($prefetch -and (Update-WdaDownloads $Config $Paths $State $queue) -gt 0) { Save-WdaState $State $Paths; Set-WdaStatus 'WaitingForUpdates' $gate.Reason $State }
        # Engine 1.12.0: the download pump runs every few seconds during the wait (a finished download frees its slot at once).
        if ($prefetch -and $script:WdaPumpContext) { Wait-WdaPumping 60 } else { Wait-Wda 60 }
        $State.gate.waitedSeconds = [int] $State.gate['waitedSeconds'] + 60
    }

    # 3. WinGet (repair under the install lock when needed), then the queue.
    # Engine 1.8.0: the application runtime clock starts in the queue, with the first package processed.
    if (-not $boot -or $boot.Status -ne 'Healthy') {
        $lock = Enter-WdbInstallLock $Config.dataRoot 'Applications' ([int] $Config.lockWaitMinutes * 60)
        if (-not $lock) { Set-WdaStatus 'WaitingForLock' '' $State; return 'WaitingForLock' }
        try { $boot = Invoke-WdaBootstrapStep $Config $Paths $State } finally { Exit-WdbInstallLock $lock }
        Save-WdaState $State $Paths
        if ($boot.Status -notin 'Healthy', 'Repaired') {
            foreach ($e in @($State.packages.Values)) { if ($e.status -eq 'Pending') { Set-WdaPackage $e 'Pending' 'Not attempted: WinGet is unavailable.' } }
            return Complete-Wda $Config $Paths $State 'Failed' $boot.Message $queue
        }
        if (-not $State.prepared) { Invoke-WdaAvailability $Config $Paths $State $queue; Save-WdaState $State $Paths }
    }

    if (Test-WdbRestartPending $Config.dataRoot) { Write-WdaLog 'A restart is scheduled; waiting for it.' 'WARN'; return 'WaitingForRestart' }
    if (Test-WdaRebootPending) {
        if (-not $State.restartForPending -and (Test-WdaCanRestart $Config $State)) {
            $State.restartForPending = $true
            Save-WdaState $State $Paths
            return Request-WdaReboot $Config $Paths $State 'a restart is pending before applications can be installed'
        }
        Write-WdaLog 'Windows still reports a pending restart; installing anyway (already restarted once, or restarts are not allowed).' 'WARN'
    }

    # Engine 1.6.0: verifications still pending from an earlier start are checked again first.
    if (@($State.packages.Values | Where-Object { $_['verification'] -eq 'Pending' -and $_.status -ne 'Pending' }).Count) {
        Write-WdaLog 'Checking pending verifications again.'
        [void] (Invoke-WdaReverification $Config $Paths $State $queue -UpdateStatus)
        Save-WdaState $State $Paths
    }
    Set-WdaStatus 'Installing' '' $State
    $out = Invoke-WdaQueue $Config $Paths $State $queue
    if ($out) { return $out }
    Save-WdaState $State $Paths

    # 4. Additional Software.
    $out = Invoke-WdaAdditional $Config $Paths $State
    if ($out) { Save-WdaState $State $Paths; return $out }
    Save-WdaState $State $Paths

    # Engine 1.11.0: per-user installations whose registration lagged behind their installer, checked once more.
    if (Invoke-WdaRegistrationCheck $Config $Paths $State $queue) { Save-WdaState $State $Paths }

    # 5. Restart for packages that need one to finish, then verify on the next start.
    $needRestart = @($State.packages.Values | Where-Object { $_.status -eq 'RequiresRestart' -and $_.restart })
    if ($needRestart.Count -gt 0) {
        if (Test-WdaCanRestart $Config $State) { return Request-WdaReboot $Config $Paths $State "$($needRestart.Count) package(s) need a restart to finish" }
        foreach ($e in $needRestart) { $e.restart = ''; Set-WdaPackage $e 'RequiresRestart' "$($e.message) Restart the computer to finish (restarts not allowed by policy or limit)." }
    }

    # 6. Phase 6: restore supported application settings, now that their applications are installed.
    $out = Invoke-WdaSettings $Config $Paths $State
    if ($out) { Save-WdaState $State $Paths; return $out }
    Save-WdaState $State $Paths

    $final = Get-WdaFinalStatus $State
    return Complete-Wda $Config $Paths $State $final (Get-WdaFinalReason $Config $State $final) $queue
}

<#
    Engine 1.6.0: a start after the stage finished while verifications are pending (the task stays
    registered for this: at sign-in and hourly, at most $script:ReverifyMaxStarts starts within
    $script:ReverifyMaxDays days). Installs nothing: the pending packages are verified again,
    result.json, the marker and follow-up.txt are rewritten, and the task is removed once nothing is
    pending. When the budget runs out, what is still pending becomes a failed verification.
#>
function Invoke-WdaAutoReverify {
    param([hashtable] $Config, [hashtable] $Paths, [hashtable] $State)
    $queue = Get-WdaQueue $Config
    $now = (Get-WdaNow).ToString('o')
    if ($State['reverify'] -isnot [System.Collections.IDictionary]) { $State.reverify = @{ starts = 0; sinceUtc = $now; lastUtc = '' } }
    $State.reverify.starts = [int] $State.reverify['starts'] + 1
    $State.reverify.lastUtc = $now
    Write-WdaLog "==== Application engine $($script:EngineVersion): re-verification $($State.reverify.starts) (stage finished: $($State.final)) ===="
    Resolve-WdaWinGetReadOnly $Config
    [void] (Invoke-WdaReverification $Config $Paths $State $queue -UpdateStatus)
    if (-not (Test-WdaReverifyWanted $State)) {
        foreach ($e in @($State.packages.Values | Where-Object { $_['verification'] -eq 'Pending' })) {
            Set-WdaVerification $e 'Failed' @($e['verificationEvidence']) ("$($e['verificationNote']) No installation evidence after $($State.reverify.starts) re-check(s).".Trim())
            if ($e.status -in 'Succeeded', 'AlreadyInstalled') { $e.failureClass = 'Verification' }
        }
    }
    $final = Get-WdaFinalStatus $State
    [void] (Complete-Wda $Config $Paths $State $final (Get-WdaFinalReason $Config $State $final) $queue -Quiet)
    return "Reverified:$final"
}

<#
    Engine 1.6.0, -Mode Verify: re-verifies every package of the queue from evidence. Installs
    nothing, registers no task, writes no event and changes no package status: only verification,
    verificationEvidence, verificationNote, outcome and detection change in state.json, and
    result.json (with the marker and follow-up.txt) is rewritten when the stage has finished.
    Without a state (the engine has not run here) it only reports. Returns @{ ExitCode; Outcome;
    Message; Packages }: 0 = everything verified or not applicable, 10 = a verification is pending
    (or a package is not done yet), 20 = a verification failed or a package is not installed,
    1 = the engine is running.
#>
function Invoke-WdaVerify {
    param([hashtable] $Config)
    $paths = Get-WdaPaths $Config
    $queue = Get-WdaQueue $Config
    $hasState = (Test-Path -LiteralPath $paths.State) -or (Test-Path -LiteralPath "$($paths.State).bak")
    $mutex = $null
    if ($hasState) {
        $mutex = Enter-WdaMutex $Config.mutexName
        if (-not $mutex) { return @{ ExitCode = 1; Outcome = 'Busy'; Message = 'The application engine is running; verify again when it has stopped.'; Packages = @() } }
        if (Test-Path -LiteralPath $paths.Logs) { $script:LogFile = $paths.Log }
        $script:StatusFile = $paths.Status
    }
    try {
        if ($hasState) { $State = Read-WdaState $paths }
        else { $State = New-WdaState; Initialize-WdaEntries $Config $State $queue }
        Write-WdaLog "==== Application engine $($script:EngineVersion): verification (-Mode Verify, read-only) ===="
        Resolve-WdaWinGetReadOnly $Config
        [void] (Invoke-WdaReverification $Config $paths $State $queue -All)
        $code = Get-WdaVerifyExitCode $State
        $wrote = 'nothing (the engine has not run on this computer)'
        if ($hasState) {
            Save-WdaState $State $paths
            $wrote = 'state.json'
            if ($State.final) {
                $final = Get-WdaFinalStatus $State
                [void] (Complete-Wda $Config $paths $State $final (Get-WdaFinalReason $Config $State $final) $queue -Quiet -KeepTask)
                $wrote = 'state.json and result.json'
            }
        }
        $rows = @(foreach ($p in $queue) {
            $e = $State.packages[$p.key]
            if (-not $e) { continue }
            [ordered]@{ key = $p.key; name = $p.name; status = [string] $e.status; verification = [string] $e['verification']; outcome = (Get-WdaOutcome $e)
                        evidence = (Get-WdaEvidenceText $e['verificationEvidence']); note = [string] $e['verificationNote'] }
        })
        $outcome = switch ($code) { 0 { 'Verified' } 10 { 'Pending' } default { 'Failed' } }
        return @{ ExitCode = $code; Outcome = $outcome; Message = "Verified $(@($rows).Count) package(s); wrote $wrote. Nothing was installed."; Packages = $rows }
    } finally {
        Exit-WdaMutex $mutex
    }
}

function Invoke-WdaMain {
    param([hashtable] $Config)
    $paths = Get-WdaPaths $Config
    foreach ($d in $paths.Root, $paths.Logs, $paths.PackageLogs) { if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null } }
    $script:LogFile = $paths.Log
    $script:StatusFile = $paths.Status
    Limit-WdaLogSize $paths.Log

    $mutex = Enter-WdaMutex $Config.mutexName
    if (-not $mutex) {
        Write-WdaLog 'Another application engine instance is running; exiting.'
        return 'AlreadyRunning'
    }
    try {
        return Invoke-WdaRun -Config $Config -Paths $paths
    } catch {
        $err = $_
        Write-WdaLog "Unhandled error: $($err.Exception.Message) $(Format-WdaHResult $err.Exception.HResult)`r`n$($err.ScriptStackTrace)" 'ERROR'
        $state = Read-WdaState $paths
        $state.errors = [int] $state.errors + 1
        Save-WdaState $state $paths
        if ($state.errors -ge [int] $Config.maxErrors -and -not $state.final) {
            return Complete-Wda $Config $paths $state 'Failed' "Stopped after $($state.errors) unexpected errors. Last: $($err.Exception.Message)"
        }
        Set-WdaStatus 'Error' "$($err.Exception.Message) (will retry)" $state
        return 'Error'
    } finally {
        # Engine 1.8.0: downloads still running stop with the engine; their partial folders are removed (they start again next time).
        try { Stop-WdaDownloads $paths } catch { }
        $script:WdaPumpContext = $null
        Exit-WdaMutex $mutex
    }
}

<# Read-only dry run. #>
function Invoke-WdaPlan {
    param([hashtable] $Config)
    $paths = Get-WdaPaths $Config
    $queue = Get-WdaQueue $Config
    $b = Invoke-WgbBootstrap -CheckOnly -MinimumVersion ([string] $Config.minimumWinGetVersion)
    if ($b.Status -eq 'Healthy') { $script:WinGet = $b.Path }
    $rows = @()
    $n = 0
    $vctx = $null
    foreach ($p in $queue) {
        $n++
        $bad = Test-WdaPackageSpec $p
        $installed = ''; $available = ''
        if (-not $bad -and $script:WinGet) {
            # Engine 1.6.0: the same installation evidence the run uses.
            if (-not $vctx) { $vctx = New-WdaVerifyContext }
            $i = (Test-WdaVerification $p $vctx).Result
            $installed = $(if ($i -eq 'Verified') { 'yes' } elseif ($i -eq 'NotFound') { 'no' } else { '?' })
            $available = Test-WdaAvailable $p
        }
        $action = if ($bad) { "Unavailable: $bad" } elseif ($p.interaction -eq 'required') { 'RequiresInteraction (not attempted)' } elseif ($installed -eq 'yes') { 'AlreadyInstalled (skip)' } elseif ($available -eq 'NotFound') { 'Unavailable' } elseif ($p.method -eq 'portable') { "Install (portable) + shortcut $($p.portable.shortcut)" } else { 'Install' }
        $rows += [pscustomobject]@{ '#' = $n; Name = $p.name; Source = $p.source; Id = $p.packageIdentifier; Installed = $installed; Available = $available; Action = $action
                                    Command = $(if ($bad) { '' } else { 'winget ' + ((Get-WdaArguments 'install' $p) -join ' ') }) }
    }
    foreach ($u in @($Config.unresolved)) { $rows += [pscustomobject]@{ '#' = ''; Name = $u.displayName; Source = $u.source; Id = $u.packageIdentifier; Installed = ''; Available = ''; Action = "Unavailable: $($u.reason)"; Command = '' } }
    foreach ($m in @($Config.manual)) { $rows += [pscustomobject]@{ '#' = ''; Name = $m.displayName; Source = 'manual'; Id = $m.key; Installed = ''; Available = ''; Action = "Manual action required: $($m.instructions)"; Command = '' } }
    foreach ($d in @($Config.deselected)) { $rows += [pscustomobject]@{ '#' = ''; Name = $d.displayName; Source = $d.source; Id = $d.packageIdentifier; Installed = ''; Available = ''; Action = 'SkippedByUser (deselected)'; Command = '' } }
    foreach ($a in @($Config.additionalSoftware)) { $rows += [pscustomobject]@{ '#' = ''; Name = $a.name; Source = 'additional'; Id = $a.fileName; Installed = ''; Available = ''; Action = $(if ($a.execution -eq 'automatic') { 'Reviewed installer (hash + signature checked)' } else { 'Manual follow-up' }); Command = '' } }
    [pscustomobject]@{ WinGet = $b; Rows = $rows; Paths = $paths }
}

# Dot-sourcing (tests) only defines the functions.
if ($MyInvocation.InvocationName -ne '.') {
    $engineMode = $Mode
    $cfg = Get-WdaConfig $ConfigPath
    . (Join-Path $PSScriptRoot 'WinGetBootstrap.ps1')
    # Phase 6: the settings restore library (present when the deployment restores settings).
    $migrationLibrary = Join-Path $PSScriptRoot 'WdbMigration.ps1'
    if (Test-Path -LiteralPath $migrationLibrary) { . $migrationLibrary -Mode Library }
    if ($engineMode -eq 'Retry') {
        $who = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        $r = Invoke-WdaRetry $cfg -Operations $Operation -AllFailed:$AllFailed -PendingOnly:$PendingOnly -IncludePermanent:$IncludePermanent -RequestedBy $who
        [pscustomobject]$r | ConvertTo-Json -Depth 5
        if ($r.Outcome -eq 'Accepted') { exit 0 }
        exit 1
    }
    if ($engineMode -eq 'Verify') {
        $v = Invoke-WdaVerify $cfg
        [pscustomobject]@{ exitCode = $v.ExitCode; outcome = $v.Outcome; message = $v.Message; packages = @($v.Packages | ForEach-Object { [pscustomobject] $_ }) } | ConvertTo-Json -Depth 5
        exit ([int] $v.ExitCode)
    }
    if ($engineMode -eq 'Plan') {
        $plan = Invoke-WdaPlan $cfg
        "WinGet: $($plan.WinGet.Status) $($plan.WinGet.Version) $($plan.WinGet.Message)"
        $plan.Rows | Format-Table -AutoSize -Wrap | Out-String -Width 220
        exit 0
    }
    $outcome = Invoke-WdaMain $cfg
    Write-Output $outcome
    # Reverified:<status> (engine 1.6.0) is a re-verification start after the stage finished.
    if ($outcome -eq 'Error' -or $outcome -eq 'Finished:Failed') { exit 1 }
    exit 0
}
