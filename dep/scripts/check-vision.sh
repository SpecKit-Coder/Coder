#!/usr/bin/env bash
# Local gate for the Vision workspace until hosted CI exists. List drift across the wrapper twins
# and compose, the loopback-only publish invariant, the ENV lines the image's final stage must
# carry, the entrypoint's ownership gate on the Vision data folder, the repository term rules and
# exec bits run here; the workspace graph, the import boundaries, the filesystem write imports, the
# legacy stylesheet list, the text contrast of the themes and the router modes (a real router is
# mounted and implements its whole contract, a mock router has a contract, a handler and a mockRouters
# key, and every router of the contract has a mode), and the structure rules (every contract and
# router procedure has a Zod input, every table has an owner, setting keys are unique and complete,
# every environment variable has a help line, migrations are append-only, and knip is clean) run in
# check-vision.mjs when node is on PATH. A structure input that is missing fails, and knip is a
# dependency that must be installed: without vision/node_modules the rule prints skip, never ok.
#
#   check-vision.sh [--root DIR] [--self-test | --unit | --e2e | --live | --budgets [--update]]
#
# Every rule prints one result line under a stable id. --self-test seeds one violation per rule in
# a throwaway git repository and passes only when each fails under its own id and under no other, bar
# the seeds that delete a file graph.routers or structure.settings-keys reads too.
# --e2e builds the workspace and runs the axe, smoke and hardening specs in a browser. Axe fails on a
# serious or critical violation in any part in any theme, the Initiate page and Mode B; the smoke checks
# the title, Design: Home, the Demo data badge and the console; the hardening specs check the skip link
# and main landmark of every root, reduced motion and forced colours, and fail any console error or
# warning and any request to another origin (data: and blob: aside). The smoke starts its own server, or with
# VISION_E2E_URL=http://localhost:<port> (the URL `coder vision` prints) opens the published one
# instead. --e2e needs pnpm (or corepack) and a Playwright Chromium, so it is not part of the
# default run. --unit runs every Vitest suite of the workspace (apps/*, packages/*
# and tooling/*, with Testing Library in the web app and the UI package) through `pnpm test`, which
# type-checks first. CHECK_VISION_PNPM replaces the pnpm command.
# --live is the exit demo. It runs the wrapper (dep/macos/bin/coder or dep/linux/bin/coder) in a scratch
# project under $TMPDIR with HOME and XDG_CONFIG_HOME inside the scratch folder, so the wrapper's state,
# ssh key and ~/.coder/vision data folder are the scratch folder's and no real project, container or data
# folder is touched; outside it `coder rebuild` moves the coder:latest and dated tags, the container mounts the
# shared named volumes (coder-config and the other four) and the repository's .env is read. It builds
# the image, starts the container, reads the printed URL, checks /healthz, runs the smoke and axe specs
# against the published port, checks that the side bar and theme survive `coder restart` and
# `coder clean; coder start`, kills Vision and the container and stops ten times, then runs `coder clean`
# and removes the scratch folder on every exit, with the failure report on the terminal. It exits 0 when
# every rule passes, 1 when one fails, 130 on SIGINT and 143 on SIGTERM. It needs Docker, curl, pnpm (or
# corepack), a Playwright Chromium and a free port in 24000-25999, and takes minutes. CHECK_VISION_CODER
# replaces the wrapper, CHECK_VISION_LIVE_WAIT (seconds, 30) bounds each wait for Vision and
# CHECK_VISION_LIVE_STOP_LIMIT_MS (30000) is the limit of the ten stops together.
# --budgets runs the budgets rules of check-vision.mjs against the built web app (apps/web/dist, so
# build first): the initial JS, the largest lazy chunk and the initial CSS must stay within the limits
# of vision/budgets.json, the median time to the vision:ready mark of cold loads (a Playwright run, so
# it needs Chromium) must too, and every limit must be its measurement plus 10 %. --budgets --update
# measures again and rewrites the measured and limit figures; the prototype baseline stays. --update
# belongs to --budgets alone. The time limit is the measurement plus 10 %, so a busy machine can tip
# it: a measurement over the limit is taken again, up to 3 in all, and only a run that is over every
# time fails, with every attempt's samples printed. Run --budgets with nothing else running (no Vitest,
# no other browser): a load of its own makes every attempt slow.
set -uo pipefail

# 1 makes an item that is absent from every file a failure. A switch stays 0 until the change that
# introduces its item lands, and that change flips its own line. CHECK_VISION_REQUIRE_ALL=1 flips
# all five at once, which is how --self-test exercises the required path.
REQUIRE_PORT_BASE=1
REQUIRE_PORT_SPAN=1
REQUIRE_COMPOSE_PORT=1
REQUIRE_DATA_MOUNT=1
REQUIRE_VISION_COMMAND=1
if [ "${CHECK_VISION_REQUIRE_ALL:-0}" = 1 ]; then
    REQUIRE_PORT_BASE=1 REQUIRE_PORT_SPAN=1 REQUIRE_COMPOSE_PORT=1 REQUIRE_DATA_MOUNT=1 REQUIRE_VISION_COMMAND=1
fi

self="${BASH_SOURCE[0]}"
fx=''
live_root=''
live_name=''
live_port=''
live_runs=0
live_stop_ms=0
live_unhealthy=''
pnpm_cmd=''
here="$(cd -P "$(dirname "$self")" && pwd)"

rules=0
failed=0
problems=''

pass() { rules=$((rules + 1)); printf '  %-4s  %-24s  %s\n' ok "$1" "$2"; }
skipped() { printf '  %-4s  %-24s  %s\n' skip "$1" "$2"; }
problem() { problems="$problems$1"$'\n'; }

finish() { # id ok-message
    local count line
    if [ -z "$problems" ]; then
        pass "$1" "$2"
    else
        rules=$((rules + 1))
        failed=$((failed + 1))
        count="$(printf '%s' "$problems" | grep -c '')"
        printf '  %-4s  %-24s  %s problem(s)\n' FAIL "$1" "$count"
        while IFS= read -r line; do printf '        %s\n' "$line"; done <<< "${problems%$'\n'}"
    fi
    problems=''
}

usage() {
    echo 'usage: check-vision.sh [--root DIR] [--self-test | --unit | --e2e | --live | --budgets [--update]]' >&2
    exit "${1:-2}"
}

rel() { printf '%s' "${1#"$root"/}"; }
code_lines() { tr -d '\r' < "$1" 2>/dev/null | sed '/^[[:space:]]*#/d'; }
has_line() { case $'\n'"$1"$'\n' in *$'\n'"$2"$'\n'*) return 0 ;; esac; return 1; }

in_git() { git -c safe.directory='*' -C "$root" rev-parse --is-inside-work-tree >/dev/null 2>&1; }
git_files() { git -c safe.directory='*' -C "$root" ls-files "$@" 2>/dev/null; }

psm1_constant() { # name
    code_lines "$psm1" | sed -n "s/^\\\$script:$1 *= *\([0-9][0-9]*\).*/\1/p" | sed -n 1p
}
driver_constant() { # file name
    code_lines "$1" | sed -n "s/^$2=\([0-9][0-9]*\).*/\1/p" | sed -n 1p
}
psm1_commands() {
    code_lines "$psm1" | sed -n "/\[ValidateSet('','ssh'/,/)\]/p" | grep -oE "'[a-z-]*'" | tr -d "'"
}
driver_commands() {
    code_lines "$1" | sed -n '/^COMMANDS=(/,/)/p' | sed -e 's/^COMMANDS=(//' -e 's/)//' | tr -s ' \t' '\n\n'
}
wrapper_data_mount() { # file
    code_lines "$1" | sed -n -e "s/^\\\$script:VisionMount *= *'\([^']*\)'.*/\1/p" -e "s/^VISION_MOUNT='\([^']*\)'.*/\1/p" | sed -n 1p
}
compose_data_mount() { # file
    code_lines "$1" | awk '
    /^[ \t]*-[ \t]/ {
        v = $0
        sub(/^[ \t]*-[ \t]+/, "", v)
        gsub(/["\047]/, "", v)
        if (v !~ /^~\/\.coder\/[^\/:]+\/[^:]+:\/data\/vision([^A-Za-z0-9_\/-]|$)/) next
        split(v, part, "/")
        print part[3] ":/data/vision"
        exit
    }'
}

compare() { # id required label file1 value1 file2 value2 ...
    local id="$1" required="$2" label="$3" present=0 total=0 first='' differs=0 listing='' name value
    shift 3
    while [ "$#" -ge 2 ]; do
        name="$1" value="$2"
        shift 2
        total=$((total + 1))
        listing="$listing$name: ${value:-absent}"$'\n'
        if [ -n "$value" ]; then
            present=$((present + 1))
            if [ -z "$first" ]; then first="$value"; elif [ "$value" != "$first" ]; then differs=1; fi
        fi
    done
    if [ "$present" -eq 0 ]; then
        if [ "$required" = 1 ]; then
            problem "$label is absent from every file"
            finish "$id" ''
        else
            pass "$id" "$label is in no file yet (notice only until its REQUIRE switch is 1)"
        fi
    elif [ "$present" -lt "$total" ] || [ "$differs" = 1 ]; then
        while IFS= read -r name; do problem "$name"; done <<< "${listing%$'\n'}"
        problems="$label differs between files"$'\n'"$problems"
        finish "$id" ''
    else
        pass "$id" "$label is $first in all $total files"
    fi
}

unreadable() { # id
    if [ -n "$missing" ]; then
        problem "cannot read:$missing"
        finish "$1" ''
        return 0
    fi
    return 1
}

rule_port_base() {
    unreadable drift.port-base && return
    compare drift.port-base "$REQUIRE_PORT_BASE" 'the Vision port base' \
        "$(rel "$psm1")" "$base_psm1" "$(rel "$mac")" "$base_mac" "$(rel "$linux")" "$base_linux"
}

rule_port_span() {
    unreadable drift.port-span && return
    compare drift.port-span "$REQUIRE_PORT_SPAN" 'the Vision port span' \
        "$(rel "$psm1")" "$span_psm1" "$(rel "$mac")" "$span_mac" "$(rel "$linux")" "$span_linux"
}

rule_compose_port() {
    local defaults count
    unreadable drift.compose-port && return
    defaults="$(code_lines "$compose" | sed -n 's/.*CODER_VISION_PORT:-\([0-9][0-9]*\)}.*/\1/p' | LC_ALL=C sort -u)"
    count="$(printf '%s' "$defaults" | grep -c .)"
    if [ "$count" -eq 0 ] && { [ -z "$base" ] || [ -z "$span" ]; }; then
        if [ "$REQUIRE_COMPOSE_PORT" = 1 ]; then
            problem 'no Vision port default in docker-compose.yml and no range in the wrappers'
            finish drift.compose-port ''
        else
            pass drift.compose-port 'the compose default port is in no file yet (notice only until its REQUIRE switch is 1)'
        fi
        return
    fi
    if [ "$count" -eq 0 ]; then
        problem 'the wrappers carry a Vision port range but docker-compose.yml has no CODER_VISION_PORT default'
    elif [ -z "$base" ] || [ -z "$span" ]; then
        problem "docker-compose.yml defaults CODER_VISION_PORT to $(echo $defaults) but no wrapper carries both the port base and span"
    elif [ "$count" -gt 1 ]; then
        problem "docker-compose.yml gives CODER_VISION_PORT more than one default: $(echo $defaults)"
    elif [ "$defaults" -lt "$base" ] || [ "$defaults" -ge $((base + span)) ]; then
        problem "docker-compose.yml defaults CODER_VISION_PORT to $defaults, outside $base-$((base + span - 1))"
    fi
    finish drift.compose-port "the compose default ${defaults:-none} is inside $base-$((base + span - 1))"
}

rule_data_mount() {
    unreadable drift.data-mount && return
    compare drift.data-mount "$REQUIRE_DATA_MOUNT" 'the Vision data mount' \
        "$(rel "$psm1")" "$(wrapper_data_mount "$psm1")" "$(rel "$mac")" "$(wrapper_data_mount "$mac")" \
        "$(rel "$linux")" "$(wrapper_data_mount "$linux")" "$(rel "$compose")" "$(compose_data_mount "$compose")"
}

rule_commands() {
    local in_psm1='' in_mac='' in_linux=''
    unreadable drift.commands && return
    if has_line "$(psm1_commands)" vision; then in_psm1=vision; fi
    if has_line "$(driver_commands "$mac")" vision; then in_mac=vision; fi
    if has_line "$(driver_commands "$linux")" vision; then in_linux=vision; fi
    compare drift.commands "$REQUIRE_VISION_COMMAND" 'the vision command' \
        "$(rel "$psm1")" "$in_psm1" "$(rel "$mac")" "$in_mac" "$(rel "$linux")" "$in_linux"
}

wrapper_publishes() { # file
    tr -d '\r' < "$1" 2>/dev/null | awk '
    function emit(v) { printf "%d\t%s\n", NR, v }
    function word(tok) {
        if (pending == 1) { emit(tok); pending = 0; return }
        if (pending == 2) {
            pending = 0
            t = tok; sub(/\/(tcp|udp)$/, "", t)
            if (t ~ /:/ && t ~ /^[^\/ ]+$/) emit(tok)
            return
        }
        if (tok == "--publish") pending = 1
        else if (tok == "-p") pending = 2
        else if (tok ~ /^--publish=/) emit(substr(tok, 11))
        else if (tok == "--publish-all") emit("*all*")
    }
    {
        line = $0
        if (inblock) { if (index(line, "#>")) inblock = 0; next }
        if (line ~ /^[ \t]*<#/) { if (!index(line, "#>")) inblock = 1; next }
        if (line ~ /^[ \t]*#/) next
        while (length(line) > 0) {
            sub(/^[ \t,()@]+/, "", line)
            if (line == "") break
            c = substr(line, 1, 1)
            if (c == "#") break
            if (c == "\"" || c == "\047") {
                end = index(substr(line, 2), c)
                if (end == 0) { tok = substr(line, 2); line = "" }
                else { tok = substr(line, 2, end - 1); line = substr(line, end + 2) }
            } else {
                match(line, /^[^ \t,()@]+/)
                tok = substr(line, 1, RLENGTH)
                line = substr(line, RLENGTH + 1)
            }
            word(tok)
        }
    }'
}

compose_publishes() { # file
    tr -d '\r' < "$1" 2>/dev/null | awk '
    function emit(v) { printf "%d\t%s\n", NR, v }
    function item(v,    q, e) {
        sub(/^[ \t]+/, "", v)
        q = substr(v, 1, 1)
        if (q == "\"" || q == "\047") { e = index(substr(v, 2), q); v = (e == 0) ? substr(v, 2) : substr(v, 2, e - 1) }
        else { sub(/[ \t]+#.*$/, "", v); sub(/[ \t]+$/, "", v) }
        if (v ~ /^[A-Za-z_]+:([ \t]|$)/) emit("*long*"); else emit(v)
    }
    {
        line = $0
        if (line ~ /^[ \t]*#/) next
        body = line; sub(/^[ \t]+/, "", body)
        ind = length(line) - length(body)
        if (body == "") next
        if (inports) {
            if (ind > pind || (ind == pind && body ~ /^-([ \t]|$)/)) {
                if (body ~ /^-([ \t]|$)/) item(substr(body, 2))
                next
            }
            inports = 0
        }
        if (body ~ /^ports:[ \t]*(#.*)?$/) { inports = 1; pind = ind; next }
        if (body ~ /^ports:[ \t]*\[/) {
            rest = body; sub(/^ports:[ \t]*\[/, "", rest)
            if (index(rest, "]") == 0) { emit("*flow*"); next }
            sub(/\].*$/, "", rest)
            n = split(rest, parts, ",")
            for (k = 1; k <= n; k++) if (parts[k] ~ /[^ \t]/) item(parts[k])
        }
    }'
}

publish_verdict() { # raw-value; prints why it is not loopback-only, nothing when it is
    local v="$1" sq="'" container rest ip
    case "$v" in
        '*all*') echo 'publishes every exposed port on every interface'; return ;;
        '*long*') echo 'is written in the long form, which this check cannot verify; use host-address:host-port:container-port'; return ;;
        '*flow*') echo 'is a multi-line flow list, which this check cannot verify'; return ;;
    esac
    v="$(printf '%s' "$v" | sed -e "s/^[\"$sq]//" -e "s/[\"$sq]\$//" -e 's/\$([^)]*)/X/g' -e 's/\${[^}]*}/X/g' \
        -e 's/\$[A-Za-z_][A-Za-z0-9_]*:[A-Za-z_][A-Za-z0-9_]*/X/g' -e 's/\$[A-Za-z0-9_][A-Za-z0-9_]*/X/g')"
    container="${v##*:}"
    container="${container%%/*}"
    case "$v" in *:*) rest="${v%:*}" ;; *) rest='' ;; esac
    case "$rest" in *:*) ip="${rest%:*}" ;; *) ip='' ;; esac
    case "$ip" in
        127.0.0.1) return 0 ;;
        ''|0|0.0.0.0|:|'[::]'|'[::0]') echo "(container port $container) binds every interface" ;;
        *) echo "(container port $container) names host address '$ip', not the literal 127.0.0.1" ;;
    esac
}

rule_publish() {
    local f kind seen line value reason
    unreadable publish.loopback && return
    for f in "$psm1" "$mac" "$linux" "$compose"; do
        kind=wrapper
        if [ "$f" = "$compose" ]; then kind=compose; fi
        seen=0
        while IFS=$'\t' read -r line value; do
            if [ -z "$line" ]; then continue; fi
            seen=$((seen + 1))
            reason="$(publish_verdict "$value")"
            if [ -n "$reason" ]; then problem "$(rel "$f"):$line: publish \"$value\" $reason"; fi
        done < <("${kind}_publishes" "$f")
        if [ "$seen" -eq 0 ]; then problem "$(rel "$f"): no publish found, so this check no longer understands how the file publishes ports"; fi
    done
    finish publish.loopback 'every publish in the psm1, both drivers and compose is on 127.0.0.1'
}

