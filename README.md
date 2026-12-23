# CODER

CODER gives every project folder its own ready-made Linux container, with AI coding agents and Power Platform tools already installed. Type `coder` in a folder and you land in a shell inside that container, with your project files right there.

```
your project folder  ──  coder  ──►  a container just for it
                                     (agents + tools inside, your files mounted)
```

This page is everything you need to install CODER and set it up.

## 1. What you need

| | Windows | macOS | Linux |
|---|---|---|---|
| Docker | Docker Desktop, running | Docker Desktop, running | Docker Engine, your user in the `docker` group |
| Shell | PowerShell 7 or newer | Terminal (zsh or bash) | bash |
| SSH client | comes with Git for Windows | built in | `openssh-client` |
| Git | yes | yes | yes |

Check Docker is reachable. A version number means it is:

```
docker version --format '{{.Server.Version}}'
```

**Windows:** check PowerShell with `$PSVersionTable.PSVersion`. If the major version is below 7, run `winget install Microsoft.PowerShell`.

**Linux:** if Docker says `permission denied`, add yourself to the group, then log out and back in:

```
sudo usermod -aG docker "$USER"
```

## 2. Install

Get the code:

```
git clone https://github.com/SpecKit-Coder/Coder.git
cd Coder
```

Then run the installer for your system.

**Windows** (PowerShell 7):

```powershell
pwsh -File .\install-windows.ps1
```

If you downloaded a ZIP instead of cloning, run `Unblock-File .\install-windows.ps1` first.

**macOS:**

```bash
./install-macos.sh
```

**Linux:**

```bash
./install-linux.sh
```

Open a **new** terminal afterwards. You now have three commands:

| Command | Does |
|---|---|
| `coder` | starts this folder's container and opens a shell in it |
| `killcoder` | stops every CODER container |
| `nukecoder` | deletes everything CODER owns (containers, volumes, images) after asking. There is no undo. Your agent settings and Vision data in `~/.coder` are kept |

The installer also creates your settings file (next section). It never overwrites that file, so you can run the installer again after `git pull` to upgrade.

If you already have Coder's own CLI (coder.com), the installer warns when it wins the name `coder` on your `PATH`. Put `~/.local/bin` earlier in `PATH`, or run `~/.local/bin/coder` by its full path.

## 3. Configure

All settings live in one file:

| System | Settings file |
|---|---|
| Windows | `%LOCALAPPDATA%\Coder\.env` |
| macOS, Linux | `~/.config/coder/.env` |

Open it:

```powershell
notepad "$env:LOCALAPPDATA\Coder\.env"
```

```bash
open -e ~/.config/coder/.env
${EDITOR:-nano} ~/.config/coder/.env
```

(The first `open` line is macOS, the second is Linux.)

The installer copied it from `.env.example`. If you run `coder` from inside a CODER checkout, that checkout's own `.env` is used instead. A `.env` inside your own project is never read.

### Connect a model

The default agent, Continue (`cn`), needs at least one model endpoint. Fill in three lines. Slot 1 of each line is one endpoint:

```
CODER_LLM_NAMES=genai
CODER_LLM_URLS=https://api.genai.mil/v1/
CODER_LLM_KEYS=your-key-here
```

Use lowercase letters, digits, `-` and `_` for names. Keep the `/v1` root in the URL.

Add more endpoints by adding a comma and the next value to each line. Leave a key slot empty for an endpoint that needs none:

```
CODER_LLM_NAMES=genai,ollama
CODER_LLM_URLS=https://api.genai.mil/v1/,http://host.docker.internal:11434/v1
CODER_LLM_KEYS=genai-your-key-here,ollama-your-key-here
```

From inside the container your computer is `host.docker.internal`. On Linux, a local model server must listen on `0.0.0.0`. The first endpoint is the default. Every model is listed as `name/model`, for example `genai/gemini-3.8-flash`; switch between them in `cn` with `/model`. If you start a local model server after the container, run `coder-render-continue` inside it and restart `cn` to pick up its models.

Codex lists the starting endpoint's models in `/model`. To start on a model of any endpoint, use its profile: every start writes one per model (the first 64 of each endpoint) into `~/.coder/cdx` as `<name>-<model>.config.toml`, with the name in lower case and every character but letters, digits, `-` and `_` turned into `_`. For example `codex -p genai-gemini-3_6-flash` or `codex -p llamacpp-qwen3_6-35b-a3b-nvfp4-fast`. The first line of each says the container wrote it; the container replaces those at the next start and leaves your own files there alone. After a change to the model servers, run `coder-render-codex` inside the container and restart Codex. How Codex gets working tools on the genai gateway and on llama-server, including the `read_document`, `render_pages`, `write_file` and `edit_file` tools, is in [docs/tool-codex.md](docs/tool-codex.md).

