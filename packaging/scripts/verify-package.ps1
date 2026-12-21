# Verify the packaged QueryGate desktop launches its bundled sidecar from a
# temp folder outside the repo and closes cleanly.
#
# Run from any cwd:  pwsh -NoProfile -File packaging\scripts\verify-package.ps1
# All paths derive from $PSScriptRoot; the repo root is two parents above it.
#
# Prints PASS <name> / FAIL <name> lines and a "N/N checks passed" summary.
# Exit 0 only when every check passes; exit 1 otherwise. The staging copy is
# removed in `finally` even on failure.
$ErrorActionPreference = 'Stop'

$scriptDir = $PSScriptRoot
$root = Split-Path -Parent (Split-Path -Parent $scriptDir)

$distQueryGate = Join-Path $root 'dist\QueryGate'
$desktopExe    = Join-Path $distQueryGate 'QueryGate.exe'
$sidecarExe    = Join-Path $distQueryGate 'backend\querygate-backend.exe'

if (-not (Test-Path -LiteralPath $desktopExe)) { throw "missing bundle exe: $desktopExe" }
if (-not (Test-Path -LiteralPath $sidecarExe)) { throw "missing bundled sidecar: $sidecarExe" }

$script:passCount = 0
$script:failCount = 0

function Report-Pass([string]$name) {
    $script:passCount++
    Write-Host "PASS $name"
}

function Report-Fail([string]$name) {
    $script:failCount++
    Write-Host "FAIL $name"
}

