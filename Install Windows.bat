@echo off
:: Install Windows without USB - launcher.
:: Starts InstallWindows.ps1, which asks for administrator rights by itself.
:: Optional: "Install Windows.bat" -DryRun   (walk through everything without changing anything)
setlocal EnableExtensions DisableDelayedExpansion
title Install Windows without USB

if not exist "%~dp0InstallWindows.ps1" (
    echo InstallWindows.ps1 was not found next to this file.
    echo Download the whole repository as a .zip, extract it, and run this file again.
    pause
    exit /b 1
)

:: Use the 64-bit PowerShell even if this file was started from a 32-bit program.
set "PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if exist "%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe" set "PS=%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe"

"%PS%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0InstallWindows.ps1" %*
exit /b %ERRORLEVEL%
