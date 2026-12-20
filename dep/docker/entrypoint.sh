#!/bin/bash
# Runs as root because sshd needs it for /etc/shadow, setuid and its privsep sandbox; drops privileges afterwards.
set -euo pipefail

U=coder

# Reclaim volumes left by a build with another uid; must precede any `install -d -o`, which would re-own them.
_uid=$(id -u $U)
for _v in "/home/$U/.config" "/home/$U/.local/share" "/home/$U/.npm" "/home/$U/.nuget"; do
    _o=$(stat -c %u "$_v" 2>/dev/null) || continue
    if [ "$_o" != 0 ] && [ "$_o" != "$_uid" ]; then
        echo "[coder] $_v belongs to uid $_o, not $U ($_uid) - reclaiming it (once)"
        chown -R $U:$U "$_v" || echo "[coder] WARNING: could not fully reclaim $_v"
    fi
done
unset _uid _v _o

install -d -m 0755 -o $U -g $U /run/coder /work
install -d -m 0700 -o $U -g $U "/home/$U/.ssh"
install -d -m 0700 -o $U -g $U "/home/$U/.local/share/keyrings"
install -d -m 0755 -o $U -g $U "/home/$U/.local/share/Microsoft"
install -d -m 0755 -o $U -g $U "/home/$U/.config" "/home/$U/.npm" "/home/$U/.nuget"
# Must be user-owned before the first login shell or oh-my-posh fails writing its init script.
install -d -m 0755 -o $U -g $U "/home/$U/.cache"
# pam_systemd is absent in containers, so nothing else creates XDG_RUNTIME_DIR.
install -d -m 0700 -o $U -g $U "/run/user/$(id -u $U)"
# lazy.nvim writes state.json here; the rest of /opt/nvim is read-only image state.
install -d -m 0755 -o $U -g $U /opt/nvim/state
# Hand over any state file coder-verify created as root during the build.
find /opt/nvim/state ! -user "$U" -exec chown $U:$U {} + 2>/dev/null || true
install -d -m 0755 /run/sshd /etc/ssh/keys

# Generated on first boot into the persisted volume so no host key is baked into the image.
for t in ed25519 rsa; do
    f="/etc/ssh/keys/ssh_host_${t}_key"
    if [ ! -f "$f" ]; then
        echo "[coder] generating ${t} host key (first boot)"
        ssh-keygen -q -t "$t" -N '' -C "coder-$(hostname)" -f "$f"
    fi
done
chmod 600 /etc/ssh/keys/ssh_host_*_key
chmod 644 /etc/ssh/keys/ssh_host_*_key.pub

# Delivered by env rather than bind mount to avoid host filesystem permission problems.
if [ -n "${CODER_AUTHORIZED_KEYS:-}" ]; then
    printf '%s\n' "$CODER_AUTHORIZED_KEYS" > "/home/$U/.ssh/authorized_keys"
    chown $U:$U "/home/$U/.ssh/authorized_keys"
    chmod 600   "/home/$U/.ssh/authorized_keys"
fi

# Shallow chown only; recursing over a populated volume is slow.
chown $U:$U "/home/$U/.config" \
            "/home/$U/.npm" "/home/$U/.nuget" \
            "/home/$U/.local" "/home/$U/.local/share" \
            "/home/$U/.local/share/keyrings" \
            "/home/$U/.local/share/Microsoft" 2>/dev/null || true

# The agent config dirs are host bind mounts the user also edits from the host, so
# every entry is made coder-owned at 0755 (dirs and executables) or 0644 (files).
# Docker Desktop's fuse mounts ACCEPT chown and chmod and then ignore them - rc 0,
# nothing changed - so the directory is re-stat'ed and walked only when one of them
# actually took. MEASURED: walking ~9k files there for nothing cost over three
# minutes of a first boot on Windows, all of it before sshd binds. MEASURED: on
# macOS virtiofs chmod takes while chown does not, and named volumes take both.
# Native Linux Engine is UNMEASURED.
_cuid=$(id -u $U)
mkdir -p "/home/$U/.codex" "/home/$U/.agents" \
         "/home/$U/.copilot" "/home/$U/.gemini" "/home/$U/.claude"
for _d in "/home/$U/.codex" "/home/$U/.agents" "/home/$U/.copilot" "/home/$U/.gemini" "/home/$U/.claude"; do
    [ -d "$_d" ] || continue
    chown $U:$U "$_d" 2>/dev/null || true
    chmod 0755 "$_d" 2>/dev/null || true
    [ "$(stat -c %u "$_d" 2>/dev/null)" = "$_cuid" ] \
    || [ "$(stat -c %a "$_d" 2>/dev/null)" = 755 ] || continue
    find "$_d" ! -user "$U" -exec chown -h $U:$U {} + 2>/dev/null || true
    find "$_d" \( -type d ! -perm 0755 -exec chmod 0755 {} + \) \
            -o \( -type f -perm /111 ! -perm 0755 -exec chmod 0755 {} + \) \
            -o \( -type f ! -perm /111 ! -perm 0644 -exec chmod 0644 {} + \) 2>/dev/null || true
