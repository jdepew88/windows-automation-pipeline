#Requires -Version 5.1
<#
    Scenario tests for the read-only deployment monitor (DeploymentStatusServer.ps1), loaded from the
    REAL generated package, against the simulated computer of the deployment scenarios
    (ProvisioningSim.ps1): authorization, the whitelisted and sanitized status model, read-only
    methods, LAN access and its firewall rule (simulated), partially written files, the final
    report and the end of the monitor. One scenario starts the real HTTP server on 127.0.0.1 (a
    random free port) in a separate process for a few seconds and talks to it over HTTP.

    Nothing here adds a firewall rule, registers a task or listens on anything but 127.0.0.1.

    Run: powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests\powershell\Monitor.Tests.ps1 -Fixture <dir>
#>
param([Parameter(Mandatory = $true)] [string] $Fixture)

$ErrorActionPreference = 'Stop'
$pkgScripts = Join-Path $Fixture 'usb\WindowsDeployment\scripts'
$serverScript = Join-Path $pkgScripts 'monitor\DeploymentStatusServer.ps1'
. (Join-Path $pkgScripts 'common\DeploymentCommon.ps1')
. (Join-Path $pkgScripts 'bootstrap\Stage-Deployment.ps1')
. (Join-Path $pkgScripts 'bootstrap\Initialize-Deployment.ps1')
. (Join-Path $pkgScripts 'finalization\Complete-Deployment.ps1')
. (Join-Path $pkgScripts 'orchestrator\DeploymentOrchestrator.ps1')
. (Join-Path $pkgScripts 'orchestrator\Show-DeploymentStatus.ps1')
. $serverScript -Mode Library
$ErrorActionPreference = 'Stop'
Set-StrictMode -Off

$script:Failures = 0
$script:Passed = 0
$script:MutexName = "Global\WDD-Test-$([guid]::NewGuid().ToString('N'))"
$usb = Join-Path $Fixture 'usb'
$pkgRoot = Join-Path $usb 'WindowsDeployment'
$manifestPath = Join-Path $pkgRoot 'deployment-manifest.json'
. (Join-Path $PSScriptRoot 'ProvisioningSim.ps1')
. (Join-Path $PSScriptRoot 'HealthSim.ps1')

# The monitor's own system adapters: nothing touches the firewall, the network or the task scheduler.
function Set-WddMonitorFirewall { param([int] $Port) $script:FirewallAdds += $Port }
function Remove-WddMonitorFirewall { $script:FirewallRemoves++ }
function Remove-WddStatusServerTask { $script:ServerTaskRemoved = $true }
function Get-WddLanAddresses { @($script:SimAddresses) }
function Get-WddNetworkCategories { @($script:SimCategories) }

$script:Token = 'Tk0' + ('x' * 40)
function Reset-MonitorSim {
    $script:FirewallAdds = @(); $script:FirewallRemoves = 0; $script:ServerTaskRemoved = $false
    $script:SimAddresses = @('192.168.1.100'); $script:SimCategories = @('Private')
}
function Get-Context { @{ Token = $script:Token; Manifest = $script:Manifest; Paths = $script:Paths; Settings = (Get-WddMonitorSettings $script:Manifest) } }
function Get-Api { param([hashtable] $Headers = @{ Authorization = "Bearer $($script:Token)" }) Invoke-WddMonitorRequest 'GET' '/api/status' $Headers (Get-Context) }

Write-Output "Deployment monitor scenarios (fixture $Fixture)"

Test-Scenario 'unauthenticated or wrong-token requests get no deployment data' {
    Reset-MonitorSim
    Initialize-Embedded | Out-Null
    foreach ($h in @(@{}, @{ Authorization = 'Bearer ' }, @{ Authorization = "Bearer $('Tk1' + ('x' * 40))" }, @{ Authorization = "Bearer $($script:Token)x" }, @{ Authorization = $script:Token }, @{ Authorization = "Basic $($script:Token)" })) {
        $r = Get-Api $h
        Assert-Equal $r.Status 401 "refused: $($h['Authorization'])"
        Assert-True ($r.Body -notmatch [regex]::Escape($script:Manifest.packageId) -and $r.Body -notmatch 'computerName') 'no data in the refusal'
        Assert-Equal $r.Headers['WWW-Authenticate'] 'Bearer realm="deployment-monitor"' 'challenge'
    }
    # A token in the query string is never accepted (it would end up in logs and referrers).
    Assert-Equal (Invoke-WddMonitorRequest 'GET' "/api/status?t=$($script:Token)" @{} (Get-Context)).Status 401 'query token refused'
    Assert-True (Test-WddMonitorToken $script:Token $script:Token) 'the right token is accepted'
    Assert-True (-not (Test-WddMonitorToken '' $script:Token)) 'empty token refused'
}

