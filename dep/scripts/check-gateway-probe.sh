#!/bin/bash
# Regression check for dep/scripts/probe-gateway.sh, the Responses API cases.
#
# Offline: a stub curl on PATH answers for the gateway, so no key and no network
# are needed. Pinned: with an empty key the case headers still print and nothing
# touches the network; each case judges only its own reply; each request carries
# the field that case exists to exercise; and an unreachable gateway, an error
# page, an empty output list, an empty 200 body or a good body under a non-200
# status gives four FAILs, not a crash.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
probe="$repo/dep/scripts/probe-gateway.sh"
fails=0
bad() { echo "  $*" >&2; fails=$((fails+1)); }

command -v jq >/dev/null || { echo "jq is required" >&2; exit 2; }
[ -r "$probe" ] || { echo "dep/scripts/probe-gateway.sh is missing" >&2; exit 2; }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin" "$work/cwd"

cat >"$work/bin/curl" <<'STUB'
#!/usr/bin/env bash
url='' body='' fmt='' discard=0
while [ $# -gt 0 ]; do
    case "$1" in
        -d) body="$2"; shift ;;
        -w) fmt="$2"; shift ;;
        -o) [ "$2" = /dev/null ] && discard=1; shift ;;
        -H|-X|--max-time) shift ;;
        http*) url="$1" ;;
    esac
    shift
done
printf '%s\t%s\n' "$url" "$body" >>"$STUB_LOG"

if [ "$STUB_MODE" = unreachable ]; then
    [ -z "$fmt" ] || printf "${fmt//%\{http_code\}/000}"
    exit 7
fi

code=200 reply='{}'
case "$url" in
    */responses)
        case "$STUB_MODE" in
            down) code=404; reply='{"error":{"message":"not found"}}' ;;
            html) code=502; reply='<html><body>Bad Gateway</body></html>' ;;
            nooutput) reply='{"object":"response","output":[]}' ;;
            blank) reply='' ;;
            *)
                if [[ "$body" == *'"stream":true'* && "$STUB_MODE" == incomplete ]]; then
                    reply=$'event: response.created\ndata: {"type":"response.created"}\n\nevent: response.output_text.delta\ndata: {"type":"response.output_text.delta","delta":"1"}\n'
                elif [[ "$body" == *'"stream":true'* && "$STUB_MODE" == chatstream ]]; then
                    reply=$'data: {"object":"chat.completion.chunk","choices":[{"delta":{"content":"1"}}]}\n\ndata: [DONE]\n'
                elif [[ "$body" == *'"stream":true'* ]]; then
                    reply=$'event: response.created\ndata: {"type":"response.created"}\n\nevent: response.output_text.delta\ndata: {"type":"response.output_text.delta","delta":"1"}\n\nevent: response.completed\ndata: {"type":"response.completed"}\n'
                elif [[ "$body" == *get_weather* && "$STUB_MODE" != notools ]]; then
                    reply='{"object":"response","output":[{"type":"function_call","name":"get_weather","arguments":"{\"city\":\"Paris\"}","call_id":"c1"}]}'
                elif [[ "$body" == *get_weather* ]]; then
                    reply='{"object":"response","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"It is sunny."}]}]}'
                elif [[ "$body" == *ZEPHYR42* && "$STUB_MODE" == amnesia ]]; then
                    reply='{"object":"response","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"I do not know your codeword."}]}]}'
                elif [[ "$body" == *ZEPHYR42* ]]; then
                    reply='{"object":"response","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"ZEPHYR42"}]}]}'
                else
                    reply='{"object":"response","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"hello"}]}]}'
                fi ;;
        esac
        [ "$STUB_MODE" != rejected ] || code=500 ;;
esac

[ "$discard" = 1 ] || printf '%s' "$reply"
[ -z "$fmt" ] || printf "${fmt//%\{http_code\}/$code}"
exit 0
STUB
chmod +x "$work/bin/curl"

run() { # key mode -> $out, $err, $rc
    : >"$work/log"
    rc=0
    (cd "$work/cwd" && PATH="$work/bin:$PATH" STUB_LOG="$work/log" STUB_MODE="$2" \
        CODER_LLM_NAMES=genai CODER_LLM_URLS=http://stub.invalid/v1/ CODER_LLM_KEYS="$1" \
        bash "$probe") >"$work/out" 2>"$work/err" || rc=$?
    out="$(cat "$work/out")"
    err="$(cat "$work/err")"
}

headers=('responses 1 — plain' 'responses 2 — two-turn' 'responses 3 — tools' 'responses 4 — stream')

