@echo off
title Window's Chocker
cd /d "%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0WindowsChocker.ps1"
if errorlevel 1 pause
