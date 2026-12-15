@echo off
start "" http://localhost:8800/
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0serve-loop.ps1"
