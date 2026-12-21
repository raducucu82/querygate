#requires -Version 5.1
# UI end-to-end test for the packaged QueryGate desktop (Windows PowerShell 5.1,
# because .NET Framework's UIAutomationClient assemblies are used).
#
# What it proves (against the disposable SQL Server fixture):
# - NanoUI's UI Automation tree really exposes and drives the connection form
# - Add -> Test connection -> Save stores metadata in
#   %LOCALAPPDATA%\QueryGate\connections.json (never the password) and the
#   password in Windows Credential Manager (QueryGate/connection/<id>)
# - Overview shows the selected connection; Start read-only lazily reads the
#   vault password, runs MCP queries, rejects a write, and the live activity
#   feed updates in the UI
# - Settings persists the MCP port in settings.json and a generated MCP API key
#   in Windows Credential Manager; Overview shows the syntax-highlighted
#   OpenCode config JSON (with Copy JSON) only while MCP is running; the key is
#   stable across restarts; changing the port or regenerating (with confirm)
#   stops MCP, persists, and rejects the old key
# - multiple saved connections: select, edit (blank password keeps the stored
#   password), delete (removes metadata + vault entry), selection switch stops MCP
# - restart restores the saved profiles + selected connection from disk/vault
#
# Safety: run with QueryGate closed. The script temporarily moves existing
# connections.json and settings.json aside and backs up/restores the existing
# MCP API key and clipboard in memory in finally; it creates/deletes only
# synthetic E2E profiles and their vault entries. Secrets are never printed.
# It needs backend/tests/fixture_config.json and a running disposable fixture.
# If the fixture config is absent it prints SKIP and exits 0 with zero checks
# (a skip, not a verification pass).

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class QgCred {
    [StructLayout(LayoutKind.Sequential)]
    private struct CREDENTIALW {
        public uint Flags; public uint Type; public IntPtr TargetName; public IntPtr Comment;
        public ulong LastWritten; public uint CredentialBlobSize; public IntPtr CredentialBlob;
        public uint Persist; public uint AttributeCount; public IntPtr Attributes;
        public IntPtr TargetAlias; public IntPtr UserName;
    }
    [DllImport("advapi32.dll", EntryPoint="CredReadW", CharSet=CharSet.Unicode, SetLastError=true)]
    private static extern bool CredRead(string target, uint type, uint flags, out IntPtr cred);
    [DllImport("advapi32.dll", EntryPoint="CredWriteW", CharSet=CharSet.Unicode, SetLastError=true)]
    private static extern bool CredWrite(ref CREDENTIALW cred, uint flags);
    [DllImport("advapi32.dll", EntryPoint="CredDeleteW", CharSet=CharSet.Unicode, SetLastError=true)]
    private static extern bool CredDelete(string target, uint type, uint flags);
    [DllImport("advapi32.dll")]
    private static extern void CredFree(IntPtr buffer);
    public static byte[] ReadBlob(string target, out string username) {
        username = null;
        IntPtr p;
        if (!CredRead(target, 1, 0, out p)) { return null; }
        try {
            CREDENTIALW c = (CREDENTIALW)Marshal.PtrToStructure(p, typeof(CREDENTIALW));
            username = c.UserName == IntPtr.Zero ? null : Marshal.PtrToStringUni(c.UserName);
            if (c.CredentialBlobSize == 0 || c.CredentialBlob == IntPtr.Zero) { return new byte[0]; }
            byte[] b = new byte[c.CredentialBlobSize];
            Marshal.Copy(c.CredentialBlob, b, 0, b.Length);
            return b;
        } finally { CredFree(p); }
    }
    public static bool WriteBlob(string target, string username, byte[] blob) {
        IntPtr t = Marshal.StringToHGlobalUni(target);
        IntPtr u = username == null ? IntPtr.Zero : Marshal.StringToHGlobalUni(username);
        IntPtr b = Marshal.AllocHGlobal(blob.Length == 0 ? 1 : blob.Length);
        try {
            if (blob.Length > 0) { Marshal.Copy(blob, 0, b, blob.Length); }
            CREDENTIALW c = new CREDENTIALW();
            c.Flags = 0; c.Type = 1; c.TargetName = t; c.Comment = IntPtr.Zero; c.LastWritten = 0;
            c.CredentialBlobSize = (uint)blob.Length; c.CredentialBlob = b; c.Persist = 2;
            c.AttributeCount = 0; c.Attributes = IntPtr.Zero; c.TargetAlias = IntPtr.Zero; c.UserName = u;
            return CredWrite(ref c, 0);
        } finally {
            Marshal.FreeHGlobal(t);
            if (u != IntPtr.Zero) { Marshal.FreeHGlobal(u); }
            Marshal.FreeHGlobal(b);
        }
    }
    public static void Delete(string target) { CredDelete(target, 1, 0); }
}
public static class QgScroll {
    [DllImport("user32.dll", EntryPoint="PostMessageW")]
    private static extern bool PostMessage(IntPtr window, uint message, IntPtr wParam, IntPtr lParam);

    public static bool Wheel(IntPtr window, int x, int y, int notches) {
        const uint mouseWheel = 0x020A;
        const int wheelDelta = 120;
        int point = (y << 16) | (x & 0xFFFF);
        return PostMessage(window, mouseWheel, new IntPtr(notches * wheelDelta << 16), new IntPtr(point));
    }
}
"@

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$distDir = Join-Path $repoRoot 'dist\QueryGate'
$fixturePath = Join-Path $repoRoot 'backend\tests\fixture_config.json'
$python = Join-Path $repoRoot '.venv\Scripts\python.exe'
$driver = Join-Path $PSScriptRoot 'ui-mcp-driver.py'
$appVersion = (Get-Content -Raw -LiteralPath (Join-Path $repoRoot 'desktop\VERSION')).Trim()
$storePath = Join-Path $env:LOCALAPPDATA 'QueryGate\connections.json'
$settingsPath = Join-Path $env:LOCALAPPDATA 'QueryGate\settings.json'
$mcpApiKeyTarget = 'QueryGate/mcp/api-key'

