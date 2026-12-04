#Requires -Version 5.1
<#
    Synthetic, sanitized Start menu fixtures for the Start Menu Organizer tests.

    Creates REAL .lnk files (WScript.Shell CreateShortcut().Save()), .url files and desktop.ini files
    under a temporary base folder - never under the real Start menu:
        <Base>\Input\Machine\Start Menu\Programs     (all-users scope)
        <Base>\Input\User\Start Menu\Programs        (target-user scope)
        <Base>\Targets\...                           (dummy target files, so 'target exists' is real)
        <Base>\Outside\...                           (a junction inside Programs points here)

    The shortcut names are modelled on the owner's fifth-deployment Start menu (the archives are not on
    the development computer); targets, folders and users are invented. Nothing here is private.
#>

$script:SmfShell = $null

function Get-SmfShell {
    if (-not $script:SmfShell) { $script:SmfShell = New-Object -ComObject WScript.Shell }
    return $script:SmfShell
}

<# Target tokens: {PF} program files, {UA} user AppData, {WDB} WDB data; a leading '!' = do not create the target file. #>
function Resolve-SmfTarget {
    param([string] $Target, [hashtable] $Map)
    $t = $Target
    foreach ($k in $Map.Keys) { $t = $t.Replace($k, $Map[$k]) }
    return $t
}

function New-SmfShortcut {
    param([string] $Path, [string] $Target, [string] $Arguments = '', [string] $WorkingDirectory = '')
    $dir = [IO.Path]::GetDirectoryName($Path)
    if (-not [IO.Directory]::Exists($dir)) { [void] [IO.Directory]::CreateDirectory($dir) }
    if ($Path -like '*.url') {
        [IO.File]::WriteAllText($Path, "[InternetShortcut]`r`nURL=$Target`r`n", (New-Object Text.UTF8Encoding($false)))
        return
    }
    $s = (Get-SmfShell).CreateShortcut($Path)
    $s.TargetPath = $Target
    if ($Arguments) { $s.Arguments = $Arguments }
    if ($WorkingDirectory) { $s.WorkingDirectory = $WorkingDirectory }
    $s.Save()
}

function New-SmfDesktopIni {
    param([string] $Folder, [string[]] $Localized = @())
    if (-not [IO.Directory]::Exists($Folder)) { [void] [IO.Directory]::CreateDirectory($Folder) }
    $lines = @('[.ShellClassInfo]', 'LocalizedResourceName=@%SystemRoot%\system32\shell32.dll,-21787')
    if ($Localized.Count) { $lines += '[LocalizedFileNames]'; foreach ($l in $Localized) { $lines += "$l=@%SystemRoot%\system32\shell32.dll,-22000" } }
    $p = Join-Path $Folder 'desktop.ini'
    [IO.File]::WriteAllText($p, (($lines -join "`r`n") + "`r`n"), (New-Object Text.UnicodeEncoding($false, $true)))
    [IO.File]::SetAttributes($p, [IO.FileAttributes] 'Hidden, System')
    [IO.File]::SetAttributes($Folder, [IO.FileAttributes] 'ReadOnly')
}

<#
    The fixture's shortcuts: scope (m|u), path relative to Programs ('^' prefix: relative to the Start Menu
    root, outside Programs), target, arguments.
