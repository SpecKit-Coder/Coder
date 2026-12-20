#!/usr/bin/env node
// probe-codex-gateway.mjs - measure whether a gateway model answers a
// Codex-sized request with a tool call, through the repo's own shim.
//
// docs/gateway-notes.md records what this measured. The router framing in
// dep/docker/bin/coder-genai-compat is load-bearing: re-run this before and
// after any change to it, on a request Codex really sent (a trace record).
//
//   node dep/scripts/probe-codex-gateway.mjs --url https://api.genai.mil/v1/ \
//        --key-file /run/coder/llm/genai.key --request <trace.json> \
//        [--protocol v1|v2] [--runs 3] [--prompt "..."]
//   node dep/scripts/probe-codex-gateway.mjs --url ... --key-file ... --image
//   node dep/scripts/probe-codex-gateway.mjs --self-test
//
// --request takes a shim trace record (its `incoming`) or a bare Responses
// body. --image skips the shim and asks the gateway what colour a generated
// PNG is, at two sizes, to learn whether it takes image input at all.
// The key is read from a file and only ever sent as a header.
import { strict as assert } from "node:assert";
import { spawn } from "node:child_process";
import { createServer } from "node:http";
import { mkdtemp, mkdir, readFile, rm, writeFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import { deflateSync } from "node:zlib";
import os from "node:os";
import path from "node:path";

const here = path.dirname(fileURLToPath(import.meta.url));
const shimPath = path.join(here, "..", "docker", "bin", "coder-genai-compat");

const REFUSAL = /\b(?:do(?:es)? not|don't|cannot|can't|unable to)\b[^.]{0,60}\b(?:access|execute|run|read|browse|inspect)\b|\bno (?:direct )?access\b/i;

function parseArgs(argv) {
  const opts = { protocol: "v1", runs: 3 };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    const value = () => {
      if (i + 1 >= argv.length) throw new Error(`${a} needs a value`);
      return argv[++i];
    };
    switch (a) {
      case "--url": opts.url = value(); break;
      case "--key-file": opts.keyFile = value(); break;
      case "--request": opts.request = value(); break;
      case "--protocol": opts.protocol = value(); break;
      case "--runs": opts.runs = Number(value()); break;
      case "--prompt": opts.prompt = value(); break;
      case "--model": opts.model = value(); break;
      case "--image": opts.image = true; break;
      case "--self-test": opts.selfTest = true; break;
      default: throw new Error(`unknown argument ${a}`);
    }
  }
  return opts;
}

/** What one Responses reply amounts to, judged against the tools offered. */
export function classify(response, offered) {
  const output = Array.isArray(response?.output) ? response.output : [];
  const call = output.find((o) => o.type === "function_call" || o.type === "custom_tool_call");
  if (call) {
    const name = call.namespace ? `${call.namespace}${call.namespace.endsWith("_") ? "" : "__"}${call.name}` : call.name;
    return { kind: offered.has(name) || offered.has(call.name) ? "call" : "unknown-tool", detail: name };
  }
  const text = output.filter((o) => o.type === "message")
    .flatMap((o) => o.content ?? []).map((c) => c.text ?? "").join("\n").trim();
  if (response?.status === "failed" || response?.error) return { kind: "error", detail: response?.error?.message ?? "failed" };
  if (!text) return { kind: "empty", detail: "" };
  return { kind: REFUSAL.test(text) ? "refusal" : "prose", detail: text.replace(/\s+/g, " ").slice(0, 140) };
}

function offeredNames(tools) {
  const names = new Set();
  for (const t of Array.isArray(tools) ? tools : []) {
    if (t?.type === "namespace") {
      for (const inner of t.tools ?? []) names.add(`${t.name}${t.name.endsWith("_") ? "" : "__"}${inner.name}`);
    } else if (typeof t?.name === "string") names.add(t.name);
  }
  return names;
}

