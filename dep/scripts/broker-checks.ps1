<#
.SYNOPSIS
    Checks for the host browser broker (dep/windows/browser-broker).

.DESCRIPTION
    Dot-sourced by dep/scripts/test.ps1, which supplies Test-Step and the
    failure count. Runs on its own as well, for a quick red/green loop while
    working on the broker:

        pwsh -NoProfile -File dep/scripts/broker-checks.ps1

    Pure checks need nothing. Checks marked "live" start Edge and are skipped
    where Edge is not installed.
#>
[CmdletBinding()]
param()

$standalone = -not (Get-Command Test-Step -ErrorAction SilentlyContinue)
if ($standalone) {
    $ErrorActionPreference = 'Stop'
    $script:Failed = 0
    function Test-Step {
        param([string]$Name, [scriptblock]$Body)
        try { & $Body; Write-Host "  PASS  $Name" -ForegroundColor Green }
        catch {
            Write-Host "  FAIL  $Name" -ForegroundColor Red
            Write-Host "        $($_.Exception.Message)" -ForegroundColor DarkGray
            $script:Failed++
        }
    }
}

$brokerDir = Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'dep/windows/browser-broker'
. (Join-Path $brokerDir 'BrokerCore.ps1')

function Assert-Equal($Expected, $Actual, [string]$What) {
    if ($Expected -cne $Actual) { throw "$What`: expected <$Expected>, got <$Actual>" }
}
function Assert-True([bool]$Condition, [string]$What) { if (-not $Condition) { throw $What } }

Write-Host "`nbrowser broker" -ForegroundColor Cyan

Test-Step 'broker core compiles' {
    Import-CoderBrokerCore
    if (-not ('CoderBroker.Tokens' -as [type])) { throw 'CoderBroker.Tokens is missing after compiling' }
}

# ------------------------------------------------------------------ tokens --
Test-Step 'master token is 64 lowercase hex chars and fresh each time' {
    $a = [CoderBroker.Tokens]::NewMasterToken(); $b = [CoderBroker.Tokens]::NewMasterToken()
    Assert-True ($a -cmatch '^[0-9a-f]{64}$') "not 64 lowercase hex: $a"
    Assert-True ($a -ne $b) 'two master tokens were equal'
}

Test-Step 'container token is HMAC-SHA256(master, "container:" + name), lowercase hex' {
    $master = 'aa' * 32
    $h = [System.Security.Cryptography.HMACSHA256]::new([Text.Encoding]::UTF8.GetBytes($master))
    $want = ([BitConverter]::ToString($h.ComputeHash([Text.Encoding]::UTF8.GetBytes('container:coder-a-1234'))) -replace '-', '').ToLowerInvariant()
    Assert-Equal $want ([CoderBroker.Tokens]::ForContainer($master, 'coder-a-1234')) 'derived token'
    Assert-True ([CoderBroker.Tokens]::ForContainer($master, 'coder-a-1234') -ne [CoderBroker.Tokens]::ForContainer($master, 'coder-b-1234')) 'two containers got the same token'
}

Test-Step 'token comparison rejects null, empty, a prefix and a different token' {
    $t = [CoderBroker.Tokens]::NewMasterToken()
    Assert-True ([CoderBroker.Tokens]::Matches($t, $t)) 'identical token did not match'
    foreach ($bad in @($null, '', $t.Substring(0, 63), ($t.Substring(0, 63) + 'x'), $t.ToUpperInvariant())) {
        Assert-True (-not [CoderBroker.Tokens]::Matches($t, $bad)) "accepted <$bad>"
    }
    Assert-True (-not [CoderBroker.Tokens]::Matches($null, $null)) 'null expected matched null presented'
}

# ------------------------------------------------------------------- gate --
# Gate.Check(method, path, host, origin, authorization, containerHeader, port, master) -> Status/Role/Container
$gm = 'ab' * 32; $gport = 19220
$ctok = [CoderBroker.Tokens]::ForContainer($gm, 'coder-a-1')
function Invoke-Gate([string]$Method = 'GET', [string]$Path = '/health', [string]$HostHeader = "127.0.0.1:$gport",
                     [string]$Origin, [string]$Auth, [string]$Container) {
    [CoderBroker.Gate]::Check($Method, $Path, $HostHeader, $Origin, $Auth, $Container, $gport, $gm)
}

Test-Step 'gate: only loopback, localhost and host.docker.internal on the broker port pass the Host check' {
    foreach ($h in "127.0.0.1:$gport", "localhost:$gport", "host.docker.internal:$gport", "LOCALHOST:$gport") {
        Assert-Equal 200 (Invoke-Gate -HostHeader $h).Status "Host $h"
    }
    foreach ($h in 'evil.example', "evil.example:$gport", '127.0.0.1:9999', "192.168.65.254:$gport", '', "127.0.0.1:$gport.evil") {
        Assert-Equal 421 (Invoke-Gate -HostHeader $h).Status "Host <$h>"
    }
}

Test-Step 'gate: any Origin header is refused, even with a valid token' {
    Assert-Equal 403 (Invoke-Gate -Origin 'https://evil.example').Status '/health with Origin'
    Assert-Equal 403 (Invoke-Gate -Path '/v1/sessions' -Origin 'null' -Auth "Bearer $ctok" -Container 'coder-a-1').Status 'sessions with Origin'
}

Test-Step 'gate: /health is public and GET-only' {
    $r = Invoke-Gate; Assert-Equal 200 $r.Status 'GET /health'; Assert-Equal 'public' $r.Role 'role'
    Assert-Equal 405 (Invoke-Gate -Method POST).Status 'POST /health'
}

Test-Step 'gate: admin paths take the master token and nothing else' {
    $r = Invoke-Gate -Path '/v1/admin/status' -Auth "Bearer $gm"; Assert-Equal 200 $r.Status 'master'; Assert-Equal 'admin' $r.Role 'role'
    Assert-Equal 401 (Invoke-Gate -Path '/v1/admin/status').Status 'no token'
    Assert-Equal 401 (Invoke-Gate -Path '/v1/admin/status' -Auth "Bearer $ctok" -Container 'coder-a-1').Status 'container token on admin'
    Assert-Equal 401 (Invoke-Gate -Path "/v1/admin/status?token=$gm").Status 'master token in the query string'
    Assert-Equal 401 (Invoke-Gate -Path '/v1/admin/status' -Auth $gm).Status 'token without the Bearer scheme'
}

