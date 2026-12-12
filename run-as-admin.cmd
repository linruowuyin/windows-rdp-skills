@echo off
rem =====================================================================
rem  RDP multi-user skill - administrator launcher
rem
rem  Just double-click this file. It starts an elevated run that reads
rem  C:\ProgramData\RdpMulti\run.json and finishes the whole deployment.
rem  If UAC asks for consent, click Yes. If this account is not a local
rem  administrator, right-click this file and choose "Run as administrator".
rem
rem  Deliberately ASCII-only: .cmd files are decoded with the OEM code
rem  page, so non-ASCII text here would turn into mojibake on some boxes.
rem  All user-facing Chinese output comes from PowerShell instead.
rem =====================================================================
setlocal
set "HERE=%~dp0"
set "RUN=%HERE%scripts\elevated_run.ps1"
set "PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"

if not exist "%RUN%" (
  echo [rdp] Missing file: %RUN%
  echo [rdp] Unzip the whole skill folder and keep the layout intact.
  pause
  exit /b 3
)

if not exist "%PS%" (
  echo [rdp] Windows PowerShell not found at %PS%
  pause
  exit /b 4
)

"%PS%" -NoProfile -ExecutionPolicy Bypass -File "%RUN%" -Hold %*
exit /b
