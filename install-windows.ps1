#Requires -Version 7.0
<#
.SYNOPSIS
    Installs posh-codeWrapper for the current user: the module, plus the build
    context `coder rebuild` needs, copied out of this checkout.

.DESCRIPTION
    Copies into the PowerShell 7 CurrentUser module path, so `coder` autoloads
    in every new session and nothing goes in $PROFILE:

        <Documents>\PowerShell\Modules\posh-codeWrapper\<version>\
            posh-codeWrapper.psd1, posh-codeWrapper.psm1, posh-codeWrapper.format.ps1xml
            Dockerfile, .dockerignore, .env.example
            dep\docker\...            every COPY source the Dockerfile names
            dep\scripts\build.ps1     what `coder rebuild` delegates to
            .coder-install.json       where this copy came from

    The module folder doubles as a Docker build context, which is why the
    Dockerfile and dep\docker travel with it: `coder rebuild` from any prompt
    finds them beside the module and needs no checkout. Everything else in the
    repository - tests, lint settings, check scripts, docs - is for working ON
    the module and stays behind.

    Settings do NOT live in the module folder. Every run of this script
    replaces that folder wholesale, and Documents is where OneDrive redirects
    the CurrentUser module path, so API keys have no business there. The
    installed module reads %LOCALAPPDATA%\Coder\.env instead, beside
    state.json. This script seeds it from the checkout's .env (or .env.example)
    the first time, and never overwrites it after that.

    Re-running is the upgrade path. The new copy is staged beside the old one
    and swapped in only once it is complete, so a failed run leaves the
    previous install working. Other installed versions are removed: a stale
    higher version would win autoload and quietly shadow this one.

    Windows only for now. -Destination stages a copy anywhere, on any
    platform, which is what dep/scripts/test.ps1 uses to check the result.

.PARAMETER Destination
    The modules folder to install into. Defaults to the PowerShell 7
    CurrentUser path, [Environment]::GetFolderPath('MyDocuments') +
    \PowerShell\Modules.

.EXAMPLE
    pwsh -File .\install.ps1
    Install, or upgrade in place.

.EXAMPLE
    pwsh -File .\install.ps1 -WhatIf
    Show what would be copied, replaced, removed and seeded, and stop there.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$Destination
)

$ErrorActionPreference = 'Stop'

function Say  { param($m) Write-Host "  $m" -ForegroundColor DarkGray }
function Good { param($m) Write-Host "  $m" -ForegroundColor Green }
function Step { param($m) Write-Host "`n$m" -ForegroundColor Cyan }

$repo       = $PSScriptRoot
$moduleName = 'posh-codeWrapper'

# Everything an installed copy needs, as checkout path -> installed path. ONE
# list: the copy loop reads it and nothing else decides what ships. The dep\
# half keeps its checkout-relative path on purpose, so the Dockerfile's
# `COPY dep/docker/...` lines mean the same thing in both build contexts.
# dep/scripts/test.ps1 checks every Dockerfile COPY source against the result.
$payload = @(
    @{ From = "dep/windows/$moduleName/$moduleName.psd1"; To = "$moduleName.psd1" }
    @{ From = "dep/windows/$moduleName/$moduleName.psm1"; To = "$moduleName.psm1" }
    @{ From = "dep/windows/$moduleName/$moduleName.format.ps1xml"; To = "$moduleName.format.ps1xml" }
    @{ From = 'Dockerfile';            To = 'Dockerfile' }
    @{ From = '.dockerignore';         To = '.dockerignore' }
    @{ From = '.env.example';          To = '.env.example' }
    @{ From = 'dep/docker';            To = 'dep/docker' }
    @{ From = 'dep/scripts/build.ps1'; To = 'dep/scripts/build.ps1' }
    @{ From = 'vision';                To = 'vision' }
)

# The shipped coder-harness build, read by the Dockerfile when CODER_HARNESS=1. A plain checkout has none.
if (Test-Path -LiteralPath (Join-Path $repo 'coder-harness')) {
    $payload += @{ From = 'coder-harness'; To = 'coder-harness' }
}

# Desktop litter a checkout picks up and an install should not carry.
$noise = @('.DS_Store', 'Thumbs.db', 'desktop.ini')

# Vision's dependencies and build output are rebuilt inside the image, so an install carries sources
# only, and this folder is under Documents, which OneDrive syncs. MEASURED 2026-09-30: vision/ ships
# 60 files, 131,068 bytes (77 KB of it the lockfile); the checkout's node_modules and dist make the
# same folder 6,898 files and 150 MB. test-results and playwright-report are what an end-to-end run
# leaves in a checkout, and .gitignore names them too.
$skipDirs = @('node_modules', 'dist', '.turbo', 'test-results', 'playwright-report')

# The module's $script:InstallMarker. It is how an installed copy knows it is
# one, and so reads the per-user .env rather than one beside its Dockerfile.
$marker = '.coder-install.json'