### Everything you can set

| Setting | What it does |
|---|---|
| `CODER_IMAGE` | the image containers start from, default `ghcr.io/speckit-coder/coder` |
| `CODER_IMAGE_TAG` | which published build to use, default `latest`. A release version such as `1.4.0` pins one; this repository's Releases page lists them |
| `CODER_AGENT_HARNESS` | agent level, 1 to 4 (default 1): 1 is Codex (`cdx`), 2 adds Copilot, 3 Antigravity, 4 `cld`. The published image carries all four; the level picks which agents' settings folders a container gets |
| `CODER_LLM_NAMES`, `CODER_LLM_URLS`, `CODER_LLM_KEYS` | `cn` model endpoints, matched by position |
| `CODER_LLM_MODEL` | model `cn` starts on, as `name/model`, instead of the first endpoint's default. Every container start resets to it |
| `COPILOT_GITHUB_TOKEN`, `COPILOT_MODEL` | Copilot sign-in token and model |
| `GEMINI_API_KEY`, `GOOGLE_GEMINI_BASE_URL` | Antigravity key, and a gateway to use instead of the public endpoint |
| `VISION_DEMO_WORKSPACE` | set to `unrecognized` to open Vision on its Initiate page, as for a folder with no accepted framework. Empty by default |
| `GIT_PERSONAL_ACCESS_TOKEN` | token for `https` git remotes. It is sent to every `https` host, so only clone from servers you trust |
| `HTTP_PROXY`, `HTTPS_PROXY`, `NO_PROXY` | corporate proxy. `cn` adds `localhost` to `NO_PROXY` itself |
| `NODE_EXTRA_CA_CERTS` | path to your company's CA bundle, as seen inside the container |
| `CODER_POSH_THEME` | prompt theme (default `powerline`). List them with `coder-posh-theme --list`. The default needs a Nerd Font: `coder-font export` |
| `CODER_HEALTH_TIMEOUT` | seconds to wait for a new container to report healthy, default 300. A ceiling, not a delay; 0 skips the wait |
| `CODER_VISION_PORT` | only for `docker compose up`: the host port Vision is published on, default 24022. `coder` ignores it and works out a port per folder |
| `CODER_HARNESS_PORT` | only for `docker compose up`: the host port the Coder Harness web UI is published on, default 26022. `coder` ignores it and works out a port per folder in 26000-27999 |

## 4. Get the image and start