Test-Scenario 'authorized: a whitelisted, sanitized model; no credentials, keys or tokens; no invented progress' {
    Reset-MonitorSim
    Initialize-Embedded | Out-Null
    Add-WddActivity $script:Paths 'Test entry: password=Hunter2! and key: SuperSecretKey and product key VK7JG-NPHTM-C97JM-9MPGT-3V66T' 'warning'
    Write-WddJson (Join-Path $script:Paths.Root 'Network\wifi-result.json') @{ status = 'Added'; profileName = 'HomeWiFi'; message = 'Added.'; keyMaterial = 'WifiPassw0rd!' }
    Set-EngineStatus 'applications' 'Installing' 'Spotify' 3 10
    $r = Get-Api
    Assert-Equal $r.Status 200 'authorized'
    Assert-Equal $r.ContentType 'application/json; charset=utf-8' 'JSON'
    foreach ($secret in 'Hunter2', 'SuperSecretKey', 'VK7JG-NPHTM', 'WifiPassw0rd', $script:Token, 'keyMaterial', 'HomeWiFi') { Assert-True ($r.Body -notmatch [regex]::Escape($secret)) "never in the answer: $secret" }
    Assert-True ($r.Body -match '\[hidden\]' -and $r.Body -match '\[product key hidden\]') 'masked'
    $m = $r.Body | ConvertFrom-Json
    Assert-Equal (($m.PSObject.Properties.Name | Sort-Object) -join ',') 'activity,applications,attention,completedUtc,computerName,currentActivity,deploymentId,deviceType,drivers,final,format,lastActivityUtc,now,overall,power,refreshSeconds,restartPending,serverTimeUtc,startedUtc,status,statusText,version,windowsUpdate' 'top-level fields are the whitelist'
    # Schema 12: the temporary power mode, as state and one sentence only (no plan GUID, no record).
    Assert-Equal (($m.power.PSObject.Properties.Name | Sort-Object) -join ',') 'active,status,text' 'power fields are the whitelist'
    Assert-True ($m.power.active -and $m.power.text -match '^Deployment power mode active .* automatic sleep temporarily disabled\.$') "power: $($m.power.text)"
    Assert-True ((Invoke-WddMonitorRequest 'GET' '/app.js' @{} (Get-Context)).Body -match "\`$\('power'\)") 'the page shows it'
    Assert-Equal $m.deploymentId $script:Manifest.packageId 'deployment id'
    Assert-Equal $m.refreshSeconds 7 'refresh every 7 seconds'
    Assert-Equal $m.applications.current 'Spotify' 'application being installed'
    # Orchestrator 1.4.0: the NOW lines (same as the progress window): whitelisted fields, one line per activity.
    Assert-Equal ((@($m.now)[0].PSObject.Properties.Name | Sort-Object) -join ',') 'atUtc,kind,sinceUtc,text' 'now fields are the whitelist'
    Assert-True (@($m.now | Where-Object { $_.text -like 'WinGet - Installing application * Spotify*' }).Count -eq 1) "the installing application: $((@($m.now) | ForEach-Object { $_.text }) -join ' | ')"
    Assert-True (@($m.now | Where-Object { $_.text -like 'Windows Update - *' -or $_.text -like 'Windows - *' }).Count -ge 1) 'Windows Update has its own line'
    Assert-Equal $m.applications.progress 'unavailable' 'no invented progress'
    Assert-True ($null -eq $m.applications.percent -and $null -eq $m.applications.bytesPerSecond) 'no invented percentage or speed'
    Assert-Equal $m.windowsUpdate.progress 'unavailable' 'no invented update progress'
    Assert-True ($m.status -in 'active', 'waiting', 'recovering', 'attention') "status: $($m.status)"
    Assert-True (@($m.activity).Count -ge 1 -and $m.activity[0].message -like 'Test entry*') 'newest activity first'
}

Test-Scenario 'read-only: other methods 405, unknown paths 404, strict security headers, no cross-origin access' {
    Reset-MonitorSim
    Initialize-Embedded | Out-Null
    foreach ($verb in 'POST', 'PUT', 'DELETE', 'PATCH', 'OPTIONS') {
        $r = Invoke-WddMonitorRequest $verb '/api/status' @{ Authorization = "Bearer $($script:Token)" } (Get-Context)
        Assert-Equal $r.Status 405 "$verb refused"
        Assert-Equal $r.Headers['Allow'] 'GET, HEAD' 'Allow header'
    }
    foreach ($p in '/api', '/api/restart', '/../state/monitor.json', '/C:/Windows/win.ini', '/scripts/monitor/DeploymentStatusServer.ps1') {
        Assert-Equal (Invoke-WddMonitorRequest 'GET' $p @{ Authorization = "Bearer $($script:Token)" } (Get-Context)).Status 404 "no file access: $p"
    }
    foreach ($p in '/', '/app.js', '/app.css', '/api/status') {
        $r = Invoke-WddMonitorRequest 'GET' $p @{ Authorization = "Bearer $($script:Token)" } (Get-Context)
        Assert-True ($r.Headers['Content-Security-Policy'] -match "default-src 'none'" -and $r.Headers['Content-Security-Policy'] -match "frame-ancestors 'none'") "CSP on $p"
        Assert-Equal $r.Headers['Cache-Control'] 'no-store' "no caching of $p"
        Assert-True (-not $r.Headers.Contains('Access-Control-Allow-Origin')) "no CORS on $p"
    }
    $page = (Invoke-WddMonitorRequest 'GET' '/' @{} (Get-Context)).Body
    Assert-True ($page -notmatch '<script>' -and $page -notmatch 'style=') 'no inline script or style (CSP)'
    Assert-True ($page -notmatch [regex]::Escape($script:Manifest.packageId)) 'the page itself carries no data'
    $js = (Invoke-WddMonitorRequest 'GET' '/app.js' @{} (Get-Context)).Body
    Assert-True ($js -match 'textContent' -and $js -notmatch 'innerHTML') 'data is written as text, never as HTML'
    Assert-True ($js -match 'refresh \* 1000' -and $js -match "Authorization', 'Bearer '") 'polls with the token in a header'
}

