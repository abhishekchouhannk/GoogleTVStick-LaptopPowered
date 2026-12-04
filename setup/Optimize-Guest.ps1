param([string]$Serial = 'emulator-5554')
$sdk = @($env:ANDROID_SDK_ROOT, $env:ANDROID_HOME, (Join-Path $env:LOCALAPPDATA 'Android\Sdk')) |
       Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
$adb = Join-Path $sdk 'platform-tools\adb.exe'
& $adb -s $Serial wait-for-device
$cmds = @(
    'cmd location set-location-enabled false',
    'settings put secure location_mode 0',
    'settings put global wifi_scan_always_enabled 0',
    'settings put global ble_scan_always_enabled 0',
    'settings put global network_recommendations_enabled 0'
)
foreach ($c in $cmds) { Write-Host "adb shell $c"; & $adb -s $Serial shell $c }
Write-Host 'Done. Tip: Settings > System > Energy/Ambient mode - a sleeping/idle TV OS also lowers host CPU.'