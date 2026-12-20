<#
.SYNOPSIS
    Fill coder-harness/ with a cdh web bundle published by the dk-coder-harness ship workflow.

.EXAMPLE
    ./dep/scripts/fetch-harness.ps1                                   # newest ship-cdh-web-* release
    ./dep/scripts/fetch-harness.ps1 -Tag ship-cdh-web-0.3.0-rc.4-77f9456
#>
[CmdletBinding()]
param(
    [string]$Tag,
    [string]$Repo = $(if ($env:HARNESS_RELEASE_REPO) { $env:HARNESS_RELEASE_REPO } else { 'iFlip721/dk-coder-harness' }),
    [string]$Destination = $(if ($env:HARNESS_DIR) { $env:HARNESS_DIR } else { Join-Path $PSScriptRoot '../../coder-harness' })
)
$ErrorActionPreference = 'Stop'
if (-not (Get-Command gh -ErrorAction SilentlyContinue)) { throw 'fetch-harness: gh is not installed' }

if (-not $Tag) {
    $Tag = gh release list -R $Repo --limit 100 --json tagName,createdAt `
        --jq '[.[] | select(.tagName | startswith("ship-cdh-web-"))] | sort_by(.createdAt) | last | .tagName // empty'
    if ($LASTEXITCODE -ne 0 -or -not $Tag) { throw "fetch-harness: no ship-cdh-web-* release in $Repo" }
}

$tmp = Join-Path ([IO.Path]::GetTempPath()) ([IO.Path]::GetRandomFileName())
New-Item -ItemType Directory -Path $tmp | Out-Null
try {
    gh release download $Tag -R $Repo -p 'cdh-web-*.tar.gz*' -D $tmp
    if ($LASTEXITCODE -ne 0) { throw "fetch-harness: download of $Tag failed" }
    $sum = Get-ChildItem $tmp -Filter 'cdh-web-*.tar.gz.sha256' | Select-Object -First 1
    if (-not $sum) { throw "fetch-harness: $Tag has no cdh-web-*.tar.gz.sha256 asset" }
    $archive = Join-Path $tmp ($sum.Name -replace '\.sha256$', '')
    $expected = ((Get-Content $sum.FullName -Raw) -split '\s+')[0]
    $actual = (Get-FileHash $archive -Algorithm SHA256).Hash
    if ($actual -ne $expected.ToUpperInvariant()) { throw "fetch-harness: checksum mismatch for $archive" }

    New-Item -ItemType Directory -Force -Path $Destination | Out-Null
    Get-ChildItem $Destination -Force | Where-Object Name -ne 'README.md' | Remove-Item -Recurse -Force
    tar -C $Destination -xzf $archive
    if ($LASTEXITCODE -ne 0) { throw 'fetch-harness: extracting the bundle failed' }
    if (-not (Test-Path (Join-Path $Destination 'make-package.mjs'))) { throw "fetch-harness: $Tag is not a cdh web bundle" }
    Set-Content -Path (Join-Path $Destination 'RELEASE') -Value $Tag
    Write-Host "fetched $Tag into $Destination" -ForegroundColor Green
    Get-Content (Join-Path $Destination 'VERSION')
} finally {
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
