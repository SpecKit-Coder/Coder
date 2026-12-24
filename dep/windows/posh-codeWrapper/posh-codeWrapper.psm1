Set-StrictMode -Version Latest

# The user's profile folder, which the container mounts. USERPROFILE is what Windows sets;
# the .NET lookup answers when a service or a stripped environment has lost it.
$script:HomeDir   = if ($env:USERPROFILE) { $env:USERPROFILE } else { [Environment]::GetFolderPath('UserProfile') }
if (-not $script:HomeDir) { $script:HomeDir = $HOME }
$script:LocalApp  = if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA } else { Join-Path $script:HomeDir '.local' }
$script:Manifest  = Join-Path $PSScriptRoot 'posh-codeWrapper.psd1'
$script:StateDir  = Join-Path $script:LocalApp 'Coder'
$script:StateFile = Join-Path $script:StateDir 'state.json'
$script:KnownHosts= Join-Path $script:StateDir 'known_hosts'
$script:KeyPath   = Join-Path (Join-Path $script:HomeDir '.ssh') 'id_coder'
$script:AgentHome = Join-Path $script:HomeDir '.coder'
# The image every container runs is <CODER_IMAGE>:<CODER_IMAGE_TAG>, read from
# the .env like every other setting (Resolve-CoderImage). These are the values
# when neither is set: what Coder-Build publishes for this repository.
$script:DefaultImage    = 'ghcr.io/speckit-coder/coder'
$script:DefaultImageTag = 'latest'
# Local tags from the days the image was built on this machine. nukecoder
# removes them alongside the published repository.
$script:LegacyImageRepo = 'coder'
$script:PortBase  = 22000
$script:PortSpan  = 2000
# Disjoint from the SSH range, and offset by the same key hash.
$script:VisionPortBase = 24000
$script:VisionPortSpan = 2000
$script:HarnessPortBase = 26000
$script:HarnessPortSpan = 2000
# Where the profile is in the container: beside the container's own ~ (/home/coder), never over
# it, because the entrypoint rewrites ~/.ssh and ~/.gitconfig there at every boot.
$script:HomeMount = '/work/home'
# Credential folders of the profile that the container sees empty, unless
# CODER_HIDE_CREDENTIALS=off. The second list is this system's own; coder's state folder joins
# them in Get-CoderHiddenDir.
$script:HiddenDirs = @('.ssh','.aws','.azure','.gnupg','.kube','.docker','.powerapps-cli','.config/gh','.config/gcloud')
$script:HiddenDirsOs = @(
    'AppData/Roaming/GitHub CLI', 'AppData/Roaming/gcloud', 'AppData/Roaming/gnupg'
    'AppData/Local/Microsoft/PowerAppsCli', 'AppData/Local/.IdentityService'
    'AppData/Roaming/Microsoft/Credentials', 'AppData/Local/Microsoft/Credentials'
    'AppData/Roaming/Microsoft/Vault', 'AppData/Local/Microsoft/Vault'
    'AppData/Roaming/Microsoft/Protect', 'AppData/Roaming/Microsoft/Crypto'
    'AppData/Local/Google/Chrome/User Data', 'AppData/Local/Chromium/User Data'
    'AppData/Local/Microsoft/Edge/User Data', 'AppData/Roaming/Mozilla'
)

function Resolve-CoderBinary {
    param([string[]]$Candidates, [string[]]$ProbeArgs)
    foreach ($c in $Candidates) {
        if (-not (Test-Path -LiteralPath $c)) { continue }
        try {
            $null = & $c @ProbeArgs 2>&1
            return $c
        } catch {
            continue   # blocked by policy, or not executable - try the next
        }
    }
    return $null
}

function Get-CoderSshCandidate {
    param([string]$Exe)
    $out = @()
    foreach ($root in @($env:ProgramFiles, ${env:ProgramFiles(x86)})) {
        if ($root) { $out += (Join-Path $root "Git\usr\bin\$Exe") }
    }
    if ($env:WINDIR) { $out += (Join-Path $env:WINDIR "System32\OpenSSH\$Exe") }
    # POSIX hosts, and Windows with ssh already on PATH.
    $onPath = (Get-Command ($Exe -replace '\.exe$','') -CommandType Application -ErrorAction SilentlyContinue |
               Select-Object -First 1).Source
    if ($onPath) { $out += $onPath }
    return $out
}

$script:SshExe    = Resolve-CoderBinary -ProbeArgs @('-V') -Candidates (Get-CoderSshCandidate 'ssh.exe')
$script:KeygenExe = Resolve-CoderBinary -ProbeArgs @('-A') -Candidates (Get-CoderSshCandidate 'ssh-keygen.exe')

function Assert-CoderSsh {
    if ($script:SshExe -and $script:KeygenExe) { return }
    throw @"
No usable ssh.exe found.

On this machine C:\Windows\System32\OpenSSH\ssh.exe is blocked by group policy,
so Coder depends on the OpenSSH that ships with Git for Windows:
    $($env:ProgramFiles)\Git\usr\bin\ssh.exe

Install Git for Windows, or ask your administrator to allow an ssh client.
This is a hard dependency: the entire Power Platform sign-in flow relies on
`ssh -L` port forwarding.
"@
}

# ------------------------------------------------------------------- state --
function Get-CoderState {
    if (-not (Test-Path $script:StateDir)) { New-Item -ItemType Directory -Force $script:StateDir | Out-Null }
    if (Test-Path $script:StateFile) {
        try { return Get-Content $script:StateFile -Raw | ConvertFrom-Json } catch { }
    }
    [pscustomobject]@{ version = 1; projects = [pscustomobject]@{} }
}

function Save-CoderState {
    param($State)
    if (-not (Test-Path $script:StateDir)) { New-Item -ItemType Directory -Force $script:StateDir | Out-Null }
    $State | ConvertTo-Json -Depth 8 | Set-Content $script:StateFile -Encoding UTF8
}

# ----------------------------------------------------------- configuration --
# The host-side environment layer. AGENTS.md documents three layers INSIDE the
# image; this is the one outside it, and it is the only thing that decides what
# a container is BORN with.
#
# docker-compose reads .env by itself. `coder start` is a plain `docker run`, so
# it has to do the same reading - otherwise the two entry points disagree about
# configuration, and a .env edit reaches one of them and silently not the other.
#
# Resolve-CoderRoot is defined further down. PowerShell binds function
# calls at invocation, so the forward reference is fine; the section sits here
# because configuration is read before anything else uses it.

# Every variable a container may be created with. ONE list, because
# New-CoderContainer passes it and Compare-CoderEnvDrift compares it, and two
# copies would diverge the first time somebody adds a provider.
$script:PassThroughVars = @(
    'CODER_POSH_THEME',
    # The endpoints as parallel comma lists - a fixed set of names however
    # many endpoints there are. _KEYS puts the keys under SecretVarPattern.
    'CODER_LLM_NAMES','CODER_LLM_URLS','CODER_LLM_KEYS','CODER_LLM_MODEL',
    'HTTP_PROXY','HTTPS_PROXY','NO_PROXY','NODE_EXTRA_CA_CERTS',
    # Matches $script:SecretVarPattern below, so the value is never echoed -
    # the staleness diff in `coder start` reports it as a name only.
    'GIT_PERSONAL_ACCESS_TOKEN',
    # Copilot CLI reads COPILOT_GITHUB_TOKEN, then GH_TOKEN, then GITHUB_TOKEN.
    # The specific name is deliberate: the other two are conventional names that
    # gh, act and CI tooling also read, and this container mounts the user's
    # project, where a script may already export one for something else. The
    # Copilot-specific name cannot collide and has the highest precedence.
    # _TOKEN also puts it under SecretVarPattern. COPILOT_MODEL is the
    # counterpart of CODER_LLM_MODEL and is not a secret.
    # See docs/tool-copilot.md in Coder-Build.
    'COPILOT_GITHUB_TOKEN','COPILOT_MODEL',
    # Antigravity's headless/API-key path: GEMINI_API_KEY is what lets `agy`
    # run without an interactive sign-in, and GOOGLE_GEMINI_BASE_URL points it
    # at a gateway instead of the public endpoint - a base URL, like the
    # CODER_LLM_URLS entries above. _KEY puts the first under SecretVarPattern, so the
    # staleness diff in `coder start` reports it as a name only.
    # See docs/tool-antigravity.md in Coder-Build.
    'GEMINI_API_KEY','GOOGLE_GEMINI_BASE_URL',
    # Vision's demo switch: `unrecognized` opens the Initiate page on the seeded sources.
    'VISION_DEMO_WORKSPACE',
    # auto|host|local: whether agents drive the host's Edge through the browser broker
    # (Get-CoderBrowserMode). CODER_BROWSER_PROFILE is NOT here: it is the mode of the one
    # broker on the host, and nothing in a container reads it.
    'CODER_BROWSER'
)

# Matched against the NAME. Values behind these are never echoed, not even in a
# diagnostic the user asked for.
$script:SecretVarPattern = '(_KEYS?|_SECRET|_TOKEN|_PASSWORD)$'

# The named volumes every container mounts, and where. ONE list again, for the
# same reason as $script:PassThroughVars: New-CoderContainer mounts them and
# Remove-Coder deletes them, and two copies would mean a nuke that misses a
# volume added a year later - the one case where the leftover is a stale
# credential store.
#
# docker-compose.yml declares the same five. It has to: Compose reads no
# PowerShell. ./dep/scripts/test.ps1 cross-checks the two.
$script:SharedVolumes = [ordered]@{
    'coder-config'  = '/home/coder/.config'
    # One mount covers pac auth profiles AND the gnome-keyring token cache.
    # Persisting only the profiles leaves credentials that cannot authenticate.
    'coder-secrets' = '/home/coder/.local/share'
    'coder-npm'     = '/home/coder/.npm'
    'coder-nuget'   = '/home/coder/.nuget'
    'coder-sshkeys' = '/etc/ssh/keys'
}

# Each agent CLI's own config dir, bind-mounted from a folder under
# $script:AgentHome, as '<level>:<path>'. The level is the lowest
# CODER_AGENT_HARNESS that mounts the entry. dep/linux/bin/coder and
# dep/macos/bin/coder keep the same list as AGENT_MOUNTS.
$script:AgentMounts = [ordered]@{
    'cdx' = '1:/home/coder/.codex'
    'agents' = '1:/home/coder/.agents'
    'cop' = '2:/home/coder/.copilot'
    'agy' = '3:/home/coder/.gemini'
    'cld' = '4:/home/coder/.claude'
}

# Vision's data dir, in the AgentMounts spelling: <folder under $script:AgentHome>:path. Not an
# AgentMounts entry, which carries a harness level; every container gets this one. The host
# side is <folder>/<container name>, one folder per container, and docker-compose.yml mounts
# <folder>/coder. dep/linux/bin/coder and dep/macos/bin/coder keep the same value as VISION_MOUNT.
$script:VisionMount = 'vision:/data/vision'

# cdh's state dir (DSH_HOME), in the VisionMount spelling: <folder under $script:AgentHome>:path.
# Personal settings, so one host folder is shared by every container and every harness level.
# dep/linux/bin/coder and dep/macos/bin/coder keep the same value as HARNESS_MOUNT.
$script:HarnessMount = 'cdh:/home/coder/.config/cdh'

