@echo off
rem Double-click to summon the Arcane Monitor widget (no console window stays open).
start "" powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "%~dp0ArcaneMonitor.ps1"
