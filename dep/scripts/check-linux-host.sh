#!/usr/bin/env bash
# Checks the Linux host side - dep/linux/bin/coder and install-linux.sh -
# without Docker and without PowerShell. The twin of check-macos-host.sh, and
# like the driver it checks, it also runs on a Mac: test.ps1 runs it wherever
# bash exists.
#
# Four layers, as there:
#
#   contract  - the driver is a PORT of posh-codeWrapper.psm1, so the lists the
#               two must agree on are compared here, exactly as the macOS check
#               compares its twin. A provider added to the psm1 and forgotten
#               here fails this check as well as that one.
#
#   parse     - every script parses under the bash on PATH, and neither shipped
#               script uses a bash-4 construct: the driver is kept 3.2-clean so
#               the two twins stay diffable and this check runs on a Mac.
#
#   functions - the driver is sourced and its pure functions called directly,
#               including the Linux-only ones: engine detection, the host ids
#               passed to the container, the table fallback and the SELinux
#               switch.
#
#   install   - install-linux.sh run for real against a scratch HOME, then the
#               installed links run from a neutral folder and from a fresh
#               interactive bash, which is what a Linux terminal starts.
set -uo pipefail

repo="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
driver="$repo/dep/linux/bin/coder"
installer="$repo/install-linux.sh"
module="$repo/dep/windows/posh-codeWrapper/posh-codeWrapper.psm1"
manifest="$repo/dep/windows/posh-codeWrapper/posh-codeWrapper.psd1"
compose="$repo/docker-compose.yml"
fails=0
checks=0
bad() { echo "  $*" >&2; fails=$((fails + 1)); }
check() { checks=$((checks + 1)); }

# The bash on PATH, by absolute path, because every run below starts from
# `env -i` and NixOS has no /bin/bash to fall back on.
BASH_BIN="$(command -v bash)"
BASE_PATH="/usr/bin:/bin:/usr/sbin:/sbin"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
tmp="$(cd -P "$tmp" && pwd)"

# CRLF copies of the psm1 and psd1 defeat $-anchored seds; see check-macos-host.sh.
if [ -f "$module" ];   then tr -d '\r' < "$module"   > "$tmp/psm1"; module="$tmp/psm1"; fi
if [ -f "$manifest" ]; then tr -d '\r' < "$manifest" > "$tmp/psd1"; manifest="$tmp/psd1"; fi

# Runs a snippet with the driver sourced, in a clean environment. Extra
# arguments are the snippet's $1, $2, ...
drv() { # snippet [args...]
    local snippet="$1"; shift
    env -i HOME="$tmp/fn-home" PATH="$BASE_PATH" \
        "$BASH_BIN" -c 'source "$0" || exit 99; '"$snippet" "$driver" "$@"
}

sorted() { printf '%s\n' "$1" | sed '/^$/d' | LC_ALL=C sort; }

# ----------------------------------------------------------------- contract ---
[ -f "$driver" ]    || { bad "dep/linux/bin/coder is missing"; echo "$fails failure(s)" >&2; exit 1; }
[ -f "$installer" ] || { bad "install-linux.sh is missing"; echo "$fails failure(s)" >&2; exit 1; }

compare_sets() { # label psm1-lines driver-lines
    check
    if [ "$(sorted "$2")" != "$(sorted "$3")" ]; then
        bad "$1 differs between posh-codeWrapper.psm1 and dep/linux/bin/coder:"
        diff <(sorted "$2") <(sorted "$3") | sed -n 's/^</      psm1 only:   /p; s/^>/      driver only: /p' >&2
    fi
}

if [ -f "$module" ]; then
    compare_sets 'PassThroughVars' \
        "$(sed -n '/^\$script:PassThroughVars = @(/,/^)/p' "$module" | sed 's/#.*//' | grep -oE "'[A-Z][A-Z0-9_]*'" | tr -d "'")" \
        "$(drv 'printf "%s\n" "${PASS_THROUGH_VARS[@]}"')"

    compare_sets 'SharedVolumes' \
        "$(sed -n '/^\$script:SharedVolumes = \[ordered\]@{/,/^}/p' "$module" | sed -n "s/^ *'\([^']*\)' *= *'\([^']*\)'.*/\1:\2/p")" \
        "$(drv 'printf "%s\n" "${SHARED_VOLUMES[@]}"')"

    # Compared as written, not sorted, so the lists stay line for line the same.
    check
    want="$(sed -n '/^\$script:AgentMounts = \[ordered\]@{/,/^}/p' "$module" | sed -n "s/^ *'\([^']*\)' *= *'\([^']*\)'.*/\1:\2/p")"
    got="$(drv 'printf "%s\n" "${AGENT_MOUNTS[@]}"')"
    if [ -z "$want" ] || [ "$want" != "$got" ]; then
        bad "AgentMounts differs between posh-codeWrapper.psm1 and dep/linux/bin/coder: psm1 '$(echo $want)', driver '$(echo $got)'"
    fi

    check
    untagged="$(printf '%s\n' "$got" | grep -vE '^[a-z]+:[1-4]:/' || true)"
    if [ -n "$untagged" ]; then
        bad "AGENT_MOUNTS entries must be <folder>:<level>:<path>, these are not: $(echo $untagged)"
    fi

    check
    for entry in 'cdx:1:/home/coder/.codex' 'agents:1:/home/coder/.agents' \
                 'cop:2:/home/coder/.copilot' 'agy:3:/home/coder/.gemini' 'cld:4:/home/coder/.claude'; do
        printf '%s\n' "$got" | grep -qxF -- "$entry" || bad "AGENT_MOUNTS has no '$entry' entry"
    done
    check
    if printf '%s\n' "$got" | grep -q '^cnt:'; then bad "AGENT_MOUNTS still has a cnt entry"; fi
    check
    have="$(drv 'agent_mounts_at 1 | cut -d: -f1')"
    [ "$have" = "$(printf 'cdx\nagents')" ] || bad "level 1 should mount exactly cdx and agents, got: $(echo $have)"

    # The level is the tag, not the position: a list out of order still mounts
    # exactly the entries at or below the harness level.
    check
    want="$(printf '%s\n' "$got" | awk -F: '$2 <= 2')"
    have="$(drv 'agent_mounts_at 2')"
    if [ -z "$want" ] || [ "$want" != "$have" ]; then
        bad "level 2 should mount exactly the level-1 and level-2 AGENT_MOUNTS entries: want '$(echo $want)', got '$(echo $have)'"
    fi
    check
    have="$(drv 'AGENT_MOUNTS=(cld:4:/w cop:2:/x agents:1:/y cdx:1:/z); agent_mounts_at 2')"
    if [ "$have" != "$(printf 'cop:2:/x\nagents:1:/y\ncdx:1:/z')" ]; then
        bad "agent_mounts_at filters on position, not on the level tag: got '$(echo $have)'"
    fi

    compare_sets 'the command set (Invoke-Coder ValidateSet)' \
        "$(sed -n "/\[ValidateSet('','ssh'/,/)\]/p" "$module" | grep -oE "'[a-z-]*'" | tr -d "'" | sed 's/^$/(bare)/')" \
        "$(drv 'for c in "${COMMANDS[@]}"; do printf "%s\n" "${c:-(bare)}"; done')"
    check
    drv 'is_command vision' || bad "vision is not in the driver's command set"
    for c in cn seed-config; do
        check
        if drv "is_command $c"; then bad "the driver still accepts the retired '$c' command"; fi
    done
    check
    got="$(drv 'usage_coder' | grep -iE 'continue|seed-config|(^|[^[:alnum:]-])cn([^[:alnum:]-]|$)' || true)"
    [ -z "$got" ] || bad "usage still names Continue: $(echo $got)"

    for pair in 'SecretVarPattern:SECRET_VAR_RE' 'PortBase:PORT_BASE' 'PortSpan:PORT_SPAN' \
                'VisionPortBase:VISION_PORT_BASE' 'VisionPortSpan:VISION_PORT_SPAN' \
                'VisionMount:VISION_MOUNT' 'HarnessMount:HARNESS_MOUNT' 'RootMarker:ROOT_MARKER' 'DefaultImage:IMAGE_REPO_DEFAULT' \
                'DefaultImageTag:IMAGE_TAG_DEFAULT' 'LegacyImageRepo:LEGACY_IMAGE_REPO'; do
        check
        want="$(sed -n "s/^\\\$script:${pair%%:*} *= *'\{0,1\}\([^' ]*\)'\{0,1\} *\$/\1/p" "$module" | head -n 1)"
        got="$(drv "printf '%s' \"\$${pair#*:}\"")"
        if [ -z "$want" ] || [ "$want" != "$got" ]; then
            bad "\$script:${pair%%:*} is '$want' in the psm1 but ${pair#*:} is '$got' in the driver"
        fi
    done

    # The image is resolved at run time on both sides, from the same two settings.
    check
    for v in CODER_IMAGE CODER_IMAGE_TAG; do
        grep -qF "'$v'" "$module" || bad "the psm1 does not read $v"
    done

    check
    # The psm1 opens each line with an emoji and ' - ', which a terminal
    # without the font shows as a box; the driver leaves it off.
    want="$(sed -n "s/^ *@{ Cmd = 'coder list'; *Text = '\(.*\)' },\{0,1\} *\$/\1/p" "$module" | sed 's/^[^A-Za-z]* - //')"
    got="$(drv 'for l in "${SPLASH_COMMANDS[@]}"; do case "$l" in "coder list|"*) printf "%s" "${l#*|}" ;; esac; done')"
    if [ -z "$want" ] || [ "$want" != "$got" ]; then
        bad "the coder list line of the splash differs: psm1 '$want', driver '$got'"
    fi
    case "$got" in *Vision*) ;; *) bad "the coder list line of the splash does not mention Vision: '$got'" ;; esac

    check
    want="$(grep -E '^[[:space:]]+clean[[:space:]]+remove' "$module")"
    case "$want" in *'Vision data'*) ;; *) bad "the psm1 help for clean does not say the Vision data stays: '$want'" ;; esac
    got="$(grep -E '^[[:space:]]+clean[[:space:]]+remove' "$driver")"
    case "$got" in *'Vision data'*) ;; *) bad "the driver's usage for clean does not say the Vision data stays: '$got'" ;; esac

    check
    b64() { base64 --decode 2>/dev/null || base64 -D; }
    want="$(sed -n '/^\$script:SplashLogoEncoded = @(/,/^)/p' "$module" | grep -oE "'[A-Za-z0-9+/=]+'" | tr -d "'" |
            while read -r l; do printf '%s' "$l" | b64; printf '\n'; done)"
    got="$(drv 'splash_logo')"
    if [ "$want" != "$got" ]; then bad "the wordmark in dep/linux/bin/coder no longer matches the psm1's"; fi
