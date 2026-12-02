#Requires -Version 5.1
<#
.SYNOPSIS
    Windows Deployment Builder - Start menu and virtual printers at the end of the deployment (schema 14).

.DESCRIPTION
    Dot-sourced by Complete-Deployment.ps1 (functions only). Runs once at the end of the deployment,
    after Windows Update, the applications and Office, as SYSTEM. Every step is idempotent, never
    fails the deployment and reports what it found and did:

      1. Start pins (initial layout). The answer file wrote ConfigureStartPins with "applyOnce": true.
         Windows 11 24H2 with KB5062660 or later applies it once; earlier builds ignore applyOnce and
         re-apply the pins at every sign-in. Removing the value now leaves the pins as they are and
         lets the user change them freely on every build.
      2. All apps view. Only on a build with the redesigned Start menu (24H2/25H2 with KB5067036,
         UBR 7019, or later; Windows Update may have installed it during the deployment): sets the
         deployment user's AllAppsViewMode (a per-user preference the user can change) and reads it
         back. Earlier builds list All apps alphabetically already: nothing is written.
      3. Microsoft Print to PDF: disables the optional feature Printing-PrintToPDFServices-Features
         (Windows optional-feature servicing, no restart forced) and verifies its state.
      4. OneNote virtual printers: removes only print queues that are confidently OneNote's (name AND
         driver or port), after the applications and Office have installed. OneNote itself, and
         every other printer, is never touched.

    Results: <dataRoot>\reports\windows-experience.json and the deployment report. Every access to
    Windows goes through the Wdx adapters below, so the tests replace exactly those; with
    WDB_NO_SYSTEM_CHANGES set they refuse to touch the real computer.
#>
Set-StrictMode -Version 2.0

$script:WdxVersion = '1.0.0'
$script:WdxPrintToPdfFeature = 'Printing-PrintToPDFServices-Features'
$script:WdxPinsKey = 'Registry::HKLM\SOFTWARE\Microsoft\PolicyManager\current\device\Start'

# ------------------------------------------------------------------------------------------------
# Adapters (the ONLY places that touch the computer; replaced by the tests)
# ------------------------------------------------------------------------------------------------

<# @{ build; ubr } of the running Windows. #>
function Get-WdxOsBuild {
    if ($env:WDB_NO_SYSTEM_CHANGES) { throw 'Reading the Windows build refused: WDB_NO_SYSTEM_CHANGES is set (test run).' }
    $cv = Get-ItemProperty -LiteralPath 'Registry::HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop
    return @{ build = [int] $cv.CurrentBuildNumber; ubr = $(if ($cv.PSObject.Properties['UBR']) { [int] $cv.UBR } else { 0 }) }
}

<# Get returns the ConfigureStartPins text ($null when absent); Remove deletes only that value. #>
function Invoke-WdxStartPinsPolicy {
    param([ValidateSet('Get', 'Remove')] [string] $Operation)
    if ($env:WDB_NO_SYSTEM_CHANGES) { throw "Start pins $Operation refused: WDB_NO_SYSTEM_CHANGES is set (test run)." }
    if (-not (Test-Path -LiteralPath $script:WdxPinsKey)) { return $null }
    $p = Get-ItemProperty -LiteralPath $script:WdxPinsKey -ErrorAction Stop
    if ($Operation -eq 'Get') { return $(if ($p.PSObject.Properties['ConfigureStartPins']) { [string] $p.ConfigureStartPins } else { $null }) }
    if ($p.PSObject.Properties['ConfigureStartPins']) { Remove-ItemProperty -LiteralPath $script:WdxPinsKey -Name 'ConfigureStartPins' -ErrorAction Stop }
    return $null
}

<#
    The deployment user's AllAppsViewMode, only while that user is signed in (HKEY_USERS\<SID>); a
    hive is never loaded (see DisplayScaling.ps1). Get returns the value or $null; Set writes it.