Test-Step 'gate: session paths take only the token derived for the named container' {
    $r = Invoke-Gate -Method POST -Path '/v1/sessions' -Auth "Bearer $ctok" -Container 'coder-a-1'
    Assert-Equal 200 $r.Status 'own token'; Assert-Equal 'container' $r.Role 'role'; Assert-Equal 'coder-a-1' $r.Container 'container'
    Assert-Equal 200 (Invoke-Gate -Method DELETE -Path '/v1/sessions/abc' -Auth "Bearer $ctok" -Container 'coder-a-1').Status 'DELETE own'
    Assert-Equal 401 (Invoke-Gate -Path '/v1/sessions' -Auth "Bearer $ctok").Status 'no X-Coder-Container'
    Assert-Equal 401 (Invoke-Gate -Path '/v1/sessions' -Auth "Bearer $ctok" -Container 'coder-b-1').Status "A's token claiming to be B"
    Assert-Equal 401 (Invoke-Gate -Path '/v1/sessions' -Auth "Bearer $gm" -Container 'coder-a-1').Status 'master token on a container path'
    Assert-Equal 400 (Invoke-Gate -Path '/v1/sessions' -Auth "Bearer $ctok" -Container '../etc').Status 'invalid container name'
}

Test-Step 'gate: /cdp/<name>/ must name the same container as the token' {
    Assert-Equal 200 (Invoke-Gate -Path '/cdp/coder-a-1/json/version' -Auth "Bearer $ctok" -Container 'coder-a-1').Status 'own'
    Assert-Equal 403 (Invoke-Gate -Path '/cdp/coder-b-1/json/version' -Auth "Bearer $ctok" -Container 'coder-a-1').Status "A reaching B's browser"
    Assert-Equal 401 (Invoke-Gate -Path '/cdp/coder-a-1/json/version').Status 'no token'
}

Test-Step 'gate: unknown paths are 404 after the Host and Origin checks' {
    Assert-Equal 404 (Invoke-Gate -Path '/json/version').Status 'bare CDP path'
    Assert-Equal 421 (Invoke-Gate -Path '/json/version' -HostHeader 'evil.example').Status 'Host check first'
}

# ------------------------------------------------------------ rate limit --
Test-Step 'rate limiter: 30 per 10 s per key, then refuses until the window passes' {
    $rl = [CoderBroker.RateLimiter]::new(30, [TimeSpan]::FromSeconds(10))
    $t = [DateTime]::new(2026, 12, 21, 12, 0, 0, [DateTimeKind]::Utc)
    for ($i = 0; $i -lt 30; $i++) { Assert-True $rl.Allow('a', $t.AddMilliseconds($i)) "request $($i + 1) refused" }
    Assert-True (-not $rl.Allow('a', $t.AddSeconds(1))) '31st request inside the window allowed'
    Assert-True $rl.Allow('b', $t.AddSeconds(1)) 'another key was limited by the first'
    Assert-True $rl.Allow('a', $t.AddSeconds(10.1)) 'still refused after the window passed'
}

# --------------------------------------------------------- target filter --
# Synthetic CDP traffic. The filter is pure: each call returns the messages to
# send, in order, each addressed to the Client (container) or to Edge.
function ConvertTo-CdpBytes($Message) { [Text.Encoding]::UTF8.GetBytes(($Message | ConvertTo-Json -Compress -Depth 12)) }
function Read-Outgoing($List) {
    @($List | ForEach-Object { [pscustomobject]@{ To = "$($_.To)"; Msg = ([Text.Encoding]::UTF8.GetString($_.Data) | ConvertFrom-Json -Depth 12); Raw = $_.Data } })
}
function New-TestFilter([string[]]$Allowed = @()) {
    $set = [System.Collections.Concurrent.ConcurrentDictionary[string, byte]]::new()
    foreach ($a in $Allowed) { $null = $set.TryAdd($a, 0) }
    $adopted = [System.Collections.Generic.List[string]]::new()
    $f = [CoderBroker.TargetFilter]::new($set, [Action[string]] { param($id) $adopted.Add($id) }.GetNewClosure())
    [pscustomobject]@{ Filter = $f; Allowed = $set; Adopted = $adopted }
}
function New-TargetInfo([string]$Id, [string]$Type = 'page', [string]$Opener) {
    $i = [ordered]@{ targetId = $Id; type = $Type; title = $Id; url = "about:blank#$Id"; attached = $true }
    if ($Opener) { $i.openerId = $Opener }
    $i
}
function Send-FromEdge($T, $Message) { Read-Outgoing $T.Filter.FromEdge((ConvertTo-CdpBytes $Message)) }
function Send-FromClient($T, $Message) { Read-Outgoing $T.Filter.FromClient((ConvertTo-CdpBytes $Message)) }
function New-Attached([string]$Session, $Info, [bool]$Waiting = $true, [string]$Parent) {
    $m = [ordered]@{ method = 'Target.attachedToTarget'; params = [ordered]@{ sessionId = $Session; targetInfo = $Info; waitingForDebugger = $Waiting } }
    if ($Parent) { $m.sessionId = $Parent }
    $m
}

Test-Step 'filter: an allowed page attach reaches the container unchanged' {
    $t = New-TestFilter -Allowed 'T1'
    $o = Send-FromEdge $t (New-Attached 'S1' (New-TargetInfo 'T1'))
    Assert-Equal 1 $o.Count 'message count'; Assert-Equal 'Client' $o[0].To 'destination'
    Assert-Equal 'S1' $o[0].Msg.params.sessionId 'session'
}

Test-Step 'filter: a hidden page attach is resumed and detached by the proxy, never shown' {
    $t = New-TestFilter -Allowed 'T1'
    $o = Send-FromEdge $t (New-Attached 'SH' (New-TargetInfo 'HARNESS'))
    Assert-Equal 2 $o.Count 'message count'
    Assert-True (@($o | Where-Object To -eq 'Client').Count -eq 0) 'something reached the container'
    Assert-Equal 'Runtime.runIfWaitingForDebugger' $o[0].Msg.method 'first command'; Assert-Equal 'SH' $o[0].Msg.sessionId 'resume session'
    Assert-Equal 'Target.detachFromTarget' $o[1].Msg.method 'second command'; Assert-Equal 'SH' $o[1].Msg.params.sessionId 'detach session'
    Assert-True ($o[0].Msg.id -ge 2000000000) 'proxy command id is not in the proxy range'
    # Everything about that session afterwards is swallowed, including the replies to the proxy's own commands.
    Assert-Equal 0 (Send-FromEdge $t ([ordered]@{ id = $o[0].Msg.id; result = @{}; sessionId = 'SH' })).Count 'reply to proxy command'
    Assert-Equal 0 (Send-FromEdge $t ([ordered]@{ method = 'Page.frameNavigated'; params = @{}; sessionId = 'SH' })).Count 'event on hidden session'
    Assert-Equal 0 (Send-FromEdge $t ([ordered]@{ method = 'Target.detachedFromTarget'; params = @{ sessionId = 'SH'; targetId = 'HARNESS' } })).Count 'detach notice'
}

Test-Step 'filter: a hidden attach that is not waiting is only detached' {
    $t = New-TestFilter
    $o = Send-FromEdge $t (New-Attached 'SH' (New-TargetInfo 'X') -Waiting $false)
    Assert-Equal 1 $o.Count 'message count'; Assert-Equal 'Target.detachFromTarget' $o[0].Msg.method 'command'
}

