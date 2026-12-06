<# Disables Windows power management (selective suspend / "allow the computer to turn off this device")
   on every node of the remote and on the Bluetooth radio, then restarts them.
   Usage:  powershell -ExecutionPolicy Bypass -File .\setup\Fix-RemotePower.ps1            (VID 18D1 / PID 9450)
           ...\Fix-RemotePower.ps1 -Vid 18D1 -Pid 9450 #>
#Requires -RunAsAdministrator
param([string]$Vid = '18D1', [string]$Pidv = '9450')

function Set-NoPowerSave($dev) {
    $key = "HKLM:\SYSTEM\CurrentControlSet\Enum\$($dev.InstanceId)\Device Parameters"
    if (-not (Test-Path $key)) { New-Item -Path $key -Force | Out-Null }
    foreach ($v in 'SelectiveSuspendEnabled', 'EnhancedPowerManagementEnabled', 'AllowIdleIrpInD3', 'DeviceSelectiveSuspended') {
        New-ItemProperty -Path $key -Name $v -PropertyType DWord -Value 0 -Force | Out-Null
    }
    Write-Host ("  {0,-55} {1}" -f $dev.FriendlyName, $dev.InstanceId)
}

# BLE HID ids look like ..._VID&0118D1_PID&9450... (2-digit source prefix before the VID)
$pat = "VID&[0-9A-F]{2}$Vid" + "_PID&$Pidv|VID_$Vid&PID_$Pidv"
$remote = Get-PnpDevice | Where-Object { $_.InstanceId -match $pat -or (($_.HardwareID -join ' ') -match $pat) }
if (-not $remote) { throw "No device with VID $Vid / PID $Pidv found. Is the remote paired?" }

Write-Host "Remote nodes:" -ForegroundColor Cyan
$remote | ForEach-Object { Set-NoPowerSave $_ }

Write-Host "Bluetooth radio:" -ForegroundColor Cyan
Get-PnpDevice -Class Bluetooth -Status OK | Where-Object { $_.InstanceId -like 'USB\*' -or $_.InstanceId -like 'PCI\*' } |
    ForEach-Object { Set-NoPowerSave $_ }

Write-Host "Restarting remote nodes..." -ForegroundColor Cyan
$remote | ForEach-Object { pnputil /restart-device "$($_.InstanceId)" | Out-Null }
Write-Host "Done. Also check Device Manager > Bluetooth > <your radio> > Power Management if the checkbox is still on."