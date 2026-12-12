@echo off
rem =====================================================================
rem  RDP multi-user skill - one-time elevation channel installer
rem
rem  Double-click this ONCE. It registers a scheduled task that runs the
rem  skill with full administrator rights. After that, the agent can do
rem  every follow-up action - deploy, add user, repair - without you
rem  clicking anything at all.
rem
rem  Why this is safe: the task has a fixed command line. It can only run
rem  this skill's own elevated_run.ps1 against a fixed config path. It is
rem  not a generic "run anything as admin" back door.
rem
rem  Deliberately ASCII-only: .cmd files are decoded with the OEM code
rem  page, so non-ASCII here would turn into mojibake. All Chinese output
rem  comes from PowerShell.
rem =====================================================================
setlocal
set "HERE=%~dp0"
set "PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
set "CH=%HERE%scripts\elevate_channel.ps1"

if not exist "%CH%" (
  echo [rdp] Missing file: %CH%
  echo [rdp] Unzip the whole skill folder and keep the layout intact.
  pause
  exit /b 3
)

if not exist "%PS%" (
  echo [rdp] Windows PowerShell not found at %PS%
  pause
  exit /b 4
)

rem Already elevated? net session only succeeds for administrators.
net session >nul 2>&1
if %errorlevel%==0 goto :run

echo [rdp] Requesting administrator rights for a one-time setup...
"%PS%" -NoProfile -ExecutionPolicy Bypass -Command "Start-Process -FilePath '%PS%' -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File','%CH%','-Install' -Verb RunAs"
if errorlevel 1 (
  echo [rdp] Elevation was declined or blocked.
  echo [rdp] Right-click this file and choose "Run as administrator".
  pause
)
exit /b

:run
"%PS%" -NoProfile -ExecutionPolicy Bypass -File "%CH%" -Install
echo.
pause
exit /b
