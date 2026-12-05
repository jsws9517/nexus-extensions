#Requires -Version 5.1
<#
.SYNOPSIS
Publish a Nexus plugin or a third-party feature package as an independent
branch in the nexus-extensions hub.

.DESCRIPTION
Each extension is published as its own branch:

    plugin/<name>   Nexus-native tool / skill / automation package
    feat/<name>     third-party feature support (service, executable, Docker, ...)

The package directory becomes the branch root. Common build artifacts
(node_modules, .venv, caches, dist, build) are excluded. Binary assets get
Git LFS rules. An extension.json is generated when the package does not
already provide one. The branch is pushed to origin unless -NoPush is used.

Use -Update to republish an existing branch. Without -Update the script
refuses to overwrite an existing branch.

.EXAMPLE
pwsh .\scripts\publish.ps1 -Name my-tool -Kind plugin -Source D:\build\my-tool -Type tool -Summary "Short description"

.EXAMPLE
pwsh .\scripts\publish.ps1 -Name my-ocr -Kind feature -Source D:\build\my-ocr -Type service -Ports 8010 -Summary "Local OCR service" -Update
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$Name,

    [Parameter(Mandatory = $true)]
    [ValidateSet('plugin', 'feature')]
    [string]$Kind,

    [Parameter(Mandatory = $true)]
    [string]$Source,

    [ValidateSet('tool', 'skill', 'automation', 'service', 'executable', 'docker', 'library', 'mcp')]
    [string]$Type,

    [ValidateSet('stable', 'beta', 'prototype', 'deprecated')]
    [string]$Status = 'beta',

    [string]$Summary = '',
    [string]$SummaryZh = '',
    [int[]]$Ports = @(),

    [string]$Message,

    [switch]$Update,
    [switch]$NoPush,
    [switch]$DryRun,

    # Keep the temporary worktree for debugging instead of removing it.
    [switch]$KeepWorktree
)

$ErrorActionPreference = 'Stop'

$script:ExcludeDirNames = @(
    '.git', 'node_modules', '.venv', 'venv', 'env',
    '__pycache__', '.pytest_cache', '.mypy_cache', '.ruff_cache',
    '.cache', '.next', '.turbo', 'build', 'dist', 'target', 'out'
)
$script:ExcludeFilePatterns = @('*.pyc', '*.pyo', '*.log', '.DS_Store', 'Thumbs.db')

$script:LfsRules = [ordered]@{
    '.exe'        = '*.exe filter=lfs diff=lfs merge=lfs -text'
    '.dll'        = '*.dll filter=lfs diff=lfs merge=lfs -text'
    '.onnx'       = '*.onnx filter=lfs diff=lfs merge=lfs -text'
    '.gguf'       = '*.gguf filter=lfs diff=lfs merge=lfs -text'
    '.safetensors'= '*.safetensors filter=lfs diff=lfs merge=lfs -text'
    '.bin'        = '*.bin filter=lfs diff=lfs merge=lfs -text'
    '.pt'         = '*.pt filter=lfs diff=lfs merge=lfs -text'
    '.pth'        = '*.pth filter=lfs diff=lfs merge=lfs -text'
    '.zip'        = '*.zip filter=lfs diff=lfs merge=lfs -text'
    '.7z'         = '*.7z filter=lfs diff=lfs merge=lfs -text'
}

function Fail {
    param([string]$Text)
    throw $Text
}

function Copy-Package {
    param(
        [Parameter(Mandatory = $true)][string]$From,
        [Parameter(Mandatory = $true)][string]$To
    )

    foreach ($item in Get-ChildItem -LiteralPath $From -Force) {
        if ($item.PSIsContainer) {
            if ($script:ExcludeDirNames -contains $item.Name) { continue }
            $dest = Join-Path $To $item.Name
            New-Item -ItemType Directory -Path $dest -Force | Out-Null
            Copy-Package -From $item.FullName -To $dest
            continue
        }

        $skip = $false
        foreach ($pattern in $script:ExcludeFilePatterns) {
            if ($item.Name -like $pattern) { $skip = $true; break }
        }
        if ($skip) { continue }

        Copy-Item -LiteralPath $item.FullName -Destination (Join-Path $To $item.Name) -Force
    }
}

