<#
.SYNOPSIS
    First-run setup: check Docker, make an SSH key, write .env, pull the image.

.DESCRIPTION
    The one command a new developer runs. Everything it does is idempotent, so
    re-running it after a change is safe and it will only fill in what is
    missing.

.EXAMPLE
    ./dep/scripts/bootstrap.ps1
    ./dep/scripts/bootstrap.ps1 -SkipPull     # just set up .env and the key

    The image is published by Coder-Build; this pulls <CODER_IMAGE>:<CODER_IMAGE_TAG>
    as the .env names it, through the module's own `coder pull`.
#>
[CmdletBinding()]
param(
    # -SkipBuild is the old name, from when this step built the image locally.
    [Alias('SkipBuild')][switch]$SkipPull
)

$ErrorActionPreference = 'Stop'
# Two levels up: this file is dep/scripts/bootstrap.ps1, and the .env it writes
# is the root one, beside docker-compose.yml, because that is the file Compose
# reads.
$repo = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
Push-Location $repo

function Say  { param($m) Write-Host "  $m" -ForegroundColor DarkGray }
function Good { param($m) Write-Host "  $m" -ForegroundColor Green }
function Step { param($m) Write-Host "`n$m" -ForegroundColor Cyan }

try {
    Step 'docker'
    $docker = Get-Command docker -ErrorAction SilentlyContinue
    if (-not $docker) { throw 'docker not found on PATH. Install Docker Desktop first.' }
    docker version --format '{{.Server.Version}}' 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Cannot reach the Docker daemon. Is Docker Desktop running?' }
    Good "daemon reachable"

    Step 'ssh key'
    $home_ = if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }
    $keyPath = Join-Path (Join-Path $home_ '.ssh') 'id_coder'
    if (Test-Path "$keyPath.pub") {
        Good "reusing $keyPath"
    } else {
        $sshDir = Split-Path $keyPath -Parent
        if (-not (Test-Path $sshDir)) { New-Item -ItemType Directory -Force $sshDir | Out-Null }
        Say "generating $keyPath"
        & ssh-keygen -t ed25519 -N ([string]::Empty) -C 'coder' -f $keyPath | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "ssh-keygen failed ($LASTEXITCODE)" }
        Good 'key created'
    }
    $pub = (Get-Content "$keyPath.pub" -Raw).Trim()

    Step '.env'
    $envPath = Join-Path $repo '.env'
    if (-not (Test-Path $envPath)) {
        Copy-Item (Join-Path $repo '.env.example') $envPath
        Good 'created from .env.example'
    } else {
        Good '.env already exists - filling in blanks only'
    }

    $lines = [System.Collections.Generic.List[string]](Get-Content $envPath)
    function Set-EnvLine {
        param([string]$Key, [string]$Value, [switch]$OnlyIfBlank)
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match "^\s*$([regex]::Escape($Key))=(.*)$") {
                if ($OnlyIfBlank -and $Matches[1].Trim()) { return $false }
                $lines[$i] = "$Key=$Value"
                return $true
            }
        }
        $lines.Add("$Key=$Value") | Out-Null
        return $true
    }

    [void](Set-EnvLine 'CODER_AUTHORIZED_KEYS' $pub)
    Say 'CODER_AUTHORIZED_KEYS set from your public key'

    function Get-EnvLine {
        param([string]$Key)
        $lines | Where-Object { $_ -match "^\s*$([regex]::Escape($Key))=(.*)$" } |
            ForEach-Object { $Matches[1].Trim() } | Select-Object -First 1
    }

    # Only the gateway slot is prompted for: it is the one endpoint known to
    # need a key, and a local server usually needs none. Read as a SecureString
    # so it never lands in history, and written back into the same slot of
    # CODER_LLM_KEYS so the positions stay paired.
    $names = @((Get-EnvLine 'CODER_LLM_NAMES') -split ',' | ForEach-Object { $_.Trim() })
    $keys  = [System.Collections.Generic.List[string]]@((Get-EnvLine 'CODER_LLM_KEYS') -split ',' | ForEach-Object { $_.Trim() })
    $slot  = [array]::IndexOf($names, 'genai')
    if ($slot -ge 0) {
        while ($keys.Count -lt $names.Count) { $keys.Add('') }
        if ($keys[$slot]) {
            Good 'genai key already set'
        } else {
            Write-Host ''
            $secure = Read-Host '  Paste your Gen AI gateway key (leave blank to fill in later)' -AsSecureString
            $plain  = [Runtime.InteropServices.Marshal]::PtrToStringAuto(
                        [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure))
            if ($plain) {
                $keys[$slot] = $plain
                [void](Set-EnvLine 'CODER_LLM_KEYS' ($keys -join ','))
                Good "genai key saved to slot $($slot + 1) of CODER_LLM_KEYS"
            } else {
                Say "left blank - fill in slot $($slot + 1) of CODER_LLM_KEYS before the agent will work"
            }
        }
    }

    Set-Content -Path $envPath -Value $lines -Encoding UTF8
    Good ".env written ($envPath)"

    if (-not $SkipPull) {
        Step 'pull'
        # The module from THIS checkout, so the pull reads the .env just
        # written (the current directory is the checkout, which is the coder
        # root it resolves) with the same image resolution `coder` uses.
        $savedSplash = $env:CODER_NO_SPLASH
        try {
            $env:CODER_NO_SPLASH = '1'
            $module = Import-Module (Join-Path $repo 'dep/windows/posh-codeWrapper/posh-codeWrapper.psd1') -Force -PassThru
        } finally {
            $env:CODER_NO_SPLASH = $savedSplash
        }
        & $module { Invoke-CoderPull }
    }

    Step 'next'
    Write-Host @"
  Install the module for your user, then open a shell in any project folder:

      $repo/install-windows.ps1
      cd <your project>
      coder

  The installed module autoloads, so nothing goes in `$PROFILE. It reads its
  settings from the per-user .env the installer seeds from this one on its first
  run; later edits to this .env reach it only when you run coder from inside
  this checkout.

  Useful once you are inside:
      codex              start the agent
      coder-doctor       full self-test
      pac auth create --deviceCode
"@ -ForegroundColor Gray
}
finally { Pop-Location }