done
unset _d _cuid

# Seed only if absent since agy rewrites the file itself; `! -L` stops `install` replacing a dangling symlink.
_agys="/home/$U/.gemini/antigravity-cli/settings.json"
if [ -x /opt/antigravity/agy ] && [ -r /opt/antigravity/settings.json ] \
&& [ ! -e "$_agys" ] && [ ! -L "$_agys" ]; then
    mkdir -p "${_agys%/*}"
    install -m 0644 /opt/antigravity/settings.json "$_agys"
    chown $U:$U "/home/$U/.gemini" "${_agys%/*}" "$_agys" 2>/dev/null || true
    echo "[coder] installed agy settings.json (first boot)"
fi
unset _agys

# sshd sessions do not inherit the container environment, so persist it for pam_env and profile.d.
WD="${CODER_WORKDIR:-/work}"
sed -i "/^CODER_WORKDIR=/d" /etc/environment
echo "CODER_WORKDIR=\"$WD\"" >> /etc/environment

# Only when non-empty: compose always passes the variable and an empty value would wipe the image default.
if [ -n "${CODER_POSH_THEME:-}" ]; then
    sed -i "/^CODER_POSH_THEME=/d" /etc/environment
    echo "CODER_POSH_THEME=\"$CODER_POSH_THEME\"" >> /etc/environment
fi

# Exported for coder-vision, which inherits this shell's environment; docker exec and sshd never see it, which is what the persist call is for.
VISION_DATA_DIR="${VISION_DATA_DIR:-/data/vision}"
export VISION_APP_DIR="$WD"
# Disposable by contract: it may be gone at any boot and never holds the only copy of user work, so this default is the only place that names it.
export VISION_SCRATCH_DIR="${VISION_SCRATCH_DIR:-$VISION_DATA_DIR/scratch}"
# The data folder may be a host bind mount, where a refused chown must not stop the boot.
install -d -m 0755 -o $U -g $U "$VISION_DATA_DIR" "$VISION_SCRATCH_DIR" \
    || echo "[coder] WARNING: could not create $VISION_DATA_DIR and $VISION_SCRATCH_DIR - Vision may not start" >&2
# The same re-stat gate as the agent config dirs above. MEASURED 2026-09-30 on Docker Desktop for macOS,
# where ~/.coder/vision/<name> is a virtiofs mount: chown returns 0 and the root stays 0:0, while chmod does take.
_cuid=$(id -u $U)
chown $U:$U "$VISION_DATA_DIR" 2>/dev/null || true
if [ "$(stat -c %u "$VISION_DATA_DIR" 2>/dev/null)" = "$_cuid" ]; then
    find "$VISION_DATA_DIR" ! -user "$U" -exec chown $U:$U {} + 2>/dev/null || true
fi
unset _cuid
/usr/local/bin/coder-persist-env VISION_PUBLIC_PORT VISION_APP_DIR VISION_SCRATCH_DIR HARNESS_PUBLIC_PORT

# Keep in sync with $script:PassThroughVars; empty values are removed, and CODER_LLM_KEYS is omitted because the launchers read keys from their files.
CODER_SESSION_VARS=(
    CODER_LLM_NAMES CODER_LLM_URLS CODER_LLM_MODEL
    HTTP_PROXY HTTPS_PROXY NO_PROXY NODE_EXTRA_CA_CERTS
    GIT_PERSONAL_ACCESS_TOKEN
    COPILOT_GITHUB_TOKEN COPILOT_MODEL
    GEMINI_API_KEY GOOGLE_GEMINI_BASE_URL
    VISION_DEMO_WORKSPACE
)
# Listed so an old value cannot linger in /etc/environment.
CODER_RETIRED_VARS=(
    CODER_PROVIDER GENAI_BASE_URL GENAI_API_KEY
    OPENAI_API_KEY AZURE_OPENAI_API_KEY AZURE_OPENAI_BASE_URL OLLAMA_BASE_URL
    OPENCODE_MODEL
)
/usr/local/bin/coder-persist-env "${CODER_SESSION_VARS[@]}"
(for v in "${CODER_RETIRED_VARS[@]}"; do unset "$v"; done
 /usr/local/bin/coder-persist-env "${CODER_RETIRED_VARS[@]}")

retired=""
for v in "${CODER_RETIRED_VARS[@]}"; do
    [ -n "${!v-}" ] && retired="$retired $v"
done
if [ -n "$retired" ]; then
    echo "[coder] WARNING: ignored retired setting(s):$retired" >&2
    echo "[coder]          Providers are now CODER_LLM_NAMES / CODER_LLM_URLS / CODER_LLM_KEYS" >&2
    echo "[coder]          (comma lists, one slot per endpoint) and CODER_LLM_MODEL - see .env.example." >&2
fi

