<#
.SYNOPSIS
  Promote this rbxsim checkout to the stable copy that the global `rbxsim` command runs.
.DESCRIPTION
  1. Refuses a checkout with uncommitted changes (override with -AllowDirty) and a second promotion
     while one is running.
  2. Runs the full test suite in parallel shards (skip with -SkipTests). Nothing is copied unless it passes.
  3. Copies the repo plus BUILD.json to <stable>.new, then swaps it in with two folder renames, so
     %USERPROFILE%\.local\rbxsim-stable is always a complete build. The build it replaces stays in
     <stable>.old: to roll back, rename it to rbxsim-stable.
  4. Makes sure %USERPROFILE%\.local\bin\rbxsim.cmd runs the stable copy.
  5. Reports whether the installed agent skill matches this SKILL.md (it does not overwrite it).
.PARAMETER Destination
  Promote to this folder instead, and leave the shim alone (used by the tests).
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File sync-stable.ps1
#>
param([switch]$SkipTests, [switch]$AllowDirty, [string]$Destination)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$stable = Join-Path $env:USERPROFILE '.local\rbxsim-stable'
if ($Destination) { $stable = [IO.Path]::GetFullPath($Destination).TrimEnd('\') }
$staged = "$stable.new"
$previous = "$stable.old"
$shim = Join-Path $env:USERPROFILE '.local\bin\rbxsim.cmd'
$skill = Join-Path $env:USERPROFILE '.agents\skills\rbxsim\SKILL.md'

function Stop-Sync([string]$message) {
    Write-Host "sync-stable: $message"
    exit 1
}

function Get-Checkout {
    $sha = git -C $root rev-parse --short HEAD
    if ($LASTEXITCODE -ne 0 -or -not $sha) { throw 'sync-stable: cannot resolve build SHA' }
    $changes = @(git -C $root status --porcelain)
    if ($LASTEXITCODE -ne 0) { throw 'sync-stable: cannot determine working tree status' }
    [pscustomobject]@{ Sha = $sha; Changes = $changes; Key = "$sha`n$($changes -join "`n")" }
}

# Sessions may be starting rbxsim or have a file open: a rename can fail for a moment.
function Move-Folder([string]$from, [string]$to) {
    for ($try = 1; ; $try++) {
        try { [IO.Directory]::Move($from, $to); return } catch {
            if ($try -ge 20) { throw }
            Start-Sleep -Milliseconds 250
        }
    }
}

New-Item -ItemType Directory -Force -Path (Split-Path $stable) | Out-Null
# Held until this process ends, however it ends.
try {
    $lock = [IO.FileStream]::new("$stable.lock", [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite,
        [IO.FileShare]::None, 1, [IO.FileOptions]::DeleteOnClose)
} catch {
    Stop-Sync "another promotion is probably running, nothing was changed: $($_.Exception.InnerException.Message)"
}
if (-not (Test-Path $stable) -and (Test-Path $previous)) {
    Move-Folder $previous $stable
    Write-Host "sync-stable: an earlier promotion stopped between its two renames; restored the build before it."
}

$checkout = Get-Checkout
$dirty = $checkout.Changes.Count -gt 0
if ($dirty -and -not $AllowDirty) {
    Write-Host ($checkout.Changes -join "`n")
    Stop-Sync "uncommitted changes on top of $($checkout.Sha); commit them or pass -AllowDirty. The stable copy was not touched."
}

if (-not $SkipTests) {
    $lune = Get-Command lune -ErrorAction SilentlyContinue
    if ($lune) { $lune = $lune.Source } else { $lune = Join-Path $env:USERPROFILE '.local\bin\lune.exe' }
    # A leftover filter or a foreign RBXSIM_ROOT must not decide what gets promoted.
    $names = 'RBXSIM_ROOT', 'RBXSIM_SPEC', 'RBXSIM_TEST', 'RBXSIM_TIER', 'RBXSIM_SHARD', 'RBXSIM_JOBS'
    $saved = @{}
    foreach ($name in $names) {
        $saved[$name] = [Environment]::GetEnvironmentVariable($name)
        [Environment]::SetEnvironmentVariable($name, $null)
    }
    $env:RBXSIM_ROOT = $root
    Push-Location $root
    try {
        & $lune run tests/run_parallel.luau
        $code = $LASTEXITCODE
    } finally {
        Pop-Location
        foreach ($name in $names) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
    }
    if ($code -ne 0) { Stop-Sync "tests failed (exit $code); the stable copy was not touched." }
}

& robocopy $root $staged /MIR /XD .git artifacts __pycache__ /XF *.pyc /NFL /NDL /NJH /NJS /NP /R:2 /W:2
# robocopy: 0-7 are success codes, 8 and above mean something was not copied.
if ($LASTEXITCODE -ge 8) { Stop-Sync "robocopy failed (exit $LASTEXITCODE); the stable copy was not touched." }
if ((Get-Checkout).Key -ne $checkout.Key) {
    Stop-Sync 'the checkout changed while it was being tested and copied; the stable copy was not touched. Run this again.'
}
if ($dirty) { Write-Warning "sync-stable: DIRTY working tree! Promoting uncommitted changes on top of $($checkout.Sha)." }
$build = [ordered]@{ sha = $checkout.Sha; dirty = $dirty; syncedAt = [DateTime]::UtcNow.ToString('o') }
[IO.File]::WriteAllText((Join-Path $staged 'BUILD.json'), ($build | ConvertTo-Json), [Text.UTF8Encoding]::new($false))

try {
    if (Test-Path $stable) {
        if (Test-Path $previous) { Remove-Item -LiteralPath $previous -Recurse -Force }
        Move-Folder $stable $previous
    }
} catch {
    Stop-Sync "cannot replace $stable, a program is using it ($($_.Exception.Message)). It was not touched; run this again later."
}
try {
    Move-Folder $staged $stable
} catch {
    if (Test-Path $previous) { Move-Folder $previous $stable }
    Stop-Sync "cannot move the new build into place ($($_.Exception.Message)); the build before it was restored."
}
Write-Host "sync-stable: promoted $root ($($checkout.Sha)) -> $stable (the build before it is in $previous)"
if ($Destination) { exit 0 }

if ((Test-Path $shim) -and (Select-String -Path $shim -SimpleMatch '.local\rbxsim-stable' -Quiet)) {
    Write-Host "sync-stable: $shim already runs the stable copy"
} else {
    $lines = @(
        '@echo off'
        'setlocal'
        'set "RBXSIM_ROOT=%USERPROFILE%\.local\rbxsim-stable"'
        'set "RBXSIM_LUNE=lune"'
        'where lune >nul 2>nul'
        'if errorlevel 1 set "RBXSIM_LUNE=%USERPROFILE%\.local\bin\lune.exe"'
        '"%RBXSIM_LUNE%" run "%RBXSIM_ROOT%\src\cli.luau" -- %*'
        'exit /b %ERRORLEVEL%'
    )
    New-Item -ItemType Directory -Force -Path (Split-Path $shim) | Out-Null
    Set-Content -Path $shim -Value $lines -Encoding ASCII
    Write-Host "sync-stable: wrote $shim"
}

$repoSkill = Join-Path $root 'SKILL.md'
if (-not (Test-Path $skill)) {
    Write-Host "sync-stable: skill NOT installed ($skill is missing)"
} elseif ((Get-FileHash $skill).Hash -eq (Get-FileHash $repoSkill).Hash) {
    Write-Host "sync-stable: skill is in sync with SKILL.md"
} else {
    Write-Host "sync-stable: skill DIFFERS from SKILL.md. To update: Copy-Item '$repoSkill' '$skill'"
}
exit 0