async function startShim(routes, protocol) {
  const dir = await mkdtemp(path.join(os.tmpdir(), "probe-codex-"));
  await mkdir(path.join(dir, "routes"));
  await writeFile(path.join(dir, "routes", "probe.json"), JSON.stringify(routes));
  const child = spawn(process.execPath, [shimPath], {
    env: {
      ...process.env, NODE_USE_ENV_PROXY: "1", CODER_GENAI_COMPAT_PORT: "0",
      CODER_GENAI_COMPAT_ROUTES_DIR: path.join(dir, "routes"),
      CODER_GENAI_COMPAT_TRACE_DIR: path.join(dir, "no-trace"),
      CODER_GENAI_COMPAT_TEXT_PROTOCOL: protocol,
    },
    stdio: ["ignore", "pipe", "pipe"],
  });
  let err = "";
  child.stderr.on("data", (d) => (err += d));
  const port = await new Promise((resolve, reject) => {
    let out = "";
    const timer = setTimeout(() => reject(new Error(`the shim never listened:\n${out}${err}`)), 10_000);
    child.stdout.on("data", (d) => {
      out += d;
      const m = out.match(/listening on 127\.0\.0\.1:(\d+)/);
      if (m) { clearTimeout(timer); resolve(Number(m[1])); }
    });
    child.on("exit", (code) => reject(new Error(`the shim exited ${code}:\n${out}${err}`)));
  });
  return {
    base: `http://127.0.0.1:${port}`,
    stderr: () => err,
    async stop() { child.kill(); await rm(dir, { recursive: true, force: true }); },
  };
}

function withPrompt(request, prompt) {
  if (!prompt) return request;
  const input = structuredClone(request.input);
  const last = input.findLast((i) => (i.type ?? "message") === "message" && i.role === "user");
  if (last) last.content = [{ type: "input_text", text: prompt }];
  return { ...request, input };
}

async function runRequest(shim, slot, request, key) {
  const started = Date.now();
  const res = await fetch(`${shim.base}/${slot}/responses`, {
    method: "POST",
    headers: { "content-type": "application/json", ...(key ? { authorization: `Bearer ${key}` } : {}) },
    body: JSON.stringify({ ...request, stream: false }),
  });
  const text = await res.text();
  let body = null;
  try { body = JSON.parse(text); } catch { /* reported below */ }
  const ms = Date.now() - started;
  if (!res.ok) return { kind: `http-${res.status}`, detail: (body?.error?.message ?? text).slice(0, 140), ms };
  return { ...classify(body, offeredNames(request.tools)), ms };
}

/** A solid-colour RGB PNG, built by hand so the probe needs no image library. */
export function solidPng(size, [r, g, b]) {
  const crcTable = Array.from({ length: 256 }, (_, n) => {
    let c = n;
    for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    return c >>> 0;
  });
  const crc = (buf) => {
    let c = 0xffffffff;
    for (const byte of buf) c = crcTable[(c ^ byte) & 0xff] ^ (c >>> 8);
    return (c ^ 0xffffffff) >>> 0;
  };
  const chunk = (type, data) => {
    const len = Buffer.alloc(4); len.writeUInt32BE(data.length);
    const td = Buffer.concat([Buffer.from(type, "ascii"), data]);
    const sum = Buffer.alloc(4); sum.writeUInt32BE(crc(td));
    return Buffer.concat([len, td, sum]);
  };
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(size, 0); ihdr.writeUInt32BE(size, 4);
  ihdr[8] = 8; ihdr[9] = 2;
  const row = Buffer.concat([Buffer.from([0]), Buffer.from(Array.from({ length: size }, () => [r, g, b]).flat())]);
  const raw = Buffer.concat(Array.from({ length: size }, () => row));
  return Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    chunk("IHDR", ihdr), chunk("IDAT", deflateSync(raw)), chunk("IEND", Buffer.alloc(0)),
  ]);
}

