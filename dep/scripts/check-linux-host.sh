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
#               including the Linux-only ones: engine detection, the uid build
#               args, the table fallback and the SELinux switch.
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
dockerfile="$repo/Dockerfile"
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

    for pair in 'SecretVarPattern:SECRET_VAR_RE' 'Image:IMAGE' 'PortBase:PORT_BASE' 'PortSpan:PORT_SPAN' \
                'VisionPortBase:VISION_PORT_BASE' 'VisionPortSpan:VISION_PORT_SPAN' \
                'VisionMount:VISION_MOUNT'; do
        check
        want="$(sed -n "s/^\\\$script:${pair%%:*} *= *'\{0,1\}\([^' ]*\)'\{0,1\} *\$/\1/p" "$module" | head -n 1)"
        got="$(drv "printf '%s' \"\$${pair#*:}\"")"
        if [ -z "$want" ] || [ "$want" != "$got" ]; then
            bad "\$script:${pair%%:*} is '$want' in the psm1 but ${pair#*:} is '$got' in the driver"
        fi
    done

    check
    want="$(sed -n "s/^ *@{ Cmd = 'coder list'; *Text = '\(.*\)' },\{0,1\} *\$/\1/p" "$module")"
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

# What the driver reads off the image and passes to the build. Two files, one
# contract: rename the label or the arg on one side and the uid check turns
# into a warning that fires for everyone, or a build arg nothing declares.
check
final="$(sed -n '/^FROM .* AS final$/,$p' "$dockerfile")"
for want in 'ARG CODER_UID=1001' 'ARG CODER_GID=1001' 'LABEL coder.uid="${CODER_UID}" coder.gid="${CODER_GID}"' \
            'XDG_RUNTIME_DIR=/run/user/${CODER_UID}' 'XDG_RUNTIME_DIR=\"/run/user/${CODER_UID}\"'; do
    case "$final" in *"$want"*) ;; *) bad "the Dockerfile's final stage lacks: $want" ;; esac
done
grep -q 'coder\.uid' "$driver" || bad "the driver no longer reads the coder.uid label"
check
case "$final" in *'LABEL coder.harness="${CODER_AGENT_HARNESS}"'*) ;; *) bad "the Dockerfile's final stage lacks the coder.harness label" ;; esac
grep -q 'coder\.harness' "$driver" || bad "the driver no longer reads the coder.harness label"
grep -q 'CODER_AGENT_HARNESS: "${CODER_AGENT_HARNESS:-1}"' "$compose" || bad "docker-compose.yml does not pass CODER_AGENT_HARNESS to the build"
check
grep -q 'CODER_UID: "${CODER_UID:-1001}"' "$compose" || bad "docker-compose.yml does not pass CODER_UID to the build"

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
# but 1-4 refused before it reaches a build or a container.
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
    KEY_NAME=n KEY_SAFE=n KEY_PATH=/p KEY_HASH=h KEY_MOUNT=/work/p
    DOTENV_LINES=CODER_AGENT_HARNESS=2
    new_container 22000 key 0 24000
    grep -A1 -x -- --volume "$HOME/run.argv" | grep "/\.coder/"
    ls "$HOME/.coder"' "$driver" 2>&1)"
want="$tmp/mount-home/.coder/cdx:/home/coder/.codex
$tmp/mount-home/.coder/agents:/home/coder/.agents
$tmp/mount-home/.coder/cop:/home/coder/.copilot
$tmp/mount-home/.coder/vision/n:/data/vision
agents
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
    KEY_NAME=n KEY_SAFE=n KEY_PATH=/p KEY_HASH=h KEY_MOUNT=/work/p
    DOTENV_LINES=CODER_AGENT_HARNESS=2
    AGENT_MOUNTS=(cld:4:/w cop:2:/x agents:1:/y)
    new_container 22000 key 0 24000
    grep -A1 -x -- --volume "$HOME/run.argv" | grep "/\.coder/" | grep -v /data/vision' "$driver" 2>&1)"
want="$tmp/mount-shuffled/.coder/cop:/x
$tmp/mount-shuffled/.coder/agents:/y"
[ "$got" = "$want" ] || bad "new_container mounts by position, not by the level tag: $(echo $got)"

