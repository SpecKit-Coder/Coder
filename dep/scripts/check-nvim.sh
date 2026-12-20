#!/bin/bash
# Regression check: every /opt/nodetools path named in sysinit.vim must be
# backed by a package pinned in the Dockerfile, and the committed lockfile must
# list exactly the plugins sysinit.vim declares.
#
# The failure this prevents, verbatim from a session where the pin was bumped
# and sysinit.vim was not:
#     [LSP] Client 1 quit with exit code 127 and signal 0
#     spawn: /opt/nodetools/bin/typescript-language-server failed
# which reaches the user as "the LSP does not attach" and nothing else. Neither
# coder-verify nor coder-doctor can catch it: both run against a built image,
# and this is a source-tree inconsistency that builds perfectly cleanly.
#
# Registration in this repo is hand-maintained and nothing globs - AGENTS.md
# lists the places a new tool has to be written down - so a cross-check between
# two hand-maintained lists is worth having.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
sysinit="$repo/dep/docker/nvim/sysinit.vim"
lockfile="$repo/dep/docker/nvim/lazy-lock.json"
dockerfile="$repo/Dockerfile"

[ -r "$sysinit" ] || { echo "SKIP: no $sysinit (Task 2 not applied yet)"; exit 0; }

fails=0
bad() { echo "  FAIL  $*" >&2; fails=$((fails+1)); }

# ---------------------------------------------------- 1. LSP binary contract ---
# Every /opt/nodetools/bin/<name> in sysinit.vim must correspond to a package
# named in the Dockerfile's npm install. The map is explicit because the binary
# name and the package name differ for two of the three - which is precisely the
# pair a reader gets wrong.
lsp_pkg_for() {
    case "$1" in
        yaml-language-server)        echo 'yaml-language-server' ;;
        vscode-json-language-server) echo 'vscode-langservers-extracted' ;;
        typescript-language-server)  echo 'typescript-language-server' ;;
        *)                           echo '' ;;
    esac
}
while read -r binname; do
    [ -n "$binname" ] || continue
    pkg="$(lsp_pkg_for "$binname")"
    if [ -z "$pkg" ]; then
        bad "sysinit.vim names /opt/nodetools/bin/$binname, which check-nvim.sh does not know about - add it to lsp_pkg_for and to the Dockerfile"
        continue
    fi
    grep -q "^ *${pkg}@\\\${" "$dockerfile" \
        || bad "sysinit.vim uses $binname but the Dockerfile does not install $pkg@\${...} - the server will be missing at runtime"
done < <(grep -oE "nodebin \.\. '/[a-z0-9-]+'" "$sysinit" | sed "s#.*/##; s#'##")

# The tsserver path is a literal in sysinit.vim and a package name in the
# Dockerfile; nothing else connects them. It travels as
# initializationOptions.tsserver.path (init_options in a vim.lsp.config), NOT as
# the --tsserver-path CLI flag, which typescript-language-server 6.0.0 does not
# have - so match on the option key, not on the old flag name.
if grep -q 'tsserver' "$sysinit"; then
    grep -q "^ *typescript@\\\${TYPESCRIPT_VERSION}" "$dockerfile" \
        || bad "sysinit.vim configures a tsserver path but the Dockerfile does not install typescript@\${TYPESCRIPT_VERSION}"
fi

# --------------------------------------------------- 2. every ARG is pinned ---
# A top-of-file ARG that is not re-declared in nodetools silently unpins - the
# single most common way a new tool loses its pin.
for a in YAML_LS_VERSION VSCODE_LS_VERSION TS_LS_VERSION TYPESCRIPT_VERSION NVIM_VERSION; do
    grep -qE "^ARG ${a}=[0-9]" "$dockerfile" \
        || bad "Dockerfile has no pinned 'ARG ${a}=<version>' at the top of the file"
done
for a in YAML_LS_VERSION VSCODE_LS_VERSION TS_LS_VERSION TYPESCRIPT_VERSION; do
    grep -qE "^ARG ${a}$" "$dockerfile" \
        || bad "Dockerfile never re-declares 'ARG ${a}' inside the nodetools stage - the pin is silently lost"
done
grep -qE "^ARG NVIM_VERSION$" "$dockerfile" \
    || bad "Dockerfile never re-declares 'ARG NVIM_VERSION' inside the neovim stage - the pin is silently lost"
grep -qE "^ARG TARGETARCH$" "$dockerfile" \
    || bad "Dockerfile never declares 'ARG TARGETARCH' - BuildKit will not expose it and the arch case falls to its default"

# ------------------------------------------------- 3. lockfile matches spec ---
if [ -r "$lockfile" ]; then
    if command -v jq >/dev/null 2>&1; then
        if [ "$(jq -r 'length' "$lockfile")" = "0" ]; then
            echo "  note  $lockfile is still the {} seed - generate the real one (docs/tool-neovim.md Task 3 Step 6)"
        else
            for p in lazy.nvim nvim-treesitter nvim-lspconfig; do
                jq -e --arg p "$p" 'has($p)' "$lockfile" >/dev/null \
                    || bad "$lockfile does not pin $p, but sysinit.vim declares it - that plugin resolves a branch head at build time"
            done
            jq -e 'to_entries | all(.value | has("commit"))' "$lockfile" >/dev/null \
                || bad "$lockfile has an entry with no commit - the build is not reproducible"
        fi
    else
        echo "  note  jq not on this host - lockfile cross-check skipped"
    fi
else
    bad "no $lockfile - docs/tool-neovim.md Task 3 Step 1 creates it"
fi

# ------------------------------------------- 4. live validation, if possible ---
# Only when a matching nvim is on PATH. On a Windows host, or before the first
# build, there is nothing to validate against and the greps above are the whole
# of this check.
if ! command -v nvim >/dev/null 2>&1; then
    echo "SKIP: nvim not on PATH - contract greps done, live validation skipped"
    [ "$fails" -eq 0 ] || exit 1
    exit 0
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
# sysinit.vim must PARSE. A syntax error in it breaks every nvim in the image,
# and no bash -n covers Vimscript.
if ! out=$(HOME="$tmp" CODER_NVIM_NO_PLUGINS=1 \
           nvim --headless -i NONE -u "$sysinit" -c 'qa!' 2>&1); then
    bad "sysinit.vim does not parse: $out"
elif [ -n "$out" ]; then
    bad "sysinit.vim parsed but wrote to stderr: $out"
fi

[ "$fails" -eq 0 ] || exit 1
echo "nvim contracts hold"