if (-not (Test-Path -LiteralPath (Join-Path $distDir 'QueryGate.exe'))) {
    Write-Output "FAIL missing packaged bundle: $distDir"
    exit 1
}
if (-not (Test-Path -LiteralPath $fixturePath)) {
    Write-Output 'SKIP fixture_config.json not present (no checks run; this is not a verification pass)'
    exit 0
}
if (-not (Test-Path -LiteralPath $python)) {
    Write-Output 'FAIL missing .venv Python (needed for the MCP driver)'
    exit 1
}
$fixture = Get-Content -LiteralPath $fixturePath -Raw | ConvertFrom-Json

$script:passes = 0
$script:checks = 0
$script:failed = $false
$script:proc = $null
$script:root = $null
$script:token = ''
$script:seen_keys = @()
$script:seen_ids = @()
$script:had_store = $false
$script:had_settings = $false
$script:settings_backup_taken = $false
$script:had_api_key = $false
$script:api_key_backup_taken = $false
$script:api_key_user = 'querygate'
$script:api_key_backup = $null
$script:had_clipboard = $false
$script:clipboard_backup = $null
$backupPath = $null
$settingsBackupPath = $null
$stageRoot = $null

function Register-Key([string]$key) {
    if ($key -and ($script:seen_keys -notcontains $key)) { $script:seen_keys += $key }
    $script:token = $key
}

function Protect([string]$text) {
    $out = $text
    if ($fixture.password) { $out = $out.Replace([string]$fixture.password, '<redacted>') }
    foreach ($k in $script:seen_keys) {
        if ($k) { $out = $out.Replace([string]$k, '<redacted>') }
    }
    return $out
}

function Assert([bool]$condition, [string]$name) {
    $script:checks += 1
    if ($condition) {
        $script:passes += 1
        Write-Output "PASS $name"
    } else {
        Write-Output "FAIL $name"
        throw "check failed: $name"
    }
}

function Wait-Until([scriptblock]$check, [int]$seconds = 15) {
    $deadline = [DateTime]::UtcNow.AddSeconds($seconds)
    while ([DateTime]::UtcNow -lt $deadline) {
        if (& $check) { return $true }
        Start-Sleep -Milliseconds 150
    }
    return $false
}

function Find-ByName([string]$name, $controlType) {
    $cond = New-Object System.Windows.Automation.AndCondition(
        (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::NameProperty, $name)),
        (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, $controlType)))
    return $script:root.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $cond)
}

function Get-Texts {
    $cond = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Text)
    $out = @()
    $all = $script:root.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cond)
    foreach ($el in $all) { $out += $el.Current.Name }
    return $out
}

function Wait-Text([string]$name, [int]$seconds = 15) {
    return (Wait-Until { ($null -ne (Find-ByName $name ([System.Windows.Automation.ControlType]::Text))) } $seconds)
}

function Wait-TextMatch([string]$pattern, [int]$seconds = 15) {
    return (Wait-Until { @((Get-Texts) | Where-Object { $_ -match $pattern }).Count -gt 0 } $seconds)
}

function Click-Button([string]$name) {
    $b = Find-ByName $name ([System.Windows.Automation.ControlType]::Button)
    if (-not $b) { throw "button not found: $name" }
    if (-not $b.Current.IsEnabled) { throw "button is disabled: $name" }
    $b.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    Start-Sleep -Milliseconds 350
}

function Click-DialogButton([string]$name) {
    $cond = New-Object System.Windows.Automation.AndCondition(
        (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::NameProperty, $name)),
        (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Button)))
    $buttons = @($script:root.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cond))
    # The dialog renders after the page, so its button is the last match (the
    # row's own Delete button can remain UIA-enabled behind the modal overlay).
    for ($i = $buttons.Count - 1; $i -ge 0; $i--) {
        $b = $buttons[$i]
        if ($b.Current.IsEnabled) {
            $b.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
            Start-Sleep -Milliseconds 350
            return
        }
    }
    throw "dialog button not found: $name"
}

function Set-Edit([string]$name, [string]$value, [bool]$secret = $false) {
    $e = Find-ByName $name ([System.Windows.Automation.ControlType]::Edit)
    if (-not $e) { throw "field not found: $name" }
    $vp = $e.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
    if ($vp.Current.IsReadOnly) { throw "field is read-only: $name" }
    $vp.SetValue($value)
    Start-Sleep -Milliseconds 80
    if (-not $secret) {
        if ($vp.Current.Value -ne $value) { throw "field did not take the expected value: $name" }
    }
}

function Get-EditValue([string]$name) {
    $e = Find-ByName $name ([System.Windows.Automation.ControlType]::Edit)
    if (-not $e) { throw "field not found: $name" }
    $vp = $e.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
    return $vp.Current.Value
}

function Get-RowButton([string]$profileName, [string]$buttonName) {
    $nameEl = Find-ByName $profileName ([System.Windows.Automation.ControlType]::Text)
    if (-not $nameEl) { throw "profile row not found: $profileName" }
    $nr = $nameEl.Current.BoundingRectangle
    $targetY = $nr.Top + $nr.Height / 2
    $cond = New-Object System.Windows.Automation.AndCondition(
        (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::NameProperty, $buttonName)),
        (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Button)))
    $buttons = $script:root.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cond)
    $best = $null
    $bestDiff = [double]::MaxValue
    foreach ($b in $buttons) {
        if (-not $b.Current.IsEnabled) { continue }
        $r = $b.Current.BoundingRectangle
        $diff = [Math]::Abs(($r.Top + $r.Height / 2) - $targetY)
        if ($diff -lt $bestDiff) { $bestDiff = $diff; $best = $b }
    }
    if ((-not $best) -or ($bestDiff -gt 80)) { throw "row button '$buttonName' not found near profile '$profileName'" }
    return $best
}

function Click-RowButton([string]$profileName, [string]$buttonName) {
    $b = Get-RowButton $profileName $buttonName
    $b.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    Start-Sleep -Milliseconds 350
}

