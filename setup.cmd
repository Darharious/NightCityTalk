@echo off
cd /d "%~dp0"
if not exist ".venv\Scripts\python.exe" python -m venv .venv
if not exist ".venv\Scripts\python.exe" goto end
".venv\Scripts\python.exe" -m pip install pywin32 psutil sounddevice yandexcloud
if errorlevel 1 goto end
".venv\Scripts\python.exe" desktop.py
:end
pause
