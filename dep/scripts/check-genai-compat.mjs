// Contract check for dep/docker/bin/coder-genai-compat, driven over HTTP the
// way codex drives it: a stand-in upstream records what the shim sends, and every
// assertion is about bytes on the wire in one direction or the other.
//
// The two encodings matter as much as the rewrite. A streamed request must get
// SSE back, even though the shim buffers a tool-bearing turn upstream (streamed
// tool JSON arrives in fragments with no way to know it is a call until it
// completes): an OpenAI SDK client reads the body as SSE whatever its
// content-type, so a JSON object there is an empty turn. And a reply the shim
// cannot read must still produce a stream that ENDS.
import { strict as assert } from "node:assert";
import { spawn } from "node:child_process";
import { createServer } from "node:http";
import { existsSync } from "node:fs";
import { mkdir, mkdtemp, readdir, readFile, rm, writeFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import os from "node:os";
import path from "node:path";

const here = path.dirname(fileURLToPath(import.meta.url));
const shimPath = path.join(here, "..", "..", "dep", "docker", "bin", "coder-genai-compat");

let reply = () => ({ status: 200, type: "application/json", body: "{}" });
const seen = [];
const upstream = createServer((req, res) => {
  const chunks = [];
  req.on("data", (c) => chunks.push(c));
  req.on("end", () => {
    const bytes = Buffer.concat(chunks);
    const raw = bytes.toString("utf8");
    let body = null;
    try { body = JSON.parse(raw); } catch { /* not json */ }
    seen.push({ method: req.method, url: req.url, headers: req.headers, body, raw, bytes });
    const r = reply(body);
    res.writeHead(r.status, { "content-type": r.type });
    if (Array.isArray(r.chunks)) {
      for (const c of r.chunks) res.write(c);
      return res.end();
    }
    res.end(r.body);
  });
});
await new Promise((resolve) => upstream.listen(0, "127.0.0.1", resolve));
const upPort = upstream.address().port;

const tmp = await mkdtemp(path.join(os.tmpdir(), "genai-compat-"));
const routesDir = path.join(tmp, "genai-compat.d");
const traceDir = path.join(tmp, "trace");
await mkdir(routesDir);
const writeRoutes = (name, routes) => writeFile(path.join(routesDir, name), JSON.stringify(routes));
await writeRoutes("alpha.json", { genai: { url: `http://127.0.0.1:${upPort}/v1/`, flatten: true } });
await writeRoutes("other.json", {
  genai: { url: `http://127.0.0.1:${upPort}/lost/`, flatten: true },
  native: { url: `http://127.0.0.1:${upPort}/v3`, flatten: false },
  bare: { url: `http://127.0.0.1:${upPort}/v4` },
});
await writeFile(path.join(routesDir, "notes.txt"), "not a route file");

const shim = spawn(process.execPath, [shimPath], {
  env: { ...process.env, CODER_GENAI_COMPAT_PORT: "0", CODER_GENAI_COMPAT_ROUTES_DIR: routesDir, CODER_GENAI_COMPAT_TRACE_DIR: traceDir },
  stdio: ["ignore", "pipe", "pipe"],
});
let shimErr = "";
shim.stderr.on("data", (d) => (shimErr += d));
const port = await new Promise((resolve, reject) => {
  let out = "";
  const timer = setTimeout(() => reject(new Error(`the shim never said it was listening:\n${out}${shimErr}`)), 10_000);
  shim.stdout.on("data", (d) => {
    out += d;
    const m = out.match(/listening on 127\.0\.0\.1:(\d+)/);
    if (m) { clearTimeout(timer); resolve(Number(m[1])); }
  });
  shim.on("exit", (code) => reject(new Error(`the shim exited ${code} before listening:\n${out}${shimErr}`)));
});
const base = `http://127.0.0.1:${port}`;

function parseSSE(text) {
  const frames = [];
  for (const block of text.split("\n\n")) {
    const line = block.split("\n").find((l) => l.startsWith("data:"));
    if (!line) continue;
    const data = line.slice(5).trim();
    frames.push(data === "[DONE]" ? "[DONE]" : JSON.parse(data));
  }
  return frames;
}
const chat = (body, headers = {}) => fetch(`${base}/genai/chat/completions`, {
  method: "POST",
  headers: { "content-type": "application/json", authorization: "Bearer sk-test", ...headers },
  body: JSON.stringify(body),
});
const TOOLS = [{ type: "function", function: { name: "Read", description: "read a file", parameters: { type: "object" } } }];
const jsonReply = (content, extra = {}) => () => ({
  status: 200, type: "application/json",
  body: JSON.stringify({
    id: "c1", object: "chat.completion", created: 1, model: "m",
    choices: [{ index: 0, message: { role: "assistant", content }, finish_reason: "stop" }],
    ...extra,
  }),
});

try {
  // 1. Liveness, and a clear 404 for a slot with no route.
  assert.equal((await fetch(`${base}/healthz`)).status, 200, "/healthz does not answer - the launchers would keep restarting the shim");
  const lost = await fetch(`${base}/nope/chat/completions`, { method: "POST", body: "{}" });
  assert.equal(lost.status, 404, "an unrouted id was not refused");
  const lostMessage = (await lost.json()).error.message;
  assert.ok(lostMessage.includes("coder-render-codex"), `the 404 does not name coder-render-codex: ${lostMessage}`);
  assert.deepEqual([...lostMessage.matchAll(/coder-render-(\w+)/g)].map((m) => m[1]).sort(), ["codex"],
    `the 404 names a renderer other than the one this image has: ${lostMessage}`);

  // 2. The rewrite: history and system prompt collapse into ONE user turn and
  //    the tools field goes away, because this gateway reads neither. The
  //    route is the slot's upstream plus the path the caller asked for, with the
  //    caller's key forwarded.
  reply = jsonReply('```json\n{"tool":"Read","args":{"filepath":"a.txt"}}\n```');
  const res = await chat({
    model: "m",
    messages: [
      { role: "system", content: "sys" },
      { role: "user", content: "hello" },
      { role: "assistant", content: "hi", tool_calls: [{ id: "x", type: "function", function: { name: "Read", arguments: '{"filepath":"b.txt"}' } }] },
      { role: "tool", tool_call_id: "x", content: "B-CONTENT" },
    ],
    tools: TOOLS, tool_choice: "auto", stream: true, stream_options: { include_usage: true },
  });
  const sent = seen.at(-1);
  assert.equal(sent.url, "/v1/chat/completions", `the shim routed to ${sent.url}`);
  assert.equal(sent.headers.authorization, "Bearer sk-test", "the caller's Authorization header was not forwarded");
  assert.equal(sent.body.messages.length, 1, "the conversation was not collapsed into one message");
  assert.equal(sent.body.messages[0].role, "user", "the single message must be a user turn");
  for (const k of ["tools", "tool_choice", "stream_options"]) {
    assert.ok(!(k in sent.body), `${k} was still sent upstream`);
  }
  assert.equal(sent.body.stream, false, "streaming must be off upstream while tools are in play");
  for (const fragment of ["sys", "hello", "hi", '"tool":"Read"', "B-CONTENT", "read a file", "function router"]) {
    assert.ok(sent.body.messages[0].content.includes(fragment), `the flattened turn lost "${fragment}"`);
  }

  // 3. ...and the fenced JSON reply comes back as a streamed tool call.
  assert.equal(res.headers.get("content-type"), "text/event-stream",
    "a streamed request got a non-streamed body back - an OpenAI SDK parses it as SSE and sees an empty turn");
  const frames = parseSSE(await res.text());
  assert.equal(frames.at(-1), "[DONE]", "the event stream never terminated with [DONE]");
  for (const f of frames.slice(0, -1)) assert.ok(Array.isArray(f.choices), "every chunk needs a choices array");
  const call = frames.flatMap((f) => f?.choices?.[0]?.delta?.tool_calls ?? [])[0];
  assert.ok(call, "a JSON tool reply was not converted into a tool_calls delta");
  assert.equal(call.function.name, "Read");
  assert.equal(JSON.parse(call.function.arguments).filepath, "a.txt");
  assert.ok(call.id, "a client can drop a tool-call delta it cannot tie to an id");
  assert.equal(call.index, 0);
  assert.equal(frames.findLast((f) => f?.choices?.[0]?.finish_reason)?.choices[0].finish_reason, "tool_calls");

  // 4. Prose and usage survive the same re-encoding.
  reply = jsonReply("### Hello!\n\nWhat next?", { usage: { prompt_tokens: 15, completion_tokens: 11, total_tokens: 26 } });
  const prose = parseSSE(await (await chat({ model: "m", messages: [{ role: "user", content: "Hello" }], tools: TOOLS, stream: true })).text());
  assert.equal(prose.map((f) => f?.choices?.[0]?.delta?.content ?? "").join(""), "### Hello!\n\nWhat next?",
    "the prose reply did not survive re-encoding into SSE");
  assert.equal(prose.findLast((f) => f?.choices?.[0]?.finish_reason)?.choices[0].finish_reason, "stop");
  assert.equal(prose.find((f) => f?.usage)?.usage.total_tokens, 26, "usage was dropped");

  // 5. A caller that did NOT ask for a stream gets JSON.
  const plain = await chat({ model: "m", messages: [{ role: "user", content: "Hello" }], tools: TOOLS, stream: false });
  assert.match(plain.headers.get("content-type"), /application\/json/, "a non-streamed request got SSE back");
  assert.equal((await plain.json()).choices[0].message.content, "### Hello!\n\nWhat next?");

  // 6. A reply the shim cannot read must not become a way to hang: streamed,
  //    it still gets a terminated stream; non-streamed, the original body
  //    comes back byte for byte, because rewriting what failed to parse would
  //    only lose it.
  const junkBody = '{"error":{"message":"upstream exploded"}}';
  reply = () => ({ status: 200, type: "application/json", body: junkBody });
  const junk = parseSSE(await (await chat({ model: "m", messages: [{ role: "user", content: "x" }], tools: TOOLS, stream: true })).text());
  assert.equal(junk.at(-1), "[DONE]", "an unreadable payload produced a stream that never ends");
  assert.equal(junk.findLast((f) => f?.choices?.[0]?.finish_reason)?.choices[0].finish_reason, "stop");
  const junkPlain = await chat({ model: "m", messages: [{ role: "user", content: "x" }], tools: TOOLS, stream: false });
  assert.equal(await junkPlain.text(), junkBody, "a non-streamed reply the shim could not parse was replaced");

  // 7. Upstream errors pass through with their status, so the caller can report them.
  reply = () => ({ status: 403, type: "application/json", body: '{"error":"forbidden"}' });
  const denied = await chat({ model: "m", messages: [{ role: "user", content: "x" }], tools: TOOLS, stream: true });
  assert.equal(denied.status, 403, "an upstream 403 was not passed through");

  // 8. A tool-less streamed turn is flattened but stays a live stream.
  reply = () => ({
    status: 200, type: "text/event-stream",
    chunks: [
      `data: ${JSON.stringify({ id: "s", object: "chat.completion.chunk", created: 1, model: "m", choices: [{ index: 0, delta: { content: "par" }, finish_reason: null }] })}\n\n`,
      `data: ${JSON.stringify({ id: "s", object: "chat.completion.chunk", created: 1, model: "m", choices: [{ index: 0, delta: { content: "tial" }, finish_reason: "stop" }] })}\n\n`,
      "data: [DONE]\n\n",
    ],
  });
  const live = await chat({ model: "m", messages: [{ role: "system", content: "s" }, { role: "user", content: "u" }], stream: true });
  assert.equal(seen.at(-1).body.stream, true, "a tool-less stream was turned off upstream");
  assert.equal(seen.at(-1).body.messages.length, 1, "a tool-less turn was not flattened");
  const liveText = parseSSE(await live.text()).map((f) => f?.choices?.[0]?.delta?.content ?? "").join("");
  assert.equal(liveText, "partial", "a tool-less stream did not pass through");

  // 9. Non-chat requests pass through untouched, and a re-render needs no restart.
  reply = () => ({ status: 200, type: "application/json", body: '{"data":[{"id":"m"}]}' });
  const models = await fetch(`${base}/genai/models?x=1`, { headers: { authorization: "Bearer sk-test" } });
  assert.equal(seen.at(-1).url, "/v1/models?x=1", "a GET was not routed with its query");
  assert.equal((await models.json()).data[0].id, "m");
  await writeRoutes("alpha.json", { other: { url: `http://127.0.0.1:${upPort}/v2`, flatten: true } });
  await fetch(`${base}/other/models`);
  assert.equal(seen.at(-1).url, "/v2/models", "a rewritten route file was not picked up without a restart");
  await writeRoutes("codex.json", { added: { url: `http://127.0.0.1:${upPort}/v5` } });
  await fetch(`${base}/added/models`);
  assert.equal(seen.at(-1).url, "/v5/models", "a new route file was not picked up without a restart");

  // 10. Every *.json in the route directory is merged; the first file in name
  //     order wins a conflicting id, with one warning per merge however many
  //     requests follow it.
  const conflictLines = () => shimErr.split("\n").filter((l) => /other\.json/.test(l) && /alpha\.json/.test(l) && l.includes("'genai'"));
  await rm(path.join(routesDir, "codex.json"));
  const before = conflictLines().length;
  await writeRoutes("alpha.json", { genai: { url: `http://127.0.0.1:${upPort}/v1/`, flatten: true } });
  await fetch(`${base}/genai/models`);
  assert.equal(seen.at(-1).url, "/v1/models", "the first file in name order did not win the conflicting id");
  assert.equal(conflictLines().length - before, 1, `expected one warning for the conflicting id:\n${shimErr}`);
  for (let i = 0; i < 3; i++) await fetch(`${base}/genai/models`);
  assert.equal(conflictLines().length - before, 1, "the conflict warning repeated on requests that changed no file");
  await fetch(`${base}/notes/models`);
  assert.ok(!shimErr.includes("notes.txt"), "a non-json file in the route directory was read");

  // 11. Only flatten:true routes are rewritten. Any other route forwards the
  //     body byte for byte, tools and history included, and a missing flag
  //     means no flattening.
  // Indented on purpose: a parse and re-serialize would compact it.
  const sentBody = `${JSON.stringify({
    model: "m", stream: true,
    messages: [{ role: "system", content: "sys" }, { role: "user", content: "hello" }],
    tools: TOOLS, tool_choice: "auto",
  }, null, 2)}\n`;
  reply = () => ({ status: 200, type: "application/json", body: '{"native":true}' });
  for (const id of ["native", "bare"]) {
    const through = await fetch(`${base}/${id}/chat/completions`, {
      method: "POST", headers: { "content-type": "application/json", authorization: "Bearer sk-test" }, body: sentBody,
    });
    const got = seen.at(-1);
    assert.equal(got.url, id === "native" ? "/v3/chat/completions" : "/v4/chat/completions", `${id} was routed to ${got.url}`);
    assert.equal(got.raw, sentBody, `${id} is not a flatten route, but its request body was rewritten`);
    assert.equal(got.headers.authorization, "Bearer sk-test", `${id}: the caller's Authorization header was not forwarded`);
    assert.equal(await through.text(), '{"native":true}', `${id}: the upstream reply was altered`);
  }

  // 11b. The body of a plain route is bytes, not text: input that is not valid
  //      UTF-8 reaches the upstream unchanged.
  const binary = Buffer.concat([Buffer.from('{"m":"'), Buffer.from([0xff, 0xfe, 0xc3]), Buffer.from('"}')]);
  await fetch(`${base}/native/chat/completions`, { method: "POST", body: binary });
  assert.ok(seen.at(-1).bytes.equals(binary), "a plain route decoded its request body as UTF-8 and re-encoded it");

  // 12. A broken route file costs only its own routes, with a warning naming
  //     the file, and a deleted file stops routing.
  await writeFile(path.join(routesDir, "broken.json"), "{not json");
  await writeRoutes("partial.json", { nourl: { flatten: true }, kept: { url: `http://127.0.0.1:${upPort}/v6` } });
  await fetch(`${base}/kept/models`);
  assert.equal(seen.at(-1).url, "/v6/models", "an entry beside one with no url was not routed");
  await fetch(`${base}/genai/models`);
  assert.equal(seen.at(-1).url, "/v1/models", "a route file with bad JSON took the other files' routes with it");
  assert.equal((await fetch(`${base}/nourl/models`)).status, 404, "an entry with no url was routed");
  assert.ok(shimErr.split("\n").some((l) => l.includes("broken.json")), "bad JSON in broken.json was not reported");
  assert.ok(shimErr.split("\n").some((l) => l.includes("'nourl'") && l.includes("partial.json")),
    "the entry with no url was not reported");
  await rm(path.join(routesDir, "broken.json"));
  await rm(path.join(routesDir, "partial.json"));
  assert.equal((await fetch(`${base}/kept/models`)).status, 404, "a deleted route file kept routing");

  // 13. An id is looked up as an own key only: a name Object.prototype
  //     carries is an unrouted id, not a dead shim.
  for (const id of ["constructor", "__proto__", "toString"]) {
    const r = await fetch(`${base}/${id}/models`).catch((e) => e);
    assert.equal(r.status, 404, `/${id}/models was not refused as unrouted: ${r.cause?.code ?? r.message}`);
  }
  assert.equal((await fetch(`${base}/healthz`)).status, 200, "the shim died on an id named after an Object.prototype key");

  // 14. constructor is a valid slot name, so its route is served like any other.
  await writeRoutes("other.json", { constructor: { url: `http://127.0.0.1:${upPort}/v7` } });
  await fetch(`${base}/constructor/models`);
  assert.equal(seen.at(-1).url, "/v7/models", "a slot named constructor was not routed");

  // 15. A route directory that disappears is an empty route table, reported
  //     once, and routing resumes when it comes back.
  await rm(routesDir, { recursive: true });
  for (const id of ["constructor", "genai"]) {
    const r = await fetch(`${base}/${id}/models`).catch((e) => e);
    assert.equal(r.status, 404, `/${id}/models with no route directory was not refused: ${r.cause?.code ?? r.message}`);
  }
  const dirLines = shimErr.split("\n").filter((l) => l.includes(`cannot read ${routesDir}:`));
  assert.equal(dirLines.length, 1, `a missing route directory was not reported exactly once:\n${shimErr}`);
  await mkdir(routesDir);
  await writeRoutes("alpha.json", { back: { url: `http://127.0.0.1:${upPort}/v8` } });
  await fetch(`${base}/back/models`);
  assert.equal(seen.at(-1).url, "/v8/models", "routing did not resume once the route directory came back");

  // 16. A traced chat request (a chat path) is recorded like a Responses one.
  await mkdir(traceDir);
  reply = () => ({ status: 200, type: "application/json", body: '{"traced":true}' });
  const tracedBody = { model: "m", messages: [{ role: "user", content: "trace me" }] };
  await (await fetch(`${base}/back/chat/completions`, {
    method: "POST", headers: { "content-type": "application/json", authorization: "Bearer sk-test" }, body: JSON.stringify(tracedBody),
  })).text();
  let traced = null;
  for (const deadline = Date.now() + 5_000; !traced && Date.now() < deadline; await new Promise((r) => setTimeout(r, 50))) {
    const names = existsSync(traceDir) ? (await readdir(traceDir)).filter((n) => n.endsWith(".json")) : [];
    if (names.length) traced = await readFile(path.join(traceDir, names[0]), "utf8");
  }
  assert.ok(traced, "a chat request through a traced shim left no record");
  const tracedRecord = JSON.parse(traced);
  assert.equal(tracedRecord.caller, "chat");
  assert.equal(tracedRecord.route, "back");
  assert.equal(tracedRecord.protocol, "native");
  assert.deepEqual(tracedRecord.incoming, tracedBody);
  assert.deepEqual(tracedRecord.upstream[0].body, tracedBody);
  assert.equal(tracedRecord.upstream[0].reply, '{"traced":true}');
  assert.equal(tracedRecord.outcome.status, 200);
  assert.doesNotMatch(traced, /sk-test|authorization/i, "a trace record holds a header");
} catch (e) {
  if (shimErr) console.error(`shim stderr:\n${shimErr}`);
  throw e;
} finally {
  shim.kill();
  upstream.close();
  await rm(tmp, { recursive: true, force: true });
}

console.log("genai-compat: shim contract + rewrite verified");
