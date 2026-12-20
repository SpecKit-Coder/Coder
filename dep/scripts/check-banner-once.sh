#!/bin/bash
# Regression check: the splash must print ONCE per session, not once per
# sourcing of /etc/profile.d/10-coder.sh.
#
# `coder ssh` runs `ssh -t ... 'bash -l'`, and that single session sources
# 10-coder.sh three times - see the comment above the banner block in that
# file. This models all three in a sandbox HOME, with a stub banner that
# counts its own invocations, and fails if the count is not exactly 1.
#
# Modelled rather than run for real because the third path (/etc/profile
# walking profile.d) needs a writable /etc; ~/.bash_profile stands in for it,
# which reaches the same shell at the same moment.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
src="$repo/dep/docker/profile.d/10-coder.sh"

command -v script >/dev/null 2>&1 || { echo "SKIP: util-linux 'script' not available"; exit 0; }
[ -r /etc/skel/.bashrc ] && [ -r /etc/skel/.profile ] || { echo "SKIP: no Debian /etc/skel"; exit 0; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/home"
cp /etc/skel/.bashrc /etc/skel/.profile "$tmp/home/"

printf '#!/bin/bash\necho x >> "%s/count"\n' "$tmp" > "$tmp/coder-banner"
chmod +x "$tmp/coder-banner"

# Point the real profile.d script at the stub, and defuse the keyring bootstrap
# (it is sourced, and it expects a container).
sed -e "s#/usr/local/bin/coder-banner#$tmp/coder-banner#g" \
    -e "s#/usr/local/bin/coder-keyring-init#$tmp/absent#g" "$src" > "$tmp/10-coder.sh"

# The Dockerfile inserts the hook at line 2, ABOVE ~/.bashrc's early return.
sed -i "1a [ -r $tmp/10-coder.sh ] && . $tmp/10-coder.sh" "$tmp/home/.bashrc"
# Stands in for /etc/profile's profile.d walk; ~/.profile then re-reads .bashrc.
printf '. %s/10-coder.sh\n. "$HOME/.profile"\n' "$tmp" > "$tmp/home/.bash_profile"

: > "$tmp/count"
# SSH_CLIENT is what makes bash read ~/.bashrc for the non-interactive command
# shell sshd starts; `script` gives it the pty that `ssh -t` would.
env -i HOME="$tmp/home" PATH=/usr/bin:/bin TERM=xterm SSH_CLIENT='1.2.3.4 1 22' \
    script -qec "bash -c 'bash -l -c true'" /dev/null >/dev/null 2>&1

n="$(wc -l < "$tmp/count" | tr -d ' ')"
if [ "$n" != "1" ]; then
    echo "banner printed $n times in one session, expected 1" >&2
    exit 1
fi
echo "banner printed once"