Test-Scenario 'LAN access: firewall rule for this port only, LAN address listed, token kept; localhost-only adds no rule; Public network and no network explained' {
    Reset-MonitorSim
    Initialize-Embedded | Out-Null
    $lan = @{ enabled = $true; port = 8765; lanAccess = $true; refreshSeconds = 7; finalReportHours = 24 }
    $i1 = Initialize-WddMonitorInfo $script:Paths $lan
    Assert-Equal ($script:FirewallAdds -join ',') '8765' 'one rule for the port'
    Assert-Equal ($i1.urls -join ' ') 'http://192.168.1.100:8765 http://127.0.0.1:8765' 'addresses'
    Assert-True ($i1.token -match '^[A-Za-z0-9_-]{43}$') 'random 256-bit token'
    $i2 = Initialize-WddMonitorInfo $script:Paths $lan -Refresh
    Assert-Equal $i2.token $i1.token 'token kept across restarts of the monitor'
    Assert-Equal ($script:FirewallAdds -join ',') '8765' 'a refresh does not recreate the rule'
    $script:SimCategories = @('Public')
    $i3 = Initialize-WddMonitorInfo $script:Paths $lan -Refresh
    Assert-True ($i3.message -like 'This network is set to Public*Private network*') "public network: $($i3.message)"
    $script:SimAddresses = @()
    $i4 = Initialize-WddMonitorInfo $script:Paths $lan -Refresh
    Assert-True ($i4.message -like 'No network connection yet*The deployment continues normally.') 'no network'
    Assert-Equal ($i4.urls -join ' ') 'http://127.0.0.1:8765' 'this computer only'
    Reset-MonitorSim
    Remove-Item -LiteralPath $script:Paths.MonitorInfo
    $local = Initialize-WddMonitorInfo $script:Paths (Get-WddMonitorSettings $script:Manifest)
    Assert-Equal $script:FirewallAdds.Count 0 'no firewall rule without LAN access'
    Assert-Equal $local.firewall 'NotNeeded' 'recorded'
    Assert-Equal ($local.urls -join ' ') 'http://127.0.0.1:8765' 'localhost only'
    $s = Get-WddMonitorSettings @{ monitor = @{ enabled = $true; port = 80; refreshSeconds = 0; finalReportHours = 1000 } }
    Assert-Equal "$($s.port) $($s.refreshSeconds) $($s.finalReportHours) $($s.lanAccess)" '1024 2 168 False' 'settings are clamped; LAN access off unless enabled'
}

Test-Scenario 'schema 12: the access link expires after 7 days and can be revoked; a new one is issued, the old one is refused' {
    Reset-MonitorSim
    Initialize-Embedded | Out-Null
    $lan = @{ enabled = $true; port = 8765; lanAccess = $true; refreshSeconds = 7; finalReportHours = 24 }
    if (Test-Path -LiteralPath $script:Paths.MonitorInfo) { Remove-Item -LiteralPath $script:Paths.MonitorInfo }
    $i1 = Initialize-WddMonitorInfo $script:Paths $lan
    $parse = { param($t) [datetime]::Parse([string] $t, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind) }
    Assert-Equal ([int] [Math]::Round(((& $parse $i1.tokenExpiresUtc) - (& $parse $i1.tokenIssuedUtc)).TotalHours)) 168 'the link is valid for 7 days'
    Assert-Equal $i1.access 'read-only' 'recorded as read-only access'
    # Expired: a refresh issues a new token.
    $info = Read-WddJson $script:Paths.MonitorInfo
    $info.tokenExpiresUtc = (Get-WddNow).AddMinutes(-1).ToString('o')
    Write-WddJson $script:Paths.MonitorInfo $info
    $i2 = Initialize-WddMonitorInfo $script:Paths $lan -Refresh
    Assert-True ($i2.token -match '^[A-Za-z0-9_-]{43}$' -and $i2.token -ne $i1.token) 'a new token after expiry'
    # Revoked (what DeploymentRecovery.ps1 -Action RevokeMonitorAccess writes): a new token, the old one refused.
    $info = Read-WddJson $script:Paths.MonitorInfo
    $info.token = ''
    Write-WddJson $script:Paths.MonitorInfo $info
    $i3 = Initialize-WddMonitorInfo $script:Paths $lan -Refresh
    Assert-True ($i3.token -match '^[A-Za-z0-9_-]{43}$' -and $i3.token -ne $i2.token) 'a new token after revocation'
    $ctx = @{ Token = $i3.token; Manifest = $script:Manifest; Paths = $script:Paths; Settings = (Get-WddMonitorSettings $script:Manifest) }
    Assert-Equal (Invoke-WddMonitorRequest 'GET' '/api/status' @{ Authorization = "Bearer $($i2.token)" } $ctx).Status 401 'the revoked link is refused'
    Assert-Equal (Invoke-WddMonitorRequest 'GET' '/api/status' @{ Authorization = "Bearer $($i3.token)" } $ctx).Status 200 'the new link works'
    $recovery = Get-Content -Raw -LiteralPath (Join-Path $pkgScripts 'recovery\DeploymentRecovery.ps1')
    Assert-True ($recovery.Contains("'RevokeMonitorAccess' {") -and $recovery.Contains("`$info.token = ''")) 'the recovery tool revokes the link'
    Remove-Item -LiteralPath $script:Paths.MonitorInfo
}

