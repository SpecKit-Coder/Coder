#!/usr/bin/env bash
# probe-router.sh - stand up a draft router and two containers, and prove hostname routing and the SSH jump.
#
# docs/router-notes.md is the recorded baseline; this script is how it was produced.
# Everything it creates is labelled coder.probe=router and removed on exit, so a leftover
# from a crashed run is cleaned at the next start. --keep leaves it all up for debugging.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
NET=coder-net-probe
ROUTER=coder-router-probe
ROUTER_IMAGE=coder-router-probe:latest
CODER_IMAGE="${CODER_IMAGE:-coder:latest}"
HTTP_PORT=18282
SSH_PORT=18222
FORWARD_PORT=13000
AUTH_PORT=18233
SSH_KEY="$HOME/.ssh/id_coder"
REQUESTS=100
ROUNDS=3
BUDGET_MS=5
LABEL=coder.probe=router
STUB="$ROOT/dep/scripts/probe-router-stub.mjs"

keep=0
for arg in "$@"; do
    case "$arg" in
        --keep) keep=1 ;;
        *) echo "usage: probe-router.sh [--keep]" >&2; exit 2 ;;
    esac
done

failures=0
pass() { printf '  PASS  %s\n' "$1"; }
fail() { printf '  FAIL  %s\n' "$1" >&2; failures=$((failures + 1)); }
skip() { printf '  SKIP  %s\n' "$1"; }
die() { printf 'probe-router: %s\n' "$1" >&2; exit 1; }

remove_probe_resources() {
    local ids
    ids="$(docker ps -aq --filter "label=$LABEL")"
    if [ -n "$ids" ]; then docker rm -f $ids >/dev/null 2>&1; fi
    ids="$(docker network ls -q --filter "label=$LABEL")"
    if [ -n "$ids" ]; then docker network rm $ids >/dev/null 2>&1; fi
}

cleanup() {
    rm -rf "$TMP"
    if [ "$keep" = 1 ]; then
        echo "kept: network $NET, containers alpha beta client coder-router-probe-slow $ROUTER, image $ROUTER_IMAGE"
        return
    fi
    remove_probe_resources
    docker rmi "$ROUTER_IMAGE" >/dev/null 2>&1
}

http_code() { curl -s -o /dev/null --max-time 5 -w '%{http_code}' "$@"; }

command -v docker >/dev/null || die "docker is required"
command -v curl >/dev/null || die "curl is required"
command -v ssh >/dev/null || die "ssh is required"

[ -f "$ROOT/dep/router/Dockerfile" ] || die "dep/router/Dockerfile is missing"
[ -f "$STUB" ] || die "dep/scripts/probe-router-stub.mjs is missing"
[ -f "$SSH_KEY" ] && [ -f "$SSH_KEY.pub" ] || die "$SSH_KEY is missing; coder start creates it"

TMP="$(mktemp -d)"
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
remove_probe_resources

docker image inspect "$CODER_IMAGE" >/dev/null 2>&1 || die "$CODER_IMAGE is missing; build it with coder rebuild"

PUBLIC_KEY="$(tr -d '\r\n' < "$SSH_KEY.pub")"

# A Windows bind mount shows every file as 0777 and sshd refuses a host key that open, so the
# router's key is stored that way here to prove the entrypoint copies it in at 0600.
mkdir -p "$TMP/coder/ssh"
ssh-keygen -q -t ed25519 -N '' -C coder-router-probe -f "$TMP/coder/ssh/ssh_host_ed25519_key" || die "cannot make a host key"
chmod 0777 "$TMP/coder/ssh/ssh_host_ed25519_key"

cat > "$TMP/ssh_config" <<EOF
Host *
    IdentityFile "$SSH_KEY"
    IdentitiesOnly yes
    UserKnownHostsFile "$TMP/known_hosts"
    StrictHostKeyChecking accept-new
    BatchMode yes
    ConnectTimeout 10
EOF

docker build --quiet --pull --tag "$ROUTER_IMAGE" "$ROOT/dep/router" >/dev/null || die "router image build failed"
docker network create --label "$LABEL" "$NET" >/dev/null || die "cannot create network $NET"

docker run --detach --init --name alpha --hostname alpha --label "$LABEL" \
    --network "$NET" --env "CODER_AUTHORIZED_KEYS=$PUBLIC_KEY" "$CODER_IMAGE" >/dev/null || die "cannot start alpha"
docker run --detach --name "$ROUTER" --label "$LABEL" --network "$NET" \
    --publish "127.0.0.1:$HTTP_PORT:80" --publish "127.0.0.1:$SSH_PORT:22" \
    --publish "[::1]:$HTTP_PORT:80" --publish "[::1]:$SSH_PORT:22" \
    --cap-add NET_ADMIN --env "CODER_AUTHORIZED_KEYS=$PUBLIC_KEY" --volume "$TMP/coder:/coder" \
    "$ROUTER_IMAGE" >/dev/null || die "cannot start the router"