final_stage_env() { # Dockerfile; prints NAME<TAB>VALUE for every ENV of the stage named final
    tr -d '\r' < "$1" 2>/dev/null | awk '
    function env_pairs(text,    n, parts, i, t, eq) {
        n = split(text, parts, /[ \t]+/)
        for (i = 1; i <= n; i++) {
            t = parts[i]
            if (t == "") continue
            eq = index(t, "=")
            if (eq > 1) printf "%s\t%s\n", substr(t, 1, eq - 1), substr(t, eq + 1)
            else if (i == 1) { sub(/^[^ \t]+[ \t]*/, "", text); printf "%s\t%s\n", t, text; return }
        }
    }
    /^[ \t]*#/ { next }
    {
        line = $0
        more = (line ~ /\\[ \t]*$/)
        sub(/\\[ \t]*$/, "", line)
        buf = cont ? buf " " line : line
        cont = more
        if (more) next
        if (buf ~ /^[ \t]*[Ff][Rr][Oo][Mm][ \t]/) {
            in_final = (tolower(buf) ~ /[ \t]as[ \t]+final[ \t]*$/)
            if (in_final) print "*stage*\t"
        } else if (in_final && buf ~ /^[ \t]*[Ee][Nn][Vv][ \t]/) {
            sub(/^[ \t]*[Ee][Nn][Vv][ \t]+/, "", buf)
            env_pairs(buf)
        }
    }'
}

rule_image_env() {
    local dockerfile="$root/Dockerfile" pairs name value
    if [ ! -f "$dockerfile" ]; then problem "cannot read Dockerfile"; finish image.env ''; return; fi
    pairs="$(final_stage_env "$dockerfile")"
    if ! has_line "$(printf '%s\n' "$pairs" | cut -f1)" '*stage*'; then
        problem "Dockerfile: no stage named final"
    else
        for name in CODER_AGENT_HARNESS VISION_HOME VISION_HOST VISION_PORT VISION_DATA_DIR; do
            value="$(printf '%s\n' "$pairs" | awk -F '\t' -v n="$name" '$1 == n { v = $2 } END { print v }')"
            if [ -z "$value" ]; then problem "Dockerfile: the final stage has no ENV $name"; fi
        done
    fi
    finish image.env 'the final stage sets ENV for CODER_AGENT_HARNESS and the static VISION_ variables'
}

# A walk counts as gated when an enclosing if, in its then branch, compares the folder's `stat -c %u` with =.
# Only that shape is read: a gate written another way fails the rule with its line, and this is what to extend.
vision_walks() { # file; prints <line> TAB <gated | why not> for every recursive chown over the Vision data folder
    tr -d '\r' < "$1" 2>/dev/null | awk '
    function names_data_dir(t) { return (t ~ /VISION_DATA_DIR/ || t ~ /\/data\/vision/) }
    function gates(c) {
        return (names_data_dir(c) && c ~ /stat[ \t]+-c[ \t]+%u/ && c ~ /[ \t]=[ \t]/ && c !~ /!=/)
    }
    function gated(extra,    d) {
        if (gates(extra)) return 1
        for (d = depth; d >= 1; d--) if (!in_else[d] && gates(cond[d])) return 1
        return 0
    }
    function walk(t) {
        if (!names_data_dir(t)) return 0
        return (t ~ /find[ \t].*-exec[ \t]+chown/ || t ~ /chown[ \t]+(-[A-Za-z]*R[A-Za-z]*|--recursive)[ \t]/)
    }
    /^[ \t]*#/ { next }
    {
        line = $0
        more = (line ~ /\\[ \t]*$/)
        sub(/\\[ \t]*$/, "", line)
        if (cont) buf = buf " " line
        else { buf = line; first = NR }
        cont = more
        if (more) next
        text = buf
        sub(/^[ \t]+/, "", text)
        if (pending) {
            cond[depth] = cond[depth] " " text
            if (text ~ /(^|[ \t;])then([ \t;]|$)/) pending = 0
            next
        }
        if (text ~ /^if[ \t]/) {
            if (text ~ /;[ \t]*fi([ \t;]|$)/) {
                if (walk(text)) print first "\t" (gated(text) ? "gated" : "not under an if that re-stats the folder owner")
                next
            }
            depth++
            cond[depth] = text
            in_else[depth] = 0
            if (text !~ /(^|[ \t;])then([ \t;]|$)/) pending = 1
            next
        }
        if (text ~ /^elif[ \t]/) { cond[depth] = text; in_else[depth] = 0; next }
        if (text ~ /^else([ \t;]|$)/) { in_else[depth] = 1; next }
        if (text ~ /^fi([ \t;]|$)/) { if (depth > 0) depth--; next }
        if (walk(text)) print first "\t" (gated("") ? "gated" : "not under an if that re-stats the folder owner")
    }'
}

rule_entrypoint_gate() {
    local f="$root/dep/docker/entrypoint.sh" seen=0 line state
    if [ ! -f "$f" ]; then problem 'cannot read dep/docker/entrypoint.sh'; finish entrypoint.chown-gate ''; return; fi
    while IFS=$'\t' read -r line state; do
        if [ -z "$line" ]; then continue; fi
        seen=$((seen + 1))
        if [ "$state" != gated ]; then problem "$(rel "$f"):$line: a recursive chown over the Vision data folder is $state"; fi
    done < <(vision_walks "$f")
    if [ "$seen" -eq 0 ]; then problem "$(rel "$f"): no recursive chown over the Vision data folder, so this check no longer understands how the entrypoint re-owns it"; fi
    finish entrypoint.chown-gate 'every recursive chown over the Vision data folder sits under an if that re-stats its owner with stat -c %u'
}

term_scope() {
    local f
    git_files -z | while IFS= read -r -d '' f; do
        case "$f" in
            .claude/*|.playwright-mcp/*|prototype/*|Dockerfile|dep/scripts/forbidden-terms.txt|dep/scripts/test.ps1) continue ;;
        esac
        if [ -f "$root/$f" ]; then printf '%s\0' "$f"; fi
    done
}

rule_terms() {
    local f hits='' found total
    if ! in_git; then skipped terms.forbidden "$root is not a git checkout"; return; fi
    if [ ! -f "$termlist" ]; then problem "cannot read $(rel "$termlist")"; finish terms.forbidden ''; return; fi
    : | LC_ALL=C grep -Eif "$termlist" >/dev/null 2>&1
    if [ "$?" -gt 1 ]; then
        problem "grep rejects $(rel "$termlist")"
        finish terms.forbidden ''
        return
    fi
    while IFS= read -r f; do
        if [ -z "$f" ]; then continue; fi
        found="$(LC_ALL=C sed 's#\.claude/##g' "$root/$f" | LC_ALL=C grep -nEif "$termlist" | cut -c1-120 | awk -v p="$f" '{ print p ":" $0 }')"
        if [ -n "$found" ]; then hits="$hits$found"$'\n'; fi
    done < <(cd "$root" && term_scope | LC_ALL=C xargs -0 grep -lIEif "$termlist" -- 2>/dev/null)
    if [ -n "$hits" ]; then
        total="$(printf '%s' "$hits" | grep -c '')"
        while IFS= read -r found; do problem "$found"; done < <(printf '%s' "$hits" | sed -n 1,25p)
        if [ "$total" -gt 25 ]; then problem "... and $((total - 25)) more"; fi
    fi
    finish terms.forbidden 'no tracked file outside the exempt paths matches the forbidden terms'
}

list_line_problem() { # line
    case "$1" in
        *[![:space:]]*) ;;
        *) echo 'is blank, which grep reads as a pattern that matches every line'; return ;;
    esac
    case "$1" in
        '*'*) echo 'starts with *, which grep accepts and a JavaScript RegExp rejects' ;;
        *'[[:'*|*'[[.'*|*'[[='*) echo 'uses a POSIX bracket class, which a JavaScript RegExp reads as a plain set' ;;
        *'\<'*|*'\>'*) echo 'uses \< or \>, which mean word edges to grep and a literal character to a JavaScript RegExp' ;;
        *'\'[1-9]*) echo 'uses a back-reference, which the two engines resolve differently' ;;
        *'(?'*) echo 'uses (? syntax, which the two engines read differently' ;;
        *'\d'*|*'\D'*) echo 'uses \d, which is a digit class to a JavaScript RegExp and not to grep' ;;
    esac
}

rule_term_list() {
    local n=0 line reason
    if [ ! -f "$termlist" ]; then problem "cannot read $(rel "$termlist")"; finish terms.list-syntax ''; return; fi
    while IFS= read -r line || [ -n "$line" ]; do
        n=$((n + 1))
        line="${line%$'\r'}"
        reason="$(list_line_problem "$line")"
        if [ -n "$reason" ]; then problem "$(rel "$termlist"):$n: $reason"; fi
    done < "$termlist"
    finish terms.list-syntax "$(rel "$termlist") uses only syntax that grep -E and a JavaScript RegExp read alike"
}

rule_exec_bit() {
    local rec mode f first2
    if ! in_git; then skipped exec.bit "$root is not a git checkout"; return; fi
    while IFS= read -r -d '' rec; do
        mode="${rec%% *}"
        f="${rec#*$'\t'}"
        if [ "$mode" != 100644 ]; then continue; fi
        case "$f" in .claude/*|prototype/*) continue ;; esac
        if [ ! -f "$root/$f" ]; then continue; fi
        first2=''
        IFS= read -r -n 2 first2 < "$root/$f" || true
        if [ "$first2" = '#!' ]; then problem "$f has a shebang but is committed 100644; fix: git update-index --chmod=+x $f"; fi
    done < <(git_files -s -z)
    finish exec.bit 'every tracked file with a shebang outside .claude/ and prototype/ is 100755'
}

rule_graph() {
    local out rc lines oks fails line
    if ! command -v node >/dev/null 2>&1; then
        skipped 'graph.*, css.*' 'node is not on PATH, so check-vision.mjs did not run'
        return
    fi
    out="$(node "$here/check-vision.mjs" --root "$root" 2>&1)"
    rc=$?
    lines="$(printf '%s\n' "$out" | grep '^  ')"
    oks="$(printf '%s\n' "$lines" | grep -c '^  ok  ')"
    fails="$(printf '%s\n' "$lines" | grep -c '^  FAIL  ')"
    if { [ "$rc" -ne 0 ] && [ "$rc" -ne 1 ]; } || { [ "$rc" -eq 1 ] && [ "$fails" -eq 0 ]; }; then
        rules=$((rules + 1))
        failed=$((failed + 1))
        printf '  %-4s  %-24s  check-vision.mjs exited %s\n' FAIL graph.run "$rc"
        while IFS= read -r line; do printf '        %s\n' "$line"; done <<< "$out"
        return
    fi
    printf '%s\n' "$lines"
    rules=$((rules + oks + fails))
    failed=$((failed + fails))
}

run_rules() {
    local f
    psm1="$root/dep/windows/posh-codeWrapper/posh-codeWrapper.psm1"
    mac="$root/dep/macos/bin/coder"
    linux="$root/dep/linux/bin/coder"
    compose="$root/docker-compose.yml"
    termlist="$root/dep/scripts/forbidden-terms.txt"
    missing=''
    for f in "$psm1" "$mac" "$linux" "$compose"; do
        if [ ! -f "$f" ]; then missing="$missing $(rel "$f")"; fi
    done
    if [ -z "$missing" ]; then
        base_psm1="$(psm1_constant VisionPortBase)"
        base_mac="$(driver_constant "$mac" VISION_PORT_BASE)"
        base_linux="$(driver_constant "$linux" VISION_PORT_BASE)"
        span_psm1="$(psm1_constant VisionPortSpan)"
        span_mac="$(driver_constant "$mac" VISION_PORT_SPAN)"
        span_linux="$(driver_constant "$linux" VISION_PORT_SPAN)"
        base="${base_psm1:-${base_mac:-$base_linux}}"
        span="${span_psm1:-${span_mac:-$span_linux}}"
    fi
    rule_port_base
    rule_port_span
    rule_compose_port
    rule_data_mount
    rule_commands
    rule_publish
    rule_image_env
    rule_entrypoint_gate
    rule_terms
    rule_term_list
    rule_exec_bit
    rule_graph
    if [ "$failed" -gt 0 ]; then
        printf 'check-vision: %d of %d rules failed\n' "$failed" "$rules"
        return 1
    fi
    printf 'check-vision: ok (%d rules)\n' "$rules"
}

crlf() { awk '{ printf "%s\r\n", $0 }'; }

write_wrapper_body() { # with-vision
    echo 'new_container() {'
    echo '    local a=(run --detach'
    echo '             --publish "127.0.0.1:$1:22"'
    if [ "$1" = 1 ]; then
        echo '             --publish "127.0.0.1:$2:9999"'
    fi
    echo '             --restart unless-stopped)'
    echo '}'
}

write_driver() { # file with-vision
    {
        echo 'PORT_BASE=22000'
        echo 'PORT_SPAN=2000'
        if [ "$2" = 1 ]; then
            echo 'VISION_PORT_BASE=24000'
            echo 'VISION_PORT_SPAN=2000'
            echo "VISION_MOUNT='vision:/data/vision'"
            echo "COMMANDS=('' ssh start clean vision)"
        else
            echo "COMMANDS=('' ssh start clean)"
        fi
        write_wrapper_body "$2"
    } > "$1"
}

write_psm1() { # file with-vision
    {
        echo '$script:PortBase  = 22000'
        echo '$script:PortSpan  = 2000'
        if [ "$2" = 1 ]; then
            echo '$script:VisionPortBase = 24000'
            echo '$script:VisionPortSpan = 2000'
            echo "\$script:VisionMount = 'vision:/data/vision'"
            echo "[ValidateSet('','ssh','start','clean','vision')]"
        else
            echo "[ValidateSet('','ssh','start','clean')]"
        fi
        echo '$a = @('
        echo "    '--publish', \"127.0.0.1:\${Port}:22\","
        if [ "$2" = 1 ]; then
            echo "    '--publish', \"127.0.0.1:\${VisionPort}:9999\","
        fi
        echo "    '--restart','unless-stopped'"
        echo ')'
    } | crlf > "$1"
}

write_compose() { # file with-vision
    {
        echo 'services:'
        echo '  coder:'
        echo '    ports:'
        echo '      # loopback only'
        echo '      - "127.0.0.1:${CODER_SSH_PORT:-22022}:22"'
        if [ "$2" = 1 ]; then echo '      - "127.0.0.1:${CODER_VISION_PORT:-24022}:9999"'; fi
        echo '    environment:'
        echo '      CODER_WORKDIR: "${CODER_WORKDIR:-/work/project}"'
        if [ "$2" = 1 ]; then echo '      VISION_PUBLIC_PORT: "${CODER_VISION_PORT:-24022}"'; fi
        echo '    volumes:'
        echo '      - .:/work/project'
        if [ "$2" = 1 ]; then echo '      - ~/.coder/vision/coder:/data/vision'; fi
    } > "$1"
}

write_package() { # dir name workspace-dependencies...
    local dir="$1" name="$2" deps='' d
    shift 2
    for d in "$@"; do deps="$deps${deps:+, }\"$d\": \"workspace:*\""; done
    mkdir -p "$dir"
    printf '{ "name": "%s", "version": "0.0.0", "dependencies": { %s } }\n' "$name" "$deps" > "$dir/package.json"
}

write_tsconfig() { # dir relative-reference-dirs...
    local dir="$1" refs='' r
    shift
    for r in "$@"; do refs="$refs${refs:+, }{ \"path\": \"$r\" }"; done
    {
        echo '{'
        echo '  // tsc reads this file as JSONC'
        echo '  "compilerOptions": { "rootDir": "src", },'
        echo "  \"references\": [ $refs ],"
        echo '}'
    } > "$dir/tsconfig.json"
}

FIXTURE_SURFACES='editor-bg sidebar-bg activity-bg titlebar-bg statusbar-bg panel-bg tab-inactive-bg tab-active-bg widget-bg menu-bg input-bg card-bg card-bg-2 canvas-bg'

theme_block() { # selector surface fg muted subtle declaration-line...
    local name selector="$1" surface="$2" fg="$3" muted="$4" subtle="$5"
    shift 5
    echo "$selector {"
    for name in $FIXTURE_SURFACES; do echo "  --$name: $surface;"; done
    echo "  --fg: $fg;"
    echo "  --muted: $muted;"
    echo "  --subtle: $subtle;"
    echo '  --scrim: rgb(0 0 0 / 0.45);'
    if [ "$#" -gt 0 ]; then printf '%s\n' "$@"; fi
    echo '}'
}

write_tokens() { # file
    {
        echo '/* a comment with a } and a { in it */'
        theme_block $':root,\n:root[data-theme=\'dark\']' '#1f1f1f' '#cccccc' '#a0a0a0' '#9ba1a8' \
            '  --button-secondary: #313131;' '  --button-secondary-hover: #3c3c3c;' '  --list-hover: #2a2d2e;' \
            '  --list-active: #04395e;' '  --list-active-fg: #ffffff;' '  --list-inactive-active: #37373d;' \
            '  --on-accent: #ffffff;' '  --accent: #0078d4;' '  --accent-hover: #026ec1;' '  --activity-badge-bg: #0078d4;' \
            '  --error-fill: #da3633;' '  --running-fill: #1f6feb;' '  --review-fill: #8957e5;' '  --badge-bg: #616161;' '  --badge-fg: #f8f8f8;' \
            '  --card-bg-2: var(--card-bg);' '  --line-number: #9198a1;' '  --line-number-active: #cccccc;' \
            '  --diff-add-bg: rgb(46 160 67 / 0.15);' '  --diff-add-strong: rgb(46 160 67 / 0.25);' \
            '  --diff-del-bg: rgb(248 81 73 / 0.15);' '  --diff-del-strong: rgb(248 81 73 / 0.25);' \
            '  --syn-comment: #9dbc8f;' '  --syn-regex: #e8b4b4;'
        theme_block ":root[data-theme='light']" '#ffffff' '#3b3b3b' '#666666' '#666666' \
            '  --button-secondary: #e5e5e5;' '  --button-secondary-hover: #cccccc;' '  --list-hover: #f2f2f2;' \
            '  --list-active: #e8e8e8;' '  --list-active-fg: #1f1f1f;' '  --list-inactive-active: #e4e6f1;' \
            '  --on-accent: #ffffff;' '  --accent: #005fb8;' '  --accent-hover: #0258a8;' '  --activity-badge-bg: #005fb8;' \
            '  --error-fill: #d1242f;' '  --running-fill: #0969da;' '  --review-fill: #8250df;' '  --badge-bg: #cccccc;' '  --badge-fg: #3b3b3b;' \
            '  --line-number: #636a74;' '  --line-number-active: #171184;' \
            '  --diff-add-bg: rgb(26 127 55 / 0.1);' '  --diff-add-strong: rgb(26 127 55 / 0.2);' \
            '  --diff-del-bg: rgb(209 36 47 / 0.1);' '  --diff-del-strong: rgb(209 36 47 / 0.2);' \
            '  --syn-comment: #006600;' '  --syn-regex: #811f3f;'
        theme_block ":root[data-theme='high-contrast']" '#000000' '#ffffff' '#d0d0d0' '#b8b8b8' \
            '  --button-secondary: #2a2a2a;' '  --button-secondary-hover: #404040;' '  --list-hover: #2d2d2d;' \
            '  --list-active: #0f4a85;' '  --list-active-fg: #ffffff;' '  --list-inactive-active: #3a3a3a;' \
            '  --on-accent: #000000;' '  --accent: #1aebff;' '  --accent-hover: #73f3ff;' '  --activity-badge-bg: #1aebff;' \
            '  --error-fill: #ff7b72;' '  --running-fill: #75beff;' '  --review-fill: #d2a8ff;' '  --badge-bg: #ffffff;' '  --badge-fg: #000000;' \
            '  --line-number: #c6c6c6;' '  --line-number-active: #ffffff;' \
            '  --diff-add-bg: rgb(86 211 100 / 0.22);' '  --diff-add-strong: rgb(86 211 100 / 0.26);' \
            '  --diff-del-bg: rgb(255 123 114 / 0.22);' '  --diff-del-strong: rgb(255 123 114 / 0.26);' \
            '  --syn-comment: #afc9a3;'
        echo ':root {'
        echo '  --font-ui: sans-serif;'
        echo '}'
        echo '@media (prefers-reduced-motion: reduce) {'
        echo '  :root {'
        echo '    --dur: 0ms;'
        echo '  }'
        echo '}'
    } > "$1"
}

