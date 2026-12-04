<#
  Creates / tunes a Google TV AVD for "living-room stick" use.
  Safe to re-run: it only (re)applies the tuned settings unless -Recreate is given.
#>
[CmdletBinding()]
param(
    [string]$AvdName  = 'GoogleTV',
    [string]$Image    = 'auto',       # or e.g. 'system-images;android-34;google-tv;x86'
    [string]$Device   = 'tv_1080p',   # tv_720p | tv_1080p | tv_4k
    [int]   $Width    = 1920,
    [int]   $Height   = 1080,
    [int]   $Density  = 320,          # xhdpi = standard for 1080p Android TV
    [int]   $RamMB    = 4096,         # guest RAM (host uses ~1-1.5 GB on top)
    [int]   $HeapMB   = 512,
    [int]   $Cores    = 4,
    [string]$DataSize = '16G',
    [switch]$Recreate,
    [switch]$SkipGpuPreference
)
$ErrorActionPreference = 'Stop'
function Step($m) { Write-Host "`n==> $m" -ForegroundColor Cyan }

# ---------- 1. Locate SDK, Java, tools ----------
$sdk = @($env:ANDROID_SDK_ROOT, $env:ANDROID_HOME, (Join-Path $env:LOCALAPPDATA 'Android\Sdk')) |
       Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
if (-not $sdk) { throw 'Android SDK not found (set ANDROID_SDK_ROOT).' }
Write-Host "SDK: $sdk"

if (-not ($env:JAVA_HOME -and (Test-Path (Join-Path $env:JAVA_HOME 'bin\java.exe')))) {
    $jbr = @("$env:ProgramFiles\Android\Android Studio\jbr",
             "$env:LOCALAPPDATA\Programs\Android Studio\jbr",
             "$env:ProgramFiles\Android\Android Studio\jre") |
           Where-Object { Test-Path (Join-Path $_ 'bin\java.exe') } | Select-Object -First 1
    if (-not $jbr) { throw 'No Java found. Set JAVA_HOME (Android Studio ships one in <Studio>\jbr).' }
    $env:JAVA_HOME = $jbr
    Write-Host "JAVA_HOME -> $jbr (this session only)"
}

$toolsBin = (@('latest') + @(Get-ChildItem (Join-Path $sdk 'cmdline-tools') -Directory -ErrorAction SilentlyContinue | ForEach-Object Name)) |
            ForEach-Object { Join-Path $sdk "cmdline-tools\$_\bin" } |
            Where-Object { Test-Path (Join-Path $_ 'sdkmanager.bat') } | Select-Object -First 1
if (-not $toolsBin) { throw 'Install "Android SDK Command-line Tools (latest)" from Android Studio > SDK Manager > SDK Tools.' }
$sdkmanager = Join-Path $toolsBin 'sdkmanager.bat'
$avdmanager = Join-Path $toolsBin 'avdmanager.bat'
$emulator   = Join-Path $sdk 'emulator\emulator.exe'

# ---------- 2. Packages ----------
Step 'Accepting SDK licenses'
((1..40 | ForEach-Object { 'y' }) -join "`n") | & $sdkmanager --licenses | Out-Null

Step 'Installing/updating emulator + platform-tools'
& $sdkmanager --install 'emulator' 'platform-tools'
if ($LASTEXITCODE) { throw 'sdkmanager failed' }

if ($Image -eq 'auto') {
    Step 'Finding the newest Google TV system image'
    $list  = & $sdkmanager --list
    $cands = foreach ($l in $list) {
        if ($l -match '(system-images;android-(\d+)(-ext\d+)?;google-tv;(x86_64|x86))(\s|$)') {
            [pscustomobject]@{ Id = $Matches[1]; Api = [int]$Matches[2]; Abi64 = [int]($Matches[4] -eq 'x86_64') }
        }
    }
    $best = $cands | Sort-Object Api, Abi64 -Descending | Select-Object -First 1
    if (-not $best) { throw 'No google-tv x86 image found in "sdkmanager --list".' }
    $Image = $best.Id
}
Write-Host "Image: $Image"
& $sdkmanager --install $Image
if ($LASTEXITCODE) { throw "Could not install $Image" }

# ---------- 3. Create AVD ----------
$avdHome = if ($env:ANDROID_AVD_HOME) { $env:ANDROID_AVD_HOME }
           elseif ($env:ANDROID_USER_HOME) { Join-Path $env:ANDROID_USER_HOME 'avd' }
           else { Join-Path $env:USERPROFILE '.android\avd' }
$avdDir = Join-Path $avdHome "$AvdName.avd"

if ($Recreate -and (Test-Path $avdDir)) {
    Step "Deleting existing AVD '$AvdName'"
    & $avdmanager delete avd -n $AvdName
}
if (-not (Test-Path $avdDir)) {
    Step "Creating AVD '$AvdName' ($Device)"
    $avdImage = $Image -replace '/', ';'
    'no' | & $avdmanager create avd -n $AvdName -k $avdImage -d $Device
    if ($LASTEXITCODE) { throw 'avdmanager create failed' }
} else {
    Write-Host "AVD exists - re-applying tuned settings only (use -Recreate for a fresh one / newer image)."
}

