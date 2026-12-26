@echo off
rem Launch KeyLoop as administrator (a UAC prompt will appear).
powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0KeyLoop.ps1" -Admin
