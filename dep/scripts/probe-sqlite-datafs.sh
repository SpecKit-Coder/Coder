#!/usr/bin/env bash
# probe-sqlite-datafs.sh - measure whether SQLite WAL is safe on the Vision data mount.
#
# Vision keeps vision.db under /data/vision, a host bind mount (~/.coder/vision/<key>).
# On Docker Desktop that is a network-ish filesystem (virtiofs, fuse, 9p) where WAL's
# shared-memory file and POSIX locks may not behave, so the journal mode is chosen from
# what this script prints, not from assumption. The recorded table is in AGENTS.md; run
# this on any engine not listed there (Windows, native Linux, rootless) and add the rows.
#
# For a bind mount and a named-volume control it runs WAL and DELETE through two
# scenarios: a writer and a reader as two processes in one container, and the reader in
# a second container on the same mount. The writer is killed with SIGKILL for
# PROBE_CYCLES cycles, half of them the moment a transaction is open. After every cycle
# a fresh connection runs PRAGMA integrity_check and checks that every batch is whole,
# batches are contiguous and no acknowledged commit is missing.
#
# Needs only Docker and the public node image; better-sqlite3 (the driver Vision will
# use) is installed into a scratch volume. Everything created is prefixed u00-spike and
# removed on exit. Not yet run on Windows: from Git Bash the bind path goes through
# cygpath and MSYS path conversion is switched off, both untested.
#
#   PROBE_IMAGE     node image (default node:24-bookworm)
#   PROBE_CYCLES    kill -9 cycles per scenario (default 25)
#   PROBE_SYNC      PRAGMA synchronous for the writers (default FULL)
#   PROBE_BIND_DIR  host folder mounted at /data/vision (default ~/.coder/vision/u00-spike)
set -uo pipefail

export MSYS_NO_PATHCONV=1
IMAGE="${PROBE_IMAGE:-node:24-bookworm}"
CYCLES="${PROBE_CYCLES:-25}"
BIND_DIR="${PROBE_BIND_DIR:-$HOME/.coder/vision/u00-spike}"
export PROBE_SYNC="${PROBE_SYNC:-FULL}"
NAME=u00-spike
TOOLS_VOL=$NAME-tools
DATA_VOL=$NAME-vol
READER=$NAME-reader
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

die() { echo "probe-sqlite-datafs: $*" >&2; exit 2; }
command -v docker >/dev/null || die "docker is required"
docker info >/dev/null 2>&1 || die "the docker daemon is not reachable"

bind_src="$BIND_DIR"
if command -v cygpath >/dev/null 2>&1; then bind_src="$(cygpath -m "$BIND_DIR")"; fi

leftovers="$(docker ps -a --filter "name=^$NAME" --format '{{.Names}}'; docker volume ls -q --filter "name=^$NAME")"
[ -z "$leftovers" ] || die "leftover resources from an earlier run, remove them first: $(echo $leftovers)"
[ ! -e "$BIND_DIR" ] || die "$BIND_DIR already exists; refusing to reuse or delete it"

work="$(mktemp -d "${TMPDIR:-/tmp}/$NAME.XXXXXX")" || die "cannot create a scratch folder"
made_parent=no
[ -d "$(dirname "$BIND_DIR")" ] || made_parent=yes

cleanup() {
    docker ps -aq --filter "name=^$NAME" | while IFS= read -r c; do docker rm -f "$c" >/dev/null 2>&1; done
    if [ -d "$BIND_DIR" ]; then
        docker run --rm -v "$bind_src:/data/vision" --entrypoint sh "$IMAGE" \
            -c 'rm -rf /data/vision/* /data/vision/.[!.]*' >/dev/null 2>&1
        rmdir "$BIND_DIR" 2>/dev/null
    fi
    [ "$made_parent" = yes ] && rmdir "$(dirname "$BIND_DIR")" 2>/dev/null
    docker volume rm "$DATA_VOL" "$TOOLS_VOL" >/dev/null 2>&1
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

docker image inspect "$IMAGE" >/dev/null 2>&1 || docker pull "$IMAGE" >&2 || die "cannot pull $IMAGE"

echo "== setup: better-sqlite3 into a scratch volume" >&2
docker volume create "$TOOLS_VOL" >/dev/null && docker volume create "$DATA_VOL" >/dev/null || die "cannot create volumes"
docker run --rm -v "$TOOLS_VOL:/probe" -w /probe --entrypoint sh "$IMAGE" \
    -c 'npm init -y >/dev/null && npm install --no-audit --no-fund better-sqlite3 >/dev/null' >&2 \
    || die "npm install better-sqlite3 failed"
docker run --rm -i -v "$TOOLS_VOL:/probe" --entrypoint sh "$IMAGE" \
    -c 'cat > /probe/probe.cjs' < "$here/probe-sqlite-datafs.cjs" || die "cannot stage the probe"
mkdir -p "$BIND_DIR" || die "cannot create $BIND_DIR"

TAB="$(printf '\t')"
tagged() { # tag: print the text after "TAG<TAB>" on each matching stdin line
    local line
    while IFS= read -r line; do
        case "$line" in "$1$TAB"*) printf '%s\n' "${line#"$1$TAB"}" ;; esac
    done
}
mount_spec() { # label
    case "$1" in
        bind) printf '%s:/data/vision' "$bind_src" ;;
        *) printf '%s:/data/vision' "$DATA_VOL" ;;
    esac
}
probe() { # label name role args...
    local label="$1" cname="$2"
    shift 2
    docker run --rm --init --name "$cname" -e PROBE_SYNC -v "$(mount_spec "$label")" \
        -v "$TOOLS_VOL:/probe:ro" -w /probe --entrypoint node "$IMAGE" /probe/probe.cjs "$@"
}