else
    bad "cannot read $module to compare against"
fi

if [ -f "$manifest" ]; then
    check
    aliases="$(sed -n 's/.*AliasesToExport *= *@(\(.*\)).*/\1/p' "$manifest" | grep -oE "'[a-z]+'" | tr -d "'")"
    linked="$(sed -n 's/^for n in \(.*\); do$/\1/p' "$installer" | head -n 1 | tr ' ' '\n')"
    if [ "$(sorted "$aliases")" != "$(sorted "$linked")" ]; then
        bad "install-linux.sh links '$(echo $linked)', the psd1 exports '$(echo $aliases)'"
    fi
    for a in $aliases; do
        [ "$a" = coder ] && continue
        check
        grep -qE "^ +$a\) " "$driver" || bad "the driver's dispatcher does not answer to $a"
    done
fi

# docker-compose.yml starts the same image the driver does, from the same two
# settings and defaults, and hands the host ids through the way new_container
# does on a native engine.
check
want="$(drv 'printf "image: \"\${CODER_IMAGE:-%s}:\${CODER_IMAGE_TAG:-%s}\"" "$IMAGE_REPO_DEFAULT" "$IMAGE_TAG_DEFAULT"')"
grep -qF -- "$want" "$compose" || bad "docker-compose.yml does not name the image as: $want"
check
for want in 'CODER_HOST_UID: "${CODER_HOST_UID:-}"' 'CODER_HOST_GID: "${CODER_HOST_GID:-}"'; do
    grep -qF -- "$want" "$compose" || bad "docker-compose.yml does not pass $want"
done
grep -q 'coder\.harness' "$driver" || bad "the driver no longer reads the coder.harness label"

# ------------------------------------------------------------------- parse ---
for s in "$driver" "$installer" "${BASH_SOURCE[0]}"; do
    check
    out="$("$BASH_BIN" -n "$s" 2>&1)" || bad "$(basename "$s") does not parse under $BASH_BIN: $out"
done
if [ -x /bin/bash ]; then
    for s in "$driver" "$installer"; do
        check
        out="$(/bin/bash -n "$s" 2>&1)" || bad "$(basename "$s") does not parse under /bin/bash: $out"
    done
fi
for s in "$driver" "$installer"; do
    check
    hits="$(grep -nE 'declare -A|typeset -A|mapfile|readarray|\$\{[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?(,,?|\^\^?)\}|\|&|;;&' "$s" |
            grep -vE '^[0-9]+:[[:space:]]*#' || true)"
    if [ -n "$hits" ]; then bad "$(basename "$s") uses a bash-4 construct: $hits"; fi
done

# port_free CONNECTS through /dev/tcp, a compile-time bash feature. Without it
# the connect fails as a missing file and every port looks free, so the answer
# for a closed port must be a refusal, not "No such file".
check
out="$("$BASH_BIN" -c '(exec 3<>/dev/tcp/127.0.0.1/1) 2>&1' 2>&1 || true)"
case "$out" in
    *[Rr]efused*) ;;
    *) bad "this bash cannot connect through /dev/tcp ('$out') - port_free would call every port free" ;;
esac

# ---------------------------------------------------------------- functions ---
envf="$tmp/parse.env"
{
    printf '# a comment\n\n'
    printf 'export CODER_PROVIDER=openai\n'
    printf 'GENAI_BASE_URL="https://gw.example/v1"   \n'
    printf "OPENAI_API_KEY='sk-abc #kept'\n"
    printf 'OLLAMA_BASE_URL=http://h:11434 # dropped\n'
    printf '=novalue\n1BAD=x\n'
    printf 'CODER_PROVIDER=azure\n'
    printf 'EMPTY=\n'
    printf 'HASHED=a#b\n'
    printf '  SPACED  =  padded  \n'
    printf 'CRLF=value\r\n'
} > "$envf"
check
got="$(drv 'dotenv_parse "$1"' "$envf")"
want='CODER_PROVIDER=azure
GENAI_BASE_URL=https://gw.example/v1
OPENAI_API_KEY=sk-abc #kept
OLLAMA_BASE_URL=http://h:11434
EMPTY=
HASHED=a#b
SPACED=padded
CRLF=value'
if [ "$got" != "$want" ]; then
    bad "dotenv_parse got:"; printf '%s\n' "$got" | sed 's/^/      /' >&2
fi

check
got="$(env -i HOME="$tmp/fn-home" PATH="$BASE_PATH" CODER_LLM_NAMES=from-session CODER_LLM_KEYS=from-session \
        "$BASH_BIN" -c 'source "$0"; DOTENV_LINES=$(printf "CODER_LLM_NAMES=genai,llamacpp\nCODER_LLM_KEYS=\n"); container_env' "$driver")"
want='CODER_LLM_NAMES=genai,llamacpp
CODER_LLM_KEYS=from-session'
[ "$got" = "$want" ] || bad "container_env: expected .env to win and empty to fall through, got: $(echo $got)"

# CODER_AGENT_HARNESS: .env over the session, 1 when set nowhere, and anything
# but 1-4 refused before it reaches a container.
harness() { # dotenv-lines session-value
    env -i HOME="$tmp/fn-home" PATH="$BASE_PATH" ${2:+CODER_AGENT_HARNESS="$2"} \
        "$BASH_BIN" -c 'source "$0"; DOTENV_LINES="$1"; agent_harness' "$driver" "$1" 2>/dev/null
}
check; [ "$(harness '' '')" = 1 ] || bad "agent_harness: set nowhere should be 1"
check; [ "$(harness 'CODER_AGENT_HARNESS=3' 2)" = 3 ] || bad "agent_harness: .env should win over the session"
check; [ "$(harness 'CODER_AGENT_HARNESS=' 2)" = 2 ] || bad "agent_harness: an empty .env value should fall through to the session"
for v in 0 5 abc; do
    check
    if harness "CODER_AGENT_HARNESS=$v" '' >/dev/null; then bad "agent_harness accepted '$v'"; fi
done

# CODER_HEALTH_TIMEOUT: the same precedence, 300 when set nowhere, 0 kept as
# "do not wait", and anything that is not whole seconds refused before a start
# hands it to wait_healthy.
htimeout() { # dotenv-lines session-value
    env -i HOME="$tmp/fn-home" PATH="$BASE_PATH" ${2:+CODER_HEALTH_TIMEOUT="$2"} \
        "$BASH_BIN" -c 'source "$0"; DOTENV_LINES="$1"; health_timeout' "$driver" "$1" 2>/dev/null
}
check; [ "$(htimeout '' '')" = 300 ] || bad "health_timeout: set nowhere should be 300"
check; [ "$(htimeout 'CODER_HEALTH_TIMEOUT=90' 45)" = 90 ] || bad "health_timeout: .env should win over the session"
check; [ "$(htimeout 'CODER_HEALTH_TIMEOUT=' 45)" = 45 ] || bad "health_timeout: an empty .env value should fall through to the session"
check; [ "$(htimeout 'CODER_HEALTH_TIMEOUT=0' '')" = 0 ] || bad "health_timeout: 0 should survive as 'do not wait'"
for v in -1 1.5 abc; do
    check
    if htimeout "CODER_HEALTH_TIMEOUT=$v" '' >/dev/null; then bad "health_timeout accepted '$v'"; fi
done

# The level decides the mounts: level 2 mounts the level-1 and level-2 folders,
# and creates them as the user rather than leaving it to docker.
check
got="$(env -i HOME="$tmp/mount-home" PATH="$BASE_PATH" "$BASH_BIN" -c '
    source "$0"
    docker() { printf "%s\n" "$@" > "$HOME/run.argv"; }
    KEY_NAME=n KEY_SAFE=n KEY_PATH=/p KEY_HASH=h KEY_MOUNT=/work/home
    DOTENV_LINES=CODER_AGENT_HARNESS=2
    new_container 22000 key 24000 26000
    grep -A1 -x -- --volume "$HOME/run.argv" | grep "/\.coder/"
    ls "$HOME/.coder"' "$driver" 2>&1)"
want="$tmp/mount-home/.coder/cdx:/home/coder/.codex
$tmp/mount-home/.coder/agents:/home/coder/.agents
$tmp/mount-home/.coder/cop:/home/coder/.copilot
$tmp/mount-home/.coder/vision/n:/data/vision
$tmp/mount-home/.coder/cdh:/home/coder/.config/cdh
agents
cdh
cdx
cop
vision"
[ "$got" = "$want" ] || bad "new_container at level 2 mounted: $(echo $got)"

# In the real list position and level agree, so only a shuffled one shows
# which of the two the docker run arguments follow.
check
got="$(env -i HOME="$tmp/mount-shuffled" PATH="$BASE_PATH" "$BASH_BIN" -c '
    source "$0"
    docker() { printf "%s\n" "$@" > "$HOME/run.argv"; }
    KEY_NAME=n KEY_SAFE=n KEY_PATH=/p KEY_HASH=h KEY_MOUNT=/work/home
    DOTENV_LINES=CODER_AGENT_HARNESS=2
    AGENT_MOUNTS=(cld:4:/w cop:2:/x agents:1:/y)
    new_container 22000 key 24000 26000
    grep -A1 -x -- --volume "$HOME/run.argv" | grep "/\.coder/" | grep -v -e /data/vision -e /home/coder/.config/cdh' "$driver" 2>&1)"
want="$tmp/mount-shuffled/.coder/cop:/x
$tmp/mount-shuffled/.coder/agents:/y"
[ "$got" = "$want" ] || bad "new_container mounts by position, not by the level tag: $(echo $got)"

# Every container gets its own Vision data folder, whatever the level, and the
# folder exists before docker run is asked to mount it.
check
got="$(env -i HOME="$tmp/vision-mount-home" PATH="$BASE_PATH" "$BASH_BIN" -c '
    source "$0"
    docker() { printf "%s\n" "$@" > "$HOME/run.argv"; if [ -d "$HOME/.coder/vision/$KEY_NAME" ]; then echo existed > "$HOME/existed"; fi; }
    KEY_NAME=coder-demo-0000abcd KEY_SAFE=demo KEY_PATH=/p KEY_HASH=h KEY_MOUNT=/work/home
    DOTENV_LINES=CODER_AGENT_HARNESS=1
    new_container 22000 key 24123 26123
    cat "$HOME/existed"
    grep -A1 -x -- --volume "$HOME/run.argv" | grep /data/vision
    ls "$HOME/.coder/vision"' "$driver" 2>&1)"
