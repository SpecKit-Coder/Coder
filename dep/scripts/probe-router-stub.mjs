import { createServer } from 'node:http';
import { createHash } from 'node:crypto';

const PORTS = [9999, 5173];
const SSE_INTERVAL_MS = 200;
const WS_GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';
const OP_TEXT = 0x1;
const OP_BINARY = 0x2;
const OP_CLOSE = 0x8;
const OP_PING = 0x9;
const OP_PONG = 0xa;

const json = (res, body) => {
  res.writeHead(200, { 'content-type': 'application/json' });
  res.end(JSON.stringify(body));
};

const onRequest = (req, res) => {
  switch (req.url.split('?')[0]) {
    case '/healthz':
      return json(res, { status: 'ok' });
    case '/echo':
      return json(res, {
        host: req.headers.host ?? null,
        origin: req.headers.origin ?? null,
        port: req.socket.localPort,
        url: req.url,
      });
    case '/sse': {
      // A close-delimited body: nginx streams chunked bodies even with buffering on, but it holds
      // this kind back until a buffer fills, so only proxy_buffering off lets an event through.
      res.useChunkedEncodingByDefault = false;
      res.writeHead(200, { 'content-type': 'text/event-stream', 'cache-control': 'no-cache' });
      res.flushHeaders();
      let n = 0;
      const timer = setInterval(() => res.write(`data: ${++n}\n\n`), SSE_INTERVAL_MS);
      res.on('close', () => clearInterval(timer));
      return;
    }
    case '/silent':
      return;
    default:
      res.writeHead(404).end();
  }
};

const frame = (opcode, payload) => {
  const length = payload.length;
  let head;
  if (length < 126) {
    head = Buffer.from([0x80 | opcode, length]);
  } else if (length < 65536) {
    head = Buffer.from([0x80 | opcode, 126, length >> 8, length & 0xff]);
  } else {
    head = Buffer.alloc(10);
    head[0] = 0x80 | opcode;
    head[1] = 127;
    head.writeBigUInt64BE(BigInt(length), 2);
  }
  return Buffer.concat([head, payload]);
};

const readFrame = (buffer) => {
  if (buffer.length < 2) return null;
  const masked = (buffer[1] & 0x80) !== 0;
  let length = buffer[1] & 0x7f;
  let offset = 2;
  if (length === 126) {
    if (buffer.length < 4) return null;
    length = buffer.readUInt16BE(2);
    offset = 4;
  } else if (length === 127) {
    if (buffer.length < 10) return null;
    length = Number(buffer.readBigUInt64BE(2));
    offset = 10;
  }
  const maskLength = masked ? 4 : 0;
  if (buffer.length < offset + maskLength + length) return null;
  const payload = Buffer.from(buffer.subarray(offset + maskLength, offset + maskLength + length));
  if (masked) {
    for (let i = 0; i < payload.length; i++) payload[i] ^= buffer[offset + (i % 4)];
  }
  return { opcode: buffer[0] & 0x0f, payload, consumed: offset + maskLength + length };
};

const onUpgrade = (req, socket) => {
  // RFC 7230 6.7: a server must ignore Upgrade on an HTTP/1.0 request. Node does not, so the stub
  // refuses it, and a router that drops proxy_http_version 1.1 fails the WebSocket case.
  if (req.httpVersion !== '1.1') {
    socket.end('HTTP/1.1 505 HTTP Version Not Supported\r\nConnection: close\r\n\r\n');
    return;
  }
  if (req.url !== '/ws' || req.headers.upgrade?.toLowerCase() !== 'websocket') {
    socket.end('HTTP/1.1 404 Not Found\r\nConnection: close\r\n\r\n');
    return;
  }
  const accept = createHash('sha1').update(req.headers['sec-websocket-key'] + WS_GUID).digest('base64');
  socket.write(
    'HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n' +
      `Sec-WebSocket-Accept: ${accept}\r\n\r\n`,
  );
  let pending = Buffer.alloc(0);
  socket.on('data', (chunk) => {
    pending = Buffer.concat([pending, chunk]);
    for (let next = readFrame(pending); next; next = readFrame(pending)) {
      pending = pending.subarray(next.consumed);
      if (next.opcode === OP_TEXT || next.opcode === OP_BINARY) {
        socket.write(frame(next.opcode, next.payload));
      } else if (next.opcode === OP_PING) {
        socket.write(frame(OP_PONG, next.payload));
      } else if (next.opcode === OP_CLOSE) {
        socket.end(frame(OP_CLOSE, next.payload));
      }
    }
  });
  socket.on('error', () => socket.destroy());
};

for (const port of PORTS) {
  createServer(onRequest).on('upgrade', onUpgrade).listen(port);
}