function Start-App {
    $info = New-Object System.Diagnostics.ProcessStartInfo
    $info.FileName = $exePath
    $info.UseShellExecute = $false
    $info.WorkingDirectory = [System.IO.Path]::GetDirectoryName($exePath)
    $script:proc = [System.Diagnostics.Process]::Start($info)
    $script:root = $null
    $deadline = [DateTime]::UtcNow.AddSeconds(30)
    while ([DateTime]::UtcNow -lt $deadline) {
        Start-Sleep -Milliseconds 200
        $script:proc.Refresh()
        if ($script:proc.HasExited) { throw "desktop exited before ready (exit code $($script:proc.ExitCode))" }
        if ($script:proc.MainWindowHandle -ne 0 -and $script:proc.MainWindowTitle -eq 'QueryGate - Ready') {
            $script:root = [System.Windows.Automation.AutomationElement]::FromHandle([IntPtr]$script:proc.MainWindowHandle)
            return
        }
    }
    throw 'timed out waiting for QueryGate - Ready'
}

function Close-AppCleanly {
    $p = $script:proc
    if ($null -eq $p) { return $false }
    try { if (-not $p.HasExited) { $null = $p.CloseMainWindow() } } catch { }
    $exited = $p.WaitForExit(15000)
    if (-not $exited) {
        try { $p.Kill() } catch { }
        $null = $p.WaitForExit(5000)
        $script:proc = $null
        return $false
    }
    $ok = ($p.ExitCode -eq 0)
    $script:proc = $null
    return $ok
}

function Get-StageProcesses {
    return @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
        $_.ExecutablePath -and $_.ExecutablePath.StartsWith($stagePrefix, [System.StringComparison]::OrdinalIgnoreCase)
    })
}

function Wait-NoStageProcesses([int]$seconds = 5) {
    return (Wait-Until { (Get-StageProcesses).Count -eq 0 } $seconds)
}

function Get-StoreObject {
    if (-not (Test-Path -LiteralPath $storePath)) { return $null }
    return (Get-Content -LiteralPath $storePath -Raw | ConvertFrom-Json)
}

function Get-StoreProfiles {
    $obj = Get-StoreObject
    if ($null -eq $obj) { return @() }
    $list = @($obj.connections)
    foreach ($c in $list) {
        if ($script:seen_ids -notcontains [string]$c.id) { $script:seen_ids += [string]$c.id }
    }
    return $list
}

function Test-CredentialTarget([string]$target) {
    $out = (& cmdkey.exe "/list:$target" 2>&1 | Out-String)
    return -not ($out -match '\*\s*NONE\s*\*')
}

function Test-VaultEntry([string]$id) {
    return Test-CredentialTarget "QueryGate/connection/$id"
}

function Get-SettingsObject {
    if (-not (Test-Path -LiteralPath $settingsPath)) { return $null }
    return (Get-Content -LiteralPath $settingsPath -Raw | ConvertFrom-Json)
}

function Get-SettingsKey {
    $texts = @(Get-Texts)
    $found = $texts | Where-Object { $_ -match '^[A-Za-z0-9_-]{43}$' } | Select-Object -First 1
    if ($found) { return [string]$found }
    return ''
}

function Wait-SettingsKey([int]$seconds = 10) {
    $deadline = [DateTime]::UtcNow.AddSeconds($seconds)
    while ([DateTime]::UtcNow -lt $deadline) {
        $k = Get-SettingsKey
        if ($k) { return $k }
        Start-Sleep -Milliseconds 150
    }
    return ''
}

function Wait-NewSettingsKey([string]$oldKey, [int]$seconds = 10) {
    $deadline = [DateTime]::UtcNow.AddSeconds($seconds)
    while ([DateTime]::UtcNow -lt $deadline) {
        $k = Get-SettingsKey
        if ($k -and ($k -ne $oldKey)) { return $k }
        Start-Sleep -Milliseconds 150
    }
    return ''
}

function Get-FreeLoopbackPort {
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $port = ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
    $listener.Stop()
    return $port
}

function Test-McpConfigShown {
    $cond = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Text)
    foreach ($el in $script:root.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cond)) {
        if ([string]$el.Current.Name -like '*"$schema"*') { return $true }
    }
    return $false
}

function Toggle-McpConfigInUi {
    $toggle = Find-ByName 'OpenCode MCP config' ([System.Windows.Automation.ControlType]::Button)
    if (-not $toggle) { throw 'OpenCode config collapse toggle not found' }
    $toggle.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
}

function Get-McpConfigFromUi {
    if (-not (Test-McpConfigShown)) { Toggle-McpConfigInUi }
    $script:mcpConfigEl = $null
    $visible = Wait-Until {
        $cond = New-Object System.Windows.Automation.PropertyCondition(
            [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
            [System.Windows.Automation.ControlType]::Text)
        foreach ($el in $script:root.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cond)) {
            $name = [string]$el.Current.Name
            if ($name -like '*"$schema"*' -and $name -like '*"Authorization"*' -and [double]$el.Current.BoundingRectangle.Height -ge 180) {
                $script:mcpConfigEl = $el; break
            }
        }
        return ($null -ne $script:mcpConfigEl)
    } 15
    if (-not $visible) { throw 'OpenCode config JSON not visible in Overview' }
    $json = [string]$script:mcpConfigEl.Current.Name
    # Display indentation uses non-breaking spaces so replacing whitespace for JSON parsing is safe.
    $json = $json.Replace([string][char]0x00A0, ' ')
    $obj = $json | ConvertFrom-Json
    $server = $obj.mcp.servers.querygate
    $auth = [string]$server.headers.Authorization
    if (-not $auth.StartsWith('Bearer ')) { throw 'MCP config missing Bearer Authorization header' }
    $key = $auth.Substring(7)
    Register-Key $key
    return @{ url = [string]$server.url; token = $key; json = $json; config = $obj; height = [double]$script:mcpConfigEl.Current.BoundingRectangle.Height }
}