Test-Step 'filter: discovery events for hidden targets are dropped, for allowed ones kept' {
    $t = New-TestFilter -Allowed 'T1'
    foreach ($m in 'Target.targetCreated', 'Target.targetInfoChanged') {
        Assert-Equal 0 (Send-FromEdge $t ([ordered]@{ method = $m; params = @{ targetInfo = (New-TargetInfo 'HIDDEN') } })).Count "$m hidden"
        Assert-Equal 1 (Send-FromEdge $t ([ordered]@{ method = $m; params = @{ targetInfo = (New-TargetInfo 'T1') } })).Count "$m allowed"
    }
    foreach ($m in 'Target.targetDestroyed', 'Target.targetCrashed') {
        Assert-Equal 0 (Send-FromEdge $t ([ordered]@{ method = $m; params = @{ targetId = 'HIDDEN' } })).Count "$m hidden"
        Assert-Equal 1 (Send-FromEdge $t ([ordered]@{ method = $m; params = @{ targetId = 'T1' } })).Count "$m allowed"
    }
}

Test-Step 'filter: Target.getTargets is trimmed to allowed pages and the browser target' {
    $t = New-TestFilter -Allowed 'T1'
    $null = Send-FromClient $t ([ordered]@{ id = 7; method = 'Target.getTargets'; params = @{} })
    $reply = [ordered]@{ id = 7; result = @{ targetInfos = @((New-TargetInfo 'T1'), (New-TargetInfo 'HARNESS'), (New-TargetInfo 'SW' 'service_worker'), (New-TargetInfo 'B' 'browser')) } }
    $o = Send-FromEdge $t $reply
    Assert-Equal 1 $o.Count 'message count'
    Assert-Equal 'T1,B' (($o[0].Msg.result.targetInfos | ForEach-Object targetId) -join ',') 'visible targets'
}

Test-Step 'filter: attach/activate/close/getTargetInfo on a hidden id are refused with a CDP error' {
    $t = New-TestFilter -Allowed 'T1'
    $n = 20
    foreach ($m in 'Target.attachToTarget', 'Target.activateTarget', 'Target.closeTarget', 'Target.getTargetInfo') {
        $n++
        $o = Send-FromClient $t ([ordered]@{ id = $n; method = $m; params = @{ targetId = 'HARNESS' } })
        Assert-Equal 1 $o.Count "$m count"; Assert-Equal 'Client' $o[0].To "$m destination"
        Assert-Equal $n $o[0].Msg.id "$m id"; Assert-True ($o[0].Msg.error.message -match 'coder broker') "$m error text"
        $ok = Send-FromClient $t ([ordered]@{ id = $n + 100; method = $m; params = @{ targetId = 'T1' } })
        Assert-Equal 'Edge' $ok[0].To "$m on an allowed id"
    }
}

Test-Step 'filter: a page''s own session is filtered like the root connection' {
    $t = New-TestFilter -Allowed 'T1'
    $null = Send-FromEdge $t (New-Attached 'S1' (New-TargetInfo 'T1'))
    $o = Send-FromClient $t ([ordered]@{ id = 5; sessionId = 'S1'; method = 'Target.attachToTarget'; params = @{ targetId = 'HARNESS'; flatten = $true } })
    Assert-Equal 'Client' $o[0].To 'attach destination'; Assert-Equal 'S1' $o[0].Msg.sessionId 'sessionId on the error'
    $null = Send-FromClient $t ([ordered]@{ id = 6; sessionId = 'S1'; method = 'Target.getTargets'; params = @{} })
    $r = Send-FromEdge $t ([ordered]@{ id = 6; sessionId = 'S1'; result = @{ targetInfos = @((New-TargetInfo 'T1'), (New-TargetInfo 'HARNESS')) } })
    Assert-Equal 'T1' (($r[0].Msg.result.targetInfos | ForEach-Object targetId) -join ',') 'visible targets'
}

Test-Step 'filter: commands that would read host files or bypass the filter are refused' {
    $t = New-TestFilter -Allowed 'T1'
    $n = 200
    foreach ($c in @(@('Target.createTarget', @{ url = 'file:///C:/x' }), @('Page.navigate', @{ url = 'file:///C:/x' }), @('DOM.setFileInputFiles', @{ files = @('C:\x') }),
                     @('Target.exposeDevToolsProtocol', @{ targetId = 'T1' }), @('Target.sendMessageToTarget', @{ message = '{}' }))) {
        $n++
        $o = Send-FromClient $t ([ordered]@{ id = $n; method = $c[0]; params = $c[1] })
        Assert-Equal 'Client' $o[0].To "$($c[0]) destination"; Assert-True ($o[0].Msg.error.message -match 'coder broker') "$($c[0]) error text"
    }
}

Test-Step 'filter: a refusal on a browser session carries that sessionId back' {
    $t = New-TestFilter
    $null = Send-FromEdge $t (New-Attached 'BS' (New-TargetInfo 'BROWSER' 'browser') -Waiting $false)
    $o = Send-FromClient $t ([ordered]@{ id = 5; sessionId = 'BS'; method = 'Target.closeTarget'; params = @{ targetId = 'HARNESS' } })
    Assert-Equal 'Client' $o[0].To 'destination'; Assert-Equal 'BS' $o[0].Msg.sessionId 'sessionId on the error'
}

Test-Step 'filter: a created tab''s attach is held until the createTarget reply, then released ahead of it' {
    $t = New-TestFilter
    $fwd = Send-FromClient $t ([ordered]@{ id = 3; method = 'Target.createTarget'; params = @{ url = 'about:blank' } })
    Assert-Equal 'Edge' $fwd[0].To 'createTarget forwarded'
    Assert-Equal 0 (Send-FromEdge $t (New-Attached 'SN' (New-TargetInfo 'NEW'))).Count 'attach was not held'
    Assert-Equal 0 (Send-FromEdge $t (New-Attached 'SU' (New-TargetInfo 'USERTAB'))).Count 'unrelated attach was not held'
    $o = Send-FromEdge $t ([ordered]@{ id = 3; result = @{ targetId = 'NEW' } })
    $toClient = @($o | Where-Object To -eq 'Client')
    Assert-Equal 2 $toClient.Count 'messages to the container'
    Assert-Equal 'Target.attachedToTarget' $toClient[0].Msg.method 'attach first'
    Assert-Equal 3 $toClient[1].Msg.id 'reply second'
    Assert-True (@($o | Where-Object { $_.To -eq 'Edge' -and $_.Msg.params.sessionId -eq 'SU' }).Count -ge 1) 'the unrelated tab was not detached'
    Assert-True $t.Allowed.ContainsKey('NEW') 'created tab not allow-listed'
    Assert-Equal 'NEW' ($t.Adopted -join ',') 'adoption callback'
}

Test-Step 'filter: a popup opened by an allowed page is adopted' {
    $t = New-TestFilter -Allowed 'T1'
    $o = Send-FromEdge $t (New-Attached 'SP' (New-TargetInfo 'POP' -Opener 'T1'))
    Assert-Equal 'Client' $o[0].To 'destination'
    Assert-True $t.Allowed.ContainsKey('POP') 'popup not allow-listed'
    Assert-Equal 'POP' ($t.Adopted -join ',') 'adoption callback'
    $o2 = Send-FromEdge $t (New-Attached 'SQ' (New-TargetInfo 'POP2' -Opener 'HARNESS'))
    Assert-True (@($o2 | Where-Object To -eq 'Client').Count -eq 0) 'popup of a hidden page was shown'
}