write_area_css() { # file
    {
        echo "/* a comment with a } and a { in it */"
        echo '@layer components {'
        echo "  .area::before { content: '}{'; }"
        echo '  @media (min-width: 1px) { .area { color: red; } }'
        echo '  .area { background: url("data:image/svg+xml,%7B"); }'
        echo '}'
    } > "$1"
}

write_css_list() { # file
    {
        echo '{'
        echo '  "foundation": ['
        echo '    "styles/tailwind.css"'
        echo '  ],'
        echo '  "legacy": ['
        echo '    "area/area.css"'
        echo '  ]'
        echo '}'
    } > "$1"
}

write_system_contract() { # file
    {
        echo "import { z } from 'zod';"
        echo '// systemContract.nothing is not a procedure'
        echo 'export const systemContract = {'
        echo '    health: { input: z.void(), output: z.object({ state: z.string() }) },'
        echo '    version: { input: z.void(), output: z.string() },'
        echo '    nested: {'
        echo "        deep: { input: z.object({ id: z.string().regex(/[{}]/) }), output: z.void() },"
        echo '    },'
        echo '};'
    } > "$1"
}

write_system_router() { # file variant: clean | partial
    {
        echo "import { systemContract } from '@vision/models';"
        echo "import { procedure, router } from '../services/platform/transport/init.js';"
        echo 'export const systemRouter = router({'
        echo '    health: procedure.input(systemContract.health.input).output(systemContract.health.output).query(() => ({})),'
        echo '    version: procedure.input(systemContract.version.input).output(systemContract.version.output).query(() => ""),'
        if [ "$2" = clean ]; then
            echo '    nested: router({'
            echo '        deep: procedure.input(systemContract.nested.deep.input).output(systemContract.nested.deep.output).query(() => {}),'
            echo '    }),'
        fi
        echo '});'
    } > "$1"
}

write_app_router() { # file variant: clean | none | extra
    {
        echo "import { router } from '../services/platform/transport/init.js';"
        echo 'export const appRouter = router({'
        if [ "$2" != none ]; then echo '    system: systemRouter,'; fi
        echo '    settings: settingsRouter,'
        echo '    workbench: workbenchRouter,'
        echo '    capabilities: capabilitiesRouter((): string[] => []),'
        if [ "$2" = extra ]; then echo '    extra: extraRouter,'; fi
        echo '});'
    } > "$1"
}

write_plain_router() { # vision-dir name
    local v="$1" n="$2"
    {
        echo "import { z } from 'zod';"
        echo "export const ${n}Contract = { get: { input: z.void(), output: z.string() } };"
    } > "$v/packages/models/src/$n.ts"
    {
        echo "import { ${n}Contract } from '@vision/models';"
        echo "export const ${n}Router = router({ get: procedure.input(${n}Contract.get.input).output(${n}Contract.get.output).query(() => '') });"
    } > "$v/apps/server/src/routers/$n.ts"
}

write_demo_contract() { # file
    {
        echo "import { z } from 'zod';"
        echo 'export const demoContract = {'
        echo '    items: { list: { input: z.void(), output: z.array(z.string()) } },'
        echo '};'
    } > "$1"
}

write_contract_router() { # file [extra router name]
    {
        echo 'const t = { router: (routes: unknown) => routes };'
        echo 'export const contractRouter = t.router({'
        for name in system settings workbench capabilities demo ${2:-}; do echo "    ${name}: t.router({})," ; done
        echo '});'
    } > "$1"
}

write_settings() { # file variant: clean | duplicate | no-registry | no-entry | extra-registry
    {
        echo "import { z } from 'zod';"
        if [ "$2" = duplicate ]; then
            echo "export const settingKeys = ['workbench.colorTheme', 'workbench.hiddenViews', 'workbench.colorTheme'] as const;"
        elif [ "$2" = no-registry ]; then
            echo "export const settingKeys = ['workbench.colorTheme', 'workbench.hiddenViews', 'workbench.zoom'] as const;"
        else
            echo "export const settingKeys = ['workbench.colorTheme', 'workbench.hiddenViews'] as const;"
        fi
        echo 'const setting = (schema: z.ZodType, value: unknown) => ({ schema, default: value });'
        echo 'export const settingsRegistry = {'
        echo "    'workbench.colorTheme': setting(z.string(), 'system'),"
        echo "    'workbench.hiddenViews': setting(z.array(z.string()), []),"
        if [ "$2" = extra-registry ]; then echo "    'workbench.zoom': setting(z.number(), 1),"; fi
        echo '};'
        echo 'const entryOf = (key: string) => z.object({ key: z.literal(key), value: z.unknown() });'
        echo "export const settingEntrySchema = z.discriminatedUnion('key', ["
        echo "    entryOf('workbench.colorTheme'),"
        if [ "$2" != no-entry ]; then echo "    entryOf('workbench.hiddenViews'),"; fi
        if [ "$2" = no-registry ]; then echo "    entryOf('workbench.zoom'),"; fi
        echo ']);'
        echo 'export const settingsContract = {'
        echo '    get: { input: z.object({ key: z.string() }), output: settingEntrySchema },'
        echo '};'
    } > "$1"
}

write_env() { # dir variant: clean | undocumented | stale | empty
    local d="$1/apps/server/src/services/platform/config"
    mkdir -p "$d"
    {
        echo "import { z } from 'zod';"
        echo 'export const envSchema = z.object({'
        echo "    VISION_HOST: z.string().default('127.0.0.1'),"
        echo '    VISION_PORT: z.string().optional(),'
        if [ "$2" = undocumented ]; then echo '    VISION_DATA_DIR: z.string().optional(),'; fi
        echo '});'
    } > "$d/env-schema.ts"
    {
        echo '// VISION_UNUSED is not a variable of the schema'
        echo 'export const envHelp: Readonly<Record<string, string>> = {'
        echo "    VISION_HOST: 'address the server listens on',"
        if [ "$2" = empty ]; then echo "    VISION_PORT: '',"; else echo "    VISION_PORT: 'port the server listens on',"; fi
        if [ "$2" = stale ]; then echo "    VISION_GONE: 'a variable the schema dropped',"; fi
        echo '};'
    } > "$d/env-help.ts"
}

write_db() { # dir variant: clean | no-owner | prefix | stale-owner | migration-table | edited | deleted | orphan | gap
    local d="$1/packages/db" kind="$2"
    mkdir -p "$d/src" "$d/drizzle/meta"
    {
        echo "import { sqliteTable, text } from 'drizzle-orm/sqlite-core';"
        echo "export const platformMeta = sqliteTable('platform_meta', { key: text('key') });"
        echo "export const workbenchLayout = sqliteTable('workbench_layout', { mode: text('mode') }, (table) => []);"
        if [ "$kind" = no-owner ]; then echo "export const workbenchExtra = sqliteTable('workbench_extra', { id: text('id') });"; fi
    } > "$d/src/schema.ts"
    {
        echo '// a table is owned by the router whose name prefixes it'
        echo 'export const TABLE_OWNERS: Readonly<Record<string, string>> = {'
        echo "    platform_meta: 'platform',"
        if [ "$kind" = prefix ]; then echo "    workbench_layout: 'platform',"; else echo "    workbench_layout: 'workbench',"; fi
        if [ "$kind" = stale-owner ]; then echo "    platform_gone: 'platform',"; fi
        echo '};'
    } > "$d/src/table-owners.ts"
    printf 'CREATE TABLE `platform_meta` (\n\t`key` text PRIMARY KEY NOT NULL\n);\n' > "$d/drizzle/0000_platform.sql"
    printf 'CREATE TABLE `workbench_layout` (\n\t`mode` text PRIMARY KEY NOT NULL\n);\n--> statement-breakpoint\nCREATE TABLE `__new_workbench_layout` (`mode` text);\n' > "$d/drizzle/0001_workbench.sql"
    local entries='{ "idx": 0, "version": "6", "when": 1000, "tag": "0000_platform", "breakpoints": true },
    { "idx": 1, "version": "6", "when": 2000, "tag": "0001_workbench", "breakpoints": true }'
    case "$kind" in
        migration-table)
            printf 'CREATE TABLE `workbench_extra` (`id` integer);\n' > "$d/drizzle/0002_extra.sql"
            entries="$entries,
    { \"idx\": 2, \"version\": \"6\", \"when\": 3000, \"tag\": \"0002_extra\", \"breakpoints\": true }" ;;
        orphan) printf 'SELECT 1;\n' > "$d/drizzle/0002_orphan.sql" ;;
        gap)
            printf 'SELECT 1;\n' > "$d/drizzle/0003_gap.sql"
            entries="$entries,
    { \"idx\": 3, \"version\": \"6\", \"when\": 3000, \"tag\": \"0003_gap\", \"breakpoints\": true }" ;;
    esac
    printf '{\n  "version": "7",\n  "dialect": "sqlite",\n  "entries": [\n    %s\n  ]\n}\n' "$entries" > "$d/drizzle/meta/_journal.json"
}

write_vision() { # dir
    local v="$1/vision"
    mkdir -p "$v/apps/web/src/styles" "$v/apps/web/src/area" "$v/apps/server/src" "$v/packages/models/src" "$v/packages/ui/src" "$v/tooling/eslint/src"
    write_tokens "$v/packages/ui/src/tokens.css"
    echo "@import 'tailwindcss/theme.css' layer(theme);" > "$v/apps/web/src/styles/tailwind.css"
    write_area_css "$v/apps/web/src/area/area.css"
    write_css_list "$v/apps/web/legacy-css.json"
    printf '{ "name": "vision", "private": true }\n' > "$v/package.json"
    {
        echo '{ "files": [], "references": ['
        echo '  { "path": "apps/server" }, { "path": "apps/web" }, { "path": "packages/models" },'
        echo '  { "path": "packages/db" }, { "path": "packages/ui" }, { "path": "tooling/eslint" } ] }'
    } > "$v/tsconfig.json"
    printf 'packages:\n  - apps/*\n  - packages/*\n  - tooling/*\n\nengineStrict: true\n' > "$v/pnpm-workspace.yaml"
    write_package "$v/apps/web" @vision/web @vision/models @vision/ui
    write_tsconfig "$v/apps/web" ../../packages/models ../../packages/ui
    write_package "$v/apps/server" @vision/server @vision/models
    write_tsconfig "$v/apps/server" ../../packages/models
    write_package "$v/packages/models" @vision/models
    write_tsconfig "$v/packages/models"
    write_package "$v/packages/ui" @vision/ui
    write_tsconfig "$v/packages/ui"
    write_package "$v/packages/db" @vision/db
    write_tsconfig "$v/packages/db"
    write_package "$v/tooling/eslint" @vision/eslint-config
    write_tsconfig "$v/tooling/eslint"
    {
        echo "import { schema } from '@vision/models';"
        echo "import { cx } from '@vision/ui';"
        echo "// import legacy from '@vision/server';"
        echo "const note = \"import x from 'prototype/x'\";"
        echo 'export const view = `${cx(schema)} require("@vision/db")`;'
    } > "$v/apps/web/src/main.ts"
    {
        echo "import { schema } from '@vision/models';"
        echo "export { schema } from '@vision/models';"
        echo "export const load = () => import('./other.js');"
    } > "$v/apps/server/src/main.ts"
    {
        echo "import { cx } from '@vision/ui';"
        echo "export const View = () => <p>{\"don't\"} it's {cx()}</p>;"
        echo "export const re = /import '@vision\\/server'/;"
        echo 'export const text = `import x from "@vision/server"`;'
    } > "$v/apps/web/src/view.tsx"
    echo "export const schema = 1;" > "$v/packages/models/src/index.ts"
    echo "export const cx = (...a: unknown[]) => a.join(' ');" > "$v/packages/ui/src/index.ts"
    echo "export const other = 1;" > "$v/apps/server/src/other.ts"
    mkdir -p "$v/apps/server/src/routers" "$v/apps/web/src/transport/mock"
    write_system_contract "$v/packages/models/src/system.ts"
    write_demo_contract "$v/packages/models/src/demo.ts"
    write_system_router "$v/apps/server/src/routers/system.ts" clean
    for name in settings workbench capabilities; do write_plain_router "$v" "$name"; done
    write_app_router "$v/apps/server/src/routers/index.ts" clean
    printf '{\n  "system": "real",\n  "settings": "real",\n  "workbench": "real",\n  "capabilities": "real",\n  "demo": "mock"\n}\n' > "$v/apps/web/src/transport/router-modes.json"
    echo "import { demoContract } from '@vision/models';" > "$v/apps/web/src/transport/mock/demo.ts"
    echo 'export const demo = { contract: demoContract };' >> "$v/apps/web/src/transport/mock/demo.ts"
    write_settings "$v/packages/models/src/settings.ts" clean
    write_env "$v" clean
    write_db "$v" clean
    printf '{\n  "workspaces": { ".": {} }\n}\n' > "$v/knip.json"
    printf '{ "name": "vision", "private": true, "devDependencies": { "knip": "^5.0.0" } }\n' > "$v/package.json"
    mkdir -p "$v/node_modules/knip/bin"
    printf '{ "name": "knip", "bin": { "knip": "bin/knip.js" } }\n' > "$v/node_modules/knip/package.json"
    printf 'process.exit(0);\n' > "$v/node_modules/knip/bin/knip.js"
    write_contract_router "$v/packages/models/src/contract.ts"
    {
        echo "import { demo } from './demo';"
        echo 'export const mockRouters: Readonly<Record<string, unknown>> = { demo };'
    } > "$v/apps/web/src/transport/mock/routers.ts"
    mkdir -p "$v/apps/server/src/services/source" "$v/apps/server/src/services/platform/boot"
    echo "import { open, rename } from 'node:fs/promises';" > "$v/apps/server/src/services/source/writer.ts"
    echo "import { mkdirSync, renameSync, writeFileSync } from 'node:fs';" > "$v/apps/server/src/services/platform/boot/data-dirs.ts"
    {
        echo "import { readFileSync, type WriteStream } from 'node:fs';"
        echo "import type { Stats } from 'node:fs';"
        echo "import { stat } from 'node:fs/promises';"
        echo "export const sink = (w: WriteStream, s: Stats) => [readFileSync, stat, w, s];"
    } > "$v/apps/server/src/reader.ts"
    echo "import { writeFileSync } from 'node:fs';" > "$v/apps/server/src/scratch.test.ts"
    echo 'const code = "import a from \"prototype/a\"; import b from \"@vision/server\"";' > "$v/tooling/eslint/src/rule.test.ts"
}

fill() { # file bytes [random]
    if [ "${3:-}" = random ]; then
        head -c "$(($2 * 2))" /dev/urandom | base64 | tr -d '\n=+/' | head -c "$2" > "$1"
    else
        head -c "$2" /dev/zero | tr '\0' 'a' > "$1"
    fi
}

json_edit() { # file javascript-statement-on-j
    node -e 'const fs = require("fs"); const j = JSON.parse(fs.readFileSync(process.argv[1], "utf8")); eval(process.argv[2]); fs.writeFileSync(process.argv[1], JSON.stringify(j, null, 2) + "\n");' "$1" "$2"
}

write_playwright() { # file median-ms
    printf '#!/bin/sh\necho '"'"'VISION_TTI {"medianMs": %s, "samples": [%s]}'"'"'\n' "$2" "$2" > "$1"
    chmod +x "$1"
}

write_playwright_sequence() { # file median-ms...: the Nth run prints the Nth median, the last one repeating; "$file.count" counts the runs
    local f="$1" i=0 m
    shift
    {
        echo '#!/bin/sh'
        echo 'c="$0.count"; n=$(cat "$c" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$c"'
        echo 'case $n in'
        for m in "$@"; do i=$((i + 1)); echo "    $i) m=$m ;;"; done
        echo "    *) m=$m ;;"
        echo 'esac'
        echo 'echo "VISION_TTI {\"medianMs\": $m, \"samples\": [$m]}"'
    } > "$f"
    chmod +x "$f"
}

