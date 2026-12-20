#!/bin/bash
# Regression check: the agy build must install the newest release on every
# build, the binary must be reachable, and its state must still land on a
# volume.
#
# None of these is visible from a built image, which is what coder-verify and
# coder-doctor look at - every one of them BUILDS CLEANLY:
#
#   latest - the agent CLIs are never pinned: a rebuild is how they update. This
#   release channel serves only its newest build and names it in a per-platform
#   manifest, so the stage ADDs that manifest - its content changes with every
#   release, which is what invalidates the cached download layer - and reads the
#   tarball URL and SHA-512 out of it. Re-pin the release path, or drop the ADD,
#   and the image still builds: it ships an old agent for as long as that layer
#   is cached.
#
#   the symlink - /opt is on none of the three PATH layers, by design, so the
#   symlink into /usr/local/bin is the whole of the exposure. Drop it and the
#   ~214MB binary still ships and nothing can reach it.
#
#   ~/.gemini - agy's state path is not movable (eleven environment variables
#   were measured and none of them moves it; docs/tool-antigravity.md U4), so
#   the wrappers' bind mount of ~/.coder/agy is the only thing keeping the
#   sign-in off container overlay. Without it `coder clean` discards it and
#   nothing fails at the time.
#
# Assertions are scoped to the antigravity STAGE wherever the Dockerfile is
# involved. A whole-file grep cannot tell the stage's ADD from one that drifted
# into `final`, which is the exact failure being guarded.
#
# Some patterns here are deliberately EXACT - the manifest path, the `install`
# flag order. Each of those fails loudly the moment someone edits the line,
# which is a two-minute fix, and none of them can pass while the thing it
# describes is broken. Do not loosen them into something that can.
#
# Static: greps the repo, needs no Docker and no built image.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
dockerfile="$repo/Dockerfile"
entry="$repo/dep/docker/entrypoint.sh"
module="$repo/dep/windows/posh-codeWrapper/posh-codeWrapper.psm1"
seed="$repo/dep/docker/antigravity/settings.json"
nl=$'\n'
fails=0
bad() { echo "  FAIL  check-antigravity: $*" >&2; fails=$((fails+1)); }

# The stage, extracted once. Same idiom as check-copilot.sh, for the same
# reason - and note `case` rather than `grep -q` throughout below: `x | grep -q`
# under `set -o pipefail` reports a failure on a CORRECT tree as soon as the
# producer outlives grep's first match (SIGPIPE, 141). That trap has bitten this
# family of scripts twice; see AGENTS.md.
stage="$(sed -n '/^FROM .* AS antigravity$/,/^FROM /p' "$dockerfile")"
[ -n "$stage" ] \
    || bad "the Dockerfile has no 'FROM ... AS antigravity' stage - everything below is checking a stage that is not there"

# ---------------------------------------------------------------- 1. latest ---
# A version, build id or digest ARG is a pin. The release path IS the version
# here - there is no version flag to pass this CLI - so any of them coming back
# means the agent stops updating on rebuild.
case "$(grep -E '^ARG AGY_' "$dockerfile" || true)" in
    '') ;;
    *) bad "the Dockerfile declares an AGY_ ARG - agy installs at latest from the channel's manifest and is not pinned" ;;
esac

# TARGETARCH picks the manifest: BuildKit provides it, but only to a stage that
# declares it. A stage that does not silently takes the amd64 manifest on every
# platform. Scoped to the stage for that reason - five other stages declare it
# and would satisfy a file-wide grep.
case "$stage" in
    *"${nl}ARG TARGETARCH${nl}"*) ;;
    *) bad "the antigravity stage does not declare 'ARG TARGETARCH' - it would take the amd64 manifest on arm64 too" ;;
esac

# The manifest ADD, one per platform through TARGETARCH. Its content changes
# with each release, so it must come BEFORE the RUN that reads it: after it, or
# gone, the download layer is cached and the build ships an old agent.
case "${stage%%jq -er .url*}" in
    *"${nl}ADD https://"*'/manifests/linux_${TARGETARCH:-amd64}.json /tmp/agy.json'*) ;;
    *) bad "the antigravity stage does not ADD its per-platform manifest ahead of the RUN that reads it - a rebuild would reuse the cached download and ship an old agent" ;;
esac

# ------------------------------------------- 2. the manifest drives the install ---
# The URL and the digest both come out of the manifest, so the digest can never
# be a platform or a build behind the tarball it checks.
case "$stage" in
    *'AGY_URL="$(jq -er .url /tmp/agy.json)"'*) ;;
    *) bad "the antigravity stage no longer reads the tarball URL from the manifest with 'jq -er .url /tmp/agy.json' - the release path would be fixed in the file instead of following the channel" ;;
esac
case "$stage" in
    *'AGY_SHA="$(jq -er .sha512 /tmp/agy.json)"'*) ;;
    *) bad "the antigravity stage no longer reads the digest from the manifest with 'jq -er .sha512 /tmp/agy.json'" ;;
