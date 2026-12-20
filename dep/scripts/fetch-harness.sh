#!/usr/bin/env bash
# Fill coder-harness/ with a cdh web bundle published by the dk-coder-harness ship workflow.
# Usage: dep/scripts/fetch-harness.sh [tag]     (default: the newest ship-cdh-web-* release)
# Environment: HARNESS_RELEASE_REPO (default iFlip721/dk-coder-harness), HARNESS_DIR (default <repo>/coder-harness).
# Needs gh. The folder is a build input only: its contents are git-ignored, never committed.
set -euo pipefail

repo="${HARNESS_RELEASE_REPO:-iFlip721/dk-coder-harness}"
root="$(cd "$(dirname "$0")/../.." && pwd)"
dest="${HARNESS_DIR:-$root/coder-harness}"
die() { echo "fetch-harness: $*" >&2; exit 1; }
command -v gh >/dev/null 2>&1 || die "gh is not installed"

tag="${1:-}"
if [ -z "$tag" ]; then
  tag="$(gh release list -R "$repo" --limit 100 --json tagName,createdAt \
    --jq '[.[] | select(.tagName | startswith("ship-cdh-web-"))] | sort_by(.createdAt) | last | .tagName // empty')"
  [ -n "$tag" ] || die "no ship-cdh-web-* release in $repo"
fi

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
gh release download "$tag" -R "$repo" -p 'cdh-web-*.tar.gz*' -D "$tmp"
sums=("$tmp"/cdh-web-*.tar.gz.sha256)
[ -f "${sums[0]}" ] || die "$tag has no cdh-web-*.tar.gz.sha256 asset"
archive="${sums[0]%.sha256}"
[ -f "$archive" ] || die "$tag has no ${archive##*/} asset"
if command -v sha256sum >/dev/null 2>&1; then actual="$(sha256sum "$archive")"; else actual="$(shasum -a 256 "$archive")"; fi
read -r expected _ < "${sums[0]}"
[ "${actual%% *}" = "$expected" ] || die "checksum mismatch for ${archive##*/}"

mkdir -p "$dest"
find "$dest" -mindepth 1 -maxdepth 1 ! -name README.md -exec rm -rf {} +
tar -C "$dest" -xzf "$archive"
[ -f "$dest/make-package.mjs" ] || die "$tag is not a cdh web bundle (no make-package.mjs)"
echo "$tag" > "$dest/RELEASE"
echo "fetched $tag into $dest"
cat "$dest/VERSION"