Test-Scenario 'partially written or damaged files: the monitor keeps answering' {
    Reset-MonitorSim
    Initialize-Embedded | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $script:Paths.Root 'Updates') -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $script:Paths.Root 'Updates\status.json'), '{"phase":"Downl')
    [IO.File]::AppendAllText($script:Paths.Activity, '{"utc":"2026-')
    $r = Get-Api
    Assert-Equal $r.Status 200 'half-written engine status'
    Set-Content -LiteralPath $script:Paths.State -Value '{ broken'
    Set-Content -LiteralPath "$($script:Paths.State).bak" -Value '{ broken'
    $r = Get-Api
    Assert-Equal $r.Status 200 'damaged state'
    $m = $r.Body | ConvertFrom-Json
    Assert-Equal $m.status 'attention' 'reported as needing attention'
    Assert-True ($m.statusText -like '*damaged*') 'said so'
    # Any other failure while the model is built (a file replaced at that moment): a temporary 503.
    function Get-WddMonitorStatus { throw 'simulated read while a file is replaced' }
    $r = Get-Api
    Assert-Equal $r.Status 503 'temporary 503, not a crash'
    Assert-Equal $r.Headers['Retry-After'] '5' 'retry hint'
    Assert-True ($r.Body -notmatch 'simulated') 'no internal error text in the answer'
}

Test-Scenario 'after the deployment: final results (read-only), then the monitor removes its firewall rule and task and stops' {
    Reset-MonitorSim
    Initialize-Embedded | Out-Null
    Set-EngineResult 'windowsUpdate' 'Succeeded'
    Set-EngineResult 'applications' 'CompletedWithFailures' @{ packages = @(@{ name = 'Spotify'; packageIdentifier = 'Spotify.Spotify'; source = 'winget'; status = 'Failed'; attempts = 3; exitCode = '0x8A150006'; message = 'The installer reported a failure.' }, @{ name = 'Git'; packageIdentifier = 'Git.Git'; source = 'winget'; status = 'Succeeded'; detection = 'Installed'; attempts = 1; exitCode = '0x00000000'; message = 'Installed.' }) }
    $script:SimDevices = @(@{ name = 'Unknown device'; class = ''; problemCode = 28; hardwareIds = @('ACPI\VEN_INT&DEV_33A1') })
    Invoke-WddMonitor $script:Paths | Out-Null
    $m = (Get-Api).Body | ConvertFrom-Json
    Assert-Equal $m.status 'complete' 'complete'
    Assert-Equal $m.final.overall 'CompletedWithFailures' 'final overall'
    Assert-True (@($m.final.failed) -match '^Application Spotify: Failed').Count 'failed operations listed'
    Assert-True (@($m.final.completed) -match '^Applications: 1 of 2 installed \(1 confirmed by WinGet\)').Count 'completed operations listed'
    Assert-Equal @($m.final.unresolvedDevices).Count 1 'unresolved device'
    Assert-Equal $m.final.unresolvedDevices[0].hardwareId 'ACPI\VEN_INT&DEV_33A1' 'hardware ID'
    Assert-True (@($m.final.followUp).Count -ge 1) 'technician follow-up'
    Assert-Equal $m.final.health.status 'NeedsAttention' 'the audit run at the end of the deployment is shown as the current health'
    # Engine 2.1.0: the latest read-only health audit is the current state, shown apart from the
    # deployment's own result (history, never rewritten).
    Write-WddJson (Join-Path $script:Paths.Root 'reports\health\deployment-health.json') ([ordered]@{ generatedUtc = '2026-11-27T12:00:00Z'; overall = [ordered]@{ status = 'Ready'; summary = '41 of 41 check(s) verified'; title = 'Ready' } })
    $m = (Get-Api).Body | ConvertFrom-Json
    Assert-Equal "$($m.final.overall) $($m.final.health.status) $($m.final.health.generatedUtc)" 'CompletedWithFailures Ready 2026-11-27T12:00:00Z' 'history and current health side by side'
    $settings = Get-WddMonitorSettings $script:Manifest
    $script:SimNow = $script:SimNow.AddHours(1)
    Assert-True (-not (Test-WddMonitorExpired $script:Paths $settings)) 'still shown after 1 hour'
    $script:SimNow = $script:SimNow.AddHours(24)
    Assert-True (Test-WddMonitorExpired $script:Paths $settings) 'ends after finalReportHours'
    Write-WddJson $script:Paths.MonitorInfo @{ port = 8765; token = $script:Token; mode = 'serving'; urls = @() }
    Stop-WddMonitor $script:Paths 'The deployment finished.'
    Assert-Equal $script:FirewallRemoves 1 'firewall rule removed'
    Assert-True $script:ServerTaskRemoved 'task removed'
    Assert-Equal (Read-WddJson $script:Paths.MonitorInfo).mode 'stopped' 'the progress window is told'
}

