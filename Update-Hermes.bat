@echo off
setlocal
rem ------------------------------------------------------------------
rem  Hermes Team Setup - FULL SYSTEM UPDATE (double-click)
rem  Order: winget upgrade -> scoop (itself/buckets/apps) -> hermes update
rem  -> hermes desktop --build-only -> re-apply team config (provider/image/skills/guard/plugins)
rem  -> relaunch programs that were closed for the update
rem  Running update targets are closed gracefully and relaunched automatically.
rem  Self-kill guard: when launched from inside a Hermes session the gateway is
rem  NOT touched and the 'hermes update' step is SKIPPED (hermes update stops
rem  the gateway itself and would cascade-kill this script). For full
rem  automation run from an external terminal (double-click outside Hermes).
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