want="existed
$tmp/vision-mount-home/.coder/vision/coder-demo-0000abcd:/data/vision
coder-demo-0000abcd"
[ "$got" = "$want" ] || bad "new_container's Vision mount: $(echo $got)"

# The Vision port reaches the loopback publish, the label that records it and
# VISION_PUBLIC_PORT, each as flag and value.
check
got="$(env -i HOME="$tmp/vision-home" PATH="$BASE_PATH" "$BASH_BIN" -c '
    source "$0"
    docker() { printf "%s\n" "$@" > "$HOME/run.argv"; }
    KEY_NAME=n KEY_SAFE=n KEY_PATH=/p KEY_HASH=h KEY_MOUNT=/work/home
    DOTENV_LINES=CODER_AGENT_HARNESS=1
    new_container 22000 key 24123 26123
    awk "p { print p \" \" \$0 } { p = (\$0 ~ /^--/) ? \$0 : \"\" }" "$HOME/run.argv" | grep 24123' "$driver" 2>&1)"
want='--label coder.vision.port=24123
--publish 127.0.0.1:24123:9999
--env VISION_PUBLIC_PORT=24123'
[ "$got" = "$want" ] || bad "new_container's Vision arguments: $(echo $got)"

# Only the Windows wrapper tells the image it runs on a Windows host (CODER_HOST_OS, which
# moves cdh's credentials off the host mount); this driver must never pass it.
check
got="$(env -i HOME="$tmp/vision-home" PATH="$BASE_PATH" "$BASH_BIN" -c '
    source "$0"
    docker() { printf "%s\n" "$@" > "$HOME/run.argv"; }
    KEY_NAME=n KEY_SAFE=n KEY_PATH=/p KEY_HASH=h KEY_MOUNT=/work/home
    DOTENV_LINES=CODER_AGENT_HARNESS=1
    new_container 22000 key 24123 26123
    grep -c CODER_HOST_OS "$HOME/run.argv"' "$driver" 2>&1)"
[ "$got" = 0 ] || bad "new_container passes CODER_HOST_OS; only the Windows wrapper may ($got)"

# State: visionPort is field 7 of state.tsv, so a six-field line written before
# it existed still parses. A Vision port walks past one another project has
# recorded, a recorded one is reused, and without a record the container's
# label answers.
shome="$tmp/state-home"; sfile="$shome/.config/coder/state.tsv"
mkdir -p "$shome/.config/coder"
state_drv() { # label snippet
    env -i HOME="$shome" PATH="$BASE_PATH" LABEL="$1" "$BASH_BIN" -c '
        source "$0"
        port_free() { return 0; }
        docker() { case "$*" in *coder.vision.port*) printf "%s\n" "$LABEL" ;; *) return 1 ;; esac; }
        KEY_NAME=coder-a-0000002a KEY_HASH=0000002a KEY_BASEPORT=22042 KEY_VISION_BASEPORT=24042
        '"$2" "$driver"
}
{
    printf '0000002a\t22111\tcoder-a-0000002a\t/work/a\t/a\t2026-01-01T00:00:00Z\n'
    printf '0000002b\t22043\tcoder-b-0000002b\t/work/b\t/b\t2026-01-01T00:00:00Z\t24042\n'
    printf '0000002c\t22044\tcoder-c-0000002c\t/work/c\t/c\t2026-01-01T00:00:00Z\n'
} > "$sfile"
check
got="$(state_drv '<no value>' 'printf "%s %s %s" "$(resolve_port)" "$(resolve_port vision)" "$(vision_port)"')"
[ "$got" = '22111 24043 ' ] || bad "six-field state line: expected ssh 22111 reused, Vision 24043 (past b's 24042) and no recorded Vision port, got '$got'"
check
state_drv '' 'state_put 0000002a 22111 coder-a-0000002a /work/a /a 24043'
got="$(awk -F '\t' '{ print $1 ":" NF ":" $7 }' "$sfile" | LC_ALL=C sort | tr '\n' ' ')"
[ "$got" = '0000002a:8:24043 0000002b:7:24042 0000002c:6: ' ] || bad "state_put rewrote state.tsv as: $got"
check
got="$(state_drv '<no value>' 'printf "%s %s" "$(resolve_port vision)" "$(vision_port)"')"
[ "$got" = '24043 24043' ] || bad "a recorded Vision port was not reused: '$got'"
check
rm -f "$sfile"
got="$(state_drv 24555 'vision_port')"
[ "$got" = 24555 ] || bad "vision_port without a state record did not fall back to the container label: '$got'"
check
got="$(state_drv '<no value>' 'vision_port')"
[ -z "$got" ] || bad "vision_port for a container with no label printed '$got'"
check
got="$(state_drv '' 'show_vision_url 24043' 2>&1)"
[ "$got" = 'Vision: http://localhost:24043' ] || bad "show_vision_url printed '$got'"
check
got="$(state_drv '' 'show_vision_url ""' 2>&1)"
case "$got" in *'no Vision port'*'coder clean; coder start'*) ;; *) bad "a container without a Vision port got no recreate note: $got" ;; esac

# coder list keeps a project path whole: the row is split with the path last,
# and the table is cut at tabs, so a `|` (or a trailing one) in a path survives.
lhome="$tmp/list-home"
mkdir -p "$lhome/.config/coder" "$lhome/proj"
printf '0000002a\t22042\tcoder-pipe-0000002a\t/work/p\t%s\t2026-01-01T00:00:00Z\t24042\n' '/srv/a|b/c d|' > "$lhome/.config/coder/state.tsv"
check
got="$(cd "$lhome/proj" && env -i HOME="$lhome" PATH="$BASE_PATH" "$BASH_BIN" -c '
    source "$0"
    docker() {
        case "$1" in
            ps) printf "%s\n" "coder-pipe-0000002a|Up 3 minutes|24042" "coder-gone-0000002b|Exited (0) 1 hour ago|" ;;
        esac
    }
    coder_main list' "$driver" 2>/dev/null | sed 's/  */ /g')"
want='CONTAINER STATUS PORT VISION HARNESS PATH
coder-pipe-0000002a Up 3 minutes 22042 http://localhost:24042 - /srv/a|b/c d|
coder-gone-0000002b Exited (0) 1 hour ago - - - -'
[ "$got" = "$want" ] || { bad "coder list with a | in the path got:"; printf '%s\n' "$got" | sed 's/^/      /' >&2; }

# clean and nukecoder remove containers, volumes, images, host keys and state,
# and leave ~/.coder alone: the Vision data is what the next start reads back.
check
got="$(cd "$lhome/proj" && env -i HOME="$lhome" PATH="$BASE_PATH" "$BASH_BIN" -c '
    source "$0"
    docker() {
        case "$1" in
            ps)     case "$*" in *"{{.ID}}"*) printf "%s\n" "abc123|coder-demo-0000abcd|running|Up 1 minute" ;; esac ;;
            volume) if [ "$2" = ls ]; then printf "%s\n" coder-config coder-npm; fi ;;
            image)  if [ "$2" = ls ]; then printf "%s\n" "coder|latest|1234"; fi ;;
        esac
        return 0
    }
    coder_key
    v="$HOME/.coder/vision/$KEY_NAME"
    mkdir -p "$v" "$HOME/.coder/cdx"
    echo kept > "$v/vision.db"
    echo kept > "$HOME/.coder/cdx/config.toml"
    coder_main clean
    nuke_coder --force
    cat "$v/vision.db" "$HOME/.coder/cdx/config.toml"' "$driver" 2>&1 | tail -n 2)"
[ "$got" = 'kept
kept' ] || bad "clean and nukecoder should leave ~/.coder alone, got: $(echo $got)"

# Identity: one container per user, keyed by the profile folder, whatever folder `coder` is typed in.
uhome="$tmp/Users/My Name"
mkdir -p "$uhome/src/my app" "$uhome/Src2" "$tmp/Users/My Name2/x" "$tmp/elsewhere"
key_all='coder_key; printf "%s|%s|%s|%s|%s|%s" "$KEY_NAME" "$KEY_HASH" "$KEY_BASEPORT" "$KEY_MOUNT" "$KEY_VISION_BASEPORT" "$KEY_PATH"'
at_home() { # home folder snippet [args...]
    local h="$1" d="$2" s="$3"; shift 3
    (cd "$d" && env -i HOME="$h" PATH="$BASE_PATH" "$BASH_BIN" -c 'source "$0" || exit 99; '"$s" "$driver" "$@" 2>&1)
}
check
a="$(at_home "$uhome" "$uhome/src/my app" "$key_all")"
b="$(at_home "$uhome" "$tmp/elsewhere" "$key_all")"
[ -n "$a" ] && [ "$a" = "$b" ] || bad "two folders got two containers: '$a' vs '$b'"
IFS='|' read -r k_name k_hash k_port k_mount k_vport k_path <<< "$a"
case "$k_name" in coder-home-[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;; *) bad "unexpected container name '$k_name'" ;; esac
[ "$k_mount" = /work/home ] || bad "unexpected mount '$k_mount'"
[ "$k_path" = "$uhome" ] || bad "the profile is '$k_path', expected '$uhome'"
if [ "${k_port:-0}" -lt 22000 ] || [ "${k_port:-0}" -ge 24000 ]; then bad "base port $k_port is outside 22000-23999"; fi
[ "$(( ${k_vport:-0} - 24000 ))" = "$(( ${k_port:-0} - 22000 ))" ] || bad "Vision base port $k_vport does not take the SSH base port's offset ($k_port)"
check
[ "$(at_home "$tmp/Users/My Name2" "$tmp" "$key_all")" != "$a" ] || bad "two users share one container"
check
ln -s "$uhome" "$tmp/homelink"
[ "$(at_home "$tmp/homelink" "$tmp" "$key_all")" = "$a" ] || bad "a symlinked HOME got a different container than the folder it points at"
for h in / "$tmp/no-such-home" relative/home; do
    check
    out="$(at_home "$h" "$tmp" 'coder_key')" && bad "coder_key accepted HOME=$h"
    case "$out" in *'user profile'*) ;; *) bad "HOME=$h was not explained: $out" ;; esac
done
check
out="$(cd "$tmp" && env -i PATH="$BASE_PATH" "$BASH_BIN" "$driver" status 2>&1)" && bad "coder ran without HOME"
case "$out" in *'HOME is not set'*) ;; *) bad "a missing HOME was not explained: $out" ;; esac

