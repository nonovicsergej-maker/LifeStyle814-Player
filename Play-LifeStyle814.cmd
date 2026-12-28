@echo off
setlocal
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0Update-LifeStyle814.ps1" -Launch
if errorlevel 1 (
    pause
    exit /b 1
)