# Rendered every boot so .env changes apply.
if command -v codex >/dev/null 2>&1; then
    CODER_USER=$U /usr/local/bin/coder-render-codex \
        || echo "[coder] WARNING: Codex overrides not rendered - see the messages above" >&2
fi

# Install-if-absent so user edits survive rebuilds; lazygit exits 1 when a listed LG_CONFIG_FILE is missing.
install -d -m 0755 -o $U -g $U "/home/$U/.config/lazygit"
if [ ! -e "/home/$U/.config/lazygit/config.yml" ]; then
    # Created via install first because a bare redirect as root would leave a root-owned file in the user's volume.
    install -m 0644 -o $U -g $U /dev/null "/home/$U/.config/lazygit/config.yml"
    cat > "/home/$U/.config/lazygit/config.yml" <<'LGUSER'
# Your lazygit config. This file is yours - nothing overwrites it.
#
# The image's defaults are in /opt/lazygit/config.yml and are merged in FIRST;
# anything you set here wins. See that file for what is already set.
# Full reference: https://github.com/jesseduffield/lazygit/blob/master/docs/Config.md
LGUSER
    chown $U:$U "/home/$U/.config/lazygit/config.yml"
    echo "[coder] installed ~/.config/lazygit/config.yml (first boot)"
fi

# Install-if-absent since termide rewrites this file; `-L` guards a dangling symlink that `-e` would follow and `install` would replace.
if [ -f /usr/local/share/coder/termide/config.toml ]; then
    install -d -m 0755 -o $U -g $U "/home/$U/.config/termide"
    if [ ! -e "/home/$U/.config/termide/config.toml" ] \
    && [ ! -L "/home/$U/.config/termide/config.toml" ]; then
        install -m 0644 -o $U -g $U \
                /usr/local/share/coder/termide/config.toml \
                "/home/$U/.config/termide/config.toml"
        echo "[coder] installed ~/.config/termide/config.toml (first boot)"
    fi
fi

# The wildcard is safe because the container is single-tenant and the mount path varies per project.
runuser -u $U -- git config --global --add safe.directory '*' 2>/dev/null || true

# TLS verification is off for git https by request: the corporate proxy's CA is not in the image bundle.
runuser -u $U -- git config --global http.sslVerify false 2>/dev/null || true

# Set unconditionally so a token added to .env later needs no second step; the absolute path skips git's helper-name lookup.
runuser -u $U -- git config --global credential.helper \
        /usr/local/bin/coder-git-credential 2>/dev/null || true

case "${1:-sshd}" in
    sshd)
        sshd_pid= vision_pid= stopping=
        # Both signals leave as SIGTERM. MEASURED: a child started with & inherits SIGINT
        # ignored, and sshd and coder-vision then sit through a forwarded SIGINT.
        stop_children() {
            stopping=1
            /usr/local/bin/coder-harness-web stop >/dev/null 2>&1 || true
            kill -TERM $sshd_pid $vision_pid 2>/dev/null || true
        }
        trap stop_children TERM INT

        # setpriv, not runuser: runuser stays behind as a root parent that kills its child
        # on SIGTERM. Vision never needs the LLM keys, which live under /run/coder/llm.
        if [ -x /usr/local/bin/coder-vision ] && command -v vision >/dev/null 2>&1; then
            setpriv --reuid=$U --regid=$U --init-groups --inh-caps=-all -- \
                env -u CODER_LLM_KEYS /usr/local/bin/coder-vision &
            vision_pid=$!
        fi
        # Detached by its own launcher, which drops to the coder user; the URL line carries the
        # access token cdh web mints on every start, and is what `docker logs` shows for it.
        if [ -n "${HARNESS_PUBLIC_PORT:-}" ] && [ -x /usr/local/bin/coder-harness-web ] && command -v cdh >/dev/null 2>&1; then
            (/usr/local/bin/coder-harness-web start 2>&1 | sed -u 's/^/[harness] /') &
        fi
        echo "[coder] sshd listening on 22"
        /usr/sbin/sshd -D -e -f /etc/ssh/sshd_config.coder &
        sshd_pid=$!
        if [ -n "$stopping" ]; then stop_children; fi

        rc=0
        wait "$sshd_pid" || rc=$?
        # A trapped signal ends `wait` while sshd is still going down.
        while kill -0 "$sshd_pid" 2>/dev/null; do
            rc=0
            wait "$sshd_pid" || rc=$?
        done
        /usr/local/bin/coder-harness-web stop >/dev/null 2>&1 || true
        if [ -n "$vision_pid" ]; then
            kill -TERM "$vision_pid" 2>/dev/null || true
            while kill -0 "$vision_pid" 2>/dev/null; do
                wait "$vision_pid" 2>/dev/null || true
            done
        fi
        exit "$rc"
        ;;
    *)
        # setpriv ships with util-linux, so no gosu download is needed.
        exec setpriv --reuid=$U --regid=$U --init-groups --inh-caps=-all -- \
             /bin/bash -lc 'cd "${CODER_WORKDIR:-/work}"; exec "$0" "$@"' "$@"
        ;;
esac