async function probeImages(url, key, model) {
  for (const size of [64, 768]) {
    const png = solidPng(size, [220, 20, 20]).toString("base64");
    const started = Date.now();
    const res = await fetch(`${url.replace(/\/*$/, "/")}chat/completions`, {
      method: "POST",
      headers: { "content-type": "application/json", authorization: `Bearer ${key}` },
      body: JSON.stringify({
        model,
        messages: [{ role: "user", content: [
          { type: "text", text: "What single colour fills this image? Answer with one word." },
          { type: "image_url", image_url: { url: `data:image/png;base64,${png}` } },
        ] }],
      }),
    });
    const text = await res.text();
    let answer = text;
    try { answer = JSON.parse(text)?.choices?.[0]?.message?.content ?? text; } catch { /* raw */ }
    console.log(`image ${size}px (${png.length} b64 chars): HTTP ${res.status} in ${Date.now() - started}ms -> ${String(answer).replace(/\s+/g, " ").slice(0, 160)}`);
  }
}

async function selfTest() {
  const script = [];
  const upstream = createServer((req, res) => {
    let raw = "";
    req.on("data", (c) => (raw += c));
    req.on("end", () => {
      const content = script.shift() ?? "ok";
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ id: "c", object: "chat.completion", created: 1, model: "m",
        choices: [{ index: 0, message: { role: "assistant", content }, finish_reason: "stop" }] }));
    });
  });
  await new Promise((resolve) => upstream.listen(0, "127.0.0.1", resolve));
  const shim = await startShim({ probe: { url: `http://127.0.0.1:${upstream.address().port}/v1/`, flatten: true } }, "v1");
  try {
    const request = {
      model: "m", input: [{ type: "message", role: "user", content: [{ type: "input_text", text: "list files" }] }],
      tools: [{ type: "function", name: "exec_command", parameters: { type: "object", properties: { cmd: { type: "string" } } } }],
    };
    const cases = [
      ['{"tool":"exec_command","args":{"cmd":"ls"}}', "call"],
      ['{"tool":"nope","args":{}}', "unknown-tool"],
      ["I do not have direct access to your local shell or filesystem.", "refusal"],
      ["Here is a summary of the project.", "prose"],
    ];
    for (const [reply, kind] of cases) {
      script.push(reply);
      const got = await runRequest(shim, "probe", request);
      assert.equal(got.kind, kind, `a reply of ${JSON.stringify(reply)} was classified ${got.kind}`);
    }
    assert.match(withPrompt(request, "other").input[0].content[0].text, /^other$/, "--prompt did not replace the last user message");
    const png = solidPng(4, [1, 2, 3]);
    assert.equal(png.subarray(1, 4).toString("ascii"), "PNG");
    assert.equal(png.readUInt32BE(16), 4, "the PNG header carries the wrong width");
  } finally {
    await shim.stop();
    upstream.close();
  }
  console.log("probe-codex-gateway: self-test passed");
}

async function main() {
  const opts = parseArgs(process.argv.slice(2));
  if (opts.selfTest) return selfTest();
  if (!opts.url || !opts.keyFile) throw new Error("--url and --key-file are required (or --self-test)");
  const key = (await readFile(opts.keyFile, "utf8")).trim();
  if (opts.image) return probeImages(opts.url, key, opts.model ?? "gemini-3.7-flash");
  if (!opts.request) throw new Error("--request <trace.json | responses-body.json> is required");
  const loaded = JSON.parse(await readFile(opts.request, "utf8"));
  let request = withPrompt(loaded.incoming ?? loaded, opts.prompt);
  if (opts.model) request = { ...request, model: opts.model };
  const shim = await startShim({ probe: { url: opts.url, flatten: true } }, opts.protocol);
  const tally = {};
  try {
    console.log(`probe: ${opts.runs} run(s), protocol ${opts.protocol}, model ${request.model}, request ${JSON.stringify(request).length} bytes, ${offeredNames(request.tools).size} tools`);
    for (let i = 1; i <= opts.runs; i++) {
      const r = await runRequest(shim, "probe", request, key);
      tally[r.kind] = (tally[r.kind] ?? 0) + 1;
      console.log(`  run ${i}: ${r.kind} in ${r.ms}ms ${r.detail ? `- ${r.detail}` : ""}`);
    }
  } finally {
    await shim.stop();
  }
  console.log(`probe: ${Object.entries(tally).map(([k, v]) => `${k} ${v}/${opts.runs}`).join(", ")}`);
}

main().catch((e) => { console.error(`probe-codex-gateway: ${e.message}`); process.exit(1); });
