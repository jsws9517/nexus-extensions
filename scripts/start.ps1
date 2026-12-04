param(
  [string]$BindHost = '127.0.0.1',
  [int]$Port = 9090,
  [string]$Python = ''
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot

if (-not $Python) {
  $Python = Join-Path $root '.venv\Scripts\python.exe'
}
if (-not (Test-Path $Python)) {
  throw "Python interpreter not found: $Python. Create the venv and install requirements.txt, or pass -Python <path>."
}

$server = Join-Path $root 'src\local_vision_server.py'
if (-not (Test-Path $server)) {
  throw "Server entry not found: $server"
}

& $Python $server --host $BindHost --port $Port
exit $LASTEXITCODE
