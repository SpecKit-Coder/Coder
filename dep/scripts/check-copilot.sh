#!/bin/bash
# Regression check: the Copilot CLI must install at latest on every build, and
# the three environment layers must agree about where its state lives.
#
# Neither coder-verify nor coder-doctor can catch either failure: both run
# against a built image, and both of these build cleanly.
#
#   latest - the agent CLIs are never pinned: a rebuild is how they update. A
#   pin goes in as one ARG edit and builds cleanly, and a missing registry ADD
#   builds cleanly too, reusing the cached install layer and shipping an old
#   "latest" for as long as that layer lives.
#
#   COPILOT_HOME - anywhere but the mounted ~/.copilot is container overlay: the
#   sign-in and every session are discarded by `coder clean` and nothing fails
#   at the time. The value only works if all three layers agree AND the host
#   wrappers bind-mount ~/.coder/cop there.
#
# Static: greps the repo, needs no Docker and no built image.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
dockerfile="$repo/Dockerfile"
module="$repo/dep/windows/posh-codeWrapper/posh-codeWrapper.psm1"
home='/home/coder/.copilot'
fails=0
bad() { echo "  FAIL  check-copilot: $*" >&2; fails=$((fails+1)); }

# ---------------------------------------------------------------- 1. latest ---
grep -qxF 'ARG COPILOT_VERSION=latest' "$dockerfile" \
    || bad "the Dockerfile does not declare 'ARG COPILOT_VERSION=latest' - the CLI installs at latest on every build and is not pinned"
# Scoped to the STAGE, not the file. A bare `ARG COPILOT_VERSION` anywhere
# satisfies a whole-file grep, so one that drifted into `final`, or was left
# behind when the RUN moved stage, would pass while the stage never reads it.
# Extract the stage first, the way check-provider-env.sh extracts
# CODER_SESSION_VARS.
stage="$(sed -n '/^FROM .* AS nodetools$/,/^FROM /p' "$dockerfile")"
case "$stage" in
    *"
ARG COPILOT_VERSION
"*) ;;
    *) bad "the nodetools stage never re-declares 'ARG COPILOT_VERSION' - the value above is EMPTY inside the stage" ;;
esac
case "$stage" in
    *'npm install -g @github/copilot@${COPILOT_VERSION}'*) ;;
    *) bad "the nodetools stage does not install @github/copilot at \${COPILOT_VERSION}" ;;
esac
# The registry document for the tag changes with every release, so ADDing it
# ahead of the install is what makes a rebuild fetch the newest one instead of
# reusing the cached layer.
case "${stage%%npm install -g @github/copilot@*}" in
    *'ADD https://registry.npmjs.org/@github/copilot/${COPILOT_VERSION} '*) ;;
    *) bad "the nodetools stage does not ADD the registry document of @github/copilot ahead of its install - a rebuild would reuse the cached layer and ship an old latest" ;;
esac

# ------------------------------------------------------- 2. the three layers ---
# The Dockerfile line is the ENV assignment; dep/docker/environment is the pam_env
# layer; 10-coder.sh is the login-shell layer and expands $HOME instead.
for f in dep/docker/environment Dockerfile; do
    line="$(grep -h 'COPILOT_HOME' "$repo/$f" | grep -v '^[[:space:]]*#' || true)"
    [ -n "$line" ] || { bad "$f does not set COPILOT_HOME"; continue; }
    case "$line" in *"$home"*) ;; *) bad "$f: COPILOT_HOME is not $home" ;; esac
done
line="$(grep -h 'COPILOT_HOME' "$repo/dep/docker/profile.d/10-coder.sh" | grep -v '^[[:space:]]*#' || true)"
[ -n "$line" ] || bad "10-coder.sh does not export COPILOT_HOME"
case "$line" in
    *'$HOME/.copilot'*) ;;
    *) bad "10-coder.sh: COPILOT_HOME is not \$HOME/.copilot - this layer expands \$HOME and should" ;;
esac

# The auto-updater opt-out, in all three layers. /opt/nodetools is image state.
#
# `case` rather than a third `| grep -q`: the -q exits at its first match and
# the producer's next write takes SIGPIPE (141), which `set -o pipefail` above
# promotes to the pipeline's status - so a CORRECT tree reports a failure as
# soon as these files grow past a pipe buffer. Reproduced on a copy of this tree
# with comment lines appended. This is the AGENTS.md pipefail trap.
for f in dep/docker/environment dep/docker/profile.d/10-coder.sh Dockerfile; do
    case "$(grep -h 'COPILOT_AUTO_UPDATE' "$repo/$f" | grep -v '^[[:space:]]*#' || true)" in
        *false*) ;;
        *) bad "$f does not set COPILOT_AUTO_UPDATE=false - copilot will self-update over the image build" ;;
    esac
done

# ------------------------------------------------- 3. it is on a bind mount ---
# The path above is only meaningful if the wrappers still mount the host folder
# there. Cross-check the module's table rather than trusting the string.
grep -qE "'cop' = '[1-4]:$home'" "$module" \
    || bad "\$script:AgentMounts no longer mounts ~/.coder/cop at $home - COPILOT_HOME is no longer on the host"

# ------------------------------------------------- 4. the entrypoint owns it ---
# The agent-dir loop is what hands a root-poisoned mount back to the user.
grep -q 'for _d in .*"/home/\$U/\.copilot"' "$repo/dep/docker/entrypoint.sh" \
    || bad "dep/docker/entrypoint.sh has no ownership repair walk for ~/.copilot"

# -------------------------------- 5. the build must not write to a mount point ---
# coder-verify runs as root during the build with the Dockerfile ENV in force.
# COPILOT_HOME is absolute, so moving HOME does not cover it, and the target is
# the mount point of ~/.coder/cop.
grep -q 'export COPILOT_HOME=' "$repo/dep/docker/bin/coder-verify" \
    || bad "coder-verify does not redirect COPILOT_HOME - the build would bake a root-owned $home into the image"

# ------------------------------------------------------- 6. it is on the PATH ---
# No symlink is involved: copilot lands in /opt/nodetools/bin, which all three
# layers already carry. Assert that, so a PATH tidy-up cannot silently hide it.
# `case` again, and this one was the live half: with the Dockerfile grown by
# comment lines this loop reported "/opt/nodetools/bin is not on PATH" about a
# file that has it. Same trap as above.
for f in dep/docker/environment dep/docker/profile.d/10-coder.sh Dockerfile; do
    case "$(grep -h 'PATH' "$repo/$f" || true)" in
        */opt/nodetools/bin*) ;;
        *) bad "$f: /opt/nodetools/bin is not on PATH - copilot would not resolve" ;;
    esac
done

# NOT checked here: that COPILOT_GITHUB_TOKEN reaches a session. That triangle
# (PassThroughVars / CODER_SESSION_VARS / docker-compose.yml) is exactly what
# dep/scripts/check-provider-env.sh asserts for every pass-through variable, and a
# second copy of it here would be a second thing to keep in step.

if [ "$fails" -gt 0 ]; then echo "$fails failure(s)" >&2; exit 1; fi
echo "copilot: latest install, state directory and PATH agree across every file that names them"
