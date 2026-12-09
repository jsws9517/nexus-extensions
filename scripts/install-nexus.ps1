# Deploy local-vision and wire it into nexus-coder.
#
#   .\scripts\install-nexus.ps1 -Runtime legacy
#   .\scripts\install-nexus.ps1 -Runtime modern -ModelDir D:\local-vision\models\Florence-2-base
#   .\scripts\install-nexus.ps1 -Runtime legacy -Home D:\local-vision -SkipSetup
#   .\scripts\install-nexus.ps1 -Uninstall
#
# legacy  : nexus-coder spawns the stdio helper; Florence-2 comes from the HF cache.
# modern  : a user/supervisor process serves HTTP; nexus-coder only attaches.
#           LOCAL_VISION_MODEL_DIR is required and is never inferred from the cache.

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
  [switch]$NonInteractive,
  [switch]$RemoveLegacyVars,
  [switch]$NoLink,
  [switch]$Uninstall,
  [switch]$SkipSetup,
  [switch]$NoDeploy,
  [switch]$DryRun
)

$ErrorActionPreference = 'Stop'

$RuntimeEnv = 'LOCAL_VISION_RUNTIME'
$HomeEnv = 'LOCAL_VISION_HOME'
$ModelDirEnv = 'LOCAL_VISION_MODEL_DIR'
$PythonEnv = 'LOCAL_VISION_PYTHON'
$StdioEnv = 'LOCAL_VISION_STDIO'
$ServerEnv = 'LOCAL_VISION_SERVER'
$IdleEnv = 'LOCAL_VISION_IDLE_MS'

$LegacyNames = @(
  'LLMA_VISION_PYTHON',
  'LLMA_VISION_SERVER',
  'LLMA_VISION_IDLE_MS'
)

$AllNames = @(
  $RuntimeEnv,
  $HomeEnv,
  $ModelDirEnv,
  $PythonEnv,
  $StdioEnv,
  $ServerEnv,
  $IdleEnv
) + $LegacyNames

function Get-Setting([string]$Name) {
  $value = [Environment]::GetEnvironmentVariable($Name, 'Process')
  if ($value) { return $value }
  return [Environment]::GetEnvironmentVariable($Name, 'User')
}

function Set-UserEnv([string]$Name, [string]$Value) {
  [Environment]::SetEnvironmentVariable($Name, $Value, 'User')
  [Environment]::SetEnvironmentVariable($Name, $Value, 'Process')
}

function Remove-UserEnv([string]$Name) {
  [Environment]::SetEnvironmentVariable($Name, $null, 'User')
  [Environment]::SetEnvironmentVariable($Name, $null, 'Process')
}

function Test-Interactive {
  if ($NonInteractive) { return $false }
  try { return [Environment]::UserInteractive } catch { return $false }
}

function Select-Folder([string]$Description, [string]$Initial) {
  try {
    Add-Type -AssemblyName System.Windows.Forms | Out-Null
    $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
    $dialog.Description = $Description
    $dialog.ShowNewFolderButton = $true
    if ($Initial -and (Test-Path $Initial)) { $dialog.SelectedPath = $Initial }
    if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
      return $dialog.SelectedPath
    }
  } catch {
    Write-Warning "Folder picker unavailable: $_"
  }
  return $null
}

function Select-File([string]$Filter, [string]$Title) {
  try {
    Add-Type -AssemblyName System.Windows.Forms | Out-Null
    $dialog = New-Object System.Windows.Forms.OpenFileDialog
    $dialog.Filter = $Filter
    $dialog.Title = $Title
    if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
      return $dialog.FileName
    }
  } catch {
    Write-Warning "File picker unavailable: $_"
  }
  return $null
}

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

function Test-ModelDir([string]$Directory) {
  if (-not $Directory -or -not (Test-Path $Directory)) { return $false }
  $required = @(
    'config.json',
    'model.safetensors',
    'preprocessor_config.json',
    'processing_florence2.py',
    'modeling_florence2.py',
    'tokenizer.json',
    'tokenizer_config.json'
  )
  foreach ($name in $required) {
    if (-not (Test-Path (Join-Path $Directory $name))) { return $false }
  }
  return $true
}

if ($Uninstall) {
  foreach ($name in $AllNames) { Remove-UserEnv $name }
  Write-Host '[OK] Removed User-scope local-vision configuration'
  Write-Host '     Deployment files were left in place.'
  exit 0
}