: > "$work/mounts.tsv"
: > "$work/rows.tsv"
: > "$work/notes.txt"

for label in bind volume; do
    echo "== $label: mount identity" >&2
    probe "$label" $NAME-info info --db /data/vision/info.db > "$work/out.txt" 2>>"$work/notes.txt"
    info="$(tagged INFO < "$work/out.txt")"
    for mode in wal delete; do
        probe "$label" $NAME-prep prepare --db "/data/vision/id-$mode/vision.db" --mode "$mode" \
            > "$work/out.txt" 2>>"$work/notes.txt"
        printf '%s\t%s\t%s\t%s\n' "$label" "$mode" "$info" "$(tagged PREPARE < "$work/out.txt")" >> "$work/mounts.tsv"
    done

    for mode in wal delete; do
        echo "== $label $mode: writer and reader in one container ($CYCLES kill -9 cycles)" >&2
        probe "$label" $NAME-a cycles --db "/data/vision/a-$mode/vision.db" --mode "$mode" --label "$label" \
            --scenario same-container --cycles "$CYCLES" --bench 2 --local-reader yes \
            > "$work/out.txt" 2>>"$work/notes.txt"
        tagged ROW < "$work/out.txt" >> "$work/rows.tsv"
        tagged NOTE < "$work/out.txt" >> "$work/notes.txt"

        echo "== $label $mode: reader in a second container ($CYCLES kill -9 cycles)" >&2
        db="/data/vision/b-$mode/vision.db"
        probe "$label" $NAME-prep prepare --db "$db" --mode "$mode" >/dev/null 2>>"$work/notes.txt"
        docker run -d --init --name "$READER" -e PROBE_SYNC -v "$(mount_spec "$label")" \
            -v "$TOOLS_VOL:/probe:ro" -w /probe --entrypoint node "$IMAGE" /probe/probe.cjs reader --db "$db" \
            >/dev/null 2>>"$work/notes.txt"
        probe "$label" $NAME-b cycles --db "$db" --mode "$mode" --label "$label" \
            --scenario two-containers --cycles "$CYCLES" --local-reader no \
            > "$work/out.txt" 2>>"$work/notes.txt"
        docker stop -t 20 "$READER" >/dev/null 2>&1
        reader_cols="$(docker logs "$READER" 2>>"$work/notes.txt" | tagged READER | tail -n1)"
        docker rm -f "$READER" >/dev/null 2>&1
        [ -n "$reader_cols" ] || reader_cols="0${TAB}0${TAB}second container produced no summary${TAB}no${TAB}-1"
        writer_cols="$(tagged ROW < "$work/out.txt")"
        [ -z "$writer_cols" ] || printf '%s\t%s\n' "$writer_cols" "$reader_cols" >> "$work/rows.tsv"
        tagged NOTE < "$work/out.txt" >> "$work/notes.txt"
    done
done

echo
echo "Run:    $(date '+%F %T %z')   host: $(uname -sr) $(uname -m)   probe cycles: $CYCLES   synchronous: $PROBE_SYNC"
echo "Engine: $(docker info --format 'Docker {{.ServerVersion}} | {{.OperatingSystem}} | kernel {{.KernelVersion}} | {{.Driver}} | {{join .SecurityOptions ","}} | {{.OSType}}/{{.Architecture}}')"
echo "Image:  $IMAGE"
echo
echo "Mounts (keys for the data-fs check):"
echo
echo "| mount | mode | statfs type | stat -f | mountinfo fstype | mountinfo source | SQLite | better-sqlite3 | journal_mode readback |"
echo "|---|---|---|---|---|---|---|---|---|"
awk -F'\t' '{ printf "| %s | %s | %s | %s | %s | %s | %s | %s | %s%s |\n", $1, $2, $3, $4, $5, $6, $7, $8, $9, ($10 == "-" ? "" : " (" $10 ")") }' "$work/mounts.tsv"
echo
echo "Kill -9 results (a row is FAIL on a corrupt database, a torn or missing batch, a torn read, a lost acknowledgement,"
echo "a mode other than the requested one, or an I/O or corruption error; SQLITE_BUSY alone is contention, not failure):"
echo
echo "| mount | mode | scenario | effective | cycles | killed in tx | integrity fails | consistency fails | writer errors | tx/s | rows | reader reads | torn reads | reader errors | reader integrity | reader rows | verdict |"
echo "|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|"
awk -F'\t' '
{
    why = ""
    if ($4 != $2) why = why " mode " $4
    if ($7 + 0 > 0) why = why " integrity"
    if ($8 + 0 > 0) why = why " consistency"
    if ($13 + 0 > 0) why = why " torn-read"
    if ($15 != "ok") why = why " reader-integrity"
    if ($16 != $11) why = why " reader-rows"
    if (($9 " " $14) ~ /IOERR|CORRUPT|NOTADB|CANTOPEN|READONLY|PROTOCOL/) why = why " sqlite-error"
    verdict = (why == "" ? "PASS" : "FAIL:" why)
    printf "|"
    for (i = 1; i <= 16; i++) printf " %s |", $i
    printf " %s |\n", verdict
}' "$work/rows.tsv"
if [ -s "$work/notes.txt" ]; then
    echo
    echo "Notes:"
    sed 's/^/  /' "$work/notes.txt"
fi