esac
case "$stage" in
    *'wget -qO /tmp/agy.tar.gz "${AGY_URL}"'*) ;;
    *) bad "the antigravity stage does not download \${AGY_URL} to /tmp/agy.tar.gz" ;;
esac

# --------------------------------------------------------------- 3. checksum ---
# The channel PUBLISHES a sha512 per platform and its own installer aborts on a
# mismatch, so dropping the check is a downgrade.
case "$stage" in
    *'"${AGY_SHA}  /tmp/agy.tar.gz" | sha512sum -c'*) ;;
    *) bad "sha512sum is no longer fed \${AGY_SHA} against the downloaded tarball - an empty or renamed variable makes the check a no-op that still exits 0; see docs/tool-antigravity.md" ;;
esac

# ---------------------------------------------------------------- 4. reachable ---
# Spacing is deliberately loose in these three: the COPY block is column-aligned
# and gets re-padded whenever an entry is added to it.
grep -qE '^COPY --from=antigravity +/opt/antigravity +/opt/antigravity *$' "$dockerfile" \
    || bad "final no longer COPYs /opt/antigravity from the antigravity stage - agy would not be in the image at all"
grep -qE 'ln -s +/opt/antigravity/agy +/usr/local/bin/agy' "$dockerfile" \
    || bad "/opt/antigravity/agy is not symlinked into /usr/local/bin - /opt is on NONE of the three PATH layers, so the binary would ship unreachable"
grep -qE '^COPY +dep/docker/antigravity/settings\.json +/opt/antigravity/settings\.json *$' "$dockerfile" \
    || bad "the settings seed is not staged at /opt/antigravity/settings.json - it cannot be baked into ~/.gemini, which is a host bind mount, so the entrypoint has nothing to install from"

# ----------------------------------------------------- 5. state on the host ---
# ~/.gemini is only persistent while the wrappers bind-mount ~/.coder/agy there.
# Cross-check the module's table rather than trusting the string.
grep -qE "'agy' = '[1-4]:/home/coder/.gemini'" "$module" \
    || bad "\$script:AgentMounts no longer mounts ~/.coder/agy at /home/coder/.gemini - the sign-in would sit on container overlay and be discarded by the next 'coder clean'"
# The deep ownership reclaim. MEASURED: agy writes ~330KB across conversations/,
# log/, cache/, brain/ and crashes/, SEVERAL levels down, and a `docker exec`
# without -u coder does it as root - on the host folder, where a root-owned file
# outlives the container, the rebuild and `coder clean`.
grep -q 'for _d in .*"/home/\$U/\.gemini"' "$entry" \
    || bad "dep/docker/entrypoint.sh has no deep ownership walk for ~/.gemini - a root-written file several levels down would outlive the container, the rebuild and 'coder clean'"

# ----------------------------------------------------- 6. settings installed once ---
# Install-if-absent, NOT refresh-every-boot: agy has a single settings path, so
# the image's copy is a SEED and the user's edits must survive a rebuild - and
# agy rewrites a valid settings.json pretty-printed after a run, so a boot-time
# copy would be undoing the tool's own file. The codex rendering,
# redone on every boot further down the entrypoint, is the opposite case,
# which is how this gets "fixed" in the wrong direction.
[ -r "$seed" ] \
    || bad "dep/docker/antigravity/settings.json is missing - the Dockerfile COPYs it and the build would fail, but the seed is also parsed here because malformed JSON there is NON-FATAL at run time: agy logs, uses defaults and never says so"
if [ -r "$seed" ] && command -v jq >/dev/null 2>&1; then
    jq -e . "$seed" >/dev/null 2>&1 \
        || bad "dep/docker/antigravity/settings.json is not valid JSON - agy would silently fall back to defaults and never rewrite the file"
fi
grep -q '_agys="/home/\$U/\.gemini/antigravity-cli/settings\.json"' "$entry" \
    || bad "dep/docker/entrypoint.sh no longer installs the seed at ~/.gemini/antigravity-cli/settings.json - that is the ONE path agy reads"
grep -q 'install -m 0644 /opt/antigravity/settings\.json' "$entry" \
    || bad "dep/docker/entrypoint.sh does not 'install' the seed from /opt/antigravity/settings.json"
grep -q 'chown \$U:\$U .*"\$_agys"' "$entry" \
    || bad "dep/docker/entrypoint.sh does not hand the seed to \$U - it runs as ROOT, so the file would stay root-owned in the user's host folder"
grep -q '! -e "\$_agys"' "$entry" \
    || bad "the agy settings install is not guarded install-if-absent - a boot-time refresh would overwrite the user's file and fight agy, which rewrites it itself after every run"
grep -q '! -L "\$_agys"' "$entry" \
    || bad "the agy settings install tests only '! -e', which FOLLOWS a symlink - a user who pointed that path at a not-yet-existing file in their project mount gets the link silently replaced by a regular file"