function Write-JsonFile {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)]$Value
    )
    $json = $Value | ConvertTo-Json -Depth 8
    [System.IO.File]::WriteAllText($Path, $json + "`n", [System.Text.UTF8Encoding]::new($false))
}

function Get-BranchWorktreePath {
    param([Parameter(Mandatory = $true)][string]$Branch)
    $path = $null
    foreach ($line in (& git -C $repoRoot worktree list --porcelain)) {
        if ($line -like 'worktree *') {
            $path = $line.Substring('worktree '.Length)
        } elseif ($line -eq "branch refs/heads/$Branch") {
            return $path
        }
    }
    return $null
}

# ── validate inputs ──────────────────────────────────────────────────────────

if ($Name -notmatch '^[a-z0-9][a-z0-9._-]*$') {
    Fail "Name '$Name' is invalid. Use lowercase letters, digits, dot, dash, underscore (must start with a letter or digit)."
}

$prefix = if ($Kind -eq 'plugin') { 'plugin' } else { 'feat' }
$branch = "$prefix/$Name"

if (-not $Type) {
    $Type = if ($Kind -eq 'plugin') { 'tool' } else { 'service' }
}

if (-not (Test-Path -LiteralPath $Source -PathType Container)) {
    Fail "Source directory does not exist: $Source"
}
$sourcePath = (Resolve-Path -LiteralPath $Source).Path.TrimEnd('\', '/')

$repoRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path.TrimEnd('\', '/')
if ($sourcePath -eq $repoRoot) {
    Fail 'Source must be a dedicated package directory, not the hub root itself.'
}
if ($sourcePath -match '[\\/]\.git([\\/]|$)') {
    Fail 'Source must not live inside a .git directory.'
}

& git -C $repoRoot rev-parse --is-inside-work-tree | Out-Null
if ($LASTEXITCODE -ne 0) {
    Fail "Not a git repository: $repoRoot"
}

& git -C $repoRoot remote get-url origin | Out-Null
if ($LASTEXITCODE -ne 0) {
    Fail "No 'origin' remote configured in $repoRoot"
}

& git -C $repoRoot show-ref --verify --quiet "refs/heads/$branch"
$branchExistsLocal = ($LASTEXITCODE -eq 0)

& git -C $repoRoot ls-remote --exit-code --heads origin $branch 2>$null | Out-Null
$branchExistsRemote = ($LASTEXITCODE -eq 0)

$branchExists = $branchExistsLocal -or $branchExistsRemote
$existingWorktree = if ($branchExists) { Get-BranchWorktreePath -Branch $branch } else { $null }

if ($branchExists -and -not $Update) {
    Fail "Branch '$branch' already exists. Re-run with -Update to republish it, or choose another -Name."
}
if (-not $branchExists -and $Update) {
    Write-Host "Branch '$branch' does not exist yet; creating it." -ForegroundColor Yellow
}

$baseRef = '(orphan)'
if ($branchExists) {
    $baseRef = if ($branchExistsLocal) { $branch } else { "origin/$branch" }
}

if ($DryRun) {
    Write-Host 'Dry run - no branch, worktree, or remote change will be made.' -ForegroundColor Cyan
    Write-Host "  Kind   : $Kind"
    Write-Host "  Branch : $branch"
    Write-Host "  Base   : $baseRef"
    Write-Host "  Source : $sourcePath"
    Write-Host "  Type   : $Type"
    Write-Host "  Status : $Status"
    Write-Host "  Ports  : $($Ports -join ', ')"
    Write-Host "  Push   : $(-not $NoPush)"
    return
}

# ── prepare a temporary worktree ─────────────────────────────────────────────

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("nexus-publish-$Name-" + [guid]::NewGuid().ToString('N'))
$worktreeAdded = $false

try {
    if ($branchExists) {
        & git -C $repoRoot worktree add --detach $tmp $baseRef
    } else {
        & git -C $repoRoot worktree add --detach $tmp HEAD
    }
    if ($LASTEXITCODE -ne 0) {
        Fail "git worktree add failed for '$tmp'"
    }
    $worktreeAdded = $true

    # Start from a clean package root: drop every tracked file from the base
    # (or from HEAD when creating an orphan branch), then mirror the source.
    if (-not $branchExists) {
        & git -C $tmp checkout --orphan $branch
        if ($LASTEXITCODE -ne 0) {
            Fail "git checkout --orphan '$branch' failed"
        }
    }
    & git -C $tmp rm -rf --quiet . 2>$null

    Copy-Package -From $sourcePath -To $tmp

    # Add LFS rules for any binary asset actually present.
    $presentExtensions = @(
        Get-ChildItem -LiteralPath $tmp -Recurse -File -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -notmatch '[\\/]\.git[\\/]' } |
            ForEach-Object { $_.Extension.ToLowerInvariant() } |
            Sort-Object -Unique
    )
    $attrPath = Join-Path $tmp '.gitattributes'
    $attrText = if (Test-Path -LiteralPath $attrPath) { Get-Content -LiteralPath $attrPath -Raw } else { '' }
    $lfsLines = @()
    foreach ($ext in $presentExtensions) {
        if (-not $script:LfsRules.Contains($ext)) { continue }
        $rule = $script:LfsRules[$ext]
        $glob = ($rule -split ' ')[0]
        if ($attrText -notmatch [regex]::Escape($glob)) {
            $lfsLines += $rule
        }
    }
    if ($lfsLines.Count -gt 0) {
        $parts = @()
        if ($attrText.Trim().Length -gt 0) { $parts += $attrText.TrimEnd() }
        $parts += $lfsLines
        [System.IO.File]::WriteAllText($attrPath, (($parts -join "`n") + "`n"), [System.Text.UTF8Encoding]::new($false))
    }

    # Provide metadata when the package does not already ship it.
    $manifestPath = Join-Path $tmp 'extension.json'
    if (-not (Test-Path -LiteralPath $manifestPath)) {
        $summaryBlock = [ordered]@{ en = $Summary; zh = $SummaryZh }
        $manifest = [ordered]@{
            name    = $Name
            kind    = $Kind
            type    = $Type
            branch  = $branch
            summary = $summaryBlock
            ports   = @($Ports)
            status  = $Status
        }
        Write-JsonFile -Path $manifestPath -Value $manifest
    }

    & git -C $tmp add -A
    & git -C $tmp diff --cached --quiet
    if ($LASTEXITCODE -eq 0) {
        Fail 'Nothing to publish: the source produced no changes.'
    }

    if (-not $Message) {
        $Message = if ($branchExists) { "publish($Name): update package" } else { "publish($Name): initial package" }
    }
    & git -C $tmp commit -m $Message
    if ($LASTEXITCODE -ne 0) {
        Fail 'git commit failed'
    }

    # In update mode the temporary worktree is detached, so move the local
    # branch ref explicitly. In create mode this is a no-op (same commit).
    $commit = (& git -C $tmp rev-parse HEAD).Trim()
    & git -C $repoRoot update-ref "refs/heads/$branch" $commit
    if ($LASTEXITCODE -ne 0) {
        Fail "Could not update local branch '$branch' to $commit"
    }

    if (-not $NoPush) {
        if ($branchExistsRemote) {
            & git -C $tmp push origin "HEAD:$branch"
        } else {
            & git -C $tmp push -u origin $branch
        }
        if ($LASTEXITCODE -ne 0) {
            Fail "git push failed for '$branch'"
        }
        Write-Host "Published '$branch' to origin." -ForegroundColor Green
    } else {
        Write-Host "Created local branch '$branch' (push skipped by -NoPush)." -ForegroundColor Yellow
    }

    if ($existingWorktree) {
        $hint = "Branch '$branch' is checked out at '$existingWorktree'. The branch ref was moved; run 'git -C `"$existingWorktree`" reset --hard' to refresh that worktree."
        Write-Warning $hint
    }

    # Registry entry to paste into registry.json on main.
    $registryEntry = [ordered]@{
        name    = $Name
        kind    = $Kind
        type    = $Type
        branch  = $branch
        summary = [ordered]@{ en = $Summary; zh = $SummaryZh }
        ports   = @($Ports)
        status  = $Status
    }
    Write-Host ''
    Write-Host 'Add this object to the "extensions" array in registry.json on main:' -ForegroundColor Cyan
    Write-Host ($registryEntry | ConvertTo-Json -Depth 8)
}
finally {
    if ($worktreeAdded -and -not $KeepWorktree) {
        & git -C $repoRoot worktree remove --force $tmp 2>$null | Out-Null
    }
}
