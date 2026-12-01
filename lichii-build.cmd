@echo off
rem Local Lichii build helper. Run: lichii-build.cmd [options]
rem Options are passed straight to lichii-build.ps1. See lichii-build.ps1 -Help.
setlocal

set "SCRIPT=%~dp0lichii-build.ps1"
if not exist "%SCRIPT%" (
    echo [ERROR] lichii-build.ps1 not found next to this file.
    pause
    exit /b 2
)

set "PSEXE=powershell"
where pwsh >nul 2>nul && set "PSEXE=pwsh"

"%PSEXE%" -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%" %*
set "RC=%ERRORLEVEL%"

if not "%RC%"=="0" (
    echo.
    echo Build failed with exit code %RC%.
    pause
)
exit /b %RC%