#>
function Get-SmfSpec {
    $sys = 'C:\Windows\System32'
    return @(
        # --- Pins, browsers, publisher prefixes (machine root) ---
        @('m', 'Microsoft Edge.lnk', '{PF}\Microsoft\Edge\Application\msedge.exe', ''),
        @('m', 'Google Chrome.lnk', '{PF}\Google\Chrome\Application\chrome.exe', ''),
        @('m', 'Google Drive.lnk', '{PF}\Google\Drive File Stream\GoogleDriveFS.exe', ''),
        @('m', 'Google Earth Pro.lnk', '{PF}\Google\Google Earth Pro\client\googleearth.exe', ''),
        @('m', 'Mozilla Firefox.lnk', '{PF}\Mozilla Firefox\firefox.exe', ''),
        @('m', 'Mozilla Thunderbird.lnk', '{PF}\Mozilla Thunderbird\thunderbird.exe', ''),
        @('m', 'Microsoft Word.lnk', '{PF}\Microsoft Office\root\Office16\WINWORD.EXE', ''),
        @('m', 'Microsoft Excel.lnk', '{PF}\Microsoft Office\root\Office16\EXCEL.EXE', ''),
        @('m', 'Microsoft PowerPoint.lnk', '{PF}\Microsoft Office\root\Office16\POWERPNT.EXE', ''),
        @('m', 'Adobe Acrobat Reader.lnk', '{PF}\Adobe\Acrobat DC\Acrobat\Acrobat.exe', ''),
        @('m', 'Adobe Creative Cloud.lnk', '{PF}\Adobe\Adobe Creative Cloud\ACC\Creative Cloud.exe', ''),
        @('m', 'TechPowerUp GPU-Z.lnk', '{PF}\GPU-Z\GPU-Z.exe', ''),
        @('m', 'Geek Uninstaller.lnk', '{PF}\Geek Uninstaller\geek.exe', ''),
        @('m', 'Discord.lnk', '{UA}\Local\Discord\Update.exe', '--processStart Discord.exe'),
        @('m', 'MPC-HC.lnk', '{PF}\K-Lite Codec Pack\MPC-HC64\mpc-hc64.exe', ''),
        @('m', 'MediaInfo.lnk', '{PF}\MediaInfo\MediaInfo.exe', ''),
        @('m', 'Audacity.lnk', '{PF}\Audacity\Audacity.exe', ''),
        @('m', 'Ollama.lnk', "$sys\config\systemprofile\AppData\Local\Programs\Ollama\ollama app.exe", ''),
        @('m', 'Localized Tool x64.lnk', '{PF}\LocTool\loctool.exe', ''),
        @('m', '^Stray Shortcut.lnk', '{PF}\Stray\stray.exe', ''),
        @('m', 'Oracle VirtualBox\Oracle VirtualBox.lnk', '{PF}\Oracle\VirtualBox\VirtualBox.exe', ''),
        @('m', 'Oracle VirtualBox\User manual (English).lnk', '{PF}\Oracle\VirtualBox\doc\UserManual.pdf', ''),
        @('m', 'Oracle VirtualBox\License (English).lnk', '{PF}\Oracle\VirtualBox\License_en_US.rtf', ''),
        # --- Flatten examples ---
        @('m', '7-Zip\7-Zip File Manager.lnk', '{PF}\7-Zip\7zFM.exe', ''),
        @('m', '7-Zip\7-Zip Help.lnk', '{PF}\7-Zip\7-zip.chm', ''),
        @('m', 'qBittorrent\qBittorrent.lnk', '{PF}\qBittorrent\qbittorrent.exe', ''),
        @('m', 'qBittorrent\Uninstall qBittorrent.lnk', '{PF}\qBittorrent\uninst.exe', ''),
        @('m', 'CPUID\CPU-Z\CPU-Z.lnk', '{PF}\CPUID\CPU-Z\cpuz.exe', ''),
        @('m', 'CPUID\CPU-Z\CPU-Z Edit Config File.lnk', "$sys\notepad.exe", '"{PF}\CPUID\CPU-Z\cpuz.ini"'),
        @('m', 'CPUID\CPU-Z\Uninstall CPU-Z.lnk', '{PF}\CPUID\CPU-Z\unins000.exe', ''),
        @('m', 'CPUID\HWMonitor\HWMonitor.lnk', '{PF}\CPUID\HWMonitor\HWMonitor.exe', ''),
        @('m', 'CPUID\HWMonitor\Uninstall HWMonitor.lnk', '{PF}\CPUID\HWMonitor\unins000.exe', ''),
        @('m', 'Ubisoft\Ubisoft Connect\Ubisoft Connect.lnk', '{PF}\Ubisoft\Ubisoft Game Launcher\UbisoftConnect.exe', ''),
        @('m', 'Ubisoft\Ubisoft Connect\Uninstall Ubisoft Connect.lnk', '{PF}\Ubisoft\Ubisoft Game Launcher\Uninstall.exe', ''),
        @('m', 'Elaborate Bytes\VirtualCloneDrive\Virtual CloneDrive.lnk', '{PF}\Elaborate Bytes\VirtualCloneDrive\VCDPrefs.exe', ''),
        @('m', 'Elaborate Bytes\VirtualCloneDrive\VirtualCloneDrive Manual.lnk', '{PF}\Elaborate Bytes\VirtualCloneDrive\vcd.pdf', ''),
        @('m', 'Elaborate Bytes\VirtualCloneDrive\Uninstall.lnk', '{PF}\Elaborate Bytes\VirtualCloneDrive\vcd-uninst.exe', ''),
        @('m', 'Total Commander\Total Commander 64 bit.lnk', '{PF}\totalcmd\TOTALCMD64.EXE', ''),
        @('m', 'Total Commander\Uninstall or Repair Total Commander.lnk', '{PF}\totalcmd\tcunin64.exe', ''),
        @('m', 'Total Commander\Total Commander Help.lnk', '{PF}\totalcmd\TOTALCMD.CHM', ''),
        @('m', 'Krita (x64)\Krita (x64).lnk', '{PF}\Krita (x64)\bin\krita.exe', ''),
        @('m', 'Krita (x64)\Uninstall Krita (x64).lnk', '{PF}\Krita (x64)\uninstall.exe', ''),
        @('m', 'Image Writer\Win32DiskImager.lnk', '{PF}\ImageWriter\Win32DiskImager.exe', ''),
        @('m', 'Image Writer\Uninstall Image Writer.lnk', '{PF}\ImageWriter\unins000.exe', ''),
        @('m', 'HandBrake\HandBrake 1.8.2.lnk', '{PF}\HandBrake\HandBrake.exe', ''),
        @('m', 'Private Internet Access\Private Internet Access.lnk', '{PF}\Private Internet Access\pia-client.exe', ''),
        @('m', 'NoMachine\NoMachine.lnk', '{PF}\NoMachine\bin\nxplayer.exe', ''),
        @('m', 'KDE Connect\KDE Connect.lnk', '{PF}\KDE Connect\bin\kdeconnect-app.exe', ''),
        @('m', 'Some Vendor\Vendor Tool.lnk', '{PF}\Some Vendor\vendortool.exe', ''),
        @('m', 'Audacity\Audacity.lnk', '{PF}\Audacity 2\Audacity.exe', ''),
        @('m', 'Advertised\Advertised Tool.lnk', 'C:\Windows\Installer\{6F2B5A10-1C3D-4E5F-8A9B-0C1D2E3F4A5B}\tool.exe', ''),
        @('m', 'Old Tool\Old Tool.lnk', '!{PF}\Old Tool\oldtool.exe', ''),
        # Review regressions: advertised shortcuts sharing one product icon; uninstall managers; user bookmarks.
        @('m', 'Contoso Suite\Contoso Editor.lnk', 'C:\Windows\Installer\{11111111-2222-3333-4444-555555555555}\ProductIcon.exe', ''),
        @('m', 'Contoso Suite\Contoso Viewer.lnk', 'C:\Windows\Installer\{11111111-2222-3333-4444-555555555555}\ProductIcon.exe', ''),
        @('m', 'IObit Uninstaller\IObit Uninstaller.lnk', '{PF}\IObit\IObit Uninstaller\IObitUninstaler.exe', ''),
        @('m', 'HiBit Uninstaller.lnk', '{PF}\HiBit Uninstaller\HiBitUninstaller.exe', ''),
        @('m', 'Wise Program Uninstaller\Wise Program Uninstaller.lnk', '{PF}\Wise\Wise Program Uninstaller\WiseProgramUninstaller.exe', ''),
        @('m', 'Acme Uninstaller.lnk', '{PF}\Acme\AcmeUninstaller.exe', ''),
        @('u', 'Dev links\MDN Web Docs.url', 'https://developer.mozilla.org/', ''),
        @('u', 'Dev links\Stack Overflow.url', 'https://stackoverflow.com/', ''),
        @('u', 'Social\My Discord Server.url', 'https://discord.com/invite/abcdef', ''),
        # --- Uninstallers and app-management tools ---
        @('m', 'Revo Uninstaller Pro\Revo Uninstaller Pro.lnk', '{PF}\VS Revo Group\Revo Uninstaller Pro\RevoUninPro.exe', ''),
        @('m', 'Revo Uninstaller Pro\Revo Uninstaller Help.lnk', '{PF}\VS Revo Group\Revo Uninstaller Pro\RevoUninProHelp.pdf', ''),
        @('m', 'Revo Uninstaller Pro\Uninstall Revo Uninstaller Pro.lnk', '{PF}\VS Revo Group\Revo Uninstaller Pro\unins000.exe', ''),
        @('m', 'BCUninstaller\BCUninstaller.lnk', '{PF}\BCUninstaller\BCUninstaller.exe', ''),
        @('m', 'BCUninstaller\Uninstall BCUninstaller.lnk', '{PF}\BCUninstaller\unins000.exe', ''),
        # --- Documentation ---
        @('m', 'Bulk Rename Utility\Bulk Rename Utility.lnk', '{PF}\Bulk Rename Utility\Bulk Rename Utility.exe', ''),
        @('m', 'Bulk Rename Utility\Bulk Rename Utility Help File.lnk', '{PF}\Bulk Rename Utility\Bulk Rename Utility.chm', ''),
        @('m', 'Bulk Rename Utility\Bulk Rename Utility Help File (PDF).lnk', '{PF}\Bulk Rename Utility\Bulk Rename Utility Manual.pdf', ''),
        @('m', 'Bulk Rename Utility\Uninstall Bulk Rename Utility.lnk', '{PF}\Bulk Rename Utility\unins000.exe', ''),
        @('m', 'Advanced IP Scanner\Advanced IP Scanner.lnk', '{PF}\Advanced IP Scanner\advanced_ip_scanner.exe', ''),
        @('m', 'Advanced IP Scanner\Advanced IP Scanner Manual.lnk', '{PF}\Advanced IP Scanner\help\advanced_ip_scanner.chm', ''),
        @('m', 'CMake\CMake (cmake-gui).lnk', '{PF}\CMake\bin\cmake-gui.exe', ''),
        @('m', 'CMake\CMake Documentation.lnk', '{PF}\CMake\doc\cmake\html\index.html', ''),
        @('m', "HWiNFO64\HWiNFO$([char] 0x00AE) 64.lnk", '{PF}\HWiNFO64\HWiNFO64.EXE', ''),
        @('m', 'HWiNFO64\HWiNFO Manual.lnk', '{PF}\HWiNFO64\HWiNFO Manual.pdf', ''),
        @('m', 'HWiNFO64\Uninstall HWiNFO64.lnk', '{PF}\HWiNFO64\unins000.exe', ''),
        @('m', 'ImgBurn\ImgBurn.lnk', '{PF}\ImgBurn\ImgBurn.exe', ''),
        @('m', 'ImgBurn\ImgBurn Read Me.lnk', '{PF}\ImgBurn\ReadMe.txt', ''),
        @('m', 'ImgBurn\Uninstall ImgBurn.lnk', '{PF}\ImgBurn\uninstall.exe', ''),
        @('m', 'KeePassXC\KeePassXC.lnk', '{PF}\KeePassXC\KeePassXC.exe', ''),
        @('m', 'KeePassXC\KeePassXC Getting Started.lnk', '{PF}\KeePassXC\docs\KeePassXC_GettingStarted.pdf', ''),
        @('m', 'KeePassXC\KeePassXC User Guide.lnk', '{PF}\KeePassXC\docs\KeePassXC_UserGuide.pdf', ''),
        @('m', 'WinRAR\WinRAR.lnk', '{PF}\WinRAR\WinRAR.exe', ''),
        @('m', 'WinRAR\WinRAR help.lnk', '{PF}\WinRAR\WinRAR.chm', ''),
        @('m', 'WinRAR\Console RAR manual.lnk', '{PF}\WinRAR\Rar.txt', ''),
        @('m', 'WinRAR\What is new in the latest version.lnk', '{PF}\WinRAR\WhatsNew.txt', ''),
        @('m', 'WinMerge\WinMerge.lnk', '{PF}\WinMerge\WinMergeU.exe', ''),
        @('m', "WinMerge\WinMerge User's Guide.url", 'https://manual.winmerge.org/', ''),
        @('m', 'WinMerge\Read Me.lnk', '{PF}\WinMerge\ReadMe.txt', ''),
        @('m', 'XnView MP\XnView MP.lnk', '{PF}\XnViewMP\xnviewmp.exe', ''),
        @('m', 'XnView MP\XnView MP Help.lnk', '{PF}\XnViewMP\XnViewMP.chm', ''),
        @('m', 'XnView MP\XnView MP Homepage.url', 'https://www.xnview.com/', ''),
        @('m', 'MKVToolNix\MKVToolNix GUI.lnk', '{PF}\MKVToolNix\mkvtoolnix-gui.exe', ''),
        @('m', 'MKVToolNix\MKVToolNix documentation.lnk', '{PF}\MKVToolNix\doc\command_line_references_and_guide.html', ''),
        @('m', 'OSFMount\OSFMount.lnk', '{PF}\OSFMount\OSFMount.exe', ''),
        @('m', 'OSFMount\OSFMount Documentation.lnk', '{PF}\OSFMount\osfmount.chm', ''),
        @('m', 'OSFMount\Uninstall OSFMount.lnk', '{PF}\OSFMount\unins000.exe', ''),
        # --- Websites ---
        @('m', 'FreeCAD 1.0\FreeCAD 1.0.lnk', '{PF}\FreeCAD 1.0\bin\FreeCAD.exe', ''),
        @('m', 'FreeCAD 1.0\FreeCAD Website.url', 'https://www.freecad.org/', ''),
        @('m', 'FreeCAD 1.0\FreeCAD Wiki.url', 'https://wiki.freecad.org/', ''),
        @('m', 'FreeCAD 1.0\Uninstall FreeCAD.lnk', '{PF}\FreeCAD 1.0\Uninstall.exe', ''),
        @('m', 'Steam\Steam.lnk', '{PF}\Steam\steam.exe', ''),
        @('m', 'Steam\Steam Support Center.url', 'https://help.steampowered.com/', ''),
        @('m', 'Mp3tag\Mp3tag.lnk', '{PF}\Mp3tag\Mp3tag.exe', ''),
        @('m', 'Mp3tag\Mp3tag Website.url', 'https://www.mp3tag.de/', ''),
        @('m', 'Mp3tag\Mp3tag Help.url', 'https://docs.mp3tag.de/', ''),
        @('m', 'Mp3tag\Uninstall Mp3tag.lnk', '{PF}\Mp3tag\Mp3tagUninstall.exe', ''),
        @('m', 'Speccy\Speccy.lnk', '{PF}\Speccy\Speccy64.exe', ''),
        @('m', 'Speccy\Speccy Homepage.url', 'https://www.ccleaner.com/speccy', ''),
        @('m', 'Kodi\Kodi.lnk', '{PF}\Kodi\kodi.exe', ''),
        @('m', 'Kodi\Kodi Online.url', 'https://kodi.tv/', ''),
        @('m', 'Kodi\Uninstall Kodi.lnk', '{PF}\Kodi\Uninstall.exe', ''),
        @('m', 'Sunshine\Sunshine.lnk', '{PF}\Sunshine\sunshine.exe', ''),
        @('m', 'Sunshine\Sunshine Documentation.url', 'https://docs.lizardbyte.dev/projects/sunshine/', ''),
        @('m', 'Sunshine\LizardByte Support.url', 'https://app.lizardbyte.dev/support', ''),
        @('m', 'Node.js\Node.js.lnk', '{PF}\nodejs\node.exe', ''),
        @('m', 'Node.js\Node.js command prompt.lnk', "$sys\cmd.exe", '/k "{PF}\nodejs\nodevars.bat"'),
        @('m', 'Node.js\Install Additional Tools for Node.js.lnk', "$sys\cmd.exe", '/c "{PF}\nodejs\install_tools.bat"'),
        @('m', 'Node.js\Node.js documentation.url', 'https://nodejs.org/docs/latest/api/', ''),
        @('m', 'Node.js\Node.js website.url', 'https://nodejs.org/', ''),
        # --- Collections ---
        @('m', 'PuTTY (64-bit)\PuTTY.lnk', '{PF}\PuTTY\putty.exe', ''),
        @('m', 'PuTTY (64-bit)\PuTTYgen.lnk', '{PF}\PuTTY\puttygen.exe', ''),
        @('m', 'PuTTY (64-bit)\Pageant.lnk', '{PF}\PuTTY\pageant.exe', ''),
        @('m', 'PuTTY (64-bit)\PSFTP.lnk', '{PF}\PuTTY\psftp.exe', ''),
        @('m', 'PuTTY (64-bit)\PuTTY Manual.lnk', '{PF}\PuTTY\putty.chm', ''),
        @('m', 'PuTTY (64-bit)\PuTTY Web Site.lnk', '{PF}\PuTTY\website.url', ''),
        @('m', 'Total Commander\Total Commander Website.lnk', 'https://www.ghisler.com/', ''),
        @('m', 'Git\Git Bash.lnk', '{PF}\Git\git-bash.exe', '--cd-to-home'),
        @('m', 'Git\Git CMD.lnk', '{PF}\Git\git-cmd.exe', '--cd-to-home'),
        @('m', 'Git\Git GUI.lnk', '{PF}\Git\cmd\git-gui.exe', ''),
        @('m', 'Git\Git FAQs (online).url', 'https://github.com/git-for-windows/git/wiki/FAQ', ''),
        @('m', 'Git\Git Release Notes.lnk', '{PF}\Git\ReleaseNotes.html', ''),
        @('m', 'Python 3.12\Python 3.12 (64-bit).lnk', '{PF}\Python312\python.exe', ''),
        @('m', 'Python 3.12\IDLE (Python 3.12 64-bit).lnk', '{PF}\Python312\pythonw.exe', '"{PF}\Python312\Lib\idlelib\idle.pyw"'),
        @('m', 'Python 3.12\Python 3.12 Manuals (64-bit).lnk', '{PF}\Python312\Doc\python3120.chm', ''),
        @('m', 'Python 3.12\Python 3.12 Module Docs (64-bit).lnk', '{PF}\Python312\python.exe', '-m pydoc -b'),
        @('m', 'Python 3.14\Python 3.14 (64-bit).lnk', '{PF}\Python314\python.exe', ''),
        @('m', 'Python 3.14\IDLE (Python 3.14 64-bit).lnk', '{PF}\Python314\pythonw.exe', '"{PF}\Python314\Lib\idlelib\idle.pyw"'),
        @('m', 'Python 3.14\Python 3.14 Manuals (64-bit).url', 'https://docs.python.org/3.14/', ''),
        @('m', 'Python 3.14\Python 3.14 Module Docs (64-bit).lnk', '{PF}\Python314\python.exe', '-m pydoc -b'),
        @('m', 'LibreOffice\LibreOffice.lnk', '{PF}\LibreOffice\program\soffice.exe', ''),
        @('m', 'LibreOffice\LibreOffice Writer.lnk', '{PF}\LibreOffice\program\swriter.exe', ''),
        @('m', 'LibreOffice\LibreOffice Calc.lnk', '{PF}\LibreOffice\program\scalc.exe', ''),
        @('m', 'LibreOffice\LibreOffice Impress.lnk', '{PF}\LibreOffice\program\simpress.exe', ''),
        @('m', 'LibreOffice\LibreOffice Draw.lnk', '{PF}\LibreOffice\program\sdraw.exe', ''),
        @('m', 'LibreOffice\LibreOffice Base.lnk', '{PF}\LibreOffice\program\sbase.exe', ''),
        @('m', 'LibreOffice\LibreOffice Math.lnk', '{PF}\LibreOffice\program\smath.exe', ''),
        @('m', 'LibreOffice\LibreOffice (Safe Mode).lnk', '{PF}\LibreOffice\program\soffice.exe', '--safe-mode'),
        @('m', 'calibre 64bit - E-book management\calibre 64bit - E-book management.lnk', '{PF}\Calibre2\calibre.exe', ''),
        @('m', 'calibre 64bit - E-book management\E-book viewer.lnk', '{PF}\Calibre2\ebook-viewer.exe', ''),
        @('m', 'calibre 64bit - E-book management\E-book editor.lnk', '{PF}\Calibre2\ebook-edit.exe', ''),
        @('m', 'calibre 64bit - E-book management\LRF viewer.lnk', '{PF}\Calibre2\lrfviewer.exe', ''),
        @('m', 'calibre 64bit - E-book management\Get Involved.url', 'https://calibre-ebook.com/get-involved', ''),
        @('m', 'calibre 64bit - E-book management\User Manual.url', 'https://manual.calibre-ebook.com/', ''),
        @('m', 'PostgreSQL 16\pgAdmin 4.lnk', '{PF}\PostgreSQL\16\pgAdmin 4\runtime\pgAdmin4.exe', ''),
        @('m', 'PostgreSQL 16\SQL Shell (psql).lnk', '{PF}\PostgreSQL\16\scripts\runpsql.bat', ''),
        @('m', 'PostgreSQL 16\Application Stack Builder.lnk', '{PF}\PostgreSQL\16\bin\stackbuilder.exe', ''),
        @('m', 'PostgreSQL 16\Reload Configuration.lnk', '{PF}\PostgreSQL\16\scripts\reload.bat', ''),
        @('m', 'PostgreSQL 16\Documentation\PostgreSQL documentation.url', 'https://www.postgresql.org/docs/16/', ''),
        @('m', 'MobaXterm\MobaXterm.lnk', '{PF}\Mobatek\MobaXterm\MobaXterm.exe', ''),
        @('m', 'MobaXterm\MobaDiff.lnk', '{PF}\Mobatek\MobaXterm\MobaXterm.exe', '-diff'),
        @('m', 'MobaXterm\MobaTextEditor.lnk', '{PF}\Mobatek\MobaXterm\MobaXterm.exe', '-edit'),
        @('m', 'MobaXterm\MobaXterm Website.url', 'https://mobaxterm.mobatek.net/', ''),
        @('m', 'VeraCrypt\VeraCrypt.lnk', '{PF}\VeraCrypt\VeraCrypt.exe', ''),
        @('m', 'VeraCrypt\VeraCryptExpander.lnk', '{PF}\VeraCrypt\VeraCryptExpander.exe', ''),
        @('m', 'VeraCrypt\VeraCrypt Website.url', 'https://www.veracrypt.fr/', ''),
        @('m', "VeraCrypt\VeraCrypt User's Guide.lnk", '{PF}\VeraCrypt\VeraCrypt User Guide.pdf', ''),
        @('m', 'VeraCrypt\Uninstall VeraCrypt.lnk', '{PF}\VeraCrypt\VeraCrypt Setup.exe', '/u'),
        @('m', 'Inkscape\Inkscape.lnk', '{PF}\Inkscape\bin\inkscape.exe', ''),
        @('m', 'Inkscape\Inkview.lnk', '{PF}\Inkscape\bin\inkview.exe', ''),
        @('m', 'K-Lite Codec Pack\Codec Tweak Tool.lnk', '{PF}\K-Lite Codec Pack\Tools\CodecTweakTool.exe', ''),
        @('m', 'K-Lite Codec Pack\MPC-HC x64.lnk', '{PF}\K-Lite Codec Pack\MPC-HC64\mpc-hc64.exe', ''),
        @('m', 'K-Lite Codec Pack\MediaInfo.lnk', '{PF}\K-Lite Codec Pack\Tools\mediainfo\MediaInfo.exe', ''),
        @('m', 'K-Lite Codec Pack\Configuration\LAV Video Configuration.lnk', '{PF}\K-Lite Codec Pack\Filters\LAV\LAVFilters.exe', 'video'),
        @('m', 'K-Lite Codec Pack\Uninstall K-Lite Codec Pack.lnk', '{PF}\K-Lite Codec Pack\unins000.exe', ''),
        @('m', 'VB Audio\Voicemeeter\Voicemeeter.lnk', '{PF}\VB\Voicemeeter\voicemeeter.exe', ''),
        @('m', 'VB Audio\Voicemeeter\Voicemeeter x64.lnk', '{PF}\VB\Voicemeeter\voicemeeter_x64.exe', ''),
        @('m', 'Autodesk\Autodesk Access User Interface.lnk', '{PF}\Autodesk\AdODIS\V1\Access\AdskAccessUIHost.exe', ''),
        @('m', 'Autodesk Access\Autodesk Access User Interface.lnk', '{PF}\Autodesk\AdODIS\V1\Access\AdskAccessUIHost.exe', ''),
        # --- Alternate launch modes (aggressive) ---
        @('m', 'VideoLAN\VLC media player.lnk', '{PF}\VideoLAN\VLC\vlc.exe', ''),
        @('m', 'VideoLAN\VLC media player skinned.lnk', '{PF}\VideoLAN\VLC\vlc.exe', '--intf skins'),
        @('m', 'VideoLAN\VLC media player - reset preferences and cache files.lnk', '{PF}\VideoLAN\VLC\vlc.exe', '--reset-config --reset-plugins-cache vlc://quit'),
        @('m', 'VideoLAN\Documentation.url', 'https://www.videolan.org/doc/', ''),
        @('m', 'VideoLAN\VideoLAN Website.url', 'https://www.videolan.org/', ''),
        @('m', 'VideoLAN\Release Notes.lnk', '{PF}\VideoLAN\VLC\NEWS.txt', ''),
        @('m', 'REAPER (x64)\REAPER (x64).lnk', '{PF}\REAPER (x64)\reaper.exe', ''),
        @('m', 'REAPER (x64)\REAPER (x64) (reset configuration to factory defaults).lnk', '{PF}\REAPER (x64)\reaper.exe', '-resetconfig'),
        @('m', 'REAPER (x64)\REAPER (x64) (create new project).lnk', '{PF}\REAPER (x64)\reaper.exe', '-new'),
        @('m', 'REAPER (x64)\REAPER (x64) (ReWire slave mode).lnk', '{PF}\REAPER (x64)\reaper.exe', '-rewire'),
        @('m', 'REAPER (x64)\REAPER (x64) (show audio configuration on startup).lnk', '{PF}\REAPER (x64)\reaper.exe', '-audiocfg'),
        @('m', 'REAPER (x64)\Uninstall REAPER.lnk', '{PF}\REAPER (x64)\Uninstall.exe', ''),
        @('m', 'BleachBit\BleachBit.lnk', '{PF}\BleachBit\bleachbit.exe', ''),
        @('m', 'BleachBit\BleachBit (Debugging terminal).lnk', '{PF}\BleachBit\bleachbit_console.exe', ''),
        @('m', 'BleachBit\Uninstall BleachBit.lnk', '{PF}\BleachBit\uninstall.exe', ''),
        @('m', 'Playnite\Playnite.lnk', '{PF}\Playnite\Playnite.DesktopApp.exe', ''),
        @('m', 'Playnite\Playnite (Safe Mode).lnk', '{PF}\Playnite\Playnite.DesktopApp.exe', '--safestartup'),
        @('m', 'SABnzbd\SABnzbd.lnk', '{PF}\SABnzbd\SABnzbd.exe', ''),
        @('m', 'SABnzbd\SABnzbd - SafeMode.lnk', '{PF}\SABnzbd\SABnzbd.exe', '--server 127.0.0.1:8080 -b1'),
        @('m', 'SABnzbd\Uninstall.lnk', '{PF}\SABnzbd\uninstall.exe', ''),
        @('m', 'ScummVM\ScummVM.lnk', '{PF}\ScummVM\scummvm.exe', '--no-console'),
        @('m', 'ScummVM\ScummVM (console).lnk', '{PF}\ScummVM\scummvm.exe', ''),
        @('m', 'ScummVM\Saved Games\Saved Games.lnk', '#{PF}\ScummVM\Saved', ''),
        @('m', 'Retro Racer [GOG.com]\Uninstall Retro Racer.lnk', '{PF}\GOG Games\Retro Racer\unins000.exe', ''),
        @('m', 'Retro Racer [GOG.com]\Documents\Manual.lnk', '{PF}\GOG Games\Retro Racer\manual.pdf', ''),
        @('m', 'Retro Racer [GOG.com]\Documents\Support.url', 'https://support.gog.com/hc/retro_racer', ''),
        @('m', 'Retro Racer [GOG.com]\Tools\Graphic Mode Setup.lnk', '{PF}\GOG Games\Retro Racer\setup_gfx.exe', ''),
        @('m', 'Retro Racer.lnk', '{PF}\GOG Games\Retro Racer\racer.exe', ''),
        @('m', 'SUPERAntiSpyware\SUPERAntiSpyware.lnk', '{PF}\SUPERAntiSpyware\SUPERAntiSpyware.exe', ''),
        @('m', 'SUPERAntiSpyware\SUPERAntiSpyware (Alternate Start).lnk', '{PF}\SUPERAntiSpyware\SAS_alt.exe', ''),
        @('m', 'PeaZip\PeaZip.lnk', '{PF}\PeaZip\peazip.exe', ''),
        @('m', 'PeaZip\Add to archive.lnk', '{PF}\PeaZip\peazip.exe', '-add2archive'),
        @('m', 'PeaZip\Extract here.lnk', '{PF}\PeaZip\peazip.exe', '-ext2here'),
        @('m', 'TreeSize Free\TreeSize Free.lnk', '{PF}\JAM Software\TreeSize Free\TreeSizeFree.exe', ''),
        @('m', 'TreeSize Free\TreeSize Free (Administrator).lnk', '{PF}\JAM Software\TreeSize Free\TreeSizeFree.exe', ''),
        @('m', 'ONLYOFFICE\ONLYOFFICE.lnk', '{PF}\ONLYOFFICE\DesktopEditors\DesktopEditors.exe', ''),
        @('m', 'ONLYOFFICE\ONLYOFFICE Document.lnk', '{PF}\ONLYOFFICE\DesktopEditors\DesktopEditors.exe', '--new:word'),
        @('m', 'ONLYOFFICE\ONLYOFFICE Spreadsheet.lnk', '{PF}\ONLYOFFICE\DesktopEditors\DesktopEditors.exe', '--new:cell'),
        @('m', 'ONLYOFFICE\ONLYOFFICE Presentation.lnk', '{PF}\ONLYOFFICE\DesktopEditors\DesktopEditors.exe', '--new:slide'),
        # --- Protected ---
        @('m', 'Accessibility\Magnify.lnk', "$sys\magnify.exe", ''),
        @('m', 'Accessibility\Narrator.lnk', "$sys\narrator.exe", ''),
        @('m', 'Accessories\Remote Desktop Connection.lnk', "$sys\mstsc.exe", ''),
        @('m', 'Administrative Tools\Event Viewer.lnk', "$sys\eventvwr.msc", ''),
        @('m', 'Administrative Tools\ODBC Data Sources (32-bit).lnk', 'C:\Windows\SysWOW64\odbcad32.exe', ''),
        @('m', 'Administrative Tools\ODBC Data Sources (64-bit).lnk', "$sys\odbcad32.exe", ''),
        @('m', 'Startup\Machine Startup Helper.lnk', '{PF}\Helper\helper.exe', ''),
        @('m', 'Windows Deployment Builder\WDB Deployment Status.lnk', '{WDB}\Status.cmd', ''),
        # (A .cmd target, not powershell.exe -File: antivirus scans such shortcuts for many seconds.)
        @('m', 'Windows Deployment Builder\WDB Start Menu Organizer.lnk', '{WDB}\start-menu\Start Menu Organizer.cmd', ''),
        @('m', 'WDB Report.lnk', '{WDB}\reports\deployment-report.html', ''),
        # --- User scope ---
        @('u', 'Discord Inc\Discord.lnk', '{UA}\Local\Discord\Update.exe', '--processStart Discord.exe'),
        @('u', 'KDE Connect.lnk', '{PF}\KDE Connect\bin\kdeconnect-app.exe', ''),
        @('u', 'ImgBurn.lnk', '{PF}\ImgBurn\ImgBurn.exe', ''),
        @('u', 'WinRAR\WinRAR.lnk', '{PF}\WinRAR\WinRAR.exe', ''),
        @('u', 'Viber.lnk', '{UA}\Local\Viber\Viber.exe', ''),
        @('u', 'Viber\Viber.lnk', '{UA}\Local\Viber\Viber.exe', ''),
        @('u', 'Viber\Viber Compatibility Mode.lnk', '{UA}\Local\Viber\Viber.exe', '-compatibility-mode'),
        @('u', 'Ollama\Ollama.lnk', '{UA}\Local\Programs\Ollama\ollama app.exe', ''),
        @('u', 'Google Chrome Canary.lnk', '{UA}\Local\Google\Chrome SxS\Application\chrome.exe', ''),
        @('u', 'Google Chrome (Profile 2).lnk', '{PF}\Google\Chrome\Application\chrome.exe', '--profile-directory="Profile 2"'),
        @('u', 'Google Quick Share.lnk', '{PF}\Google\NearbyShare\nearby_share.exe', ''),
        @('u', 'Chrome Apps\YouTube.lnk', '{PF}\Google\Chrome\Application\chrome_proxy.exe', '--profile-directory=Default --app-id=agimnkijcaahngcdmfeangaknmldooml'),
        @('u', 'My Bank.url', 'https://bank.example.com/login', ''),
        @('u', 'Zoom\Zoom Workplace.lnk', '{UA}\Roaming\Zoom\bin\Zoom.exe', ''),
        @('u', 'Zoom\Uninstall Zoom.lnk', '{UA}\Roaming\Zoom\uninstall\Installer.exe', '/uninstall'),
        @('u', 'Some MSI App\Some MSI App.lnk', '{PF}\SomeMsiApp\app.exe', ''),
        @('u', 'Some MSI App\Uninstall Some MSI App.lnk', "$sys\msiexec.exe", '/x {0A1B2C3D-1111-2222-3333-444455556666}'),
        @('u', 'File Explorer.lnk', 'C:\Windows\explorer.exe', ''),
        @('u', 'System Tools\Command Prompt.lnk', "$sys\cmd.exe", ''),
        @('u', 'System Tools\Control Panel.lnk', '::{26EE0668-A00A-44D7-9371-BEB064C98683}', ''),
        @('u', 'Windows PowerShell\Windows PowerShell.lnk', "$sys\WindowsPowerShell\v1.0\powershell.exe", ''),
        @('u', 'Windows PowerShell\Windows PowerShell (x86).lnk', 'C:\Windows\SysWOW64\WindowsPowerShell\v1.0\powershell.exe', ''),
        @('u', 'Startup\User Startup App.lnk', '{UA}\Local\StartupApp\app.exe', '')
    )
}

