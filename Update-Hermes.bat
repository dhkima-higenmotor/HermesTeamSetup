@echo off
setlocal
rem ------------------------------------------------------------------
rem  Hermes Team Setup - update (double-click)
rem  Order matters: scoop update -> scoop update --all -> hermes update
rem  -> hermes desktop --build-only  (hermes update does NOT rebuild Desktop)
rem  Close running Hermes Desktop / scoop apps before running.
rem ------------------------------------------------------------------
set "DESKTOP=source"

set "PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
"%PS%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0Setup-Hermes.ps1" -Mode update -Desktop %DESKTOP%
set "RC=%ERRORLEVEL%"
echo.
echo Update finished with exit code %RC%.
echo This window closes automatically (press any key to close now).
%SystemRoot%\System32\timeout.exe /t 60 >nul
exit /b %RC%