# Every container gets its own Vision data folder, whatever the level, and the
# folder exists before docker run is asked to mount it.
check
got="$(env -i HOME="$tmp/vision-mount-home" PATH="$BASE_PATH" "$BASH_BIN" -c '
    source "$0"
    docker() { printf "%s\n" "$@" > "$HOME/run.argv"; if [ -d "$HOME/.coder/vision/$KEY_NAME" ]; then echo existed > "$HOME/existed"; fi; }
    KEY_NAME=coder-demo-0000abcd KEY_SAFE=demo KEY_PATH=/p KEY_HASH=h KEY_MOUNT=/work/demo
    DOTENV_LINES=CODER_AGENT_HARNESS=1
    new_container 22000 key 0 24123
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
    KEY_NAME=n KEY_SAFE=n KEY_PATH=/p KEY_HASH=h KEY_MOUNT=/work/p
    DOTENV_LINES=CODER_AGENT_HARNESS=1
    new_container 22000 key 0 24123
    awk "p { print p \" \" \$0 } { p = (\$0 ~ /^--/) ? \$0 : \"\" }" "$HOME/run.argv" | grep 24123' "$driver" 2>&1)"
want='--label coder.vision.port=24123
--publish 127.0.0.1:24123:9999
--env VISION_PUBLIC_PORT=24123'
[ "$got" = "$want" ] || bad "new_container's Vision arguments: $(echo $got)"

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
got="$(awk -F '\t' '{ print $1 ":" NF ":" $NF }' "$sfile" | LC_ALL=C sort | tr '\n' ' ')"
[ "$got" = '0000002a:7:24043 0000002b:7:24042 0000002c:6:2026-01-01T00:00:00Z ' ] || bad "state_put rewrote state.tsv as: $got"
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
want='CONTAINER STATUS PORT VISION PATH
coder-pipe-0000002a Up 3 minutes 22042 http://localhost:24042 /srv/a|b/c d|
coder-gone-0000002b Exited (0) 1 hour ago - - -'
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
    coder_key "$PWD"
    v="$HOME/.coder/vision/$KEY_NAME"
    mkdir -p "$v" "$HOME/.coder/cdx"
    echo kept > "$v/vision.db"
    echo kept > "$HOME/.coder/cdx/config.toml"
    coder_main clean
    nuke_coder --force
    cat "$v/vision.db" "$HOME/.coder/cdx/config.toml"' "$driver" 2>&1 | tail -n 2)"
[ "$got" = 'kept
kept' ] || bad "clean and nukecoder should leave ~/.coder alone, got: $(echo $got)"

# Identity.
key_name() { env -i HOME="$tmp/fn-home" PATH="$BASE_PATH" "$BASH_BIN" -c 'source "$0"; coder_key "$1"; printf "%s" "$KEY_NAME"' "$driver" "$1"; }
mkdir -p "$tmp/keys/My App!!" "$tmp/keys/---" "$tmp/keys/_under"
check
key_all='coder_key "$1"; printf "%s %s %s %s %s" "$KEY_NAME" "$KEY_HASH" "$KEY_BASEPORT" "$KEY_MOUNT" "$KEY_VISION_BASEPORT"'
a="$(drv "$key_all" "$tmp/keys/My App!!")"
b="$(drv "$key_all" "$tmp/keys/My App!!")"
[ -n "$a" ] && [ "$a" = "$b" ] || bad "coder_key is not deterministic: '$a' vs '$b'"
set -- $a
case "$1" in coder-my-app-[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;; *) bad "unexpected container name '$1'" ;; esac
if [ "${3:-0}" -lt 22000 ] || [ "${3:-0}" -ge 24000 ]; then bad "base port ${3:-} is outside 22000-23999"; fi
[ "${4:-}" = /work/my-app ] || bad "unexpected mount '${4:-}'"
check
if [ "${5:-0}" -lt 24000 ] || [ "${5:-0}" -ge 26000 ]; then bad "Vision base port ${5:-} is outside 24000-25999"; fi
[ "$(( ${5:-0} - 24000 ))" = "$(( ${3:-0} - 22000 ))" ] || bad "Vision base port ${5:-} does not take the SSH base port's offset (${3:-})"

# The hash tool is not part of the answer: sha256sum and shasum agree.
check
want="$(printf '%s' "$tmp/keys/_under" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-8)"
case "$(key_name "$tmp/keys/_under")" in *"-$want") ;; *) bad "coder_key's hash is not SHA-256 of the physical path" ;; esac