# The start folder: the same place under /work/home, and the profile itself from anywhere else.
ln -s "$uhome/src" "$tmp/srclink"
sdir='coder_key; session_dir "${1:-}"; printf "%s" "$SESSION_DIR"'
starts_in() { # folder expected what [path-argument]
    check
    local got; got="$(at_home "$uhome" "$1" "$sdir" ${4+"$4"})"
    [ "$got" = "$2" ] || bad "$3: opens in '$got', expected '$2'"
}
starts_in "$uhome" /work/home "the profile"
starts_in "$uhome/src/my app" "/work/home/src/my app" "a folder with a space"
starts_in "$tmp/elsewhere" /work/home "outside the profile"
starts_in "$tmp/Users/My Name2/x" /work/home "a profile whose name starts with this one"
starts_in "$tmp/srclink" /work/home/src "a symlink into the profile"
starts_in "$tmp/elsewhere" "/work/home/src/my app" "--path" "$uhome/src/my app"
mkdir -p "$uhome/.ssh/keys"
starts_in "$uhome/.ssh/keys" /work/home "inside a hidden folder"
check
out="$(at_home "$uhome" "$tmp" "$sdir" "$tmp/no-such-folder")" && bad "session_dir accepted a missing folder"
case "$out" in *'Folder not found'*) ;; *) bad "a missing folder was not explained: $out" ;; esac

# Hidden folders: only those that exist (Docker would create the rest on the host), coder's own
# state among them, a symlinked one where its files really are.
mkdir -p "$uhome/.config/gh" "$uhome/.config/coder" "$uhome/dot/aws"
ln -s "$uhome/dot/aws" "$uhome/.aws"
check
got="$(at_home "$uhome" "$tmp" 'coder_key; hidden_dirs')"
want='.config/coder
.config/gh
.ssh
dot/aws'
[ "$got" = "$want" ] || bad "hidden_dirs: $(echo $got)"
hide() { env -i HOME="$uhome" PATH="$BASE_PATH" ${2:+CODER_HIDE_CREDENTIALS="$2"} "$BASH_BIN" -c 'source "$0"; DOTENV_LINES="$1"; hide_credentials' "$driver" "$1" 2>&1; }
check; [ "$(hide '' '')" = on ] || bad "hide_credentials: set nowhere should be on"
check; [ "$(hide 'CODER_HIDE_CREDENTIALS=OFF' on)" = off ] || bad "hide_credentials: .env should win over the session"
check; [ "$(hide 'CODER_HIDE_CREDENTIALS=' off)" = off ] || bad "hide_credentials: an empty .env value should fall through"
check; out="$(hide 'CODER_HIDE_CREDENTIALS=maybe' '')" && bad "hide_credentials accepted 'maybe'"

# A profile without a space: coder refuses one for its state folder, because of ssh.
whome="$tmp/Users/me"
mkdir -p "$whome/src/my app" "$whome/.ssh" "$whome/.config/gh" "$whome/.config/coder" "$whome/dot/aws"
ln -s "$whome/dot/aws" "$whome/.aws"
wroot="$tmp/world-root"; mkdir -p "$wroot"; : > "$wroot/docker-compose.yml"

# Whole runs of `coder`, over a docker that remembers whether the container exists.
# D is its folder: status, ssh-port, label.*, run.argv and a log of every call.
world() { # setup-snippet folder coder-arguments...
    local setup="$1" d="$2"; shift 2
    rm -rf "$tmp/D"; mkdir -p "$tmp/D"
    (cd "$d" && env -i HOME="$whome" PATH="$BASE_PATH" D="$tmp/D" CODER_REPO="$wroot" CODER_HEALTH_TIMEOUT=0 "$BASH_BIN" -c '
        source "$0"
        docker() {
            printf "%s\n" "$*" >> "$D/log"
            case "$1" in
                version) echo 29 ;;
                info)    echo "Docker Desktop|" ;;
                run)     if [ -e "$D/raced" ]; then
                             echo running > "$D/status"
                             echo "docker: Error response from daemon: Conflict. The container name \"/x\" is already in use by container \"abc\"." >&2; return 125
                         fi
                         if [ -e "$D/denied" ]; then case "$*" in *"/work/home/$(cat "$D/denied"):ro"*)
                             echo created > "$D/status"
                             echo "docker: Error response from daemon: error mounting \"tmpfs\" to rootfs at \"/work/home/$(cat "$D/denied")\": openat2: ${WHY:-operation not permitted}" >&2; return 125 ;;
                         esac; fi
                         printf "%s\n" "$@" > "$D/run.argv"; echo running > "$D/status" ;;
                start)   echo running > "$D/status" ;;
                rm)      rm -f "$D/status" ;;
                port)    [ -e "$D/ssh-port" ] && echo "127.0.0.1:$(cat "$D/ssh-port")" ;;
                ps)      case "$*" in *coder.scope*) cat "$D/ps" 2>/dev/null ;; esac; return 0 ;;
                exec)    printf "%s\n" "$@" > "$D/exec.argv"; [ ! -e "$D/unreadable" ] ;;
                inspect) case "$*" in
                             *State.Status*) cat "$D/status" 2>/dev/null ;;
                             *coder.hidden*) cat "$D/hidden" 2>/dev/null ;;
                             *) return 1 ;;
                         esac ;;
            esac
        }
        ssh() { printf "%s\n" "$@" > "$D/ssh.argv"; }
        ssh-keygen() { :; }
        port_free() { case " ${BUSY:-} " in *" $1 "*) return 1 ;; esac; return 0; }
        harness_web_url() { return 1; }
        start_auth_watch() { WATCH_PID=; }
        broker_connect() { :; }
        exec() { "$@"; }
        '"$setup"'
        coder_main "$@"' "$driver" "$@" 2>&1)
}
echo 'ssh-ed25519 KEY coder' > "$whome/.ssh/id_coder.pub"
pairs() { awk 'p { print p " " $0 } { p = ($0 ~ /^--/) ? $0 : "" }' "$tmp/D/run.argv" 2>/dev/null; }
ran() { if [ -e "$tmp/D/log" ]; then grep -c "^$1 " "$tmp/D/log"; else echo 0; fi; }

check
out="$(world '' "$whome/src/my app" start)" || bad "a first coder start failed: $out"
for want in "--volume $whome:/work/home" '--env CODER_WORKDIR=/work/home' '--hostname coder' '--label coder.scope=home' \
            "--label coder.path=$whome" '--label coder.hidden=.config/coder|.config/gh|.ssh|dot/aws' \
            '--tmpfs /work/home/.ssh:ro,size=4k,mode=0555' '--tmpfs /work/home/dot/aws:ro,size=4k,mode=0555' \
            '--tmpfs /work/home/.config/coder:ro,size=4k,mode=0555'; do
    pairs | grep -qxF -- "$want" || bad "the first start did not pass '$want'"
done
pairs | grep -q -- '--tmpfs /work/home/.kube' && bad "a folder that is not on the host was hidden, which creates it there"
[ "$(pairs | grep -c -- '^--volume .*:/work/')" = 1 ] || bad "the profile should be the only mount under /work: $(pairs | grep -- '^--volume')"
case "$out" in *'Creating coder-home-'*'running on 127.0.0.1:'*) ;; *) bad "a first start said: $out" ;; esac
case "$out" in *'already running'*) bad "a first start said already running" ;; esac

check
out="$(world 'echo CODER_HIDE_CREDENTIALS=off > "$D/env"; dotenv_path() { echo "$D/env"; }' "$whome" start)"
pairs | grep -q -- '--tmpfs' && bad "CODER_HIDE_CREDENTIALS=off still hid folders"
pairs | grep -qxF -- '--label coder.hidden=off' || bad "CODER_HIDE_CREDENTIALS=off is not recorded"

up='echo running > "$D/status"; echo 23456 > "$D/ssh-port"; echo ".config/coder|.config/gh|.ssh|dot/aws" > "$D/hidden";'
check
out="$(world "$up" "$tmp/elsewhere" start)" || bad "coder start with one running failed: $out"
[ "$(ran run)$(ran start)" = 00 ] || bad "coder start with one running started another: $(cat "$tmp/D/log")"
case "$out" in *'is already running on 127.0.0.1:23456'*) ;; *) bad "coder start with one running said: $out" ;; esac
case "$out" in *'coder clean'*) case "$out" in *hidden*) bad "an unchanged hidden list was reported: $out" ;; esac ;; esac

check
out="$(world "$up" "$whome/src/my app")" || bad "coder with one running failed: $out"
[ "$(ran run)$(ran start)" = 00 ] || bad "coder with one running started another"
[ "$(tail -n 1 "$tmp/D/ssh.argv")" = 'CODER_WORKDIR=/work/home/src/my\ app bash -l' ] || bad "the session opens with: $(tail -n 1 "$tmp/D/ssh.argv")"
grep -qx 23456 "$tmp/D/ssh.argv" || bad "ssh does not use the port docker reports: $(tr '\n' ' ' < "$tmp/D/ssh.argv")"
grep -qx 3000:localhost:3000 "$tmp/D/ssh.argv" || bad "the first session does not forward 3000"
check
out="$(world "$up"' BUSY="3000 5173";' "$whome")"
grep -q 'localhost:3000\|localhost:5173' "$tmp/D/ssh.argv" && bad "a second session forwards ports that are taken"

check
out="$(world 'echo exited > "$D/status"; echo 23456 > "$D/ssh-port";' "$whome" start)"
[ "$(ran run) $(ran start)" = '0 1' ] || bad "a stopped container was not started again: $(cat "$tmp/D/log")"
case "$out" in *'already running'*) bad "a stopped container was called already running" ;; esac

# macOS keeps Docker out of some folders (~/Library/Cookies). One it cannot open cannot be covered,
# and needs no cover; any other failure must not leave a half-made container for the next start.
check
out="$(world 'echo .config/gh > "$D/denied";' "$whome" start)" || bad "a folder docker may not open failed the start: $out"
pairs | grep -q -- '--tmpfs /work/home/.config/gh' && bad "the folder docker may not open is still covered"
pairs | grep -qxF -- '--tmpfs /work/home/.ssh:ro,size=4k,mode=0555' || bad "one folder docker may not open uncovered the others"
pairs | grep -qF -- 'coder.hidden=.config/coder|.config/gh|' || bad "a folder docker may not open would be reported as readable"
check
out="$(world 'echo .ssh > "$D/denied"; WHY="no space left on device";' "$whome" start)" && bad "a failed docker run was reported as success"
case "$out" in *'no space left'*) ;; *) bad "a failed docker run was not explained: $out" ;; esac
[ "$(ran run) $(ran rm)" = '1 1' ] || bad "a failed docker run was retried or left its container: $(cat "$tmp/D/log")"

