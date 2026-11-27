@echo off
powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File "%~dp0QuestStickFilter.ps1"
if errorlevel 1 pause
