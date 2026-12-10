@echo off
setlocal
title Lenovo LJ2400 Printer Tool
cd /d "%~dp0"

if not exist "PrinterTool.ps1" (
    echo [ERROR] PrinterTool.ps1 is missing from this folder.
    echo Please copy the whole folder, not just this file.
    echo.
    pause
    exit /b 1
)

powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Minimized -File "%~dp0PrinterTool.ps1"

if errorlevel 1 (
    echo.
    echo The tool exited with an error. Please review the message shown.
    echo.
    pause >nul
)
exit /b
