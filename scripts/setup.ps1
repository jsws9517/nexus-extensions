# Create/refresh the local-vision Python environment and prepare model weights.
#
#   .\scripts\setup.ps1 -Runtime legacy
#   .\scripts\setup.ps1 -Runtime modern -ModelDir D:\local-vision\models\Florence-2-base
#
# The script is idempotent: an existing venv with torch/transformers installed is
# reused, and an already-complete snapshot is not downloaded again.

param(
  [string]$Runtime = '',
  [Alias('Home')]
  [string]$HomeDir = '',
  [string]$ModelDir = '',
  [string]$Python = '',
  [string]$Mirror = '',
  [string]$PypiMirror = '',
  [switch]$SkipDeps,
  [switch]$SkipModel,
  [switch]$Link
)

$ErrorActionPreference = 'Stop'

$sourceRoot = Split-Path -Parent $PSScriptRoot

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

# Same resolution order as install-nexus.ps1: an explicit -Home wins, then the
# persisted root, then the old variables (one-release migration), then default.
if (-not $HomeDir) { $HomeDir = $env:LOCAL_VISION_HOME }
if (-not $HomeDir) { $HomeDir = Get-HomeFromServer $env:LLMA_VISION_SERVER }
if (-not $HomeDir) { $HomeDir = Get-HomeFromPython $env:LLMA_VISION_PYTHON }
if (-not $HomeDir) { $HomeDir = Join-Path $env:USERPROFILE '.nexus\local-vision' }
$HomeDir = [IO.Path]::GetFullPath($HomeDir)

if (-not $Runtime) {
  $Runtime = if ($env:LOCAL_VISION_RUNTIME) { $env:LOCAL_VISION_RUNTIME } else { 'legacy' }
}
if ($Runtime -notin @('legacy', 'modern')) {
  Write-Warning "Unknown runtime '$Runtime'; falling back to legacy."
  $Runtime = 'legacy'
}

$venv = Join-Path $HomeDir '.venv'
$venvPython = Join-Path $venv 'Scripts\python.exe'

if (-not (Test-Path $venvPython)) {
  $basePython = $Python
  if (-not $basePython) {
    $cmd = Get-Command python -ErrorAction SilentlyContinue
    if ($cmd) { $basePython = $cmd.Source }
  }
  if (-not $basePython -or -not (Test-Path $basePython)) {
    throw "No Python interpreter found. Install Python 3.10+ or pass -Python <python.exe>."
  }
  Write-Host "[setup] Creating venv: $venv"
  & $basePython -m venv $venv
  if ($LASTEXITCODE -ne 0) { throw "Failed to create venv at $venv" }
}

if (-not $SkipDeps) {
  $probe = & $venvPython -c "import torch, transformers" 2>$null
  if ($LASTEXITCODE -ne 0) {
    $requirements = Join-Path $HomeDir 'requirements.txt'
    if (-not (Test-Path $requirements)) {
      $requirements = Join-Path $sourceRoot 'requirements.txt'
    }
    if (-not (Test-Path $requirements)) {
      throw "requirements.txt not found under $HomeDir or $sourceRoot"
    }
    Write-Host "[setup] Installing Python dependencies from $requirements"
    & $venvPython -m pip install --upgrade pip
    if ($LASTEXITCODE -ne 0) { throw "pip upgrade failed" }
    $pipArgs = @('-r', $requirements)
    if ($PypiMirror) { $pipArgs += @('-i', $PypiMirror) }
    & $venvPython -m pip install @pipArgs
    if ($LASTEXITCODE -ne 0) { throw "pip install failed" }
  } else {
    Write-Host '[setup] Python dependencies already installed'
  }
}

if (-not $SkipModel) {
  $fetch = Join-Path $HomeDir 'scripts\fetch_model.py'
  if (-not (Test-Path $fetch)) {
    $fetch = Join-Path $sourceRoot 'scripts\fetch_model.py'
  }
  if (-not (Test-Path $fetch)) {
    throw "fetch_model.py not found under $HomeDir or $sourceRoot"
  }

  if ($Mirror) {
    $env:HF_ENDPOINT = if ($Mirror -match '^https?://') { $Mirror } else { "https://$Mirror" }
  }

  $fetchArgs = @($fetch, '--runtime', $Runtime)
  if ($Runtime -eq 'modern') {
    if (-not $ModelDir) { $ModelDir = Join-Path $HomeDir 'models\Florence-2-base' }
    $fetchArgs += @('--dest', $ModelDir)
    if ($Link) { $fetchArgs += '--link' }
  }
  & $venvPython @fetchArgs
  if ($LASTEXITCODE -ne 0) { throw "Model preparation failed" }
}

Write-Host ''
Write-Host "[OK] local-vision environment ready"
Write-Host "  HOME     = $HomeDir"
Write-Host "  PYTHON   = $venvPython"
Write-Host "  RUNTIME  = $Runtime"
if ($Runtime -eq 'modern') {
  Write-Host "  MODELDIR = $ModelDir"
} else {
  Write-Host '  MODEL    = user-level HuggingFace cache'
}