wait_upstream() { # container port
    local i
    for i in $(seq 120); do
        if docker exec "$1" curl -fs -o /dev/null "http://localhost:$2/healthz" 2>/dev/null; then return 0; fi
        sleep 1
    done
    die "$1 did not answer /healthz on $2 within 120 s"
}

docker run --detach --init --name beta --hostname beta --label "$LABEL" --network "$NET" \
    --volume "$STUB:/probe/probe-router-stub.mjs:ro" --entrypoint node \
    "$CODER_IMAGE" /probe/probe-router-stub.mjs >/dev/null || die "cannot start beta"

docker run --detach --init --name client --label "$LABEL" --network "$NET" \
    --entrypoint sleep "$CODER_IMAGE" infinity >/dev/null || die "cannot start client"

wait_upstream alpha 9999
wait_upstream beta 9999

echo "vision case"
code="$(http_code "http://vision.alpha.localhost:$HTTP_PORT/healthz")"
if [ "$code" = 200 ]; then pass "vision.alpha.localhost /healthz is 200"; else fail "vision.alpha.localhost /healthz is $code, expected 200"; fi

# stdout only: nginx -T prints its syntax-ok lines on stderr, and merged into stdout their order varies.
router_config() { docker exec "$ROUTER" nginx -T 2>/dev/null; }
router_workers() { docker exec "$ROUTER" sh -c 'ps -o pid,args | grep "[n]ginx: worker" | sort'; }

echo "stop and start case"
beta_url="http://vision.beta.localhost:$HTTP_PORT/healthz"
code="$(http_code "$beta_url")"
if [ "$code" = 200 ]; then pass "beta answers 200 while running"; else fail "beta answers $code while running, expected 200"; fi
router_config > "$TMP/config.before"
router_workers > "$TMP/workers.before"

docker stop --time 1 beta >/dev/null
read -r code seconds < <(curl -s -o /dev/null --max-time 5 -w '%{http_code} %{time_total}' "$beta_url")
if [ "$code" = 502 ] && awk -v t="$seconds" 'BEGIN { exit !(t < 1) }'; then
    pass "stopped beta answers 502 in ${seconds}s"
else
    fail "stopped beta answered $code in ${seconds}s, expected 502 in under 1 s"
fi

docker start beta >/dev/null
began="$(date +%s)"
code=000
while [ "$(( $(date +%s) - began ))" -lt 30 ]; do
    code="$(http_code "$beta_url")"
    if [ "$code" = 200 ]; then break; fi
    sleep 0.25
done
if [ "$code" = 200 ]; then
    pass "restarted beta answers 200 after $(( $(date +%s) - began )) s with no reload"
else
    fail "restarted beta still answers $code after 30 s"
fi

router_config > "$TMP/config.after"
router_workers > "$TMP/workers.after"
if cmp -s "$TMP/config.before" "$TMP/config.after"; then pass "nginx -T is byte-identical before and after"; else fail "nginx -T changed"; fi
if cmp -s "$TMP/workers.before" "$TMP/workers.after"; then pass "worker processes are unchanged"; else fail "workers were replaced, so nginx reloaded"; fi

# A browser reuses its connection, so the request after a stop reaches the same nginx worker,
# and that worker's resolver may still hold the stopped project's address.
warm_client='
const http = require("node:http");
const fs = require("node:fs");
const [router, host, signal, mode] = process.argv.slice(1);
const agent = new http.Agent({ keepAlive: true, maxSockets: 1 });
const get = () => new Promise((resolve) => {
  const began = performance.now();
  let socket = "new";
  const done = (code) => resolve(code + " " + ((performance.now() - began) / 1000).toFixed(3) + " " + socket);
  const req = http.get({ host: router, path: "/healthz", headers: { host }, agent, timeout: 5000 }, (res) => {
    socket = req.reusedSocket ? "reused" : "new";
    res.resume();
    res.on("end", () => done(res.statusCode));
  });
  req.on("timeout", () => { req.destroy(); done("000"); }).on("error", () => done("000"));
});
const signalled = async () => {
  for (const until = Date.now() + 30000; Date.now() < until; await new Promise((r) => setTimeout(r, 50))) {
    if (fs.existsSync(signal)) return true;
  }
  return false;
};
const recover = async () => {
  const began = performance.now();
  let firstSocket;
  for (;;) {
    const [code, , socket] = (await get()).split(" ");
    firstSocket ??= socket;
    const elapsed = performance.now() - began;
    if (code === "200" || elapsed > 15000) return code + " " + (elapsed / 1000).toFixed(3) + " " + firstSocket;
    await new Promise((r) => setTimeout(r, 100));
  }
};
(async () => {
  console.log(await get());
  if (!(await signalled())) return console.log("000 no-signal");
  console.log(mode === "recover" ? await recover() : await get());
})();
'

