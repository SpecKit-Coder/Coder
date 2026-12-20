# Login-shell environment for SSH sessions.
#
# Dockerfile ENV reaches `docker exec` but NOT an sshd session. /etc/environment
# (via pam_env) covers non-interactive `ssh host cmd`; this file covers login
# shells and carries everything needing logic or $HOME expansion.

export DOTNET_ROOT=/usr/share/dotnet
export DOTNET_CLI_TELEMETRY_OPTOUT=1
export DOTNET_NOLOGO=1
export CODEX_HOME="$HOME/.codex"
# Copilot CLI's config, auth store and session history, bind-mounted from
# ~/.coder/cop on the host. Same value as /etc/environment, derived rather than
# literal - this layer can expand $HOME and that one cannot. Set explicitly
# rather than trusting upstream's default to stay on the mounted path.
#
# UNGUARDED, unlike LG_CONFIG_FILE below: copilot 1.0.86 CREATES a missing
# COPILOT_HOME and exits 0, where lazygit exits 1 on a config file it cannot stat.
export COPILOT_HOME="$HOME/.copilot"
# Keeps .claude.json inside the mounted ~/.claude for a bare `claude`, not only the `cld` launcher.
export CLAUDE_CONFIG_DIR="$HOME/.claude"
export COPILOT_AUTO_UPDATE=false
export PLAYWRIGHT_BROWSERS_PATH=/opt/playwright
# Rewritten to the built level by the Dockerfile, like the line of the same name in /etc/environment.
export CODER_AGENT_HARNESS=1
# Rewritten from the Dockerfile ENV, like the level above.
export VISION_HOME=/opt/vision
export VISION_HOST=0.0.0.0
export VISION_PORT=9999
export VISION_DATA_DIR=/data/vision
export BROWSER=/usr/local/bin/coder-browser
export NPM_CONFIG_CACHE="$HOME/.npm"
export NUGET_PACKAGES="$HOME/.nuget/packages"
export TERM="${TERM:-xterm-256color}"
export COLORTERM="${COLORTERM:-truecolor}"
# The client may forward its own LANG - sshd_config has `AcceptEnv LANG LC_*` -
# and a Windows or macOS terminal typically forwards en_US.UTF-8, which this
# image cannot resolve. Validate rather than trust.
#
# MEASURED: an unresolvable locale does NOT make `locale` fail. It exits 0,
# prints "Cannot set LC_CTYPE to default locale" on stderr and reports the
# charmap as ANSI_X3.4-1968. So the exit status is useless as a test and the
# OUTPUT is the only thing worth asserting.
#
# `case` rather than `| grep -q`: the Dockerfile SHELL sets -o pipefail, and a
# producer outliving grep's first match exits 141 (AGENTS.md:79-84).
case "$(LC_ALL="${LANG:-}" locale charmap 2>/dev/null)" in
    UTF-8) ;;
    *)     LANG=C.UTF-8 ;;
esac
export LANG
export EDITOR="${EDITOR:-/usr/local/bin/nvim}"
export VISUAL="${VISUAL:-$EDITOR}"
# Derived here, literal in /etc/environment: this layer can run a command and
# that one cannot.
#
# Exported only when the entrypoint actually made the directory, and UNSET when
# it did not - the else half is the load-bearing one. The other two layers set
# this unconditionally and cannot do otherwise (pam_env in /etc/environment
# cannot run a command; the Dockerfile ENV is static), so in a container started
# with --entrypoint the variable is already in the environment naming a
# directory nothing created. Setting it here would be redundant; only unsetting
# it changes anything.
#
# MEASURED, which is why it is worth doing: with XDG_RUNTIME_DIR=/run/user/1001
# and /run root-owned 0755, termide exits 1 with "Failed to create
# /run/user/1001/termide ... Permission denied". With the variable absent it
# falls back to ~/.local/share/termide/run and works. A tool that trusts the
# variable and then cannot write is worse off than one that sees it unset and
# picks its own fallback.
#
# This reaches login shells and `coder ssh`. It cannot reach `ssh host 'cmd'`,
# which sources no profile - that session type keeps the pam_env value, and
# coder-doctor is what reports the mismatch there.
if [ -d "/run/user/$(id -u)" ]; then
    export XDG_RUNTIME_DIR="/run/user/$(id -u)"
else
    unset XDG_RUNTIME_DIR