# --------------------------------------------- 7. the updater's containment ---
# /opt/antigravity must stay root-owned and unwritable by `coder`. MEASURED
# (docs/tool-antigravity.md, "The self-updater checks writability first" and
# U3): the updater pre-checks the install DIRECTORY for writability and skips
# itself when it cannot write, and no flag, environment variable or config key
# turns it off - seventeen flag spellings and every ANTIGRAVITY_*/AGY_*/GEMINI_*/
# GOOGLE_* string in the binary were tried. That directory's mode IS the off
# switch, so it is worth one assertion in a static check.
#
# The INODE that decides is the DIRECTORY, not the binary: replacing a file
# needs write permission on its PARENT. `RUN chmod 0775 /opt/antigravity` with
# `agy` left 0755 root:root re-opens the update path while every `ls -l` of the
# binary still looks right - which is why this scans modes on the path itself,
# not only on `agy`.
#
# WHAT THIS CANNOT SEE, stated so nobody mistakes it for a guarantee. It reads
# the Dockerfile's own physical lines, so it catches a chmod, a chown, a
# --chown or an `install -d -m` that NAMES this path - the shapes the review
# that prompted it named. It cannot see a `chmod -R o+w /opt`, a mode built
# from a variable, a change made by a base image, or anything the entrypoint
# does at boot. coder-doctor's "agy (antigravity)" section is the half that
# tests the LIVE directory in a running container, and the two are deliberately
# different tests rather than one duplicated one.
#
# Scoped to the Dockerfile ON PURPOSE. dep/docker/entrypoint.sh names this path too,
# to install /opt/antigravity/settings.json into ~/.gemini and chown it to
# `coder` - lines whose SOURCE is /opt. Reading ownership off a line like that
# says nothing about /opt's own mode, and would make this check fail on a
# correct tree.

# True (0) when an octal or symbolic mode grants write to group, other or all.
agy_mode_grants_write() {
    _m="$1"
    case "$_m" in
        *[!0-7]*)
            # Symbolic. `u+w` is harmless on a root-owned path; g, o and a are
            # not, and a bare `+w` is `a+w` masked by umask, which is not a
            # guarantee of anything.
            case "$_m" in
                *[goa]*[+=]*w* | [+=]*w*) return 0 ;;
                *) return 1 ;;
            esac ;;
        *)
            # Octal, left-padded the way chmod pads it: the last two digits are
            # group and other, and 2/3/6/7 each carry the write bit.
            while [ "${#_m}" -lt 3 ]; do _m="0$_m"; done
            case "$_m" in *[2367]?) return 0 ;; esac
            case "$_m" in *[2367]) return 0 ;; esac
            return 1 ;;
    esac
}

# `set -f` because these lines are walked word by word and the Dockerfile is
# full of `*`; unglobbed, a `case *)` branch would expand against the cwd.
set -f
while IFS= read -r ln; do
    # Comments name this path constantly and are not instructions.
    case "${ln#"${ln%%[![:space:]]*}"}" in \#*) continue ;; esac
    expect=""
    for w in $ln; do
        case "$expect" in
            mode)
                case "$w" in -*) continue ;; esac
                if agy_mode_grants_write "$w"; then
                    bad "the Dockerfile sets mode '$w' on a line naming /opt/antigravity - that grants write outside root, and the updater's pre-check is a writability test on the install DIRECTORY, so this silently re-opens the self-update path: '$ln'"
                fi
                expect=""; continue ;;
            owner)
                case "$w" in -*) continue ;; esac
                case "$w" in
                    root | root:root | root: | 0 | 0:0) ;;
                    *) bad "the Dockerfile chowns a path under /opt/antigravity to '$w' - it must stay root-owned, or coder can write the install directory and the self-updater stops declining: '$ln'" ;;
                esac
                expect=""; continue ;;
        esac
        case "$w" in
            chmod | -m | --mode=*) expect=mode
                case "$w" in --mode=*) w2="${w#--mode=}"
                    if agy_mode_grants_write "$w2"; then
                        bad "the Dockerfile sets mode '$w2' on a line naming /opt/antigravity - that grants write outside root and re-opens the self-update path: '$ln'"
                    fi
                    expect="" ;;
                esac ;;
            chown) expect=owner ;;
            --chown=*) w2="${w#--chown=}"
                case "$w2" in
                    root | root:root | root: | 0 | 0:0) ;;
                    *) bad "the Dockerfile COPYs into /opt/antigravity with --chown=$w2 - it must stay root-owned, or coder can write the install directory and the self-updater stops declining: '$ln'" ;;
                esac ;;
        esac
    done
done <<EOF
$(grep -F '/opt/antigravity' "$dockerfile" || true)
EOF
set +f

# NOT checked here: that GEMINI_API_KEY reaches a session. That triangle
# (PassThroughVars / CODER_SESSION_VARS / docker-compose.yml) is exactly what
# dep/scripts/check-provider-env.sh asserts for every pass-through variable, and a
# second copy of it here would be a second thing to keep in step.

if [ "$fails" -gt 0 ]; then echo "$fails failure(s)" >&2; exit 1; fi
echo "antigravity: latest install, checksum, symlink and state path agree across every file that names them"