function Copy-ConfigFromUi {
    Click-Button 'Copy JSON'
    $shown = Wait-Until { $null -ne (Find-ByName 'Copied' ([System.Windows.Automation.ControlType]::Button)) } 5
    if (-not $shown) { throw 'Copy JSON did not show Copied' }
    $clip = Get-Clipboard -Raw -ErrorAction Stop
    return [string]$clip
}

function Invoke-McpDriver([hashtable]$mcp) {
    $body = @{ url = $mcp.url; token = $mcp.token }
    if ($mcp.ContainsKey('reject_token')) { $body.reject_token = $mcp.reject_token }
    if ($mcp.ContainsKey('mode')) { $body.mode = $mcp.mode }
    $payload = $body | ConvertTo-Json -Compress
    $raw = @($payload | & $python $driver 2>&1 | ForEach-Object { [string]$_ })
    $line = $raw | Where-Object { $_ -match '^\s*\{' } | Select-Object -Last 1
    if (-not $line) { throw "MCP driver produced no result (exit $LASTEXITCODE)" }
    return ($line | ConvertFrom-Json)
}

function Start-McpPresence([hashtable]$mcp) {
    $info = New-Object System.Diagnostics.ProcessStartInfo
    $info.FileName = $python
    $info.Arguments = '"' + $driver + '" --hold-presence'
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardInput = $true
    $client = [System.Diagnostics.Process]::Start($info)
    $payload = @{ url = $mcp.url; token = $mcp.token } | ConvertTo-Json -Compress
    $client.StandardInput.WriteLine($payload)
    $client.StandardInput.Flush()
    return $client
}

function Wait-ClientCount([int]$count) {
    return (Wait-Until {
        $texts = @(Get-Texts)
        $index = [Array]::IndexOf($texts, 'Connected clients')
        return ($index -gt 0 -and $texts[$index - 1] -eq [string]$count)
    } 10)
}

function Scroll-Overview([int]$notches) {
    $bounds = $script:root.Current.BoundingRectangle
    $x = [int]($bounds.Left + 0.8 * $bounds.Width)
    $y = [int]($bounds.Top + 0.5 * $bounds.Height)
    if (-not [QgScroll]::Wheel($script:proc.MainWindowHandle, $x, $y, $notches)) {
        throw 'Could not scroll Overview'
    }
}

function Open-AddForm {
    Click-Button 'Connections'
    if (-not (Wait-Text 'Saved connections' 5)) { throw 'Connections page did not open' }
    Click-Button 'Add connection'
    if (-not (Wait-Text 'Add SQL Server connection' 5)) { throw 'Add form did not open' }
}

function Fill-ConnectionForm([string]$name, [string]$password) {
    Set-Edit 'Connection name' $name
    Set-Edit 'Host' ([string]$fixture.host)
    Set-Edit 'Port' ([string]$fixture.port)
    Set-Edit 'Database' ([string]$fixture.database)
    Set-Edit 'Username' ([string]$fixture.login)
    Set-Edit 'Password' $password $true
}