function ConvertFrom-CoderDotEnv {
    <#
    .SYNOPSIS
        Parses .env lines into a hashtable, the way docker-compose does.
    .DESCRIPTION
        Deliberately PURE, over an array of lines rather than a path: every
        interesting case here is string handling, and leaving the file I/O to
        the caller is what makes those cases testable without a temp directory.

        Compose-compatible for everything .env.example uses - comments, blank
        lines, an optional `export ` prefix, matched surrounding quotes, and a
        trailing ` #` comment on an UNQUOTED value. Last assignment wins.

        Two documented divergences, both YAGNI rather than oversight:
          - no ${VAR} interpolation. Nothing in .env.example uses it, and a
            half-implemented expansion is worse than an absent one.
          - no multi-line values. Same reason.
        Add either only together with a test that pins its behaviour.
    #>
    param([string[]]$Line)

    $out = @{}
    foreach ($raw in $Line) {
        if ($null -eq $raw) { continue }
        $t = $raw.Trim()
        if (-not $t -or $t.StartsWith('#')) { continue }
        if ($t -match '^export\s+(.*)$') { $t = $Matches[1].Trim() }

        # -lt 1 rather than -lt 0: index 0 means a line starting with '=',
        # which has no name and is not an assignment.
        $eq = $t.IndexOf('=')
        if ($eq -lt 1) { continue }

        $name = $t.Substring(0, $eq).Trim()
        if ($name -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') { continue }

        $val = $t.Substring($eq + 1).Trim()
        if ($val.Length -ge 2 -and
            (($val.StartsWith('"') -and $val.EndsWith('"')) -or
             ($val.StartsWith("'") -and $val.EndsWith("'")))) {
            $val = $val.Substring(1, $val.Length - 2)
        } else {
            # An unquoted ' #' opens a comment, as in compose. A value that
            # genuinely contains a hash is spelled with quotes.
            $hash = $val.IndexOf(' #')
            if ($hash -ge 0) { $val = $val.Substring(0, $hash).TrimEnd() }
        }
        $out[$name] = $val
    }
    $out
}

function Get-CoderDotEnvPath {
    <#
    .SYNOPSIS
        Names the .env file a new container's settings come from.
    .DESCRIPTION
        Follows the coder root, found through Resolve-CoderRoot so that
        $env:CODER_REPO and a checkout you happen to be standing in both keep
        working:

          - a CHECKOUT keeps its .env beside its docker-compose.yml. That is the
            file docker-compose reads and dep/scripts/bootstrap.ps1 writes.
          - an INSTALLED copy has no .env of its own. install-windows.ps1 replaces the
            module folder wholesale on every run, and Documents is where OneDrive
            redirects PowerShell's CurrentUser module path, so a file holding API
            keys does not belong there. The installed copy's .env is therefore
            the per-user one beside state.json, and install-windows.ps1 seeds it
            once and never overwrites it.
          - no coder root at all (a module copied somewhere on its own) falls
            back to that same per-user file.

        Explicitly NOT the project folder's .env. `coder` runs in any folder on
        the machine, and a Node or Vite project keeps its own .env there -
        reading that one would quietly push an application's secrets into the
        container under names that happen to collide.
    #>
    param([string]$Root)

    if (-not $Root) {
        try { $Root = Resolve-CoderRoot } catch { $Root = $null }
    }
    if (-not $Root -or (Test-CoderInstalledRoot $Root)) {
        return (Join-Path $script:StateDir '.env')
    }
    Join-Path $Root '.env'
}

function Get-CoderDotEnv {
    <#
    .SYNOPSIS
        Reads the .env Get-CoderDotEnvPath names, or returns an empty table.
    .DESCRIPTION
        A missing file and an unreadable file both mean "no settings", never an
        error: a module with no .env anywhere must still be able to start a
        container from the session environment alone.
    #>
    param([string]$Root)

    $file = Get-CoderDotEnvPath -Root $Root
    if (-not (Test-Path -LiteralPath $file)) { return @{} }
    try {
        return ConvertFrom-CoderDotEnv -Line (Get-Content -LiteralPath $file -ErrorAction Stop)
    } catch {
        Write-Warning "could not read $file : $($_.Exception.Message)"
        return @{}
    }
}

function Get-CoderContainerEnv {
    <#
    .SYNOPSIS
        Resolves every pass-through variable to the value a NEW container gets.
    .DESCRIPTION
        The .env WINS over the session environment. That is a
        deliberate divergence from docker-compose, which resolves `${VAR:-}`
        the other way round, and it is the one thing the two entry points do
        not agree about.

        MEASURED, and the reason it is this way round: a host session still
        holding CODER_POSH_THEME=powerline silently beat a .env that said
        `powerline`, across a new image AND a freshly created container,
        and nothing anywhere reported it. Show-CoderEnvDrift could not - it
        compares an existing container against THIS function's output, so the
        override was already the "wanted" value and there was no drift to
        report, and Invoke-Coder skips it entirely for a container that was
        just created. The stale variable is invisible from both ends, and the
        only symptom is a setting that refuses to take however many times you
        delete the container. The file you can read and edit therefore beats
        the variable you cannot see.

        The cost, accepted knowingly: `$env:CODER_POSH_THEME = 'tokyo';
        coder start` no longer overrides a .env that names a theme. Edit .env,
        or comment the line out. A session variable still decides everything
        .env does not set, which is the whole story on a machine with no .env
        at all - Get-CoderDotEnv returns an empty table there rather than
        failing.

        `docker compose up` still prefers the shell environment: Compose's
        substitution engine is not ours to change. README.md documents that
        divergence rather than pretending the two are identical.

        Absent means ABSENT. A variable nobody set is left out of the result
        rather than passed as an empty string, because `docker run -e X=` sets X
        to the empty string IN the container and masks the image's own ENV. That
        distinction is load-bearing for the prompt: an empty CODER_POSH_THEME is
        what every user who never set it sends, and coder-posh-theme reads it as
        "use the default" precisely so that it cannot turn the prompt off.
    #>
    param($DotEnv)

    if ($null -eq $DotEnv) { $DotEnv = Get-CoderDotEnv }

    $out = [ordered]@{}
    foreach ($name in $script:PassThroughVars) {
        # .env first, session environment as the fallback. An EMPTY .env entry
        # (`PA_CLI_USE_SP_AUTH=`) is not a value and falls through to the
        # session, which is the same "empty means unset" rule the final `if`
        # applies - .env.example ships several of those blank on purpose.
        $val = if ($DotEnv.Contains($name)) { $DotEnv[$name] } else { $null }
        if (-not $val) { $val = [Environment]::GetEnvironmentVariable($name) }
        if ($val) { $out[$name] = $val }
    }
    $out
}

function Get-CoderAgentHarness {
    <#
    .SYNOPSIS
        The CODER_AGENT_HARNESS level: the .env, then the session, then 1.
    .DESCRIPTION
        The same precedence as Get-CoderContainerEnv. Anything but 1-4 throws,
        before a container is started with it.
    #>
    param($DotEnv)

    if ($null -eq $DotEnv) { $DotEnv = Get-CoderDotEnv }
    $v = if ($DotEnv.Contains('CODER_AGENT_HARNESS')) { $DotEnv['CODER_AGENT_HARNESS'] } else { $null }
    if (-not $v) { $v = [Environment]::GetEnvironmentVariable('CODER_AGENT_HARNESS') }
    if (-not $v) { return 1 }
    if ("$v" -notmatch '^[1-4]$') { throw "CODER_AGENT_HARNESS must be 1, 2, 3 or 4 (got '$v')" }
    [int]"$v"
}

function Get-CoderHealthTimeout {
    <#
    .SYNOPSIS
        The seconds Wait-CoderHealthy gives a container, or 0 for no wait.
    .DESCRIPTION
        The same precedence as Get-CoderAgentHarness: the .env, then the
        session, then the default. 300 rather than the old 60 because a first
        boot is dominated by work the entrypoint does before sshd binds, and it
        is a ceiling, not a delay - a container that comes up in 4s is waited
        for 4s. Anything but whole seconds throws.
    #>
    param($DotEnv)

    if ($null -eq $DotEnv) { $DotEnv = Get-CoderDotEnv }
    $v = if ($DotEnv.Contains('CODER_HEALTH_TIMEOUT')) { $DotEnv['CODER_HEALTH_TIMEOUT'] } else { $null }
    if (-not $v) { $v = [Environment]::GetEnvironmentVariable('CODER_HEALTH_TIMEOUT') }
    if (-not $v) { return 300 }
    if ("$v" -notmatch '^\d+$') { throw "CODER_HEALTH_TIMEOUT must be whole seconds, 0 to skip the wait (got '$v')" }
    [int]"$v"
}

function Get-CoderSetting {
    # One setting with the module's precedence: a non-empty .env value, then
    # the session environment, then nothing.
    param($DotEnv, [string]$Name)
    $v = if ($null -ne $DotEnv -and $DotEnv.Contains($Name)) { $DotEnv[$Name] } else { $null }
    if (-not $v) { $v = [Environment]::GetEnvironmentVariable($Name) }
    if ($v) { "$v".Trim() } else { $null }
}

function Resolve-CoderImage {
    <#
    .SYNOPSIS
        The image reference containers are created from: <CODER_IMAGE>:<CODER_IMAGE_TAG>.
    .DESCRIPTION
        Both read with the precedence every setting here has - the .env, then
        the session, then $script:DefaultImage and $script:DefaultImageTag.
        -Tag replaces CODER_IMAGE_TAG for one call (`coder pull -Tag 1.4.0`).
        The image is published by Coder-Build; nothing here builds it.
    #>
    param($DotEnv, [string]$Tag)

    if ($null -eq $DotEnv) { $DotEnv = Get-CoderDotEnv }
    $repo = Get-CoderSetting -DotEnv $DotEnv -Name 'CODER_IMAGE'
    if (-not $repo) { $repo = $script:DefaultImage }
    if (($repo -split '/')[-1] -match '[:@]') {
        throw "CODER_IMAGE names the repository only (got '$repo'); put the tag in CODER_IMAGE_TAG"
    }
    if (-not $Tag) { $Tag = Get-CoderSetting -DotEnv $DotEnv -Name 'CODER_IMAGE_TAG' }
    if (-not $Tag) { $Tag = $script:DefaultImageTag }
    if ($Tag -notmatch '^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$') { throw "CODER_IMAGE_TAG '$Tag' is not a valid image tag" }
    "${repo}:$Tag"
}

function Get-CoderImageRepository {
    # The repository half of a reference. The last ':' is a tag separator only
    # when it comes after the last '/', so a registry port (host:5000/coder)
    # stays part of the repository.
    param([string]$Reference)
    $colon = $Reference.LastIndexOf(':')
    if ($colon -gt $Reference.LastIndexOf('/')) { return $Reference.Substring(0, $colon) }
    $Reference
}

function Get-CoderAgentMount {
    <#
    .SYNOPSIS
        The host:container bind mounts for a CODER_AGENT_HARNESS level.
    #>
    param([int]$Level, [string]$AgentHome = $script:AgentHome)

    foreach ($m in $script:AgentMounts.GetEnumerator()) {
        $mountLevel, $container = $m.Value -split ':', 2
        if ([int]$mountLevel -gt $Level) { continue }
        [pscustomobject]@{ Host = (Join-Path $AgentHome $m.Key); Container = $container }
    }
}

function Get-CoderVisionMount {
    <#
    .SYNOPSIS
        The host:container bind mount of the container's Vision data.
    #>
    param($Key, [string]$AgentHome = $script:AgentHome)

    $folder, $container = $script:VisionMount -split ':', 2
    [pscustomobject]@{ Host = (Join-Path (Join-Path $AgentHome $folder) $Key.Name); Container = $container }
}

function Get-CoderHarnessMount {
    <#
    .SYNOPSIS
        The host:container bind mount of cdh's settings.
    #>
    param([string]$AgentHome = $script:AgentHome)

    $folder, $container = $script:HarnessMount -split ':', 2
    [pscustomobject]@{ Host = (Join-Path $AgentHome $folder); Container = $container }
}

# The names the CODER_LLM_* settings replaced; a .env that still sets one is
# told so rather than silently ignored.
$script:RetiredProviderVars = @(
    'CODER_PROVIDER','GENAI_BASE_URL','GENAI_API_KEY',
    'OPENAI_API_KEY','AZURE_OPENAI_API_KEY','AZURE_OPENAI_BASE_URL','OLLAMA_BASE_URL',
    'OPENCODE_MODEL'
)

function Split-CoderList {
    # Empty fields are kept, so "a,,b" is three slots: positions are what pair
    # CODER_LLM_NAMES with its URL and key.
    param([string]$Value)
    if (-not $Value) { return ,@() }
    ,@($Value -split ',' | ForEach-Object { $_.Trim() })
}

function Get-CoderProviderGap {
    <#
    .SYNOPSIS
        Names the ways the CODER_LLM_* lists do not line up.
    .DESCRIPTION
        Mirrors the checks the boot-time renderers make, where a bad slot
        is skipped and the endpoint simply never appears. Pure. Returns $null when the lists are consistent, otherwise
        an object whose Problems holds one message per issue.
    #>
    param($ContainerEnv)

    if ($null -eq $ContainerEnv) { return $null }
    $names = Split-CoderList $ContainerEnv['CODER_LLM_NAMES']
    $urls  = Split-CoderList $ContainerEnv['CODER_LLM_URLS']
    $keys  = Split-CoderList $ContainerEnv['CODER_LLM_KEYS']
    $problems = [System.Collections.Generic.List[string]]::new()

    if ($names.Count -eq 0) {
        $problems.Add('CODER_LLM_NAMES is empty - there is no model provider')
        return [pscustomobject]@{ Problems = $problems.ToArray() }
    }
    if ($names.Count -ne $urls.Count) {
        $problems.Add("CODER_LLM_NAMES has $($names.Count) entries but CODER_LLM_URLS has $($urls.Count)")
    }
    if ($keys.Count -gt $names.Count) {
        $problems.Add("CODER_LLM_KEYS has $($keys.Count) entries but CODER_LLM_NAMES has $($names.Count)")
    }
    $seen = @{}
    for ($i = 0; $i -lt $names.Count; $i++) {
        $n = $names[$i]
        $u = if ($i -lt $urls.Count) { $urls[$i] } else { '' }
        if ($n -cnotmatch '^[a-z0-9][a-z0-9_-]*$') {
            $problems.Add("slot $($i + 1): '$n' is not a valid provider name (lowercase letters, digits, - and _)")
            continue
        }
        if ($seen.ContainsKey($n)) { $problems.Add("slot $($i + 1): '$n' is listed twice"); continue }
        $seen[$n] = $true
        if ($u -and $u -notmatch '^https?://\S+$') {
            $problems.Add("slot $($i + 1) ($n): '$u' is not an http(s):// URL")
        }
    }
    if ($problems.Count -eq 0) { return $null }
    [pscustomobject]@{ Problems = $problems.ToArray() }
}

function Get-CoderRetiredVars {
    # .env only: a shell that exports OPENAI_API_KEY for some other tool is not
    # a stale coder setting.
    param($DotEnv)
    if ($null -eq $DotEnv) { return @() }
    @($script:RetiredProviderVars | Where-Object { $DotEnv.Contains($_) -and $DotEnv[$_] })
}

function Show-CoderProviderGap {
    <#
    .SYNOPSIS
        Says so, at the one moment it can still be acted on cheaply.
    .DESCRIPTION
        Called only when a container is about to be CREATED. A container keeps
        the environment it was born with, so this is the last point before the
        fix costs a `coder clean`.
    #>
    param($ContainerEnv, $DotEnv)

    $retired = Get-CoderRetiredVars -DotEnv $DotEnv
    if ($retired) {
        Write-Warning ("{0} still sets {1}, which no longer do anything" -f (Get-CoderDotEnvPath), ($retired -join ', '))
        Write-Host '  Providers are now CODER_LLM_NAMES / CODER_LLM_URLS / CODER_LLM_KEYS and CODER_LLM_MODEL - see .env.example.' -ForegroundColor Yellow
    }

    $gap = Get-CoderProviderGap -ContainerEnv $ContainerEnv
    if (-not $gap) { return }

    foreach ($p in $gap.Problems) { Write-Warning $p }
    Write-Host '  The container will start, but the agents will be missing those endpoints.' -ForegroundColor Yellow
    Write-Host "  Fix them in $(Get-CoderDotEnvPath), then: coder clean; coder start" -ForegroundColor DarkGray
}

function Compare-CoderEnvDrift {
    <#
    .SYNOPSIS
        Names the pass-through variables an existing container would be created
        with differently today.
    .DESCRIPTION
        Pure, and takes both environments as plain "NAME=value" arrays so the
        two `docker inspect` calls stay in the caller.

        The image environment is not decoration. `docker run` without -e leaves
        the image's own ENV in force, so "the user deleted the line from .env"
        means a fresh container gets the IMAGE default, not nothing. Comparing
        only against what we would pass reports that case as no change - which
        is the same shape as the bug this whole thing exists to fix, one level
        up.
    #>
    param([string[]]$ContainerEnv, [string[]]$ImageEnv, $Wanted)

    $toMap = {
        param($pairs)
        $h = @{}
        foreach ($p in $pairs) {
            if ($null -eq $p) { continue }
            $i = $p.IndexOf('=')
            if ($i -lt 1) { continue }
            $h[$p.Substring(0, $i)] = $p.Substring($i + 1)
        }
        $h
    }
    $have  = & $toMap $ContainerEnv
    $image = & $toMap $ImageEnv

    foreach ($name in $script:PassThroughVars) {
        $now = $null
        if ($null -ne $Wanted -and $Wanted.Contains($name)) { $now = $Wanted[$name] }
        elseif ($image.ContainsKey($name))                  { $now = $image[$name] }

        $was = if ($have.ContainsKey($name)) { $have[$name] } else { $null }
        if ($now -eq $was) { continue }

        # Absent is reported before secret: "(set) -> (changed)" for a variable
        # the container never had would be a lie, and the whole point of the
        # warning is telling someone what is actually different.
        $secret = $name -match $script:SecretVarPattern
        [pscustomobject]@{
            Name = $name
            From = if ($null -eq $was) { '(unset)' } elseif ($secret) { '(set)' } else { $was }
            To   = if ($null -eq $now) { '(unset)' } elseif (-not $secret) { $now }
                   elseif ($null -eq $was) { '(set)' } else { '(changed)' }
        }
    }
}

function Show-CoderEnvDrift {
    <#
    .SYNOPSIS
        Warns when an existing container holds settings .env no longer agrees with.
    .DESCRIPTION
        A container's environment is fixed at creation. `docker start` and
        `docker restart` both re-run the entrypoint with the ORIGINAL values, and
        so does pulling a newer image, so editing .env changes nothing until the
        container is recreated. That is a genuinely confusing failure: every
        obvious move looks like it should have worked, and none of them say why.

        Diagnosis only. Recreating means `coder clean`, which takes a
        session in flight down with it - not a trade to make on someone's behalf
        as a side effect of `coder start`.
    #>
    param([string]$Name, $DotEnv, [string]$Image)

    if (-not $Image) { $Image = Resolve-CoderImage -DotEnv $DotEnv }
    $cEnv = docker inspect --format '{{json .Config.Env}}' $Name 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $cEnv) { return }
    $iEnv = docker image inspect --format '{{json .Config.Env}}' $Image 2>$null
    if ($LASTEXITCODE -ne 0) { $iEnv = $null }

    try {
        $container = @($cEnv | ConvertFrom-Json)
        $image     = if ($iEnv) { @($iEnv | ConvertFrom-Json) } else { @() }
    } catch {
        return   # an inspect format we do not understand is not worth a warning
    }

    $drift = @(Compare-CoderEnvDrift -ContainerEnv $container -ImageEnv $image `
                                     -Wanted (Get-CoderContainerEnv -DotEnv $DotEnv))
    if (-not $drift) { return }

    Write-Warning "$Name was created with settings that no longer match $(Get-CoderDotEnvPath):"
    foreach ($d in $drift) {
        Write-Host ("    {0}: {1} -> {2}" -f $d.Name, $d.From, $d.To) -ForegroundColor Yellow
    }
    Write-Host '  A container keeps the environment it was created with. To apply these:' -ForegroundColor DarkGray
    Write-Host '    coder clean; coder start' -ForegroundColor DarkGray
}

# ---------------------------------------------------------------- identity --
function Resolve-CoderRealPath {
    # A folder's physical path: links and junctions followed, short names (RUNNER~1) spelled out
    # and the letter case the disk has, whatever was typed. The container's view of a Windows
    # folder is case-sensitive, so a session folder has to be spelled as it really is.
    param([string]$Path, [int]$Depth = 0)
    $root = [IO.Path]::GetPathRoot($Path)
    $at   = $root
    foreach ($part in ($Path.Substring($root.Length) -split '[\\/]')) {
        if (-not $part) { continue }
        $next = Join-Path $at $part
        try {
            if ($IsWindows) { $next = @([IO.Directory]::GetFileSystemEntries($at, $part))[0] ?? $next }
            $link = [IO.Directory]::ResolveLinkTarget($next, $true)
            if ($link -and $Depth -lt 20) { $next = Resolve-CoderRealPath $link.FullName ($Depth + 1) }
        } catch { Write-Verbose "cannot look into ${at}: $($_.Exception.Message)" }
        $at = $next
    }
    $at
}

function Get-CoderKey {
    <#
    .SYNOPSIS
        Derives the user's container identity from their profile folder.
    .DESCRIPTION
        One container serves every folder, so the key is the user's profile and never the current
        folder; Get-CoderSessionDir says where in the container a session opens. Returns the
        container name, mount point, hash and base ports. The hash is SHA256 of the lowercased
        physical path, truncated to 8 hex characters, which keeps two users of one Docker daemon
        apart. Pure - it touches no state and starts nothing.
    .PARAMETER ProfilePath
        The profile folder. Defaults to %USERPROFILE%.
    .EXAMPLE
        Get-CoderKey
    #>
    [CmdletBinding()]
    param([AllowEmptyString()][string]$ProfilePath = $script:HomeDir)

    if ([string]::IsNullOrWhiteSpace($ProfilePath)) { throw 'the user profile (USERPROFILE) is not set, so there is nothing to mount.' }
    if ($ProfilePath -match '^[\\/]{2}') { throw "the user profile (USERPROFILE) is a network folder, which Docker Desktop cannot mount: $ProfilePath" }
    if (-not [IO.Path]::IsPathFullyQualified($ProfilePath) -or -not (Test-Path -LiteralPath $ProfilePath -PathType Container)) {
        throw "the user profile (USERPROFILE) is not a folder: $ProfilePath"
    }
    $full = (Resolve-CoderRealPath $ProfilePath).TrimEnd('\','/')
    if ($full -match '^[\\/]{2}') { throw "the user profile (USERPROFILE) leads to a network folder, which Docker Desktop cannot mount: $full" }
    if ($full -eq [IO.Path]::GetPathRoot("$full/").TrimEnd('\','/')) {
        throw "the user profile (USERPROFILE) is a whole disk, and coder does not mount one: $ProfilePath"
    }
    $sha  = [System.Security.Cryptography.SHA256]::HashData(
                [Text.Encoding]::UTF8.GetBytes($full.ToLowerInvariant()))
    $h8   = ([System.BitConverter]::ToString($sha) -replace '-','').Substring(0,8).ToLowerInvariant()

    [pscustomobject]@{
        Path     = $full
        Hash     = $h8
        Safe     = 'coder'
        Name     = "coder-home-$h8"
        Mount    = $script:HomeMount
        BasePort = $script:PortBase + [int]([Convert]::ToUInt32($h8,16) % $script:PortSpan)
        VisionBasePort = $script:VisionPortBase + [int]([Convert]::ToUInt32($h8,16) % $script:VisionPortSpan)
        HarnessBasePort = $script:HarnessPortBase + [int]([Convert]::ToUInt32($h8,16) % $script:HarnessPortSpan)
    }
}

function Get-CoderProfileRelative {
    # A physical path relative to the profile, with forward slashes: '' for the profile itself,
    # nothing for a folder outside it. Whole segments, so C:\Users\al is not in C:\Users\alice.
    param($Key, [string]$RealPath)
    $full = $RealPath.TrimEnd('\','/') + [IO.Path]::DirectorySeparatorChar
    $base = $Key.Path + [IO.Path]::DirectorySeparatorChar
    if (-not $full.StartsWith($base, [StringComparison]::OrdinalIgnoreCase)) { return $null }
    $rest = $full.Substring($base.Length).TrimEnd('\','/')
    if ($IsWindows) { $rest.Replace('\','/') } else { $rest }
}

function Get-CoderSessionDir {
    <#
    .SYNOPSIS
        The container's path of a host folder, which is where a session opens.
    .DESCRIPTION
        The same place under the profile's mount, or the mount itself for a folder outside the
        profile, inside a hidden credential folder, or not on the file system at all (HKLM:).
    #>
    param($Key, [string]$Path)
    if ($Path) {
        $at = Resolve-Path -LiteralPath $Path -ErrorAction SilentlyContinue
        if (-not $at -or -not (Test-Path -LiteralPath $at.ProviderPath -PathType Container)) { throw "Folder not found: $Path" }
    } else { $at = $PWD }
    if ($at.Provider.Name -ne 'FileSystem' -or -not (Test-Path -LiteralPath $at.ProviderPath -PathType Container)) { return $Key.Mount }
    $rest = Get-CoderProfileRelative -Key $Key -RealPath (Resolve-CoderRealPath $at.ProviderPath)
    if (-not $rest) { return $Key.Mount }
    foreach ($d in Get-CoderHiddenDir -Key $Key) {
        if ("$rest/".StartsWith("$d/", [StringComparison]::OrdinalIgnoreCase)) { return $Key.Mount }
    }
    "$($Key.Mount)/$rest"
}

function Get-CoderHiddenDir {
    # The folders to hide, relative to the profile. Only those that exist: docker creates a
    # missing mount point, and here that would be on the host. A linked one is hidden where its
    # files are. Coder's own state folder is among them for its .env, which holds the LLM keys,
    # and the browser broker's master token.
    param($Key)
    $found = foreach ($d in @($script:HiddenDirs) + @($script:HiddenDirsOs) + @($script:StateDir)) {
        $p = if ([IO.Path]::IsPathFullyQualified($d)) { $d } else { Join-Path $Key.Path $d }
        if (Test-Path -LiteralPath $p -PathType Container) {
            Get-CoderProfileRelative -Key $Key -RealPath (Resolve-CoderRealPath $p)
        }
    }
    $list = [string[]]@($found | Where-Object { $_ } | Select-Object -Unique)
    [Array]::Sort($list, [StringComparer]::Ordinal)
    $list
}

function Get-CoderHideCredential {
    # on or off: the .env, then the session, then on.
    param($DotEnv)
    $v = Get-CoderSetting -DotEnv $DotEnv -Name 'CODER_HIDE_CREDENTIALS'
    if (-not $v) { return 'on' }
    $v = $v.ToLowerInvariant()
    if ($v -notin 'on', 'off') { throw "CODER_HIDE_CREDENTIALS must be on or off (got '$v')" }
    $v
}

function Show-CoderHiddenDrift {
    # What a container hides is fixed when it is created, so a credential folder that appeared
    # since, or a changed setting, is said out loud.
    param($Key, $DotEnv)
    $json = docker inspect --format '{{json .Config.Labels}}' $Key.Name 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $json) { return }
    $label = ("$json" | ConvertFrom-Json).PSObject.Properties['coder.hidden']
    $have  = if ($label) { "$($label.Value)" } else { '' }
    if ((Get-CoderHideCredential -DotEnv $DotEnv) -eq 'off') {
        if ($have -eq 'off') { return }
        Write-Host "$($Key.Name) still hides your credential folders, as it was created with CODER_HIDE_CREDENTIALS=on." -ForegroundColor Yellow
    } else {
        $new = @(Get-CoderHiddenDir -Key $Key | Where-Object { ($have -split '\|') -notcontains $_ })
        if (-not $new) { return }
        Write-Warning "agents in $($Key.Name) can read these credential folders, which it was created without hiding: $($new -join ', ')"
    }
    Write-Host '  To apply this: coder clean; coder start' -ForegroundColor DarkGray
}

function Get-CoderContainerSshPort {
    # The port docker published, which is the truth; the state file is only a record of it.
    # Nothing unless the container is running.
    param([string]$Name)
    foreach ($line in @(docker port $Name 22/tcp 2>$null)) {
        if ("$line" -match '^127\.0\.0\.1:(\d+)$') { return [int]$Matches[1] }
    }
}

function Show-CoderOldContainer {
    # Containers from the one-per-folder version. Nothing reaches them any more, but one may
    # hold work, so they are named and never removed.
    $old = @(docker ps -a --filter 'label=coder.managed=1' --format '{{.Names}}\t{{.Labels}}' 2>$null | ForEach-Object {
        $n, $labels = "$_" -split "`t", 2
        if ($n -and "$labels" -notmatch '(?:^|,)coder\.scope=home(?:,|$)') { $n }
    })
    if (-not $old) { return }
    Write-Host 'coder now uses one container for all your folders. These older ones are no longer used:' -ForegroundColor Yellow
    Write-Host "    $($old -join ' ')" -ForegroundColor Yellow
    Write-Host "  When you need nothing inside them any more: docker rm -f $($old -join ' ')" -ForegroundColor DarkGray
}

