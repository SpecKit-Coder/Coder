#!/bin/bash
# Drives dep/docker/bin/coder-render-codex against throwaway files and stub
# servers that answer /v1/models and /v1/responses (or 404 it), then dep/docker/bin/codex
# (the launcher) against a stub Codex. Runs on the host (bash 3.2 included);
# needs jq, curl and python3. `launcher` as the one argument runs the launcher
# case alone, which needs only jq.
#
# The args file the renderer writes, /run/coder/codex/args, is one override per
# line, each line being the two argv words `-c` and `<key>=<TOML value>` joined
# by one space. Strings are double-quoted. The launcher reads it line by line,
# and passes the word after "-c " as the value of a `-c` option.
set -uo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
render="$repo/dep/docker/bin/coder-render-codex"
fails=0
bad() { echo "  $*" >&2; fails=$((fails+1)); }

only="${1:-}"
case "$only" in ''|launcher) ;; *) echo "usage: check-codex-render.sh [launcher]" >&2; exit 2 ;; esac
for t in jq $([ "$only" = launcher ] || echo curl python3); do
    command -v "$t" >/dev/null || { echo "check-codex-render: needs $t" >&2; exit 1; }
done

tmp="$(mktemp -d)"
pids=()
cleanup() { for p in ${pids[@]+"${pids[@]}"}; do kill "$p" 2>/dev/null; wait "$p" 2>/dev/null; done; rm -rf "$tmp"; }
trap cleanup EXIT

# --- the launcher: a stub Codex records its argv and the variables the launcher owns
launcher_case() {
    local launcher="$repo/dep/docker/bin/codex" lt="$tmp/launcher" want got
    if [ ! -f "$launcher" ]; then bad "$launcher does not exist"; return; fi
    [ -x "$launcher" ] || bad "$launcher is not executable"
    mkdir -p "$lt/args" "$lt/keys" "$lt/routes"
    cat > "$lt/stub" <<'STUB'
#!/bin/bash
printf '%s\n' "$@" > "$OUT/argv"
printf 'CA=%s\nKEY=%s\n' "${CODEX_CA_CERTIFICATE-<unset>}" "${CODER_LLM_KEY_STUB-<unset>}" > "$OUT/env"
exit 7
STUB
    chmod +x "$lt/stub"

    launch() { # [VAR=value ...] COMMAND [ARG ...] - a clean environment plus the stub wiring
        rm -f "$lt/argv" "$lt/env"
        env -i PATH="$PATH" HOME="$lt" OUT="$lt" CODER_CODEX_BIN="$lt/stub" \
            CODER_CODEX_ARGS_DIR="$lt/args" CODER_LLM_KEY_DIR="$lt/keys" \
            CODER_GENAI_COMPAT_ROUTES_DIR="$lt/routes" "$@" 2>"$lt/stderr"
    }
    argv() { cat "$lt/argv" 2>/dev/null; }
    seen() { grep -qxF -- "$1" "$lt/env" 2>/dev/null || bad "$2: expected '$1' in the stub's environment: $(tr '\n' '|' < "$lt/env" 2>/dev/null)"; }

    printf '%s\n' '-c model_provider="stub"' '-c model="a b"' > "$lt/args/args"
    printf '%s' '-c check_for_update_on_startup=false' >> "$lt/args/args"
    printf '%s' 'sk-launch-secret' > "$lt/keys/stub.key"

    launch "$launcher" exec x
    [ $? -eq 7 ] || bad "the launcher did not hand back Codex's exit status"
    want="$(printf '%s\n' -c 'model_provider="stub"' -c 'model="a b"' -c 'check_for_update_on_startup=false' exec x)"
    got="$(argv)"
    [ "$got" = "$want" ] || bad "codex exec x did not receive the overrides before its own args: $(printf '%s' "$got" | tr '\n' '|')"
    case "$got" in *sk-launch-secret*) bad "a key reached Codex's argv" ;; esac
    seen "KEY=sk-launch-secret" "the key goes by environment"
    [ ! -s "$lt/stderr" ] || bad "a rendered args file still warned: $(cat "$lt/stderr")"

    launch NODE_EXTRA_CA_CERTS=/corp/ca.pem "$launcher" --version
    seen "CA=/corp/ca.pem" "CODEX_CA_CERTIFICATE follows NODE_EXTRA_CA_CERTS"
    launch NODE_EXTRA_CA_CERTS=/corp/ca.pem CODEX_CA_CERTIFICATE=/own/ca.pem "$launcher" --version
    seen "CA=/own/ca.pem" "an existing CODEX_CA_CERTIFICATE is left alone"
    launch "$launcher" --version
    seen "CA=<unset>" "CODEX_CA_CERTIFICATE with no CA configured"

    # Codex writes its shell's exported environment to $CODEX_HOME/shell_snapshots, the host's
    # ~/.coder/cdx, so the snapshot file stays off.
    env -i PATH="$PATH" HOME="$lt" CODEX_HOME="$lt/nohome" CODER_CODEX_ARGS_DIR="$lt/rendered" CODER_LLM_KEY_DIR="$lt/rkeys" \
        CODER_GENAI_COMPAT_ROUTES_DIR="$lt/rroutes" PLAYWRIGHT_BROWSERS_PATH="$lt/nobrowser" \
        CODER_LLM_TEMPLATES="$lt/notemplates" "$repo/dep/docker/bin/coder-render-codex" >/dev/null 2>&1
    launch CODER_CODEX_ARGS_DIR="$lt/rendered" "$launcher" --version
    argv | grep -qxF 'features.shell_snapshot=false' \
        || bad "codex starts with shell snapshots on, which write exported keys and tokens into the host's ~/.coder/cdx: $(argv | tr '\n' '|')"
    # Codex hands its environment to the commands it runs and keeps their output in $CODEX_HOME/sessions.
    # ignore_default_excludes=false would hide the other tokens too but breaks coder-git-credential.
    argv | grep -qxF 'shell_environment_policy.exclude=["CODER_LLM_KEY_*"]' \
        || bad "codex passes CODER_LLM_KEY_* to the commands it runs, so one that prints its environment writes the key into the host's ~/.coder/cdx: $(argv | tr '\n' '|')"

    # A -c override beats a profile file, so the launcher leaves the model overrides out under a profile
    # the renderer wrote, and only under that one.
    mkdir -p "$lt/home"
    printf '%s\n' '# generated by coder-render-codex' 'model_provider = "p"' > "$lt/home/ours.config.toml"
    printf '%s\n' 'approval_policy = "never"' > "$lt/home/mine.config.toml"
    printf '%s\n' '-c model_provider="stub"' '-c model="a b"' '-c model_catalog_json="/x/models.stub.json"' \
        '-c approval_policy="never"' > "$lt/args/args"
    for form in "-p ours" "--profile ours" "--profile=ours"; do
        # shellcheck disable=SC2086
        launch CODEX_HOME="$lt/home" "$launcher" $form exec x
        want="$(printf '%s\n' -c 'approval_policy="never"' $form exec x)"
        [ "$(argv)" = "$want" ] || bad "$form: the model overrides were not left out: $(argv | tr '\n' '|')"
    done
    launch CODEX_HOME="$lt/home" "$launcher" -p mine exec x
    want="$(printf '%s\n' -c 'model_provider="stub"' -c 'model="a b"' -c 'model_catalog_json="/x/models.stub.json"' \
        -c 'approval_policy="never"' -p mine exec x)"
    [ "$(argv)" = "$want" ] || bad "a profile of the user's lost the overrides: $(argv | tr '\n' '|')"
    launch CODEX_HOME="$lt/home" "$launcher" -p missing exec x
    [ "$(argv | grep -c '^-c$')" = 4 ] || bad "a missing profile lost the overrides: $(argv | tr '\n' '|')"
    launch CODEX_HOME="$lt/home" "$launcher" exec -- -p ours
    [ "$(argv | grep -c '^-c$')" = 4 ] || bad "-p after -- was read as a profile: $(argv | tr '\n' '|')"

    rm -f "$lt/args/args"
    launch "$launcher" --version
    [ "$(argv)" = "--version" ] || bad "a missing args file did not still run codex with the user's args: $(argv | tr '\n' '|')"
    grep -qF "$lt/args/args" "$lt/stderr" || bad "a missing args file gave no warning naming it: $(cat "$lt/stderr")"
    : > "$lt/args/args"
    launch "$launcher" --version
    [ "$(argv)" = "--version" ] || bad "an empty args file did not still run codex with the user's args: $(argv | tr '\n' '|')"
    [ -s "$lt/stderr" ] || bad "an empty args file gave no warning"

    grep -qF '${CODER_CODEX_BIN:-/opt/nodetools/bin/codex}' "$launcher" \
        || bad "the launcher does not default to /opt/nodetools/bin/codex"

    # The image carries dep/docker/bin as /usr/local/bin but not the Dockerfile; the host run enforces these.
    if [ ! -f "$repo/Dockerfile" ]; then echo "  Dockerfile checks skipped: no $repo/Dockerfile" >&2; return; fi
    # coder-* is a glob in the Dockerfile's dos2unix line, so the launcher has to be named.
    sed -n '/^RUN dos2unix/,/&& chmod +x/p' "$repo/Dockerfile" | grep -qE '(^| )/usr/local/bin/codex( |$)' \
        || bad "the Dockerfile's dos2unix list does not name /usr/local/bin/codex"
    # Anchored at the dos2unix RUN: an earlier `&& chmod +x` would pull the dos2unix line into the range.
    sed -n '/^RUN dos2unix/,/&& chmod 644/p' "$repo/Dockerfile" | sed -n '/&& chmod +x/,$p' \
        | grep -qE '(^| )/usr/local/bin/codex( |$)' \
        || bad "/usr/local/bin/codex is not in the Dockerfile's chmod +x list"
}
finish() {
    if [ "$fails" -gt 0 ]; then echo "$fails failure(s)" >&2; exit 1; fi
    echo "$1: ok"
    exit 0
}
if [ "$only" = launcher ]; then launcher_case; finish "codex launcher"; fi

