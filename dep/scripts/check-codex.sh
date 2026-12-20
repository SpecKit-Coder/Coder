#!/bin/bash
# Regression check: the Codex CLI must install at latest on every build, its two host folders must be
# mounted by every driver, and its credential variables must be on the agent-credential list.
#
# Each of these fails by building cleanly, so neither coder-verify nor coder-doctor can be the check:
# a pin is one ARG edit, a missing registry ADD reuses the cached layer and ships an old "latest", and
# a mount missing from one of four lists leaves the sign-in on container overlay.
#
# Static: greps the repo and runs the drivers' rebuild against a fake docker; needs no Docker and no built image.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
dockerfile="$repo/Dockerfile"
module="$repo/dep/windows/posh-codeWrapper/posh-codeWrapper.psm1"
fails=0
bad() { echo "  FAIL  check-codex: $*" >&2; fails=$((fails+1)); }

grep -qxF 'ARG CODEX_VERSION=latest' "$dockerfile" \
    || bad "the Dockerfile does not declare 'ARG CODEX_VERSION=latest' - the CLI installs at latest on every build and is not pinned"
stage="$(sed -n '/^FROM .* AS nodetools$/,/^FROM /p' "$dockerfile")"
case "$stage" in
    *"
ARG CODEX_VERSION
"*) ;;
    *) bad "the nodetools stage never re-declares 'ARG CODEX_VERSION' - the value above is EMPTY inside the stage" ;;
esac
case "$stage" in
    *'npm install -g @openai/codex@${CODEX_VERSION}'*) ;;
    *) bad "the nodetools stage does not install @openai/codex at \${CODEX_VERSION}" ;;
esac
case "${stage%%npm install -g @openai/codex@*}" in
    *'ADD https://registry.npmjs.org/@openai/codex/${CODEX_VERSION} '*) ;;
    *) bad "the nodetools stage does not ADD the registry document of @openai/codex ahead of its install - a rebuild would reuse the cached layer and ship an old latest" ;;
esac
# Declared after the install, so a level change does not invalidate the codex layer.
case "${stage%%ARG CODER_AGENT_HARNESS*}" in
    *'npm install -g @openai/codex@'*) ;;
    *) bad "the codex install comes after 'ARG CODER_AGENT_HARNESS' - a level change would rebuild its layer" ;;
esac
# A literal version after the @ is a pin. Only the ARG reference is allowed.
if grep -nE '@openai/codex@[0-9]' "$dockerfile" "$repo/docker-compose.yml" "$repo/dep/scripts/build.ps1" >/dev/null 2>&1; then
    bad "a literal @openai/codex version is in the repo - the CLI is never pinned"
fi

home='/home/coder/.codex'
for f in dep/docker/environment Dockerfile; do
    line="$(grep -h 'CODEX_HOME' "$repo/$f" | grep -v '^[[:space:]]*#' || true)"
    [ -n "$line" ] || { bad "$f does not set CODEX_HOME"; continue; }
    case "$line" in *"$home"*) ;; *) bad "$f: CODEX_HOME is not $home" ;; esac
done
line="$(grep -h 'CODEX_HOME' "$repo/dep/docker/profile.d/10-coder.sh" | grep -v '^[[:space:]]*#' || true)"
[ -n "$line" ] || bad "10-coder.sh does not export CODEX_HOME"
case "$line" in
    *'$HOME/.codex'*) ;;
    *) bad "10-coder.sh: CODEX_HOME is not \$HOME/.codex - this layer expands \$HOME and should" ;;
esac

mkdirs="$(sed -n '/mkdir -p \/work/,/chmod 700/p' "$dockerfile")"
for d in .codex .agents; do
    case "$mkdirs" in *"/home/coder/$d"*) ;; *) bad "the Dockerfile mkdir does not create /home/coder/$d" ;; esac
    grep -q "for _d in .*\"/home/\\\$U/$d\"" "$repo/dep/docker/entrypoint.sh" \
        || bad "dep/docker/entrypoint.sh has no ownership repair walk for ~/$d"
done