function Test-CoderPortFree {
    param([int]$Port)
    try {
        $l = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $Port)
        $l.Start(); $l.Stop(); return $true
    } catch { return $false }
}

# A record's port by field name. Under StrictMode a missing property throws,
# and a record saved before visionPort existed has none.
function Get-CoderRecordPort {
    param($Record, [string]$Field)
    if ($Record -and $Record.PSObject.Properties[$Field] -and $Record.$Field) { [int]$Record.$Field }
}

function Resolve-CoderPort {
    param($Key, $State, [ValidateSet('ssh','vision','harness')][string]$Kind = 'ssh')
    $field, $base, $span, $start = switch ($Kind) {
        'vision'  { 'visionPort', $script:VisionPortBase, $script:VisionPortSpan, $Key.VisionBasePort }
        'harness' { 'harnessPort', $script:HarnessPortBase, $script:HarnessPortSpan, $Key.HarnessBasePort }
        default   { 'sshPort', $script:PortBase, $script:PortSpan, $Key.BasePort }
    }
    $rec = $State.projects.PSObject.Properties | Where-Object Name -eq $Key.Hash
    $p = if ($rec) { Get-CoderRecordPort $rec.Value $field }
    if ($p) {
        # Reuse if free, or if our own container already holds it.
        if ((Test-CoderPortFree $p) -or (Get-CoderStatus $Key.Name) -eq 'running') { return $p }
    }
    # projects can be an empty object on first run, where .Properties.Value
    # does not exist - hence the explicit enumeration and null filter.
    $taken = @()
    foreach ($prop in $State.projects.PSObject.Properties) {
        $t = Get-CoderRecordPort $prop.Value $field
        if ($t) { $taken += $t }
    }
    for ($i = 0; $i -lt $span; $i++) {
        $p = $base + ((($start - $base) + $i) % $span)
        if ($taken -notcontains $p -and (Test-CoderPortFree $p)) { return $p }
    }
    throw "No free port in $base-$($base + $span - 1)"
}

# The Vision port a container was created with. A publish is fixed at
# creation, so the label outlives a lost or pre-Vision state record. JSON for
# the reason Test-CoderImageHarness gives.
function Get-CoderVisionLabel {
    param([string]$Name)
    $json = docker inspect --format '{{json .Config.Labels}}' $Name 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $json) { return $null }
    $labels = "$json" | ConvertFrom-Json
    $label  = if ($labels) { $labels.PSObject.Properties['coder.vision.port'] } else { $null }
    if ($label -and "$($label.Value)" -match '^\d+$') { [int]$label.Value }
}

# The state record's visionPort, else the container's label; nothing for a
# container created before Vision was published.
function Get-CoderVisionPort {
    param($Key, $State)
    $rec = $State.projects.PSObject.Properties | Where-Object Name -eq $Key.Hash
    $p = if ($rec) { Get-CoderRecordPort $rec.Value 'visionPort' }
    if ($p) { return $p }
    Get-CoderVisionLabel $Key.Name
}

function Get-CoderHarnessLabel {
    param([string]$Name)
    $json = docker inspect --format '{{json .Config.Labels}}' $Name 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $json) { return $null }
    $labels = "$json" | ConvertFrom-Json
    $label  = if ($labels) { $labels.PSObject.Properties['coder.harness.port'] } else { $null }
    if ($label -and "$($label.Value)" -match '^\d+$') { [int]$label.Value }
}

function Get-CoderHarnessPort {
    param($Key, $State)
    $rec = $State.projects.PSObject.Properties | Where-Object Name -eq $Key.Hash
    $p = if ($rec) { Get-CoderRecordPort $rec.Value 'harnessPort' }
    if ($p) { return $p }
    Get-CoderHarnessLabel $Key.Name
}

function Get-CoderHarnessWebUrl {
    <#
    .SYNOPSIS
        The Harness web UI URL with its access token, from the coder-harness-web the image starts
        at boot. cdh web mints a new token on every start, so it is read back each time. Returns
        $null when the UI is not running, and 'unsupported' for an image whose launcher predates
        `url` and would run the server in the foreground instead.
    #>
    param([string]$Name, [int]$Tries = 30)
    docker exec $Name grep -q HARNESS_WEB_PIDFILE /usr/local/bin/coder-harness-web 2>$null
    if ($LASTEXITCODE -ne 0) { return 'unsupported' }
    for ($i = 0; $i -lt $Tries; $i++) {
        $u = docker exec -u coder $Name coder-harness-web url 2>$null
        if ($LASTEXITCODE -eq 0 -and $u) { return ([string]$u).Trim() }
        # Exit 3 is "not running": past the first seconds after boot it is an answer.
        if ($LASTEXITCODE -eq 3 -and $i -ge 6) { return $null }
        Start-Sleep -Milliseconds 500
    }
    return $null
}

function Test-CoderHostOsFlag {
    <#
    .SYNOPSIS
        Whether the container was created with CODER_HOST_OS=windows, which New-CoderContainer
        passes so the image keeps cdh's credentials off the ~/.coder/cdh mount. A container keeps
        the environment it was created with, so one created before the flag lacks it.
    #>
    param([string]$Name)
    $envLines = docker inspect $Name --format '{{range .Config.Env}}{{println .}}{{end}}' 2>$null
    # A failed inspect proves nothing; never tell the user to recreate a container on a hiccup.
    if ($LASTEXITCODE -ne 0) { return $true }
    return [bool](@($envLines) -contains 'CODER_HOST_OS=windows')
}

function Show-CoderHarnessUrl {
    param([string]$Name, $Port)
    if (-not $Port) {
        Write-Host "Harness: $Name has no Harness port (created before it was published); coder clean; coder start" -ForegroundColor DarkGray
        return
    }
    $u = Get-CoderHarnessWebUrl -Name $Name
    if ($u -eq 'unsupported') { Write-Host "Harness: http://127.0.0.1:$Port (start it in the container with coder-harness-web)" -ForegroundColor Green }
    elseif ($u) { Write-Host "Harness: $u" -ForegroundColor Green }
    else { Write-Host "Harness: http://127.0.0.1:$Port is not running; in the container: coder-harness-web" -ForegroundColor Yellow }
    if ($IsWindows) { Write-Host '  coder browser  opens it in the debuggable Edge window' -ForegroundColor DarkGray }
    if (-not (Test-CoderHostOsFlag -Name $Name)) {
        Write-Host "Harness: $Name was created before CODER_HOST_OS existed, so its login answers 503; recreate it: coder clean; coder start" -ForegroundColor DarkGray
    }
}

function Show-CoderVisionUrl {
    param([string]$Name, $Port)
    if ($Port) { Write-Host "Vision: http://localhost:$Port" -ForegroundColor Green; return }
    Write-Warning "$Name was created before Vision was published, so it has no Vision port."
    Write-Host '  A container keeps the ports it was created with. To recreate it: coder clean; coder start' -ForegroundColor DarkGray
}

# ---------------------------------------------------------- browser broker --
# Agents in a container drive a real, visible Edge on this host - the one the
# user signs in to with their CAC - through the broker in
# dep/windows/browser-broker (installed beside the module as browser-broker/).
# One broker per user. This module starts it, hands each container its own
# token in /run/coder/broker.json, and answers `coder browser` and
# `coder broker`. Windows only: elsewhere CODER_BROWSER=auto means the
# container's own headless Chromium.
#
# The broker's C# core is never loaded into this session: the wrapper starts
# the broker by running its script, and derives tokens with a plain HMAC that
# dep/scripts/test.ps1 checks against the broker's own.
$script:BrokerStateDir   = Join-Path $script:StateDir 'browser'
$script:BrokerPort       = 19220
# Set only by the checks, to a stub; the broker otherwise finds docker on PATH.
$script:BrokerDockerPath = $null
$script:BrokerRunKey     = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$script:BrokerRunValue   = 'CoderBrowserBroker'
$script:BrokerHttp       = $null

function Get-CoderBrokerScript {
    # Installed: beside the module. Checkout: dep/windows/browser-broker, a sibling of the module folder.
    foreach ($dir in (Join-Path $PSScriptRoot 'browser-broker'), (Join-Path (Split-Path $PSScriptRoot -Parent) 'browser-broker')) {
        $f = Join-Path $dir 'coder-browser-broker.ps1'
        if (Test-Path -LiteralPath $f) { return $f }
    }
    $null
}

function Get-CoderBrowserMode {
    # CODER_BROWSER: auto (the host broker when there is one, else headless Chromium in the
    # container), host (the host broker or a clear failure), local (never the host broker).
    param($DotEnv)
    $v = Get-CoderSetting -DotEnv $DotEnv -Name 'CODER_BROWSER'
    if (-not $v) { return 'auto' }
    $v = $v.ToLowerInvariant()
    if ($v -notin 'auto', 'host', 'local') { throw "CODER_BROWSER must be auto, host or local (got '$v')" }
    $v
}