[ -f "$render" ] || { echo "check-codex-render: $render does not exist" >&2; exit 1; }
[ -x "$render" ] || bad "$render is not executable"

free_port() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'; }

cat > "$tmp/stub.py" <<'PY'
import http.server, json, os, sys

port, code, log, models = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3], sys.argv[4].split(",")
props = os.environ.get("STUB_PROPS")
stream = len(sys.argv) > 5 and sys.argv[5] == "stream"
raw_models = json.loads(sys.argv[5]) if len(sys.argv) > 5 and not sys.argv[5].startswith("@") and not stream else None
raw_body = open(sys.argv[5][1:], "rb").read() if len(sys.argv) > 5 and sys.argv[5].startswith("@") else None

class H(http.server.BaseHTTPRequestHandler):
    def endless(self):
        # Chunked with no end, so no header announces a size the client could refuse.
        self.protocol_version = "HTTP/1.1"
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()
        part = b'{"id":"s"},' * 50000
        try:
            self.wfile.write(b'9\r\n{"data":[\r\n')
            while True:
                self.wfile.write(b"%x\r\n%s\r\n" % (len(part), part))
        except OSError:
            pass
        self.close_connection = True

    def reply(self, status, body):
        raw = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def note(self):
        with open(log, "a") as f:
            f.write("%s %s auth=%s\n" % (self.command, self.path, self.headers.get("Authorization", "-")))

    def do_GET(self):
        self.note()
        if self.path == "/v1/models" and stream:
            self.endless()
        elif self.path == "/v1/models" and raw_body is not None:
            self.reply(200, raw_body)
        elif self.path == "/v1/models":
            self.reply(200, {"object": "list", "data": raw_models if raw_models is not None else [{"id": m} for m in models if m]})
        elif self.path == "/props" and props is not None:
            self.reply(200, props.encode())
        else:
            self.reply(404, {"error": "not found"})

    def do_POST(self):
        self.note()
        self.rfile.read(int(self.headers.get("Content-Length", 0)))
        if self.path == "/v1/responses":
            self.reply(code, {"error": {"message": "stub"}})
        else:
            self.reply(404, {"error": "not found"})

    def log_message(self, *a):
        pass

http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
PY

# stub CODE MODELS LOG [RAW_DATA_JSON] - starts a server whose /v1/responses answers CODE, prints its port.
# RAW_DATA_JSON replaces the generated /v1/models data array, for ids a real server should never send;
# @<file> serves that file's bytes as the whole /v1/models body, and stream a body that never ends.
stub() {
    local p i
    p="$(free_port)"
    : > "$3"
    python3 "$tmp/stub.py" "$p" "$1" "$3" "$2" ${4:+"$4"} >/dev/null 2>&1 &
    echo $! > "$tmp/pid.$p"
    for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
        curl -s -o /dev/null "http://127.0.0.1:$p/ready" && break
        sleep 0.2
    done
    : > "$3"
    echo "$p"
}

nlog="$tmp/native.log"
native="$(stub 401 'm-one,m-two' "$nlog")"
native_b="$(stub 400 'n-one' "$tmp/b.log")"
absent="$(stub 404 'a-one' "$tmp/c.log")"
no_method="$(stub 405 'b-one' "$tmp/d.log")"
unrouted="$(stub 200 'g-one' "$tmp/e.log")"
hostile="$(stub 401 '' "$tmp/f.log" '[{"id":""},{"id":123},{"id":"ok-1"}]')"
python3 - "$tmp" <<'PY'
import json, sys
d = sys.argv[1]
def models(ids):
    return json.dumps({"object": "list", "data": [{"id": i} for i in ids]})
