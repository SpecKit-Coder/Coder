#!/bin/bash
# Regression check for GIT_PERSONAL_ACCESS_TOKEN: the token a user puts in .env
# has to reach GIT, in an SSH SESSION, without ever being written to disk.
#
# Three separate ways for that to break, none of which is visible from the
# variable itself:
#
#   the token reaches the container and not the session - the asymmetry
#   dep/scripts/check-provider-env.sh exists for, which here shows up as lazygit
#   asking for a password in `coder ssh` while `coder exec` pushes fine;
#
#   the helper is not wired into ~/.gitconfig, or is wired per-repo - in which
#   case git prompts, and lazygit, which shells out to git for fetch, pull and
#   push, prompts with it;
#
#   the helper answers when it should not - http, ssh, or a container with no
#   token at all, where the correct answer is silence and git's own prompt.
#
# Static contract first, then coder-git-credential run for real against git's
# documented protocol. Needs no Docker and no built image; the behaviour half
# needs git and skips without it.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
helper="$repo/dep/docker/bin/coder-git-credential"
entry="$repo/dep/docker/entrypoint.sh"
compose="$repo/docker-compose.yml"
module="$repo/dep/windows/posh-codeWrapper/posh-codeWrapper.psm1"
envex="$repo/.env.example"
var='GIT_PERSONAL_ACCESS_TOKEN'
path='/usr/local/bin/coder-git-credential'
fails=0
bad() { echo "  $*" >&2; fails=$((fails+1)); }

# ------------------------------------------------------------------ contract ---
[ -x "$helper" ] || bad "dep/docker/bin/coder-git-credential is missing or not executable"

# The wiring, and specifically --global. A repo-local helper would work in the
# one repo somebody tested and nowhere else; --global is also what puts it in
# ~/.gitconfig, which is the file lazygit inherits by shelling out to git.
grep -qE "git config --global credential\.helper" "$entry" \
    || bad "entrypoint.sh does not configure a global credential.helper - the token cannot reach git"
grep -qF "$path" "$entry" \
    || bad "entrypoint.sh does not name $path as the helper"
# An absolute path, not a bare name: git reads a helper value that is neither a
# path nor a `!command` as a suffix and looks for git-credential-<value> on PATH.
grep -qE "credential\.helper +(git-)?coder-git-credential" "$entry" \
    && bad "entrypoint.sh names the helper by bare name - git would look for git-credential-... on PATH"

# The token has to survive into a SESSION, or lazygit over ssh has no token
# while `docker exec` does. check-provider-env.sh asserts the general rule off
# $PassThroughVars; this pins the name, because dropping it from that list
# would take the rule with it.
sed -n '/^CODER_SESSION_VARS=(/,/^)/p' "$entry" | grep -qw "$var" \
    || bad "the entrypoint does not persist $var - it would reach the container and not an ssh session"
grep -q "^      $var:" "$compose" \
    || bad "docker-compose.yml does not pass $var through to the container"
sed -n '/^\$script:PassThroughVars = @(/,/^)/p' "$module" | grep -q "'$var'" \
    || bad "\$script:PassThroughVars has no $var - \`coder start\` would not pass it"
grep -q "^$var=" "$envex" || bad ".env.example does not carry $var - nobody would know to set it"

# It is a secret, and the module decides that by NAME.
grep -qE "SecretVarPattern = .*_TOKEN" "$module" \
    || bad "\$script:SecretVarPattern no longer matches _TOKEN - the staleness diff would print the token"

# Image plumbing: COPY dep/docker/bin/ ships it, but the executable bit and the
# build-time parse check are both per-file lists.
grep -qF "$path" "$repo/Dockerfile" || bad "the Dockerfile never chmod +x $path"
grep -qF "$path" "$repo/dep/docker/bin/coder-verify" \
    || bad "coder-verify does not check $path - a broken helper would ship"

# ----------------------------------------------------------------- behaviour ---
if ! command -v git >/dev/null 2>&1; then
    if [ "$fails" -gt 0 ]; then echo "$fails failure(s)" >&2; exit 1; fi
    echo "SKIP: git is not on this host - contract checked, helper not exercised"
    exit 0
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# The helper alone, spoken to exactly as git speaks to it: key=value lines
# terminated by a blank line.
ask() { # ask <op> <token> <lines...>
    local op="$1" tok="$2"; shift 2
    { for l in "$@"; do printf '%s\n' "$l"; done; printf '\n'; } \
        | GIT_PERSONAL_ACCESS_TOKEN="$tok" "$helper" "$op" 2>/dev/null || true
}

out="$(ask get tok-abc123 protocol=https host=github.com)"
case "$out" in *"password=tok-abc123"*) ;; *) bad "no password for an https request with a token set: '$out'" ;; esac
case "$out" in *"username="*) ;; *) bad "no username offered - git would still prompt for one" ;; esac

# A username git already has wins. This is what makes https://you@host/... work
# for the hosts that care about it, with no second variable.
out="$(ask get tok-abc123 protocol=https host=bitbucket.org username=alice)"
case "$out" in *"password=tok-abc123"*) ;; *) bad "no password when git supplied a username: '$out'" ;; esac
case "$out" in *username=*) bad "the helper overrode a username git already had: '$out'" ;; esac

# Silence, in every case where answering would be wrong.
[ -z "$(ask get tok-abc123 protocol=http host=insecure.example)" ] \
    || bad "the token was offered over plain http"
[ -z "$(ask get tok-abc123 protocol=ssh host=github.com)" ] \
    || bad "the token was offered to an ssh remote, which authenticates by key"
[ -z "$(ask get '' protocol=https host=github.com)" ] \
    || bad "the helper answered with no token set - git must fall through to its own prompt"

# store and erase are not errors. Git calls erase on a REJECTED credential, and
# a helper that failed there turns one auth failure into two.
ask store tok-abc123 protocol=https host=github.com username=x password=y >/dev/null \
    || bad "the helper failed on 'store'"
ask erase tok-abc123 protocol=https host=github.com >/dev/null \
    || bad "the helper failed on 'erase'"
# An operation from a git newer than this script must not break every git
# command in the container.
ask capability tok-abc123 protocol=https host=github.com >/dev/null \
    || bad "the helper failed on an unknown operation"

# End to end, through git itself - which is the only thing that proves the
# value in credential.helper is one git can actually run.
export GIT_CONFIG_GLOBAL="$tmp/gitconfig"
: > "$GIT_CONFIG_GLOBAL"
git config --global credential.helper "$helper"
export HOME="$tmp"
n="$(printf 'protocol=https\nhost=example.test\n\n' \
     | GIT_PERSONAL_ACCESS_TOKEN=tok-abc123 GIT_TERMINAL_PROMPT=0 \
       git credential fill 2>/dev/null | grep -c '^password=' || true)"
[ "$n" = "1" ] || bad "git credential fill produced no password through the configured helper"

# Nothing on disk, which is the whole reason this is a helper and not
# credential.helper=store. The token lives in the environment and the
# environment only.
[ -e "$tmp/.git-credentials" ] && bad "a token was written to ~/.git-credentials"
grep -q 'tok-abc123' "$GIT_CONFIG_GLOBAL" && bad "the token was written into ~/.gitconfig"
grep -rq 'tok-abc123' "$tmp" 2>/dev/null && bad "the token was written somewhere under HOME"

if [ "$fails" -gt 0 ]; then echo "$fails failure(s)" >&2; exit 1; fi
echo "git PAT: ok (helper answers https only, token stays in the environment)"