write_budgets() { # dir: a built web app, a stand-in for the browser run, and the budgets measured from them
    local d="$1" v="$1/vision" dist="$1/vision/apps/web/dist"
    mkdir -p "$dist/assets" "$v/tooling/e2e/node_modules/.bin"
    {
        echo '<!doctype html><html><head>'
        echo '<script type="module" crossorigin src="/assets/index-AAAA.js"></script>'
        echo '<link rel="modulepreload" crossorigin href="/assets/vendor-BBBB.js">'
        echo '<link rel="stylesheet" crossorigin href="/assets/index-CCCC.css">'
        echo '</head><body><div id="root"></div></body></html>'
    } > "$dist/index.html"
    fill "$dist/assets/index-AAAA.js" 1000
    fill "$dist/assets/vendor-BBBB.js" 500
    fill "$dist/assets/index-CCCC.css" 400
    fill "$dist/assets/AgentsWindow-DDDD.js" 300
    fill "$dist/assets/Small-EEEE.js" 100
    fill "$dist/assets/Lazy-FFFF.css" 50
    write_playwright "$v/tooling/e2e/node_modules/.bin/playwright" 400
    printf '{\n  "chunkBaseline": { "method": "fixture" }\n}\n' > "$v/budgets.json"
    node "$here/check-vision.mjs" --root "$d" --budgets --update >/dev/null
}

write_dockerfile() { # file variant: clean | no-harness | no-port | wrong-stage
    local f="$1" v="$2"
    {
        echo '# syntax=docker/dockerfile:1.7'
        echo 'ARG CODER_AGENT_HARNESS=1'
        echo 'FROM node:24-bookworm AS nodetools'
        echo 'ENV npm_config_prefix=/opt/nodetools'
        if [ "$v" = wrong-stage ]; then echo 'ENV VISION_HOME=/opt/vision'; fi
        echo 'FROM node:24-bookworm AS final'
        echo 'ARG CODER_AGENT_HARNESS'
        echo 'ENV HOME=/home/coder \'
        echo '    # a comment inside the continuation'
        if [ "$v" != wrong-stage ]; then echo '    VISION_HOME=/opt/vision \'; fi
        echo '    VISION_HOST=0.0.0.0 \'
        if [ "$v" != no-port ]; then echo '    VISION_PORT=9999 \'; fi
        echo '    VISION_DATA_DIR=/data/vision'
        if [ "$v" != no-harness ]; then echo 'ENV CODER_AGENT_HARNESS=${CODER_AGENT_HARNESS}'; fi
        echo 'FROM scratch AS later'
        echo 'ENV ONLY_HERE=1'
    } > "$f"
}

write_entrypoint() { # file variant: clean | ungated | else | other-dir | negated | recursive | no-walk
    local f="$1" v="$2"
    {
        echo 'U=coder'
        echo 'VISION_DATA_DIR="${VISION_DATA_DIR:-/data/vision}"'
        echo '_cuid=$(id -u $U)'
        echo 'chown $U:$U "$VISION_DATA_DIR" 2>/dev/null || true'
        echo 'find /opt/nvim/state ! -user "$U" -exec chown $U:$U {} + 2>/dev/null || true'
        case "$v" in
            clean)
                echo 'if [ "$(stat -c %u "$VISION_DATA_DIR" 2>/dev/null)" = "$_cuid" ]; then'
                echo '    find "$VISION_DATA_DIR" ! -user "$U" \'
                echo '        -exec chown $U:$U {} + 2>/dev/null || true'
                echo 'fi' ;;
            ungated)
                echo '# if [ "$(stat -c %u "$VISION_DATA_DIR" 2>/dev/null)" = "$_cuid" ]; then'
                echo 'find "$VISION_DATA_DIR" ! -user "$U" -exec chown $U:$U {} + 2>/dev/null || true' ;;
            else)
                echo 'if [ "$(stat -c %u "$VISION_DATA_DIR" 2>/dev/null)" = "$_cuid" ]; then'
                echo '    true'
                echo 'else'
                echo '    find "$VISION_DATA_DIR" ! -user "$U" -exec chown $U:$U {} + 2>/dev/null || true'
                echo 'fi' ;;
            other-dir)
                echo 'if [ "$(stat -c %u "$HOME" 2>/dev/null)" = "$_cuid" ]; then'
                echo '    find "$VISION_DATA_DIR" ! -user "$U" -exec chown $U:$U {} + 2>/dev/null || true'
                echo 'fi' ;;
            negated)
                echo 'if [ "$(stat -c %u "$VISION_DATA_DIR" 2>/dev/null)" != "$_cuid" ]; then'
                echo '    find "$VISION_DATA_DIR" ! -user "$U" -exec chown $U:$U {} + 2>/dev/null || true'
                echo 'fi' ;;
            recursive)
                echo 'if [ "$(stat -c %u "$VISION_DATA_DIR" 2>/dev/null)" = "$_cuid" ]; then'
                echo '    find "$VISION_DATA_DIR" ! -user "$U" -exec chown $U:$U {} + 2>/dev/null || true'
                echo 'fi'
                echo 'chown -R $U:$U "$VISION_DATA_DIR"' ;;
            no-walk) ;;
        esac
    } > "$f"
}

write_tree() { # dir with-vision
    local d="$1"
    mkdir -p "$d/dep/windows/posh-codeWrapper" "$d/dep/macos/bin" "$d/dep/linux/bin" "$d/dep/scripts" \
        "$d/dep/docker" "$d/tools" "$d/docs" "$d/prototype" "$d/.claude/"
    printf '[c]laude\n[z]ebra\n' > "$d/dep/scripts/forbidden-terms.txt"
    write_psm1 "$d/dep/windows/posh-codeWrapper/posh-codeWrapper.psm1" "$2"
    write_driver "$d/dep/macos/bin/coder" "$2"
    write_driver "$d/dep/linux/bin/coder" "$2"
    write_compose "$d/docker-compose.yml" "$2"
    write_dockerfile "$d/Dockerfile" clean
    write_entrypoint "$d/dep/docker/entrypoint.sh" clean
    printf '#!/bin/sh\necho ok\n' > "$d/tools/run.sh"
    chmod +x "$d/tools/run.sh"
    printf '#!/bin/sh\necho old\n' > "$d/prototype/old.sh"
    printf '#!/bin/sh\necho vendored\n' > "$d/.claude/vendored.sh"
    printf 'the plans live under .claude/docs\n' > "$d/docs/ref.md"
    write_vision "$d"
    git -C "$d" init -q 2>/dev/null
    git -C "$d" add -A >/dev/null 2>&1
    git -C "$d" update-index --chmod=+x tools/run.sh
    git -C "$d" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -q -m fixture >/dev/null 2>&1
}

edit() { # file sed-expression
    sed "$2" "$1" > "$1.new" && cat "$1.new" > "$1" && rm -f "$1.new"
}