# 2100 ids of 255 characters: past the 2000 that are kept, and past Linux's 128 KiB argument limit even then
open(d + "/huge.json", "w").write(models(["huge-first"] + ["%04d-%s" % (i, "h" * 250) for i in range(2099)]))
open(d + "/wide.json", "w").write(models(["wide-first"] + ["%04d-%s" % (i, "w" * 250) for i in range(1999)]))
open(d + "/concat.json", "w").write('{"data":[{"id":"c-1"}]}{"data":[{"id":"c-2"}]}')
open(d + "/oneid.json", "w").write(models(["x" * 1200000, "small-1"]))
open(d + "/unusable.json", "w").write(models(["a" * 257, "trail\n", "nul\u0000mid", "tab\tmid", "del\u007f", "c1\u0085", "b" * 256, "ok-2"]))
open(d + "/toolarge.json", "w").write(json.dumps({"data": [{"id": "big-1", "pad": "x" * (9 << 20)}]}))
open(d + "/slowparse.json", "w").write('{"data":[' + "0," * ((8 << 20) // 2 - 8) + '0]}')
# 8 MB of short ids, under the byte cap: only stopping at the 2001st id reads it within the parse budget
open(d + "/many.json", "w").write(models(["k-%06d" % i for i in range(400000)]))
open(d + "/garbage.json", "w").write("<html>502 Bad Gateway</html>")
open(d + "/nulbody.json", "w").write('{"data":[{"id":"nul-1"}]}\0{"data":[{"id":"nul-2"}]}')
PY
huge="$(stub 401 '' "$tmp/g.log" "@$tmp/huge.json")"
wide="$(stub 401 '' "$tmp/h.log" "@$tmp/wide.json")"
concat="$(stub 401 '' "$tmp/i.log" "@$tmp/concat.json")"
oneid="$(stub 401 '' "$tmp/j.log" "@$tmp/oneid.json")"
unusable="$(stub 401 '' "$tmp/k.log" "@$tmp/unusable.json")"
toolarge="$(stub 401 '' "$tmp/l.log" "@$tmp/toolarge.json")"
slowparse="$(stub 401 '' "$tmp/m.log" "@$tmp/slowparse.json")"
endless="$(stub 401 '' "$tmp/n.log" stream)"
many="$(stub 401 '' "$tmp/o.log" "@$tmp/many.json")"
garbage="$(stub 401 '' "$tmp/p.log" "@$tmp/garbage.json")"
nulbody="$(stub 401 '' "$tmp/q.log" "@$tmp/nulbody.json")"
dots="$(stub 401 'A.B,a_b' "$tmp/s.log")"
realids="$(jq -cn '["gpt-4o-2024-08-06", "ft:gpt-4o-mini-2024-07-18:my-org:custom-suffix:9a8b7c6d",
    "hf.co/bartowski/Llama-3.2-1B-Instruct-GGUF:Q4_K_M", "/models/qwen2.5-7b-instruct-q4_k_m.gguf",
    "C:\\models\\phi-3-mini.gguf", "meta-llama/Llama-3.1-8B-Instruct", "openai/gpt-4o:extended",
    "qwen2.5-7b-instruct@q4_k_m", "model+tools", "a=b", "models/gemini-2.5-pro", "my model", "café-model",
    "arn:aws:bedrock:us-east-1:123456789012:inference-profile/us.amazon.nova-pro-v1:0", "模型-中文",
    ([range(256)] | map("日") | join(""))]')"
# vLLM lists each model with a permission entry that has an id of its own, which is no model
real="$(stub 401 '' "$tmp/r.log" "$(jq -ac 'map({id: ., object: "model", permission: [{id: "modelperm-1f2e", object: "model_permission"}]})' <<<"$realids")")"
for f in "$tmp"/pid.*; do pids+=("$(cat "$f")"); done
dead="$(free_port)"

mkdir -p "$tmp/tpl" "$tmp/nobrowser"
cp "$repo/dep/docker/llm/providers/genai.json" "$tmp/tpl/genai.json"
cp "$repo/dep/docker/llm/providers/llamacpp.json" "$tmp/tpl/llamacpp.json"
printf '%s\n' 'CODER-INSTRUCTIONS-MARKER' 'Work through the functions.' > "$tmp/instructions.md"
echo '{"default":"m-two","requiresKey":false,"models":{"m-two":{},"m-three":{}}}' > "$tmp/tpl/tplslot.json"
echo '{"requiresKey":true}' > "$tmp/tpl/needkey.json"

keys="$tmp/keys"
codexdir="$tmp/run/codex"
args="$codexdir/args"
routesdir="$tmp/run/genai-compat.d"
routes="$routesdir/codex.json"
browsers="$tmp/nobrowser"
chome="$tmp/codexhome"
mkdir -p "$chome"

# `codex debug models --bundled` of a Codex with one OpenAI entry that carries the fields a catalog clears
stubcodex="$tmp/stubcodex"
cat > "$stubcodex" <<'STUB'
#!/bin/bash
[ "$*" = "debug models --bundled" ] || exit 2
echo '{"models":[{"slug":"gpt-5.5","display_name":"GPT-5.5","upgrade":{"model":"gpt-6"},"supported_reasoning_levels":[{"effort":"low"}],"context_window":272000,"base_instructions":"BUNDLED","supports_search_tool":true,"input_modalities":["text","image"],"include_skills_usage_instructions":true,"include_plugin_usage_instructions":true,"include_apps_usage_instructions":true}]}'
STUB
chmod +x "$stubcodex"

run() { # NAMES URLS [KEYS] - KEYS omitted means unset
    if [ $# -ge 3 ]; then
        CODER_LLM_KEYS="$3" run_env "$1" "$2"
    else
        (unset CODER_LLM_KEYS; run_env "$1" "$2")
    fi
}
run_env() {
    CODER_LLM_TEMPLATES="$tmp/tpl" CODER_LLM_KEY_DIR="$keys" CODER_LLM_DISCOVERY_TIMEOUT=2 \
    CODER_CODEX_ARGS_DIR="$codexdir" CODER_GENAI_COMPAT_ROUTES_DIR="$routesdir" \
    CODER_WORKDIR="${CODER_WORKDIR:-/tmp/wd}" PLAYWRIGHT_BROWSERS_PATH="$browsers" \
    CODEX_HOME="${CODEX_HOME_TEST:-$chome}" CODER_CODEX_BIN="${CODER_CODEX_BIN:-$stubcodex}" \
    CODER_CODEX_INSTRUCTIONS="${CODER_CODEX_INSTRUCTIONS:-$tmp/instructions.md}" \
    CODER_LLM_NAMES="$1" CODER_LLM_URLS="$2" \
        "$render" >"$tmp/stdout" 2>"$tmp/stderr"
}
has() { grep -qxF -- "$1" "$args" 2>/dev/null; }
need() { has "$1" || bad "$2: no line '$1' in the args file: $(tr '\n' '|' < "$args" 2>/dev/null)"; }
lack() { has "$1" && bad "$2: unexpected line '$1'"; return 0; }
warned() { grep -qF -- "$1" "$tmp/stderr" || bad "no warning containing '$1': $(cat "$tmp/stderr")"; }
mode() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }

# --- one native slot, one without a Responses route, one that needs the translator
unset CODER_LLM_MODEL
shim="http://127.0.0.1:17447"
run "stub,local,genai" \
    "http://127.0.0.1:$native/v1/,http://127.0.0.1:$absent/v1,http://127.0.0.1:$unrouted/v1" \
    "sk-test-secret,,k-genai"
[ $? -eq 0 ] || bad "renderer exited non-zero: $(cat "$tmp/stderr")"
need "-c model_providers.coder-stub.name=\"stub\"" "native provider"
need "-c model_providers.coder-stub.base_url=\"http://127.0.0.1:$native/v1\"" "base_url keeps the /v1 root and drops the trailing slash"
need "-c model_providers.coder-stub.env_key=\"CODER_LLM_KEY_STUB\"" "the key goes by variable name"
need "-c model_providers.coder-stub.wire_api=\"responses\"" "wire_api"
need "-c model_provider=\"coder-stub\"" "the first rendered slot is the provider"
need "-c model=\"m-one\"" "an untemplated slot starts on its first discovered model"
need "-c approval_policy=\"never\"" "no approval prompts"
need "-c sandbox_mode=\"danger-full-access\"" "no sandbox"
need '-c projects={"/tmp/wd"={trust_level="trusted"}}' "the work folder is trusted"
need "-c check_for_update_on_startup=false" "no update check"
need "-c features.shell_snapshot=false" "no shell snapshots, which would write exported keys under CODEX_HOME"
need '-c shell_environment_policy.exclude=["CODER_LLM_KEY_*"]' "LLM keys passed to the commands Codex runs, which keep their output under CODEX_HOME"
lack "-c mcp_servers.playwright.command=\"coder-playwright-mcp\"" "the playwright server on an image without Chromium"
need "-c mcp_servers.workspace.command=\"coder-workspace-mcp\"" "the workspace file and document tools"
need '-c mcp_servers.workspace.args=["--root","/tmp/wd"]' "the workspace tools are confined to the work folder"
[ "$(grep -c '^-c model_providers\.' "$args")" = 11 ] || bad "expected four fields for stub and local and three for genai: $(grep '^-c model_providers\.' "$args" | tr '\n' '|')"
need "-c model_providers.coder-local.base_url=\"$shim/local/\"" "a slot with no /responses route goes through the shim"
need "-c model_providers.coder-local.wire_api=\"responses\"" "a shim slot still speaks Responses to Codex"
lack "-c model_providers.coder-local.env_key=\"CODER_LLM_KEY_LOCAL\"" "a keyless shim slot got env_key"
need "-c model_providers.coder-genai.base_url=\"$shim/genai/\"" "the genai slot goes through the shim"
need "-c model_providers.coder-genai.env_key=\"CODER_LLM_KEY_GENAI\"" "the genai key goes by variable name"
line_re='^-c [A-Za-z_][A-Za-z0-9_-]*(\.[A-Za-z0-9_-]+)*=.+$'
grep -Evq "$line_re" "$args" \
    && bad "a line is not '-c <key>=<value>': $(grep -Ev "$line_re" "$args" | head -n2)"
grep -q 'left out' "$tmp/stderr" && bad "a slot was left out: $(cat "$tmp/stderr")"
grep -q "^\[coder\] codex provider stub -> http://127.0.0.1:$native/v1/ (2 discovered, responses direct, key)" "$tmp/stdout" \
    || bad "the chosen route was not logged for slot stub: $(cat "$tmp/stdout")"
grep -q "^\[coder\] codex provider local -> $shim/local/ .*no /responses route.*flatten false" "$tmp/stdout" \
    || bad "the shim route was not logged for slot local: $(cat "$tmp/stdout")"
grep -q "^\[coder\] codex provider genai -> $shim/genai/ .*flatten true" "$tmp/stdout" \
    || bad "the shim route was not logged for slot genai: $(cat "$tmp/stdout")"
grep -q "^POST /v1/responses " "$nlog" || bad "the native slot was not probed with POST /v1/responses: $(cat "$nlog")"
grep -q "^GET /v1/models auth=Bearer sk-test-secret$" "$nlog" || bad "discovery did not send the key: $(cat "$nlog")"
grep -q "^POST /v1/responses auth=Bearer sk-test-secret$" "$nlog" || bad "the /responses probe did not send the key: $(cat "$nlog")"
[ "$(mode "$args")" = 644 ] || bad "args file mode is $(mode "$args"), not 644"

# --- /model lists a catalog of the chosen slot, and every model of every slot is a profile
need "-c model_catalog_json=\"$codexdir/models.stub.json\"" "the chosen slot's catalog is the default"
[ "$(jq -c '[.models[].slug]' "$codexdir/models.stub.json" 2>/dev/null)" = '["m-one","m-two"]' ] \
    || bad "the catalog of slot stub does not list its models: $(cat "$codexdir/models.stub.json" 2>/dev/null)"
[ "$(jq -c '.models[0] | [.upgrade, .supported_reasoning_levels, .display_name, .description]' "$codexdir/models.stub.json" 2>/dev/null)" = '[null,[],"m-one","via stub"]' ] \
    || bad "a catalog entry kept what is OpenAI's: $(head -c 300 "$codexdir/models.stub.json" 2>/dev/null)"
[ "$(jq -r '.models[] | select(.slug == "gemini-3.7-flash") | .context_window' "$codexdir/models.genai.json" 2>/dev/null)" = 1000000 ] \
    || bad "the genai catalog does not take its context window from the template: $(head -c 300 "$codexdir/models.genai.json" 2>/dev/null)"
[ "$(jq -r '.models[] | select(.slug == "m-one") | .context_window' "$codexdir/models.stub.json" 2>/dev/null)" = 272000 ] \
    || bad "a model without a template window lost the bundled one"
[ "$(mode "$codexdir/models.stub.json")" = 644 ] || bad "catalog mode is $(mode "$codexdir/models.stub.json"), not 644"
p="$chome/genai-gemini-3_7-flash.config.toml"
[ "$(cat "$p" 2>/dev/null)" = "$(printf '%s\n' '# generated by coder-render-codex' 'model_provider = "coder-genai"' 'model = "gemini-3.7-flash"' "model_catalog_json = \"$codexdir/models.genai.json\"")" ] \
    || bad "profile genai-gemini-3_7-flash is not the genai provider, model and catalog: $(cat "$p" 2>/dev/null)"
[ "$(mode "$p")" = 644 ] || bad "profile mode is $(mode "$p"), not 644"
for n in stub-m-one stub-m-two local-a-one genai-g-one genai-gemini-2_5-pro; do
    [ -f "$chome/$n.config.toml" ] || bad "no profile $n: $(ls "$chome" | tr '\n' ' ')"
done
grep -q "codex profiles: 10 in" "$tmp/stdout" || bad "the profile count was not reported: $(cat "$tmp/stdout")"
grep -rq 'sk-test-secret\|k-genai' "$chome" "$codexdir" && bad "a key value leaked into a profile or catalog"

# --- a slot behind the shim gets the coder instructions and every MCP tool up front; a direct slot keeps Codex's own
entry() { jq -c ".models[0] | [$2]" "$codexdir/models.$1.json" 2>/dev/null; }
fields='.base_instructions, .supports_search_tool, .input_modalities, .include_skills_usage_instructions, .include_plugin_usage_instructions, .include_apps_usage_instructions'
coder_text="$(jq -Rs . < "$tmp/instructions.md")"
[ "$(entry genai "$fields")" = "[$coder_text,false,[\"text\"],false,false,false]" ] \
    || bad "the genai catalog is not the coder instructions, no tool_search, text only and no usage blocks: $(entry genai "$fields")"
[ "$(entry local "$fields")" = "[$coder_text,false,[\"text\",\"image\"],false,false,false]" ] \
    || bad "a shim slot with no template did not get the coder instructions and no tool_search, with the bundled modalities: $(entry local "$fields")"
[ "$(entry stub "$fields")" = '["BUNDLED",true,["text","image"],true,true,true]' ] \
    || bad "a direct slot did not keep the bundled entry: $(entry stub "$fields")"
grep -q "^\[coder\] codex catalog genai: coder instructions, tool_search off, text only" "$tmp/stdout" \
    || bad "the genai catalog adaptation was not reported: $(cat "$tmp/stdout")"
grep -q "^\[coder\] codex catalog stub: " "$tmp/stdout" && bad "a direct slot with nothing adapted was reported: $(grep 'codex catalog stub' "$tmp/stdout")"

CODER_CODEX_INSTRUCTIONS="$tmp/missing.md" run "genai" "http://127.0.0.1:$unrouted/v1" "k-genai"
[ $? -eq 0 ] || bad "a missing instructions file failed the render: $(cat "$tmp/stderr")"
[ "$(entry genai '.base_instructions')" = '["BUNDLED"]' ] || bad "a missing instructions file did not keep the bundled text: $(entry genai '.base_instructions')"
grep -q "$tmp/missing.md" "$tmp/stdout" || bad "a missing instructions file was not reported: $(cat "$tmp/stdout")"
[ ! -s "$tmp/stderr" ] || bad "a missing instructions file warned: $(cat "$tmp/stderr")"

# --- llama-server's /props sets the context window and image input of its one loaded model
props_stub() { STUB_PROPS="$1" stub 404 "$2" "$tmp/props.log"; }
p8k="$(props_stub '{"default_generation_settings":{"n_ctx":8192},"modalities":{"vision":true}}' 'q-one')"
pblind="$(props_stub '{"default_generation_settings":{"n_ctx":65536},"modalities":{"vision":false}}' 'q-one')"
pjunk="$(props_stub 'not json' 'q-one')"
ptwo="$(props_stub '{"default_generation_settings":{"n_ctx":8192},"modalities":{"vision":false}}' 'q-one,q-two')"
pnone="$(stub 404 'q-one' "$tmp/props.log")"
for p in "$p8k" "$pblind" "$pjunk" "$ptwo" "$pnone"; do pids+=("$(cat "$tmp/pid.$p")"); done
props_case() { # PORT EXPECTED-[context_window,input_modalities] LABEL
    run "llamacpp" "http://127.0.0.1:$1/v1"
    [ "$(entry llamacpp '.context_window, .input_modalities')" = "$2" ] || bad "$3: $(entry llamacpp '.context_window, .input_modalities')"
    [ ! -s "$tmp/stderr" ] || bad "$3 warned: $(cat "$tmp/stderr")"
}
props_case "$p8k" '[8192,["text","image"]]' "/props n_ctx 8192 with vision"
grep -q "^\[coder\] codex catalog llamacpp: .*context 8192 from /props (Codex needs 32768 or more)" "$tmp/stdout" \
    || bad "a /props context too small for Codex's prompt was not reported as such: $(cat "$tmp/stdout")"
props_case "$pblind" '[65536,["text"]]' "/props without vision"
grep -q "Codex needs" "$tmp/stdout" && bad "a /props context of 65536 was reported as too small: $(cat "$tmp/stdout")"
props_case "$pjunk" '[272000,["text","image"]]' "/props answering garbage"
props_case "$pnone" '[272000,["text","image"]]' "no /props"
props_case "$ptwo" '[272000,["text","image"]]' "/props on a server listing two models"
echo '{"requiresKey":false,"codex":{"props":true},"models":{"q-one":{"contextLength":4096}}}' > "$tmp/tpl/llamacpp.json"
props_case "$p8k" '[4096,["text","image"]]' "a template context length beats /props"
cp "$repo/dep/docker/llm/providers/llamacpp.json" "$tmp/tpl/llamacpp.json"

# The cases below read the key and route files of the first run.
run "stub,local,genai" \
    "http://127.0.0.1:$native/v1/,http://127.0.0.1:$absent/v1,http://127.0.0.1:$unrouted/v1" \
    "sk-test-secret,,k-genai"

# keys: file at 0400 with exactly the key, and the key nowhere else
[ "$(cat "$keys/stub.key" 2>/dev/null)" = "sk-test-secret" ] || bad "key file does not hold exactly the key"
[ "$(mode "$keys/stub.key")" = 400 ] || bad "key file mode is $(mode "$keys/stub.key"), not 400"
[ "$(mode "$keys")" = 700 ] || bad "key folder mode is $(mode "$keys"), not 700"
grep -rq 'sk-test-secret\|k-genai' "$args" "$routes" "$tmp/stdout" "$tmp/stderr" && bad "a key value leaked into the args, routes or output"

want="{\"local\":{\"url\":\"http://127.0.0.1:$absent/v1\",\"flatten\":false},\"genai\":{\"url\":\"http://127.0.0.1:$unrouted/v1\",\"flatten\":true}}"
[ "$(jq -c . "$routes" 2>/dev/null)" = "$want" ] || bad "codex.json holds the shim slots with their upstream and flatten flag, and no native slot: $(cat "$routes" 2>/dev/null)"
[ "$(mode "$routes")" = 644 ] || bad "routes file mode is $(mode "$routes"), not 644"
ls "$routesdir" | grep -qv '^codex.json$' && bad "stray files in the routes folder (a partial write is renamed into place): $(ls "$routesdir")"

# the shim slots and the port follow the shim's port, and a native-only boot leaves no routes
CODER_GENAI_COMPAT_PORT=18123 run "local" "http://127.0.0.1:$absent/v1"
need "-c model_providers.coder-local.base_url=\"http://127.0.0.1:18123/local/\"" "base_url follows CODER_GENAI_COMPAT_PORT"
run "stub" "http://127.0.0.1:$native/v1" "k"
[ "$(jq -c . "$routes" 2>/dev/null)" = '{}' ] || bad "a native-only boot left routes behind: $(cat "$routes" 2>/dev/null)"

# the url in a route keeps the slot's own spelling
run "local" "http://127.0.0.1:$absent/v1/"
[ "$(jq -r '.local.url' "$routes" 2>/dev/null)" = "http://127.0.0.1:$absent/v1/" ] || bad "the route url is not the slot's url as given: $(cat "$routes" 2>/dev/null)"

# --- genai follows its template's responses field; a missing field means translate
for t in native translate; do
    jq --arg r "$t" '.responses = $r' "$repo/dep/docker/llm/providers/genai.json" > "$tmp/tpl/genai.json"
    CODER_LLM_MODEL=genai/gemini-3.7-flash run "genai" "http://127.0.0.1:$unrouted/v1" "k-genai"
    need "-c model_provider=\"coder-genai\"" "responses=$t: CODER_LLM_MODEL names the genai slot"
    need "-c model=\"gemini-3.7-flash\"" "responses=$t: the template model is kept"
    if [ "$t" = native ]; then
        need "-c model_providers.coder-genai.base_url=\"http://127.0.0.1:$unrouted/v1\"" "responses=native goes direct"
        [ "$(jq -c . "$routes" 2>/dev/null)" = '{}' ] || bad "responses=native left a route: $(cat "$routes" 2>/dev/null)"
        grep -q 'responses native' "$tmp/stdout" || bad "responses=native was not logged: $(cat "$tmp/stdout")"
        grep -q "^POST /v1/responses" "$tmp/e.log" && bad "genai was probed for /responses; its template decides"
    else
        need "-c model_providers.coder-genai.base_url=\"$shim/genai/\"" "responses=translate goes through the shim"
        [ "$(jq -c '.genai.flatten' "$routes" 2>/dev/null)" = true ] || bad "responses=translate did not flatten: $(cat "$routes" 2>/dev/null)"
    fi
done
jq 'del(.responses)' "$repo/dep/docker/llm/providers/genai.json" > "$tmp/tpl/genai.json"
run "genai" "http://127.0.0.1:$unrouted/v1" "k-genai"
need "-c model_providers.coder-genai.base_url=\"$shim/genai/\"" "a genai template with no responses field translates"
cp "$repo/dep/docker/llm/providers/genai.json" "$tmp/tpl/genai.json"
run "genai" "http://127.0.0.1:$unrouted/v1" ""
grep -q 'model_providers\.coder-genai' "$args" && bad "genai with no key was rendered although its template requires one"
warned "requires a key"
[ "$(jq -c . "$routes" 2>/dev/null)" = '{}' ] || bad "a slot left out for want of a key left a route: $(cat "$routes" 2>/dev/null)"

# --- presence rule: only 404 and 405 mean absent
run "auth,gone,nomethod" \
    "http://127.0.0.1:$native_b/v1,http://127.0.0.1:$absent/v1,http://127.0.0.1:$no_method/v1" ""
need "-c model_providers.coder-auth.wire_api=\"responses\"" "a 400 answer means the route exists"
need "-c model_providers.coder-auth.base_url=\"http://127.0.0.1:$native_b/v1\"" "a 400 answer keeps the slot's own url"
need "-c model_providers.coder-gone.base_url=\"$shim/gone/\"" "a 404 answer sends the slot through the shim"
need "-c model_providers.coder-nomethod.base_url=\"$shim/nomethod/\"" "a 405 answer sends the slot through the shim"
lack "-c model_providers.coder-auth.env_key=\"CODER_LLM_KEY_AUTH\"" "a keyless slot got env_key"
grep -q 'responses direct' "$tmp/stdout" || bad "the route was not logged: $(cat "$tmp/stdout")"
grep -qF "no /responses route" "$tmp/stdout" || bad "the missing route was not logged"
[ "$(jq -c 'keys' "$routes" 2>/dev/null)" = '["gone","nomethod"]' ] || bad "only the 404 and 405 slots are routes: $(cat "$routes" 2>/dev/null)"
[ "$(jq -c '[.[].flatten]' "$routes" 2>/dev/null)" = '[false,false]' ] || bad "a local slot is not flattened: $(cat "$routes" 2>/dev/null)"

# an unreachable server cannot be called absent, and gets the placeholder model with a warning
run "down" "http://127.0.0.1:$dead/v1" ""
need "-c model_providers.coder-down.wire_api=\"responses\"" "an unreachable slot is kept"
need "-c model=\"default\"" "the placeholder model"
warned "unreachable"
grep -q "^\[coder\] codex provider down -> .*responses unreachable, assumed direct" "$tmp/stdout" \
    || bad "the route was not logged for an unreachable slot: $(cat "$tmp/stdout")"

# an id that is empty or not a string is not a model: the first usable one is the starting model
run "hostile" "http://127.0.0.1:$hostile/v1"
need "-c model=\"ok-1\"" "hostile /models ids: the first usable id starts"
lack "-c model=\"null\"" "hostile /models ids"
grep -q '(1 discovered' "$tmp/stdout" || bad "hostile /models ids were counted as models: $(cat "$tmp/stdout")"

# --- real model names pass the id rules unchanged, and the awkward ones can still be named as the starting model
run "real" "http://127.0.0.1:$real/v1"
need '-c model="gpt-4o-2024-08-06"' "the first real model name starts"
grep -q "($(jq length <<<"$realids") discovered" "$tmp/stdout" || bad "the real model names were not discovered one for one: $(cat "$tmp/stdout")"
while IFS= read -r m; do
    CODER_LLM_MODEL="real/$(jq -r . <<<"$m")" run "real" "http://127.0.0.1:$real/v1"
    need "-c model=$m" "CODER_LLM_MODEL names the real model $m"
done < <(jq -c '.[] | select(contains("\\") or contains(" ") or startswith("arn:") or length == 256)' <<<"$realids")
unset CODER_LLM_MODEL

# --- a /models past the argument limit cannot cost Codex its model. macOS caps argv and the environment together
# at 1 MiB and Linux one argument at 128 KiB: 720 KB of environment makes a 520 KB argument fail on the host
# too, so a list handed to jq by argv fails here as it does in the image.
padded() { # COMMAND [ARG...] with 720 KB more environment
    local p
    p="$(printf '%120000s' '' | tr ' ' p)"
    (export CODER_PAD_1="$p" CODER_PAD_2="$p" CODER_PAD_3="$p" CODER_PAD_4="$p" CODER_PAD_5="$p" CODER_PAD_6="$p"; "$@")
}
ms() { python3 -c 'import time; print(int(time.time() * 1000))'; }
hpad="$(printf '%250s' '' | tr ' ' h)"
padded run "huge" "http://127.0.0.1:$huge/v1"
[ $? -eq 0 ] || bad "a /models of 2100 ids failed the render: $(head -c 300 "$tmp/stderr")"
need "-c model=\"huge-first\"" "a long /models still gives a starting model"
grep -q '(2000 discovered' "$tmp/stdout" || bad "a /models of 2100 ids did not keep its first 2000: $(head -c 300 "$tmp/stdout")"
warned "huge: http://127.0.0.1:$huge/v1/models lists more than 2000 models - only the first 2000 are used"
CODER_LLM_MODEL="huge/1998-$hpad" padded run "huge" "http://127.0.0.1:$huge/v1"
need "-c model=\"1998-$hpad\"" "CODER_LLM_MODEL names the last id kept of a list past the argument limit"
CODER_LLM_MODEL="huge/1999-$hpad" padded run "huge" "http://127.0.0.1:$huge/v1"
need "-c model=\"huge-first\"" "CODER_LLM_MODEL names an id past the first 2000"
warned "CODER_LLM_MODEL=huge/1999-$hpad is not one of the rendered models"
padded run "w1,w2,w3" "http://127.0.0.1:$wide/v1,http://127.0.0.1:$wide/v1,http://127.0.0.1:$wide/v1"
[ $? -eq 0 ] || bad "three wide slots failed the render: $(head -c 300 "$tmp/stderr")"
need "-c model_provider=\"coder-w1\"" "wide slots still render"
need "-c model=\"wide-first\"" "wide slots still give a starting model"
[ "$(grep -c '\.name=' "$args")" = 3 ] || bad "not every wide slot was rendered: $(grep '\.name=' "$args")"
[ "$(grep -c '(2000 discovered' "$tmp/stdout")" = 3 ] || bad "a list of exactly 2000 ids was not kept whole: $(cat "$tmp/stdout")"
grep -q 'lists more than' "$tmp/stderr" && bad "a list of exactly 2000 ids was said to be cut: $(cat "$tmp/stderr")"
CODER_LLM_MODEL="w3/1998-$(printf '%250s' '' | tr ' ' w)" padded run "w1,w2,w3" "http://127.0.0.1:$wide/v1,http://127.0.0.1:$wide/v1,http://127.0.0.1:$wide/v1"
need "-c model_provider=\"coder-w3\"" "CODER_LLM_MODEL names the last id of the third wide slot"
CODER_LLM_MODEL=many/k-001999 run "many" "http://127.0.0.1:$many/v1"
need "-c model=\"k-001999\"" "8 MB of short ids keeps its first 2000"
grep -q '(2000 discovered' "$tmp/stdout" || bad "8 MB of short ids did not keep its first 2000: $(head -c 300 "$tmp/stdout")"
warned "many: http://127.0.0.1:$many/v1/models lists more than 2000 models"
unset CODER_LLM_MODEL

# --- an id that cannot be a model name is dropped: over 256 characters, or holding a control character
run "oneid" "http://127.0.0.1:$oneid/v1"
[ $? -eq 0 ] || bad "a 1.2 MB model id failed the render: $(head -c 300 "$tmp/stderr")"
need "-c model=\"small-1\"" "the next usable id starts after a 1.2 MB one"
grep -q '(1 discovered' "$tmp/stdout" || bad "a 1.2 MB id was counted as discovered: $(head -c 300 "$tmp/stdout")"
[ "$(awk '{ if (length($0) > m) m = length($0) } END { print m + 0 }' "$args")" -lt 1000 ] \
    || bad "a line of the args file is longer than any model name allows"
run "unusable" "http://127.0.0.1:$unusable/v1"
need "-c model=\"$(printf '%256s' '' | tr ' ' b)\"" "a 256-character id still starts"
grep -q '(2 discovered' "$tmp/stdout" || bad "unusable ids were counted as discovered: $(cat "$tmp/stdout")"
CODER_LLM_MODEL=nulbody/nul-2 run "nulbody" "http://127.0.0.1:$nulbody/v1"
need "-c model=\"nul-2\"" "a NUL byte between documents is dropped, whichever jq reads it"
unset CODER_LLM_MODEL

# --- a body over 8 MiB, sized up front or not, or one jq cannot read within a second, is not discovered
for s in toolarge endless slowparse; do
    t0="$(ms)"
    run "$s" "http://127.0.0.1:${!s}/v1"
    [ $? -eq 0 ] || bad "/models '$s' failed the render: $(head -c 300 "$tmp/stderr")"
    t="$(( $(ms) - t0 ))"
    [ "$t" -lt 3000 ] || bad "/models '$s' took ${t} ms to render"
    [ "$s" != endless ] || [ "$t" -lt 1500 ] \
        || bad "a body with no end ran ${t} ms, into the 2 s discovery timeout: the byte cap did not stop the read"
    need "-c model=\"default\"" "/models '$s' is not discovered and leaves the placeholder"
    warned "$s: http://127.0.0.1:${!s}/v1/models is too large to read"
done
run "garbage" "http://127.0.0.1:$garbage/v1"
warned "garbage: http://127.0.0.1:$garbage/v1/models unreadable and no template models - using a placeholder model 'default'"
grep -v '^\[coder\] WARNING: ' "$tmp/stderr" | grep -q . && bad "a body that is no JSON left more than warnings on stderr: $(cat "$tmp/stderr")"
run "tplslot" "http://127.0.0.1:$endless/v1"
need "-c model=\"m-two\"" "a body too large to read leaves the template's models"

# --- a models stage that dies (jq OOM-killed on a list too large for memory) falls back, with a warning
# The stand-in jq dies at the stage that merges discovered ids, the call with `--slurpfile f`: once when
# $JQ_DIE_ONCE names a file not there yet, else every time.
mkdir -p "$tmp/killjq"
cat > "$tmp/killjq/jq" <<SH
#!/bin/bash
prev=
for a in "\$@"; do
    if [ "\$prev" = --slurpfile ] && [ "\$a" = f ] && { [ -z "\${JQ_DIE_ONCE:-}" ] || [ ! -e "\$JQ_DIE_ONCE" ]; }; then
        [ -z "\${JQ_DIE_ONCE:-}" ] || : > "\$JQ_DIE_ONCE"
        kill -9 \$\$
    fi
    prev="\$a"
done
exec $(command -v jq) "\$@"
SH
chmod +x "$tmp/killjq/jq"
rm -f "$tmp/died"
CODER_LLM_MODEL=tplslot/m-three PATH="$tmp/killjq:$PATH" JQ_DIE_ONCE="$tmp/died" run "tplslot" "http://127.0.0.1:$native/v1"
[ $? -eq 0 ] || bad "a dead models stage failed the render: $(cat "$tmp/stderr")"
need "-c model=\"m-three\"" "a dead models stage falls back to the template's models"
warned "tplslot: its model list could not be built - using its template models, or the placeholder 'default'"
for s in tplslot stub; do
    PATH="$tmp/killjq:$PATH" run "$s" "http://127.0.0.1:$native/v1"
    [ $? -eq 0 ] || bad "a models stage that always dies failed the render: $(cat "$tmp/stderr")"
    need "-c model=\"default\"" "a models stage that always dies leaves the placeholder"
    lack '-c model=""' "a models stage that always dies"
    warned "$s: its model list could not be built"
done

run "concat" "http://127.0.0.1:$concat/v1"
[ $? -eq 0 ] || bad "a /models of two JSON documents failed the render: $(head -c 300 "$tmp/stderr")"
need "-c model=\"c-1\"" "two documents still give a starting model"
grep -q '(2 discovered' "$tmp/stdout" || bad "the ids of every document were not counted: $(cat "$tmp/stdout")"

# --- the rendered default follows the template, CODER_LLM_MODEL wins, an unknown value falls back
run "tplslot" "http://127.0.0.1:$native/v1"
need "-c model=\"m-two\"" "the template's default model"
CODER_LLM_MODEL=tplslot/m-three run "tplslot,stub" "http://127.0.0.1:$native/v1,http://127.0.0.1:$native/v1"
need "-c model_provider=\"coder-tplslot\"" "CODER_LLM_MODEL names a templated model"
need "-c model=\"m-three\"" "CODER_LLM_MODEL names a templated model"
CODER_LLM_MODEL=stub/m-two run "tplslot,stub" "http://127.0.0.1:$native/v1,http://127.0.0.1:$native/v1"
need "-c model_provider=\"coder-stub\"" "CODER_LLM_MODEL picks the second slot"
need "-c model=\"m-two\"" "CODER_LLM_MODEL picks a discovered model"
CODER_LLM_MODEL=genai/x run "tplslot,genai" "http://127.0.0.1:$native/v1,http://127.0.0.1:$unrouted/v1" ",k"
need "-c model_provider=\"coder-tplslot\"" "CODER_LLM_MODEL names a model genai does not list"
need "-c model=\"m-two\"" "CODER_LLM_MODEL names a model genai does not list"
warned "CODER_LLM_MODEL=genai/x is not one of the rendered models - using tplslot/m-two"
CODER_LLM_MODEL=genai/gemini-3.7-flash run "tplslot,genai" "http://127.0.0.1:$native/v1,http://127.0.0.1:$unrouted/v1" ",k"
need "-c model_provider=\"coder-genai\"" "CODER_LLM_MODEL names a genai model"
need "-c model=\"gemini-3.7-flash\"" "CODER_LLM_MODEL names a genai model"
CODER_LLM_MODEL=local/l-x run "tplslot,local" "http://127.0.0.1:$native/v1,http://127.0.0.1:$absent/v1"
need "-c model_provider=\"coder-tplslot\"" "CODER_LLM_MODEL names a model the shim slot does not list"
CODER_LLM_MODEL=nope/x run "tplslot" "http://127.0.0.1:$native/v1"
need "-c model=\"m-two\"" "an unknown CODER_LLM_MODEL"
warned "CODER_LLM_MODEL=nope/x is not one of the rendered models - using tplslot/m-two"
CODER_LLM_MODEL=stub/not-a-model run "stub" "http://127.0.0.1:$native/v1"
need "-c model=\"m-one\"" "a model the slot does not list"
warned "CODER_LLM_MODEL=stub/not-a-model is not one of the rendered models"
CODER_LLM_MODEL=needkey/x run "needkey" "http://127.0.0.1:$unrouted/v1"
lack "-c model_provider=\"coder-needkey\"" "nothing rendered"
grep -q '^-c model=' "$args" && bad "a model was set with no rendered provider"

# --- profiles: a rerun replaces ours and leaves the user's, a profile name keeps letters, digits, - and _ in lower case
rm -f "$chome"/*.config.toml
printf '%s\n' 'approval_policy = "never"' > "$chome/mine.config.toml"
printf '%s\n' 'user file' > "$chome/stub-m-two.config.toml"
run "genai" "http://127.0.0.1:$unrouted/v1" "k-genai"
run "stub" "http://127.0.0.1:$native/v1" "k"
[ ! -e "$chome/genai-gemini-3_7-flash.config.toml" ] || bad "a profile of an earlier run stayed after its slot left"
[ "$(cat "$chome/mine.config.toml")" = 'approval_policy = "never"' ] || bad "the user's profile was changed"
[ "$(cat "$chome/stub-m-two.config.toml")" = 'user file' ] || bad "a user's file with a profile's name was overwritten"
warned "stub-m-two.config.toml is not ours"
[ -f "$chome/stub-m-one.config.toml" ] || bad "the model next to a user's file got no profile"
run "dots" "http://127.0.0.1:$dots/v1"
[ "$(sed -n 3p "$chome/dots-a_b.config.toml" 2>/dev/null)" = 'model = "A.B"' ] || bad "dots-a_b is not model A.B: $(cat "$chome/dots-a_b.config.toml" 2>/dev/null)"
[ "$(sed -n 3p "$chome/dots-a_b-2.config.toml" 2>/dev/null)" = 'model = "a_b"' ] || bad "two models with one profile name did not get -2: $(ls "$chome" | tr '\n' ' ')"
run "real" "http://127.0.0.1:$real/v1"
[ -f "$chome/real-hf_co_bartowski_llama-3_2-1b-instruct-gguf_q4_k_m.config.toml" ] || bad "a model name was not turned into a profile name: $(ls "$chome" | tr '\n' ' ')"
ls "$chome" | grep -Eqv '^[a-z0-9_-]+\.config\.toml$' && bad "a profile name outside lower-case letters, digits, - and _: $(ls "$chome" | tr '\n' ' ')"
ls "$chome" | awk '{ if (length($0) > 120) bad = 1 } END { exit bad }' || bad "a profile name is too long"
run "huge" "http://127.0.0.1:$huge/v1"
[ "$(ls "$chome" | grep -c '^huge-')" = 64 ] || bad "a slot of 2000 models did not stop at 64 profiles: $(ls "$chome" | grep -c '^huge-')"
[ "$(jq '.models | length' "$codexdir/models.huge.json")" = 64 ] || bad "a slot of 2000 models did not stop at 64 catalog entries"

# --- no Codex to read the catalog from, a failing one, and no CODEX_HOME folder: the rest still renders
CODER_CODEX_BIN="$tmp/nocodex" run "stub" "http://127.0.0.1:$native/v1" "k"
[ $? -eq 0 ] || bad "a missing Codex failed the render"
lack "-c model_catalog_json=\"$codexdir/models.stub.json\"" "no Codex to build a catalog"
ls "$codexdir" | grep -q '^models\.' && bad "a catalog was written with no Codex: $(ls "$codexdir")"
grep -q '^model_catalog_json' "$chome/stub-m-one.config.toml" && bad "a profile names a catalog that was not built"
[ -f "$chome/stub-m-one.config.toml" ] || bad "no profile was written with no Codex"
printf '#!/bin/bash\nexit 1\n' > "$tmp/badcodex"; chmod +x "$tmp/badcodex"
CODER_CODEX_BIN="$tmp/badcodex" run "stub" "http://127.0.0.1:$native/v1" "k"
warned "cannot read the model catalog"
need "-c model=\"m-one\"" "a failing Codex still gives the starting model"
CODEX_HOME_TEST="$tmp/no-such-home" run "stub" "http://127.0.0.1:$native/v1" "k"
[ $? -eq 0 ] || bad "a missing CODEX_HOME failed the render"
warned "is not a folder - no Codex profiles are written"
[ ! -e "$tmp/no-such-home" ] || bad "the renderer created CODEX_HOME"
need "-c model=\"m-one\"" "a missing CODEX_HOME still gives the starting model"
rm -f "$chome"/*.config.toml

# --- Chromium present keeps the playwright server
mkdir -p "$tmp/browser/chromium-1/chrome-linux"
printf '#!/bin/sh\n' > "$tmp/browser/chromium-1/chrome-linux/chrome"
chmod +x "$tmp/browser/chromium-1/chrome-linux/chrome"
browsers="$tmp/browser" run "stub" "http://127.0.0.1:$native/v1" "k"
need "-c mcp_servers.playwright.command=\"coder-playwright-mcp\"" "Chromium present"

# --- a work folder name needing TOML escapes still gives one valid quoted key per line
CODER_WORKDIR='/work/a "b"' run "stub" "http://127.0.0.1:$native/v1" "k"
need '-c projects={"/work/a \"b\""={trust_level="trusted"}}' "a quote in the work folder"
need '-c mcp_servers.workspace.args=["--root","/work/a \"b\""]' "a quote in the work folder reaches the workspace root"
[ "$(wc -l < "$args" | tr -d ' ')" = "$(grep -c '^-c ' "$args")" ] || bad "a line of the args file is not a -c override"

# --- Codex splits a -c key on every "." and keeps quotes as literal characters
# (measured with codex 0.162.1 config/read), so a work folder is trusted only
# when its path travels in the value.
codex_view() {
    python3 - "$args" <<'PY'
import json, sys
try:
    import tomllib
except ImportError:
    import tomli as tomllib
cfg = {}
for line in open(sys.argv[1], encoding="utf-8"):
    key, _, raw = line.rstrip("\n")[3:].partition("=")
    try:
        value = tomllib.loads("v = " + raw.strip())["v"]
    except tomllib.TOMLDecodeError:
        value = raw.strip().strip("\"'")
    *path, leaf = key.strip().split(".")
    node = cfg
    for part in path:
        node = node.setdefault(part, {})
    node[leaf] = value
print(json.dumps(cfg))
PY
}
toml=0
python3 -c 'import tomllib' 2>/dev/null || python3 -c 'import tomli' 2>/dev/null && toml=1
bare_key='^-c [A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+)*='
for wd in /tmp/wd /work/my.app '/work/a "b"'; do
    CODER_WORKDIR="$wd" run "stub" "http://127.0.0.1:$native/v1" "k"
    grep -Evq "$bare_key" "$args" \
        && bad "work folder '$wd': Codex misreads the key of: $(grep -Ev "$bare_key" "$args" | head -n2 | tr '\n' '|')"
    if [ "$toml" = 1 ]; then
        [ "$(codex_view | jq -r --arg wd "$wd" '.projects[$wd].trust_level // "none"')" = trusted ] \
            || bad "work folder '$wd' is not trusted as Codex reads the args: projects=$(codex_view | jq -c '.projects')"
    fi
done
[ "$toml" = 1 ] || echo "  (no tomllib or tomli for python3 - the trust case checked key shape only)" >&2

# --- bad slots are skipped alone, and said so
run "stub,Bad,ok,dup,dup,short,my-x,my_x" \
    "http://127.0.0.1:$native/v1,http://x/v1,ftp://nope,http://127.0.0.1:$native_b/v1,http://127.0.0.1:$native_b/v1,,http://127.0.0.1:$native_b/v1,http://127.0.0.1:$native_b/v1" "k"
got="$(grep -o '^-c model_providers\.[a-z0-9_-]*\.name' "$args" | sed 's/^-c model_providers\.coder-//; s/\.name$//' | sort | tr '\n' ',')"
[ "$got" = "dup,my-x,stub," ] || bad "bad slots were not skipped individually: $got"
for w in "not a valid provider name" "not an http(s):// URL" "listed twice" "no URL in CODER_LLM_URLS" \
         "same key variable (CODER_LLM_KEY_MY_X)"; do
    warned "$w"
done
run "stub" "http://127.0.0.1:$native/v1,http://127.0.0.1:$native_b/v1,http://127.0.0.1:$native/v1" "a,b,c,d"
warned "CODER_LLM_NAMES has 1 entries but CODER_LLM_URLS has 3"
warned "CODER_LLM_KEYS has 4 entries but CODER_LLM_NAMES has 1 - extra keys are ignored"
run "stub" "http://127.0.0.1:$native/v1/chat/completions" "k"
warned "URL ends in /chat/completions"

# --- a template that requires a key skips a keyless slot, with a warning
rm -f "$keys"/*.key
run "needkey,stub" "http://127.0.0.1:$native/v1,http://127.0.0.1:$native/v1" ""
grep -q 'model_providers\.coder-needkey' "$args" && bad "a slot whose template requires a key was rendered without one"
warned "slot 1 (needkey)"
warned "requires a key"
need "-c model_provider=\"coder-stub\"" "the next slot takes over"
run "needkey" "http://127.0.0.1:$native/v1" "k"
need "-c model_providers.coder-needkey.env_key=\"CODER_LLM_KEY_NEEDKEY\"" "a keyed slot with a requiring template"

# --- KEYS unset (an ssh session) reuses the key files; KEYS empty removes them
run "stub" "http://127.0.0.1:$native/v1" "kept-key"
run "stub" "http://127.0.0.1:$native/v1"
need "-c model_providers.coder-stub.env_key=\"CODER_LLM_KEY_STUB\"" "unset CODER_LLM_KEYS dropped the existing key"
[ "$(cat "$keys/stub.key")" = kept-key ] || bad "unset CODER_LLM_KEYS changed the key file"
run "stub" "http://127.0.0.1:$native/v1" ""
[ ! -e "$keys/stub.key" ] || bad "an emptied CODER_LLM_KEYS left the old key file behind"
lack "-c model_providers.coder-stub.env_key=\"CODER_LLM_KEY_STUB\"" "env_key still rendered after the key was removed"

# --- a hyphenated slot maps to the same variable coder-llm-env exports
run "my-x" "http://127.0.0.1:$native/v1" "k"
need "-c model_providers.coder-my-x.env_key=\"CODER_LLM_KEY_MY_X\"" "hyphen in a slot id"
need "-c model_provider=\"coder-my-x\"" "hyphen in a slot id"

# --- slots named like Codex built-ins. Codex rejects a config whose model_providers holds a
# built-in id (ollama, openai and lmstudio on 0.162.1) and one such entry breaks every slot,
# so every provider id carries the coder- prefix rather than avoiding a list that grows.
unprefixed() { grep -o '^-c model_providers\.[^.]*' "$args" | grep -v '^-c model_providers\.coder-'; }
for s in ollama openai lmstudio; do
    up="$(printf '%s' "$s" | tr a-z A-Z)"
    CODER_LLM_MODEL="$s/m-one" run "stub,$s" "http://127.0.0.1:$native/v1,http://127.0.0.1:$native/v1" "k1,k2"
    need "-c model_providers.coder-$s.name=\"$s\"" "slot $s keeps its name"
    need "-c model_providers.coder-$s.base_url=\"http://127.0.0.1:$native/v1\"" "slot $s is a coder- provider"
    need "-c model_providers.coder-$s.env_key=\"CODER_LLM_KEY_$up\"" "slot $s keeps its key variable"
    need "-c model_provider=\"coder-$s\"" "CODER_LLM_MODEL=$s/m-one picks the coder- provider"
    need "-c model=\"m-one\"" "CODER_LLM_MODEL=$s/m-one picks the model"
    lack "-c model_provider=\"$s\"" "slot $s as a bare provider id"
    [ -z "$(unprefixed)" ] || bad "slot $s left a provider id without the coder- prefix: $(unprefixed | tr '\n' '|')"
    [ "$(cat "$keys/$s.key" 2>/dev/null)" = k2 ] || bad "the key file of slot $s is not $keys/$s.key"
done
run "ollama,openai,lmstudio" "http://127.0.0.1:$absent/v1,http://127.0.0.1:$absent/v1,http://127.0.0.1:$absent/v1"
[ "$(jq -c 'keys' "$routes" 2>/dev/null)" = '["lmstudio","ollama","openai"]' ] || bad "the shim routes keep the bare slot ids: $(cat "$routes" 2>/dev/null)"
for s in ollama openai lmstudio; do
    need "-c model_providers.coder-$s.base_url=\"$shim/$s/\"" "a shim slot named $s routes by its bare id"
done
[ -z "$(unprefixed)" ] || bad "a provider id without the coder- prefix: $(unprefixed | tr '\n' '|')"
run "stub,genai" "http://127.0.0.1:$native/v1,http://127.0.0.1:$unrouted/v1" "k,k"
[ -z "$(unprefixed)" ] || bad "a provider id without the coder- prefix: $(unprefixed | tr '\n' '|')"

# --- the real Codex loads the rendered overrides. `debug prompt-input` reads the config and builds
# the prompt without calling a model, so it needs no network; an unusable config fails it.
real_codex="${CODER_CODEX_BIN:-/opt/nodetools/bin/codex}"
[ -x "$real_codex" ] || real_codex="$(command -v codex || true)"
if [ -z "$real_codex" ] || grep -q coder_llm_env "$real_codex" 2>/dev/null; then
    echo "  (no Codex binary here - the real config load was not checked)" >&2
else
    CODER_CODEX_BIN="$real_codex" run "genai,ollama,openai,lmstudio" \
        "http://127.0.0.1:$unrouted/v1,http://127.0.0.1:$native/v1,http://127.0.0.1:$absent/v1,http://127.0.0.1:$native_b/v1" "k,k,k,k"
    overrides=()
    while IFS= read -r l; do overrides+=(-c "${l#-c }"); done < "$args"
    mkdir -p "$tmp/codex-home"
    cutoff="$(command -v timeout || command -v gtimeout || true)"
    out="$(env -i PATH="$PATH" HOME="$tmp/codex-home" CODEX_HOME="$tmp/codex-home" \
               ${cutoff:+"$cutoff" 30} "$real_codex" "${overrides[@]}" debug prompt-input hi 2>&1)" \
        || bad "the real Codex did not load slots genai,ollama,openai,lmstudio: $(printf '%s' "$out" | grep -v '^WARNING' | head -n3 | tr '\n' '|')"
    # the launcher starts the real Codex on the args a hostile /models leaves: a 1.2 MB id, ids that are no
    # model names, and a list cut at 2000 ids
    for s in oneid unusable huge; do
        CODER_CODEX_BIN="$real_codex" run "$s" "http://127.0.0.1:${!s}/v1"
        out="$(env -i PATH="$PATH" HOME="$tmp/codex-home" CODEX_HOME="$tmp/codex-home" CODER_CODEX_BIN="$real_codex" \
                   CODER_CODEX_ARGS_DIR="$codexdir" CODER_LLM_KEY_DIR="$keys" CODER_GENAI_COMPAT_ROUTES_DIR="$routesdir" \
                   ${cutoff:+"$cutoff" 30} "$repo/dep/docker/bin/codex" debug prompt-input hi 2>&1)" \
            || bad "the launcher did not start the real Codex on the args from /models '$s': $(printf '%s' "$out" | grep -v '^WARNING' | head -n3 | cut -c1-200 | tr '\n' '|')"
    done
fi

# --- the renderer owns codex.json only; another renderer's route file is left alone
mkdir -p "$routesdir"
echo '{"other":{"url":"http://x/v1","flatten":false}}' > "$routesdir/other.json"
run "stub" "http://127.0.0.1:$native/v1" "k"
[ "$(jq -c . "$routesdir/other.json")" = '{"other":{"url":"http://x/v1","flatten":false}}' ] \
    || bad "coder-render-codex changed another renderer's route file: $(cat "$routesdir/other.json")"
rm -f "$routesdir/other.json"

# --- nothing configured still renders the fixed overrides, and warns
run "" ""
[ $? -eq 0 ] || bad "an empty CODER_LLM_NAMES made the renderer fail"
need "-c approval_policy=\"never\"" "empty CODER_LLM_NAMES"
grep -q '^-c model' "$args" && bad "model overrides rendered from an empty list"
warned "CODER_LLM_NAMES is empty"

launcher_case

finish "codex render"