$sourceRoot = [IO.Path]::GetFullPath((Split-Path -Parent $PSScriptRoot))

# ---- runtime ---------------------------------------------------------------
$detectedLegacy = (Get-Setting 'LLMA_VISION_SERVER') -or (Get-Setting 'LLMA_VISION_PYTHON')
$runtimeSource = 'command line'
if (-not $Runtime) {
  $Runtime = Get-Setting $RuntimeEnv
  $runtimeSource = $RuntimeEnv
}
if (-not $Runtime) {
  $Runtime = 'legacy'
  if ($detectedLegacy) {
    $runtimeSource = 'default, migrated from LLMA_VISION_*'
    Write-Warning "Detected old LLMA_VISION_* wiring; migrating to legacy (stdio) runtime."
    Write-Warning "Run with -Runtime modern if you want to keep the HTTP service architecture."
  } else {
    $runtimeSource = 'default'
  }
}
if ($Runtime -notin @('legacy', 'modern')) {
  Write-Warning "Unknown runtime '$Runtime'; falling back to legacy."
  $Runtime = 'legacy'
  $runtimeSource = 'fallback from unknown value'
}

# ---- deployment root -------------------------------------------------------
$homeSource = 'command line'
if (-not $HomeDir) {
  $HomeDir = Get-Setting $HomeEnv
  if ($HomeDir) { $homeSource = $HomeEnv }
}
if (-not $HomeDir) {
  $HomeDir = Get-HomeFromServer (Get-Setting 'LLMA_VISION_SERVER')
  if ($HomeDir) { $homeSource = 'migrated from LLMA_VISION_SERVER' }
}
if (-not $HomeDir) {
  $HomeDir = Get-HomeFromPython (Get-Setting 'LLMA_VISION_PYTHON')
  if ($HomeDir) { $homeSource = 'migrated from LLMA_VISION_PYTHON' }
}
if (-not $HomeDir) {
  $HomeDir = Join-Path $env:USERPROFILE '.nexus\local-vision'
  $homeSource = 'default'
}
$HomeDir = [IO.Path]::GetFullPath($HomeDir)

$entryRelative = if ($Runtime -eq 'modern') { 'src\local_vision_server.py' } else { 'src\local_vision_stdio.py' }
$entryPath = Join-Path $HomeDir $entryRelative
$sameRoot = $sourceRoot -ieq $HomeDir

if ($DryRun) {
  $plannedModelDir = $ModelDir
  $modelSource = 'command line'
  if ($Runtime -eq 'modern' -and -not $plannedModelDir) {
    $plannedModelDir = Get-Setting $ModelDirEnv
    if ($plannedModelDir) {
      $modelSource = $ModelDirEnv
    } else {
      $plannedModelDir = Join-Path $HomeDir 'models\Florence-2-base'
      $modelSource = 'default'
    }
  }
  if ($plannedModelDir) { $plannedModelDir = [IO.Path]::GetFullPath($plannedModelDir) }

  $plannedPython = $Python
  if (-not $plannedPython) { $plannedPython = Get-Setting $PythonEnv }
  if (-not $plannedPython) { $plannedPython = Get-Setting 'LLMA_VISION_PYTHON' }
  if (-not $plannedPython) { $plannedPython = Join-Path $HomeDir '.venv\Scripts\python.exe' }

  $setNames = @(
    "$RuntimeEnv=$Runtime",
    "$HomeEnv=$HomeDir",
    "$PythonEnv=$plannedPython"
  )
  $removeNames = @()
  if ($Runtime -eq 'modern') {
    $setNames += "$ModelDirEnv=$plannedModelDir"
    $removeNames = @($LegacyNames)
  } else {
    $removeNames += $ModelDirEnv
    if ($RemoveLegacyVars) { $removeNames += $LegacyNames }
  }

  $modelTarget = if ($Runtime -eq 'modern') { 'model dir' } else { 'HF cache' }

  Write-Host '[dry-run] No files or environment variables were changed.'
  Write-Host "  RUNTIME  = $Runtime ($runtimeSource)"
  Write-Host "  HOME     = $HomeDir ($homeSource)"
  Write-Host "  ENTRY    = $entryPath"
  Write-Host "  SOURCE   = $sourceRoot"
  Write-Host "  DEPLOY   = $(-not $sameRoot -and -not $NoDeploy)"
  Write-Host "  PYTHON   = $plannedPython"
  if ($Runtime -eq 'modern') {
    Write-Host "  MODEL    = $plannedModelDir ($modelSource; no cache fallback)"
  } else {
    Write-Host '  MODEL    = user-level HuggingFace cache'
  }
  Write-Host "  PERSIST  = $($setNames -join ', ')"
  if ($removeNames.Count) {
    Write-Host "  REMOVE   = $($removeNames -join ', ')"
  } else {
    Write-Host '  REMOVE   = none'
  }
  if ($SkipSetup) {
    Write-Host '  SETUP    = skipped (-SkipSetup)'
  } else {
    $torchNote = ''
    if ($TorchIndexUrl) { $torchNote = " (torch index: $TorchIndexUrl)" }
    elseif ($Cpu) { $torchNote = ' (torch: CPU forced by -Cpu)' }
    else { $torchNote = ' (torch: auto CPU unless NVIDIA/CUDA GPU detected)' }
    Write-Host "  SETUP    = venv + dependencies + model ($modelTarget)$torchNote"
  }
  if ($Runtime -eq 'modern') {
    Write-Host '  SERVICE  = user/supervisor starts scripts/start.ps1; coder attaches only; default port 9090'
  } else {
    Write-Host '  SERVICE  = nexus-coder spawns the stdio helper; no port'
  }
  exit 0
}

