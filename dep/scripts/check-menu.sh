#!/bin/bash
# Regression check: the `menu` command is wired up, and its table has not
# drifted from what the image actually ships.
#
# `menu` is a plain symlink, so there is far less to defend here than the
# obvious name would have needed - and that is the point of the name. MEASURED:
# `help` is a bash BUILTIN and a PowerShell FUNCTION, and both outrank a file on
# PATH however early /usr/local/bin sits in it, so a `help` link is invisible to
# `bash -c help` and to `pwsh -c help`. Owning that name costs a wrapper in each
# shell, and a profile.d wrapper still never reaches `ssh host 'help'`. `menu`
# collides with nothing, so one symlink covers every session type and there are
# no wrappers to keep in sync.
#
# What is left to defend, and none of it is visible to any other layer:
#
#   1. The LINK. Nothing else in the tree fails if it is dropped: coder-menu is
#      still on PATH under its long name, coder-verify's other sections still
#      pass, and the only symptom is that the command the splash tells every
#      user to type does not exist.
#
#   2. The TABLE vs the image. A command listed in coder-menu that the
#      Dockerfile does not install prints "(not installed)" to every user
#      forever, and a coder-* tool added to dep/docker/bin and never listed is a
#      feature nobody finds. The first is caught by resolving each entry
#      against the Dockerfile; the second by requiring every dep/docker/bin/coder-*
#      to be either listed or named INTERNAL below - so adding one forces a
#      decision rather than defaulting to invisible.
#
#   3. The TABLE vs the banner. Both files list commands and they are a screen
#      apart after `menu`. A hint naming something the full list omits reads as
#      a broken list.
#
# Static: greps the repo, needs no Docker and no built image. Whether the name
# still RESOLVES to us in a real image is coder-verify's and coder-doctor's
# question - a shadowing apt package leaves no trace in this tree.
#
# KNOWN GAP, deliberate: the descriptions are not checked against anything, and
# cannot be. A stale description is a documentation problem with no mechanical
# signature; the file being one table rather than prose scattered through four
# files is the mitigation.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
menu="$repo/dep/docker/bin/coder-menu"
banner="$repo/dep/docker/bin/coder-banner"
dockerfile="$repo/Dockerfile"

fail=0
say() { echo "check-menu: $*" >&2; fail=1; }

# The "task not applied yet" case the other check-*.sh scripts use SKIP for -
# but only when NOTHING is wired in. A half-applied change is a failure.
if [ ! -e "$menu" ]; then
    if grep -q 'coder-menu' "$dockerfile" "$banner" 2>/dev/null; then
        say "coder-menu is referenced by the Dockerfile or the banner, but dep/docker/bin/coder-menu does not exist"
        exit 1
    fi
    echo "SKIP: coder-menu is not in this tree"
    exit 0
fi

[ -x "$menu" ] || say "dep/docker/bin/coder-menu is not executable in the repo (the Dockerfile chmods it too, but git tracks the bit)"

# --- the Dockerfile -------------------------------------------------------
grep -qF 'ln -s /usr/local/bin/coder-menu /usr/local/bin/menu' "$dockerfile" \
    || say "no /usr/local/bin/menu symlink in the Dockerfile - the long name still works and nothing else fails, which is exactly why this is checked here"
# /usr/local/bin is a COPY of dep/docker/bin, and git's mode bit does not survive
# every host, which is why every other script is chmod'ed explicitly.
# Anchored on the trailing backslash so it matches the chmod continuation line
# and NOT the `ln -s` line above, which contains the same path and would make
# this check pass on its own.
grep -qE '/usr/local/bin/coder-menu \\$' "$dockerfile" \
    || say "coder-menu is not in the Dockerfile's chmod +x list"

# Nothing may install a competing `menu`. The image wins on PATH order anyway -
# /usr/local/bin is first in all three environment layers - but Debian really
# does ship a package called `menu` that puts /usr/bin/menu on PATH, and an
# ambiguous name is worth catching at the line that introduces it rather than
# in a bug report about the wrong splash.
#
# NOT a single grep. Every apt-get install in this Dockerfile is a continuation
# block - the package names are on their own lines - so a line-oriented pattern
# anchored on `apt-get install` cannot see any of them. This collects each
# install command WITH its continuation lines first, which is also why the
# `menu` token is matched on a word boundary: the blocks contain
# `--no-install-recommends` and several package names that end in other words.
awk '
    /apt-get install|npm i(nstall)? .*-g|npm -g/ { inblock = 1 }
    inblock                                      { print }
    inblock && !/\\[[:space:]]*$/               { inblock = 0 }