fi
# Same list as /etc/environment, but derived rather than literal - this layer
# can expand $HOME and that one cannot.
#
# Guarded on the file existing: if the entrypoint did not run
# (docker run --entrypoint ...), the user's config is not there, and lazygit
# 0.65.1 EXITS 1 on a listed file it cannot stat. Unset, it falls back to its
# own default path and works. A variable that bricks the tool is worse than no
# variable.
#
# The elif is not redundant. With neither branch taken lazygit uses its default
# path and the image's settings are lost; with the elif the base half still
# applies in a container whose entrypoint never ran.
if [ -r "$HOME/.config/lazygit/config.yml" ]; then
    export LG_CONFIG_FILE="/opt/lazygit/config.yml,$HOME/.config/lazygit/config.yml"
elif [ -r /opt/lazygit/config.yml ]; then
    export LG_CONFIG_FILE="/opt/lazygit/config.yml"
fi
# oh-my-posh reads POSH_THEMES_PATH itself, so a theme referenced as
# "$POSH_THEMES_PATH/foo.omp.json" in a hand-written config works here too.
export POSH_THEMES_PATH=/opt/oh-my-posh/themes
export CODER_POSH_THEME="${CODER_POSH_THEME:-powerline}"

# Idempotent: profile.d can be sourced more than once per session.
case ":$PATH:" in
    *:/opt/pac:*) ;;
    *) PATH="/usr/local/bin:/opt/nodetools/bin:/opt/pac:/usr/share/dotnet:$HOME/.dotnet/tools:$PATH" ;;
esac
export PATH

# Land in the project the wrapper mounted, not in /work.
if [ -n "${CODER_WORKDIR:-}" ] && [ -d "${CODER_WORKDIR}" ]; then
    cd "${CODER_WORKDIR}" || true
fi

# Secret Service bootstrap for pac's token cache. Sourced, not executed, so
# its exports land in THIS shell. Every SSH session needs its own session bus.
if [ -r /usr/local/bin/coder-keyring-init ]; then
    . /usr/local/bin/coder-keyring-init
fi

# The prompt. INTERACTIVE shells only: `oh-my-posh init bash` installs a
# PROMPT_COMMAND and a trap, both of which are dead weight in `ssh host cmd`
# and in scp, where a stray write to stdout would corrupt the transfer.
#
# Guarded like the banner below, and for the same triple-sourcing reason - but
# NOT exported. The banner guard has to survive into a child shell; this one
# must not, or a nested `bash` inside the session would come up with the plain
# Debian prompt.
#
# stderr is deliberately NOT swallowed: a typo in CODER_POSH_THEME silently
# falling back to the default is exactly the kind of thing you want told about,
# and this branch only ever runs with a human watching.
case "$-" in
    *i*)
        if [ -z "${CODER_POSH_INIT:-}" ] && [ -x /usr/local/bin/oh-my-posh ] \
           && [ -x /usr/local/bin/coder-posh-theme ]; then
            if _posh_cfg="$(/usr/local/bin/coder-posh-theme)" && [ -n "$_posh_cfg" ]; then
                CODER_POSH_INIT=1
                eval "$(/usr/local/bin/oh-my-posh init bash --config "$_posh_cfg")"
            fi
            unset _posh_cfg
        fi
        ;;
esac

# The splash. Interactive logins only - a banner printed into `ssh host cmd`
# output or into scp would corrupt it. Version probes are cached in
# /run/coder/versions, which is why this is cheap enough to run every time.
#
# Once per SESSION, not once per sourcing. `coder ssh` runs `ssh -t ... 'bash -l'`,
# which sources this file three times:
#   1. sshd runs the command as `bash -c 'bash -l'`, and bash sources ~/.bashrc
#      for a non-interactive shell when SSH_CLIENT is set (SSH_SOURCE_BASHRC) -
#      and the Dockerfile puts our source line above ~/.bashrc's early return;
#   2. the inner `bash -l` is a login shell, so /etc/profile walks profile.d;
#   3. that same login shell then reads ~/.profile, which sources ~/.bashrc.
# The guard is EXPORTED so step 1's child shell inherits it; CODER_NO_BANNER is
# left alone because that one belongs to the user.
if [ -t 1 ] && [ -z "${CODER_NO_BANNER:-}" ] && [ -z "${CODER_BANNER_SHOWN:-}" ] \
   && [ -x /usr/local/bin/coder-banner ]; then
    export CODER_BANNER_SHOWN=1
    /usr/local/bin/coder-banner
fi
