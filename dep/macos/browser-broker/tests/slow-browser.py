#!/usr/bin/python3 -I
"""A stand-in for Edge that takes 8 s to close, and then says so in <user-data-dir>/closed."""
import base64, hashlib, json, os, socketserver, sys, threading, time

args = dict(a[2:].split("=", 1) for a in sys.argv if a.startswith("--") and "=" in a)
port = int(args["remote-debugging-port"])


def close():
    time.sleep(8)
    open(os.path.join(args["user-data-dir"], "closed"), "w").close()
    os._exit(0)


class Handler(socketserver.StreamRequestHandler):
    def handle(self):
        key = None
        self.rfile.readline()
        while (line := self.rfile.readline().strip()):
            if line.lower().startswith(b"sec-websocket-key:"):
                key = line.split(b":", 1)[1].strip()
        if key is None:
            body = json.dumps({"Browser": "Slow/1", "webSocketDebuggerUrl": f"ws://127.0.0.1:{port}/devtools/browser/x"}).encode()
            self.wfile.write(b"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: %d\r\n\r\n%s" % (len(body), body))
            return
        accept = base64.b64encode(hashlib.sha1(key + b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest())
        self.wfile.write(b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " + accept + b"\r\n\r\n")
        while (head := self.rfile.read(2)) and head[0] & 15 == 1:
            size = head[1] & 127
            if size == 126:
                size = int.from_bytes(self.rfile.read(2), "big")
            mask = self.rfile.read(4)
            msg = json.loads(bytes(b ^ mask[i % 4] for i, b in enumerate(self.rfile.read(size))))
            result = {"targetId": "T1", "processInfo": [{"type": "browser", "id": os.getpid()}]}
            if msg["method"] == "Browser.close":
                threading.Thread(target=close).start()
            reply = json.dumps({"id": msg["id"], "result": result}).encode()
            self.wfile.write(bytes([0x81, len(reply)]) + reply)


class Server(socketserver.ThreadingTCPServer):
    allow_reuse_address = daemon_threads = True


try:
    server = Server(("127.0.0.1", port), Handler)
except OSError:
    # Another browser got the port first. Edge runs on without one, and the broker then tries another port.
    threading.Event().wait()
server.serve_forever()