' "$dockerfile" | grep -qwE 'menu' \
    && say "the Dockerfile installs a package called 'menu' - Debian ships one, and it would put /usr/bin/menu on PATH alongside ours"

# --- the table ------------------------------------------------------------
# Everything between the two markers, comments and blanks dropped. Both markers
# are asserted rather than assumed: a rename upstream would otherwise silently
# produce an empty table and a passing check.
grep -q '^# TABLE_BEGIN$' "$menu" || say "coder-menu has no '# TABLE_BEGIN' marker"
grep -q '^# TABLE_END$'   "$menu" || say "coder-menu has no '# TABLE_END' marker"

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
awk '/^# TABLE_BEGIN$/ { inside = 1; next }
     /^# TABLE_END$/   { inside = 0 }
     inside && /\|/    { print }' "$menu" > "$tmp"

[ -s "$tmp" ] || say "coder-menu's table is empty"

# Every name the image is expected to provide. Each is resolved against the
# Dockerfile rather than against this host - the check has to work on a laptop
# with none of these installed.
#
# The INSTALLED list is what the Dockerfile puts on PATH by a route no grep can
# see generically: apt packages, npm globals, tarballs and symlinks all look
# different. Named once, here, so a table entry for something that was never
# installed is caught.
INSTALLED=" menu pac pa cld cdh node npm dotnet pwsh git jq nvim vi vim lazygit termide oh-my-posh w3m lynx links2 page2text xdg-open "

# dep/docker/bin scripts that are NOT user commands: the image invokes them, a
# person does not. Listing one here is the explicit alternative to listing it
# in coder-menu, and a new coder-* must be in exactly one of the two.
#
# coder-banner is on this list rather than in the table on purpose. It is
# perfectly runnable, but `menu` is now its user-facing name and listing both
# would invite someone to type the one that prints the splash WITHOUT the
# command list.
INTERNAL=" coder-entrypoint coder-healthcheck coder-keyring-init coder-llm-env coder-persist-env coder-git-credential coder-playwright-mcp coder-genai-compat coder-banner coder-vision coder-render-codex "

while IFS='|' read -r probe name _desc; do
    [ -n "$probe" ] || continue
    [ "$probe" = GROUP ] && continue
    [ "$probe" = '-' ] && continue

    # The probe has to be a bare command name - it is fed to `command -v`, and
    # `command -v 'pac auth create'` is always false, which would dim a working
    # entry forever.
    case "$probe" in
        *[[:space:]]*) say "table probe '$probe' contains whitespace - command -v would never resolve it" ;;
    esac

    # ... and it has to be the first word of the name shown, or the dimming
    # marks the wrong row - `pac` probed for a `pa auth login` entry would dim
    # a working command, or fail to dim a missing one.
    #
    # One exception, and it is the shape of this whole feature: a command
    # exposed under a short name is implemented by a coder-* script behind a
    # symlink, so `menu` is probed as `coder-menu`. Allowed only in that form.
    case "$name " in
        "$probe"*) ;;
        *) [ "$probe" = "coder-$name" ] \
             || say "table entry '$name' is probed as '$probe' - the probe must be the first word of the name, or 'coder-<name>'" ;;
    esac

    case "$INSTALLED" in
        *" $probe "*) continue ;;
    esac
    if [ -e "$repo/dep/docker/bin/$probe" ]; then continue; fi
    say "table lists '$name', but '$probe' is neither a dep/docker/bin script nor in this check's INSTALLED list - it would print '(not installed)' to every user"
done < "$tmp"

# The agent launcher a person types, and the entry that reloads Codex's models.
for n in codex 'menu --reload'; do
    cut -d'|' -f2 "$tmp" | grep -qx "$n" || say "coder-menu's table does not list '$n'"
