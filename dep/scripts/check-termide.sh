#!/bin/bash
# Regression check: the TermIDE wiring holds together across files that nothing
# globs, and the staged config is not silently inert.
#
# The top-level-key test is the one that earns this file. MEASURED against
# termide 0.35.0: a key at the top level of config.toml is IGNORED - `theme =
# 42` at the top level loads clean while `[general] theme = 42` is a type error
# - and termide's own documentation (doc/en/themes.md) shows the top-level
# form. So a well-meaning edit copied out of upstream docs can leave a config
# that parses, validates through termide's own loader, installs correctly and
# does nothing at all. No TOML parser catches that; the awk pass below does.
#
# The rest are contract greps: the stage must re-declare both ARGs it consumes,
# the binary has to be reachable, the config has to be staged, and the
# entrypoint must install it IF ABSENT. All hand-maintained, nothing globs.
#
# Static: greps the repo, needs no Docker and no built image.
#
# KNOWN GAP, deliberate: the `theme` value is not checked against the themes
# the binary actually carries. MEASURED - termide accepts any string there and
# falls back at runtime - so a typo is invisible to every layer including this
# one. Pinning a name list here would have to be re-verified on every version
# bump to catch a typo nobody makes twice; the warning in config.toml is the
# mitigation instead.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
dockerfile="$repo/Dockerfile"
toml="$repo/dep/docker/termide/config.toml"
entry="$repo/dep/docker/entrypoint.sh"

fail=0
say() { echo "check-termide: $*" >&2; fail=1; }

# --- the pin -------------------------------------------------------------
ver="$(sed -n 's/^ARG TERMIDE_VERSION=\(.*\)$/\1/p' "$dockerfile" | head -n1)"
if [ -z "$ver" ]; then
    # SKIP only when termide is not wired in AT ALL - the "task not applied
    # yet" case the other check-*.sh scripts use SKIP for. If any of the wiring
    # IS present, the pin has been deleted out from under it: the stage then
    # interpolates an empty version into the release URL and builds unpinned
    # against a 404. That is a failure, not a reason to stand down green.
    if grep -q 'AS termide' "$dockerfile" \
    || grep -q 'termide' "$entry" \
    || [ -e "$toml" ]; then
        say "termide is wired in (stage, entrypoint block or config present) but the Dockerfile has no 'ARG TERMIDE_VERSION=<version>' - the stage would build unpinned"
        exit 1
    fi
    echo "SKIP: termide is not installed in this tree (no ARG TERMIDE_VERSION)"
    exit 0
fi

# --- the stage -----------------------------------------------------------
# A version ARG declared only at the top of the file is EMPTY inside a stage,
# and TARGETARCH is provided by BuildKit but invisible without the declaration.
#
# NOT an awk range pattern: `/^FROM .* AS termide$/,/^FROM /` ends on the line
# it starts on, because awk tests the end pattern against the start line too
# and the stage header matches both. Collect from the line AFTER the header.
#
# To a FILE, and the tests below are anchored greps over it. Both details are
# load-bearing. An unanchored substring test passes on a stage whose COMMENTS
# mention `ARG TARGETARCH` while the declaration itself is gone - which this
# stage's comments do, at length. And grep on a file rather than on a pipe:
# `printf | grep -q` dies of SIGPIPE under `set -o pipefail` as soon as the
# producer outlives the first match (AGENTS.md:79-84), which would report a
# passing check as a failure.
tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
# The header pattern is deliberately loose about everything except the stage
# NAME. Docker accepts a lowercase `as`, a `--platform=` flag before the image
# (a plausible edit here, since this stage already handles TARGETARCH) and
# trailing whitespace. A stricter pattern does not fail safe: it reports "no
# FROM ... AS termide stage" and then three more cascading failures whose first
# message blames the ARG declarations, which is actively misleading.
awk '/^FROM .* [Aa][Ss] termide[[:space:]]*$/ { inside = 1; next }
     /^FROM /                                 { inside = 0 }
     inside' "$dockerfile" > "$tmp"

[ -s "$tmp" ]                                   || say 'no "FROM ... AS termide" stage'
grep -q '^ARG TERMIDE_VERSION$' "$tmp"          || say "the termide stage does not re-declare ARG TERMIDE_VERSION - it would build unpinned"
grep -q '^ARG TARGETARCH$' "$tmp"               || say "the termide stage does not declare ARG TARGETARCH - the arch case would always take its default"
grep -q 'unknown-linux-musl' "$tmp"             || say "the termide stage is not fetching the musl asset"
grep -q '/opt/termide/termide --version' "$tmp" || say "the termide stage has no post-condition - nothing verifies the download"
# Every member of the release tarball records uid/gid 1001, which is `coder` in
# this image, and GNU tar honours that when it runs as root. Without the flag
# the user owns the binary its own PATH entry points at.
grep -q 'tar --no-same-owner' "$tmp" \
    || say "the termide stage extracts without --no-same-owner - the tarball records uid 1001, which is the coder user, so /opt/termide would not be image-owned"

# The tag has NO leading v, unlike pwsh, oh-my-posh and lazygit. Writing one in
# is the single easiest way to break this stage, and it 404s at build time
# rather than silently - but only after a full download layer.
grep -q 'download/v\${TERMIDE_VERSION}' "$tmp" \
    && say "the termide stage uses download/v\${TERMIDE_VERSION} - this release tag has NO leading v"

grep -q '^COPY --from=termide ' "$dockerfile"      || say "no COPY --from=termide in final"
# /opt is on no PATH in any of the three environment layers, by design, so the
# symlink is the whole of the binary's exposure.
grep -qF 'ln -s /opt/termide/termide' "$dockerfile" || say "no /usr/local/bin/termide symlink"