Test-Step 'filter: browser sessions are kept and filtered like the root connection' {
    $t = New-TestFilter -Allowed 'T1'
    $o = Send-FromEdge $t (New-Attached 'BS' (New-TargetInfo 'BROWSER' 'browser') -Waiting $false)
    Assert-Equal 'Client' $o[0].To 'browser attach shown'
    $null = Send-FromClient $t ([ordered]@{ id = 9; sessionId = 'BS'; method = 'Target.getTargets'; params = @{} })
    $r = Send-FromEdge $t ([ordered]@{ id = 9; sessionId = 'BS'; result = @{ targetInfos = @((New-TargetInfo 'T1'), (New-TargetInfo 'HARNESS')) } })
    Assert-Equal 'T1' (($r[0].Msg.result.targetInfos | ForEach-Object targetId) -join ',') 'trimmed on the browser session'
    # attachToBrowserTarget replies register the session the same way.
    $null = Send-FromClient $t ([ordered]@{ id = 10; method = 'Target.attachToBrowserTarget'; params = @{} })
    $null = Send-FromEdge $t ([ordered]@{ id = 10; result = @{ sessionId = 'BS2' } })
    $h = Send-FromEdge $t ([ordered]@{ sessionId = 'BS2'; method = 'Target.attachedToTarget'; params = @{ sessionId = 'SX'; targetInfo = (New-TargetInfo 'HARNESS'); waitingForDebugger = $false } })
    Assert-True (@($h | Where-Object To -eq 'Client').Count -eq 0) 'hidden attach on the second browser session was shown'
}

Test-Step 'filter: traffic on an allowed child session passes byte-for-byte' {
    $t = New-TestFilter -Allowed 'T1'
    $null = Send-FromEdge $t (New-Attached 'S1' (New-TargetInfo 'T1'))
    $bytes = [Text.Encoding]::UTF8.GetBytes('{"method":"Page.screencastFrame","params":{"data":"' + ('A' * 5000) + '"},"sessionId":"S1"}')
    $o = $t.Filter.FromEdge($bytes)
    Assert-Equal 1 $o.Count 'count'
    Assert-True ([Linq.Enumerable]::SequenceEqual([byte[]]$o[0].Data, [byte[]]$bytes)) 'bytes changed'
    $c = $t.Filter.FromClient([Text.Encoding]::UTF8.GetBytes('{"id":4,"method":"Runtime.evaluate","params":{"expression":"1"},"sessionId":"S1"}'))
    Assert-Equal 'Edge' "$($c[0].To)" 'client command on allowed session'
}

# ------------------------------------------------------ container lookup --
function New-InspectJson([bool]$Running = $true, [string]$Managed = '1', [string]$Hash = 'h1', [string]$HarnessPort = '3081') {
    ConvertTo-Json -Depth 6 -Compress -InputObject @(@{ State = @{ Running = $Running }; Config = @{ Labels = @{ 'coder.managed' = $Managed; 'coder.hash' = $Hash; 'coder.harness.port' = $HarnessPort } } })
}

Test-Step 'containers: a running coder.managed container yields its hash and harness port' {
    $c = [CoderBroker.ContainerInfo]::FromInspect('coder-a-1', (New-InspectJson -Hash 'abc123' -HarnessPort '3085'))
    Assert-Equal 'coder-a-1' $c.Name 'name'; Assert-Equal 'abc123' $c.Hash 'hash'; Assert-Equal 3085 $c.HarnessPort 'harness port'
}

Test-Step 'containers: stopped, unmanaged, hashless or unparseable gives null' {
    foreach ($j in (New-InspectJson -Running $false), (New-InspectJson -Managed ''), (New-InspectJson -Hash ''), '[]', 'not json', '') {
        Assert-Equal $null ([CoderBroker.ContainerInfo]::FromInspect('x', $j)) "accepted <$j>"
    }
}

Test-Step 'containers: lookups are cached for the TTL and repeated after it' {
    $calls = [System.Collections.Generic.List[string]]::new()
    # Built outside the closure: GetNewClosure sees captured variables and global functions only, and
    # New-InspectJson is not global when test.ps1 is called from another script, as GitHub Actions does.
    $json = New-InspectJson
    $inspect = [Func[string, string]] { param($n) $calls.Add($n); $json }.GetNewClosure()
    $r = [CoderBroker.ContainerResolver]::new($inspect, [TimeSpan]::FromSeconds(60))
    $t = [DateTime]::new(2026, 12, 21, 12, 0, 0, [DateTimeKind]::Utc)
    $null = $r.Resolve('coder-a-1', $t); $null = $r.Resolve('coder-a-1', $t.AddSeconds(30))
    Assert-Equal 1 $calls.Count 'cached lookup repeated'
    $null = $r.Resolve('coder-a-1', $t.AddSeconds(61))
    Assert-Equal 2 $calls.Count 'expired lookup not repeated'
    $null = $r.Resolve('coder-a-1', $t.AddSeconds(62), $true)
    Assert-Equal 3 $calls.Count 'fresh lookup served from cache'
}

# ----------------------------------------------------------- edge policy --
Test-Step 'policy: nothing configured is not blocked' {
    $f = Get-CoderEdgePolicyFinding -Policy @{}
    Assert-True (-not $f.Blocked) 'blocked with no policy'
}

Test-Step 'policy: RemoteDebuggingAllowed=0 or DeveloperToolsAvailability=2 blocks, naming the policy' {
    $f = Get-CoderEdgePolicyFinding -Policy @{ RemoteDebuggingAllowed = 0 }
    Assert-True $f.Blocked 'RemoteDebuggingAllowed=0 not blocked'; Assert-True ($f.Detail -match 'RemoteDebuggingAllowed') "detail: $($f.Detail)"
    $f = Get-CoderEdgePolicyFinding -Policy @{ DeveloperToolsAvailability = 2 }
    Assert-True $f.Blocked 'DeveloperToolsAvailability=2 not blocked'; Assert-True ($f.Detail -match 'DeveloperToolsAvailability') "detail: $($f.Detail)"
    foreach ($ok in @(@{ RemoteDebuggingAllowed = 1 }, @{ DeveloperToolsAvailability = 0 }, @{ DeveloperToolsAvailability = 1 })) {
        Assert-True (-not (Get-CoderEdgePolicyFinding -Policy $ok).Blocked) "blocked by $($ok | ConvertTo-Json -Compress)"
    }
}

Test-Step 'policy: per-site DevTools lists are reported, not blocking' {
    $f = Get-CoderEdgePolicyFinding -Policy @{ DeveloperToolsAvailabilityBlocklist = @('https://[*.]appsplatform.us') }
    Assert-True (-not $f.Blocked) 'a site list blocked everything'
    Assert-Equal 'https://[*.]appsplatform.us' ($f.SiteLists.Blocklist -join ',') 'blocklist'
}

