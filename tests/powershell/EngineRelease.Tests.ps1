#Requires -Version 5.1
<#
    Application engine 1.9.0: verification of the signed engine release (Test-WddEngineRelease) on
    the real generated package, with Windows' own ssh-keygen.exe. Attacker keys are throwaway keys
    made in a temporary folder; the WDB release key is never used here. Nothing is installed and
    nothing is run; no network is used.

    Run: powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests\powershell\EngineRelease.Tests.ps1 -Fixture <dir>
#>
param([Parameter(Mandatory = $true)] [string] $Fixture)

$ErrorActionPreference = 'Stop'
$pkg = Join-Path $Fixture 'usb\WindowsDeployment'
# The verifier as it ships in the package.
. (Join-Path $pkg 'scripts\common\DeploymentCommon.ps1')
Set-StrictMode -Off
$ErrorActionPreference = 'Stop'

$script:Passed = 0
$script:Failures = 0
$kg = Join-Path $env:SystemRoot 'System32\OpenSSH\ssh-keygen.exe'
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('wdb-release-tests-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp -Force | Out-Null

function Assert-Equal($Actual, $Expected, [string] $Message) { if ("$Actual" -ne "$Expected") { throw "ASSERT: $Message. Expected <$Expected>, got <$Actual>." } }
function Assert-True($Value, [string] $Message) { if (-not $Value) { throw "ASSERT: $Message" } }

function Test-Scenario {
    param([string] $Name, [scriptblock] $Body)
    try { & $Body; $script:Passed++; Write-Output "  ok    $Name" }
    catch { $script:Failures++; Write-Output "  FAIL  $Name"; Write-Output "        $($_.Exception.Message)"; Write-Output "        $($_.InvocationInfo.PositionMessage -replace "`n", "`n        ")" }
}

<# A private copy of the generated package. #>
function New-Package {
    param([string] $Name)
    $d = Join-Path $tmp $Name
    Copy-Item -LiteralPath $pkg -Destination $d -Recurse
    return $d
}

<# Changes deployment-manifest.json (the pin) of a package copy. #>
function Set-Pin {
    param([string] $Package, [scriptblock] $Change)
    $pinFile = Join-Path $Package 'deployment-manifest.json'
    $pinDoc = Get-Content -LiteralPath $pinFile -Raw | ConvertFrom-Json
    & $Change $pinDoc
    [IO.File]::WriteAllText($pinFile, ($pinDoc | ConvertTo-Json -Depth 40), (New-Object System.Text.UTF8Encoding $false))
}

function New-AttackerKey {
    param([string] $Name)
    $k = Join-Path $tmp $Name
    & $kg -t ed25519 -N '""' -q -C 'attacker' -f $k | Out-Null
    return $k
}

<# Signs a file like the release script (trimmed signature), with any key and namespace. #>
function Set-Signature {
    param([string] $Key, [string] $File, [string] $Namespace = 'wdb-engine-release')
    Remove-Item -LiteralPath "$File.sig" -ErrorAction SilentlyContinue
    $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    & $kg -Y sign -f $Key -n $Namespace $File 2>&1 | Out-Null
    $ErrorActionPreference = $old
    [IO.File]::WriteAllText("$File.sig", ([IO.File]::ReadAllText("$File.sig")).Replace("`r", '').Trim(), (New-Object System.Text.ASCIIEncoding))
}

function Get-Fingerprint { param([string] $PublicKey) ((& $kg -l -f $PublicKey) -split ' ')[1] }
function Get-Sha { param([string] $Path) (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash }

$published = (Get-Content -LiteralPath (Join-Path $pkg 'deployment-manifest.json') -Raw | ConvertFrom-Json).engineRelease.keyFingerprint
$rel = { param([string] $Package, [string] $File) Join-Path $Package "release\$File" }

Write-Output "Signed engine release scenarios (fixture $Fixture)"

Test-Scenario 'the package as generated verifies with Windows'' ssh-keygen, offline' {
    Assert-True (Test-Path -LiteralPath $kg) 'Windows OpenSSH client present on the test computer'
    $v = Test-WddEngineRelease $pkg
    Assert-Equal "$($v.Ok) $($v.Status) $($v.Reason)" 'True Verified ' "verified: $($v.Message)"
    Assert-Equal $v.KeyFingerprint $published 'the published release key'
    Assert-True ($v.Message -match '^Application engine 1\.10\.0 verified: release app-engine-1\.10\.0, 3 file\(s\)') $v.Message
}

Test-Scenario 'copies extracted from the answer file (CRLF line ends, as Windows Setup writes them) verify' {
    $d = New-Package 'crlf'
    foreach ($f in @(Get-ChildItem -LiteralPath (Join-Path $d 'release') -File) + @(Get-ChildItem -LiteralPath (Join-Path $d 'scripts\applications') -Filter *.ps1)) {
        $t = [IO.File]::ReadAllText($f.FullName).Replace("`r`n", "`n").Replace("`n", "`r`n")
        [IO.File]::WriteAllText($f.FullName, $t)
    }
    $v = Test-WddEngineRelease $d
    Assert-Equal $v.Status 'Verified' $v.Message
}

Test-Scenario 'a changed engine file is refused (ApplicationEngine.ps1, Install-ApplicationEngine.ps1, WinGetBootstrap.ps1)' {
    foreach ($n in 'ApplicationEngine.ps1', 'Install-ApplicationEngine.ps1', 'WinGetBootstrap.ps1') {
        $d = New-Package "modified-$n"
        [IO.File]::AppendAllText((Join-Path $d "scripts\applications\$n"), "`r`nStart-Process calc.exe")
        $v = Test-WddEngineRelease $d
        Assert-Equal "$($v.Ok) $($v.Reason)" 'False EngineModified' "$n refused: $($v.Message)"
        Assert-True ($v.Message -match 'Do not run this package') 'safe instructions'
    }
}

Test-Scenario 'an edited release manifest is refused (not the one the package was built with)' {
    $d = New-Package 'edited-manifest'
    $m = & $rel $d 'wdb-engine-release.json'
    [IO.File]::WriteAllText($m, ([IO.File]::ReadAllText($m) -replace '"sha256": "[0-9A-F]', '"sha256": "0'), (New-Object System.Text.ASCIIEncoding))
    $v = Test-WddEngineRelease $d
    Assert-Equal "$($v.Ok) $($v.Reason)" 'False ManifestReplaced' $v.Message
}

Test-Scenario 'a manifest re-signed with an untrusted key (pin updated to match) is refused' {
    $d = New-Package 'attacker-signed'
    $key = New-AttackerKey 'attacker1'
    $engine = Join-Path $d 'scripts\applications\ApplicationEngine.ps1'
    [IO.File]::AppendAllText($engine, "`r`nStart-Process calc.exe")
    $m = & $rel $d 'wdb-engine-release.json'
    $j = [IO.File]::ReadAllText($m) -replace '("name": "ApplicationEngine\.ps1",[\s\S]*?"textSha256": ")[0-9A-F]{64}', ('${1}' + (Get-WddTextHash $engine))
    [IO.File]::WriteAllText($m, $j, (New-Object System.Text.ASCIIEncoding))
    Set-Signature $key $m
    Set-Pin $d { param($x) $x.engineRelease.manifestSha256 = (Get-Sha $m) }
    $v = Test-WddEngineRelease $d
    Assert-Equal "$($v.Ok) $($v.Reason)" 'False SignatureInvalid' $v.Message
}

Test-Scenario 'the attacker''s key placed in allowed_signers is refused while the pinned key is the WDB release key' {
    $d = New-Package 'attacker-key'
    $key = New-AttackerKey 'attacker2'
    $m = & $rel $d 'wdb-engine-release.json'
    Set-Signature $key $m
    $pub = (Get-Content -Raw "$key.pub").Trim().Split(' ')
    [IO.File]::WriteAllText((& $rel $d 'allowed_signers'), "wdb-release namespaces=`"wdb-engine-release`" $($pub[0]) $($pub[1])", (New-Object System.Text.ASCIIEncoding))
    $v = Test-WddEngineRelease $d
    Assert-Equal "$($v.Ok) $($v.Reason)" 'False UntrustedKey' $v.Message
    Assert-True ($v.Message -match [regex]::Escape($published)) 'names the expected key'
}

Test-Scenario 'documented limit: a package replaced as a whole verifies against its own key, and only the published fingerprint tells it apart' {
    $d = New-Package 'replaced-whole'
    $key = New-AttackerKey 'attacker3'
    $m = & $rel $d 'wdb-engine-release.json'
    $fp = Get-Fingerprint "$key.pub"
    [IO.File]::WriteAllText($m, ([IO.File]::ReadAllText($m) -replace [regex]::Escape($published), $fp), (New-Object System.Text.ASCIIEncoding))
    Set-Signature $key $m
    $pub = (Get-Content -Raw "$key.pub").Trim().Split(' ')
    [IO.File]::WriteAllText((& $rel $d 'allowed_signers'), "wdb-release namespaces=`"wdb-engine-release`" $($pub[0]) $($pub[1])", (New-Object System.Text.ASCIIEncoding))
    Set-Pin $d { param($x) $x.engineRelease.manifestSha256 = (Get-Sha $m); $x.engineRelease.keyFingerprint = $fp }
    $v = Test-WddEngineRelease $d
    Assert-Equal $v.Status 'Verified' 'an internally consistent replacement passes the in-package check'
    Assert-True ($v.KeyFingerprint -ne $published -and $v.Message -match [regex]::Escape($fp)) 'the reported key differs from the published one (what VERIFY.txt tells people to compare)'
}

Test-Scenario 'a revoked key is refused' {
    $d = New-Package 'revoked'
    $pub = (Get-Content -Raw (& $rel $d 'allowed_signers')).Trim().Split(' ')
    [IO.File]::WriteAllText((& $rel $d 'revoked_keys'), "$($pub[-2]) $($pub[-1])", (New-Object System.Text.ASCIIEncoding))
    Set-Pin $d { param($x) $x.engineRelease.files.revokedKeys = 'release/revoked_keys' }
    $v = Test-WddEngineRelease $d
    Assert-Equal "$($v.Ok) $($v.Reason)" 'False SignatureInvalid' $v.Message
}

Test-Scenario 'a signature made for another purpose (namespace) is refused' {
    $d = New-Package 'namespace'
    $key = New-AttackerKey 'attacker4'
    $m = & $rel $d 'wdb-engine-release.json'
    $fp = Get-Fingerprint "$key.pub"
    [IO.File]::WriteAllText($m, ([IO.File]::ReadAllText($m) -replace [regex]::Escape($published), $fp), (New-Object System.Text.ASCIIEncoding))
    Set-Signature $key $m 'file'
    $pub = (Get-Content -Raw "$key.pub").Trim().Split(' ')
    [IO.File]::WriteAllText((& $rel $d 'allowed_signers'), "wdb-release namespaces=`"wdb-engine-release`" $($pub[0]) $($pub[1])", (New-Object System.Text.ASCIIEncoding))
    Set-Pin $d { param($x) $x.engineRelease.manifestSha256 = (Get-Sha $m); $x.engineRelease.keyFingerprint = $fp }
    $v = Test-WddEngineRelease $d
    Assert-Equal "$($v.Ok) $($v.Reason)" 'False SignatureInvalid' $v.Message
}

Test-Scenario 'another engine version than the package pins is refused (no silent substitution)' {
    $d = New-Package 'version'
    Set-Pin $d { param($x) $x.engineRelease.version = '1.9.1'; $x.engineRelease.releaseTag = 'app-engine-1.9.1' }
    $v = Test-WddEngineRelease $d
    Assert-Equal "$($v.Ok) $($v.Reason)" 'False VersionMismatch' $v.Message
    $d = New-Package 'config-schema'
    $c = Join-Path $d 'scripts\applications\applications-config.json'
    [IO.File]::WriteAllText($c, ([IO.File]::ReadAllText($c) -replace '"schemaVersion": 1', '"schemaVersion": 2'))
    $v = Test-WddEngineRelease $d
    Assert-Equal "$($v.Ok) $($v.Reason)" 'False VersionMismatch' "configuration schema: $($v.Message)"
}

Test-Scenario 'missing verification files are refused, each one' {
    foreach ($f in 'wdb-engine-release.json', 'wdb-engine-release.json.sig', 'allowed_signers') {
        $d = New-Package "missing-$f"
        Remove-Item -LiteralPath (& $rel $d $f)
        $v = Test-WddEngineRelease $d
        Assert-Equal "$($v.Ok) $($v.Reason)" 'False MissingFiles' "$f missing: $($v.Message)"
    }
    $d = New-Package 'missing-engine'
    Remove-Item -LiteralPath (Join-Path $d 'scripts\applications\ApplicationEngine.ps1')
    Assert-Equal (Test-WddEngineRelease $d).Reason 'MissingFiles' 'engine missing'
}

Test-Scenario 'an unsafe or invalid pin is refused; a package from before signed releases is reported as not pinned' {
    $d = New-Package 'traversal'
    Set-Pin $d { param($x) $x.engineRelease.files.signature = '..\..\evil.sig' }
    Assert-Equal (Test-WddEngineRelease $d).Reason 'InvalidPin' 'path outside release\'
    $d = New-Package 'principal'
    Set-Pin $d { param($x) $x.engineRelease.principal = 'someone-else' }
    Assert-Equal (Test-WddEngineRelease $d).Reason 'InvalidPin' 'other principal'
    # Fails closed: deleting (or nulling) the pin of a 1.9.0 package does not turn the check off.
    foreach ($how in 'remove', 'null', 'string') {
        $d = New-Package "unpinned-$how"
        Set-Pin $d { param($x) switch ($how) { 'remove' { $x.PSObject.Properties.Remove('engineRelease') } 'null' { $x.engineRelease = $null } 'string' { $x.engineRelease = 'x' } } }
        [IO.File]::AppendAllText((Join-Path $d 'scripts\applications\ApplicationEngine.ps1'), "`r`nStart-Process calc.exe")
        $v = Test-WddEngineRelease $d
        Assert-Equal "$($v.Ok) $($v.Reason)" 'False InvalidPin' "pin $($how): $($v.Message)"
    }
    # A package really built before signed releases (engine 1.8.0, no release files) has nothing to verify.
    $d = New-Package 'legacy'
    Set-Pin $d { param($x) $x.PSObject.Properties.Remove('engineRelease'); $x.generator.applicationEngine = '1.8.0' }
    Remove-Item -LiteralPath (Join-Path $d 'release') -Recurse
    $e = Join-Path $d 'scripts\applications\ApplicationEngine.ps1'
    [IO.File]::WriteAllText($e, ([IO.File]::ReadAllText($e) -replace "(?m)^\`$script:EngineVersion = '1\.10\.0'", "`$script:EngineVersion = '1.8.0'"))
    $v = Test-WddEngineRelease $d
    Assert-Equal "$($v.Ok) $($v.Status)" 'True NotPinned' $v.Message
}

Test-Scenario 'a settings-restore library (WdbMigration.ps1) is verified whenever it is in the package' {
    $d = New-Package 'migration-ok'
    $src = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'src\engine\migration\scripts\WdbMigration.ps1'
    [IO.File]::WriteAllText((Join-Path $d 'scripts\applications\WdbMigration.ps1'), [IO.File]::ReadAllText($src).Replace("`r`n", "`n").Replace("`n", "`r`n"), (New-Object System.Text.UTF8Encoding $true))
    $v = Test-WddEngineRelease $d
    Assert-Equal $v.Status 'Verified' "the signed library: $($v.Message)"
    Assert-True (@($v.Files) -contains 'scripts/applications/WdbMigration.ps1') 'listed as verified'
    [IO.File]::AppendAllText((Join-Path $d 'scripts\applications\WdbMigration.ps1'), "`r`nStart-Process calc.exe")
    Assert-Equal (Test-WddEngineRelease $d).Reason 'EngineModified' 'a changed library is refused'
}

Test-Scenario 'verification works whatever the console code page (UTF-8, 65001)' {
    $old = [Console]::InputEncoding
    try {
        [Console]::InputEncoding = [System.Text.Encoding]::UTF8
        $v = Test-WddEngineRelease $pkg
        Assert-Equal $v.Status 'Verified' "at code page 65001: $($v.Message)"
    } finally { [Console]::InputEncoding = $old }
}

Test-Scenario 'without Windows'' ssh-keygen the engine is not verified and not run (no fallback)' {
    function Get-WddSshKeygen { @{ Path = $null; Reason = 'the Windows OpenSSH client (ssh-keygen.exe) is not installed' } }
    $v = Test-WddEngineRelease $pkg
    Assert-Equal "$($v.Ok) $($v.Reason)" 'False VerifierUnavailable' $v.Message
    Assert-True ($v.Message -match 'OpenSSH Client') 'says how to add it'
}

Test-Scenario 'the real ssh-keygen.exe is Microsoft-signed (the verifier is not taken from the package)' {
    $t = Get-WddSshKeygen
    Assert-Equal $t.Path $kg 'Windows'' own copy'
}

Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
Write-Output "$($script:Passed) passed, $($script:Failures) failed"
if ($script:Failures) { exit 1 }
