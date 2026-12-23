# macOS Browser Broker Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Agents in coder containers on a Mac can drive a real, visible Edge on that Mac, with the same isolation and commands as on Windows.

**Architecture:** The existing C# core (`CoderBrowserBroker.cs`) stays the only implementation of tokens, request gate, CDP target filter and sessions. Its `HttpListener` is replaced, on both platforms, by a small loopback `TcpListener` server. On macOS the core is compiled into a self-contained binary that launchd runs and that also has client verbs for the bash driver to call.

**Tech Stack:** C# / .NET 10 (build time only on macOS), xUnit, bash 3.2, launchd, GitHub Actions and Releases.

**Spec:** No separate spec. The findings and decisions below are the spec; the Windows behaviour to match is in `dep/windows/posh-codeWrapper/posh-codeWrapper.psm1:844-1130` and `:1743-1770`.

## Findings (measured 2026-12-23, macOS 27.2.1 arm64, Edge 159, Docker 29.7.2)

- The unmodified core compiles on .NET 10, launches Edge (headless), opens a tab and proxies CDP over WebSocket to a container through `host.docker.internal`.
- `HttpListener` on macOS returns 404 for `Host: host.docker.internal:<port>` and `localhost:<port>` before the broker's `Gate` runs. That only worked with `Host` forced to `127.0.0.1`. It also answers 411 to a POST without `Content-Length`.
- The log and profile folder were created world-readable.
- The published image already contains the client side (`coder-browser-session`, `coder-harness-web browser-sync`).
- Not tested: visible window, CAC sign-in, launchd, a full Playwright session.

## Decisions

| Decision | Reason |
|---|---|
| The core stays at `dep/windows/browser-broker/CoderBrowserBroker.cs`; the macOS project links to it | Moving it changes the Windows installer, `BrokerCore.ps1` and `test.ps1` for no gain in behaviour |
| One transport on both platforms | Two would mean two sets of security behaviour |
| The binary does all token and HTTP work | `openssl -hmac` or `curl -H` in bash would put the master token in a process's arguments |
| launchd job, not `nohup` | Outlives the terminal, runs in the user's GUI session, gives autostart |
| Binary is a pinned release download, not committed | Keeps large binaries out of git; the checksum lives in the checkout |
| A missing broker never fails an install or `coder start` | Same as Windows: agents use headless Chromium |

## Global Constraints

- The driver and installer run under `/bin/bash` 3.2 on a stock Mac plus Docker Desktop: no `pwsh`, .NET, Node, `jq` or Homebrew.
- The broker binds `127.0.0.1` only. Default port `19220`, next free of 20.
- Tokens never appear in argv, environment, logs or `docker inspect`. The master token never leaves the host.
- State folder: `$STATE_DIR/browser` (default `~/.config/coder/browser`). Folders `0700`, files `0600`.
- launchd label: `com.speckit-coder.browser-broker`. Domain: `gui/$UID`.
- `CODER_BROWSER` is `auto|host|local`; `CODER_BROWSER_PROFILE` is `project|shared`. Same precedence as other settings: `.env`, then session, then default.
- The Windows broker must keep its current behaviour; every existing check in `broker-checks.ps1` stays green.
- `dep/linux/bin/coder` keeps refusing `browser` and `broker`.
- C# in the core must still compile through `Add-Type` on PowerShell 7.0+: no newer language features than the file already uses.

## Review Focus

1. **The user closes every Edge window.** On macOS the app keeps running without a window. The next tab must open in a new window, not fail. (Task 4)
2. **Docker is reached through `DOCKER_HOST`, `DOCKER_CONTEXT` or `DOCKER_CONFIG`.** launchd inherits none of them, so every container would look unknown. (Task 5)
3. **Two terminals run `coder` at once with no broker running.** One broker must start and both containers must get its token. (Task 5)
4. **The Mac has no network, or the download is corrupt, during install.** The install succeeds without a broker and says so; a bad checksum is never installed. (Task 6)
5. **Logout or `launchctl bootout` sends SIGTERM.** Edge must close cleanly so its profile and sign-ins are not damaged. (Task 2)

## Files

