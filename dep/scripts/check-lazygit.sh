#!/bin/bash
# Regression check: the four files that spell out lazygit's config paths must
# agree, and the entrypoint must install the file the environment layers name.
#
# LG_CONFIG_FILE is all-or-nothing. MEASURED (lazygit 0.65.1): a file named in
# it that does not exist is fatal - "stat <path>: no such file or directory",
# exit 1, before anything is drawn. So a path edited in three of the four places
# produces an image that works in every existing container and refuses to start
# on a fresh coder-config volume. Nothing else in the suite compares them.
#
# Static: greps the repo, needs no Docker and no built image.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
base='/opt/lazygit/config.yml'
user='.config/lazygit/config.yml'
fail=0
say() { echo "check-lazygit: $*" >&2; fail=1; }

# 1. The base config exists in the repo and the Dockerfile ships it to $base.
[ -r "$repo/dep/docker/lazygit/config.yml" ] \
    || say "dep/docker/lazygit/config.yml is missing"
grep -qF "COPY dep/docker/lazygit/config.yml $base" "$repo/Dockerfile" \
    || say "Dockerfile does not COPY dep/docker/lazygit/config.yml to $base"

# 2. All three environment layers carry the SAME two-element list, comma
#    separated. A colon here would be a PATH habit and would break silently:
#    lazygit would stat one long path that does not exist.
#
#    Dockerfile is matched on its ENV line only. The COPY and dos2unix lines
#    above also mention $base, and a plain `grep LG_CONFIG_FILE` would not pick
#    them up - but the colon test below runs over whatever this grep returns, so
#    keeping it to the one assignment line is what makes that test meaningful.
for f in dep/docker/environment dep/docker/profile.d/10-coder.sh Dockerfile; do
    line="$(grep -h 'LG_CONFIG_FILE' "$repo/$f" | grep -v '^[[:space:]]*#' || true)"
    [ -n "$line" ]                  || { say "$f does not set LG_CONFIG_FILE"; continue; }
    case "$line" in *"$base"*) ;; *) say "$f: LG_CONFIG_FILE does not include $base" ;; esac
    case "$line" in *"$user"*) ;; *) say "$f: LG_CONFIG_FILE does not include $user" ;; esac
    case "$line" in *:*"$user"*) say "$f: LG_CONFIG_FILE looks colon-separated - it takes COMMAS" ;; esac
done

# 3. The entrypoint installs the user half. Without this, every environment
#    layer above names a file that does not exist on a fresh volume.
grep -q "\.config/lazygit" "$repo/dep/docker/entrypoint.sh" \
    || say "dep/docker/entrypoint.sh does not install ~/$user"

# 4. Install-if-absent, not refresh-every-boot: the user's edits must survive a
#    rebuild. The codex rendering, redone on every boot just above it,
#    is the opposite case, so this is easy to "fix" in the wrong direction.
grep -q '! -e "/home/\$U/\.config/lazygit/config\.yml"' "$repo/dep/docker/entrypoint.sh" \
    || say "dep/docker/entrypoint.sh: the lazygit config install is not guarded install-if-absent"

# 5. The base config must not be made writable: lazygit rewrites a config it
#    wants to migrate, and the /opt half must not drift from the image.
#    An `if`, not `grep ... && say`: this script runs under `set -e`, and a
#    `&&` list whose left side fails IS a failed command - the passing case
#    would have exited 1 here.
if grep -q 'chmod .* /opt/lazygit/config\.yml' "$repo/Dockerfile"; then
    say "Dockerfile chmods the base config - leave it root-owned 0644 from COPY"
fi

# 6. The pin has to survive into the stage. A top-of-file ARG that is not
#    re-declared inside the stage silently unpins - the same failure
#    check-nvim.sh guards NVIM_VERSION against.
grep -qE '^ARG LAZYGIT_VERSION=[0-9]' "$repo/Dockerfile" \
    || say "Dockerfile has no pinned 'ARG LAZYGIT_VERSION=<version>' at the top of the file"
grep -qE '^ARG LAZYGIT_VERSION$' "$repo/Dockerfile" \
    || say "Dockerfile never re-declares 'ARG LAZYGIT_VERSION' inside the lazygit stage - the pin is silently lost"

# 7. The binary has to be REACHABLE. /opt is not on PATH in any of the three
#    environment layers, by design (AGENTS.md: PATH is spelled out three times),
#    so the symlink is the whole of the exposure and its absence makes every
#    check above moot.
grep -qF 'ln -s /opt/lazygit/bin/lazygit' "$repo/Dockerfile" \
    || say "Dockerfile does not symlink /opt/lazygit/bin/lazygit into /usr/local/bin"

[ "$fail" = 0 ] || exit 1
echo "lazygit config paths agree across all four files"