grep -qE "'cdx' = '1:/home/coder/\.codex'" "$module" || bad "\$script:AgentMounts has no level-1 'cdx' entry for /home/coder/.codex"
grep -qE "'agents' = '1:/home/coder/\.agents'" "$module" || bad "\$script:AgentMounts has no level-1 'agents' entry for /home/coder/.agents"
for driver in dep/macos/bin/coder dep/linux/bin/coder; do
    grep -qxF "    'cdx:1:/home/coder/.codex'" "$repo/$driver" || bad "$driver: AGENT_MOUNTS has no 'cdx:1:/home/coder/.codex'"
    grep -qxF "    'agents:1:/home/coder/.agents'" "$repo/$driver" || bad "$driver: AGENT_MOUNTS has no 'agents:1:/home/coder/.agents'"
done
grep -qE '^ +- ~/\.coder/cdx:/home/coder/\.codex +# level 1$' "$repo/docker-compose.yml" \
    || bad "docker-compose.yml does not mount ~/.coder/cdx at /home/coder/.codex as level 1"
grep -qE '^ +- ~/\.coder/agents:/home/coder/\.agents +# level 1$' "$repo/docker-compose.yml" \
    || bad "docker-compose.yml does not mount ~/.coder/agents at /home/coder/.agents as level 1"

for driver in dep/macos/bin/coder dep/linux/bin/coder; do
    grep -q 'codexversion' "$repo/$driver" || bad "$driver: coder rebuild does not parse --codex-version"
    grep -q -- '--build-arg "CODEX_VERSION=' "$repo/$driver" || bad "$driver: coder rebuild does not pass CODEX_VERSION to docker build"
    grep -q -- '--codex-version V' "$repo/$driver" || bad "$driver: the help does not list --codex-version"
done
for f in dep/scripts/build.ps1 dep/windows/posh-codeWrapper/posh-codeWrapper.psm1; do
    grep -q '\[string\]\$CodexVersion' "$repo/$f" || bad "$f has no -CodexVersion parameter"
    grep -q 'CODEX_VERSION=\$CodexVersion' "$repo/$f" || bad "$f does not pass CODEX_VERSION to docker build"
done
grep -q "'CodexVersion'" "$module" || bad "Invoke-CoderBuild does not forward -CodexVersion to build.ps1"

# The greps above pass when the value lands in the wrong build argument; only the docker argv shows it.
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
build_argv() { # driver option...
    local driver="$1"; shift
    env -i HOME="$scratch" PATH="$PATH" "$BASH" -c '
        source "$0" || exit 99
        assert_docker() { :; }
        resolve_build_root() { printf "/ctx\n"; }
        load_dotenv() { DOTENV_LINES=""; }
        engine_kind() { printf "desktop\n"; }
        docker() { if [ "$1" = build ]; then printf "%s\n" "$@"; fi; }
        coder_build --skip-smoke-test "$@"' "$repo/$driver" "$@" 2>/dev/null
}
for driver in dep/macos/bin/coder dep/linux/bin/coder; do
    for form in '--codex-version 9.8.7' '--codex-version=9.8.7'; do
        # shellcheck disable=SC2086
        argv="$(build_argv "$driver" $form || true)"
        case "$argv" in
            *"--build-arg
CODEX_VERSION=9.8.7
"*) ;;
            *) bad "$driver: 'coder rebuild $form' did not pass --build-arg CODEX_VERSION=9.8.7 to docker build" ;;
        esac
    done
    if argv="$(build_argv "$driver" --continue-version 1.2.3)"; then
        bad "$driver: 'coder rebuild --continue-version' is still accepted"
    fi
    argv="$(build_argv "$driver" || true)"
    case "$argv" in
        *CODEX_VERSION*) bad "$driver: a plain 'coder rebuild' passes a CODEX_VERSION, overriding the Dockerfile's latest" ;;
        *"--target"*) ;;
        *) bad "$driver: a plain 'coder rebuild' never reached docker build" ;;
    esac
    if argv="$(build_argv "$driver" --codex-version)"; then
        bad "$driver: 'coder rebuild --codex-version' with no value did not fail"
    fi
    case "$argv" in *"--target"*) bad "$driver: 'coder rebuild --codex-version' with no value still ran docker build" ;; esac