Test-Step 'policy: the registry reader returns a table on this machine' {
    $p = Read-CoderEdgePolicy
    Assert-True ($p -is [hashtable]) 'not a hashtable'
}

# ------------------------------------------------------------ state file --
Test-Step 'state: first start writes a master token the current user alone can read' {
    $d = Join-Path ([IO.Path]::GetTempPath()) "coder-broker-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    try {
        $s = Initialize-CoderBrokerState -Directory $d
        Assert-True ($s.masterToken -cmatch '^[0-9a-f]{64}$') "token: $($s.masterToken)"
        $file = Join-Path $d 'broker.json'
        Assert-Equal $s.masterToken ((Get-Content $file -Raw | ConvertFrom-Json).masterToken) 'token on disk'
        $acl = Get-Acl $file
        Assert-True $acl.AreAccessRulesProtected 'ACL still inherits'
        $me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $who = @($acl.Access | ForEach-Object { $_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value } | Sort-Object -Unique)
        Assert-Equal $me ($who -join ',') 'principals with access'
    } finally { Remove-Item $d -Recurse -Force -ErrorAction SilentlyContinue }
}

Test-Step 'state: the token survives a restart and changes only on rotate' {
    $d = Join-Path ([IO.Path]::GetTempPath()) "coder-broker-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    try {
        $a = (Initialize-CoderBrokerState -Directory $d).masterToken
        $b = (Initialize-CoderBrokerState -Directory $d).masterToken
        Assert-Equal $a $b 'token changed on restart'
        $c = (Initialize-CoderBrokerState -Directory $d -Rotate).masterToken
        Assert-True ($c -ne $a) 'rotate kept the token'
        Assert-Equal $c (Initialize-CoderBrokerState -Directory $d).masterToken 'rotated token not kept'
    } finally { Remove-Item $d -Recurse -Force -ErrorAction SilentlyContinue }
}

Test-Step 'state: simultaneous first starts agree on one token and none fails' {
    $d = Join-Path ([IO.Path]::GetTempPath()) "coder-broker-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    $core = Join-Path $brokerDir 'BrokerCore.ps1'
    $pwshExe = (Get-Process -Id $PID).Path
    try {
        $outs = 1..6 | ForEach-Object { Join-Path ([IO.Path]::GetTempPath()) "coder-broker-race-$([guid]::NewGuid().ToString('N')).txt" }
        $script = ". '$core'; `$s = Initialize-CoderBrokerState -Directory '$d'; Set-CoderBrokerRuntime -Directory '$d' -ProcessId `$PID -Port 1; `$s.masterToken"
        $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($script))
        $procs = $outs | ForEach-Object { Start-Process -PassThru -WindowStyle Hidden -FilePath $pwshExe -ArgumentList '-NoProfile', '-EncodedCommand', $enc -RedirectStandardOutput $_ -RedirectStandardError "$_.err" }
        $procs | ForEach-Object { $null = $_.WaitForExit(60000) }
        $codes = @($procs | ForEach-Object ExitCode)
        $errs = ($outs | ForEach-Object { Get-Content "$_.err" -Raw -ErrorAction SilentlyContinue }) -join ''
        Assert-Equal '0,0,0,0,0,0' ($codes -join ',') "exit codes; stderr: $errs"
        $toks = @($outs | ForEach-Object { (Get-Content $_ -Raw).Trim() } | Sort-Object -Unique)
        Assert-Equal 1 $toks.Count "distinct tokens: $($toks -join ' | ')"
        Assert-Equal $toks[0] (Get-Content (Join-Path $d 'broker.json') -Raw | ConvertFrom-Json).masterToken 'token on disk'
    } finally {
        Remove-Item $d -Recurse -Force -ErrorAction SilentlyContinue
        $outs | ForEach-Object { Remove-Item $_, "$_.err" -Force -ErrorAction SilentlyContinue }
    }
}

Test-Step 'state: the entry script''s -Rotate replaces the token when no broker runs' {
    $d = Join-Path ([IO.Path]::GetTempPath()) "coder-broker-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    try {
        $a = (Initialize-CoderBrokerState -Directory $d).masterToken
        $out = & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File (Join-Path $brokerDir 'coder-browser-broker.ps1') -StateDirectory $d -Rotate 2>&1 | Out-String
        Assert-Equal 0 $LASTEXITCODE "exit code; output: $out"
        $b = (Get-Content (Join-Path $d 'broker.json') -Raw | ConvertFrom-Json).masterToken
        Assert-True ($b -cmatch '^[0-9a-f]{64}$' -and $b -ne $a) "token after rotate: $b"
    } finally { Remove-Item $d -Recurse -Force -ErrorAction SilentlyContinue }
}

Test-Step 'state: runtime fields are recorded without touching the token' {
    $d = Join-Path ([IO.Path]::GetTempPath()) "coder-broker-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    try {
        $t = (Initialize-CoderBrokerState -Directory $d).masterToken
        Set-CoderBrokerRuntime -Directory $d -ProcessId 4242 -Port 19221
        $s = Get-Content (Join-Path $d 'broker.json') -Raw | ConvertFrom-Json
        Assert-Equal 4242 $s.pid 'pid'; Assert-Equal 19221 $s.port 'port'; Assert-Equal $t $s.masterToken 'token'
        Assert-True ([bool]$s.startedAt) 'startedAt missing'
    } finally { Remove-Item $d -Recurse -Force -ErrorAction SilentlyContinue }
}

# ------------------------------------------------------------ edge finder --
Test-Step 'edge finder: first existing candidate wins, none gives $null' {
    $d = Join-Path ([IO.Path]::GetTempPath()) "coder-edge-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    New-Item -ItemType Directory -Force $d | Out-Null
    try {
        $b = Join-Path $d 'b.exe'; Set-Content $b ''
        Assert-Equal $b (Find-CoderBrowser -Candidates @((Join-Path $d 'a.exe'), $b)) 'first existing'
        Assert-Equal $null (Find-CoderBrowser -Candidates @((Join-Path $d 'nope.exe'))) 'none'
    } finally { Remove-Item $d -Recurse -Force -ErrorAction SilentlyContinue }
}