done
# The retired agent has no table entry, and the one renderer is Codex's own.
cut -d'|' -f1,2 "$tmp" | grep -qE '^cn\||\|cn$' && say "coder-menu's table still lists the retired Continue agent"
renderers="$(cd "$repo/dep/docker/bin" && printf '%s ' coder-render-* | sed 's/ $//')"
[ "$renderers" = "coder-render-codex" ] \
    || say "dep/docker/bin holds renderers '$renderers', expected 'coder-render-codex'"
for f in "$repo"/dep/docker/bin/coder-render-*; do
    b="$(basename "$f")"
    grep -qE "/usr/local/bin/$b( |\\\\|\$)" "$dockerfile" || say "$b is not in the Dockerfile's chmod +x list"
done

# The other direction: nothing in dep/docker/bin quietly missing from the list.
for f in "$repo"/dep/docker/bin/coder-*; do
    b="$(basename "$f")"
    case "$INTERNAL" in *" $b "*) continue ;; esac
    cut -d'|' -f1 "$tmp" | grep -qx "$b" \
        || say "dep/docker/bin/$b is neither listed in coder-menu nor named INTERNAL in this script - decide which it is"
done

# --- the column ------------------------------------------------------------
# coder-menu pads the name to 32. A longer one runs into its own description
# with no space between them, which reads as a corrupted line rather than a
# long one, and nothing else would ever notice.
while IFS='|' read -r probe name _desc; do
    [ "$probe" = GROUP ] && continue
    [ -n "$name" ] || continue
    if [ "${#name}" -gt 31 ]; then
        say "table entry '$name' is ${#name} characters - it collides with its own description at the 32-column pad"
    fi
done < "$tmp"

# --- the banner -----------------------------------------------------------
# Every `hint` in the splash must appear in the table. The reverse is not
# required: the splash is a shortlist on purpose.
while read -r h; do
    [ -n "$h" ] || continue
    cut -d'|' -f2 "$tmp" | grep -qxF "$h" \
        || say "coder-banner hints '$h', which coder-menu's table does not list"
done < <(sed -n "s/^hint '\([^']*\)'.*/\1/p" "$banner")

# --- the reload flag ---------------------------------------------------------
# Run against stubs: the table row only says what to type, so what the flag does is checked here.
work="$(mktemp -d)"
trap 'rm -f "$tmp"; rm -rf "$work"' EXIT
mkdir -p "$work/bin"
r=coder-render-codex
printf '#!/bin/sh\necho "%s" >> "%s/calls"\nexit "${STUB_RC_%s:-0}"\n' "$r" "$work" "$(echo "$r" | tr 'a-z-' 'A-Z_')" > "$work/bin/$r"
chmod +x "$work/bin/$r"
menu_run() { # args... ; stdout in $work/out, stderr in $work/err
    PATH="$work/bin:$PATH" bash "$menu" "$@" > "$work/out" 2> "$work/err"
}
calls() { cat "$work/calls" 2>/dev/null | tr '\n' ' '; }
check_flag_run() { # what, expected exit status, args...
    local what="$1" want="$2" rc=0; shift 2
    menu_run "$@" || rc=$?
    [ "$rc" = "$want" ] || say "$what: exit $rc, expected $want ($(head -n 2 "$work/err" | tr '\n' ' '))"
}

rm -f "$work/calls"
check_flag_run "menu --reload" 0 --reload
[ "$(calls)" = "coder-render-codex " ] \
    || say "menu --reload ran '$(calls)', expected coder-render-codex"

rm -f "$work/calls"
STUB_RC_CODER_RENDER_CODEX=3 check_flag_run "menu --reload with a failing codex render" 1 --reload
grep -q 'coder-render-codex' "$work/err" || say "menu --reload does not name the renderer that failed"

rm -f "$work/bin/coder-render-codex"
check_flag_run "menu --reload with no coder-render-codex" 1 --reload
grep -q 'coder-render-codex' "$work/err" || say "menu --reload does not say coder-render-codex is missing"

check_flag_run "menu --help" 0 --help
grep -q -- --reload "$work/out" || say "menu --help does not describe --reload"
grep -Eq '^ +-r, --reload ' "$work/out" || say "menu --help has no '-r, --reload' line"

[ "$fail" = 0 ] || exit 1
echo "menu wiring ok ($(grep -cv '^GROUP|' "$tmp") commands listed)"
