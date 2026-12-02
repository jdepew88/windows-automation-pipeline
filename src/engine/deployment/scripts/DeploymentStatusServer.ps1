#Requires -Version 5.1
<#
.SYNOPSIS
    Windows Deployment Builder - read-only HTTP deployment monitor for the local network.

.DESCRIPTION
    A small status page that a technician opens from another computer, phone or tablet while the
    deployment runs: http://<this computer's address>:<port>/#t=<access token>. It shows the overall
    status, Windows Update, applications, drivers, devices, recent activity and, at the end, the
    final results. The page refreshes every 7 seconds.

    It reuses what the deployment already writes (state, engine status and result files, the
    activity feed, the final report) through the same functions as the progress window; it never
    starts, stops or changes anything. Windows-native only: System.Net.HttpListener (HTTP.sys) in
    Windows PowerShell 5.1; no Node.js, IIS, Docker, WinGet or Internet connection.

    Runs as SYSTEM from \WindowsDeploymentBuilder\StatusServer (registered by
    Initialize-Deployment.ps1 when the package enables the monitor; started at every startup,
    restarted if it stops). Independent of the progress window and of the engines.

    Security (read-only by construction):
      - GET and HEAD only. Three static resources without data (/, /app.js, /app.css) and one data
        endpoint, /api/status, that requires "Authorization: Bearer <token>". Anything else is 404/405.
      - The token is 256 random bits, kept in <dataRoot>\state\monitor.json for this deployment
        and compared in constant time. It is passed in the URL fragment (#t=...), which browsers
        never send to a server, so it does not appear in request lines, logs or referrers.
      - /api/status is built field by field from a whitelist (names, counts, states, the
        deployment's own messages); passwords, Wi-Fi keys, product keys, tokens and configuration
        are never read into it, and text that looks like a credential is masked.
      - No cross-origin access (no CORS headers), a strict Content-Security-Policy, no framing.
      - Bound to 127.0.0.1 unless the package enables LAN access. With LAN access, one inbound
        Windows Firewall rule is added: TCP <port>, Private profile, local subnet only. It is
        removed when the monitor stops. Router port forwarding is never configured.
      - Without a network the deployment and the progress window are unaffected; the monitor then
        answers on this computer only.

    After the deployment has finished the page shows the final results (read-only) for
    finalReportHours, then the monitor removes its firewall rule and its task and stops.

      -Mode Serve    (default) run the server (the scheduled task)
      -Mode Library  define the functions only (tests)
#>
[CmdletBinding()]
param(
    [ValidateSet('Serve', 'Library')]
    [string] $Mode = 'Serve'
)

$script:MonMain = $MyInvocation.InvocationName -ne '.' -and $Mode -eq 'Serve'
. (Join-Path $PSScriptRoot '..\common\DeploymentCommon.ps1')
Set-StrictMode -Version 2.0

$script:MonitorVersion = '1.0.0'
$script:MonitorFormat = 'windows-deployment-builder/monitor-status'
$script:FirewallRuleName = 'WindowsDeploymentBuilder-Monitor'
$script:TokenPattern = '^[A-Za-z0-9_-]{43}$'
# Schema 12: an access link stops working 7 days after it was issued (a new one is issued and shown in
# the Deployment Progress window), and DeploymentRecovery.ps1 -Action RevokeMonitorAccess replaces it
# at once. A link is a read-only view, never administrative control.
$script:TokenLifetimeHours = 168

# ------------------------------------------------------------------------------------------------
# Adapters (replaced by the tests)
# ------------------------------------------------------------------------------------------------

function New-WddMonitorToken {
    $b = New-Object byte[] 32
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($b) } finally { $rng.Dispose() }
    ([Convert]::ToBase64String($b)).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

<# IPv4 addresses other devices can use (no loopback, no link-local 169.254.x.x). #>
function Get-WddLanAddresses {
    @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction Stop | Where-Object { $_.IPAddress -notmatch '^(127\.|169\.254\.)' -and [string] $_.AddressState -eq 'Preferred' } | ForEach-Object { [string] $_.IPAddress } | Sort-Object -Unique)
}

<# Categories of the connected networks: Public, Private, DomainAuthenticated. #>
function Get-WddNetworkCategories { @(Get-NetConnectionProfile -ErrorAction Stop | ForEach-Object { [string] $_.NetworkCategory }) }

function Set-WddMonitorFirewall {
    param([int] $Port)
    Get-NetFirewallRule -Name $script:FirewallRuleName -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue
    New-NetFirewallRule -Name $script:FirewallRuleName -DisplayName 'Windows Deployment Builder - deployment monitor (read-only)' -Group 'Windows Deployment Builder' `
        -Description 'Read-only deployment status page. Private networks, local subnet only. Removed when the deployment monitor stops.' `
        -Direction Inbound -Action Allow -Protocol TCP -LocalPort $Port -Profile Private -RemoteAddress LocalSubnet -ErrorAction Stop | Out-Null
}

function Remove-WddMonitorFirewall { Get-NetFirewallRule -Name $script:FirewallRuleName -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue }

function Remove-WddStatusServerTask { Unregister-WddTask '\WindowsDeploymentBuilder\' 'StatusServer' }

# ------------------------------------------------------------------------------------------------
# Settings, token, address
# ------------------------------------------------------------------------------------------------

<# The manifest's monitor block with defaults; port, refresh and lifetime are clamped. #>
function Get-WddMonitorSettings {
    param([hashtable] $Manifest)
    $s = @{ enabled = $false; port = 8765; lanAccess = $false; refreshSeconds = 7; finalReportHours = 24 }
    if ($Manifest.ContainsKey('monitor') -and $Manifest.monitor -is [hashtable]) { foreach ($k in @($s.Keys)) { if ($Manifest.monitor.ContainsKey($k) -and $null -ne $Manifest.monitor[$k]) { $s[$k] = $Manifest.monitor[$k] } } }
    $s.enabled = [bool] $s.enabled
    $s.lanAccess = [bool] $s.lanAccess
    $s.port = [int] [Math]::Min(65535, [Math]::Max(1024, [int] $s.port))
    $s.refreshSeconds = [int] [Math]::Min(60, [Math]::Max(2, [int] $s.refreshSeconds))
    $s.finalReportHours = [int] [Math]::Min(168, [Math]::Max(0, [int] $s.finalReportHours))
    return $s
}

<#
    Writes state\monitor.json (port, mode, token, addresses, a message for the progress window) and
    returns it. The token of this deployment is kept across restarts, so a bookmarked address keeps
    working. With LAN access the firewall rule is (re)created here.
#>
function Initialize-WddMonitorInfo {
    param([hashtable] $Paths, [hashtable] $Settings, [switch] $Refresh)
    $old = Read-WddJson $Paths.MonitorInfo
    $now = Get-WddNow
    $keep = $old -is [hashtable] -and [string] $old['token'] -match $script:TokenPattern
    if ($keep -and $old['tokenExpiresUtc']) {
        $exp = [datetime]::MinValue
        if ([datetime]::TryParse([string] $old['tokenExpiresUtc'], [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref] $exp) -and $now -ge $exp.ToUniversalTime()) { $keep = $false; Write-WddLog 'Monitor: the access link expired; a new one was issued.' }
    }
    $token = $(if ($keep) { [string] $old['token'] } else { New-WddMonitorToken })
    $issued = $(if ($keep -and $old['tokenIssuedUtc']) { [string] $old['tokenIssuedUtc'] } else { $now.ToString('o') })
    $expires = $(if ($keep -and $old['tokenExpiresUtc']) { [string] $old['tokenExpiresUtc'] } else { $now.AddHours($script:TokenLifetimeHours).ToString('o') })
    $info = [ordered]@{ format = 'windows-deployment-builder/monitor-info'; port = $Settings.port; lanAccess = $Settings.lanAccess; token = $token; mode = 'serving'
                        tokenIssuedUtc = $issued; tokenExpiresUtc = $expires; access = 'read-only'
                        urls = @("http://127.0.0.1:$($Settings.port)"); firewall = 'NotNeeded'; message = ''; startedUtc = $now.ToString('o') }
    if ($Settings.lanAccess) {
        $addresses = @()
        try { $addresses = @(Get-WddLanAddresses) } catch { Write-WddLog "Monitor: network addresses could not be read: $($_.Exception.Message)" 'WARN' }
        $info.urls = @(@($addresses | ForEach-Object { "http://$($_):$($Settings.port)" }) + @("http://127.0.0.1:$($Settings.port)"))
        # A refresh (every minute) keeps an existing rule; it is only (re)created at start or after a failure.
        if ($Refresh -and $old -is [hashtable] -and [string] $old['firewall'] -eq 'Added') { $info.firewall = 'Added' }
        else { try { Set-WddMonitorFirewall $Settings.port; $info.firewall = 'Added' } catch { $info.firewall = "Failed: $($_.Exception.Message)" } }
        if ($old -is [hashtable] -and $old['startedUtc']) { $info.startedUtc = $old['startedUtc'] }
        $cats = @()
        try { $cats = @(Get-WddNetworkCategories) } catch { }
        if (-not $addresses.Count) { $info.message = 'No network connection yet: the monitor answers on this computer only. The deployment continues normally.' }
        elseif ($info.firewall -ne 'Added') { $info.message = "The firewall rule could not be added ($($info.firewall)); other devices may not reach the monitor." }
        elseif ($cats.Count -and -not @($cats | Where-Object { $_ -ne 'Public' }).Count) { $info.message = 'This network is set to Public, so Windows Firewall blocks the monitor from other devices. To use it, set the network to Private (Settings > Network & internet > the connection > Private network).' }
    }
    if ($old -is [hashtable] -and $old['startedUtc']) { $info.startedUtc = $old['startedUtc'] }
    $same = $Refresh -and $old -is [hashtable] -and ((@($old['urls']) -join ' ') -eq (@($info.urls) -join ' ')) -and [string] $old['message'] -eq $info.message -and [string] $old['firewall'] -eq $info.firewall -and [string] $old['token'] -eq $token
    if (-not $same) { Write-WddJson $Paths.MonitorInfo $info }
    return $info
}

<# Constant-time comparison of the presented token with the expected one. #>
function Test-WddMonitorToken {
    param([string] $Given, [string] $Expected)
    if (-not $Given -or -not $Expected) { return $false }
    $a = [Text.Encoding]::ASCII.GetBytes($Given)
    $b = [Text.Encoding]::ASCII.GetBytes($Expected)
    $diff = $a.Length -bxor $b.Length
    for ($i = 0; $i -lt $b.Length; $i++) { $x = $(if ($i -lt $a.Length) { $a[$i] } else { 0 }); $diff = $diff -bor ($x -bxor $b[$i]) }
    return $diff -eq 0
}

# ------------------------------------------------------------------------------------------------
# The status model (whitelisted fields only)
# ------------------------------------------------------------------------------------------------

<# The deployment's own text, shortened, with anything that looks like a credential masked. #>
function Protect-WddText {
    param($Text, [int] $Max = 400)
    if ($null -eq $Text) { return '' }
    $t = ([string] $Text) -replace '[\x00-\x08\x0B\x0C\x0E-\x1F]', ' '
    $t = $t -replace '(?i)\b(password|passwd|pwd|passphrase|psk|wpa2?|key|token|secret|productkey)\b(\s*[:=]\s*)\S+', '$1$2[hidden]'
    $t = $t -replace '\b[A-Z0-9]{5}(-[A-Z0-9]{5}){4}\b', '[product key hidden]'
    if ($t.Length -gt $Max) { $t = $t.Substring(0, $Max - 3) + '...' }
    return $t
}

function Get-WddNumber { param($Map, [string] $Key) if ($Map -and $Map.Contains($Key) -and $null -ne $Map[$Key]) { return [int] $Map[$Key] }; return $null }

function ConvertTo-WddStageModel {
    param($S)
    if (-not $S) { return $null }
    [ordered]@{
        state = [string] $S.state; condition = [string] $S.condition; phase = [string] $S.status
        activity = Protect-WddText $S.activity; waitingReason = Protect-WddText $S.waitingReason
        lastActivityUtc = $S.lastActivityUtc; lastError = Protect-WddText $S.lastError; lastErrorUtc = $S.lastErrorUtc
        reboots = [int] $S.reboots; stale = [bool] $S.stale
    }
}

<#
    Spec 24: what an application-engine stage is doing now, in words, from evidence only: the engine's
    phase (status.json), its installation audit (which package installs, which downloads run, which
    installations wait for verification) and the stage snapshot. Returns @{ code; text; kind } with
    kind working | waiting | attention | done. Nothing is inferred from a process merely existing.
    Show-DeploymentStatus.ps1 keeps a copy of this mapping (the monitor is not always in the package).
#>
$script:WddAppPhaseActivity = @{
    Starting               = @('preparingWinGet', 'Preparing WinGet (App Installer, sources and package information)', 'working')
    Preparing              = @('preparingWinGet', 'Preparing WinGet (App Installer, sources and package information)', 'working')
    WaitingForUpdates      = @('waitingForWindowsUpdate', 'Waiting for Windows Update to finish', 'waiting')
    WaitingForDrivers      = @('waitingForDrivers', 'Waiting for the driver stage to finish', 'waiting')
    WaitingForApplications = @('waitingForMainDeployment', 'Waiting for the main deployment to finish', 'waiting')
    WaitingForNetwork      = @('waitingForNetwork', 'Waiting for a network connection', 'waiting')
    WaitingForLock         = @('waitingForInstallLock', 'Waiting for the installation lock (another installation is running)', 'waiting')
    WaitingForRetry        = @('retrying', 'Waiting before retrying a temporary failure', 'waiting')
    RebootDeferred         = @('waitingForRestart', 'Waiting for a required restart (after the current installation)', 'waiting')
    WaitingForRestart      = @('waitingForRestart', 'Waiting for a required restart', 'waiting')
    WaitingForReboot       = @('waitingForRestart', 'Waiting for a required restart', 'waiting')
    Rebooting              = @('waitingForRestart', 'Restarting Windows; the deployment continues after the restart', 'waiting')
    RestoringSettings      = @('restoringSettings', 'Restoring application settings', 'working')
    Error                  = @('error', 'The engine hit an unexpected error and tries again at its next run', 'attention')
}

function Get-WddApplicationActivity {
    param($Stage, $Audit)
    $act = { param([string] $Code, [string] $Text, [string] $Kind) [ordered]@{ code = $Code; text = (Protect-WddText $Text 200); kind = $Kind } }
    if (-not $Stage) { return (& $act 'notPartOfDeployment' 'Not part of this deployment' 'done') }
    $phase = [string] $Stage.status
    $counts = $(if ($Stage.counts -is [System.Collections.IDictionary]) { $Stage.counts } else { @{} })
    if ([string] $Stage.state -eq 'Final') {
        $np = $(if ($Stage.result -is [System.Collections.IDictionary] -and $Stage.result['counts'] -is [System.Collections.IDictionary]) { [int] $Stage.result['counts']['requiresInteraction'] } else { 0 })
        if ($np -gt 0) { return (& $act 'waitingForPerson' "Finished; $np application(s) need a person (see the follow-up list)" 'attention') }
        return (& $act 'finished' 'Finished' 'done')
    }
    $pk = @(if ($Audit) { @($Audit.packages) })
    $installing = @($pk | Where-Object { [string] $_.phase -eq 'Installing' } | Select-Object -First 1)
    $downloading = @($pk | Where-Object { [string] $_.download.status -eq 'Downloading' }).Count
    $verifying = @($pk | Where-Object { [string] $_.phase -eq 'Verification pending' }).Count
    $current = $(if ($installing.Count) { [string] $installing[0].name } elseif ($Stage.current) { [string] $Stage.current } else { '' })
    if ($phase -eq 'Installing') {
        if ($current) { return (& $act 'installing' "Installing $current" 'working') }
        if ($verifying) { return (& $act 'verifyingInstalled' "Verifying installed applications ($verifying waiting for evidence)" 'working') }
        if ($downloading) { return (& $act 'downloading' "Downloading installers ($downloading running; each SHA-256 is checked when its download completes)" 'working') }
        return (& $act 'installing' 'Installing applications' 'working')
    }
    if ($script:WddAppPhaseActivity.ContainsKey($phase)) { $e = $script:WddAppPhaseActivity[$phase]; return (& $act $e[0] $e[1] $e[2]) }
    if ([int] $counts['needsPerson'] -gt 0 -and -not $current) { return (& $act 'waitingForPerson' "$([int] $counts['needsPerson']) application(s) need a person" 'attention') }
    if (-not $phase) {
        $why = $(if ($Stage.waitingReason) { [string] $Stage.waitingReason } elseif ($Stage.activity) { [string] $Stage.activity } else { 'Not started yet' })
        return (& $act 'notStarted' $why 'waiting')
    }
    if ($downloading) { return (& $act 'downloading' "Downloading installers ($downloading running)" 'working') }
    return (& $act 'working' $(if ($Stage.activity) { [string] $Stage.activity } else { $phase }) 'working')
}

<#
    Spec 25: the real report files of this deployment, by a fixed id (the allow-list: the server never
    opens a path taken from a request). Only files that exist are listed.
#>
function Get-WddReportFileList {
    param([hashtable] $Paths)
    $root = [string] $Paths.Root
    $fixed = @(
        @('deployment-report.txt', $Paths.ReportText, 'Deployment report (text)'),
        @('deployment-report.json', $Paths.ReportJson, 'Deployment report (JSON)'),
        @('applications-audit.txt', $Paths.AppAuditText, 'Application installation audit (text, audit.txt)'),
        @('applications-audit.json', $Paths.AppAudit, 'Application installation audit (JSON, audit.json)'),
        @('security-audit.txt', (Join-Path $root 'Security\Applications\audit.txt'), 'Security software installation audit (text)'),
        @('security-audit.json', (Join-Path $root 'Security\Applications\audit.json'), 'Security software installation audit (JSON)'),
        @('windows-update-result.json', (Join-Path $root 'Updates\result.json'), 'Windows Update results (JSON)'),
        @('health.json', (Join-Path $root 'reports\health\deployment-health.json'), 'Health verification, latest (JSON)')
    )
    $out = @()
    $seen = @{}
    foreach ($x in $fixed) {
        if (-not $x[1]) { continue }
        $seen[([string] $x[1]).ToLowerInvariant()] = $true
        if (-not (Test-Path -LiteralPath $x[1] -PathType Leaf)) { continue }
        $out += , [ordered]@{ id = $x[0]; label = $x[2]; path = [string] $x[1]; bytes = [int64] (Get-Item -LiteralPath $x[1]).Length }
    }
    $rep = $Paths['Reports']
    if ($rep -and (Test-Path -LiteralPath $rep -PathType Container)) {
        foreach ($fi in @(Get-ChildItem -LiteralPath $rep -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^[A-Za-z0-9._-]{1,80}\.(json|txt)$' } | Sort-Object Name | Select-Object -First 30)) {
            if ($seen.ContainsKey($fi.FullName.ToLowerInvariant())) { continue }
            $out += , [ordered]@{ id = "reports/$($fi.Name)"; label = "Report $($fi.Name)"; path = $fi.FullName; bytes = [int64] $fi.Length }
        }
    }
    return $out
}

<#
    Spec 25: one report file by its id from Get-WddReportFileList (never a path from the request),
    at most 10 MB, every line cleaned again (Protect-WddAuditText: credentials in URLs and key=value
    text, user names in paths). Returns @{ Name; Type; Body } or $null.
#>
function Get-WddReportFile {
    param([hashtable] $Paths, [string] $Id)
    if ($Id -notmatch '^[A-Za-z0-9._/-]{1,90}$') { return $null }
    $hit = @(@(Get-WddReportFileList $Paths) | Where-Object { $_.id -ceq $Id } | Select-Object -First 1)
    if (-not $hit.Count -or $hit[0].bytes -gt 10MB) { return $null }
    try { $lines = [System.IO.File]::ReadAllLines($hit[0].path, [System.Text.Encoding]::UTF8) } catch { return $null }
    $name = ($Id -replace '^reports/', '' -replace '[^A-Za-z0-9._-]', '_')
    @{ Name = $name; Type = $(if ($name -like '*.json') { 'application/json; charset=utf-8' } else { 'text/plain; charset=utf-8' }); Body = ((@($lines | ForEach-Object { Protect-WddAuditText $_ 20000 }) -join "`r`n") + "`r`n") }
}

<#
    The model of an application-engine stage (the WinGet applications, and since schema 15 the
    security software installed last by a second run of the same engine). Whitelisted fields only.
#>
function ConvertTo-WddApplicationsModel {
    param($S, [string] $AuditPath)
    $a = ConvertTo-WddStageModel $s
    $selected = Get-WddNumber $s.counts 'selected'
    $installed = Get-WddNumber $s.counts 'installed'
    $failed = Get-WddNumber $s.counts 'failed'
    if ($s.state -eq 'Final' -and $s.result -is [hashtable] -and $s.result['breakdown'] -is [hashtable]) {
        # Engine 1.7.0 result: the same groups as during the run.
        $src = $s.result['breakdown']
        $bd = [ordered]@{}
        foreach ($k in 'total', 'installed', 'installing', 'pending', 'waitingDependency', 'pendingRestart', 'unverified', 'skipped', 'failed', 'needsPerson', 'notAttempted', 'downloading', 'downloaded') { $bd[$k] = [int] $(if ($src.ContainsKey($k) -and $null -ne $src[$k]) { $src[$k] } else { 0 }) }
    } elseif ($s.state -eq 'Final' -and $s.result -is [hashtable] -and $s.result['counts'] -is [hashtable]) {
        # Older engines: derived from the result counts.
        $c = $s.result['counts']
        $selected = [int] $c['total'] - [int] $c['skippedByUser']; $installed = [int] $c['succeeded'] + [int] $c['alreadyInstalled']; $failed = [int] $c['failed'] + [int] $c['unavailable']
        $a.needsPerson = [int] $c['requiresInteraction']
    } else { $a.needsPerson = Get-WddNumber $s.counts 'needsPerson' }
    $a.selected = $selected; $a.installed = $installed; $a.failed = $failed
    $a.remaining = $(if ($null -ne $s.total -and $null -ne $s.done -and $s.state -ne 'Final') { [Math]::Max(0, [int] $s.total - [int] $s.done) } elseif ($s.state -eq 'Final') { 0 } else { $null })
    $a.current = Protect-WddText $(if ([string] $s.status -eq 'Installing') { $s.current } else { '' })
    # Application engine 1.7.0: every application in one group (the groups add up to the total),
    # when the running installer started, and the engine's last heartbeat. Numbers and times only.
    $bd = $null
    if ($s.state -eq 'Final' -and $s.result -is [hashtable] -and $s.result['counts'] -is [hashtable]) {
        $c = $s.result['counts']
        $n = { param($k) [int] $(if ($c.ContainsKey($k) -and $null -ne $c[$k]) { $c[$k] } else { 0 }) }
        $bd = [ordered]@{ total = (& $n 'total'); installed = (& $n 'succeeded') + (& $n 'alreadyInstalled'); installing = 0; pending = (& $n 'pending'); waitingDependency = 0
                          pendingRestart = (& $n 'requiresRestart'); unverified = (& $n 'verificationPending') + (& $n 'verificationFailed'); skipped = (& $n 'skipped') + (& $n 'skippedByUser')
                          failed = (& $n 'failed') + (& $n 'unavailable'); needsPerson = (& $n 'requiresInteraction'); notAttempted = (& $n 'notAttempted'); downloading = 0; downloaded = 0 }
    } elseif ($s.counts.Contains('breakdown') -and $s.counts['breakdown'] -is [hashtable]) {
        $src = $s.counts['breakdown']
        $bd = [ordered]@{}
        foreach ($k in 'total', 'installed', 'installing', 'pending', 'waitingDependency', 'pendingRestart', 'unverified', 'skipped', 'failed', 'needsPerson', 'notAttempted', 'downloading', 'downloaded') { $bd[$k] = [int] $(if ($src.ContainsKey($k) -and $null -ne $src[$k]) { $src[$k] } else { 0 }) }
    }
    $a.breakdown = $bd
    $a.currentStartedUtc = $(if ($a.current -and $s.counts.Contains('currentStartedUtc')) { [string] $s.counts['currentStartedUtc'] } else { $null })
    $a.currentTimeoutUtc = $(if ($a.current -and $s.counts.Contains('currentTimeoutUtc')) { [string] $s.counts['currentTimeoutUtc'] } else { $null })
    $a.heartbeatUtc = $(if ($s.counts.Contains('heartbeatUtc')) { [string] $s.counts['heartbeatUtc'] } else { $null })
    # WinGet does not report download progress to a redirected process: shown as unavailable.
    $a.progress = 'unavailable'; $a.percent = $null; $a.bytesPerSecond = $null
    # Application engine 1.8.0: download and installation progress counted separately, and the
    # runtime budget (active work only). Numbers only; the pause reason is fixed engine text.
    $pl = $(if ($s.counts.Contains('pipeline') -and $s.counts['pipeline'] -is [hashtable]) { $s.counts['pipeline'] } else { $null })
    $a.pipeline = $null
    if ($pl) {
        $a.pipeline = [ordered]@{}
        foreach ($k in 'selected', 'alreadyInstalled', 'downloaded', 'downloading', 'installing', 'verified', 'pendingRestart', 'skipped', 'failed', 'needsPerson', 'notAttempted', 'interrupted', 'fromCache', 'online') { $a.pipeline[$k] = [int] $(if ($pl.ContainsKey($k) -and $null -ne $pl[$k]) { $pl[$k] } else { 0 }) }
        $a.pipeline.downloadedBytes = [int64] $(if ($pl['downloadedBytes']) { $pl['downloadedBytes'] } else { 0 })
        $a.pipeline.remainingDownloadBytes = $(if ($null -ne $pl['remainingDownloadBytes']) { [int64] $pl['remainingDownloadBytes'] } else { $null })
        $a.pipeline.downloadBlocked = Protect-WddText ([string] $pl['downloadBlocked'])
    }
    $rt = $(if ($s.counts.Contains('runtime') -and $s.counts['runtime'] -is [hashtable]) { $s.counts['runtime'] } else { $null })
    $a.runtime = $null
    if ($rt) {
        $num = { param($k) $(if ($null -ne $rt[$k]) { [double] $rt[$k] } else { $null }) }
        $a.runtime = [ordered]@{ usedMinutes = (& $num 'usedMinutes'); limitMinutes = (& $num 'limitMinutes'); remainingMinutes = (& $num 'remainingMinutes'); phase = [string] $rt['phase']; deadlineReached = [bool] $rt['deadlineReachedUtc'] }
    }
    $a.notAttempted = $(if ($s.counts.Contains('notAttempted')) { [int] $s.counts['notAttempted'] } else { 0 })
    # Spec 24: what the stage is doing now, the downloads running apart from the installation, and what prefetching gained.
    $audit = $null
    if ($s.state -ne 'Final' -and $AuditPath) { try { $audit = Get-WddApplicationAudit @{ AppAudit = $AuditPath } } catch { $audit = $null } }
    $a.currentActivity = Get-WddApplicationActivity $s $audit
    $a.activeDownloads = @(if ($audit) { @($audit.packages) | Where-Object { [string] $_.download.status -eq 'Downloading' } | Select-Object -First 10 | ForEach-Object { [ordered]@{ name = [string] $_.name; packageIdentifier = [string] $_.packageIdentifier; startedUtc = [string] $_.download.startedUtc } } })
    $a.downloadedAhead = $(if ($audit) { @(@($audit.packages) | Where-Object { [string] $_.phase -eq 'Hash verified, waiting for installation' }).Count } else { $null })
    $a.prefetch = $(if ($a.pipeline) { [ordered]@{ fromCache = [int] $a.pipeline.fromCache; online = [int] $a.pipeline.online; downloadedAhead = $a.downloadedAhead
        text = "$([int] $a.pipeline.fromCache) installed from a verified download prepared in advance; $([int] $a.pipeline.online) downloaded by WinGet during the installation" } } else { $null })
    return $a
}

<# Spec 23/24: the progress block of the Office stage's status.json (as observed; never a computed percentage). #>
function ConvertTo-WddOfficeObserved {
    param($Status)
    $op = $(if ($Status -is [System.Collections.IDictionary] -and $Status['progress'] -is [System.Collections.IDictionary]) { $Status['progress'] } else { $null })
    $bytes = { param($v) if ($null -ne $v -and "$v" -match '^\d+$') { [int64] $v } else { $null } }
    return $(if ($op) { [ordered]@{ stage = Protect-WddText $op['stage'] 80; downloadedBytes = (& $bytes $op['downloadedBytes']); expectedBytes = (& $bytes $op['expectedBytes'])
                     lastActivityUtc = [string] $op['lastActivityUtc']; lastLogLine = Protect-WddAuditText $op['lastLogLine'] 200; waitingReason = Protect-WddText $op['waitingReason'] 200; verification = Protect-WddText $op['verification'] 120 } } else { $null })
}

<#
    The model behind /api/status. Built only from the fields named here; the snapshot, the engines'
    result files and the final report are read, never returned as they are.
#>
function Get-WddMonitorStatus {
    param([hashtable] $Manifest, [hashtable] $Paths, [hashtable] $Settings)
    $now = (Get-WddNow).ToString('o')
    $m = [ordered]@{ format = $script:MonitorFormat; version = 1; serverTimeUtc = $now; refreshSeconds = $Settings.refreshSeconds
                     computerName = Protect-WddText $env:COMPUTERNAME 64; deploymentId = [string] $Manifest.packageId; status = 'waiting'; statusText = ''
                     deviceType = $(if ($Manifest.ContainsKey('windows') -and $Manifest.windows -is [hashtable] -and $Manifest.windows.ContainsKey('deviceType')) { Protect-WddText ([string] $Manifest.windows.deviceType) 20 } else { '' })
                     overall = ''; startedUtc = $null; completedUtc = $null; lastActivityUtc = $null; restartPending = $false
                     windowsUpdate = $null; applications = $null; drivers = $null; attention = @(); activity = @(); final = $null }
    $read = Read-WddDeploymentState $Paths
    $state = $read.State
    if ($read.Source -eq 'corrupt') { $m.status = 'attention'; $m.statusText = 'The deployment state file is damaged; see the deployment log on the computer.'; return $m }
    if (-not $state) { $m.statusText = 'The deployment has not started yet.'; return $m }
    $snap = Get-WddSnapshot $Manifest $Paths $state
    $m.status = [string] $snap.condition
    $m.statusText = Protect-WddText $(if ([string] $state.status -eq 'Completed') { "Finished: $($state.overall). $($state.message)" } else { $snap.outcomeDetail })
    $m.overall = [string] $state['overall']
    $m.startedUtc = $state['initializedUtc']; $m.completedUtc = $state['completedUtc']
    $m.lastActivityUtc = $snap.lastActivityUtc
    # Orchestrator 1.3.0: also a restart Windows needs that the deployment is about to do.
    $m.restartPending = [bool] ($snap.restartPending -or ($snap.Contains('restart') -and $snap.restart.status -in 'Announced', 'Blocked', 'Restarting'))
    $m.attention = @(@($snap.needsAttention) | Select-Object -First 10 | ForEach-Object { Protect-WddText $_ })
    # Orchestrator 1.4.0: what is happening now, the same lines the progress window shows.
    $m.now = @(@(Get-WddActivityLines $snap $state) | Select-Object -First 12 | ForEach-Object { [ordered]@{ kind = [string] $_.kind; text = (Protect-WddText $_.text); atUtc = $_.atUtc; sinceUtc = $_.sinceUtc } })
    $stage = @{}
    foreach ($s in @($snap.stages)) { $stage[$s.id] = $s }

    if ($stage.ContainsKey('windowsUpdate')) {
        $s = $stage['windowsUpdate']
        $w = ConvertTo-WddStageModel $s
        $w.current = Protect-WddText $s.current
        $w.installed = Get-WddNumber $s.counts 'installed'
        $w.failed = Get-WddNumber $s.counts 'failed'
        $w.needsPerson = Get-WddNumber $s.counts 'requiresInteraction'
        # Update engine 2.2.0: named counters of different sets, never shown as "x / y". While it runs
        # they come from its status; when it has finished, from its reconciled ledger.
        $lg = $(if ($s.state -eq 'Final' -and $s.result -is [hashtable] -and $s.result['ledger'] -is [hashtable]) { $s.result['ledger'] } else { $null })
        if ($lg) {
            $in = $lg['installed']
            $w.installedDrivers = [int] $in['drivers']; $w.installedOptional = [int] $in['optional']; $w.installedPreviews = [int] $in['previews']
            $w.ledger = [ordered]@{}
            foreach ($k in 'discovered', 'attempted', 'superseded', 'alreadySatisfied', 'excludedTotal', 'failed', 'needsPerson', 'remaining') { $w.ledger[$k] = $(if ($null -ne $lg[$k]) { [int] $lg[$k] } else { $null }) }
            $w.ledger.installed = [int] $in['total']; $w.ledger.reconciled = [bool] $lg['reconciled']
        } else {
            $w.installedDrivers = Get-WddNumber $s.counts 'installedDrivers'
            $w.installedOptional = $(if ($s.state -eq 'Final') { $null } else { Get-WddNumber $s.counts 'installedOptional' })
            $w.installedPreviews = Get-WddNumber $s.counts 'installedPreviews'
            $w.discovered = Get-WddNumber $s.counts 'discovered'
            $w.ledger = $null
        }
        $w.attempt = Get-WddNumber $s.counts 'attempt'
        $w.maxAttempts = Get-WddNumber $s.counts 'maxAttempts'
        $w.rebootRequired = [bool] ($snap.restartPending -or [string] $s.status -in 'Rebooting', 'RebootDeferred')
        # The Windows Update Agent calls used do not report bytes: no percentage or speed is invented.
        $w.progress = 'unavailable'
        $m.windowsUpdate = $w
    }
    if ($stage.ContainsKey('applications')) { $m.applications = ConvertTo-WddApplicationsModel $stage['applications'] $Paths.AppAudit }
    # Schema 15: third-party security software, installed last by its own run of the application engine.
    if ($stage.ContainsKey('security')) { $m.security = ConvertTo-WddApplicationsModel $stage['security'] (Join-Path $Paths.Root 'SecurityApplicationsaudit.json') }
    $drvReport = Read-WddJson (Join-Path $Paths.Root 'reports\drivers.json')
    if ($stage.ContainsKey('drivers')) {
        $s = $stage['drivers']
        $d = ConvertTo-WddStageModel $s
        $ops = @(if ($drvReport -is [hashtable]) { @($drvReport['operations']) | Where-Object { $_ -is [hashtable] } })
        $d.installed = @($ops | Where-Object { $_['status'] -eq 'Succeeded' }).Count
        $d.failedOrSkipped = @($ops | Where-Object { [string] $_['status'] -like 'Failed*' -or [string] $_['status'] -in 'ManualActionRequired', 'Unsupported' }).Count
        $d.restartPending = [bool] (@($ops | Where-Object { $_['status'] -eq 'WaitingForReboot' }).Count -or $snap.restartPending)
        $m.drivers = $d
    } else {
        $m.drivers = [ordered]@{ state = [string] $snap.drivers.state; condition = 'finished'; activity = 'The driver stage is not part of this deployment; Windows Update installs drivers it offers.' }
    }
    # Schema 9: Office LTSC (product, phase, verified) and activation (status per target, no key).
    if ($stage.ContainsKey('office')) {
        $s = $stage['office']
        $o = ConvertTo-WddStageModel $s
        $o.product = Protect-WddText $(if ($Manifest.ContainsKey('office') -and $Manifest.office) { [string] $Manifest.office.displayName } else { $s.name }) 80
        $o.verified = [bool] ($s.state -eq 'Final' -and $s.result -is [hashtable] -and $s.result['verified'])
        $o.detail = Protect-WddText $s.detail
        # The Office Deployment Tool does not report bytes: the phase is shown, never a percentage.
        $o.progress = 'unavailable'
        # Spec 23/24: what the Office stage observed (the progress block of its status.json), shown as reported.
        $o.observed = ConvertTo-WddOfficeObserved $s.engine
        $m.office = $o
    }
    if ($snap.Contains('activation') -and $snap.activation) {
        $m.activation = [ordered]@{}
        foreach ($k in 'windows', 'office') {
            $e = $snap.activation[$k]
            if ($e) { $m.activation[$k] = [ordered]@{ action = [string] $e['action']; status = [string] $e['status']; verified = [bool] $e['verified']; message = Protect-WddText $e['message'] } }
        }
    }
    # Schema 12: the temporary deployment power mode (state and one sentence; only when the deployment uses it).
    if ($snap.Contains('power') -and $snap.power) { $m.power = [ordered]@{ status = [string] $snap.power.status; active = [bool] $snap.power.active; text = Protect-WddText $snap.power.text } }
    # Devices: the final Device Manager check, or the driver stage's own assessment while it runs.
    $devices = @()
    if ($state.ContainsKey('deviceReport') -and $state.deviceReport -is [hashtable]) { $devices = @(@($state.deviceReport['unresolved']) | Where-Object { $_ -is [hashtable] }) }
    $m.drivers.unresolvedDevices = @($devices | Select-Object -First 25 | ForEach-Object { [ordered]@{ name = Protect-WddText $_['name'] 120; kind = [string] $_['kind']; problemCode = [int] $_['problemCode']; problem = Protect-WddText $_['problem'] 120; hardwareId = Protect-WddText (@($_['hardwareIds']) | Select-Object -First 1) 200; note = Protect-WddText $_['note'] } })

    $events = @(Read-WddActivity $Paths 40)
    [array]::Reverse($events)
    $m.activity = @($events | ForEach-Object { [ordered]@{ utc = [string] $_['utc']; level = $(if ([string] $_['level'] -in 'info', 'warning', 'error') { [string] $_['level'] } else { 'info' }); source = Protect-WddText $_['source'] 32; message = Protect-WddText $_['message'] } })

    # Spec 24: one line for the whole deployment: what it is doing right now.
    $m.currentActivity = $(
        if ([string] $state.status -eq 'Completed') { [ordered]@{ code = 'finished'; text = 'The deployment has finished'; kind = 'done' } }
        elseif ($snap.Contains('finalizing') -and $snap.finalizing) { [ordered]@{ code = 'finishing'; text = 'Finishing the deployment (final checks, report and cleanup)'; kind = 'working' } }
        elseif ($snap.Contains('restart') -and $snap.restart -and [string] $snap.restart.status -in 'Announced', 'Blocked', 'Restarting') { [ordered]@{ code = 'waitingForRestart'; text = 'Waiting for a required restart'; kind = 'waiting' } }
        else {
            $cur = [string] $snap.currentStage
            $model = $(if ($cur -eq 'applications') { $m.applications } elseif ($cur -eq 'security' -and $m.Contains('security')) { $m['security'] } else { $null })
            if ($model -and $model.currentActivity) { $model.currentActivity }
            elseif ($cur -and $stage.ContainsKey($cur)) { [ordered]@{ code = $cur; text = Protect-WddText $(if ($stage[$cur].activity) { $stage[$cur].activity } else { "$($stage[$cur].name): $($stage[$cur].status)" }) 200; kind = $(if ([string] $stage[$cur].condition -eq 'waiting') { 'waiting' } else { 'working' }) } }
            else { [ordered]@{ code = 'waiting'; text = 'Waiting for the next step'; kind = 'waiting' } }
        })
    if ([string] $state.status -eq 'Completed') { $m.final = Get-WddMonitorFinal $Paths $m }
    return $m
}

<# Final results from the deployment report (whitelisted). #>
function Get-WddMonitorFinal {
    param([hashtable] $Paths, $Model)
    $r = Read-WddJson $Paths.ReportJson
    $f = [ordered]@{ overall = [string] $Model.overall; completed = @(); failed = @(); unresolvedDevices = @($Model.drivers.unresolvedDevices); followUp = @(); health = $null; files = @(); shortcutNote = '' }
    # Spec 25: the actual report files (full paths, downloadable from the page), not the desktop shortcut.
    $f.files = @(@(Get-WddReportFileList $Paths) | ForEach-Object { [ordered]@{ id = $_.id; label = $_.label; path = Protect-WddText $_.path 300; bytes = $_.bytes } })
    $f.shortcutNote = 'The "Deployment report" item on the desktop is a Windows shortcut (.lnk): it only opens the report on this computer and does not contain it. To keep or share a report, download the files below or copy them from the folders shown.'
    # Engine 2.1.0: the latest read-only health audit (current state), kept apart from the deployment's
    # own result, which is history and is never rewritten.
    $h = Read-WddJson (Join-Path $Paths.Root 'reports\health\deployment-health.json')
    if ($h -is [hashtable] -and $h['overall'] -is [hashtable]) {
        $f.health = [ordered]@{ status = [string] $h['overall']['status']; summary = Protect-WddText ([string] $h['overall']['summary']); generatedUtc = [string] $h['generatedUtc'] }
    }
    if ($r -isnot [hashtable]) { return $f }
    $f.overall = [string] $r['overall']
    $w = $r['windowsUpdate']
    if ($w -is [hashtable]) {
        $k2 = $w['installed2']
        $f.completed += "Windows Update: $([int] $w['installed']) update(s) installed$(if ($k2 -is [hashtable]) { " (drivers $([int] $k2['drivers']), optional (not drivers or previews) $([int] $k2['optional']), previews $([int] $k2['previews']))" } elseif ($null -ne $w['installedDrivers']) { " (of which drivers $([int] $w['installedDrivers']))" }); result $($w['status'])."
        foreach ($x in @($w['failedUpdates']) | Where-Object { $_ -is [hashtable] }) { $f.failed += Protect-WddText "Windows Update $((@($x['kbs']) -join ', ')) $($x['title']): failed after $($x['attempts']) attempt(s) ($($x['lastHResult']))" }
        if ($w['updateState']) { $f.completed += Protect-WddText "Windows Update state at the end: $($w['updateState']). $($w['updateStateText'])" }
    }
    $a = $r['applications']
    if ($a -is [hashtable]) {
        $pk = @(@($a['packages']) | Where-Object { $_ -is [hashtable] })
        $ok = @($pk | Where-Object { $_['status'] -in 'Succeeded', 'AlreadyInstalled' })
        $f.completed += "Applications: $($ok.Count) of $(@($pk | Where-Object { $_['status'] -ne 'SkippedByUser' }).Count) installed$(if ($a['verification'] -is [hashtable]) { " ($([int] $a['verification']['Verified']) confirmed by WinGet)" })."
        foreach ($x in @($pk | Where-Object { $_['status'] -in 'Failed', 'Unavailable' })) { $f.failed += Protect-WddText "Application $($x['name']): $($x['status']). $($x['message'])" }
    }
    $d = $r['drivers']
    if ($d -is [hashtable] -and $d.ContainsKey('status')) { $f.completed += "Hardware and drivers: $($d['status'])." }
    $f.followUp = @(@($r['remainingTasks']) | Where-Object { $_ } | Select-Object -First 30 | ForEach-Object { Protect-WddText $_ })
    return $f
}

# ------------------------------------------------------------------------------------------------
# HTTP
# ------------------------------------------------------------------------------------------------

$script:SecurityHeaders = [ordered]@{
    'Cache-Control'           = 'no-store'
    'X-Content-Type-Options'  = 'nosniff'
    'Referrer-Policy'         = 'no-referrer'
    'X-Frame-Options'         = 'DENY'
    'Cross-Origin-Resource-Policy' = 'same-origin'
    'Content-Security-Policy' = "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
}

function New-WddResponse {
    param([int] $Status, [string] $ContentType, [string] $Body, [hashtable] $Extra = @{})
    $h = [ordered]@{}
    foreach ($k in $script:SecurityHeaders.Keys) { $h[$k] = $script:SecurityHeaders[$k] }
    foreach ($k in $Extra.Keys) { $h[$k] = $Extra[$k] }
    @{ Status = $Status; ContentType = $ContentType; Body = $Body; Headers = $h }
}

<#
    Answers one request (pure: no network; the server loop and the tests call it).
    $Context: Token, Manifest, Paths, Settings.
#>
function Invoke-WddMonitorRequest {
    param([string] $Method, [string] $Path, [hashtable] $Headers, [hashtable] $Context)
    if ($Method -notin 'GET', 'HEAD') { return New-WddResponse 405 'text/plain; charset=utf-8' 'Method not allowed. This monitor is read-only.' @{ Allow = 'GET, HEAD' } }
    $p = ([string] $Path).Split('?')[0]
    # Query parameters are read from a fixed set only: stage (applications | security) and id (a report file id).
    $query = @{}
    foreach ($kv in @(if (([string] $Path).Contains('?')) { ([string] $Path).Split('?', 2)[1].Split('&') })) { $pair = $kv.Split('=', 2); if ($pair.Count -eq 2 -and $pair[0] -in 'stage', 'id') { $query[$pair[0]] = [Uri]::UnescapeDataString($pair[1]) } }
    switch ($p) {
        { $_ -in '/', '/index.html' } { return New-WddResponse 200 'text/html; charset=utf-8' $script:DashboardHtml }
        '/app.js' { return New-WddResponse 200 'application/javascript; charset=utf-8' $script:DashboardJs }
        '/app.css' { return New-WddResponse 200 'text/css; charset=utf-8' $script:DashboardCss }
        '/favicon.ico' { return New-WddResponse 204 'text/plain' '' }
        '/api/status' {
            $auth = $(if ($Headers -and $Headers.ContainsKey('Authorization')) { [string] $Headers['Authorization'] } else { '' })
            $given = $(if ($auth -match '^Bearer\s+(\S+)$') { $Matches[1] } else { '' })
            if (-not (Test-WddMonitorToken $given ([string] $Context.Token))) {
                return New-WddResponse 401 'application/json; charset=utf-8' '{"error":"unauthorized","message":"Open the full address shown in the Deployment Progress window; it ends with #t= followed by the access token."}' @{ 'WWW-Authenticate' = 'Bearer realm="deployment-monitor"' }
            }
            $model = $null
            try { $model = Get-WddMonitorStatus $Context.Manifest $Context.Paths $Context.Settings }
            catch {
                # A state file being replaced at this moment, for example: the page tries again in a few seconds.
                Write-WddLog "Monitor: status could not be built: $($_.Exception.Message)" 'WARN'
                return New-WddResponse 503 'application/json; charset=utf-8' '{"error":"unavailable","message":"The status is being updated; trying again shortly."}' @{ 'Retry-After' = '5' }
            }
            return New-WddResponse 200 'application/json; charset=utf-8' ($model | ConvertTo-Json -Depth 8 -Compress)
        }
        # Application engine 1.9.0: per-application details (fetched only while "Show details" is open)
        # and the installation report as files. Same token as the status; allowlisted fields only.
        { $_ -in '/api/applications', '/api/audit.json', '/api/audit.txt' } {
            $auth = $(if ($Headers -and $Headers.ContainsKey('Authorization')) { [string] $Headers['Authorization'] } else { '' })
            $given = $(if ($auth -match '^Bearer\s+(\S+)$') { $Matches[1] } else { '' })
            if (-not (Test-WddMonitorToken $given ([string] $Context.Token))) {
                return New-WddResponse 401 'application/json; charset=utf-8' '{"error":"unauthorized"}' @{ 'WWW-Authenticate' = 'Bearer realm="deployment-monitor"' }
            }
            # Schema 15: the security software stage (second run of the engine) has its own audit.
            $auditPaths = $Context.Paths
            if ([string] $query['stage'] -eq 'security') { $sr = Join-Path $Context.Paths.Root 'Security\Applications'; $auditPaths = @{ AppAudit = (Join-Path $sr 'audit.json'); AppAuditText = (Join-Path $sr 'audit.txt') } }
            $audit = Get-WddApplicationAudit $auditPaths
            if (-not $audit) { return New-WddResponse 404 'application/json; charset=utf-8' '{"error":"none","message":"The application engine has not written its installation report yet."}' }
            $stamp = (Get-WddNow).ToString('yyyyMMdd-HHmmss')
            switch ($p) {
                '/api/applications' { return New-WddResponse 200 'application/json; charset=utf-8' ($audit | ConvertTo-Json -Depth 10 -Compress) }
                '/api/audit.json' { return New-WddResponse 200 'application/json; charset=utf-8' ($audit | ConvertTo-Json -Depth 10) @{ 'Content-Disposition' = "attachment; filename=`"installation-report-$stamp.json`"" } }
                '/api/audit.txt' {
                    $t = Get-WddApplicationAuditText $auditPaths
                    if (-not $t) { return New-WddResponse 404 'text/plain; charset=utf-8' 'The installation report has not been written yet.' }
                    return New-WddResponse 200 'text/plain; charset=utf-8' $t @{ 'Content-Disposition' = "attachment; filename=`"installation-report-$stamp.txt`"" }
                }
            }
        }
        # Spec 25: the deployment's report files, by id from the allow-list (Get-WddReportFileList); same token.
        { $_ -in '/api/files', '/api/file' } {
            $auth = $(if ($Headers -and $Headers.ContainsKey('Authorization')) { [string] $Headers['Authorization'] } else { '' })
            $given = $(if ($auth -match '^Bearer\s+(\S+)$') { $Matches[1] } else { '' })
            if (-not (Test-WddMonitorToken $given ([string] $Context.Token))) {
                return New-WddResponse 401 'application/json; charset=utf-8' '{"error":"unauthorized"}' @{ 'WWW-Authenticate' = 'Bearer realm="deployment-monitor"' }
            }
            if ($p -eq '/api/files') { return New-WddResponse 200 'application/json; charset=utf-8' (ConvertTo-Json -InputObject @(@(Get-WddReportFileList $Context.Paths) | ForEach-Object { [ordered]@{ id = $_.id; label = $_.label; path = Protect-WddText $_.path 300; bytes = $_.bytes } }) -Depth 4 -Compress) }
            $file = Get-WddReportFile $Context.Paths ([string] $query['id'])
            if (-not $file) { return New-WddResponse 404 'application/json; charset=utf-8' '{"error":"none","message":"No such report file."}' }
            $stamp = (Get-WddNow).ToString('yyyyMMdd-HHmmss')
            $base = [IO.Path]::GetFileNameWithoutExtension($file.Name); $ext = [IO.Path]::GetExtension($file.Name)
            return New-WddResponse 200 $file.Type $file.Body @{ 'Content-Disposition' = "attachment; filename=`"$base-$stamp$ext`"" }
        }
    }
    return New-WddResponse 404 'text/plain; charset=utf-8' 'Not found.'
}

function Send-WddResponse {
    param($HttpContext, [hashtable] $Response, [bool] $Head)
    $res = $HttpContext.Response
    $res.StatusCode = $Response.Status
    $res.ContentType = $Response.ContentType
    foreach ($k in $Response.Headers.Keys) {
        # Some headers can only be set through properties (HTTP.sys); a header that cannot be set is skipped.
        try { $res.AddHeader($k, [string] $Response.Headers[$k]) } catch { Write-WddLog "Monitor: header $k not sent: $($_.Exception.Message)" 'WARN' }
    }
    $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes([string] $Response.Body)
    $res.ContentLength64 = $bytes.Length
    if (-not $Head -and $bytes.Length) { $res.OutputStream.Write($bytes, 0, $bytes.Length) }
    $res.Close()
}

<# $true once the final report has been shown for finalReportHours after completion. #>
function Test-WddMonitorExpired {
    param([hashtable] $Paths, [hashtable] $Settings)
    $s = (Read-WddDeploymentState $Paths).State
    if (-not $s -or [string] $s['status'] -ne 'Completed') { return $false }
    $done = ConvertTo-WddDate $s['completedUtc']
    return [bool] ($done -and (Get-WddNow) -ge $done.AddHours($Settings.finalReportHours))
}

<# Removes the firewall rule and the task, and tells the progress window why the monitor stopped. #>
function Stop-WddMonitor {
    param([hashtable] $Paths, [string] $Message)
    try { Remove-WddMonitorFirewall } catch { Write-WddLog "Monitor: firewall rule not removed: $($_.Exception.Message)" 'WARN' }
    $info = Read-WddJson $Paths.MonitorInfo
    if ($info -is [hashtable]) { $info.mode = 'stopped'; $info.message = $Message; $info.stoppedUtc = (Get-WddNow).ToString('o'); try { Write-WddJson $Paths.MonitorInfo $info } catch { } }
    try { Remove-WddStatusServerTask } catch { Write-WddLog "Monitor: task not removed: $($_.Exception.Message)" 'WARN' }
    Write-WddLog "Monitor stopped: $Message"
}

<#
    The server loop: one request at a time (small, read-only answers). Every 60 seconds it refreshes
    the addresses (a network that appears later) and checks whether its time is over.
    -MaxSeconds limits the run (tests).
#>
function Start-WddStatusServer {
    param([hashtable] $Manifest, [hashtable] $Paths, [hashtable] $Settings, [hashtable] $Info, [string[]] $Prefixes = @(), [int] $MaxSeconds = 0)
    $listener = New-Object System.Net.HttpListener
    if (-not $Prefixes.Count) { $Prefixes = $(if ($Settings.lanAccess) { @("http://+:$($Settings.port)/") } else { @("http://127.0.0.1:$($Settings.port)/", "http://localhost:$($Settings.port)/") }) }
    foreach ($p in $Prefixes) { $listener.Prefixes.Add($p) }
    $listener.IgnoreWriteExceptions = $true
    $listener.Start()
    Write-WddLog "Monitor $($script:MonitorVersion) listening on $($Prefixes -join ', ') (LAN access: $($Settings.lanAccess))."
    $context = @{ Token = [string] $Info.token; Manifest = $Manifest; Paths = $Paths; Settings = $Settings }
    $started = Get-Date
    $nextCheck = (Get-Date).AddSeconds(60)
    try {
        while ($true) {
            $ar = $listener.BeginGetContext($null, $null)
            $stop = $false
            while (-not $ar.AsyncWaitHandle.WaitOne(1000)) {
                if ($MaxSeconds -gt 0 -and ((Get-Date) - $started).TotalSeconds -ge $MaxSeconds) { $stop = $true; break }
                if ((Get-Date) -ge $nextCheck) {
                    $nextCheck = (Get-Date).AddSeconds(60)
                    if (Test-WddMonitorExpired $Paths $Settings) { $stop = $true; Stop-WddMonitor $Paths "The deployment finished; the final results were shown for $($Settings.finalReportHours) hour(s). The report stays on this computer."; break }
                    try { $fresh = Initialize-WddMonitorInfo $Paths $Settings -Refresh; $context.Token = [string] $fresh.token } catch { }
                }
            }
            if ($stop) { break }
            $http = $listener.EndGetContext($ar)
            try {
                $req = $http.Request
                $h = @{}
                if ($req.Headers['Authorization']) { $h['Authorization'] = [string] $req.Headers['Authorization'] }
                $r = Invoke-WddMonitorRequest $req.HttpMethod $req.Url.AbsolutePath $h $context
                Send-WddResponse $http $r ($req.HttpMethod -eq 'HEAD')
            } catch {
                Write-WddLog "Monitor: request failed: $($_.Exception.Message)" 'WARN'
                try { $http.Response.StatusCode = 500; $http.Response.Close() } catch { }
            }
        }
    } finally {
        try { $listener.Stop() } catch { }
        $listener.Close()
    }
}

# ------------------------------------------------------------------------------------------------
# The page (no data in it; everything comes from /api/status with the token)
# ------------------------------------------------------------------------------------------------

$script:DashboardHtml = @'
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="referrer" content="no-referrer">
<title>Deployment Monitor</title>
<link rel="stylesheet" href="/app.css">
<script src="/app.js" defer></script>
</head>
<body>
<header>
  <h1 id="title">Deployment Monitor</h1>
  <p id="subtitle">Windows Deployment Builder - read-only status</p>
</header>
<main>
  <section id="overall" class="card wide" aria-live="polite">
    <div class="row"><span id="badge" class="badge">Connecting</span><span id="statusText">Connecting to the deployment monitor...</span></div>
    <p id="currentActivity" class="headline" hidden></p>
    <dl class="facts">
      <dt>Computer</dt><dd id="computer">-</dd>
      <dt>Device type</dt><dd id="deviceType">-</dd>
      <dt>Deployment</dt><dd id="deployment">-</dd>
      <dt>Last activity</dt><dd id="lastActivity">-</dd>
      <dt>Last contact with the monitor</dt><dd id="lastContact">-</dd>
    </dl>
    <p id="power" class="activityText" hidden></p>
    <ul id="attention" class="attention"></ul>
    <ul id="now" class="now"></ul>
  </section>
  <section id="summaryCard" class="card wide" aria-labelledby="sum-h"><h2 id="sum-h">Summary</h2><ul id="summary" class="plain summary"></ul></section>
  <section class="card" aria-labelledby="wu-h"><h2 id="wu-h">Windows Update</h2><div id="wu"></div></section>
  <section class="card" aria-labelledby="apps-h"><h2 id="apps-h">Applications</h2><div id="apps"></div></section>
  <section id="securityCard" class="card" hidden aria-labelledby="sec-h"><h2 id="sec-h">Security software (installed last)</h2><div id="sec"></div></section>
  <section id="appDetailsCard" class="card wide" aria-labelledby="appd-h"><h2 id="appd-h">Application details (technician)</h2>
    <p class="print-only muted">Open "Show details" before printing to include the per-application table.</p>
    <div class="row"><button type="button" id="detailsBtn" aria-expanded="false" aria-controls="appDetails">Show details</button><button type="button" id="saveTxt">Save detailed log (TXT)</button><button type="button" id="saveJson">Save detailed log (JSON)</button><span id="detailsNote" class="muted"></span></div>
    <div id="appDetails" hidden></div>
  </section>
  <section class="card" aria-labelledby="drv-h"><h2 id="drv-h">Drivers and devices</h2><div id="drv"></div></section>
  <section id="officeCard" class="card" hidden aria-labelledby="off-h"><h2 id="off-h">Microsoft Office</h2><div id="off"></div></section>
  <section id="activationCard" class="card" hidden aria-labelledby="actv-h"><h2 id="actv-h">Activation</h2><div id="actv"></div></section>
  <section id="finalCard" class="card wide" hidden aria-labelledby="final-h"><h2 id="final-h">Final results</h2><div id="final"></div></section>
  <section class="card wide" aria-labelledby="act-h"><h2 id="act-h">Recent activity</h2><ol id="activity" class="activity"></ol></section>
</main>
<footer><p>Read-only. This page cannot start, stop or change anything on the computer. It refreshes every <span id="refresh">7</span> seconds.</p></footer>
</body>
</html>
'@

$script:DashboardCss = @'
:root { --bg: #f4f6f8; --card: #ffffff; --text: #1b2430; --muted: #5b6776; --line: #dde3ea; --ok: #1e7b3a; --wait: #8a6100; --bad: #b3261e; --act: #1f5fbf; --rec: #6b3fa0; }
@media (prefers-color-scheme: dark) { :root { --bg: #11161c; --card: #1a2129; --text: #e7edf3; --muted: #a3b0bf; --line: #2c3743; --ok: #5cc27a; --wait: #e0b44a; --bad: #ff8a80; --act: #7fb0ff; --rec: #c4a3f0; } }
* { box-sizing: border-box; }
body { margin: 0; font: 15px/1.45 system-ui, "Segoe UI", Roboto, sans-serif; background: var(--bg); color: var(--text); }
header, footer { padding: 16px; max-width: 1100px; margin: 0 auto; }
h1 { margin: 0; font-size: 1.5rem; }
h2 { margin: 0 0 8px; font-size: 1.1rem; }
#subtitle, footer { color: var(--muted); font-size: .9rem; }
main { display: grid; gap: 12px; grid-template-columns: repeat(auto-fit, minmax(280px, 1fr)); padding: 0 16px 16px; max-width: 1100px; margin: 0 auto; }
.card { background: var(--card); border: 1px solid var(--line); border-radius: 10px; padding: 14px; min-width: 0; overflow-wrap: anywhere; }
.wide { grid-column: 1 / -1; }
.row { display: flex; gap: 10px; align-items: center; flex-wrap: wrap; }
.badge { display: inline-block; padding: 3px 10px; border-radius: 999px; font-weight: 600; color: #fff; background: var(--muted); }
.badge.active { background: var(--act); } .badge.waiting { background: var(--wait); } .badge.recovering { background: var(--rec); }
.badge.complete { background: var(--ok); } .badge.attention { background: var(--bad); } .badge.offline { background: var(--bad); }
.facts { display: grid; grid-template-columns: max-content 1fr; gap: 4px 12px; margin: 10px 0 0; }
.facts dt { color: var(--muted); } .facts dd { margin: 0; }
.attention { margin: 10px 0 0; padding-left: 18px; color: var(--bad); }
.now { margin: 10px 0 0; padding-left: 0; list-style: none; } .now li { margin: 3px 0; } .now .stalled, .now .attention { color: var(--bad); font-weight: 600; } .now .done { opacity: .75; }
.kv { display: grid; grid-template-columns: max-content 1fr; gap: 2px 12px; margin: 8px 0 0; }
.kv span:nth-child(odd) { color: var(--muted); }
.activityText { margin: 0; }
.error { color: var(--bad); }
.activity { list-style: none; margin: 0; padding: 0; }
.activity li { padding: 6px 0; border-top: 1px solid var(--line); display: grid; grid-template-columns: max-content 1fr; gap: 10px; }
.activity li:first-child { border-top: 0; }
.activity time { color: var(--muted); font-variant-numeric: tabular-nums; }
.activity .warning { color: var(--wait); } .activity .error { color: var(--bad); }
ul.plain { margin: 6px 0 0; padding-left: 18px; }
button { font: inherit; padding: 6px 12px; border-radius: 8px; border: 1px solid var(--line); background: var(--card); color: var(--text); cursor: pointer; }
button:hover { border-color: var(--act); }
.muted { color: var(--muted); font-size: .9rem; }
.headline { margin: 0 0 4px; font-weight: 600; }
#appDetails { margin-top: 10px; }
details.pkg { border-top: 1px solid var(--line); padding: 6px 0; }
details.pkg summary { cursor: pointer; }
details.pkg .kv { font-size: .92rem; }
.mono { font-family: ui-monospace, Consolas, monospace; font-size: .85rem; overflow-wrap: anywhere; }
ol.timeline { list-style: none; margin: 8px 0 0; padding: 0; font-size: .9rem; }
ol.timeline li { display: grid; grid-template-columns: max-content 1fr; gap: 10px; padding: 2px 0; }
ol.timeline time { color: var(--muted); font-variant-numeric: tabular-nums; }
.num, .kv span:nth-child(even) { font-variant-numeric: tabular-nums; }
.nowrap { white-space: nowrap; }
.print-only { display: none; }
.tablewrap { overflow-x: auto; margin-top: 8px; }
table.pkgs { width: 100%; border-collapse: collapse; table-layout: fixed; font-size: .85rem; }
table.pkgs th, table.pkgs td { border-top: 1px solid var(--line); padding: 4px 6px; text-align: left; vertical-align: top; overflow-wrap: anywhere; word-break: break-word; }
table.pkgs th { color: var(--muted); font-weight: 600; }
table.pkgs td.num, table.pkgs th.num { white-space: nowrap; text-align: right; }
table.pkgs col.c-name { width: 17%; } table.pkgs col.c-id { width: 20%; } table.pkgs col.c-ver { width: 12%; } table.pkgs col.c-size { width: 8%; }
table.pkgs col.c-hash { width: 9%; } table.pkgs col.c-state { width: 14%; } table.pkgs col.c-time { width: 8%; } table.pkgs col.c-try { width: 5%; } table.pkgs col.c-wait { width: 7%; }
ul.files li { margin: 4px 0; } ul.files .mono { display: block; }
.downloads { margin: 6px 0 0; padding-left: 18px; }
@media print {
  @page { margin: 12mm; }
  :root { --bg: #fff; --card: #fff; --text: #000; --muted: #444; --line: #bbb; }
  body { font-size: 10pt; background: #fff; color: #000; }
  header, footer { padding: 0 0 6px; max-width: none; }
  main { display: block; padding: 0; max-width: none; }
  .card { border: 0; border-top: 1px solid #999; border-radius: 0; padding: 6px 0; margin: 0 0 6px; page-break-inside: auto; break-inside: auto; }
  #overall, #summaryCard, #wu, #apps { break-inside: avoid; }
  h2 { break-after: avoid; page-break-after: avoid; font-size: 11pt; }
  button, #detailsNote, .now .done { display: none !important; }
  .print-only { display: block; }
  details.pkg { display: none; }
  .tablewrap { overflow: visible; }
  table.pkgs { font-size: 7.5pt; }
  table.pkgs thead { display: table-header-group; }
  table.pkgs tr { break-inside: avoid; page-break-inside: avoid; }
  .activity li { break-inside: avoid; }
  .badge { color: #000; background: none !important; border: 1px solid #000; }
  a[href]::after { content: ""; }
}
'@

$script:DashboardJs = @'
(function () {
  'use strict';
  var KEY = 'wdbMonitorToken';
  var token = '';
  var timer = null;
  var refresh = 7;
  var lastOk = null;
  try {
    var m = /(?:^#|&)t=([A-Za-z0-9_-]{43})(?:&|$)/.exec(window.location.hash);
    if (m) { token = m[1]; sessionStorage.setItem(KEY, token); history.replaceState(null, '', window.location.pathname); }
    else { token = sessionStorage.getItem(KEY) || ''; }
  } catch (e) { token = token || ''; }

  function $(id) { return document.getElementById(id); }
  function clear(node) { while (node.firstChild) { node.removeChild(node.firstChild); } }
  function el(tag, cls, text) { var n = document.createElement(tag); if (cls) { n.className = cls; } if (text !== undefined && text !== null) { n.textContent = String(text); } return n; }
  function when(iso) { if (!iso) { return 'unknown'; } var d = new Date(iso); if (isNaN(d.getTime())) { return 'unknown'; } var s = Math.round((Date.now() - d.getTime()) / 1000); var ago = s < 60 ? 'just now' : s < 7200 ? Math.round(s / 60) + ' min ago' : Math.round(s / 3600) + ' h ago'; return d.toLocaleTimeString() + ' (' + ago + ')'; }
  function kv(parent, pairs) { var g = el('div', 'kv'); pairs.forEach(function (p) { if (p[1] === null || p[1] === undefined || p[1] === '') { return; } g.appendChild(el('span', null, p[0])); g.appendChild(el('span', null, p[1])); }); parent.appendChild(g); }
  function text(parent, t, cls) { if (t) { parent.appendChild(el('p', cls || 'activityText', t)); } }
  var LABEL = { active: 'Active', waiting: 'Waiting', recovering: 'Recovering', complete: 'Complete', attention: 'Attention required', offline: 'Monitor unreachable' };

  function badge(status, extra) { var b = $('badge'); b.className = 'badge ' + status; b.textContent = LABEL[status] || status; if (extra) { $('statusText').textContent = extra; } }

  // Applications and (schema 15) the security software installed last: the same engine, the same view.
  function renderApps(ap, a) {
    // Engine 1.9.0: the plain summary first ("Installing applications - 80 of 160").
    var hb = a.breakdown;
    if (hb && hb.total) {
      var open = (hb.pending || 0) + (hb.installing || 0) + (hb.waitingDependency || 0);
      var pos = Math.min(hb.total, hb.total - open + (hb.installing ? 1 : 0));
      ap.appendChild(el('p', 'headline', (a.current ? 'Installing applications - ' : 'Applications - ') + pos + ' of ' + hb.total));
      kv(ap, [['Current application', a.current || ''], ['Status', a.current ? 'Installing' : ''], ['Verified', hb.installed], ['Failed', hb.failed], ['Waiting', (hb.pending || 0) + (hb.waitingDependency || 0)]]);
    }
    if (a.current) { text(ap, 'Installing ' + a.current + (a.currentStartedUtc ? ' since ' + when(a.currentStartedUtc) : '') + ' - progress unavailable'); }
    text(ap, a.activity);
    var b = a.breakdown;
    if (b) {
      kv(ap, [['Selected', a.selected], ['Installed (verified)', b.installed], ['Installing', b.installing], ['Pending', b.pending], ['Waiting for another stage', b.waitingDependency],
              ['After a restart', b.pendingRestart], ['Installed, not verified yet', b.unverified], ['Skipped', b.skipped], ['Failed', b.failed], ['Need a person', b.needsPerson],
              ['Not attempted (runtime limit)', b.notAttempted ? b.notAttempted : ''],
              ['Engine last checked in', a.heartbeatUtc ? when(a.heartbeatUtc) : '']]);
    } else {
      kv(ap, [['Selected', a.selected], ['Installed', a.installed], ['Remaining', a.remaining], ['Failed', a.failed], ['Need a person', a.needsPerson]]);
    }
    var pl = a.pipeline;
    if (pl && (pl.downloaded || pl.downloading || pl.fromCache || pl.online)) {
      kv(ap, [['Downloads', pl.downloading + ' running, ' + pl.downloaded + ' verified and waiting' + (pl.downloadedBytes ? ' (' + (pl.downloadedBytes / 1048576).toFixed(0) + ' MB)' : '')],
              ['Remaining download size', pl.remainingDownloadBytes === null ? 'unknown (WinGet reports sizes only while downloading)' : (pl.remainingDownloadBytes / 1048576).toFixed(0) + ' MB'],
              ['Installed with the verified download / downloaded by WinGet', pl.fromCache + ' / ' + pl.online],
              ['Downloads paused', pl.downloadBlocked || '']]);
    }
    var rt = a.runtime;
    if (rt && rt.limitMinutes) {
      kv(ap, [['Runtime used', Math.round(rt.usedMinutes) + ' of ' + Math.round(rt.limitMinutes) + ' min of active work' + (rt.deadlineReached ? ' - limit reached' : '')]]);
    }
    if (a.currentActivity) { text(ap, 'Now: ' + a.currentActivity.text, 'headline ' + a.currentActivity.kind); }
    if (a.activeDownloads && a.activeDownloads.length) {
      ap.appendChild(el('p', 'activityText', 'Downloading now (apart from the installation):'));
      var dl = el('ul', 'downloads'); a.activeDownloads.forEach(function (x) { dl.appendChild(el('li', null, x.name + ' (' + x.packageIdentifier + ')' + (x.startedUtc ? ' since ' + when(x.startedUtc) : ''))); }); ap.appendChild(dl);
    }
    if (a.prefetch) { kv(ap, [['Prefetching', a.prefetch.text + (a.prefetch.downloadedAhead !== null && a.prefetch.downloadedAhead !== undefined ? '; ' + a.prefetch.downloadedAhead + ' verified download(s) ready for the next installations' : '')]]); }
    if (a.lastError) { text(ap, a.lastError, 'error'); }
  }

  function n0(v) { return (v === null || v === undefined) ? 0 : v; }
  // Spec 25: the important results first, in a few lines (also the first thing on a printout).
  function renderSummary(s) {
    var ul = $('summary'); clear(ul);
    var add = function (t) { if (t) { ul.appendChild(el('li', null, t)); } };
    add('Deployment: ' + (s.overall || s.status) + (s.currentActivity ? ' - ' + s.currentActivity.text : ''));
    if (s.windowsUpdate) { var w = s.windowsUpdate; add('Windows Update: ' + n0(w.installed) + ' installed (drivers ' + n0(w.installedDrivers) + ', optional ' + n0(w.installedOptional) + ', previews ' + n0(w.installedPreviews) + '), ' + n0(w.failed) + ' failed'); }
    [['Applications', s.applications], ['Security software', s.security]].forEach(function (p) {
      var a = p[1]; if (!a) { return; } var b = a.breakdown || {};
      add(p[0] + ': ' + n0(b.installed) + ' of ' + n0(b.total || a.selected) + ' verified, ' + n0(b.failed) + ' failed, ' + n0(b.needsPerson) + ' need a person, ' + n0(b.notAttempted) + ' not attempted' + (a.runtime && a.runtime.limitMinutes ? '; ' + Math.round(a.runtime.usedMinutes) + ' of ' + Math.round(a.runtime.limitMinutes) + ' min active runtime' : ''));
    });
    if (s.office) { add('Microsoft Office: ' + (s.office.state === 'Final' ? (s.office.verified ? 'installed and verified' : 'not verified') : (s.office.phase || s.office.state))); }
    if (s.final && s.final.health) { add('Current health: ' + s.final.health.status); }
  }

  function render(s) {
    refresh = s.refreshSeconds || 7; $('refresh').textContent = refresh;
    $('title').textContent = 'Deployment Monitor - ' + (s.computerName || '');
    document.title = (LABEL[s.status] || s.status) + ' - ' + (s.computerName || 'Deployment');
    badge(s.status, s.statusText || '');
    $('computer').textContent = s.computerName || '-';
    $('deviceType').textContent = ({ desktop: 'Desktop', laptop: 'Laptop', tablet: 'Tablet / 2-in-1' })[s.deviceType] || '-';
    $('deployment').textContent = s.deploymentId || '-';
    $('lastActivity').textContent = when(s.lastActivityUtc);
    var at = $('attention'); clear(at); (s.attention || []).forEach(function (a) { at.appendChild(el('li', null, a)); });
    var nw = $('now'); clear(nw);
    (s.now || []).forEach(function (n) {
      var mark = ({ working: '\u25B6 ', waiting: '\u23F8 ', stalled: '\u26A0 STALLED ', attention: '\u26A0 ', done: '\u2713 ' })[n.kind] || '';
      var t = n.atUtc ? new Date(n.atUtc) : null;
      var mins = n.sinceUtc ? Math.max(0, Math.round((Date.now() - new Date(n.sinceUtc).getTime()) / 60000)) : null;
      nw.appendChild(el('li', n.kind, (t && !isNaN(t.getTime()) ? t.toLocaleTimeString() + '  ' : '') + mark + n.text + (mins !== null && n.kind !== 'done' ? '  (for ' + mins + ' min)' : '')));
    });
    var pw = $('power'); pw.hidden = !s.power; pw.textContent = s.power ? s.power.text : '';
    var ca = $('currentActivity'); ca.hidden = !s.currentActivity; ca.className = 'headline ' + (s.currentActivity ? s.currentActivity.kind : ''); ca.textContent = s.currentActivity ? 'Now: ' + s.currentActivity.text : '';
    renderSummary(s);

    var wu = $('wu'); clear(wu);
    if (s.windowsUpdate) {
      var w = s.windowsUpdate;
      text(wu, w.activity);
      kv(wu, [['Current update', w.current || ''], ['Attempt', w.attempt ? (w.attempt + ' of ' + (w.maxAttempts || '?')) : ''],
              ['Found by the WDB search', w.ledger ? w.ledger.discovered : (w.discovered !== null && w.discovered !== undefined ? w.discovered : '')],
              ['Installed', w.installed], ['Of these: drivers', w.installedDrivers !== null && w.installedDrivers !== undefined ? w.installedDrivers : ''],
              ['Of these: optional updates (not drivers, not previews)', w.installedOptional !== null && w.installedOptional !== undefined ? w.installedOptional : ''],
              ['Of these: preview updates', w.installedPreviews !== null && w.installedPreviews !== undefined ? w.installedPreviews : ''],
              ['Superseded / installed by Windows itself', w.ledger && w.ledger.superseded !== null ? (w.ledger.superseded + ' / ' + w.ledger.alreadySatisfied) : ''],
              ['Excluded by policy', w.ledger ? w.ledger.excludedTotal : ''], ['Still applicable, not installed', w.ledger ? w.ledger.remaining : ''],
              ['Failed', w.failed], ['Need a person', w.needsPerson], ['Restart required', w.rebootRequired ? 'Yes' : 'No'],
              ['Download progress', w.phase === 'Downloading' ? 'progress unavailable' : '']]);
      if (w.lastError) { text(wu, 'Most recent error: ' + w.lastError, 'error'); }
    } else { text(wu, 'Not part of this deployment.'); }

    var ap = $('apps'); clear(ap);
    if (s.applications) { renderApps(ap, s.applications); } else { text(ap, 'Not part of this deployment.'); }
    var sc = $('sec'); clear(sc); $('securityCard').hidden = !s.security;
    if (s.security) { renderApps(sc, s.security); }

    var off = $('off'); clear(off); $('officeCard').hidden = !s.office;
    if (s.office) {
      var o = s.office;
      text(off, o.activity);
      kv(off, [['Edition', o.product], ['Phase', o.phase], ['Verified', o.state === 'Final' ? (o.verified ? 'Yes' : 'No') : ''], ['Download progress', o.phase === 'Downloading' && !o.observed ? 'progress unavailable' : '']]);
      var ob = o.observed;
      if (ob) {
        kv(off, [['Office stage', ob.stage], ['Downloaded', ob.downloadedBytes === null ? 'not available' : mb(ob.downloadedBytes)],
                 ['Expected download size', ob.expectedBytes === null ? 'not available' : mb(ob.expectedBytes)],
                 ['Remaining', ob.downloadedBytes !== null && ob.expectedBytes !== null ? mb(Math.max(0, ob.expectedBytes - ob.downloadedBytes)) : 'not available'],
                 ['Last observed activity', ob.lastActivityUtc ? when(ob.lastActivityUtc) : ''], ['Last log line', ob.lastLogLine], ['Waiting for', ob.waitingReason], ['Verification', ob.verification]]);
      }
      if (o.state === 'Final' && o.detail) { text(off, o.detail); }
      if (o.lastError) { text(off, 'Most recent error: ' + o.lastError, 'error'); }
    }
    var av = $('actv'); clear(av); $('activationCard').hidden = !s.activation;
    if (s.activation) {
      [['Windows', s.activation.windows], ['Office', s.activation.office]].forEach(function (p) {
        if (p[1]) { kv(av, [[p[0], p[1].status + (p[1].verified ? ' (verified)' : '')]]); text(av, p[1].message); }
      });
    }

    var dv = $('drv'); clear(dv);
    if (s.drivers) {
      var d = s.drivers;
      text(dv, d.activity);
      kv(dv, [['Installed', d.installed], ['Failed or skipped', d.failedOrSkipped], ['Restart pending', d.restartPending === undefined ? '' : (d.restartPending ? 'Yes' : 'No')],
              ['Unresolved devices', (d.unresolvedDevices || []).length]]);
      if ((d.unresolvedDevices || []).length) {
        var ul = el('ul', 'plain');
        d.unresolvedDevices.forEach(function (x) { ul.appendChild(el('li', null, x.name + ' (' + (x.problemCode ? 'code ' + x.problemCode + ': ' : '') + x.problem + ')' + (x.hardwareId ? ' [' + x.hardwareId + ']' : '') + '. ' + x.note)); });
        dv.appendChild(ul);
      }
    }

    var fc = $('finalCard'), f = $('final'); clear(f);
    if (s.final) {
      fc.hidden = false;
      text(f, 'Deployment result (recorded when the deployment finished; never rewritten): ' + s.final.overall);
      if (s.final.health) {
        text(f, 'Current health (latest read-only audit, ' + when(s.final.health.generatedUtc) + '): ' + s.final.health.status + '. ' + s.final.health.summary);
      } else {
        text(f, 'Current health: no audit yet. On the computer: Deployment recovery > 9, or DeploymentHealth.ps1 -Mode Verify.');
      }
      if (s.final.files && s.final.files.length) {
        f.appendChild(el('h3', null, 'Report files on this computer'));
        text(f, s.final.shortcutNote, 'muted');
        var fl = el('ul', 'plain files');
        s.final.files.forEach(function (x) {
          var li = el('li'); li.appendChild(el('span', null, x.label + ' (' + mb(x.bytes) + ') '));
          var b = el('button', null, 'Download'); b.type = 'button'; b.addEventListener('click', function () { save('/api/file?id=' + encodeURIComponent(x.id), x.id.replace(/^reports\//, '')); }); li.appendChild(b);
          li.appendChild(el('span', 'mono', x.path)); fl.appendChild(li);
        });
        f.appendChild(fl);
      }
      [['Completed', s.final.completed], ['Failed', s.final.failed], ['Technician follow-up', s.final.followUp]].forEach(function (g) {
        if (!g[1] || !g[1].length) { return; }
        f.appendChild(el('h3', null, g[0]));
        var list = el('ul', 'plain'); g[1].forEach(function (t) { list.appendChild(el('li', null, t)); }); f.appendChild(list);
      });
    } else { fc.hidden = true; }

    var act = $('activity'); clear(act);
    (s.activity || []).forEach(function (e) { var li = el('li'); li.appendChild(el('time', null, when(e.utc))); li.appendChild(el('span', e.level, e.message)); act.appendChild(li); });
    if (!(s.activity || []).length) { act.appendChild(el('li', null, 'No activity recorded yet.')); }
  }

  // Engine 1.9.0: per-application details (loaded only while open) and the installation report as files.
  var detailsOpen = false;
  function authGet(path, onok, onerr) {
    if (!token) { onerr('No access token.'); return; }
    var x = new XMLHttpRequest();
    x.open('GET', path, true);
    x.setRequestHeader('Authorization', 'Bearer ' + token);
    x.timeout = 20000;
    x.onload = function () { if (x.status === 200) { onok(x); } else { onerr(x.status === 404 ? 'The application engine has not written its installation report yet.' : 'The monitor answered ' + x.status + '.'); } };
    x.onerror = x.ontimeout = function () { onerr('The computer did not answer.'); };
    x.send();
  }
  function mb(n) { return (n === null || n === undefined) ? '' : (n / 1048576).toFixed(1) + ' MB'; }
  function secs(n) { return (n === null || n === undefined) ? '' : Math.round(n) + ' s'; }
  function renderDetails(a) {
    var box = $('appDetails');
    var keep = {};
    Array.prototype.forEach.call(box.querySelectorAll('details[open]'), function (d) { keep[d.getAttribute('data-key')] = true; });
    clear(box);
    var v = a.engine && a.engine.verification;
    text(box, 'Application engine ' + (a.engine ? a.engine.version : '?') + (v ? ' - ' + v.message : ' - release verification not recorded'), 'muted');
    box.appendChild(pkgTable(a.packages || []));
    (a.packages || []).forEach(function (p, i) {
      var d = el('details', 'pkg'); d.setAttribute('data-key', p.key); if (keep[p.key]) { d.open = true; }
      d.appendChild(el('summary', null, (i + 1) + '. ' + p.name + ' - ' + p.phase));
      var dl = p.download || {}; var sg = dl.signature;
      kv(d, [['Publisher', p.publisher], ['Package', p.source + ' ' + p.packageIdentifier], ['Requested version', p.planned ? p.planned.version : ''], ['Resolved version', p.resolvedVersion],
             ['Status', p.phase + (p.verification ? ' (verification: ' + p.verification + ')' : '')],
             ['Installer URL', dl.recorded ? (dl.installerUrl || 'not stated in the manifest') : 'not recorded: WinGet downloads it during the installation and checks its hash'],
             ['Downloaded file', dl.fileName], ['Cache file', dl.cacheFile], ['Size', mb(dl.bytes)], ['Expected SHA-256', dl.expectedSha256], ['Actual SHA-256', dl.actualSha256], ['Hash check', dl.hashStatus],
             ['Publisher signature', sg ? sg.status + (sg.signer ? ' (' + sg.signer + ')' : '') : ''],
             ['Installation method', p.installMethod === 'cache' ? 'winget install with the verified download' : (p.installMethod ? 'winget install (WinGet downloaded the installer)' : '')],
             ['Download time', secs(dl.seconds)], ['Installation time', p.install ? secs(p.install.seconds) : ''], ['Waiting for', p.waitingReason],
             ['Result', (p.exitCode ? 'code ' + p.exitCode + '. ' : '') + (p.message || '')], ['Attempts', p.attempts || '']]);
      if (p.events && p.events.length) {
        var ol = el('ol', 'timeline');
        p.events.forEach(function (e) { var li = el('li'); var t = new Date(e.atUtc); li.appendChild(el('time', null, isNaN(t.getTime()) ? '' : t.toLocaleTimeString())); li.appendChild(el('span', null, e.text)); ol.appendChild(li); });
        d.appendChild(ol);
      }
      box.appendChild(d);
    });
  }
  // Spec 24/25: one row per application (prints within the page width; long IDs wrap).
  function elapsed(p) {
    if (p.install && p.install.seconds !== null && p.install.seconds !== undefined) { return secs(p.install.seconds); }
    if (p.phase === 'Installing' && p.install && p.install.startedUtc) { var t = new Date(p.install.startedUtc); if (!isNaN(t.getTime())) { return Math.max(0, Math.round((Date.now() - t.getTime()) / 1000)) + ' s'; } }
    return '';
  }
  function pkgTable(list) {
    var wrap = el('div', 'tablewrap'); var t = el('table', 'pkgs');
    var cg = el('colgroup'); ['c-name', 'c-id', 'c-ver', 'c-size', 'c-hash', 'c-state', 'c-time', 'c-try', 'c-wait'].forEach(function (c) { var col = el('col', c); cg.appendChild(col); }); t.appendChild(cg);
    var th = el('thead'); var hr = el('tr');
    [['Application', ''], ['WinGet ID / source', ''], ['Requested / resolved', ''], ['Size', 'num'], ['Hash', ''], ['State / outcome', ''], ['Time', 'num'], ['Tries', 'num'], ['Waiting for', '']].forEach(function (h) { hr.appendChild(el('th', h[1], h[0])); });
    th.appendChild(hr); t.appendChild(th);
    var tb = el('tbody');
    list.forEach(function (p) {
      var dl = p.download || {}; var tr = el('tr');
      [[p.name, ''], [p.packageIdentifier + ' (' + p.source + ')' + (dl.fileName ? ' - ' + dl.fileName : ''), 'mono'],
       [(p.planned ? p.planned.version : '') + ' / ' + (p.resolvedVersion || '-'), ''], [mb(dl.bytes), 'num'], [dl.hashStatus || (dl.recorded ? '' : 'by WinGet'), ''],
       [p.phase + (p.exitCode ? ' (code ' + p.exitCode + ')' : ''), ''], [elapsed(p), 'num'], [p.attempts ? String(p.attempts) : '', 'num'], [p.waitingReason || '', '']].forEach(function (c) { tr.appendChild(el('td', c[1], c[0])); });
      tb.appendChild(tr);
    });
    t.appendChild(tb); wrap.appendChild(t); return wrap;
  }
  var lastStatus = null;
  function loadDetails() {
    authGet('/api/applications', function (x) {
      try { renderDetails(JSON.parse(x.responseText)); $('detailsNote').textContent = ''; } catch (e) { $('detailsNote').textContent = 'The details could not be read.'; return; }
      if (lastStatus && lastStatus.security) {
        authGet('/api/applications?stage=security', function (y) {
          try { var a = JSON.parse(y.responseText); var box = $('appDetails'); box.appendChild(el('h3', null, 'Security software (installed last)')); box.appendChild(pkgTable(a.packages || [])); } catch (e) { }
        }, function () { });
      }
    }, function (m) { $('detailsNote').textContent = m; });
  }
  function save(path, fallback) {
    authGet(path, function (x) {
      var m = /filename="([^"]+)"/.exec(x.getResponseHeader('Content-Disposition') || '');
      var url = URL.createObjectURL(new Blob([x.responseText], { type: x.getResponseHeader('Content-Type') || 'text/plain' }));
      var a = document.createElement('a'); a.href = url; a.download = m ? m[1] : fallback; document.body.appendChild(a); a.click();
      setTimeout(function () { URL.revokeObjectURL(url); a.parentNode.removeChild(a); }, 1000);
    }, function (m) { $('detailsNote').textContent = m; });
  }
  function wire() {
    $('detailsBtn').addEventListener('click', function () {
      detailsOpen = !detailsOpen;
      $('appDetails').hidden = !detailsOpen;
      this.setAttribute('aria-expanded', String(detailsOpen));
      this.textContent = detailsOpen ? 'Hide details' : 'Show details';
      if (detailsOpen) { loadDetails(); }
    });
    $('saveTxt').addEventListener('click', function () { save('/api/audit.txt', 'installation-report.txt'); });
    $('saveJson').addEventListener('click', function () { save('/api/audit.json', 'installation-report.json'); });
  }

  function schedule() { if (timer) { clearTimeout(timer); } timer = setTimeout(poll, refresh * 1000); }

  function poll() {
    if (!token) { badge('attention', 'No access token. Open the full address shown in the Deployment Progress window on the computer (it ends with #t=...).'); return; }
    var xhr = new XMLHttpRequest();
    xhr.open('GET', '/api/status', true);
    xhr.setRequestHeader('Authorization', 'Bearer ' + token);
    xhr.timeout = 10000;
    xhr.onload = function () {
      if (xhr.status === 200) {
        try { lastOk = new Date(); $('lastContact').textContent = lastOk.toLocaleTimeString(); lastStatus = JSON.parse(xhr.responseText); render(lastStatus); } catch (e) { badge('offline', 'The answer could not be read; trying again.'); }
        if (detailsOpen) { loadDetails(); }
      } else if (xhr.status === 401) {
        try { sessionStorage.removeItem(KEY); } catch (e) { }
        token = ''; badge('attention', 'The access token was not accepted. Open the full address shown in the Deployment Progress window again.'); return;
      } else { badge('offline', 'The monitor answered ' + xhr.status + '; trying again.'); }
      schedule();
    };
    xhr.onerror = xhr.ontimeout = function () {
      badge('offline', 'The computer did not answer' + (lastOk ? ' since ' + lastOk.toLocaleTimeString() : '') + '. It may be restarting; trying again.');
      schedule();
    };
    xhr.send();
  }
  document.addEventListener('DOMContentLoaded', function () { wire(); poll(); });
}());
'@

# ------------------------------------------------------------------------------------------------
# Main
# ------------------------------------------------------------------------------------------------

if ($script:MonMain) {
    $package = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
    $manifest = Read-WddManifest (Join-Path $package 'deployment-manifest.json')
    $paths = Get-WddPaths $manifest.dataRoot
    foreach ($d in $paths.Deployment, $paths.Logs, $paths.StateDir) { if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null } }
    $script:WddLogFile = Join-Path $paths.Logs 'monitor.log'
    $settings = Get-WddMonitorSettings $manifest
    if (-not $settings.enabled) { Write-Output 'The deployment monitor is not enabled in this package.'; exit 0 }
    if (Test-WddMonitorExpired $paths $settings) { Stop-WddMonitor $paths 'The deployment finished; the final results were already shown. The report stays on this computer.'; exit 0 }
    try {
        $info = Initialize-WddMonitorInfo $paths $settings
        Start-WddStatusServer $manifest $paths $settings $info
    } catch {
        $msg = "The monitor could not start: $($_.Exception.Message) The deployment continues; the progress window still shows the status."
        Write-WddLog $msg 'ERROR'
        $info = Read-WddJson $paths.MonitorInfo
        if ($info -is [hashtable]) { $info.mode = 'error'; $info.message = $msg; try { Write-WddJson $paths.MonitorInfo $info } catch { } }
        exit 1
    }
    exit 0
}