# ---------- 4. Tune config.ini ----------
Step 'Tuning config.ini'
$cfgPath = Join-Path $avdDir 'config.ini'
Copy-Item $cfgPath "$cfgPath.bak" -Force

$settings = [ordered]@{
    # --- performance ---
    'hw.ramSize'                       = "$RamMB"
    'vm.heapSize'                      = "$HeapMB"
    'hw.cpu.ncore'                     = "$Cores"
    'disk.dataPartition.size'          = $DataSize
    'hw.gpu.enabled'                   = 'yes'
    'hw.gpu.mode'                      = 'host'          # native NVIDIA OpenGL/Vulkan path
    # --- display: exact 1080p, no skin/frame (critical for clean full-screen) ---
    'hw.lcd.width'                     = "$Width"
    'hw.lcd.height'                    = "$Height"
    'hw.lcd.density'                   = "$Density"
    'hw.initialOrientation'            = 'landscape'
    'showDeviceFrame'                  = 'no'
    'skin.dynamic'                     = 'yes'
    'skin.name'                        = "${Width}x${Height}"
    'skin.path'                        = '_no_skin'
    # --- input: laptop keyboard + D-pad work ---
    'hw.keyboard'                      = 'yes'
    'hw.dPad'                          = 'yes'
    'hw.trackBall'                     = 'no'
    # --- idle-CPU savers: no mic, GPS, sensors, cameras, battery, sdcard ---
    'hw.audioOutput'                   = 'yes'
    'hw.audioInput'                    = 'yes'
    'hw.gps'                           = 'no'
    'hw.accelerometer'                 = 'no'
    'hw.gyroscope'                     = 'no'
    'hw.sensors.proximity'             = 'no'
    'hw.sensors.magnetic_field'        = 'no'
    'hw.sensors.orientation'           = 'no'
    'hw.sensors.temperature'           = 'no'
    'hw.sensors.light'                 = 'no'
    'hw.sensors.pressure'              = 'no'
    'hw.sensors.humidity'              = 'no'
    'hw.sensor.hinge'                  = 'no'
    'hw.camera.back'                   = 'none'
    'hw.camera.front'                  = 'none'
    'hw.battery'                       = 'no'
    'hw.sdCard'                        = 'no'
    # --- network: no artificial throttling ---
    'runtime.network.latency'          = 'none'
    'runtime.network.speed'            = 'full'
    # --- Quick Boot ---
    'fastboot.forceColdBoot'           = 'no'
    'fastboot.forceFastBoot'           = 'yes'
    'fastboot.forceChosenSnapshotBoot' = 'no'
}

$lines = [System.Collections.ArrayList]@(Get-Content -LiteralPath $cfgPath)
foreach ($k in $settings.Keys) {
    $new = "$k=$($settings[$k])"; $found = $false
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match ('^\s*' + [regex]::Escape($k) + '\s*=')) { $lines[$i] = $new; $found = $true; break }
    }
    if (-not $found) { [void]$lines.Add($new) }
}
Set-Content -LiteralPath $cfgPath -Value $lines -Encoding ASCII

# Always save the Quick Boot snapshot on exit (also verify in the emulator UI, see README step A3)
Set-Content -LiteralPath (Join-Path $avdDir 'quickbootChoice.ini') -Value 'saveOnExit = true' -Encoding ASCII

# ---------- 5. Pin emulator to the RTX 4090 (Windows Graphics settings) ----------
if (-not $SkipGpuPreference) {
    Step 'Setting "High performance" GPU preference for emulator processes'
    $key = 'HKCU:\Software\Microsoft\DirectX\UserGpuPreferences'
    if (-not (Test-Path $key)) { New-Item -Path $key -Force | Out-Null }
    $exes = @($emulator,
              (Join-Path $sdk 'emulator\qemu\windows-x86_64\qemu-system-x86_64.exe'),
              (Join-Path $sdk 'emulator\qemu\windows-x86_64\qemu-system-x86_64-headless.exe'))
    foreach ($exe in ($exes | Where-Object { Test-Path $_ })) {
        New-ItemProperty -Path $key -Name $exe -Value 'GpuPreference=2;' -PropertyType String -Force | Out-Null
        Write-Host "  High performance: $exe"
    }
}

# ---------- 6. Checks ----------
Step 'Hypervisor check'
& $emulator -accel-check
Step 'AVDs'
& $emulator -list-avds

Write-Host "`nDone. First (cold) boot - complete Google TV setup, then close with the emulator's X:" -ForegroundColor Green
Write-Host "  & `"$emulator`" -avd $AvdName -gpu host -no-boot-anim"