Test-Scenario 'engine 1.9.0: application details and the installation report: token required, allowlisted fields only, secrets masked, files offered as downloads' {
    Reset-MonitorSim
    $h = @{ Authorization = "Bearer $($script:Token)" }
    # Before the engine has written its report.
    Assert-Equal (Invoke-WddMonitorRequest 'GET' '/api/applications' $h (Get-Context)).Status 404 'nothing yet'
    New-Item -ItemType Directory -Path (Split-Path -Parent $script:Paths.AppAudit) -Force | Out-Null
    $audit = [ordered]@{
        format = 'windows-deployment-builder/application-audit'; schemaVersion = 1; generatedUtc = '2026-11-30T12:00:00Z'
        engine = @{ version = '1.9.0'; verification = @{ status = 'Verified'; message = 'Application engine 1.9.0 verified'; releaseTag = 'app-engine-1.9.0'; keyFingerprint = 'SHA256:x' } }
        summary = @{ total = 2; installedAndVerified = 1; installing = 1; failed = 0; attention = 0; notAttempted = 0; skipped = 0; waiting = 0; current = 'Mozilla Firefox' }
        packages = @(
            @{ key = 'winget:mozilla.firefox'; name = 'Mozilla Firefox'; publisher = 'Mozilla'; packageIdentifier = 'Mozilla.Firefox'; source = 'winget'; phase = 'Installing'; status = 'Installing'
               planned = @{ version = 'latest'; scope = ''; method = 'winget' }; message = 'Wi-Fi password=hunter2 used'; secretField = 'MUST-NOT-APPEAR'
               download = @{ recorded = $true; installerUrl = 'https://user:pw@download.example.invalid/firefox.exe'; fileName = 'Firefox Setup.exe'; expectedSha256 = ('A' * 64); actualSha256 = ('A' * 64); hashStatus = 'Verified'; signature = @{ status = 'Valid'; signer = 'Mozilla Corporation' }; localPath = 'C:\Users\Alex\AppData\Local\Temp\x' }
               events = @(@{ atUtc = '2026-11-30T12:00:01Z'; text = 'Download started' }, @{ atUtc = '2026-11-30T12:00:05Z'; text = "SHA-256 verified`r`ninjected line" }) }
        )
        notes = @('planned: ...')
    }
    [IO.File]::WriteAllText($script:Paths.AppAudit, ($audit | ConvertTo-Json -Depth 10))
    [IO.File]::WriteAllText($script:Paths.AppAuditText, "Windows Deployment Builder - application installation report`r`nMessage: token=abc123`r`n")
    foreach ($p in '/api/applications', '/api/audit.json', '/api/audit.txt') {
        Assert-Equal (Invoke-WddMonitorRequest 'GET' $p @{} (Get-Context)).Status 401 "$p needs the token"
        Assert-Equal (Invoke-WddMonitorRequest 'GET' $p @{ Authorization = 'Bearer wrong' } (Get-Context)).Status 401 "$p refuses a wrong token"
    }
    $r = Invoke-WddMonitorRequest 'GET' '/api/applications' $h (Get-Context)
    Assert-Equal $r.Status 200 'details'
    Assert-True (-not ($r.Body -match 'MUST-NOT-APPEAR|secretField|localPath|hunter2|user:pw|AppData')) "only allowlisted, masked fields: $($r.Body)"
    $j = $r.Body | ConvertFrom-Json
    Assert-Equal $j.packages[0].download.installerUrl '' 'a URL with credentials is not shown'
    Assert-Equal "$($j.packages[0].download.signature.status) $($j.packages[0].download.hashStatus)" 'Valid Verified' 'evidence kept'
    Assert-Equal $j.packages[0].events[1].text 'SHA-256 verified  injected line' 'control characters removed from event text'
    $t = Invoke-WddMonitorRequest 'GET' '/api/audit.txt' $h (Get-Context)
    Assert-True ($t.Status -eq 200 -and $t.Headers['Content-Disposition'] -match '^attachment; filename="installation-report-\d{8}-\d{6}\.txt"$') 'TXT offered as a download'
    Assert-True ($t.Body -match 'token=\[hidden\]' -and $t.Body -notmatch 'abc123') 'TXT lines masked again'
    $x = Invoke-WddMonitorRequest 'GET' '/api/audit.json' $h (Get-Context)
    Assert-True ($x.Status -eq 200 -and $x.Headers['Content-Disposition'] -match '\.json"$' -and $x.Body -notmatch 'MUST-NOT-APPEAR') 'JSON offered as a download, allowlisted'
    Assert-True ((Invoke-WddMonitorRequest 'GET' '/app.js' @{} (Get-Context)).Body -match "/api/applications") 'the page loads the details on request'
    Assert-True ((Invoke-WddMonitorRequest 'GET' '/' @{} (Get-Context)).Body -match 'Save detailed log \(TXT\)') 'the page offers the report'
}