echo "stop on a warm connection case"
docker exec client node -e "$warm_client" "$ROUTER" vision.beta.localhost /tmp/beta-stopped > "$TMP/warm.txt" 2>&1 &
warm_pid=$!
began="$(date +%s)"
while [ "$(wc -l < "$TMP/warm.txt")" -lt 1 ] && [ "$(( $(date +%s) - began ))" -lt 10 ]; do sleep 0.1; done
docker stop --time 1 beta >/dev/null
docker exec client touch /tmp/beta-stopped
wait "$warm_pid"
{ read -r before _; read -r code seconds socket; } < "$TMP/warm.txt"
if [ "$before" = 200 ] && [ "$socket" = reused ] && [ "$code" = 502 ] && awk -v t="$seconds" 'BEGIN { exit !(t < 1) }'; then
    pass "stopped beta answers 502 in ${seconds}s on a connection that reached it while running"
else
    fail "stopped beta answered $code in ${seconds}s on a $socket connection (first request $before), expected 502 in under 1 s on a reused one"
fi

# Docker hands a freed address to the next container, so a squatter on beta's old address
# forces beta to come back on a different one.
echo "restart on a new address case"
docker start beta >/dev/null
wait_upstream beta 9999
beta_ip() { docker inspect --format "{{(index .NetworkSettings.Networks \"$NET\").IPAddress}}" beta; }
docker exec client node -e "$warm_client" "$ROUTER" vision.beta.localhost /tmp/beta-restarted recover > "$TMP/recover.txt" 2>&1 &
recover_pid=$!
began="$(date +%s)"
while [ "$(wc -l < "$TMP/recover.txt")" -lt 1 ] && [ "$(( $(date +%s) - began ))" -lt 10 ]; do sleep 0.1; done
old_ip="$(beta_ip)"
docker stop --time 1 beta >/dev/null
docker run --detach --name squatter --label "$LABEL" --network "$NET" --ip "$old_ip" \
    --entrypoint sleep "$CODER_IMAGE" infinity >/dev/null || die "cannot start squatter on $old_ip"
docker start beta >/dev/null
new_ip="$(beta_ip)"
docker exec client touch /tmp/beta-restarted
wait "$recover_pid"
docker rm -f squatter >/dev/null
{ read -r before _; read -r code seconds socket; } < "$TMP/recover.txt"
if [ "$before" = 200 ] && [ "$socket" = reused ] && [ "$old_ip" != "$new_ip" ] && [ "$code" = 200 ] && awk -v t="$seconds" 'BEGIN { exit !(t < 3) }'; then
    pass "beta moved from $old_ip to $new_ip and answers 200 in ${seconds}s on a warm connection"
else
    fail "beta moved from $old_ip to $new_ip and answered $code after ${seconds}s on a $socket connection (first request $before), expected 200 in under 3 s on a reused one"
fi

check_echo() { # description host expected-host expected-port
    local body expected
    body="$(curl -s --max-time 5 -H 'Origin: http://origin.test' "http://$2:$HTTP_PORT/echo?input=%7B%7D&q=a%20b")"
    expected="{\"host\":\"$3\",\"origin\":\"http://origin.test\",\"port\":$4,\"url\":\"/echo?input=%7B%7D&q=a%20b\"}"
    if [ "$body" = "$expected" ]; then pass "$1"; else fail "$1: got '$(printf %s "$body" | tr '\n' ' ' | cut -c1-100)', expected '$expected'"; fi
}

echo "host and port case"
check_echo "vision.beta.localhost reaches 9999 with its Host unchanged" \
    vision.beta.localhost "vision.beta.localhost:$HTTP_PORT" 9999
check_echo "main.preview.beta.localhost reaches the stub as Host main.preview.localhost:9999" \
    main.preview.beta.localhost main.preview.localhost:9999 9999
check_echo "x.ext.beta.localhost reaches the stub as Host x.ext.localhost:9999" \
    x.ext.beta.localhost x.ext.localhost:9999 9999
code="$(http_code "http://other.beta.localhost:$HTTP_PORT/echo")"
if [ "$code" = 404 ]; then pass "an unknown service name is 404"; else fail "an unknown service name is $code, expected 404"; fi
code="$(http_code "http://a.main.preview.beta.localhost:$HTTP_PORT/echo")"
if [ "$code" = 404 ]; then pass "a name nested under a preview is 404"; else fail "a name nested under a preview is $code, expected 404"; fi

echo "stream case"
: > "$TMP/sse.txt"
curl -sN --max-time 1 -o "$TMP/sse.txt" "http://vision.beta.localhost:$HTTP_PORT/sse"
events="$(grep -c '^data:' "$TMP/sse.txt")"
if [ "$events" -ge 1 ]; then pass "SSE delivered $events events in the first second"; else fail "SSE delivered no event within 1 s"; fi

