#Requires -Version 7.0
<#
.SYNOPSIS
    The coder host browser broker: lets agents in coder containers drive a
    real, visible Edge on this machine, through an authenticated and
    target-filtered CDP proxy on 127.0.0.1.

.DESCRIPTION
    One broker per Windows user. It binds 127.0.0.1:<Port> (or the next free
    port of 20), records its pid and port in broker.json next to the master
    token, and runs until POST /v1/admin/shutdown. Containers reach it at
    host.docker.internal:<port> with the per-container token that
    posh-codeWrapper writes into /run/coder/broker.json.

    -Detach starts the broker through WMI (Win32_Process.Create), so it is not
    a child of this shell and outlives the terminal's job object, then waits
    until it answers /health.

    -Rotate writes a new master token and exits. It is refused while a broker
    runs on the folder, which would go on accepting the old one: stop it first.

    Exit codes: 0 stopped normally, detached and healthy, or rotated; 2 failed
    to start; 3 another broker already owns this state folder.
#>
[CmdletBinding()]
param(
    [string]$StateDirectory = (Join-Path $env:LOCALAPPDATA 'coder\browser'),
    [int]$Port = 19220,
    [ValidateSet('project', 'shared')][string]$Mode = 'project',
    [string]$Docker,
    [int]$CleanupSeconds = 60,
    [switch]$Detach,
    [int]$DetachTimeoutSeconds = 30,
    [switch]$Rotate
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'BrokerCore.ps1')

$StateDirectory = [IO.Path]::GetFullPath($StateDirectory)

function Test-CoderBrokerHealth([int]$TestPort, [int]$TimeoutMs = 1000) {
    try {
        $r = Invoke-WebRequest "http://127.0.0.1:$TestPort/health" -TimeoutSec ([math]::Max(1, [int]($TimeoutMs / 1000))) -SkipHttpErrorCheck
        return [int]$r.StatusCode -eq 200
    } catch { return $false }
}

if ($Detach) {
    $before = (Initialize-CoderBrokerState -Directory $StateDirectory).startedAt
    $pwshExe = (Get-Process -Id $PID).Path
    $argv = @('-NoProfile', '-NonInteractive', '-WindowStyle', 'Hidden', '-File', $PSCommandPath,
        '-StateDirectory', $StateDirectory, '-Port', $Port, '-Mode', $Mode, '-CleanupSeconds', $CleanupSeconds)
    if ($Docker) { $argv += @('-Docker', $Docker) }
    $cmd = (@($pwshExe) + $argv | ForEach-Object { $s = [string]$_; if ($s -match '[\s"]') { '"' + $s.Replace('"', '\"') + '"' } else { $s } }) -join ' '
    $r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $cmd; CurrentDirectory = $StateDirectory }
    if ($r.ReturnValue -ne 0) { Write-Error "Win32_Process.Create failed with $($r.ReturnValue)"; exit 2 }
    $deadline = (Get-Date).AddSeconds($DetachTimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 200
        if (-not (Get-Process -Id $r.ProcessId -ErrorAction SilentlyContinue)) {
            # It exited: either another broker owns the state folder (fine if healthy) or it failed.
            # The winner of a simultaneous start may still be coming up: give it the rest of the timeout.
            while ((Get-Date) -lt $deadline) {
                $s = Read-CoderBrokerState -Directory $StateDirectory
                if ($s.port -and $s.pid -and (Get-Process -Id $s.pid -ErrorAction SilentlyContinue) -and (Test-CoderBrokerHealth $s.port)) {
                    Write-Output "broker already running: pid $($s.pid), port $($s.port)"; exit 0
                }
                Start-Sleep -Milliseconds 200
            }
            Write-Error "the broker exited during start; see $(Join-Path $StateDirectory 'broker.log')"; exit 2
        }
        $s = Read-CoderBrokerState -Directory $StateDirectory
        if ($s -and $s.startedAt -ne $before -and $s.pid -eq $r.ProcessId -and (Test-CoderBrokerHealth $s.port)) {
            Write-Output "broker started: pid $($s.pid), port $($s.port)"; exit 0
        }
    }
    Write-Error "the broker did not answer /health within $DetachTimeoutSeconds s"; exit 2
}

# One broker per state folder (Local\coder-browser-broker for the default one).
$mutex = [Threading.Mutex]::new($false, (Get-CoderBrokerMutexName -Directory $StateDirectory -Purpose broker))
$owned = $false
try { $owned = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $owned = $true }
if (-not $owned) { Write-Output "another broker already uses $StateDirectory"; exit 3 }

if ($Rotate) {
    try {
        $null = Initialize-CoderBrokerState -Directory $StateDirectory -Rotate
        Write-Output "new master token written to $(Join-Path $StateDirectory 'broker.json')"
        exit 0
    } finally { $mutex.ReleaseMutex(); $mutex.Dispose() }
}

try {
    Import-CoderBrokerCore
    $state = Initialize-CoderBrokerState -Directory $StateDirectory

    $finding = Get-CoderEdgePolicyFinding -Policy (Read-CoderEdgePolicy)
    $dockerPath = if ($Docker) { $Docker } else { (Get-Command docker -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source }
    if (-not $dockerPath) { $dockerPath = 'docker' }

    $opts = [CoderBroker.BrokerOptions]::new()
    $opts.Port = $Port
    $opts.Master = $state.masterToken
    $opts.StateDirectory = $StateDirectory
    $opts.BrowserPath = Find-CoderBrowser
    $opts.LogPath = Join-Path $StateDirectory 'broker.log'
    $opts.Mode = $Mode
    $opts.Inspect = [CoderBroker.ContainerResolver]::Docker($dockerPath)
    $opts.CleanupSeconds = [math]::Max(1, $CleanupSeconds)
    if ($finding.Blocked) { $opts.PolicyBlocked = $finding.Detail }
    $opts.SiteBlocklist = [string[]]@($finding.SiteLists.Blocklist)

    $server = [CoderBroker.BrokerServer]::new($opts)
    try { $bound = $server.Start() } catch { Write-Error "broker failed to start: $($_.Exception.InnerException.Message ?? $_.Exception.Message)"; exit 2 }
    Set-CoderBrokerRuntime -Directory $StateDirectory -ProcessId $PID -Port $bound
    Write-Output "coder browser broker listening on 127.0.0.1:$bound (pid $PID)"
    $server.Run()
    exit 0
} finally {
    if ($owned) { try { $mutex.ReleaseMutex() } catch { } }
    $mutex.Dispose()
}