# Fresh staging dir under TEMP (outside the repo).
$stage = Join-Path $env:TEMP ("qg-verify-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
$app   = Join-Path $stage 'QueryGate'
$p = $null

try {
    New-Item -ItemType Directory -Path $stage -Force | Out-Null
    Copy-Item -Path $distQueryGate -Destination $app -Recurse
    Write-Host "staging dir: $app"

    # --- Launch the packaged desktop from outside the repo --------------------
    $p = Start-Process -FilePath (Join-Path $app 'QueryGate.exe') -WorkingDirectory $app -PassThru

    # --- Poll up to 30 s for the ready title ---------------------------------
    $ready = $false
    $exited = $false
    $lastTitle = ''
    $deadline = (Get-Date).AddSeconds(30)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 250
        $exited = $false
        try {
            $p.Refresh()
            $exited = $p.HasExited
        } catch {
            $exited = $true
        }
        if ($exited) { break }
        $lastTitle = $p.MainWindowTitle
        if ($lastTitle -eq 'QueryGate - Ready') { $ready = $true; break }
    }

    if ($ready) {
        Report-Pass 'desktop reaches "QueryGate - Ready" title'
    } elseif ($exited) {
        $null = $p.WaitForExit(5000)   # ensure the exit code is available
        $code = 'unknown'
        try { $code = $p.ExitCode } catch { }
        Report-Fail "desktop exited before ready (exit code $code)"
    } else {
        Report-Fail "timeout waiting for ready title (last title: '$lastTitle')"
    }

    # --- Child check: the direct child must be the staged sidecar ------------
    $stagedSidecar = Join-Path $app 'backend\querygate-backend.exe'
    $desktopExited = $false
    try {
        $p.Refresh()
        $desktopExited = $p.HasExited
    } catch {
        $desktopExited = $true
    }
    if ($desktopExited) {
        Report-Fail 'child check (desktop exited before the child check)'
    } else {
        try {
            $children = Get-CimInstance Win32_Process -Filter "ParentProcessId=$($p.Id)" -ErrorAction SilentlyContinue
        } catch {
            $children = $null
        }
        $match = $children | Where-Object { $_.ExecutablePath -ieq $stagedSidecar }
        if ($match) {
            Report-Pass 'child is the staged sidecar (querygate-backend.exe under the temp stage)'
        } elseif ($children) {
            $paths = (($children | ForEach-Object { $_.ExecutablePath }) -join '; ')
            Report-Fail "child executable path is not the staged sidecar: $paths"
        } else {
            Report-Fail 'no direct child process found for the desktop'
        }
    }

    # --- Close the main window and wait for exit -----------------------------
    $closeResult = $null
    $stillRunning = $false
    try {
        $p.Refresh()
        $stillRunning = -not $p.HasExited
    } catch {
        $stillRunning = $false
    }
    if ($stillRunning) {
        $closeResult = $p.CloseMainWindow()
    }
    $exited = $p.WaitForExit(15000)
    if ($exited) {
        Report-Pass 'desktop exited after CloseMainWindow'
    } else {
        Report-Fail "desktop did not exit within 15 s of CloseMainWindow (CloseMainWindow returned $closeResult)"
    }

    if ($exited) {
        $code = $p.ExitCode
        if ($code -eq 0) {
            Report-Pass 'desktop exit code 0'
        } else {
            Report-Fail "desktop exit code $code (expected 0)"
        }
    } else {
        Report-Fail 'desktop exit code unchecked (process still running)'
    }

    # --- Orphan check --------------------------------------------------------
    # Scope the FAIL to processes whose executable lives under the staging dir:
    # the happy-path close should have reaped the staged sidecar. Any other
    # `querygate-backend` process elsewhere on the machine is not ours and must
    # not cause a FAIL (it is only reported for information).
    Start-Sleep -Milliseconds 500   # small grace for child reaping
    $stageProcs = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
        $_.ExecutablePath -and
        $_.ExecutablePath.StartsWith($stage + '\', [System.StringComparison]::OrdinalIgnoreCase)
    })
    $otherBackends = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
        $_.ExecutablePath -and
        $_.Name -like 'querygate-backend*' -and
        (-not $_.ExecutablePath.StartsWith($stage + '\', [System.StringComparison]::OrdinalIgnoreCase))
    })
    if ($otherBackends.Count -gt 0) {
        Write-Host "INFO: querygate-backend process(es) running outside the staging dir (ignored): $($otherBackends.Count)"
    }
    if ($stageProcs.Count -eq 0) {
        Report-Pass 'no orphan process remains under the staging dir'
    } else {
        $names = (($stageProcs | ForEach-Object { $_.Name }) -join '; ')
        Report-Fail "orphan process(es) still running under the staging dir: $names"
    }
}
finally {
    # Reap the desktop if it is still alive.
    $stillAlive = $false
    if ($p) {
        try {
            $p.Refresh()
            $stillAlive = -not $p.HasExited
        } catch {
            $stillAlive = $false
        }
    }
    if ($stillAlive) {
        try { $p.Kill(); $null = $p.WaitForExit(10000) } catch { }
    }

    # Reap any remaining processes whose executable lives under the staging dir.
    # On Windows killing the desktop alone does NOT reap its sidecar child, so the
    # sidecar would otherwise stay alive and lock files under $stage, making the
    # remove below silently fail. Retry, bounded (~5 s).
    if (Test-Path -LiteralPath $stage) {
        $reapDeadline = (Get-Date).AddSeconds(5)
        do {
            $stageProcs = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
                $_.ExecutablePath -and
                $_.ExecutablePath.StartsWith($stage + '\', [System.StringComparison]::OrdinalIgnoreCase)
            })
            foreach ($sp in $stageProcs) {
                try { Stop-Process -Id $sp.ProcessId -Force -ErrorAction SilentlyContinue } catch { }
            }
            if ($stageProcs.Count -gt 0) { Start-Sleep -Milliseconds 250 }
        } while ($stageProcs.Count -gt 0 -and (Get-Date) -lt $reapDeadline)
    }

    # Remove the staging dir; a failed cleanup must be visible, not silent.
    if (Test-Path -LiteralPath $stage) {
        try {
            Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction Stop
        } catch {
            Write-Host "WARNING: could not fully remove staging dir: $stage ($($_.Exception.Message))"
        }
        if (Test-Path -LiteralPath $stage) {
            Write-Host "WARNING: staging dir still present after cleanup: $stage"
        }
    }
}

Write-Host ''
Write-Host "$($script:passCount)/$($script:passCount + $script:failCount) checks passed"
if ($script:failCount -eq 0) { exit 0 } else { exit 1 }