ws_client='
const http = require("node:http");
const crypto = require("node:crypto");
const [router, host, message] = process.argv.slice(1);
const key = crypto.randomBytes(16).toString("base64");
const accept = crypto.createHash("sha1").update(key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest("base64");
const req = http.request({
  host: router, path: "/ws", timeout: 5000,
  headers: { host, connection: "Upgrade", upgrade: "websocket", "sec-websocket-version": "13", "sec-websocket-key": key },
});
req.on("response", (res) => { console.log("status " + res.statusCode); process.exit(); });
req.on("timeout", () => { console.log("timeout"); process.exit(); });
req.on("error", (e) => { console.log("error " + e.code); process.exit(); });
req.on("upgrade", (res, socket) => {
  if (res.headers["sec-websocket-accept"] !== accept) { console.log("bad accept"); process.exit(); }
  const payload = Buffer.from(message);
  const mask = crypto.randomBytes(4);
  const masked = payload.map((b, i) => b ^ mask[i % 4]);
  socket.write(Buffer.concat([Buffer.from([0x81, 0x80 | payload.length]), mask, masked]));
  let got = Buffer.alloc(0);
  socket.on("data", (chunk) => {
    got = Buffer.concat([got, chunk]);
    if (got.length >= 2 && got.length >= 2 + (got[1] & 0x7f)) {
      console.log("echo " + got.subarray(2, 2 + (got[1] & 0x7f)).toString());
      process.exit();
    }
  });
});
req.end();
'
echo "websocket case"
reply="$(docker exec client node -e "$ws_client" "$ROUTER" vision.beta.localhost ping-1 2>&1)"
if [ "$reply" = "echo ping-1" ]; then pass "WebSocket frame echoed through the router"; else fail "WebSocket echo gave '$reply', expected 'echo ping-1'"; fi

echo "dev route case"
check_echo "p5173.beta.localhost reaches 5173 with its Host unchanged" \
    p5173.beta.localhost "p5173.beta.localhost:$HTTP_PORT" 5173
reply="$(docker exec client node -e "$ws_client" "$ROUTER" p5173.beta.localhost ping-5173 2>&1)"
if [ "$reply" = "echo ping-5173" ]; then pass "WebSocket frame echoed through p5173.beta.localhost"; else fail "WebSocket echo through p5173.beta.localhost gave '$reply', expected 'echo ping-5173'"; fi
for name in p22 p80 p1023 p3080 p9999 p65536 p05173 p5173.x a.p5173; do
    code="$(http_code "http://$name.beta.localhost:$HTTP_PORT/echo")"
    if [ "$code" = 404 ]; then pass "$name.beta.localhost is 404, not proxied"; else fail "$name.beta.localhost is $code, expected 404"; fi
done
# Nothing listens on the bounds of the range, so a proxied request ends in 502 where a refused name ends in 404.
for name in p1024 p65535; do
    code="$(http_code "http://$name.beta.localhost:$HTTP_PORT/echo")"
    if [ "$code" = 502 ]; then pass "$name.beta.localhost is proxied and answers 502 with nothing listening"; else fail "$name.beta.localhost is $code, expected 502"; fi
done
# The range regex has one branch per digit pattern, and the two bounds above touch only the first and last.
unproxied=""
for port in 1029 1030 1099 1100 1999 2000 9998 10000 59999 60000 64999 65000 65499 65500 65529 65530; do
    code="$(http_code "http://p$port.beta.localhost:$HTTP_PORT/echo")"
    if [ "$code" != 502 ]; then unproxied="$unproxied p$port=$code"; fi
done
if [ -z "$unproxied" ]; then pass "the first and last port of every branch of the range are proxied"; else fail "branch ends of the range not proxied:$unproxied, expected 502"; fi

# A project that took the request and went quiet is a different fault from a stopped one, and
# must not read as 502. The router waits an hour so streams survive, so this case runs a second
# router with that limit cut to 2 s.
echo "silent upstream case"
SLOW_ROUTER=coder-router-probe-slow
docker run --detach --name "$SLOW_ROUTER" --label "$LABEL" --network "$NET" "$ROUTER_IMAGE" \
    sh -c "sed -i 's/proxy_read_timeout 1h/proxy_read_timeout 2s/' /etc/nginx/routes.conf && exec nginx -g 'daemon off;'" \
    >/dev/null || die "cannot start $SLOW_ROUTER"
for _ in $(seq 50); do
    docker exec client curl -s -o /dev/null --max-time 1 -H 'Host: vision.beta.localhost' "http://$SLOW_ROUTER/healthz" && break
    sleep 0.2
done
if [ "$(docker exec "$SLOW_ROUTER" grep -c 'proxy_read_timeout 2s' /etc/nginx/routes.conf)" != 1 ]; then
    die "the read timeout in routes.conf could not be shortened for the silent upstream case"
fi
read -r code seconds < <(docker exec client curl -s -o /dev/null --max-time 10 -w '%{http_code} %{time_total}' \
    -H 'Host: vision.beta.localhost' "http://$SLOW_ROUTER/silent")
if [ "$code" = 504 ] && awk -v t="$seconds" 'BEGIN { exit !(t >= 2 && t < 4) }'; then
    pass "a silent upstream answers 504 in ${seconds}s, not 502"
else
    fail "a silent upstream answered $code in ${seconds}s, expected 504 after the 2 s read timeout"
fi

JUMP="jump@127.0.0.1:$SSH_PORT"
jump_ssh() { ssh -F "$TMP/ssh_config" "$@"; }
oneline() { printf '%s' "$1" | tr '\r\n' '  ' | cut -c1-200; }
# docker logs lags sshd's stderr, so a line can land after the client that caused it has exited.
router_logged() { # pattern
    local i
    for i in $(seq 20); do
        if docker logs "$ROUTER" 2>&1 | grep -q "$1"; then return 0; fi
        sleep 0.1
    done
    return 1
}
# Packets taken by the egress lock's final REJECT; a refusal that raises it was the lock's doing.
rejected() { docker exec "$ROUTER" iptables -L OUTPUT -n -v -x 2>/dev/null | awk '$3 == "REJECT" { print $1 }'; }
rejected_since() { local now; now="$(rejected)"; [ -n "$1" ] && [ -n "$now" ] && [ "$now" -gt "$1" ]; }

serve_in_alpha() { # port: a loopback HTTP server in alpha that answers alpha:<port>
    local i
    docker exec --detach --user coder alpha node -e '
const port = Number(process.argv[1]);
require("node:http").createServer((req, res) => res.end("alpha:" + port)).listen(port, "127.0.0.1");
' "$1" || return 1
    for i in $(seq 50); do
        if docker exec alpha curl -fs -o /dev/null "http://127.0.0.1:$1/"; then return 0; fi
        sleep 0.1
    done
    return 1
}

# The auth watcher's forward (dep/macos/bin/coder), taken through the jump; prints what the host fetched.
forward_and_fetch() { # host-port alpha-port
    local pid body='' i
    # ssh itself, not jump_ssh: a backgrounded function is a subshell, and killing it orphans ssh.
    ssh -F "$TMP/ssh_config" -n -N -o ExitOnForwardFailure=yes -o LogLevel=ERROR -L "$1:localhost:$2" -J "$JUMP" coder@alpha \
        2>>"$TMP/forward.err" &
    pid=$!
    for i in $(seq 100); do
        body="$(curl -s --max-time 2 "http://localhost:$1/")" && [ -n "$body" ] && break
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.1
    done
    kill "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    printf '%s' "$body"
}

echo "ssh jump case"
seen="$(ssh-keyscan -T 5 -t ed25519 -p "$SSH_PORT" 127.0.0.1 2>/dev/null | ssh-keygen -lf - 2>/dev/null | awk '{ print $2 }')"
want="$(ssh-keygen -lf "$TMP/coder/ssh/ssh_host_ed25519_key.pub" | awk '{ print $2 }')"
if [ -n "$seen" ] && [ "$seen" = "$want" ]; then
    pass "the router presents the host key stored at mode 0777 in /coder/ssh"
else
    fail "the router presents host key '${seen:-none}', expected $want from /coder/ssh"
fi

out="$(jump_ssh -J "$JUMP" coder@alpha true 2>&1)"; rc=$?
if [ "$rc" = 0 ]; then pass "ssh -J $JUMP coder@alpha true exits 0"; else fail "ssh -J $JUMP coder@alpha true exited $rc: $(oneline "$out")"; fi

ssh-keygen -q -t ed25519 -N '' -C stranger -f "$TMP/stranger" || die "cannot make a stranger key"
out="$(ssh -F /dev/null -i "$TMP/stranger" -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
    -o "UserKnownHostsFile=$TMP/known_hosts" -p "$SSH_PORT" jump@127.0.0.1 true 2>&1)"