seed() { # case dir
    local d="$2" wrapper_module="$2/dep/windows/posh-codeWrapper/posh-codeWrapper.psm1"
    case "$1" in
        drift.port-base) edit "$d/dep/linux/bin/coder" 's/^VISION_PORT_BASE=24000/VISION_PORT_BASE=24001/' ;;
        drift.port-span) edit "$d/dep/macos/bin/coder" 's/^VISION_PORT_SPAN=2000/VISION_PORT_SPAN=2001/' ;;
        drift.compose-port) edit "$d/docker-compose.yml" 's/CODER_VISION_PORT:-24022/CODER_VISION_PORT:-30000/' ;;
        drift.data-mount) edit "$d/dep/linux/bin/coder" '/:\/data\/vision/d' ;;
        drift.data-mount/host) edit "$d/docker-compose.yml" 's|~/.coder/vision/coder|~/.coder/scratch/coder|' ;;
        drift.data-mount/path) edit "$wrapper_module" "s|vision:/data/vision|vision:/data/other|" ;;
        drift.commands) edit "$d/dep/macos/bin/coder" 's/ vision)/)/' ;;
        publish.loopback/compose) edit "$d/docker-compose.yml" 's/"127.0.0.1:\${CODER_VISION_PORT/"0.0.0.0:${CODER_VISION_PORT/' ;;
        publish.loopback/no-address) edit "$d/dep/macos/bin/coder" 's/"127.0.0.1:\$2:9999"/"$2:9999"/' ;;
        publish.loopback/short-flag) edit "$d/dep/linux/bin/coder" 's/--publish "127.0.0.1:\$2:9999"/-p "[::]:$2:9999"/' ;;
        publish.loopback/psm1) edit "$wrapper_module" "s/127.0.0.1:\\\${Port}:22/0.0.0.0:\${Port}:22/" ;;
        publish.loopback/long-form) edit "$d/docker-compose.yml" 's/^      - "127.0.0.1:\${CODER_VISION_PORT:-24022}:9999"/      - target: 9999/' ;;
        image.env/harness) write_dockerfile "$d/Dockerfile" no-harness ;;
        image.env/port) write_dockerfile "$d/Dockerfile" no-port ;;
        image.env/stage) write_dockerfile "$d/Dockerfile" wrong-stage ;;
        image.env/missing) rm "$d/Dockerfile" ;;
        entrypoint.chown-gate/ungated) write_entrypoint "$d/dep/docker/entrypoint.sh" ungated ;;
        entrypoint.chown-gate/else) write_entrypoint "$d/dep/docker/entrypoint.sh" else ;;
        entrypoint.chown-gate/other-dir) write_entrypoint "$d/dep/docker/entrypoint.sh" other-dir ;;
        entrypoint.chown-gate/negated) write_entrypoint "$d/dep/docker/entrypoint.sh" negated ;;
        entrypoint.chown-gate/recursive) write_entrypoint "$d/dep/docker/entrypoint.sh" recursive ;;
        entrypoint.chown-gate/no-walk) write_entrypoint "$d/dep/docker/entrypoint.sh" no-walk ;;
        entrypoint.chown-gate/missing) rm "$d/dep/docker/entrypoint.sh" ;;
        terms.forbidden) printf 'a zebra was here\n' > "$d/docs/notes.md" ;;
        terms.list-syntax) printf '[[:digit:]]zzq-fixture\n' >> "$d/dep/scripts/forbidden-terms.txt" ;;
        exec.bit) printf '#!/bin/sh\necho no\n' > "$d/tools/other.sh" ;;
        graph.structure) rm "$d/vision/packages/ui/tsconfig.json" ;;
        graph.references)
            write_package "$d/vision/apps/server" @vision/server @vision/models @vision/ui ;;
        graph.cycle)
            write_package "$d/vision/packages/models" @vision/models @vision/ui
            write_tsconfig "$d/vision/packages/models" ../ui
            write_package "$d/vision/packages/ui" @vision/ui @vision/models
            write_tsconfig "$d/vision/packages/ui" ../models ;;
        graph.boundary)
            printf "import { a } from '@vision/server';\n" > "$d/vision/apps/web/src/esm.ts"
            printf "export * from '@vision/db';\n" > "$d/vision/apps/web/src/reexport.ts"
            printf "export { b } from '@vision/db/deep';\n" > "$d/vision/apps/web/src/named-reexport.ts"
            printf "export const load = () => import('@vision/server');\n" > "$d/vision/apps/web/src/dynamic.ts"
            printf "const s = require('@vision/server');\n" > "$d/vision/apps/web/src/cjs.ts"
            printf "export type T = import('@vision/db').Db;\n" > "$d/vision/apps/web/src/type.ts"
            printf "import legacy = require('@vision/server');\n" > "$d/vision/apps/web/src/equals.ts"
            printf "import p from 'prototype/src/x';\n" > "$d/vision/apps/web/src/proto.ts"
            printf "import e from '../../server/src/main';\n" > "$d/vision/apps/web/src/escape.ts"
            printf "import w from '@vision/web';\n" > "$d/vision/apps/server/src/web-import.ts" ;;
        graph.fs-write)
            printf "import { writeFileSync } from 'node:fs';\n" > "$d/vision/apps/server/src/named.ts"
            printf "import { readFile, rm } from 'node:fs/promises';\n" > "$d/vision/apps/server/src/promises.ts"
            printf "import fs from 'fs';\n" > "$d/vision/apps/server/src/default.ts"
            printf "import * as fs from 'node:fs';\n" > "$d/vision/apps/server/src/namespace.ts"
            printf "import { promises } from 'node:fs';\n" > "$d/vision/apps/server/src/promises-object.ts"
            printf "export const load = () => import('node:fs/promises');\n" > "$d/vision/apps/server/src/dynamic.ts"
            printf "export { rmSync } from 'node:fs';\n" > "$d/vision/apps/server/src/reexport.ts"
            printf "export * from 'fs';\n" > "$d/vision/apps/server/src/reexport-all.ts"
            printf "const fs = require('fs');\n" > "$d/vision/apps/server/src/cjs.ts"
            printf "import { createWriteStream } from 'node:fs';\n" > "$d/vision/apps/web/src/stream.ts" ;;
        graph.fs-write/lookalike)
            mkdir -p "$d/vision/apps/server/src/services/sources"
            printf "import { rename } from 'node:fs/promises';\n" > "$d/vision/apps/server/src/services/sources/lookalike.ts" ;;
        graph.fs-write/neighbour)
            printf "import { rmSync } from 'node:fs';\n" > "$d/vision/apps/server/src/services/platform/boot/instance-lock.ts" ;;
        graph.boundary/manifest)
            write_package "$d/vision/apps/web" @vision/web @vision/models @vision/ui @vision/db
            write_tsconfig "$d/vision/apps/web" ../../packages/models ../../packages/ui ../../packages/db ;;
        graph.routers) rm "$d/vision/apps/server/src/routers/system.ts" ;;
        graph.routers/procedure) write_system_router "$d/vision/apps/server/src/routers/system.ts" partial ;;
        graph.routers/unmounted) write_app_router "$d/vision/apps/server/src/routers/index.ts" none ;;
        graph.routers/unregistered) write_app_router "$d/vision/apps/server/src/routers/index.ts" extra ;;
        graph.routers/contract) rm "$d/vision/packages/models/src/demo.ts" ;;
        graph.routers/contract-name) edit "$d/vision/packages/models/src/demo.ts" 's/demoContract/demoSpec/' ;;
        graph.routers/no-procedures) printf 'export const demoContract = {};\n' > "$d/vision/packages/models/src/demo.ts" ;;
        graph.routers/handler) rm "$d/vision/apps/web/src/transport/mock/demo.ts" ;;
        graph.routers/handler-contract) printf "export const demo = {};\n" > "$d/vision/apps/web/src/transport/mock/demo.ts" ;;
        graph.routers/mode) edit "$d/vision/apps/web/src/transport/router-modes.json" 's/"mock"/"sham"/' ;;
        graph.routers/xr-28) edit "$d/vision/apps/web/src/transport/router-modes.json" 's/"system": "real"/"system": "mock"/' ;;
        graph.routers/contract-router) write_contract_router "$d/vision/packages/models/src/contract.ts" agents ;;
        graph.routers/contract-router-file) rm "$d/vision/packages/models/src/contract.ts" ;;
        graph.routers/mock-registry)
            edit "$d/vision/apps/web/src/transport/router-modes.json" 's/"demo": "mock"/"demo": "mock", "agents": "mock"/'
            printf "import { z } from 'zod';\nexport const agentsContract = { list: { input: z.void(), output: z.array(z.string()) } };\n" > "$d/vision/packages/models/src/agents.ts"
            printf "import { agentsContract } from '@vision/models';\nexport const agents = { contract: agentsContract };\n" > "$d/vision/apps/web/src/transport/mock/agents.ts" ;;
        graph.routers/mock-registry-file) rm "$d/vision/apps/web/src/transport/mock/routers.ts" ;;
        graph.routers/registry) rm "$d/vision/apps/web/src/transport/router-modes.json" ;;
        graph.routers/parse) printf '{ "system": ' > "$d/vision/apps/web/src/transport/router-modes.json" ;;
        css.legacy) printf '.extra { color: red; }\n' > "$d/vision/apps/web/src/area/extra.css" ;;
        css.legacy/missing) rm "$d/vision/apps/web/src/area/area.css" ;;
        css.legacy/unlayered) printf '.area { color: red; }\n' > "$d/vision/apps/web/src/area/area.css" ;;
        css.legacy/commented) printf '/* @layer components { */\n.area { color: red; }\n/* } */\n' > "$d/vision/apps/web/src/area/area.css" ;;
        css.legacy/trailing) printf '@layer components {\n  .area { color: red; }\n}\n.later { color: blue; }\n' > "$d/vision/apps/web/src/area/area.css" ;;
        css.legacy/list) rm "$d/vision/apps/web/legacy-css.json" ;;
        css.legacy/duplicate) edit "$d/vision/apps/web/legacy-css.json" 's|    "area/area.css"|    "area/area.css", "area/area.css"|' ;;
        css.contrast) edit "$d/vision/packages/ui/src/tokens.css" 's|^  --subtle: #9ba1a8;|  --subtle: #6e7681;|' ;;
        css.contrast/light) edit "$d/vision/packages/ui/src/tokens.css" 's|^  --muted: #666666;|  --muted: #8b8b8b;|' ;;
        css.contrast/high-contrast) edit "$d/vision/packages/ui/src/tokens.css" 's|^  --subtle: #b8b8b8;|  --subtle: #333333;|' ;;
        css.contrast/inherited)
            edit "$d/vision/packages/ui/src/tokens.css" "/data-theme='high-contrast'/,/^}/ { /^  --muted:/d; s|^  --card-bg: #000000;|  --card-bg: #f0f0f0;|; }" ;;
        css.contrast/var) edit "$d/vision/packages/ui/src/tokens.css" 's|^  --subtle: #9ba1a8;|  --subtle: var(--input-bg);|' ;;
        css.contrast/translucent) edit "$d/vision/packages/ui/src/tokens.css" 's|^  --widget-bg: #1f1f1f;|  --widget-bg: rgb(0 0 0 / 0.5);|' ;;
        css.contrast/undefined) edit "$d/vision/packages/ui/src/tokens.css" '/^  --subtle: #9ba1a8;/d' ;;
        css.contrast/unclassified) printf ':root {\n  --popover-bg: #262626;\n}\n' >> "$d/vision/packages/ui/src/tokens.css" ;;
        css.contrast/no-theme) edit "$d/vision/packages/ui/src/tokens.css" "/data-theme='high-contrast'/,/^}/d" ;;
        css.contrast/interaction)
            edit "$d/vision/packages/ui/src/tokens.css" "/data-theme='light'/,/^}/ s|^  --button-secondary: #e5e5e5;|  --button-secondary: #cccccc;|" ;;
        css.contrast/hover-fg) edit "$d/vision/packages/ui/src/tokens.css" 's|^  --button-secondary-hover: #3c3c3c;|  --button-secondary-hover: #a0a0a0;|' ;;
        css.contrast/pair) edit "$d/vision/packages/ui/src/tokens.css" 's|^  --badge-fg: #3b3b3b;|  --badge-fg: #ffffff;|' ;;
        css.contrast/pair-hc) edit "$d/vision/packages/ui/src/tokens.css" 's|^  --on-accent: #000000;|  --on-accent: #ffffff;|' ;;
        css.contrast/line-number) edit "$d/vision/packages/ui/src/tokens.css" 's|^  --line-number: #9198a1;|  --line-number: #6e7681;|' ;;
        css.contrast/fill) edit "$d/vision/packages/ui/src/tokens.css" 's|^  --error-fill: #da3633;|  --error-fill: #f85149;|' ;;
        css.contrast/syntax) edit "$d/vision/packages/ui/src/tokens.css" 's|^  --syn-comment: #9dbc8f;|  --syn-comment: #6a9955;|' ;;
        css.contrast/syntax-light) edit "$d/vision/packages/ui/src/tokens.css" 's|^  --syn-comment: #006600;|  --syn-comment: #008000;|' ;;
        css.contrast/syntax-inherited) edit "$d/vision/packages/ui/src/tokens.css" 's|^  --syn-regex: #e8b4b4;|  --syn-regex: #e3a4a4;|' ;;
        css.contrast/syntax-strong) edit "$d/vision/packages/ui/src/tokens.css" 's|^  --diff-add-strong: rgb(46 160 67 / 0.25);|  --diff-add-strong: rgb(46 160 67 / 0.45);|' ;;
        css.contrast/syntax-strong-light) edit "$d/vision/packages/ui/src/tokens.css" 's|^  --diff-del-strong: rgb(209 36 47 / 0.2);|  --diff-del-strong: rgb(209 36 47 / 0.45);|' ;;
        css.contrast/syntax-strong-hc) edit "$d/vision/packages/ui/src/tokens.css" 's|^  --diff-add-strong: rgb(86 211 100 / 0.26);|  --diff-add-strong: rgb(86 211 100 / 0.45);|' ;;
        css.contrast/strong-fill) edit "$d/vision/packages/ui/src/tokens.css" '/^  --diff-add-strong: rgb(46 160 67/d' ;;
        css.contrast/diff-fill) edit "$d/vision/packages/ui/src/tokens.css" '/^  --diff-add-bg: rgb(46 160 67/d' ;;
        css.contrast/status) edit "$d/vision/packages/ui/src/tokens.css" 's|^  --list-hover: #2a2d2e;|&  --git-deleted: #c74e39;|' ;;
        css.contrast/status-agent) edit "$d/vision/packages/ui/src/tokens.css" 's|^  --list-hover: #2a2d2e;|&  --st-review: #b98ddc;|' ;;
        css.contrast/status-hc) edit "$d/vision/packages/ui/src/tokens.css" 's|^  --list-hover: #2d2d2d;|&  --error: #ff7b72;|' ;;
        css.contrast/status-inherited) edit "$d/vision/packages/ui/src/tokens.css" 's|^  --list-hover: #2a2d2e;|&  --git-untracked: #73c991;|' ;;
        css.contrast/classify) printf ':root {\n  --overlay-fill: #334455;\n}\n' >> "$d/vision/packages/ui/src/tokens.css" ;;
        css.contrast/missing) rm "$d/vision/packages/ui/src/tokens.css" ;;
        structure.router-inputs)
            printf "import { z } from 'zod';\nexport const demoContract = {\n    items: { list: { input: z.void(), output: z.array(z.string()) } },\n    bare: { output: z.string() },\n};\n" > "$d/vision/packages/models/src/demo.ts" ;;
        structure.router-inputs/not-zod)
            printf "import { z } from 'zod';\nexport const demoContract = {\n    items: { list: { input: 'void', output: z.array(z.string()) } },\n};\n" > "$d/vision/packages/models/src/demo.ts" ;;
        structure.router-inputs/chain) edit "$d/vision/apps/server/src/routers/system.ts" 's/procedure.input(systemContract.version.input).output/procedure.output/' ;;
        structure.router-inputs/no-contracts) rm -r "$d/vision/packages/models/src" ;;
        structure.router-inputs/no-routers) rm -r "$d/vision/apps/server/src/routers" ;;
        structure.table-owners) write_db "$d/vision" no-owner ;;
        structure.table-owners/prefix) write_db "$d/vision" prefix ;;
        structure.table-owners/stale) write_db "$d/vision" stale-owner ;;
        structure.table-owners/migration) write_db "$d/vision" migration-table ;;
        structure.table-owners/missing) rm "$d/vision/packages/db/src/table-owners.ts" ;;
        structure.table-owners/schema-missing) rm "$d/vision/packages/db/src/schema.ts" ;;
        structure.settings-keys) write_settings "$d/vision/packages/models/src/settings.ts" duplicate ;;
        structure.settings-keys/registry) write_settings "$d/vision/packages/models/src/settings.ts" no-registry ;;
        structure.settings-keys/entry) write_settings "$d/vision/packages/models/src/settings.ts" no-entry ;;
        structure.settings-keys/extra) write_settings "$d/vision/packages/models/src/settings.ts" extra-registry ;;
        structure.settings-keys/settings-missing) rm "$d/vision/packages/models/src/settings.ts" ;;
        structure.env-help) write_env "$d/vision" undocumented ;;
        structure.env-help/stale) write_env "$d/vision" stale ;;
        structure.env-help/empty) write_env "$d/vision" empty ;;
        structure.env-help/missing) rm "$d/vision/apps/server/src/services/platform/config/env-help.ts" ;;
        structure.env-help/schema-missing) rm "$d/vision/apps/server/src/services/platform/config/env-schema.ts" ;;
        structure.migrations) edit "$d/vision/packages/db/drizzle/0000_platform.sql" 's/PRIMARY KEY/PRIMARY KEY UNIQUE/' ;;
        structure.migrations/deleted) rm "$d/vision/packages/db/drizzle/0001_workbench.sql" ;;
        structure.migrations/history)
            edit "$d/vision/packages/db/drizzle/0000_platform.sql" 's/PRIMARY KEY/PRIMARY KEY UNIQUE/'
            git -C "$d" add -A >/dev/null 2>&1
            git -C "$d" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -q -m rewrite >/dev/null 2>&1 ;;
        structure.migrations/journal) edit "$d/vision/packages/db/drizzle/meta/_journal.json" 's/"when": 1000/"when": 1001/' ;;
        structure.migrations/orphan) write_db "$d/vision" orphan ;;
        structure.migrations/gap) write_db "$d/vision" gap ;;
        structure.migrations/missing) rm "$d/vision/packages/db/drizzle/meta/_journal.json" ;;
        structure.migrations/no-directory) rm -r "$d/vision/packages/db/drizzle" ;;
        structure.knip) printf 'console.log("Unused files (1)");\nprocess.exit(1);\n' > "$d/vision/node_modules/knip/bin/knip.js" ;;
        structure.knip/silent) printf 'process.exit(2);\n' > "$d/vision/node_modules/knip/bin/knip.js" ;;
        structure.knip/signal) printf "process.kill(process.pid, 'SIGKILL');\n" > "$d/vision/node_modules/knip/bin/knip.js" ;;
        structure.knip/binary) rm "$d/vision/node_modules/knip/bin/knip.js" ;;
        structure.knip/package) rm "$d/vision/node_modules/knip/package.json" ;;
        structure.knip/config) rm "$d/vision/knip.json" ;;
        structure.knip/dependency) printf '{ "name": "vision", "private": true }\n' > "$d/vision/package.json" ;;
        budgets.bundle) fill "$d/vision/apps/web/dist/assets/index-AAAA.js" 1400 ;;
        budgets.bundle/gzip) fill "$d/vision/apps/web/dist/assets/index-AAAA.js" 1000 random ;;
        budgets.bundle/preload) fill "$d/vision/apps/web/dist/assets/vendor-BBBB.js" 900 ;;
        budgets.bundle/lazy) fill "$d/vision/apps/web/dist/assets/AgentsWindow-DDDD.js" 500 ;;
        budgets.bundle/lazy-new) fill "$d/vision/apps/web/dist/assets/Extra-GGGG.js" 400 ;;
        budgets.bundle/css) fill "$d/vision/apps/web/dist/assets/index-CCCC.css" 600 ;;
        budgets.bundle/index) edit "$d/vision/apps/web/dist/index.html" 's|/assets/vendor-BBBB.js|/assets/gone-ZZZZ.js|' ;;
        budgets.bundle/no-index) rm "$d/vision/apps/web/dist/index.html" ;;
        budgets.bundle/no-dist) rm -r "$d/vision/apps/web/dist" ;;
        budgets.tti) write_playwright "$d/vision/tooling/e2e/node_modules/.bin/playwright" 5000 ;;
        budgets.tti/failed) printf '#!/bin/sh\necho no browser\nexit 1\n' > "$d/vision/tooling/e2e/node_modules/.bin/playwright" ;;
        budgets.tti/silent) printf '#!/bin/sh\nexit 0\n' > "$d/vision/tooling/e2e/node_modules/.bin/playwright" ;;
        budgets.tti/malformed) printf '#!/bin/sh\necho VISION_TTI nope\n' > "$d/vision/tooling/e2e/node_modules/.bin/playwright" ;;
        budgets.tti/binary) rm "$d/vision/tooling/e2e/node_modules/.bin/playwright" ;;
        budgets.limits) json_edit "$d/vision/budgets.json" 'j.budgets.limits.tti.ms = 9999' ;;
        budgets.limits/headroom) json_edit "$d/vision/budgets.json" 'j.budgets.limits.initialJs.bytes += 1' ;;
        budgets.limits/measured) json_edit "$d/vision/budgets.json" 'delete j.budgets.measured.initialCss' ;;
        budgets.limits/baseline) json_edit "$d/vision/budgets.json" 'delete j.chunkBaseline' ;;
        budgets.limits/budgets) json_edit "$d/vision/budgets.json" 'delete j.budgets' ;;
        budgets.limits/missing) rm "$d/vision/budgets.json" ;;
        budgets.limits/parse) printf '{ "budgets": ' > "$d/vision/budgets.json" ;;
        control.self-reference)
            write_tsconfig "$d/vision/apps/web" ../../packages/models ../../packages/ui ./tsconfig.node.json
            printf '{ "compilerOptions": { "rootDir": "." }, "include": ["vite.config.ts"] }\n' > "$d/vision/apps/web/tsconfig.node.json" ;;
    esac
    git -C "$d" add -A >/dev/null 2>&1
    git -C "$d" update-index --chmod=+x tools/run.sh
    case "$1" in exec.bit) git -C "$d" update-index --chmod=-x tools/other.sh ;; esac
}

expected_mentions() { # case
    case "$1" in
        structure.router-inputs) echo 'demoContract.bare' ;;
        structure.router-inputs/not-zod) echo 'demoContract.items.list' ;;
        structure.router-inputs/chain) echo 'routers/system.ts' ;;
        structure.router-inputs/no-contracts) echo 'packages/models/src' ;;
        structure.router-inputs/no-routers) echo 'apps/server/src/routers' ;;
        structure.table-owners) echo 'workbench_extra' ;;
        structure.table-owners/prefix) echo 'workbench_layout' ;;
        structure.table-owners/stale) echo 'platform_gone' ;;
        structure.table-owners/migration) echo '0002_extra.sql' ;;
        structure.table-owners/missing) echo 'table-owners.ts' ;;
        structure.table-owners/schema-missing) echo 'db/src/schema.ts' ;;
        structure.settings-keys) echo 'workbench.colorTheme' ;;
        structure.settings-keys/registry) echo 'workbench.zoom' ;;
        structure.settings-keys/entry) echo 'workbench.hiddenViews' ;;
        structure.settings-keys/extra) echo 'workbench.zoom' ;;
        structure.settings-keys/settings-missing) echo 'models/src/settings.ts' ;;
        structure.env-help) echo 'VISION_DATA_DIR' ;;
        structure.env-help/stale) echo 'VISION_GONE' ;;
        structure.env-help/empty) echo 'VISION_PORT' ;;
        structure.env-help/missing) echo 'env-help.ts' ;;
        structure.env-help/schema-missing) echo 'env-schema.ts' ;;
        structure.migrations) echo '0000_platform.sql' ;;
        structure.migrations/deleted) echo '0001_workbench.sql' ;;
        structure.migrations/history) echo '0000_platform.sql' ;;
        structure.migrations/journal) echo '0000_platform' ;;
        structure.migrations/orphan) echo '0002_orphan.sql' ;;
        structure.migrations/gap) echo '0003_gap' ;;
        structure.migrations/missing) echo '_journal.json' ;;
        structure.migrations/no-directory) echo 'db/drizzle' ;;
        structure.knip) echo 'Unused' ;;
        structure.knip/silent) echo 'exited status 2 output' ;;
        structure.knip/signal) echo 'exited SIGKILL output' ;;
        structure.knip/binary) echo 'node_modules/knip/bin/knip.js' ;;
        structure.knip/package) echo 'node_modules/knip/package.json' ;;
        structure.knip/config) echo 'knip.json' ;;
        structure.knip/dependency) echo 'vision/package.json' ;;
        budgets.bundle) echo 'initialJs.bytes' ;;
        budgets.bundle/gzip) echo 'initialJs.gzipBytes' ;;
        budgets.bundle/preload) echo 'initialJs.bytes' ;;
        budgets.bundle/lazy) echo 'largestLazyJs.bytes AgentsWindow' ;;
        budgets.bundle/lazy-new) echo 'largestLazyJs.bytes Extra-GGGG.js' ;;
        budgets.bundle/css) echo 'initialCss.bytes' ;;
        budgets.bundle/index) echo 'gone-ZZZZ.js' ;;
        budgets.bundle/no-index) echo 'dist/index.html' ;;
        budgets.bundle/no-dist) echo 'apps/web/dist' ;;
        budgets.tti) echo 'tti.ms 5000' ;;
        budgets.tti/failed) echo 'no browser' ;;
        budgets.tti/silent) echo 'VISION_TTI printed' ;;
        budgets.tti/malformed) echo 'VISION_TTI parse' ;;
        budgets.tti/binary) echo 'node_modules/.bin/playwright' ;;
        budgets.limits) echo 'tti.ms' ;;
        budgets.limits/headroom) echo 'initialJs.bytes' ;;
        budgets.limits/measured) echo 'initialCss' ;;
        budgets.limits/baseline) echo 'chunkBaseline' ;;
        budgets.limits/budgets) echo '"budgets"' ;;
        budgets.limits/missing) echo 'budgets.json is missing' ;;
        budgets.limits/parse) echo 'budgets.json does not parse' ;;
        graph.routers) echo 'routers/system.ts' ;;
        graph.routers/procedure) echo 'system.nested.deep' ;;
        graph.routers/unmounted) echo 'routers/index.ts' ;;
        graph.routers/unregistered) echo 'extra' ;;
        graph.routers/contract) echo 'models/src/demo.ts' ;;
        graph.routers/contract-name) echo 'demoContract' ;;
        graph.routers/no-procedures) echo 'demoContract' ;;
        graph.routers/handler) echo 'mock/demo.ts' ;;
        graph.routers/handler-contract) echo 'demoContract' ;;
        graph.routers/mode) echo 'sham' ;;
        graph.routers/xr-28) echo 'XR-28' ;;
        graph.routers/contract-router) echo 'agents' ;;
        graph.routers/contract-router-file) echo 'contract.ts' ;;
        graph.routers/mock-registry) echo 'mockRouters' ;;
        graph.routers/mock-registry-file) echo 'mock/routers.ts' ;;
        graph.routers/registry) echo 'router-modes.json' ;;
        graph.routers/parse) echo 'router-modes.json' ;;
        css.legacy) echo 'area/extra.css' ;;
        css.legacy/missing) echo 'area/area.css' ;;
        css.legacy/unlayered) echo 'area/area.css' ;;
        css.legacy/commented) echo 'area/area.css' ;;
        css.legacy/trailing) echo 'area/area.css' ;;
        css.legacy/list) echo 'legacy-css.json' ;;
        css.legacy/duplicate) echo 'once' ;;
        css.contrast) echo 'dark: --subtle #6e7681' ;;
        css.contrast/light) echo 'light: --muted #8b8b8b' ;;
        css.contrast/high-contrast) echo 'high-contrast: --subtle #333333' ;;
        css.contrast/inherited) echo 'high-contrast: --muted #a0a0a0' ;;
        css.contrast/var) echo 'dark: --subtle #1f1f1f' ;;
        css.contrast/translucent) echo '--widget-bg is translucent' ;;
        css.contrast/undefined) echo 'dark: --subtle is not defined' ;;
        css.contrast/unclassified) echo '--popover-bg' ;;
        css.contrast/no-theme) echo "data-theme='high-contrast'" ;;
        css.contrast/interaction) echo 'light: --muted #666666 --button-secondary #cccccc' ;;
        css.contrast/hover-fg) echo 'dark: --fg #cccccc --button-secondary-hover #a0a0a0' ;;
        css.contrast/pair) echo 'light: --badge-fg #ffffff --badge-bg #cccccc' ;;
        css.contrast/pair-hc) echo 'high-contrast: --on-accent #ffffff --activity-badge-bg #1aebff' ;;
        css.contrast/line-number) echo 'dark: --line-number #6e7681 on --editor-bg #1f1f1f is 3.59:1' ;;
        css.contrast/fill) echo 'dark: --on-accent #ffffff on --error-fill #f85149 is 3.35:1' ;;
        css.contrast/syntax) echo 'dark: --syn-comment #6a9955 on --diff-add-bg over --editor-bg is 4.06:1' ;;
        css.contrast/syntax-light) echo 'light: --syn-comment #008000 on --diff-add-bg over --editor-bg is 4.49:1' ;;
        css.contrast/syntax-inherited) echo 'high-contrast: --syn-regex #e3a4a4 on --diff-add-strong over --diff-add-bg over --editor-bg' ;;
        css.contrast/syntax-strong) echo 'dark: --syn-comment #9dbc8f on --diff-add-strong over --diff-add-bg over --editor-bg' ;;
        css.contrast/syntax-strong-light) echo 'light: --syn-comment #006600 on --diff-del-strong over --diff-del-bg over --editor-bg' ;;
        css.contrast/syntax-strong-hc) echo 'high-contrast: --syn-comment #afc9a3 on --diff-add-strong over --diff-add-bg over --editor-bg' ;;
        css.contrast/strong-fill) echo 'dark: --editor-bg or --diff-add-bg or --diff-add-strong is not a colour this check can read' ;;
        css.contrast/diff-fill) echo 'dark: --editor-bg or --diff-add-bg is not a colour this check can read' ;;
        css.contrast/status) echo 'dark: --git-deleted #c74e39 on --editor-bg #1f1f1f is 3.59:1' ;;
        css.contrast/status-agent) echo 'dark: --st-review #b98ddc on --list-inactive-active #37373d is 4.45:1' ;;
        css.contrast/status-hc) echo 'high-contrast: --error #ff7b72 on --list-active #0f4a85 is 3.56:1' ;;
        css.contrast/status-inherited) echo 'high-contrast: --git-untracked #73c991 on --list-active #0f4a85 is 4.49:1' ;;
        css.contrast/classify) echo '--overlay-fill' ;;
        css.contrast/missing) echo 'tokens.css is missing' ;;
        graph.boundary) echo 'esm.ts reexport.ts named-reexport.ts dynamic.ts cjs.ts type.ts equals.ts proto.ts escape.ts web-import.ts' ;;
        graph.boundary/manifest) echo 'apps/web/package.json' ;;
        graph.fs-write) echo 'named.ts promises.ts default.ts namespace.ts promises-object.ts dynamic.ts reexport.ts reexport-all.ts cjs.ts stream.ts' ;;
        graph.fs-write/lookalike) echo 'services/sources/lookalike.ts' ;;
        graph.fs-write/neighbour) echo 'boot/instance-lock.ts' ;;
    esac
}

