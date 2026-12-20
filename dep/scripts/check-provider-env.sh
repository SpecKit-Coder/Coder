#!/bin/bash
# Regression check for the bug this file exists because of, as an earlier agent
# of this image logged it:
#
#     level=ERROR message="stream error" providerID=genai modelID=gemini-3.5-flash
#       error.error="TypeError [ERR_INVALID_URL]: \"/chat/completions\" cannot be
#       parsed as a URL."
#
# The container HAD GENAI_BASE_URL and GENAI_API_KEY - .env set them, and both
# `docker compose up` and `coder start` pass every name in $script:PassThroughVars
# to `docker run --env`. The SSH SESSION did not. sshd builds a session's
# environment from PAM, /etc/environment and the shell startup files; it does not
# inherit the container's init environment, which is the same rule
# dep/docker/environment and profile.d/10-coder.sh are both written around. The
# entrypoint copied CODER_WORKDIR and CODER_POSH_THEME across that boundary and
# nothing else, so every {env:...} placeholder in the rendered opencode.json
# resolved to an empty string in the one session type anybody actually uses, and
# @ai-sdk/openai-compatible built its request URL out of "" + "/chat/completions".
#
# It fails silently in both directions, which is why it is asserted here: the
# wrapper goes through `docker exec`, which DOES inherit the container
# environment, so the provider works from the wrapper and dies over ssh.
#
# Providers now come from three fixed list variables (CODER_LLM_NAMES / _URLS /
# _KEYS) rendered by coder-render-codex, so the same rule applies to a much
# shorter list. Three layers:
#
#   contract  - every variable that can reach a container reaches a SESSION too
#               (bar the documented exemptions), docker-compose passes it, no
#               provider template sets a URL, key or secret of its own, and the
#               key list stays out of /etc/environment.
#
#   behaviour - coder-persist-env run for real against a throwaway environment
#               file: sets, updates without duplicating, removes a name whose
#               value went away, refuses a value it cannot quote, and never
#               damages a line it was not asked about.
#
#   doctor    - coder-doctor probes each rendered provider instead of trusting
#               the render ("config rendered (providers: genai, ...)  ok" once
#               sat beside an agent that could not build a URL).
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
entry="$repo/dep/docker/entrypoint.sh"
persist="$repo/dep/docker/bin/coder-persist-env"
doctor="$repo/dep/docker/bin/coder-doctor"
compose="$repo/docker-compose.yml"
module="$repo/dep/windows/posh-codeWrapper/posh-codeWrapper.psm1"
fails=0
bad() { echo "  $*" >&2; fails=$((fails+1)); }

# ------------------------------------------------------------------ contract ---
if [ ! -x "$persist" ]; then
    bad "dep/docker/bin/coder-persist-env is missing or not executable"
    echo "$fails failure(s)" >&2
    exit 1
fi

# The list the entrypoint hands to coder-persist-env. Read out of the file
# rather than duplicated here: the point of the check is that THAT list is
# complete, so it has to be the list under test.
persisted=()
while IFS= read -r line; do persisted+=("$line"); done < <(
    sed -n '/^CODER_SESSION_VARS=(/,/^)/p' "$entry" \
        | sed '1d;$d' | tr -s ' \t' '\n' | grep -E '^[A-Z][A-Z0-9_]*$' || true
)
[ "${#persisted[@]}" -gt 0 ] \
    || bad "no CODER_SESSION_VARS=( ... ) list in entrypoint.sh - nothing is persisted"

grep -q 'coder-persist-env "\${CODER_SESSION_VARS\[@\]}"' "$entry" \
    || bad "entrypoint.sh no longer hands CODER_SESSION_VARS to coder-persist-env"

has() { local n="$1" x; for x in "${persisted[@]:-}"; do [ "$x" = "$n" ] && return 0; done; return 1; }