if grep -q 'Permission denied (' <<< "$out"; then
    pass "a key that is not in CODER_AUTHORIZED_KEYS is refused"
else
    fail "a key that is not in CODER_AUTHORIZED_KEYS was not refused: $(oneline "$out")"
fi

# The parenthesised list is every method the server would take, so it proves password and
# keyboard-interactive are off rather than merely failed.
out="$(jump_ssh -o PubkeyAuthentication=no -o PreferredAuthentications=keyboard-interactive,password \
    -p "$SSH_PORT" jump@127.0.0.1 true 2>&1)"
if grep -q 'Permission denied (publickey)\.' <<< "$out"; then
    pass "the jump host offers publickey alone"
else
    fail "the jump host offers more than publickey: $(oneline "$out")"
fi

out="$(jump_ssh -p "$SSH_PORT" root@127.0.0.1 true 2>&1)"
if grep -q 'Permission denied' <<< "$out" && router_logged 'User root from .* not allowed because not listed in AllowUsers'; then
    pass "root is refused by AllowUsers"
else
    fail "root was not refused by AllowUsers: $(oneline "$out")"
fi

: > "$TMP/forward.err"
if serve_in_alpha 3000; then
    body="$(forward_and_fetch "$FORWARD_PORT" 3000)"
    if [ "$body" = alpha:3000 ]; then
        pass "-L $FORWARD_PORT:localhost:3000 through the jump reaches a server in alpha"
    else
        fail "-L $FORWARD_PORT:localhost:3000 through the jump fetched '$body': $(oneline "$(cat "$TMP/forward.err")")"
    fi
else
    fail "no server answered on 3000 in alpha"
fi

