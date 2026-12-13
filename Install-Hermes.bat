@echo off
setlocal
rem ------------------------------------------------------------------
rem  Hermes Team Setup - install launcher (double-click)
rem  Same folder must contain: Setup-Hermes.ps1, hermes-setup.json
rem  Edit the options below, then double-click this file.
rem ------------------------------------------------------------------
set "PROFILE=standard"
set "DESKTOP=source"
set "EXTRA_FLAGS=-Portal -Gateway"

set "PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
"%PS%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0Setup-Hermes.ps1" -Mode install -SetupProfile %PROFILE% -Desktop %DESKTOP% %EXTRA_FLAGS%
set "RC=%ERRORLEVEL%"
echo.
echo Finished with exit code %RC%.  Log folder: %LOCALAPPDATA%\HermesTeamSetup\logs
echo This window closes automatically (press any key to close now).
%SystemRoot%\System32\timeout.exe /t 30 >nul
exit /b %RC%