check
case "$(key_name "$tmp/keys/---")" in coder-root-*) ;; *) bad "a leaf of only dashes should be named 'root'" ;; esac
check
case "$(key_name "$tmp/keys/_under")" in coder-p_under-*) ;; *) bad "a leaf starting with '_' should get the 'p' prefix" ;; esac

check
ln -s "$tmp/keys/_under" "$tmp/keys/alias"
[ "$(key_name "$tmp/keys/alias")" = "$(key_name "$tmp/keys/_under")" ] ||
    bad "a symlinked path got a different container than the folder it points at"

# Case: two folders on Linux, so two containers. Only where the filesystem can
# hold both - a Mac's default volume folds them into one folder.
mkdir -p "$tmp/case/App" "$tmp/case/app"
if [ "$(ls "$tmp/case" | wc -l | tr -d ' ')" = 2 ]; then
    check
    [ "$(key_name "$tmp/case/App")" != "$(key_name "$tmp/case/app")" ] ||
        bad "App and app are two folders here but got one container"
fi

check
out="$(env -i HOME="$tmp/fn-home" PATH="$BASE_PATH" "$BASH_BIN" -c 'source "$0"; coder_key "$1"' "$driver" "$tmp/no-such-folder" 2>&1)" &&
    bad "coder_key accepted a missing folder"
case "$out" in *'Project folder not found'*) ;; *) bad "a missing folder did not say 'Project folder not found': $out" ;; esac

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
# rootless cases decide whether a rebuild can help at all.
check
got="$(drv 'for s in "Docker Desktop|name=seccomp,profile=unconfined name=cgroupns" \
                     "Ubuntu 24.04.1 LTS|name=seccomp,profile=builtin name=rootless name=cgroupns" \
                     "Debian GNU/Linux 12 (bookworm)|name=apparmor name=seccomp,profile=builtin" \
                     "" "|"; do printf "%s " "$(engine_kind_of "$s")"; done')"
[ "$got" = 'desktop rootless engine unknown unknown ' ] || bad "engine_kind_of: $got"

# The uid build args: only a native engine and a regular-user uid get them.
check
got="$(drv 'uid_build_args engine 1000 1000 | tr "\n" " "')"
[ "$got" = '--build-arg CODER_UID=1000 --build-arg CODER_GID=1000 ' ] || bad "uid_build_args engine 1000: '$got'"
for c in 'engine 0 0' 'engine 999 999' 'engine 70000 1000' 'engine 1000 70000' 'engine x 1000' 'desktop 1000 1000' 'rootless 1000 1000' 'unknown 1000 1000'; do
    check
    got="$(drv "uid_build_args $c")"
    [ -z "$got" ] || bad "uid_build_args $c should build the default image, got '$got'"
done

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
for f in bin/coder Dockerfile .dockerignore .env.example .coder-install.json; do
    [ -f "$root/$f" ] || bad "the install has no $f"
done
[ -x "$root/bin/coder" ] || bad "the installed bin/coder is not executable"
grep -q '"platform": "linux"' "$root/.coder-install.json" || bad "the install marker does not say platform linux"

check
n=0
copies_vision=0
while read -r src; do
    n=$((n + 1))
    [ -e "$root/$src" ] || bad "the installed build context lacks $src"
    if [ "$src" = vision/ ]; then copies_vision=1; fi
done < <(awk '/^[[:space:]]*COPY[[:space:]]/ {
            if ($0 ~ /--from=/) next
            k = 0
            for (i = 2; i <= NF; i++) if ($i !~ /^--/) w[++k] = $i
            for (i = 1; i < k; i++) print w[i]
            delete w
         }' "$root/Dockerfile")
[ "$n" -ge 10 ] || bad "found only $n COPY sources - suspect the parser before the Dockerfile"
[ "$copies_vision" = 1 ] || bad "the Dockerfile no longer COPYs vision/ from the build context, so the check above no longer covers it"

# Vision ships as sources: its dependencies and build output are rebuilt in the image. A checkout that
# has been built and tested carries that output and a fresh one does not, so the install of the real
# checkout cannot show that the installer leaves it behind; a seeded copy of the payload can.
vision_build_dirs='node_modules dist .turbo test-results playwright-report'
vision_leaks() { # folder: every build-output directory under it
    find "$1" \( -name node_modules -o -name dist -o -name .turbo -o -name test-results -o -name playwright-report \) -type d 2>/dev/null
}

