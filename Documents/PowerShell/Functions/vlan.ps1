<#
.SYNOPSIS
    Multi-VLAN Cisco Trunk Switch and vNIC adapter manager.
.DESCRIPTION
    Creates or reconfigures a Hyper-V Virtual Switch on the dedicated Intel OnBoard adapter
    allowing simultaneous access to multiple VLANs (Native VLAN 500 Office LAN, VLAN 1 Cisco Mgmt, VLAN 100, 400).
    The native (untagged) VLAN 500 vNIC uses the physical NIC hardware MAC so its DHCP
    reservation (keyed by hardware MAC) keeps working; other VLANs use new static MACs below.
    HOST SCOPE: Windows host only (it2). Separate from the Linux work host (vlan.py) - do not mix
    VLAN MACs or DHCP reservations between the two systems.
    Non-destructive by default: preserves existing active vNIC IPs to prevent remote RDP session drops,
    but MAC/VLAN-mode drift on requested VLANs is corrected.
    Self-preparing & repeatable: on a fresh Windows install a single run (plus one reboot, then run
    again) restores everything - it checks the Intel driver, enables Wake-on-LAN, enables the Hyper-V
    feature if needed, creates the switch/vNICs, and enforces MACs, VLAN modes and route metrics.
    Safe to re-run any time (idempotent).
.PARAMETER Vlans
    List of VLAN IDs to configure simultaneously (e.g. 1, 100, 400, 500).
.PARAMETER Reset
    Reverts the Hyper-V Trunk Switch and restores adapter to standalone DHCP.
.EXAMPLE
    vlan
.EXAMPLE
    vlan 1, 100, 400, 500
.EXAMPLE
    vlan -Reset
