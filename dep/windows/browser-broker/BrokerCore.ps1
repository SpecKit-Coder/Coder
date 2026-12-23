<#
.SYNOPSIS
    Shared helpers for the host browser broker: compiling the C# core, and the
    pure PowerShell pieces (Edge policy findings, the broker state file).

.DESCRIPTION
    Dot-sourced by coder-browser-broker.ps1 and by dep/scripts/broker-checks.ps1,
    so the broker and its checks compile the same source with the same references.
#>

# Add-Type on PowerShell 7 compiles against reference assemblies, and each of
# these is one the core touches directly or through a public signature (measured
# in the Phase 0 spike: leaving out Microsoft.Win32.Primitives fails on
# WebSocketException's base type).
$script:CoderBrokerReferences = @(
    'System.Net.Sockets', 'System.Net.WebSockets', 'System.Net.WebSockets.Client', 'System.Net.Http',
    'System.Net.Primitives', 'System.Collections.Specialized', 'System.Threading', 'System.Private.Uri',
    'System.Runtime', 'System.Collections', 'System.Collections.Concurrent', 'System.Console', 'System.Linq',
    'System.Text.Json', 'System.Memory', 'System.Text.Encoding.Extensions', 'System.Runtime.Extensions',
    'Microsoft.Win32.Primitives', 'System.ComponentModel.Primitives', 'System.Diagnostics.Process',
    'System.Security.Cryptography', 'System.Text.RegularExpressions', 'System.Threading.Thread',
    'System.Threading.ThreadPool'
)

# ------------------------------------------------------------ edge policy --
# The three things that decide whether CDP works at all (Phase 0 F3/F10):
# RemoteDebuggingAllowed=0 refuses --remote-debugging-*, DeveloperToolsAvailability=2
# also blocks direct CDP connections, and the Edge 148+ per-site lists block
# chosen sites only.
$script:CoderEdgePolicyRoots = @('HKCU:\SOFTWARE\Policies\Microsoft\Edge', 'HKLM:\SOFTWARE\Policies\Microsoft\Edge')

function Read-CoderEdgePolicy {
    <#
    .SYNOPSIS
        The Edge policy values the broker cares about, as a hashtable. Machine
        policy is read last so it wins over user policy, as it does in Edge.
    #>
    $p = @{}
    foreach ($root in $script:CoderEdgePolicyRoots) {
        if (-not (Test-Path $root)) { continue }
        $v = Get-ItemProperty -Path $root
        foreach ($name in 'RemoteDebuggingAllowed', 'DeveloperToolsAvailability') {
            if ($null -ne $v.$name) { $p[$name] = [int]$v.$name }
        }
        foreach ($list in 'DeveloperToolsAvailabilityAllowlist', 'DeveloperToolsAvailabilityBlocklist') {
            $k = Join-Path $root $list
            if (Test-Path $k) {
                $p[$list] = @((Get-ItemProperty -Path $k).PSObject.Properties |
                    Where-Object { $_.Name -match '^\d+$' } | Sort-Object { [int]$_.Name } | ForEach-Object { [string]$_.Value })
            }
        }
    }
    $p
}

function Get-CoderEdgePolicyFinding {
    <#
    .SYNOPSIS
        Turns policy values into a finding: Blocked (CDP cannot work at all), the
        Detail naming the policy, and any per-site lists to warn about.
    #>
    param([Parameter(Mandatory)][hashtable]$Policy)
    $blocked = @()
    if ($Policy.ContainsKey('RemoteDebuggingAllowed') -and $Policy.RemoteDebuggingAllowed -eq 0) {
        $blocked += 'RemoteDebuggingAllowed = 0 (Edge refuses remote debugging)'
    }
    if ($Policy.ContainsKey('DeveloperToolsAvailability') -and $Policy.DeveloperToolsAvailability -eq 2) {
        $blocked += 'DeveloperToolsAvailability = 2 (DevTools and CDP are disallowed)'
    }
    [pscustomobject]@{
        Blocked   = $blocked.Count -gt 0
        Reason    = if ($blocked) { 'policy' } else { $null }
        Detail    = $blocked -join '; '
        SiteLists = [pscustomobject]@{
            Allowlist = @($Policy['DeveloperToolsAvailabilityAllowlist'] | Where-Object { $_ })
            Blocklist = @($Policy['DeveloperToolsAvailabilityBlocklist'] | Where-Object { $_ })
        }
    }
}

# ------------------------------------------------------------- state file --
function Initialize-CoderBrokerState {
    <#
    .SYNOPSIS
        Returns broker.json, creating it on first use. The master token is made
        once and kept across restarts and reboots; -Rotate replaces it. The ACL
        is narrowed to the current user BEFORE the token is written.
    #>
    param([Parameter(Mandatory)][string]$Directory, [switch]$Rotate)
    if (-not (Test-Path $Directory)) { New-Item -ItemType Directory -Force -Path $Directory | Out-Null }
    $file = Join-Path $Directory 'broker.json'
    Invoke-CoderBrokerStateLocked -Directory $Directory -Action {
        $state = Read-CoderBrokerState -Directory $Directory
        if ($state -and $state.masterToken -cmatch '^[0-9a-f]{64}$' -and -not $Rotate) { return $state }
        Import-CoderBrokerCore
        $now = (Get-Date).ToUniversalTime().ToString('o')
        $state = [pscustomobject]@{ version = 1; masterToken = [CoderBroker.Tokens]::NewMasterToken(); createdAt = $now; pid = $null; port = $null; startedAt = $null }
        Write-CoderBrokerState -Path $file -State $state
        $state
    }
}