# Two terminals at once: the one whose docker run loses the name uses the winner's container.
check
out="$(world ': > "$D/raced"; echo 23999 > "$D/ssh-port";' "$whome")" || bad "losing the race to create the container failed: $out"
grep -qx 23999 "$tmp/D/ssh.argv" 2>/dev/null || bad "after losing the race ssh does not use the winner's port"

# A credential folder that appeared later, and a changed setting, are both reported.
check
out="$(world "$up"' echo .ssh > "$D/hidden";' "$whome" start)"
case "$out" in *'.config/gh'*'coder clean; coder start'*) ;; *) bad "a credential folder the container still shows was not reported: $out" ;; esac

# Containers from the one-per-folder version are named on the first start, and never touched.
check
out="$(world 'printf "coder-app-0000002a|\ncoder-web-0000002b|\n" > "$D/ps";' "$whome" start)"
case "$out" in *'docker rm -f coder-app-0000002a coder-web-0000002b'*) ;; *) bad "old containers were not named: $out" ;; esac
grep -qE '^(rm|stop|container) ' "$tmp/D/log" && bad "a start touched old containers"

check
world "$up" "$whome/src/my app" exec 'ls -la' >/dev/null
grep -qxF 'CODER_WORKDIR=/work/home/src/my app' "$tmp/D/exec.argv" || bad "coder exec does not start in the current folder: $(tr '\n' ' ' < "$tmp/D/exec.argv")"
check
world "$up" "$whome/src/my app" pwsh Get-Location >/dev/null
grep -qxF 'CODER_WORKDIR=/work/home/src/my app' "$tmp/D/exec.argv" || bad "coder pwsh does not start in the current folder"

for o in --isolate-node-modules -IsolateNodeModules; do
    check
    out="$(world '' "$whome" "$o" start)" && bad "coder $o start succeeded"
    case "$out" in *'one container'*) ;; *) bad "$o was not explained: $out" ;; esac
    [ "$(ran run)" = 0 ] || bad "$o still created a container"
done

# The hash tool is not part of the answer: sha256sum and shasum agree. The path keeps its case,
# because on Linux two spellings are two folders.
check
want="$(printf '%s' "$uhome" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-8)"
[ "$k_hash" = "$want" ] || bad "coder_key's hash is not SHA-256 of the physical path"

# A profile is often 0700, so a container user that is not the host's cannot open it: say so.
check
out="$(world "$up"' : > "$D/unreadable";' "$whome" start)" || bad "an unreadable profile failed the start"
case "$out" in *'cannot open /work/home'*) ;; *) bad "an unreadable profile was not explained: $out" ;; esac

# nukecoder's matcher - the same cases test.ps1 and check-macos-host.sh use.
check
got="$(printf '%s\n' coder-config coder-secrets coder-npm coder-nuget coder-sshkeys \
        posh-codewrapper_coder-config coder-myapp-1a2b3c4d-nodemodules \
        coder-config-backup nodemodules postgres-data coder '' |
       env -i HOME="$tmp/fn-home" PATH="$BASE_PATH" "$BASH_BIN" -c 'source "$0"; select_volume_names' "$driver")"
want='coder-config
coder-secrets
coder-npm
coder-nuget
coder-sshkeys
posh-codewrapper_coder-config
coder-myapp-1a2b3c4d-nodemodules'
[ "$got" = "$want" ] || bad "select_volume_names matched: $(echo $got)"

check
got="$(env -i HOME="$tmp/fn-home" PATH="$BASE_PATH" "$BASH_BIN" -c '
    source "$0"
    compare_env_drift "$(printf "CODER_POSH_THEME=powerline\nCODER_LLM_KEYS=old-secret,\n")" \
                      "$(printf "CODER_LLM_NAMES=genai\n")" \
                      "$(printf "CODER_POSH_THEME=tokyo\nCODER_LLM_KEYS=new-secret,\nGEMINI_API_KEY=sk\n")" | tr "\037" "|"
' "$driver")"
want='CODER_POSH_THEME|powerline|tokyo
CODER_LLM_NAMES|(unset)|genai
CODER_LLM_KEYS|(set)|(changed)
GEMINI_API_KEY|(unset)|(set)'
[ "$got" = "$want" ] || { bad "compare_env_drift got:"; printf '%s\n' "$got" | sed 's/^/      /' >&2; }
case "$got" in *secret*) bad "compare_env_drift echoed a secret value" ;; esac

# Provider gap: the three CODER_LLM_* lists must line up the way
# the boot-time renderers read them. Consistent lists are quiet; every way a slot
# would be skipped is named.
check
got="$(drv 'provider_gap "$1"' "$(printf 'CODER_LLM_NAMES=genai, llamacpp\nCODER_LLM_URLS=https://gw.example/v1/, http://host.docker.internal:8080/v1\nCODER_LLM_KEYS=sk,')")"
[ -z "$got" ] || bad "provider_gap on consistent lists reported '$got'"
check
got="$(drv 'provider_gap "$1"' '')"
case "$got" in *'CODER_LLM_NAMES is empty'*) ;; *) bad "provider_gap with no endpoints: '$got'" ;; esac
check
got="$(drv 'provider_gap "$1"' "$(printf 'CODER_LLM_NAMES=genai,Bad,local,local\nCODER_LLM_URLS=https://gw/v1/,http://x/v1,ftp://y\nCODER_LLM_KEYS=a,,,,,')")"
for w in 'CODER_LLM_URLS has 3' 'CODER_LLM_KEYS has 6' "'Bad' is not a valid provider name" "'ftp://y' is not an http(s):// URL" "'local' is listed twice"; do
    case "$got" in *"$w"*) ;; *) bad "provider_gap did not report \"$w\": $(echo $got)" ;; esac
done
check
got="$(drv 'retired_vars "$1"' "$(printf 'GENAI_API_KEY=x\nOLLAMA_BASE_URL=\nCODER_PROVIDER=genai\nCODER_LLM_NAMES=genai\nOPENCODE_MODEL=genai/x\nCODER_LLM_MODEL=genai/x')")"
[ "$got" = "$(printf 'CODER_PROVIDER\nGENAI_API_KEY\nOPENCODE_MODEL')" ] || bad "retired_vars: expected CODER_PROVIDER, GENAI_API_KEY and OPENCODE_MODEL, got: $(echo $got)"

check
got="$(drv 'printf "%s %s %s" "$(norm_opt --isolate-node-modules)" "$(norm_opt -IsolateNodeModules)" "$(norm_opt -WhatIf)"')"
[ "$got" = 'isolatenodemodules isolatenodemodules whatif' ] || bad "norm_opt: $got"

# Which engine: the strings `docker info` prints for each. The desktop and
# rootless cases decide whether the host ids can help at all.
check
got="$(drv 'for s in "Docker Desktop|name=seccomp,profile=unconfined name=cgroupns" \
                     "Ubuntu 24.04.1 LTS|name=seccomp,profile=builtin name=rootless name=cgroupns" \
                     "Debian GNU/Linux 12 (bookworm)|name=apparmor name=seccomp,profile=builtin" \
                     "" "|"; do printf "%s " "$(engine_kind_of "$s")"; done')"
[ "$got" = 'desktop rootless engine unknown unknown ' ] || bad "engine_kind_of: $got"

# The host ids: only a native engine gets CODER_HOST_UID/GID, and the
# entrypoint takes them only inside 1000-60000.
check
got="$(drv 'host_id_args engine 1000 1001 | tr "\n" " "')"
[ "$got" = '--env CODER_HOST_UID=1000 --env CODER_HOST_GID=1001 ' ] || bad "host_id_args engine 1000 1001: '$got'"
for c in 'desktop 1000 1000' 'rootless 1000 1000' 'unknown 1000 1000'; do
    check
    got="$(drv "host_id_args $c")"
    [ -z "$got" ] || bad "host_id_args $c should pass no ids, got '$got'"
done
check
got="$(drv 'for c in "1000 1000" "60000 60000" "0 0" "999 1000" "1000 999" "60001 1000" "1000 70000" "x 1000" ""; do
               if host_ids_in_range $c; then printf "y "; else printf "n "; fi; done')"
[ "$got" = 'y y n n n n n n n ' ] || bad "host_ids_in_range: $got"

# new_container, end to end through stubs for docker and id: the ids reach
# docker run on a native engine, an id outside the range is warned about, and
# Docker Desktop gets neither.
ids_run() { # docker-info uid gid
    env -i HOME="$tmp/ids-home" PATH="$BASE_PATH" INFO="$1" U="$2" G="$3" "$BASH_BIN" -c '
        source "$0"
        mkdir -p "$HOME"
        docker() { case "$1" in info) printf "%s\n" "$INFO" ;; run) printf "%s\n" "$@" > "$HOME/run.argv" ;; esac; }
        id() { case "$1" in -u) echo "$U" ;; -g) echo "$G" ;; esac; }
        KEY_NAME=n KEY_SAFE=n KEY_PATH=/p KEY_HASH=h KEY_MOUNT=/work/home
        DOTENV_LINES=CODER_AGENT_HARNESS=1
        new_container 22000 key 24000 26000 2> "$HOME/err"
        awk "p { print p \" \" \$0 } { p = (\$0 ~ /^--/) ? \$0 : \"\" }" "$HOME/run.argv" | grep CODER_HOST_
        cat "$HOME/err"' "$driver" 2>&1
}
engine_info='Debian GNU/Linux 12 (bookworm)|name=apparmor name=seccomp,profile=builtin'
check
got="$(ids_run "$engine_info" 1000 1000)"
[ "$got" = '--env CODER_HOST_UID=1000
--env CODER_HOST_GID=1000' ] || bad "new_container on a native engine: $(echo $got)"
check
got="$(ids_run "$engine_info" 999 999)"
case "$got" in *'--env CODER_HOST_UID=999'*'keeps uid 1001'*) ;; *) bad "an out-of-range uid on a native engine was not passed and warned about: $(echo $got)" ;; esac
check
got="$(ids_run 'Docker Desktop|name=seccomp,profile=unconfined' 1000 1000)"
[ -z "$got" ] || bad "new_container on Docker Desktop passed ids or warned: $(echo $got)"
check
hits="$(grep -nE 'uid_build_args|check_image_uid|CODER_UID' "$driver" || true)"
[ -z "$hits" ] || bad "the driver still carries the build-time uid: $hits"

