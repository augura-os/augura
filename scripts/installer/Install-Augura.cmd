@echo off
set "AUGURA_HOME=%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0..\..\install.ps1"
exit /b %ERRORLEVEL%
