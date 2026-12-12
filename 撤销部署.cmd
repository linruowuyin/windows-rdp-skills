@echo off
setlocal

net session >nul 2>&1
if %errorLevel% neq 0 (
    echo 正在请求管理员权限...
    powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b
)

cd /d "%~dp0"

echo.
echo   撤销部署
echo   ────────────────────────────────
echo   1. 还原到最近一次部署前（保留提权通道，之后还能再部署）
echo   2. 彻底卸载到最早一次部署前（连提权通道一起注销）
echo   3. 只撤补丁（不碰注册表、账号、防火墙）
echo   0. 取消
echo.
set /p choice=  选哪个（回车取消）:

if "%choice%"=="1" goto restore
if "%choice%"=="2" goto uninstall
if "%choice%"=="3" goto removepatch
echo   已取消。
pause
exit /b

:restore
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\restore.ps1" -Force
pause
exit /b

:uninstall
echo.
echo   这一步会删掉部署时建的账号、还原所有注册表改动、注销提权通道。
set /p sure=  确定吗？(y/N):
if /i not "%sure%"=="y" (echo   已取消。& pause & exit /b)
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\uninstall.ps1" -Force
pause
exit /b

:removepatch
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\maintain.ps1" -Action remove-patch
pause
exit /b
