# Build the QueryGate Windows bundle: frozen backend sidecar + desktop + zip.
#
# Run from any cwd:  pwsh -NoProfile -File packaging\scripts\build-windows.ps1
# All paths derive from $PSScriptRoot; the repo root is two parents above it.
$ErrorActionPreference = 'Stop'

$scriptDir = $PSScriptRoot
$root = Split-Path -Parent (Split-Path -Parent $scriptDir)

$python = Join-Path $root '.venv\Scripts\python.exe'
$zig    = Join-Path $root '.tools\zig\0.17.0\zig.exe'

# --- 0. Read the single version source (also embedded in the desktop UI) ------
$versionPath = Join-Path $root 'desktop\VERSION'
if (-not (Test-Path -LiteralPath $versionPath)) { throw "Missing version file: $versionPath" }
$version = (Get-Content -Raw -LiteralPath $versionPath).Trim()
if ($version -notmatch '^\d+\.\d+\.\d+$') { throw "desktop\VERSION must be major.minor.patch (got '$version')" }

# --- 1. Install/refresh build deps into the project venv only ----------------
& $python -m pip install -r (Join-Path $root 'packaging\requirements.txt') -q
if ($LASTEXITCODE -ne 0) { throw "pip install -r packaging\requirements.txt failed (exit $LASTEXITCODE)" }

# --- 2. Recreate the bundle output directories (drop any stale zip first) ----
# Removing the zip here means a later failure cannot leave an old zip beside a
# missing or partial dist\QueryGate.
$distQueryGate = Join-Path $root 'dist\QueryGate'
$distBackend   = Join-Path $distQueryGate 'backend'
$zipPath       = Join-Path $root "dist\QueryGate-$version-windows-x64.zip"
if (Test-Path -LiteralPath $distQueryGate) { Remove-Item -LiteralPath $distQueryGate -Recurse -Force }
if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath -Force }
# Drop the pre-versioning asset name so dist\ never holds two different zips.
$legacyZip = Join-Path $root 'dist\QueryGate-windows-x64.zip'
if (Test-Path -LiteralPath $legacyZip) { Remove-Item -LiteralPath $legacyZip -Force }
New-Item -ItemType Directory -Path $distBackend -Force | Out-Null

# --- 3. Freeze the backend with PyInstaller (onedir + console) ---------------
# PyInstaller's scratch outputs live under packaging\build (never the repo root).
$buildRoot = Join-Path $root 'packaging\build'
# Expected benign warning: 'Hidden import "tzdata" not found!' — the backend does
# not use tzdata and the frozen smoke test passes with it, so it is not a failure.
& $python -m PyInstaller --noconfirm --clean --onedir --console --name querygate-backend `
    --distpath  (Join-Path $buildRoot 'dist') `
    --workpath  (Join-Path $buildRoot 'work') `
    --specpath  (Join-Path $buildRoot 'spec') `
    --paths     (Join-Path $root 'backend') `
    (Join-Path $root 'packaging\pyinstaller\querygate-backend-entry.py')
if ($LASTEXITCODE -ne 0) { throw "PyInstaller failed (exit $LASTEXITCODE)" }

# Copy the frozen onedir tree into dist\QueryGate\backend.
Copy-Item -Path (Join-Path $buildRoot 'dist\querygate-backend\*') -Destination $distBackend -Recurse -Force

# --- 4. Build the desktop (ReleaseSafe) --------------------------------------
$env:ZIG_GLOBAL_CACHE_DIR = Join-Path $root '.zig-cache\global'
$env:ZIG_LOCAL_CACHE_DIR  = Join-Path $root '.zig-cache\local'
Push-Location (Join-Path $root 'desktop')
try {
    & $zig build -Dtarget=x86_64-windows-gnu -Doptimize=ReleaseSafe
    if ($LASTEXITCODE -ne 0) { throw "zig build failed (exit $LASTEXITCODE)" }
}
finally {
    Pop-Location
}

# --- 5. Copy desktop artifacts -----------------------------------------------
$bin = Join-Path $root 'desktop\zig-out\bin'
Copy-Item -LiteralPath (Join-Path $bin 'QueryGatePreview.exe') -Destination (Join-Path $distQueryGate 'QueryGate.exe') -Force
Copy-Item -LiteralPath (Join-Path $bin 'NanoUI-LICENSE.txt') -Destination $distQueryGate -Force
Copy-Item -LiteralPath (Join-Path $bin 'NanoUI-THIRD_PARTY_NOTICES.md') -Destination $distQueryGate -Force

# --- 6. Leak guard ------------------------------------------------------------
# Runs before the zip is written so a violation cannot leak into the bundle.
# No fixture credentials/config and no tests package may ever ship in dist/.
# On a guard failure the offending bundle is removed so invalid content is never
# left on disk (the zip was already deleted above, so nothing stale can remain).
$leaks = Get-ChildItem -Path $distQueryGate -Recurse -Force -File | Where-Object { $_.Name -eq 'fixture_config.json' }
if ($leaks) {
    if (Test-Path -LiteralPath $distQueryGate) { Remove-Item -LiteralPath $distQueryGate -Recurse -Force }
    throw "Leak guard: fixture_config.json found under dist\QueryGate"
}

$internal = Join-Path $distBackend '_internal'
if (Test-Path -LiteralPath $internal) {
    $testsDirs = Get-ChildItem -Path $internal -Recurse -Force -Directory | Where-Object { $_.Name -eq 'tests' }
    if ($testsDirs) {
        if (Test-Path -LiteralPath $distQueryGate) { Remove-Item -LiteralPath $distQueryGate -Recurse -Force }
        throw "Leak guard: a 'tests' directory exists under dist\QueryGate\backend\_internal"
    }
}

# --- 7. Zip the bundle --------------------------------------------------------
Compress-Archive -Path $distQueryGate -DestinationPath $zipPath -Force

# --- 8. Print produced paths --------------------------------------------------
Write-Host "version:     $version"
Write-Host "desktop exe: $(Join-Path $distQueryGate 'QueryGate.exe')"
Write-Host "sidecar exe: $(Join-Path $distBackend 'querygate-backend.exe')"
Write-Host "zip:         $zipPath"