check
for f in package.json pnpm-lock.yaml pnpm-workspace.yaml .npmrc; do
    [ -f "$root/vision/$f" ] || bad "the install has no vision/$f"
done
[ -x "$root/vision/bin/vision" ] || bad "the installed vision/bin/vision is not executable"
if command -v git >/dev/null 2>&1 && git -c safe.directory='*' -C "$repo" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    while IFS= read -r -d '' f; do
        [ -f "$repo/$f" ] || continue
        [ -f "$root/$f" ] || bad "the install lacks $f, which the checkout tracks"
    done < <(git -c safe.directory='*' -C "$repo" ls-files -z vision)
fi
check
leaks="$(vision_leaks "$root/vision")"
[ -z "$leaks" ] || bad "the install carries Vision build output: $(printf '%s' "$leaks" | tr '\n' ' ')"

seeded="$tmp/seeded"
mkdir -p "$seeded/dep/linux/bin" "$seeded/dep/docker" "$seeded/vision/bin" "$seeded/vision/apps/server/src" \
    "$seeded/vision/apps/web/src" "$seeded/vision/apps/web/test-results" "$seeded/vision/apps/web/.turbo" \
    "$seeded/vision/apps/server/dist" "$seeded/vision/apps/server/node_modules/.bin" "$seeded/vision/node_modules/left-pad" \
    "$seeded/vision/packages/models/dist" "$seeded/vision/tooling/e2e/playwright-report" "$seeded/vision/.turbo"
cp "$installer" "$seeded/"
cp "$driver" "$seeded/dep/linux/bin/coder"
cp "$repo/Dockerfile" "$repo/.dockerignore" "$repo/.env.example" "$seeded/"
printf 'x\n' > "$seeded/dep/docker/entrypoint.sh"
printf '{}\n' > "$seeded/vision/package.json"
printf 'engine-strict=true\n' > "$seeded/vision/.npmrc"
printf '#!/bin/sh\n' > "$seeded/vision/bin/vision"
chmod +x "$seeded/vision/bin/vision"
printf 'export {};\n' > "$seeded/vision/apps/server/src/main.ts"
printf 'export {};\n' > "$seeded/vision/apps/web/src/distribution.ts"
for f in apps/web/test-results/.last-run.json apps/web/.turbo/turbo-build.log apps/server/dist/main.js \
         apps/server/node_modules/.bin/tsc node_modules/left-pad/index.js packages/models/dist/index.js \
         tooling/e2e/playwright-report/index.html .turbo/cache.json; do
    printf 'x\n' > "$seeded/vision/$f"
done
check
leaks="$(vision_leaks "$seeded/vision")"
for n in $vision_build_dirs; do
    case "$leaks" in */"$n"*) ;; *) bad "vision_leaks does not see a $n directory that the seeded checkout holds, so the check above proves nothing about it" ;; esac
done

check
seeded_home="$tmp/home-seeded"; mkdir -p "$seeded_home"
out="$(env -i HOME="$seeded_home" PATH="$BASE_PATH" SHELL=/bin/bash TERM=dumb \
    "$BASH_BIN" "$seeded/install-linux.sh" 2>&1)" || bad "installing the seeded checkout failed: $(printf '%s' "$out" | tail -n 5)"
got="$(cd "$seeded_home/.local/share/posh-codeWrapper/$version/vision" 2>/dev/null && find . -type f | sed 's|^\./||' | LC_ALL=C sort)"
want=".npmrc
apps/server/src/main.ts
apps/web/src/distribution.ts
bin/vision
package.json"
[ "$got" = "$want" ] || bad "a checkout holding build output installed vision/ as: $(printf '%s' "$got" | tr '\n' ' '), expected only its sources"

check
for n in $vision_build_dirs; do
    grep -qxF "**/$n/" "$repo/.dockerignore" || bad ".dockerignore does not exclude **/$n/, so a build from a checkout would send it to the daemon"
done

check
for f in .env dep/linux dep/macos dep/windows dep/scripts install-linux.sh install-macos.sh install-windows.ps1 README.md AGENTS.md docs; do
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
case "$out" in *'Project folder not found'*) ;; *) bad "the coder link did not reach the driver: $out" ;; esac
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
        'source "$0"; printf "%s|%s" "$(resolve_build_root)" "$(dotenv_path)"' "$1")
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
