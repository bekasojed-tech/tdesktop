@echo off
setlocal
powershell.exe -NoLogo -NoProfile -File "%~dp0Telegram\build\overnight_update.ps1" %*
exit /b %errorlevel%
