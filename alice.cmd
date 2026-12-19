@echo off
cd /d "%~dp0"
if not exist ".venv\Scripts\python.exe" (
  call setup.cmd
  exit /b
)
".venv\Scripts\python.exe" service.py
if errorlevel 1 pause