# 1. Templates (shared by every harness renderer) carry models and quirks only. URL and key come from the slot
#    lists, and the renderer writes apiBase/apiKey itself; a template that sets
#    its own, or reaches for a secret, needs that value plumbed through compose,
#    three wrappers and the entrypoint - the per-provider sprawl the lists
#    replaced.
providers="$repo/dep/docker/llm/providers"
[ -d "$providers" ] || bad "dep/docker/llm/providers is missing - it holds the shared provider templates"
for p in "$providers"/*.json; do
    [ -r "$p" ] || continue
    grep -qE '"(apiBase|apiKey)"|\$\{\{' "$p" \
        && bad "$(basename "$p") sets apiBase, apiKey or a \${{ }} secret - provider settings belong in CODER_LLM_NAMES/URLS/KEYS"
    case "$p" in */providers/*)
        jq -e 'type == "object" and ((.models // {}) | type == "object" and all(.[]; type == "object"))' "$p" >/dev/null 2>&1 \
            || bad "providers/$(basename "$p") is not an object whose models map ids to model blocks - the renderers would ignore it"
        jq -e '(keys - ["_comment", "compat", "default", "requiresKey", "responses", "models"]) == []' "$p" >/dev/null 2>&1 \
            || bad "providers/$(basename "$p") has a key outside the shared shape (compat, default, requiresKey, responses, models) - every renderer ignores it"
        jq -e '(.requiresKey | type) == "boolean"' "$p" >/dev/null 2>&1 \
            || bad "providers/$(basename "$p") has no boolean requiresKey - every template shares one shape"
        jq -e '(.compat == null and .responses == null) or (.compat != null and (.responses == "native" or .responses == "translate"))' "$p" >/dev/null 2>&1 \
            || bad "providers/$(basename "$p"): responses must be native or translate on a compat slot, and absent on any other"
        jq -e 'all((.models // {})[]; (keys - ["contextLength", "maxTokens"]) == [])' "$p" >/dev/null 2>&1 \
            || bad "providers/$(basename "$p"): a model block holds only contextLength and maxTokens" ;;
    esac
done

# 2. Everything the wrapper can create a container WITH. Exempt:
#    CODER_POSH_THEME - the entrypoint persists it in its own block, because an
#                       empty value there means "keep the image default".
#    CODER_LLM_KEYS   - reaches the agents through the key files the renderers
#                       write and coder-llm-env exports, so no session needs
#                       the secrets.
passthrough=()
while IFS= read -r line; do passthrough+=("$line"); done < <(
    sed -n '/^\$script:PassThroughVars = @(/,/^)/p' "$module" \
        | grep -oE "'[A-Z][A-Z0-9_]*'" | tr -d "'" | sort -u
)
[ "${#passthrough[@]}" -gt 0 ] || bad "could not read \$script:PassThroughVars from the module"
for v in "${passthrough[@]:-}"; do
    grep -q "^      $v:" "$compose" \
        || bad "docker-compose.yml does not pass $v through to the container"
    case "$v" in CODER_POSH_THEME|CODER_LLM_KEYS) continue ;; esac
    has "$v" || bad "\$PassThroughVars has $v, but the entrypoint does not persist it - it would reach the container and not the session"
done

# 3. The key list must NOT be persisted: /etc/environment is world-readable.
has CODER_LLM_KEYS && bad "the entrypoint persists CODER_LLM_KEYS into /etc/environment - every key becomes world-readable"
renderers="$(grep -oE 'coder-render-[a-z]+' "$entry" | sort -u | tr '\n' ' ')"
[ "$renderers" = "coder-render-codex " ] \
    || bad "entrypoint.sh runs the renderers '${renderers% }', expected exactly coder-render-codex - nothing else renders the providers"

# ----------------------------------------------------------------- behaviour ---
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
envfile="$tmp/environment"
run() { CODER_ENV_FILE="$envfile" "$persist" "$@" >/dev/null; }
line() { grep -c "^$1=" "$envfile" 2>/dev/null || true; }

printf 'PATH="/usr/local/bin:/usr/bin"\nCODER_POSH_THEME="powerline"\n' > "$envfile"

# set
GENAI_BASE_URL="https://api.example.mil/v1/" run GENAI_BASE_URL
grep -q '^GENAI_BASE_URL="https://api.example.mil/v1/"$' "$envfile" \
    || bad "a set variable was not written: $(grep GENAI_BASE_URL "$envfile" || echo '<absent>')"

# update, twice - the second run must not leave two lines behind
GENAI_BASE_URL="https://second.example.mil/v1/" run GENAI_BASE_URL
GENAI_BASE_URL="https://second.example.mil/v1/" run GENAI_BASE_URL
[ "$(line GENAI_BASE_URL)" = "1" ] \
    || bad "re-running duplicated the line ($(line GENAI_BASE_URL) copies) - pam_env would keep the stale one"
grep -q '^GENAI_BASE_URL="https://second.example.mil/v1/"$' "$envfile" \
    || bad "a changed value did not replace the old one"

# removed from .env, container restarted: the stale value must NOT survive, or
# the next boot silently keeps pointing at a gateway the user deleted.
GENAI_BASE_URL="" run GENAI_BASE_URL
[ "$(line GENAI_BASE_URL)" = "0" ] || bad "an emptied variable was left behind in the file"

# unset entirely (the file is written under `set -u`)
unset GENAI_API_KEY 2>/dev/null || true
run GENAI_API_KEY || bad "an unset variable made coder-persist-env fail"
[ "$(line GENAI_API_KEY)" = "0" ] || bad "an unset variable was written out"

# a value that cannot be expressed as one quoted line. /etc/environment has no
# escaping at all, so the only safe move is to refuse it and SAY so - writing it
# would corrupt every later PAM session, not just this variable.
before="$(cat "$envfile")"
if GENAI_API_KEY='has"quote' run GENAI_API_KEY 2>"$tmp/err"; then :; else
    bad "coder-persist-env exited non-zero on an unquotable value - that would abort the boot"
fi
[ "$(cat "$envfile")" = "$before" ] || bad "an unquotable value was written into the environment file"
grep -qi 'GENAI_API_KEY' "$tmp/err" || bad "an unquotable value was skipped SILENTLY"

before="$(cat "$envfile")"
GENAI_API_KEY="$(printf 'two\nlines')" run GENAI_API_KEY 2>/dev/null || true
[ "$(cat "$envfile")" = "$before" ] || bad "a multi-line value was written into the environment file"

# a file whose last line has no trailing newline. sed preserves that, so an
# append lands on the END of the previous setting and takes two lines out at
# once - and /etc/environment is shipped by a COPY, where nothing guarantees it.
printf 'LAST="no-newline"' > "$envfile"
GENAI_BASE_URL="https://third.example.mil/v1/" run GENAI_BASE_URL
grep -q '^LAST="no-newline"$' "$envfile" || bad "an append ate the last line of a file with no trailing newline"
grep -q '^GENAI_BASE_URL="https://third.example.mil/v1/"$' "$envfile" \
    || bad "the appended line was joined onto the previous one"

printf 'PATH="/usr/local/bin:/usr/bin"\nCODER_POSH_THEME="powerline"\n' > "$envfile"
GENAI_BASE_URL="https://second.example.mil/v1/" run GENAI_BASE_URL

# unrelated lines are none of its business
grep -q '^PATH="/usr/local/bin:/usr/bin"$' "$envfile" || bad "PATH was damaged"
grep -q '^CODER_POSH_THEME="powerline"$' "$envfile" || bad "CODER_POSH_THEME was damaged"

# the whole file still parses the way pam_env reads it
while read -r l; do
    [ -n "$l" ] || continue
    case "$l" in \#*) continue ;; esac
    printf '%s' "$l" | grep -qE '^[A-Za-z_][A-Za-z0-9_]*="[^"]*"$' \
        || bad "line is not a NAME=\"value\" pair pam_env can read: $l"
done < "$envfile"

# ------------------------------------------------------------------- doctor ---
grep -q '/models' "$doctor" \
    || bad "coder-doctor does not probe each provider's /models endpoint"
grep -qF 'KEYDIR/$id.key' "$doctor" \
    || bad "coder-doctor does not check each provider's key file"

# ------------------------------------------------------------ route files ---
# The launcher and the doctor read the same route directory the shim does, and
# one corrupt file must cost only its own routes there too. The functions are
# taken from the files they ship in so the check runs the code the image runs.
rt="$(mktemp -d)"
trap 'rm -rf "$rt"' EXIT
. "$repo/dep/docker/bin/coder-llm-env"
routed() { coder_llm_routed "$rt"; }
eval "$(grep -m1 '^routes_json() ' "$doctor")"
ROUTES_DIR="$rt"
echo '{"genai":{"url":"http://x/v1","flatten":true}}' > "$rt/codex.json"
echo '{not json' > "$rt/other.json"
routed || bad "launcher: a corrupt route file beside a good one stopped the launcher from starting the shim"
[ "$(routes_json | jq -r '.genai.url')" = "http://x/v1" ] \
    || bad "coder-doctor: a corrupt route file beside a good one emptied the merged routes: $(routes_json)"
echo '{"genai":{"url":"http://y/v1"},"extra":{"url":"http://z/v1"}}' > "$rt/other.json"
[ "$(routes_json | jq -r '.genai.url + " " + .extra.url')" = "http://x/v1 http://z/v1" ] \
    || bad "coder-doctor does not merge like the shim (earlier file wins a conflicting id): $(routes_json)"
echo '{}' > "$rt/codex.json"
echo '{not json' > "$rt/other.json"
! routed || bad "launcher: route files with no entries started the shim"
rm -f "$rt"/*.json
! routed || bad "launcher: an empty route directory started the shim"
[ "$(routes_json)" = '{}' ] || bad "coder-doctor: an empty route directory did not merge to {}"

if [ "$fails" -gt 0 ]; then echo "$fails failure(s)" >&2; exit 1; fi
echo "provider env propagation: ok (${#persisted[@]} variable(s) persisted)"
