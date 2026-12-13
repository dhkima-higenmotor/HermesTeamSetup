@echo off
setlocal
rem ------------------------------------------------------------------
rem  Hermes Team Setup - status check (read-only, double-click)
rem  Nothing is installed or changed by this script.
rem ------------------------------------------------------------------
set "PROFILE=standard"

set "PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
"%PS%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0Setup-Hermes.ps1" -Mode check -SetupProfile %PROFILE%
set "RC=%ERRORLEVEL%"
echo.
echo Check finished with exit code %RC%.
echo This window closes automatically (press any key to close now).
%SystemRoot%\System32\timeout.exe /t 45 >nul
exit /b %RC%