| File | Responsibility |
|---|---|
| `dep/windows/browser-broker/CoderBrowserBroker.cs` | Modify: new transport, `Stop()`, new-window fallback |
| `dep/windows/browser-broker/BrokerCore.ps1` | Modify: add `System.Net.Sockets` to `$script:CoderBrokerReferences` |
| `dep/macos/browser-broker/coder-browser-broker.csproj` | Create: links the core, builds the binary |
| `dep/macos/browser-broker/Program.cs` | Create: verb parsing and exit codes |
| `dep/macos/browser-broker/HostState.cs` | Create: `broker.json`, lock, permissions |
| `dep/macos/browser-broker/HostBrowser.cs` | Create: browser lookup, managed policy |
| `dep/macos/browser-broker/Client.cs` | Create: client verbs |
| `dep/macos/browser-broker/tests/` | Create: xUnit project |
| `dep/macos/browser-broker/release.txt` | Create: pinned version and checksums |
| `dep/scripts/check-macos-broker.sh` | Create: live checks against real Edge |
| `dep/macos/bin/coder` | Modify: broker functions and commands |
| `install-macos.sh`, `dep/scripts/check-macos-host.sh` | Modify: fetch, verify, test |
| `.github/workflows/host-checks.yml` | Modify: run the new checks |
| `.github/workflows/release-macos-broker.yml` | Create: build, sign, publish |

---

### Task 0: CAC go/no-go (a person, before any code)

The broker's Edge uses a dedicated profile with remote debugging on. If CAC sign-in fails there, the main benefit is lost.

- [ ] **Step 1:** With a CAC inserted, run this and sign in to a site that needs it:

```bash
"/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge" \
  --user-data-dir="$(mktemp -d)" --remote-debugging-port=0 --no-first-run "https://<your CAC site>"
```

Expected: a certificate prompt, then a signed-in page. If it fails, stop and report. If CAC is not needed on Macs, record that and continue.

---

### Task 1: Loopback transport in the shared core

**Files:**
- Modify: `dep/windows/browser-broker/CoderBrowserBroker.cs`, `dep/windows/browser-broker/BrokerCore.ps1:14-22`
- Create: `dep/macos/browser-broker/coder-browser-broker.csproj`, a minimal `Program.cs`, `dep/macos/browser-broker/tests/tests.csproj`
- Test: `dep/macos/browser-broker/tests/TransportTests.cs`, `dep/scripts/broker-checks.ps1`

**Interfaces (namespace `CoderBroker`):**

```csharp
public sealed class HttpExchange {
    public string Method, RawTarget, Path;                // Path has no query string
    public string Header(string name);                    // case-insensitive; null when absent
    public bool IsWebSocketRequest { get; }
    public string ReadBody(int max);                      // BrokerError 413 "too-large" over max
    public void Json(int status, JsonNode body);
    public Task<WebSocket> AcceptWebSocketAsync(TimeSpan keepAlive);
}
public sealed class LoopbackServer {
    public LoopbackServer(Func<HttpExchange, Task> handler);
    public bool TryStart(int port);                       // false when the port is taken
    public void Stop();
}
// BrokerServer gains: public void Stop();                // same path as /v1/admin/shutdown
```

**Transport rules:**
- Bind `IPAddress.Loopback` with `ExclusiveAddressUse = true`. One request per connection; every non-WebSocket response sends `Connection: close`.
- The header block is at most 16 KiB (else 431) and must arrive within 10 s (else close). At most 256 open connections; excess ones are closed.
- 400 for: a malformed request line, a target that does not start with `/`, a header line without a colon or with a space before it, a folded header, an invalid `Content-Length`, or a repeated `Host`, `Origin`, `Authorization`, `X-Coder-Container` or `Content-Length`.
- 501 for any `Transfer-Encoding`. A missing `Content-Length` means an empty body.
- After responding, drain up to 64 KiB of unread body for at most 1 s, so a 413 is not lost to a connection reset.
- WebSocket: check `Upgrade`, `Connection`, version 13 and the key, reply 101, then `WebSocket.CreateFromStream`. Bytes already read past the headers belong to the WebSocket: wrap the stream so they are returned first.

- [ ] **Step 1: Write the failing tests** using raw `TcpClient` requests against a `BrokerServer` with `BrowserPath = null` and a stub `Inspect`:

