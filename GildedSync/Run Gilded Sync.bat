@echo off
cd /d "%~dp0"
where py >nul 2>nul
if %errorlevel%==0 (py -3 gilded_sync.py --loop) else (python gilded_sync.py --loop)
pause
