<#
.SYNOPSIS
    Static checks, then container checks. Run before pushing.

.DESCRIPTION
    Two halves that fail independently:

      Static   - parses every PowerShell file, validates the manifest, runs
                 PSScriptAnalyzer, bash -n over every shell script, and jq over
                 every JSON config. Needs no Docker and no container.

      Container- builds the image if asked, then runs coder-doctor inside it in
                 a LOGIN shell, a stand-in gateway turn through the real
                 Codex, plus `codex exec` round-trips through genai and
                 through a local slot when each is configured. Skipped
                 automatically when Docker is absent.

.EXAMPLE
    ./dep/scripts/test.ps1              # static checks, plus container checks if Docker is up
    ./dep/scripts/test.ps1 -StaticOnly  # no Docker needed
    ./dep/scripts/test.ps1 -Build       # build the image first
#>
[CmdletBinding()]
param(
    [switch]$StaticOnly,
    [switch]$Build,
    [string]$Tag = 'coder:latest'
)

$ErrorActionPreference = 'Stop'
# Two levels up: this file is dep/scripts/test.ps1, and every path below is
# written from the repository root, where the Dockerfile and compose file are.
$repo = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
Push-Location $repo

# The module lives in dep/windows/, not beside the Dockerfile. One copy of the
# path, so the next move is a one-line change here. Absolute, because
# Import-Module reads 'dep/windows/...' - a relative path with no leading ./ -
# as a module NAME and searches PSModulePath for it (measured: "no valid module
# file was found in any module directory").
$moduleDir = Join-Path $repo 'dep/windows/posh-codeWrapper'
$manifest  = Join-Path $moduleDir 'posh-codeWrapper.psd1'

# The module greets an interactive import. This suite imports it repeatedly and
# on purpose, so opt out for the whole run rather than printing the wordmark
# into the middle of the results. The splash's own step sets and clears this
# itself, which is also what pins the opt-out as a contract.
$env:CODER_NO_SPLASH = '1'

$script:Failed = 0
function Test-Step {
    param([string]$Name, [scriptblock]$Body)
    try {
        & $Body
        Write-Host "  PASS  $Name" -ForegroundColor Green
    } catch {
        # Matched by the id Skip-Step raises, not by exception type: a timed-out
        # Invoke-RestMethod throws TaskCanceledException, an OperationCanceledException,
        # and a skip must never be able to hide that.
        if ($_.FullyQualifiedErrorId -ceq 'CoderTestStepSkipped') {
            Write-Host "  SKIP  $Name" -ForegroundColor Yellow
            Write-Host "        $($_.Exception.Message)" -ForegroundColor DarkGray
        } else {
            Write-Host "  FAIL  $Name" -ForegroundColor Red
            Write-Host "        $($_.Exception.Message)" -ForegroundColor DarkGray
            $script:Failed++
        }
    }
}

# Every build-context path a Dockerfile COPYs, one per source. Stage-to-stage
# copies (--from=) name paths in another image and are skipped; other flags
# (--chown, --chmod) are dropped; the last word is the destination.
function Get-DockerfileCopySource {
    param([string]$Dockerfile)
    foreach ($line in Get-Content -LiteralPath $Dockerfile) {
        if ($line -notmatch '^\s*COPY\s+(.*)$') { continue }
        $words = @($Matches[1] -split '\s+' | Where-Object { $_ })
        if ($words | Where-Object { $_ -like '--from=*' }) { continue }
        $words = @($words | Where-Object { $_ -notlike '--*' })
        if ($words.Count -ge 2) { $words[0..($words.Count - 2)] }
    }
}

# install-windows.ps1 writes to a modules folder and to the per-user .env, and the
# module decides its .env path from LOCALAPPDATA at import. Both therefore run
# in a child pwsh with LOCALAPPDATA pointed at scratch, so nothing either of
# them does reaches this session or the real profile folders.
function Invoke-ScratchInstall {
    param([string]$Destination, [string]$LocalAppData, [string]$Installer = (Join-Path $repo 'install-windows.ps1'))
    $saved = $env:LOCALAPPDATA
    try {
        $env:LOCALAPPDATA = $LocalAppData
        $out = & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File $Installer `
                 -Destination $Destination 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) { throw "install-windows.ps1 exited $LASTEXITCODE`n$out" }
    } finally {
        $env:LOCALAPPDATA = $saved
    }
}

function New-ScratchDir {
    $d = Join-Path ([IO.Path]::GetTempPath()) "coder-test-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    (New-Item -ItemType Directory -Force -Path $d).FullName
}

# Vision ships as sources: its dependencies and build output are rebuilt in the image. A checkout
# that has been built and tested carries that output and a fresh one does not, so an install of the
# real checkout cannot show that the installer leaves it behind; an install of a seeded copy can.
$visionBuildDirs = @('node_modules', 'dist', '.turbo', 'test-results', 'playwright-report')

function Get-VisionBuildOutput {
    param([string]$Folder)
    @(Get-ChildItem -LiteralPath $Folder -Recurse -Force -Directory -ErrorAction SilentlyContinue |
      Where-Object { $visionBuildDirs -contains $_.Name } | ForEach-Object { $_.FullName })
}

function New-SeededVisionCheckout {
    param([string]$Folder)
    foreach ($d in 'dep/windows/posh-codeWrapper', 'dep/docker', 'dep/scripts', 'vision/bin', 'vision/apps/server/src',
                   'vision/apps/web/src', 'vision/apps/web/test-results', 'vision/apps/web/.turbo',
                   'vision/apps/server/dist', 'vision/apps/server/node_modules/.bin', 'vision/node_modules/left-pad',
                   'vision/packages/models/dist', 'vision/tooling/e2e/playwright-report', 'vision/.turbo') {
        $null = New-Item -ItemType Directory -Force -Path (Join-Path $Folder $d)
    }
    Copy-Item -LiteralPath (Join-Path $repo 'install-windows.ps1') -Destination $Folder
    foreach ($f in 'Dockerfile', '.dockerignore', '.env.example', 'dep/scripts/build.ps1') {
        Copy-Item -LiteralPath (Join-Path $repo $f) -Destination (Join-Path $Folder $f)
    }
    foreach ($f in Get-ChildItem -LiteralPath $moduleDir -File -Filter 'posh-codeWrapper.*') {
        Copy-Item -LiteralPath $f.FullName -Destination (Join-Path $Folder 'dep/windows/posh-codeWrapper')
    }
    Set-Content -LiteralPath (Join-Path $Folder 'dep/docker/entrypoint.sh') -Value 'x'
    Set-Content -LiteralPath (Join-Path $Folder 'vision/package.json') -Value '{}'
    Set-Content -LiteralPath (Join-Path $Folder 'vision/.npmrc') -Value 'engine-strict=true'
    Set-Content -LiteralPath (Join-Path $Folder 'vision/bin/vision') -Value '#!/bin/sh'
    Set-Content -LiteralPath (Join-Path $Folder 'vision/apps/server/src/main.ts') -Value 'export {};'
    Set-Content -LiteralPath (Join-Path $Folder 'vision/apps/web/src/distribution.ts') -Value 'export {};'
    foreach ($f in 'apps/web/test-results/.last-run.json', 'apps/web/.turbo/turbo-build.log', 'apps/server/dist/main.js',
                   'apps/server/node_modules/.bin/tsc', 'node_modules/left-pad/index.js', 'packages/models/dist/index.js',
                   'tooling/e2e/playwright-report/index.html', '.turbo/cache.json') {
        Set-Content -LiteralPath (Join-Path $Folder "vision/$f") -Value 'x'
    }
}

