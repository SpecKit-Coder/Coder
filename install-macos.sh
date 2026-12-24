#!/bin/bash
# install-macos.sh - installs the macOS host side for the current user: the
# `coder` driver and the few files it reads beside itself, copied out of this
# checkout. The macOS counterpart of install-windows.ps1, section for
# section: source, install, links, .env, PATH, checks, next.
#
#     ~/.local/share/posh-codeWrapper/<version>/
#         bin/coder              the driver (dep/macos/bin/coder)
#         libexec/coder-browser-broker   the host browser broker, downloaded
#         docker-compose.yml     the compose route to the same image
#         .env.example           the settings template the .env is seeded from
#         .coder-root            marks the folder as a Coder root
#         .coder-install.json    where this copy came from
#     ~/.local/bin/coder, killcoder, nukecoder -> <version>/bin/coder
#     ~/.config/coder/.env       your settings - seeded once, never overwritten
#
# NO PowerShell anywhere: the driver is bash, and so is this. A stock Mac plus
# Docker Desktop is the whole prerequisite list. Written for /bin/bash 3.2.
#
# Nothing is built on this machine: the image is built and published by the
# Coder-Build repository, and `coder pull` (or the first `coder`) fetches it.
# So the install carries no Dockerfile or build context, only what the driver
# reads. Tests, check scripts and docs are for working ON the tool and stay
# behind.
#
# Settings do NOT live in the install folder: every run replaces that folder
# wholesale. The driver reads ~/.config/coder/.env instead, beside its
# state.tsv, and this script seeds it the first time and never again.
#
# Re-running is the upgrade path. The new copy is staged beside the old one and
# swapped in only once it is complete, so a failed run leaves the previous
# install working, and other installed versions are removed.
#
# dep/scripts/check-macos-host.sh runs this against a scratch HOME and checks
# the result, including exactly which files the install carries.
set -euo pipefail

usage() {
    cat <<'EOF'
install-macos.sh [--dry-run] [--force] [--no-broker]

Installs coder, killcoder and nukecoder for the current user, or upgrades them.

  --dry-run   show what would be copied, replaced, linked and seeded, and stop
              there (install-windows.ps1 calls this -WhatIf)
  --force     replace an existing ~/.local/bin/coder (or killcoder, nukecoder)
              that this installer did not create
  --no-broker leave out the browser broker, which lets agents drive Edge on this
              Mac; they use the container's headless Chromium instead
EOF
}

dryrun=0
force=0
broker=1
while [ $# -gt 0 ]; do
    case "$1" in
        -n|--dry-run|-WhatIf|-whatif) dryrun=1 ;;
        -f|--force|-Force) force=1 ;;
        --no-broker) broker=0 ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
    shift
done

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    C_step=$'\033[96m'; C_good=$'\033[32m'; C_say=$'\033[90m'; C_warn=$'\033[93m'; C_off=$'\033[0m'
else
    C_step=''; C_good=''; C_say=''; C_warn=''; C_off=''
fi
step() { printf '\n%s%s%s\n' "$C_step" "$1" "$C_off"; }
good() { printf '  %s%s%s\n' "$C_good" "$1" "$C_off"; }
say()  { printf '  %s%s%s\n' "$C_say" "$1" "$C_off"; }
warn() { printf '%sWARNING: %s%s\n' "$C_warn" "$1" "$C_off" >&2; }
die()  { printf 'install-macos.sh: %s\n' "$1" >&2; exit 1; }
whatif() { say "What if: $1"; }

repo="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
name='posh-codeWrapper'
driver_src="$repo/dep/macos/bin/coder"

# Everything an installed copy needs, as checkout path:installed path. ONE
# list: the copy loop reads it and nothing else decides what ships. All of it
# files: .coder-root and docker-compose.yml make the install folder a coder
# root (the driver's ROOT_MARKER), which is how it finds the per-user .env.
payload=(
    'dep/macos/bin/coder:bin/coder'
    'docker-compose.yml:docker-compose.yml'
    '.env.example:.env.example'
    '.coder-root:.coder-root'
)

# The driver's $INSTALL_MARKER. It is how an installed copy knows it is one,
# and so reads the per-user .env rather than one beside its docker-compose.yml.
marker='.coder-install.json'

copy_payload_item() { # from to
    mkdir -p "$(dirname "$2")"
    cp -p "$1" "$2"
}

json_escape() { # a JSON string body: backslashes, quotes and control characters
    printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | tr -d '\000-\037'
}

