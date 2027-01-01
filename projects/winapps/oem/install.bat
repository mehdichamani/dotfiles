@echo off
title WinApps OEM Setup

fltmc >nul 2>&1 || (
    powershell -Command "Start-Process '%~f0' -Verb runAs"
    exit /b
)

echo [INFO] Applying RDP Registry Tweaks...
if exist "%~dp0RDPApps.reg" (
    reg import "%~dp0RDPApps.reg" >nul 2>&1
    echo [SUCCESS] Imported RDPApps.reg
)

echo [INFO] Configuring Windows firewall and OpenSSH for LAN access...
if exist "%~dp0setup-windows.ps1.txt" (
    copy /y "%~dp0setup-windows.ps1.txt" "%TEMP%\winapps-setup.ps1" >nul 2>&1
    powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "%TEMP%\winapps-setup.ps1" -OemDir "%~dp0."
    del /f /q "%TEMP%\winapps-setup.ps1" >nul 2>&1
) else (
    powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "if (Get-Command New-NetFirewallRule -ErrorAction SilentlyContinue) { New-NetFirewallRule -Name 'WinApps-LAN-Allow' -DisplayName 'WinApps allow all LAN inbound' -Direction Inbound -Action Allow -Protocol Any -RemoteAddress LocalSubnet -Profile Any -Enabled True -ErrorAction SilentlyContinue | Out-Null }"
)

echo [INFO] Enabling Remote Desktop in Firewall...
netsh advfirewall firewall set rule group="remote desktop" new enable=Yes >nul 2>&1
powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "if (Get-Command Enable-NetFirewallRule -ErrorAction SilentlyContinue) { Enable-NetFirewallRule -DisplayGroup 'Remote Desktop' }" >nul 2>&1

echo [SUCCESS] OEM setup completed.
