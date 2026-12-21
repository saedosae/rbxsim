<#
.SYNOPSIS
  Promote this rbxsim checkout to the stable copy that the global `rbxsim` command runs.
.DESCRIPTION
  1. Runs the full test suite (skip with -SkipTests). Nothing is copied unless it passes.
  2. Mirrors the repo to %USERPROFILE%\.local\rbxsim-stable (files removed here are removed there).
  3. Makes sure %USERPROFILE%\.local\bin\rbxsim.cmd runs the stable copy.
  4. Reports whether the installed agent skill matches this SKILL.md (it does not overwrite it).
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File sync-stable.ps1
#>
param([switch]$SkipTests)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$stable = Join-Path $env:USERPROFILE '.local\rbxsim-stable'
$shim = Join-Path $env:USERPROFILE '.local\bin\rbxsim.cmd'
$skill = Join-Path $env:USERPROFILE '.agents\skills\rbxsim\SKILL.md'

if (-not $SkipTests) {
    $lune = Get-Command lune -ErrorAction SilentlyContinue
    if ($lune) { $lune = $lune.Source } else { $lune = Join-Path $env:USERPROFILE '.local\bin\lune.exe' }
    # A leftover filter or a foreign RBXSIM_ROOT must not decide what gets promoted.
    $names = 'RBXSIM_ROOT', 'RBXSIM_SPEC', 'RBXSIM_TEST', 'RBXSIM_TIER'
    $saved = @{}
    foreach ($name in $names) {
        $saved[$name] = [Environment]::GetEnvironmentVariable($name)
        [Environment]::SetEnvironmentVariable($name, $null)
    }
    $env:RBXSIM_ROOT = $root
    Push-Location $root
    try {
        & $lune run tests/run_all.luau
        $code = $LASTEXITCODE
    } finally {
        Pop-Location
        foreach ($name in $names) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
    }
    if ($code -ne 0) {
        Write-Host "sync-stable: tests failed (exit $code); the stable copy was not touched."
        exit 1
    }
}

& robocopy $root $stable /MIR /XD .git artifacts __pycache__ /XF *.pyc /NFL /NDL /NJH /NJS /NP /R:2 /W:2
# robocopy: 0-7 are success codes, 8 and above mean something was not copied.
if ($LASTEXITCODE -ge 8) {
    Write-Host "sync-stable: robocopy failed (exit $LASTEXITCODE); $stable may be incomplete. Run this again."
    exit 1
}
Write-Host "sync-stable: mirrored $root -> $stable"

$sha = git -C $root rev-parse --short HEAD
if ($LASTEXITCODE -ne 0 -or -not $sha) { throw 'sync-stable: cannot resolve build SHA' }
$changes = @(git -C $root status --porcelain)
if ($LASTEXITCODE -ne 0) { throw 'sync-stable: cannot determine working tree status' }
$dirty = $changes.Count -gt 0
if ($dirty) { Write-Warning "sync-stable: DIRTY working tree! Promoting uncommitted changes on top of $sha." }
$build = [ordered]@{ sha = $sha; dirty = $dirty; syncedAt = [DateTime]::UtcNow.ToString('o') }
[IO.File]::WriteAllText((Join-Path $stable 'BUILD.json'), ($build | ConvertTo-Json), [Text.UTF8Encoding]::new($false))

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