| Test | Assertion |
|---|---|
| `Health_accepts_each_allowed_host` | `127.0.0.1`, `localhost`, `host.docker.internal` with the bound port → 200 |
| `Health_refuses_other_hosts` | `evil.example:<port>` and a missing Host → 421 |
| `Origin_is_refused` | `Origin: null` → 403 |
| `Post_without_length_is_an_empty_body` | `POST /v1/admin/shutdown` with the master token → 200 and `Run()` returns |
| `Repeated_security_headers_are_refused` | each of the five names twice → 400 |
| `Chunked_is_refused` | `Transfer-Encoding: chunked` → 501 |
| `Large_header_block_is_refused` | 17 KiB → 431 |
| `Large_body_is_refused_with_a_readable_response` | 17 KiB body to `/v1/admin/open` → 413, body parses as JSON |
| `Bound_to_loopback_only` | listener endpoint address equals `IPAddress.Loopback` |
| `Frame_sent_with_the_handshake_is_not_lost` | handshake and first masked text frame in one write to an echo handler → echoed |
| `A_silent_connection_does_not_block_others` | one idle socket open, `/health` still 200 |

- [ ] **Step 2:** Run `dotnet test dep/macos/browser-broker/tests`. Expected: build fails, `LoopbackServer` does not exist.
- [ ] **Step 3:** Implement the two classes. Change `Handle`, `Json`, `ReadBody`, `Health`, `Sessions`, `Admin`, `Cdp` and `Pump` from `HttpListenerContext` to `HttpExchange`, and remove `HttpListener`. Keep all routes, status codes, `Gate` order and the 30 s WebSocket keep-alive.
- [ ] **Step 4:** Run `dotnet test dep/macos/browser-broker/tests`. Expected: all pass.
- [ ] **Step 5:** In `broker-checks.ps1`, add the live check `'live: every allowed Host reaches /health and another gets 421'`. Add `System.Net.Sockets` to the references list and remove `System.Net.HttpListener`.
- [ ] **Step 6:** Commit `refactor: serve the browser broker from a loopback TcpListener`. Push the branch, open a draft PR and confirm the Windows job passes with the live checks **run, not skipped**. Do not start Task 2 until it does.

---

### Task 2: macOS host program: state, lock, `run`, `rotate`

**Files:** Create `HostState.cs`; modify `Program.cs`; test `tests/HostStateTests.cs`

**Interfaces:**
- Consumes: `BrokerServer.Start()`, `Run()`, `Stop()`, `Tokens.NewMasterToken()`.
- Produces:

```csharp
public sealed class BrokerState { public int version; public string masterToken, createdAt, startedAt; public int? pid, port; }
public static class HostState {
    public static BrokerState Read(string dir);              // null when missing or invalid
    public static BrokerState Initialize(string dir, bool rotate = false);
    public static void SetRuntime(string dir, int pid, int port);
    public static FileStream TryLock(string dir, string name); // null when held elsewhere
}
```

- CLI: `run --state-dir D [--port 19220] [--mode project|shared] [--docker PATH] [--browser PATH] [--cleanup-seconds 60]` and `rotate --state-dir D`. Exit codes: 0 ok, 2 failed, 3 another broker holds the lock.

`broker.json` keeps the Windows field names. Locks are `broker.lock` and `state.lock`, opened with `FileShare.None` (which is `flock` on macOS). Writes go to a temporary file, then rename. The process calls `umask(077)` first and tightens an existing state folder to `0700`.

- [ ] **Step 1: Write the failing tests:** `First_start_creates_a_64_hex_token_in_a_0600_file`, `Existing_folder_is_tightened_to_0700`, `Token_survives_a_second_initialize`, `Rotate_replaces_the_token`, `SetRuntime_keeps_the_token`, `Eight_parallel_first_starts_agree_on_one_token` (separate processes), `Second_run_exits_3`, `Rotate_exits_3_while_running_and_keeps_the_token`, `Sigterm_stops_the_broker_with_exit_0`, `Log_and_profiles_are_owner_only`.
- [ ] **Step 2:** Run `dotnet test dep/macos/browser-broker/tests`. Expected: FAIL, `HostState` missing.
- [ ] **Step 3:** Implement. Handle SIGTERM and SIGINT with `PosixSignalRegistration`: cancel the default action and call `BrokerServer.Stop()`, which closes Edge through `Browser.close`.
- [ ] **Step 4:** Run the tests again. Expected: all pass.
- [ ] **Step 5:** Commit `feat: macOS host program for the browser broker`.

---

### Task 3: Browser lookup and managed policy

**Files:** Create `HostBrowser.cs`; modify `Program.cs`; test `tests/HostBrowserTests.cs`

**Interfaces:**

```csharp
public sealed class BrowserChoice { public string Path, PolicyDomain; }
public sealed class PolicyFinding { public string Blocked; public string[] SiteBlocklist; }  // Blocked is null when usable
public static class HostBrowser {
    public static BrowserChoice Find(string[] roots);        // default: /Applications, ~/Applications
    public static PolicyFinding ReadPolicy(string domain, string[] managedRoots);
}
```