CODER does not build anything on your computer. Its image is built by the [Coder-Build](https://github.com/SpecKit-Coder/Coder-Build) repository and published to this repository's **Packages**, with each versioned build also listed under **Releases**. Fetch it once. It is several GB, so the first pull takes a while:

```
coder pull
```

`coder` also pulls it by itself the first time it needs it. Run `coder pull` again whenever you want the newest build; `coder rebuild` still works and does the same. To stay on one build, set `CODER_IMAGE_TAG` to a release version (section 3). With `docker compose`, `docker compose pull` does the same.

If the pull says `unauthorized` or `denied`, the package is not public yet. Sign in with a GitHub token that has `read:packages`: `docker login ghcr.io`.

**Native Linux (Docker Engine):** `coder` passes your user and group ids to the container, and the container's `coder` user takes them when it starts, so it can write to your projects. Ids outside 1000-60000 are left alone. With `docker compose`, set `CODER_HOST_UID` and `CODER_HOST_GID` to the output of `id -u` and `id -g`.

Then go to any project folder and start:

```
cd path/to/your/project
coder
```

The first time in a folder, CODER creates its container, makes an SSH key at `~/.ssh/id_coder` if you have none, and opens a shell with your project mounted. Type `exit` to leave. The container keeps running, and `coder` again reattaches.

That first start prepares the container before its SSH server listens, so it can take a minute or two; `coder` says it is still starting while it waits. If it gives up and warns that the container `did not report healthy`, `coder logs` shows what it is doing and `CODER_HEALTH_TIMEOUT` raises the limit.

Inside, start the agent and check your setup:

```
cn
coder-doctor
```

From outside the container, `coder cn` starts the agent and `coder doctor` runs the same check.

### Open Vision

Every container also runs Vision, a web workbench for your project. `coder` prints its address whenever it starts a container or attaches to one:

```
Vision: http://localhost:24612
```

`coder vision` opens that address in your browser, and `coder status` and `coder list` show it too. The port is worked out from the folder's path, so the same folder gets the same port again and two folders get different ones, always in 24000 to 25999. If another project already holds a folder's port, the next free one is used. Only your own computer can open it: the port is published on `127.0.0.1` and nowhere else.

A container made before Vision existed has no port. `coder` says so and shows no address; `coder clean` and `coder start` make one that has it.

If Vision stops or crashes, the container restarts it by itself and stays healthy, so your shell is not affected.

### Let agents use your browser

On Windows and macOS, agents can open pages in a real Edge window on your computer, so a site you sign in to there works for them too. `coder` starts the browser broker that makes this possible. An agent sees only the tabs opened for its own container, never your other tabs.

```
coder browser                  open the Harness in this project's Edge window
coder browser https://...      open a page there for the agent
coder broker                   is the broker running?
coder broker stop              stop it and close its Edge windows
coder broker autostart on      start it when you sign in to your computer
```

Without the broker, and on Linux, agents use a hidden browser inside the container. Set `CODER_BROWSER=local` in your settings file to always do that.

## 5. Changing settings later

A container keeps the settings it was created with, so editing `.env` does nothing until you recreate the container:

```
coder clean
coder start
```

`coder clean` removes only this folder's container. Your files, CODER's shared volumes and this folder's Vision data stay. `coder start` tells you which settings went stale.

After changing `CODER_IMAGE` or `CODER_IMAGE_TAG`, pull first:

```
coder pull
coder clean
coder start
```

### Where agent settings live

Each agent CLI's own config folder is a folder on your machine, mounted 1:1 at the path the CLI uses natively, so a sign-in survives `coder clean; coder start`:

| Level | CLI | On your machine | In the container |
|---|---|---|---|
| 1 | Codex | `~/.coder/cdx` | `/home/coder/.codex` |
| 2 | Copilot | `~/.coder/cop` | `/home/coder/.copilot` |
| 3 | Antigravity | `~/.coder/agy` | `/home/coder/.gemini` |
| 4 | Claude Code (`claude`, `cld`) | `~/.coder/cld` | `/home/coder/.claude` |

There are no symlinks in between; `CODEX_HOME`, `COPILOT_HOME` and `CLAUDE_CONFIG_DIR` name the same paths so every kind of session lands in the mount. At every boot the container makes everything in these folders owned by its `coder` user, with folders and executable files at `0755` and other files at `0644`, so you can edit them from either side. Docker Desktop's Windows mounts ignore ownership and modes and show everything as `0777`, so nothing is changed there. A container created before the Claude Code folder moved from `~/.cld` to `~/.claude` keeps the old mount until `coder clean; coder start`.

### Where cdh keeps its settings

cdh's personal settings live on your machine as well: `~/.coder/cdh` (`%USERPROFILE%\.coder\cdh` on Windows) is mounted at `/home/coder/.config/cdh`, the folder `DSH_HOME` names. One folder is shared by every project and every agent level, and it gets the same ownership and modes at boot as the agent folders. `coder clean`, `killcoder` and `nukecoder` all keep it.

On Windows, Docker Desktop's file sharing ignores file modes, and cdh will not read a credentials file that others could read: the Harness login answered 503. `coder` therefore creates containers with `CODER_HOST_OS=windows` (with docker compose, set it in `.env`), and the image keeps that one file, `.credentials.yaml`, in the `coder-secrets` volume (`/home/coder/.local/share/cdh`) instead of `~/.coder/cdh`; every other cdh file stays in `~/.coder/cdh`. It is still shared by every project and kept by `coder clean`, but `nukecoder` deletes it. A `%USERPROFILE%\.coder\cdh\.credentials.yaml` from before this change is copied there once and is not read afterwards; you can delete it. A container created before this change needs `coder clean; coder start`, and `coder start` says so.

A container created before this mount existed keeps its cdh settings in the `coder-config` volume until `coder clean; coder start`. To carry them over, copy them out first, while the old container still exists: `docker cp <container name>:/home/coder/.config/cdh/. ~/.coder/cdh/`.

### Where Vision keeps its data

Each container runs Vision, and Vision's database lives on your machine rather than inside the container: `~/.coder/vision/<container name>` (`%USERPROFILE%\.coder\vision\<container name>` on Windows) is mounted at `/data/vision`. There is one folder per project, and `coder status` prints the container name. Because it is on your machine, it is still there after `coder clean; coder start`. `coder clean`, `killcoder` and `nukecoder` all keep it, the same as your agent settings.

The `scratch` folder inside it is the exception. Vision can rebuild what is in it and may delete it at any time, so nothing in it is ever the only copy of your work.

Folders pile up when you move or delete projects, because the name carries a hash of the project's path. To discard one project's Vision data, stop its container first (`coder stop` in that folder, or `coder clean`, which also removes it), then delete its `~/.coder/vision/<container name>` folder by hand. To discard all of it, stop every container with `killcoder` and delete `~/.coder/vision`. On native Linux the container may have handed the folder to its own user id, so deleting it can need `sudo`; that has not been tested.