#>
function Invoke-WdxUserStartValue {
    param([ValidateSet('Get', 'Set')] [string] $Operation, [string] $Sid, [int] $Value = 0)
    if ($env:WDB_NO_SYSTEM_CHANGES) { throw "User Start setting $Operation refused: WDB_NO_SYSTEM_CHANGES is set (test run)." }
    if ($Sid -notmatch '^S-1-5-21-[0-9-]+$') { throw 'Not a local user account.' }
    if (-not (Test-Path -LiteralPath "Registry::HKEY_USERS\$Sid")) { throw 'NotSignedIn' }
    $key = "Registry::HKEY_USERS\$Sid\Software\Microsoft\Windows\CurrentVersion\Start"
    if ($Operation -eq 'Get') {
        if (-not (Test-Path -LiteralPath $key)) { return $null }
        $p = Get-ItemProperty -LiteralPath $key -ErrorAction Stop
        return $(if ($p.PSObject.Properties['AllAppsViewMode']) { [int] $p.AllAppsViewMode } else { $null })
    }
    if (-not (Test-Path -LiteralPath $key)) { $null = New-Item -Path $key -Force -ErrorAction Stop }
    Set-ItemProperty -LiteralPath $key -Name 'AllAppsViewMode' -Value $Value -Type DWord -ErrorAction Stop
    return $Value
}

<# Enabled | Disabled | DisablePending | EnablePending | NotPresent #>
function Get-WdxPrintToPdfState {
    if ($env:WDB_NO_SYSTEM_CHANGES) { throw 'Reading optional features refused: WDB_NO_SYSTEM_CHANGES is set (test run).' }
    try { $f = Get-WindowsOptionalFeature -Online -FeatureName $script:WdxPrintToPdfFeature -ErrorAction Stop }
    catch { if ([string] $_.Exception.Message -match '(?i)feature name .* unknown|not found|0x800f080c') { return 'NotPresent' }; throw }
    if (-not $f) { return 'NotPresent' }
    return [string] $f.State
}

function Disable-WdxPrintToPdf {
    if ($env:WDB_NO_SYSTEM_CHANGES) { throw 'Changing optional features refused: WDB_NO_SYSTEM_CHANGES is set (test run).' }
    $null = Disable-WindowsOptionalFeature -Online -FeatureName $script:WdxPrintToPdfFeature -NoRestart -ErrorAction Stop
}

<# Local print queues: @( @{ name; driverName; portName; type } ). #>
function Get-WdxPrinters {
    if ($env:WDB_NO_SYSTEM_CHANGES) { throw 'Reading printers refused: WDB_NO_SYSTEM_CHANGES is set (test run).' }
    $list = @()
    foreach ($p in @(Get-Printer -ErrorAction Stop)) {
        $list += , @{ name = [string] $p.Name; driverName = [string] $p.DriverName; portName = [string] $p.PortName; type = [string] $p.Type; shared = [bool] $p.Shared }
    }
    return , $list
}

function Remove-WdxPrinter {
    param([string] $Name)
    if ($env:WDB_NO_SYSTEM_CHANGES) { throw 'Removing a printer refused: WDB_NO_SYSTEM_CHANGES is set (test run).' }
    Remove-Printer -Name $Name -ErrorAction Stop
}

# ------------------------------------------------------------------------------------------------
# Rules (pure)
# ------------------------------------------------------------------------------------------------

<# The redesigned Start menu: 24H2 (26100) / 25H2 (26200) with UBR 7019+ (KB5067036), or a later build. #>
function Test-WdxNewStartMenu {
    param([hashtable] $Os)
    if (-not $Os) { return $false }
    $b = [int] $Os.build
    return ($b -gt 26200 -or (($b -eq 26100 -or $b -eq 26200) -and [int] $Os.ubr -ge 7019))
}

