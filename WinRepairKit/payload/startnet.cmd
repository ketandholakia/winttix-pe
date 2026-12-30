@echo off
title Windows Repair Kit
echo Starting, please wait...
wpeinit
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File X:\RepairKit\Repair.ps1
echo.
echo The menu closed. To reopen it, run: powershell -ExecutionPolicy Bypass -File X:\RepairKit\Repair.ps1
cmd /k