function Get-CoderBrowserProfile {
    # CODER_BROWSER_PROFILE: project (one Edge window and profile per project) or shared (one
    # for every project). A host setting: it is the mode the one broker runs in, so a change
    # takes effect at the next broker start (coder broker stop, then coder).
    param($DotEnv)
    $v = Get-CoderSetting -DotEnv $DotEnv -Name 'CODER_BROWSER_PROFILE'
    if (-not $v) { return 'project' }
    $v = $v.ToLowerInvariant()
    if ($v -notin 'project', 'shared') { throw "CODER_BROWSER_PROFILE must be project or shared (got '$v')" }
    $v
}

function Get-CoderBrokerToken {
    # HMAC-SHA256(master, "container:<name>"), lowercase hex: the broker's Tokens.ForContainer.
    param([string]$Master, [string]$Container)
    $h = [Security.Cryptography.HMACSHA256]::new([Text.Encoding]::UTF8.GetBytes($Master))
    try { [Convert]::ToHexString($h.ComputeHash([Text.Encoding]::UTF8.GetBytes("container:$Container"))).ToLowerInvariant() }
    finally { $h.Dispose() }
}

function Get-CoderBrokerState {
    # broker.json, or $null. The broker replaces it by rename, so a read never sees half a file.
    $f = Join-Path $script:BrokerStateDir 'broker.json'
    if (-not (Test-Path -LiteralPath $f)) { return $null }
    try { Get-Content -LiteralPath $f -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop } catch { $null }
}

function Invoke-CoderBrokerApi {
    # One request to the broker with the master token. HttpClient rather than Invoke-RestMethod,
    # whose whole-second -TimeoutSec is too coarse for the 500 ms the health check allows.
    param($State, [string]$Method = 'GET', [string]$Path, $Body, [int]$TimeoutMs = 10000, [switch]$Anonymous)
    if (-not $script:BrokerHttp) {
        $script:BrokerHttp = [Net.Http.HttpClient]::new()
        $script:BrokerHttp.Timeout = [Threading.Timeout]::InfiniteTimeSpan
    }
    $req = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::new($Method), "http://127.0.0.1:$($State.port)$Path")
    if (-not $Anonymous) { $null = $req.Headers.TryAddWithoutValidation('Authorization', "Bearer $($State.masterToken)") }
    if ($null -ne $Body) { $req.Content = [Net.Http.StringContent]::new(($Body | ConvertTo-Json -Compress), [Text.Encoding]::UTF8, 'application/json') }
    $cts = [Threading.CancellationTokenSource]::new($TimeoutMs)
    try {
        $resp = $script:BrokerHttp.SendAsync($req, $cts.Token).GetAwaiter().GetResult()
        $text = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        $json = try { $text | ConvertFrom-Json } catch { $null }
        [pscustomobject]@{ Status = [int]$resp.StatusCode; Json = $json }
    } finally { $cts.Dispose(); $req.Dispose() }
}

function Get-CoderBrokerHealth {
    # The /health answer of the broker broker.json names, or $null when nothing answers in time.
    param($State, [int]$TimeoutMs = 500)
    if (-not $State -or -not $State.port) { return $null }
    try {
        $r = Invoke-CoderBrokerApi -State $State -Path '/health' -TimeoutMs $TimeoutMs -Anonymous
        if ($r.Status -eq 200) { $r.Json }
    } catch { $null }
}

function Get-CoderBrokerProblem {
    # Why a running broker cannot open Edge (policy, no browser), or $null.
    param($Health)
    if (-not $Health -or $Health.ok) { return $null }
    $reason = $Health.PSObject.Properties['reason']; $detail = $Health.PSObject.Properties['detail']
    $text = if ($reason) { "$($reason.Value)" } else { 'unknown' }
    if ($detail -and $detail.Value) { $text += " ($($detail.Value))" }
    $text
}

function Start-CoderBrowserBroker {
    <#
    .SYNOPSIS
        Returns the running broker, starting it first when nothing answers.
    .DESCRIPTION
        The broker is started by its own script with -Detach, which creates it through
        Win32_Process.Create: terminal hosts run their shells in a job object, and a
        Start-Process child would die with the terminal. Started says whether this call
        started it, which is when every running container needs its token again.
    #>
    param($DotEnv)
    if (-not $IsWindows) { throw 'the host browser broker runs on Windows hosts only' }
    $s = Get-CoderBrokerState
    $h = Get-CoderBrokerHealth -State $s
    if ($h) { return [pscustomobject]@{ Started = $false; State = $s; Health = $h } }

    $entry = Get-CoderBrokerScript
    if (-not $entry) { throw 'its script is missing; reinstall with install-windows.ps1' }
    $argv = @('-NoProfile', '-NonInteractive', '-File', $entry, '-StateDirectory', $script:BrokerStateDir,
              '-Port', $script:BrokerPort, '-Mode', (Get-CoderBrowserProfile -DotEnv $DotEnv), '-Detach')
    if ($script:BrokerDockerPath) { $argv += @('-Docker', $script:BrokerDockerPath) }
    $out = & (Join-Path $PSHOME 'pwsh.exe') @argv 2>&1
    if ($LASTEXITCODE -ne 0) { throw "it did not start: $((@($out) | ForEach-Object { "$_" }) -join ' ')" }
    $s = Get-CoderBrokerState
    $h = Get-CoderBrokerHealth -State $s -TimeoutMs 2000
    if (-not $h) { throw "it started but does not answer on 127.0.0.1:$(if ($s) { $s.port })" }
    [pscustomobject]@{ Started = $true; State = $s; Health = $h }
}

function Sync-CoderBrokerToken {
    <#
    .SYNOPSIS
        Writes /run/coder/broker.json into one container: the broker's URL and that
        container's own token. Through stdin, never argv, so the token is in no process
        list and no `docker inspect`. Replaced by rename, readable by coder alone.
        Then `coder-harness-web browser-sync`, where the image has it: the Harness started
        its playwright server at boot, before this file, and that moves it onto the broker
        (or onto a rotated token). An older image without the command is not a failure.
    #>
    param([string]$Name, $State)
    $json = [ordered]@{
        url       = "http://host.docker.internal:$($State.port)"
        container = $Name
        token     = Get-CoderBrokerToken -Master $State.masterToken -Container $Name
        version   = 1
    } | ConvertTo-Json -Compress
    $json | docker exec -i -u coder $Name sh -c 'umask 077; mkdir -p /run/coder && cat > /run/coder/broker.json.tmp && mv /run/coder/broker.json.tmp /run/coder/broker.json && { command -v coder-harness-web >/dev/null 2>&1 && coder-harness-web browser-sync >/dev/null 2>&1; true; }' 2>$null
    if ($LASTEXITCODE -ne 0) { throw "could not write /run/coder/broker.json in $Name" }
}

function Get-CoderRunningContainerName {
    @(docker ps --filter 'label=coder.managed=1' --filter 'status=running' --format '{{.Names}}' 2>$null | Where-Object { $_ })
}

function Sync-CoderBrokerTokenAll {
    # Every running coder container, plus any named: after a broker start or a rotate.
    param($State, [string[]]$Also = @())
    foreach ($n in @(@(Get-CoderRunningContainerName) + $Also | Where-Object { $_ } | Select-Object -Unique)) {
        try { Sync-CoderBrokerToken -Name $n -State $State }
        catch { Write-Host "  browser broker: $($_.Exception.Message)" -ForegroundColor DarkGray }
    }
}

function Connect-CoderBrowserBroker {
    <#
    .SYNOPSIS
        The `coder start` hook: makes sure the broker runs and that this container holds
        its token. Never fatal - the container works without it, with headless Chromium.
    #>
    param([string]$Name, $DotEnv)
    try {
        if ((Get-CoderBrowserMode -DotEnv $DotEnv) -eq 'local' -or -not $IsWindows) { return }
        $b = Start-CoderBrowserBroker -DotEnv $DotEnv
        if ($b.Started) {
            Sync-CoderBrokerTokenAll -State $b.State -Also $Name
            Write-Host "browser broker started on 127.0.0.1:$($b.State.port)" -ForegroundColor DarkGray
        } else {
            Sync-CoderBrokerToken -Name $Name -State $b.State
        }
        $problem = Get-CoderBrokerProblem $b.Health
        if ($problem) { Write-Host "browser broker cannot open Edge: $problem; agents will use local headless Chromium" -ForegroundColor DarkGray }
    } catch {
        Write-Host "browser broker unavailable: $($_.Exception.Message); agents will use local headless Chromium" -ForegroundColor DarkGray
    }
}

function Remove-CoderBrokerContainer {
    # Teardown: the broker closes the containers' agent tabs and forgets them. Only when a
    # broker answers within 500 ms; it notices a stopped container within a minute anyway.
    param([string[]]$Name)
    if (-not $IsWindows -or -not $Name) { return }
    $s = Get-CoderBrokerState
    if (-not (Get-CoderBrokerHealth -State $s)) { return }
    foreach ($n in $Name) {
        try { $null = Invoke-CoderBrokerApi -State $s -Method DELETE -Path "/v1/admin/containers/$n" -TimeoutMs 500 } catch { }
    }
}

function Stop-CoderBrowserBroker {
    # Asks the broker to shut down (it closes the Edge windows it started) and waits for it to exit.
    $s = Get-CoderBrokerState
    if (-not (Get-CoderBrokerHealth -State $s)) { return $false }
    $null = Invoke-CoderBrokerApi -State $s -Method POST -Path '/v1/admin/shutdown' -TimeoutMs 5000
    $deadline = (Get-Date).AddSeconds(20)
    while ($s.pid -and (Get-Process -Id $s.pid -ErrorAction SilentlyContinue) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 200 }
    $true
}

function Invoke-CoderBroker {
    # `coder broker <verb>`.
    param([string[]]$Words)
    $usage = 'usage: coder broker status|stop|start|rotate|autostart on|off'
    $w = @($Words | Where-Object { $_ } | ForEach-Object { "$_".ToLowerInvariant() })
    $verb = if ($w.Count) { $w[0] } else { 'status' }
    if (-not $IsWindows -and $verb -ne 'status') { throw 'the host browser broker runs on Windows hosts only' }
    switch ($verb) {
        'status' {
            $s = Get-CoderBrokerState
            $h = Get-CoderBrokerHealth -State $s
            if (-not $h) {
                return [pscustomobject]@{ PSTypeName = 'Coder.BrokerStatus'; Running = $false; Port = $null; Pid = $null; Mode = $null; Problem = $null; Instances = @(); Containers = @() }
            }
            $st = (Invoke-CoderBrokerApi -State $s -Path '/v1/admin/status').Json
            [pscustomobject]@{
                PSTypeName = 'Coder.BrokerStatus'; Running = $true; Port = $s.port; Pid = $s.pid; Mode = $st.mode
                Problem = Get-CoderBrokerProblem $h; Instances = @($st.instances); Containers = @($st.containers)
            }
        }
        'start' {
            $b = Start-CoderBrowserBroker -DotEnv (Get-CoderDotEnv)
            if ($b.Started) { Sync-CoderBrokerTokenAll -State $b.State }
            Write-Host "browser broker $(if ($b.Started) { 'started' } else { 'already running' }) on 127.0.0.1:$($b.State.port)" -ForegroundColor Green
        }
        'stop' {
            if (Stop-CoderBrowserBroker) { Write-Host 'browser broker stopped' -ForegroundColor Green }
            else { Write-Host 'browser broker is not running' -ForegroundColor DarkGray }
        }
        'rotate' {
            # The old token stays valid until the broker restarts, so: stop, rotate, start, re-sync.
            $null = Stop-CoderBrowserBroker
            $entry = Get-CoderBrokerScript
            if (-not $entry) { throw 'the broker script is missing; reinstall with install-windows.ps1' }
            $out = & (Join-Path $PSHOME 'pwsh.exe') -NoProfile -NonInteractive -File $entry -StateDirectory $script:BrokerStateDir -Rotate 2>&1
            if ($LASTEXITCODE -ne 0) { throw "could not rotate the broker token: $((@($out) | ForEach-Object { "$_" }) -join ' ')" }
            $b = Start-CoderBrowserBroker -DotEnv (Get-CoderDotEnv)
            Sync-CoderBrokerTokenAll -State $b.State
            Write-Host "new broker token; running containers have it, stopped ones get it at their next coder start" -ForegroundColor Green
        }
        'autostart' {
            $how = if ($w.Count -gt 1) { $w[1] } else { '' }
            if ($how -eq 'on') {
                # Through the module, not a path into it: the versioned module folder moves on every install.
                $cmd = "`"$(Join-Path $PSHOME 'pwsh.exe')`" -NoProfile -NonInteractive -WindowStyle Hidden -Command " +
                       "`"`$env:CODER_NO_SPLASH='1'; Import-Module posh-codeWrapper; Invoke-Coder broker start`""
                if (-not (Test-Path $script:BrokerRunKey)) { $null = New-Item -Path $script:BrokerRunKey -Force }
                Set-ItemProperty -Path $script:BrokerRunKey -Name $script:BrokerRunValue -Value $cmd
                Write-Host 'the browser broker now starts when you sign in to Windows' -ForegroundColor Green
            } elseif ($how -eq 'off') {
                Remove-ItemProperty -Path $script:BrokerRunKey -Name $script:BrokerRunValue -ErrorAction SilentlyContinue
                Write-Host 'the browser broker no longer starts at sign-in' -ForegroundColor Green
            } else { throw $usage }
        }
        default { throw $usage }
    }
}

# --------------------------------------------------------------------- ssh --
function Get-CoderPublicKey {
    Assert-CoderSsh
    if (-not (Test-Path "$($script:KeyPath).pub")) {
        $dir = Split-Path $script:KeyPath -Parent
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force $dir | Out-Null }
        Write-Host "Generating SSH key $($script:KeyPath) ..." -ForegroundColor Cyan
        & $script:KeygenExe @('-t','ed25519','-N',[string]::Empty,'-C','coder','-f',$script:KeyPath) | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "ssh-keygen failed ($LASTEXITCODE)" }
    }
    (Get-Content "$($script:KeyPath).pub" -Raw).Trim()
}

function Get-CoderSshArgs {
    param([int]$Port, [switch]$NoTty, [int[]]$Forward = @(3000,5173))
    $a = @(
        '-p', "$Port",
        '-i', $script:KeyPath,
        '-o', 'StrictHostKeyChecking=accept-new',
        '-o', "UserKnownHostsFile=$script:KnownHosts",
        '-o', 'ServerAliveInterval=30'
    )
    foreach ($f in $Forward) { $a += @('-L', "${f}:localhost:${f}") }
    if (-not $NoTty) { $a += '-t' }
    $a += 'coder@127.0.0.1'
    $a
}

function Get-CoderExecFlags {
    if ([Console]::IsInputRedirected) { @('-i') } else { @('-i','-t') }
}

function ConvertTo-CoderBashLiteral {
    <#
    .SYNOPSIS
        Quotes one string so bash reads it back exactly as written.
    .DESCRIPTION
        Single quotes, with each embedded ' spelled '\'' - inside single
        quotes bash treats nothing as special except the closing quote itself.
        Pure, for the reason ConvertFrom-CoderDotEnv is: it is all string
        handling, and dep/scripts/test.ps1 round-trips it through a real bash.

        MEASURED, and why it exists: `coder pwsh` used to wrap its command in
        DOUBLE quotes for the container's `bash -lc`, so bash expanded every
        $name before PowerShell ever saw it. `coder pwsh '$PSVersionTable'`
        reached pwsh as an empty expression, and '$env:LANG' as ':LANG'.
        dep/macos/bin/coder hit it first and does the same job with printf %q.
    #>
    param([AllowEmptyString()][string]$Text)
    "'" + $Text.Replace("'", "'\''") + "'"
}

function Get-CoderStatus {
    param([string]$Name)
    $s = docker inspect --format '{{.State.Status}}' $Name 2>$null
    if ($LASTEXITCODE -ne 0) { return 'absent' }
    "$s".Trim()
}

function Get-CoderImageLabel {
    # The image's labels as an object, or $null when the image is not here.
    # JSON because an embedded double quote in a --format template does not
    # survive Windows PowerShell's native argument passing.
    param([string]$Image)
    $json = docker image inspect --format '{{json .Config.Labels}}' $Image 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $json) { return $null }
    try { "$json" | ConvertFrom-Json } catch { $null }
}

function Get-CoderLabelValue {
    param($Labels, [string]$Name)
    if (-not $Labels) { return $null }
    $p = $Labels.PSObject.Properties[$Name]
    if ($p -and $p.Value) { "$($p.Value)" } else { $null }
}