if (-not $sameRoot -and -not $NoDeploy) {
  if (-not (Test-Path $HomeDir)) { New-Item -ItemType Directory -Path $HomeDir | Out-Null }
  Write-Host "[deploy] Copying source to $HomeDir"
  & robocopy $sourceRoot $HomeDir /E /XD .git .venv models __pycache__ /XF *.pyc /NFL /NDL /NJH /NJS /NP | Out-Null
  if ($LASTEXITCODE -ge 8) {
    throw "Failed to copy local-vision into $HomeDir (robocopy exit $LASTEXITCODE)"
  }
  # robocopy uses 0-7 for success; reset so later checks are not confused.
  $global:LASTEXITCODE = 0
}

if (-not (Test-Path $entryPath)) {
  if (Test-Interactive) {
    $chosen = Select-Folder "Select the local-vision deployment root (must contain $entryRelative)" $HomeDir
    if ($chosen) {
      $HomeDir = [IO.Path]::GetFullPath($chosen)
      $entryPath = Join-Path $HomeDir $entryRelative
    }
  }
}
if (-not (Test-Path $entryPath)) {
  throw "Deployment entry not found: $entryPath. Deploy the repository first, or pass -Home <dir>."
}

# ---- model directory (modern only) ----------------------------------------
if ($Runtime -eq 'modern') {
  if (-not $ModelDir) { $ModelDir = Get-Setting $ModelDirEnv }
  if (-not $ModelDir) { $ModelDir = Join-Path $HomeDir 'models\Florence-2-base' }
  $ModelDir = [IO.Path]::GetFullPath($ModelDir)
}

# ---- venv / dependencies / weights ---------------------------------------
if (-not $SkipSetup) {
  $setup = Join-Path $HomeDir 'scripts\setup.ps1'
  if (-not (Test-Path $setup)) { $setup = Join-Path $sourceRoot 'scripts\setup.ps1' }
  if (-not (Test-Path $setup)) { throw "setup.ps1 not found under $HomeDir or $sourceRoot" }

  function Invoke-Setup([string]$PythonOverride) {
    # Named parameters must be splatted from a hashtable. An array of
    # '-Runtime', $Runtime, ... binds positionally to setup.ps1, so $Runtime
    # would become the literal '-Runtime', $HomeDir would become 'modern', and
    # the next value would be executed as a command.
    $setupParams = @{
      Runtime = $Runtime
      HomeDir = $HomeDir
    }
    if ($Runtime -eq 'modern') {
      $setupParams['ModelDir'] = $ModelDir
      # Modern links the model dir to the HF cache by default (single copy);
      # -NoLink restores the old copy-or-download behaviour.
      if (-not $NoLink) { $setupParams['Link'] = $true }
    }
    if ($PythonOverride) { $setupParams['Python'] = $PythonOverride }
    if ($Mirror) { $setupParams['Mirror'] = $Mirror }
    if ($PypiMirror) { $setupParams['PypiMirror'] = $PypiMirror }
    if ($TorchIndexUrl) { $setupParams['TorchIndexUrl'] = $TorchIndexUrl }
    if ($Cpu) { $setupParams['Cpu'] = $true }

    # Stream the child output to the terminal instead of letting it flow into
    # the function's return value: otherwise $exitCode becomes an array of log
    # lines (never equal to 0), which makes the caller take the failure branch
    # and pop an interactive file dialog that silently hangs when unattended.
    & $setup @setupParams | Out-Host
    if ($null -eq $LASTEXITCODE) { return 0 }
    return [int]$LASTEXITCODE
  }

  $exitCode = 1
  try {
    $exitCode = Invoke-Setup $Python
  } catch {
    Write-Warning "Setup failed: $_"
    $exitCode = 1
  }

  if ($exitCode -ne 0 -and (Test-Interactive)) {
    $picked = Select-File 'python.exe|python.exe|All files|*.*' 'Select the Python interpreter for local-vision'
    if ($picked) {
      $Python = $picked
      try {
        $exitCode = Invoke-Setup $Python
      } catch {
        Write-Warning "Setup failed with the selected interpreter: $_"
        $exitCode = 1
      }
    }
  }
  if ($exitCode -ne 0) {
    throw 'local-vision setup failed. Fix the Python environment or re-run with -SkipSetup.'
  }
}