try {
    Write-Host "`nstatic" -ForegroundColor Cyan

    Test-Step 'PowerShell files parse' {
        foreach ($f in Get-ChildItem -Recurse -Include *.ps1,*.psm1 -File |
                       Where-Object FullName -notlike '*continue-proof*') {
            $errs = $null
            [void][System.Management.Automation.Language.Parser]::ParseFile(
                $f.FullName, [ref]$null, [ref]$errs)
            if ($errs) { throw "$($f.Name):$($errs[0].Extent.StartLineNumber) $($errs[0].Message)" }
        }
    }

    Test-Step 'module manifest is valid' {
        $null = Test-ModuleManifest $manifest
    }

    Test-Step 'module imports and Get-CoderKey is stable' {
        Import-Module $manifest -Force
        $a = Get-CoderKey -Path $repo
        $b = Get-CoderKey -Path $repo
        if ($a.Hash -ne $b.Hash)      { throw 'hash is not deterministic' }
        if ($a.Name -notmatch '^coder-') { throw "unexpected container name $($a.Name)" }
        if ($a.BasePort -lt 22000 -or $a.BasePort -ge 24000) { throw "port $($a.BasePort) out of range" }
        try { Get-CoderKey -Path (Join-Path $repo 'no-such-folder') | Out-Null
              throw 'a missing path should have thrown' }
        catch { if ($_.Exception.Message -notlike 'Project folder not found*') { throw $_ } }
    }

    Test-Step 'the import splash names its commands and can be silenced' {
        # The splash is the module's only onboarding surface: for a first-time
        # user it is where `coder rebuild` comes from. A rename in Invoke-Coder
        # that forgets it would leave the greeting advertising a command that no
        # longer exists, and nothing else here would notice.
        #
        # Private, like the .env helpers - the public surface stays at four
        # functions, so the module scope is how the test reaches in.
        $m = Get-Module posh-codeWrapper
        if (-not $m) { throw 'posh-codeWrapper is not imported' }

        # Write-Host writes to the information stream; 6>&1 is what makes a
        # deliberately non-pipeline cmdlet testable at all.
        $text = (& $m { Show-CoderSplash } 6>&1 | ForEach-Object { [string]$_ }) -join "`n"

        foreach ($want in @('8888888888', 'coder rebuild', 'killcoder -Remove',
                            'FIRST TIME HERE', 'coder list')) {
            if ($text -notlike "*$want*") { throw "the splash never mentions '$want'" }
        }
        # The wordmark is stored base64, so a truncated entry is a silent
        # fallback to the compact form rather than a visible error. Pin the
        # decode: every row back, and one colour per row.
        $logo = & $m { $script:SplashLogo }
        $grad = & $m { $script:SplashGradient }
        if ($logo.Count -ne $grad.Count) {
            throw "$($logo.Count) wordmark rows decoded against $($grad.Count) gradient colours"
        }
        foreach ($row in $logo) {
            if ([string]::IsNullOrWhiteSpace($row)) { throw 'a wordmark row decoded empty' }
        }

        # The version is the manifest's, never a second copy that drifts from it.
        $declared = (Import-PowerShellDataFile $manifest).ModuleVersion
        if ($text -notlike "*v$declared*") {
            throw "the splash does not print the manifest version $declared"
        }

        # Every command it advertises has to be one the module actually answers.
        $valid = (Get-Command Invoke-Coder).Parameters['Command'].Attributes |
                 Where-Object { $_ -is [System.Management.Automation.ValidateSetAttribute] } |
                 Select-Object -ExpandProperty ValidValues
        foreach ($c in (& $m { $script:SplashCommands })) {
            $word = @($c.Cmd -split '\s+')
            if ($word[0] -eq 'coder' -and $word.Count -gt 1 -and $word[1] -notmatch '^-') {
                if ($valid -notcontains $word[1]) { throw "the splash offers 'coder $($word[1])', which is not a subcommand" }
            }
        }

        # The opt-out, in both directions. CODER_NO_BANNER is the container's
        # spelling and silences this side too, which is the whole reason it is
        # read here.
        $saved = @{ Splash = $env:CODER_NO_SPLASH; Banner = $env:CODER_NO_BANNER }
        try {
            $env:CODER_NO_SPLASH = $null
            $env:CODER_NO_BANNER = '1'
            if (& $m { Test-CoderSplashWanted }) { throw 'CODER_NO_BANNER did not silence the splash' }
            $env:CODER_NO_BANNER = $null
            $env:CODER_NO_SPLASH = '1'
            if (& $m { Test-CoderSplashWanted }) { throw 'CODER_NO_SPLASH did not silence the splash' }
        } finally {
            $env:CODER_NO_SPLASH = $saved.Splash
            $env:CODER_NO_BANNER = $saved.Banner
        }
    }

    Test-Step 'the .env parser handles quoting, comments and precedence' {
        # New-CoderContainer used to read ONLY the process environment, so a
        # theme or a key set in .env reached docker-compose and never reached
        # `coder start`. These two helpers are what closed that gap, and every
        # interesting case in them is pure string handling - no Docker needed.
        #
        # Reached through the module scope rather than exported: the public
        # surface is four functions on purpose, and growing it for a test would
        # be the tail wagging the dog.
        $m = Get-Module posh-codeWrapper
        if (-not $m) { throw 'posh-codeWrapper is not imported' }

        $lines = @(
            '# a comment',
            '',
            '   ',
            'PLAIN=value',
            'export EXPORTED=yes',
            'DQUOTED="double quoted"',
            'SQUOTED=''single quoted''',
            'SPACED=   padded   ',
            'INLINE=value # trailing comment',
            'HASHED="keeps # hash"',
            'EMPTY=',
            'EQUALS=a=b=c',
            '  LEADING=ok',
            '9BAD=skipped',
            'BAD KEY=skipped',
            'noequalssign',
            'DUPE=first',
            'DUPE=last'
        )
        $got = & $m { param($l) ConvertFrom-CoderDotEnv -Line $l } $lines

        $want = @{
            PLAIN    = 'value'
            EXPORTED = 'yes'
            DQUOTED  = 'double quoted'
            SQUOTED  = 'single quoted'
            SPACED   = 'padded'
            INLINE   = 'value'
            HASHED   = 'keeps # hash'
            EMPTY    = ''
            EQUALS   = 'a=b=c'
            LEADING  = 'ok'
            DUPE     = 'last'
        }
        foreach ($k in $want.Keys) {
            if (-not $got.ContainsKey($k)) { throw "'$k' was dropped" }
            if ($got[$k] -cne $want[$k])   { throw "'$k' parsed as '$($got[$k])', expected '$($want[$k])'" }
        }
        foreach ($k in '9BAD', 'BAD KEY', 'BAD', 'noequalssign') {
            if ($got.ContainsKey($k)) { throw "'$k' should not have parsed" }
        }
        if ($got.Count -ne $want.Count) {
            throw "parsed $($got.Count) keys, expected $($want.Count): $(($got.Keys | Sort-Object) -join ',')"
        }

        # Precedence, both directions. The repository .env outranks the
        # session environment - the ONE place this module deliberately differs
        # from docker-compose, which resolves the calling shell first.
        #
        # Pinned because the divergence is invisible from the outside and
        # reverting it silently re-creates the bug it was made for: a stale
        # `$env:CODER_POSH_THEME` beat a .env that said something else through
        # a rebuild and a fresh container, and no warning anywhere fired,
        # because Show-CoderEnvDrift compares against this very function.
        #
        # ALL THREE variables this block asserts on are cleared first, not just
        # the one whose precedence is under test. Get-CoderContainerEnv reads
        # the REAL process environment, and this suite is routinely run inside a
        # coder container - where CODER_LLM_* are set by the entrypoint. Clearing only CODER_POSH_THEME made the `.env value
        # came through` and `an unset variable should be absent` assertions
        # depend on the host: green on a laptop, red in the container the repo
        # is developed in, and the failure named the parser rather than the
        # environment.
        $dotenv = @{ CODER_POSH_THEME = 'from-dotenv'; CODER_LLM_KEYS = 'k'; NOT_PASSED_THROUGH = 'x' }
        $saved  = @{}
        foreach ($v in 'CODER_POSH_THEME', 'CODER_LLM_KEYS', 'GEMINI_API_KEY') {
            $saved[$v] = [Environment]::GetEnvironmentVariable($v)
        }
        try {
            $env:CODER_POSH_THEME = $null
            $env:CODER_LLM_KEYS   = $null
            $env:GEMINI_API_KEY   = $null
            $r = & $m { param($d) Get-CoderContainerEnv -DotEnv $d } $dotenv
            if ($r['CODER_POSH_THEME'] -ne 'from-dotenv') { throw '.env value did not win over unset' }
            if ($r['CODER_LLM_KEYS'] -ne 'k')             { throw 'CODER_LLM_KEYS did not come through' }
            # .Contains, not .ContainsKey: the result is an ordered dictionary so
            # the --env arguments come out in a stable order, and that type has
            # only the IDictionary method.
            if ($r.Contains('NOT_PASSED_THROUGH'))        { throw 'an unlisted variable leaked into the container' }
            if ($r.Contains('GEMINI_API_KEY'))            { throw 'an unset variable should be absent, not empty' }

            # .env wins over a set session variable ...
            $env:CODER_POSH_THEME = 'from-process'
            $r = & $m { param($d) Get-CoderContainerEnv -DotEnv $d } $dotenv
            if ($r['CODER_POSH_THEME'] -ne 'from-dotenv') { throw '.env did not win over the session environment' }

            # ... and the session is still what a name .env does not mention
            # resolves to, which is the whole story for a module imported from
            # a copy with no checkout beside it.
            $env:GEMINI_API_KEY = 'from-process'
            $r = & $m { param($d) Get-CoderContainerEnv -DotEnv $d } $dotenv
            if ($r['GEMINI_API_KEY'] -ne 'from-process') { throw 'the session environment did not fill a gap .env left' }

            # An EMPTY .env entry is not a value: it falls through to the
            # session rather than masking it. .env.example ships several blank.
            $r = & $m { param($d) Get-CoderContainerEnv -DotEnv $d } @{ GEMINI_API_KEY = '' }
            if ($r['GEMINI_API_KEY'] -ne 'from-process') { throw 'an empty .env entry masked the session value' }
        }
        finally {
            foreach ($v in $saved.Keys) {
                [Environment]::SetEnvironmentVariable($v, $saved[$v])
            }
        }
    }

    Test-Step 'inconsistent endpoint lists are named before the container exists' {
        # The renderers skip a slot they cannot pair up, and that endpoint then
        # simply never appears in the agents' model lists. The same checks
        # run here, while the fix is still an edit to .env.
        $m = Get-Module posh-codeWrapper
        $gap = { param($e) & $m { param($e) Get-CoderProviderGap -ContainerEnv $e } $e }

        $ok = [ordered]@{
            CODER_LLM_NAMES = 'genai, llamacpp'
            CODER_LLM_URLS  = 'https://gw.example.test/v1/, http://host.docker.internal:8080/v1'
            CODER_LLM_KEYS  = 'k,'
        }
        $r = & $gap $ok
        if ($r) { throw "consistent lists were reported: $($r.Problems -join '; ')" }

        $r = & $gap ([ordered]@{})
        if (-not $r -or ($r.Problems -join ';') -notmatch 'CODER_LLM_NAMES is empty') { throw 'no endpoints was not reported' }

        $r = & $gap ([ordered]@{
            CODER_LLM_NAMES = 'genai,Bad,local,local'
            CODER_LLM_URLS  = 'https://gw/v1/,http://x/v1,ftp://y'
            CODER_LLM_KEYS  = 'a,,,,,'
        })
        $all = $r.Problems -join ';'
        foreach ($w in 'CODER_LLM_URLS has 3', 'CODER_LLM_KEYS has 6', "'Bad' is not a valid provider name",
                       "'ftp://y' is not an http(s):// URL", "'local' is listed twice") {
            if (-not $all.Contains($w)) { throw "not reported: $w (got: $all)" }
        }

        # Retired names are read from .env only, and only when they hold a value.
        $retired = & $m { param($d) Get-CoderRetiredVars -DotEnv $d } `
                     ([ordered]@{ GENAI_API_KEY = 'x'; OLLAMA_BASE_URL = ''; CODER_PROVIDER = 'genai'; CODER_LLM_NAMES = 'genai'
                                  OPENCODE_MODEL = 'genai/x'; CODER_LLM_MODEL = 'genai/x' })
        if (($retired -join ',') -ne 'CODER_PROVIDER,GENAI_API_KEY,OPENCODE_MODEL') { throw "retired vars: $($retired -join ',')" }
    }

    Test-Step 'stale container settings are detected' {
        # The other half of the fix: reading .env is useless if an already-created
        # container silently keeps the value it was born with. Compare-CoderEnvDrift
        # is pure, so the two inspect calls that feed it stay out of the test.
        $m = Get-Module posh-codeWrapper

        $image     = @('PATH=/usr/bin', 'CODER_POSH_THEME=powerline')
        $unchanged = @('PATH=/usr/bin', 'CODER_POSH_THEME=powerline')
        $wanted    = @{ CODER_POSH_THEME = 'powerline' }

        $d = & $m { param($c,$i,$w) Compare-CoderEnvDrift -ContainerEnv $c -ImageEnv $i -Wanted $w } $unchanged $image $wanted
        if ($d) { throw "reported drift on an up-to-date container: $($d.Name -join ',')" }

        # Changed value: the container was created with one theme and .env now
        # asks for another. The container value has to DIFFER from $wanted here,
        # or there is no drift to find and this asserts something impossible.
        $d = @(& $m { param($c,$i,$w) Compare-CoderEnvDrift -ContainerEnv $c -ImageEnv $i -Wanted $w } `
               @('CODER_POSH_THEME=tokyo') $image $wanted)
        if ($d.Count -ne 1 -or $d[0].Name -ne 'CODER_POSH_THEME') { throw 'a changed theme was not reported' }
        if ($d[0].From -ne 'tokyo' -or $d[0].To -ne 'powerline') { throw 'wrong before/after reported' }

        # Removed from .env: the container keeps its old value while the image
        # default is what a fresh container would get. That IS drift, and it is
        # the case a naive "compare against what we would pass" check misses.
        # Note this needs a container whose value differs from the IMAGE default
        # - $unchanged already matches it, and matching it is the no-drift case
        # asserted above.
        $d = @(& $m { param($c,$i,$w) Compare-CoderEnvDrift -ContainerEnv $c -ImageEnv $i -Wanted $w } `
               @('PATH=/usr/bin', 'CODER_POSH_THEME=tokyo') $image @{})
        if ($d.Count -ne 1 -or $d[0].To -ne 'powerline') { throw 'falling back to the image default was not reported' }

        # Secrets are never echoed.
        $d = @(& $m { param($c,$i,$w) Compare-CoderEnvDrift -ContainerEnv $c -ImageEnv $i -Wanted $w } `
               @('CODER_LLM_KEYS=old,') @() @{ CODER_LLM_KEYS = 'new,' })
        if ($d.Count -ne 1) { throw 'a changed key was not reported' }
        if ("$($d[0].From)$($d[0].To)" -match 'old|new') { throw 'a secret value was printed' }

        # ...but masking must not swallow the difference between "absent" and
        # "present, withheld". A key the container never had reads as (unset),
        # or the warning claims a change that did not happen.
        $d = @(& $m { param($c,$i,$w) Compare-CoderEnvDrift -ContainerEnv $c -ImageEnv $i -Wanted $w } `
               @() @() @{ CODER_LLM_KEYS = 'new,' })
        if ($d[0].From -ne '(unset)') { throw "an absent key reported From='$($d[0].From)'" }
        if ($d[0].To   -ne '(set)')   { throw "a newly-set key reported To='$($d[0].To)'" }
    }

    Test-Step 'nukecoder matches coder volumes and nothing else' {
        # Select-CoderVolumeName decides what `nukecoder` deletes, and a false
        # positive here deletes a volume belonging to something else entirely.
        # Pure over names, so the whole decision is testable without a daemon -
        # which is the only way this gets tested at all, because the honest
        # integration test is "create a volume and delete it".
        $m = Get-Module posh-codeWrapper
        if (-not $m) { throw 'posh-codeWrapper is not imported' }

        $names = @(
            'coder-config', 'coder-secrets', 'coder-npm', 'coder-nuget', 'coder-sshkeys',
            'posh-codewrapper_coder-config',            # compose created it
            'coder-myapp-1a2b3c4d-nodemodules',         # coder -IsolateNodeModules
            'coder-config-backup',                      # NOT ours - a near miss
            'nodemodules', 'postgres-data', 'coder', '' # NOT ours
        )
        $got = @(& $m { param($n) Select-CoderVolumeName -Name $n } $names)

        $want = @('coder-config','coder-secrets','coder-npm','coder-nuget','coder-sshkeys',
                  'posh-codewrapper_coder-config','coder-myapp-1a2b3c4d-nodemodules')
        foreach ($w in $want) {
            if ($got -notcontains $w) { throw "'$w' would survive a nuke" }
        }
        foreach ($n in 'coder-config-backup','nodemodules','postgres-data','coder') {
            if ($got -contains $n) { throw "'$n' is not coder's and would be deleted" }
        }
        if ($got.Count -ne $want.Count) {
            throw "matched $($got.Count) volumes, expected $($want.Count): $($got -join ',')"
        }

        # An empty daemon must produce an empty list, not one null entry that
        # turns into `docker volume remove ''` further down.
        if (@(& $m { param($n) Select-CoderVolumeName -Name $n } @()).Count -ne 0) {
            throw 'an empty volume list did not produce an empty result'
        }
    }

    Test-Step 'the volume list agrees with docker-compose.yml' {
        # $script:SharedVolumes is what `coder start` mounts and what nukecoder
        # deletes; docker-compose.yml is the other entry point and cannot read
        # it. Add a volume to one and the other either fails to mount it or
        # leaves it behind on a nuke - a credential store that outlives the
        # teardown that was supposed to remove it.
        $m = Get-Module posh-codeWrapper
        $declared = & $m { @($script:SharedVolumes.Keys) }

        $yaml = Get-Content ./docker-compose.yml -Raw
        # The `volumes:` block at the end of the file - top-level declarations,
        # two-space indented, one name each.
        $tail = ($yaml -split '(?m)^volumes:\s*$')[-1]
        $compose = @([regex]::Matches($tail, '(?m)^\s{2}([a-z0-9][a-z0-9_.-]*):') |
                     ForEach-Object { $_.Groups[1].Value })

        foreach ($v in $declared) {
            if ($compose -notcontains $v) { throw "$v is mounted by the module but not declared in docker-compose.yml" }
        }
        foreach ($v in $compose) {
            if ($declared -notcontains $v) { throw "$v is declared in docker-compose.yml but nukecoder would leave it behind" }
        }
    }

    Test-Step 'CODER_AGENT_HARNESS resolves like the other .env settings' {
        # .env over the session, 1 when set nowhere, and anything but 1-4
        # refused before it reaches a build or a container.
        $m = Get-Module posh-codeWrapper
        $h = { param($d) & $m { param($d) Get-CoderAgentHarness -DotEnv $d } $d }
        $saved = $env:CODER_AGENT_HARNESS
        try {
            $env:CODER_AGENT_HARNESS = $null
            if ((& $h @{}) -ne 1) { throw 'set nowhere should be 1' }
            $env:CODER_AGENT_HARNESS = '2'
            if ((& $h @{ CODER_AGENT_HARNESS = '3' }) -ne 3) { throw '.env should win over the session' }
            if ((& $h @{ CODER_AGENT_HARNESS = '' }) -ne 2) { throw 'an empty .env value should fall through to the session' }
            foreach ($bad in '0','5','abc') {
                $threw = $false
                try { & $h @{ CODER_AGENT_HARNESS = $bad } | Out-Null } catch { $threw = $true }
                if (-not $threw) { throw "accepted '$bad'" }
            }
        } finally { $env:CODER_AGENT_HARNESS = $saved }

        $entries = & $m { @($script:AgentMounts.GetEnumerator() | ForEach-Object { "$($_.Key):$($_.Value)" }) }
        $untagged = @($entries | Where-Object { $_ -notmatch '^[a-z]+:[1-4]:/' })
        if ($untagged) { throw "AgentMounts values must be '<level>:<path>', these are not: $($untagged -join ', ')" }

        foreach ($e in 'cdx:1:/home/coder/.codex', 'agents:1:/home/coder/.agents',
                       'cop:2:/home/coder/.copilot', 'agy:3:/home/coder/.gemini', 'cld:4:/home/coder/.claude') {
            if ($entries -notcontains $e) { throw "AgentMounts has no '$e' entry" }
        }

        if ($entries | Where-Object { $_ -like 'cnt:*' }) { throw 'AgentMounts still has a cnt entry' }
        $levelOne = @(& $m { Get-CoderAgentMount -Level 1 -AgentHome '/h/.coder' } | ForEach-Object { Split-Path $_.Host -Leaf })
        if (($levelOne -join '|') -ne 'cdx|agents') { throw "level 1 should mount exactly cdx and agents, got: $($levelOne -join ', ')" }

        $mounts = @(& $m { Get-CoderAgentMount -Level 2 -AgentHome '/h/.coder' })
        $want = @($entries | Where-Object { [int]($_ -split ':')[1] -le 2 } | ForEach-Object { ($_ -split ':', 3)[2] })
        if ((($mounts | ForEach-Object Container) -join '|') -ne ($want -join '|') -or $mounts.Count -lt 2) {
            throw "level 2 should mount exactly the level-1 and level-2 entries ($($want -join ', ')), got: $(($mounts | ForEach-Object Container) -join ', ')"
        }

        $shuffled = @(& $m {
            $saved = $script:AgentMounts
            try {
                $script:AgentMounts = [ordered]@{ 'cld' = '4:/w'; 'cop' = '2:/x'; 'agents' = '1:/y'; 'cdx' = '1:/z' }
                Get-CoderAgentMount -Level 2 -AgentHome '/h/.coder' | ForEach-Object Container
            } finally { $script:AgentMounts = $saved }
        })
        if (($shuffled -join '|') -ne '/x|/y|/z') { throw "Get-CoderAgentMount filters on position, not the level tag, got: $($shuffled -join ', ')" }
    }

    Test-Step 'the wrappers no longer know about Continue' {
        $valid = (Get-Command Invoke-Coder).Parameters['Command'].Attributes |
                 Where-Object { $_ -is [System.Management.Automation.ValidateSetAttribute] } |
                 Select-Object -ExpandProperty ValidValues
        foreach ($c in 'cn', 'seed-config') {
            if ($valid -contains $c) { throw "Invoke-Coder still accepts '$c'" }
        }
        foreach ($cmd in (& (Get-Module posh-codeWrapper) { Get-Command Invoke-CoderBuild }), (Get-Command (Join-Path $PSScriptRoot 'build.ps1'))) {
            if ($cmd.Parameters.ContainsKey('ContinueVersion')) { throw "$($cmd.Name) still has -ContinueVersion" }
        }
        $meta = Import-PowerShellDataFile $manifest
        $declared = @($meta.Description) + @($meta.PrivateData.PSData.Tags)
        if ($declared -match 'Continue|\bcn\b') { throw "the manifest still names Continue: $($declared -join ' | ')" }
        $usage = (Get-Help Invoke-Coder -Full | Out-String)
        if ($usage -match 'Continue|seed-config|\bcn\b') { throw 'the Invoke-Coder help still names Continue' }
    }

    Test-Step 'CODER_HEALTH_TIMEOUT resolves and 0 skips the wait' {
        # The ceiling Wait-CoderHealthy puts on a boot. MEASURED: a first boot on
        # Windows spent 198s in the entrypoint before sshd bound, which the old
        # fixed 60s cut short, and the ssh that followed reached a published port
        # with nothing behind it.
        $m = Get-Module posh-codeWrapper
        $t = { param($d) & $m { param($d) Get-CoderHealthTimeout -DotEnv $d } $d }
        $saved = $env:CODER_HEALTH_TIMEOUT
        try {
            $env:CODER_HEALTH_TIMEOUT = $null
            if ((& $t @{}) -ne 300) { throw 'set nowhere should be 300' }
            $env:CODER_HEALTH_TIMEOUT = '45'
            if ((& $t @{ CODER_HEALTH_TIMEOUT = '90' }) -ne 90) { throw '.env should win over the session' }
            if ((& $t @{ CODER_HEALTH_TIMEOUT = '' }) -ne 45) { throw 'an empty .env value should fall through to the session' }
            $env:CODER_HEALTH_TIMEOUT = $null
            if ((& $t @{ CODER_HEALTH_TIMEOUT = '0' }) -ne 0) { throw '0 should survive as "do not wait"' }
            foreach ($bad in '-1','1.5','abc') {
                $threw = $false
                try { & $t @{ CODER_HEALTH_TIMEOUT = $bad } | Out-Null } catch { $threw = $true }
                if (-not $threw) { throw "accepted '$bad'" }
            }
        } finally { $env:CODER_HEALTH_TIMEOUT = $saved }
    }

    Test-Step 'the agent and Vision mounts agree with docker-compose.yml' {
        # Compose cannot read $script:AgentMounts or $script:VisionMount, so it
        # lists the same host folders itself, the Vision one for its single
        # container (`coder`); a path changed on one side silently splits the state.
        $m = Get-Module posh-codeWrapper
        $declared = & $m {
            $folder, $container = $script:VisionMount -split ':', 2
            @($script:AgentMounts.GetEnumerator() | ForEach-Object {
                $level, $path = $_.Value -split ':', 2
                "~/.coder/$($_.Key):$path # level $level"
            }) + "~/.coder/$folder/coder:$container"
        }
        $compose = @([regex]::Matches((Get-Content ./docker-compose.yml -Raw), '(?m)^\s+-\s+(~/\.coder/\S+)(\s+# level \d)?\s*$') |
                     ForEach-Object { ($_.Groups[1].Value + ($_.Groups[2].Value -replace '\s+', ' ')) })
        if (($declared -join '|') -ne ($compose -join '|')) {
            throw "module mounts '$($declared -join ', ')', compose mounts '$($compose -join ', ')'"
        }
    }

    Test-Step 'the Vision port is derived, recorded and published on loopback' {
        # 127.0.0.1:<24000 + h8 % 2000>:9999, a range of its own so a Vision
        # port never takes an SSH one. VISION_PUBLIC_PORT is that derived port
        # and CODER_VISION_PORT is compose's; as pass-through variables either
        # would hand every folder the one value .env holds.
        $m = Get-Module posh-codeWrapper
        $c = & $m { @{ Base = $script:PortBase; Span = $script:PortSpan; VisionBase = $script:VisionPortBase
                       VisionSpan = $script:VisionPortSpan; Pass = @($script:PassThroughVars) } }
        if ($c.VisionBase -ne 24000 -or $c.VisionSpan -ne 2000) {
            throw "the Vision range is $($c.VisionBase) + $($c.VisionSpan), expected 24000 + 2000"
        }
        if ($c.VisionBase -lt $c.Base + $c.Span -and $c.Base -lt $c.VisionBase + $c.VisionSpan) {
            throw 'the Vision port range overlaps the SSH port range'
        }
        foreach ($v in 'VISION_PUBLIC_PORT', 'CODER_VISION_PORT') {
            if ($c.Pass -contains $v) { throw "$v is derived and must never be in `$script:PassThroughVars" }
        }

        # The rest drives the module with docker, the port probe and the
        # browser replaced, and its state and home folders pointed at scratch.
        $tmp = New-ScratchDir
        try {
            $r = & $m {
                param($Root, $Scratch)
                $key   = Get-CoderKey -Path $Root
                $saved = @{ Free = ${function:Test-CoderPortFree}; HomeDir = $script:HomeDir; AgentHome = $script:AgentHome
                            StateDir = $script:StateDir; StateFile = $script:StateFile }
                $script:CoderTestLabels = '{}'
                function script:Test-CoderPortFree { $true }
                function script:docker {
                    Set-Variable -Name LASTEXITCODE -Value 0 -Scope Global
                    $script:CoderTestArgv = @($args)
                    if ($args -contains '{{json .Config.Labels}}') { $script:CoderTestLabels }
                    elseif ($args -contains '{{.State.Status}}') { 'running' }
                    elseif ($args -contains 'ps') {
                        "coder-new-00000001`tUp 1 minute`tcoder.hash=00000001,coder.managed=1,coder.vision.port=24321"
                        "coder-old-00000002`tExited (0)`tcoder.hash=00000002,coder.managed=1,coder.path=C:\a,b"
                    }
                }
                function script:Start-Process { $script:CoderTestOpened = "$args" }
                try {
                    $script:HomeDir   = $Scratch
                    $script:AgentHome = Join-Path $Scratch '.coder'
                    $script:StateDir  = $Scratch
                    $script:StateFile = Join-Path $Scratch 'state.json'
                    $out = [ordered]@{ Key = $key }

                    # A record saved before visionPort existed, and another
                    # project already holding this folder's Vision base port.
                    $projects = [pscustomobject]@{}
                    $projects | Add-Member -NotePropertyName other -NotePropertyValue ([pscustomobject]@{
                        name = 'coder-other-00000000'; sshPort = 22001; visionPort = $key.VisionBasePort })
                    $projects | Add-Member -NotePropertyName $key.Hash -NotePropertyValue ([pscustomobject]@{
                        name = $key.Name; sshPort = $key.BasePort })
                    $state = [pscustomobject]@{ version = 1; projects = $projects }
                    $out.Ssh        = Resolve-CoderPort -Key $key -State $state
                    $out.Walked     = Resolve-CoderPort -Key $key -State $state -Kind vision
                    $out.Unrecorded = Get-CoderVisionPort -Key $key -State $state
                    $projects.($key.Hash) | Add-Member -NotePropertyName visionPort -NotePropertyValue 24999
                    $out.Reused     = Resolve-CoderPort -Key $key -State $state -Kind vision

                    $script:CoderTestLabels = '{"coder.managed":"1","coder.vision.port":"24555"}'
                    $out.Label = Get-CoderVisionPort -Key $key -State ([pscustomobject]@{ version = 1; projects = [pscustomobject]@{} })

                    New-CoderContainer -Key $key -Port 22123 -VisionPort 24123 -PublicKey 'k' -DotEnv @{ CODER_AGENT_HARNESS = '1' }
                    $out.VisionMount = Get-CoderVisionMount -Key $key
                    $out.VisionMountMade = Test-Path -LiteralPath $out.VisionMount.Host -PathType Container
                    $argv = $script:CoderTestArgv
                    $out.Pairs = @(for ($i = 0; $i -lt $argv.Count - 1; $i++) {
                        if ("$($argv[$i])" -like '--*') { "$($argv[$i]) $($argv[$i + 1])" } })

                    Save-CoderState $state
                    $out.Printed = (Invoke-Coder vision -Path $Root 6>&1 | ForEach-Object { "$_" }) -join "`n"
                    $out.Opened  = $script:CoderTestOpened
                    $out.Status  = (Invoke-Coder status -Path $Root).Vision

                    $script:CoderTestLabels = '{"coder.managed":"1"}'
                    $script:CoderTestOpened = $null
                    Save-CoderState ([pscustomobject]@{ version = 1; projects = [pscustomobject]@{} })
                    $out.Old       = (Invoke-Coder vision -Path $Root 3>&1 6>&1 | ForEach-Object { "$_" }) -join "`n"
                    $out.OldOpened = $script:CoderTestOpened

                    $all = @(Invoke-Coder list 3>&1 6>&1)
                    $out.List     = @($all | Where-Object { $_.PSObject.Properties['Container'] })
                    $out.ListNote = ($all | Where-Object { -not $_.PSObject.Properties['Container'] } | ForEach-Object { "$_" }) -join "`n"
                    [pscustomobject]$out
                } finally {
                    Remove-Item Function:\docker, Function:\Start-Process -ErrorAction SilentlyContinue
                    ${function:script:Test-CoderPortFree} = $saved.Free
                    $script:HomeDir   = $saved.HomeDir
                    $script:AgentHome = $saved.AgentHome
                    $script:StateDir  = $saved.StateDir
                    $script:StateFile = $saved.StateFile
                    Remove-Variable -Name CoderTestArgv, CoderTestLabels, CoderTestOpened -Scope Script -ErrorAction SilentlyContinue
                }
            } $repo $tmp
        } finally {
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        }

        $k = $r.Key
        if ($k.VisionBasePort -lt 24000 -or $k.VisionBasePort -ge 26000) { throw "Vision base port $($k.VisionBasePort) is outside 24000-25999" }
        if ($k.VisionBasePort - 24000 -ne $k.BasePort - 22000) { throw "Vision base port $($k.VisionBasePort) does not take the SSH offset of $($k.BasePort)" }
        if ($r.Ssh -ne $k.BasePort) { throw "the recorded SSH port was not reused: $($r.Ssh)" }
        $next = 24000 + (($k.VisionBasePort - 24000 + 1) % 2000)
        if ($r.Walked -ne $next) { throw "the Vision port did not walk past another project's: $($r.Walked), expected $next" }
        if ($r.Unrecorded) { throw "a record without visionPort reported $($r.Unrecorded)" }
        if ($r.Reused -ne 24999) { throw "the recorded Vision port was not reused: $($r.Reused)" }
        if ($r.Label -ne 24555) { throw "without a state record the container label was not read: $($r.Label)" }
        foreach ($want in '--label coder.vision.port=24123', '--publish 127.0.0.1:24123:9999', '--env VISION_PUBLIC_PORT=24123') {
            if ($r.Pairs -notcontains $want) { throw "New-CoderContainer does not pass '$want'" }
        }
        $vm = $r.VisionMount
        if ($vm.Container -ne '/data/vision') { throw "the Vision data mounts at '$($vm.Container)'" }
        if ((Split-Path $vm.Host -Leaf) -ne $k.Name -or (Split-Path (Split-Path $vm.Host -Parent) -Leaf) -ne 'vision') {
            throw "the Vision data folder is '$($vm.Host)', expected vision/$($k.Name) under the agent home"
        }
        if (-not $r.VisionMountMade) { throw "New-CoderContainer did not create $($vm.Host) before docker run" }
        if ($r.Pairs -notcontains "--volume $($vm.Host):/data/vision") { throw "New-CoderContainer does not mount $($vm.Host) at /data/vision" }
        if ($r.Printed -notlike '*Vision: http://localhost:24999*') { throw "coder vision printed '$($r.Printed)'" }
        if ($r.Opened -ne 'http://localhost:24999') { throw "coder vision opened '$($r.Opened)'" }
        if ($r.Status -ne 'http://localhost:24999') { throw "coder status reports Vision as '$($r.Status)'" }
        if ($r.Old -notlike '*no Vision port*coder clean; coder start*') { throw "a container without the label got no recreate note: '$($r.Old)'" }
        if ($r.OldOpened) { throw "coder vision opened '$($r.OldOpened)' for a container without a Vision port" }
        $vision = @{}
        foreach ($row in $r.List) { $vision[$row.Container] = "$($row.Vision)" }
        if ($r.List.Count -ne 2 -or $vision['coder-new-00000001'] -ne 'http://localhost:24321' -or $vision['coder-old-00000002']) {
            throw "coder list read the Vision labels as: $(($vision.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ', ')"
        }
        if ($r.ListNote -notlike '*no Vision port on coder-old-00000002*coder clean; coder start*') { throw "coder list gave no recreate note: '$($r.ListNote)'" }
    }

    Test-Step 'coder list and coder status keep their table form' {
        # Five properties is where PowerShell's default formatter switches from a
        # table to a vertical list, and a list per container is unreadable across
        # many of them. The module ships a table view for each output type; a
        # rename of the type in one place and not the other, or a manifest that
        # stops loading the file, brings the list back without any other check
        # noticing. The rendered text is what the user sees, so that is asserted.
        $m = Get-Module posh-codeWrapper
        $psd = Import-PowerShellDataFile $manifest
        if ($psd.FormatsToProcess -notcontains 'posh-codeWrapper.format.ps1xml') {
            throw 'the manifest does not load posh-codeWrapper.format.ps1xml'
        }
        if (-not (Test-Path -LiteralPath (Join-Path $moduleDir 'posh-codeWrapper.format.ps1xml'))) {
            throw 'posh-codeWrapper.format.ps1xml is missing from the module folder'
        }

        $tmp = New-ScratchDir
        $longLeaf = Join-Path (Join-Path (Join-Path $tmp 'customer-engagements-and-long-running-programmes') `
                                         'field-service-portal-rewrite-for-the-regional-offices') 'app'
        $null = New-Item -ItemType Directory -Force -Path $longLeaf
        $winPath = 'C:\Users\developer.name\Documents\Projects\field-service-portal-rewrite-for-the-regional-offices\apps\web-client\src'
        try {
            $r = & $m {
                param($Root, $Scratch, $LongFolder, $WinPath)
                $saved = @{ HomeDir = $script:HomeDir; AgentHome = $script:AgentHome
                            StateDir = $script:StateDir; StateFile = $script:StateFile }
                function script:docker {
                    Set-Variable -Name LASTEXITCODE -Value 0 -Scope Global
                    if ($args -contains '{{json .Config.Labels}}') { '{}' }
                    elseif ($args -contains '{{.State.Status}}') { 'running' }
                    elseif ($args -contains 'ps') {
                        "coder-new-00000001`tUp 1 minute`tcoder.hash=00000001,coder.managed=1,coder.vision.port=24321"
                        "coder-old-00000002`tExited (0)`tcoder.hash=00000002,coder.managed=1"
                    }
                }
                try {
                    $script:HomeDir   = $Scratch
                    $script:AgentHome = Join-Path $Scratch '.coder'
                    $script:StateDir  = $Scratch
                    $script:StateFile = Join-Path $Scratch 'state.json'
                    $projects = [pscustomobject]@{}
                    $projects | Add-Member -NotePropertyName listed -NotePropertyValue ([pscustomobject]@{
                        name = 'coder-new-00000001'; sshPort = 22001; visionPort = 24321; path = '/work/new' })
                    Save-CoderState ([pscustomobject]@{ version = 1; projects = $projects })
                    $out = @{
                        List   = (Invoke-Coder list 3>$null 6>$null | Out-String -Width 160)
                        Status = (Invoke-Coder status -Path $Root 3>$null 6>$null | Out-String -Width 160)
                    }
                    $projects.listed.path = $WinPath
                    Save-CoderState ([pscustomobject]@{ version = 1; projects = $projects })
                    $out.LongList   = (Invoke-Coder list 3>$null 6>$null | Out-String -Width 120)
                    $out.LongStatus = (Invoke-Coder status -Path $LongFolder 3>$null 6>$null | Out-String -Width 120)
                    $out.LongFolder = (Get-CoderKey -Path $LongFolder).Path
                    [pscustomobject]$out
                } finally {
                    Remove-Item Function:\docker -ErrorAction SilentlyContinue
                    $script:HomeDir   = $saved.HomeDir
                    $script:AgentHome = $saved.AgentHome
                    $script:StateDir  = $saved.StateDir
                    $script:StateFile = $saved.StateFile
                }
            } $repo $tmp $longLeaf $winPath
        } finally {
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        }

        $listLines = @($r.List -split "`r?`n" | Where-Object { $_.Trim() })
        if ($listLines[0] -notmatch '^Container\s+Status\s+Port\s+Vision\s+Path\s*$') {
            throw "coder list does not render as a table, first line: [$($listLines[0])]`n$($r.List)"
        }
        if ($r.List -notmatch '(?m)^coder-new-00000001\s+Up 1 minute\s+22001\s+http://localhost:24321\s+/work/new\s*$') {
            throw "coder list prints the wrong row:`n$($r.List)"
        }
        $statusLines = @($r.Status -split "`r?`n" | Where-Object { $_.Trim() })
        if ($statusLines[0] -notmatch '^Container\s+Status\s+Mount\s+Vision\s+Path\s*$') {
            throw "coder status does not render as a table, first line: [$($statusLines[0])]`n$($r.Status)"
        }
        foreach ($text in $r.List, $r.Status) {
            if ($text -match '(?m)^Container\s*:') { throw "a vertical list was rendered:`n$text" }
        }

        # A table cell that does not wrap is cut with an ellipsis at the console width, and a Windows
        # project path is the longest thing either table prints. The path is the last column and
        # every other cell is short, so whatever wraps is the path, and with the whitespace taken
        # out its pieces read back as the whole.
        $ellipsis = [string][char]0x2026
        foreach ($case in @(@{ Name = 'coder list';   Text = $r.LongList;   Path = $winPath },
                            @{ Name = 'coder status'; Text = $r.LongStatus; Path = $r.LongFolder })) {
            if ($case.Text.Contains($ellipsis) -or $case.Text.Contains('...')) {
                throw "$($case.Name) truncates a long path at 120 columns:`n$($case.Text)"
            }
            if (-not ($case.Text -replace '\s', '').Contains(($case.Path -replace '\s', ''))) {
                throw "$($case.Name) does not print the whole path '$($case.Path)' at 120 columns:`n$($case.Text)"
            }
        }

        $blurb = (& $m { $script:SplashCommands } | Where-Object { $_.Cmd -eq 'coder list' }).Text
        if ($blurb -notlike '*Vision*') { throw "the splash line for coder list does not mention Vision: '$blurb'" }
    }

    Test-Step 'clean and nukecoder leave the agent and Vision folders alone' {
        # What they remove is containers, volumes, images, host keys and state.
        # ~/.coder holds the agent settings and each project's Vision data, which
        # the next start reads back, and nothing under it is a volume.
        $m = Get-Module posh-codeWrapper
        $tmp = New-ScratchDir
        try {
            $r = & $m {
                param($Root, $Scratch)
                $key   = Get-CoderKey -Path $Root
                $saved = @{ HomeDir = $script:HomeDir; AgentHome = $script:AgentHome; KnownHosts = $script:KnownHosts
                            StateDir = $script:StateDir; StateFile = $script:StateFile }
                function script:docker {
                    Set-Variable -Name LASTEXITCODE -Value 0 -Scope Global
                    if ($args -contains '{{.ID}}|{{.Names}}|{{.State}}|{{.Status}}') { "abcdef123456|$($script:CoderTestName)|running|Up 1 minute" }
                    elseif ($args -contains 'volume' -and $args -contains 'ls') { 'coder-config'; 'coder-npm' }
                    elseif ($args -contains 'image' -and $args -contains 'ls') { 'coder|latest|1234' }
                }
                try {
                    $script:HomeDir    = $Scratch
                    $script:AgentHome  = Join-Path $Scratch '.coder'
                    $script:StateDir   = $Scratch
                    $script:StateFile  = Join-Path $Scratch 'state.json'
                    $script:KnownHosts = Join-Path $Scratch 'known_hosts'
                    $script:CoderTestName = $key.Name
                    $vision = (Get-CoderVisionMount -Key $key).Host
                    $agent  = Join-Path $script:AgentHome 'cdx'
                    $null = New-Item -ItemType Directory -Force $vision, $agent
                    Set-Content -LiteralPath (Join-Path $vision 'vision.db') -Value 'kept'
                    Set-Content -LiteralPath (Join-Path $agent 'config.toml') -Value 'kept'
                    Invoke-Coder clean -Path $Root 6>$null
                    Remove-Coder -Force 6>$null 3>$null | Out-Null
                    [pscustomobject]@{
                        Vision = (Get-Content -LiteralPath (Join-Path $vision 'vision.db') -ErrorAction SilentlyContinue)
                        Agent  = (Get-Content -LiteralPath (Join-Path $agent 'config.toml') -ErrorAction SilentlyContinue)
                    }
                } finally {
                    Remove-Item Function:\docker -ErrorAction SilentlyContinue
                    Remove-Variable -Name CoderTestName -Scope Script -ErrorAction SilentlyContinue
                    $script:HomeDir    = $saved.HomeDir
                    $script:AgentHome  = $saved.AgentHome
                    $script:KnownHosts = $saved.KnownHosts
                    $script:StateDir   = $saved.StateDir
                    $script:StateFile  = $saved.StateFile
                }
            } $repo $tmp
        } finally {
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        }
        if ($r.Vision -ne 'kept') { throw "clean or nukecoder removed the project's Vision data: [$($r.Vision)]" }
        if ($r.Agent -ne 'kept')  { throw "clean or nukecoder removed an agent folder: [$($r.Agent)]" }
    }

    Test-Step 'nukecoder is exported, asks before it acts, and supports -WhatIf' {
        # The confirmation IS the feature here. A refactor that drops
        # SupportsShouldProcess, or exports the function without the alias,
        # turns a guarded reset into an unguarded one and nothing else notices.
        $cmd = Get-Command nukecoder -ErrorAction SilentlyContinue
        if (-not $cmd) { throw 'the nukecoder alias is not exported' }
        if ($cmd.ResolvedCommand.Name -ne 'Remove-Coder') {
            throw "nukecoder resolves to $($cmd.ResolvedCommand.Name)"
        }

        $meta = [System.Management.Automation.CommandMetadata](Get-Command Remove-Coder)
        if (-not $meta.SupportsShouldProcess) { throw 'Remove-Coder does not support -WhatIf' }
        foreach ($p in 'Force','PassThru','TimeoutSec') {
            if (-not (Get-Command Remove-Coder).Parameters.ContainsKey($p)) { throw "-$p is missing" }
        }

        # The manifest gates what a user actually gets on Import-Module, and it
        # is a separate list from Export-ModuleMember.
        $psd = Import-PowerShellDataFile $manifest
        if ($psd.FunctionsToExport -notcontains 'Remove-Coder') { throw 'the manifest does not export Remove-Coder' }
        if ($psd.AliasesToExport   -notcontains 'nukecoder')    { throw 'the manifest does not export nukecoder' }

        # The warning names the volumes by name and says what survives. Both
        # halves are why it is safe to answer the prompt from the prompt alone.
        $m = Get-Module posh-codeWrapper
        $text = (& $m {
            Show-CoderNukeWarning -Container @() -Volume @('coder-secrets') -Image @() -HasKnownHosts $false
        } 6>&1 | ForEach-Object { [string]$_ }) -join "`n"
        foreach ($want in 'WARNING', 'coder-secrets', 'UNTOUCHED', 'GONE FOR GOOD', 'Vision data') {
            if ($text -notlike "*$want*") { throw "the nuke warning never says '$want'" }
        }
    }

    Test-Step 'coder pwsh survives the container bash' {
        # It runs through the container's `bash -lc`, and what follows it is
        # PowerShell, not bash. MEASURED: the old double-quote wrapping let bash
        # expand $PSVersionTable to nothing before pwsh saw it. Two halves: the
        # literal round-trips through a real bash byte for byte, and the arm
        # actually uses it.
        $m = Get-Module posh-codeWrapper
        if (-not $m) { throw 'posh-codeWrapper is not imported' }

        $cases = @('$PSVersionTable.PSVersion', "it's", "'", "''", 'a "b" c',
                   '$(whoami) `id` \n $HOME', 'semi; amp & pipe | glob *', '')
        if (Get-Command bash -CommandType Application -ErrorAction SilentlyContinue) {
            foreach ($c in $cases) {
                $lit  = & $m { param($t) ConvertTo-CoderBashLiteral $t } $c
                $back = (& bash -c "printf '%s' $lit") -join "`n"
                if ($back -cne $c) { throw "bash read back [$back] for [$c] (literal $lit)" }
            }
        } else {
            Write-Host '        (bash not on this host - round-trip skipped, arms still checked)' -ForegroundColor DarkGray
        }

        # The arm, with docker replaced by a function that records its argv.
        # Defined in the MODULE's script scope, where Invoke-Coder looks first.
        $got = & $m {
            param($Root)
            function script:docker { $script:CoderTestArgv = @($args) }
            try {
                Invoke-Coder pwsh '$PSVersionTable.PSVersion' -Path $Root
                $script:CoderTestArgv[-1]
            } finally {
                Remove-Item Function:\docker -ErrorAction SilentlyContinue
                Remove-Variable -Name CoderTestArgv -Scope Script -ErrorAction SilentlyContinue
            }
        } $repo
        $wantPw = "pwsh -NoLogo -Command '`$PSVersionTable.PSVersion'"
        if ($got -cne $wantPw) { throw "coder pwsh sent bash [$got], expected [$wantPw]" }
    }

    Test-Step 'PSScriptAnalyzer is clean' {
        if (-not (Get-Module -ListAvailable PSScriptAnalyzer)) {
            Write-Host '        (PSScriptAnalyzer not installed - skipped)' -ForegroundColor DarkGray
            return
        }
        # node_modules holds other projects' scripts, which are not ours to lint: MEASURED, Playwright
        # 1.56.1 (vision/tooling/e2e) ships playwright-core/bin/install_media_pack.ps1, which fails
        # PSAvoidUsingWMICmdlet three times. -Recurse alone also walks pnpm's hidden .pnpm folder.
        $settings = Join-Path $moduleDir 'PSScriptAnalyzerSettings.psd1'
        $r = Get-ChildItem -Path . -Recurse -File -Force -Include *.ps1, *.psm1, *.psd1 |
            Where-Object { $_.FullName -notmatch '[\\/]node_modules[\\/]' } |
            ForEach-Object { Invoke-ScriptAnalyzer -Path $_.FullName -Settings $settings }
        if ($r) { throw ($r | ForEach-Object { "$($_.ScriptName):$($_.Line) $($_.RuleName)" }) -join '; ' }
    }

    Test-Step 'shell scripts parse' {
        # Windows hosts have no bash. The same check runs inside the image on
        # every build (see the verification RUN in the Dockerfile), so skipping
        # here loses coverage only until the next build.
        if (-not (Get-Command bash -CommandType Application -ErrorAction SilentlyContinue)) {
            Write-Host '        (bash not on this host - covered by the image build)' -ForegroundColor DarkGray
            return
        }
        $scripts = @('dep/docker/entrypoint.sh','dep/docker/healthcheck.sh','dep/docker/profile.d/10-coder.sh',
                     'dep/scripts/probe-gateway.sh','dep/scripts/probe-sqlite-datafs.sh','dep/scripts/check-banner-once.sh',
                     'dep/scripts/check-banner-render.sh',
                     'dep/scripts/check-codex-render.sh','dep/scripts/check-llm-env.sh','dep/scripts/check-gateway-probe.sh',
                     'dep/scripts/check-provider-env.sh','dep/scripts/check-nvim.sh',
                     'dep/scripts/check-lazygit.sh','dep/scripts/check-git-pat.sh',
                     'dep/scripts/check-termide.sh','dep/scripts/check-menu.sh',
                     'dep/scripts/check-copilot.sh','dep/scripts/check-codex.sh','dep/scripts/check-antigravity.sh',
                     'dep/scripts/check-macos-host.sh','dep/macos/bin/coder','install-macos.sh',
                     'dep/scripts/check-linux-host.sh','dep/linux/bin/coder','install-linux.sh',
                     'dep/scripts/check-vision.sh') +
                   (Get-ChildItem dep/docker/bin -File | ForEach-Object { "dep/docker/bin/$($_.Name)" })
        foreach ($s in $scripts) {
            if ($s -like '*page2text' -or $s -like '*coder-genai-compat') { continue }   # node, not shell
            $out = & bash -n $s 2>&1
            if ($LASTEXITCODE -ne 0) { throw "$s : $out" }
        }
    }

    Test-Step 'every script with a shebang is executable in git' {
        # MEASURED: all 27 of them were committed 100644. The image never
        # noticed - the Dockerfile chmods what it installs - and neither did
        # Windows, where Git Bash runs a script whatever its mode. On Linux and
        # macOS five steps in this file failed with "bad interpreter:
        # Permission denied" or exit 126, because the checks behind them run
        # coder-persist-env and coder-posh-theme directly.
        #
        # The mode that counts is the one in the git INDEX: a Windows checkout
        # has no other way to carry it, and a new script added there lands as
        # 100644. The fix is `git update-index --chmod=+x <file>`. Files that
        # are sourced rather than run have no shebang and are left out on
        # purpose - coder-keyring-init is one, and the Dockerfile gives it 644.
        # .claude/ holds vendored source projects and prototype/ a throwaway
        # prototype; neither is run from here. check-vision.sh's exec.bit rule
        # skips the same two folders, and the two must keep agreeing.
        if (-not (Get-Command git -CommandType Application -ErrorAction SilentlyContinue)) {
            Write-Host '        (git not on this host)' -ForegroundColor DarkGray
            return
        }
        # safe.directory, quoted so pwsh on Unix does not glob it: a checkout
        # mounted into a container belongs to another uid, and git refuses to
        # read it otherwise. This is a read-only query.
        $rows = & git -c 'safe.directory=*' -C $repo ls-files -s 2>$null
        if ($LASTEXITCODE -ne 0 -or -not $rows) {
            Write-Host '        (not a git checkout - skipped)' -ForegroundColor DarkGray
            return
        }
        $bad = @(foreach ($row in $rows) {
            $meta, $file = "$row" -split "`t", 2
            if (($meta -split ' ')[0] -ne '100644') { continue }
            if ($file -like '.claude/*' -or $file -like 'prototype/*') { continue }
            $full = Join-Path $repo $file
            if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { continue }
            $head = [byte[]]::new(2)
            $fs = [IO.File]::OpenRead($full)
            try { $n = $fs.Read($head, 0, 2) } finally { $fs.Dispose() }
            if ($n -eq 2 -and $head[0] -eq 0x23 -and $head[1] -eq 0x21) { $file }
        })
        if ($bad) {
            throw "committed without the execute bit: $($bad -join ', '). Fix: git update-index --chmod=+x <file>"
        }
    }

    Test-Step 'the splash prints once per session' {
        # One `coder ssh` session sources 10-coder.sh three times. Guarding the
        # banner is the only thing keeping that from being three splashes, and
        # nothing else in the suite would notice if the guard were dropped.
        if (-not (Get-Command bash -CommandType Application -ErrorAction SilentlyContinue)) {
            Write-Host '        (bash not on this host)' -ForegroundColor DarkGray
            return
        }
        $out = & bash ./dep/scripts/check-banner-once.sh 2>&1
        if ($LASTEXITCODE -ne 0) { throw ($out -join '; ') }
        if ("$out" -like 'SKIP:*') { Write-Host "        ($out)" -ForegroundColor DarkGray }
    }

    Test-Step 'the splash renders as valid UTF-8' {
        # GNU tr in the image substitutes bytes, so padding the frame with a
        # box-drawing character emitted lone lead bytes: drawn as U+FFFD, and
        # the colour escape after each one was eaten. BSD tr on a Mac host is
        # multibyte-aware and hid that; the check forces LC_ALL=C to see it.
        if (-not (Get-Command bash -CommandType Application -ErrorAction SilentlyContinue)) {
            Write-Host '        (bash not on this host)' -ForegroundColor DarkGray
            return
        }
        $out = & bash ./dep/scripts/check-banner-render.sh 2>&1
        if ($LASTEXITCODE -ne 0) { throw ($out -join '; ') }
        if ("$out" -like 'SKIP:*') { Write-Host "        ($out)" -ForegroundColor DarkGray }
    }

    Test-Step 'the nvim tool contracts hold' {
        # Cross-checks sysinit.vim's /opt/nodetools paths against the Dockerfile's
        # npm pins, and the committed lazy lockfile against the declared plugin
        # set. Neither coder-verify nor coder-doctor can see this: both run
        # against a built image, and these are source-tree inconsistencies that
        # build perfectly cleanly and fail at a user's first :LspInfo.
        if (-not (Get-Command bash -CommandType Application -ErrorAction SilentlyContinue)) {
            Write-Host '        (bash not on this host)' -ForegroundColor DarkGray
            return
        }
        $out = & bash ./dep/scripts/check-nvim.sh 2>&1
        if ($LASTEXITCODE -ne 0) { throw ($out -join '; ') }
        if ("$out" -like 'SKIP:*') { Write-Host "        ($out)" -ForegroundColor DarkGray }
    }

    Test-Step 'lazygit config paths agree' {
        # LG_CONFIG_FILE names two files and lazygit exits 1 on either of them
        # missing, so the path is a contract between four files nothing else
        # compares: dep/docker/environment, profile.d, the Dockerfile ENV and the
        # entrypoint's install. Edit three of the four and every existing
        # container keeps working while a fresh coder-config volume gets a
        # lazygit that will not start - so it would ship.
        if (-not (Get-Command bash -CommandType Application -ErrorAction SilentlyContinue)) {
            Write-Host '        (bash not on this host)' -ForegroundColor DarkGray
            return
        }
        $out = & bash ./dep/scripts/check-lazygit.sh 2>&1
        if ($LASTEXITCODE -ne 0) { throw ($out -join '; ') }
    }

    Test-Step 'copilot installs at latest and its state directory agrees' {
        # COPILOT_HOME decides whether the sign-in survives `coder clean`, and
        # the install decides whether a rebuild picks up the newest agent: a pin
        # or a missing registry ADD builds perfectly cleanly and ships an old
        # one. Neither coder-verify nor coder-doctor can be the check.
        if (-not (Get-Command bash -CommandType Application -ErrorAction SilentlyContinue)) {
            Write-Host '        (bash not on this host)' -ForegroundColor DarkGray
            return
        }
        $out = & bash ./dep/scripts/check-copilot.sh 2>&1
        if ($LASTEXITCODE -ne 0) { throw ($out -join '; ') }
    }

    Test-Step 'codex installs at latest, its folders are mounted and its credentials listed' {
        # A pin, a missing registry ADD or a mount missing from one of the four
        # lists all build perfectly cleanly, so neither coder-verify nor
        # coder-doctor can be the check.
        if (-not (Get-Command bash -CommandType Application -ErrorAction SilentlyContinue)) {
            Write-Host '        (bash not on this host)' -ForegroundColor DarkGray
            return
        }
        $out = & bash ./dep/scripts/check-codex.sh 2>&1
        if ($LASTEXITCODE -ne 0) { throw ($out -join '; ') }
    }

    Test-Step 'Invoke-CoderBuild hands -CodexVersion to docker build through build.ps1 and without it' {
        # A version dropped from the splat or sent under the wrong name still builds, at latest.
        $m = Get-Module posh-codeWrapper
        $bare = New-ScratchDir
        try {
            Set-Content -LiteralPath (Join-Path $bare 'Dockerfile') -Value ''
            # A closure over the list: inside build.ps1 the mock's $script: is build.ps1's own scope.
            $sink = [Collections.Generic.List[string]]::new()
            $builds = & $m {
                param($Repo, $Bare, $Sink)
                Set-Item -Path Function:script:docker -Value {
                    Set-Variable -Name LASTEXITCODE -Value 0 -Scope Global
                    if ($args[0] -eq 'build') { $Sink.Add((@($args) -join ' ')) }
                }.GetNewClosure()
                try {
                    foreach ($root in $Repo, $Bare) {
                        Invoke-CoderBuild -Root $root -AgentHarness 1 -SkipSmokeTest -CodexVersion 9.8.7 *> $null
                        Invoke-CoderBuild -Root $root -AgentHarness 1 -SkipSmokeTest *> $null
                    }
                    , $Sink.ToArray()
                } finally {
                    Remove-Item Function:script:docker -ErrorAction SilentlyContinue
                }
            } $repo $bare $sink
            if ($builds.Count -ne 4) { throw "expected 4 docker builds, got $($builds.Count): $($builds -join ' || ')" }
            foreach ($i in 0, 2) {
                $arm = @('build.ps1', 'plain docker build')[$i / 2]
                if ($builds[$i] -notmatch '--build-arg CODEX_VERSION=9\.8\.7( |$)') { throw "$arm did not pass CODEX_VERSION=9.8.7: $($builds[$i])" }
                if ($builds[$i + 1] -match 'CODEX_VERSION') { throw "$arm passed a CODEX_VERSION without -CodexVersion: $($builds[$i + 1])" }
            }
        } finally {
            Remove-Item -LiteralPath $bare -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    Test-Step 'antigravity installs at latest, its checksum and state path agree' {
        # The channel serves only its newest build and names it in a manifest
        # the stage ADDs, so a pin or a missing ADD builds perfectly cleanly and
        # ships an old agent. The checksum is read out of that manifest and is
        # the only one in the Dockerfile, so it reads as an outlier to be tidied
        # away. ~/.gemini is not movable by any environment variable, so the
        # wrappers' bind mount is the only thing deciding whether the sign-in
        # survives `coder clean`. All three fail by building perfectly cleanly,
        # so neither coder-verify nor coder-doctor can be the check.
        if (-not (Get-Command bash -CommandType Application -ErrorAction SilentlyContinue)) {
            Write-Host '        (bash not on this host)' -ForegroundColor DarkGray
            return
        }
        $out = & bash ./dep/scripts/check-antigravity.sh 2>&1
        if ($LASTEXITCODE -ne 0) { throw ($out -join '; ') }
    }

    Test-Step 'the termide wiring holds' {
        # The check that earns the script is the top-level-key one: a key above
        # the first [section] in termide's config.toml is IGNORED at 0.35.0,
        # and termide's own theme documentation demonstrates exactly that
        # broken form - so it is a regression someone will reintroduce from
        # upstream docs. The config would still parse, still validate through
        # termide's own loader, still install, and do nothing. No TOML parser
        # catches that, and neither coder-verify nor coder-doctor can: both run
        # against a built image and this builds perfectly cleanly.
        if (-not (Get-Command bash -CommandType Application -ErrorAction SilentlyContinue)) {
            Write-Host '        (bash not on this host)' -ForegroundColor DarkGray
            return
        }
        $out = & bash ./dep/scripts/check-termide.sh 2>&1
        if ($LASTEXITCODE -ne 0) { throw ($out -join '; ') }
        if ("$out" -like 'SKIP:*') { Write-Host "        ($out)" -ForegroundColor DarkGray }
    }

    Test-Step 'the menu command is wired up' {
        # `menu` is one symlink and nothing else - which is the reason it is not
        # called `help`. MEASURED: `help` is a bash BUILTIN and a PowerShell
        # FUNCTION, both of which outrank a file on PATH, so that name needs a
        # wrapper in each shell and a profile.d wrapper still never reaches
        # `ssh host 'help'`. The cost of the simpler design is that dropping
        # the symlink breaks nothing anywhere else - coder-menu is still on
        # PATH under its long name - so the only symptom is that the command
        # the splash tells every user to type does not exist. This also pins
        # the command table against the Dockerfile and the banner's hints, the
        # two lists it can drift from.
        if (-not (Get-Command bash -CommandType Application -ErrorAction SilentlyContinue)) {
            Write-Host '        (bash not on this host - covered by the image build)' -ForegroundColor DarkGray
            return
        }
        $out = & bash ./dep/scripts/check-menu.sh 2>&1
        if ($LASTEXITCODE -ne 0) { throw ($out -join '; ') }
        if ("$out" -like 'SKIP:*') { Write-Host "        ($out)" -ForegroundColor DarkGray }
    }

    Test-Step 'the git personal access token reaches git and lazygit' {
        # GIT_PERSONAL_ACCESS_TOKEN has the same shape of failure as the
        # provider variables - a token that reaches the container and not the
        # SESSION leaves lazygit asking for a password over `coder ssh` while
        # `coder exec` pushes fine - plus one of its own: a credential
        # helper that is not wired into ~/.gitconfig, or is wired per-repo,
        # makes every https remote prompt. Neither is visible from the variable.
        if (-not (Get-Command bash -CommandType Application -ErrorAction SilentlyContinue)) {
            Write-Host '        (bash not on this host - covered by the image build)' -ForegroundColor DarkGray
            return
        }
        $out = & bash ./dep/scripts/check-git-pat.sh 2>&1
        if ($LASTEXITCODE -ne 0) { throw ($out -join '; ') }
        if ("$out" -like '*SKIP:*') { Write-Host "        ($out)" -ForegroundColor DarkGray }
    }

    Test-Step 'the provider environment reaches an ssh session' {
        # The container HAD its gateway URL - .env set it and `docker run --env`
        # passed it - and the ssh session did not, because the entrypoint
        # persisted CODER_WORKDIR and CODER_POSH_THEME to /etc/environment and
        # nothing else. An agent that resolved an {env:} placeholder to ""
        # threw ERR_INVALID_URL on "" + "/chat/completions" before a packet
        # left the container, while the wrapper - which goes through `docker
        # exec`, and so inherits the container environment - kept working.
        if (-not (Get-Command bash -CommandType Application -ErrorAction SilentlyContinue)) {
            Write-Host '        (bash not on this host - covered by the image build)' -ForegroundColor DarkGray
            return
        }
        $out = & bash ./dep/scripts/check-provider-env.sh 2>&1
        if ($LASTEXITCODE -ne 0) { throw ($out -join '; ') }
        if ("$out" -like '*SKIP:*') { Write-Host "        ($out)" -ForegroundColor DarkGray }
    }

    Test-Step 'the endpoint lists render into Codex overrides, and the codex launcher passes them with keys and the CA' {
        # A slot that answers POST /responses goes direct; a 404 or 405, or the
        # genai slot, goes through the loopback translator with a route in
        # codex.json. Keys appear only as env_key names - driven against stub
        # servers. The same script then runs the launcher against a stub Codex.
        if (-not (Get-Command bash -CommandType Application -ErrorAction SilentlyContinue)) {
            Write-Host '        (bash not on this host - covered by the image build)' -ForegroundColor DarkGray
            return
        }
        $out = & bash ./dep/scripts/check-codex-render.sh 2>&1
        if ($LASTEXITCODE -ne 0) { throw ($out -join '; ') }
    }

    Test-Step 'the launcher environment exports keys, spares loopback and starts the shim once' {
        if (-not (Get-Command bash -CommandType Application -ErrorAction SilentlyContinue)) {
            Write-Host '        (bash not on this host - covered by the image build)' -ForegroundColor DarkGray
            return
        }
        $out = & bash ./dep/scripts/check-llm-env.sh 2>&1
        if ($LASTEXITCODE -ne 0) { throw ($out -join '; ') }
    }

    Test-Step 'the gateway probe judges each Responses case alone and never passes an unreached gateway' {
        if (-not (Get-Command bash -CommandType Application -ErrorAction SilentlyContinue)) {
            Write-Host '        (bash not on this host - covered by the image build)' -ForegroundColor DarkGray
            return
        }
        $out = & bash ./dep/scripts/check-gateway-probe.sh 2>&1
        if ($LASTEXITCODE -ne 0) { throw ($out -join '; ') }
    }

    Test-Step 'the prompt theme resolver picks, falls back and switches off' {
        # coder-posh-theme is the single contract behind BOTH prompts, and every
        # one of its interesting cases is pure string handling - no image needed.
        # A throwaway theme directory stands in for /opt/oh-my-posh/themes.
        if (-not (Get-Command bash -CommandType Application -ErrorAction SilentlyContinue)) {
            Write-Host '        (bash not on this host - covered by the image build)' -ForegroundColor DarkGray
            return
        }
        $dir = Join-Path ([IO.Path]::GetTempPath()) "coder-themes-$([guid]::NewGuid())"
        New-Item -ItemType Directory -Path $dir | Out-Null
        try {
            foreach ($t in 'powerline', 'tokyo') {
                '{}' | Set-Content -LiteralPath (Join-Path $dir "$t.omp.json") -NoNewline
            }
            # '' is the case docker-compose actually sends when the user never set
            # the variable, and it must mean "default", not "off".
            $resolves = @{
                ''               = 'powerline.omp.json'
                'tokyo'          = 'tokyo.omp.json'
                'tokyo.omp.json' = 'tokyo.omp.json'
                'no-such-theme'  = 'powerline.omp.json'
            }
            foreach ($theme in $resolves.Keys) {
                $out = & bash -c "POSH_THEMES_PATH='$dir' CODER_POSH_THEME='$theme' ./dep/docker/bin/coder-posh-theme 2>/dev/null"
                if ($LASTEXITCODE -ne 0) { throw "'$theme' exited $LASTEXITCODE" }
                if ("$out" -notlike "*$($resolves[$theme])") {
                    throw "'$theme' resolved to '$out', expected *$($resolves[$theme])"
                }
            }
            foreach ($off in 'off', 'none', 'disabled', '0') {
                $out = & bash -c "POSH_THEMES_PATH='$dir' CODER_POSH_THEME='$off' ./dep/docker/bin/coder-posh-theme 2>/dev/null"
                if ($LASTEXITCODE -eq 0) { throw "'$off' should disable the prompt" }
                # Stdout is eval'd by profile.d, so it has to be EMPTY here.
                if ("$out") { throw "'$off' printed '$out' on stdout" }
            }
        }
        finally { Remove-Item -LiteralPath $dir -Recurse -Force }
    }

    Test-Step 'JSON configs are valid' {
        foreach ($j in @('dep/docker/antigravity/settings.json') +
                       (Get-ChildItem dep/docker/llm/providers -Filter *.json |
                        ForEach-Object { "dep/docker/llm/providers/$($_.Name)" })) {
            $null = Get-Content $j -Raw | ConvertFrom-Json
        }
    }

    Test-Step 'the fontconfig rules are well-formed XML' {
        # Worth its own step because fontconfig reports a malformed local.conf
        # at RUNTIME and then carries on with default fonts, so the first sign
        # of trouble is a Chromium render in tofu. A double hyphen inside an XML
        # comment is the easy way to write this file wrong - it is a hard parse
        # error, and the word "nerd-font" or a `--flag` in prose is all it takes.
        [xml]$null = Get-Content dep/docker/fonts/local.conf -Raw
    }

    Test-Step 'the genai compat shim keeps its wire contract' {
        # The shim is a real HTTP server, so the check spawns it against a
        # stand-in upstream and asserts on bytes in both directions: one
        # flattened user turn with the tools as text, and a reply in the
        # ENCODING the caller asked for. A tool-bearing turn is buffered
        # upstream; handing that JSON back to a caller that asked for a stream
        # is a blank turn, because an OpenAI SDK parses it as SSE.
        & node --check dep/docker/bin/coder-genai-compat
        if ($LASTEXITCODE -ne 0) { throw 'coder-genai-compat does not parse' }
        $out = & node ./dep/scripts/check-genai-compat.mjs 2>&1
        if ($LASTEXITCODE -ne 0) { throw ($out -join '; ') }

        # The Responses route (Codex) is checked the same way: a Chat-only
        # stand-in records what the shim sends, and the reply is read back as
        # the Responses object or event stream Codex expects.
        $out = & node ./dep/scripts/check-genai-responses.mjs 2>&1
        if ($LASTEXITCODE -ne 0) { throw ($out -join '; ') }

        # The live half runs in the container step below, where Codex
        # is installed. Parse it here so a typo in it is not discovered only
        # by a host that happens to have Docker.
        & node --check ./dep/scripts/check-genai-live.mjs
        if ($LASTEXITCODE -ne 0) { throw 'check-genai-live.mjs does not parse' }

        # The gateway probe drives the shim against a real gateway with a key;
        # here it only proves its own classifier against a stand-in.
        $out = & node ./dep/scripts/probe-codex-gateway.mjs --self-test 2>&1
        if ($LASTEXITCODE -ne 0) { throw ($out -join '; ') }
    }

    Test-Step 'the workspace MCP server speaks MCP, edits files and stays inside its root' {
        # Codex's read_document, render_pages, write_file and edit_file. The
        # document readers and poppler live in the image, so a host run SKIPs
        # those cases; the container step runs them all with --require-all.
        & node --check dep/docker/bin/coder-workspace-mcp
        if ($LASTEXITCODE -ne 0) { throw 'coder-workspace-mcp does not parse' }
        $out = & node ./dep/scripts/check-workspace-mcp.mjs 2>&1
        if ($LASTEXITCODE -ne 0) { throw ($out -join '; ') }
        if ("$out" -like '*SKIP:*') { Write-Host "        ($(("$out" -split 'SKIP: ')[1] -replace 'workspace-mcp:.*$', ''))" -ForegroundColor DarkGray }
    }

    Test-Step 'the old brand and the old agent are fully gone' {
        # Operational references only. Prose that EXPLAINS the migration is
        # meant to survive. What must not survive is the old name and the
        # Anthropic key.
        #
        # 'anthropic' on its own is deliberately NOT matched: it appears in the
        # Dockerfile's package name for the cld install, which is a dependency
        # the image chose, not a leftover.
        #
        # This file excludes itself; the patterns below would otherwise match.
        $patterns = 'clavis', 'ANTHROPIC_API_KEY'
        $hits = Get-ChildItem -Recurse -File |
            Where-Object {
                $_.FullName -notmatch 'continue-proof|[\\/]\.git[\\/]|[\\/]docs[\\/]' -and
                $_.Name -ne 'test.ps1'
            } |
            Select-String -Pattern $patterns -SimpleMatch
        if ($hits) {
            throw ($hits | ForEach-Object { "$($_.Filename):$($_.LineNumber) '$($_.Matches[0].Value)'" }) -join '; '
        }
    }

    Test-Step 'every Dockerfile COPY source exists' {
        # MEASURED: moving docker/ to dep/docker/ broke all seventeen of these
        # at once, and nothing short of a full image build said so. A COPY
        # source is a path in the build context, so checking one needs no
        # Docker. The installed copy is held to the same list further down.
        $sources = @(Get-DockerfileCopySource -Dockerfile (Join-Path $repo 'Dockerfile'))
        if ($sources.Count -lt 10) {
            throw "found only $($sources.Count) COPY sources - suspect the parser before the Dockerfile"
        }
        $missing = @($sources | Where-Object { -not (Test-Path -LiteralPath (Join-Path $repo $_)) })
        if ($missing) { throw "not in the build context: $($missing -join ', ')" }
        if ($sources -notcontains 'vision/') {
            throw 'the Dockerfile no longer COPYs vision/ from the build context, so this check and the installed-copy check no longer cover it'
        }
    }

    Test-Step 'the healthcheck reports in time for the wrappers' {
        # The wrappers wait on docker's health status, so how fast the image
        # reports it is a contract between the two. Without --start-interval the
        # first probe is a whole --interval away, which is the hole the old 60s
        # wait fell into; and --start-period has to outlast a first boot, or a
        # container still preparing its volumes is called unhealthy and every
        # wait ends early.
        $hc = @((Get-Content (Join-Path $repo 'Dockerfile')) | Where-Object { $_ -match '^HEALTHCHECK\s' })
        if ($hc.Count -ne 1) { throw "expected one HEALTHCHECK line, found $($hc.Count)" }
        if ($hc[0] -notmatch '--start-interval=(\d+)s') { throw "no --start-interval in: $($hc[0])" }
        if ([int]$Matches[1] -gt 5) { throw "--start-interval=$($Matches[1])s is too coarse to be seen as soon as sshd binds" }
        if ($hc[0] -notmatch '--start-period=(\d+)s') { throw "no --start-period in: $($hc[0])" }
        if ([int]$Matches[1] -lt 120) { throw "--start-period=$($Matches[1])s is shorter than a measured first boot" }
    }

    Test-Step 'install-windows.ps1 stages a self-contained module' {
        # "Self-contained" is the whole contract: `coder rebuild` from an
        # installed copy has no checkout to fall back on, so a COPY source the
        # payload list forgot is a build that fails on someone else's machine.
        $tmp = New-ScratchDir
        try {
            $dest  = Join-Path $tmp 'Modules'
            $local = Join-Path $tmp 'LocalApp'
            Invoke-ScratchInstall -Destination $dest -LocalAppData $local

            $ver  = (Import-PowerShellDataFile $manifest).ModuleVersion
            $root = Join-Path $dest "posh-codeWrapper/$ver"
            $null = Test-ModuleManifest (Join-Path $root 'posh-codeWrapper.psd1')

            foreach ($f in 'posh-codeWrapper.psm1', 'posh-codeWrapper.format.ps1xml', 'Dockerfile', '.dockerignore',
                           '.env.example', '.coder-install.json', 'dep/scripts/build.ps1') {
                if (-not (Test-Path -LiteralPath (Join-Path $root $f))) { throw "the install has no $f" }
            }
            $missing = @(Get-DockerfileCopySource -Dockerfile (Join-Path $root 'Dockerfile') |
                         Where-Object { -not (Test-Path -LiteralPath (Join-Path $root $_)) })
            if ($missing) { throw "the installed build context lacks: $($missing -join ', ')" }

            foreach ($f in 'package.json', 'pnpm-lock.yaml', 'pnpm-workspace.yaml', '.npmrc', 'bin/vision') {
                if (-not (Test-Path -LiteralPath (Join-Path $root "vision/$f"))) { throw "the install has no vision/$f" }
            }
            if (Get-Command git -CommandType Application -ErrorAction SilentlyContinue) {
                $tracked = @(& git -c 'safe.directory=*' -C $repo ls-files vision 2>$null)
                if ($LASTEXITCODE -eq 0) {
                    $lost = @($tracked | Where-Object { (Test-Path -LiteralPath (Join-Path $repo $_)) -and
                                                       -not (Test-Path -LiteralPath (Join-Path $root $_)) })
                    if ($lost) { throw "the install lacks $($lost -join ', '), which the checkout tracks" }
                }
            }
            $leaks = @(Get-VisionBuildOutput -Folder (Join-Path $root 'vision'))
            if ($leaks) { throw "the install carries Vision build output: $($leaks -join ', ')" }

            # The install above is of this checkout, which may hold none. A copy that holds every kind
            # of build output, at the root and deeper, shows the skip working; the same listing of the
            # source shows the check sees each kind.
            $seeded = Join-Path $tmp 'seeded'
            New-SeededVisionCheckout -Folder $seeded
            $planted = @(Get-VisionBuildOutput -Folder (Join-Path $seeded 'vision') | ForEach-Object { Split-Path $_ -Leaf })
            foreach ($n in $visionBuildDirs) {
                if ($planted -notcontains $n) { throw "Get-VisionBuildOutput does not see a $n directory that the seeded checkout holds" }
            }
            $seededDest = Join-Path $tmp 'SeededModules'
            Invoke-ScratchInstall -Installer (Join-Path $seeded 'install-windows.ps1') -Destination $seededDest `
                -LocalAppData (Join-Path $tmp 'SeededLocalApp')
            $vroot = Join-Path $seededDest "posh-codeWrapper/$ver/vision"
            $got = @(Get-ChildItem -LiteralPath $vroot -Recurse -Force -File |
                     ForEach-Object { [IO.Path]::GetRelativePath($vroot, $_.FullName) -replace '\\', '/' } | Sort-Object)
            $want = @('.npmrc', 'apps/server/src/main.ts', 'apps/web/src/distribution.ts', 'bin/vision', 'package.json')
            if (($got -join '|') -ne ($want -join '|')) {
                throw "a checkout holding build output installed vision/ as: $($got -join ', '), expected only its sources"
            }

            $ignored = @(Get-Content -LiteralPath (Join-Path $repo '.dockerignore'))
            foreach ($n in $visionBuildDirs) {
                if ($ignored -notcontains "**/$n/") {
                    throw ".dockerignore does not exclude **/$n/, so a build from a checkout would send it to the daemon"
                }
            }

            # Dev-only files stay behind, and secrets never enter the module
            # folder - that is what the per-user .env is for.
            foreach ($f in '.env', 'PSScriptAnalyzerSettings.psd1', 'install-windows.ps1', 'install-macos.sh',
                           'install-linux.sh', 'dep/scripts/test.ps1', 'dep/windows', 'dep/macos', 'dep/linux') {
                if (Test-Path -LiteralPath (Join-Path $root $f)) { throw "the install carries $f" }
            }

            # Seeded from the checkout's .env when there is one, else the
            # example. Compared by hash, so no value is ever printed.
            $seed = Join-Path $local 'Coder/.env'
            if (-not (Test-Path -LiteralPath $seed)) { throw "no .env was seeded at $seed" }
            $from = if (Test-Path -LiteralPath (Join-Path $repo '.env')) { '.env' } else { '.env.example' }
            if ((Get-FileHash -LiteralPath $seed).Hash -ne (Get-FileHash -LiteralPath (Join-Path $repo $from)).Hash) {
                throw "the seeded .env is not a copy of $from"
            }

            # The second run is the upgrade path: the user's edits survive, and
            # a version that would shadow this one on autoload is gone.
            Set-Content -LiteralPath $seed -Value 'CODER_PROVIDER=edited-by-test'
            $stale = Join-Path $dest 'posh-codeWrapper/0.0.1'
            $null = New-Item -ItemType Directory -Force -Path $stale
            Set-Content -LiteralPath (Join-Path $stale 'posh-codeWrapper.psd1') -Value '@{}'
            Invoke-ScratchInstall -Destination $dest -LocalAppData $local

            if ((Get-Content -LiteralPath $seed -Raw) -notmatch 'edited-by-test') {
                throw 'a second install overwrote the per-user .env'
            }
            if (Test-Path -LiteralPath $stale) { throw 'a second install left another version behind' }
            if (-not (Test-Path -LiteralPath (Join-Path $root 'posh-codeWrapper.psd1'))) {
                throw 'a second install lost the current version'
            }
            $left = @(Get-ChildItem -LiteralPath (Join-Path $dest 'posh-codeWrapper') -Directory -Force |
                      Where-Object { $_.Name -like '.staging-*' -or $_.Name -like '.old-*' })
            if ($left) { throw "the swap left $($left.Name -join ', ') behind" }
        } finally {
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    Test-Step 'each layout finds its own build root and .env' {
        # The module finds its build context in two shapes - beside itself when
        # installed, three levels up from dep/windows/posh-codeWrapper/ in a
        # checkout - and reads a different .env in each. Asked from a folder
        # that is neither, so the cwd walk cannot answer for it.
        $tmp = New-ScratchDir
        try {
            $dest  = Join-Path $tmp 'Modules'
            $local = Join-Path $tmp 'LocalApp'
            Invoke-ScratchInstall -Destination $dest -LocalAppData $local
            $ver       = (Import-PowerShellDataFile $manifest).ModuleVersion
            $installed = Join-Path $dest "posh-codeWrapper/$ver"
            $neutral   = (New-Item -ItemType Directory -Force -Path (Join-Path $tmp 'elsewhere')).FullName

            $probe = {
                param($Psd1, $Cwd)
                $env:CODER_NO_SPLASH = '1'
                $env:CODER_REPO = $null
                Set-Location -LiteralPath $Cwd
                $m = Import-Module $Psd1 -Force -PassThru
                [pscustomobject]@{
                    Root   = & $m { Resolve-CoderBuildRoot }
                    DotEnv = & $m { Get-CoderDotEnvPath }
                    State  = & $m { $script:StateDir }
                }
            }
            $norm = { param($p) [IO.Path]::GetFullPath("$p").TrimEnd('\', '/') }
            $saved = $env:LOCALAPPDATA
            try {
                $env:LOCALAPPDATA = $local
                $pwsh = (Get-Process -Id $PID).Path
                $inst = & $pwsh -NoProfile -NonInteractive -Command $probe -args (Join-Path $installed 'posh-codeWrapper.psd1'), $neutral
                $chk  = & $pwsh -NoProfile -NonInteractive -Command $probe -args $manifest, $neutral
            } finally {
                $env:LOCALAPPDATA = $saved
            }

            # install-windows.ps1 seeds the .env at the same place the module reads it.
            $stateDir = & $norm (Join-Path $local 'Coder')
            if ((& $norm $inst.State) -ne $stateDir) {
                throw "the module's state dir is $($inst.State), but install-windows.ps1 seeds $stateDir"
            }
            if ((& $norm $inst.Root) -ne (& $norm $installed)) {
                throw "the installed copy resolved its build root to $($inst.Root)"
            }
            if ((& $norm $inst.DotEnv) -ne (& $norm (Join-Path $stateDir '.env'))) {
                throw "the installed copy reads $($inst.DotEnv) instead of the per-user .env"
            }
            if ((& $norm $chk.Root) -ne (& $norm $repo)) {
                throw "the checkout resolved its build root to $($chk.Root)"
            }
            if ((& $norm $chk.DotEnv) -ne (& $norm (Join-Path $repo '.env'))) {
                throw "the checkout reads $($chk.DotEnv) instead of its own .env"
            }
        } finally {
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    Test-Step 'the macOS host side holds its contracts' {
        # dep/macos/bin/coder is a bash PORT of this module, so the lists the
        # two must agree on - PassThroughVars, SharedVolumes, the command set -
        # live in two languages, and check-macos-host.sh compares them. It also
        # runs install-macos.sh against a scratch HOME the way the step above
        # runs install-windows.ps1. Skipped on Windows: it drives /bin/bash and
        # the macOS userland (shasum, zsh), which Git Bash only half provides.
        if ($IsWindows -or -not (Get-Command bash -CommandType Application -ErrorAction SilentlyContinue)) {
            Write-Host '        (not a macOS or Linux host - run it on one)' -ForegroundColor DarkGray
            return
        }
        $out = & bash ./dep/scripts/check-macos-host.sh 2>&1
        if ($LASTEXITCODE -ne 0) { throw ($out -join '; ') }
    }

    Test-Step 'the Linux host side holds its contracts' {
        # dep/linux/bin/coder is the macOS driver's twin and holds the same
        # contract with this module; check-linux-host.sh compares them and runs
        # install-linux.sh against a scratch HOME. The driver is kept bash-3.2
        # clean, so this runs on a Mac as well as on Linux. Skipped on Windows
        # for the reason the macOS step gives.
        if ($IsWindows -or -not (Get-Command bash -CommandType Application -ErrorAction SilentlyContinue)) {
            Write-Host '        (not a macOS or Linux host - run it on one)' -ForegroundColor DarkGray
            return
        }
        $out = & bash ./dep/scripts/check-linux-host.sh 2>&1
        if ($LASTEXITCODE -ne 0) { throw ($out -join '; ') }
    }

    Test-Step 'the Vision local checks hold' {
        # The gate until hosted CI exists: Vision list drift across the wrappers and compose, the
        # loopback-only publish, the term rules, exec bits and, through check-vision.mjs when node is
        # on PATH, the workspace graph and import boundaries. --self-test builds its fixtures in a
        # scratch git repository, so neither call writes into the checkout. Skipped on Windows for the
        # reason the macOS step gives.
        if ($IsWindows -or -not (Get-Command bash -CommandType Application -ErrorAction SilentlyContinue)) {
            Write-Host '        (not a macOS or Linux host - run it on one)' -ForegroundColor DarkGray
            return
        }
        $out = & bash ./dep/scripts/check-vision.sh 2>&1
        if ($LASTEXITCODE -ne 0) { throw (($out | Where-Object { $_ -notmatch '^\s+ok\s' }) -join '; ') }
        $out = & bash ./dep/scripts/check-vision.sh --self-test 2>&1
        if ($LASTEXITCODE -ne 0) { throw (($out | Where-Object { $_ -notmatch '^\s+ok\s' }) -join '; ') }
    }

    if ($StaticOnly) { return }

    Write-Host "`ncontainer" -ForegroundColor Cyan
    $docker = Get-Command docker -ErrorAction SilentlyContinue
    if (-not $docker) {
        Write-Host '  SKIP  docker not available on this host' -ForegroundColor Yellow
        return
    }

    if ($Build) {
        Test-Step 'image builds' {
            & "$PSScriptRoot/build.ps1" -Tag $Tag -AgentHarness 4 -SkipSmokeTest
            if ($LASTEXITCODE -ne 0) { throw 'build failed' }
        }
    }

    # The level the image under test was built with. An unlabelled image predates
    # CODER_AGENT_HARNESS and shipped every agent.
    $labels  = docker image inspect --format '{{json .Config.Labels}}' $Tag 2>$null | ConvertFrom-Json
    $label   = if ($labels) { $labels.PSObject.Properties['coder.harness'] } else { $null }
    $harness = if ($label -and $label.Value) { [int]$label.Value } else { 4 }
    $scratch = Join-Path ([IO.Path]::GetTempPath()) "coder-test-$PID"

    Test-Step 'coder-doctor passes in a login shell' {
        # Through the ENTRYPOINT: it renders the agents' config, which
        # coder-doctor checks. Its default
        # branch drops to coder and uses a login shell, so /etc/profile.d still
        # applies - that is the propagation path we want under test.
        docker run --rm $Tag coder-doctor
        if ($LASTEXITCODE -ne 0) { throw 'coder-doctor reported failures' }
    }

    # A docker run with a deadline, shared by the live genai check and the Codex round trips.
    # stdout and stderr stay apart on purpose. Codex narrates its own tool calls
    # on stderr, token included, so a merged stream finds the token after turn
    # one and never checks that the second translation leg (tool output back to
    # the model, then its reply) produced the right answer. The entrypoint's
    # boot lines precede the reply on stdout, hence the last line, not "contains".
    $codexTimeoutSec = 300

    function Invoke-ContainerRun {
        param([string[]]$Argument, [string]$Container, [int]$TimeoutSec = $codexTimeoutSec)
        $psi = [Diagnostics.ProcessStartInfo]::new($docker.Source)
        foreach ($a in $Argument) { $psi.ArgumentList.Add($a) }
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError  = $true
        $psi.UseShellExecute        = $false
        $proc = [Diagnostics.Process]::Start($psi)
        $stdout = $proc.StandardOutput.ReadToEndAsync()
        $stderr = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
            # Killing the client leaves the container running.
            docker kill $Container 2>&1 | Out-Null
            try { $proc.Kill() } catch { Write-Verbose "client already gone: $_" }
            throw "the container run did not finish within $TimeoutSec s"
        }
        $proc.WaitForExit()
        [pscustomobject]@{ ExitCode = $proc.ExitCode; Stdout = $stdout.Result; Stderr = $stderr.Result }
    }

    Test-Step 'a genai turn through Codex answers and STOPS' {
        # The static checks assert the bytes the shim emits. This asserts what
        # the user gets, against the real binary, because its parser is
        # not ours and "the bytes look right" is exactly what was believed
        # while every session came back empty.
        #
        # Codex is installed inside the image and nowhere else, so the
        # check skips on the host and does its live half here, through the
        # repo's renderer, launcher and shim. The repo is mounted read-only;
        # the gateway is a stand-in inside the container, so this needs no key
        # and never leaves the container.
        #
        # The check bounds each turn itself; the deadline here only keeps a
        # wedged container from hanging the suite if the check cannot.
        $container = "coder-test-genai-live-$([guid]::NewGuid().ToString('N').Substring(0, 12))"
        $result = Invoke-ContainerRun -Container $container -TimeoutSec 600 -Argument @(
            'run', '--rm', '--name', $container, '--user', 'coder',
            '-v', "${repo}:/repo:ro", '--entrypoint', 'bash', $Tag,
            '-lc', 'node /repo/dep/scripts/check-genai-live.mjs')
        $out = "$($result.Stdout)$($result.Stderr)"
        if ($result.ExitCode -ne 0) { throw ($out.Trim() -replace '\r?\n', '; ') }
        if ($out -match 'SKIP') { throw "Codex was not installed in the image: $out" }
    }

    Test-Step 'the workspace MCP server reads docx, xlsx, pptx and PDF in the image' {
        # The image has every document library and poppler, so nothing may SKIP.
        $out = docker run --rm --user coder -v "${repo}:/repo:ro" --entrypoint bash $Tag `
            -lc 'cd /tmp && node /repo/dep/scripts/check-workspace-mcp.mjs --require-all' 2>&1
        if ($LASTEXITCODE -ne 0) { throw ($out -join '; ') }
    }

    Test-Step 'pwsh and its shared modules are present' {
        docker run --rm --entrypoint bash --user coder $Tag -lc `
            'pwsh -NoLogo -NoProfile -c "if (-not (Get-Module -ListAvailable PSScriptAnalyzer)) { exit 1 }"'
        if ($LASTEXITCODE -ne 0) { throw 'pwsh missing or PSScriptAnalyzer not installed' }
    }

    Test-Step 'the bash prompt is oh-my-posh in an interactive login shell' {
        # -lic, because profile.d installs the prompt for INTERACTIVE shells only:
        # a plain `bash -lc` would pass while the thing a user actually sees was
        # broken. And the observable is PROMPT_COMMAND, NOT PS1 - oh-my-posh
        # rewrites PS1 from inside its hook, and the hook only fires when a prompt
        # is about to be DRAWN, which never happens in a `bash -c`. Asserting on
        # PS1 here fails against a perfectly working image.
        $out = docker run --rm -e CODER_NO_BANNER=1 `
                 --entrypoint bash --user coder $Tag `
                 -lic 'echo "hook=$PROMPT_COMMAND cfg=$POSH_CONFIG"' 2>&1
        if ("$out" -notmatch '_omp_hook') { throw "prompt hook not installed: $out" }
        if ("$out" -notmatch 'powerline\.omp\.json') { throw "wrong default theme: $out" }

        # The other half of the same guarantee: a non-interactive shell must come
        # away with NOTHING, or `ssh host cmd` and scp get corrupted output.
        $out = docker run --rm --entrypoint bash --user coder $Tag `
                 -lc 'echo "hook=[$PROMPT_COMMAND]"' 2>&1
        if ("$out" -match '_omp_hook') { throw "prompt leaked into a non-interactive shell: $out" }
    }

    Test-Step 'menu resolves in every session type' {
        # The half no static check can reach: what a SHELL resolves. Three
        # session types, because they have three different PATHs and `menu` is
        # nothing but a file on it. The third is the one the old `help` design
        # could never have passed: `ssh host 'cmd'` and a bare `docker exec`
        # source no profile, so a shell-function wrapper would not exist there.
        #
        # CODER_NO_BANNER is set deliberately and the splash is expected ANYWAY:
        # coder-menu strips that variable, because it suppresses the AUTOMATIC
        # splash and not one asked for by name.
        $out = docker run --rm -e CODER_NO_BANNER=1 `
                 --entrypoint bash --user coder $Tag `
                 -lc 'command -v menu; menu --plain 2>&1 | head -40' 2>&1
        if ("$out" -notmatch '/usr/local/bin/menu') { throw "menu is not on PATH in a login shell: $out" }
        if ("$out" -notmatch 'P O W E R') { throw "menu did not print the splash: $out" }

        # No login shell, no profile.d - the case a shell wrapper cannot reach.
        $out = docker run --rm --entrypoint bash --user coder $Tag `
                 -c 'menu --commands --plain' 2>&1
        if ("$out" -notmatch 'coder-doctor') { throw "menu failed in a non-login shell: $out" }

        # pwsh, where `menu` is an ordinary application and needs no profile.
        $out = docker run --rm --entrypoint bash --user coder $Tag `
                 -lc 'pwsh -NoLogo -NoProfile -c "(menu --commands --plain) -match \"coder-doctor\" | Select-Object -First 1"' 2>&1
        if ("$out" -notmatch 'coder-doctor') { throw "menu did not run from pwsh: $out" }

        # And the name deliberately NOT taken: bash's own help must still work.
        $out = docker run --rm --entrypoint bash --user coder $Tag `
                 -lc 'help read' 2>&1
        if ("$out" -notmatch 'read \[-ers\]') { throw "bash's builtin help was shadowed: $out" }
    }

    Test-Step 'CODER_POSH_THEME selects a theme and switches the prompt off' {
        # Through the ENTRYPOINT, which is what copies the variable into
        # /etc/environment - without that step a `docker run -e` never reaches an
        # sshd session, and this is the check that would notice.
        $out = docker run --rm -e CODER_POSH_THEME=tokyo `
                 $Tag bash -lc 'grep "^CODER_POSH_THEME=" /etc/environment; coder-posh-theme' 2>&1
        if ("$out" -notmatch 'tokyo\.omp\.json') { throw "theme not selected: $out" }

        $out = docker run --rm -e CODER_NO_BANNER=1 -e CODER_POSH_THEME=off `
                 --entrypoint bash --user coder $Tag -lic 'echo "hook=[$PROMPT_COMMAND]"' 2>&1
        if ("$out" -match '_omp_hook') { throw "CODER_POSH_THEME=off did not disable the prompt: $out" }
    }

    Test-Step 'the provider environment lands in /etc/environment' {
        # The container half of dep/scripts/check-provider-env.sh, and the same
        # shape as the CODER_POSH_THEME step above: through the ENTRYPOINT,
        # which is the only thing that carries a `docker run -e` across the
        # boundary sshd does not. Asserting on the FILE rather than on `env`
        # is the point - `docker run ... bash -lc` inherits the container
        # environment and would pass with the bug fully present.
        $out = docker run --rm `
                 -e CODER_LLM_NAMES=genai,llamacpp `
                 -e CODER_LLM_URLS=https://gateway.example.test/v1/,http://host.docker.internal:8080/v1 `
                 -e 'CODER_LLM_KEYS=doctor-test-key,' `
                 $Tag bash -lc 'grep -E "^CODER_LLM_" /etc/environment; a=/run/coder/codex/args; sed -n "s/^-c model_providers\.coder-\([^.]*\)\.name=.*/\1/p" $a; sed -n "s/^-c model_providers\.coder-genai\.env_key=\"\(.*\)\"$/\1/p" $a; cat /run/coder/llm/genai.key; echo' 2>&1
        if ("$out" -notmatch 'CODER_LLM_URLS="https://gateway\.example\.test/v1/,') {
            throw "CODER_LLM_URLS did not reach /etc/environment: $out"
        }
        # The key list reaches Codex as the name of an environment variable the
        # launcher fills from the key file, never through the world-readable
        # /etc/environment.
        if ("$out" -match 'CODER_LLM_KEYS') { throw "CODER_LLM_KEYS was written to /etc/environment: $out" }
        if (@($out) -notcontains 'genai' -or @($out) -notcontains 'llamacpp') { throw "both endpoints were not rendered: $out" }
        if (@($out) -notcontains 'CODER_LLM_KEY_GENAI') { throw "genai env_key does not name its key variable: $out" }
        if ("$out" -notmatch 'doctor-test-key') { throw "the key file does not hold the key: $out" }

        # And the other direction: a variable the container was NOT given must
        # not be left behind in the file, or a value deleted from .env keeps
        # working until somebody rebuilds and cannot work out why it stopped.
        $out = docker run --rm -e GENAI_BASE_URL=https://retired.example.test/v1/ -e OPENCODE_MODEL=genai/x $Tag bash -lc `
                 'grep -c "^\(CODER_LLM_URLS\|GENAI_BASE_URL\|OPENCODE_MODEL\)=" /etc/environment; true' 2>&1
        if ("$(@($out)[-1])".Trim() -ne '0') { throw "an unset or retired variable was written anyway: $out" }
    }

    Test-Step 'the git token reaches a session and git can use it' {
        # The container half of dep/scripts/check-git-pat.sh. Two assertions, and
        # the second is the one that matters: /etc/environment is what an sshd
        # session reads, and `git credential fill` is what git actually does
        # with the result. Only the COUNT of password lines is asserted - a
        # test that printed the credential would put it in CI output.
        $out = docker run --rm `
                 -e GIT_PERSONAL_ACCESS_TOKEN=pat-test-token `
                 $Tag bash -lc 'grep -c "^GIT_PERSONAL_ACCESS_TOKEN=" /etc/environment' 2>&1
        if ("$(@($out)[-1])".Trim() -ne '1') { throw "GIT_PERSONAL_ACCESS_TOKEN did not reach /etc/environment: $out" }

        $out = docker run --rm `
                 -e GIT_PERSONAL_ACCESS_TOKEN=pat-test-token `
                 $Tag bash -lc 'printf "protocol=https\nhost=example.test\n\n" | GIT_TERMINAL_PROMPT=0 git credential fill 2>/dev/null | grep -c "^password="' 2>&1
        if ("$(@($out)[-1])".Trim() -ne '1') { throw "git produced no credential from the configured helper: $out" }

        # And nothing on disk. The helper exists so the token stays in the
        # environment; credential.helper=store would pass every check above.
        $out = docker run --rm `
                 -e GIT_PERSONAL_ACCESS_TOKEN=pat-test-token `
                 $Tag bash -lc 'printf "protocol=https\nhost=example.test\n\n" | GIT_TERMINAL_PROMPT=0 git credential fill >/dev/null 2>&1; grep -rl pat-test-token ~/.gitconfig ~/.git-credentials 2>/dev/null | sed "s/^/LEAK:/"; echo done' 2>&1
        if ("$out" -notmatch 'done') { throw "the on-disk check did not run: $out" }
        if ("$out" -match 'LEAK:') { throw "the token was written to disk: $out" }
    }

    Test-Step 'copilot is installed and its state directory is the host mount' {
        # The container half of dep/scripts/check-copilot.sh. The static check can
        # only assert that the three environment layers AGREE; only a container
        # can say what a session actually gets, and the two session types below
        # get their values from different layers.
        if ($harness -lt 2) { Write-Host "        (CODER_AGENT_HARNESS=$harness - no copilot in $Tag)" -ForegroundColor DarkGray; return }
        $cop = Join-Path $scratch 'cop'
        New-Item -ItemType Directory -Force $cop | Out-Null
        $out = docker run --rm -v "${cop}:/home/coder/.copilot" $Tag bash -lc `
                 'command -v copilot; echo "HOME=$COPILOT_HOME"; test -w "$COPILOT_HOME" && echo writable' 2>&1
        if ("$out" -notmatch '/opt/nodetools/bin/copilot') { throw "copilot is not on PATH in a login shell: $out" }
        if ("$out" -notmatch 'HOME=/home/coder/\.copilot') { throw "COPILOT_HOME is wrong in a login shell: $out" }
        if ("$out" -notmatch 'writable') { throw "COPILOT_HOME is not writable through the mount: $out" }

        # And the non-login path, which is the one that breaks: `ssh host cmd`
        # sources no profile at all and sees only /etc/environment.
        $out = docker run --rm $Tag sh -c `
                 'grep -E "^COPILOT_(HOME|AUTO_UPDATE)=" /etc/environment' 2>&1
        if ("$out" -notmatch 'COPILOT_HOME="/home/coder/\.copilot"') {
            throw "COPILOT_HOME did not reach /etc/environment: $out"
        }
        if ("$out" -notmatch 'COPILOT_AUTO_UPDATE="false"') {
            throw "COPILOT_AUTO_UPDATE did not reach /etc/environment: $out"
        }

        # The loader actually RUNS. @github/copilot is a 13KB loader plus one
        # ~160MB platform binary from optionalDependencies, and npm skips a
        # missing optional dependency without an error - so the loader can be
        # present, on PATH, and broken. MEASURED (1.0.86) with the platform
        # package moved aside: `copilot --version` exits 1 with "no platform
        # package found", so this covers it without naming a node_modules path.
        #
        # --version and NOT `copilot version`: MEASURED, the latter blocks on an
        # update check and hangs indefinitely without egress.
        $out = docker run --rm $Tag bash -lc `
                 'copilot --version 2>&1; echo "rc=$?"' 2>&1
        if ("$out" -notmatch 'rc=0') { throw "copilot will not run: $out" }
        if ("$out" -notmatch 'Copilot CLI') { throw "copilot --version printed something unexpected: $out" }
    }

    Test-Step 'agy is installed and its state lands on the host mount' {
        # The container half of dep/scripts/check-antigravity.sh. Only a
        # container can say what a session resolves and what the ENTRYPOINT
        # seeded into the mounted ~/.gemini - the seed is installed at boot, not
        # in the image, because the mount would hide it.
        if ($harness -lt 3) { Write-Host "        (CODER_AGENT_HARNESS=$harness - no agy in $Tag)" -ForegroundColor DarkGray; return }
        $agy = Join-Path $scratch 'agy'
        New-Item -ItemType Directory -Force $agy | Out-Null
        $out = docker run --rm -v "${agy}:/home/coder/.gemini" $Tag bash -lc `
                 'command -v agy; test -w "$HOME/.gemini" && echo writable; jq -e . "$HOME/.gemini/antigravity-cli/settings.json" >/dev/null && echo parsed' 2>&1
        if ("$out" -notmatch '/usr/local/bin/agy') { throw "agy is not on PATH in a login shell: $out" }
        if ("$out" -notmatch 'writable') { throw "~/.gemini is not writable through the mount: $out" }
        # Malformed JSON there is non-fatal at run time (agy logs, uses defaults
        # and does not rewrite the file), so nothing but a check ever says so.
        if ("$out" -notmatch 'parsed') { throw "the seeded agy settings.json is missing or unparseable: $out" }
        if (-not (Test-Path -LiteralPath (Join-Path $agy 'antigravity-cli/settings.json'))) {
            throw 'the agy seed did not land in the host folder'
        }
    }

    Test-Step 'cld and claude keep all of their state in the mounted ~/.claude' {
        # Without CLAUDE_CONFIG_DIR the CLI writes .claude.json to $HOME, outside
        # the mount, and `coder clean` loses the sign-in. A bare `claude` must get
        # it from the environment layers, not only from the cld launcher.
        if ($harness -lt 4) { Write-Host "        (CODER_AGENT_HARNESS=$harness - no cld in $Tag)" -ForegroundColor DarkGray; return }
        $cld = Join-Path $scratch 'cld'
        New-Item -ItemType Directory -Force $cld | Out-Null
        foreach ($cmd in 'cld', 'claude') {
            $out = docker run --rm -v "${cld}:/home/coder/.claude" $Tag bash -lc `
                     "$cmd --version >/dev/null 2>&1; echo rc=`$?; timeout 30 $cmd config list >/dev/null 2>&1; echo homejson=`$(ls -A `"`$HOME`" | grep -c 'json`$'); test -L `"`$HOME/.claude`" && echo LINK" 2>&1
            if ("$out" -notmatch 'rc=0') { throw "$cmd will not run: $out" }
            if ("$out" -notmatch 'homejson=0\b') { throw "$cmd wrote a settings file into `$HOME instead of ~/.claude: $out" }
            if ("$out" -match 'LINK') { throw "~/.claude is a symlink, not the bind mount: $out" }
        }
        if (-not (Get-ChildItem -LiteralPath $cld -Force -Filter '*.json')) { throw "cld wrote no settings file into the mounted ~/.claude" }

        # Non-login `ssh host cmd` sees only /etc/environment.
        $out = docker run --rm $Tag sh -c 'grep -E "^CLAUDE_CONFIG_DIR=" /etc/environment' 2>&1
        if ("$out" -notmatch 'CLAUDE_CONFIG_DIR="/home/coder/\.claude"') { throw "CLAUDE_CONFIG_DIR did not reach /etc/environment: $out" }
    }

    Test-Step 'the entrypoint leaves agent config coder-owned at 0755/0644' {
        # A named volume, because chown and chmod always take there; Docker
        # Desktop's host bind mounts ignore both, which is why the entrypoint gates
        # its walk on them taking.
        $vol = "coder-test-perms-$PID"
        docker volume create $vol | Out-Null
        try {
            $seed = 'mkdir -p /v/sub/deep && echo s > /v/.credentials.json && echo h > /v/sub/hook.sh && echo d > /v/sub/deep/f' +
                    ' && chmod 0700 /v /v/sub /v/sub/deep && chmod 0600 /v/.credentials.json /v/sub/deep/f && chmod 0700 /v/sub/hook.sh' +
                    ' && chown -R 0:0 /v'
            docker run --rm -u 0 --entrypoint sh -v "${vol}:/v" $Tag -c $seed | Out-Null
            $out = docker run --rm -v "${vol}:/home/coder/.claude" $Tag bash -c `
                     'cd ~/.claude && stat -c "%a %U %n" . sub sub/deep .credentials.json sub/hook.sh sub/deep/f' 2>&1
            $want = '755 coder .', '755 coder sub', '755 coder sub/deep',
                    '644 coder .credentials.json', '755 coder sub/hook.sh', '644 coder sub/deep/f'
            foreach ($w in $want) {
                if ("$out" -notmatch [regex]::Escape($w)) { throw "expected '$w' after boot, got: $out" }
            }
        } finally {
            docker volume rm -f $vol | Out-Null
        }
    }

    if (Test-Path -LiteralPath $scratch) { Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue }

    Test-Step 'the Nerd Font is installed and is the fontconfig default' {
        # fc-match is the only assertion worth making in here. The font files
        # being present proves nothing: without fontconfig installed and its
        # cache built, they are a directory nothing can find - and that failure
        # is invisible until a Chromium render comes out in tofu.
        $out = docker run --rm $Tag bash -lc `
                 'fc-match monospace; coder-font | head -1' 2>&1
        if ("$out" -notmatch 'CaskaydiaCove') { throw "monospace is not the Nerd Font: $out" }
        if ("$out" -notmatch '\b36 font file') { throw "expected 36 font files: $out" }
    }

    # Codex speaks only the Responses API, so these also guard the translator in
    # coder-genai-compat. Each asks Codex to read a fixture through a tool and
    # repeats three times in a row: one flaky turn is the failure being hunted.
    # Keys go by variable name, never by value, so they stay out of docker's argv.
    function Get-LlmSlot {
        # @(if ...) not $x = if ...: a one-slot array assigned from an if is unrolled to a string
        $names = @(if ($env:CODER_LLM_NAMES) { $env:CODER_LLM_NAMES -split ',' })
        $urls  = @(if ($env:CODER_LLM_URLS)  { $env:CODER_LLM_URLS  -split ',' })
        $keys  = @(if ($env:CODER_LLM_KEYS)  { $env:CODER_LLM_KEYS  -split ',' })
        for ($i = 0; $i -lt [Math]::Min($names.Count, $urls.Count); $i++) {
            [pscustomobject]@{ Name = $names[$i].Trim(); Url = $urls[$i].Trim(); Key = if ($i -lt $keys.Count) { $keys[$i].Trim() } else { '' } }
        }
    }

    function Skip-Step([string]$Reason) {
        throw [System.Management.Automation.ErrorRecord]::new([System.Exception]::new($Reason), 'CoderTestStepSkipped', [System.Management.Automation.ErrorCategory]::NotSpecified, $null)
    }

    function Invoke-CodexRoundTrip {
        param([string]$Model)
        $fixture = Join-Path $scratch "codex-fixture-$([guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Force $fixture | Out-Null
        try {
            for ($run = 1; $run -le 3; $run++) {
                $token = "fixture-$([guid]::NewGuid().ToString('N').Substring(0, 12))"
                Set-Content -LiteralPath (Join-Path $fixture 'token.txt') -Value $token -NoNewline
                $container = "coder-test-codex-$([guid]::NewGuid().ToString('N').Substring(0, 12))"
                $result = Invoke-ContainerRun -Container $container -Argument @(
                    'run', '--rm', '--name', $container,
                    '-e', 'CODER_LLM_NAMES', '-e', 'CODER_LLM_URLS', '-e', 'CODER_LLM_KEYS', '-e', "CODER_LLM_MODEL=$Model",
                    '-v', "${fixture}:/fixture:ro", $Tag, 'codex', 'exec', '--skip-git-repo-check',
                    'Use a shell tool to read the file /fixture/token.txt. Reply with the exact text it contains and nothing else.')
                if ($result.ExitCode -ne 0) {
                    throw "run $run of 3: codex exec exited $($result.ExitCode): $($result.Stderr.Trim())"
                }
                $reply = @($result.Stdout -split '\r?\n' | Where-Object { $_.Trim() } | ForEach-Object { $_.Trim() }) | Select-Object -Last 1
                if ($reply -cne $token) {
                    throw "run $run of 3: final reply was '$reply', expected '$token'"
                }
            }
        } finally {
            Remove-Item -LiteralPath $fixture -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    # A slot the machine itself hosts or a LAN box, or any slot that needs no
    # key. A cloud slot with a key is somebody else's quota, not a local test.
    function Test-LocalLlmSlot {
        param($Slot)
        if (-not $Slot.Key) { return $true }
        $uri = $null
        if (-not [Uri]::TryCreate($Slot.Url, [UriKind]::Absolute, [ref]$uri)) { return $false }
        $uri.Host -match '^(localhost|host\.docker\.internal|\[?::1\]?|127\.\d+\.\d+\.\d+|10\.\d+\.\d+\.\d+|192\.168\.\d+\.\d+|172\.(1[6-9]|2\d|3[01])\.\d+\.\d+)$'
    }

    New-Item -ItemType Directory -Force $scratch | Out-Null

    Test-Step 'codex exec round-trip through genai' {
        $slot = Get-LlmSlot | Where-Object { $_.Name -eq 'genai' -and $_.Key } | Select-Object -First 1
        if (-not $slot) { Skip-Step 'no genai slot with a key in CODER_LLM_NAMES/URLS/KEYS' }
        $default = (Get-Content -Raw -LiteralPath (Join-Path $repo 'dep/docker/llm/providers/genai.json') | ConvertFrom-Json).default
        Invoke-CodexRoundTrip -Model "genai/$default"
    }

    Test-Step 'codex exec round-trip through a local slot' {
        $probe = 'if [ -n "$PROBE_KEY" ]; then body="$(curl -sf --max-time 5 -H @<(printf "Authorization: Bearer %s\n" "$PROBE_KEY") "${PROBE_URL%/}/models")" || exit 1; ' +
                 'else body="$(curl -sf --max-time 5 "${PROBE_URL%/}/models")" || exit 1; fi; jq -er ".data[0].id" <<<"$body"'
        $found = $null
        foreach ($slot in @(Get-LlmSlot | Where-Object { $_.Name -ne 'genai' -and (Test-LocalLlmSlot $_) })) {
            $env:PROBE_KEY = $slot.Key
            try {
                $id = docker run --rm --entrypoint bash -e "PROBE_URL=$($slot.Url)" -e PROBE_KEY $Tag -c $probe 2>$null
            } finally {
                Remove-Item Env:\PROBE_KEY -ErrorAction SilentlyContinue
            }
            if ($LASTEXITCODE -eq 0 -and $id) { $found = "$($slot.Name)/$("$id".Trim())"; break }
        }
        if (-not $found) { Skip-Step 'no reachable non-genai slot in CODER_LLM_NAMES/URLS/KEYS' }
        Invoke-CodexRoundTrip -Model $found
    }

    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}
finally {
    Pop-Location
    Write-Host ''
    if ($script:Failed -gt 0) {
        Write-Host "$script:Failed check(s) failed" -ForegroundColor Red
        exit 1
    }
    Write-Host 'all checks passed' -ForegroundColor Green
}