run '' ok
[ "$rc" -ne 0 ] || bad "empty key: exit code was 0, expected nonzero"
grep -qF 'no key' <<<"$err" || bad "empty key: stderr does not say \"no key\": $err"
for h in "${headers[@]}"; do
    grep -qF "$h" <<<"$out" || bad "empty key: header \"$h\" missing from output"
done
[ ! -s "$work/log" ] || bad "empty key: the probe called curl"

run test-key ok
[ "$rc" -eq 0 ] || bad "ok gateway: exit code $rc, expected 0: $err"
for h in "${headers[@]}"; do
    n="$(awk -v h="$h" 'index($0, h) { f = 1; next } /^$/ { f = 0 } f && /PASS|FAIL/ { print; exit }' <<<"$out")"
    grep -q PASS <<<"$n" || bad "ok gateway: case \"$h\" did not print PASS (got: ${n:-nothing})"
done
for h in 'models' 'quirk 1' 'quirk 2' 'quirk 3' 'streaming' 'tool emulation'; do
    grep -qF "== $h" <<<"$out" || bad "ok gateway: existing section \"$h\" no longer prints"
done

rbody() { awk -F'\t' '$1 ~ /\/responses$/ { print $2 }' "$work/log"; }
[ "$(rbody | wc -l | tr -d ' ')" = 4 ] || bad "expected four POSTs to /responses, saw $(rbody | wc -l | tr -d ' ')"
grep -q 'http://stub.invalid/v1/responses' "$work/log" || bad "the probe did not POST to <base>/responses with the trailing slash trimmed"
rbody | jq -e -s 'any(.[]; (.input|type) == "string" or (.input|type) == "array")' >/dev/null \
    || bad "no request carries an input field"
rbody | jq -e -s 'any(.[]; (.input|type) == "array" and (.input|length) >= 3 and (tostring|test("ZEPHYR42")))' >/dev/null \
    || bad "two-turn case does not send a multi-item input array carrying the codeword"
rbody | jq -e -s 'any(.[]; .tools[0].type == "function" and .tools[0].name == "get_weather")' >/dev/null \
    || bad "tools case does not send a flat Responses function tool"
rbody | jq -e -s 'any(.[]; .stream == true)' >/dev/null \
    || bad "stream case does not send stream:true"
if grep -qF test-key <<<"$out$err"; then bad "ok gateway: the key was printed"; fi

run test-key notools
n="$(awk '/responses 3 — tools/ { f = 1; next } /^$/ { f = 0 } f && /PASS|FAIL/ { print; exit }' <<<"$out")"
grep -q FAIL <<<"$n" || bad "no function_call: tools case did not print FAIL (got: ${n:-nothing})"
for h in 'responses 1 — plain' 'responses 2 — two-turn' 'responses 4 — stream'; do
    n="$(awk -v h="$h" 'index($0, h) { f = 1; next } /^$/ { f = 0 } f && /PASS|FAIL/ { print; exit }' <<<"$out")"
    grep -q PASS <<<"$n" || bad "no function_call: case \"$h\" should still PASS (got: ${n:-nothing})"
done

run test-key down
[ "$(grep -c FAIL <<<"$(sed -n '/responses 1/,$p' <<<"$out")")" -ge 4 ] || bad "404 gateway: expected four FAIL lines"

outcome() { awk -v h="$1" 'index($0, h) { f = 1; next } /^$/ { f = 0 } f && /PASS|FAIL/ { print $1; exit }' <<<"$out"; }
expect() { # label, then PASS or FAIL for each case in header order
    local label="$1" i=0 want got
    shift
    for want in "$@"; do
        got="$(outcome "${headers[$i]}")"
        [ "$got" = "$want" ] || bad "$label: case \"${headers[$i]}\" printed ${got:-nothing}, expected $want"
        i=$((i + 1))
    done
}

run test-key amnesia
expect "history dropped" PASS FAIL PASS PASS

run test-key chatstream
expect "chat-style stream" PASS PASS PASS FAIL

run test-key incomplete
expect "stream without response.completed" PASS PASS PASS FAIL

for mode in unreachable html nooutput blank rejected; do
    run test-key "$mode"
    [ "$rc" -eq 0 ] || bad "$mode gateway: exit code $rc, expected 0: $err"
    expect "$mode gateway" FAIL FAIL FAIL FAIL
    grep -qF 'VERDICT: all four passing' <<<"$out" || bad "$mode gateway: the probe stopped before its verdict"
done

if [ "$fails" -gt 0 ]; then
    echo "check-gateway-probe: $fails problem(s)" >&2
    exit 1
fi
echo "check-gateway-probe: ok"
