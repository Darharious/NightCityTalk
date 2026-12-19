@echo off
cd /d "%~dp0"
python service.py --demo
if errorlevel 1 pause