expected_failing() { # case: the rules a seed fails, where graph.routers reads the same missing file
    case "$1" in
        budgets.limits/budgets|budgets.limits/missing|budgets.limits/parse) echo 'budgets.bundle budgets.limits budgets.tti' ;;
        structure.router-inputs/no-contracts) echo 'graph.routers structure.router-inputs structure.settings-keys' ;;
        structure.router-inputs/no-routers) echo 'graph.routers structure.router-inputs' ;;
        structure.settings-keys/settings-missing) echo 'graph.routers structure.settings-keys' ;;
        *) echo "${1%%/*}" ;;
    esac
}

failing_ids() { # output
    printf '%s\n' "$1" | sed -n 's/^  FAIL  \([^ ]*\).*/\1/p' | LC_ALL=C sort -u | tr '\n' ' ' | sed 's/ $//'
}

required_ids() { # in failing_ids order
    local ids=''
    if [ "$REQUIRE_VISION_COMMAND" = 1 ]; then ids="$ids drift.commands"; fi
    if [ "$REQUIRE_COMPOSE_PORT" = 1 ]; then ids="$ids drift.compose-port"; fi
    if [ "$REQUIRE_DATA_MOUNT" = 1 ]; then ids="$ids drift.data-mount"; fi
    if [ "$REQUIRE_PORT_BASE" = 1 ]; then ids="$ids drift.port-base"; fi
    if [ "$REQUIRE_PORT_SPAN" = 1 ]; then ids="$ids drift.port-span"; fi
    printf '%s' "${ids# }"
}

write_live_world() { # dir: stand-ins for docker, curl, the wrapper and pnpm, driven by STUB_* variables
    local w="$1"
    mkdir -p "$w/bin" "$w/state" "$w/tmp" "$w/root/vision"
    printf '{}\n' > "$w/root/vision/package.json"
    cat > "$w/bin/docker" <<'STUB'
#!/bin/sh
s="$STUB_STATE"
cmd="$1"
shift
echo "docker $cmd $*" >> "$s/calls"
case "$cmd" in
    version) echo 29.0.0 ;;
    inspect)
        [ -f "$s/status" ] || exit 1
        case "$*" in
            *State.Health*) cat "$s/health" ;;
            *State.ExitCode*) cat "$s/exitcode" ;;
            *State.Status*) cat "$s/status" ;;
            *.Id*) cat "$s/id" ;;
        esac ;;
    kill) echo exited > "$s/status"; echo 137 > "$s/exitcode" ;;
    logs)
        if [ -z "$STUB_NO_SHUTDOWN_LOG" ]; then
            n=$(cat "$s/stops" 2>/dev/null || echo 0)
            while [ "$n" -gt 0 ]; do echo '[vision] vision stopped in 0.1 s'; n=$((n - 1)); done
        fi ;;
    exec)
        while [ "${1#-}" != "$1" ]; do
            case "$1" in -u|-w) shift 2 ;; *) shift ;; esac
        done
        shift
        case "$1" in
            pgrep) cat "$s/pid" ;;
            touch) echo > "$s/keep" ;;
            test) [ -f "$s/keep" ] || exit 1 ;;
            kill)
                [ -z "$STUB_KILL_NO_RESTART" ] || exit 0
                echo $(( $(cat "$s/pid") + 1 )) > "$s/pid"
                echo 2 > "$s/down"
                [ -z "$STUB_UNHEALTHY_ON_KILL" ] || echo unhealthy > "$s/health" ;;
            ps)
                printf 'STAT\nSs\nS\nSl\n'
                [ -z "$STUB_ZOMBIE" ] || echo Z
                if [ -n "$STUB_ZOMBIE_AFTER_STOP" ] && [ "$(cat "$s/stops" 2>/dev/null || echo 0)" -ge 1 ]; then echo Z; fi ;;
            sh)
                if [ -n "$STUB_INTEGRITY_BAD" ]; then echo '*** in database main ***'; else echo ok; fi ;;
        esac ;;
esac
exit 0
STUB
    cat > "$w/bin/curl" <<'STUB'
#!/bin/sh
s="$STUB_STATE"
fmt=''
while [ $# -gt 0 ]; do
    case "$1" in
        -w) fmt="$2"; shift 2 ;;
        --max-time) shift 2 ;;
        -*) shift ;;
        *) url="$1"; shift ;;
    esac
done
echo "curl $url" >> "$s/calls"
code=200
body='{"state":"ready","version":"0.1.0"}'
case "$url" in
    */healthz)
        down="$(cat "$s/down" 2>/dev/null || echo 0)"
        if [ -n "$STUB_NEVER_HEALTHY" ]; then
            code=000 body=''
        elif [ "$down" -gt 0 ]; then
            echo $((down - 1)) > "$s/down"
            code=000 body=''
        fi ;;
    */system.health*) body='{"result":{"data":{"state":"ready","db":{"journalMode":"wal"}}}}' ;;
esac
printf '%s' "$body"
if [ -n "$fmt" ]; then printf '\n%s' "$code"; fi
[ "$code" != 000 ]
STUB
    cat > "$w/bin/coder" <<'STUB'
#!/bin/sh
s="$STUB_STATE"
for f in 3 4; do if { true >&$f; } 2>/dev/null; then echo "coder $1 fd$f" >> "$s/leaks"; fi; done
echo "coder $* | HOME=$HOME | PWD=$PWD" >> "$s/calls"
name=coder-vision-live-abc12345
data="$HOME/.coder/vision/$name"
case "$1" in
    rebuild)
        if [ -n "$STUB_SLOW_BUILD" ]; then sleep 2; fi
        if [ -n "$STUB_BUILD_FAILS" ]; then echo 'build failed' >&2; exit 1; fi ;;
    start)
        starts=$(( $(cat "$s/starts" 2>/dev/null || echo 0) + 1 ))
        echo "$starts" > "$s/starts"
        if [ ! -f "$s/status" ]; then echo "id$starts" > "$s/id"; fi
        mkdir -p "$data"
        [ -f "$data/vision.db" ] || echo db > "$data/vision.db"
        echo running > "$s/status"
        echo healthy > "$s/health"
        echo 0 > "$s/exitcode"
        echo $(( $(cat "$s/pid" 2>/dev/null || echo 100) + 1 )) > "$s/pid"
        port="${STUB_PORT:-24321}"
        if [ -n "$STUB_PORT_DRIFTS" ]; then port=$((24321 + starts)); fi
        echo "$name running on 127.0.0.1:22321 -> /work/vision-live" >&2
        if [ -z "$STUB_NO_URL" ]; then echo "Vision: http://localhost:$port" >&2; fi ;;
    status)
        printf 'Path       %s\nContainer  %s\nStatus     running\n' "$PWD" "$name" ;;
    restart)
        echo $(( $(cat "$s/pid") + 1 )) > "$s/pid" ;;
    stop)
        if [ -n "$STUB_SLOW_STOP" ]; then sleep 1; fi
        echo exited > "$s/status"
        echo "${STUB_STOP_EXIT:-0}" > "$s/exitcode"
        echo $(( $(cat "$s/stops" 2>/dev/null || echo 0) + 1 )) > "$s/stops" ;;
    clean)
        cleans=$(( $(cat "$s/cleans" 2>/dev/null || echo 0) + 1 ))
        echo "$cleans" > "$s/cleans"
        if [ -n "$STUB_CLEAN_FAILS" ] && [ "$cleans" -ge "$STUB_CLEAN_FAILS" ]; then exit 1; fi
        rm -f "$s/status" "$s/id"
        if [ -n "$STUB_CLEAN_DROPS_DB" ]; then rm -rf "$data" "$s/keep"; fi ;;
esac
exit 0
STUB
    cat > "$w/bin/pnpm" <<'STUB'
#!/bin/sh
s="$STUB_STATE"
for f in 3 4; do if { true >&$f; } 2>/dev/null; then echo "pnpm $1 fd$f" >> "$s/leaks"; fi; done
echo "pnpm $* | url=$VISION_E2E_URL" >> "$s/calls"
case "$*" in
    *'live restored'*)
        n=$(( $(cat "$s/restored" 2>/dev/null || echo 0) + 1 ))
        echo "$n" > "$s/restored"
        if [ "$STUB_FAIL_RESTORED" = "$n" ]; then exit 1; fi ;;
esac
if [ -n "$STUB_FAIL_SPEC" ]; then
    case "$*" in *"$STUB_FAIL_SPEC"*) exit 1 ;; esac
fi
exit 0
STUB
    chmod +x "$w/bin/docker" "$w/bin/curl" "$w/bin/coder" "$w/bin/pnpm"
}

live_fixture() { # id expected-failing-rules assignments...: runs --live against the stand-ins and checks the result
    local id="$1" want="$2" w out status got calls problem=''
    shift 2
    w="$fx/live-$id"
    write_live_world "$w"
    out="$(env PATH="$w/bin:$PATH" STUB_STATE="$w/state" TMPDIR="$w/tmp" CHECK_VISION_CODER="$w/bin/coder" \
        CHECK_VISION_PNPM="$w/bin/pnpm" CHECK_VISION_LIVE_WAIT=2 "$@" "$BASH" "$self" --root "$w/root" --live 2>&1)"
    status=$?
    got="$(failing_ids "$out")"
    calls="$(cat "$w/state/calls" 2>/dev/null)"
    if [ -n "$want" ]; then
        [ "$status" = 1 ] || problem="exited $status, expected 1"
        [ "$got" = "$want" ] || problem="$problem failed ${got:-nothing}, expected $want"
    else
        [ "$status" = 0 ] || problem="exited $status, expected 0"
        [ -z "$got" ] || problem="$problem failed $got"
    fi
    [ -z "$(ls -A "$w/tmp")" ] || problem="$problem left $(ls "$w/tmp") behind"
    [ ! -s "$w/state/leaks" ] || problem="$problem passed the report's saved descriptors to: $(sort -u "$w/state/leaks" | tr '\n' ';')"
    case "$calls" in *'coder clean | '*) ;; *) problem="$problem never ran coder clean" ;; esac
    if printf '%s\n' "$calls" | grep '^coder ' | grep -v 'HOME=[^ ]*/vision-live\.[^/ ]*/home ' | grep -q .; then
        problem="$problem ran the wrapper outside the scratch home"
    fi
    total=$((total + 1))
    if [ -z "$problem" ]; then
        printf '  %-4s  %-32s  %s\n' ok "live.$id" "${want:+fails under $want only, and }the scratch folder is gone${want:+ too}"
    else
        bad=$((bad + 1))
        printf '  %-4s  %-32s  %s\n' FAIL "live.$id" "$problem"
        printf '%s\n' "$out" | sed 's/^/        /'
    fi
}

live_signal_fixture() { # id signal target wait-pattern expected-status expected-text assignments...: a signal mid-run still reports and cleans up
    local id="$1" sig="$2" target="$3" pattern="$4" want="$5" text="$6" w pid status out problem='' end=$((SECONDS + 20))
    shift 6
    w="$fx/live-$id"
    write_live_world "$w"
    set -m
    env PATH="$w/bin:$PATH" STUB_STATE="$w/state" TMPDIR="$w/tmp" CHECK_VISION_CODER="$w/bin/coder" \
        CHECK_VISION_PNPM="$w/bin/pnpm" CHECK_VISION_LIVE_WAIT=2 "$@" "$BASH" "$self" --root "$w/root" --live > "$w/out" 2>&1 &
    pid=$!
    until grep -q "$pattern" "$w/state/calls" 2>/dev/null; do
        if [ "$SECONDS" -ge "$end" ]; then problem="never reached $pattern"; break; fi
        sleep 0.1
    done
    sleep 0.3
    if [ "$target" = group ]; then kill "-$sig" -- "-$pid" 2>/dev/null; else kill "-$sig" "$pid" 2>/dev/null; fi
    wait "$pid" 2>/dev/null
    status=$?
    set +m
    out="$(cat "$w/out")"
    [ "$status" = "$want" ] || problem="$problem exited $status, expected $want"
    case "$out" in *'FAIL  live.run'*) ;; *) problem="$problem no live.run FAIL line" ;; esac
    case "$out" in *'live.cleanup'*) ;; *) problem="$problem no live.cleanup line" ;; esac
    case "$out" in *'rules failed'*) ;; *) problem="$problem no summary line" ;; esac
    [ -z "$text" ] || case "$out" in *"$text"*) ;; *) problem="$problem no '$text' on the terminal" ;; esac
    [ -z "$(ls -A "$w/tmp")" ] || problem="$problem left $(ls "$w/tmp") behind"
    [ ! -s "$w/state/leaks" ] || problem="$problem passed the report's saved descriptors to: $(sort -u "$w/state/leaks" | tr '\n' ';')"
    case "$(cat "$w/state/calls" 2>/dev/null)" in *'coder clean | '*) ;; *) problem="$problem never ran coder clean" ;; esac
    total=$((total + 1))
    if [ -z "$problem" ]; then
        printf '  %-4s  %-32s  %s\n' ok "live.$id" "SIG$sig mid-run exits $status, reports live.run and live.cleanup on the terminal and removes the scratch folder"
    else
        bad=$((bad + 1))
        printf '  %-4s  %-32s  %s\n' FAIL "live.$id" "$problem"
        printf '%s\n' "$out" | sed 's/^/        /'
    fi
}

live_control_calls() { # the stand-ins' record of a passing run
    local calls="$fx/live-control/state/calls" want got
    want="$(printf '%s\n' \
        'pnpm test:e2e src/smoke.spec.ts | url=http://localhost:24321' \
        'pnpm test:e2e src/live.spec.ts -g live axe | url=http://localhost:24321' \
        'pnpm test:e2e src/live.spec.ts -g live set | url=http://localhost:24321' \
        'pnpm test:e2e src/live.spec.ts -g live restored | url=http://localhost:24321' \
        'pnpm test:e2e src/live.spec.ts -g live restored | url=http://localhost:24321' \
        'pnpm test:e2e src/live.spec.ts -g live restored | url=http://localhost:24321')"
    got="$(grep '^pnpm ' "$calls" 2>/dev/null)"
    total=$((total + 1))
    if [ "$got" = "$want" ] \
        && [ "$(grep -c '^coder rebuild |' "$calls")" = 1 ] \
        && [ "$(grep -c '^coder restart |' "$calls")" = 1 ] \
        && [ "$(grep -c '^coder clean |' "$calls")" = 2 ] \
        && [ "$(grep -c '^coder stop |' "$calls")" = 10 ] \
        && grep -q '^docker kill coder-vision-live-abc12345$' "$calls" \
        && grep -q '^docker exec .* kill -9 ' "$calls" \
        && grep -q '^curl http://localhost:24321/healthz$' "$calls"; then
        printf '  %-4s  %-32s  %s\n' ok live.control-calls 'the run builds once, restarts once, cleans and starts again, kills both ways, stops ten times and drives the specs in order'
    else
        bad=$((bad + 1))
        printf '  %-4s  %-32s  %s\n' FAIL live.control-calls 'a passing run did not make the expected calls'
        printf '%s\n' "$got" | sed 's/^/        /'
    fi
}

