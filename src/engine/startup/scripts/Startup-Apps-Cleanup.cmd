@echo off
setlocal EnableExtensions
rem Windows Deployment Builder - Startup Apps Cleanup (maintenance).
rem Preview, apply, restore and report for the startup applications of the user who opened this tool.
rem Entries are disabled the way Task Manager does it, never deleted; every change is backed up first.

set "WDB_DIR=%~dp0"
set "WDB_PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
set "WDB_DATA=%ProgramData%\WindowsDeploymentBuilder"
rem Maintenance runs keep their own reports; the deployment's own startup report is never overwritten.
set "WDB_REPORTS=%WDB_DATA%\reports\startup\maintenance"
set "WDB_BACKUPS=%WDB_DATA%\Startup\Backups"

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
  echo Administrator rights are needed for the startup entries of all users. Windows asks for them now.
  rem Single quotes inside the PowerShell string are doubled, so a name such as O'Brien stays intact.
  set "WDB_TARGET_PS=%WDB_TARGET:'=''%"
  setlocal EnableDelayedExpansion
  "%WDB_PS%" -NoProfile -Command "Start-Process -FilePath '%~f0' -ArgumentList ('\"' + '!WDB_TARGET_PS!' + '\"'), 'elevated' -Verb RunAs"
  endlocal
  exit /b
)

:menu
echo.
echo  Windows Deployment Builder - Startup Apps Cleanup
echo  Startup applications of: %WDB_TARGET% and all users
echo.
echo   1  Preview (shows what would be disabled; changes nothing)
echo   2  Disable ordinary startup applications again (backs up first)
echo   3  Undo the last change
echo   4  Undo every change (restore the original startup settings)
echo   5  View the last report
echo   Q  Quit
echo.
echo  Tip: single apps can also be turned on or off in Settings, Apps, Startup.
echo.
set "WDB_CHOICE="
set /p "WDB_CHOICE=Choice: "
if /i "%WDB_CHOICE%"=="1" goto preview
if /i "%WDB_CHOICE%"=="2" goto apply
if /i "%WDB_CHOICE%"=="3" goto restore
if /i "%WDB_CHOICE%"=="4" goto restoreall
if /i "%WDB_CHOICE%"=="5" goto report
if /i "%WDB_CHOICE%"=="Q" exit /b 0
goto menu

:preview
"%WDB_PS%" -NoProfile -ExecutionPolicy Bypass -File "%WDB_DIR%Invoke-StartupCleanup.ps1" -Preview -ConfigPath "%WDB_DIR%startup-config.json" -RulesPath "%WDB_DIR%startup-rules.json" -TargetUser "%WDB_TARGET%" -ReportPath "%WDB_REPORTS%\preview" -BackupRoot "%WDB_BACKUPS%"
if exist "%WDB_REPORTS%\preview\startup-cleanup.txt" start "" notepad.exe "%WDB_REPORTS%\preview\startup-cleanup.txt"
goto menu

:apply
"%WDB_PS%" -NoProfile -ExecutionPolicy Bypass -File "%WDB_DIR%Invoke-StartupCleanup.ps1" -Apply -ConfigPath "%WDB_DIR%startup-config.json" -RulesPath "%WDB_DIR%startup-rules.json" -TargetUser "%WDB_TARGET%" -ReportPath "%WDB_REPORTS%" -BackupRoot "%WDB_BACKUPS%"
echo Exit code %ERRORLEVEL% (0 = done, 10 = done with warnings, 20 = nothing changed).
goto menu

:restore
"%WDB_PS%" -NoProfile -ExecutionPolicy Bypass -File "%WDB_DIR%Invoke-StartupCleanup.ps1" -Restore -TargetUser "%WDB_TARGET%" -ReportPath "%WDB_REPORTS%" -BackupRoot "%WDB_BACKUPS%"
echo Exit code %ERRORLEVEL%.
goto menu

:restoreall
set "WDB_OK="
set /p "WDB_OK=Restore the original startup settings (undo every change)? (Y/N): "
if /i not "%WDB_OK%"=="Y" goto menu
"%WDB_PS%" -NoProfile -ExecutionPolicy Bypass -File "%WDB_DIR%Invoke-StartupCleanup.ps1" -Restore -All -TargetUser "%WDB_TARGET%" -ReportPath "%WDB_REPORTS%" -BackupRoot "%WDB_BACKUPS%"
echo Exit code %ERRORLEVEL%.
goto menu

:report
if exist "%WDB_REPORTS%\startup-cleanup.txt" (start "" notepad.exe "%WDB_REPORTS%\startup-cleanup.txt") else (echo No report yet.)
goto menu