try {
    $stageRoot = Join-Path $env:TEMP ('qg-ui-e2e-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $stagePrefix = $stageRoot.TrimEnd('\') + '\'
    New-Item -ItemType Directory -Path $stageRoot -Force | Out-Null
    $stageBundle = Join-Path $stageRoot 'QueryGate'
    Copy-Item -LiteralPath $distDir -Destination $stageBundle -Recurse
    $exePath = Join-Path $stageBundle 'QueryGate.exe'
    $backupPath = Join-Path $stageRoot 'connections.backup.json'
    $settingsBackupPath = Join-Path $stageRoot 'settings.backup.json'

    $script:had_store = Test-Path -LiteralPath $storePath
    if ($script:had_store) { Copy-Item -LiteralPath $storePath -Destination $backupPath -Force }
    if (Test-Path -LiteralPath $storePath) { Remove-Item -LiteralPath $storePath -Force }

    $script:had_settings = Test-Path -LiteralPath $settingsPath
    if ($script:had_settings) { Copy-Item -LiteralPath $settingsPath -Destination $settingsBackupPath -Force }
    $script:settings_backup_taken = $true
    if (Test-Path -LiteralPath $settingsPath) { Remove-Item -LiteralPath $settingsPath -Force }

    $backupUser = $null
    $script:api_key_backup = [QgCred]::ReadBlob($mcpApiKeyTarget, [ref]$backupUser)
    $script:had_api_key = ($null -ne $script:api_key_backup)
    if ($backupUser) { $script:api_key_user = [string]$backupUser }
    $script:api_key_backup_taken = $true
    [QgCred]::Delete($mcpApiKeyTarget)

    try {
        $cb = Get-Clipboard -Raw -ErrorAction Stop
        $script:clipboard_backup = if ($null -eq $cb) { '' } else { [string]$cb }
        $script:had_clipboard = $true
    } catch { $script:had_clipboard = $false }

    # --- Launch 1: add, test, save, lazy vault start, MCP, activity ---------
    Start-App
    Assert (Wait-Text ("QueryGate v$appVersion") 10) 'sidebar shows the packaged app version'
    Assert (Wait-Text 'No saved connection selected.' 10) 'Overview starts with no saved connection selected'
    Assert (-not (Test-Path -LiteralPath $storePath)) 'no connections.json exists before the first save'

    Click-Button 'Settings'
    Assert ((Wait-Text 'MCP API key' 10) -and (Wait-Text 'MCP server port' 5)) 'Settings page shows MCP port and API key sections'
    Assert ((Wait-Text 'About' 5) -and (Wait-Text ("QueryGate v$appVersion") 5)) 'Settings page shows the About version section'
    Assert ((Get-EditValue 'MCP port') -eq '8765') 'Settings prefills the default MCP port'
    $settingsKey = Wait-SettingsKey 10
    Assert ($settingsKey -match '^[A-Za-z0-9_-]{43}$') 'Settings displays a generated 43-character MCP API key'
    Register-Key $settingsKey
    Assert (Test-CredentialTarget $mcpApiKeyTarget) 'the generated MCP API key is stored in Windows Credential Manager'
    Assert (-not (Test-Path -LiteralPath $settingsPath)) 'default MCP port does not write settings.json before saving'

    Open-AddForm
    Fill-ConnectionForm 'E2E Primary' ([string]$fixture.password)
    Click-Button 'Test connection'
    Assert (Wait-Text 'Connection test passed.' 25) 'form Test connection passes with a typed password (UI Automation SetValue)'
    Assert (-not (Test-Path -LiteralPath $storePath)) 'Test connection does not save the profile'

    Click-Button 'Save connection'
    Assert (Wait-Text 'E2E Primary' 10) 'saved profile appears in the Connections list'
    $primary = @(Get-StoreProfiles)[0]
    $primaryId = [string]$primary.id
    $storeRaw = Get-Content -LiteralPath $storePath -Raw
    $storeObj = $storeRaw | ConvertFrom-Json
    Assert ((@(Get-StoreProfiles).Count -eq 1) -and ($primary.name -eq 'E2E Primary')) 'connections.json holds the saved profile name'
    Assert (($primary.host -eq [string]$fixture.host) -and ([int]$primary.port -eq [int]$fixture.port) -and
        ($primary.database -eq [string]$fixture.database) -and ($primary.username -eq [string]$fixture.login)) 'connections.json holds non-secret connection fields'
    Assert ([string]$storeObj.selected_id -eq $primaryId) 'connections.json records the selected profile id'
    Assert (-not $storeRaw.Contains([string]$fixture.password)) 'connections.json never contains the password'
    Assert (Test-VaultEntry $primaryId) 'password is stored in Windows Credential Manager under the profile id'
    Assert ((Wait-Text 'SELECTED' 5)) 'the selected profile is marked in the list'

    Click-Button 'Overview'
    Assert (Wait-Text 'Selected connection: E2E Primary' 10) 'Overview shows the selected connection'
    Click-Button 'Start read-only'
    Assert (Wait-Text 'READ-ONLY  /  RUNNING' 20) 'Start read-only lazily loads the vault password and starts MCP'
    Assert (-not (Test-McpConfigShown)) 'Overview shows the OpenCode config JSON collapsed by default'
    $mcp = Get-McpConfigFromUi
    Assert ($mcp.config.'$schema' -eq 'https://opencode.ai/config.json') 'Overview config JSON includes the OpenCode schema'
    Assert (($mcp.config.mcp.servers.querygate.type -eq 'remote') -and ($mcp.config.mcp.servers.querygate.oauth -eq $false)) 'Overview config JSON is a remote no-OAuth OpenCode server'
    Assert ($mcp.url -eq 'http://127.0.0.1:8765/mcp') 'Overview config JSON uses the default MCP endpoint URL'
    Assert ($mcp.token -eq $settingsKey) 'Overview config JSON uses the persistent API key shown in Settings'
    Assert ($mcp.height -ge 180) 'Overview renders the config JSON as a multiline block'
    Assert ($mcp.json.Contains('"Authorization": "Bearer ' + $mcp.token + '"')) 'Overview renders the Authorization Bearer header line'
    Assert (-not $mcp.json.Contains([string]$fixture.password)) 'Overview config JSON never contains the database password'
    $clipJson = Copy-ConfigFromUi
    $clipObj = $clipJson | ConvertFrom-Json
    $clipServer = $clipObj.mcp.servers.querygate
    Assert (($clipServer.url -eq 'http://127.0.0.1:8765/mcp') -and ($clipServer.headers.Authorization -eq ('Bearer ' + $settingsKey))) 'Copy JSON copies the live OpenCode config to the clipboard'
    Assert (-not $clipJson.Contains([string]$fixture.password)) 'Copied config contains no database password'
    Toggle-McpConfigInUi
    Assert (Wait-Until { -not (Test-McpConfigShown) } 5) 'OpenCode config collapse toggle hides the JSON'
    Toggle-McpConfigInUi
    Assert (Wait-Until { Test-McpConfigShown } 5) 'OpenCode config collapse toggle expands the JSON again'

    Assert (Wait-ClientCount 0) 'MCP status card starts at zero connected clients'
    $firstClient = $secondClient = $null
    try {
        $firstClient = Start-McpPresence $mcp
        Assert (Wait-ClientCount 1) 'The first idle client counts without calling a tool'
        $secondClient = Start-McpPresence $mcp
        Assert (Wait-ClientCount 2) 'The second idle client counts independently'
        $secondClient.Kill()
        Assert (Wait-ClientCount 1) 'An abrupt client exit decrements the count'
        $firstClient.StandardInput.Close()
        Assert (Wait-ClientCount 0) 'A graceful disconnect decrements the count'
    } finally {
        foreach ($client in @($firstClient, $secondClient)) {
            if ($client) {
                if (-not $client.WaitForExit(3000)) { $client.Kill(); $client.WaitForExit() }
                $client.Dispose()
            }
        }
    }
    $metadata = Invoke-McpDriver @{ url = $mcp.url; token = $mcp.token; mode = 'metadata' }
    Assert ($metadata.metadata_ok -and $metadata.missing_rejected) 'MCP metadata includes the primary key and its index, and rejects an unknown table'

    Scroll-Overview -40
    Assert ((Wait-Text 'Describe table' 10) -and (Wait-Text 'Completed' 5) -and (Wait-Text 'Unknown object' 5)) 'Overview shows metadata outcomes before any SQL query and while MCP runs'
    $mcpResult = Invoke-McpDriver $mcp
    Assert ($mcpResult.query_ok -and $mcpResult.count_ok) 'MCP query returns rows [[7]] from the live fixture'
    Assert ($mcpResult.delete_rejected) 'MCP DELETE is rejected with POLICY_REJECTED'
    Assert ((Wait-Text 'SQL query' 10) -and (Wait-Text 'Rejected by policy' 5) -and (Wait-TextMatch 'ms.*rows' 5)) 'Overview updates in place for successful and rejected SQL calls'
    Assert (-not (Wait-Text 'DELETE FROM sales.Orders' 1)) 'Overview omits SQL previews'
    Click-Button 'Activity'
    Assert ((Wait-Text 'SELECT COUNT(*) AS n FROM sales.Orders' 5) -and (Wait-Text 'DELETE FROM sales.Orders' 5)) 'Activity shows the completed and rejected SQL previews'
    Click-Button 'Overview'
    Scroll-Overview 40

    # --- Settings: persistent key, port change, regeneration ---------------
    Click-Button 'Stop MCP'
    Assert (Wait-Text 'STOPPED' 10) 'Stop MCP returns to STOPPED'
    Assert (Wait-Until { $texts = @(Get-Texts); return (@($texts | Where-Object { $_ -like '*"$schema"*' }).Count -eq 0) } 5) 'OpenCode config JSON is hidden when MCP stops'
    Assert (Wait-Text 'MCP stopped' 5) 'The MCP status card shows that MCP stopped'
    Assert ((Wait-Text 'Tool calls' 5) -and (Wait-Text '6' 5) -and (Wait-Text '2' 5)) 'Overview metrics count six calls and two rejections'
    Click-Button 'Start read-only'
    Assert (Wait-Text 'READ-ONLY  /  RUNNING' 20) 'Start read-only restarts MCP with the persistent key'
    $mcp2 = Get-McpConfigFromUi
    Assert (($mcp2.token -eq $settingsKey) -and ($mcp2.url -eq 'http://127.0.0.1:8765/mcp')) 'restart reuses the same persistent API key and config JSON'

    $altPort = Get-FreeLoopbackPort
    while ($altPort -eq 8765 -or $altPort -eq [int]$fixture.port) { $altPort = Get-FreeLoopbackPort }
    Click-Button 'Settings'
    Set-Edit 'MCP port' ([string]$altPort)
    Click-Button 'Save port'
    Assert (Wait-TextMatch 'MCP port saved' 5) 'Save port reports the saved port'
    $settingsRaw = Get-Content -LiteralPath $settingsPath -Raw
    $settingsObj = $settingsRaw | ConvertFrom-Json
    Assert (([int]$settingsObj.mcp_port -eq $altPort) -and ([int]$settingsObj.v -eq 1)) 'settings.json persists the new MCP port'
    Assert (-not $settingsRaw.Contains($settingsKey)) 'settings.json never contains the MCP API key'
    Assert (Test-CredentialTarget $mcpApiKeyTarget) 'MCP API key remains in Windows Credential Manager after port save'
    Click-Button 'Overview'
    Assert (Wait-Text 'STOPPED' 10) 'saving a new MCP port stops the running MCP server'
    Click-Button 'Start read-only'
    Assert (Wait-Text 'READ-ONLY  /  RUNNING' 20) 'Start read-only serves MCP on the saved port'
    $mcpAlt = Get-McpConfigFromUi
    Assert (($mcpAlt.url -eq ('http://127.0.0.1:' + $altPort + '/mcp')) -and ($mcpAlt.token -eq $settingsKey)) 'Overview config JSON uses the saved port and same API key'
    $altResult = Invoke-McpDriver $mcpAlt
    Assert ($altResult.query_ok -and $altResult.count_ok -and $altResult.delete_rejected) 'MCP queries work on the new saved port'

    Click-Button 'Settings'
    Click-Button 'Regenerate API key'
    Assert (Wait-Text 'Regenerate MCP API key?' 5) 'Regenerate API key opens the confirmation dialog'
    Click-DialogButton 'Regenerate'
    $newKey = Wait-NewSettingsKey $settingsKey 10
    Assert (($newKey -match '^[A-Za-z0-9_-]{43}$') -and ($newKey -ne $settingsKey)) 'Regenerate issues a different 43-character MCP API key'
    Register-Key $newKey
    Assert (Wait-TextMatch 'MCP API key regenerated' 5) 'Settings reports the regenerated key'
    Click-Button 'Overview'
    Assert (Wait-Text 'STOPPED' 10) 'regenerating the API key stops the running MCP server'
    Click-Button 'Start read-only'
    Assert (Wait-Text 'READ-ONLY  /  RUNNING' 20) 'Start read-only works with the regenerated API key'
    $mcpNew = Get-McpConfigFromUi
    Assert (($mcpNew.token -eq $newKey) -and ($mcpNew.url -eq ('http://127.0.0.1:' + $altPort + '/mcp'))) 'Overview config JSON switches to the regenerated key'
    $newResult = Invoke-McpDriver $mcpNew
    Assert ($newResult.query_ok -and $newResult.count_ok -and $newResult.delete_rejected) 'MCP queries work with the regenerated API key'
    $oldRejected = Invoke-McpDriver @{ url = $mcpNew.url; token = $newKey; reject_token = $settingsKey }
    Assert ($oldRejected.old_token_rejected -eq $true) 'MCP rejects the previous API key with 401'

    Click-Button 'Settings'
    Set-Edit 'MCP port' '8765'
    Click-Button 'Save port'
    Assert (Wait-TextMatch 'MCP port saved' 5) 'port can be restored to 8765'
    Assert ([int]((Get-SettingsObject).mcp_port) -eq 8765) 'settings.json records the restored port'
    Click-Button 'Overview'
    Assert (Wait-Text 'STOPPED' 10) 'restoring the port stops MCP'
    Click-Button 'Start read-only'
    Assert (Wait-Text 'READ-ONLY  /  RUNNING' 20) 'Start read-only binds the restored default port'
    $mcpRestored = Get-McpConfigFromUi
    Assert (($mcpRestored.url -eq 'http://127.0.0.1:8765/mcp') -and ($mcpRestored.token -eq $newKey)) 'Overview config JSON returns to port 8765 with the regenerated key'
    Click-Button 'Stop MCP'
    Assert (Wait-Text 'STOPPED' 10) 'MCP stops before the saved-connection flow continues'

    # --- Two profiles, select, edit (blank password), selection switch ------
    Open-AddForm
    Fill-ConnectionForm 'E2E Secondary' ([string]$fixture.password)
    Click-Button 'Save connection'
    Assert (Wait-Text 'E2E Secondary' 10) 'second saved profile is added and selected'
    $profiles = @(Get-StoreProfiles)
    Assert ($profiles.Count -eq 2) 'connections.json holds both profiles'
    $secondary = $profiles | Where-Object { $_.name -eq 'E2E Secondary' } | Select-Object -First 1
    $secondaryId = [string]$secondary.id
    Assert (Test-VaultEntry $secondaryId) 'second profile has its own vault entry'
    $storeObj = Get-StoreObject
    Assert ([string]$storeObj.selected_id -eq $secondaryId) 'newly added profile becomes the selected one'

    Click-RowButton 'E2E Primary' 'Select'
    Assert (Wait-Until { [string]((Get-StoreObject).selected_id) -eq $primaryId } 5) 'Select button changes the selected profile'
    Click-Button 'Overview'
    Assert (Wait-Text 'Selected connection: E2E Primary' 10) 'Overview reflects the newly selected profile'

    Click-Button 'Connections'
    Click-RowButton 'E2E Primary' 'Edit'
    Assert (Wait-Text 'Edit SQL Server connection' 5) 'Edit opens the prefilled form'
    Assert ((Get-EditValue 'Connection name') -eq 'E2E Primary') 'Edit form is prefilled with the profile name'
    Assert ((Get-EditValue 'Host') -eq [string]$fixture.host) 'Edit form is prefilled with the host'
    Assert ((Get-EditValue 'Database') -eq [string]$fixture.database) 'Edit form is prefilled with the database'
    Assert ((Get-EditValue 'Username') -eq [string]$fixture.login) 'Edit form is prefilled with the username'
    Assert ((Get-EditValue 'Password') -eq '') 'Edit form leaves the password field blank'
    Assert (Wait-Text 'Leave the password blank to keep the saved password.' 3) 'Edit form explains that a blank password keeps the saved one'
    Click-Button 'Test connection'
    Assert (Wait-Text 'Connection test passed.' 25) 'Edit Test connection with a blank password uses the vault password'
    Set-Edit 'Connection name' 'E2E Primary Renamed'
    Click-Button 'Save connection'
    Assert (Wait-Text 'E2E Primary Renamed' 10) 'edited profile name is shown in the list'
    Assert (-not (Find-ByName 'E2E Primary' ([System.Windows.Automation.ControlType]::Text))) 'old profile name is gone from the list'
    $storeObj = Get-StoreObject
    $renamed = @(Get-StoreProfiles) | Where-Object { $_.name -eq 'E2E Primary Renamed' } | Select-Object -First 1
    Assert (($null -ne $renamed) -and ([string]$renamed.id -eq $primaryId)) 'editing keeps the profile id and updates the name'
    Assert (-not (Get-Content -LiteralPath $storePath -Raw).Contains([string]$fixture.password)) 'edited connections.json still never contains the password'
    Assert (Test-VaultEntry $primaryId) 'edited profile keeps its vault entry'

    Click-Button 'Overview'
    Assert (Wait-Text 'Selected connection: E2E Primary Renamed' 10) 'Overview shows the renamed selected connection'
    Click-Button 'Start read-only'
    Assert (Wait-Text 'READ-ONLY  /  RUNNING' 20) 'Start read-only works after editing with a blank password'
    Click-Button 'Connections'
    Click-RowButton 'E2E Secondary' 'Select'
    Assert (Wait-Until { [string]((Get-StoreObject).selected_id) -eq $secondaryId } 5) 'selection switches while MCP is running'
    Click-Button 'Overview'
    Assert (Wait-Text 'STOPPED' 10) 'switching the selected profile stops the running read-only MCP server'
    Assert (Wait-Text 'Selected connection: E2E Secondary' 10) 'Overview shows the switched selection'
    Click-Button 'Start read-only'
    Assert (Wait-Text 'READ-ONLY  /  RUNNING' 20) 'Start read-only uses the secondary profile vault password'
    Click-Button 'Stop MCP'
    Assert (Wait-Text 'STOPPED' 10) 'MCP stops for the secondary profile'
    Click-Button 'Connections'
    Click-RowButton 'E2E Primary Renamed' 'Select'
    Assert (Wait-Until { [string]((Get-StoreObject).selected_id) -eq $primaryId } 5) 'Primary is selected again before restart'
    Click-Button 'Overview'

    Assert (Close-AppCleanly) 'first desktop session closes cleanly with exit code 0'
    Assert (Wait-NoStageProcesses 5) 'no staged process remains after the first session closes'

    # --- Launch 2: persistence across restart ------------------------------
    Start-App
    Assert (Wait-Text 'Selected connection: E2E Primary Renamed' 10) 'restart restores the selected connection on Overview'
    Click-Button 'Connections'
    Assert ((Wait-Text 'E2E Primary Renamed' 5) -and (Wait-Text 'E2E Secondary' 5)) 'restart restores all saved profiles in the list'
    Click-Button 'Overview'
    Click-Button 'Start read-only'
    Assert (Wait-Text 'READ-ONLY  /  RUNNING' 20) 'restart Start read-only still reads the password from the vault'
    $mcpRestart = Get-McpConfigFromUi
    Assert (($mcpRestart.token -eq $newKey) -and ($mcpRestart.url -eq 'http://127.0.0.1:8765/mcp')) 'restart keeps the persistent API key and port in Overview config JSON'
    Click-Button 'Settings'
    Assert ((Get-EditValue 'MCP port') -eq '8765') 'restart restores the saved MCP port in Settings'
    Assert ((Get-SettingsKey) -eq $newKey) 'restart restores the persistent API key in Settings'
    Open-AddForm
    Fill-ConnectionForm 'E2E Third' ([string]$fixture.password)
    Click-Button 'Save connection'
    Assert (Wait-Text 'E2E Third' 10) 'third profile can be added while MCP is running'
    $profiles = @(Get-StoreProfiles)
    $third = $profiles | Where-Object { $_.name -eq 'E2E Third' } | Select-Object -First 1
    $thirdId = [string]$third.id
    $storeObj = Get-StoreObject
    Assert (($profiles.Count -eq 3) -and ([string]$storeObj.selected_id -eq $thirdId)) 'adding a profile selects it'
    Assert (Test-VaultEntry $thirdId) 'third profile has its own vault entry'
    Click-Button 'Overview'
    Assert (Wait-Text 'STOPPED' 10) 'adding and selecting a profile stops the running read-only MCP server'
    Assert (Wait-Text 'Selected connection: E2E Third' 10) 'Overview shows the newly added selected profile'
    Click-Button 'Connections'
    Click-RowButton 'E2E Third' 'Delete'
    Assert (Wait-Text 'Delete saved connection?' 5) 'Delete opens the confirmation dialog for the third profile'
    Click-DialogButton 'Delete'
    Assert (Wait-Until { $null -eq (Find-ByName 'E2E Third' ([System.Windows.Automation.ControlType]::Text)) } 10) 'deleting the third profile removes it from the list'
    Assert (-not (Test-VaultEntry $thirdId)) 'deleting the third profile removes its vault entry'
    Assert ((@(Get-StoreProfiles).Count -eq 2) -and ([string](Get-StoreObject).selected_id -eq $primaryId)) 'deleting the selected third profile falls back to the first saved profile'

    # --- Delete profiles: metadata + vault entry ---------------------------
    Click-Button 'Connections'
    Click-RowButton 'E2E Secondary' 'Delete'
    Assert (Wait-Text 'Delete saved connection?' 5) 'Delete opens the confirmation dialog'
    Click-DialogButton 'Delete'
    Assert (Wait-Until { $null -eq (Find-ByName 'E2E Secondary' ([System.Windows.Automation.ControlType]::Text)) } 10) 'confirmed Delete removes the profile from the list'
    Assert ((@(Get-StoreProfiles).Count -eq 1)) 'connections.json now holds only the remaining profile'
    Assert (-not (Test-VaultEntry $secondaryId)) 'Delete removed the secondary profile password from Windows Credential Manager'

    Click-RowButton 'E2E Primary Renamed' 'Delete'
    Assert (Wait-Text 'Delete saved connection?' 5) 'Delete opens the confirmation dialog for the last profile'
    Click-DialogButton 'Delete'
    Assert (Wait-Text 'No saved connections' 10) 'deleting the last profile shows the empty state'
    $storeObj = Get-StoreObject
    Assert ((@(Get-StoreProfiles).Count -eq 0) -and ($null -eq $storeObj.selected_id)) 'connections.json is empty with no selected id'
    Assert (-not (Get-Content -LiteralPath $storePath -Raw).Contains([string]$fixture.password)) 'connections.json still never contains the password'
    Assert (-not (Test-VaultEntry $primaryId)) 'Delete removed the primary profile password from Windows Credential Manager'

    Assert (Close-AppCleanly) 'second desktop session closes cleanly with exit code 0'
    Assert (Wait-NoStageProcesses 5) 'no staged process remains after the second session closes'
} catch {
    $script:failed = $true
    Write-Output ("FAIL " + (Protect ([string]$_.Exception.Message)) + " (ui-e2e.ps1 line " + $_.InvocationInfo.ScriptLineNumber + ")")
} finally {
    if ($null -ne $script:proc) {
        try {
            if (-not $script:proc.HasExited) { $null = $script:proc.CloseMainWindow() }
            if (-not $script:proc.WaitForExit(8000)) { try { $script:proc.Kill() } catch { }; $null = $script:proc.WaitForExit(3000) }
        } catch { }
        $script:proc = $null
    }
    if ($stageRoot) {
        try {
            $deadline = [DateTime]::UtcNow.AddSeconds(5)
            do {
                $remaining = @(Get-StageProcesses)
                foreach ($p in $remaining) { try { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue } catch { } }
                if ($remaining.Count -eq 0) { break }
                Start-Sleep -Milliseconds 150
            } while ([DateTime]::UtcNow -lt $deadline)
        } catch { }
        foreach ($id in $script:seen_ids) {
            try { & cmdkey.exe "/delete:QueryGate/connection/$id" | Out-Null } catch { }
        }
        try {
            if ($script:had_store -and $backupPath -and (Test-Path -LiteralPath $backupPath)) {
                Copy-Item -LiteralPath $backupPath -Destination $storePath -Force
            } elseif (-not $script:had_store -and (Test-Path -LiteralPath $storePath)) {
                Remove-Item -LiteralPath $storePath -Force
            }
        } catch {
            Write-Output ("WARNING could not restore connections.json: " + (Protect ([string]$_.Exception.Message)))
        }
        try {
            if ($script:api_key_backup_taken) {
                if ($script:had_api_key) {
                    [void][QgCred]::WriteBlob($mcpApiKeyTarget, $script:api_key_user, [byte[]]$script:api_key_backup)
                } else {
                    [QgCred]::Delete($mcpApiKeyTarget)
                }
            }
        } catch {
            Write-Output ("WARNING could not restore the MCP API key: " + (Protect ([string]$_.Exception.Message)))
        }
        try {
            if ($script:settings_backup_taken) {
                if ($script:had_settings -and $settingsBackupPath -and (Test-Path -LiteralPath $settingsBackupPath)) {
                    Copy-Item -LiteralPath $settingsBackupPath -Destination $settingsPath -Force
                } elseif (-not $script:had_settings -and (Test-Path -LiteralPath $settingsPath)) {
                    Remove-Item -LiteralPath $settingsPath -Force
                }
            }
        } catch {
            Write-Output ("WARNING could not restore settings.json: " + (Protect ([string]$_.Exception.Message)))
        }
        try {
            if ($script:had_clipboard) { Set-Clipboard -Value ([string]$script:clipboard_backup) -ErrorAction Stop }
        } catch { }
        try { Remove-Item -LiteralPath $stageRoot -Recurse -Force -ErrorAction Stop }
        catch { Write-Output ("WARNING could not remove staging dir: " + (Protect ([string]$_.Exception.Message))) }
    }
}

$total = $script:checks
Write-Output ("$($script:passes)/$total checks passed")
if ($script:failed -or $script:passes -ne $total -or $total -eq 0) { exit 1 }
exit 0
