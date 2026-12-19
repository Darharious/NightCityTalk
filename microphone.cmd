@echo off
cd /d "%~dp0"
if not exist ".venv\Scripts\python.exe" (
  echo Run setup.cmd first.
) else (
  ".venv\Scripts\python.exe" desktop.py --microphone
)
pause
