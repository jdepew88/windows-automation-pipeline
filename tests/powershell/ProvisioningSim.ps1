#Requires -Version 5.1
<#
    Simulated computer for the deployment scenario suites (Deployment.Tests.ps1, Health.Tests.ps1):
    the orchestrator's adapters (time, identity, tasks, installers, shortcuts, events, the update
    policy) and the application engine's (WinGet, network, restarts, portable folders). Dot-source
    it after the package's own scripts; the REAL orchestrator, engines and recovery tool then run
    against it. Expects $Fixture (the fixture folder) in the calling script.
#>

function Assert-Equal($Actual, $Expected, [string] $Message) { if ("$Actual" -ne "$Expected") { throw "ASSERT: $Message. Expected <$Expected>, got <$Actual>." } }
function Assert-True($Value, [string] $Message) { if (-not $Value) { throw "ASSERT: $Message" } }

# ------------------------------------------------------------------------------------------------
# Simulated machine
# ------------------------------------------------------------------------------------------------

function Reset-Sim {
    # Phase 6 scenarios switch to the migration package; every scenario starts with the main one.
    $script:usb = Join-Path $Fixture 'usb'
    $script:pkgRoot = Join-Path $script:usb 'WindowsDeployment'
    $script:manifestPath = Join-Path $script:pkgRoot 'deployment-manifest.json'
    $script:Tmp = Join-Path ([IO.Path]::GetTempPath()) ("wdd-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $script:Tmp | Out-Null
    $script:SimNow = [DateTime]::new(2026, 10, 20, 8, 0, 0, [DateTimeKind]::Utc)
    $script:SimBoot = $script:SimNow.AddMinutes(-5)
    $script:SimIdentity = @{ Name = 'PC\Alex'; IsSystem = $false; IsAdmin = $true }
    # After deployment 6: Microsoft Defender's own status starts active in every scenario.
    $script:SimDefender = $null; $script:SimDefenderThrows = $false
    $script:SimWinPE = $false
    $script:SimTasks = @{}
    $script:Installers = New-Object System.Collections.Generic.List[string]
    $script:InstallerBehaviour = @{}   # leaf name -> 'ok' | 'noTask' | 'throw'
    $script:Events = New-Object System.Collections.Generic.List[int]
    $script:Shortcuts = @{}
    $script:Consoles = 0
    $script:AclCalls = 0
    # Orchestrator 1.2.0: task states and results for the watchdog, tasks started, Windows servicing, devices.
    $script:SimTaskStates = @{}
    $script:SimTaskResults = @{}
    $script:StartedTasks = New-Object System.Collections.Generic.List[string]
    $script:SimServicing = $false
    $script:SimDevices = @()
    $script:SimDevicesThrow = $false
    $script:HelperRegistrationFails = $false
    # Orchestrator 1.3.0: what Windows reports about a pending restart, installers running, restarts
    # requested, and what a Windows Update re-check finds. Nothing real is ever restarted or searched.
    $script:SimServicingRestart = @()
    $script:SimInstallerActive = ''
    $script:SimRestarts = New-Object System.Collections.Generic.List[string]
    $script:SimRestartThrows = $false
    $script:SimRestartWaits = 0
    $script:SimOffered = @()
    $script:SimOfferedThrows = $false
    $script:SimOfferedCalls = 0
    $script:WddTaskVisibility = 'Full'
    $script:Paths = Get-WddPaths (Join-Path $script:Tmp 'ProgramData\WindowsDeploymentBuilder')
    $script:Manifest = Read-WddManifest $manifestPath
    # Phase 4.3 ongoing update policy: edition, management and the AU policy values.
    $script:SimEdition = 'Professional'
    $script:SimManaged = @()
    $script:SimAu = @{}
    $script:SimAuWrites = 0
    $script:SimAuFail = $false
    # Phase 9: a healthy simulated Windows for the health engine (HealthSim.ps1), when it is loaded.
    if (Get-Command Reset-HealthSim -ErrorAction SilentlyContinue) { Reset-HealthSim }
    Reset-PowerSim
    Reset-DisplaySim
    Reset-ExperienceSim
    # Schema 17: the Start Menu Organizer process (never run for real in these suites).
    $script:OrganizerCalls = New-Object System.Collections.Generic.List[string]
    $script:SimOrganizerExit = 0
    $script:SimOrganizerThrows = $false
    # Schema 18: the startup cleanup process (never run for real in these suites).
    $script:StartupCalls = New-Object System.Collections.Generic.List[string]
    $script:SimStartupExit = 0
    $script:SimStartupReEnabled = @()
}

<# Schema 18: replaces the startup cleanup process; writes the report the real engine writes and returns its exit code. #>
function Invoke-WddStartupProcess {
    param([string] $Script, [string[]] $Arguments, [int] $TimeoutMinutes = 10)
    $script:StartupCalls.Add("$Script|$($Arguments -join ' ')")
    $i = [array]::IndexOf($Arguments, '-ReportPath')
    $dir = $Arguments[$i + 1]
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    Write-WddJson (Join-Path $dir 'startup-cleanup.json') ([ordered]@{ version = '1.0.0'; status = 'completed'; exitCode = $script:SimStartupExit
        counts = [ordered]@{ discovered = 14; disabled = $(if ($Arguments -contains '-Preview') { 0 } else { 11 }); alreadyDisabled = 1; preserved = 2; reportOnly = 0; failed = 0; skipped = 0; wouldDisable = $(if ($Arguments -contains '-Preview') { @($script:SimStartupReEnabled).Count } else { 0 }) }
        # Apply: the entries it disabled (the re-check compares against these); preview: the ones that would be disabled now.
        entries = @(foreach ($n in @($script:SimStartupReEnabled)) { [ordered]@{ source = 'Run'; scope = 'user'; name = $n; classification = 'ordinary'; action = 'disable'; result = $(if ($Arguments -contains '-Preview') { '' } else { 'disabled' }) } })
        backup = [ordered]@{ id = '20261020-080100'; path = 'C:\ProgramData\WindowsDeploymentBuilder\Startup\Backups\20261020-080100' } })
    return $script:SimStartupExit
}

<# Schema 17: replaces the organizer process; writes the report the real organizer writes and returns its exit code. #>
function Invoke-WddOrganizerProcess {
    param([string] $Script, [string[]] $Arguments)
    $script:OrganizerCalls.Add("$Script|$($Arguments -join ' ')")
    if ($script:SimOrganizerThrows) { throw 'simulated: the process could not be started' }
    $i = [array]::IndexOf($Arguments, '-ReportPath')
    $dir = $Arguments[$i + 1]
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $actions = @(
        [ordered]@{ path = 'Programs\7-Zip\Uninstall.lnk'; scope = 'machine'; kind = 'uninstaller'; action = 'remove'; result = 'removed' },
        [ordered]@{ path = 'Programs\7-Zip\7-Zip File Manager.lnk'; scope = 'machine'; kind = 'application'; action = 'move'; destination = 'Programs\7-Zip.lnk'; result = 'moved' }
    )
    $counts = [ordered]@{ inspected = 42; uninstallers = 5; documentation = 7; websites = 3; promotional = 1; duplicates = 2; flattened = 9; emptyFolders = 9; renamed = 4; categorized = 0; collectionsPreserved = 3; protected = 6; unresolved = 1; systemProfileTargets = 0; errors = 0 }
    Write-WddJson (Join-Path $dir 'start-menu-organizer.json') ([ordered]@{ version = '1.0.0'; mode = 'Flatten'; preview = $false; counts = $counts; actions = $actions
        backup = [ordered]@{ id = '20261020-080000'; path = 'C:\ProgramData\WindowsDeploymentBuilder\StartMenu\Backups\20261020-080000'; manifest = 'backup-manifest.json' }
        restore = [ordered]@{ command = 'Organize-StartMenu.ps1 -Restore -BackupId 20261020-080000' } })
    return $script:SimOrganizerExit
}

# ------------------------------------------------------------------------------------------------
# Schema 14: simulated Windows build, Start pin policy value, the deployment user's Start settings,
# the Print to PDF optional feature and the print queues. WindowsExperience.ps1 reaches the computer
# only through the Wdx adapters; these replace them (the real ones refuse under WDB_NO_SYSTEM_CHANGES).
# ------------------------------------------------------------------------------------------------

function Reset-ExperienceSim {
    $script:SimOs = @{ build = 26200; ubr = 7171 }
    $script:SimOsThrows = $false
    $script:SimPinsPolicy = '{"applyOnce":true,"pinnedList":[]}'
    $script:SimPinsRemoveIgnored = $false
    $script:SimStartView = $null
    $script:SimStartViewFail = $false
    $script:SimStartViewSticky = $false
    $script:SimPdfState = 'Enabled'
    $script:SimPdfAfterDisable = 'Disabled'
    $script:SimPrinters = @(
        @{ name = 'Microsoft Print to PDF'; driverName = 'Microsoft Print To PDF'; portName = 'PORTPROMPT:'; type = 'Local' }
        @{ name = 'OneNote (Desktop)'; driverName = 'Send to Microsoft OneNote 16 Driver'; portName = 'nul:'; type = 'Local' }
        @{ name = 'Office LaserJet'; driverName = 'HP Universal Printing PCL 6'; portName = 'IP_192.168.1.40'; type = 'Local' }
        @{ name = 'OneNote'; driverName = 'HP Universal Printing PCL 6'; portName = 'USB001'; type = 'Local' }
    )
    $script:SimPrinterRemoveFail = @()
    $script:SimExperienceCalls = New-Object System.Collections.Generic.List[string]
    # Schema 15: optional features (by name), capabilities, the system volume, pinned-item targets,
    # the deployment user's recent-activity values, virtualization in the firmware.
    $script:SimFeatures = @{ 'VirtualMachinePlatform' = 'Disabled'; 'Microsoft-Windows-Subsystem-Linux' = 'Disabled'; 'Printing-XPSServices-Features' = 'Enabled'
                             'Printing-Foundation-LPDPrintService' = 'Disabled'; 'Printing-Foundation-LPRPortMonitor' = 'Disabled'; 'Printing-Foundation-InternetPrinting-Client' = 'Enabled'
                             'MSRDC-Infrastructure' = 'Enabled'; 'SmbDirect' = 'Enabled'; 'WorkFolders-Client' = 'Enabled' }
    $script:SimFeatureAfter = @{}
    $script:SimFeatureFail = @()
    $script:SimCapabilities = @{ 'Print.Fax.Scan~~~~0.0.1.0' = 'Installed' }
    $script:SimVolume = @{ driveLetter = 'C'; label = ''; fileSystem = 'NTFS'; mediaType = 'SSD' }
    $script:SimVolumeFail = $false
    $script:SimPinTargets = @{ 'Microsoft Edge' = $true; 'Settings' = $true; 'Control Panel' = $true; 'Microsoft Store' = $true; 'File Explorer' = $true }
    $script:SimUserValues = @{}
    $script:SimVirtualizationFirmware = $true
    $script:SimPrinters += @{ name = 'Microsoft XPS Document Writer'; driverName = 'Microsoft XPS Document Writer v4'; portName = 'PORTPROMPT:'; type = 'Local' }
}
function Get-WdxFeatureState {
    param([string] $Name)
    $script:SimExperienceCalls.Add("Feature Get $Name")
    if ($script:SimFeatures.ContainsKey($Name)) { return $script:SimFeatures[$Name] }
    return 'NotPresent'
}
function Set-WdxFeature {
    param([string] $Name, [string] $Action)
    $script:SimExperienceCalls.Add("Feature $Action $Name")
    if ($script:SimFeatureFail -contains $Name) { throw 'Error 0x800f0922 (simulated).' }
    $script:SimFeatures[$Name] = $(if ($script:SimFeatureAfter.ContainsKey($Name)) { $script:SimFeatureAfter[$Name] } elseif ($Action -eq 'enable') { 'EnablePending' } else { 'Disabled' })
    if ($Name -eq 'Printing-XPSServices-Features' -and $Action -eq 'disable' -and $script:SimFeatures[$Name] -eq 'Disabled') { $script:SimPrinters = @($script:SimPrinters | Where-Object { $_.name -ne 'Microsoft XPS Document Writer' }) }
}
function Get-WdxCapabilityState { param([string] $Name) $script:SimExperienceCalls.Add("Capability Get $Name"); if ($script:SimCapabilities.ContainsKey($Name)) { return $script:SimCapabilities[$Name] }; return 'NotPresent' }
function Set-WdxCapability { param([string] $Name, [string] $Action) $script:SimExperienceCalls.Add("Capability $Action $Name"); $script:SimCapabilities[$Name] = $(if ($Action -eq 'enable') { 'Installed' } else { 'NotPresent' }) }
function Get-WdxVirtualizationFirmware { return $script:SimVirtualizationFirmware }
function Get-WdxSystemVolume { if ($script:SimVolumeFail) { throw 'The volume could not be read (simulated).' }; return @{} + $script:SimVolume }
function Set-WdxVolumeLabel { param([string] $DriveLetter, [string] $Label) $script:SimExperienceCalls.Add("Label $DriveLetter $Label"); $script:SimVolume.label = $Label }
function Test-WdxPinTarget { param([string] $Name) return [bool] $script:SimPinTargets[$Name] }
function Invoke-WdxUserValue {
    param([string] $Operation, [string] $Sid, [string] $Path, [string] $Name, [int] $Value = 0)
    $k = "$Path\$Name"
    $script:SimExperienceCalls.Add("UserValue $Operation $k $Value")
    if ($Operation -eq 'Set') { $script:SimUserValues[$k] = $Value; return $Value }
    return $(if ($script:SimUserValues.ContainsKey($k)) { $script:SimUserValues[$k] } else { $null })
}

# Schema 15: the read-only inventories and the antivirus registration (never the real computer in tests).
function Get-WdiShortcutFiles { param([string] $UserProfile) return , @(@{ path = 'C:\ProgramData\Microsoft\Windows\Start Menu\Programs\7-Zip\7-Zip File Manager.lnk'; scope = 'machine'; root = 'C:\ProgramData\Microsoft\Windows\Start Menu\Programs' }
                                                                         @{ path = 'C:\ProgramData\Microsoft\Windows\Start Menu\Programs\qBittorrent\Uninstall qBittorrent.lnk'; scope = 'machine'; root = 'C:\ProgramData\Microsoft\Windows\Start Menu\Programs' }) }
function Read-WdiShortcut { param([string] $Path) if ($Path -like '*Uninstall*') { return @{ target = 'C:\Program Files\qBittorrent\uninst.exe'; arguments = ''; workingDirectory = ''; icon = '' } }; return @{ target = 'C:\Program Files\7-Zip\7zFM.exe'; arguments = ''; workingDirectory = ''; icon = '' } }
function Get-WdiPublisher { param([string] $Path) return '' }
function Get-WdiPackagedApps { param([string] $Sid) return , @(@{ name = 'Microsoft.WindowsCalculator'; publisher = 'CN=Microsoft Corporation'; packageFamilyName = 'Microsoft.WindowsCalculator_8wekyb3d8bbwe'; installLocation = ''; signatureKind = 'Store' }) }
function Get-WdiRegistryValues { param([string] $Key) if ($Key -like '*\CurrentVersion\Run') { return , @(@{ name = 'Steam'; value = '"C:\Program Files (x86)\Steam\steam.exe" -silent' }, @{ name = 'SecurityHealth'; value = '%windir%\system32\SecurityHealthSystray.exe' }) }; return , @() }
function Get-WdiStartupFolderFiles { param([string] $Folder) return , @() }
function Get-WdiLogonTasks { return , @() }
function Get-WdiUserProfile { param([string] $Sid) return 'C:\Users\Alex' }
function Get-WddAntivirusProducts { return , @([ordered]@{ name = 'Windows Defender'; enabled = $true; upToDate = $true; productState = 397568 }) }
# After deployment 6: Microsoft Defender Antivirus's own status (Get-MpComputerStatus), simulated: active unless a scenario sets $script:SimDefender.
$script:SimDefender = $null
$script:SimDefenderThrows = $false
function Get-WddDefenderStatus { if ($script:SimDefenderThrows) { throw 'Get-MpComputerStatus failed (simulated)' }; if ($script:SimDefender) { return $script:SimDefender }; return [ordered]@{ amServiceEnabled = $true; antivirusEnabled = $true; realTimeProtectionEnabled = $true; amRunningMode = 'Normal' } }
function Get-WddReportExportRoot { return (Join-Path $script:Paths.Root 'ExportedReports') }
function Get-WdxOsBuild { if ($script:SimOsThrows) { throw 'Registry not readable (simulated).' }; return $script:SimOs }
function Get-WdxUserSid { param([hashtable] $State) return $script:SimUserSid }
function Invoke-WdxStartPinsPolicy {
    param([string] $Operation)
    $script:SimExperienceCalls.Add("Pins $Operation")
    if ($Operation -eq 'Remove' -and -not $script:SimPinsRemoveIgnored) { $script:SimPinsPolicy = $null }
    return $(if ($Operation -eq 'Get') { $script:SimPinsPolicy } else { $null })
}
function Invoke-WdxUserStartValue {
    param([string] $Operation, [string] $Sid, [int] $Value = 0)
    $script:SimExperienceCalls.Add("StartView $Operation $Sid $Value")
    if ($script:SimStartViewFail) { throw $(if ($script:SimStartViewFail -is [string]) { $script:SimStartViewFail } else { 'Access is denied (simulated).' }) }
    if ($Operation -eq 'Set' -and -not $script:SimStartViewSticky) { $script:SimStartView = $Value }
    return $script:SimStartView
}
function Get-WdxPrintToPdfState { $script:SimExperienceCalls.Add('Pdf Get'); return $script:SimPdfState }
function Disable-WdxPrintToPdf {
    $script:SimExperienceCalls.Add('Pdf Disable')
    $script:SimPdfState = $script:SimPdfAfterDisable
    if ($script:SimPdfAfterDisable -in 'Disabled', 'DisablePending') { $script:SimPrinters = @($script:SimPrinters | Where-Object { $_.name -ne 'Microsoft Print to PDF' }) }
}
function Get-WdxPrinters { return , @($script:SimPrinters) }
function Remove-WdxPrinter {
    param([string] $Name)
    $script:SimExperienceCalls.Add("Printer Remove $Name")
    if ($script:SimPrinterRemoveFail -contains $Name) { throw 'The printer is in use (simulated).' }
    $script:SimPrinters = @($script:SimPrinters | Where-Object { $_.name -ne $Name })
}

# ------------------------------------------------------------------------------------------------
# Schema 13: simulated displays, graphics adapters and the deployment user's registry values.
# DisplayScaling.ps1 reaches the computer only through Get-WdscDisplays, Get-WdscVideoControllers and
# Invoke-WdscUserRegistry (and resolves the user with Get-WdscUserSid); these replace them.
# ------------------------------------------------------------------------------------------------

function Reset-DisplaySim {
    # One 24" 1920 x 1080 desktop monitor with a vendor graphics driver (53 x 30 cm = 24.0").
    $script:SimDisplays = @(@{ id = 'DISPLAY\SIM0001\1'; name = 'Sim 24'; width = 1920; height = 1080; widthCm = 53; heightCm = 30 })
    $script:SimVideo = @(@{ name = 'Sim Graphics'; pnpId = 'PCI\VEN_10DE&DEV_2484\1'; basic = $false })
    $script:SimDisplayThrows = $false
    $script:SimUserSid = 'S-1-5-21-1000-2000-3000-1001'
    $script:SimUserDesktop = @{}
    $script:SimUserRegistryCalls = New-Object System.Collections.Generic.List[string]
    $script:SimUserRegistryFail = $false
}
function Get-WdscDisplays { if ($script:SimDisplayThrows) { throw 'WMI is not available (simulated).' }; return , @($script:SimDisplays) }
function Get-WdscVideoControllers { return , @($script:SimVideo) }
function Get-WdscUserSid { param([hashtable] $State) return $script:SimUserSid }
function Invoke-WdscUserRegistry {
    param([string] $Operation, [string] $Sid, [int] $LogPixels = 0)
    $script:SimUserRegistryCalls.Add("$Operation $Sid $LogPixels")
    if ($script:SimUserRegistryFail) { throw $(if ($script:SimUserRegistryFail -is [string]) { $script:SimUserRegistryFail } else { 'Access is denied to C:\Users\Alex\NTUSER.DAT (simulated).' }) }
    if ($Operation -eq 'Set') { $script:SimUserDesktop['LogPixels'] = $LogPixels; $script:SimUserDesktop['Win8DpiScaling'] = 1 }
    return @{ LogPixels = $script:SimUserDesktop['LogPixels']; Win8DpiScaling = $script:SimUserDesktop['Win8DpiScaling'] }
}

# ------------------------------------------------------------------------------------------------
# Schema 12: simulated power plans (powercfg) and Winlogon values. DeploymentPower.ps1 reaches the
# computer only through Invoke-WdpPowerCfg, Invoke-WdpWinlogon and Register-WdpGuardTask; these
# replace them. As a second line of defence the real adapters refuse to run in this process.
# ------------------------------------------------------------------------------------------------

$env:WDB_NO_SYSTEM_CHANGES = '1'
$script:SimBalanced = '381b4222-f694-41f0-9685-ff5bb260df2e'
$script:SimHighPerformance = '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c'

function New-SimScheme {
    param([string] $Name, [int] $SleepAc = 1800, [int] $SleepDc = 900)
    @{ name = $Name; values = @{ 'SUB_SLEEP/STANDBYIDLE' = @{ ac = $SleepAc; dc = $SleepDc }; 'SUB_SLEEP/HIBERNATEIDLE' = @{ ac = 10800; dc = 3600 }; 'SUB_VIDEO/VIDEOIDLE' = @{ ac = 600; dc = 300 }; 'SUB_BATTERY/BATACTIONCRIT' = @{ ac = 2; dc = 2 } } }
}

function Reset-PowerSim {
    $schemes = @{}
    $schemes[$script:SimBalanced] = New-SimScheme 'Balanced'
    $schemes[$script:SimHighPerformance] = New-SimScheme 'High performance' 3600 1800
    $script:SimPower = @{ Schemes = $schemes; Active = $script:SimBalanced; Calls = New-Object System.Collections.Generic.List[string]; FailOn = ''; ActivateIgnored = $false }
    $script:SimWinlogon = @{ AutoAdminLogon = '1'; AutoLogonCount = 2; DefaultUserName = 'Alex'; DefaultPassword = 'sim-not-a-real-password' }
    $script:SimWinlogonCalls = New-Object System.Collections.Generic.List[string]
    $script:SimWinlogonFails = $false
    $script:SimAlive = @()
}

function Invoke-WdpPowerCfg {
    param([string[]] $Arguments)
    $sp = $script:SimPower
    $line = ($Arguments -join ' ')
    $sp.Calls.Add($line)
    $fail = @{ ExitCode = 1; Output = @("simulated powercfg failure: $line") }
    if ($sp.FailOn -and $line -match $sp.FailOn) { return $fail }
    $a = @($Arguments | ForEach-Object { ([string] $_) })
    $g = $(if ($a.Count -gt 1) { $a[1].ToLowerInvariant() } else { '' })
    switch ($a[0]) {
        '/getactivescheme' { return @{ ExitCode = 0; Output = @("Power Scheme GUID: $($sp.Active)  ($($sp.Schemes[$sp.Active].name))") } }
        '/list' {
            $out = @('', 'Existing Power Schemes (* Active)', '-----------------------------------')
            foreach ($k in $sp.Schemes.Keys) { $out += "Power Scheme GUID: $k  ($($sp.Schemes[$k].name))$(if ($k -eq $sp.Active) { ' *' })" }
            return @{ ExitCode = 0; Output = $out }
        }
        '/query' {
            if (-not $sp.Schemes.ContainsKey($g)) { return $fail }
            $v = $sp.Schemes[$g].values["$($a[2])/$($a[3])"]
            if (-not $v) { return $fail }
            return @{ ExitCode = 0; Output = @("Power Scheme GUID: $g  ($($sp.Schemes[$g].name))", "  Subgroup GUID: x  ($($a[2]))", "    Power Setting GUID: y  ($($a[3]))", '      Minimum Possible Setting: 0x00000000', '      Maximum Possible Setting: 0xffffffff', '      Possible Settings increment: 0x00000001', '      Possible Settings units: Seconds', ('    Current AC Power Setting Index: 0x{0:x8}' -f [int] $v.ac), ('    Current DC Power Setting Index: 0x{0:x8}' -f [int] $v.dc)) }
        }
        '/duplicatescheme' {
            if (-not $sp.Schemes.ContainsKey($g)) { return $fail }
            $dest = $(if ($a.Count -gt 2) { $a[2].ToLowerInvariant() } else { [guid]::NewGuid().ToString() })
            $src = $sp.Schemes[$g]
            $vals = @{}
            foreach ($k in $src.values.Keys) { $vals[$k] = @{ ac = $src.values[$k].ac; dc = $src.values[$k].dc } }
            $sp.Schemes[$dest] = @{ name = $src.name; values = $vals }
            return @{ ExitCode = 0; Output = @("Power Scheme GUID: $dest  ($($src.name))") }
        }
        '/changename' { if (-not $sp.Schemes.ContainsKey($g)) { return $fail }; $sp.Schemes[$g].name = $a[2]; return @{ ExitCode = 0; Output = @() } }
        { $_ -in '/setacvalueindex', '/setdcvalueindex' } {
            if (-not $sp.Schemes.ContainsKey($g)) { return $fail }
            $k = "$($a[2])/$($a[3])"
            if (-not $sp.Schemes[$g].values.ContainsKey($k)) { $sp.Schemes[$g].values[$k] = @{ ac = 0; dc = 0 } }
            if ($a[0] -eq '/setacvalueindex') { $sp.Schemes[$g].values[$k].ac = [int] $a[4] } else { $sp.Schemes[$g].values[$k].dc = [int] $a[4] }
            return @{ ExitCode = 0; Output = @() }
        }
        '/setactive' { if (-not $sp.Schemes.ContainsKey($g)) { return $fail }; if (-not $sp.ActivateIgnored) { $sp.Active = $g }; return @{ ExitCode = 0; Output = @() } }
        '/delete' { if (-not $sp.Schemes.ContainsKey($g) -or $g -eq $sp.Active) { return $fail }; $sp.Schemes.Remove($g); return @{ ExitCode = 0; Output = @() } }
    }
    return $fail
}

function Invoke-WdpWinlogon {
    param([string] $Operation, [string] $Name = '', [string] $Value = '')
    $script:SimWinlogonCalls.Add("$Operation $Name".Trim())
    if ($script:SimWinlogonFails -and $Operation -ne 'Get') { throw 'Access is denied (simulated)' }
    $w = $script:SimWinlogon
    switch ($Operation) {
        'Get' { return @{ AutoAdminLogon = [string] $w['AutoAdminLogon']; AutoLogonCount = $(if ($w.ContainsKey('AutoLogonCount')) { [int] $w['AutoLogonCount'] } else { $null }); DefaultUserName = [string] $w['DefaultUserName']; PasswordStored = $w.ContainsKey('DefaultPassword') } }
        'Set' { $w[$Name] = $Value }
        'Remove' { [void] $w.Remove($Name) }
    }
}

function Register-WdpGuardTask { param([hashtable] $Paths, [hashtable] $Manifest) $script:SimTasks['\WindowsDeploymentBuilder\PowerGuard'] = 'SYSTEM' }
function Test-WdpProcessAlive { param([int] $ProcessId) $script:SimAlive -contains $ProcessId }

function Get-WddNow { $script:SimNow }
function Get-WddBootTime { $script:SimBoot }
function Get-WddIdentity { $script:SimIdentity }
function Test-WddWinPE { $script:SimWinPE }
function Get-WddTask { param([string] $TaskPath, [string] $TaskName) $script:SimTasks.ContainsKey("$TaskPath$TaskName") }
# Schema 15: the security-software task is registered disabled and enabled when the monitor releases it.
function Set-WddTaskEnabled {
    param([string] $TaskPath, [string] $TaskName, [bool] $Enabled)
    if (-not $script:SimTasks.ContainsKey("$TaskPath$TaskName")) { throw "The task $TaskPath$TaskName does not exist (simulated)." }
    if ($null -eq $script:SimTaskEnabled) { $script:SimTaskEnabled = @{} }
    $script:SimTaskEnabled["$TaskPath$TaskName"] = $Enabled
}
function Unregister-WddTask { param([string] $TaskPath, [string] $TaskName) $script:SimTasks.Remove("$TaskPath$TaskName") }
function Start-WddTask { param([string] $TaskPath, [string] $TaskName) $script:StartedTasks.Add("$TaskPath$TaskName") }
function Get-WddTaskInfo {
    param([string] $TaskPath, [string] $TaskName)
    $k = "$TaskPath$TaskName"
    if (-not $script:SimTasks.ContainsKey($k)) { return @{ Exists = $false; State = ''; LastRunUtc = $null; LastResult = $null } }
    @{ Exists = $true; State = $(if ($script:SimTaskStates.ContainsKey($k)) { $script:SimTaskStates[$k] } else { 'Ready' }); LastRunUtc = $null; LastResult = $(if ($script:SimTaskResults.ContainsKey($k)) { $script:SimTaskResults[$k] } else { 0 }) }
}
function Test-WddUpdateServicing { $script:SimServicing }
function Get-WddServicingRestart { @($script:SimServicingRestart) }
function Test-WddInstallerActive { $script:SimInstallerActive }
function Invoke-WddRestart { param([int] $WarningSeconds, [string] $Reason) if ($script:SimRestartThrows) { throw 'shutdown.exe failed with exit code 1190 (simulated)' }; $script:SimRestarts.Add($Reason) }
function Wait-WddRestart { param([int] $Seconds) $script:SimRestartWaits += $Seconds }
function Get-WddOfferedUpdates { param($Config) $script:SimOfferedCalls++; if ($script:SimOfferedThrows) { throw 'Windows Update search failed (simulated)' }; @($script:SimOffered) }
<# Simulated restart: a new boot, the pending restart and the engines' restart marker are gone. #>
function Invoke-SimBoot { $script:SimNow = $script:SimNow.AddMinutes(3); $script:SimBoot = $script:SimNow; $script:SimServicingRestart = @(); $script:SimNow = $script:SimNow.AddMinutes(2) }
function Register-WddProgressTask {
    param([hashtable] $Paths, [string] $User, [int] $IntervalSeconds = 7)
    if ($script:HelperRegistrationFails) { throw 'Access is denied (simulated)' }
    $script:SimTasks['\WindowsDeploymentBuilder\Progress'] = $User
}
function Register-WddStatusServerTask {
    param([hashtable] $Paths)
    if ($script:HelperRegistrationFails) { throw 'Access is denied (simulated)' }
    $script:SimTasks['\WindowsDeploymentBuilder\StatusServer'] = 'SYSTEM'
}
function Get-WddPnpDevices { if ($script:SimDevicesThrow) { throw 'Invalid class (simulated)' }; @($script:SimDevices) }
function Register-WddMonitorTask { param([hashtable] $Paths, [hashtable] $Manifest) $script:SimTasks['\WindowsDeploymentBuilder\Deployment'] = 'SYSTEM' }
function Set-WddAcl { param([string] $Root) $script:AclCalls++ }
function New-WddShortcut { param([string] $Name, [string] $Target, [string] $Arguments, [string] $Description) $script:Shortcuts[$Name] = $Arguments }
function Remove-WddShortcut { param([string] $Name) $script:Shortcuts.Remove($Name) }
function Start-WddConsole { param([hashtable] $Paths) $script:Consoles++ }
function Write-WddEvent { param([int] $EventId, [string] $Message, [string] $EntryType = 'Information') $script:Events.Add($EventId) }
function Get-WddSystemInfo { [ordered]@{ computerName = 'ALEX-COMPUTER'; windows = 'Microsoft Windows 11 Pro'; edition = 'Professional'; displayVersion = '25H2'; build = '26200.1'; installDateUtc = '2026-10-20T07:00:00Z'; manufacturer = 'Sim'; model = 'VM' } }
function Invoke-WddInstaller {
    param([string] $Path, [string[]] $Arguments = @())
    $leaf = Split-Path -Leaf $Path
    # Schema 15: the security-software run of the engine (its own folder, task and data folder).
    $isSecurity = (Split-Path -Leaf (Split-Path -Parent $Path)) -eq 'security'
    $script:Installers.Add($(if ($isSecurity) { "security/$leaf $($Arguments -join ' ')".Trim() } else { $leaf }))
    if (-not (Test-Path -LiteralPath $Path)) { throw "installer not staged: $Path" }
    $b = if ($script:InstallerBehaviour.ContainsKey($leaf)) { $script:InstallerBehaviour[$leaf] } else { 'ok' }
    if ($b -eq 'throw') { throw 'simulated installer crash' }
    # Like the real installer when it cannot read its own staged files (the bare-metal failure).
    if ($b -eq 'noTask') { $script:WddInstallerOutput = @('Starting.', "Access to the path '$Path' is denied."); return 1 }
    $task = if ($isSecurity) { '\WindowsDeploymentBuilder\SecuritySoftware' } elseif ($leaf -eq 'Install-UpdateEngine.ps1') { '\WindowsDeploymentBuilder\WindowsUpdate' } else { '\WindowsDeploymentBuilder\Applications' }
    $script:SimTasks[$task] = $script:SimIdentity.Name
    # Like the real installers: a new installation archives the engine's previous run.
    $dir = Join-Path $script:Paths.Root $(if ($isSecurity) { 'Security\Applications' } elseif ($leaf -eq 'Install-UpdateEngine.ps1') { 'Updates' } else { 'Applications' })
    foreach ($n in 'state.json', 'result.json', 'status.json') { $f = Join-Path $dir $n; if (Test-Path -LiteralPath $f) { Move-Item -LiteralPath $f -Destination "$f.$($script:Installers.Count).bak" -Force } }
    return 0
}

function Get-WddEditionId { $script:SimEdition }
function Get-WddUpdateManagement { $script:SimManaged }
function Get-WddAuPolicyValues {
    $o = @{}
    foreach ($n in 'NoAutoUpdate', 'AUOptions', 'ScheduledInstallDay', 'ScheduledInstallTime', 'NoAutoRebootWithLoggedOnUsers') { $o[$n] = $(if ($script:SimAu.ContainsKey($n)) { $script:SimAu[$n] } else { $null }) }
    return $o
}
function Set-WddAuPolicyValue { param([string] $Name, [int] $Value) if ($script:SimAuFail) { throw 'Access is denied' }; $script:SimAuWrites++; $script:SimAu[$Name] = $Value }

# Engines write these files themselves; the simulation writes them for the scenarios.
function Set-EngineResult {
    param([string] $Stage, [string] $Status, [hashtable] $Extra = @{})
    $dir = if ($Stage -eq 'windowsUpdate') { 'Updates' } elseif ($Stage -eq 'security') { 'Security\Applications' } else { 'Applications' }
    $r = @{ status = $Status; reason = "sim $Status"; reboots = 1; finishedUtc = $script:SimNow.ToString('o') }
    foreach ($k in $Extra.Keys) { $r[$k] = $Extra[$k] }
    Write-WddJson (Join-Path $script:Paths.Root "$dir\result.json") $r
    $task = if ($Stage -eq 'windowsUpdate') { '\WindowsDeploymentBuilder\WindowsUpdate' } elseif ($Stage -eq 'security') { '\WindowsDeploymentBuilder\SecuritySoftware' } else { '\WindowsDeploymentBuilder\Applications' }
    $script:SimTasks.Remove($task)   # engines remove their own task when they finish
}
function Set-EngineStatus {
    param([string] $Stage, [string] $Phase, [string] $Detail = '', [int] $Done = 0, [int] $Total = 0)
    $dir = if ($Stage -eq 'windowsUpdate') { 'Updates' } elseif ($Stage -eq 'security') { 'Security\Applications' } else { 'Applications' }
    Write-WddJson (Join-Path $script:Paths.Root "$dir\status.json") @{ phase = $Phase; detail = $Detail; updatedUtc = $script:SimNow.ToString('o'); reboots = 0; done = $Done; total = $Total }
}

# Real answer-file extraction: the generator's own ExtractScript, run on the generated XML with
# every target path moved below the temporary folder.
function Invoke-SimExtraction {
    $xml = New-Object System.Xml.XmlDocument
    $xml.Load((Join-Path $usb 'autounattend.xml'))
    $root = Join-Path $script:Tmp 'Windows\Setup\Scripts'
    foreach ($f in $xml.unattend.Extensions.File) {
        $p = $f.GetAttribute('path')
        if (-not $p.StartsWith('C:\Windows\Setup\Scripts\', [StringComparison]::OrdinalIgnoreCase)) { throw "unexpected embedded path $p" }
        $f.SetAttribute('path', (Join-Path $root $p.Substring('C:\Windows\Setup\Scripts\'.Length)))
    }
    $sb = [scriptblock]::Create($xml.unattend.Extensions.ExtractScript)
    Invoke-Command -ScriptBlock $sb -ArgumentList $xml | Out-Null
    return $root
}

function Initialize-Embedded {
    $emb = Invoke-SimExtraction
    $src = Join-Path $emb 'Deployment'
    Invoke-WddInitialize $script:Manifest (Join-Path $src 'deployment-manifest.json') 'Embedded' $src $emb $script:Paths -NoConsole
}

function Test-Scenario {
    param([string] $Name, [scriptblock] $Body)
    Reset-Sim
    try {
        & $Body
        $script:Passed++
        Write-Output "  ok    $Name"
    } catch {
        $script:Failures++
        Write-Output "  FAIL  $Name"
        Write-Output "        $($_.Exception.Message)"
        Write-Output "        $($_.InvocationInfo.PositionMessage -replace "`n", "`n        ")"
    } finally {
        $script:WddLogFile = $null
        Remove-Item -LiteralPath $script:Tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Reset-AppSim {
    param([hashtable] $Behaviour = @{})
    $script:AppSim = @{ Behaviour = $Behaviour; Installed = @{}; Calls = @{}; Online = $true; SourceDown = @(); Order = New-Object System.Collections.Generic.List[string]; Reboots = 0; ResumeInstalls = 0 }
    $script:AppMutex = "Local\wda-dt-$([guid]::NewGuid().ToString('N'))"
}
function Get-WdaNow { $script:SimNow }
function Wait-Wda { param([int] $Seconds) $script:SimNow = $script:SimNow.AddSeconds($Seconds) }
function Get-WdaContext { @{ User = $script:SimIdentity.Name; IsSystem = $script:SimIdentity.IsSystem; IsElevated = $true } }
function Test-WdaNetwork { $script:AppSim.Online }
function Get-WdaNetworkDiagnosis {
    param([string] $Source = 'winget')
    if (-not $script:AppSim.Online) { return @{ Level = 'InternetUnavailable'; Detail = 'simulated' } }
    if ($script:AppSim.SourceDown -contains $Source) { return @{ Level = 'SourceUnavailable'; Detail = 'simulated' } }
    @{ Level = 'Online'; Detail = 'simulated' }
}
function Get-WdaRandom { 0.5 }
function Test-WdaRebootPending { $false }
function Invoke-WdaReboot { param([int] $WarningSeconds, [string] $Reason) $script:AppSim.Reboots++ }
function Test-WdaUpdateTask { param([hashtable] $WU) $script:SimTasks.ContainsKey("$($WU.taskPath)$($WU.taskName)") }
function Unregister-WdaTask { param([hashtable] $Config) [void] $script:SimTasks.Remove("$($Config.taskPath)$($Config.taskName)") }
function Write-WdaEvent { param([int] $EventId, [string] $Message, [string] $EntryType = 'Information') $script:Events.Add($EventId) }
function Get-WdbBootTime { $script:SimBoot.ToString('yyyy-MM-ddTHH:mm:ssZ') }
function Wait-WdbLockPoll { }
function Invoke-WgbBootstrap { param([switch] $CheckOnly, $AllowRegister, $AllowOnlineRepair, $OfflinePath, $MinimumVersion) @{ Status = 'Healthy'; Method = ''; Version = '1.29.250'; Message = 'WinGet 1.29.250 works.'; Path = 'C:\sim\winget.exe'; Steps = @() } }
function Get-WdaPortableRoots { @(Join-Path $script:Tmp 'WinGetPackages') }
function Get-WdaShortcutFolder { Join-Path $script:Tmp 'StartMenu' }
function New-WdaShortcutFile { param([string] $Path, [string] $Target) [IO.File]::WriteAllText($Path, $Target) }
function Test-WdaInstalled { param([hashtable] $P, [string] $LogFile = '') [bool] $script:AppSim.Installed[$P.packageIdentifier] }
function Test-WdaAvailable { param([hashtable] $P, [string] $LogFile = '') 'Available' }
function Install-WdaPackage {
    param([hashtable] $P, [int] $TimeoutMinutes, [string] $LogFile = '')
    $id = $P.packageIdentifier
    $n = 1 + [int] $script:AppSim.Calls[$id]
    $script:AppSim.Calls[$id] = $n
    $script:AppSim.Order.Add($id)
    $b = $(if ($script:AppSim.Behaviour.ContainsKey($id)) { $script:AppSim.Behaviour[$id] } else { 'ok' })
    $code = 0
    switch ($b) {
        'ok'         { $script:AppSim.Installed[$id] = $true }
        'fail'       { $code = 0x8A150008 }
        'fail-once'  { if ($n -ge 2) { $script:AppSim.Installed[$id] = $true } else { $code = 0x8A150008 } }
        'hash'       { $code = 0x8A150011 }
        'reboot-now' { if ($script:AppSim.Reboots -ge 1) { $script:AppSim.Installed[$id] = $true } else { $code = 0x8A15010A } }
        'net-drop'   { if ($n -eq 1) { $script:AppSim.Online = $false; $code = 0x8A150107 } else { $script:AppSim.Installed[$id] = $true } }
    }
    if ($script:AppSim.Installed[$id] -and $P.method -eq 'portable') {
        $dir = Join-Path (Join-Path $script:Tmp 'WinGetPackages') "$($id)_Microsoft.Winget.Source_8wekyb3d8bbwe"
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $dir (($P.portable.executable) -replace '\*', '-4.6')), 'MZ')
    }
    @{ ExitCode = [int] $code; TimedOut = $false; Output = '' }
}

<# The engine configuration exactly as staged, with only its machine paths moved below the temporary folder. #>
function Get-SimAppConfig {
    $c = Get-WdaConfig (Join-Path $script:Paths.Package 'scripts\applications\applications-config.json')
    $c.dataRoot = $script:Paths.Root
    $c.mutexName = $script:AppMutex
    $c.coordination.windowsUpdate.stateFile = Join-Path $script:Paths.Root 'Updates\state.json'
    $c.coordination.windowsUpdate.resultFile = Join-Path $script:Paths.Root 'Updates\result.json'
    $c.gatePollMinutes = 1
    $c.lockWaitMinutes = 0
    # Engine 1.5.0: scenarios that use a hash mismatch as "a permanent failure" turn the delayed retry off.
    if ($script:AppSim -and $script:AppSim.ContainsKey('IntegrityRetryMinutes')) { $c.integrityRetryMinutes = $script:AppSim.IntegrityRetryMinutes }
    return $c
}
# Engine 1.5.0 adapters: never a real source update or task in the simulation.
function Update-WdaSource { param([string] $Source, [string] $LogFile = '') if ($script:AppSim) { $script:AppSim['SourceUpdates'] = [int] $script:AppSim['SourceUpdates'] + 1 } }
function Install-WdaPackageAsUser { param([hashtable] $P, [int] $TimeoutMinutes, [string] $LogFile = '') @{ ExitCode = $null; TimedOut = $false; Output = ''; Error = 'not available in the simulation' } }
function Get-WdrAppConfig { param([hashtable] $Paths) Get-SimAppConfig }
function Invoke-WdrAppInstaller {
    param([hashtable] $Paths)
    if ($script:AppSim) { $script:AppSim.ResumeInstalls++ }
    if ($script:InstallerBehaviour['Install-ApplicationEngine.ps1'] -eq 'noTask') { return 1 }
    $script:SimTasks['\WindowsDeploymentBuilder\Applications'] = $script:SimIdentity.Name
    return 0
}

<# The application task: at sign-in and hourly, plus a simulated restart when the engine asks for one. #>
function Invoke-AppRuns {
    param([int] $Max = 25)
    $out = @()
    for ($i = 0; $i -lt $Max; $i++) {
        $o = Invoke-WdaMain (Get-SimAppConfig)
        $out += $o
        if ($o -eq 'Rebooting') { $script:SimNow = $script:SimNow.AddMinutes(3); $script:SimBoot = $script:SimNow; $script:SimNow = $script:SimNow.AddMinutes(2); continue }
        if ($o -like 'Finished:*' -or $o -eq 'AlreadyFinished') { break }
        $script:SimNow = $script:SimNow.AddHours(1)
    }
    , $out
}
function Get-AppResult { Read-WddJson (Join-Path $script:Paths.Root 'Applications\result.json') }
function Get-AppPkg { param($Result, [string] $Id) @($Result.packages) | Where-Object { $_.packageIdentifier -eq $Id } | Select-Object -First 1 }
$script:FixtureApps = @('Google.Chrome', 'VideoLAN.VLC', '7zip.7zip', 'CodeSector.TeraCopy', 'Bitwarden.Bitwarden', 'Microsoft.VCRedist.2015+.x64', 'Microsoft.VCRedist.2015+.x86', '9NP83LWLPZ9K', 'Rufus.Rufus', 'Git.Git', 'Example.TestPackage')