live_self_test() {
    live_fixture control ''
    live_control_calls
    live_fixture build-fails live.build STUB_BUILD_FAILS=1
    live_fixture no-url live.start STUB_NO_URL=1
    live_fixture port-out-of-range live.start STUB_PORT=30000
    live_fixture never-healthy live.health STUB_NEVER_HEALTHY=1
    live_fixture smoke-fails live.smoke STUB_FAIL_SPEC=smoke.spec.ts
    live_fixture axe-fails live.axe 'STUB_FAIL_SPEC=live axe'
    live_fixture set-fails live.persist-restart 'STUB_FAIL_SPEC=live set'
    live_fixture restart-loses-settings live.persist-restart STUB_FAIL_RESTORED=1
    live_fixture clean-loses-settings live.persist-clean STUB_FAIL_RESTORED=2
    live_fixture clean-drops-database live.persist-clean STUB_CLEAN_DROPS_DB=1
    live_fixture port-drifts live.persist-clean STUB_PORT_DRIFTS=1
    live_fixture kill-never-restarts live.kill-vision STUB_KILL_NO_RESTART=1
    live_fixture kill-unhealthy live.kill-vision STUB_UNHEALTHY_ON_KILL=1
    live_fixture kill-leaves-zombie live.kill-vision STUB_ZOMBIE=1
    live_fixture sqlite-corrupt live.kill-container STUB_INTEGRITY_BAD=1
    live_fixture kill-loses-layout live.kill-container STUB_FAIL_RESTORED=3
    live_fixture slow-stop live.stops STUB_SLOW_STOP=1 CHECK_VISION_LIVE_STOP_LIMIT_MS=500
    live_fixture stop-exits-nonzero live.stops STUB_STOP_EXIT=1
    live_fixture stop-leaves-zombie live.stops STUB_ZOMBIE_AFTER_STOP=1
    live_fixture stop-without-shutdown-log live.stops STUB_NO_SHUTDOWN_LOG=1
    live_fixture clean-fails-when-persisting 'live.cleanup live.persist-clean' STUB_CLEAN_FAILS=1
    live_fixture clean-fails live.cleanup STUB_CLEAN_FAILS=2
    live_signal_fixture int-during-build INT group '^coder rebuild ' 130 '' STUB_SLOW_BUILD=1
    live_signal_fixture term-during-build TERM pid '^coder rebuild ' 143 '' STUB_SLOW_BUILD=1
    live_signal_fixture int-during-stops INT group '^coder stop ' 130 '' STUB_SLOW_STOP=1
    live_signal_fixture term-during-stops TERM pid '^coder stop ' 143 '' STUB_SLOW_STOP=1
    live_signal_fixture int-clean-fails INT group '^coder stop ' 130 'still exists' STUB_SLOW_STOP=1 STUB_CLEAN_FAILS=2
}

self_test() {
    local bad=0 total=0 id want got out d n=0 have_node=0 token status flags
    if ! command -v git >/dev/null 2>&1; then echo 'check-vision: --self-test needs git' >&2; exit 2; fi
    if command -v node >/dev/null 2>&1; then have_node=1; fi
    fx="$(mktemp -d)"
    trap 'rm -rf "$fx"' EXIT

    write_tree "$fx/clean" 1
    out="$("$BASH" "$self" --root "$fx/clean" 2>&1)"
    total=$((total + 1))
    case "$out" in *'check-vision: ok'*) got=ok ;; *) got='' ;; esac
    if [ -z "$(failing_ids "$out")" ] && [ -n "$got" ]; then
        printf '  %-4s  %-32s  %s\n' ok control.clean 'a clean fixture passes every rule'
    else
        bad=$((bad + 1)); printf '  %-4s  %-32s  %s\n' FAIL control.clean 'a clean fixture fails'; printf '%s\n' "$out" | grep -v '^  ok  ' | grep '^  ' | sed 's/^/        /'
    fi

    write_tree "$fx/absent" 0
    out="$("$BASH" "$self" --root "$fx/absent" 2>&1)"
    got="$(failing_ids "$out")"
    want="$(required_ids)"
    total=$((total + 1))
    if [ "$got" = "$want" ]; then
        printf '  %-4s  %-32s  %s\n' ok control.absent "a fixture with no Vision constants fails only the required items: ${want:-none}"
    else
        bad=$((bad + 1)); printf '  %-4s  %-32s  %s\n' FAIL control.absent "a fixture with no Vision constants failed ${got:-nothing}, expected ${want:-nothing}"; printf '%s\n' "$out" | grep -v '^  ok  ' | grep '^  ' | sed 's/^/        /'
    fi

    out="$(CHECK_VISION_REQUIRE_ALL=1 "$BASH" "$self" --root "$fx/absent" 2>&1)"
    got="$(failing_ids "$out")"
    total=$((total + 1))
    if [ "$got" = 'drift.commands drift.compose-port drift.data-mount drift.port-base drift.port-span' ]; then
        printf '  %-4s  %-32s  %s\n' ok control.required 'the REQUIRE switches fail absent items'
    else
        bad=$((bad + 1)); printf '  %-4s  %-32s  %s\n' FAIL control.required "the REQUIRE switches failed: ${got:-nothing}"
    fi

    if [ "$have_node" -eq 0 ]; then
        skipped control.self-reference 'node is not on PATH'
    else
        total=$((total + 1))
        d="$fx/self-reference"
        cp -R "$fx/clean" "$d"
        seed control.self-reference "$d"
        out="$("$BASH" "$self" --root "$d" 2>&1)"
        case "$out" in *'check-vision: ok'*) got=ok ;; *) got='' ;; esac
        if [ -z "$(failing_ids "$out")" ] && [ -n "$got" ]; then
            printf '  %-4s  %-32s  %s\n' ok control.self-reference 'a workspace tsconfig that references its own tsconfig.node.json passes every rule'
        else
            bad=$((bad + 1)); printf '  %-4s  %-32s  %s\n' FAIL control.self-reference 'a self-referencing tsconfig fails'; printf '%s\n' "$out" | grep -v '^  ok  ' | grep '^  ' | sed 's/^/        /'
        fi
        rm -rf "$d"
    fi

    if [ "$have_node" -eq 0 ]; then
        skipped control.no-install 'node is not on PATH'
    else
        total=$((total + 1))
        d="$fx/no-install"
        cp -R "$fx/clean" "$d"
        rm -r "$d/vision/node_modules"
        out="$("$BASH" "$self" --root "$d" 2>&1)"
        case "$out" in *'  skip  structure.knip '*) got=skip ;; *) got='' ;; esac
        case "$out" in *'  ok    structure.knip '*) got='' ;; esac
        if [ -z "$(failing_ids "$out")" ] && [ -n "$got" ]; then
            printf '  %-4s  %-32s  %s\n' ok control.no-install 'a workspace without node_modules reports knip as skipped, never ok'
        else
            bad=$((bad + 1)); printf '  %-4s  %-32s  %s\n' FAIL control.no-install 'a workspace without node_modules did not skip knip'; printf '%s\n' "$out" | grep '^  ' | sed 's/^/        /'
        fi
        rm -rf "$d"
    fi

    if [ "$have_node" -eq 0 ]; then
        skipped control.budgets 'node is not on PATH'
    else
        total=$((total + 1))
        d="$fx/budgets"
        cp -R "$fx/clean" "$d"
        write_budgets "$d"
        out="$("$BASH" "$self" --root "$d" --budgets 2>&1)"
        case "$out" in *'check-vision.mjs: ok'*) got=ok ;; *) got='' ;; esac
        if [ -z "$(failing_ids "$out")" ] && [ -n "$got" ]; then
            printf '  %-4s  %-32s  %s\n' ok control.budgets 'a build and a run within the measured budgets pass --budgets'
        else
            bad=$((bad + 1)); printf '  %-4s  %-32s  %s\n' FAIL control.budgets 'a build within its budgets fails'; printf '%s\n' "$out" | grep -v '^  ok  ' | grep '^  ' | sed 's/^/        /'
        fi
        total=$((total + 1))
        fill "$d/vision/apps/web/dist/assets/index-AAAA.js" 1400
        write_playwright "$d/vision/tooling/e2e/node_modules/.bin/playwright" 700
        out="$("$BASH" "$self" --root "$d" --budgets --update 2>&1)"
        status=$?
        want="$(node -e 'const j = require(process.argv[1]); console.log([j.budgets.limits.initialJs.bytes, j.budgets.limits.tti.ms, j.budgets.measured.tti.medianMs, j.chunkBaseline.method].join(" "))' "$d/vision/budgets.json")"
        out2="$("$BASH" "$self" --root "$d" --budgets 2>&1)"
        case "$out2" in *'check-vision.mjs: ok'*) got=ok ;; *) got='' ;; esac
        if [ "$status" = 0 ] && [ "$want" = '2090 770 700 fixture' ] && [ -n "$got" ]; then
            printf '  %-4s  %-32s  %s\n' ok control.budgets-update '--update measures again, sets each limit 10 % over, keeps the baseline, and the result passes'
        else
            bad=$((bad + 1)); printf '  %-4s  %-32s  %s\n' FAIL control.budgets-update "--update exited $status and wrote: $want"; printf '%s\n%s\n' "$out" "$out2" | sed 's/^/        /'
        fi
        total=$((total + 1))
        d="$fx/budgets-retry"
        cp -R "$fx/clean" "$d"
        write_budgets "$d"
        write_playwright_sequence "$d/vision/tooling/e2e/node_modules/.bin/playwright" 700 300
        out="$("$BASH" "$self" --root "$d" --budgets 2>&1)"
        case "$out" in *'check-vision.mjs: ok'*) got=ok ;; *) got='' ;; esac
        if [ -z "$(failing_ids "$out")" ] && [ -n "$got" ] && [ "$(cat "$d/vision/tooling/e2e/node_modules/.bin/playwright.count" 2>/dev/null)" = 2 ]; then
            printf '  %-4s  %-32s  %s\n' ok control.budgets-retry 'a measurement over the limit is taken again, and a pass on the second passes --budgets'
        else
            bad=$((bad + 1)); printf '  %-4s  %-32s  %s\n' FAIL control.budgets-retry 'a pass on the second measurement did not pass --budgets in two runs'; printf '%s\n' "$out" | grep '^  ' | sed 's/^/        /'
        fi
        write_playwright_sequence "$d/vision/tooling/e2e/node_modules/.bin/playwright" 700 600 500
        rm -f "$d/vision/tooling/e2e/node_modules/.bin/playwright.count"
        total=$((total + 1))
        out="$("$BASH" "$self" --root "$d" --budgets 2>&1)"
        got="$(failing_ids "$out")"
        want=budgets.tti
        for token in 700 600 500; do
            case "$out" in *"$token"*) ;; *) got="$got (missing the $token sample)" ;; esac
        done
        if [ "$got" = "$want" ] && [ "$(cat "$d/vision/tooling/e2e/node_modules/.bin/playwright.count" 2>/dev/null)" = 3 ]; then
            printf '  %-4s  %-32s  %s\n' ok control.budgets-retry-fail 'a measurement over the limit three times fails budgets.tti and prints all three'
        else
            bad=$((bad + 1)); printf '  %-4s  %-32s  %s\n' FAIL control.budgets-retry-fail "expected only $want to fail after three runs, saw: ${got:-nothing}"; printf '%s\n' "$out" | grep '^  ' | sed 's/^/        /'
        fi
        rm -rf "$d"
    fi

    for id in drift.port-base drift.port-span drift.compose-port drift.data-mount drift.data-mount/host \
              drift.data-mount/path drift.commands \
              publish.loopback/compose publish.loopback/no-address publish.loopback/short-flag \
              publish.loopback/psm1 publish.loopback/long-form \
              image.env/harness image.env/port image.env/stage image.env/missing \
              entrypoint.chown-gate/ungated entrypoint.chown-gate/else entrypoint.chown-gate/other-dir \
              entrypoint.chown-gate/negated entrypoint.chown-gate/recursive entrypoint.chown-gate/no-walk \
              entrypoint.chown-gate/missing \
              terms.forbidden terms.list-syntax exec.bit \
              graph.structure graph.references graph.cycle graph.boundary graph.boundary/manifest \
              graph.fs-write graph.fs-write/lookalike graph.fs-write/neighbour \
              graph.routers graph.routers/procedure graph.routers/unmounted graph.routers/unregistered \
              graph.routers/contract graph.routers/contract-name graph.routers/no-procedures \
              graph.routers/handler graph.routers/handler-contract graph.routers/mode graph.routers/xr-28 \
              graph.routers/contract-router graph.routers/contract-router-file \
              graph.routers/mock-registry graph.routers/mock-registry-file \
              graph.routers/registry graph.routers/parse \
              css.legacy css.legacy/missing css.legacy/unlayered css.legacy/commented css.legacy/trailing \
              css.legacy/list css.legacy/duplicate \
              css.contrast css.contrast/light css.contrast/high-contrast css.contrast/inherited css.contrast/var \
              css.contrast/translucent css.contrast/undefined css.contrast/unclassified css.contrast/no-theme \
              css.contrast/interaction css.contrast/hover-fg css.contrast/pair css.contrast/pair-hc css.contrast/line-number \
              css.contrast/fill css.contrast/syntax css.contrast/syntax-light css.contrast/syntax-inherited \
              css.contrast/syntax-strong css.contrast/syntax-strong-light css.contrast/syntax-strong-hc \
              css.contrast/diff-fill css.contrast/strong-fill css.contrast/status css.contrast/status-agent \
              css.contrast/status-hc css.contrast/status-inherited css.contrast/classify \
              css.contrast/missing \
              structure.router-inputs structure.router-inputs/not-zod structure.router-inputs/chain \
              structure.router-inputs/no-contracts structure.router-inputs/no-routers \
              structure.table-owners structure.table-owners/prefix structure.table-owners/stale \
              structure.table-owners/migration structure.table-owners/missing structure.table-owners/schema-missing \
              structure.settings-keys structure.settings-keys/registry structure.settings-keys/entry \
              structure.settings-keys/extra structure.settings-keys/settings-missing \
              structure.env-help structure.env-help/stale structure.env-help/empty structure.env-help/missing \
              structure.env-help/schema-missing \
              structure.migrations structure.migrations/deleted structure.migrations/history \
              structure.migrations/journal structure.migrations/orphan structure.migrations/gap \
              structure.migrations/missing structure.migrations/no-directory \
              structure.knip structure.knip/silent structure.knip/signal structure.knip/binary structure.knip/package structure.knip/config structure.knip/dependency \
              budgets.bundle budgets.bundle/gzip budgets.bundle/preload budgets.bundle/lazy budgets.bundle/lazy-new \
              budgets.bundle/css budgets.bundle/index budgets.bundle/no-index budgets.bundle/no-dist \
              budgets.tti budgets.tti/failed budgets.tti/silent budgets.tti/malformed budgets.tti/binary \
              budgets.limits budgets.limits/headroom budgets.limits/measured budgets.limits/baseline \
              budgets.limits/budgets budgets.limits/missing budgets.limits/parse; do
        want="$(expected_failing "$id")"
        case "${id%%/*}" in
            graph.*|css.*|structure.*|budgets.*) if [ "$have_node" -eq 0 ]; then skipped "$id" 'node is not on PATH'; continue; fi ;;
        esac
        total=$((total + 1))
        n=$((n + 1))
        d="$fx/case-$n"
        cp -R "$fx/clean" "$d"
        flags=''
        case "${id%%/*}" in budgets.*) write_budgets "$d"; flags=--budgets ;; esac
        seed "$id" "$d"
        out="$("$BASH" "$self" --root "$d" $flags 2>&1)"
        got="$(failing_ids "$out")"
        for token in $(expected_mentions "$id"); do
            case "$out" in *"$token"*) ;; *) got="$got (missing a report for $token)" ;; esac
        done
        if [ "$got" = "$want" ]; then
            printf '  %-4s  %-32s  %s\n' ok "$id" "fails under ${want// / and } only"
        else
            bad=$((bad + 1))
            printf '  %-4s  %-32s  %s\n' FAIL "$id" "expected only $want to fail, saw: ${got:-nothing}"
            printf '%s\n' "$out" | grep -v '^  ok  ' | grep '^  ' | sed 's/^/        /'
        fi
        rm -rf "$d"
    done

    for flag in e2e unit; do
        case "$flag" in
            e2e) expected_args='test:e2e src/a11y.spec.ts src/smoke.spec.ts src/skip-link.spec.ts src/motion.spec.ts src/forced-colors.spec.ts src/hygiene.spec.ts'; id=e2e.suite ;;
            unit) expected_args='test'; id=unit.vitest ;;
        esac
        for want in 0 1; do
            total=$((total + 1))
            d="$fx/$flag-$want"
            mkdir -p "$d/vision"
            printf '{}\n' > "$d/vision/package.json"
            printf '#!/bin/sh\nprintf "%%s\\n" "$*" > "%s/args"\nexit %s\n' "$d" "$want" > "$d/pnpm"
            chmod +x "$d/pnpm"
            out="$(CHECK_VISION_PNPM="$d/pnpm" "$BASH" "$self" --root "$d" "--$flag" 2>&1)"
            status=$?
            if [ "$want" = 0 ]; then
                case "$out" in *"  ok    $id"*) got=ok ;; *) got='' ;; esac
            else
                case "$out" in *"  FAIL  $id"*) got=ok ;; *) got='' ;; esac
            fi
            if [ "$status" = "$want" ] && [ -n "$got" ] && [ "$(cat "$d/args" 2>/dev/null)" = "$expected_args" ]; then
                printf '  %-4s  %-32s  %s\n' ok "$flag.exit-$want" "--$flag exits $want when the run does, through $expected_args"
            else
                bad=$((bad + 1)); printf '  %-4s  %-32s  %s\n' FAIL "$flag.exit-$want" "--$flag exited $status, expected $want"; printf '%s\n' "$out" | sed 's/^/        /'
            fi
        done
    done

    live_self_test

    for args in '--update' '--unit --update' '--live --update' '--update --e2e' '--self-test --update'; do
        total=$((total + 1))
        d="$fx/update-usage"
        mkdir -p "$d/vision"
        printf '{}\n' > "$d/vision/package.json"
        printf '#!/bin/sh\ntouch "%s/ran"\n' "$d" > "$d/pnpm"
        chmod +x "$d/pnpm"
        root_flag="--root $d"
        case "$args" in *--self-test*) root_flag='' ;; esac
        out="$(CHECK_VISION_PNPM="$d/pnpm" "$BASH" "$self" $root_flag $args 2>&1)"
        status=$?
        case "$out" in *'usage: check-vision.sh'*) got=ok ;; *) got='' ;; esac
        if [ "$status" = 2 ] && [ -n "$got" ] && [ ! -e "$d/ran" ]; then
            printf '  %-4s  %-32s  %s\n' ok "update-usage $args" "$args is a usage error and runs nothing"
        else
            bad=$((bad + 1)); printf '  %-4s  %-32s  %s\n' FAIL "update-usage $args" "$args exited $status, expected the usage error 2"; printf '%s\n' "$out" | sed 's/^/        /'
        fi
        rm -rf "$d"
    done

    if [ "$bad" -gt 0 ]; then
        printf 'check-vision --self-test: %d of %d fixtures did not behave\n' "$bad" "$total"
        exit 1
    fi
    printf 'check-vision --self-test: ok (%d fixtures)\n' "$total"
}

