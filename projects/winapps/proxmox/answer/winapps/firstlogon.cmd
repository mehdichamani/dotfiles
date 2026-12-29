@echo off
setlocal
set "MEDIA=%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -File "%MEDIA%firstlogon.ps1"
set "RC=%ERRORLEVEL%"
>>"C:\winapps-firstlogon.cmd.log" echo [%date% %time%] firstlogon exit=%RC%
endlocal & exit /b %RC%