Test-Scenario 'spec 24: the current activity in words, downloads apart from the installation, the prefetch gain; the same words in the progress window' {
    Reset-MonitorSim
    Initialize-Embedded | Out-Null
    Set-EngineStatus 'applications' 'Installing' 'Mozilla Firefox' 3 10
    New-Item -ItemType Directory -Path (Split-Path -Parent $script:Paths.AppAudit) -Force | Out-Null
    $pkg = { param($n, $id, $phase, $dl) @{ key = "winget:$($id.ToLower())"; name = $n; packageIdentifier = $id; source = 'winget'; phase = $phase; status = 'Pending'; planned = @{ version = 'latest' }; download = @{ status = $dl; recorded = $false; startedUtc = '2026-12-02T10:00:00Z' }; install = @{}; events = @() } }
    $audit = [ordered]@{ format = 'windows-deployment-builder/application-audit'; schemaVersion = 1; generatedUtc = '2026-12-02T10:01:00Z'; engine = @{ version = '1.9.0' }
        summary = @{ total = 4; current = 'Mozilla Firefox' }
        packages = @((& $pkg 'Mozilla Firefox' 'Mozilla.Firefox' 'Installing' 'Verified'), (& $pkg '7-Zip' '7zip.7zip' 'Downloading' 'Downloading'), (& $pkg 'VLC media player' 'VideoLAN.VLC' 'Downloading' 'Downloading'), (& $pkg 'Notepad++' 'Notepad++.Notepad++' 'Hash verified, waiting for installation' 'Verified')) }
    [IO.File]::WriteAllText($script:Paths.AppAudit, ($audit | ConvertTo-Json -Depth 10))
    $m = (Get-Api).Body | ConvertFrom-Json
    Assert-Equal "$($m.applications.currentActivity.code)|$($m.applications.currentActivity.text)" 'installing|Installing Mozilla Firefox' 'what the stage does now'
    Assert-Equal ((@($m.applications.activeDownloads) | ForEach-Object { $_.name }) -join ',') '7-Zip,VLC media player' 'downloads apart from the installing package'
    Assert-Equal $m.applications.downloadedAhead 1 'verified downloads ready for the next installations'
    Assert-True ($m.currentActivity.text -and $m.currentActivity.kind -in 'working', 'waiting') "deployment-level activity: $($m.currentActivity.text)"
    $view = (Format-WddStatus $script:Manifest $script:Paths (Read-WddJson $script:Paths.State)).Text
    Assert-True ($view -match '  now: Installing Mozilla Firefox') 'progress window: what it does now'
    Assert-True ($view -match 'downloading now \(apart from the installation\): 7-Zip, VLC media player') 'progress window: downloads apart'
    Assert-True ($view -match 'ready: 1 verified download') 'progress window: prefetched'
    # Every engine phase in words; the server and the progress window (its copy of the mapping) agree.
    $st = { param($phase, $state = 'Running', $extra = @{}) $o = [ordered]@{ id = 'applications'; state = $state; status = $phase; current = ''; counts = [ordered]@{}; result = $null; activity = ''; waitingReason = '' }; foreach ($k in $extra.Keys) { $o[$k] = $extra[$k] }; $o }
    $dlAudit = @{ packages = @(@{ name = 'A'; phase = 'Downloading'; download = @{ status = 'Downloading' } }) }
    $verAudit = @{ packages = @(@{ name = 'B'; phase = 'Verification pending'; download = @{ status = 'Removed' } }) }
    $cases = @(
        @((& $st 'WaitingForUpdates'), $null, 'waitingForWindowsUpdate', 'Waiting for Windows Update to finish'),
        @((& $st 'Preparing'), $null, 'preparingWinGet', 'Preparing WinGet'),
        @((& $st 'WaitingForLock'), $null, 'waitingForInstallLock', 'Waiting for the installation lock'),
        @((& $st 'WaitingForRetry'), $null, 'retrying', 'retrying a temporary failure'),
        @((& $st 'RebootDeferred'), $null, 'waitingForRestart', 'required restart'),
        @((& $st 'WaitingForNetwork'), $null, 'waitingForNetwork', 'network connection'),
        @((& $st 'Installing'), $dlAudit, 'downloading', 'Downloading installers \(1 running'),
        @((& $st 'Installing'), $verAudit, 'verifyingInstalled', 'Verifying installed applications'),
        @((& $st '' 'Pending' @{ waitingReason = 'Installs after the main deployment has finished.' }), $null, 'notStarted', 'after the main deployment'),
        @((& $st 'Succeeded' 'Final' @{ result = @{ counts = @{ requiresInteraction = 2 } } }), $null, 'waitingForPerson', '2 application\(s\) need a person'),
        @((& $st 'Succeeded' 'Final' @{ result = @{ counts = @{ requiresInteraction = 0 } } }), $null, 'finished', '^Finished$')
    )
    foreach ($c in $cases) {
        $a = Get-WddApplicationActivity $c[0] $c[1]
        Assert-Equal $a.code $c[2] "code for $($c[0].status)/$($c[0].state)"
        Assert-True ($a.text -match $c[3]) "text for $($c[0].status): $($a.text)"
        Assert-Equal (Get-WddShowAppActivity $c[0] $c[1]) $a.text "the progress window says the same for $($c[0].status)/$($c[0].state)"
    }
}

Test-Scenario 'spec 23/24: the Office stage progress is shown as observed; missing sizes stay "not available", never a percentage' {
    Assert-True ($null -eq (ConvertTo-WddOfficeObserved @{ phase = 'Installing' })) 'nothing observed: nothing shown'
    $o = ConvertTo-WddOfficeObserved @{ phase = 'Downloading'; progress = @{ stage = 'Downloading'; downloadedBytes = 734003200; expectedBytes = $null; lastActivityUtc = '2026-12-02T10:00:00Z'; lastLogLine = 'GET https://officecdn.example.invalid/x.cab?sig=SECRET1 password=hunter2'; waitingReason = ''; verification = 'Pending'; percent = 55 } }
    Assert-Equal "$($o.stage) $($o.downloadedBytes)" 'Downloading 734003200' 'stage and bytes as reported'
    Assert-True ($null -eq $o.expectedBytes) 'unknown size stays unknown'
    Assert-True ($o.lastLogLine -notmatch 'SECRET1|hunter2') "log line cleaned: $($o.lastLogLine)"
    Assert-True (-not $o.Contains('percent')) 'no percentage passed through'
    $js = (Invoke-WddMonitorRequest 'GET' '/app.js' @{} (Get-Context)).Body
    Assert-True ($js -match "'not available'" -and $js -match 'Last observed activity') 'the page shows "not available" for missing sizes'
}

