#!/bin/bash
# Live checks of the macOS browser broker: the published binary against real Edge (or Chrome), with
# a stub docker. The checks are dep/macos/browser-broker/tests/LiveTests.cs; this builds what they
# run and picks the browser. Needs the .NET 10 SDK. Skipped without a browser.
#
#     bash dep/scripts/check-macos-broker.sh             headless
#     VISIBLE=1 bash dep/scripts/check-macos-broker.sh   real windows, which open and close by themselves
set -euo pipefail

repo="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
project="$repo/dep/macos/browser-broker"

browser=''
for f in '/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge' \
         '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome'; do
    if [ -x "$f" ]; then browser="$f"; break; fi
done
if [ -z "$browser" ]; then echo 'SKIP: neither Edge nor Chrome is installed'; exit 0; fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

case "$(uname -m)" in arm64) rid=osx-arm64 ;; *) rid=osx-x64 ;; esac
dotnet publish "$project/coder-browser-broker.csproj" -c Release -r "$rid" --self-contained -p:PublishSingleFile=true -o "$tmp/bin" -v quiet --nologo

headless='--headless=new'
if [ "${VISIBLE:-0}" = 1 ]; then headless=''; fi
# A mock keychain: a throwaway profile must never ask for the user's.
printf '#!/bin/sh\nexec "%s" %s --use-mock-keychain "$@"\n' "$browser" "$headless" > "$tmp/browser"
chmod 755 "$tmp/browser"

CODER_BROKER_BIN="$tmp/bin/coder-browser-broker" CODER_TEST_BROWSER="$tmp/browser" \
    dotnet test "$project/tests" --nologo --filter Category=Live
