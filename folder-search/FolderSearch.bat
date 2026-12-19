@echo off
rem Double-click to open the folder search window.
start "" powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "%~dp0FolderSearch.ps1" %*