# ---- python ---------------------------------------------------------------
$pythonPath = $Python
if (-not $pythonPath) { $pythonPath = Get-Setting $PythonEnv }
if (-not $pythonPath) { $pythonPath = Get-Setting 'LLMA_VISION_PYTHON' }
if (-not $pythonPath) { $pythonPath = Join-Path $HomeDir '.venv\Scripts\python.exe' }

if (-not (Test-Path $pythonPath)) {
  if (Test-Interactive) {
    $picked = Select-File 'python.exe|python.exe|All files|*.*' 'Select python.exe for local-vision'
    if ($picked) { $pythonPath = $picked }
  }
}
if (-not (Test-Path $pythonPath)) {
  throw "Python interpreter not found: $pythonPath. Create the venv first: .\scripts\setup.ps1 -Runtime $Runtime -Home $HomeDir"
}
& $pythonPath --version | Out-Null
if ($LASTEXITCODE -ne 0) { throw "Python interpreter is not runnable: $pythonPath" }

# ---- model directory validation ------------------------------------------
if ($Runtime -eq 'modern' -and -not (Test-ModelDir $ModelDir)) {
  if (Test-Interactive) {
    $chosen = Select-Folder 'Select a complete Florence-2 snapshot directory' $ModelDir
    if ($chosen) { $ModelDir = [IO.Path]::GetFullPath($chosen) }
  }
  if (-not (Test-ModelDir $ModelDir)) {
    throw "Modern model directory is missing or incomplete: $ModelDir. Run scripts\fetch_model.py --runtime modern --dest `"$ModelDir`"."
  }
}

# ---- persist --------------------------------------------------------------
Set-UserEnv $RuntimeEnv $Runtime
Set-UserEnv $HomeEnv $HomeDir
Set-UserEnv $PythonEnv $pythonPath

if ($Runtime -eq 'modern') {
  Set-UserEnv $ModelDirEnv $ModelDir
  foreach ($name in $LegacyNames) { Remove-UserEnv $name }
} else {
  Remove-UserEnv $ModelDirEnv
  if ($RemoveLegacyVars) {
    foreach ($name in $LegacyNames) { Remove-UserEnv $name }
  }
}

Write-Host ''
Write-Host '[OK] local-vision wired into nexus-coder'
Write-Host "  $RuntimeEnv = $Runtime"
Write-Host "  $HomeEnv = $HomeDir"
Write-Host "  $PythonEnv = $pythonPath"
if ($Runtime -eq 'modern') {
  Write-Host "  $ModelDirEnv = $ModelDir"
} else {
  Write-Host '  model = user-level HuggingFace cache'
}
Write-Host ''
Write-Host 'Restart nexus-coder (and the terminal that launches it) to pick these up.'

if ($Runtime -eq 'legacy') {
  Write-Host 'Legacy runtime: nexus-coder spawns the stdio helper; no port is bound.'
  if (-not $RemoveLegacyVars -and $detectedLegacy) {
    Write-Host 'Old LLMA_VISION_* variables were kept for one release; add -RemoveLegacyVars to delete them.'
  }
} else {
  Write-Host 'Modern runtime: start the HTTP service yourself (or under a supervisor):'
  Write-Host "  .\scripts\start.ps1 -Home `"$HomeDir`" -ModelDir `"$ModelDir`" -Port 9090"
  Write-Host 'nexus-coder only attaches to a healthy /health endpoint and never spawns it.'
}