Test-Scenario 'spec 25: the real report files are listed with full paths and offered as downloads (allow-list, token, masked); the desktop item is explained as a shortcut' {
    Reset-MonitorSim
    Initialize-Embedded | Out-Null
    Set-EngineResult 'windowsUpdate' 'Succeeded'
    Set-EngineResult 'applications' 'Succeeded' @{ packages = @(@{ name = 'Git'; packageIdentifier = 'Git.Git'; source = 'winget'; status = 'Succeeded'; detection = 'Installed'; attempts = 1; exitCode = '0x00000000'; message = 'Installed.' }) }
    Invoke-WddMonitor $script:Paths | Out-Null
    [IO.File]::WriteAllText($script:Paths.AppAuditText, "Application report`r`nURL https://x.example.invalid/a.exe?token=abc123`r`n")
    New-Item -ItemType Directory -Path (Join-Path $script:Paths.Root 'Updates') -Force | Out-Null
    $h = @{ Authorization = "Bearer $($script:Token)" }
    $m = (Get-Api).Body | ConvertFrom-Json
    $ids = @($m.final.files | ForEach-Object { $_.id })
    foreach ($want in 'deployment-report.txt', 'deployment-report.json', 'applications-audit.txt', 'windows-update-result.json') { Assert-True ($ids -contains $want) "listed: $want ($($ids -join ', '))" }
    $rp = [string] @($m.final.files | Where-Object { $_.id -eq 'deployment-report.txt' })[0].path
    Assert-True ($rp -like '*\reports\deployment-report.txt') "full path shown: $rp"
    Assert-True ($m.final.shortcutNote -match 'shortcut \(\.lnk\)') 'the desktop item is explained'
    foreach ($p in '/api/files', '/api/file?id=deployment-report.txt') { Assert-Equal (Invoke-WddMonitorRequest 'GET' $p @{} (Get-Context)).Status 401 "$p needs the token" }
    $r = Invoke-WddMonitorRequest 'GET' '/api/file?id=deployment-report.txt' $h (Get-Context)
    Assert-True ($r.Status -eq 200 -and $r.Headers['Content-Disposition'] -match '^attachment; filename="deployment-report-\d{8}-\d{6}\.txt"$' -and $r.Body -match 'Windows Deployment Builder') "the real report as a download: $($r.Headers['Content-Disposition'])"
    $r = Invoke-WddMonitorRequest 'GET' '/api/file?id=applications-audit.txt' $h (Get-Context)
    Assert-True ($r.Status -eq 200 -and $r.Body -match 'token=\[hidden\]' -and $r.Body -notmatch 'abc123') 'lines masked again'
    $j = Invoke-WddMonitorRequest 'GET' '/api/file?id=deployment-report.json' $h (Get-Context)
    Assert-True ($j.Status -eq 200 -and $j.ContentType -like 'application/json*' -and ($j.Body | ConvertFrom-Json)) 'the JSON report stays valid JSON'
    foreach ($bad in '..%5C..%5Cstate%5Cmonitor.json', 'C:%5CWindows%5Cwin.ini', 'state/monitor.json', 'reports/../state/monitor.json', '%5C%5Cserver%5Cshare%5Cx.txt', 'monitor.json') {
        Assert-Equal (Invoke-WddMonitorRequest 'GET' "/api/file?id=$bad" $h (Get-Context)).Status 404 "not on the allow-list: $bad"
    }
    $list = (Invoke-WddMonitorRequest 'GET' '/api/files' $h (Get-Context)).Body | ConvertFrom-Json
    Assert-True (@($list).Count -ge 3 -and -not (@($list | Where-Object { $_.path -match 'monitor\.json|\\state\\' }).Count)) 'the list never offers state or token files'
    $view = (Format-WddStatus $script:Manifest $script:Paths (Read-WddJson $script:Paths.State)).Text
    Assert-True ($view -match 'REPORT FILES \(the "Deployment report" item on the desktop is only a shortcut' -and $view -match 'Deployment report \(text\): .*deployment-report\.txt') 'progress window lists the files'
    $page = (Invoke-WddMonitorRequest 'GET' '/' @{} (Get-Context)).Body
    $css = (Invoke-WddMonitorRequest 'GET' '/app.css' @{} (Get-Context)).Body
    Assert-True ($page -match 'id="summaryCard"' -and $page.IndexOf('summaryCard') -lt $page.IndexOf('appDetailsCard')) 'concise summary before the technician details'
    Assert-True ($css -match '@media print' -and $css -match 'table-layout: fixed' -and $css -match 'display: table-header-group' -and $css -match 'overflow-wrap: anywhere') 'print layout: fixed tables, repeated headers, long IDs wrap'
}