<#
    A queue is OneNote's only when its NAME is one of the OneNote queue names AND its driver or port is
    OneNote's, on a local (not shared or network) queue whose port is not a physical or network port.
    "Send To OneNote 2016/16", "OneNote (Desktop)", "OneNote for Windows 10", "OneNote".
#>
function Test-WdxOneNoteQueue {
    param([hashtable] $Printer)
    if (-not $Printer) { return $false }
    $name = [string] $Printer.name
    if ($name -notmatch '^(Send To OneNote( 20[0-9]{2}| 1[0-9])?|OneNote( \(Desktop\)| for Windows 10| 20[0-9]{2}| 1[0-9])?)$') { return $false }
    if ([string] $Printer.type -and [string] $Printer.type -ne 'Local') { return $false }
    if ($Printer.ContainsKey('shared') -and $Printer.shared) { return $false }
    $port = [string] $Printer.portName
    if ($port -match '^(USB|LPT|COM|WSD|IP_|TCPIP|DOT4|BTH)' -or $port -like '\\*') { return $false }
    return ([string] $Printer.driverName -match 'OneNote' -or $port -match 'OneNote' -or $port -eq 'nul:')
}

function Get-WdxUserSid {
    param([hashtable] $State)
    $name = $(if ($State -and $State.ContainsKey('initializedBy')) { [string] $State['initializedBy'] } else { '' })
    if (-not $name -or $name -match '^(NT AUTHORITY\\)?SYSTEM$') { return '' }
    try { return ([Security.Principal.NTAccount] $name).Translate([Security.Principal.SecurityIdentifier]).Value } catch { return '' }
}

function New-WdxItem { param([string] $Status, [string] $Message, [string] $FollowUp = '') return [ordered]@{ status = $Status; message = $Message; followUp = $FollowUp; detail = '' } }

# ------------------------------------------------------------------------------------------------
# Steps
# ------------------------------------------------------------------------------------------------

<# Windows 11 24H2 with KB5062660 (26100.4770) and later builds honour applyOnce: the policy value then stays (it is applied once). #>
function Test-WdxApplyOnce {
    param([hashtable] $Os)
    if (-not $Os) { return $false }
    $b = [int] $Os.build
    return ($b -gt 26100 -or ($b -eq 26100 -and [int] $Os.ubr -ge 4770))
}

function Invoke-WdxStartPins {
    param($Os)
    if (Test-WdxApplyOnce $Os) { return (New-WdxItem 'NotApplicable' "Build $($Os.build).$($Os.ubr) applies the pins only once (applyOnce): nothing to remove, the user can change them, and accounts created later get the same initial pins.") }
    try {
        $before = Invoke-WdxStartPinsPolicy -Operation Get
        if ($null -eq $before) { return (New-WdxItem 'AlreadyDone' 'No Start pin policy value is present: the pins are an ordinary layout the user can change.') }
        $null = Invoke-WdxStartPinsPolicy -Operation Remove
        if ($null -eq (Invoke-WdxStartPinsPolicy -Operation Get)) { return (New-WdxItem 'Done' 'This build ignores applyOnce: the pin policy value was removed so Windows no longer restores the pins at sign-in. The pins stay and the user can pin and unpin freely; accounts created later start with the Windows default pins.') }
        return (New-WdxItem 'Failed' 'The Start pin policy value is still present after removal.' 'The pins may be restored at each sign-in until the value is removed.')
    } catch { $i = New-WdxItem 'Failed' 'The Start pin policy value could not be read or removed.' 'The pins may be restored at each sign-in on builds before 24H2 with KB5062660.'; $i.detail = [string] $_.Exception.Message; return $i }
}

