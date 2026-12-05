param(
  [string]$BindHost = '127.0.0.1',
  [int]$Port = 9090,
  [string]$Python = '',
  [Alias('Home')]
  [string]$HomeDir = '',
  [string]$Runtime = '',
  [string]$ModelDir = ''
)

$ErrorActionPreference = 'Stop'

function Get-HomeFromServer([string]$Path) {
  if (-not $Path) { return $null }
  $full = [IO.Path]::GetFullPath($Path)
  if ([IO.Path]::GetFileName($full) -ieq 'local_vision_server.py') {
    return Split-Path -Parent (Split-Path -Parent $full)
  }
  return $null
}

function Get-HomeFromPython([string]$Path) {
  if (-not $Path) { return $null }
  $full = [IO.Path]::GetFullPath($Path)
  $marker = [IO.Path]::DirectorySeparatorChar + '.venv' + [IO.Path]::DirectorySeparatorChar
  $index = $full.IndexOf($marker, [StringComparison]::OrdinalIgnoreCase)
  if ($index -gt 0) { return $full.Substring(0, $index) }
  return $null
}

# The launcher's own location is not a deployment root. Use an explicit -Home,
# persisted configuration, the old variables (migration), or the default.
if (-not $HomeDir) { $HomeDir = $env:LOCAL_VISION_HOME }
if (-not $HomeDir) { $HomeDir = Get-HomeFromServer $env:LLMA_VISION_SERVER }
if (-not $HomeDir) { $HomeDir = Get-HomeFromPython $env:LLMA_VISION_PYTHON }
if (-not $HomeDir) { $HomeDir = Join-Path $env:USERPROFILE '.nexus\local-vision' }
$HomeDir = [IO.Path]::GetFullPath($HomeDir)

if (-not $Runtime) { $Runtime = 'modern' }
if ($Runtime -ne 'modern') {
  throw "Legacy runtime uses the stdio helper and does not bind a port. nexus-coder spawns it automatically. For a manual debug session run: & '$HomeDir\.venv\Scripts\python.exe' '$HomeDir\src\local_vision_stdio.py' --runtime legacy"
}

if (-not $Python) { $Python = $env:LOCAL_VISION_PYTHON }
if (-not $Python) { $Python = $env:LLMA_VISION_PYTHON }
if (-not $Python) { $Python = Join-Path $HomeDir '.venv\Scripts\python.exe' }
if (-not (Test-Path $Python)) {
  throw "Python interpreter not found: $Python. Run scripts\install-nexus.ps1 -Runtime modern, or pass -Python <path>."
}

$server = $env:LOCAL_VISION_SERVER
if (-not $server) { $server = Join-Path $HomeDir 'src\local_vision_server.py' }
if (-not (Test-Path $server)) {
  throw "Server entry not found: $server. Run scripts\install-nexus.ps1 -Runtime modern, or pass -Home <deployment>."
}

if (-not $ModelDir) { $ModelDir = $env:LOCAL_VISION_MODEL_DIR }
if (-not $ModelDir) {
  throw "Modern runtime requires -ModelDir or LOCAL_VISION_MODEL_DIR. Example: .\scripts\start.ps1 -ModelDir D:\local-vision\models\Florence-2-base"
}

& $Python $server --host $BindHost --port $Port --runtime modern --model-dir $ModelDir
exit $LASTEXITCODE