- Lookup: Edge in any root, then Chrome. Paths are `Microsoft Edge.app/Contents/MacOS/Microsoft Edge` and `Google Chrome.app/Contents/MacOS/Google Chrome`. Domains are `com.microsoft.Edge` and `com.google.Chrome`.
- Policy files: `<domain>.plist` in `/Library/Managed Preferences` and `/Library/Managed Preferences/<user>`. Read each with `/usr/bin/plutil -convert xml1 -o - <file>`. If either file blocks, the browser is blocked.
- `RemoteDebuggingAllowed` false and `DeveloperToolsAvailability` 2 block, with the Windows detail wording. `DeveloperToolsAvailabilityBlocklist` is reported, not blocking.

- [ ] **Step 1: Write the failing tests** with temporary roots and plists: Edge preferred over Chrome; Edge in the second root preferred over Chrome in the first; none gives null; no plist is not blocked; each blocking value names its policy; a binary plist is read; the site list is returned without blocking; an unreadable plist is not blocked.
- [ ] **Step 2:** Run `dotnet test dep/macos/browser-broker/tests`. Expected: FAIL, `HostBrowser` missing.
- [ ] **Step 3:** Implement, and pass the results into `BrokerOptions.BrowserPath`, `PolicyBlocked` and `SiteBlocklist`.
- [ ] **Step 4:** Run the tests again. Expected: all pass. Commit `feat: find Edge and read its managed policy on macOS`.

---

### Task 4: Client verbs and live checks

**Files:** Create `Client.cs`, `dep/scripts/check-macos-broker.sh`; modify `Program.cs`, `CoderBrowserBroker.cs` (`BrowserInstance.CreateTarget`), `.github/workflows/host-checks.yml`

**Interfaces:** every verb takes `--state-dir D`. Common exit codes: 0 ok, 2 failed (reason on stderr), 3 no broker answers.

| Verb | Output and behaviour |
|---|---|
| `health [--timeout-ms 500]` | Prints the port. Exit 5 with the reason on stderr when it runs but cannot open a browser |
| `container-json <name>` | One line: `{"url":"http://host.docker.internal:<port>","container":"<name>","token":"<derived>","version":1}` |
| `status` | Text: port, pid, mode, problem, then one line per instance and per container |
| `open <name> [--harness] [--url-stdin]` | Calls `/v1/admin/open`. The URL comes only from stdin, because the Harness URL carries a token |
| `forget <name>...` | `DELETE /v1/admin/containers/<name>`, 500 ms each; failures ignored |
| `stop` | Calls shutdown and waits up to 20 s for the pid to exit |

`check-macos-broker.sh` publishes the binary to a temporary folder, runs it on a free port with a stub `docker`, and drives it with `curl` and the client verbs. Default is headless, through a wrapper script passed to `--browser` that adds `--headless=new --use-mock-keychain`. `VISIBLE=1` uses real Edge. It prints `SKIP` without Edge or Chrome, and it removes its processes and files on exit.

- [ ] **Step 1: Write the failing live checks**, mirroring `broker-checks.ps1:516-690`: health and state; session open and reuse; unknown container 404; one container cannot list or close another's session; `/json/list` trimmed; the Harness tab hidden; separate Edge per project; rate limit 429; tabs closed when a container stops; `stop` closes Edge. Add these for macOS:
  - `container-json` token opens a session with `Host: host.docker.internal:<port>`.
  - No process's arguments (`ps -axo command`) and no log line contain the master token or the container token.
  - After every page target is closed, `POST /v1/sessions` still returns 200 with a new tab.
  - After every page target is closed, a container's own CDP `Target.createTarget` also succeeds.
- [ ] **Step 2:** Run `bash dep/scripts/check-macos-broker.sh`. Expected: FAIL, unknown verb `health`.
- [ ] **Step 3:** Implement the verbs. In `CreateTarget`, pass `newWindow: true` when `PageTargets()` is empty. If the raw CDP check fails with visible Edge, have `TargetFilter` add `newWindow: true` to a container's `Target.createTarget` in the same case, with a matching filter test.
- [ ] **Step 4:** Run the script, then again with `VISIBLE=1`. Expected: every check passes both times. Headless alone does not prove the no-window case.
- [ ] **Step 5:** In the `macos` job add `actions/setup-dotnet` (10.0.x), `dotnet test dep/macos/browser-broker/tests` and `bash dep/scripts/check-macos-broker.sh`. Commit `feat: client verbs and live checks for the macOS broker`.