# nologin's exit code and text, and the PTY refusal, can only come after the key was accepted;
# a dead or refusing sshd ends with 255 and a connection error instead.
out="$(jump_ssh -p "$SSH_PORT" jump@127.0.0.1 2>&1 </dev/null)"; rc=$?
if [ "$rc" = 1 ] && grep -q 'This account is not available' <<< "$out"; then
    pass "a shell for jump is refused: nologin answers instead"
else
    fail "a shell for jump exited $rc: $(oneline "$out")"
fi

# ssh treats a refused TTY it was told to force as fatal, so nologin never runs here.
out="$(jump_ssh -tt -p "$SSH_PORT" jump@127.0.0.1 2>&1 </dev/null)"
if grep -q 'PTY allocation request failed' <<< "$out" && ! grep -q 'This account is not available' <<< "$out"; then
    pass "a TTY for jump is refused"
else
    fail "a TTY for jump was not refused: $(oneline "$out")"
fi

out="$(jump_ssh -p "$SSH_PORT" jump@127.0.0.1 id 2>&1 </dev/null)"; rc=$?
if [ "$rc" = 1 ] && grep -q 'This account is not available' <<< "$out" && ! grep -q 'uid=' <<< "$out"; then
    pass "a command for jump runs nologin instead"
else
    fail "a command for jump exited $rc: $(oneline "$out")"
fi

out="$(printf 'GET /healthz HTTP/1.0\r\n\r\n' | jump_ssh -p "$SSH_PORT" -W beta:9999 jump@127.0.0.1 2>&1)"
if grep -q 'administratively prohibited' <<< "$out" && ! grep -q 'HTTP/1' <<< "$out" \
    && router_logged 'to connect to host beta port 9999, but the request was denied'; then
    pass "-W beta:9999 is refused by PermitOpen"
else
    fail "-W beta:9999 was not refused by PermitOpen: $(oneline "$out")"
fi

# example.com does not answer on 22 even without the lock, so a bare failure proves nothing;
# the lock's REJECT counter has to move.
before="$(rejected)"
out="$(jump_ssh -p "$SSH_PORT" -W example.com:22 jump@127.0.0.1 2>&1 </dev/null)"
if grep -q 'open failed: connect failed' <<< "$out" && ! grep -q '^SSH-' <<< "$out" && rejected_since "$before"; then
    pass "-W example.com:22 passes PermitOpen and is refused by the egress lock: $(oneline "$(grep 'open failed' <<< "$out")")"
else
    fail "-W example.com:22 was not refused by the egress lock (REJECT count '${before:-none}' to '$(rejected)'): $(oneline "$out")"
fi

out="$(jump_ssh -o ExitOnForwardFailure=yes -R 12222:localhost:22 -p "$SSH_PORT" jump@127.0.0.1 true 2>&1 </dev/null)"
if grep -q 'remote port forwarding failed for listen port 12222' <<< "$out"; then
    pass "-R for jump is refused"
else
    fail "-R for jump was not refused: $(oneline "$out")"
fi

echo "egress lock case"
subnet="$(docker network inspect --format '{{(index .IPAM.Config 0).Subnet}}' "$NET")"
rules="$(docker exec "$ROUTER" iptables -S OUTPUT 2>&1)"
allowed="$(grep -- '-j ACCEPT' <<< "$rules" | grep -- ' -d ')"
if grep -qx -- '-P OUTPUT DROP' <<< "$rules" && [ "$(grep -c . <<< "$allowed")" = 1 ] && grep -q -- "-d $subnet " <<< "$allowed"; then
    pass "outbound is dropped by default, and the one network let through is $NET ($subnet)"
else
    fail "the egress rules are not a default-deny that lets through only $subnet: $(oneline "$rules")"
fi

before="$(rejected)"
out="$(docker exec "$ROUTER" wget -q -T 5 -O /dev/null http://example.com/ 2>&1)"; rc=$?
if [ "$rc" != 0 ] && rejected_since "$before"; then
    pass "the router cannot open a connection to the internet: $(oneline "$out")"
else
    fail "the router reached the internet or failed for another reason (exit $rc, REJECT count '${before:-none}' to '$(rejected)'): $(oneline "$out")"
fi

# 127.0.0.11 is the router's only resolver; a query sent straight to another is the usual way round a lock.
before="$(rejected)"
out="$(docker exec "$ROUTER" nslookup example.com 1.1.1.1 2>&1)"; rc=$?
if [ "$rc" != 0 ] && rejected_since "$before"; then
    pass "a DNS query sent straight to 1.1.1.1 is refused by the egress lock: $(oneline "$out")"
else
    fail "a DNS query sent straight to 1.1.1.1 got past the egress lock (exit $rc, REJECT count '${before:-none}' to '$(rejected)'): $(oneline "$out")"
fi

