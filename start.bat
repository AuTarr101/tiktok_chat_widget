@echo off
cd /d "%~dp0"
start "" wscript.exe "%~dp0launch_hidden.vbs" %*
exit /b 0
