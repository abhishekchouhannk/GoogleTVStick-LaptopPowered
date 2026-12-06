<# Creates bridge\.venv (64-bit Python 3.9+) and installs the BLE dependencies (pywinrt). #>
$ErrorActionPreference = 'Stop'
$root   = Split-Path $PSScriptRoot -Parent
$bridge = Join-Path $root 'bridge'
$venv   = Join-Path $bridge '.venv'

if (Get-Command py -ErrorAction SilentlyContinue) { & py -3 -m venv $venv } else { & python -m venv $venv }
$vpy = Join-Path $venv 'Scripts\python.exe'
& $vpy -c "import struct,sys; assert struct.calcsize('P')==8, '64-bit Python required'; print(sys.version)"
& $vpy -m pip install --upgrade pip
& $vpy -m pip install -r (Join-Path $bridge 'requirements.txt')
Write-Host "`nHID collections on this PC (your remote should be VID 18D1 / PID 9450):" -ForegroundColor Cyan
& $vpy (Join-Path $bridge 'gtv_remote_bridge.py') --list --config (Join-Path $root 'config.ini')