function Test-CoderImageHarness {
    <#
    .SYNOPSIS
        Warns when the image carries fewer agents than CODER_AGENT_HARNESS asks for.
    .DESCRIPTION
        Called only before a container is created. A warning, not a stop: the
        container still starts, with the mounts the .env asks for and the CLIs
        the image has. Only a LOWER coder.harness label is worth saying anything
        about - the published image carries every agent, and a level above the
        .env's simply has CLIs nobody mounts state for. An unlabelled image
        predates the label and shipped every agent, so it passes too.
    #>
    param($DotEnv, [string]$Image)

    if (-not $Image) { $Image = Resolve-CoderImage -DotEnv $DotEnv }
    $want   = Get-CoderAgentHarness -DotEnv $DotEnv
    $labels = Get-CoderImageLabel -Image $Image
    $have   = Get-CoderLabelValue -Labels $labels -Name 'coder.harness'
    if ("$have" -notmatch '^\d+$') { return }
    if ([int]$have -lt $want) {
        Write-Warning "$Image has agent harness $have, and CODER_AGENT_HARNESS is $want"
        Write-Host '  Pull a newer image (coder pull, or another CODER_IMAGE_TAG), then recreate: coder clean; coder start' -ForegroundColor DarkGray
    }
}

function Get-CoderImageRegistry {
    # The registry a reference lives on, for the `docker login` hint: the first
    # path segment when it looks like a host (a dot, a port or localhost),
    # otherwise Docker Hub.
    param([string]$Reference)
    $repo = Get-CoderImageRepository -Reference $Reference
    if ($repo -notlike '*/*') { return 'docker.io' }
    $first = ($repo -split '/')[0]
    if ($first -match '[.:]' -or $first -eq 'localhost') { return $first }
    'docker.io'
}

function Get-CoderPullFailure {
    param([string]$Image)
    @"
Could not pull $Image.
If the package is private, sign in first and try again:
    docker login $(Get-CoderImageRegistry -Reference $Image)
CODER_IMAGE and CODER_IMAGE_TAG in $(Get-CoderDotEnvPath) choose the image.
"@
}

function Invoke-CoderDockerPull {
    # `docker pull`, its progress on the console rather than the pipeline.
    param([string]$Image)
    Write-Host "Pulling $Image ..." -ForegroundColor Cyan
    docker pull $Image | Out-Host
    if ($LASTEXITCODE -ne 0) { throw (Get-CoderPullFailure -Image $Image) }
}

function Assert-CoderImage {
    <#
    .SYNOPSIS
        Makes sure the image is on this machine, pulling it when it is not.
    .DESCRIPTION
        Called before a container is created. An image already here is used as
        it is - `coder pull` is how a newer one arrives - so starting a
        container never waits on the registry it does not need.
    #>
    param([string]$Image)
    $null = docker image inspect --format '{{.Id}}' $Image 2>$null
    if ($LASTEXITCODE -eq 0) { return }
    Invoke-CoderDockerPull -Image $Image
}

function Show-CoderImageInfo {
    # What a pull fetched: the registry digest, and the versions the image's
    # labels carry when it has them.
    param([string]$Image)
    $digests = docker image inspect --format '{{json .RepoDigests}}' $Image 2>$null
    $digest  = $null
    if ($LASTEXITCODE -eq 0 -and $digests) {
        try {
            $repo   = Get-CoderImageRepository -Reference $Image
            $all    = @("$digests" | ConvertFrom-Json)
            $digest = @($all | Where-Object { "$_" -like "$repo@*" }) + @($all) | Select-Object -First 1
        } catch { $digest = $null }
    }
    $labels = Get-CoderImageLabel -Image $Image
    Write-Host "  image:   $Image" -ForegroundColor Green
    if ($digest) { Write-Host "  digest:  $(("$digest" -split '@', 2)[-1])" -ForegroundColor DarkGray }
    $version = Get-CoderLabelValue -Labels $labels -Name 'org.opencontainers.image.version'
    if ($version) { Write-Host "  version: $version" -ForegroundColor DarkGray }
    $cdh = Get-CoderLabelValue -Labels $labels -Name 'coder.cdh.version'
    if ($cdh) { Write-Host "  cdh:     $cdh" -ForegroundColor DarkGray }
}

function Invoke-CoderPull {
    <#
    .SYNOPSIS
        Pulls the published coder image. `coder pull` and `coder rebuild` call it.
    .DESCRIPTION
        Images are built and published by the Coder-Build repository; this
        module only fetches them. The reference is <CODER_IMAGE>:<CODER_IMAGE_TAG>
        from the .env (Resolve-CoderImage), or <CODER_IMAGE>:<Tag> with -Tag.
        Existing containers keep the image they were created from; recreate
        one to move it onto the new image: coder clean; coder start.
    .PARAMETER Tag
        Pull this tag instead of CODER_IMAGE_TAG - latest, a release version
        such as 1.4.0, or cdh-<version>.
    .EXAMPLE
        Invoke-CoderPull -Tag 1.4.0
    #>
    [CmdletBinding()]
    param([string]$Tag)

    Assert-CoderDocker
    $image = Resolve-CoderImage -DotEnv (Get-CoderDotEnv) -Tag $Tag
    Invoke-CoderDockerPull -Image $image
    Show-CoderImageInfo -Image $image
}