# coder-net-probe is IPv4-only, so no IPv6 connection can test the lock; its rules have to show it.
if docker exec "$ROUTER" test -e /proc/net/if_inet6; then
    rules6="$(docker exec "$ROUTER" ip6tables -S OUTPUT 2>&1)"
    if grep -qx -- '-P OUTPUT DROP' <<< "$rules6" \
        && [ "$(tail -n 1 <<< "$rules6")" = '-A OUTPUT -j REJECT --reject-with icmp6-adm-prohibited' ]; then
        pass "IPv6 outbound is dropped by default and ends in a REJECT too"
    else
        fail "IPv6 outbound is not a default-deny: $(oneline "$rules6")"
    fi
else
    pass "the kernel has no IPv6, so there is no IPv6 outbound to lock"
fi

alpha_ip="$(docker inspect --format "{{(index .NetworkSettings.Networks \"$NET\").IPAddress}}" alpha)"
if docker exec "$ROUTER" nslookup alpha 127.0.0.11 2>&1 | grep -q "Address: $alpha_ip\$"; then
    pass "127.0.0.11 still answers: alpha resolves to $alpha_ip"
else
    fail "127.0.0.11 did not resolve alpha to $alpha_ip"
fi

echo "auth callback case"
: > "$TMP/forward.err"
if serve_in_alpha "$AUTH_PORT"; then
    docker exec --user coder alpha sh -c "printf '%s\n' $AUTH_PORT > /run/coder/authport"
    port="$(docker exec alpha sh -c 'cat /run/coder/authport 2>/dev/null' | tr -d '[:space:]')"
    body="$(forward_and_fetch "$port" "$port")"
    docker exec alpha rm -f /run/coder/authport
    if [ "$body" = "alpha:$AUTH_PORT" ]; then
        pass "the port in /run/coder/authport, forwarded as -L $port:localhost:$port through the jump, answers on the host"
    else
        fail "the authport forward -L $port:localhost:$port fetched '$body': $(oneline "$(cat "$TMP/forward.err")")"
    fi
else
    fail "no server answered on $AUTH_PORT in alpha"
fi

echo "ipv6 case"
bare_4="$(curl -4 -s --max-time 5 -w '\n%{http_code}' "http://127.0.0.1:$HTTP_PORT/")"
bare_6="$(curl -6 -s --max-time 5 -w '\n%{http_code}' "http://[::1]:$HTTP_PORT/")"
if [ "$(tail -n 1 <<< "$bare_4")" = 404 ] && [ "$bare_4" = "$bare_6" ]; then
    pass "a bare host gets the same 404 page on 127.0.0.1 and on [::1]"
else
    fail "a bare host answered '$(oneline "$bare_4")' on 127.0.0.1 and '$(oneline "$bare_6")' on [::1], expected one 404 page"
fi
for family in 4 6; do
    code="$(http_code "-$family" "http://vision.alpha.localhost:$HTTP_PORT/healthz")"
    if [ "$code" = 200 ]; then
        pass "curl -$family vision.alpha.localhost /healthz is 200"
    else
        fail "curl -$family vision.alpha.localhost /healthz is $code, expected 200"
    fi
done

published="$(docker port "$ROUTER" | LC_ALL=C sort | tr '\n' ' ')"
expected_ports="$(printf '%s\n' "22/tcp -> 127.0.0.1:$SSH_PORT" "22/tcp -> [::1]:$SSH_PORT" \
    "80/tcp -> 127.0.0.1:$HTTP_PORT" "80/tcp -> [::1]:$HTTP_PORT" | LC_ALL=C sort | tr '\n' ' ')"
if [ "$published" = "$expected_ports" ]; then
    pass "the router publishes on 127.0.0.1 and [::1] only"
else
    fail "the router publishes '$published', expected '$expected_ports'"
fi

# Behind the macOS firewall a LAN request to a wildcard listener times out (curl 28) where a loopback
# publish is refused (curl 7), so only 7 passes and 28 stays unproven.
if command -v lsof >/dev/null; then
    listeners="$(for port in "$HTTP_PORT" "$SSH_PORT"; do lsof -nP -iTCP:"$port" -sTCP:LISTEN -Fn 2>/dev/null; done \
        | sed -n 's/^n//p' | LC_ALL=C sort | tr '\n' ' ')"
    expected_listeners="$(printf '%s\n' "127.0.0.1:$SSH_PORT" "[::1]:$SSH_PORT" "127.0.0.1:$HTTP_PORT" "[::1]:$HTTP_PORT" \
        | LC_ALL=C sort | tr '\n' ' ')"
    if [ "$listeners" = "$expected_listeners" ]; then
        pass "the host listens on 127.0.0.1 and [::1] only for $HTTP_PORT and $SSH_PORT"
    else
        fail "the host listens on '$listeners' for $HTTP_PORT and $SSH_PORT, expected '$expected_listeners'"
    fi
else
    skip "lsof is not on this host, so the listener check on $HTTP_PORT and $SSH_PORT did not run"
fi

lan_addresses=""
lan_lookup_ran=0
if listing="$(ifconfig 2>&1)"; then
    lan_lookup_ran=1
    lan_addresses="$(awk '$1 == "inet" && $2 !~ /^127\./ { print $2 }' <<< "$listing")"
fi
if [ -z "$lan_addresses" ] && listing="$(hostname -I 2>&1)"; then
    lan_lookup_ran=1
    lan_addresses="$(tr ' ' '\n' <<< "$listing" | grep -v '^$')"
fi
if [ "$lan_lookup_ran" = 0 ]; then
    skip "neither ifconfig nor hostname -I listed this host's addresses, so the LAN reachability check did not run"
elif [ -z "$lan_addresses" ]; then
    pass "this host has no non-loopback IPv4 address to test"
else
    for address in $lan_addresses; do
        for port in "$HTTP_PORT" "$SSH_PORT"; do
            if curl -s -o /dev/null --max-time 2 "http://$address:$port/" 2>/dev/null; then rc=0; else rc=$?; fi
            case "$rc" in
                7) pass "$address:$port refuses the connection (curl exit 7)" ;;
                28) skip "$address:$port timed out (curl exit 28); a firewall drop looks the same for a wildcard bind, so this is unproven" ;;
                *) fail "$address:$port answered or failed another way (curl exit $rc), expected a refused connection (curl exit 7)" ;;
            esac
        done
    done
