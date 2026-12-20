@echo off
setlocal
rem ------------------------------------------------------------------
rem  Hermes Team Setup - APPLY TEAM CONFIG (double-click)
rem  For PCs where Hermes is ALREADY installed: re-applies only the team
rem  standard settings (provider / image-gen model / skills bundle / loop guard / team plugins).
rem  No winget/scoop updates, no hermes update, nothing is removed.
rem  Idempotent: already-applied items are reported as SKIP.
rem ------------------------------------------------------------------
set "PROFILE=standard"

set "PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
"%PS%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0Setup-Hermes.ps1" -Mode sync -SetupProfile %PROFILE%
set "RC=%ERRORLEVEL%"
echo.
echo Team config applied with exit code %RC%.  Log folder: %LOCALAPPDATA%\HermesTeamSetup\logs
echo This window closes automatically (press any key to close now).
%SystemRoot%\System32\timeout.exe /t 45 >nul
exit /b %RC%
