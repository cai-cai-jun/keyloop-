@echo off
rem Launch KeyLoop (normal permission). If the game runs as administrator, use start-admin.cmd instead.
start "" powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0KeyLoop.ps1"
