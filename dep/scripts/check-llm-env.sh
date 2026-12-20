#!/bin/bash
# Sources dep/docker/bin/coder-llm-env against throwaway key and route
# directories, with stub curl, setsid and shim on PATH so nothing touches the
# network. Runs on the host (bash 3.2 included); needs jq.
set -uo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
lib="$repo/dep/docker/bin/coder-llm-env"
fails=0
bad() { echo "  $*" >&2; fails=$((fails+1)); }

command -v jq >/dev/null || { echo "check-llm-env: needs jq" >&2; exit 1; }
[ -f "$lib" ] || { echo "check-llm-env: $lib is missing" >&2; exit 1; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
stubs="$tmp/stubs"
mkdir -p "$stubs"

# curl reports healthy once the stub shim has run; argv is recorded so the
# check can prove no key ever rides on a command line.
cat > "$stubs/curl" <<'STUB'
#!/bin/bash
echo "curl $*" >> "$CHECK_STATE/argv.log"
if [ -e "$CHECK_STATE/healthy-from-probe" ]; then
    echo probe >> "$CHECK_STATE/probes"
    [ "$(wc -l < "$CHECK_STATE/probes" | tr -d ' ')" -ge "$(cat "$CHECK_STATE/healthy-from-probe")" ]
    exit
fi
[ -e "$CHECK_STATE/up" ]
STUB
cat > "$stubs/setsid" <<'STUB'
#!/bin/bash
echo "setsid $*" >> "$CHECK_STATE/argv.log"
[ "$1" = -f ] && shift
"$@" &
STUB
cat > "$stubs/coder-genai-compat" <<'STUB'
#!/bin/bash
echo started >> "$CHECK_STATE/starts"
echo "NODE_USE_ENV_PROXY=${NODE_USE_ENV_PROXY-unset}" > "$CHECK_STATE/shim-env"
echo shim-stdout-banner
echo shim-stderr-banner >&2
[ -e "$CHECK_STATE/never-up" ] || : > "$CHECK_STATE/up"
STUB
chmod +x "$stubs"/*

n=0
fresh() {
    n=$((n+1))
    state="$tmp/s$n"
    mkdir -p "$state/keys" "$state/routes"
    : > "$state/argv.log"
}

runenv() {
    env -i PATH="$stubs:$PATH" HOME="$tmp" \
        CHECK_STATE="$state" \
        CODER_LLM_KEY_DIR="$state/keys" \
        CODER_GENAI_COMPAT_ROUTES_DIR="$state/routes" \
        CODER_GENAI_COMPAT_PORT=1 \
        CODER_GENAI_COMPAT_LOG="$state/shim.log" \
        "$@" bash -c ". '$lib'; $scenario_prelude; $SCENARIO" 2>"$state/stderr"
}

scenario_prelude="keys() { env | grep '^CODER_LLM_KEY_' | grep -v '^CODER_LLM_KEY_DIR='; }"
starts() { [ -f "$state/starts" ] && wc -l < "$state/starts" | tr -d ' ' || echo 0; }

fresh
printf 'alpha-secret\n' > "$state/keys/genai.key"
printf 'beta-secret' > "$state/keys/my-slot.key"
printf 'ignored' > "$state/keys/notakey.txt"
printf 'ignored' > "$state/keys/notakey"
SCENARIO='coder_llm_env; keys | sort'
out="$(runenv)"
[ "$(printf '%s\n' "$out" | sed -n 1p)" = "CODER_LLM_KEY_GENAI=alpha-secret" ] \
    || bad "keys: genai.key did not export CODER_LLM_KEY_GENAI without its newline: $out"
[ "$(printf '%s\n' "$out" | sed -n 2p)" = "CODER_LLM_KEY_MY_SLOT=beta-secret" ] \
    || bad "keys: my-slot.key did not export CODER_LLM_KEY_MY_SLOT: $out"
[ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" = 2 ] \
    || bad "keys: a file that is not <slot>.key was exported: $out"

fresh
SCENARIO='coder_llm_env; keys | wc -l | tr -d " "'
[ "$(runenv)" = 0 ] || bad "keys: an empty key directory exported something"

fresh
rm -rf "$state/keys"
SCENARIO='coder_llm_env; echo ok'
[ "$(runenv)" = ok ] || bad "keys: a missing key directory stopped coder_llm_env"

fresh
printf 'gamma-secret' > "$state/keys/other.key"
SCENARIO='coder_llm_env; keys'
out="$(env -i PATH="$stubs:$PATH" CHECK_STATE="$state" CODER_LLM_KEY_DIR="$state/keys" \
    CODER_GENAI_COMPAT_ROUTES_DIR="$state/routes" CODER_GENAI_COMPAT_PORT=1 \
    bash -c ". '$lib'; $scenario_prelude; $SCENARIO" 2>&1)"
[ "$out" = "CODER_LLM_KEY_OTHER=gamma-secret" ] || bad "keys: CODER_LLM_KEY_DIR was not honoured: $out"

fresh
SCENARIO='coder_llm_env; echo "[${NO_PROXY-unset}][${no_proxy-unset}]"'
[ "$(runenv)" = "[unset][unset]" ] || bad "proxy: NO_PROXY changed with no proxy set: $(runenv)"
[ "$(runenv NO_PROXY=corp.example)" = "[corp.example][unset]" ] \
    || bad "proxy: an existing NO_PROXY changed with no proxy set: $(runenv NO_PROXY=corp.example)"

for v in HTTP_PROXY HTTPS_PROXY http_proxy https_proxy; do
    fresh
    SCENARIO='coder_llm_env; echo "[$NO_PROXY][$no_proxy]"'
    got="$(runenv "$v=http://proxy.example:8080")"
    [ "$got" = "[localhost,127.0.0.1][localhost,127.0.0.1]" ] \
        || bad "proxy: $v did not give NO_PROXY=localhost,127.0.0.1: $got"
done

fresh
got="$(runenv HTTPS_PROXY=http://proxy.example:8080 NO_PROXY=corp.example)"
[ "$got" = "[corp.example,localhost,127.0.0.1][corp.example,localhost,127.0.0.1]" ] \
    || bad "proxy: NO_PROXY did not keep its existing entries first: $got"
got="$(runenv HTTPS_PROXY=http://proxy.example:8080 no_proxy=lower.example)"
[ "$got" = "[lower.example,localhost,127.0.0.1][lower.example,localhost,127.0.0.1]" ] \
    || bad "proxy: a lowercase-only no_proxy was not the base: $got"

fresh
SCENARIO='coder_llm_env; coder_llm_env'
runenv
[ "$(starts)" = 0 ] || bad "shim: started with no route files ($(starts))"

fresh
echo '{}' > "$state/routes/codex.json"
echo '{not json' > "$state/routes/other.json"
runenv
[ "$(starts)" = 0 ] || bad "shim: started for route files with no entries ($(starts))"

fresh
echo '{"genai":{"url":"http://x/v1","flatten":true}}' > "$state/routes/codex.json"
SCENARIO='coder_llm_env; coder_llm_env'
runenv
[ "$(starts)" = 1 ] || bad "shim: expected one start across two calls, got $(starts)"
grep -q 'setsid.*coder-genai-compat\|^setsid' "$state/argv.log" || bad "shim: not started through setsid"

fresh
echo '{"genai":{"url":"http://x/v1"}}' > "$state/routes/codex.json"
: > "$state/up"
SCENARIO='coder_llm_env'
runenv
[ "$(starts)" = 0 ] || bad "shim: restarted while already healthy ($(starts))"

fresh
echo '{not json' > "$state/routes/other.json"
echo '{"genai":{"url":"http://x/v1"}}' > "$state/routes/zz.json"
SCENARIO='coder_llm_env'
runenv
[ "$(starts)" = 1 ] || bad "shim: a corrupt route file stopped the start ($(starts))"

fresh
echo '{"genai":{"url":"http://x/v1"}}' > "$state/routes/codex.json"
: > "$state/never-up"
SCENARIO='coder_llm_env; echo "rc=$?"'
out="$(runenv)"
[ "$out" = "rc=0" ] || bad "shim: an unreachable shim failed coder_llm_env: $out"
grep -q "did not start" "$state/stderr" && grep -q "$state/shim.log" "$state/stderr" \
    || bad "shim: no warning naming the log when the shim never came up: $(cat "$state/stderr")"

# The first launch must wait for a slow shim, or the agent spends its retry
# budget on ECONNREFUSED.
fresh
echo '{"genai":{"url":"http://x/v1"}}' > "$state/routes/codex.json"
echo 5 > "$state/healthy-from-probe"
SCENARIO='coder_llm_env'
runenv
if grep -q "did not start" "$state/stderr"; then
    bad "shim: gave up before a shim that answers its fifth health probe: $(cat "$state/stderr")"
fi

# Without -f, setsid execs in place and the launcher waits on the shim forever.
fresh
echo '{"genai":{"url":"http://x/v1"}}' > "$state/routes/codex.json"
SCENARIO='coder_llm_env'
out="$(runenv)"
grep -qx 'setsid -f coder-genai-compat' "$state/argv.log" \
    || bad "shim: not detached with setsid -f: $(cat "$state/argv.log")"
[ "$(cat "$state/shim-env" 2>/dev/null)" = "NODE_USE_ENV_PROXY=1" ] \
    || bad "shim: started without NODE_USE_ENV_PROXY=1, so remote slots skip the proxy: $(cat "$state/shim-env" 2>/dev/null)"

# A shim writing to the launcher's stdout would hold a $(codex exec ...) capture open.
case "$out$(cat "$state/stderr")" in
    *shim-*-banner*) bad "shim: its output reached the launcher instead of the log: $out $(cat "$state/stderr")" ;;
esac
grep -q shim-stdout-banner "$state/shim.log" && grep -q shim-stderr-banner "$state/shim.log" \
    || bad "shim: stdout and stderr were not appended to CODER_GENAI_COMPAT_LOG: $(cat "$state/shim.log" 2>/dev/null)"

# Launchers may run under set -euo pipefail; a corrupt last route file must not
# turn the pipeline in coder_llm_routed false.
fresh
rm -rf "$state/keys"
echo '{"genai":{"url":"http://x/v1"}}' > "$state/routes/codex.json"
echo '{not json' > "$state/routes/zz.json"
SCENARIO='set -euo pipefail; coder_llm_env; echo reached'
[ "$(runenv)" = reached ] || bad "strict: coder_llm_env stopped a set -euo pipefail launcher: $(cat "$state/stderr")"
[ "$(starts)" = 1 ] || bad "strict: under pipefail a corrupt last route file stopped the start ($(starts))"

fresh
printf 'argv-canary-key' > "$state/keys/genai.key"
echo '{"genai":{"url":"http://x/v1"}}' > "$state/routes/codex.json"
SCENARIO='coder_llm_env'
runenv
if grep -rq 'argv-canary-key' "$state/argv.log"; then bad "keys: a key value reached a command line"; fi
if grep -v '^ *#' "$lib" | grep -q '/etc/environment'; then bad "keys: coder-llm-env writes to /etc/environment"; fi

if [ "$fails" -gt 0 ]; then echo "$fails failure(s)" >&2; exit 1; fi
echo "launcher llm env: ok"
