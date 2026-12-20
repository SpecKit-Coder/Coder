<#
.SYNOPSIS
    Build the coder image and smoke-test it.

.EXAMPLE
    ./dep/scripts/build.ps1
    ./dep/scripts/build.ps1 -NoBrowser      # ~600MB lighter, no page2text
    ./dep/scripts/build.ps1 -Pull -NoCache  # fully fresh
    ./dep/scripts/build.ps1 -CodexVersion latest
    ./dep/scripts/build.ps1 -AgentHarness 4  # Codex, Copilot, Antigravity and cld
#>
[CmdletBinding()]
param(
    [switch]$NoBrowser,
    [switch]$Pull,
    [switch]$NoCache,
    [string]$Tag = 'coder:latest',
    [string]$PacVersion,
    [string]$CodexVersion,
    [string]$PwshVersion,
    [ValidateSet('1','2','3','4')][string]$AgentHarness,
    [ValidateSet('1')][string]$Harness=1,
    [switch]$SkipSmokeTest
)

$ErrorActionPreference = 'Stop'
# Two levels up: this file is dep/scripts/build.ps1 and the context is the
# folder holding the Dockerfile. The same holds in an installed copy, where
# install.ps1 ships this script at <module>/dep/scripts/ beside a Dockerfile at
# <module>/, which is how `coder rebuild` builds without a checkout.
$ctx = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
Push-Location $ctx
try {
    $env:DOCKER_BUILDKIT = '1'

    $dateTag = "coder:$(Get-Date -Format 'yyyyMMdd')"
    $a = @('build','--progress=plain','--target','final','--tag',$Tag,'--tag',$dateTag)
    if ($NoBrowser)  { $a += @('--build-arg','WITH_BROWSER=0') }
    if ($PacVersion)     { $a += @('--build-arg',"PAC_VERSION=$PacVersion") }
    if ($CodexVersion)   { $a += @('--build-arg',"CODEX_VERSION=$CodexVersion") }
    if ($PwshVersion)    { $a += @('--build-arg',"PWSH_VERSION=$PwshVersion") }
    if ($AgentHarness)   { $a += @('--build-arg',"CODER_AGENT_HARNESS=$AgentHarness") }
    if ($Harness)        { $a += @('--build-arg',"CODER_HARNESS=$Harness") }
    if ($Pull)       { $a += '--pull' }
    if ($NoCache)    { $a += '--no-cache' }
    $a += '.'

    Write-Host "docker $($a -join ' ')" -ForegroundColor DarkGray
    $sw = [Diagnostics.Stopwatch]::StartNew()
    docker @a
    if ($LASTEXITCODE -ne 0) { throw "build failed ($LASTEXITCODE)" }
    $sw.Stop()

    $size = docker image inspect $Tag --format '{{.Size}}'
    Write-Host ("built {0} in {1:n0}s - {2:n2} GB" -f $Tag, $sw.Elapsed.TotalSeconds, ($size/1GB)) -ForegroundColor Green

    if (-not $SkipSmokeTest) {
        Write-Host 'smoke test: coder-doctor via the entrypoint ...' -ForegroundColor Cyan
        docker run --rm $Tag coder-doctor
        if ($LASTEXITCODE -ne 0) { throw 'smoke test FAILED' }
        Write-Host 'smoke test passed' -ForegroundColor Green
    }
}
finally { Pop-Location }