check
got="$(printf 'KIND|TARGET|ACTION|ERROR\ncontainer|coder-a-12345678|stopped|\nvolume|coder-config|failed|in use\n' |
       drv 'table_awk')"
want='KIND       TARGET            ACTION   ERROR
container  coder-a-12345678  stopped
volume     coder-config      failed   in use'
[ "$got" = "$want" ] || { bad "table_awk got:"; printf '%s\n' "$got" | sed 's/^/      /' >&2; }

# A tab for the separator keeps a `|` inside a cell, which is how coder list prints a project path.
check
got="$(printf 'A\tB\nxx y\tz|w\n' | drv 'table_awk "$1"' "$(printf '\t')")"
want='A     B
xx y  z|w'
[ "$got" = "$want" ] || { bad "table_awk with a tab separator got:"; printf '%s\n' "$got" | sed 's/^/      /' >&2; }

check
printf '1\n' > "$tmp/enforce-on"; printf '0\n' > "$tmp/enforce-off"
got="$(for f in "$tmp/enforce-on" "$tmp/enforce-off" "$tmp/no-such-file"; do
          env -i HOME="$tmp/fn-home" PATH="$BASE_PATH" CODER_SELINUX_ENFORCE_FILE="$f" \
              "$BASH_BIN" -c 'source "$0"; if selinux_enforcing; then printf "on "; else printf "off "; fi' "$driver"
       done)"
[ "$got" = 'on off off ' ] || bad "selinux_enforcing for enforcing/permissive/absent: $got"

# The watcher sweep kills only what is ours, and finds out WITHOUT ps where
# /proc exists - a minimal install has no procps.
check
"$BASH_BIN" -c 'exec -a coder-watch-test sleep 30' & ours=$!; disown "$ours"
"$BASH_BIN" -c 'exec -a unrelated-test sleep 30' & theirs=$!; disown "$theirs"
sleep 0.3
env -i HOME="$tmp/fn-home" PATH="$BASE_PATH" "$BASH_BIN" -c 'source "$0"; stop_pid_if_ours "$1"; stop_pid_if_ours "$2"' \
    "$driver" "$ours" "$theirs"
sleep 0.3
kill -0 "$ours" 2>/dev/null && bad "stop_pid_if_ours left a process named coder running"
kill -0 "$theirs" 2>/dev/null || bad "stop_pid_if_ours killed a process that is not ours"
kill "$ours" "$theirs" 2>/dev/null

# The sign-in watcher. pa/pac sign-in redirects to a random loopback port in
# the container and auth_watch_loop forwards it. It used to give up after 900
# polls (~15 minutes), so a sign-in later in a session redirected to a port
# nothing on the host listened on. docker serves the port file from a plan of
# "poll:port" pairs and fails from poll GONE on, as it does once the container
# stops; ssh is logged, and either dies at once or stays up a while. sleep is
# a no-op, so a thousand polls take a moment. The state dir is made first, as
# start_auth_watch does: the tunnel's stderr goes to a log inside it.
aw_run() { # gone plan dead|live
    local d="$tmp/aw"
    rm -rf "$d"; mkdir -p "$d"
    env -i HOME="$d" PATH="$BASE_PATH" GONE="$1" PLAN="$2" TUNNEL="$3" "$BASH_BIN" -c '
        source "$0"
        sleep() { :; }
        docker() {
            case "$*" in
                *"rm -f /run/coder/authport"*) return 0 ;;
            esac
            n=0; [ -f "$HOME/polls" ] && read -r n < "$HOME/polls"; n=$((n + 1)); echo "$n" > "$HOME/polls"
            # A safety net, so a loop that never ends fails this check instead of hanging it.
            [ "$n" -gt $((GONE + 200)) ] && kill "$$"
            [ "$n" -ge "$GONE" ] && return 1
            for e in $PLAN; do
                if [ "${e%%:*}" = "$n" ]; then command sleep 0.3; printf "%s\n" "${e#*:}"; fi
            done
            return 0
        }
        ssh() { printf "%s\n" "$*" >> "$HOME/ssh.log"; [ "$TUNNEL" = live ] && command sleep 3; return 0; }
        ensure_state_dir
        auth_watch_loop coder-test 22001' "$driver" 2>/dev/null
}
check
aw_run 1000 '950:36635' dead || bad "auth_watch_loop did not stop on its own after its container went away"
got="$(grep -c -- '-L 36635:localhost:36635' "$tmp/aw/ssh.log" 2>/dev/null)"
[ "$got" = 1 ] || bad "a sign-in at poll 950 (past the old 15-minute limit) was forwarded '${got:-0}' time(s), expected 1"
got="$(cat "$tmp/aw/polls" 2>/dev/null)"
[ "${got:-0}" -lt 1100 ] || bad "auth_watch_loop polled $got times after its container went away"
check
aw_run 20 '2:40001 5:40001' dead
got="$(grep -c -- '-L 40001:localhost:40001' "$tmp/aw/ssh.log" 2>/dev/null)"
[ "$got" = 2 ] || bad "a port reported again after its tunnel died was forwarded '${got:-0}' time(s), expected 2"
check
aw_run 20 '2:40002 5:40002' live
got="$(grep -c -- '-L 40002:localhost:40002' "$tmp/aw/ssh.log" 2>/dev/null)"
[ "$got" = 1 ] || bad "a port reported again while its tunnel is alive was forwarded '${got:-0}' time(s), expected 1"

# ------------------------------------------------- the image and coder pull ---
# IMAGE is <CODER_IMAGE>:<CODER_IMAGE_TAG>: the defaults until the .env is read,
# then the .env over the session, an EMPTY .env value falling through to the
# session, and a repository that carries its own tag refused.
img() { # dotenv-lines [NAME=value session variables...]
    local lines="$1"; shift
    env -i HOME="$tmp/fn-home" PATH="$BASE_PATH" "$@" \
        "$BASH_BIN" -c 'source "$0"; DOTENV_LINES="$1"; resolve_image; printf "%s|%s|%s" "$IMAGE_REPO" "$IMAGE_TAG" "$IMAGE"' "$driver" "$lines" 2>&1
}
check
got="$(drv 'printf "%s" "$IMAGE"')"
[ "$got" = 'ghcr.io/speckit-coder/coder:latest' ] || bad "IMAGE before the .env is read should be the default, got '$got'"
check
got="$(img '')"
[ "$got" = 'ghcr.io/speckit-coder/coder|latest|ghcr.io/speckit-coder/coder:latest' ] || bad "resolve_image with nothing set: '$got'"
check
got="$(img "$(printf 'CODER_IMAGE=registry.example:5000/team/coder\nCODER_IMAGE_TAG=1.4.0')" CODER_IMAGE=session.example/coder CODER_IMAGE_TAG=9.9.9)"
[ "$got" = 'registry.example:5000/team/coder|1.4.0|registry.example:5000/team/coder:1.4.0' ] || bad "resolve_image: the .env should win over the session, got '$got'"
check
got="$(img "$(printf 'CODER_IMAGE=\nCODER_IMAGE_TAG=')" CODER_IMAGE=session.example/coder CODER_IMAGE_TAG=cdh-0.9.1)"
[ "$got" = 'session.example/coder|cdh-0.9.1|session.example/coder:cdh-0.9.1' ] || bad "resolve_image: empty .env values should fall through to the session, got '$got'"
check
got="$(img '' CODER_IMAGE_TAG=1.5.0)"
[ "$got" = 'ghcr.io/speckit-coder/coder|1.5.0|ghcr.io/speckit-coder/coder:1.5.0' ] || bad "resolve_image: a session tag alone should keep the default repository, got '$got'"
check
got="$(img 'CODER_IMAGE=ghcr.io/speckit-coder/coder:1.4.0')" && bad "resolve_image accepted a CODER_IMAGE carrying a tag"
case "$got" in *'repository only'*) ;; *) bad "a CODER_IMAGE carrying a tag was not explained: $got" ;; esac
check
img 'CODER_IMAGE_TAG=not a tag' >/dev/null && bad "resolve_image accepted CODER_IMAGE_TAG 'not a tag'"

# A coder root for the runs below: CODER_REPO points at it, so its .env - and
# nothing in the checkout or the calling shell - decides the image.
proot="$tmp/pull-root"; mkdir -p "$proot"
: > "$proot/docker-compose.yml"
printf 'CODER_IMAGE_TAG=1.4.0\n' > "$proot/.env"
check
got="$(env -i HOME="$tmp/fn-home" PATH="$BASE_PATH" CODER_REPO="$proot" "$BASH_BIN" -c 'source "$0"; load_dotenv; printf "%s" "$IMAGE"' "$driver")"
[ "$got" = 'ghcr.io/speckit-coder/coder:1.4.0' ] || bad "load_dotenv did not resolve IMAGE from the .env: '$got'"

# coder pull, coder pull --tag and coder rebuild, through a docker stub that
# logs every call: what is pulled, and what is printed about it.
phome="$tmp/pull-home"; mkdir -p "$phome"
pull_run() { # coder_main arguments...
    rm -f "$phome/docker.log"
    env -i HOME="$phome" PATH="$BASE_PATH" CODER_REPO="$proot" "$BASH_BIN" -c '
        source "$0"
        docker() {
            printf "%s\n" "$*" >> "$HOME/docker.log"
            case "$1 ${2:-}" in
                "version "*)    printf "27.0.0\n" ;;
                "pull "*)       printf "pulled %s\n" "$2" ;;
                "image inspect") printf "%s\n" "other.example/coder@sha256:beef ghcr.io/speckit-coder/coder@sha256:feed |1.4.0|0.9.1" ;;
            esac
        }
        coder_main "$@"' "$driver" "$@"
}
pulled() { grep '^pull ' "$phome/docker.log" 2>/dev/null | tr '\n' ' '; }
check
out="$(pull_run pull 2>/dev/null)" || bad "coder pull failed"
[ "$(pulled)" = 'pull ghcr.io/speckit-coder/coder:1.4.0 ' ] || bad "coder pull ran: '$(pulled)'"
want='Image      ghcr.io/speckit-coder/coder:1.4.0
Digest     sha256:feed
Version    1.4.0
CDH        0.9.1'
[ "$out" = "$want" ] || { bad "coder pull printed:"; printf '%s\n' "$out" | sed 's/^/      /' >&2; }
check
err="$(pull_run pull --tag 2.0.0 2>&1 >/dev/null)" || bad "coder pull --tag failed"
[ "$(pulled)" = 'pull ghcr.io/speckit-coder/coder:2.0.0 ' ] || bad "coder pull --tag 2.0.0 ran: '$(pulled)'"
case "$err" in *'CODER_IMAGE_TAG=2.0.0'*) ;; *) bad "coder pull --tag did not say how to make new containers use the tag: $err" ;; esac
check
pull_run pull -Tag=2.1.0 >/dev/null 2>&1 || bad "coder pull -Tag=2.1.0 failed"
[ "$(pulled)" = 'pull ghcr.io/speckit-coder/coder:2.1.0 ' ] || bad "coder pull -Tag=2.1.0 ran: '$(pulled)'"
check
err="$(pull_run rebuild 2>&1 >/dev/null)" || bad "coder rebuild failed"
[ "$(pulled)" = 'pull ghcr.io/speckit-coder/coder:1.4.0 ' ] || bad "coder rebuild ran: '$(pulled)'"
[ "$(printf '%s\n' "$err" | head -n 1)" = 'rebuild now pulls the published image; images are built by Coder-Build' ] ||
    bad "coder rebuild did not open with its note: $(printf '%s\n' "$err" | head -n 1)"