done

creds="$(sed -n "/^RUN install -d \/usr\/local\/share\/coder/,/agent-credential-env\$/p" "$dockerfile")"
for v in OPENAI_API_KEY CODEX_API_KEY 'CODER_LLM_KEY_*'; do
    case "$creds" in *"'$v'"*) ;; *) bad "the agent-credential-env list does not name '$v'" ;; esac
done

grep -q '^probe codex ' "$repo/dep/docker/bin/coder-verify" || bad "coder-verify does not probe codex --version"
grep -q 'export CODEX_HOME=' "$repo/dep/docker/bin/coder-verify" \
    || bad "coder-verify does not redirect CODEX_HOME - the build would bake a root-owned $home into the image"

grep -q 'command -v codex' "$repo/dep/docker/bin/coder-verify" \
    && grep -q '/usr/local/bin/codex' "$repo/dep/docker/bin/coder-verify" \
    || bad "coder-verify does not assert that codex resolves to the /usr/local/bin/codex launcher"

doctor="$repo/dep/docker/bin/coder-doctor"
grep -qE '^for c in .* codex ' "$doctor" || bad "coder-doctor's toolchain list does not name codex"
grep -q '/opt/nodetools/bin/codex --version' "$doctor" || bad "coder-doctor prints no codex version"
for m in 'codex:$HOME/.codex:cdx' 'codex:$HOME/.agents:agents'; do
    grep -qF "\"$m\"" "$doctor" || bad "coder-doctor's agent mount list does not name $m"
done
grep -q 'CODER_CODEX_ARGS_DIR' "$doctor" || bad "coder-doctor does not look at the rendered args file"

# coder-workspace-mcp, Codex's file and document tools. Each of these also fails by building cleanly: a server
# that is not executable, a reader library or poppler left out, or the coder instructions shipped with CR endings.
[ -f "$repo/dep/docker/bin/coder-workspace-mcp" ] || bad "dep/docker/bin/coder-workspace-mcp does not exist"
[ "$(git -C "$repo" ls-files -s dep/docker/bin/coder-workspace-mcp | cut -c1-6)" = 100755 ] \
    || bad "dep/docker/bin/coder-workspace-mcp is not mode 100755 in git"
sed -n '/^RUN dos2unix/,/&& chmod 644/p' "$dockerfile" | sed -n '/&& chmod +x/,$p' \
    | grep -qE '(^| )/usr/local/bin/coder-workspace-mcp( |$)' \
    || bad "/usr/local/bin/coder-workspace-mcp is not in the Dockerfile's chmod +x list"
sed -n '/^RUN dos2unix/,/&& chmod +x/p' "$dockerfile" | grep -qF '/etc/coder/llm/codex/instructions.md' \
    || bad "the Dockerfile's dos2unix list does not name /etc/coder/llm/codex/instructions.md - a CRLF checkout puts CRs into Codex's prompt"
grep -qE '^ +poppler-utils' "$dockerfile" || bad "the final apt layer does not install poppler-utils"
for m in MAMMOTH EXCELJS JSZIP TURNDOWN_GFM; do
    grep -qE "^ARG ${m}_VERSION=[0-9]" "$dockerfile" || bad "the Dockerfile does not pin ${m}_VERSION"
    sed -n '/^FROM node:.* AS nodetools/,/^FROM /p' "$dockerfile" | grep -qxF "ARG ${m}_VERSION" \
        || bad "the nodetools stage never re-declares 'ARG ${m}_VERSION' - the value is EMPTY inside the stage"
done
grep -q 'mcp_servers.workspace.command' "$repo/dep/docker/bin/coder-render-codex" \
    || bad "coder-render-codex does not register the workspace MCP server"
grep -q 'coder-workspace-mcp' "$repo/dep/docker/bin/coder-verify" || bad "coder-verify does not check coder-workspace-mcp"
grep -q 'coder-workspace-mcp' "$doctor" || bad "coder-doctor does not check coder-workspace-mcp"

if [ "$fails" -ne 0 ]; then echo "check-codex: $fails failure(s)" >&2; exit 1; fi
echo "check-codex: ok"