function Invoke-WdxAllAppsView {
    param([hashtable] $Spec, [hashtable] $State, $Os)
    $want = [int] $Spec.value; $label = [string] $Spec.mode
    if (-not $Os) { $i = New-WdxItem 'Unverifiable' 'The Windows build could not be read; the All apps view was not set.' "Choose $label in Start > All > View if wanted."; return $i }
    $ver = "build $($Os.build).$($Os.ubr)"
    if (-not (Test-WdxNewStartMenu $Os)) { return (New-WdxItem 'NotApplicable' "Compatibility fallback: $ver has the earlier Start menu, whose All apps list is already alphabetical; nothing was written.") }
    $sid = Get-WdxUserSid $State
    if (-not $sid) { return (New-WdxItem 'Skipped' "No deployment user is known; the All apps view was not set ($ver)." "Choose $label in Start > All > View if wanted.") }
    try {
        $cur = Invoke-WdxUserStartValue -Operation Get -Sid $sid
        if ($null -ne $cur -and [int] $cur -eq $want) { return (New-WdxItem 'AlreadyDone' "All apps view is $label for the deployment user ($ver). A per-user preference: the user can switch views in Start.") }
        $null = Invoke-WdxUserStartValue -Operation Set -Sid $sid -Value $want
        $after = Invoke-WdxUserStartValue -Operation Get -Sid $sid
        if ($null -ne $after -and [int] $after -eq $want) { return (New-WdxItem 'Done' "All apps view set to $label for the deployment user ($ver; takes effect when Start next starts, at the latest at the next sign-in). Not a documented Microsoft setting: a Start menu update may reset it.") }
        return (New-WdxItem 'Failed' "All apps view $label was written but does not read back ($ver)." "Choose $label in Start > All > View.")
    } catch {
        $d = [string] $_.Exception.Message
        $i = $(if ($d -eq 'NotSignedIn') { New-WdxItem 'Skipped' "The deployment user was not signed in at the end of the deployment; the All apps view was not set ($ver)." "Choose $label in Start > All > View if wanted." } else { New-WdxItem 'Failed' "The All apps view could not be set ($ver)." "Choose $label in Start > All > View." })
        $i.detail = $d; return $i
    }
}

function Invoke-WdxPrintToPdf {
    try {
        $state = Get-WdxPrintToPdfState
        if ($state -eq 'NotPresent') { return (New-WdxItem 'NotApplicable' 'Microsoft Print to PDF is not part of this Windows image.') }
        if ($state -in 'Disabled', 'DisablePending', 'DisabledWithPayloadRemoved') { return (New-WdxItem 'AlreadyDone' "Microsoft Print to PDF is already turned off ($state).") }
        Disable-WdxPrintToPdf
        $after = Get-WdxPrintToPdfState
        if ($after -in 'Disabled', 'DisabledWithPayloadRemoved') { return (New-WdxItem 'Done' 'Microsoft Print to PDF was turned off (optional feature Printing-PrintToPDFServices-Features) and verified.') }
        if ($after -eq 'DisablePending') { return (New-WdxItem 'Done' 'Microsoft Print to PDF was turned off; Windows completes the change at the next restart.') }
        return (New-WdxItem 'Failed' "Microsoft Print to PDF is still $after after turning it off." 'Turn it off in Windows Features (optionalfeatures.exe).')
    } catch { $i = New-WdxItem 'Failed' 'Microsoft Print to PDF could not be turned off.' 'Turn it off in Windows Features (optionalfeatures.exe).'; $i.detail = [string] $_.Exception.Message; return $i }
}