---

### Task 5: `coder browser` and `coder broker` in the macOS driver

**Files:** Modify `dep/macos/bin/coder`, `dep/scripts/check-macos-host.sh`

**Interfaces (bash functions):**

| Function | Behaviour |
|---|---|
| `broker_bin` | Prints `$CODER_BROKER_BIN` if set, else `<root>/libexec/coder-browser-broker`; returns 1 when not executable |
| `browser_mode`, `browser_profile` | Validated settings; same error wording as the psm1 |
| `broker_plist FILE` | Writes the plist |
| `broker_start` | Sets `BROKER_STARTED=0|1`; on failure returns 1 with the reason in `BROKER_ERROR` |
| `broker_sync NAME`, `broker_sync_all [NAME]` | `container-json` piped to the exact `docker exec -i -u coder` command at psm1 `Sync-CoderBrokerToken` |
| `broker_connect NAME` | The start hook. Always returns 0 |
| `broker_forget NAME...` | Teardown. Always returns 0 |

**Plist:** `Label`; `ProgramArguments` for `run` with absolute paths, including `--docker "$(command -v docker)"`; `RunAtLoad` true; `KeepAlive` false; `ProcessType` `Interactive`; `LimitLoadToSessionType` `Aqua`; `EnvironmentVariables` holding only those of `DOCKER_HOST`, `DOCKER_CONTEXT` and `DOCKER_CONFIG` that are set. XML-escape every value; mode `0600`. On-demand starts use `$STATE_DIR/browser/broker.plist`.

**Start:** return at once if `health` answers. Otherwise take `$STATE_DIR/browser/start.lock` with `mkdir` (treat one older than 60 s as stale), check `health` again, `launchctl bootout` any old job, write the plist, and `launchctl bootstrap gui/$UID`. Retry bootstrap up to 10 times at 0.5 s, because bootout finishes asynchronously. Then poll `health` for up to 15 s and release the lock.

**Commands:**
- `coder broker status|stop|start|rotate|autostart on|off`, with the psm1 usage line. `stop` calls the verb, then `bootout`. `rotate` is stop, `rotate`, start, sync all.
- `autostart on` writes the plist to `~/Library/LaunchAgents/com.speckit-coder.browser-broker.plist` without starting it; `off` removes it. Neither changes a running broker. `broker_start` refreshes this file when it exists.
- `coder browser [url]` follows psm1 `:1743-1768`. The Harness URL goes to `open` through stdin.
- Hooks: `broker_connect` after `wait_healthy` in the start arm; `broker_forget` in `stop`, `clean` and `stop_containers`.
- With `CODER_BROWSER=local`, the hook does nothing. Failures print one dim line ending `agents will use local headless Chromium`.

- [ ] **Step 1: Write the failing checks** in `check-macos-host.sh`, with stub `launchctl`, `docker` and broker binary on `PATH`:
  - `local` mode calls neither `launchctl` nor the broker.
  - A missing binary, a failed bootstrap and a failed `docker exec` each leave `broker_connect` returning 0 with one line.
  - The plist passes `plutil -lint` when the home path contains `&` and a space.
  - `DOCKER_HOST` set → present in the plist; unset → absent. No plist contains `GIT_PERSONAL_ACCESS_TOKEN` or `CODER_LLM_KEYS`.
  - Two parallel `broker_start` calls produce one `bootstrap`, and both return 0.
  - A stale `start.lock` is taken over.
  - The token reaches `docker` on stdin and is absent from the stub's recorded argv.
  - `BROKER_STARTED=1` syncs every running container; `0` syncs only the named one.
  - `autostart on` then `off` leaves no file; invalid verbs print the usage line.
  - `coder stop`, `clean` and `killcoder` call `forget` with the right names.
  - The Linux driver still refuses both commands.
- [ ] **Step 2:** Run `bash dep/scripts/check-macos-host.sh`. Expected: the new checks fail.
- [ ] **Step 3:** Implement. Remove the refusal at `dep/macos/bin/coder:1593-1597` and update the help text. The driver runs under `set -e`, so guard every call in the hooks.
- [ ] **Step 4:** Run the script again. Expected: `macOS host side: ok`. Commit `feat: start and control the browser broker from coder on macOS`.

---

### Task 6: Release and install the binary