function New-CoderContainer {
    param($Key, [int]$Port, [int]$VisionPort, [int]$HarnessPort, [string]$PublicKey, $DotEnv, [string]$Image)
    # Outputs 'raced' when another terminal created the container first.
    if (-not $Image) { $Image = Resolve-CoderImage -DotEnv $DotEnv }
    $shots = Join-Path $script:HomeDir 'coder-screenshots'
    if (-not (Test-Path $shots)) { New-Item -ItemType Directory -Force $shots | Out-Null }

    $a = @(
        'run','--detach',
        '--name', $Key.Name, '--hostname', $Key.Safe,
        '--label','coder.managed=1',
        '--label',"coder.path=$($Key.Path)",
        '--label',"coder.hash=$($Key.Hash)",
        '--label','coder.scope=home',
        '--label',"coder.vision.port=$VisionPort",
        '--label',"coder.harness.port=$HarnessPort",
        '--publish', "127.0.0.1:${Port}:22",
        '--publish', "127.0.0.1:${VisionPort}:9999",
        '--publish', "127.0.0.1:${HarnessPort}:3080",
        '--volume', "$($Key.Path):$($Key.Mount)",
        '--volume', "${shots}:/screenshots",
        '--env', "CODER_AUTHORIZED_KEYS=$PublicKey",
        '--env', "CODER_WORKDIR=$($Key.Mount)",
        '--env', "VISION_PUBLIC_PORT=$VisionPort",
        '--env', "HARNESS_PUBLIC_PORT=$HarnessPort",
        # This module only runs on Windows, where Docker Desktop's file sharing ignores file modes
        # and cdh refuses its credentials file on the ~/.coder/cdh mount; the image moves that one
        # file to the coder-secrets volume when told. Derived, so never in PassThroughVars.
        '--env', 'CODER_HOST_OS=windows',
        '--shm-size','1g',
        '--init',
        '--stop-timeout','30',
        '--restart','unless-stopped'
    )

    # The shared volumes, from the single list rather than restated here.
    foreach ($v in $script:SharedVolumes.GetEnumerator()) {
        $a += @('--volume', "$($v.Key):$($v.Value)")
    }
    foreach ($m in Get-CoderAgentMount -Level (Get-CoderAgentHarness -DotEnv $DotEnv)) {
        if (-not (Test-Path -LiteralPath $m.Host)) { New-Item -ItemType Directory -Force $m.Host | Out-Null }
        $a += @('--volume', "$($m.Host):$($m.Container)")
    }
    $vision = Get-CoderVisionMount -Key $Key
    if (-not (Test-Path -LiteralPath $vision.Host)) { New-Item -ItemType Directory -Force $vision.Host | Out-Null }
    $a += @('--volume', "$($vision.Host):$($vision.Container)")
    $harness = Get-CoderHarnessMount
    if (-not (Test-Path -LiteralPath $harness.Host)) { New-Item -ItemType Directory -Force $harness.Host | Out-Null }
    $a += @('--volume', "$($harness.Host):$($harness.Container)")

    # Process environment first, then the .env Get-CoderDotEnvPath names -
    # the same order docker-compose uses, resolved in one place by
    # Get-CoderContainerEnv.
    #
    # This is the ONLY moment a container's settings are decided. `docker start`
    # on an existing one cannot change them, which is what Show-CoderEnvDrift
    # further down exists to say out loud.
    foreach ($e in (Get-CoderContainerEnv -DotEnv $DotEnv).GetEnumerator()) {
        $a += @('--env', "$($e.Key)=$($e.Value)")
    }
    # An empty read-only folder over each credential folder. The host's copy is untouched.
    $hidden = Get-CoderHideCredential -DotEnv $DotEnv
    $dirs = @()
    if ($hidden -eq 'on') {
        $dirs = @(Get-CoderHiddenDir -Key $Key)
        $hidden = $dirs -join '|'
    }
    $a += @('--label', "coder.hidden=$hidden")

    # Again for each folder the system keeps docker itself out of: docker cannot cover one it
    # cannot open, and for the same reason the container cannot read it. A failed run leaves its
    # container behind, so that goes first.
    while ($true) {
        $t = @(foreach ($d in $dirs) { '--tmpfs'; "$($Key.Mount)/${d}:ro,size=4k,mode=0555" })
        $said = @(docker @a @t $Image 2>&1)
        if ($LASTEXITCODE -eq 0) {
            $said | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { Write-Host "$_" }
            return
        }
        $text = "$said"
        if ($text.Contains('is already in use by container')) { return 'raced' }
        docker rm $Key.Name 2>$null | Out-Null
        $denied = @(if ($text -match 'operation not permitted|permission denied') {
            $dirs | Where-Object { $text.Contains("to rootfs at `"$($Key.Mount)/$_`"") } })
        if (-not $denied) { throw "docker run failed: $text" }
        $dirs = @($dirs | Where-Object { $denied -notcontains $_ })
    }
}

function Wait-CoderHealthy {
    <#
    .SYNOPSIS
        Waits for a container's HEALTHCHECK, saying what it is waiting for.
    .DESCRIPTION
        MEASURED, and the reason the limit is no longer 60s: a first boot on
        Windows spent 198s in the entrypoint before sshd bound, so the wait
        expired mid-boot and the `coder ssh` that followed reached a published
        port with nothing behind it - "Connection closed by 127.0.0.1".

        The image's --start-interval reports healthy within seconds of sshd
        binding, so a wait still running means the container really is still
        starting, and it says so rather than looking hung. `unhealthy` ends the
        wait early: --start-period covers the slow boot, so that status can
        only mean the probe is failing for real.
    #>
    param([string]$Name, [int]$TimeoutSec = 0, $DotEnv)

    if ($TimeoutSec -le 0) { $TimeoutSec = Get-CoderHealthTimeout -DotEnv $DotEnv }
    if ($TimeoutSec -eq 0) { return $true }

    $start = Get-Date
    $deadline = $start.AddSeconds($TimeoutSec)
    $elapsed = { [int]((Get-Date) - $start).TotalSeconds }
    $next = $start.AddSeconds(10)
    $said = $false
    $why  = $null

    while ((Get-Date) -lt $deadline) {
        $h = "$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' $Name 2>$null)".Trim()
        if ($h -in @('healthy','none')) {
            if ($said) { Write-Host "  healthy after $(& $elapsed)s" -ForegroundColor DarkGray }
            return $true
        }
        if ($h -eq 'unhealthy') { $why = "$Name is reporting unhealthy"; break }
        if (-not $h)            { $why = "$Name cannot be inspected";   break }
        if ((Get-Date) -ge $next) {
            if ($said) { Write-Host "  still starting ($(& $elapsed)s of ${TimeoutSec}s) ..." -ForegroundColor DarkGray }
            else       { Write-Host "  $Name is still starting - a first boot prepares its volumes before sshd listens ..." -ForegroundColor DarkGray }
            $said = $true
            $next = (Get-Date).AddSeconds(30)
        }
        Start-Sleep -Milliseconds 700
    }

    if (-not $why) { $why = "$Name did not report healthy within ${TimeoutSec}s" }
    Write-Warning "${why}; continuing anyway."
    Write-Host '  What it is doing: coder logs. Deeper checks: coder doctor. A longer wait: CODER_HEALTH_TIMEOUT.' -ForegroundColor DarkGray
    $false
}

# ------------------------------------------------------------ auth watcher --
# pa/pac sign-in opens a browser callback on a port chosen at random;
# coder-browser in the image writes it to /run/coder/authport, and this
# forwards it. It watches for as long as the container runs: a sign-in can
# come hours into a session, and a watcher that had already given up left its
# redirect on a port nothing on the host listened on. The loop ends when
# docker exec has failed $GonePolls polls in a row, which is what a stopped or
# removed container looks like (the cat cannot fail, so only docker can), or
# when Stop-Job ends it with the session. A port reported again is forwarded
# again only when its tunnel has exited, so a second sign-in that draws the
# same port still gets one. $MaxPolls and $IntervalMs exist for test.ps1.
$script:AuthWatchLoop = {
    param($Name, $Port, $Ssh, $Key, $KnownHosts, [int]$MaxPolls = 0, [int]$GonePolls = 30, [int]$IntervalMs = 1000)
    $tunnels = @{}
    $miss = 0
    docker exec $Name sh -c 'rm -f /run/coder/authport' 2>$null | Out-Null
    for ($i = 0; $MaxPolls -le 0 -or $i -lt $MaxPolls; $i++) {
        $p = docker exec $Name sh -c 'cat /run/coder/authport 2>/dev/null; exit 0' 2>$null
        if ($LASTEXITCODE -eq 0) { $miss = 0 }
        else {
            $miss++
            if ($miss -ge $GonePolls) { break }
            $p = ''
        }
        $p = "$p".Trim()
        if ($p -match '^\d+$') {
            $t = $tunnels[$p]
            if (-not $t -or $t.HasExited) {
                $tunnels[$p] = Start-Process -PassThru -FilePath $Ssh -WindowStyle Hidden -ArgumentList @(
                    '-p',"$Port",'-i',$Key,'-N',
                    '-o','StrictHostKeyChecking=accept-new',
                    '-o',"UserKnownHostsFile=$KnownHosts",
                    '-o','ExitOnForwardFailure=yes',
                    '-L',"${p}:localhost:${p}",
                    'coder@127.0.0.1')
            }
            docker exec $Name sh -c 'rm -f /run/coder/authport' 2>$null | Out-Null
        }
        if ($IntervalMs -gt 0) { Start-Sleep -Milliseconds $IntervalMs }
    }
}

function Start-CoderAuthWatch {
    param([string]$Name, [int]$Port)

    if (-not (Get-Module -ListAvailable ThreadJob) -and -not (Get-Command Start-ThreadJob -ErrorAction SilentlyContinue)) {
        Write-Verbose 'ThreadJob unavailable; auto-forward disabled (use: coder forward <port>)'
        return $null
    }
    Start-ThreadJob -Name "coder-authwatch-$Name" -ScriptBlock $script:AuthWatchLoop `
        -ArgumentList $Name,$Port,$script:SshExe,$script:KeyPath,$script:KnownHosts
}

# ------------------------------------------------------------------- root --
# The coder root is the folder holding docker-compose.yml: a checkout, or an
# installed copy, where install-windows.ps1 puts the compose file beside the
# module. Its one job is locating the .env a container's settings come from
# (Get-CoderDotEnvPath) - images are pulled, never built here. -Strict also
# wants this marker beside the compose file, which is what tells a Coder root
# apart from the average project folder that ships a docker-compose.yml of its
# own. Every installer ships it.
$script:RootMarker = '.coder-root'

# Written by install-windows.ps1 at the root of an installed copy, and the only
# thing that tells one apart from a checkout. An explicit file rather than a
# layout guess, because both layouts hold the same compose file and marker.
$script:InstallMarker = '.coder-install.json'

function Test-CoderRoot {
    # A folder is a coder root when it holds docker-compose.yml. -Strict also
    # wants $script:RootMarker beside it.
    param([string]$Path, [switch]$Strict)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    if (-not (Test-Path -LiteralPath (Join-Path $Path 'docker-compose.yml'))) { return $false }
    if ($Strict -and -not (Test-Path -LiteralPath (Join-Path $Path $script:RootMarker))) { return $false }
    return $true
}

function Test-CoderInstalledRoot {
    # True for a coder root that install-windows.ps1 produced, false for a checkout.
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    Test-Path -LiteralPath (Join-Path $Path $script:InstallMarker)
}

function Resolve-CoderRoot {
    <#
    .SYNOPSIS
        Finds the Coder checkout or installed copy whose .env applies.
    .DESCRIPTION
        `coder` is reachable from any prompt on the machine, so it cannot
        assume the coder root is the current directory. Candidates, in order:

          1. $env:CODER_REPO - an explicit override wins outright. It must
             point at a folder holding docker-compose.yml.
          2. The current directory and its ancestors, matched strictly. If you
             are standing in a checkout, that checkout is the one you meant,
             even when the module was imported from a different one.
          3. The module's own root, matched strictly - the answer for every
             caller who is somewhere else entirely, which is the common case.
             Two layouts, tried in this order:
               $PSScriptRoot           an installed copy: install-windows.ps1
                                       puts the compose file beside the module
               $PSScriptRoot/../../..  a checkout: the module is imported from
                                       dep/windows/posh-codeWrapper/

        Returns a filesystem path, or throws with the list of places tried.
    #>
    param()

    if ($env:CODER_REPO) {
        if (-not (Test-CoderRoot $env:CODER_REPO)) {
            throw "CODER_REPO points at '$($env:CODER_REPO)', which is not a Coder root (no docker-compose.yml)."
        }
        return (Resolve-Path -LiteralPath $env:CODER_REPO).ProviderPath
    }

    $dir = $PWD.ProviderPath
    while ($dir) {
        if (Test-CoderRoot $dir -Strict) { return $dir }
        $parent = Split-Path $dir -Parent
        if (-not $parent -or $parent -eq $dir) { break }   # hit the drive root
        $dir = $parent
    }

    $own = @($PSScriptRoot, (Join-Path $PSScriptRoot '../../..'))
    foreach ($c in $own) {
        if (Test-CoderRoot $c -Strict) { return (Resolve-Path -LiteralPath $c).ProviderPath }
    }

    throw @"
Cannot find a Coder root (a folder holding docker-compose.yml and $($script:RootMarker)).

Tried $($PWD.ProviderPath) and its parents, then the module's own folder
($($own -join ', ')). Reinstall the module from a checkout, run this from
inside one, or point it at one:

    C:\src\Coder\install-windows.ps1         # reinstalls the module and its root files
    `$env:CODER_REPO = 'C:\src\Coder'        # sticks for the session
"@
}

function Invoke-Coder {
    <#
    .SYNOPSIS
        Drives your coder container. Aliased to `coder`.
    .DESCRIPTION
        One container serves all your folders. It mounts your profile folder
        (%USERPROFILE%) at /work/home, is created on first use and reused by
        every later command, from any folder. A session opens in the folder you
        ran coder in, or in the profile when that folder is outside it.

        Credential folders such as ~\.ssh are hidden from the container;
        CODER_HIDE_CREDENTIALS=off in the .env shows them.

        With no arguments, starts the container if needed and opens a shell.
    .PARAMETER Command
        ssh|start|up   open a shell (start first if needed); start/up do not attach
        stop|restart   stop or restart it; this ends every open session
        status|list    what is running
        exec           run one command in a login shell, in this folder
        pwsh           open PowerShell, or run one command in it
        logs           tail container logs
        forward        add a port forward from another terminal
        url            reprint the last auth URL
        vision         open Vision in the host browser
        browser [url]  open the Harness, or url, in the Edge window the agents drive
        broker         the host browser broker: status|stop|start|rotate|autostart on|off
        doctor         in-container self-test
        pull           pull the published image (-Tag for another tag)
        rebuild        alias of pull; images are built by Coder-Build
        clean          remove your container; ends every open session (shared volumes and Vision data stay)
    .PARAMETER Rest
        Remaining arguments, passed to the subcommand.
    .PARAMETER Path
        Folder to open in. Defaults to the current directory.
    .PARAMETER Tag
        For pull: the image tag to fetch instead of CODER_IMAGE_TAG - latest,
        a release version such as 1.4.0, or cdh-<version>.
    .EXAMPLE
        coder
        Open a shell in your container, in the current folder.
    .EXAMPLE
        coder exec 'pac auth list'
        Run a single command without attaching.
    .EXAMPLE
        coder forward 37727
        Forward an OAuth redirect port from a second terminal.
    .EXAMPLE
        coder pull
        Pull <CODER_IMAGE>:<CODER_IMAGE_TAG>, the image new containers start from.
    .EXAMPLE
        coder pull -Tag 1.4.0
        Pull one release. Set CODER_IMAGE_TAG in .env to start containers from it.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Position=0)]
        [ValidateSet('','ssh','start','up','stop','restart','pull','rebuild','status','list',
                     'exec','pwsh','logs','forward','url','vision','browser','broker','doctor','clean')]
        [string]$Command = 'ssh',
        [Parameter(Position=1, ValueFromRemainingArguments=$true)][string[]]$Rest,
        [string]$Path,
        [string]$Tag,
        # Retired with the one-container-per-folder design; accepted only to be refused.
        [Parameter(DontShow)][switch]$IsolateNodeModules,
        # The options the old local image build took.
        # Hidden, and accepted only to be refused with a message that says where
        # images are built now, rather than PowerShell's "no such parameter".
        [Parameter(DontShow)][switch]$NoBrowser,
        [Parameter(DontShow)][switch]$NoCache,
        [Parameter(DontShow)][switch]$Pull,
        [Parameter(DontShow)][switch]$SkipSmokeTest,
        [Parameter(DontShow)][string]$PacVersion,
        [Parameter(DontShow)][string]$CodexVersion,
        [Parameter(DontShow)][string]$PwshVersion,
        [Parameter(DontShow)][string]$AgentHarness
    )

    $buildOptions = @('NoBrowser','NoCache','Pull','SkipSmokeTest','PacVersion','CodexVersion','PwshVersion','AgentHarness')
    $oldOptions = @($buildOptions | Where-Object { $PSBoundParameters.ContainsKey($_) } | ForEach-Object { "-$_" })
    if ($oldOptions) {
        throw "$($oldOptions -join ', ') is a build option, and coder no longer builds: images are built in the Coder-Build repository. coder pull fetches the published image."
    }

    if ($IsolateNodeModules) {
        throw '-IsolateNodeModules is gone: it tied a volume to one project when the container was created, and now one container serves every folder.'
    }

    $key = Get-CoderKey
    $dir = Get-CoderSessionDir -Key $key -Path $Path

    switch ($Command.ToLowerInvariant()) {

        { $_ -in 'ssh','start','up','' } {
            Assert-CoderSsh
            $state = Get-CoderState
            $port  = $null
            $pub   = Get-CoderPublicKey

            # Read once and hand it down: New-CoderContainer turns it into --env
            # arguments, and the drift check below compares against the same
            # values rather than re-resolving them.
            $dotenv = Get-CoderDotEnv
            $image  = Resolve-CoderImage -DotEnv $dotenv

            $status = Get-CoderStatus $key.Name
            $visionPort = $null
            $harnessPort = $null
            switch ($status) {
                'running' { }
                'paused'  { docker unpause $key.Name | Out-Null }
                'absent'  { Assert-CoderImage -Image $image
                            Test-CoderImageHarness -DotEnv $dotenv -Image $image
                            $port = Resolve-CoderPort -Key $key -State $state
                            $visionPort = Resolve-CoderPort -Key $key -State $state -Kind vision
                            $harnessPort = Resolve-CoderPort -Key $key -State $state -Kind harness
                            Write-Host "Creating $($key.Name) on port $port ..." -ForegroundColor Cyan
                            # Before the container exists, not after: it keeps the
                            # environment it was born with, so this is the last
                            # moment the fix is an edit rather than a `coder clean`.
                            Show-CoderProviderGap -ContainerEnv (Get-CoderContainerEnv -DotEnv $dotenv) -DotEnv $dotenv
                            $raced = New-CoderContainer -Key $key -Port $port -VisionPort $visionPort -HarnessPort $harnessPort -PublicKey $pub -DotEnv $dotenv -Image $image
                            if ($raced) {
                                Write-Host '  another terminal just created it; using that one' -ForegroundColor DarkGray
                                $status = 'raced'
                            } else { Show-CoderOldContainer } }
                default   { docker start $key.Name | Out-Null }
            }
            # A container we just created is correct by construction. For any
            # other, docker knows the port - one that lost the race may still be
            # starting - and it may predate the current .env.
            if ($status -ne 'absent') {
                $port = $null
                for ($i = 0; $i -lt 50; $i++) {
                    $port = Get-CoderContainerSshPort -Name $key.Name
                    if ($port -or $status -ne 'raced') { break }
                    Start-Sleep -Milliseconds 200
                }
                if (-not $port) { $port = Resolve-CoderPort -Key $key -State $state }
                Show-CoderEnvDrift -Name $key.Name -DotEnv $dotenv -Image $image
                Show-CoderHiddenDrift -Key $key -DotEnv $dotenv
                $visionPort = Get-CoderVisionPort -Key $key -State $state
                $harnessPort = Get-CoderHarnessPort -Key $key -State $state
            }

            $state.projects | Add-Member -NotePropertyName $key.Hash -NotePropertyValue ([pscustomobject]@{
                path = $key.Path; name = $key.Name; mount = $key.Mount
                sshPort = $port; visionPort = $visionPort; harnessPort = $harnessPort; updated = (Get-Date).ToString('o')
            }) -Force
            Save-CoderState $state

            Wait-CoderHealthy -Name $key.Name -DotEnv $dotenv | Out-Null
            $watch = Start-CoderAuthWatch -Name $key.Name -Port $port
            Connect-CoderBrowserBroker -Name $key.Name -DotEnv $dotenv

            if ($Command -in @('start','up')) {
                $how = if ($status -eq 'running') { 'is already running' } else { 'running' }
                Write-Host "$($key.Name) $how on 127.0.0.1:$port, your profile at $($key.Mount)" -ForegroundColor Green
                Show-CoderVisionUrl -Name $key.Name -Port $visionPort
                Show-CoderHarnessUrl -Name $key.Name -Port $harnessPort
                return
            }
            Show-CoderVisionUrl -Name $key.Name -Port $visionPort
            Show-CoderHarnessUrl -Name $key.Name -Port $harnessPort
            # Sessions share one container, so an earlier one usually holds these already.
            $free = @(3000, 5173 | Where-Object { Test-CoderPortFree $_ })
            try   { & $script:SshExe @(Get-CoderSshArgs -Port $port -Forward $free) "CODER_WORKDIR=$(ConvertTo-CoderBashLiteral $dir) bash -l" }
            finally { if ($watch) { Stop-Job $watch -ErrorAction SilentlyContinue; Remove-Job $watch -Force -ErrorAction SilentlyContinue } }
        }

        'forward' {
            Assert-CoderSsh
            if (-not $Rest -or -not ($Rest[0] -match '^\d+$')) { throw 'usage: coder forward <port>' }
            $port = Get-CoderContainerSshPort -Name $key.Name
            if (-not $port) { throw "The coder container is not running. Run 'coder start' first." }
            $p = $Rest[0]
            Write-Host "Forwarding localhost:$p -> container:$p (Ctrl+C to stop)" -ForegroundColor Cyan
            & $script:SshExe @('-p',"$port",'-i',$script:KeyPath,'-N',
                '-o','StrictHostKeyChecking=accept-new','-o',"UserKnownHostsFile=$script:KnownHosts",
                '-o','ExitOnForwardFailure=yes','-L',"${p}:localhost:${p}",'coder@127.0.0.1')
        }

        'url' {
            docker exec $key.Name sh -c 'cat /run/coder/last-url 2>/dev/null' 2>$null
        }

        'vision' {
            switch (Get-CoderStatus $key.Name) {
                'running' { }
                'absent'  { throw "There is no coder container yet. Run 'coder start' first." }
                default   { throw 'Start the container first: coder start' }
            }
            $visionPort = Get-CoderVisionPort -Key $key -State (Get-CoderState)
            Show-CoderVisionUrl -Name $key.Name -Port $visionPort
            if ($visionPort) { Start-Process "http://localhost:$visionPort" }
        }

        'browser' {
            switch (Get-CoderStatus $key.Name) {
                'running' { }
                'absent'  { throw "There is no coder container yet. Run 'coder start' first." }
                default   { throw 'Start the container first: coder start' }
            }
            $b = Start-CoderBrowserBroker -DotEnv (Get-CoderDotEnv)
            $problem = Get-CoderBrokerProblem $b.Health
            if ($problem) { throw "the browser broker cannot open Edge: $problem" }
            Sync-CoderBrokerToken -Name $key.Name -State $b.State
            $words = @($Rest | Where-Object { $_ })
            $body = if ($words.Count) { @{ container = $key.Name; url = "$($words[0])" } }
                    else {
                        # The URL cdh web printed carries its access token; the bare port is a login page.
                        $u = Get-CoderHarnessWebUrl -Name $key.Name -Tries 6
                        $hb = @{ container = $key.Name; harness = $true }
                        if ($u -and $u -ne 'unsupported') { $hb.url = $u }
                        $hb
                    }
            $r = Invoke-CoderBrokerApi -State $b.State -Method POST -Path '/v1/admin/open' -Body $body -TimeoutMs 60000
            if ($r.Status -ne 200) {
                $why = if ($r.Json -and $r.Json.PSObject.Properties['message']) { $r.Json.message } else { "HTTP $($r.Status)" }
                throw "the browser broker could not open the tab: $why"
            }
            Write-Host "opened $(if ($words.Count) { $words[0] } else { 'the Harness' }) in the Edge window for $($key.Name)" -ForegroundColor Green
        }

        'broker' { Invoke-CoderBroker -Words $Rest }

        # The image's login profile changes to CODER_WORKDIR whatever -w says, so
        # the variable is what puts the command in the current folder.
        'exec' {
            docker exec @(Get-CoderExecFlags) -u coder -w $key.Mount --env "CODER_WORKDIR=$dir" $key.Name bash -lc ($Rest -join ' ')
        }

        # pwsh goes through the container's `bash -lc` like exec,
        # but what follows it is NOT bash, so it is quoted for bash to pass
        # through untouched - see ConvertTo-CoderBashLiteral for what the old
        # double-quote wrapping did to every $ in a PowerShell command.
        'pwsh' {
            $inner = if ($Rest) { "pwsh -NoLogo -Command $(ConvertTo-CoderBashLiteral ($Rest -join ' '))" } else { 'pwsh -NoLogo' }
            docker exec @(Get-CoderExecFlags) -u coder -w $key.Mount --env "CODER_WORKDIR=$dir" $key.Name bash -lc $inner
        }

        'doctor' { docker exec @(Get-CoderExecFlags) -u coder --env "CODER_WORKDIR=$dir" $key.Name bash -lc coder-doctor }

        'stop'   {
            docker stop $key.Name | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "docker stop failed ($LASTEXITCODE)" }
            Remove-CoderBrokerContainer -Name $key.Name
            Write-Host "stopped $($key.Name)"
        }

        'restart'{
            docker restart $key.Name | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "docker restart failed ($LASTEXITCODE)" }
            Write-Host "restarted $($key.Name)"
        }

        'logs'   { docker logs --tail 100 -f $key.Name }

        'status' {
            $status = Get-CoderStatus $key.Name
            $visionPort = Get-CoderVisionPort -Key $key -State (Get-CoderState)
            $harnessPort = Get-CoderHarnessPort -Key $key -State (Get-CoderState)
            $harnessUrl = if ($harnessPort) { "http://127.0.0.1:$harnessPort" }
            if ($harnessPort -and $status -eq 'running') {
                $u = Get-CoderHarnessWebUrl -Name $key.Name -Tries 1
                if ($u -and $u -ne 'unsupported') { $harnessUrl = $u }
            }
            [pscustomobject]@{
                PSTypeName = 'Coder.ProjectStatus'
                Path = $key.Path; Container = $key.Name
                Status = $status; Mount = $key.Mount
                Vision = $(if ($visionPort) { "http://localhost:$visionPort" })
                Harness = $harnessUrl
            }
            if (-not $visionPort -and $status -ne 'absent') { Show-CoderVisionUrl -Name $key.Name -Port $null }
        }

        # The Vision port comes from the state record, else from the label in
        # .Labels (k=v,k=v) - read in the same docker ps call rather than one
        # inspect per container. projects is enumerated explicitly for the
        # reason Resolve-CoderPort gives: .Properties.Value throws when empty.
        'list' {
            $state = Get-CoderState
            $old = @()
            docker ps -a --filter 'label=coder.managed=1' --format '{{.Names}}\t{{.Status}}\t{{.Labels}}' |
                ForEach-Object {
                    $n,$st,$labels = $_ -split "`t",3
                    $rec = $state.projects.PSObject.Properties | ForEach-Object { $_.Value } |
                           Where-Object { $_.name -eq $n } | Select-Object -First 1
                    $vp = Get-CoderRecordPort $rec 'visionPort'
                    if (-not $vp -and "$labels" -match '(?:^|,)coder\.vision\.port=(\d+)(?:,|$)') { $vp = [int]$Matches[1] }
                    $hp = Get-CoderRecordPort $rec 'harnessPort'
                    if (-not $hp -and "$labels" -match '(?:^|,)coder\.harness\.port=(\d+)(?:,|$)') { $hp = [int]$Matches[1] }
                    if (-not $vp) { $old += $n }
                    [pscustomobject]@{ PSTypeName='Coder.ContainerListing'
                                       Container=$n; Status=$st; Port=$(if($rec){$rec.sshPort})
                                       Vision=$(if($vp){"http://localhost:$vp"}); Harness=$(if($hp){"http://localhost:$hp"}); Path=$(if($rec){$rec.path}) }
                }
            if ($old) {
                Write-Warning "no Vision port on $($old -join ', '): created before Vision was published."
                Write-Host "  They are from an older coder and no longer used. When you need nothing inside them: docker rm -f $($old -join ' ')" -ForegroundColor DarkGray
            }
        }

        # pull fetches the published image; rebuild is its old name, kept so
        # muscle memory and old notes still work. A tag may come as -Tag or as
        # the one word after the command. Anything shaped like an option is a
        # leftover build flag and is refused with the reason.
        { $_ -in 'pull','rebuild' } {
            if ($Command -eq 'rebuild') {
                Write-Host 'note: rebuild now pulls the published image; images are built by Coder-Build' -ForegroundColor Yellow
            }
            $words = @($Rest | Where-Object { $_ })
            if ($words | Where-Object { "$_" -like '-*' }) {
                throw "$(@($words | Where-Object { "$_" -like '-*' }) -join ', ') is not a pull option: images are built in the Coder-Build repository. usage: coder pull [-Tag <tag>]"
            }
            if ($words.Count -gt 1 -or ($words.Count -eq 1 -and $Tag)) { throw 'usage: coder pull [-Tag <tag>]' }
            $want = if ($Tag) { $Tag } elseif ($words.Count -eq 1) { "$($words[0])" } else { $null }
            Invoke-CoderPull -Tag $want
        }

        'clean' {
            docker stop $key.Name 2>$null | Out-Null
            docker container remove --force $key.Name 2>$null | Out-Null
            Remove-CoderBrokerContainer -Name $key.Name
            $state = Get-CoderState
            $state.projects.PSObject.Properties.Remove($key.Hash)
            Save-CoderState $state
            Write-Host "removed $($key.Name) (shared volumes and Vision data left intact)"
        }

        # Unreachable: ValidateSet on -Command rejects anything else first.
        # Kept so an added ValidateSet entry without a matching arm fails loudly.
        default { throw "Command '$Command' is accepted but not implemented." }
    }
}

function Assert-CoderDocker {
    $null = docker version --format '{{.Server.Version}}' 2>$null
    if ($LASTEXITCODE -ne 0) { throw 'Cannot reach the Docker daemon. Is Docker Desktop running?' }
}

function Get-CoderContainer {
    [CmdletBinding()]
    param()

    Assert-CoderDocker
    # A teardown must not fail on a bad CODER_IMAGE_TAG; the labels still find
    # every container coder made.
    $filters = @('label=coder.managed=1', 'label=com.docker.compose.project=coder')
    try { $filters += "ancestor=$(Resolve-CoderImage)" } catch { Write-Verbose "no image filter: $($_.Exception.Message)" }
    $seen  = [System.Collections.Generic.HashSet[string]]::new()
    $found = @()
    foreach ($filter in $filters) {
        $rows = docker ps --all --no-trunc --filter $filter --format '{{.ID}}|{{.Names}}|{{.State}}|{{.Status}}' 2>$null
        if ($LASTEXITCODE -ne 0) { continue }
        foreach ($row in @($rows)) {
            if ([string]::IsNullOrWhiteSpace($row)) { continue }
            $id, $cName, $cState, $cStatus = "$row" -split '\|', 4
            if (-not $seen.Add($id)) { continue }
            $found += [pscustomobject]@{
                Id = $id; Name = $cName; State = $cState; Status = $cStatus
            }
        }
    }
    $found | Sort-Object Name
}

function Stop-Coder {
    <#
    .SYNOPSIS
        Stops every container in the coder stack, whichever folder created it.

    .DESCRIPTION
        Finds coder containers by label and by image ancestry - the per-project
        ones, the compose service, and any run from the image by hand - unpauses
        anything paused, then stops them all.

        Deliberately `docker stop`, never `docker kill`: every container here
        runs with `--restart unless-stopped`, and only an explicit stop sets the
        user-stopped flag that defeats that policy. A killed container is
        resurrected by the daemon seconds later, which is exactly the opposite
        of what this function is for.

        Named volumes are never touched. coder-config, coder-secrets and the
        rest hold credentials and caches that survive teardown by design, and
        -Remove deletes only the container objects, matching `coder clean`.

        state.json is left alone on purpose: its entries reserve each project's
        SSH port, so the next `coder` from that folder comes back on the same
        one. The known_hosts file beside it is left alone on the same grounds,
        unless you ask for it with -Hosts.

    .PARAMETER TimeoutSec
        Seconds docker waits after SIGTERM before it sends SIGKILL.

    .PARAMETER Remove
        Remove the containers as well as stopping them. Volumes stay intact.

    .PARAMETER Hosts
        Also delete the known_hosts file these containers use, so the host keys
        are learned afresh on the next connect. Requires -Remove.

        Normally unnecessary: every container mounts the same coder-sshkeys
        volume, so one host key serves all of them and it outlives any number of
        `killcoder -Remove` rounds. When that volume does go - a `docker volume
        prune`, a Docker Desktop reset, a new machine - the next container
        generates a fresh key, every port recorded in known_hosts mismatches at
        once, and ssh refuses to connect with REMOTE HOST IDENTIFICATION HAS
        CHANGED. Deleting the file is the repair.

        Safe to do bluntly, because the file only ever holds 127.0.0.1 entries
        for these containers - it is kept beside state.json precisely so your
        real ~/.ssh/known_hosts is never in the blast radius.

    .PARAMETER PassThru
        Emit a result object per container instead of only printing progress.

    .EXAMPLE
        killcoder

        Stops every coder container on the machine.

    .EXAMPLE
        killcoder -Remove

        Stops and deletes them, leaving the shared volumes in place.

    .EXAMPLE
        killcoder -Remove -Hosts

        The same, and forgets the container host keys. Use after the
        coder-sshkeys volume has been recreated.

    .EXAMPLE
        killcoder -WhatIf

        Lists what would be stopped without touching anything.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [ValidateRange(0, 300)][int]$TimeoutSec = 10,
        [switch]$Remove,
        [switch]$Hosts,
        [switch]$PassThru
    )

    if ($Hosts -and -not $Remove) {
        throw '-Hosts goes with -Remove. On its own it would throw away host keys that the containers you just stopped are about to present again.'
    }

    $containers = @(Get-CoderContainer)
    if (-not $containers) {
        # No early return: -Hosts and the job sweep below still have work to do.
        Write-Host 'No coder containers found.' -ForegroundColor DarkGray
    }

    $results = @(foreach ($c in $containers) {
        $verb = if ($Remove) { 'Stop and remove' } else { 'Stop' }
        if (-not $PSCmdlet.ShouldProcess("$($c.Name) [$($c.State)]", $verb)) { continue }

        $action  = 'already stopped'
        $problem = $null
        try {
            if ($c.State -eq 'paused') {
                docker unpause $c.Id 2>&1 | Out-Null
            }
            if ($c.State -in @('running','paused','restarting')) {
                Write-Host "  stopping $($c.Name)" -ForegroundColor DarkGray
                docker stop -t $TimeoutSec $c.Id 2>&1 | Out-Null
                if ($LASTEXITCODE -ne 0) { throw "docker stop failed ($LASTEXITCODE)" }
                $action = 'stopped'
            }
            if ($Remove) {
                docker container remove --force $c.Id 2>&1 | Out-Null
                if ($LASTEXITCODE -ne 0) { throw "docker rm failed ($LASTEXITCODE)" }
                $action = 'removed'
            }
        } catch {
            $action  = 'failed'
            $problem = $_.Exception.Message
            Write-Warning "$($c.Name): $problem"
        }

        [pscustomobject]@{
            Container = $c.Name
            Id        = $c.Id.Substring(0, 12)
            Was       = $c.State
            Action    = $action
            Error     = $problem
        }
    })

    if (-not $WhatIfPreference) {
        Remove-CoderBrokerContainer -Name @($results | Where-Object { $_.Action -in @('stopped', 'removed') } | ForEach-Object Container)
        foreach ($j in @(Get-Job -ErrorAction SilentlyContinue |
                         Where-Object { $_.Name -like 'coder-authwatch-*' })) {
            Stop-Job   $j -ErrorAction SilentlyContinue
            Remove-Job $j -Force -ErrorAction SilentlyContinue
        }
    }

    if ($Hosts) {
        if (Test-Path -LiteralPath $script:KnownHosts) {
            if ($PSCmdlet.ShouldProcess($script:KnownHosts, 'Delete known_hosts')) {
                try {
                    Remove-Item -LiteralPath $script:KnownHosts -Force
                    Write-Host "  forgot host keys in $script:KnownHosts" -ForegroundColor DarkGray
                } catch {
                    Write-Warning "could not remove $($script:KnownHosts): $($_.Exception.Message)"
                }
            }
        } else {
            Write-Host "  no known_hosts at $script:KnownHosts" -ForegroundColor DarkGray
        }
    }

    if ($results) {
        $done    = @($results | Where-Object { $_.Action -in @('stopped','removed') }).Count
        $already = @($results | Where-Object { $_.Action -eq 'already stopped' }).Count
        $failed  = @($results | Where-Object { $_.Action -eq 'failed' }).Count
        $word    = if ($Remove) { 'removed' } else { 'stopped' }
        $tail    = if ($failed) { ", $failed failed" } else { '' }
        Write-Host "coder: $done $word, $already already down$tail" -ForegroundColor $(
            if ($failed) { 'Yellow' } else { 'Green' })
    }

    if ($PassThru) { $results }
}

# ------------------------------------------------------------------- nuke --
# The bottom of the teardown ladder. `coder clean` removes one container,
# `killcoder -Remove` removes every container, and this removes everything the
# module owns: containers, the named volumes behind them, the images they run
# and the host keys they presented.
#
# The rung matters because the three do not differ in effort, only in what
# survives. clean and killcoder are reversible - the next `coder start` puts
# you back where you were, still signed in to pac, with the npm cache warm.
# This one is not, which is why it is the only function here that stops and
# asks.

function Select-CoderVolumeName {
    <#
    .SYNOPSIS
        Picks the coder-owned volumes out of a list of docker volume names.
    .DESCRIPTION
        PURE, over names rather than over `docker volume ls`, for the same
        reason ConvertFrom-CoderDotEnv is pure over lines: everything
        interesting here is string matching, and matching the WRONG name
        deletes somebody else's database.

        Three shapes are ours, and nothing else is:

          coder-config, coder-secrets, ...   the shared volumes, created by
                                             `docker run -v` from
                                             $script:SharedVolumes
          <project>_coder-config             the same volume when
                                             docker-compose created it - Compose
                                             prefixes its project name
          coder-<folder>-<hash>-nodemodules  a volume the retired
                                             -IsolateNodeModules option made

        A volume somebody else happened to name `myapp_coder-npm` would match
        the middle rule. That is accepted deliberately: the alternative is
        matching on labels, and `docker run -v name:path` attaches none, so the
        shared volumes - the ones actually holding credentials - carry nothing
        to match on.
    .PARAMETER Name
        Volume names, as `docker volume ls --format '{{.Name}}'` prints them.
    #>
    [CmdletBinding()]
    param([string[]]$Name)

    $shared = @($script:SharedVolumes.Keys)
    foreach ($n in @($Name)) {
        if ([string]::IsNullOrWhiteSpace($n)) { continue }
        $n = "$n".Trim()

        # Compose prefix, stripped before the comparison rather than by
        # building every <project>_<volume> combination we can imagine.
        $bare = if ($n -match '^.+_(coder-[A-Za-z0-9_.-]+)$') { $Matches[1] } else { $n }

        if ($shared -contains $bare)              { $n; continue }
        if ($n -match '^coder-.+-nodemodules$')   { $n }
    }
}

function Get-CoderVolume {
    <#
    .SYNOPSIS
        The coder-owned named volumes that exist on this daemon.
    #>
    [CmdletBinding()]
    param()
    $names = docker volume ls --format '{{.Name}}' 2>$null
    if ($LASTEXITCODE -ne 0) { return @() }
    @(Select-CoderVolumeName -Name @($names))
}

function Get-CoderImage {
    <#
    .SYNOPSIS
        Every tag in the resolved image's repository, plus legacy local coder:* tags.
    .DESCRIPTION
        One entry PER TAG, not per image id, and that is the point: a pulled
        release is often both `latest` and `1.4.0`, which are two references to
        one image. Removing the first only untags it; the image goes when its
        last tag does. Handing back both references is what makes the loop in
        Remove-Coder correct without knowing any of that.

        The repository is derived from Resolve-CoderImage rather than spelled
        again, so CODER_IMAGE decides it everywhere. `coder:*` is what images
        built on this machine were tagged before Coder-Build published them.
    #>
    [CmdletBinding()]
    param($DotEnv)
    $repos = @($script:LegacyImageRepo)
    try { $repos += Get-CoderImageRepository -Reference (Resolve-CoderImage -DotEnv $DotEnv) }
    catch { $repos += $script:DefaultImage }
    $rows = docker image ls --format '{{.Repository}}|{{.Tag}}|{{.ID}}' 2>$null
    if ($LASTEXITCODE -ne 0) { return @() }

    foreach ($row in @($rows)) {
        if ([string]::IsNullOrWhiteSpace($row)) { continue }
        $r, $t, $id = "$row" -split '\|', 3
        if ($repos -notcontains $r) { continue }
        # An untagged leftover has no reference to remove it by; its id is
        # the only handle, and `docker image rm <id>` takes it.
        [pscustomobject]@{
            Reference = if ($t -and $t -ne '<none>') { "${r}:${t}" } else { $id }
            Id        = $id
        }
    }
}

function Show-CoderNukeWarning {
    <#
    .SYNOPSIS
        Prints what Remove-Coder is about to delete, and what it is not.
    .DESCRIPTION
        Separate from Remove-Coder because a warning nobody can read before
        answering is not a warning. It names every object by name - the whole
        value of asking is that the list is the last chance to notice
        `coder-secrets` in it.

        It also says what SURVIVES. "Are you sure?" with no scope is how people
        learn to type y without reading; a warning that draws the line is one
        somebody can actually act on.
    #>
    [CmdletBinding()]
    param($Container, [string[]]$Volume, $Image, [bool]$HasKnownHosts)

    Write-Host ''
    Write-Host '  *** WARNING - this is not killcoder. It deletes DATA. ***' -ForegroundColor Red
    Write-Host ''

    Write-Host "  containers ($(@($Container).Count))" -ForegroundColor Yellow
    foreach ($c in @($Container)) {
        Write-Host "    $($c.Name)  [$($c.State)]" -ForegroundColor DarkGray
    }

    Write-Host "  volumes ($(@($Volume).Count))" -ForegroundColor Yellow
    foreach ($v in @($Volume)) { Write-Host "    $v" -ForegroundColor DarkGray }

    Write-Host "  images ($(@($Image).Count))" -ForegroundColor Yellow
    foreach ($i in @($Image)) { Write-Host "    $($i.Reference)" -ForegroundColor DarkGray }

    Write-Host '  host keys' -ForegroundColor Yellow
    Write-Host "    $script:KnownHosts$(if (-not $HasKnownHosts) { '  (not present)' })" -ForegroundColor DarkGray

    Write-Host ''
    Write-Host '  GONE FOR GOOD, and living in those volumes:' -ForegroundColor Red
    Write-Host '    pac and pa auth profiles, and the keyring token cache behind them' -ForegroundColor DarkGray
    Write-Host '    the npm and NuGet caches, and the containers SSH host key' -ForegroundColor DarkGray
    Write-Host ''
    Write-Host '  UNTOUCHED:' -ForegroundColor Green
    Write-Host '    your files - the profile is a bind mount, not a volume' -ForegroundColor DarkGray
    Write-Host '    your ~/.ssh, including known_hosts and the id_coder key pair' -ForegroundColor DarkGray
    Write-Host "    ~\.coder - each agent CLI's settings, sign-in and sessions, and the Vision data in ~\.coder\vision; delete it by hand to reset them" -ForegroundColor DarkGray
    Write-Host '    state.json, so each folder comes back on the port it had' -ForegroundColor DarkGray
    Write-Host '    every Docker container, image and volume this module does not own' -ForegroundColor DarkGray
    Write-Host ''
    Write-Host '  Afterwards: coder pull, then coder, and sign in again.' -ForegroundColor DarkGray
    Write-Host ''
}

function Remove-Coder {
    <#
    .SYNOPSIS
        Removes everything coder owns - containers, volumes, images and host
        keys - after asking. Aliased to `nukecoder`.

    .DESCRIPTION
        The teardown of last resort, for when the state behind a container is
        the problem rather than the container: a poisoned volume, a half-signed-in
        keyring, an image that will not boot. It is the reset that `coder clean`
        and `killcoder -Remove` deliberately are not, because those two exist to
        keep exactly the state this one deletes.

        In order, because the order is load-bearing - Docker refuses to remove a
        volume an existing container references, even a stopped one:

          1. every coder container, stopped and removed, through Stop-Coder
          2. the known_hosts file beside state.json, through the same call
          3. the coder-owned named volumes
          4. every tag in the image repository CODER_IMAGE names, and any
             legacy local coder:* tags

        SCOPE, since the name promises more than it does: coder-owned objects
        only. Containers are found the way `coder list` finds them - by
        coder.managed label, by compose project, by image ancestry. Volumes and
        images are matched by name, in Select-CoderVolumeName and
        Get-CoderImage, which document how. Unrelated Docker work on this
        machine is not touched, and this is NOT `docker system prune`.

        state.json survives, for the reason Stop-Coder gives: its entries
        reserve each project's SSH port, and keeping them is what puts a folder
        back on the port it had. It also costs nothing to keep - an entry
        pointing at a container that no longer exists simply gets recreated.

        ~\.coder survives as well: the agent folders, and ~\.coder\vision\<container
        name>, which is what the next `coder start` in that folder reads back.
        They are bind mounts rather than volumes, so nothing above reaches them.

    .PARAMETER TimeoutSec
        Seconds docker waits after SIGTERM before it sends SIGKILL, passed
        through to Stop-Coder.

    .PARAMETER Force
        Skip the confirmation. Required in a non-interactive host, where there
        is nobody to answer the prompt - and the reason the prompt does not
        simply fall through to yes when it cannot be shown.

    .PARAMETER PassThru
        Emit one result object per object removed, rather than only printing
        progress. Kind is container, known_hosts, volume or image.

    .EXAMPLE
        nukecoder

        Print the warning, list what would go, and ask.

    .EXAMPLE
        nukecoder -WhatIf

        The same list, and stop there. The safe way to see the blast radius.

    .EXAMPLE
        nukecoder -Force

        No prompt. For scripts, and for when you have already looked.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [ValidateRange(0, 300)][int]$TimeoutSec = 10,
        [switch]$Force,
        [switch]$PassThru
    )

    Assert-CoderDocker

    $containers = @(Get-CoderContainer)
    $volumes    = @(Get-CoderVolume)
    $images     = @(Get-CoderImage)
    $hadHosts   = Test-Path -LiteralPath $script:KnownHosts

    if (-not $containers -and -not $volumes -and -not $images -and -not $hadHosts) {
        Write-Host 'nukecoder: nothing to remove - no coder containers, volumes, images or host keys.' -ForegroundColor DarkGray
        return
    }

    Show-CoderNukeWarning -Container $containers -Volume $volumes -Image $images -HasKnownHosts $hadHosts

    # -WhatIf approves the run so the ShouldProcess calls below can each report
    # what they would do. They are what makes -WhatIf harmless, not this.
    $approved = $Force.IsPresent -or $WhatIfPreference
    if (-not $approved) {
        # PromptForChoice rather than ShouldContinue or ConfirmImpact='High',
        # for ONE reason: those two default to Yes, so a stray Enter nukes.
        # This defaults to No. It is also asked once for the whole set, and
        # unlike -Confirm it cannot be switched off by a preference somebody
        # left in a profile.
        $choices = [System.Management.Automation.Host.ChoiceDescription[]]@(
            [System.Management.Automation.Host.ChoiceDescription]::new(
                '&Yes', 'Remove every object listed above. There is no undo.'),
            [System.Management.Automation.Host.ChoiceDescription]::new(
                '&No',  'Leave everything exactly as it is.')
        )
        try {
            $approved = 0 -eq $Host.UI.PromptForChoice(
                'nukecoder',
                'Remove every coder container, volume, image and host key listed above?',
                $choices, 1)
        } catch {
            # A host with no prompt available throws rather than returning no.
            # Turning that into "yes" would be the worst possible default.
            throw 'nukecoder needs an interactive host to ask for confirmation. Pass -Force to skip the prompt, or -WhatIf to see what it would remove.'
        }
    }
    if (-not $approved) {
        Write-Host 'nukecoder: cancelled. Nothing was removed.' -ForegroundColor DarkGray
        return
    }

    # Containers and host keys, through the function that already knows how:
    # Stop-Coder unpauses what is paused, stops with the flag that defeats
    # --restart unless-stopped, removes, sweeps the auth-watch jobs, and takes
    # known_hosts with -Hosts. A second copy of that here is the copy that rots.
    # $WhatIfPreference reaches it on its own - preference variables inherit.
    $results = @(foreach ($r in @(Stop-Coder -TimeoutSec $TimeoutSec -Remove -Hosts -PassThru)) {
        [pscustomobject]@{ Kind = 'container'; Target = $r.Container; Action = $r.Action; Error = $r.Error }
    })

    if ($hadHosts) {
        $results += [pscustomobject]@{
            Kind   = 'known_hosts'
            Target = $script:KnownHosts
            Action = if (Test-Path -LiteralPath $script:KnownHosts) { 'left in place' } else { 'removed' }
            Error  = $null
        }
    }

    $results += @(foreach ($v in $volumes) {
        if (-not $PSCmdlet.ShouldProcess($v, 'Remove volume')) { continue }
        $action = 'removed'; $problem = $null
        Write-Host "  removing volume $v" -ForegroundColor DarkGray
        $out = docker volume remove $v 2>&1
        if ($LASTEXITCODE -ne 0) {
            # Almost always "volume is in use": a container outside this
            # module's reach still references it. Reported, never forced -
            # there is no --force that would make it safe.
            $action = 'failed'; $problem = ($out | Out-String).Trim()
            Write-Warning "volume ${v}: $problem"
        }
        [pscustomobject]@{ Kind = 'volume'; Target = $v; Action = $action; Error = $problem }
    })

    $results += @(foreach ($i in $images) {
        if (-not $PSCmdlet.ShouldProcess($i.Reference, 'Remove image')) { continue }
        $action = 'removed'; $problem = $null
        Write-Host "  removing image $($i.Reference)" -ForegroundColor DarkGray
        # --force because a tag is removable while a stopped container from a
        # foreign project still references the image; without it one such
        # container leaves the whole repository behind.
        $out = docker image remove --force $i.Reference 2>&1
        if ($LASTEXITCODE -ne 0) {
            $action = 'failed'; $problem = ($out | Out-String).Trim()
            Write-Warning "image $($i.Reference): $problem"
        }
        [pscustomobject]@{ Kind = 'image'; Target = $i.Reference; Action = $action; Error = $problem }
    })

    if (-not $WhatIfPreference) {
        $gone   = @($results | Where-Object { $_.Action -in @('removed','stopped') }).Count
        $failed = @($results | Where-Object { $_.Action -eq 'failed' }).Count
        $tail   = if ($failed) { ", $failed failed" } else { '' }
        Write-Host "nukecoder: $gone object(s) removed$tail" -ForegroundColor $(
            if ($failed) { 'Yellow' } else { 'Green' })
        Write-Host '  next: coder pull, then coder' -ForegroundColor DarkGray
    }

    if ($PassThru) { $results }
}

