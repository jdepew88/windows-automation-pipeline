#Requires -Version 5.1
<#
.SYNOPSIS
    Windows Deployment Builder - manual entry point of a deployment package.

.DESCRIPTION
    A USB installation does NOT need this script: the answer file (autounattend.xml) carries the
    deployment and starts it at the first sign-in by itself.

    Use setup.ps1 (through setup.cmd, as administrator) to:
      - verify a package (-Verify, no administrator rights needed when started with
        powershell.exe -File setup.ps1 -Verify): checks every file against
        deployment-manifest.json and, on a USB drive, the answer file next to this folder; changes
        nothing;
      - run the same deployment on a Windows installation that was not installed with this answer
        file, or restart it after a failed staging: verifies the package, copies it to
        C:\ProgramData\WindowsDeploymentBuilder\Package and starts it from there, so the USB drive
        can be removed afterwards;
      - show the progress (-Status).

    It works from wherever the WindowsDeployment folder is (USB drive or local disk): its own
    location is the package; no drive letter is assumed. It never partitions, formats or writes to
    any disk other than the Windows drive's ProgramData folder, and refuses to run in Windows PE.
#>
[CmdletBinding()]
param(
    [switch] $Verify,
    [switch] $Status,
    [switch] $Force
)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
. (Join-Path $root 'scripts\common\DeploymentCommon.ps1')

$manifest = Read-WddManifest (Join-Path $root 'deployment-manifest.json')
Write-Output "Windows Deployment Builder - deployment package $($manifest.packageId) (package format $($manifest.packageVersion))"
Write-Output "Package folder: $root"

if (Test-WddWinPE) {
    Write-Output 'This is Windows Setup (Windows PE). Nothing to do here: Windows Setup reads autounattend.xml from the root of the USB drive by itself.'
    exit 2
}

$check = Test-WddFiles $root $manifest 'Raw'
if (-not $check.Ok) {
    Write-Output "Package verification FAILED: $($check.Missing.Count) missing, $($check.Mismatched.Count) modified file(s). Extract the ZIP again; do not edit files in the package."
    foreach ($m in $check.Missing) { Write-Output "  missing   $m" }
    foreach ($m in $check.Mismatched) { Write-Output "  modified  $m" }
    exit 3
}
Write-Output "Verified all $($check.Checked) file(s) against the manifest."
if ($Verify) {
    # The ZIP's copy of the manifest also pins the answer file that belongs next to this folder at the
    # root of the USB drive (media.answerFile). Read-only: nothing on the drive is changed. The answer
    # file is checked only when this folder sits at the root of a drive; a copy elsewhere (a folder on
    # a local disk, or the package staged by a manual setup.cmd run) checks the package files only,
    # unless it is a folder on a Windows installation drive: the common "extracted into a folder" mistake.
    $media = $manifest['media']
    if ($media -is [hashtable] -and $media['answerFile'] -is [hashtable]) {
        $driveRoot = Split-Path -Parent $root
        $volumeRoot = [IO.Path]::GetPathRoot($root)
        $answerName = [string] $media.answerFile.fileName
        if ($answerName -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,80}\.xml$') {
            Write-Output 'The manifest names no valid answer file; only the package folder was checked.'
            exit 6
        }
        if ($driveRoot.TrimEnd('\') -ne $volumeRoot.TrimEnd('\')) {
            if ((Test-Path -LiteralPath (Join-Path $volumeRoot 'setup.exe') -PathType Leaf) -and (Test-Path -LiteralPath (Join-Path $volumeRoot 'sources') -PathType Container)) {
                Write-Output "The WDB files are in the folder $driveRoot, not at the root of the Windows installation drive $volumeRoot. Windows Setup will not find $answerName there."
                Write-Output "Move $answerName, the $(Split-Path -Leaf $root) folder and Windows-Deployment-Builder.json up to $volumeRoot (or extract the ZIP again, choosing the drive itself)."
                exit 6
            }
            Write-Output "Not at the root of a drive ($driveRoot): only the package folder was checked, not $answerName."
            exit 0
        }
        $answerPath = Join-Path $driveRoot $answerName
        if (-not (Test-Path -LiteralPath $answerPath -PathType Leaf)) {
            Write-Output "Answer file NOT found: $answerName must be next to the $(Split-Path -Leaf $root) folder, in $driveRoot."
            Write-Output 'Extract the whole ZIP to the root of the USB drive (the drive itself, not a folder on it).'
            exit 6
        }
        if ((Get-WddRawHash $answerPath) -ne [string] $media.answerFile.sha256) {
            Write-Output "Answer file $answerName does NOT belong to this package (another deployment, or the file was edited). Extract the ZIP again."
            exit 6
        }
        Write-Output "Verified $answerName next to the package folder."
        if (-not ((Test-Path -LiteralPath (Join-Path $driveRoot 'setup.exe') -PathType Leaf) -and (Test-Path -LiteralPath (Join-Path $driveRoot 'sources') -PathType Container))) {
            Write-Output "Note: Windows installation files (setup.exe, sources) were not found in $driveRoot. On a Windows installation USB drive made with Microsoft's Media Creation Tool they are there; this check does not inspect them further."
        }
    }
    exit 0
}

if ($Status) {
    & (Join-Path $root 'scripts\orchestrator\Show-DeploymentStatus.ps1')
    exit 0
}

$identity = Get-WddIdentity
if (-not $identity.IsAdmin) {
    Write-Output 'Administrator rights are required. Right-click setup.cmd and choose "Run as administrator".'
    exit 4
}

Write-Output ''
Write-Output 'This will start the post-installation deployment on THIS computer:'
foreach ($s in @($manifest.stages) | Sort-Object { [int] $_.order }) {
    $what = if (-not $s.implemented) { 'not implemented in this version' } elseif ($s.enabled) { "runs as $($s.context)" } else { 'not part of this package' }
    Write-Output ('  {0}. {1,-28} {2}' -f $s.order, $s.name, $what)
}
Write-Output 'Windows Update and application installation need an Internet connection; the computer may restart several times.'
Write-Output 'No disk is partitioned or formatted.'
if (-not $Force) {
    $answer = Read-Host 'Type YES to start'
    if ($answer -cne 'YES') { Write-Output 'Cancelled. Nothing was changed.'; exit 5 }
}

& (Join-Path $root 'scripts\bootstrap\Initialize-Deployment.ps1') -SourceMode Package -SourceRoot $root
exit $LASTEXITCODE
