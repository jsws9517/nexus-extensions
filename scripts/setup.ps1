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
  [string]$TorchIndexUrl = '',
  [switch]$Cpu,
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

# CPU users should avoid the default CUDA torch wheel (which drags in nvidia-*).
# -Cpu selects the official PyTorch CPU index; -TorchIndexUrl allows a custom one.
if ($Cpu -and -not $TorchIndexUrl) {
  $TorchIndexUrl = 'https://download.pytorch.org/whl/cpu'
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
    & $venvPython -m pip --no-cache-dir install --upgrade pip
    if ($LASTEXITCODE -ne 0) { throw "pip upgrade failed" }

    # Most users run this on CPU only. A custom/CPU torch index is applied to
    # torch (and torchvision, if ever pinned) via a per-package requirements
    # file so they resolve from the right wheel set, while the remaining
    # packages still resolve from PyPI (or -PypiMirror). Without this, plain
    # pip install pulls the CUDA torch build and gigabytes of nvidia-* wheels.
    $torchIndex = $TorchIndexUrl
    if ($torchIndex) { Write-Host "[setup] Using torch index: $torchIndex" }
    $baseReq = @()
    $torchReq = @()
    foreach ($raw in Get-Content $requirements) {
      $line = $raw.Trim()
      if (-not $line -or $line.StartsWith('#')) { continue }
      $name = ($line -split '[<>=!~\[]')[0].Trim().ToLowerInvariant()
      if ($torchIndex -and ($name -eq 'torch' -or $name -eq 'torchvision' -or $name -eq 'torchaudio')) {
        $torchReq += $line
      } else {
        $baseReq += $line
      }
    }

    if ($torchReq.Count -gt 0) {
      $reqs = $torchReq
      if ($Cpu) {
        # Pin the local +cpu build so the CPU wheel wins even when another
        # index also carries a matching base version.
        $reqs = @($torchReq | ForEach-Object {
          if ($_ -match '^(torch(?:vision|audio)?)\s*==\s*([0-9][0-9A-Za-z\.\-]*)\s*$') {
            "$($Matches[1])==$($Matches[2])+cpu"
          } else {
            $_
          }
        })
      }
      $torchFile = [IO.Path]::GetTempFileName()
      Set-Content -Path $torchFile -Value $reqs -Encoding ASCII
      # --extra-index-url lets torch's own deps (sympy, jinja2, ...) resolve
      # from PyPI / the chosen mirror even though the torch wheel itself comes
      # from the dedicated torch index.
      $extraIndex = if ($PypiMirror) { $PypiMirror } else { 'https://pypi.org/simple' }
      $torchArgs = @('--no-cache-dir', 'install', '-r', $torchFile, '--index-url', $torchIndex, '--extra-index-url', $extraIndex)
      & $venvPython -m pip @torchArgs
      $torchExit = $LASTEXITCODE
      Remove-Item $torchFile -Force -ErrorAction SilentlyContinue
      if ($torchExit -ne 0) { throw "pip install (torch from $torchIndex) failed" }
    }

    $baseFile = [IO.Path]::GetTempFileName()
    Set-Content -Path $baseFile -Value $baseReq -Encoding ASCII
    $baseArgs = @('--no-cache-dir', 'install', '-r', $baseFile)
    if ($PypiMirror) { $baseArgs += @('-i', $PypiMirror) }
    & $venvPython -m pip @baseArgs
    $baseExit = $LASTEXITCODE
    Remove-Item $baseFile -Force -ErrorAction SilentlyContinue
    if ($baseExit -ne 0) { throw "pip install failed" }

    # Purge any leftover pip download cache so the install does not leave
    # gigabytes of wheel/cache files behind on small disks.
    & $venvPython -m pip cache purge 2>&1 | Out-Host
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