# The browser broker is a compiled program, so it is a release of this repository rather than a
# file in it. release.txt pins its version and checksum; the checkout is what vouches for the file.
broker_version='' broker_sum='' broker_file=''
read_broker_pin() {
    local pin="$repo/dep/macos/browser-broker/release.txt" key
    [ "$broker" = 1 ] && [ -f "$pin" ] || return 0
    # A shell under Rosetta calls an Apple silicon Mac x86_64.
    if [ "$(sysctl -n hw.optional.arm64 2>/dev/null || true)" = 1 ]; then key='SHA256_ARM64'; broker_file='coder-browser-broker-osx-arm64'
    else key='SHA256_X64'; broker_file='coder-browser-broker-osx-x64'; fi
    broker_version="$(sed -n 's/^VERSION=//p' "$pin" | tr -d '[:space:]')"
    broker_sum="$(sed -n "s/^$key=//p" "$pin" | tr -d '[:space:]')"
}
broker_matches() { [ "$(shasum -a 256 "$1" 2>/dev/null | cut -d' ' -f1)" = "$broker_sum" ]; }

# Puts the pinned broker at $1. Never fails the install: without it agents use headless Chromium.
broker_fetched=0
install_broker() { # target file
    local f url
    if [ -z "$broker_version" ]; then
        if [ -n "$broker_file" ]; then say "no browser broker has been released for macOS yet; agents will use the container's headless Chromium"; fi
        return 0
    fi
    mkdir -p "$(dirname "$1")"
    for f in "$root"/*/libexec/coder-browser-broker; do
        if [ -f "$f" ] && broker_matches "$f"; then cp "$f" "$1"; chmod 755 "$1"; return 0; fi
    done
    url="${CODER_BROKER_BASE_URL:-https://github.com/SpecKit-Coder/Coder/releases/download}/macos-broker-v$broker_version/$broker_file"
    say "downloading the browser broker $broker_version"
    if ! curl -fsSL --connect-timeout 15 --speed-limit 1024 --speed-time "${CODER_BROKER_STALL_SECONDS:-30}" --retry 2 -o "$1" "$url"; then
        warn "could not download the browser broker from $url. Agents will use the container's headless Chromium; run install-macos.sh again to retry."
    elif ! broker_matches "$1"; then
        warn "the browser broker from $url does not have the pinned checksum, so it was not installed. Agents will use the container's headless Chromium."
    else
        chmod 755 "$1"; broker_fetched=1
        return 0
    fi
    rm -rf "$(dirname "$1")"
}

# ------------------------------------------------------------------ source --
step 'source'
for p in "${payload[@]}"; do
    [ -f "$repo/${p%%:*}" ] || die "${p%%:*} is missing from $repo. Run install-macos.sh from a complete checkout."
done
/bin/bash -n "$driver_src" || die "dep/macos/bin/coder does not parse under /bin/bash."

version="$(sed -n "s/^CODER_VERSION='\([^']*\)'.*/\1/p" "$driver_src" | head -n 1)"
case "$version" in
    ''|*[!0-9.]*) die "cannot read CODER_VERSION from dep/macos/bin/coder (got '$version')" ;;
esac

commit=''
if command -v git >/dev/null 2>&1; then
    if sha="$(git -C "$repo" rev-parse --short HEAD 2>/dev/null)" && [ -n "$sha" ]; then
        commit="$sha"
        # An install from uncommitted changes says so, or the provenance lies.
        if [ -n "$(git -C "$repo" status --porcelain 2>/dev/null)" ]; then commit="$commit+dirty"; fi
    fi
fi
good "$name (macOS) $version from $repo${commit:+ @ $commit}"

# ------------------------------------------------------------- destination --
data_home="${XDG_DATA_HOME:-$HOME/.local/share}"
root="$data_home/$name"
target="$root/$version"
bindir="$HOME/.local/bin"

# Asked of the driver rather than restated here: a seed the driver never reads
# is worse than none. Sourcing it runs no command - it only defines things.
state_dir="$(/bin/bash -c 'source "$1" && printf "%s" "$STATE_DIR"' _ "$driver_src")" ||
    die 'could not read STATE_DIR from dep/macos/bin/coder'

# ----------------------------------------------------------------- install --
step 'install'
read_broker_pin
staging=''
cleanup() { if [ -n "$staging" ] && [ -d "$staging" ]; then rm -rf "$staging"; fi; }
trap cleanup EXIT

if [ -d "$root" ]; then
    # Leftovers from a run that died between staging and swapping.
    for d in "$root"/.staging-* "$root"/.old-*; do
        [ -d "$d" ] || continue
        if [ "$dryrun" = 1 ]; then whatif "remove leftover $d"; else rm -rf "$d"; fi
    done
fi

if [ "$dryrun" = 1 ]; then
    if [ -d "$target" ]; then whatif "replace $target"; else whatif "install $target"; fi
    for p in "${payload[@]}"; do say "    ${p%%:*} -> ${p#*:}"; done
    if [ -n "$broker_version" ]; then say "    browser broker $broker_version (download) -> libexec/coder-browser-broker"; fi