#>
function vlan {
    [CmdletBinding()]
    param(
        [Parameter(Position = 0)]
        [string[]]$Vlans,

        [Parameter()]
        [switch]$Reset
    )

    $switchName = "CiscoTrunkSwitch"

    # Find the Intel OnBoard adapter dedicated for Cisco Trunk
    $physAdapter = Get-NetAdapter | Where-Object { 
        $_.InterfaceDescription -like "*I219-LM*" -or 
        $_.InterfaceDescription -like "*Intel*Ethernet*" -or
        $_.Name -like "*Cisco Trunk*" -or
        $_.Name -like "*OnBoard*"
    } | Select-Object -First 1

    if (-not $physAdapter) {
        # Fallback (fresh install / missing inbox driver): rescan PnP and match by hardware ID
        # Intel I219-LM = PCI\VEN_8086&DEV_15B8
        Write-Host "Intel adapter not found by name - rescanning devices (driver check)..." -ForegroundColor Yellow
        pnputil.exe /scan-devices | Out-Null
        Start-Sleep -Seconds 2
        $pnpDevice = Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue |
            Where-Object { $_.HardwareID -match 'VEN_8086&DEV_15B8' } | Select-Object -First 1
        if ($pnpDevice) {
            $cimAdapter = Get-CimInstance Win32_NetworkAdapter -ErrorAction SilentlyContinue |
                Where-Object { $_.PNPDeviceID -eq $pnpDevice.InstanceId } | Select-Object -First 1
            if ($cimAdapter) { $physAdapter = Get-NetAdapter -Name $cimAdapter.Name -ErrorAction SilentlyContinue }
        }
        if (-not $physAdapter) {
            Write-Error "Intel I219-LM adapter/driver not found. Install the Intel Ethernet driver (Windows Update or Intel PROSet), then re-run 'vlan'."
            return
        }
        Write-Host "Found Intel adapter by hardware ID: $($physAdapter.Name) ($($physAdapter.InterfaceDescription))" -ForegroundColor Green
    }

    # --- Prepare Wake-on-LAN (idempotent: only change values that differ) ---
    try {
        $wolProps = @{ "*WakeOnMagicPacket" = "1"; "*WakeOnPattern" = "1"; "EnablePME" = "1"; "EEELinkAdvertisement" = "0"; "ULPMode" = "0" }
        foreach ($keyword in $wolProps.Keys) {
            $prop = Get-NetAdapterAdvancedProperty -Name $physAdapter.Name -RegistryKeyword $keyword -ErrorAction SilentlyContinue
            if (-not $prop) {
                Write-Warning "WoL property '$keyword' not exposed by driver - Intel driver may be missing/generic; WoL may not work until the Intel driver is installed."
            } elseif (($prop.RegistryValue -join ',') -ne $wolProps[$keyword]) {
                # -NoRestart: values persist in the registry and apply at next adapter restart/reboot (avoids dropping a remote session mid-run)
                Set-NetAdapterAdvancedProperty -Name $physAdapter.Name -RegistryKeyword $keyword -RegistryValue $wolProps[$keyword] -NoRestart -ErrorAction SilentlyContinue
                Write-Host "  WoL: set $keyword = $($wolProps[$keyword])" -ForegroundColor Cyan
            }
        }
        $pm = Get-NetAdapterPowerManagement -Name $physAdapter.Name -ErrorAction SilentlyContinue
        if ($pm -and ($pm.WakeOnMagicPacket -ne 'Enabled' -or $pm.WakeOnPattern -ne 'Enabled')) {
            Set-NetAdapterPowerManagement -Name $physAdapter.Name -WakeOnMagicPacket Enabled -WakeOnPattern Enabled -ErrorAction SilentlyContinue
        }
    } catch { Write-Warning "WoL preparation failed: $($_.Exception.Message)" }
    # Fast Startup off (reliable Wake-on-LAN from shutdown/S5)
    $powerKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power'
    if ((Get-ItemProperty $powerKey -Name HiberbootEnabled -ErrorAction SilentlyContinue).HiberbootEnabled -ne 0) {
        New-ItemProperty -Path $powerKey -Name HiberbootEnabled -Value 0 -PropertyType DWord -Force | Out-Null
        Write-Host "  WoL: Fast Startup disabled (HiberbootEnabled=0)" -ForegroundColor Cyan
    }

    # Handle Reset / Return to physical standalone adapter (ONLY reset deletes all vNICs)
    if ($Reset) {
        Write-Host "Resetting Hyper-V Trunk Switch and reverting OnBoard adapter to standalone..." -ForegroundColor Yellow
        $existingSwitch = if (Get-Command Get-VMSwitch -ErrorAction SilentlyContinue) { Get-VMSwitch -Name $switchName -ErrorAction SilentlyContinue }
        if ($existingSwitch) {
            Remove-VMSwitch -Name $switchName -Force -ErrorAction SilentlyContinue
            Write-Host "Removed Hyper-V switch: $switchName." -ForegroundColor Green
        }
        $targetName = "OnBoard (Cisco Trunk)"
        Rename-NetAdapter -Name $physAdapter.Name -NewName $targetName -ErrorAction SilentlyContinue
        Set-NetIPInterface -InterfaceAlias $targetName -Dhcp Enabled -ErrorAction SilentlyContinue
        Restart-NetAdapter -Name $targetName -ErrorAction SilentlyContinue
        Write-Host "Adapter '$targetName' restored to standalone DHCP state." -ForegroundColor Green
        return
    }

    # Check existing Hyper-V Switch
    $existingSwitch = Get-VMSwitch -Name $switchName -ErrorAction SilentlyContinue

    # Show current state
    Write-Host "`n=== Multi-VLAN Cisco Trunk Manager (Intel OnBoard) ===" -ForegroundColor Cyan
    if ($existingSwitch) {
        $activeVNics = Get-VMNetworkAdapter -ManagementOS -SwitchName $switchName -ErrorAction SilentlyContinue
        Write-Host "Hyper-V Trunk Switch [$switchName] is ACTIVE on $($physAdapter.InterfaceDescription)." -ForegroundColor Green
        Write-Host "Currently Active Simultaneous VLANs:" -ForegroundColor Yellow
        foreach ($vnic in $activeVNics) {
            $vlanInfo = Get-VMNetworkAdapterVlan -ManagementOS -VMNetworkAdapterName $vnic.Name -ErrorAction SilentlyContinue
            $vlanId = if ($vlanInfo.OperationMode -eq "Untagged") { "500 (Native / Office LAN)" } else { "$($vlanInfo.AccessVlanId)" }
            $ip = (Get-NetIPAddress -InterfaceAlias "vEthernet ($($vnic.Name))" -AddressFamily IPv4 -ErrorAction SilentlyContinue).IPAddress
            Write-Host "  - $($vnic.Name): VLAN $vlanId | IP: $(if ($ip) { ($ip -join ', ') } else { 'DHCP Searching...' })" -ForegroundColor Cyan
        }
    } else {
        Write-Host "Current mode: Standalone Physical Adapter [$($physAdapter.Name)]" -ForegroundColor Yellow
    }

    # Interactive menu if no VLANs provided as parameters
    if (-not $Vlans -or $Vlans.Count -eq 0) {
        Write-Host "`nSelect simultaneous VLAN mode:" -ForegroundColor White
        Write-Host "  [1] All Standard VLANs (1, 100, 400, 500) [RECOMMENDED]" -ForegroundColor Green
        Write-Host "  [2] Cisco Mgmt + Edari (VLAN 1 & 100 simultaneous)" -ForegroundColor Cyan
        Write-Host "  [3] Custom VLANs list (comma-separated, e.g. 1, 100, 600)"
        Write-Host "  [4] Single VLAN (e.g. 1 only or 100 only)"
        Write-Host "  [r] Reset / Remove Hyper-V Switch (revert to standalone adapter)" -ForegroundColor DarkYellow
        Write-Host "  [q] Quit / Cancel" -ForegroundColor DarkGray

        $choice = Read-Host "`nEnter option [1-4/r/q, Default: 1]"
        if ([string]::IsNullOrWhiteSpace($choice)) { $choice = "1" }

        switch ($choice.Trim().ToLower()) {
            "1" { $selectedVlans = @("1", "100", "400", "500") }
            "2" { $selectedVlans = @("1", "100") }
            "3" {
                $rawInput = Read-Host "Enter VLAN IDs separated by comma (e.g. 1, 100, 400, 500)"
                if ([string]::IsNullOrWhiteSpace($rawInput)) {
                    Write-Host "Operation cancelled." -ForegroundColor Yellow
                    return
                }
                $selectedVlans = $rawInput.Split(",") | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne "" }
            }
            "4" {
                $singleInput = Read-Host "Enter single VLAN ID (e.g. 1, 100, 400, 500, 600)"
                if ([string]::IsNullOrWhiteSpace($singleInput)) {
                    Write-Host "Operation cancelled." -ForegroundColor Yellow
                    return
                }
                $selectedVlans = @($singleInput.Trim())
            }
            "r" {
                vlan -Reset
                return
            }
            "q" {
                Write-Host "Operation cancelled." -ForegroundColor Yellow
                return
            }
            default {
                $selectedVlans = $choice.Split(",") | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne "" }
            }
        }
    } else {
        $selectedVlans = $Vlans
    }

    # Clean & validate VLAN IDs (Map 0 to 1 if entered by habit)
    $validVlans = [System.Collections.Generic.List[string]]::new()
    foreach ($v in $selectedVlans) {
        $cleanV = if ($v -eq "0") { "1" } else { $v }
        if ($cleanV -match '^\d+$' -and [int]$cleanV -ge 1 -and [int]$cleanV -le 4094) {
            if (-not $validVlans.Contains($cleanV)) {
                $validVlans.Add($cleanV)
            }
        } else {
            Write-Warning "Ignored invalid VLAN ID: $v"
        }
    }

    if ($validVlans.Count -eq 0) {
        Write-Error "No valid VLAN IDs specified."
        return
    }

    Write-Host "`nEnsuring requested VLANs are active: $($validVlans -join ', ')..." -ForegroundColor Green

    # --- Ensure Hyper-V is ready (fresh install: enable feature, reboot, re-run) ---
    if (-not (Get-Command New-VMSwitch -ErrorAction SilentlyContinue)) {
        $hvFeature = Get-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-All -ErrorAction SilentlyContinue
        if ($hvFeature -and $hvFeature.State -ne 'Enabled') {
            Write-Host "Hyper-V not installed - enabling Microsoft-Hyper-V-All (with management tools)..." -ForegroundColor Yellow
            Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-All -All -NoRestart | Out-Null
            Write-Host "Hyper-V enabled. REBOOT required - after reboot run 'vlan' again; it will finish switch/vNIC setup automatically (idempotent)." -ForegroundColor Yellow
            return
        }
        Write-Error "Hyper-V cmdlets unavailable. If the feature shows Enabled, reboot first and re-run 'vlan'."
        return
    }
    # Hyper-V host services on (idempotent)
    foreach ($svc in 'vmms', 'hvhost') {
        if (Get-Service $svc -ErrorAction SilentlyContinue) {
            Set-Service $svc -StartupType Automatic -ErrorAction SilentlyContinue
            Start-Service $svc -ErrorAction SilentlyContinue
        }
    }

    # Create Virtual Switch on Intel adapter if not already created
    if (-not $existingSwitch) {
        Write-Host "Creating Hyper-V Virtual Switch '$switchName' on '$($physAdapter.Name)' ($($physAdapter.InterfaceDescription))..." -ForegroundColor Cyan
        New-VMSwitch -Name $switchName -NetAdapterName $physAdapter.Name -AllowManagementOS $false -ErrorAction Stop | Out-Null
    }

    # Clean up legacy/deprecated adapter names that could cause Untagged conflicts
    $deprecatedHostVnics = Get-VMNetworkAdapter -ManagementOS -SwitchName $switchName -ErrorAction SilentlyContinue | Where-Object { $_.Name -like "Host Vnic*" -or $_.Name -eq "VLAN-0" }
    foreach ($oldHostVnic in $deprecatedHostVnics) {
        Write-Host "Removing legacy deprecated adapter: $($oldHostVnic.Name)..." -ForegroundColor Yellow
        Remove-VMNetworkAdapter -ManagementOS -SwitchName $switchName -Name $oldHostVnic.Name -ErrorAction SilentlyContinue | Out-Null
    }

    # Retrieve existing vNICs
    $currentVNics = Get-VMNetworkAdapter -ManagementOS -SwitchName $switchName -ErrorAction SilentlyContinue
    $currentVNicNames = if ($currentVNics) { $currentVNics.Name } else { @() }

    # Persistent MAC addresses (new allocations; create DHCP reservations for these on the router)
    $staticMacAddresses = @{
        "1"   = "00155D01C820" # DHCP (Cisco Mgmt network)
        "100" = "00155D01C821" # DHCP
        "400" = "00155D01C822" # DHCP (old MAC was bound to 172.20.0.100 reservation; re-reserve for this MAC)
        # "500" (Native/Untagged) intentionally absent: uses the physical NIC hardware MAC
        # dynamically (see below) so the hardware-MAC DHCP reservation keeps working.
    }

    foreach ($vlan in $validVlans) {
        $vnicName = "VLAN-$vlan"
        $interfaceAlias = "vEthernet ($vnicName)"

        # Check if vNIC already exists
        $adapterExists = $vnicName -in $currentVNicNames

        if (-not $adapterExists) {
            Write-Host "Adding Virtual Adapter: $vnicName..." -ForegroundColor Cyan
            Add-VMNetworkAdapter -ManagementOS -SwitchName $switchName -Name $vnicName -ErrorAction SilentlyContinue | Out-Null
            Start-Sleep -Milliseconds 800

            # Configure MAC Address
            if ($vlan -eq "500") {
                # Native VLAN: use the physical NIC hardware MAC (keeps its DHCP reservation working)
                $rawMac = ($physAdapter.MacAddress -replace '[^0-9A-Fa-f]', '')
                Set-NetAdapterAdvancedProperty -Name $interfaceAlias -RegistryKeyword "NetworkAddress" -RegistryValue $rawMac -ErrorAction SilentlyContinue
            } elseif ($staticMacAddresses.ContainsKey($vlan)) {
                $rawMac = $staticMacAddresses[$vlan]
                Set-NetAdapterAdvancedProperty -Name $interfaceAlias -RegistryKeyword "NetworkAddress" -RegistryValue $rawMac -ErrorAction SilentlyContinue
            }

            # Configure VLAN Tagging
            if ($vlan -eq "500") {
                Set-VMNetworkAdapterVlan -ManagementOS -VMNetworkAdapterName $vnicName -Untagged -ErrorAction SilentlyContinue
            } else {
                Set-VMNetworkAdapterVlan -ManagementOS -VMNetworkAdapterName $vnicName -Access -VlanId ([int]$vlan) -ErrorAction SilentlyContinue
            }
        }

        # Enforce MAC + VLAN mode on pre-existing vNICs too (self-healing on re-run / fresh reinstall; no-op if already correct)
        $desiredMac = if ($vlan -eq "500") { ($physAdapter.MacAddress -replace '[^0-9A-Fa-f]', '') }
                      elseif ($staticMacAddresses.ContainsKey($vlan)) { $staticMacAddresses[$vlan] } else { $null }
        if ($desiredMac) {
            $curMac = ((Get-VMNetworkAdapter -ManagementOS -Name $vnicName -ErrorAction SilentlyContinue).MacAddress -replace '[^0-9A-Fa-f]', '')
            if ($curMac -ne $desiredMac) {
                Set-NetAdapterAdvancedProperty -Name $interfaceAlias -RegistryKeyword "NetworkAddress" -RegistryValue $desiredMac -ErrorAction SilentlyContinue
                Write-Host "  Fixed MAC drift on $vnicName -> $desiredMac" -ForegroundColor Yellow
            }
        }
        $curVlanCfg = Get-VMNetworkAdapterVlan -ManagementOS -VMNetworkAdapterName $vnicName -ErrorAction SilentlyContinue
        if ($vlan -eq "500" -and $curVlanCfg.OperationMode -ne "Untagged") {
            Set-VMNetworkAdapterVlan -ManagementOS -VMNetworkAdapterName $vnicName -Untagged -ErrorAction SilentlyContinue
            Write-Host "  Fixed VLAN mode drift on $vnicName -> Untagged (Native 500)" -ForegroundColor Yellow
        } elseif ($vlan -ne "500" -and -not ($curVlanCfg.OperationMode -eq "Access" -and $curVlanCfg.AccessVlanId -eq [int]$vlan)) {
            Set-VMNetworkAdapterVlan -ManagementOS -VMNetworkAdapterName $vnicName -Access -VlanId ([int]$vlan) -ErrorAction SilentlyContinue
            Write-Host "  Fixed VLAN mode drift on $vnicName -> Access $vlan" -ForegroundColor Yellow
        }

        # IP Configuration: all VLANs use DHCP (VLAN 1 Cisco Mgmt, 100, 400 tagged; 500 native by hardware-MAC reservation)
        # Ensure DHCP is on even for pre-existing vNICs (migrates legacy static configs, e.g. old VLAN1 static)
        if ((Get-NetIPInterface -InterfaceAlias $interfaceAlias -AddressFamily IPv4 -ErrorAction SilentlyContinue).Dhcp -ne 'Enabled') {
            Set-NetIPInterface -InterfaceAlias $interfaceAlias -Dhcp Enabled -ErrorAction SilentlyContinue
            Set-DnsClientServerAddress -InterfaceAlias $interfaceAlias -ResetServerAddresses -ErrorAction SilentlyContinue
            Write-Host "  DHCP enabled on $vnicName" -ForegroundColor Cyan
        }
        # Self-heal APIPA (e.g. switch port was just trunked after the vNIC got 169.254.x): force renew
        if ((Get-NetIPAddress -InterfaceAlias $interfaceAlias -AddressFamily IPv4 -ErrorAction SilentlyContinue).IPAddress -like '169.254.*') {
            Write-Host "  APIPA on $vnicName - forcing DHCP renew..." -ForegroundColor Yellow
            ipconfig.exe /renew "$interfaceAlias" | Out-Null
        }
        # Route metric: native 500 is the primary default route (idempotent)
        $desiredMetric = if ($vlan -eq "500") { 10 } else { 100 }
        $curMetric = (Get-NetIPInterface -InterfaceAlias $interfaceAlias -AddressFamily IPv4 -ErrorAction SilentlyContinue).InterfaceMetric
        if ($curMetric -and $curMetric -ne $desiredMetric) {
            Set-NetIPInterface -InterfaceAlias $interfaceAlias -InterfaceMetric $desiredMetric -ErrorAction SilentlyContinue
        }
        if (-not $adapterExists) {
            Write-Host "  ✔ $vnicName -> VLAN $vlan / DHCP Enabled" -ForegroundColor Green
        } else {
            Write-Host "  ✔ $vnicName -> VLAN $vlan already active [Preserved]" -ForegroundColor Green
        }
    }

    # NOTE: Other active VLANs are NOT deleted here to preserve RDP/remote connections!
    # Only 'vlan -Reset' (or option 'r') will tear down the environment.

    Write-Host "`nRequested VLAN configuration applied safely without dropping active connections!" -ForegroundColor Green
}