check
grep -qE '^(build|buildx) ' "$phome/docker.log" && bad "coder rebuild still runs docker build"
for o in --no-browser --pull --no-cache '--pac-version 1.2' '--codex-version 1.2' '--pwsh-version 7.5' --skip-smoke-test -NoCache; do
    for c in pull rebuild; do
        check
        # shellcheck disable=SC2086
        err="$(pull_run $c $o 2>&1)" && bad "coder $c $o succeeded"
        case "$err" in *'Coder-Build'*) ;; *) bad "coder $c $o was not refused with a pointer to Coder-Build: $err" ;; esac
        [ -z "$(pulled)" ] || bad "coder $c $o still pulled: $(pulled)"
    done
done
check
pull_run pull 1.4.0 >/dev/null 2>&1 && bad "coder pull took a bare argument"
check
pull_run pull --tag 'bad tag' >/dev/null 2>&1 && bad "coder pull --tag accepted 'bad tag'"

# A container is created from IMAGE, pulled first when it is not here, and a
# pull that fails names the image and the login a private package needs.
ensure_run() { # inspect-status pull-status
    rm -f "$phome/docker.log"
    env -i HOME="$phome" PATH="$BASE_PATH" CODER_REPO="$proot" INSPECT="$1" PULL="$2" "$BASH_BIN" -c '
        source "$0"
        docker() {
            printf "%s\n" "$*" >> "$HOME/docker.log"
            case "$1 ${2:-}" in
                "image inspect") return "$INSPECT" ;;
                "pull "*)        return "$PULL" ;;
            esac
        }
        load_dotenv; ensure_image; echo ensured' "$driver" 2>&1
}
check
out="$(ensure_run 0 1)"
[ "$out" = ensured ] && [ -z "$(pulled)" ] || bad "ensure_image pulled an image that is already here: $out / $(pulled)"
check
out="$(ensure_run 1 0)"
case "$out" in *'Pulling ghcr.io/speckit-coder/coder:1.4.0 ...'*ensured) ;; *) bad "ensure_image did not pull a missing image: $out" ;; esac
[ "$(pulled)" = 'pull ghcr.io/speckit-coder/coder:1.4.0 ' ] || bad "ensure_image ran: '$(pulled)'"
check
out="$(ensure_run 1 1)" && bad "ensure_image succeeded although the pull failed"
case "$out" in *'could not pull ghcr.io/speckit-coder/coder:1.4.0'*'docker login ghcr.io'*) ;; *) bad "a failed pull did not name the image and docker login ghcr.io: $out" ;; esac
case "$out" in *ensured*) bad "a failed pull went on to create the container" ;; esac
check
grep -qE '^ +absent\) +ensure_image$' "$driver" || bad "coder no longer pulls a missing image before it creates a container"
check
got="$(drv 'printf "%s %s %s %s" "$(image_registry ghcr.io/speckit-coder/coder)" "$(image_registry localhost:5000/coder)" "$(image_registry team/coder)" "$(image_registry coder)"')"
[ "$got" = 'ghcr.io localhost:5000 docker.io docker.io' ] || bad "image_registry: $got"

# The harness check warns only for an image BELOW CODER_AGENT_HARNESS, and its
# advice is a pull, never a rebuild.
harness_check() { # label want
    env -i HOME="$tmp/fn-home" PATH="$BASE_PATH" LABEL="$1" "$BASH_BIN" -c '
        source "$0"; docker() { printf "%s\n" "$LABEL"; }
        DOTENV_LINES="CODER_AGENT_HARNESS=$1"; check_image_harness' "$driver" "$2" 2>&1
}
check
out="$(harness_check 3 4)"
case "$out" in *'agent harness 3, below CODER_AGENT_HARNESS=4'*'coder pull; coder clean; coder start'*) ;; *) bad "an image below the harness level was not reported: $out" ;; esac
case "$out" in *rebuild*|*Rebuild*) bad "the harness warning still advises a rebuild: $out" ;; esac
check
[ -z "$(harness_check 4 4)" ] || bad "an image at the harness level warned: $(harness_check 4 4)"
check
[ -z "$(harness_check 4 2)" ] || bad "an image above the harness level warned: $(harness_check 4 2)"
check
[ -z "$(harness_check '<no value>' 4)" ] || bad "an unlabelled image warned: $(harness_check '<no value>' 4)"

# nukecoder's images: every tag of IMAGE's repository, untagged leftovers by
# id, and the legacy local coder:* - nothing else.
check
got="$(env -i HOME="$tmp/fn-home" PATH="$BASE_PATH" "$BASH_BIN" -c '
    source "$0"
    docker() { printf "%s\n" "ghcr.io/speckit-coder/coder|latest|1" "ghcr.io/speckit-coder/coder|1.4.0|2" "coder|latest|3" \
                              "postgres|16|4" "ghcr.io/speckit-coder/coder|<none>|5" "ghcr.io/speckit-coder/coder-extra|latest|6" "coder|20260101|7"; }
    coder_images' "$driver")"
want='ghcr.io/speckit-coder/coder:latest|1
ghcr.io/speckit-coder/coder:1.4.0|2
coder:latest|3
5|5
coder:20260101|7'
[ "$got" = "$want" ] || { bad "coder_images got:"; printf '%s\n' "$got" | sed 's/^/      /' >&2; }

# The ancestor filter follows the resolved IMAGE, not a constant.
check
got="$(env -i HOME="$tmp/fn-home" PATH="$BASE_PATH" "$BASH_BIN" -c '
    source "$0"
    docker() { printf "%s\n" "$*" >> "$HOME/ps.log"; }
    mkdir -p "$HOME"; rm -f "$HOME/ps.log"; DOTENV_LINES=CODER_IMAGE_TAG=1.4.0; resolve_image; coder_containers
    grep -o "ancestor=[^ ]*" "$HOME/ps.log"' "$driver")"
[ "$got" = 'ancestor=ghcr.io/speckit-coder/coder:1.4.0' ] || bad "coder_containers filtered on '$got'"

# Nothing builds any more, and nothing tells the user to.
check
hits="$(grep -nE 'docker build|--build-arg|DOCKER_BUILDKIT|Dockerfile|coder rebuild;|coder_build' "$driver" | grep -vE '^[0-9]+:[[:space:]]*#' || true)"
[ -z "$hits" ] || bad "the driver still builds or advises a build: $hits"
check
got="$(drv 'usage_coder' 2>/dev/null)"
case "$got" in *'pull [--tag T]'*) ;; *) bad "coder --help does not list pull [--tag T]" ;; esac
case "$got" in *--no-cache*|*--pac-version*|*' coder rebuild '*) bad "coder --help still lists build options or the rebuild first step" ;; esac
check
drv 'is_command pull && is_command rebuild' || bad "pull and rebuild are not both commands"

# The coder root: docker-compose.yml, and in strict mode .coder-root too.
mkdir -p "$tmp/roots/plain" "$tmp/roots/marked" "$tmp/roots/none"
: > "$tmp/roots/plain/docker-compose.yml"
: > "$tmp/roots/marked/docker-compose.yml"; : > "$tmp/roots/marked/.coder-root"
check
got="$(drv 'for d in plain marked none; do r=; is_coder_root "$1/$d" && r="${r}loose"; is_coder_root "$1/$d" strict && r="${r}strict"; printf "%s:%s " "$d" "${r:--}"; done' "$tmp/roots")"
[ "$got" = 'plain:loose marked:loosestrict none:- ' ] || bad "is_coder_root: $got"
check
out="$(env -i HOME="$tmp/fn-home" PATH="$BASE_PATH" CODER_REPO="$tmp/roots/none" "$BASH_BIN" -c 'source "$0"; resolve_coder_root' "$driver" 2>&1)" &&
    bad "resolve_coder_root accepted a CODER_REPO without docker-compose.yml"
case "$out" in *'CODER_REPO'*'docker-compose.yml'*) ;; *) bad "a bad CODER_REPO was not explained: $out" ;; esac
case "$out" in *Dockerfile*) bad "the CODER_REPO error still talks about a Dockerfile: $out" ;; esac
check
got="$(env -i HOME="$tmp/fn-home" PATH="$BASE_PATH" CODER_REPO="$tmp/roots/plain" "$BASH_BIN" -c 'source "$0"; printf "%s|%s" "$(resolve_coder_root)" "$(dotenv_path)"' "$driver")"
[ "$got" = "$tmp/roots/plain|$tmp/roots/plain/.env" ] || bad "CODER_REPO at a coder root resolved '$got'"

# ------------------------------------------------------------------ install ---
version="$(sed -n "s/^CODER_VERSION='\([^']*\)'.*/\1/p" "$driver" | head -n 1)"

install_as() { # home shell [args...]
    local home="$1" sh="$2"; shift 2
    env -i HOME="$home" PATH="$BASE_PATH" SHELL="$sh" TERM=dumb \
        "$BASH_BIN" "$installer" "$@"
}
run_link() { # home command [args...]
    local home="$1"; shift
    (cd "$tmp/elsewhere" && env -i HOME="$home" PATH="$home/.local/bin:$BASE_PATH" TERM=dumb "$@")
}
mkdir -p "$tmp/elsewhere"

home="$tmp/home1"; mkdir -p "$home"
root="$home/.local/share/posh-codeWrapper/$version"
check
out="$(install_as "$home" /bin/bash 2>&1)" || bad "install-linux.sh failed: $(printf '%s' "$out" | tail -n 5)"

check
for f in bin/coder docker-compose.yml .env.example .coder-root .coder-install.json; do
    [ -f "$root/$f" ] || bad "the install has no $f"
