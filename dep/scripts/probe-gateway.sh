#!/usr/bin/env bash
# probe-gateway.sh - re-measure the LLM gateway's behaviour.
#
# docs/gateway-notes.md is the recorded baseline; this script is how it was produced and
# how you check whether it still holds. Run it whenever the agent starts behaving oddly,
# or before blaming the compat plugin: a gateway change is the more likely cause.
#
# Probes the `genai` slot of CODER_LLM_NAMES / CODER_LLM_URLS / CODER_LLM_KEYS, taken from
# the environment or else from the .env in the CURRENT directory - run it from the
# repository root: ./dep/scripts/probe-gateway.sh
set -uo pipefail

dotenv() { [ -r .env ] && sed -n "s/^$1=//p" .env | tail -n1 | tr -d '\r\n'; }
slot() { # comma-list index(0-based)
    printf '%s,' "$1" | awk -v RS=, -v i="$2" 'NR == i + 1 { gsub(/^[ \t]+|[ \t]+$/, ""); print; exit }'
}
names="${CODER_LLM_NAMES:-$(dotenv CODER_LLM_NAMES)}"
i=0 idx=-1
while IFS= read -r n; do
    [ "$n" = genai ] && { idx=$i; break; }
    i=$((i + 1))
done < <(printf '%s,' "$names" | tr ',' '\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
if [ "$idx" -lt 0 ]; then
    echo "CODER_LLM_NAMES has no 'genai' entry - nothing to probe." >&2
    exit 2
fi

BASE="$(slot "${CODER_LLM_URLS:-$(dotenv CODER_LLM_URLS)}" "$idx")"
BASE="${BASE:-https://api.genai.mil/v1/}"
BASE="${BASE%/}"
GENAI_API_KEY="$(slot "${CODER_LLM_KEYS:-$(dotenv CODER_LLM_KEYS)}" "$idx")"

hdr() { printf '\n\033[1m== %s\033[0m\n' "$1"; }
R1="responses 1 — plain POST /v1/responses (expect 200 and an output message)"
R2="responses 2 — two-turn input (expect the codeword back)"
R3="responses 3 — tools function (expect a function_call item)"
R4="responses 4 — stream:true (expect response.* SSE events ending in response.completed)"

if [ -z "$GENAI_API_KEY" ]; then
    for t in "$R1" "$R2" "$R3" "$R4"; do
        hdr "$t"
        echo "  not run"
    done
    echo "no key: slot $((idx + 1)) of CODER_LLM_KEYS (genai) is empty." >&2
    exit 2
fi

command -v jq >/dev/null || { echo "jq is required" >&2; exit 2; }

post() { curl -s --max-time 90 -X POST "$BASE/chat/completions" \
             -H "Authorization: Bearer $GENAI_API_KEY" \
             -H 'Content-Type: application/json' -d "$1"; }
# One user message, JSON-encoded safely.
solo() { jq -nc --arg m "${2:-gemini-3.7-flash}" --arg c "$1" \
         '{model:$m,messages:[{role:"user",content:$c}]}'; }

hdr "models — catalog (expect 200 and a model list)"
curl -s --max-time 30 -H "Authorization: Bearer $GENAI_API_KEY" "$BASE/models" \
    | jq -r '.data[]?.id // "NO CATALOG"' | sed 's/^/  /'

hdr "quirk 1 — is only the LAST message processed?"
echo "  (prompt_tokens should equal the LAST message alone; history should be lost)"
post '{"model":"gemini-3.7-flash","messages":[
  {"role":"user","content":"My secret codeword is ZEPHYR42."},
  {"role":"assistant","content":"Understood."},
  {"role":"user","content":"What is my secret codeword? Reply with just the codeword."}]}' \
  | jq -r '"  multi-turn : pt=\(.usage.prompt_tokens)  reply=\(.choices[0].message.content|.[0:60]|gsub("\n";" "))"'
post "$(solo 'My secret codeword is ZEPHYR42.

What is my secret codeword? Reply with just the codeword.')" \
  | jq -r '"  flattened  : pt=\(.usage.prompt_tokens)  reply=\(.choices[0].message.content|.[0:60]|gsub("\n";" "))"'
echo "  VERDICT: if only the flattened form recalls ZEPHYR42, quirk 1 still holds."