else
    id="$(date +%s)-$$"
    staging="$root/.staging-$id"
    mkdir -p "$staging"
    for p in "${payload[@]}"; do
        copy_payload_item "$repo/${p%%:*}" "$staging/${p#*:}"
    done
    chmod 755 "$staging/bin/coder"
    install_broker "$staging/libexec/coder-browser-broker"
    printf '{\n  "source": "%s",\n  "commit": %s,\n  "version": "%s",\n  "installedAt": "%s",\n  "platform": "macos"\n}\n' \
        "$(json_escape "$repo")" \
        "$(if [ -n "$commit" ]; then printf '"%s"' "$commit"; else printf 'null'; fi)" \
        "$version" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$staging/$marker"

    # The counterpart of install-windows.ps1's Test-ModuleManifest on the
    # staged copy: what is about to go live has to at least parse.
    /bin/bash -n "$staging/bin/coder" || die 'the staged bin/coder does not parse'

    # Swap, keeping the previous copy until the new one is in place.
    old=''
    verb='installed'
    if [ -d "$target" ]; then
        old="$root/.old-$id"
        mv "$target" "$old"
        verb='replaced'
    fi
    if ! mv "$staging" "$target"; then
        if [ -n "$old" ]; then mv "$old" "$target"; fi
        die "could not move the new copy into $target"
    fi
    staging=''
    good "$verb $target"
    if [ -n "$old" ]; then
        # The new copy is already live, so a failure here is housekeeping,
        # not a failed install. The next run sweeps it up.
        rm -rf "$old" || warn "could not remove the previous copy at $old"
    fi
    if [ -x "$target/libexec/coder-browser-broker" ]; then
        # The login item names the program by its full path, which holds the version.
        if [ -f "$HOME/Library/LaunchAgents/com.speckit-coder.browser-broker.plist" ]; then
            "$target/bin/coder" broker autostart on >/dev/null 2>&1 || warn "could not update the browser broker's login item; run: coder broker autostart on"
        fi
        # Not stopped here: that would close the Edge windows it opened.
        if [ "$broker_fetched" = 1 ] && "$target/libexec/coder-browser-broker" health --state-dir "$state_dir/browser" >/dev/null 2>&1; then
            say 'a browser broker is running; coder broker stop, then coder, starts the new one'
        fi
    fi
fi

