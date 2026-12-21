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
$versionParts = $version.Split('.')
$version4 = "$($versionParts[0]), $($versionParts[1]), $($versionParts[2]), 0"
$version4Str = "$version.0"
$iconPath = Join-Path $root 'desktop\win\querygate.ico'
if (-not (Test-Path -LiteralPath $iconPath)) { throw "Missing app icon: $iconPath" }

# --- 1. Install/refresh build deps into the project venv only ----------------
& $python -m pip install -r (Join-Path $root 'packaging\requirements.txt') -q
if ($LASTEXITCODE -ne 0) { throw "pip install -r packaging\requirements.txt failed (exit $LASTEXITCODE)" }

# --- 2. Recreate the bundle output (drop any stale zip first) -----------------
# Removing the zip and checksums here means a later failure cannot leave an old
# archive or mismatched hashes beside a missing or partial dist\QueryGate.
# Clear the bundle contents rather than the folder itself so a file manager or
# shell sitting inside dist\QueryGate cannot block an otherwise clean rebuild.
$distQueryGate = Join-Path $root 'dist\QueryGate'
$distBackend   = Join-Path $distQueryGate 'backend'
$zipPath       = Join-Path $root "dist\QueryGate-$version-windows-x64.zip"
$sumsPath      = Join-Path $root 'dist\SHA256SUMS.txt'
if (Test-Path -LiteralPath $distQueryGate) {
    Get-ChildItem -LiteralPath $distQueryGate -Force | Remove-Item -Recurse -Force
}
if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath -Force }
if (Test-Path -LiteralPath $sumsPath) { Remove-Item -LiteralPath $sumsPath -Force }
# Drop the pre-versioning asset name so dist\ never holds two different zips.
$legacyZip = Join-Path $root 'dist\QueryGate-windows-x64.zip'
if (Test-Path -LiteralPath $legacyZip) { Remove-Item -LiteralPath $legacyZip -Force }
New-Item -ItemType Directory -Path $distBackend -Force | Out-Null

# --- 3. Freeze the backend with PyInstaller (onedir + console) ---------------
# PyInstaller's scratch outputs live under packaging\build (never the repo root).
$buildRoot = Join-Path $root 'packaging\build'
New-Item -ItemType Directory -Path $buildRoot -Force | Out-Null

# Generate the backend VERSIONINFO source from desktop\VERSION so both EXEs
# report the same version and original filename metadata.
$versionInfoTemplate = Join-Path $root 'packaging\pyinstaller\version_info.tmpl.txt'
$versionInfoText = (Get-Content -Raw -LiteralPath $versionInfoTemplate).
    Replace('@VERSION4@', $version4).
    Replace('@VERSION4_STR@', $version4Str).
    Replace('@VERSION@', $version)
$versionInfoPath = Join-Path $buildRoot 'version_info.txt'
Set-Content -LiteralPath $versionInfoPath -Value $versionInfoText -Encoding ascii

# Expected benign warning: 'Hidden import "tzdata" not found!' — the backend does
# not use tzdata and the frozen smoke test passes with it, so it is not a failure.
& $python -m PyInstaller --noconfirm --clean --onedir --console --name querygate-backend `
    --noupx `
    --version-file $versionInfoPath `
    --icon $iconPath `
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

