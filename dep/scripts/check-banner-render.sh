#!/bin/bash
# Regression check: the splash is valid UTF-8 and its monitor frame is square.
#
# GNU tr maps BYTES, not characters: `tr ' ' '═'` turns every space into 0xE2,
# the first of the three bytes of '═'. A terminal draws each stray byte as
# U+FFFD and may swallow the ESC after it, leaving `[38;2;68;72;80m` on screen.
# BSD tr on macOS is multibyte-aware in a UTF-8 locale and hides the bug, so
# the banner runs here under LC_ALL=C, where both behave like the container.
#
# Widths are counted in UTF-32 code units through iconv, which also rejects
# invalid UTF-8 and needs no UTF-8 locale installed on the host.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
banner="$repo/dep/docker/bin/coder-banner"

command -v iconv >/dev/null 2>&1 || { echo "SKIP: iconv not available"; exit 0; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

for cols in 100 60; do
    LC_ALL=C COLUMNS="$cols" CODER_NO_BANNER='' CODER_WORKDIR="$tmp" \
        bash "$banner" --plain > "$tmp/out-$cols" 2>/dev/null
    # MEASURED: macOS /usr/bin/iconv fails valid input with "Inappropriate ioctl
    # for device" when its stdout is /dev/null. A real file does not.
    if ! iconv -f UTF-8 -t UTF-32LE < "$tmp/out-$cols" > "$tmp/u32" 2>/dev/null; then
        echo "banner output at COLUMNS=$cols is not valid UTF-8" >&2
        exit 1
    fi
done

widths=''
rows=0
while IFS= read -r l; do
    case "$l" in '  ╔'*|'  ║'*|'  ╚'*) ;; *) continue ;; esac
    n=$(( $(printf '%s' "$l" | iconv -f UTF-8 -t UTF-32LE | wc -c) / 4 ))
    rows=$((rows + 1))
    case " $widths " in *" $n "*) ;; *) widths="$widths $n" ;; esac
done < "$tmp/out-100"

if [ "$rows" -lt 3 ]; then
    echo "found $rows monitor frame rows at COLUMNS=100, expected the full frame" >&2
    exit 1
fi
if [ "$(printf '%s' "$widths" | wc -w | tr -d ' ')" != "1" ]; then
    echo "monitor frame rows differ in width:$widths" >&2
    exit 1
fi
agent="$(grep -E '^  [^ ]+ AGENT ' "$tmp/out-100" || true)"
case "$agent" in
    *' codex '*) ;;
    *) echo "the AGENT line does not name the codex version: '$agent'" >&2; exit 1 ;;
esac
if grep -qE '(^|[^[:alnum:]_-])cn([^[:alnum:]_-]|$)' "$tmp/out-100"; then
    echo "the banner still mentions cn" >&2
    exit 1
fi
grep -qE '^  [^ ]+ codex +start the Codex agent' "$tmp/out-100" \
    || { echo "the banner has no codex hint" >&2; exit 1; }

echo "banner renders as valid UTF-8, $rows frame rows at width${widths}; AGENT line names codex"