# One version at a time. Nothing autoloads here the way PowerShell modules do,
# but a stale folder is still a second coder root somebody can end up pointing
# CODER_REPO at.
if [ -d "$root" ]; then
    for d in "$root"/*; do
        [ -d "$d" ] || continue
        v="$(basename "$d")"
        if [ "$v" = "$version" ]; then continue; fi
        case "$v" in ''|*[!0-9.]*) continue ;; esac
        [ -f "$d/bin/coder" ] || continue
        if [ "$dryrun" = 1 ]; then whatif "remove other version $d"; else rm -rf "$d"; say "removed version $v"; fi
    done
fi

# ------------------------------------------------------------------- links --
# Symlinks, not copies: the driver finds its root (and so the .env) by
# resolving its own path through the link, and `ls -l ~/.local/bin/coder` says where the
# code actually lives.
#
# A file that is not OUR link is left alone unless --force: Coder's own CLI
# (coder.com) is also called `coder`, and replacing somebody's tool because it
# shares a name is not an install step.
step 'links'
blocked=0
for n in coder killcoder nukecoder; do
    link="$bindir/$n"
    ours=1
    if [ -L "$link" ]; then
        case "$(readlink "$link")" in "$root"/*) ;; *) ours=0 ;; esac
    elif [ -e "$link" ]; then
        ours=0
    fi
    if [ "$ours" = 0 ] && [ "$force" = 0 ]; then
        warn "$link already exists and was not created by this installer - left alone. Re-run with --force to replace it."
        blocked=1
        continue
    fi
    if [ "$dryrun" = 1 ]; then
        whatif "link $link -> $target/bin/coder"
    else
        mkdir -p "$bindir"
        if [ "$ours" = 0 ]; then rm -f "$link"; fi
        ln -sfn "$target/bin/coder" "$link"
        good "$link -> $target/bin/coder"
    fi
done

# -------------------------------------------------------------------- .env --
step '.env'
env_file="$state_dir/.env"
clone_env="$repo/.env"
if [ ! -f "$env_file" ]; then
    if [ -f "$clone_env" ]; then seed="$clone_env"; else seed="$repo/.env.example"; fi
    if [ "$dryrun" = 1 ]; then
        whatif "seed $env_file from $(basename "$seed")"
    else
        if [ ! -d "$state_dir" ]; then mkdir -p "$state_dir"; chmod 700 "$state_dir"; fi
        cp "$seed" "$env_file"
        # It holds API keys. Owner-only, which is the Unix half of what the
        # Windows installer gets from keeping it out of the OneDrive folder.
        chmod 600 "$env_file"
        good "seeded $env_file from $(basename "$seed")"
        if [ "$seed" != "$clone_env" ]; then
            say 'it is the example file: fill in your provider key before the agent will work'
        fi
    fi
else
    good "$env_file already exists - left as it is"
    if [ -f "$clone_env" ] && ! cmp -s "$clone_env" "$env_file"; then
        # Never merged and never overwritten: either file may be the right
        # one. Saying so is the whole fix for "my .env edit did nothing".
        warn "$clone_env differs from $env_file, and the installed coder reads the second one."
        say 'To make the checkout copy the live one:'
        say "    cp '$clone_env' '$env_file'"
    fi
fi

# -------------------------------------------------------------------- PATH --
# Only when ~/.local/bin is not already on PATH. zsh gets the block in
# ~/.zshenv, which EVERY zsh reads - login, interactive or a script - so the
# commands exist in any terminal and in tooling too. bash gets ~/.bash_profile,
# which is what Terminal.app's login shells read.
step 'PATH'
begin='# >>> coder (install-macos.sh) >>>'
path_edited=0
case ":$PATH:" in
    *":$bindir:"*) good "$bindir is on PATH" ;;
    *)
        case "$(basename "${SHELL:-/bin/zsh}")" in
            zsh)  rc="$HOME/.zshenv" ;;
            bash) rc="$HOME/.bash_profile" ;;
            *)    rc='' ;;
        esac
        if [ -z "$rc" ]; then
            warn "$bindir is not on PATH, and ${SHELL:-your shell} is not one this installer edits. Add it yourself:"
            say "    export PATH=\"\$HOME/.local/bin:\$PATH\""
        elif [ -f "$rc" ] && grep -qF "$begin" "$rc"; then
            good "$rc already puts $bindir on PATH - open a new terminal"
        elif [ "$dryrun" = 1 ]; then
            whatif "add $bindir to PATH in $rc"
        else
            cat >> "$rc" <<'BLOCK'

# >>> coder (install-macos.sh) >>>
# Puts coder, killcoder and nukecoder on PATH. Delete this block to undo.
case ":$PATH:" in
  *":$HOME/.local/bin:"*) ;;
  *) export PATH="$HOME/.local/bin:$PATH" ;;
esac
# <<< coder (install-macos.sh) <<<
BLOCK
            path_edited=1
            good "added $bindir to PATH in $rc"
        fi ;;
esac

# ------------------------------------------------------------------ checks --
step 'checks'
clean=1

if ! command -v docker >/dev/null 2>&1; then
    clean=0
    warn 'docker is not on PATH. Install Docker Desktop before running coder: https://docs.docker.com/desktop/setup/install/mac-install/'
fi

if [ "$blocked" = 1 ]; then clean=0; fi

# The name collision, checked where it bites: which `coder` a terminal would
# actually run. Homebrew's coder.com CLI lives in /opt/homebrew/bin, which a
# `brew shellenv` line usually puts ahead of ~/.local/bin.
case ":$PATH:" in
    *":$bindir:"*)
        first="$(type -P coder 2>/dev/null || true)"
        if [ -n "$first" ] && [ "$first" != "$bindir/coder" ]; then
            clean=0
            warn "'coder' on your PATH resolves to $first, not $bindir/coder:"
            type -a -P coder 2>/dev/null | sed 's/^/      /' >&2 || true
            say "Put $bindir earlier in PATH, or run $bindir/coder by its full path."
        fi ;;
esac

case "$state_dir" in
    *[[:space:]]*)
        clean=0
        warn "$state_dir contains whitespace; ssh cannot use a known_hosts file there. Point XDG_CONFIG_HOME somewhere without a space." ;;
esac

if [ "$clean" = 1 ]; then good 'nothing to report'; fi

# -------------------------------------------------------------------- next --
if [ "$dryrun" = 0 ]; then
    step 'next'
    if [ "$path_edited" = 1 ]; then
        say 'Open a NEW terminal first, so it picks up the PATH change.'
    fi
    cat <<EOF
  In any terminal, from any folder:

      open -e $env_file     # provider key and settings
      coder pull            # fetch the published image (coder also pulls it on first start)
      cd <any folder in your profile>
      coder                 # open a shell in your container, in that folder

  Re-run install-macos.sh after a git pull of this checkout to upgrade the tool. $env_file is never overwritten.
EOF
    /bin/bash -c 'source "$1" && show_splash' _ "$target/bin/coder" || true
    echo
fi