# --- 6. Verify Windows metadata on both executables ---------------------------
# Fail the build before packaging if either VERSIONINFO resource is missing or
# drifted from desktop\VERSION (for example a stale generated resource).
function Assert-ExeMetadata {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$FileDescription,
        [Parameter(Mandatory = $true)][string]$OriginalFilename
    )
    if (-not (Test-Path -LiteralPath $Path)) { throw "Metadata check: missing $Path" }
    $vi = (Get-Item -LiteralPath $Path).VersionInfo
    $checks = @(
        @{ Name = 'CompanyName'; Actual = $vi.CompanyName; Expected = 'raducucu82' },
        @{ Name = 'ProductName'; Actual = $vi.ProductName; Expected = 'QueryGate' },
        @{ Name = 'FileDescription'; Actual = $vi.FileDescription; Expected = $FileDescription },
        @{ Name = 'FileVersion'; Actual = $vi.FileVersion; Expected = $version4Str },
        @{ Name = 'ProductVersion'; Actual = $vi.ProductVersion; Expected = $version },
        @{ Name = 'OriginalFilename'; Actual = $vi.OriginalFilename; Expected = $OriginalFilename },
        @{ Name = 'LegalCopyright'; Actual = $vi.LegalCopyright; Expected = 'Copyright (c) 2026 raducucu82' }
    )
    foreach ($check in $checks) {
        if ($check.Actual -ne $check.Expected) {
            throw "Metadata check failed for $Path ($($check.Name)): expected '$($check.Expected)', got '$($check.Actual)'"
        }
    }
}
Assert-ExeMetadata -Path (Join-Path $distQueryGate 'QueryGate.exe') `
    -FileDescription 'QueryGate desktop' -OriginalFilename 'QueryGate.exe'
Assert-ExeMetadata -Path (Join-Path $distBackend 'querygate-backend.exe') `
    -FileDescription 'QueryGate backend sidecar' -OriginalFilename 'querygate-backend.exe'

# --- 7. Leak guard ------------------------------------------------------------
# Runs before the zip is written so a violation cannot leak into the bundle.
# No fixture credentials/config and no tests package may ever ship in dist/.
# On a guard failure the offending bundle is removed so invalid content is never
# left on disk (the zip was already deleted above, so nothing stale can remain).
$leaks = Get-ChildItem -Path $distQueryGate -Recurse -Force -File | Where-Object { $_.Name -eq 'fixture_config.json' }
if ($leaks) {
    Get-ChildItem -LiteralPath $distQueryGate -Force | Remove-Item -Recurse -Force
    throw "Leak guard: fixture_config.json found under dist\QueryGate"
}

$internal = Join-Path $distBackend '_internal'
if (Test-Path -LiteralPath $internal) {
    $testsDirs = Get-ChildItem -Path $internal -Recurse -Force -Directory | Where-Object { $_.Name -eq 'tests' }
    if ($testsDirs) {
        Get-ChildItem -LiteralPath $distQueryGate -Force | Remove-Item -Recurse -Force
        throw "Leak guard: a 'tests' directory exists under dist\QueryGate\backend\_internal"
    }
}

# --- 8. Zip the bundle --------------------------------------------------------
Compress-Archive -Path $distQueryGate -DestinationPath $zipPath -Force

# --- 9. Write SHA-256 checksums for the release assets ------------------------
# The zip entry is verified from dist\; the EXE entries are verified inside the
# extracted QueryGate\ folder. Computed only after the final (unsigned) files
# are in place; any later rebuild produces new hashes.
$hashEntries = @(
    @{ Path = $zipPath; Name = (Split-Path -Leaf $zipPath) }
    @{ Path = (Join-Path $distQueryGate 'QueryGate.exe'); Name = 'QueryGate.exe' }
    @{ Path = (Join-Path $distBackend 'querygate-backend.exe'); Name = 'backend/querygate-backend.exe' }
)
$sumLines = foreach ($entry in $hashEntries) {
    $hash = (Get-FileHash -LiteralPath $entry.Path -Algorithm SHA256).Hash.ToLowerInvariant()
    "$hash  $($entry.Name)"
}
Set-Content -LiteralPath $sumsPath -Value $sumLines -Encoding ascii

# --- 10. Print produced paths -------------------------------------------------
Write-Host "version:     $version"
Write-Host "desktop exe: $(Join-Path $distQueryGate 'QueryGate.exe')"
Write-Host "sidecar exe: $(Join-Path $distBackend 'querygate-backend.exe')"
Write-Host "zip:         $zipPath"
Write-Host "checksums:   $sumsPath"
