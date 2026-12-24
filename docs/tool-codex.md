# Codex

The Codex CLI (`@openai/codex`) is the terminal agent at level 1 of `CODER_AGENT_HARNESS`. This page covers how the image points it at the `CODER_LLM_*` slots, and what lets a model that is not a GPT, such as the genai gateway's model or a local llama-server, use its tools. Everything marked MEASURED was run in a level-1 image with Codex 0.162.1.

## Install and launch

- npm package `@openai/codex`, installed globally in the `nodetools` stage at `ARG CODEX_VERSION=latest` (never pinned; `check-codex.sh` fails a pin). The binary is `/opt/nodetools/bin/codex`; `/usr/local/bin/codex` is the launcher in front of it.
- The launcher (`dep/docker/bin/codex`) exports each slot's key from `/run/coder/llm/<slot>.key` as `CODER_LLM_KEY_<SLOT>`, starts the genai compat shim if it is not answering, passes the corporate CA as `CODEX_CA_CERTIFICATE`, and puts every line of `/run/coder/codex/args` in front of your own arguments as a `-c` override.
- `coder-render-codex` writes that args file at every boot (and when run by hand): one `coder-<slot>` provider per slot, all with `wire_api = "responses"`; `approval_policy = "never"` and `sandbox_mode = "danger-full-access"`; the work folder trusted; and the MCP servers below. The work folder is `CODER_WORKDIR`, your whole profile at `/work/home`, so at launch the `codex` wrapper narrows both the trusted folder and the document tools' root to the git repository you are in (or `-C` names), else to that folder itself.
- MEASURED: a `-c` given after the `exec` subcommand (`codex exec -c k=v "..."`) replaces the launcher's overrides rather than adding to them, and Codex then starts on its built-in OpenAI provider. Give overrides before the subcommand: `codex -c k=v exec "..."`.

## Routes

- A slot whose server answers `POST <url>/responses` goes direct.
- Every other slot goes through `coder-genai-compat` on `127.0.0.1:17447`, which translates the Responses API to Chat Completions. A 404 or 405 to that probe means a Chat-only server (llama-server, for one): tools go upstream as native Chat tools.
- The genai slot always goes through the shim with `flatten: true` (its template says `compat: genai`): the gateway reads only the last message and ignores `tools`, so the shim flattens the whole turn into one message, lists the tools as text, and parses the model's JSON reply back into a call. The protocol for Codex's requests is text protocol v2, measured in `docs/gateway-notes.md` §7. `CODER_GENAI_COMPAT_TEXT_PROTOCOL=v1` brings back v1, for comparison only. The shim reads the variable when it starts, so stop the running one (`pkill -f coder-genai-compat`) and start Codex with the variable set.

## The model catalog

Codex describes each model with a catalog entry: its prompt, its tools and what it accepts. The renderer writes one catalog per slot (`/run/coder/codex/models.<slot>.json`), starting from the bundled `gpt-5.5` entry, and adapts it per slot from the template's `codex` block:

| Template field | Effect |
|---|---|
| `codex.instructions: "coder"` | `base_instructions` becomes `/etc/coder/llm/codex/instructions.md` (repo `dep/docker/llm/codex/instructions.md`), and the skills, plugin and apps usage blocks are turned off. Without the field, a slot behind the shim gets the coder instructions too; a direct slot keeps Codex's own prompt. |
| `codex.images: true/false` | `input_modalities` is `["text","image"]` or `["text"]`. Text only also keeps `view_image` out of the tools. |
| `codex.props: true` | Reads llama-server's `GET /props` (the server root, not `/v1`) when the server lists one model: `n_ctx` becomes the context window unless the template has one, and `modalities.vision` sets image input unless the template says. Silent when there is no `/props`. |

Every slot behind the shim also gets `supports_search_tool = false`. MEASURED: with it on, Codex hides MCP tools behind a `tool_search` tool that a Chat server cannot run, so the model never sees them.

`coder-render-codex` prints what it changed, one line per slot (`codex catalog genai: coder instructions, tool_search off, text only`), and `coder-doctor` reads the catalogs back.

Why the prompt is replaced: MEASURED, Codex's bundled prompt is 21 KB written for GPT-5 ("You are Codex, a coding agent based on GPT-5 ... a vivid inner life"). Behind the genai shim it competes with the router framing and with the gateway's own persona, and the model refuses ("I am Gemini Enterprise, and I do not have direct access to your local shell or filesystem"). The coder instructions are about 2.6 KB: what the workspace is, which tools exist and when to use each, and that a minimal python3 is all there is.

## Tools