# ===================================================================== live --
# The broker entry script against real Edge, with a stub docker that answers
# `docker inspect <name>` from <name>.json beside it. Skipped without Edge.
function Get-FreePort {
    $l = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0); $l.Start()
    try { $l.LocalEndpoint.Port } finally { $l.Stop() }
}
function New-StubDocker([string]$Dir) {
    New-Item -ItemType Directory -Force $Dir | Out-Null
    Set-Content (Join-Path $Dir 'docker.cmd') -Encoding ascii -Value @(
        '@echo off', 'if not "%1"=="inspect" exit /b 2',
        'if exist "%~dp0%2.json" ( type "%~dp0%2.json" & exit /b 0 )', 'echo []', 'exit /b 1')
    Join-Path $Dir 'docker.cmd'
}
function Set-StubContainer([string]$Dir, [string]$Name, [string]$Hash, [int]$HarnessPort, [bool]$Running = $true) {
    Set-Content (Join-Path $Dir "$Name.json") -Encoding ascii -Value (New-InspectJson -Running $Running -Hash $Hash -HarnessPort "$HarnessPort")
}
function Invoke-Broker([string]$Method = 'GET', [string]$Path, [string]$Token, [string]$Container, $Body, [hashtable]$Extra = @{}) {
    $h = @{} + $Extra
    if ($Token) { $h.Authorization = "Bearer $Token" }
    if ($Container) { $h['X-Coder-Container'] = $Container }
    $p = @{ Uri = "http://127.0.0.1:$script:LivePort$Path"; Method = $Method; Headers = $h; SkipHttpErrorCheck = $true; TimeoutSec = 30 }
    if ($null -ne $Body) { $p.Body = if ($Body -is [string]) { $Body } else { $Body | ConvertTo-Json -Compress }; $p.ContentType = 'application/json' }
    $r = Invoke-WebRequest @p
    [pscustomobject]@{ Status = [int]$r.StatusCode; Json = $(try { $r.Content | ConvertFrom-Json -Depth 12 } catch { $null }); Raw = $r.Content }
}
function Connect-Cdp([string]$Url, [hashtable]$Headers) {
    $ws = [Net.WebSockets.ClientWebSocket]::new()
    foreach ($k in $Headers.Keys) { $ws.Options.SetRequestHeader($k, $Headers[$k]) }
    if (-not $ws.ConnectAsync([uri]$Url, [Threading.CancellationToken]::None).Wait(10000)) { throw "CDP connect timed out: $Url" }
    [pscustomobject]@{ Ws = $ws; NextId = 1; Events = [System.Collections.Generic.List[object]]::new() }
}
function Invoke-Cdp($Conn, [string]$Method, [hashtable]$Params = @{}, [string]$SessionId) {
    $id = $Conn.NextId; $Conn.NextId++
    $m = [ordered]@{ id = $id; method = $Method; params = $Params }
    if ($SessionId) { $m.sessionId = $SessionId }
    $b = [Text.Encoding]::UTF8.GetBytes(($m | ConvertTo-Json -Compress -Depth 8))
    $null = $Conn.Ws.SendAsync([ArraySegment[byte]]::new($b), 'Text', $true, [Threading.CancellationToken]::None).Wait(5000)
    $buf = [byte[]]::new(1MB); $deadline = (Get-Date).AddSeconds(15)
    while ((Get-Date) -lt $deadline) {
        $ms = [IO.MemoryStream]::new()
        do {
            $t = $Conn.Ws.ReceiveAsync([ArraySegment[byte]]::new($buf), [Threading.CancellationToken]::None)
            if (-not $t.Wait(15000)) { throw "no CDP reply to $Method" }
            $ms.Write($buf, 0, $t.Result.Count)
        } while (-not $t.Result.EndOfMessage)
        $msg = [Text.Encoding]::UTF8.GetString($ms.ToArray()) | ConvertFrom-Json -Depth 20
        if ($msg.id -eq $id) { return $msg }
        $Conn.Events.Add($msg)
    }
    throw "no CDP reply to $Method"
}
function Stop-LiveBrowsers([string]$ProfileRoot) {
    $needle = $ProfileRoot.Replace('\', '\\')
    Get-CimInstance Win32_Process -Filter "Name='msedge.exe' OR Name='chrome.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -and $_.CommandLine.Contains($ProfileRoot) } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    $null = $needle
}

$liveBrowser = Find-CoderBrowser
if (-not $liveBrowser) {
    Write-Host '  SKIP  live broker checks (no Edge or Chrome on this machine)' -ForegroundColor Yellow
} else {
    $liveRoot = Join-Path ([IO.Path]::GetTempPath()) "coder-broker-live-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    $stubDir = Join-Path $liveRoot 'stub'; $stateDir = Join-Path $liveRoot 'state'
    $stub = New-StubDocker $stubDir
    Set-StubContainer $stubDir 'coder-a-1' 'hashA' 3991
    Set-StubContainer $stubDir 'coder-b-1' 'hashB' 3992
    Set-StubContainer $stubDir 'coder-c-1' 'hashC' 3993
    $script:LivePort = Get-FreePort
    $entry = Join-Path $brokerDir 'coder-browser-broker.ps1'
    $pwshExe = (Get-Process -Id $PID).Path
    $brokerProc = $null
    try {
        $brokerProc = Start-Process -PassThru -WindowStyle Hidden -FilePath $pwshExe -ArgumentList @(
            '-NoProfile', '-NonInteractive', '-File', $entry, '-StateDirectory', $stateDir, '-Port', $script:LivePort,
            '-Docker', $stub, '-CleanupSeconds', '2')
        $up = $false
        for ($i = 0; $i -lt 100 -and -not $up; $i++) {
            Start-Sleep -Milliseconds 200
            try { $up = (Invoke-WebRequest "http://127.0.0.1:$script:LivePort/health" -TimeoutSec 2 -SkipHttpErrorCheck).StatusCode -eq 200 } catch { $up = $false }
            if ($brokerProc.HasExited) { break }
        }
        $master = if (Test-Path (Join-Path $stateDir 'broker.json')) { (Get-Content (Join-Path $stateDir 'broker.json') -Raw | ConvertFrom-Json).masterToken }
        $tokA = if ($master) { [CoderBroker.Tokens]::ForContainer($master, 'coder-a-1') }
        $tokB = if ($master) { [CoderBroker.Tokens]::ForContainer($master, 'coder-b-1') }
        $tokC = if ($master) { [CoderBroker.Tokens]::ForContainer($master, 'coder-c-1') }

        Test-Step 'live: the broker starts, answers /health and records pid and port' {
            Assert-True $up "broker did not answer /health (exited: $($brokerProc.HasExited))"
            $h = Invoke-Broker -Path '/health'
            Assert-Equal 200 $h.Status 'status'; Assert-True $h.Json.ok 'ok'
            $s = Get-Content (Join-Path $stateDir 'broker.json') -Raw | ConvertFrom-Json
            Assert-Equal $brokerProc.Id $s.pid 'pid'; Assert-Equal $script:LivePort $s.port 'port'
        }

        Test-Step 'live: every allowed Host reaches /health and another gets 421' {
            foreach ($h in "127.0.0.1:$script:LivePort", "localhost:$script:LivePort", "host.docker.internal:$script:LivePort") {
                Assert-Equal 200 (Invoke-Broker -Path '/health' -Extra @{ Host = $h }).Status "Host $h"
            }
            Assert-Equal 421 (Invoke-Broker -Path '/health' -Extra @{ Host = "evil.example:$script:LivePort" }).Status 'another Host'
        }

        Test-Step 'live: a second broker on the same state folder exits at once (single instance)' {
            $p2 = Start-Process -PassThru -WindowStyle Hidden -FilePath $pwshExe -ArgumentList @(
                '-NoProfile', '-NonInteractive', '-File', $entry, '-StateDirectory', $stateDir, '-Port', (Get-FreePort), '-Docker', $stub)
            Assert-True ($p2.WaitForExit(20000)) 'second broker kept running'
            Assert-Equal 3 $p2.ExitCode 'exit code'
        }

        $sessA = $null
        Test-Step 'live: POST /v1/sessions opens a tab for the container and returns its CDP endpoint' {
            $r = Invoke-Broker -Method POST -Path '/v1/sessions' -Token $tokA -Container 'coder-a-1' -Body @{ url = 'data:text/html,<title>A1</title>a'; label = 'test' }
            Assert-Equal 200 $r.Status "status: $($r.Raw)"
            Assert-True ($r.Json.targetId -match '^[0-9A-F]{32}$') "targetId: $($r.Json.targetId)"
            Assert-Equal "http://127.0.0.1:$script:LivePort/cdp/coder-a-1" $r.Json.cdpEndpoint 'cdpEndpoint'
            Assert-True ($r.Json.browser -match 'Edg/|Chrome/') "browser: $($r.Json.browser)"
            Set-Variable -Scope Script -Name sessA -Value $r.Json
        }

        Test-Step 'live: reuse returns the container''s latest live session instead of a new tab' {
            $r = Invoke-Broker -Method POST -Path '/v1/sessions' -Token $tokA -Container 'coder-a-1' -Body @{ reuse = $true }
            Assert-Equal 200 $r.Status "status: $($r.Raw)"; Assert-Equal $script:sessA.sessionId $r.Json.sessionId 'sessionId'
        }

        Test-Step 'live: an unknown container gets 404 even with a correctly derived token' {
            $tokX = [CoderBroker.Tokens]::ForContainer($master, 'coder-x-9')
            Assert-Equal 404 (Invoke-Broker -Method POST -Path '/v1/sessions' -Token $tokX -Container 'coder-x-9' -Body @{}).Status 'status'
        }

        Test-Step 'live: another container can neither list nor close the session' {
            $l = Invoke-Broker -Path '/v1/sessions' -Token $tokB -Container 'coder-b-1'
            Assert-Equal 200 $l.Status 'list status'
            Assert-True (-not (@($l.Json.sessions) | Where-Object sessionId -eq $script:sessA.sessionId)) "B sees A's session"
            Assert-Equal 404 (Invoke-Broker -Method DELETE -Path "/v1/sessions/$($script:sessA.sessionId)" -Token $tokB -Container 'coder-b-1').Status 'B closing A'
        }

        Test-Step 'live: json/version is rewritten to the broker, json/list trimmed, json/new and json/close refused' {
            $v = Invoke-Broker -Path '/cdp/coder-a-1/json/version' -Token $tokA -Container 'coder-a-1'
            Assert-Equal 200 $v.Status 'version status'
            Assert-True ($v.Json.webSocketDebuggerUrl -like "ws://127.0.0.1:$script:LivePort/cdp/coder-a-1/devtools/browser/*") "ws url: $($v.Json.webSocketDebuggerUrl)"
            $l = Invoke-Broker -Path '/cdp/coder-a-1/json/list' -Token $tokA -Container 'coder-a-1'
            Assert-Equal 200 $l.Status 'list status'
            Assert-Equal $script:sessA.targetId ((@($l.Json) | ForEach-Object id) -join ',') 'listed targets'
            Assert-Equal 403 (Invoke-Broker -Method PUT -Path '/cdp/coder-a-1/json/new?about:blank' -Token $tokA -Container 'coder-a-1').Status 'json/new'
            Assert-Equal 403 (Invoke-Broker -Path "/cdp/coder-a-1/json/close/$($script:sessA.targetId)" -Token $tokA -Container 'coder-a-1').Status 'json/close'
        }

        Test-Step 'live: the harness tab opened by the host is invisible and untouchable over the container''s CDP' {
            $h = Invoke-Broker -Method POST -Path '/v1/admin/open' -Token $master -Body @{ container = 'coder-a-1'; harness = $true }
            Assert-Equal 200 $h.Status "admin open: $($h.Raw)"
            $v = Invoke-Broker -Path '/cdp/coder-a-1/json/version' -Token $tokA -Container 'coder-a-1'
            $c = Connect-Cdp $v.Json.webSocketDebuggerUrl @{ Authorization = "Bearer $tokA"; 'X-Coder-Container' = 'coder-a-1' }
            try {
                $t = Invoke-Cdp $c 'Target.getTargets'
                $ids = @($t.result.targetInfos | Where-Object type -eq 'page' | ForEach-Object targetId)
                Assert-Equal $script:sessA.targetId ($ids -join ',') 'pages visible to the container'
                $x = Invoke-Cdp $c 'Target.closeTarget' @{ targetId = $h.Json.targetId }
                Assert-True ($x.error.message -match 'coder broker') "closeTarget on the harness: $($x | ConvertTo-Json -Compress -Depth 5)"
                $n = Invoke-Cdp $c 'Target.createTarget' @{ url = 'about:blank' }
                Assert-True ([bool]$n.result.targetId) 'createTarget failed'
                $s = Invoke-Broker -Path '/v1/sessions' -Token $tokA -Container 'coder-a-1'
                Assert-True (@($s.Json.sessions | Where-Object targetId -eq $n.result.targetId).Count -eq 1) 'a tab the container created is not registered as its session'
            } finally { $c.Ws.Dispose() }
            $page = Invoke-WebRequest "http://127.0.0.1:$script:LivePort/cdp/coder-a-1/devtools/page/$($h.Json.targetId)" -SkipHttpErrorCheck -Headers @{ Authorization = "Bearer $tokA"; 'X-Coder-Container' = 'coder-a-1' }
            Assert-Equal 403 ([int]$page.StatusCode) 'page endpoint of the harness'
        }

        Test-Step 'live: a harness open takes the tokenised URL on that container''s harness port, and nothing else' {
            $ok = Invoke-Broker -Method POST -Path '/v1/admin/open' -Token $master -Body @{ container = 'coder-a-1'; harness = $true; url = 'http://127.0.0.1:3991/?token=abc' }
            Assert-Equal 200 $ok.Status "tokenised harness url: $($ok.Raw)"
            $st = Invoke-Broker -Path '/v1/admin/status' -Token $master
            $edgePort = ($st.Json.instances | Where-Object key -eq 'hashA').edgePort
            $deadline = (Get-Date).AddSeconds(5); $seen = $null
            while (-not $seen -and (Get-Date) -lt $deadline) {
                $seen = (Invoke-RestMethod "http://127.0.0.1:$edgePort/json/list") | Where-Object id -eq $ok.Json.targetId | Where-Object { $_.url -like 'http://127.0.0.1:3991/*token=abc*' }
                if (-not $seen) { Start-Sleep -Milliseconds 200 }
            }
            Assert-True ([bool]$seen) 'the tab is not on the tokenised harness URL'
            foreach ($bad in 'http://127.0.0.1:3992/?token=abc', 'https://example.org/', 'http://127.0.0.1:39910/') {
                $r = Invoke-Broker -Method POST -Path '/v1/admin/open' -Token $master -Body @{ container = 'coder-a-1'; harness = $true; url = $bad }
                Assert-Equal 400 $r.Status "harness open with $bad"
            }
        }

        Test-Step 'live: each project gets its own Edge instance' {
            $b = Invoke-Broker -Method POST -Path '/v1/sessions' -Token $tokB -Container 'coder-b-1' -Body @{ url = 'about:blank' }
            Assert-Equal 200 $b.Status "B open: $($b.Raw)"
            $st = Invoke-Broker -Path '/v1/admin/status' -Token $master
            Assert-Equal 200 $st.Status 'status'
            $keys = @($st.Json.instances | ForEach-Object key | Sort-Object)
            Assert-Equal 'hashA,hashB' ($keys -join ',') 'instances'
            Assert-True (@($st.Json.instances | ForEach-Object edgePort | Sort-Object -Unique).Count -eq 2) 'instances share a port'
        }

        Test-Step 'live: DELETE closes the container''s own tab' {
            $d = Invoke-Broker -Method DELETE -Path "/v1/sessions/$($script:sessA.sessionId)" -Token $tokA -Container 'coder-a-1'
            Assert-Equal 200 $d.Status "status: $($d.Raw)"
            $s = Invoke-Broker -Path '/v1/sessions' -Token $tokA -Container 'coder-a-1'
            Assert-True (-not (@($s.Json.sessions) | Where-Object sessionId -eq $script:sessA.sessionId)) 'session still listed'
        }

        Test-Step 'live: request bodies over 16 KiB are refused' {
            Assert-Equal 413 (Invoke-Broker -Method POST -Path '/v1/sessions' -Token $tokC -Container 'coder-c-1' -Body ('{"url":"' + ('x' * 17000) + '"}')).Status 'status'
        }

        Test-Step 'live: more than 30 requests in 10 s from one container are rate limited' {
            $codes = 1..32 | ForEach-Object { (Invoke-Broker -Path '/v1/sessions' -Token $tokC -Container 'coder-c-1').Status }
            Assert-True ($codes -contains 429) "codes: $($codes -join ',')"
            Assert-Equal 200 (Invoke-Broker -Path '/v1/sessions' -Token $tokA -Container 'coder-a-1').Status 'another container was limited'
        }

        Test-Step 'live: when a container stops, its agent tabs are closed and the harness tab kept' {
            $before = Invoke-Broker -Path '/v1/admin/status' -Token $master
            $aTabs = @(($before.Json.containers | Where-Object name -eq 'coder-a-1').sessions)
            Assert-True ($aTabs.Count -ge 1) 'no A sessions to clean up'
            Set-StubContainer $stubDir 'coder-a-1' 'hashA' 3991 -Running $false
            $gone = $false
            for ($i = 0; $i -lt 40 -and -not $gone; $i++) {
                Start-Sleep -Milliseconds 250
                $st = Invoke-Broker -Path '/v1/admin/status' -Token $master
                $gone = -not (@($st.Json.containers | Where-Object { $_.name -eq 'coder-a-1' -and @($_.sessions).Count -gt 0 }))
            }
            Assert-True $gone 'A sessions still registered after the container stopped'
            $edgePort = ($st.Json.instances | Where-Object key -eq 'hashA').edgePort
            $pages = Invoke-RestMethod "http://127.0.0.1:$edgePort/json/list"
            foreach ($t in $aTabs) { Assert-True (-not ($pages | Where-Object id -eq $t.targetId)) "tab $($t.targetId) still open" }
            Assert-True ([bool]($pages | Where-Object { $_.url -like 'http://127.0.0.1:3991/*' })) 'harness tab was closed'
        }

        Test-Step 'live: -Rotate is refused while the broker runs, and leaves the token alone' {
            $out = & $pwshExe -NoProfile -NonInteractive -File $entry -StateDirectory $stateDir -Rotate 2>&1 | Out-String
            Assert-Equal 3 $LASTEXITCODE "exit code; output: $out"
            Assert-Equal $master (Get-Content (Join-Path $stateDir 'broker.json') -Raw | ConvertFrom-Json).masterToken 'token'
        }

        Test-Step 'live: shutdown closes the broker and the Edge instances it started' {
            $st = Invoke-Broker -Path '/v1/admin/status' -Token $master
            $edgePids = @($st.Json.instances | ForEach-Object pid)
            Assert-Equal 200 (Invoke-Broker -Method POST -Path '/v1/admin/shutdown' -Token $master).Status 'shutdown'
            Assert-True ($brokerProc.WaitForExit(20000)) 'broker still running'
            Start-Sleep -Seconds 2
            foreach ($p in $edgePids) { Assert-True (-not (Get-Process -Id $p -ErrorAction SilentlyContinue)) "Edge $p still running" }
        }

        Test-Step 'live: -Detach starts the broker outside the caller''s process tree and returns once healthy' {
            $port2 = Get-FreePort
            $out = & $pwshExe -NoProfile -NonInteractive -File $entry -StateDirectory $stateDir -Port $port2 -Docker $stub -Detach 2>&1 | Out-String
            Assert-Equal 0 $LASTEXITCODE "detach exit code; output: $out"
            $s = Get-Content (Join-Path $stateDir 'broker.json') -Raw | ConvertFrom-Json
            Assert-Equal $port2 $s.port 'port of the detached broker'
            $parent = (Get-CimInstance Win32_Process -Filter "ProcessId=$($s.pid)").ParentProcessId
            $pname = (Get-Process -Id $parent -ErrorAction SilentlyContinue).ProcessName
            Assert-Equal 'WmiPrvSE' $pname 'parent of the detached broker'
            $r = Invoke-WebRequest "http://127.0.0.1:$port2/v1/admin/shutdown" -Method POST -Headers @{ Authorization = "Bearer $((Get-Content (Join-Path $stateDir 'broker.json') -Raw | ConvertFrom-Json).masterToken)" } -SkipHttpErrorCheck
            Assert-Equal 200 ([int]$r.StatusCode) 'shutdown of the detached broker'
        }
    } finally {
        if ($brokerProc -and -not $brokerProc.HasExited) { Stop-Process -Id $brokerProc.Id -Force -ErrorAction SilentlyContinue }
        if (Test-Path (Join-Path $stateDir 'broker.json')) {
            $left = (Get-Content (Join-Path $stateDir 'broker.json') -Raw | ConvertFrom-Json).pid
            if ($left) { Stop-Process -Id $left -Force -ErrorAction SilentlyContinue }
        }
        Stop-LiveBrowsers -ProfileRoot $liveRoot
        Start-Sleep -Milliseconds 500
        Remove-Item $liveRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

if ($standalone) {
    Write-Host ''
    if ($script:Failed -gt 0) { Write-Host "$script:Failed check(s) failed" -ForegroundColor Red; exit 1 }
    Write-Host 'all broker checks passed' -ForegroundColor Green
}