done
[ -x "$root/bin/coder" ] || bad "the installed bin/coder is not executable"
grep -q '"platform": "linux"' "$root/.coder-install.json" || bad "the install marker does not say platform linux"

# Exactly those: the image is pulled, so nothing a build needs travels.
installed_files() { (cd "$1" 2>/dev/null && find . -type f | sed 's|^\./||' | LC_ALL=C sort | tr '\n' ' '); }
payload_want='.coder-install.json .coder-root .env.example bin/coder docker-compose.yml '
check
got="$(installed_files "$root")"
[ "$got" = "$payload_want" ] || bad "the install carries '$got', expected '$payload_want'"

check
case "$out" in *'coder pull'*) ;; *) bad "the installer's closing text does not mention coder pull" ;; esac
case "$out" in *'coder rebuild'*) bad "the installer's closing text still says coder rebuild" ;; esac

# A checkout that still holds the old build inputs - a Dockerfile, dep/docker,
# vision, a shipped coder-harness - installs without any of them.
seeded="$tmp/seeded"
mkdir -p "$seeded/dep/linux/bin" "$seeded/dep/docker" "$seeded/vision" "$seeded/coder-harness"
cp "$installer" "$seeded/"
cp "$driver" "$seeded/dep/linux/bin/coder"
cp "$repo/docker-compose.yml" "$repo/.env.example" "$repo/.coder-root" "$seeded/"
for f in Dockerfile .dockerignore dep/docker/entrypoint.sh vision/package.json coder-harness/index.html; do
    printf 'x\n' > "$seeded/$f"
done
check
seeded_home="$tmp/home-seeded"; mkdir -p "$seeded_home"
sout="$(env -i HOME="$seeded_home" PATH="$BASE_PATH" SHELL=/bin/bash TERM=dumb \
    "$BASH_BIN" "$seeded/install-linux.sh" 2>&1)" || bad "installing the seeded checkout failed: $(printf '%s' "$sout" | tail -n 5)"
got="$(installed_files "$seeded_home/.local/share/posh-codeWrapper/$version")"
[ "$got" = "$payload_want" ] || bad "a checkout holding build inputs installed '$got', expected '$payload_want'"

check
for f in .env dep Dockerfile .dockerignore vision coder-harness install-linux.sh install-macos.sh install-windows.ps1 README.md AGENTS.md docs; do
    [ -e "$root/$f" ] && bad "the install carries $f"
done

state="$home/.config/coder"
check
if [ -f "$repo/.env" ]; then seed="$repo/.env"; else seed="$repo/.env.example"; fi
if [ ! -f "$state/.env" ]; then
    bad "no .env was seeded at $state/.env"
else
    [ "$(cksum < "$seed")" = "$(cksum < "$state/.env")" ] || bad "the seeded .env is not a copy of $(basename "$seed")"
    case "$(ls -l "$state/.env" | cut -c1-10)" in -rw-------) ;; *) bad "the seeded .env is not owner-only (600)" ;; esac
fi
case "$(ls -ld "$state" | cut -c1-10)" in drwx------) ;; *) bad "$state is not owner-only (700)" ;; esac

check
for n in coder killcoder nukecoder; do
    l="$home/.local/bin/$n"
    if [ ! -L "$l" ]; then bad "$l is not a symlink"; continue; fi
    [ "$(readlink "$l")" = "$root/bin/coder" ] || bad "$l points at $(readlink "$l")"
done

check
blocks="$(grep -c '^# >>> coder (install-linux.sh) >>>$' "$home/.bashrc" 2>/dev/null || true)"
[ "$blocks" = 1 ] || bad "~/.bashrc holds $blocks PATH block(s), expected 1"
[ -e "$home/.bash_profile" ] && bad "the installer wrote ~/.bash_profile, which a Linux terminal's shell never reads"

check
out="$(run_link "$home" coder --version 2>&1)"
[ "$out" = "coder $version (Linux)" ] || bad "coder --version via the link said: $out"
check
out="$(run_link "$home" coder --path "$tmp/no-such-folder" status 2>&1)" && bad "coder --path <missing> status succeeded"
case "$out" in *'Folder not found'*) ;; *) bad "the coder link did not reach the driver: $out" ;; esac
check
out="$(run_link "$home" killcoder --hosts 2>&1)" && bad "killcoder --hosts without --remove succeeded"
case "$out" in *'goes with --remove'*) ;; *) bad "the killcoder link did not dispatch to killcoder: $out" ;; esac
check
out="$(run_link "$home" nukecoder --help 2>&1)"
case "$out" in *'nukecoder [--dry-run]'*) ;; *) bad "the nukecoder link did not dispatch to nukecoder: $out" ;; esac
check
out="$(run_link "$home" coder --help 2>&1)"
case "$out" in *'killcoder --remove'*) ;; *) bad "coder --help does not print the roster" ;; esac

# "Any terminal": the shell a Linux terminal emulator starts is interactive
# and NOT a login shell, so it reads ~/.bashrc and nothing else.
check
got="$(env -i HOME="$home" PATH="$BASE_PATH" TERM=dumb "$BASH_BIN" -ic 'command -v coder' 2>/dev/null)"
[ "$got" = "$home/.local/bin/coder" ] || bad "an interactive bash resolves coder to '$got', not the installed link"

check
layout() { # script
    (cd "$tmp/elsewhere" && env -i HOME="$home" PATH="$BASE_PATH" "$BASH_BIN" -c \
        'source "$0"; printf "%s|%s" "$(resolve_coder_root)" "$(dotenv_path)"' "$1")
}
got="$(layout "$home/.local/bin/coder")"
[ "$got" = "$root|$state/.env" ] || bad "the installed copy resolved '$got', expected '$root|$state/.env'"
check
got="$(layout "$driver")"
[ "$got" = "$repo|$repo/.env" ] || bad "the checkout resolved '$got', expected '$repo|$repo/.env'"

# The upgrade path: .env edits survive, stale versions and leftovers are
# swept, and the PATH block is not written twice.
printf 'CODER_PROVIDER=edited-by-test\n' > "$state/.env"
mkdir -p "$home/.local/share/posh-codeWrapper/0.0.1/bin" "$home/.local/share/posh-codeWrapper/.staging-dead"
printf '#!/bin/bash\n' > "$home/.local/share/posh-codeWrapper/0.0.1/bin/coder"
check
out="$(install_as "$home" /bin/bash 2>&1)" || bad "the second install failed: $(printf '%s' "$out" | tail -n 5)"
check
grep -q edited-by-test "$state/.env" || bad "a second install overwrote the per-user .env"
check
[ -e "$home/.local/share/posh-codeWrapper/0.0.1" ] && bad "a second install left another version behind"
[ -f "$root/bin/coder" ] || bad "a second install lost the current version"
left="$(ls -A "$home/.local/share/posh-codeWrapper" | grep -E '^\.(staging|old)-' || true)"
[ -z "$left" ] || bad "the swap left $(echo $left) behind"
check
blocks="$(grep -c '^# >>> coder (install-linux.sh) >>>$' "$home/.bashrc" 2>/dev/null || true)"
[ "$blocks" = 1 ] || bad "after a second install ~/.bashrc holds $blocks PATH block(s)"

# zsh: the block goes to ~/.zshenv, as on the Mac, where it exists.
zsh_bin="$(command -v zsh || true)"
if [ -n "$zsh_bin" ]; then
    home="$tmp/home-zsh"; mkdir -p "$home"
    check
    install_as "$home" "$zsh_bin" >/dev/null 2>&1 || bad "install with SHELL=zsh failed"
    blocks="$(grep -c '^# >>> coder (install-linux.sh) >>>$' "$home/.zshenv" 2>/dev/null || true)"
    [ "$blocks" = 1 ] || bad "with SHELL=zsh, ~/.zshenv holds $blocks PATH block(s), expected 1"
    check
    got="$(env -i HOME="$home" PATH="$BASE_PATH" "$zsh_bin" -c 'command -v coder' 2>/dev/null)"
    [ "$got" = "$home/.local/bin/coder" ] || bad "zsh resolves coder to '$got', not the installed link"
fi

# fish keeps PATH in a universal variable: no file is edited, the command is
# printed instead.
home="$tmp/home-fish"; mkdir -p "$home"
check
out="$(install_as "$home" /usr/bin/fish 2>&1)" || bad "install with SHELL=fish failed"
case "$out" in *'fish_add_path ~/.local/bin'*) ;; *) bad "with SHELL=fish the installer did not print fish_add_path" ;; esac
[ -e "$home/.bashrc" ] || [ -e "$home/.zshenv" ] || [ -e "$home/.config/fish" ] &&
    bad "with SHELL=fish the installer edited a shell file"

# A `coder` this installer did not make is left alone; --force replaces it.
home="$tmp/home2"; mkdir -p "$home/.local/bin"
printf '#!/bin/sh\necho foreign\n' > "$home/.local/bin/coder"
chmod +x "$home/.local/bin/coder"
check
out="$(install_as "$home" /bin/bash 2>&1)"
[ "$(cat "$home/.local/bin/coder")" = "$(printf '#!/bin/sh\necho foreign')" ] || bad "the installer replaced a foreign ~/.local/bin/coder"
case "$out" in *'already exists'*) ;; *) bad "the installer did not say it left a foreign coder alone" ;; esac
check
install_as "$home" /bin/bash --force >/dev/null 2>&1
[ -L "$home/.local/bin/coder" ] || bad "--force did not replace the foreign ~/.local/bin/coder"

# --dry-run changes nothing at all.
home="$tmp/home3"; mkdir -p "$home"
check
install_as "$home" /bin/bash --dry-run >/dev/null 2>&1 || bad "install-linux.sh --dry-run failed"
[ -z "$(ls -A "$home")" ] || bad "--dry-run wrote to HOME: $(ls -A "$home" | tr '\n' ' ')"

# PATH already holding ~/.local/bin means no shell file is touched.
home="$tmp/home4"; mkdir -p "$home"
check
env -i HOME="$home" PATH="$home/.local/bin:$BASE_PATH" SHELL=/bin/bash TERM=dumb "$BASH_BIN" "$installer" >/dev/null 2>&1 ||
    bad "install with ~/.local/bin already on PATH failed"
[ -e "$home/.bashrc" ] && bad "the installer edited ~/.bashrc although ~/.local/bin was already on PATH"

if [ "$fails" -gt 0 ]; then echo "$fails failure(s)" >&2; exit 1; fi
echo "Linux host side: ok ($checks checks)"