# ------------------------------------------------------------------ splash --
# The host-side greeting, printed by the module at the end of Import-Module.
#
# The container has its own splash (the image's coder-banner) and this is
# deliberately NOT that one. coder-banner reports a live toolchain into an SSH
# session, so it probes versions and caches them; this side may not even have an
# image yet, so it teaches the four commands that get you one. What the two
# share is the idea: the first thing printed tells you what to type next.

# The wordmark, one base64 row per entry, decoded at import. Round trip, both
# directions - the art is edited as plain text and re-encoded, never by hand:
#
#   $rows | % { [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($_)) }
#   $script:SplashLogoEncoded | % { [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($_)) }
$script:SplashLogoEncoded = @(
    'IC5kODg4OGIuICAgLmQ4ODg4OGIuICA4ODg4ODg4Yi4gIDg4ODg4ODg4ODggODg4ODg4OGIu',
    'ZDg4UCAgWTg4YiBkODhQIiAiWTg4YiA4ODggICJZODhiIDg4OCAgICAgICAgODg4ICAgWTg4Yg==',
    'ODg4ICAgIDg4OCA4ODggICAgIDg4OCA4ODggICAgODg4IDg4OCAgICAgICAgODg4ICAgIDg4OA==',
    'ODg4ICAgICAgICA4ODggICAgIDg4OCA4ODggICAgODg4IDg4ODg4ODggICAgODg4ICAgZDg4UA==',
    'ODg4ICAgICAgICA4ODggICAgIDg4OCA4ODggICAgODg4IDg4OCAgICAgICAgODg4ODg4OFAi',
    'ODg4ICAgIDg4OCA4ODggICAgIDg4OCA4ODggICAgODg4IDg4OCAgICAgICAgODg4IFQ4OGI=',
    'WTg4YiAgZDg4UCBZODhiLiAuZDg4UCA4ODggIC5kODhQIDg4OCAgICAgICAgODg4ICBUODhi',
    'ICJZODg4OFAiICAgIlk4ODg4OFAiICA4ODg4ODg4UCIgIDg4ODg4ODg4ODggODg4ICAgVDg4Yg=='
)