function Get-CoderBrokerMutexName {
    <#
    .SYNOPSIS
        Per-user named mutex for a state folder. The default folder keeps the
        plain name so every shell of this user agrees on it; others (tests) get
        a suffix from the folder path.
    #>
    param([Parameter(Mandatory)][string]$Directory, [ValidateSet('broker', 'state')][string]$Purpose = 'broker')
    $name = "Local\coder-browser-$Purpose"
    $full = [IO.Path]::GetFullPath($Directory).TrimEnd('\')
    $default = [IO.Path]::GetFullPath((Join-Path $env:LOCALAPPDATA 'coder\browser')).TrimEnd('\')
    if ($full -ne $default) {
        $h = [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($full.ToLowerInvariant()))
        $name += '-' + [Convert]::ToHexString($h, 0, 8).ToLowerInvariant()
    }
    $name
}

function Invoke-CoderBrokerStateLocked {
    <# Runs Action while holding the state folder's lock, so read-modify-write of broker.json is atomic across processes. #>
    param([Parameter(Mandatory)][string]$Directory, [Parameter(Mandatory)][scriptblock]$Action)
    $m = [Threading.Mutex]::new($false, (Get-CoderBrokerMutexName -Directory $Directory -Purpose state))
    $owned = $false
    try {
        try { $owned = $m.WaitOne([TimeSpan]::FromSeconds(15)) } catch [Threading.AbandonedMutexException] { $owned = $true }
        if (-not $owned) { throw "timed out waiting for the broker state lock on $Directory" }
        & $Action
    } finally {
        if ($owned) { $m.ReleaseMutex() }
        $m.Dispose()
    }
}

function Read-CoderBrokerState {
    <# broker.json, or $null when it is missing or unreadable. Safe without the lock: writes are a rename. #>
    param([Parameter(Mandatory)][string]$Directory)
    $file = Join-Path $Directory 'broker.json'
    for ($i = 0; $i -lt 5; $i++) {
        if (-not (Test-Path -LiteralPath $file)) { return $null }
        try { return Get-Content -LiteralPath $file -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop }
        catch [IO.IOException] { Start-Sleep -Milliseconds 50 }   # a rename in progress
        catch { return $null }
    }
    $null
}

function Write-CoderBrokerState {
    <# Writes a protected temporary file, then renames it over broker.json: readers see the old or the new file, never half of one. #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)]$State)
    $tmp = "$Path.$PID.tmp"
    New-Item -ItemType File -Path $tmp -Force | Out-Null
    Protect-CoderBrokerFile -Path $tmp
    Set-Content -LiteralPath $tmp -Value ($State | ConvertTo-Json) -Encoding utf8NoBOM
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Protect-CoderBrokerFile {
    <# Current user only, full control, inheritance removed. #>
    param([Parameter(Mandatory)][string]$Path)
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $acl = [Security.AccessControl.FileSecurity]::new()
    $acl.SetAccessRuleProtection($true, $false)
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($me, 'FullControl', 'Allow'))
    # Not Set-Acl: on an existing file it also rewrites the audit section (SACL),
    # which needs SeSecurityPrivilege. This writes only what was set: the DACL.
    [IO.FileSystemAclExtensions]::SetAccessControl([IO.FileInfo]::new($Path), $acl)
}

function Set-CoderBrokerRuntime {
    <# Records the running broker's pid and port, keeping the token and everything else. #>
    param([Parameter(Mandatory)][string]$Directory, [Parameter(Mandatory)][int]$ProcessId, [Parameter(Mandatory)][int]$Port)
    $file = Join-Path $Directory 'broker.json'
    Invoke-CoderBrokerStateLocked -Directory $Directory -Action {
        $state = Read-CoderBrokerState -Directory $Directory
        if (-not $state) { throw "no broker state in $Directory" }
        $state.pid = $ProcessId
        $state.port = $Port
        $state.startedAt = (Get-Date).ToUniversalTime().ToString('o')
        Write-CoderBrokerState -Path $file -State $state
    }
}

# ----------------------------------------------------------- edge finder --
function Get-CoderBrowserCandidate {
    <# Edge through App Paths first, then its usual install folders, then Chrome. #>
    $c = @()
    foreach ($exe in 'msedge.exe', 'chrome.exe') {
        foreach ($hive in 'HKLM', 'HKCU') {
            $k = "${hive}:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\$exe"
            if (Test-Path $k) { $c += (Get-ItemProperty -Path $k).'(default)' }
        }
        if ($exe -eq 'msedge.exe') {
            $c += @("${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe", "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe")
        } else {
            $c += @("$env:ProgramFiles\Google\Chrome\Application\chrome.exe", "$env:LOCALAPPDATA\Google\Chrome\Application\chrome.exe")
        }
    }
    @($c | Where-Object { $_ })
}

function Find-CoderBrowser {
    param([string[]]$Candidates = (Get-CoderBrowserCandidate))
    foreach ($c in $Candidates) { if ($c -and (Test-Path -LiteralPath $c -PathType Leaf)) { return $c } }
    $null
}

function Import-CoderBrokerCore {
    <#
    .SYNOPSIS
        Compiles CoderBrowserBroker.cs once per session. A type compiled by
        Add-Type cannot be replaced in the same session, so a second call is a no-op.
    #>
    if ('CoderBroker.Tokens' -as [type]) { return }
    Add-Type -Path (Join-Path $PSScriptRoot 'CoderBrowserBroker.cs') -ReferencedAssemblies $script:CoderBrokerReferences
}