resolve_pnpm() {
    if [ -n "${CHECK_VISION_PNPM:-}" ]; then
        pnpm_cmd="$CHECK_VISION_PNPM"
    elif command -v pnpm >/dev/null 2>&1; then
        pnpm_cmd=pnpm
    elif command -v corepack >/dev/null 2>&1; then
        pnpm_cmd='corepack pnpm'
    else
        echo "check-vision: --$mode needs pnpm or corepack on PATH" >&2
        exit 2
    fi
    if [ ! -f "$root/vision/package.json" ]; then echo "check-vision: --$mode found no vision/package.json under the root" >&2; exit 2; fi
}

pnpm_in_vision() { # id ok-message fail-message args...
    local id="$1" ok="$2" bad="$3"
    shift 3
    resolve_pnpm
    if (cd "$root/vision" && $pnpm_cmd "$@"); then
        pass "$id" "$ok"
        echo 'check-vision: ok (1 rule)'
    else
        printf '  %-4s  %-24s  %s\n' FAIL "$id" "$bad"
        echo 'check-vision: 1 of 1 rules failed' >&2
        exit 1
    fi
}

run_e2e() {
    pnpm_in_vision e2e.suite 'axe finds no serious or critical violation, the smoke finds the app open, and the hardening specs find a skip link and a main landmark on every root, reduced motion and forced colours honoured, and no console error or warning or request to another origin' 'the axe, smoke or hardening run failed' test:e2e src/a11y.spec.ts src/smoke.spec.ts src/skip-link.spec.ts src/motion.spec.ts src/forced-colors.spec.ts src/hygiene.spec.ts
}

run_budgets() {
    if ! command -v node >/dev/null 2>&1; then echo 'check-vision: --budgets needs node on PATH' >&2; exit 2; fi
    exec node "$here/check-vision.mjs" --root "$root" --budgets ${update:+--update}
}

live_progress() { printf '  ....  %-24s  %s\n' "$1" "$2" >&2; }

live_tail() { # file: the last lines of a log, as problems
    local line
    while IFS= read -r line; do problem "  $line"; done <<< "$(tail -n 15 "$1")"
}

# Children get fds 3 and 4 closed: the wrapper's detached auth watcher would otherwise hold the caller's pipe open.
live_coder() {
    (cd "$live_project" && env HOME="$live_home" XDG_CONFIG_HOME="$live_home/.config" \
        DOCKER_CONFIG="$live_docker_config" CODER_REPO="$root" "$live_wrapper" "$@" 3>&- 4>&-)
}

live_get() { # url: the body, then the status code on its own line
    curl -sS --max-time 5 -w '\n%{http_code}' "$1" 2>/dev/null || true
}

live_ready() { # port
    local out code
    out="$(live_get "http://localhost:$1/healthz")"
    code="${out##*$'\n'}"
    [ "$code" = 200 ] && case "$out" in *'"state":"ready"'*) return 0 ;; esac
    return 1
}

live_wait_for() { # command...: polls until it succeeds or the wait is over
    local end=$((SECONDS + live_wait))
    until "$@"; do
        if [ "$SECONDS" -ge "$end" ]; then return 1; fi
        sleep 0.5
    done
}

live_start() { # reads the printed URL into live_port
    local out
    live_port=''
    if ! out="$(live_coder start 2>&1)"; then
        problem 'coder start failed:'
        problem "  $(printf '%s' "$out" | tail -n 5 | tr '\n' ' ')"
        return
    fi
    live_port="$(printf '%s\n' "$out" | sed $'s/\033\\[[0-9;]*m//g' | sed -n 's|^Vision: http://localhost:\([0-9]*\)$|\1|p' | tail -n 1)"
    if [ -z "$live_port" ]; then
        problem 'coder start printed no "Vision: http://localhost:<port>" line'
    elif [ "$live_port" -lt 24000 ] || [ "$live_port" -gt 25999 ]; then
        problem "the Vision port $live_port is outside 24000-25999"
    fi
}

live_gate() { # a rule that failed ends the run, after the teardown
    if [ "$failed" -gt 0 ]; then live_conclude; fi
}

live_playwright() { # args...: one Playwright run against the published port; a failure is a problem
    local log="$live_root/playwright-$((live_runs += 1)).log"
    live_progress live.playwright "pnpm test:e2e $* against http://localhost:$live_port"
    if ! (cd "$root/vision" && VISION_E2E_URL="http://localhost:$live_port" $pnpm_cmd test:e2e "$@" 3>&- 4>&-) > "$log" 2>&1; then
        problem "the run failed: pnpm test:e2e $*"
        live_tail "$log"
        return 1
    fi
}

live_spec() { # id ok-message spec [grep]
    local id="$1" ok="$2"
    shift 2
    live_playwright "$@"
    finish "$id" "$ok"
    live_gate
}

live_build() {
    local log="$live_root/build.log"
    live_progress live.build 'coder rebuild (an image build can take minutes)'
    if ! live_coder rebuild > "$log" 2>&1; then
        problem 'coder rebuild failed:'
        live_tail "$log"
    fi
    finish live.build 'coder rebuild built the image and its smoke test passed'
    live_gate
}

live_boot() {
    live_start
    if [ -n "$live_port" ] && [ "$(docker inspect --format '{{.State.Status}}' "$live_name" 2>/dev/null)" != running ]; then
        problem "$live_name is not running"
    fi
    finish live.start "coder start printed Vision on port ${live_port:-?} and $live_name is running"
    live_gate
    if ! live_wait_for live_ready "$live_port"; then
        problem "http://localhost:$live_port/healthz did not answer 200 ready within ${live_wait}s"
    fi
    finish live.health "/healthz answers 200 ready on port $live_port"
    live_gate
}

live_restart() {
    if ! live_coder restart > "$live_root/restart.log" 2>&1; then
        problem 'coder restart failed:'
        live_tail "$live_root/restart.log"
        return 1
    fi
    live_await_ready 'coder restart'
}

live_await_ready() { # what: the wait for /healthz after it
    if ! live_wait_for live_ready "$live_port"; then
        problem "http://localhost:$live_port/healthz did not answer 200 ready within ${live_wait}s of $1"
        return 1
    fi
}

live_persist_restart() {
    live_playwright src/live.spec.ts -g 'live set' || return
    live_restart || return
    live_playwright src/live.spec.ts -g 'live restored'
}

live_persist_clean() {
    local db="$live_home/.coder/vision/$live_name/vision.db" port="$live_port" id
    id="$(docker inspect --format '{{.Id}}' "$live_name" 2>/dev/null)"
    if ! docker exec -u coder "$live_name" touch /data/vision/live.keep; then
        problem 'could not write a marker file into /data/vision'
        return
    fi
    if ! live_coder clean > "$live_root/clean.log" 2>&1; then
        problem 'coder clean failed:'
        live_tail "$live_root/clean.log"
        return
    fi
    live_start
    if [ -n "$problems" ]; then return; fi
    if [ "$live_port" != "$port" ]; then problem "the Vision port changed from $port to $live_port across clean; start"; fi
    if [ "$(docker inspect --format '{{.Id}}' "$live_name" 2>/dev/null)" = "$id" ]; then problem 'coder clean did not remove the container'; fi
    if ! docker exec "$live_name" test -f /data/vision/live.keep; then problem 'a marker file in /data/vision did not survive clean; start'; fi
    if [ ! -f "$db" ]; then problem "$db is gone"; fi
    live_await_ready 'coder start' || return
    live_playwright src/live.spec.ts -g 'live restored'
}

live_now_ms() {
    perl -MTime::HiRes=time -e 'printf "%d\n", time * 1000' 2>/dev/null || echo $(($(date +%s) * 1000))
}

live_no_zombies() { # when
    local table
    if ! table="$(docker exec "$live_name" ps -eo stat 2>&1)" || [ "${table%%$'\n'*}" != STAT ]; then
        problem "could not list the container's processes $1"
        return 1
    fi
    if printf '%s\n' "$table" | grep -q '^Z'; then
        problem "a defunct process is left $1"
        return 1
    fi
}

live_server_pid() {
    docker exec "$live_name" pgrep -f /opt/vision/apps/server/dist/main.js 2>/dev/null | head -n 1
}

live_vision_restarted() { # old-pid: a new server process that answers, the container healthy at each look
    local health pid
    health="$(docker inspect --format '{{.State.Health.Status}}' "$live_name" 2>/dev/null)"
    if [ "$health" != healthy ]; then live_unhealthy="${health:-unknown}"; fi
    pid="$(live_server_pid)"
    [ -n "$pid" ] && [ "$pid" != "$1" ] && live_ready "$live_port"
}

live_kill_vision() {
    local pid
    pid="$(live_server_pid)"
    if [ -z "$pid" ]; then problem 'no Vision server process is running in the container'; return; fi
    live_unhealthy=''
    if ! docker exec "$live_name" kill -9 "$pid"; then problem "kill -9 $pid failed"; return; fi
    if ! live_wait_for live_vision_restarted "$pid"; then
        problem "Vision did not come back as a new process answering /healthz within ${live_wait}s of kill -9 $pid"
    fi
    if [ -n "$live_unhealthy" ]; then problem "the container reported $live_unhealthy while Vision restarted"; fi
    live_no_zombies 'after kill -9'
}

live_integrity() {
    docker exec -u coder "$live_name" sh -c 'd=$(ls -d /opt/vision/node_modules/.pnpm/better-sqlite3@*/node_modules/better-sqlite3 | head -n 1); node -e "const D = require(process.argv[1]); console.log(new D(\"/data/vision/vision.db\", { readonly: true }).pragma(\"integrity_check\", { simple: true }))" "$d"' 2>&1
}

live_kill_container() {
    local out
    if ! docker kill "$live_name" >/dev/null; then problem 'docker kill failed'; return; fi
    live_start
    if [ -n "$problems" ]; then return; fi
    live_await_ready 'docker kill and coder start' || return
    out="$(live_integrity)"
    if [ "$out" != ok ]; then problem "PRAGMA integrity_check after docker kill said: $out"; fi
    out="$(live_get "http://localhost:$live_port/api/trpc/system.health")"
    case "$out" in
        *'"state":"ready"'*'"journalMode":"wal"'*|*'"state":"ready"'*'"journalMode":"delete"'*) ;;
        *) problem "system.health after docker kill did not report a ready database with a journal mode: ${out%%$'\n'*}" ;;
    esac
    live_playwright src/live.spec.ts -g 'live restored'
}

live_shutdown_lines() {
    docker logs "$live_name" 2>&1 | grep -c 'vision stopped in'
}

live_stops() {
    local limit="${CHECK_VISION_LIVE_STOP_LIMIT_MS:-30000}" total=0 i before started took code
    live_stop_ms=0
    for i in 1 2 3 4 5 6 7 8 9 10; do
        before="$(live_shutdown_lines)"
        started="$(live_now_ms)"
        if ! live_coder stop > "$live_root/stop.log" 2>&1; then problem "coder stop $i failed"; return; fi
        took=$(($(live_now_ms) - started))
        total=$((total + took))
        if [ "$total" -ge "$limit" ]; then problem "$i stop(s) took $total ms, over the limit of $limit ms"; return; fi
        code="$(docker inspect --format '{{.State.ExitCode}}' "$live_name" 2>/dev/null)"
        if [ "$code" != 0 ]; then problem "stop $i exited with status $code"; return; fi
        if [ "$(live_shutdown_lines)" -le "$before" ]; then problem "stop $i logged no 'vision stopped in' line"; return; fi
        live_stop_ms=$total
        live_start
        if [ -n "$problems" ]; then return; fi
        live_await_ready "start $i" || return
        live_no_zombies "after stop $i" || return
    done
}

live_teardown() {
    if [ -z "$live_root" ]; then return; fi
    live_coder clean > "$live_root/clean.log" 2>&1 || problem 'coder clean failed'
    if docker inspect "$live_name" >/dev/null 2>&1; then problem "$live_name still exists"; fi
    if ! rm -rf "$live_root" 2>/dev/null || [ -e "$live_root" ]; then
        problem "could not remove $live_root: remove it and its data folder by hand"
    fi
    live_root=''
    finish live.cleanup 'the container is removed, and the scratch project and its data folder are gone'
}

live_conclude() { # status: the exit status of a failed run
    trap - EXIT INT TERM
    live_teardown
    if [ "$failed" -eq 0 ]; then
        echo "check-vision: ok ($rules rules)"
        exit 0
    fi
    echo "check-vision: $failed of $rules rules failed" >&2
    exit "${1:-1}"
}

live_interrupted() {
    local status=$?
    exec 1>&3 2>&4
    problem 'the run ended before its last rule'
    finish live.run ''
    live_conclude "$((status == 0 ? 1 : status))"
}

run_live() {
    local scratch
    if ! command -v docker >/dev/null 2>&1; then echo 'check-vision: --live needs docker on PATH' >&2; exit 2; fi
    if ! command -v curl >/dev/null 2>&1; then echo 'check-vision: --live needs curl on PATH' >&2; exit 2; fi
    if ! docker version --format '{{.Server.Version}}' >/dev/null 2>&1; then echo 'check-vision: --live needs a running Docker daemon' >&2; exit 2; fi
    live_wrapper="${CHECK_VISION_CODER:-}"
    if [ -z "$live_wrapper" ]; then
        case "$(uname -s)" in
            Darwin) live_wrapper="$root/dep/macos/bin/coder" ;;
            Linux) live_wrapper="$root/dep/linux/bin/coder" ;;
            *) echo 'check-vision: --live runs the macOS and Linux wrappers only' >&2; exit 2 ;;
        esac
    fi
    if [ ! -x "$live_wrapper" ]; then echo "check-vision: --live found no wrapper at $live_wrapper" >&2; exit 2; fi
    resolve_pnpm
    live_wait="${CHECK_VISION_LIVE_WAIT:-30}"
    live_docker_config="${DOCKER_CONFIG:-$HOME/.docker}"

    scratch="$(mktemp -d "${TMPDIR:-/tmp}/vision-live.XXXXXX")" || { echo 'check-vision: --live could not make a scratch folder' >&2; exit 2; }
    live_root="$(cd -P "$scratch" && pwd)"
    live_home="$live_root/home"
    live_project="$live_root/vision-live"
    mkdir -p "$live_home" "$live_project"
    exec 3>&1 4>&2
    trap live_interrupted EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    live_name="$(live_coder status 2>/dev/null | awk '$1 == "Container" { print $2 }')"
    echo "check-vision --live: scratch project $live_project, container ${live_name:-?}, data folder $live_home/.coder/vision/${live_name:-?}" >&2

    live_build
    live_boot
    live_spec live.smoke 'the smoke finds the published app open on Design: Home with the Demo data badge and no console error' src/smoke.spec.ts
    live_spec live.axe 'axe finds no serious or critical violation in the published workbench in any theme' src/live.spec.ts -g 'live axe'
    live_persist_restart
    finish live.persist-restart 'the hidden side bar and the dark theme are restored after coder restart'
    live_gate
    live_persist_clean
    finish live.persist-clean 'after coder clean; coder start the port, the data folder, the database and both settings are kept'
    live_gate
    live_kill_vision
    finish live.kill-vision 'kill -9 of Vision restarts it while the container stays healthy and nothing is left defunct'
    live_gate
    live_kill_container
    finish live.kill-container 'docker kill then coder start leaves an intact SQLite database and restores the layout and theme'
    live_gate
    live_stops
    finish live.stops "ten stops took $live_stop_ms ms in all (limit ${CHECK_VISION_LIVE_STOP_LIMIT_MS:-30000}), each exited 0 with a shutdown log and left nothing defunct"
    live_gate
    live_conclude
}

run_unit() {
    pnpm_in_vision unit.vitest 'the Vitest suites of every app and package pass' 'the Vitest run failed' test
}

root=''
mode=check
update=''
while [ "$#" -gt 0 ]; do
    case "$1" in
        --root) if [ "$#" -lt 2 ]; then usage; fi; root="$2"; shift 2 ;;
        --self-test) mode=self; shift ;;
        --e2e) mode=e2e; shift ;;
        --unit) mode=unit; shift ;;
        --budgets) mode=budgets; shift ;;
        --live) mode=live; shift ;;
        --update) update=1; shift ;;
        -h|--help) usage 0 ;;
        *) usage ;;
    esac
done

if [ -n "$update" ] && [ "$mode" != budgets ]; then usage; fi

if [ "$mode" = self ]; then
    if [ -n "$root" ]; then usage; fi
    self_test
    exit 0
fi

root="$(cd -P "${root:-$here/../..}" 2>/dev/null && pwd)" || { echo 'check-vision: --root is not a directory' >&2; exit 2; }
if [ "$mode" = e2e ]; then
    run_e2e
    exit 0
fi
if [ "$mode" = unit ]; then
    run_unit
    exit 0
fi
if [ "$mode" = live ]; then
    run_live
fi
if [ "$mode" = budgets ]; then
    run_budgets
fi
run_rules