| Tool | From | What it does |
|---|---|---|
| `exec_command`, `write_stdin` | Codex | Runs a bash command in the workspace (python3, node, npm, pac, pa, git, rg ...), and continues a long-running one. |
| `apply_patch` | Codex | Edits files with Codex's patch format. |
| `view_image` | Codex | Shows an image file to a model that takes images. |
| `mcp__workspace__read_document` | coder-workspace-mcp | .docx, .xlsx (per sheet), .pptx (per slide, with speaker notes), .pdf (per page) and text files as Markdown; long results are cut, with an offset to read on. |
| `mcp__workspace__render_pages` | coder-workspace-mcp | PDF pages as PNG images (at most 4 per call). |
| `mcp__workspace__write_file`, `mcp__workspace__edit_file` | coder-workspace-mcp | Writes a whole file, or replaces one exact snippet. A model writes these JSON arguments far more reliably than a patch grammar. |
| `mcp__playwright__*` | coder-playwright-mcp | The browser, when the image has Chromium. |

`coder-workspace-mcp` (`dep/docker/bin/coder-workspace-mcp`) is a stdio MCP server registered as `mcp_servers.workspace` with `--root <the repository or folder codex was started in>`: every path must resolve inside that folder, symlinks followed. The shell is not confined (`danger-full-access`). The document libraries (mammoth, exceljs, jszip, turndown) come from `/opt/nodetools`, and poppler-utils from the final apt layer.

Shown to a model behind the text protocol, Codex's approval fields (`sandbox_permissions`, `justification`, `prefix_rule` and the like) and the tools no text model needs (MCP resource browsing, goals, sub-agents) are left out of the list. Codex still runs any of them if called.

## Per provider

| | genai (gateway) | llamacpp (llama-server) |
|---|---|---|
| Route | shim, text protocol v2 | shim, native Chat tools (404 to `/responses`) |
| Prompt | coder instructions | coder instructions |
| Shell, files, Office, PDF text | yes | yes, as far as the model's tool calling goes |
| Images (`view_image`, `render_pages`) | no: MEASURED, the gateway strips every image (`docs/gateway-notes.md` §8) | when llama-server runs a vision model (`--mmproj`); `/props` turns it on |
| Context window | 1,000,000 (template) | `n_ctx` from `/props` |

On llamacpp, start llama-server with `--jinja` (tool calling) and a context of 32768 or more (`-c 32768`): Codex's own prompt and tools are about 10K tokens. A server with no vision model answers a request carrying an image with an error; the shim then asks again with each image replaced by a note.

Local models often write a call as text when the server's template fails to parse it. On a native route the shim recovers such a call when the reply has no real one and it names a tool on offer, in any of the forms these models use: `<invoke name="...">` with `<parameter name="...">`, Qwen's `<function=...>` with `<parameter=...>`, `<tool_call>{...}</tool_call>`, a trailing JSON call, or `name(key="value")`. A short MCP name (`render_pages`) resolves to its flat name.

MEASURED 2026-10-15 against the configured llamacpp slot, which is vLLM 0.21 behind llama-swap (not llama-server), with the five-file fixture:

| Model | Result |
|---|---|
| Qwen3.8-27B-NVFP4-Nvidia | docx, xlsx, pptx and pdf all answered correctly through `read_document`; the folder review timed out after the server's cold start (HTTP 524) |
| Qwen3.6-35B-A3B-NVFP4-Fast | the folder review worked (5 to 15 calls); vLLM's tool parser swallowed one call (`finish_reason: tool_calls` with no call in the stream), and the model degenerated into `<\|mask_start\|>` tokens on two others |
| Qwen3-Coder-30B-A3B-Instruct-FP4 | the server answered HTTP 500 ("upstream command exited prematurely") |

Through the text protocol instead (`probe-codex-gateway.mjs` against the same server), the Qwen3.6 model routed the docx question 5/5, and the xlsx one 3/5 by its full name and 2/5 by the short name (which now resolves), because the server's tool parser is never involved. A slot goes that way when its template has `"compat": "genai"`.

## When it misbehaves

- `coder-doctor` shows the routes, the protocol, each slot's catalog, and whether the workspace server answers.
- Trace what the gateway is sent and answers: `mkdir /run/coder/genai-compat.trace`, run Codex, read the newest file there (the request as Codex sent it, each upstream body and reply, what Codex got back; never headers), then `rm -r` the folder. The shim keeps the newest 50. A record holds everything the agent read, file contents included, so treat it like those files.
- Replay a traced request against the gateway and count the calls: `node dep/scripts/probe-codex-gateway.mjs --url https://api.genai.mil/v1/ --key-file /run/coder/llm/genai.key --request <trace file> --runs 8`.

## Checks

| Check | What it covers |
|---|---|
| `dep/scripts/check-codex-render.sh` | the args file, per-slot catalogs and their adaptation, `/props`, profiles, the launcher |
| `dep/scripts/check-llm-render-parity.sh` | the Codex renderer accepts, warns and routes |
| `dep/scripts/check-genai-responses.mjs` | the shim's Responses translation: namespaces, images, v1 and v2, the parser, the second ask, the trace |
| `dep/scripts/check-workspace-mcp.mjs` | the MCP server's protocol, confinement, edits and every document type (`--require-all` in the image) |
| `dep/scripts/check-genai-live.mjs` | the real Codex against a stand-in gateway |
| `dep/scripts/probe-codex-gateway.mjs` | the real gateway, with a key (`--self-test` without) |