fi

seen="$(ssh-keyscan -T 5 -t ed25519 -p "$SSH_PORT" ::1 2>/dev/null | ssh-keygen -lf - 2>/dev/null | awk '{ print $2 }')"
if [ -n "$seen" ] && [ "$seen" = "$want" ]; then
    pass "the router's host key is presented on [::1]:$SSH_PORT"
else
    fail "the host key on [::1]:$SSH_PORT is '${seen:-none}', expected $want"
fi
out="$(jump_ssh -J "jump@[::1]:$SSH_PORT" coder@alpha true 2>&1)"; rc=$?
if [ "$rc" = 0 ]; then pass "ssh -J jump@[::1]:$SSH_PORT coder@alpha true exits 0"; else fail "ssh -J jump@[::1]:$SSH_PORT coder@alpha true exited $rc: $(oneline "$out")"; fi

timed() { curl -s -o /dev/null -w '%{http_code} %{time_total}\n' "$@"; }
host_series() { local i; for i in $(seq "$REQUESTS"); do timed "$@"; done; }
client_series() {
    docker exec client sh -c 'for i in $(seq "$0"); do curl -s -o /dev/null -w "%{http_code} %{time_total}\n" "$@"; done' \
        "$REQUESTS" "$@"
}
# Nearest-rank median in milliseconds; fails unless the file holds exactly $REQUESTS x $ROUNDS lines, all 200.
p50_ms() {
    awk -v n="$((REQUESTS * ROUNDS))" '$1 != 200 { bad = 1 } END { exit (bad || NR != n) }' "$1" || return 1
    awk '{ print $2 }' "$1" | sort -n | awk '{ v[NR] = $1 } END { printf "%.2f", v[int((NR + 1) / 2)] * 1000 }'
}

assert_within_budget() { # label routed direct
    local added
    added="$(awk -v r="$2" -v d="$3" 'BEGIN { printf "%.2f", r - d }')"
    if awk -v a="$added" -v b="$BUDGET_MS" 'BEGIN { exit !(a <= b) }'; then
        pass "the router adds $added ms at p50 $1, within $BUDGET_MS ms"
    else
        fail "the router adds $added ms at p50 $1, over $BUDGET_MS ms"
    fi
}

# The paths run in turn, round after round, so a noisy stretch on the host lands on all three
# and one round cannot decide the median.
echo "latency case ($ROUNDS rounds of $REQUESTS requests each)"
routed_url="http://vision.alpha.localhost:$HTTP_PORT/healthz"
in_net_args=(-H 'Host: vision.alpha.localhost' "http://$ROUTER/healthz")
host_series "$routed_url" > /dev/null
client_series http://alpha:9999/healthz > /dev/null
client_series "${in_net_args[@]}" > /dev/null
rm -f "$TMP/routed.txt" "$TMP/direct.txt" "$TMP/routed-in-net.txt"
for _ in $(seq "$ROUNDS"); do
    host_series "$routed_url" >> "$TMP/routed.txt"
    client_series http://alpha:9999/healthz >> "$TMP/direct.txt"
    client_series "${in_net_args[@]}" >> "$TMP/routed-in-net.txt"
done

routed="$(p50_ms "$TMP/routed.txt")"
direct="$(p50_ms "$TMP/direct.txt")"
in_net="$(p50_ms "$TMP/routed-in-net.txt")"
if [ -z "$routed" ] || [ -z "$direct" ] || [ -z "$in_net" ]; then
    fail "a latency series did not hold $((REQUESTS * ROUNDS)) answers of 200 (host '$routed', direct '$direct', in-network '$in_net')"
else
    printf '  p50 through the router from the host      %s ms\n' "$routed"
    printf '  p50 through the router on %s  %s ms\n' "$NET" "$in_net"
    printf '  p50 direct on %s              %s ms\n' "$NET" "$direct"
    assert_within_budget "from the host" "$routed" "$direct"
    assert_within_budget "on $NET" "$in_net" "$direct"
fi

[ "$failures" = 0 ]