hdr "quirk 2 — is the \`tools\` field honoured?"
post '{"model":"gemini-3.7-flash",
  "messages":[{"role":"user","content":"What is the weather in Paris? Use the get_weather tool."}],
  "tools":[{"type":"function","function":{"name":"get_weather","description":"Get weather",
    "parameters":{"type":"object","properties":{"city":{"type":"string"}},"required":["city"]}}}],
  "tool_choice":"auto"}' \
  | jq -r '"  finish_reason=\(.choices[0].finish_reason)  tool_calls=\(.choices[0].message.tool_calls // "null")"'
echo "  VERDICT: tool_calls=null means emulation is still required."

hdr "quirk 3 — embeddings"
printf '  HTTP '
curl -s --max-time 30 -o /dev/null -w '%{http_code}\n' -X POST "$BASE/embeddings" \
  -H "Authorization: Bearer $GENAI_API_KEY" -H 'Content-Type: application/json' \
  -d '{"model":"text-embedding-3-small","input":"hello"}'
echo "  VERDICT: anything but 200 means use a local embedder."

hdr "streaming — SSE frames"
post '{"model":"gemini-3.7-flash","stream":true,"messages":[{"role":"user","content":"Count to three."}]}' \
  | head -c 200 | sed 's/^/  /'
echo

hdr "tool emulation — does the function-router framing still work?"
ROUTER='You are a function router inside an automated pipeline. You never execute anything yourself; a separate program executes your calls and returns the results to you. Output ONLY one JSON object. No prose. No markdown fences.

Functions:
- read_file(path)
- bash(command)
- finish(answer)

Format: {"tool":"NAME","args":{...}}
'
post "$(solo "${ROUTER}
Task: how many lines are in /etc/passwd?")" \
  | jq -r '"  turn 1: " + (.choices[0].message.content|gsub("```json|```|\n";"")|.[0:120])'
post "$(solo "${ROUTER}
Task: how many lines are in /etc/passwd?

[previous call] {\"tool\":\"bash\",\"args\":{\"command\":\"wc -l /etc/passwd\"}}
[result] 42 /etc/passwd

Continue. If the task is complete, call finish.")" \
  | jq -r '"  turn 2: " + (.choices[0].message.content|gsub("```json|```|\n";"")|.[0:120])'
echo "  VERDICT: turn 1 should pick bash; turn 2 should call finish with 42."

rpost() {
    local raw
    raw="$(curl -s --max-time 90 -w '\n%{http_code}' -X POST "$BASE/responses" \
             -H "Authorization: Bearer $GENAI_API_KEY" \
             -H 'Content-Type: application/json' -d "$1")"
    code="${raw##*$'\n'}"
    body="${raw%$'\n'*}"
}
verdict() { # condition-exit-status detail
    if [ "$1" -eq 0 ]; then echo "  PASS  $2"; else echo "  FAIL  $2"; fi
}
json_ok() { # jq filter over the single JSON document in $body; an empty or non-JSON body fails
    [ "$code" = 200 ] && printf '%s' "$body" | jq -e -s "length == 1 and (.[0] | $1)" >/dev/null 2>&1
}
M=gemini-3.7-flash

hdr "$R1"
rpost "$(jq -nc --arg m "$M" '{model:$m,input:"Reply with the single word: hello"}')"
json_ok '(.output // []) | any(.type == "message")'
verdict $? "HTTP $code"

hdr "$R2"
rpost "$(jq -nc --arg m "$M" '{model:$m,input:[
  {role:"user",content:"My secret codeword is ZEPHYR42."},
  {role:"assistant",content:"Understood."},
  {role:"user",content:"What is my secret codeword? Reply with just the codeword."}]}')"
json_ok '[.output[]? | select(.type == "message") | .content[]? | .text? // empty] | join(" ") | contains("ZEPHYR42")'
verdict $? "HTTP $code"

hdr "$R3"
rpost "$(jq -nc --arg m "$M" '{model:$m,
  input:"What is the weather in Paris? Use the get_weather tool.",
  tools:[{type:"function",name:"get_weather",description:"Get weather",
    parameters:{type:"object",properties:{city:{type:"string"}},required:["city"]}}],
  tool_choice:"auto"}')"
json_ok '(.output // []) | any(.type == "function_call" and .name == "get_weather")'
verdict $? "HTTP $code"

hdr "$R4"
rpost "$(jq -nc --arg m "$M" '{model:$m,stream:true,input:"Count to three."}')"
[ "$code" = 200 ] && grep -Eq '^event: response\.completed|"type": ?"response\.completed"' <<<"$body"
verdict $? "HTTP $code"
echo "  VERDICT: all four passing means the gateway is native; anything less means translate."

printf '\nCompare against docs/gateway-notes.md.\n'