Test-Scenario 'schema 15: the security software stage (installed last) is shown like the applications, with its own details and audit' {
    Reset-MonitorSim
    Initialize-Embedded | Out-Null
    $sec = [ordered]@{ id = 'security'; name = 'Security software (installed last)'; state = 'Pending'; status = ''; current = ''; counts = [ordered]@{}; result = $null; activity = ''; waitingReason = 'Installs after the main deployment has finished.'; condition = 'waiting'; lastActivityUtc = $null; lastError = ''; lastErrorUtc = $null; reboots = 0; stale = $false; total = $null; done = $null }
    $a = ConvertTo-WddApplicationsModel $sec (Join-Path $script:Paths.Root 'Security\Applications\audit.json')
    Assert-Equal "$($a.currentActivity.code)|$($a.currentActivity.text)" 'notStarted|Installs after the main deployment has finished.' 'waiting text of the security stage'
    $h = @{ Authorization = "Bearer $($script:Token)" }
    Assert-Equal (Invoke-WddMonitorRequest 'GET' '/api/applications?stage=security' $h (Get-Context)).Status 404 'no security audit yet'
    $dir = Join-Path $script:Paths.Root 'Security\Applications'
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $audit = [ordered]@{ format = 'windows-deployment-builder/application-audit'; schemaVersion = 1; generatedUtc = '2026-12-02T12:00:00Z'; engine = @{ version = '1.9.0' }; summary = @{ total = 1 }
                         packages = @(@{ key = 'winget:malwarebytes.malwarebytes'; name = 'Malwarebytes'; packageIdentifier = 'Malwarebytes.Malwarebytes'; source = 'winget'; phase = 'Installed and verified'; status = 'Succeeded'; planned = @{ version = 'latest' }; download = @{}; install = @{}; events = @() }) }
    [IO.File]::WriteAllText((Join-Path $dir 'audit.json'), ($audit | ConvertTo-Json -Depth 10))
    $r = Invoke-WddMonitorRequest 'GET' '/api/applications?stage=security' $h (Get-Context)
    Assert-True ($r.Status -eq 200 -and ($r.Body | ConvertFrom-Json).packages[0].name -eq 'Malwarebytes') 'security details from its own audit'
    Assert-True ((Invoke-WddMonitorRequest 'GET' '/api/applications' $h (Get-Context)).Body -notmatch 'Malwarebytes') 'kept apart from the main applications'
    Assert-True ((Invoke-WddMonitorRequest 'GET' '/api/applications?stage=..%5C..%5Cstate' $h (Get-Context)).Body -notmatch 'Malwarebytes') 'any other stage value means the main applications'
    $js = (Invoke-WddMonitorRequest 'GET' '/app.js' @{} (Get-Context)).Body
    Assert-True ($js -match "renderApps\(sc, s\.security\)" -and $js -match 'stage=security') 'the page renders the security stage and its details'
}

Test-Scenario 'real HTTP on 127.0.0.1: serves the page, refuses without the token, answers with it, read-only, then stops' {
    Reset-MonitorSim
    Initialize-Embedded | Out-Null
    $probe = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
    $probe.Start(); $port = $probe.LocalEndpoint.Port; $probe.Stop()
    $harness = Join-Path $script:Tmp 'serve.ps1'
    Set-Content -LiteralPath $harness -Encoding UTF8 -Value @'
param([string] $ServerScript, [string] $ManifestPath, [string] $DataRoot, [int] $Port, [string] $Token)
. $ServerScript -Mode Library
$m = Read-WddManifest $ManifestPath
$paths = Get-WddPaths $DataRoot
$settings = Get-WddMonitorSettings $m
$settings.port = $Port
Start-WddStatusServer $m $paths $settings @{ token = $Token } -Prefixes @("http://127.0.0.1:$Port/") -MaxSeconds 40
'@
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $proc = Start-Process -FilePath $ps -ArgumentList @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', "`"$harness`"", '-ServerScript', "`"$serverScript`"", '-ManifestPath', "`"$(Join-Path $script:Paths.Package 'deployment-manifest.json')`"", '-DataRoot', "`"$($script:Paths.Root)`"", '-Port', $port, '-Token', $script:Token) -WindowStyle Hidden -PassThru
    try {
        $base = "http://127.0.0.1:$port"
        $page = $null
        for ($i = 0; $i -lt 60 -and -not $page; $i++) { try { $page = Invoke-WebRequest -Uri "$base/" -UseBasicParsing -TimeoutSec 2 } catch { Start-Sleep -Milliseconds 500 } }
        Assert-True $page 'the server answers'
        Assert-Equal $page.StatusCode 200 'page'
        Assert-True ($page.Headers['Content-Security-Policy'] -match "default-src 'none'") 'CSP over HTTP'
        Assert-True (-not $page.Headers['Access-Control-Allow-Origin']) 'no CORS over HTTP'
        $code = 0
        try { Invoke-WebRequest -Uri "$base/api/status" -UseBasicParsing -TimeoutSec 5 | Out-Null } catch { $code = [int] $_.Exception.Response.StatusCode }
        Assert-Equal $code 401 'no token, no data'
        $ok = Invoke-WebRequest -Uri "$base/api/status" -Headers @{ Authorization = "Bearer $($script:Token)" } -UseBasicParsing -TimeoutSec 15
        Assert-Equal $ok.StatusCode 200 'with the token'
        Assert-Equal ($ok.Content | ConvertFrom-Json).deploymentId $script:Manifest.packageId 'status over HTTP'
        $code = 0
        try { Invoke-WebRequest -Uri "$base/api/status" -Method Post -Body '{}' -Headers @{ Authorization = "Bearer $($script:Token)" } -UseBasicParsing -TimeoutSec 5 | Out-Null } catch { $code = [int] $_.Exception.Response.StatusCode }
        Assert-Equal $code 405 'read-only over HTTP'
    } finally {
        if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue }
    }
}

Write-Output "$($script:Passed) passed, $($script:Failures) failed"
if ($script:Failures -gt 0) { exit 1 }
exit 0