function Invoke-WdxOneNotePrinters {
    try {
        # Assign first: the adapter returns its list with ', $list', which @() would nest.
        $all = Get-WdxPrinters
        $queues = @($all | Where-Object { Test-WdxOneNoteQueue $_ })
        if (-not $queues.Count) { $i = New-WdxItem 'AlreadyDone' 'No OneNote print queue is present.'; $i['removed'] = @(); return $i }
        $removed = @(); $failed = @()
        foreach ($q in $queues) { try { Remove-WdxPrinter -Name ([string] $q.name); $removed += [string] $q.name } catch { $failed += [string] $q.name } }
        $all = Get-WdxPrinters
        $left = @($all | Where-Object { Test-WdxOneNoteQueue $_ } | ForEach-Object { [string] $_.name })
        $i = $(if (-not $left.Count) { New-WdxItem 'Done' "Removed the OneNote print queue(s): $($removed -join ', '). OneNote itself was not changed; OneNote can add its queue again when it runs." }
               else { New-WdxItem 'Failed' "OneNote print queue(s) still present: $($left -join ', ')." 'Remove them in Settings > Bluetooth & devices > Printers & scanners.' })
        $i['removed'] = $removed
        return $i
    } catch { $i = New-WdxItem 'Failed' 'The print queues could not be read or removed.' 'Remove the OneNote printer in Settings > Bluetooth & devices > Printers & scanners.'; $i.detail = [string] $_.Exception.Message; $i['removed'] = @(); return $i }
}

<#
    Runs the steps the manifest's experience block asks for. Never throws; returns the summary (also
    written to reports\windows-experience.json):
      items.<step>.status  Done | AlreadyDone | NotApplicable | Skipped | Unverifiable | Failed
#>
function Invoke-WddWindowsExperience {
    param([hashtable] $Manifest, [hashtable] $Paths, [hashtable] $State)
    $now = $(if (Get-Command Get-WddNow -ErrorAction SilentlyContinue) { (Get-WddNow).ToString('o') } else { (Get-Date).ToUniversalTime().ToString('o') })
    $spec = $(if ($Manifest -and $Manifest.ContainsKey('experience') -and $Manifest.experience -is [hashtable]) { $Manifest.experience } else { @{} })
    $r = [ordered]@{ engineVersion = $script:WdxVersion; checkedUtc = $now; windowsBuild = ''; items = [ordered]@{}; status = 'Done'; message = '' }
    $os = $null
    try { $os = Get-WdxOsBuild; $r.windowsBuild = "$($os.build).$($os.ubr)" } catch { }
    if ($spec.ContainsKey('startPinsOneTime') -and $spec.startPinsOneTime) { $r.items['startPins'] = Invoke-WdxStartPins $os }
    if ($spec.ContainsKey('allAppsView') -and $spec.allAppsView -is [hashtable]) { $r.items['allAppsView'] = Invoke-WdxAllAppsView $spec.allAppsView $State $os }
    if ($spec.ContainsKey('removePrintToPdf') -and $spec.removePrintToPdf) { $r.items['printToPdf'] = Invoke-WdxPrintToPdf }
    if ($spec.ContainsKey('removeOneNotePrinter') -and $spec.removeOneNotePrinter) { $r.items['oneNotePrinter'] = Invoke-WdxOneNotePrinters }
    $bad = @($r.items.Keys | Where-Object { [string] $r.items[$_].status -in 'Failed', 'Skipped', 'Unverifiable' })
    if ($bad.Count) { $r.status = 'FollowUp'; $r.message = "Needs attention: $($bad -join ', ')." } else { $r.message = 'Every requested Start menu and printer change is in place.' }
    if ($Paths -and $Paths.ContainsKey('Root')) {
        try { if (Get-Command Write-WddJson -ErrorAction SilentlyContinue) { Write-WddJson (Join-Path $Paths.Root 'reports\windows-experience.json') $r } } catch { }
    }
    if ($State) { $State['experience'] = [ordered]@{ status = $r.status; message = $r.message; checkedUtc = $now } }
    if (Get-Command Write-WddLog -ErrorAction SilentlyContinue) {
        foreach ($k in $r.items.Keys) { Write-WddLog "Windows experience - ${k}: $($r.items[$k].status). $($r.items[$k].message)" $(if ([string] $r.items[$k].status -in 'Failed', 'Skipped', 'Unverifiable') { 'WARN' } else { 'INFO' }) }
    }
    return $r
}
