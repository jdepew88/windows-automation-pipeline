@echo off
setlocal EnableExtensions
rem Windows Deployment Builder - Start Menu Organizer (maintenance).
rem Preview, apply, restore and report for the Start menu of the user who opened this tool.
rem Installed applications and their files are never removed; every change is backed up first.

set "WDB_DIR=%~dp0"
set "WDB_PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
set "WDB_DATA=%ProgramData%\WindowsDeploymentBuilder"
set "WDB_REPORTS=%WDB_DATA%\reports\start-menu"
set "WDB_BACKUPS=%WDB_DATA%\StartMenu\Backups"

rem The target user is the one who opened the tool, remembered before elevation (argument 1 after it;
rem argument 2 marks the elevated instance, so a failed elevation never loops).
if "%~1"=="" (set "WDB_TARGET=%USERDOMAIN%\%USERNAME%") else (set "WDB_TARGET=%~1")

rem Administrator check that works without the Server service (fltmc needs administrator rights).
fltmc >nul 2>&1
if errorlevel 1 (
  if /i "%~2"=="elevated" (
    echo This tool needs administrator rights and could not get them. Nothing was changed.
    pause
    exit /b 1
  )
  echo Administrator rights are needed for the Start menu of all users. Windows asks for them now.
  rem Single quotes inside the PowerShell string are doubled, so a name such as O'Brien stays intact.
  set "WDB_TARGET_PS=%WDB_TARGET:'=''%"
  setlocal EnableDelayedExpansion
  "%WDB_PS%" -NoProfile -Command "Start-Process -FilePath '%~f0' -ArgumentList ('\"' + '!WDB_TARGET_PS!' + '\"'), 'elevated' -Verb RunAs"
  endlocal
  exit /b
)

:menu
echo.
echo  Windows Deployment Builder - Start Menu Organizer
echo  Start menu of: %WDB_TARGET% and all users
echo.
echo   1  Preview (shows what would change; changes nothing)
echo   2  Apply the saved rules (backs up first)
echo   3  Restore the layout before the last change
echo   4  Restore the original layout (undo every change, newest first)
echo   5  View the last report
echo   6  Open the backups folder
echo   Q  Quit
echo.
set "WDB_CHOICE="
set /p "WDB_CHOICE=Choice: "
if /i "%WDB_CHOICE%"=="1" goto preview
if /i "%WDB_CHOICE%"=="2" goto apply
if /i "%WDB_CHOICE%"=="3" goto restore
if /i "%WDB_CHOICE%"=="4" goto restoreall
if /i "%WDB_CHOICE%"=="5" goto report
if /i "%WDB_CHOICE%"=="6" goto backups
if /i "%WDB_CHOICE%"=="Q" exit /b 0
goto menu

:preview
"%WDB_PS%" -NoProfile -ExecutionPolicy Bypass -File "%WDB_DIR%Organize-StartMenu.ps1" -Preview -ConfigPath "%WDB_DIR%start-menu-config.json" -RulesPath "%WDB_DIR%start-menu-rules.json" -TargetUser "%WDB_TARGET%" -ReportPath "%WDB_REPORTS%\preview" -BackupRoot "%WDB_BACKUPS%"
if exist "%WDB_REPORTS%\preview\start-menu-organizer.txt" start "" notepad.exe "%WDB_REPORTS%\preview\start-menu-organizer.txt"
goto menu

:apply
echo Every changed shortcut is backed up first. Installed applications are not touched.
set "WDB_OK="
set /p "WDB_OK=Apply now? (Y/N): "
if /i not "%WDB_OK%"=="Y" goto menu
"%WDB_PS%" -NoProfile -ExecutionPolicy Bypass -File "%WDB_DIR%Organize-StartMenu.ps1" -Apply -ConfigPath "%WDB_DIR%start-menu-config.json" -RulesPath "%WDB_DIR%start-menu-rules.json" -TargetUser "%WDB_TARGET%" -ReportPath "%WDB_REPORTS%" -BackupRoot "%WDB_BACKUPS%"
echo Exit code %ERRORLEVEL% (0 = done, 10 = done with warnings, 20 = nothing changed).
goto menu

:restore
set "WDB_OK="
set /p "WDB_OK=Restore the Start menu as it was before the last change? (Y/N): "
if /i not "%WDB_OK%"=="Y" goto menu
"%WDB_PS%" -NoProfile -ExecutionPolicy Bypass -File "%WDB_DIR%Organize-StartMenu.ps1" -Restore -TargetUser "%WDB_TARGET%" -ReportPath "%WDB_REPORTS%" -BackupRoot "%WDB_BACKUPS%"
echo Exit code %ERRORLEVEL%.
goto menu

:restoreall
set "WDB_OK="
set /p "WDB_OK=Undo every Start Menu Organizer change and restore the original layout? Shortcuts added since then stay. (Y/N): "
if /i not "%WDB_OK%"=="Y" goto menu
"%WDB_PS%" -NoProfile -ExecutionPolicy Bypass -File "%WDB_DIR%Organize-StartMenu.ps1" -Restore -All -TargetUser "%WDB_TARGET%" -ReportPath "%WDB_REPORTS%" -BackupRoot "%WDB_BACKUPS%"
echo Exit code %ERRORLEVEL%.
goto menu

:report
if exist "%WDB_REPORTS%\start-menu-organizer.txt" (start "" notepad.exe "%WDB_REPORTS%\start-menu-organizer.txt") else (echo No report yet.)
goto menu

:backups
if exist "%WDB_BACKUPS%" (start "" explorer.exe "%WDB_BACKUPS%") else (echo No backup yet.)
goto menu