<# Builds the fixture. Returns @{ base; inputRoot; machine; user; machinePrograms; userPrograms; targets; outside; junction }. #>
function New-StartMenuFixture {
    param([string] $Base)
    $in = Join-Path $Base 'Input'
    $fx = @{ base = $Base; inputRoot = $in; machine = (Join-Path $in 'Machine\Start Menu'); user = (Join-Path $in 'User\Start Menu'); targets = (Join-Path $Base 'Targets'); outside = (Join-Path $Base 'Outside') }
    $fx.machinePrograms = Join-Path $fx.machine 'Programs'
    $fx.userPrograms = Join-Path $fx.user 'Programs'
    $map = @{ '{PF}' = (Join-Path $fx.targets 'Program Files'); '{UA}' = (Join-Path $fx.targets 'Users\owner\AppData'); '{WDB}' = (Join-Path $fx.targets 'ProgramData\WindowsDeploymentBuilder') }
    [void] [IO.Directory]::CreateDirectory($fx.machinePrograms)
    [void] [IO.Directory]::CreateDirectory($fx.userPrograms)
    foreach ($s in (Get-SmfSpec)) {
        $scopeRoot = $(if ($s[0] -eq 'm') { $fx.machine } else { $fx.user })
        $rel = $s[1]
        $path = $(if ($rel.StartsWith('^')) { Join-Path $scopeRoot $rel.Substring(1) } else { Join-Path (Join-Path $scopeRoot 'Programs') $rel })
        $create = -not $s[2].StartsWith('!')
        $folderTarget = $s[2].StartsWith('#')
        $target = Resolve-SmfTarget ($s[2].TrimStart('!', '#')) $map
        $args2 = Resolve-SmfTarget $s[3] $map
        if ($folderTarget) { [void] [IO.Directory]::CreateDirectory($target) }
        elseif ($create -and $target.StartsWith($fx.targets) -and -not [IO.File]::Exists($target)) {
            [void] [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
            if ($target -like '*.url') { [IO.File]::WriteAllText($target, "[InternetShortcut]`r`nURL=https://www.chiark.greenend.org.uk/~sgtatham/putty/`r`n") }
            else { [IO.File]::WriteAllText($target, 'dummy target') }
        }
        New-SmfShortcut $path $target $args2
    }
    # Non-shortcut file keeps its folder alive; desktop.ini files like Windows writes them.
    [IO.File]::WriteAllText((Join-Path $fx.machinePrograms 'Some Vendor\notes.txt'), 'vendor notes')
    New-SmfDesktopIni $fx.machinePrograms @('Localized Tool x64.lnk')
    New-SmfDesktopIni (Join-Path $fx.machinePrograms '7-Zip')
    New-SmfDesktopIni (Join-Path $fx.machinePrograms 'Accessories')
    New-SmfDesktopIni $fx.userPrograms
    New-SmfDesktopIni (Join-Path $fx.userPrograms 'System Tools') @('Command Prompt.lnk')
    # Packaged apps (fixture mode reads this instead of Get-StartApps).
    $pk = '{ "apps": [ { "name": "Microsoft Store", "appId": "Microsoft.WindowsStore_8wekyb3d8bbwe!App" }, { "name": "Settings", "appId": "windows.immersivecontrolpanel_cw5n1h2txyewy!microsoft.windows.immersivecontrolpanel" }, { "name": "WhatsApp", "appId": "5319275A.WhatsAppDesktop_cv1g1gvanyjgm!App" } ] }'
    [IO.File]::WriteAllText((Join-Path $in 'packaged-apps.json'), $pk)
    # A junction inside Programs that points outside the permitted roots.
    [void] [IO.Directory]::CreateDirectory($fx.outside)
    New-SmfShortcut (Join-Path $fx.outside 'Outside App.lnk') (Join-Path $map['{PF}'] 'Outside\outside.exe')
    New-SmfShortcut (Join-Path $fx.outside 'Uninstall Outside.lnk') (Join-Path $map['{PF}'] 'Outside\unins000.exe')
    $fx.junction = Join-Path $fx.machinePrograms 'Linked Apps'
    $null = New-Item -ItemType Junction -Path $fx.junction -Value $fx.outside
    return $fx
}

<# ~$Apps x 5 shortcuts (application, uninstaller, help, website, alternate) across both scopes. #>
function New-StartMenuLargeFixture {
    param([string] $Base, [int] $Apps = 100)
    $in = Join-Path $Base 'Input'
    $pf = Join-Path $Base 'Targets\Program Files'
    $fx = @{ base = $Base; inputRoot = $in; machine = (Join-Path $in 'Machine\Start Menu'); user = (Join-Path $in 'User\Start Menu') }
    for ($i = 1; $i -le $Apps; $i++) {
        $scopeRoot = $(if ($i % 4 -eq 0) { $fx.user } else { $fx.machine })
        $name = 'Generated App {0:D3}' -f $i
        $dir = Join-Path $scopeRoot "Programs\Vendor $i\$name"
        $tdir = Join-Path $pf "Vendor $i"
        [void] [IO.Directory]::CreateDirectory($tdir)
        foreach ($f in 'app.exe', 'unins000.exe', 'help.chm') { [IO.File]::WriteAllText((Join-Path $tdir $f), 'x') }
        New-SmfShortcut (Join-Path $dir "$name x64.lnk") (Join-Path $tdir 'app.exe')
        New-SmfShortcut (Join-Path $dir "Uninstall $name.lnk") (Join-Path $tdir 'unins000.exe')
        New-SmfShortcut (Join-Path $dir "$name Help.lnk") (Join-Path $tdir 'help.chm')
        New-SmfShortcut (Join-Path $dir "$name Website.url") "https://vendor$i.example.com/"
        New-SmfShortcut (Join-Path $dir "$name Settings.lnk") (Join-Path $tdir 'app.exe') '--settings'
    }
    return $fx
}

<# Removes a fixture: junctions first (never followed), then the tree. #>
function Remove-StartMenuFixture {
    param([string] $Base)
    if (-not $Base -or -not [IO.Directory]::Exists($Base)) { return }
    $stack = New-Object Collections.Generic.Stack[string]
    $stack.Push($Base)
    while ($stack.Count) {
        $d = $stack.Pop()
        foreach ($sub in (New-Object IO.DirectoryInfo($d)).GetDirectories()) {
            if (($sub.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { [IO.Directory]::Delete($sub.FullName, $false) } else { $stack.Push($sub.FullName) }
        }
    }
    foreach ($f in @(Get-ChildItem -LiteralPath $Base -Recurse -Force)) { try { $f.Attributes = 'Normal' } catch { } }
    Remove-Item -LiteralPath $Base -Recurse -Force -ErrorAction SilentlyContinue
}

<# Path -> SHA-256 of every file below $Root (junctions not followed), plus folders as 'DIR'. #>
function Get-StartMenuTreeState {
    param([string] $Root)
    $state = @{}
    if (-not [IO.Directory]::Exists($Root)) { return $state }
    $stack = New-Object Collections.Generic.Stack[string]
    $stack.Push($Root)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        while ($stack.Count) {
            $d = $stack.Pop()
            $di = New-Object IO.DirectoryInfo($d)
            foreach ($sub in $di.GetDirectories()) {
                $rel = $sub.FullName.Substring($Root.Length)
                if (($sub.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { $state[$rel] = 'JUNCTION'; continue }
                $state[$rel] = 'DIR'
                $stack.Push($sub.FullName)
            }
            foreach ($f in $di.GetFiles()) { $state[$f.FullName.Substring($Root.Length)] = [BitConverter]::ToString($sha.ComputeHash([IO.File]::ReadAllBytes($f.FullName))) }
        }
    } finally { $sha.Dispose() }
    return $state
}

function Compare-StartMenuTreeState {
    param([hashtable] $A, [hashtable] $B)
    $diff = New-Object Collections.Generic.List[string]
    foreach ($k in $A.Keys) { if (-not $B.ContainsKey($k)) { $diff.Add("missing $k") } elseif ($A[$k] -ne $B[$k]) { $diff.Add("changed $k") } }
    foreach ($k in $B.Keys) { if (-not $A.ContainsKey($k)) { $diff.Add("added $k") } }
    return , $diff
}

<# The fixture's before/after layout as Markdown, from an actual preview report (relative paths only). #>
function Format-StartMenuFixturePreview {
    param($Report, [string] $InputRoot)
    $rel = {
        param([string] $p)
        if (-not $p) { return '' }
        foreach ($r in @($Report.roots)) { if ($p.StartsWith($r.path, [StringComparison]::OrdinalIgnoreCase)) { return $p.Substring($r.path.Length).TrimStart('\') } }
        return '(outside)'
    }
    $l = New-Object Collections.Generic.List[string]
    $l.Add('# Start Menu Organizer: fixture preview')
    $l.Add('')
    $l.Add('Generated by `tests/powershell/StartMenu.Tests.ps1 -WritePreviewDoc` from an actual `-Preview` run of')
    $l.Add("``Organize-StartMenu.ps1`` (mode **$($Report.mode)**, owner defaults: every option on) against the synthetic fixture of")
    $l.Add('`tests/powershell/StartMenuFixture.ps1`. The fixture is modelled on the shortcut names of the owner''s')
    $l.Add('fifth deployment; targets, folders and users are invented. **This is not the owner''s real Start menu**:')
    $l.Add('the real preview must run on the test PC (see `physical-test.md`).')
    $l.Add('')
    $l.Add('## Counts')
    $l.Add('')
    $l.Add('| Count | Value |')
    $l.Add('| --- | --- |')
    foreach ($k in $Report.counts.Keys) { $l.Add("| $k | $($Report.counts[$k]) |") }
    foreach ($scope in 'machine', 'user') {
        $acts = @($Report.actions | Where-Object { $_.scope -eq $scope -and $_.type -ne 'folder' })
        $l.Add('')
        $l.Add("## $(if ($scope -eq 'machine') { 'All users (machine)' } else { 'Target user' }): before and after")
        $l.Add('')
        $l.Add('### Before')
        $l.Add('')
        $l.Add('```')
        foreach ($a in @($acts | Sort-Object { $_.relativePath })) { $l.Add($a.relativePath) }
        $l.Add('```')
        $l.Add('')
        $l.Add('### After (projected by the preview)')
        $l.Add('')
        $l.Add('```')
        $after = @($acts | Where-Object { $_.action -ne 'remove' } | ForEach-Object { if ($_.action -in 'move', 'rename') { & $rel $_.destination } else { $_.relativePath } } | Sort-Object)
        foreach ($a in $after) { $l.Add($a) }
        $l.Add('```')
        $l.Add('')
        $l.Add('### Changes and notes')
        $l.Add('')
        $l.Add('| Shortcut | Kind | Action | Destination | Reason |')
        $l.Add('| --- | --- | --- | --- | --- |')
        foreach ($a in @($Report.actions | Where-Object { $_.scope -eq $scope } | Sort-Object { $_.relativePath })) {
            if ($a.action -eq 'keep' -and -not $a.reason) { continue }
            $l.Add(("| {0} | {1} | {2} | {3} | {4} |" -f $a.relativePath, $a.kind, $a.action, (& $rel $a.destination), ($a.reason -replace '\|', '/')))
        }
    }
    $l.Add('')
    $l.Add('## Not changed and reported')
    $l.Add('')
    foreach ($c in @($Report.collisions)) { $l.Add("- Collision: $(& $rel $c.path) -> $(& $rel $c.destination): $($c.reason)") }
    foreach ($x in @($Report.reparsePoints)) { $l.Add("- Reparse point skipped: $($x.relativePath)") }
    foreach ($x in @($Report.systemProfileTargets)) { $l.Add("- SYSTEM-profile target kept: $(& $rel $x.path)") }
    $l.Add("- Packaged apps: $($Report.packagedApps.count). $($Report.packagedApps.note)")
    return ($l -join "`n") + "`n"
}