# A bad entry must not fail the import - the greeting is not worth that - so a
# failed decode leaves the logo empty and Show-CoderSplash falls back to the
# compact wordmark it already draws for a narrow terminal.
$script:SplashLogo = @()
try {
    $script:SplashLogo = @($script:SplashLogoEncoded | ForEach-Object {
        [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($_))
    })
} catch {
    $script:SplashLogo = @()
}

# Amber at the top bleeding to cyan at the bottom, the same sweep coder-banner
# paints in 24-bit colour, mapped onto the sixteen console colours every host
# agrees on. One entry per logo row - the two are indexed together.
$script:SplashGradient = @('Yellow','Yellow','DarkYellow','Red',
                           'Magenta','Magenta','Cyan','DarkCyan')

# The getting-started roster. Label and blurb are separate so the columns line
# up whatever the longest label happens to be.
$script:SplashCommands = @(
    @{ Cmd = 'coder';             Text = "💻 - open a shell in your container, in this folder; starts it if needed" },
    @{ Cmd = 'coder pull';        Text = '💻 - pull the published image every container starts from' },
    @{ Cmd = 'coder list';        Text = '💻 - every managed container, with its port, Vision URL and mounted folder' },
    @{ Cmd = 'killcoder';         Text = '🔪 - stop every managed container, leaving them on disk' },
    @{ Cmd = 'killcoder -Remove'; Text = '🔪 - stop and delete them; the shared volumes survive' },
    @{ Cmd = 'nukecoder';         Text = '💣 - delete the volumes and image too - warns, then asks y/n' }
)

# ModuleVersion lives in exactly ONE place, posh-codeWrapper.psd1, and the
# splash reads it from there rather than restating it - a wordmark advertising a
# version the manifest does not claim is worse than printing no version at all.
#
# Read once, here, rather than per splash: Import-PowerShellDataFile parses a
# manifest as data and never executes it, but it is still file I/O, and a
# greeting is the last place to pay for it. $script:Manifest is resolved from
# $PSScriptRoot, so this finds the version whichever way the module was imported
# - including the .psm1 directly, where the module object reports none at all.
$script:ManifestVersion = $null
try {
    if (Test-Path -LiteralPath $script:Manifest) {
        $script:ManifestVersion = (Import-PowerShellDataFile -LiteralPath $script:Manifest).ModuleVersion
    }
} catch {
    # A module copied away from its manifest still has to import and still has
    # to greet. The splash simply drops the version in that case.
}

function Test-CoderSplashWanted {
    <#
    .SYNOPSIS
        Whether importing the module should greet the caller.
    .DESCRIPTION
        Gates the AUTOMATIC splash only. Calling Show-CoderSplash by hand always
        prints: somebody who typed the command asked for it.

        Silent for anyone who did not ask - a script capturing output, an
        automation host, a -NonInteractive shell - and for anyone who opted out.
        CODER_NO_BANNER is honoured beside CODER_NO_SPLASH because it is what
        the container side already reads, so one setting silences both halves.
    #>
    if ($env:CODER_NO_SPLASH -or $env:CODER_NO_BANNER) { return $false }
    if (-not [Environment]::UserInteractive) { return $false }

    # Redirected output is a pipeline or a transcript, never a person.
    try { if ([Console]::IsOutputRedirected) { return $false } } catch { }

    foreach ($a in [Environment]::GetCommandLineArgs()) {
        if ($a -like '-noni*' -or $a -like '/noni*') { return $false }
    }
    return $true
}

function Show-CoderSplash {
    <#
    .SYNOPSIS
        Prints the CODER wordmark and the commands worth knowing first.
    .DESCRIPTION
        Degrades on width the way coder-banner does: under 62 columns - four
        narrower than the wordmark and its indent need - the
        wordmark is dropped rather than wrapped, because a splash that corrupts
        the scrollback is worse than no splash at all. The command roster is
        never dropped - it is the entire point of printing anything.
    #>
    [CmdletBinding()]
    param()

    # RawUI is absent in some hosts and throws in others; 80 is the safe floor.
    $width = 0
    try { $width = [int]$Host.UI.RawUI.WindowSize.Width } catch { $width = 0 }
    if ($width -le 0) { $width = 80 }

    $version = if ($script:ManifestVersion) { "  v$($script:ManifestVersion)" } else { '' }

    Write-Host ''
    if ($width -ge 62 -and $script:SplashLogo.Count -gt 0) {
        for ($i = 0; $i -lt $script:SplashLogo.Count; $i++) {
            # Modulo: an index error here would be a failed import.
            $colour = $script:SplashGradient[$i % $script:SplashGradient.Count]
            Write-Host "  $($script:SplashLogo[$i])" -ForegroundColor $colour
        }
    } else {
        Write-Host '  == C O D E R ==' -ForegroundColor Yellow
    }

    Write-Host "`n$version`n  SpecKit Development" -ForegroundColor DarkCyan
    Write-Host '  ' -NoNewline
    for ($i=0;$i-le78;$i++){Write-Host '-' -ForegroundColor DarkCyan -NoNewline}
    Write-Host ""

    $pad = ($script:SplashCommands.Cmd | Measure-Object -Property Length -Maximum).Maximum
    foreach ($c in $script:SplashCommands) {
        Write-Host "  " -NoNewline
        Write-Host $c.Cmd.PadRight($pad) -ForegroundColor Yellow -NoNewline
        Write-Host "   $($c.Text)" -ForegroundColor DarkGray
    }

    Write-Host "`n  Get-Help coder -Full lists every subcommand." -ForegroundColor DarkGray
    Write-Host "`n  FIRST TIME HERE? Run " -ForegroundColor Cyan -NoNewline
    Write-Host " coder pull " -BackgroundColor Red -ForegroundColor Black -NoNewline
    Write-HOst " to get started with your first instance, enjoy!  `n" -ForegroundColor Cyan
}

Set-Alias -Name coder -Value Invoke-Coder
Set-Alias -Name killcoder -Value Stop-Coder
Set-Alias -Name nukecoder -Value Remove-Coder
Export-ModuleMember -Function Invoke-Coder, Invoke-CoderPull, Get-CoderKey, Get-CoderContainer, Stop-Coder, Remove-Coder `
                    -Alias coder, killcoder, nukecoder
if (Test-CoderSplashWanted) { Show-CoderSplash }