# --- the `edit` alias -----------------------------------------------------
# A second symlink on the same binary, and the one nothing else in the tree
# would miss: drop it and termide still runs under its own name, the menu still
# lists it, every other check in this file still passes, and the only symptom
# is that the short name the splash and the menu both advertise does not exist.
# Same shape as check-menu.sh's assertion of /usr/local/bin/menu, for the same
# reason.
#
# The column spacing in that RUN block is not part of the contract, so the
# pattern tolerates any run of spaces; the path is what is being asserted.
grep -qE 'ln -s /opt/termide/termide +/usr/local/bin/edit' "$dockerfile" \
    || say "no /usr/local/bin/edit symlink in the Dockerfile - termide still works under its own name, which is why nothing else would notice"

# Nothing may install a competing `edit`. The image wins on PATH order anyway -
# /usr/local/bin is first in all three environment layers - but bookworm is not
# where this base stays forever, and trixie ships `msedit`, which puts
# /usr/bin/edit on PATH. An ambiguous name is worth catching at the line that
# introduces it rather than in a bug report about the wrong editor.
#
# NOT a single grep, for the reason check-menu.sh spells out about its own
# `menu` guard: every apt-get install here is a continuation block with the
# package names on their own lines, so a line-oriented pattern anchored on
# `apt-get install` sees none of them. This collects each install command WITH
# its continuations first.
#
# And no pipe into `grep -q`: with `set -o pipefail` a producer outliving
# grep's first match exits 141 (AGENTS.md:79-84), which here would turn a real
# hit into a silent pass - the one direction this guard must not fail. The
# whole block goes into a variable and `case` matches it, which reads the
# entire input either way. Word-matched on the spaces `tr` leaves behind, so
# `msedit` and `--no-install-recommends` do not trip it.
_installs="$(awk '
    /apt-get install|npm i(nstall)? .*-g|npm -g/ { inblock = 1 }
    inblock                                      { print }
    inblock && !/\\[[:space:]]*$/               { inblock = 0 }
' "$dockerfile" | tr -s '[:space:]' ' ')"
case " $_installs " in
    *" edit "*) say "the Dockerfile installs a package called 'edit' - it would put /usr/bin/edit on PATH alongside ours" ;;
esac
unset _installs

# --- the config has to be STAGED, or the entrypoint installs nothing ------
# The entrypoint's outer guard is `[ -f /usr/local/share/coder/termide/... ]`,
# so a missing COPY here is not an error at boot - it is silence, and every
# container comes up with no termide config at all.
grep -qF 'COPY dep/docker/termide/config.toml /usr/local/share/coder/termide/config.toml' "$dockerfile" \
    || say "the Dockerfile does not stage dep/docker/termide/config.toml under /usr/local/share/coder"

# --- the entrypoint must install IF ABSENT --------------------------------
# Overwriting on every boot would discard the user's edits, and termide edits
# this file itself when a theme is picked from its menu.
grep -q 'share/coder/termide/config.toml' "$entry" \
    || say "the entrypoint does not install the staged termide config"
grep -q '\[ ! -e "/home/\$U/.config/termide/config.toml" \]' "$entry" \
    || say "the entrypoint's termide config install is not guarded by an if-absent test"
# The second half of that guard. MEASURED: `-e` FOLLOWS a symlink, so a symlink
# into the project mount whose target does not exist yet tests false and the
# install replaces the LINK with a regular file - silently destroying a choice
# the user made. `-L` tests the link itself and is what closes it.
grep -q '\[ ! -L "/home/\$U/.config/termide/config.toml" \]' "$entry" \
    || say "the entrypoint's termide config install does not also test ! -L - a dangling symlink would be clobbered"

# --- the config must not be silently inert --------------------------------
[ -r "$toml" ] || say "no $toml"
if [ -r "$toml" ]; then
    awk '
        /^[[:space:]]*#/            { next }
        /^[[:space:]]*\[/           { insection = 1 }
        /^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*[[:space:]]*=/ {
            if (!insection) { printf "top-level key at line %d: %s\n", NR, $0; rc = 1 }
        }
        END { exit rc }
    ' "$toml" || say "$toml has keys above the first [section] - termide IGNORES those"

    # Every section named must be one termide knows. The field pool was read
    # out of the 0.35.0 binary; an unknown section is a silent no-op too.
    known=" general editor file_manager git_status git_log git_diff terminal viewer lsp logging vfs highlight panel database "
    while read -r sec; do
        [ -n "$sec" ] || continue
        case "$known" in
            *" ${sec%%.*} "*) ;;
            *) say "$toml has an unknown section [$sec]" ;;
        esac
    # Indentation, inner spaces and digits are all legal in a TOML header, and
    # a pattern that misses them fails OPEN: `[ bogus ]`, `[bogus2]` and an
    # indented `[bogus]` would each sail past this gate. Anchored on optional
    # leading whitespace, like the top-level-key awk above it.
    done < <(sed -n 's/^[[:space:]]*\[\[\{0,1\}[[:space:]]*\([A-Za-z0-9_.-]*\)[[:space:]]*\]\]\{0,1\}.*/\1/p' "$toml")
fi

# --- termide itself, when there is one ------------------------------------
# The explicit --config form, never a bare --diagnostics: MEASURED, the bare
# form reports "layered (defaults + global + project) parses OK" and exits 0
# even when the config it read is garbage, because the loader falls back to
# defaults in silence.
if command -v termide >/dev/null 2>&1 && [ -r "$toml" ]; then
    termide --config "$toml" --diagnostics >/dev/null 2>&1 \
        || say "termide rejects $toml"
else
    echo "(no termide on this host - the image build validates the config)"
fi

[ "$fail" = 0 ] || exit 1
echo "termide wiring ok (pinned $ver)"