function Get-PayloadFile {
    param([string]$Directory)
    foreach ($e in Get-ChildItem -LiteralPath $Directory -Force) {
        if (-not $e.PSIsContainer) { $e; continue }
        if ($skipDirs -contains $e.Name -or $e.LinkType) { continue }
        Get-PayloadFile -Directory $e.FullName
    }
}

function Copy-PayloadItem {
    param([string]$From, [string]$To)
    if (Test-Path -LiteralPath $From -PathType Container) {
        foreach ($f in Get-PayloadFile -Directory $From) {
            if ($noise -contains $f.Name) { continue }
            $dst = Join-Path $To ([IO.Path]::GetRelativePath($From, $f.FullName))
            $null = New-Item -ItemType Directory -Force -Path (Split-Path $dst -Parent)
            Copy-Item -LiteralPath $f.FullName -Destination $dst
        }
    } else {
        $null = New-Item -ItemType Directory -Force -Path (Split-Path $To -Parent)
        Copy-Item -LiteralPath $From -Destination $To
    }
}

# ------------------------------------------------------------------ source --
Step 'source'
foreach ($p in $payload) {
    if (-not (Test-Path -LiteralPath (Join-Path $repo $p.From))) {
        throw "$($p.From) is missing from $repo. Run install.ps1 from a complete checkout."
    }
}
$manifestPath = Join-Path $repo "dep/windows/$moduleName/$moduleName.psd1"
$version = (Test-ModuleManifest -Path $manifestPath).Version.ToString()

$commit = $null
if (Get-Command git -CommandType Application -ErrorAction SilentlyContinue) {
    $sha = & git -C $repo rev-parse --short HEAD 2>$null
    if ($LASTEXITCODE -eq 0 -and $sha) {
        $commit = "$sha".Trim()
        # An install from uncommitted changes says so, or the provenance lies.
        $dirty = & git -C $repo status --porcelain 2>$null
        if ($LASTEXITCODE -eq 0 -and $dirty) { $commit += '+dirty' }
    }
}
Good "$moduleName $version from $repo$(if ($commit) { " @ $commit" })"

# ------------------------------------------------------------- destination --
if (-not $Destination) {
    if (-not $IsWindows) {
        throw 'install.ps1 installs on Windows only for now. Pass -Destination to stage a copy somewhere else.'
    }
    $docs = [Environment]::GetFolderPath('MyDocuments')
    if (-not $docs) { throw 'Cannot resolve the Documents folder. Pass -Destination explicitly.' }
    $Destination = Join-Path $docs 'PowerShell\Modules'
}
# PowerShell's location, not the process's: GetFullPath would resolve a
# relative -Destination against wherever pwsh happened to start.
$Destination = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Destination)
$moduleRoot  = Join-Path $Destination $moduleName
$target      = Join-Path $moduleRoot $version

# ----------------------------------------------------------------- install --
Step 'install'
if (Test-Path -LiteralPath $moduleRoot) {
    # Leftovers from a run that died between staging and swapping.
    foreach ($d in Get-ChildItem -LiteralPath $moduleRoot -Directory -Force |
                   Where-Object { $_.Name -like '.staging-*' -or $_.Name -like '.old-*' }) {
        if ($PSCmdlet.ShouldProcess($d.FullName, 'Remove leftover from an interrupted install')) {
            Remove-Item -LiteralPath $d.FullName -Recurse -Force
        }
    }
}

if ($PSCmdlet.ShouldProcess($target, "Install $moduleName $version")) {
    $id      = [guid]::NewGuid().ToString('N')
    $staging = Join-Path $moduleRoot ".staging-$id"
    $old     = $null
    try {
        $null = New-Item -ItemType Directory -Force -Path $staging
        foreach ($p in $payload) {
            Copy-PayloadItem -From (Join-Path $repo $p.From) -To (Join-Path $staging $p.To)
        }
        [ordered]@{
            source      = $repo
            commit      = $commit
            version     = $version
            installedAt = (Get-Date).ToString('o')
        } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $staging $marker) -Encoding utf8

        # A ZIP download carries Mark-of-the-Web on every file, and under the
        # RemoteSigned policy that makes the module refuse to import.
        if ($IsWindows) { Get-ChildItem -LiteralPath $staging -Recurse -File | Unblock-File }

        $null = Test-ModuleManifest -Path (Join-Path $staging "$moduleName.psd1")

        # Swap, keeping the previous copy until the new one is in place: a
        # rename is what fails when something holds a file open, and failing
        # there costs nothing.
        $verb = 'installed'
        if (Test-Path -LiteralPath $target) {
            $old = Join-Path $moduleRoot ".old-$id"
            Move-Item -LiteralPath $target -Destination $old
            $verb = 'replaced'
        }
        try {
            Move-Item -LiteralPath $staging -Destination $target
        } catch {
            if ($old) { Move-Item -LiteralPath $old -Destination $target }
            throw
        }
        Good "$verb $target"
        if ($old) {
            # The new copy is already live, so a failure here is housekeeping,
            # not a failed install. The next run sweeps it up.
            try { Remove-Item -LiteralPath $old -Recurse -Force }
            catch { Write-Warning "could not remove the previous copy at $old : $($_.Exception.Message)" }
        }
    } catch {
        if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue }
        throw
    }
}

