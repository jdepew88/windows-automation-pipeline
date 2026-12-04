#Requires -Version 5.1
<#
.SYNOPSIS
    Windows Deployment Builder - display scaling after the graphics drivers (schema 13).

.DESCRIPTION
    Dot-sourced by Complete-Deployment.ps1 (functions only). Runs once at the end of the deployment,
    after Windows Update, the driver stage and their restarts, as SYSTEM:

      1. Reads every active display (WMI root\wmi): the native resolution (the EDID preferred mode,
         WmiMonitorListedSupportedSourceModes) and the physical size (WmiMonitorBasicDisplayParams).
         The graphics adapters (Win32_VideoController) show whether a display driver is installed.
      2. Works out a value per display with the manifest's rules (display.resolutionRules and
         display.densityRules, the same rules the website shows), or the fixed value.
      3. One display, or displays that all get the same value above 100%: sets it for the deployment user with
         Windows' documented custom scaling (HKCU\Control Panel\Desktop: LogPixels = 96 x percent /
         100, Win8DpiScaling = 1). It takes effect at the next sign-in (only while that user is signed in: a hive is never loaded); Settings > Display then
         offers "Turn off custom scaling and sign out" to return to Windows' per-display choice.
         100% switches nothing on (Windows' standard). Displays that need different values keep Windows' own per-display recommendation
         (custom scaling would force one value on all of them), and so does a display that does not
         report its native resolution, or a computer still using the basic display driver.
      4. Writes <dataRoot>\reports\display-scaling.json and returns the summary for the report.

    Post-deployment 5 (1.1.0): runs after the graphics readiness check (Get-WddDeviceReadiness in
    Complete-Deployment.ps1, passed as -Graphics). While Windows still uses the Microsoft Basic Display
    Adapter the step is Deferred with the reason (nothing is written; the resolution of the generic
    driver is not the display's own). The result also says what was requested, what is set now
    (actual, read back), whether a sign-out is still needed and whether it is verified, plus the
    current and the monitor's recommended (EDID preferred) mode when they are reported. It is
    idempotent: the finalization calls it again and a value already set is AlreadySet. The profile's
    fixed value (the owner default is 125%) is used as it is; no other value is substituted.

    The resolution is never changed. Nothing is undocumented: no per-monitor DpiValue keys.
    Every access to Windows goes through Get-WdscDisplays, Get-WdscVideoControllers and
    Invoke-WdscUserRegistry, so the tests replace exactly those; with WDB_NO_SYSTEM_CHANGES set they
    refuse to touch the real computer.
#>
Set-StrictMode -Version 2.0

$script:WdscVersion = '1.1.0'
$script:WdscSteps = @(100, 125, 150, 175, 200, 225, 250, 300)
$script:WdscDefaultResolutionRules = @(
    @{ maxShortSide = 800; percent = 100 }, @{ maxShortSide = 1200; percent = 125 }, @{ maxShortSide = 1600; percent = 125 },
    @{ maxShortSide = 2160; percent = 150 }, @{ maxShortSide = $null; percent = 200 })
$script:WdscDefaultDensityRules = @{ lowDensityBelowPpi = 105; small1080pFromPpi = 160; small1440pFromPpi = 180; small4kFromPpi = 200 }

# ------------------------------------------------------------------------------------------------
# Adapters (the ONLY places that touch the computer; replaced by the tests)
# ------------------------------------------------------------------------------------------------

<# Active displays: @( @{ id; name; width; height; widthCm; heightCm } ). Native = the EDID preferred mode. #>
function Get-WdscDisplays {
    if ($env:WDB_NO_SYSTEM_CHANGES) { throw 'Reading the displays refused: WDB_NO_SYSTEM_CHANGES is set (test run).' }
    $basic = @(Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorBasicDisplayParams -ErrorAction Stop)
    $modes = @(Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorListedSupportedSourceModes -ErrorAction SilentlyContinue)
    $ids = @(Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorID -ErrorAction SilentlyContinue)
    $list = @()
    foreach ($b in $basic) {
        if (-not $b.Active) { continue }
        $inst = [string] $b.InstanceName
        $m = @($modes | Where-Object { [string] $_.InstanceName -eq $inst } | Select-Object -First 1)
        $w = 0; $h = 0
        if ($m.Count -and $m[0].MonitorSourceModes) {
            $all = @($m[0].MonitorSourceModes)
            $i = [int] $m[0].PreferredMonitorSourceModeIndex
            if ($i -ge 0 -and $i -lt $all.Count) { $w = [int] $all[$i].HorizontalActivePixels; $h = [int] $all[$i].VerticalActivePixels }
        }
        $id = @($ids | Where-Object { [string] $_.InstanceName -eq $inst } | Select-Object -First 1)
        $name = ''
        if ($id.Count -and $id[0].UserFriendlyName) { $name = (-join (@($id[0].UserFriendlyName) | Where-Object { $_ -gt 0 } | ForEach-Object { [char] $_ })).Trim() }
        $list += , @{ id = $inst; name = $name; width = $w; height = $h; widthCm = [int] $b.MaxHorizontalImageSize; heightCm = [int] $b.MaxVerticalImageSize }
    }
    return , $list
}

<# Graphics adapters: @( @{ name; pnpId; basic } ). basic = the Microsoft Basic Display Adapter (no vendor driver). #>
function Get-WdscVideoControllers {
    if ($env:WDB_NO_SYSTEM_CHANGES) { throw 'Reading the graphics adapters refused: WDB_NO_SYSTEM_CHANGES is set (test run).' }
    $list = @()
    foreach ($v in @(Get-CimInstance -ClassName Win32_VideoController -ErrorAction Stop)) {
        $pnp = [string] $v.PNPDeviceID
        $list += , @{ name = [string] $v.Name; pnpId = $pnp; basic = ($pnp -like 'ROOT\BASICDISPLAY*' -or [string] $v.Name -eq 'Microsoft Basic Display Adapter') }
    }
    return , $list
}

<#
    The deployment user's HKCU\Control Panel\Desktop, only while that user is signed in (their hive is
    loaded at HKEY_USERS\<SID>). Get returns @{ LogPixels; Win8DpiScaling } ($null when absent); Set
    writes both DWORDs. Review fix: a hive that is not loaded is never loaded from NTUSER.DAT (a
    loaded copy could stay locked and give the user a temporary profile at the next sign-in, or race
    the automatic sign-in); the caller reports that the value could not be set.
#>
function Invoke-WdscUserRegistry {
    param([ValidateSet('Get', 'Set')] [string] $Operation, [string] $Sid, [int] $LogPixels = 0)
    if ($env:WDB_NO_SYSTEM_CHANGES) { throw "User registry $Operation refused: WDB_NO_SYSTEM_CHANGES is set (test run)." }
    if ($Sid -notmatch '^S-1-5-21-[0-9-]+$') { throw 'Not a local user account.' }
    $key = "Registry::HKEY_USERS\$Sid\Control Panel\Desktop"
    if (-not (Test-Path -LiteralPath "Registry::HKEY_USERS\$Sid")) { throw 'NotSignedIn' }
    if ($Operation -eq 'Get') {
        # Get-ItemProperty keeps no key handle open.
        $p = Get-ItemProperty -LiteralPath $key -ErrorAction Stop
        $names = @($p.PSObject.Properties | ForEach-Object { $_.Name })
        return @{ LogPixels = $(if ($names -contains 'LogPixels') { $p.LogPixels } else { $null }); Win8DpiScaling = $(if ($names -contains 'Win8DpiScaling') { $p.Win8DpiScaling } else { $null }) }
    }
    Set-ItemProperty -LiteralPath $key -Name 'LogPixels' -Value $LogPixels -Type DWord -ErrorAction Stop
    Set-ItemProperty -LiteralPath $key -Name 'Win8DpiScaling' -Value 1 -Type DWord -ErrorAction Stop
    return @{ LogPixels = $LogPixels; Win8DpiScaling = 1 }
}

# ------------------------------------------------------------------------------------------------
# Rules (pure; the same rules as src/engine/display/index.ts)
# ------------------------------------------------------------------------------------------------

function Get-WdscRuleSet {
    param([hashtable] $Manifest)
    $d = $(if ($Manifest -and $Manifest.ContainsKey('display') -and $Manifest.display -is [hashtable]) { $Manifest.display } else { @{} })
    $res = $(if ($d.ContainsKey('resolutionRules') -and @($d.resolutionRules).Count) { @($d.resolutionRules) } else { $script:WdscDefaultResolutionRules })
    $den = $script:WdscDefaultDensityRules.Clone()
    if ($d.ContainsKey('densityRules') -and $d.densityRules -is [hashtable]) { foreach ($k in @($d.densityRules.Keys)) { $den[$k] = [double] $d.densityRules[$k] } }
    $rule = $(if ($d.ContainsKey('rule') -and $d.rule) { [string] $d.rule } else { 'recommended' })
    $fixed = $(if ($d.ContainsKey('fixedPercent') -and $null -ne $d.fixedPercent) { [int] $d.fixedPercent } else { 125 })
    return @{ resolution = $res; density = $den; rule = $rule; fixed = $fixed }
}

<# One display: @{ percent ($null = unknown); basis; ppi; diagonalInches; reason }. #>
function Get-WdscScale {
    param([hashtable] $Display, [hashtable] $Rules)
    $w = [int] $Display.width; $h = [int] $Display.height
    # Post-deployment 5: a fixed value does not depend on the resolution (a display without EDID still gets it).
    if ($Rules.rule -eq 'fixed' -and ($w -le 0 -or $h -le 0)) { return @{ percent = [int] $Rules.fixed; basis = 'fixed'; ppi = $null; diagonalInches = $null; reason = "Fixed value chosen in the deployment profile ($($Rules.fixed)%); the display does not report its native resolution." } }
    if ($w -le 0 -or $h -le 0) { return @{ percent = $null; basis = 'unknown'; ppi = $null; diagonalInches = $null; reason = 'The native resolution is not reported (no EDID); Windows keeps its own choice.' } }
    $wc = [double] $Display.widthCm; $hc = [double] $Display.heightCm
    $diagCm = $(if ($wc -gt 0 -and $hc -gt 0) { [Math]::Sqrt($wc * $wc + $hc * $hc) } else { 0 })
    $diag = $(if ($diagCm) { [Math]::Round($diagCm / 2.54, 1) } else { $null })
    $ppi = $(if ($diagCm) { [int] [Math]::Round([Math]::Sqrt([double] $w * $w + [double] $h * $h) / ($diagCm / 2.54)) } else { $null })
    if ($Rules.rule -eq 'fixed') { return @{ percent = [int] $Rules.fixed; basis = 'fixed'; ppi = $ppi; diagonalInches = $diag; reason = "Fixed value chosen in the deployment profile ($($Rules.fixed)%)." } }
    $short = [Math]::Min($w, $h)
    $base = 200
    foreach ($r in $Rules.resolution) { if ($null -eq $r.maxShortSide -or $short -le [int] $r.maxShortSide) { $base = [int] $r.percent; break } }
    if ($null -eq $ppi) { return @{ percent = $base; basis = 'resolution'; ppi = $null; diagonalInches = $null; reason = "$w x $($h): $base% by resolution (the display does not report its size)." } }
    $d = $Rules.density
    $pct = $base; $why = 'by resolution'
    if ($ppi -lt $d.lowDensityBelowPpi -and $base -gt 100) { $pct = 100; $why = "a large display ($ppi pixels per inch)" }
    elseif ($short -le 1200 -and $short -gt 800 -and $ppi -ge $d.small1080pFromPpi) { $pct = 150; $why = "a small high-density display ($ppi pixels per inch)" }
    elseif ($short -gt 1200 -and $short -le 1600 -and $ppi -ge $d.small1440pFromPpi) { $pct = 150; $why = "a small high-density display ($ppi pixels per inch)" }
    elseif ($short -gt 1600 -and $short -le 2160 -and $ppi -ge $d.small4kFromPpi) { $pct = 200; $why = "a small 4K display ($ppi pixels per inch)" }
    return @{ percent = $pct; basis = 'resolutionAndSize'; ppi = $ppi; diagonalInches = $diag; reason = "$w x $h, $($diag)`": $pct% ($why)." }
}

# ------------------------------------------------------------------------------------------------
# The step
# ------------------------------------------------------------------------------------------------

<# The current boot (DeploymentCommon's Get-WddBootTime), or '' when it cannot be read. #>
function Get-WdscBootUtc { if (Get-Command Get-WddBootTime -ErrorAction SilentlyContinue) { try { return (Get-WddBootTime).ToString('o') } catch { } }; return '' }

<# The deployment user's SID from the deployment state (the account that started it), or ''. #>
function Get-WdscUserSid {
    param([hashtable] $State)
    $name = $(if ($State -and $State.ContainsKey('initializedBy')) { [string] $State['initializedBy'] } else { '' })
    if (-not $name -or $name -match '^(NT AUTHORITY\\)?SYSTEM$') { return '' }
    try { return ([Security.Principal.NTAccount] $name).Translate([Security.Principal.SecurityIdentifier]).Value } catch { return '' }
}

<#
    Sets display scaling as described above. Never throws; returns the summary (also written to
    reports\display-scaling.json):
      status  Applied | AlreadySet | KeptWindowsRecommendation | Deferred | ManualFollowUp | Failed | Skipped
      requested (percent or $null), actual (percent read back, $null when not read), signOutRequired,
      verified (actual = requested), deferredReason, currentResolution, recommendedResolution.
    -Graphics: the graphics readiness (Get-WddGraphicsReadiness); without it the adapters are read here.
#>
function Invoke-WddDisplayScaling {
    param([hashtable] $Manifest, [hashtable] $Paths, [hashtable] $State, $Graphics = $null)
    $now = $(if (Get-Command Get-WddNow -ErrorAction SilentlyContinue) { (Get-WddNow).ToString('o') } else { (Get-Date).ToUniversalTime().ToString('o') })
    $r = [ordered]@{ engineVersion = $script:WdscVersion; checkedUtc = $now; status = ''; percent = $null; logPixels = $null; rule = ''; user = ''; displays = @(); adapters = @(); message = ''; detail = ''; followUp = ''; takesEffect = 'next sign-in'
                     requested = $null; actual = $null; signOutRequired = $false; verified = $false; deferredReason = ''; graphicsState = ''; currentResolution = ''; recommendedResolution = ''; resolutionChanged = $false }
    $rules = Get-WdscRuleSet $Manifest
    $r.rule = $rules.rule
    if ($Graphics -is [System.Collections.IDictionary]) {
        $r.graphicsState = [string] $Graphics['state']; $r.currentResolution = [string] $Graphics['resolution']; $r.recommendedResolution = [string] $Graphics['recommended']
    }
    try {
        # The adapters return their list with the comma operator: assign first, then make sure it is an array.
        $adapters = Get-WdscVideoControllers; $adapters = @($adapters | Where-Object { $_ -is [hashtable] })
        $r.adapters = @($adapters | ForEach-Object { [ordered]@{ name = [string] $_.name; basicDriver = [bool] $_.basic } })
        $displays = Get-WdscDisplays; $displays = @($displays | Where-Object { $_ -is [hashtable] })
    } catch {
        $r.status = 'ManualFollowUp'; $r.message = 'The displays could not be read.'; $r.detail = [string] $_.Exception.Message
        $r.followUp = 'Check the scaling in Settings > System > Display.'
        return (Save-WdscResult $r $Paths $State)
    }
    foreach ($d in $displays) {
        $s = Get-WdscScale $d $rules
        $r.displays += , ([ordered]@{ name = [string] $d.name; width = [int] $d.width; height = [int] $d.height; diagonalInches = $s.diagonalInches; ppi = $s.ppi; percent = $s.percent; basis = $s.basis; reason = $s.reason })
    }
    $values = @($r.displays | ForEach-Object { $_.percent } | Select-Object -Unique)
    if ($rules.rule -eq 'fixed') { $r.requested = [int] $rules.fixed } elseif ($values.Count -eq 1 -and $null -ne $values[0]) { $r.requested = [int] $values[0] }
    $basicOnly = $(if ($Graphics -is [System.Collections.IDictionary] -and [string] $Graphics['state'] -in 'ready', 'basicDisplay') { [string] $Graphics['state'] -eq 'basicDisplay' } else { $adapters.Count -and @($adapters | Where-Object { -not $_.basic }).Count -eq 0 })
    if ($basicOnly) {
        # Post-deployment 5: deferred, not a failure: the generic driver offers only limited modes, so scaling waits for the graphics driver.
        $r.status = 'Deferred'; $r.graphicsState = 'basicDisplay'
        $r.deferredReason = "Windows still uses the Microsoft Basic Display Adapter (no vendor graphics driver), so the display's own resolution is not available$(if ($r.currentResolution) { " (current mode $($r.currentResolution))" }). Scaling$(if ($null -ne $r.requested) { " $($r.requested)%" }) is applied once the graphics driver is installed."
        $r.message = 'Display scaling is deferred until the graphics driver is installed (Microsoft Basic Display Adapter).'
        $r.followUp = "Install the graphics driver, then set Settings > System > Display > Scale$(if ($null -ne $r.requested) { " to $($r.requested)%" }) (or run the deployment's finalization again)."
    } elseif (-not $displays.Count) {
        $r.status = 'ManualFollowUp'; $r.message = 'No active display was found; scaling is left to Windows.'
        $r.followUp = 'Check Settings > System > Display > Scale with the display connected.'
    } elseif (@($r.displays | Where-Object { $null -eq $_.percent }).Count) {
        $r.status = 'ManualFollowUp'; $r.message = 'A display does not report its native resolution; scaling is left to Windows.'
        $r.followUp = 'Check Settings > System > Display > Scale.'
    } elseif ($values.Count -gt 1) {
        $r.status = 'KeptWindowsRecommendation'
        $r.message = "The displays need different values ($(@($r.displays | ForEach-Object { "$($_.percent)%" }) -join ', ')); each keeps Windows' own per-display recommendation."
        $r.followUp = 'Adjust a display in Settings > System > Display > Scale if needed.'
    } elseif ([int] $values[0] -eq 100) {
        # 100% is Windows' standard: custom scaling is not switched on for it.
        $r.status = 'KeptWindowsRecommendation'; $r.percent = 100
        $r.message = "100% expected for $(if ($displays.Count -gt 1) { 'these displays' } else { 'this display' }); Windows' own choice is kept, so no custom scaling is set."
        $r.followUp = 'Adjust Settings > System > Display > Scale if text looks too small or too large.'
    } else {
        $pct = [int] $values[0]
        if ($script:WdscSteps -notcontains $pct) { $r.detail = "$pct% is not one of Windows' scaling steps; 125% is used instead."; $pct = 125 }
        $r.percent = $pct; if ($null -eq $r.requested) { $r.requested = $pct }; $r.logPixels = [int] [Math]::Round(96 * $pct / 100)
        $sid = Get-WdscUserSid $State
        $r.user = $(if ($State -and $State.ContainsKey('initializedBy')) { [string] $State['initializedBy'] } else { '' })
        if (-not $sid) {
            $r.status = 'Skipped'; $r.message = "No deployment user is known; $pct% was not applied."
            $r.followUp = "Set Settings > System > Display > Scale to $pct% if needed."
        } else {
            try {
                $cur = Invoke-WdscUserRegistry -Operation Get -Sid $sid
                if ($null -ne $cur.LogPixels -and [int] $cur.LogPixels -eq $r.logPixels -and [int] $cur.Win8DpiScaling -eq 1) {
                    $r.status = 'AlreadySet'; $r.message = "Scaling is already $pct%."
                    $r.actual = [int] [Math]::Round([int] $cur.LogPixels * 100 / 96)
                    # Idempotent re-apply: a sign-out announced by an earlier run that wrote the value is still owed
                    # in the same boot (a restart signs the user out).
                    $prev = $(if ($State -and $State['display'] -is [System.Collections.IDictionary]) { $State['display'] } else { $null })
                    $r.signOutRequired = [bool] ($prev -and [bool] $prev['signOutRequired'] -and [int] $prev['percent'] -eq $pct -and [string] $prev['bootUtc'] -and [string] $prev['bootUtc'] -eq (Get-WdscBootUtc))
                } else {
                    $null = Invoke-WdscUserRegistry -Operation Set -Sid $sid -LogPixels $r.logPixels
                    $after = Invoke-WdscUserRegistry -Operation Get -Sid $sid
                    if ($null -ne $after.LogPixels) { $r.actual = [int] [Math]::Round([int] $after.LogPixels * 100 / 96) }
                    if ($null -ne $after.LogPixels -and [int] $after.LogPixels -eq $r.logPixels) {
                        $r.status = 'Applied'; $r.message = "Scaling set to $pct% for the deployment account (takes effect at the next sign-in)."; $r.signOutRequired = $true
                    } else {
                        $r.status = 'Failed'; $r.message = "Scaling $pct% was written but does not read back."; $r.followUp = "Set Settings > System > Display > Scale to $pct%."
                    }
                }
                $r.verified = ($null -ne $r.actual -and [int] $r.actual -eq $pct)
                if ($r.status -in 'Applied', 'AlreadySet') { $r.followUp = "Windows shows this as custom scaling; Settings > System > Display offers ""Turn off custom scaling and sign out"" to return to Windows' per-display choice." }
            } catch {
                # Review fix: the exception text (which can contain a profile path) stays in the local
                # detail; message and followUp can reach the LAN monitor's remaining tasks.
                $r.detail = [string] $_.Exception.Message
                if ($r.detail -eq 'NotSignedIn') { $r.status = 'Skipped'; $r.message = "The deployment user was not signed in at the end of the deployment; $pct% was not applied." }
                else { $r.status = 'Failed'; $r.message = "Scaling $pct% could not be set." }
                $r.followUp = "Set Settings > System > Display > Scale to $pct%."
            }
        }
    }
    if ($r.status -in 'Applied', 'AlreadySet', 'Failed', 'Skipped' -and (Get-Command Test-WddRestartOutstanding -ErrorAction SilentlyContinue)) {
        try { if (Test-WddRestartOutstanding $State) { $r.message = "$($r.message) Windows still needs a restart." } } catch { }
    }
    return (Save-WdscResult $r $Paths $State)
}

function Save-WdscResult {
    param($Result, [hashtable] $Paths, [hashtable] $State)
    if ($Paths -and $Paths.ContainsKey('Root')) {
        try {
            $file = Join-Path $Paths.Root 'reports\display-scaling.json'
            if (Get-Command Write-WddJson -ErrorAction SilentlyContinue) { Write-WddJson $file $Result }
        } catch { }
    }
    if ($State) { $State['display'] = [ordered]@{ status = $Result.status; percent = $Result.percent; requested = $Result['requested']; actual = $Result['actual']; signOutRequired = [bool] $Result['signOutRequired']; verified = [bool] $Result['verified']; bootUtc = (Get-WdscBootUtc); message = $Result.message; checkedUtc = $Result.checkedUtc } }
    if (Get-Command Write-WddLog -ErrorAction SilentlyContinue) { Write-WddLog "Display scaling: $($Result.status). $($Result.message)" $(if ($Result.status -in 'Applied', 'AlreadySet', 'KeptWindowsRecommendation') { 'INFO' } else { 'WARN' }) }
    return $Result
}
