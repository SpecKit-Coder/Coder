<#
.SYNOPSIS
    Host-side checks for the Coder install-and-run repository. Run before pushing.

.DESCRIPTION
    Everything here runs on the host and needs no Docker daemon and no image:
    every docker call the module makes is replaced by a stand-in that records
    its arguments. It parses every PowerShell file, validates the manifest,
    runs PSScriptAnalyzer when it is installed, drives the module's pure
    helpers and its commands against the stand-in (image resolution, pull and
    the rebuild alias, auto-pull on create, the harness warning, nukecoder's
    scope), stages install-windows.ps1 into a scratch folder, bash -n's the
    shell drivers, and runs dep/scripts/check-macos-host.sh and
    check-linux-host.sh where bash exists.

    The image itself is built and tested in the Coder-Build repository, which
    has its own dep/scripts/test.ps1 for that.

.EXAMPLE
    ./dep/scripts/test.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
# Two levels up: this file is dep/scripts/test.ps1, and every path below is
# written from the repository root, where docker-compose.yml and .coder-root are.
$repo = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
Push-Location $repo

# The module lives in dep/windows/, not at the root. One copy of the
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
        $out
    } finally {
        $env:LOCALAPPDATA = $saved
    }
}

function New-ScratchDir {
    $d = Join-Path ([IO.Path]::GetTempPath()) "coder-test-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    (New-Item -ItemType Directory -Force -Path $d).FullName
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
        $a = Get-CoderKey
        $b = Get-CoderKey
        if ($a.Hash -ne $b.Hash)      { throw 'hash is not deterministic' }
        if ($a.BasePort -lt 22000 -or $a.BasePort -ge 24000) { throw "port $($a.BasePort) out of range" }
    }

    Test-Step 'one container per user, whatever folder coder runs in' {
        $m = Get-Module posh-codeWrapper
        $tmp = New-ScratchDir
        try {
            $r = & $m {
                param($Scratch)
                $saved = $script:HomeDir
                $home1 = Join-Path $Scratch 'My Name'; $home2 = Join-Path $Scratch 'My Name2'
                $app = Join-Path $home1 'src/my app'
                foreach ($d in $app, (Join-Path $home2 'x'), (Join-Path $home1 '.ssh/keys'), (Join-Path $home1 '.config/gh'), (Join-Path $home1 'dot/aws')) {
                    $null = New-Item -ItemType Directory -Force $d }
                $kind = if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }
                $null = New-Item -ItemType $kind -Path (Join-Path $Scratch 'homelink') -Target $home1
                $null = New-Item -ItemType $kind -Path (Join-Path $Scratch 'srclink') -Target (Join-Path $home1 'src')
                $null = New-Item -ItemType $kind -Path (Join-Path $home1 '.aws') -Target (Join-Path $home1 'dot/aws')
                $throws = { param($b) try { $null = & $b; 'did not throw' } catch { $_.Exception.Message } }
                try {
                    $script:HomeDir = $home1
                    $key = Get-CoderKey
                    Push-Location $app;     try { $fromApp = Get-CoderKey; $here = Get-CoderSessionDir -Key $key } finally { Pop-Location }
                    Push-Location $Scratch; try { $fromOut = Get-CoderKey; $out = Get-CoderSessionDir -Key $key } finally { Pop-Location }
                    $script:HomeDir = Join-Path $Scratch 'homelink'; $linked = Get-CoderKey
                    $script:HomeDir = $home2; $other = Get-CoderKey
                    $script:HomeDir = $home1
                    [pscustomobject]@{
                        Home = $home1; Key = $key; Names = @($fromApp.Name, $fromOut.Name, $linked.Name); Other = $other.Name
                        Real = Resolve-CoderRealPath $home1
                        Dirs = [ordered]@{
                            "$here" = '/work/home/src/my app'; "out:$out" = 'out:/work/home'
                            "home:$(Get-CoderSessionDir -Key $key -Path $home1)" = 'home:/work/home'
                            "prefix:$(Get-CoderSessionDir -Key $key -Path (Join-Path $home2 'x'))" = 'prefix:/work/home'
                            "link:$(Get-CoderSessionDir -Key $key -Path (Join-Path $Scratch 'srclink'))" = 'link:/work/home/src'
                            "hidden:$(Get-CoderSessionDir -Key $key -Path (Join-Path $home1 '.ssh/keys'))" = 'hidden:/work/home'
                        }
                        Case = $(if ($IsWindows) { Get-CoderSessionDir -Key $key -Path $app.ToUpperInvariant() } else { '/work/home/src/my app' })
                        Hidden = @(Get-CoderHiddenDir -Key $key) -join '|'
                        Missing = & $throws { Get-CoderSessionDir -Key $key -Path (Join-Path $Scratch 'nope') }
                        NoHome  = & $throws { Get-CoderKey -ProfilePath (Join-Path $Scratch 'nope') }
                        Empty   = & $throws { Get-CoderKey -ProfilePath '' }
                        Root    = & $throws { Get-CoderKey -ProfilePath ([IO.Path]::GetPathRoot($Scratch)) }
                        Unc     = & $throws { Get-CoderKey -ProfilePath '\\server\homes\me' }
                        Isolate = & $throws { Invoke-Coder start -IsolateNodeModules }
                        On      = Get-CoderHideCredential -DotEnv @{}
                        Off     = Get-CoderHideCredential -DotEnv @{ CODER_HIDE_CREDENTIALS = 'OFF' }
                        Maybe   = & $throws { Get-CoderHideCredential -DotEnv @{ CODER_HIDE_CREDENTIALS = 'maybe' } }
                    }
                } finally { $script:HomeDir = $saved }
            } $tmp
        } finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }

        if ($r.Key.Name -notmatch '^coder-home-[0-9a-f]{8}$') { throw "container name '$($r.Key.Name)'" }
        if ($r.Key.Mount -ne '/work/home' -or $r.Key.Path -ne $r.Real) { throw "mounts '$($r.Key.Path)' at '$($r.Key.Mount)', expected '$($r.Real)' at /work/home" }
        if (@($r.Names | Where-Object { $_ -ne $r.Key.Name })) { throw "the current folder or a link changed the container: $($r.Names -join ', ')" }
        if ($r.Other -eq $r.Key.Name) { throw 'two users share one container' }
        foreach ($d in $r.Dirs.GetEnumerator()) { if ($d.Key -cne $d.Value) { throw "opens in '$($d.Key)', expected '$($d.Value)'" } }
        if ($r.Case -cne '/work/home/src/my app') { throw "a folder typed in another case opens in '$($r.Case)'" }
        if ($r.Hidden -cne '.config/gh|.ssh|dot/aws') { throw "hidden folders: '$($r.Hidden)'" }
        if ($r.On -ne 'on' -or $r.Off -ne 'off') { throw "CODER_HIDE_CREDENTIALS resolved to '$($r.On)' and '$($r.Off)'" }
        $said = [ordered]@{ Missing = 'Folder not found*'; NoHome = '*user profile*'; Empty = '*user profile*'; Root = '*user profile*'
                            Unc = '*user profile*network*'; Isolate = '*one container*'; Maybe = '*on or off*' }
        foreach ($s in $said.GetEnumerator()) { if ($r.($s.Key) -notlike $s.Value) { throw "$($s.Key): '$($r.($s.Key))'" } }
    }

    Test-Step 'coder creates the container once, then reuses it' {
        # Whole Invoke-Coder runs over a docker that remembers the container.
        $m = Get-Module posh-codeWrapper
        $tmp = New-ScratchDir
        try {
            $r = & $m {
                param($Scratch)
                $names = 'HomeDir','AgentHome','StateDir','StateFile','SshExe'
                $vars = @{}; foreach ($n in $names) { $vars[$n] = Get-Variable -Name $n -Scope Script -ValueOnly }
                $fns = @{}
                foreach ($n in 'Test-CoderPortFree','Assert-CoderSsh','Get-CoderPublicKey','Get-CoderDotEnv','Assert-CoderImage','Test-CoderImageHarness',
                               'Show-CoderProviderGap','Show-CoderEnvDrift','Wait-CoderHealthy','Start-CoderAuthWatch','Connect-CoderBrowserBroker',
                               'Show-CoderHarnessUrl','Show-CoderVisionUrl','Get-CoderExecFlags') { $fns[$n] = (Get-Item "Function:\$n").ScriptBlock }
                function script:Test-CoderPortFree { param([int]$Port) $script:T.Busy -notcontains $Port }
                function script:Get-CoderPublicKey { 'ssh-ed25519 K' }
                function script:Get-CoderDotEnv { $script:T.DotEnv }
                function script:Get-CoderExecFlags { '-i' }
                foreach ($n in 'Assert-CoderSsh','Assert-CoderImage','Test-CoderImageHarness','Show-CoderProviderGap','Show-CoderEnvDrift',
                               'Wait-CoderHealthy','Start-CoderAuthWatch','Connect-CoderBrowserBroker','Show-CoderHarnessUrl','Show-CoderVisionUrl') {
                    Set-Item "Function:\script:$n" { }
                }
                function script:docker {
                    Set-Variable -Name LASTEXITCODE -Value 0 -Scope Global
                    $script:T.Log.Add("$args")
                    if ($args[0] -eq 'inspect') {
                        if ($args -contains '{{.State.Status}}') {
                            if ($script:T.Status) { $script:T.Status } else { Set-Variable -Name LASTEXITCODE -Value 1 -Scope Global } }
                        elseif ($args -contains '{{json .Config.Labels}}') { @{ 'coder.hidden' = $script:T.Hidden } | ConvertTo-Json -Compress }
                    }
                    elseif ($args[0] -eq 'rm') { $script:T.Status = $null }
                    elseif ($args[0] -eq 'port') { if ($script:T.Port) { "127.0.0.1:$($script:T.Port)" } }
                    elseif ($args[0] -eq 'ps') { $script:T.Ps }
                    elseif ($args[0] -eq 'run') {
                        $script:T.Status = 'running'
                        if ($script:T.Raced) {
                            Set-Variable -Name LASTEXITCODE -Value 125 -Scope Global
                            'docker: Error response from daemon: Conflict. The container name "/x" is already in use by container "abc".'
                        } elseif ($script:T.Denied -and "$args".Contains("/work/home/$($script:T.Denied):ro")) {
                            Set-Variable -Name LASTEXITCODE -Value 125 -Scope Global
                            $script:T.Status = 'created'
                            "docker: Error response from daemon: error mounting `"tmpfs`" to rootfs at `"/work/home/$($script:T.Denied)`": openat2: $($script:T.Why)"
                        } else { $script:T.Run = @($args); 'abc123' }
                    }
                    elseif ($args[0] -eq 'exec') { $script:T.Exec = @($args) }
                }
                function script:CoderTestSsh { $script:T.Ssh = @($args | ForEach-Object { $_ }) }
                $world = {
                    param([hashtable]$Set, [string]$Folder, [scriptblock]$Do)
                    $script:T = @{ Status = $null; Port = $null; Hidden = '.ssh'; Busy = @(); Ps = $null; Raced = $false; Denied = $null; Why = 'permission denied'; DotEnv = @{ CODER_AGENT_HARNESS = '1' }
                                   Run = @(); Exec = @(); Ssh = @(); Log = [System.Collections.Generic.List[string]]::new() }
                    foreach ($k in $Set.Keys) { $script:T[$k] = $Set[$k] }
                    Push-Location $Folder
                    try { $text = (& $Do 3>&1 6>&1 | ForEach-Object { "$_" }) -join "`n" } catch { $text = "threw: $($_.Exception.Message)" } finally { Pop-Location }
                    $pairs = @(for ($i = 0; $i -lt $script:T.Run.Count - 1; $i++) { if ("$($script:T.Run[$i])" -like '--*') { "$($script:T.Run[$i]) $($script:T.Run[$i + 1])" } })
                    [pscustomobject]@{ Text = $text; Pairs = $pairs; Exec = $script:T.Exec; Ssh = $script:T.Ssh; Log = $script:T.Log.ToArray() }
                }
                try {
                    $home1 = Join-Path $Scratch 'me'; $app = Join-Path $home1 'src/my app'
                    foreach ($d in $app, (Join-Path $home1 '.ssh')) { $null = New-Item -ItemType Directory -Force $d }
                    $script:HomeDir = $home1; $script:AgentHome = Join-Path $home1 '.coder'
                    $script:StateDir = Join-Path $Scratch 'state'; $script:StateFile = Join-Path $script:StateDir 'state.json'
                    $script:SshExe = 'CoderTestSsh'
                    $up = @{ Status = 'running'; Port = 23456 }
                    [pscustomobject]@{
                        Home  = (Get-CoderKey).Path
                        First = & $world @{ Ps = @("coder-app-0000002a`tcoder.managed=1", "coder-home-x`tcoder.managed=1,coder.scope=home") } $app { Invoke-Coder start }
                        Off   = & $world @{ DotEnv = @{ CODER_AGENT_HARNESS = '1'; CODER_HIDE_CREDENTIALS = 'off' } } $app { Invoke-Coder start }
                        Again = & $world $up $Scratch { Invoke-Coder start }
                        Shell = & $world $up $app { Invoke-Coder }
                        Second = & $world ($up + @{ Busy = @(3000, 5173) }) $home1 { Invoke-Coder }
                        Raced = & $world @{ Raced = $true; Port = 23999 } $home1 { Invoke-Coder }
                        Denied = & $world @{ Denied = '.ssh' } $home1 { Invoke-Coder start }
                        Broken = & $world @{ Denied = '.ssh'; Why = 'no space left on device' } $home1 { Invoke-Coder start }
                        Drift = & $world ($up + @{ Hidden = '.aws' }) $home1 { Invoke-Coder start }
                        Exec  = & $world $up $app { Invoke-Coder exec 'ls -la' }
                        Pwsh  = & $world $up $app { Invoke-Coder pwsh Get-Location }
                        Named = & $world $up $Scratch { Invoke-Coder exec pwd -Path $app }
                    }
                } finally {
                    Remove-Item Function:\docker, Function:\CoderTestSsh -ErrorAction SilentlyContinue
                    foreach ($n in $fns.Keys) { Set-Item "Function:\script:$n" $fns[$n] }
                    foreach ($n in $vars.Keys) { Set-Variable -Name $n -Value $vars[$n] -Scope Script }
                    Remove-Variable -Name T -Scope Script -ErrorAction SilentlyContinue
                }
            } $tmp
        } finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }

        foreach ($want in "--volume $($r.Home):/work/home", '--env CODER_WORKDIR=/work/home', '--hostname coder', '--label coder.scope=home',
                          '--label coder.hidden=.ssh', '--tmpfs /work/home/.ssh:ro,size=4k,mode=0555') {
            if ($r.First.Pairs -cnotcontains $want) { throw "the first start does not pass '$want'" }
        }
        if (@($r.First.Pairs | Where-Object { $_ -like '--tmpfs *' }).Count -ne 1) { throw 'a folder that is not on the host was hidden, which creates it there' }
        if ($r.First.Text -like '*already running*') { throw "the first start said: $($r.First.Text)" }
        if ($r.First.Text -notlike '*docker rm -f coder-app-0000002a*' -or $r.First.Text -like '*coder-home-x*') { throw "old containers were not named: $($r.First.Text)" }
        if ($r.First.Log -match '^(rm|stop|container) ') { throw 'a start touched old containers' }
        if ($r.Off.Pairs -like '--tmpfs *' -or $r.Off.Pairs -cnotcontains '--label coder.hidden=off') { throw 'CODER_HIDE_CREDENTIALS=off was not applied' }
        foreach ($n in 'Again','Shell','Second','Exec','Pwsh') { if ($r.$n.Log -match '^(run|start) ') { throw "$n started a container although one is running" } }
        if ($r.Again.Text -notlike '*is already running on 127.0.0.1:23456*' -or $r.Again.Text -like '*credential*') { throw "coder start with one running said: $($r.Again.Text)" }
        if ($r.Shell.Ssh[-1] -cne "CODER_WORKDIR='/work/home/src/my app' bash -l") { throw "the session opens with: $($r.Shell.Ssh[-1])" }
        if ($r.Shell.Ssh -notcontains '23456' -or $r.Shell.Ssh -notcontains '3000:localhost:3000') { throw "ssh arguments: $($r.Shell.Ssh -join ' ')" }
        if ($r.Second.Ssh -like '*:localhost:*') { throw 'a second session forwards ports that are taken' }
        if ($r.Raced.Ssh -notcontains '23999') { throw "losing the race to create the container: $($r.Raced.Text)" }
        if ($r.Denied.Text -like 'threw:*' -or $r.Denied.Pairs -like '--tmpfs *' -or $r.Denied.Pairs -cnotcontains '--label coder.hidden=.ssh') { throw "a folder docker may not open: $($r.Denied.Text)" }
        if ($r.Broken.Text -notlike 'threw:*no space left*' -or @($r.Broken.Log -match '^run ').Count -ne 1 -or -not ($r.Broken.Log -match '^rm ')) { throw "a failed docker run: $($r.Broken.Text)" }
        foreach ($n in $r.PSObject.Properties.Name) { if ($n -notin 'Home','Broken' -and $r.$n.Text -like '*threw:*') { throw "${n}: $($r.$n.Text)" } }
        if ($r.Drift.Text -notlike '*.ssh*coder clean; coder start*') { throw "a credential folder the container still shows was not reported: $($r.Drift.Text)" }
        foreach ($n in 'Exec','Pwsh','Named') { if ($r.$n.Exec -cnotcontains 'CODER_WORKDIR=/work/home/src/my app') { throw "$n does not start in the folder: $($r.$n.Exec -join ' ')" } }
    }

    Test-Step 'the import splash names its commands and can be silenced' {
        # The splash is the module's only onboarding surface: for a first-time
        # user it is where `coder pull` comes from. A rename in Invoke-Coder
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

        foreach ($want in @('8888888888', 'coder pull', 'killcoder -Remove',
                            'FIRST TIME HERE', 'coder list')) {
            if ($text -notlike "*$want*") { throw "the splash never mentions '$want'" }
        }
        if ($text -match 'rebuild|build the') { throw 'the splash still talks about building the image' }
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
        # a new image and a fresh container, and no warning anywhere fired,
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
        # refused before it reaches a container.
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

    Test-Step 'the agent, Vision and cdh mounts agree with docker-compose.yml' {
        # Compose cannot read $script:AgentMounts, $script:VisionMount or $script:HarnessMount, so it
        # lists the same host folders itself, the Vision one for its single
        # container (`coder`); a path changed on one side silently splits the state.
        $m = Get-Module posh-codeWrapper
        $declared = & $m {
            $folder, $container = $script:VisionMount -split ':', 2
            $hFolder, $hContainer = $script:HarnessMount -split ':', 2
            @($script:AgentMounts.GetEnumerator() | ForEach-Object {
                $level, $path = $_.Value -split ':', 2
                "~/.coder/$($_.Key):$path # level $level"
            }) + "~/.coder/$folder/coder:$container" + "~/.coder/$($hFolder):$hContainer"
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
        foreach ($v in 'VISION_PUBLIC_PORT', 'CODER_VISION_PORT', 'CODER_HOST_OS') {
            if ($c.Pass -contains $v) { throw "$v is derived and must never be in `$script:PassThroughVars" }
        }

        # The rest drives the module with docker, the port probe and the
        # browser replaced, and its state and home folders pointed at scratch.
        $tmp = New-ScratchDir
        try {
            $r = & $m {
                param($Root, $Scratch)
                $key   = Get-CoderKey -ProfilePath $Root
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
                    $key = Get-CoderKey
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
                    $out.HarnessMount = Get-CoderHarnessMount
                    $out.HarnessMountMade = Test-Path -LiteralPath $out.HarnessMount.Host -PathType Container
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
        foreach ($want in '--label coder.vision.port=24123', '--publish 127.0.0.1:24123:9999', '--env VISION_PUBLIC_PORT=24123', '--env CODER_HOST_OS=windows') {
            if ($r.Pairs -notcontains $want) { throw "New-CoderContainer does not pass '$want'" }
        }
        $vm = $r.VisionMount
        if ($vm.Container -ne '/data/vision') { throw "the Vision data mounts at '$($vm.Container)'" }
        if ((Split-Path $vm.Host -Leaf) -ne $k.Name -or (Split-Path (Split-Path $vm.Host -Parent) -Leaf) -ne 'vision') {
            throw "the Vision data folder is '$($vm.Host)', expected vision/$($k.Name) under the agent home"
        }
        if (-not $r.VisionMountMade) { throw "New-CoderContainer did not create $($vm.Host) before docker run" }
        if ($r.Pairs -notcontains "--volume $($vm.Host):/data/vision") { throw "New-CoderContainer does not mount $($vm.Host) at /data/vision" }
        $hm = $r.HarnessMount
        if ($hm.Container -ne '/home/coder/.config/cdh') { throw "cdh's settings mount at '$($hm.Container)'" }
        if ((Split-Path $hm.Host -Leaf) -ne 'cdh' -or (Split-Path (Split-Path $hm.Host -Parent) -Leaf) -ne '.coder') {
            throw "cdh's settings folder is '$($hm.Host)', expected cdh under the agent home"
        }
        if (-not $r.HarnessMountMade) { throw "New-CoderContainer did not create $($hm.Host) before docker run" }
        if ($r.Pairs -notcontains "--volume $($hm.Host):/home/coder/.config/cdh") { throw "New-CoderContainer does not mount $($hm.Host) at /home/coder/.config/cdh" }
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
        if ($r.ListNote -notlike '*no Vision port on coder-old-00000002*docker rm -f coder-old-00000002*') { throw "coder list gave no recreate note: '$($r.ListNote)'" }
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
                    $script:HomeDir = $LongFolder
                    $out.LongStatus = (Invoke-Coder status 3>$null 6>$null | Out-String -Width 120)
                    $out.LongFolder = (Get-CoderKey).Path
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
        if ($listLines[0] -notmatch '^Container\s+Status\s+Port\s+Vision\s+Harness\s+Path\s*$') {
            throw "coder list does not render as a table, first line: [$($listLines[0])]`n$($r.List)"
        }
        if ($r.List -notmatch '(?m)^coder-new-00000001\s+Up 1 minute\s+22001\s+http://localhost:24321\s+/work/new\s*$') {
            throw "coder list prints the wrong row:`n$($r.List)"
        }
        $statusLines = @($r.Status -split "`r?`n" | Where-Object { $_.Trim() })
        if ($statusLines[0] -notmatch '^Container\s+Status\s+Mount\s+Vision\s+Harness\s+Path\s*$') {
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
                $key   = Get-CoderKey -ProfilePath $Scratch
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


    Test-Step 'the image resolves from CODER_IMAGE and CODER_IMAGE_TAG like the other settings' {
        # The image is <CODER_IMAGE>:<CODER_IMAGE_TAG>: the .env, then the
        # session, then what Coder-Build publishes. docker-compose.yml spells
        # the same defaults, and the two must not drift.
        $m = Get-Module posh-codeWrapper
        $img = { param($d, $t) & $m { param($d, $t) Resolve-CoderImage -DotEnv $d -Tag $t } $d $t }
        $saved = @{ Image = $env:CODER_IMAGE; Tag = $env:CODER_IMAGE_TAG }
        try {
            $env:CODER_IMAGE = $null
            $env:CODER_IMAGE_TAG = $null
            $got = & $img @{} $null
            if ($got -ne 'ghcr.io/speckit-coder/coder:latest') { throw "set nowhere resolved to '$got'" }
            $env:CODER_IMAGE = 'registry.example.test/team/coder'
            $env:CODER_IMAGE_TAG = '1.2.0'
            $got = & $img @{} $null
            if ($got -ne 'registry.example.test/team/coder:1.2.0') { throw "the session did not decide: '$got'" }
            $got = & $img @{ CODER_IMAGE = 'ghcr.io/acme/coder'; CODER_IMAGE_TAG = '1.4.0' } $null
            if ($got -ne 'ghcr.io/acme/coder:1.4.0') { throw ".env did not win over the session: '$got'" }
            $got = & $img @{ CODER_IMAGE = ''; CODER_IMAGE_TAG = '' } $null
            if ($got -ne 'registry.example.test/team/coder:1.2.0') { throw "empty .env values did not fall through: '$got'" }
            $got = & $img @{ CODER_IMAGE_TAG = '1.4.0' } 'cdh-0.9.1'
            if ($got -ne 'registry.example.test/team/coder:cdh-0.9.1') { throw "-Tag did not replace CODER_IMAGE_TAG: '$got'" }
            $threw = $false
            try { & $img @{ CODER_IMAGE_TAG = 'bad tag' } $null | Out-Null } catch { $threw = $true }
            if (-not $threw) { throw 'accepted a tag with a space in it' }
            $threw = $false
            try { & $img @{ CODER_IMAGE = 'ghcr.io/acme/coder:1.0' } $null | Out-Null } catch { $threw = $true }
            if (-not $threw) { throw 'accepted a CODER_IMAGE that carries its own tag' }
        } finally {
            $env:CODER_IMAGE = $saved.Image
            $env:CODER_IMAGE_TAG = $saved.Tag
        }

        foreach ($case in @(@('ghcr.io/speckit-coder/coder:latest', 'ghcr.io/speckit-coder/coder'),
                            @('localhost:5000/coder:1.0', 'localhost:5000/coder'),
                            @('localhost:5000/coder', 'localhost:5000/coder'),
                            @('coder:latest', 'coder'))) {
            $got = & $m { param($r) Get-CoderImageRepository -Reference $r } $case[0]
            if ($got -ne $case[1]) { throw "the repository of '$($case[0])' read as '$got'" }
        }
        foreach ($case in @(@('ghcr.io/speckit-coder/coder:latest', 'ghcr.io'), @('localhost:5000/coder:1.0', 'localhost:5000'),
                            @('acme/coder:1', 'docker.io'), @('coder:latest', 'docker.io'))) {
            $got = & $m { param($r) Get-CoderImageRegistry -Reference $r } $case[0]
            if ($got -ne $case[1]) { throw "the registry of '$($case[0])' read as '$got'" }
        }

        $src = Get-Content -Raw -LiteralPath (Join-Path $moduleDir 'posh-codeWrapper.psm1')
        if ($src -match "'coder:latest'") { throw "the module still names 'coder:latest'" }
        $example = Get-Content -Raw -LiteralPath (Join-Path $repo '.env.example')
        foreach ($v in 'CODER_IMAGE', 'CODER_IMAGE_TAG') {
            if ($example -notmatch "(?m)^#?\s*$v=") { throw ".env.example does not document $v" }
        }
        $compose = Get-Content -Raw -LiteralPath (Join-Path $repo 'docker-compose.yml')
        $want = & $m { "`${CODER_IMAGE:-$script:DefaultImage}:`${CODER_IMAGE_TAG:-$script:DefaultImageTag}" }
        if (-not $compose.Contains($want)) { throw "docker-compose.yml does not use the image $want" }
        if ($compose -match '(?m)^\s+build:') { throw 'docker-compose.yml still has a build section' }
    }

    Test-Step 'the coder root is docker-compose.yml plus .coder-root, and CODER_REPO must point at one' {
        # Its only job now is finding the .env. -Strict wants the marker, so an
        # unrelated project with a compose file of its own is not mistaken for
        # this checkout; CODER_REPO needs only the compose file.
        $m = Get-Module posh-codeWrapper
        foreach ($f in 'docker-compose.yml', '.coder-root') {
            if (-not (Test-Path -LiteralPath (Join-Path $repo $f))) { throw "the checkout has no $f" }
        }
        $tmp = New-ScratchDir
        try {
            $plain  = Join-Path $tmp 'plain'
            $marked = Join-Path $tmp 'marked'
            $none   = Join-Path $tmp 'none'
            $null = New-Item -ItemType Directory -Force -Path $plain, $marked, $none
            Set-Content -LiteralPath (Join-Path $plain 'docker-compose.yml') -Value 'services: {}'
            Set-Content -LiteralPath (Join-Path $marked 'docker-compose.yml') -Value 'services: {}'
            Set-Content -LiteralPath (Join-Path $marked '.coder-root') -Value 'marker'
            $r = & $m {
                param($Plain, $Marked, $None)
                $saved = $env:CODER_REPO
                try {
                    $o = [ordered]@{
                        Marker       = $script:RootMarker
                        PlainLoose   = Test-CoderRoot $Plain
                        PlainStrict  = Test-CoderRoot $Plain -Strict
                        MarkedStrict = Test-CoderRoot $Marked -Strict
                        NoneLoose    = Test-CoderRoot $None
                    }
                    $env:CODER_REPO = $Marked
                    $o.Override = Resolve-CoderRoot
                    $o.DotEnv   = Get-CoderDotEnvPath
                    $env:CODER_REPO = $None
                    $o.Bad = try { Resolve-CoderRoot; '(no error)' } catch { $_.Exception.Message }
                    $o.Old = @(Get-Command Resolve-CoderBuildRoot, Test-CoderBuildRoot, Invoke-CoderBuild -ErrorAction SilentlyContinue).Count
                    [pscustomobject]$o
                } finally { $env:CODER_REPO = $saved }
            } $plain $marked $none
        } finally {
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        }
        $norm = { param($p) [IO.Path]::GetFullPath("$p").TrimEnd('\', '/') }
        if ($r.Marker -ne '.coder-root') { throw "the root marker is '$($r.Marker)'" }
        if (-not $r.PlainLoose -or $r.PlainStrict) { throw 'a compose file alone should be a root, but not a strict one' }
        if (-not $r.MarkedStrict) { throw 'docker-compose.yml plus .coder-root is not a strict root' }
        if ($r.NoneLoose) { throw 'a folder with no docker-compose.yml was taken for a root' }
        if ((& $norm $r.Override) -ne (& $norm $marked)) { throw "CODER_REPO did not win: $($r.Override)" }
        if ((& $norm $r.DotEnv) -ne (& $norm (Join-Path $marked '.env'))) { throw "CODER_REPO's .env was not the one read: $($r.DotEnv)" }
        if ($r.Bad -notlike '*CODER_REPO*not a Coder root*') { throw "a CODER_REPO without docker-compose.yml was not refused: $($r.Bad)" }
        if ($r.Old) { throw 'the build-root functions or Invoke-CoderBuild are still defined' }
        $src = Get-Content -Raw -LiteralPath (Join-Path $moduleDir 'posh-codeWrapper.psm1')
        if ($src -match 'BuildRoot|build\.ps1|Dockerfile') { throw 'the module still talks about build roots, build.ps1 or a Dockerfile' }
    }

    Test-Step 'coder pull fetches the resolved image and reports it, and rebuild is an alias that says so' {
        $m = Get-Module posh-codeWrapper
        $tmp = New-ScratchDir
        try {
            # A root with no .env, so the real checkout's settings cannot decide the image.
            Set-Content -LiteralPath (Join-Path $tmp 'docker-compose.yml') -Value 'services: {}'
            $r = & $m {
                param($Root, $Scratch)
                $saved = @{ Image = $env:CODER_IMAGE; Tag = $env:CODER_IMAGE_TAG; Repo = $env:CODER_REPO }
                $script:CoderTestCalls = [System.Collections.Generic.List[string]]::new()
                function script:docker {
                    Set-Variable -Name LASTEXITCODE -Value 0 -Scope Global
                    $script:CoderTestCalls.Add(($args -join ' '))
                    if ($args -contains '{{json .RepoDigests}}') { '["ghcr.io/acme/coder@sha256:0123abcd"]' }
                    elseif ($args -contains '{{json .Config.Labels}}') {
                        '{"coder.harness":"4","org.opencontainers.image.version":"1.4.0","coder.cdh.version":"0.9.1"}'
                    }
                }
                $run = {
                    param([scriptblock]$Call)
                    $script:CoderTestCalls.Clear()
                    $text = try { (& $Call 6>&1 | ForEach-Object { "$_" }) -join "`n" } catch { "THREW: $($_.Exception.Message)" }
                    [pscustomobject]@{ Text = $text; Calls = @($script:CoderTestCalls) }
                }
                try {
                    $env:CODER_REPO = $Scratch
                    $env:CODER_IMAGE = 'ghcr.io/acme/coder'
                    $env:CODER_IMAGE_TAG = $null
                    [pscustomobject]@{
                        Pull    = & $run { Invoke-Coder pull -Path $Root }
                        Tagged  = & $run { Invoke-Coder pull -Tag 1.4.0 -Path $Root }
                        Word    = & $run { Invoke-Coder pull 1.3.0 -Path $Root }
                        Rebuild = & $run { Invoke-Coder rebuild -Path $Root }
                        NoCache = & $run { Invoke-Coder rebuild -NoCache -Path $Root }
                        Harness = & $run { Invoke-Coder rebuild -AgentHarness 4 -Path $Root }
                        Dashed  = & $run { Invoke-Coder pull '--no-cache' -Path $Root }
                        Direct  = & $run { Invoke-CoderPull -Tag cdh-0.9.1 }
                    }
                } finally {
                    Remove-Item Function:\docker -ErrorAction SilentlyContinue
                    Remove-Variable -Name CoderTestCalls -Scope Script -ErrorAction SilentlyContinue
                    $env:CODER_IMAGE = $saved.Image
                    $env:CODER_IMAGE_TAG = $saved.Tag
                    $env:CODER_REPO = $saved.Repo
                }
            } $repo $tmp
        } finally {
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        }

        foreach ($case in @(@('Pull', 'ghcr.io/acme/coder:latest'), @('Tagged', 'ghcr.io/acme/coder:1.4.0'),
                            @('Word', 'ghcr.io/acme/coder:1.3.0'), @('Rebuild', 'ghcr.io/acme/coder:latest'),
                            @('Direct', 'ghcr.io/acme/coder:cdh-0.9.1'))) {
            $got = $r.($case[0])
            if ($got.Text -like 'THREW:*') { throw "$($case[0]): $($got.Text)" }
            if ($got.Calls -notcontains "pull $($case[1])") { throw "$($case[0]) did not docker pull $($case[1]): $($got.Calls -join ' || ')" }
            if ($got.Calls | Where-Object { $_ -like 'build*' -or $_ -like 'buildx*' }) { throw "$($case[0]) ran a docker build" }
            if ($got.Text -notlike "*Pulling $($case[1])*") { throw "$($case[0]) did not say what it pulls: $($got.Text)" }
        }
        foreach ($want in 'sha256:0123abcd', 'version: 1.4.0', 'cdh:     0.9.1') {
            if ($r.Pull.Text -notlike "*$want*") { throw "coder pull did not report '$want': $($r.Pull.Text)" }
        }
        if ($r.Rebuild.Text -notlike '*rebuild now pulls the published image; images are built by Coder-Build*') {
            throw "coder rebuild did not print its note: $($r.Rebuild.Text)"
        }
        if ($r.Pull.Text -like '*rebuild now pulls*') { throw 'coder pull printed the rebuild note' }
        foreach ($n in 'NoCache', 'Harness', 'Dashed') {
            $got = $r.$n
            if ($got.Text -notlike 'THREW:*Coder-Build*') { throw "$n was not refused with a pointer to Coder-Build: $($got.Text)" }
            if ($got.Calls | Where-Object { $_ -like 'pull *' }) { throw "$n pulled anyway" }
        }

        $valid = (Get-Command Invoke-Coder).Parameters['Command'].Attributes |
                 Where-Object { $_ -is [System.Management.Automation.ValidateSetAttribute] } |
                 Select-Object -ExpandProperty ValidValues
        foreach ($c in 'pull', 'rebuild') { if ($valid -notcontains $c) { throw "Invoke-Coder does not accept '$c'" } }
        $psd = Import-PowerShellDataFile $manifest
        if ($psd.FunctionsToExport -notcontains 'Invoke-CoderPull') { throw 'the manifest does not export Invoke-CoderPull' }
        if (-not (Get-Command Invoke-CoderPull -ErrorAction SilentlyContinue)) { throw 'Invoke-CoderPull is not exported' }
        $help = (Get-Help Invoke-Coder -Full | Out-String)
        foreach ($want in 'pull the published image', 'alias of pull') {
            if ($help -notlike "*$want*") { throw "the Invoke-Coder help does not say '$want'" }
        }
        if ($help -match 'build\.ps1|Dockerfile|rebuild the image') { throw 'the Invoke-Coder help still describes building' }
    }

    Test-Step 'a missing image is pulled before a container is created, and a failed pull says why' {
        $m = Get-Module posh-codeWrapper
        $r = & $m {
            $script:CoderTestCalls = [System.Collections.Generic.List[string]]::new()
            $script:CoderTestPresent = $false
            $script:CoderTestPullOk = $true
            function script:docker {
                $script:CoderTestCalls.Add(($args -join ' '))
                $code = 0
                if ($args[0] -eq 'image' -and $args[1] -eq 'inspect' -and -not $script:CoderTestPresent) { $code = 1 }
                elseif ($args[0] -eq 'pull' -and -not $script:CoderTestPullOk) { $code = 1 }
                Set-Variable -Name LASTEXITCODE -Value $code -Scope Global
            }
            try {
                $out = [ordered]@{}
                $out.Text  = (Assert-CoderImage -Image 'ghcr.io/acme/coder:9.9.9' 6>&1 | ForEach-Object { "$_" }) -join "`n"
                $out.Calls = @($script:CoderTestCalls)
                $script:CoderTestPullOk = $false
                $out.Failure = try { Assert-CoderImage -Image 'ghcr.io/acme/coder:9.9.9' 6>$null; '(no error)' } catch { $_.Exception.Message }
                $script:CoderTestCalls.Clear()
                $script:CoderTestPresent = $true
                Assert-CoderImage -Image 'ghcr.io/acme/coder:latest' 6>$null
                $out.Present = @($script:CoderTestCalls)
                [pscustomobject]$out
            } finally {
                Remove-Item Function:\docker -ErrorAction SilentlyContinue
                Remove-Variable -Name CoderTestCalls, CoderTestPresent, CoderTestPullOk -Scope Script -ErrorAction SilentlyContinue
            }
        }
        if ($r.Text -notlike '*Pulling ghcr.io/acme/coder:9.9.9 ...*') { throw "no 'Pulling' line: $($r.Text)" }
        if ($r.Calls -notcontains 'pull ghcr.io/acme/coder:9.9.9') { throw "a missing image was not pulled: $($r.Calls -join ' || ')" }
        foreach ($want in 'ghcr.io/acme/coder:9.9.9', 'docker login ghcr.io') {
            if ($r.Failure -notlike "*$want*") { throw "a failed pull does not mention '$want': $($r.Failure)" }
        }
        if ($r.Present | Where-Object { $_ -like 'pull *' }) { throw 'an image already present was pulled again' }

        # And the create path asks for it before docker run.
        $def = (Get-Command Invoke-Coder).Definition
        $absent = $def.IndexOf("'absent'  {")
        $assert = $def.IndexOf('Assert-CoderImage', [Math]::Max($absent, 0))
        $create = $def.IndexOf('New-CoderContainer', [Math]::Max($absent, 0))
        if ($absent -lt 0 -or $assert -lt 0 -or $assert -gt $create) { throw 'the create path does not call Assert-CoderImage before New-CoderContainer' }
    }

    Test-Step 'the harness warning fires only for an image below CODER_AGENT_HARNESS, and never says rebuild' {
        $m = Get-Module posh-codeWrapper
        $r = & $m {
            function script:docker {
                Set-Variable -Name LASTEXITCODE -Value 0 -Scope Global
                $script:CoderTestLabels
            }
            try {
                $out = [ordered]@{}
                foreach ($case in '4:4', '2:4', '4:1', 'none:4') {
                    $have, $want = $case -split ':'
                    $script:CoderTestLabels = if ($have -eq 'none') { '{}' } else { "{""coder.harness"":""$have""}" }
                    $out[$case] = (Test-CoderImageHarness -DotEnv @{ CODER_AGENT_HARNESS = $want } -Image 'ghcr.io/acme/coder:t' 3>&1 6>&1 |
                                   ForEach-Object { "$_" }) -join "`n"
                }
                [pscustomobject]$out
            } finally {
                Remove-Item Function:\docker -ErrorAction SilentlyContinue
                Remove-Variable -Name CoderTestLabels -Scope Script -ErrorAction SilentlyContinue
            }
        }
        foreach ($quiet in '4:4', '4:1', 'none:4') {
            if ($r.$quiet) { throw "image harness/CODER_AGENT_HARNESS $quiet warned: $($r.$quiet)" }
        }
        $low = $r.'2:4'
        foreach ($want in 'agent harness 2', 'CODER_AGENT_HARNESS is 4', 'coder pull', 'CODER_IMAGE_TAG', 'coder clean; coder start') {
            if ($low -notlike "*$want*") { throw "a lower image harness warning does not say '$want': $low" }
        }
        if ($low -match 'rebuild') { throw "the harness warning still says rebuild: $low" }
        $src = Get-Content -Raw -LiteralPath (Join-Path $moduleDir 'posh-codeWrapper.psm1')
        if ($src -match 'coder rebuild;|Rebuild, then') { throw 'the module still gives rebuild advice' }
    }

    Test-Step 'nukecoder takes the image repository and legacy coder:* tags, and coder list follows the image' {
        $m = Get-Module posh-codeWrapper
        $tmp = New-ScratchDir
        try {
            Set-Content -LiteralPath (Join-Path $tmp 'docker-compose.yml') -Value 'services: {}'
            $r = & $m {
                param($Scratch)
                $saved = @{ Image = $env:CODER_IMAGE; Tag = $env:CODER_IMAGE_TAG; Repo = $env:CODER_REPO }
                $script:CoderTestCalls = [System.Collections.Generic.List[string]]::new()
                function script:docker {
                    Set-Variable -Name LASTEXITCODE -Value 0 -Scope Global
                    $script:CoderTestCalls.Add(($args -join ' '))
                    if ($args[0] -eq 'image' -and $args[1] -eq 'ls') {
                        'ghcr.io/speckit-coder/coder|latest|aaa'
                        'ghcr.io/speckit-coder/coder|1.4.0|aaa'
                        'ghcr.io/speckit-coder/coder|<none>|bbb'
                        'coder|latest|ccc'
                        'coder|20260101|ccc'
                        'ghcr.io/speckit-coder/coder-other|latest|ddd'
                        'postgres|16|eee'
                    }
                }
                try {
                    $env:CODER_REPO = $Scratch
                    $env:CODER_IMAGE = $null
                    $env:CODER_IMAGE_TAG = '1.4.0'
                    $images = @(Get-CoderImage | ForEach-Object Reference)
                    $null = Get-CoderContainer
                    [pscustomobject]@{ Images = $images; Filters = @($script:CoderTestCalls | Where-Object { $_ -like '*--filter*' }) }
                } finally {
                    Remove-Item Function:\docker -ErrorAction SilentlyContinue
                    Remove-Variable -Name CoderTestCalls -Scope Script -ErrorAction SilentlyContinue
                    $env:CODER_IMAGE = $saved.Image
                    $env:CODER_IMAGE_TAG = $saved.Tag
                    $env:CODER_REPO = $saved.Repo
                }
            } $tmp
        } finally {
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        }
        $want = @('ghcr.io/speckit-coder/coder:latest', 'ghcr.io/speckit-coder/coder:1.4.0', 'bbb', 'coder:latest', 'coder:20260101')
        if (($r.Images -join '|') -ne ($want -join '|')) { throw "nukecoder would remove: $($r.Images -join ', '); expected: $($want -join ', ')" }
        if (-not ($r.Filters | Where-Object { $_ -like '*--filter ancestor=ghcr.io/speckit-coder/coder:1.4.0 *' })) {
            throw "the container listing does not filter on the resolved image: $($r.Filters -join ' || ')"
        }
    }

    # The host browser broker: tokens, request gate, CDP target filter, state
    # file, and (where Edge or Chrome is installed) the broker itself against a
    # real browser with a stub docker. Also runs on its own:
    #   pwsh -NoProfile -File dep/scripts/broker-checks.ps1
    Write-Host "`nbrowser broker" -ForegroundColor Cyan
    . (Join-Path $PSScriptRoot 'broker-checks.ps1')

    # The wrapper's side: settings, token delivery into containers, the hook in
    # `coder start`, and the `coder browser` / `coder broker` commands. Module
    # functions are reached through the module scope, like the .env helpers.
    Write-Host "`nbrowser broker: wrapper" -ForegroundColor Cyan
    $bm = Get-Module posh-codeWrapper
    if (-not $bm) { Import-Module $manifest -Force; $bm = Get-Module posh-codeWrapper }

    Test-Step 'wrapper: container tokens match the broker''s own derivation' {
        $k = 'cd' * 32
        $got = & $bm { param($m) Get-CoderBrokerToken -Master $m -Container 'coder-a-1' } $k
        Assert-Equal ([CoderBroker.Tokens]::ForContainer($k, 'coder-a-1')) $got 'token'
    }

    Test-Step 'wrapper: CODER_BROWSER is auto, host or local; CODER_BROWSER_PROFILE is project or shared' {
        $r = & $bm {
            $saved = $env:CODER_BROWSER, $env:CODER_BROWSER_PROFILE
            $env:CODER_BROWSER = $null; $env:CODER_BROWSER_PROFILE = $null
            $try = { param($s) try { & $s } catch { "THREW:$($_.Exception.Message)" } }
            try {
                [pscustomobject]@{
                    Default    = Get-CoderBrowserMode -DotEnv @{}
                    Host       = Get-CoderBrowserMode -DotEnv @{ CODER_BROWSER = 'Host' }
                    Local      = Get-CoderBrowserMode -DotEnv @{ CODER_BROWSER = 'local' }
                    Bad        = & $try { Get-CoderBrowserMode -DotEnv @{ CODER_BROWSER = 'edge' } }
                    Profile    = Get-CoderBrowserProfile -DotEnv @{}
                    Shared     = Get-CoderBrowserProfile -DotEnv @{ CODER_BROWSER_PROFILE = 'Shared' }
                    BadProfile = & $try { Get-CoderBrowserProfile -DotEnv @{ CODER_BROWSER_PROFILE = 'mine' } }
                }
            } finally { $env:CODER_BROWSER, $env:CODER_BROWSER_PROFILE = $saved }
        }
        Assert-Equal 'auto' $r.Default 'default'; Assert-Equal 'host' $r.Host 'host'; Assert-Equal 'local' $r.Local 'local'
        Assert-True ($r.Bad -like 'THREW:*CODER_BROWSER*auto*host*local*') "bad value: $($r.Bad)"
        Assert-Equal 'project' $r.Profile 'profile default'; Assert-Equal 'shared' $r.Shared 'shared'
        Assert-True ($r.BadProfile -like 'THREW:*CODER_BROWSER_PROFILE*') "bad profile: $($r.BadProfile)"
    }

    Test-Step 'wrapper: CODER_BROWSER reaches containers; CODER_BROWSER_PROFILE stays on the host; both are documented' {
        $pass = & $bm { $script:PassThroughVars }
        Assert-True ($pass -contains 'CODER_BROWSER') 'CODER_BROWSER is not in PassThroughVars'
        Assert-True ($pass -notcontains 'CODER_BROWSER_PROFILE') 'CODER_BROWSER_PROFILE is a host setting, not a container one'
        Assert-True ((Get-Content -Raw (Join-Path $repo 'docker-compose.yml')) -match '(?m)^      CODER_BROWSER: "\$\{CODER_BROWSER:-\}"') 'docker-compose.yml does not pass CODER_BROWSER'
        $example = Get-Content -Raw (Join-Path $repo '.env.example')
        foreach ($v in 'CODER_BROWSER', 'CODER_BROWSER_PROFILE') {
            Assert-True ($example -match "(?m)^#?\s*$v=") ".env.example does not document $v"
        }
    }

    Test-Step 'wrapper: the token reaches the container on stdin, never in argv' {
        $calls = & $bm {
            $script:BkCalls = [System.Collections.Generic.List[object]]::new()
            function script:docker { $script:BkCalls.Add([pscustomobject]@{ Args = @($args); Stdin = (@($input) -join "`n") }); Set-Variable -Name LASTEXITCODE -Value 0 -Scope Global }
            try {
                Sync-CoderBrokerToken -Name 'coder-a-1' -State ([pscustomobject]@{ masterToken = 'ab' * 32; port = 19225 })
                , $script:BkCalls.ToArray()
            } finally { Remove-Item Function:\docker -ErrorAction SilentlyContinue; $global:LASTEXITCODE = 0; Remove-Variable BkCalls -Scope Script -ErrorAction SilentlyContinue }
        }
        Assert-Equal 1 @($calls).Count 'docker calls'
        $c = $calls[0]; $tok = [CoderBroker.Tokens]::ForContainer('ab' * 32, 'coder-a-1')
        Assert-Equal 'exec -i -u coder coder-a-1 sh -c' (($c.Args | Select-Object -First 7) -join ' ') 'docker argv'
        Assert-True (-not ($c.Args -join ' ').Contains($tok)) 'the token is in argv'
        $j = $c.Stdin | ConvertFrom-Json
        Assert-Equal 'http://host.docker.internal:19225' $j.url 'url'; Assert-Equal 'coder-a-1' $j.container 'container'
        Assert-Equal $tok $j.token 'token'; Assert-Equal 1 $j.version 'version'
        Assert-True ($c.Args[-1] -like '*umask 077*broker.json.tmp*mv*/run/coder/broker.json*') "script: $($c.Args[-1])"
        # The Harness's playwright server started at boot, before this file existed: browser-sync
        # restarts it onto the broker. Only after a written file, and an older image without the
        # command must not turn the sync into a failure.
        Assert-True ($c.Args[-1] -like '*/run/coder/broker.json && *coder-harness-web browser-sync*') "browser-sync after the write: $($c.Args[-1])"
        Assert-True ($c.Args[-1] -like '*browser-sync*; true*') "browser-sync cannot fail the sync: $($c.Args[-1])"
    }

    Test-Step 'wrapper: the start hook skips local, never fails, and syncs every container only when it started the broker' {
        $r = & $bm {
            $origStart = (Get-Item Function:\Start-CoderBrowserBroker).ScriptBlock
            $origSync = (Get-Item Function:\Sync-CoderBrokerToken).ScriptBlock
            $script:BkLog = [System.Collections.Generic.List[string]]::new()
            function script:Sync-CoderBrokerToken { param($Name, $State) $script:BkLog.Add("sync $Name") }
            function script:docker { if ("$args" -like 'ps *') { 'coder-a-1'; 'coder-b-1' }; Set-Variable -Name LASTEXITCODE -Value 0 -Scope Global }
            $run = { param($Behaviour, $DotEnv)
                $script:BkBehaviour = $Behaviour; $script:BkLog.Clear()
                function script:Start-CoderBrowserBroker { param($DotEnv)
                    $script:BkLog.Add('start')
                    if ($script:BkBehaviour -eq 'throws') { throw 'pwsh went missing' }
                    [pscustomobject]@{ Started = ($script:BkBehaviour -eq 'started'); State = [pscustomobject]@{ masterToken = 'x'; port = 1 }; Health = [pscustomobject]@{ ok = $true } }
                }
                $out = try { (Connect-CoderBrowserBroker -Name 'coder-b-1' -DotEnv $DotEnv 6>&1 | Out-String) } catch { "THREW:$($_.Exception.Message)" }
                [pscustomobject]@{ Out = $out; Log = ($script:BkLog -join ',') }
            }
            try {
                [pscustomobject]@{
                    Local   = & $run 'running' @{ CODER_BROWSER = 'local' }
                    Throws  = & $run 'throws' @{}
                    Started = & $run 'started' @{}
                    Running = & $run 'running' @{}
                }
            } finally {
                Set-Item Function:\script:Start-CoderBrowserBroker $origStart
                Set-Item Function:\script:Sync-CoderBrokerToken $origSync
                Remove-Item Function:\docker -ErrorAction SilentlyContinue; $global:LASTEXITCODE = 0
                Remove-Variable BkLog, BkBehaviour -Scope Script -ErrorAction SilentlyContinue
            }
        }
        Assert-Equal '' $r.Local.Log 'CODER_BROWSER=local still touched the broker'
        Assert-True ($r.Throws.Out -notlike 'THREW:*') "a broker failure was fatal: $($r.Throws.Out)"
        Assert-True ($r.Throws.Out -like '*browser broker unavailable: pwsh went missing*local headless Chromium*') "message: $($r.Throws.Out)"
        Assert-Equal 'start,sync coder-a-1,sync coder-b-1' $r.Started.Log 'a fresh broker did not sync every running container'
        Assert-Equal 'start,sync coder-b-1' $r.Running.Log 'a running broker synced more than this container'
    }

    Test-Step 'wrapper: the harness line points at coder browser on Windows' {
        $out = & $bm {
            function script:docker { if ($args -contains 'inspect') { 'CODER_HOST_OS=windows' }; Set-Variable -Name LASTEXITCODE -Value 0 -Scope Global }
            # A module function replaced for the step is put back, never removed.
            $orig = (Get-Item Function:\Get-CoderHarnessWebUrl).ScriptBlock
            function script:Get-CoderHarnessWebUrl { 'http://127.0.0.1:26123/?token=t' }
            try { Show-CoderHarnessUrl -Name n -Port 26123 6>&1 | Out-String }
            finally {
                Set-Item Function:\script:Get-CoderHarnessWebUrl $orig
                Remove-Item Function:\docker -ErrorAction SilentlyContinue; $global:LASTEXITCODE = 0
            }
        }
        if ($IsWindows) { Assert-True ($out -like '*coder browser*debuggable Edge*') "no coder browser hint: $out" }
        else { Assert-True ($out -notlike '*coder browser*') "a non-Windows host was offered coder browser: $out" }
    }

    Test-Step 'wrapper: coder broker refuses an unknown subcommand, and autostart writes and removes one Run value' {
        $runKey = "HKCU:\Software\CoderTest-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
        try {
            $r = & $bm { param($k)
                $saved = $script:BrokerRunKey; $script:BrokerRunKey = $k
                try {
                    $bad = try { Invoke-Coder broker frobnicate; 'no throw' } catch { $_.Exception.Message }
                    Invoke-Coder broker autostart on 6>$null
                    $on = (Get-ItemProperty -Path $k -Name $script:BrokerRunValue -ErrorAction SilentlyContinue).($script:BrokerRunValue)
                    Invoke-Coder broker autostart off 6>$null
                    $off = (Test-Path $k) -and ((Get-Item -Path $k).GetValueNames() -contains $script:BrokerRunValue)
                    [pscustomobject]@{ Bad = $bad; On = $on; Off = $off }
                } finally { $script:BrokerRunKey = $saved }
            } $runKey
            Assert-True ($r.Bad -like '*usage: coder broker status|stop|start|rotate|autostart on|off*') "unknown subcommand: $($r.Bad)"
            Assert-True ($r.On -like '*pwsh*-WindowStyle Hidden*Import-Module posh-codeWrapper*Invoke-Coder broker start*') "Run value: $($r.On)"
            Assert-True (-not $r.Off) 'autostart off left the Run value'
        } finally { Remove-Item $runKey -Recurse -Force -ErrorAction SilentlyContinue }
    }

    Test-Step 'wrapper: teardown is silent and quick with no broker' {
        $ms = & $bm { param($d)
            $saved = $script:BrokerStateDir; $script:BrokerStateDir = $d
            try { (Measure-Command { Remove-CoderBrokerContainer -Name 'coder-a-1' }).TotalMilliseconds } finally { $script:BrokerStateDir = $saved }
        } (Join-Path ([IO.Path]::GetTempPath()) "coder-nobroker-$([guid]::NewGuid().ToString('N'))")
        Assert-True ($ms -lt 1000) "took $ms ms"
    }

    Test-Step 'wrapper: the broker script is found beside the module or in the checkout' {
        $p = & $bm { Get-CoderBrokerScript }
        Assert-Equal ([IO.Path]::GetFullPath((Join-Path $repo 'dep/windows/browser-broker/coder-browser-broker.ps1'))) ([IO.Path]::GetFullPath("$p")) 'script'
    }

    if (-not $IsWindows -or -not (Find-CoderBrowser)) {
        Write-Host '  SKIP  live wrapper checks (not Windows, or no Edge or Chrome)' -ForegroundColor Yellow
    } else {
        $wRoot = Join-Path ([IO.Path]::GetTempPath()) "coder-wrap-live-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
        $wState = Join-Path $wRoot 'state'; $wStub = New-StubDocker (Join-Path $wRoot 'stub')
        $wProject = New-Item -ItemType Directory -Force (Join-Path $wRoot 'project')
        $wKey = Get-CoderKey
        Set-StubContainer (Join-Path $wRoot 'stub') $wKey.Name $wKey.Hash 3994
        # Module-scope setup: a scratch broker folder, the stub docker for the
        # broker's own lookups, and a docker function standing in for the
        # wrapper's calls (status, ps, and the token exec, which it records).
        & $bm { param($d, $s, $n)
            $script:BkSaved = @{ Dir = $script:BrokerStateDir; Docker = $script:BrokerDockerPath; Port = $script:BrokerPort }
            $script:BrokerStateDir = $d; $script:BrokerDockerPath = $s; $script:BrokerPort = 19300
            $script:BkName = $n; $script:BkExec = [System.Collections.Generic.List[string]]::new()
            function script:docker {
                Set-Variable -Name LASTEXITCODE -Value 0 -Scope Global
                if ($args[0] -eq 'inspect') { 'running' }
                elseif ($args[0] -eq 'ps') { $script:BkName }
                elseif ($args[0] -eq 'exec') { $script:BkExec.Add("$($args[4]) $(@($input) -join '')") }
            }
        } $wState $wStub $wKey.Name
        $brokerOf = { Get-Content (Join-Path $wState 'broker.json') -Raw | ConvertFrom-Json }
        try {
            Test-Step 'wrapper live: the first start launches a detached broker, the second finds it' {
                $a = & $bm { Start-CoderBrowserBroker -DotEnv @{} }
                Assert-True $a.Started 'first call did not start a broker'
                Assert-True $a.Health.ok "health: $($a.Health | ConvertTo-Json -Compress)"
                $b = & $bm { Start-CoderBrowserBroker -DotEnv @{} }
                Assert-True (-not $b.Started) 'second call started another broker'
                Assert-Equal $a.State.pid $b.State.pid 'pid'
                $parent = (Get-CimInstance Win32_Process -Filter "ProcessId=$($a.State.pid)").ParentProcessId
                Assert-Equal 'WmiPrvSE' (Get-Process -Id $parent -ErrorAction SilentlyContinue).ProcessName 'parent'
            }

            Test-Step 'wrapper live: coder browser syncs the token and opens the harness tab in the project''s Edge' {
                & $bm { $script:BkExec.Clear() }
                & $bm { param($p) Invoke-Coder browser -Path $p 6>$null } $wProject.FullName
                $synced = & $bm { $script:BkExec.ToArray() }
                Assert-True (@($synced | Where-Object { $_ -like "$($wKey.Name) *""token""*" }).Count -ge 1) "no token sync: $($synced -join ' | ')"
                $s = & $brokerOf
                $st = Invoke-RestMethod "http://127.0.0.1:$($s.port)/v1/admin/status" -Headers @{ Authorization = "Bearer $($s.masterToken)" }
                $c = $st.containers | Where-Object name -eq $wKey.Name
                Assert-Equal 1 @($c.harnessTargets).Count 'harness tabs'
                Assert-Equal $wKey.Hash (@($st.instances.key) -join ',') 'Edge instance'
            }

            Test-Step 'wrapper live: coder broker status reports the running broker' {
                $o = & $bm { Invoke-Coder broker status }
                Assert-True $o.Running 'not running'; Assert-Equal (& $brokerOf).port $o.Port 'port'
                Assert-Equal 1 @($o.Instances).Count 'instances'
            }

            Test-Step 'wrapper live: teardown forgets a container''s sessions' {
                $s = & $brokerOf
                $h = @{ Authorization = "Bearer $($s.masterToken)" }
                $null = Invoke-RestMethod "http://127.0.0.1:$($s.port)/v1/admin/open" -Method POST -Headers $h -ContentType 'application/json' -Body (@{ container = $wKey.Name; url = 'about:blank' } | ConvertTo-Json)
                & $bm { param($n) Remove-CoderBrokerContainer -Name $n } $wKey.Name
                $st = Invoke-RestMethod "http://127.0.0.1:$($s.port)/v1/admin/status" -Headers $h
                Assert-Equal 0 @(($st.containers | Where-Object name -eq $wKey.Name).sessions).Count 'sessions left'
            }

            Test-Step 'wrapper live: coder broker rotate replaces the token, restarts, and re-syncs running containers' {
                $before = & $brokerOf
                & $bm { $script:BkExec.Clear() }
                & $bm { Invoke-Coder broker rotate 6>$null }
                $after = & $brokerOf
                Assert-True ($after.masterToken -ne $before.masterToken) 'token unchanged'
                Assert-True ($after.pid -ne $before.pid) 'broker not restarted'
                Assert-True (-not (Get-Process -Id $before.pid -ErrorAction SilentlyContinue)) 'old broker still running'
                $tok = [CoderBroker.Tokens]::ForContainer($after.masterToken, $wKey.Name)
                Assert-True (@(& $bm { $script:BkExec.ToArray() }) -match [regex]::Escape($tok)).Count 'running container not re-synced with the new token'
            }

            Test-Step 'wrapper live: coder broker stop ends the broker and its Edge' {
                $s = & $brokerOf
                $h = @{ Authorization = "Bearer $($s.masterToken)" }
                # A broker that was just restarted has no Edge yet; it starts one on demand.
                $null = Invoke-RestMethod "http://127.0.0.1:$($s.port)/v1/admin/open" -Method POST -Headers $h -ContentType 'application/json' -Body (@{ container = $wKey.Name; url = 'about:blank' } | ConvertTo-Json)
                $edge = @((Invoke-RestMethod "http://127.0.0.1:$($s.port)/v1/admin/status" -Headers $h).instances | ForEach-Object pid)
                Assert-True ($edge.Count -ge 1) 'no Edge instance to watch close'
                & $bm { Invoke-Coder broker stop 6>$null }
                Start-Sleep -Seconds 3
                Assert-True (-not (Get-Process -Id $s.pid -ErrorAction SilentlyContinue)) 'broker still running'
                foreach ($p in $edge) { Assert-True (-not (Get-Process -Id $p -ErrorAction SilentlyContinue)) "Edge $p still running" }
                $o = & $bm { Invoke-Coder broker status }
                Assert-True (-not $o.Running) 'status still says running'
            }
        } finally {
            & $bm {
                Remove-Item Function:\docker -ErrorAction SilentlyContinue; $global:LASTEXITCODE = 0
                $script:BrokerStateDir = $script:BkSaved.Dir; $script:BrokerDockerPath = $script:BkSaved.Docker; $script:BrokerPort = $script:BkSaved.Port
                Remove-Variable BkSaved, BkName, BkExec -Scope Script -ErrorAction SilentlyContinue
            }
            $left = try { (& $brokerOf).pid } catch { $null }
            if ($left) { Stop-Process -Id $left -Force -ErrorAction SilentlyContinue }
            Stop-LiveBrowsers -ProfileRoot $wRoot
            Start-Sleep -Milliseconds 500
            Remove-Item $wRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    Test-Step 'PSScriptAnalyzer is clean' {
        if (-not (Get-Module -ListAvailable PSScriptAnalyzer)) {
            Write-Host '        (PSScriptAnalyzer not installed - skipped)' -ForegroundColor DarkGray
            return
        }
        # node_modules, should one ever appear, holds other projects' scripts, which are not ours to lint.
        $settings = Join-Path $moduleDir 'PSScriptAnalyzerSettings.psd1'
        $r = Get-ChildItem -Path . -Recurse -File -Force -Include *.ps1, *.psm1, *.psd1 |
            Where-Object { $_.FullName -notmatch '[\\/]node_modules[\\/]' } |
            ForEach-Object { Invoke-ScriptAnalyzer -Path $_.FullName -Settings $settings }
        if ($r) { throw ($r | ForEach-Object { "$($_.ScriptName):$($_.Line) $($_.RuleName)" }) -join '; ' }
    }

    Test-Step 'shell scripts parse' {
        # The macOS and Linux drivers, their installers and their host checks.
        # Windows hosts have no bash; those scripts are only run on the other two.
        if (-not (Get-Command bash -CommandType Application -ErrorAction SilentlyContinue)) {
            Write-Host '        (bash not on this host)' -ForegroundColor DarkGray
            return
        }
        $scripts = @('dep/macos/bin/coder', 'install-macos.sh', 'dep/scripts/check-macos-host.sh',
                     'dep/linux/bin/coder', 'install-linux.sh', 'dep/scripts/check-linux-host.sh')
        foreach ($s in $scripts) {
            if (-not (Test-Path -LiteralPath $s)) { throw "$s is missing" }
            $out = & bash -n $s 2>&1
            if ($LASTEXITCODE -ne 0) { throw "$s : $out" }
        }
    }

    Test-Step 'every script with a shebang is executable in git' {
        # Windows never notices - Git Bash runs a script whatever its mode - and
        # a script committed 100644 there fails on Linux and macOS with "bad
        # interpreter: Permission denied" or exit 126: dep/macos/bin/coder and
        # the installers are run directly.
        #
        # The mode that counts is the one in the git INDEX: a Windows checkout
        # has no other way to carry it, and a new script added there lands as
        # 100644. The fix is `git update-index --chmod=+x <file>`. Files that
        # are sourced rather than run have no shebang and are left out on
        # purpose. .claude/ and prototype/ are not run from here.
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

    Test-Step 'the old brand and the old agent are fully gone' {
        # Operational references only. Prose that EXPLAINS the migration is
        # meant to survive. What must not survive is the old name and the
        # Anthropic key.
        #
        # 'anthropic' on its own is deliberately NOT matched: it is part of the
        # package name of the cld CLI the image installs, a dependency the image
        # chose, not a leftover.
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

    Test-Step 'install-windows.ps1 stages exactly the files an installed copy needs' {
        # An installed copy pulls its image and builds nothing, so it carries
        # the module, the files that make its folder a coder root, and the
        # settings template - and nothing that belonged to a build context.
        $tmp = New-ScratchDir
        try {
            $dest  = Join-Path $tmp 'Modules'
            $local = Join-Path $tmp 'LocalApp'
            $said  = Invoke-ScratchInstall -Destination $dest -LocalAppData $local

            $ver  = (Import-PowerShellDataFile $manifest).ModuleVersion
            $root = Join-Path $dest "posh-codeWrapper/$ver"
            $null = Test-ModuleManifest (Join-Path $root 'posh-codeWrapper.psd1')

            $got = @(Get-ChildItem -LiteralPath $root -Recurse -Force -File |
                     ForEach-Object { [IO.Path]::GetRelativePath($root, $_.FullName) -replace '\\', '/' } | Sort-Object)
            $want = @('.coder-install.json', '.coder-root', '.env.example', 'docker-compose.yml',
                      'posh-codeWrapper.format.ps1xml', 'posh-codeWrapper.psd1', 'posh-codeWrapper.psm1',
                      'browser-broker/BrokerCore.ps1', 'browser-broker/CoderBrowserBroker.cs',
                      'browser-broker/coder-browser-broker.ps1') | Sort-Object
            if (($got -join '|') -ne ($want -join '|')) {
                throw "the install holds: $($got -join ', '); expected exactly: $($want -join ', ')"
            }
            foreach ($f in 'docker-compose.yml', '.coder-root', '.env.example') {
                if ((Get-FileHash -LiteralPath (Join-Path $root $f)).Hash -ne (Get-FileHash -LiteralPath (Join-Path $repo $f)).Hash) {
                    throw "the installed $f is not a copy of the checkout's"
                }
            }
            $src = Get-Content -Raw -LiteralPath (Join-Path $repo 'install-windows.ps1')
            if ($src -match "From = '(Dockerfile|\.dockerignore|dep/docker|dep/scripts/build\.ps1|vision|coder-harness)'") {
                throw "install-windows.ps1 still ships $($Matches[1])"
            }
            if ($src -match 'MEASURED|coder rebuild|build context') { throw 'install-windows.ps1 still describes the build payload' }
            if ("$said" -notlike '*coder pull*') { throw "the post-install text does not mention coder pull: $said" }
            foreach ($f in 'BrokerCore.ps1', 'CoderBrowserBroker.cs', 'coder-browser-broker.ps1') {
                if ((Get-FileHash -LiteralPath (Join-Path $root "browser-broker/$f")).Hash -ne (Get-FileHash -LiteralPath (Join-Path $repo "dep/windows/browser-broker/$f")).Hash) {
                    throw "the installed browser-broker/$f is not a copy of the checkout's"
                }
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
            Set-Content -LiteralPath $seed -Value 'CODER_IMAGE_TAG=edited-by-test'
            $stale = Join-Path $dest 'posh-codeWrapper/0.0.1'
            $null = New-Item -ItemType Directory -Force -Path $stale
            Set-Content -LiteralPath (Join-Path $stale 'posh-codeWrapper.psd1') -Value '@{}'
            $null = Invoke-ScratchInstall -Destination $dest -LocalAppData $local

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

    Test-Step 'each layout finds its own coder root and .env' {
        # The module finds its coder root in two shapes - beside itself when
        # installed, three levels up from dep/windows/posh-codeWrapper/ in a
        # checkout - and reads a different .env in each. Asked from a folder
        # that is neither, so the cwd walk cannot answer for it.
        $tmp = New-ScratchDir
        try {
            $dest  = Join-Path $tmp 'Modules'
            $local = Join-Path $tmp 'LocalApp'
            $null = Invoke-ScratchInstall -Destination $dest -LocalAppData $local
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
                    Root   = & $m { Resolve-CoderRoot }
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
                throw "the installed copy resolved its coder root to $($inst.Root)"
            }
            if ((& $norm $inst.DotEnv) -ne (& $norm (Join-Path $stateDir '.env'))) {
                throw "the installed copy reads $($inst.DotEnv) instead of the per-user .env"
            }
            if ((& $norm $chk.Root) -ne (& $norm $repo)) {
                throw "the checkout resolved its coder root to $($chk.Root)"
            }
            if ((& $norm $chk.DotEnv) -ne (& $norm (Join-Path $repo '.env'))) {
                throw "the checkout reads $($chk.DotEnv) instead of its own .env"
            }
        } finally {
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    Test-Step 'a Windows container created before CODER_HOST_OS gets a recreate hint' {
        # The image keeps cdh's credentials off the ~/.coder/cdh mount only for a container created
        # with CODER_HOST_OS=windows, and a container keeps the environment it was created with, so
        # one created before the flag answers the Harness login with 503 until it is recreated.
        $m = Get-Module posh-codeWrapper
        $out = & $m {
            $r = @{}
            foreach ($case in 'Old', 'New', 'InspectFailed') {
                $script:CoderTestEnv = if ($case -eq 'New') { @('PATH=/x', 'CODER_HOST_OS=windows') } else { @('PATH=/x') }
                $script:CoderTestInspectRc = if ($case -eq 'InspectFailed') { 1 } else { 0 }
                function script:docker {
                    if ($args -contains 'inspect') {
                        Set-Variable -Name LASTEXITCODE -Value $script:CoderTestInspectRc -Scope Global
                        if ($script:CoderTestInspectRc -eq 0) { $script:CoderTestEnv }
                    }
                    else { Set-Variable -Name LASTEXITCODE -Value 3 -Scope Global }
                }
                try { $r[$case] = (Show-CoderHarnessUrl -Name n -Port 26123 6>&1 | Out-String) }
                finally {
                    Remove-Item Function:\docker -ErrorAction SilentlyContinue
                    $global:LASTEXITCODE = 0
                }
            }
            Remove-Variable -Name CoderTestEnv, CoderTestInspectRc -Scope Script -ErrorAction SilentlyContinue
            $r
        }
        $hint = 'was created before CODER_HOST_OS existed'
        if ($out.Old -notlike "*$hint*") { throw "no recreate hint for a container without CODER_HOST_OS: $($out.Old)" }
        if ($out.New -like "*$hint*") { throw "a container with CODER_HOST_OS=windows was told to recreate: $($out.New)" }
        # A failed inspect proves nothing about the container; telling the user to recreate a working
        # one on a daemon hiccup would cost them the container for nothing.
        if ($out.InspectFailed -like "*$hint*") { throw "a failed docker inspect produced the recreate hint: $($out.InspectFailed)" }
    }

    Test-Step 'the sign-in watcher lasts as long as the container and re-forwards a dead tunnel' {
        # pa/pac sign-in redirects to a random loopback port inside the container; the watcher
        # forwards it. It used to give up after 900 polls (~15 minutes), so a sign-in later in a
        # session redirected to a port nothing on the host was listening on. The loop runs here
        # synchronously, with docker and Start-Process replaced and no sleep between polls.
        $m = Get-Module posh-codeWrapper
        $out = & $m {
            $run = {
                param([int]$Gone, [hashtable]$Plan, [bool]$TunnelDies)
                $script:AwPolls = 0; $script:AwForwards = @(); $script:AwGone = $Gone
                $script:AwPlan = $Plan; $script:AwTunnelDies = $TunnelDies
                function script:docker {
                    if ("$args" -like '*rm -f /run/coder/authport*') {
                        Set-Variable -Name LASTEXITCODE -Value 0 -Scope Global; return
                    }
                    $script:AwPolls++
                    # A safety net, so a loop that never ends fails this step instead of hanging it.
                    if ($script:AwPolls -gt $script:AwGone + 200) { throw 'the watcher did not stop after its container went away' }
                    if ($script:AwPolls -ge $script:AwGone) { Set-Variable -Name LASTEXITCODE -Value 1 -Scope Global; return }
                    Set-Variable -Name LASTEXITCODE -Value 0 -Scope Global
                    if ($script:AwPlan.ContainsKey($script:AwPolls)) { "$($script:AwPlan[$script:AwPolls])`n" }
                }
                function script:Start-Process {
                    param([switch]$PassThru, $FilePath, $WindowStyle, [object[]]$ArgumentList)
                    $script:AwForwards += ($ArgumentList -join ' ')
                    [pscustomobject]@{ HasExited = $script:AwTunnelDies }
                }
                try {
                    & $script:AuthWatchLoop -Name n -Port 22001 -Ssh ssh -Key k -KnownHosts kh -IntervalMs 0
                    [pscustomobject]@{ Polls = $script:AwPolls; Forwards = $script:AwForwards }
                } finally {
                    Remove-Item Function:\docker, Function:\Start-Process -ErrorAction SilentlyContinue
                    $global:LASTEXITCODE = 0
                }
            }
            if (-not $script:AuthWatchLoop) { throw 'the module has no $script:AuthWatchLoop' }
            [pscustomobject]@{
                Late = & $run 1000 @{ 950 = 36635 } $true
                Dead = & $run 20 @{ 2 = 40001; 5 = 40001 } $true
                Live = & $run 20 @{ 2 = 40002; 5 = 40002 } $false
            }
            Remove-Variable -Name AwPolls, AwForwards, AwGone, AwPlan, AwTunnelDies -Scope Script -ErrorAction SilentlyContinue
        }
        $late = @($out.Late.Forwards)
        if ($late.Count -ne 1 -or $late[0] -notlike '*36635:localhost:36635*') {
            throw "a sign-in at poll 950 (past the old 15-minute limit) was forwarded $($late.Count) time(s): $($late -join ' | ')"
        }
        if ($out.Late.Polls -ge 1100) { throw "the watcher polled $($out.Late.Polls) times after its container went away" }
        if (@($out.Dead.Forwards).Count -ne 2) {
            throw "a port reported again after its tunnel died was forwarded $(@($out.Dead.Forwards).Count) time(s), expected 2"
        }
        if (@($out.Live.Forwards).Count -ne 1) {
            throw "a port reported again while its tunnel is alive was forwarded $(@($out.Live.Forwards).Count) time(s), expected 1"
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
}
finally {
    Pop-Location
    Write-Host ''
    if ($script:Failed -gt 0) {
        Write-Host "$script:Failed check(s) failed" -ForegroundColor Red
        exit 1
    }
    Write-Host 'all checks passed' -ForegroundColor Green
    # GitHub's pwsh wrapper ends the step with `exit $LASTEXITCODE`; a stubbed native
    # failure must not turn a green run red.
    exit 0
}