**Files:** Create `.github/workflows/release-macos-broker.yml`, `dep/macos/browser-broker/release.txt`; modify `install-macos.sh`, `dep/scripts/check-macos-host.sh`

**`release.txt`:** three `NAME=value` lines: `VERSION`, `SHA256_ARM64`, `SHA256_X64`. An empty `VERSION` means no broker is published yet, and the installer skips it.

**Workflow:** runs on tags `macos-broker-v*`, on `macos-15`. It runs the tests, then `dotnet publish -c Release --self-contained -p:PublishSingleFile=true` for `osx-arm64` and `osx-x64`, ad-hoc signs both (`codesign --force --sign -`), and creates a release with `coder-browser-broker-osx-arm64`, `coder-browser-broker-osx-x64` and `SHA256SUMS`. Use `--latest=false`, because this repo's `v*` releases belong to the image. Only this job gets `contents: write`.

**Installer:** pick the architecture with `uname -m`, using arm64 when `sysctl -n hw.optional.arm64` is 1 so a Rosetta shell gets the right one. Download with `curl -fsSL` from the release (or `CODER_BROKER_BASE_URL`), check with `shasum -a 256`, and place it at `libexec/coder-browser-broker`, mode 755, in the staging folder before the swap. Reuse the already installed binary when its checksum matches. `--no-broker` skips it. If the autostart plist exists, run the new driver's `coder broker autostart on` to refresh its path. If a broker is running, say that `coder broker stop` applies the new version; do not stop it, because that closes the user's Edge windows.

- [ ] **Step 1: Write the failing checks** using `CODER_BROKER_BASE_URL=file://...`:
  - A matching checksum installs an executable file.
  - A wrong checksum installs nothing at `libexec`, warns and exits 0.
  - An unreachable URL warns and exits 0, and `coder --version` works.
  - An empty `VERSION`, a missing `release.txt` and `--no-broker` each give today's exact payload.
  - `--dry-run` downloads nothing.
  - A second install with the server gone keeps the working binary.
- [ ] **Step 2:** Run `bash dep/scripts/check-macos-host.sh`. Expected: the new checks fail.
- [ ] **Step 3:** Implement with an empty `VERSION`. Run again; expected: ok. Commit `feat: ship the macOS browser broker as a pinned release`.
- [ ] **Step 4 (needs the user's approval: it publishes):** after merge, push tag `macos-broker-v1.0.0`. Then open a PR that fills `release.txt` from `SHA256SUMS`.

---

### Task 7: Wording

**Files:** Modify `.env.example:66-72`, `README.md`, and in **Coder-Build**: `dep/docker/bin/coder-browser-session`, `dep/docker/bin/coder-doctor`

The local Coder-Build clone is behind; branch from an updated `origin/main` there.

- [ ] **Step 1:** In Coder, change `Host browser (Windows)` to `Host browser (Windows and macOS)` and add a short README section covering `coder browser`, `coder broker` and `CODER_BROWSER`.
- [ ] **Step 2:** In Coder-Build, change "on the Windows host" to "on the host" in both scripts. Verify with `grep -n 'Windows host' <both files>`: only text about genuinely Windows-only behaviour remains.
- [ ] **Step 3:** Run each repo's checks. Commit `docs: the browser broker also runs on macOS` in each. The new image is not needed for the feature to work.

---

### Task 8: Acceptance on a real Mac (a person and the agent)

- [ ] Fresh install, then `coder`: the broker starts, and `coder broker status` shows it.
- [ ] `coder browser` opens the signed-in Harness in a visible Edge window.
- [ ] In the container, the Playwright MCP tools open and read a page in that window, and cannot see the Harness tab.
- [ ] CAC sign-in works in that window, and the agent can read the page behind it.
- [ ] Closing the terminal leaves the broker running. Closing all Edge windows, then asking for a tab, opens a new window.
- [ ] `coder broker autostart on`, log out and in: the broker runs, and `coder` reconnects.
- [ ] `coder broker stop` closes its Edge windows and leaves the user's normal Edge alone.
- [ ] From another machine on the network, `curl http://<mac-ip>:19220/health` cannot connect.
- [ ] Repeat the first three on an Intel Mac, or record that x64 was not tested.

## Open question for the owner

**Signing.** Ad-hoc signing works for files fetched with `curl`, which are not quarantined. Managed Macs may still block it. If your users have such Macs, Task 6 needs an Apple Developer ID certificate and notarization, stored as repository secrets.