# Autoload takes the highest version it finds, so an older checkout installed
# over a newer one would otherwise never be the copy that runs.
if (Test-Path -LiteralPath $moduleRoot) {
    foreach ($d in Get-ChildItem -LiteralPath $moduleRoot -Directory) {
        $v = $null
        if ($d.Name -eq $version -or -not [version]::TryParse($d.Name, [ref]$v)) { continue }
        if (-not (Test-Path -LiteralPath (Join-Path $d.FullName "$moduleName.psd1"))) { continue }
        if ($PSCmdlet.ShouldProcess($d.FullName, 'Remove other installed version')) {
            Remove-Item -LiteralPath $d.FullName -Recurse -Force
            Say "removed version $($d.Name)"
        }
    }
    if (Test-Path -LiteralPath (Join-Path $moduleRoot "$moduleName.psd1")) {
        Write-Warning "an unversioned copy sits directly in $moduleRoot and may load instead of $version. Delete the loose files there."
    }
}

# -------------------------------------------------------------------- .env --
Step '.env'
# The same resolution as $script:StateDir in the module. dep/scripts/test.ps1
# pins the two together, since a seed the module never reads is worse than none.
$homeDir  = if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }
$localApp = if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA } else { Join-Path $homeDir '.local' }
$envFile  = Join-Path (Join-Path $localApp 'Coder') '.env'
$cloneEnv = Join-Path $repo '.env'

if (-not (Test-Path -LiteralPath $envFile)) {
    $seed = if (Test-Path -LiteralPath $cloneEnv) { $cloneEnv } else { Join-Path $repo '.env.example' }
    if ($PSCmdlet.ShouldProcess($envFile, "Seed from $seed")) {
        $null = New-Item -ItemType Directory -Force -Path (Split-Path $envFile -Parent)
        Copy-Item -LiteralPath $seed -Destination $envFile
        Good "seeded $envFile from $(Split-Path $seed -Leaf)"
        if ($seed -ne $cloneEnv) {
            Say 'it is the example file: fill in your provider key before the agent will work'
        }
    }
} else {
    Good "$envFile already exists - left as it is"
    if ((Test-Path -LiteralPath $cloneEnv) -and
        (Get-FileHash -LiteralPath $cloneEnv).Hash -ne (Get-FileHash -LiteralPath $envFile).Hash) {
        # Never merged and never overwritten: either file may be the one that
        # is right. Saying so is the whole fix for "my .env edit did nothing".
        Write-Warning "$cloneEnv differs from $envFile, and the installed module reads the second one."
        Say 'To make the checkout copy the live one:'
        Say "    Copy-Item '$cloneEnv' '$envFile'"
    }
}

# ------------------------------------------------------------------ checks --
Step 'checks'
$clean = $true

$onPath = @($env:PSModulePath -split [IO.Path]::PathSeparator |
            Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\', '/') })
if ($onPath -notcontains $Destination.TrimEnd('\', '/')) {
    $clean = $false
    Write-Warning "$Destination is not on `$env:PSModulePath, so the module will not autoload."
    Say "Import it by path, or add that folder to PSModulePath. A powershell.config.json"
    Say 'with its own PSModulePath is the usual cause on a managed machine.'
}

# The old instructions put an Import-Module by path in $PROFILE. That path no
# longer exists after the dep/ move, and would fail on every new session.
$profiles = @()
if ($PROFILE) { $profiles = @($PROFILE.CurrentUserAllHosts, $PROFILE.CurrentUserCurrentHost) | Select-Object -Unique }
foreach ($p in $profiles) {
    if (-not $p -or -not (Test-Path -LiteralPath $p)) { continue }
    foreach ($hit in Select-String -LiteralPath $p -Pattern 'Import-Module\s+\S*posh-codeWrapper\.psd1') {
        $clean = $false
        Write-Warning "$($p):$($hit.LineNumber) imports the module by path: $($hit.Line.Trim())"
        Say 'The installed module autoloads, so that line can simply go.'
    }
}

if (Get-Module $moduleName) {
    $clean = $false
    Write-Warning 'this session already has the module loaded, so it is still running the old code. To load the new one:'
    Say "    Remove-Module $moduleName; Import-Module $moduleName"
}

if (-not (Get-Command docker -CommandType Application -ErrorAction SilentlyContinue)) {
    $clean = $false
    Write-Warning 'docker is not on PATH. Install Docker Desktop before running coder.'
}

if ($clean) { Good 'nothing to report' }

# -------------------------------------------------------------------- next --
if (-not $WhatIfPreference) {
    Step 'next'
    Write-Host @"
  In a NEW PowerShell 7 session - the module autoloads:

      notepad $envFile     # provider key and settings
      coder rebuild        # build the coder:latest image, once
      cd <your project>
      coder                # start this folder's container and open a shell

  Re-run install.ps1 after pulling to upgrade. $envFile is never overwritten.
"@ -ForegroundColor Gray
}
