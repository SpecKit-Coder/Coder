// Contract check for the Responses route of dep/docker/bin/coder-genai-compat,
// driven over HTTP the way Codex drives it (wire_api = "responses"): a stand-in
// Chat Completions upstream records what the shim sends, and every assertion is
// about bytes on the wire in one direction or the other.
//
// The stand-in answers 404 on anything but chat/completions, like a Chat-only
// server, so a shim that forwards /responses untranslated fails loudly.
//
// Free-form (custom) tools: Chat has only function tools, so a `custom` tool
// goes upstream as a function with ONE string parameter, `input`, and a call to
// it comes back as a `custom_tool_call` whose `input` is that string raw. A call
// whose arguments are not {"input": "..."} falls back to the raw arguments.
import { strict as assert } from "node:assert";
import { spawn } from "node:child_process";
import { createServer } from "node:http";
import { existsSync } from "node:fs";
import { mkdir, mkdtemp, readdir, readFile, rm, stat, writeFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import os from "node:os";
import path from "node:path";

const here = path.dirname(fileURLToPath(import.meta.url));
const shimPath = path.join(here, "..", "..", "dep", "docker", "bin", "coder-genai-compat");

let reply = () => ({ status: 200, type: "application/json", body: "{}" });
const seen = [];
const upstream = createServer((req, res) => {
  let raw = "";
  req.on("data", (c) => (raw += c));
  req.on("end", async () => {
    let body = null;
    try { body = JSON.parse(raw); } catch { /* not json */ }
    seen.push({ method: req.method, url: req.url, headers: req.headers, body, raw });
    if (!req.url.endsWith("/chat/completions")) {
      res.writeHead(404, { "content-type": "application/json" });
      return res.end('{"error":{"message":"not found"}}');
    }
    const r = reply(body);
    res.writeHead(r.status, { "content-type": r.type, ...r.headers });
    if (r.run) return r.run(res);
    if (Array.isArray(r.chunks)) {
      for (const c of r.chunks) res.write(c);
      return res.end();
    }
    res.end(r.body);
  });
});
await new Promise((resolve) => upstream.listen(0, "127.0.0.1", resolve));
const upPort = upstream.address().port;

const tmp = await mkdtemp(path.join(os.tmpdir(), "genai-responses-"));
const routesDir = path.join(tmp, "genai-compat.d");
const traceDir = path.join(tmp, "trace");
await mkdir(routesDir);
await writeFile(path.join(routesDir, "codex.json"), JSON.stringify({
  plain: { url: `http://127.0.0.1:${upPort}/v1`, flatten: false },
  flat: { url: `http://127.0.0.1:${upPort}/g/v1/`, flatten: true },
  dead: { url: "http://127.0.0.1:1/v1", flatten: false },
}));

const shim = spawn(process.execPath, [shimPath], {
  env: {
    ...process.env, CODER_GENAI_COMPAT_PORT: "0", CODER_GENAI_COMPAT_ROUTES_DIR: routesDir,
    CODER_GENAI_COMPAT_TRACE_DIR: traceDir, CODER_GENAI_COMPAT_TRACE_KEEP: "3", CODER_GENAI_COMPAT_TEXT_PROTOCOL: "v1",
  },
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

// A second shim on the same routes, for a switch the first one was not started with.
async function spawnShim(extraEnv) {
  const env = { ...process.env, CODER_GENAI_COMPAT_PORT: "0", CODER_GENAI_COMPAT_ROUTES_DIR: routesDir, ...extraEnv };
  for (const [k, v] of Object.entries(env)) if (v === undefined) delete env[k];
  const child = spawn(process.execPath, [shimPath], {
    env,
    stdio: ["ignore", "pipe", "pipe"],
  });
  const handle = { child, err: "" };
  child.stderr.on("data", (d) => (handle.err += d));
  handle.port = await new Promise((resolve, reject) => {
    let out = "";
    const timer = setTimeout(() => reject(new Error(`the second shim never said it was listening:\n${out}${handle.err}`)), 10_000);
    child.stdout.on("data", (d) => {
      out += d;
      const m = out.match(/listening on 127\.0\.0\.1:(\d+)/);
      if (m) { clearTimeout(timer); resolve(Number(m[1])); }
    });
    child.on("exit", (code) => reject(new Error(`the second shim exited ${code} before listening:\n${out}${handle.err}`)));
  });
  return handle;
}

const post = (slot, body, headers = {}) => fetch(`${base}/${slot}/responses`, {
  method: "POST",
  headers: { "content-type": "application/json", authorization: "Bearer sk-test", ...headers },
  body: typeof body === "string" ? body : JSON.stringify(body),
});

function parseEvents(text) {
  const events = [];
  for (const block of text.split("\n\n")) {
    const lines = block.split("\n");
    const data = lines.find((l) => l.startsWith("data:"));
    if (!data) continue;
    events.push(JSON.parse(data.slice(5).trim()));
  }
  return events;
}
const types = (events) => events.map((e) => e.type);
const completed = (events) => events.findLast((e) => e.type === "response.completed")?.response;
const outputDone = (events) => events.filter((e) => e.type === "response.output_item.done").map((e) => e.item);

const chatJson = (message, extra = {}, finish = "stop") => () => ({
  status: 200, type: "application/json",
  body: JSON.stringify({
    id: "c1", object: "chat.completion", created: 1, model: "m",
    choices: [{ index: 0, message: { role: "assistant", ...message }, finish_reason: finish }],
    ...extra,
  }),
});
const toolCall = (name, args, id = "call_up") => ({
  content: null, tool_calls: [{ id, type: "function", function: { name, arguments: typeof args === "string" ? args : JSON.stringify(args) } }],
});
const sseChunk = (delta, finish = null, extra = {}) =>
  `data: ${JSON.stringify({ id: "s", object: "chat.completion.chunk", created: 1, model: "m", choices: [{ index: 0, delta, finish_reason: finish }], ...extra })}\n\n`;

const READ_FILE = {
  type: "function", name: "read_file", description: "read a file", strict: false,
  parameters: { type: "object", properties: { path: { type: "string" } }, required: ["path"] },
};
const APPLY_PATCH = {
  type: "custom", name: "apply_patch", description: "edit files with a patch",
  format: { type: "grammar", syntax: "lark", definition: "start: begin_patch" },
};
// The request as Codex sends it: every item type the translator must handle,
// plus the fields a Chat upstream must never see.
const codexRequest = () => ({
  model: "m", instructions: "You are Codex.", stream: false, store: false,
  tool_choice: "auto", parallel_tool_calls: true, include: ["reasoning.encrypted_content"],
  prompt_cache_key: "k", reasoning: { effort: "low" }, text: { verbosity: "low" },
  max_output_tokens: 256, temperature: 0.2,
  input: [
    { type: "message", role: "developer", content: [{ type: "input_text", text: "<permissions>" }] },
    { type: "message", role: "user", content: [{ type: "input_text", text: "read a.txt" }] },
    { type: "reasoning", id: "r1", summary: [], encrypted_content: "x" },
    { type: "message", role: "assistant", content: [{ type: "output_text", text: "On it." }] },
    { type: "function_call", call_id: "call_1", name: "read_file", arguments: '{"path":"a.txt"}' },
    { type: "function_call", call_id: "call_2", name: "read_file", arguments: '{"path":"b.txt"}' },
    { type: "function_call_output", call_id: "call_1", output: "A-CONTENT" },
    { type: "function_call_output", call_id: "call_2", output: [{ type: "input_text", text: "B-CONTENT" }] },
    { type: "custom_tool_call", call_id: "call_3", name: "apply_patch", input: "*** Begin Patch" },
    { type: "custom_tool_call_output", call_id: "call_3", output: "Done!" },
    { type: "message", role: "user", content: [
      { type: "input_text", text: "thanks" },
      { type: "input_image", image_url: "data:image/png;base64,AAAA" },
    ] },
  ],
  tools: [READ_FILE, APPLY_PATCH, { type: "web_search" }],
});

try {
  // 1. flatten:false: the Responses request reaches the Chat upstream as
  //    structured messages and tools, on chat/completions, with the key.
  reply = chatJson({ content: "ok" });
  const first = await post("plain", codexRequest());
  const sent = seen.at(-1);
  assert.equal(first.status, 200, `a /responses request on a Chat-only upstream answered ${first.status}: ${await first.clone().text()}`);
  assert.equal(sent.url, "/v1/chat/completions", `the shim routed to ${sent.url}`);
  assert.equal(sent.headers.authorization, "Bearer sk-test", "the caller's Authorization header was not forwarded");
  assert.deepEqual(sent.body.messages, [
    { role: "system", content: "You are Codex." },
    { role: "system", content: "<permissions>" },
    { role: "user", content: "read a.txt" },
    { role: "assistant", content: "On it.", tool_calls: [
      { id: "call_1", type: "function", function: { name: "read_file", arguments: '{"path":"a.txt"}' } },
      { id: "call_2", type: "function", function: { name: "read_file", arguments: '{"path":"b.txt"}' } },
    ] },
    { role: "tool", tool_call_id: "call_1", content: "A-CONTENT" },
    { role: "tool", tool_call_id: "call_2", content: "B-CONTENT" },
    { role: "assistant", content: null, tool_calls: [
      { id: "call_3", type: "function", function: { name: "apply_patch", arguments: '{"input":"*** Begin Patch"}' } },
    ] },
    { role: "tool", tool_call_id: "call_3", content: "Done!" },
    { role: "user", content: [
      { type: "text", text: "thanks" },
      { type: "image_url", image_url: { url: "data:image/png;base64,AAAA" } },
    ] },
  ], "the Responses input items were not mapped to Chat messages");

  assert.equal(sent.body.tools.length, 2, "tools: function and custom must map, a hosted tool Chat cannot run must not");
  assert.deepEqual(sent.body.tools[0], {
    type: "function",
    function: { name: "read_file", description: "read a file", parameters: READ_FILE.parameters },
  }, "a function tool was not mapped to the Chat tool shape");
  const patch = sent.body.tools[1].function;
  assert.equal(sent.body.tools[1].type, "function", "a custom tool must go upstream as a function tool");
  assert.equal(patch.name, "apply_patch");
  assert.ok(patch.description.includes("edit files with a patch"), "the custom tool lost its description");
  assert.ok(patch.description.includes("start: begin_patch"), "the custom tool's grammar was not offered to the model");
  assert.deepEqual(patch.parameters.required, ["input"]);
  assert.equal(patch.parameters.properties.input.type, "string", "a custom tool takes one string parameter");

  assert.equal(sent.body.model, "m");
  assert.equal(sent.body.stream, false);
  assert.equal(sent.body.tool_choice, "auto");
  assert.equal(sent.body.parallel_tool_calls, true);
  assert.equal(sent.body.max_tokens, 256);
  assert.equal(sent.body.temperature, 0.2);
  for (const k of ["input", "instructions", "store", "include", "prompt_cache_key", "reasoning", "text", "max_output_tokens"]) {
    assert.ok(!(k in sent.body), `the Responses-only field ${k} reached a Chat upstream`);
  }

  // 2. Smaller shapes: a plain string input, a forced tool, no tools at all.
  await post("plain", { model: "m", input: "hello", tool_choice: { type: "function", name: "read_file" }, tools: [READ_FILE] });
  assert.deepEqual(seen.at(-1).body.messages, [{ role: "user", content: "hello" }]);
  assert.deepEqual(seen.at(-1).body.tool_choice, { type: "function", function: { name: "read_file" } });
  await post("plain", { model: "m", input: [{ role: "user", content: "no type field" }] });
  assert.deepEqual(seen.at(-1).body.messages, [{ role: "user", content: "no type field" }], "an input item without a type was dropped");
  assert.ok(!("tools" in seen.at(-1).body), "a tool-less turn sent a tools field");
  await post("plain", { model: "m", input: [
    { type: "message", role: "assistant", content: [] },
    { type: "message", role: "user", content: [{ type: "input_text", text: "u" }] },
  ] });
  assert.deepEqual(seen.at(-1).body.messages, [{ role: "user", content: "u" }], "an empty assistant message was sent upstream");

  // 3. flatten:true: the same request is ONE user turn with the tools as text.
  reply = chatJson({ content: "plain words" });
  const flat = await post("flat", codexRequest());
  const flatSent = seen.at(-1);
  assert.equal(flatSent.url, "/g/v1/chat/completions", `the flatten route went to ${flatSent.url}`);
  assert.equal(flatSent.body.messages.length, 1, "the history was not collapsed into one message");
  assert.equal(flatSent.body.messages[0].role, "user");
  for (const k of ["tools", "tool_choice", "parallel_tool_calls", "input", "instructions"]) {
    assert.ok(!(k in flatSent.body), `${k} was still sent to the flatten upstream`);
  }
  for (const fragment of [
    "You are Codex.", "<permissions>", "read a.txt", "A-CONTENT", "B-CONTENT", "Done!",
    '[you called] {"tool":"apply_patch","args":{"input":"*** Begin Patch"}}',
    "read_file", "apply_patch", "function router",
  ]) {
    assert.ok(flatSent.body.messages[0].content.includes(fragment), `the flattened turn lost "${fragment}"`);
  }
  assert.equal((await flat.json()).output[0].content[0].text, "plain words");

  // 4. ...and a router reply comes back as a tool call: function_call for a
  //    function tool, custom_tool_call for a custom one.
  reply = chatJson({ content: '```json\n{"tool":"read_file","args":{"path":"z.txt"}}\n```' });
  const routed = await (await post("flat", codexRequest())).json();
  assert.equal(routed.output.length, 1);
  assert.equal(routed.output[0].type, "function_call");
  assert.equal(routed.output[0].name, "read_file");
  assert.deepEqual(JSON.parse(routed.output[0].arguments), { path: "z.txt" });
  assert.ok(routed.output[0].call_id, "a router call needs a call_id to be answered");

  const patchText = "*** Begin Patch\n*** Add File: x\n+hi\n*** End Patch";
  reply = chatJson({ content: JSON.stringify({ tool: "apply_patch", args: "raw patch text" }) });
  assert.equal((await (await post("flat", codexRequest())).json()).output[0].input, "raw patch text",
    "a router that passed a bare string as args must still give the tool that string");
  reply = chatJson({ content: JSON.stringify({ tool: "apply_patch", args: { input: patchText } }) });
  const routedPatch = (await (await post("flat", codexRequest())).json()).output[0];
  assert.equal(routedPatch.type, "custom_tool_call", "a router call to a custom tool must come back as custom_tool_call");
  assert.equal(routedPatch.input, patchText, "the custom tool input was not passed back raw");
  assert.equal(routedPatch.name, "apply_patch");

  // 5. Non-streamed replies on a native-tool route.
  reply = chatJson(toolCall("read_file", { path: "a.txt" }), {}, "tool_calls");
  const fn = await (await post("plain", codexRequest())).json();
  assert.equal(fn.object, "response");
  assert.equal(fn.status, "completed");
  assert.equal(fn.model, "m");
  assert.match(fn.id, /^resp_/);
  assert.equal(fn.output.length, 1);
  assert.equal(fn.output[0].type, "function_call");
  assert.equal(fn.output[0].call_id, "call_up", "the upstream tool call id was not kept as call_id");
  assert.equal(fn.output[0].name, "read_file");
  assert.equal(fn.output[0].arguments, '{"path":"a.txt"}');

  reply = chatJson(toolCall("apply_patch", { input: patchText }), {}, "tool_calls");
  const custom = (await (await post("plain", codexRequest())).json()).output[0];
  assert.equal(custom.type, "custom_tool_call", "a call to a custom tool must come back as custom_tool_call");
  assert.equal(custom.input, patchText);
  assert.equal(custom.call_id, "call_up");

  reply = chatJson(toolCall("apply_patch", '{"patch":"x"}'), {}, "tool_calls");
  assert.equal((await (await post("plain", codexRequest())).json()).output[0].input, '{"patch":"x"}',
    "arguments without an input field must fall back to the raw arguments");
  reply = chatJson(toolCall("apply_patch", "*** Begin Patch"), {}, "tool_calls");
  assert.equal((await (await post("plain", codexRequest())).json()).output[0].input, "*** Begin Patch",
    "arguments that are not JSON must fall back to the raw text");

  reply = chatJson({ content: "### Hello!" });
  const text = await (await post("plain", codexRequest())).json();
  assert.equal(text.output[0].type, "message");
  assert.equal(text.output[0].role, "assistant");
  assert.deepEqual(text.output[0].content, [{ type: "output_text", text: "### Hello!", annotations: [] }]);

  // 6. Tool names are data: a function named after an Object.prototype key is
  //    still a function, and a custom tool of that name still a custom tool.
  for (const name of ["constructor", "toString", "__proto__", "hasOwnProperty"]) {
    reply = chatJson(toolCall(name, { a: 1 }), {}, "tool_calls");
    const asFunction = (await (await post("plain", { model: "m", input: "x", tools: [{ type: "function", name: "other", parameters: {} }] })).json()).output[0];
    assert.equal(asFunction.type, "function_call", `a call to '${name}' was treated as a custom tool`);
    assert.equal(asFunction.name, name);
    const asCustom = (await (await post("plain", { model: "m", input: "x", tools: [{ type: "custom", name }] })).json()).output[0];
    assert.equal(asCustom.type, "custom_tool_call", `a custom tool named '${name}' was not recognised`);
  }

  // 7. SSE for a request with stream:true, upstream answering JSON: the whole
  //    event vocabulary Codex reads, in order.
  reply = chatJson({ content: "Hello!" }, { usage: { prompt_tokens: 15, completion_tokens: 11, total_tokens: 26 } });
  const sse = await post("plain", { ...codexRequest(), stream: true });
  assert.match(sse.headers.get("content-type"), /text\/event-stream/, "a streamed request did not get an event stream");
  const textEvents = parseEvents(await sse.text());
  assert.deepEqual(types(textEvents), [
    "response.created",
    "response.output_item.added",
    "response.content_part.added",
    "response.output_text.delta",
    "response.output_text.done",
    "response.content_part.done",
    "response.output_item.done",
    "response.completed",
  ], "the text turn's event sequence is wrong");
  assert.equal(textEvents[3].delta, "Hello!");
  assert.equal(textEvents[4].text, "Hello!");
  assert.equal(textEvents[1].item.type, "message");
  assert.equal(textEvents[1].item.id, textEvents[3].item_id, "item_id does not tie the delta to its item");
  assert.deepEqual(textEvents.map((e) => e.sequence_number), textEvents.map((_, i) => i), "sequence_number must count up from 0");
  assert.equal(completed(textEvents).output[0].content[0].text, "Hello!", "response.completed must carry the output");

  reply = chatJson(toolCall("read_file", { path: "a.txt" }), {}, "tool_calls");
  const fnEvents = parseEvents(await (await post("plain", { ...codexRequest(), stream: true })).text());
  assert.deepEqual(types(fnEvents), [
    "response.created",
    "response.output_item.added",
    "response.function_call_arguments.delta",
    "response.function_call_arguments.done",
    "response.output_item.done",
    "response.completed",
  ], "the function call's event sequence is wrong");
  assert.equal(fnEvents[1].item.type, "function_call");
  assert.equal(fnEvents[1].item.call_id, "call_up");
  assert.equal(fnEvents[1].item.name, "read_file");
  assert.equal(fnEvents[3].arguments, '{"path":"a.txt"}');
  assert.deepEqual(outputDone(fnEvents)[0], { ...fnEvents[1].item, arguments: '{"path":"a.txt"}', status: "completed" });

  reply = chatJson(toolCall("apply_patch", { input: patchText }), {}, "tool_calls");
  const customEvents = parseEvents(await (await post("plain", { ...codexRequest(), stream: true })).text());
  assert.deepEqual(types(customEvents), [
    "response.created",
    "response.output_item.added",
    "response.custom_tool_call_input.delta",
    "response.custom_tool_call_input.done",
    "response.output_item.done",
    "response.completed",
  ], "the custom tool call's event sequence is wrong");
  assert.equal(outputDone(customEvents)[0].type, "custom_tool_call");
  assert.equal(outputDone(customEvents)[0].input, patchText);

  // 7b. A flatten route buffers a tool-bearing turn upstream, and Codex still
  //     gets the event stream it asked for.
  reply = chatJson({ content: '{"tool":"read_file","args":{"path":"q"}}' });
  const flatSse = parseEvents(await (await post("flat", { ...codexRequest(), stream: true })).text());
  assert.equal(seen.at(-1).body.stream, false, "a tool-bearing flatten turn must be buffered upstream");
  assert.equal(outputDone(flatSse)[0].type, "function_call");
  assert.equal(types(flatSse).at(-1), "response.completed");

  // 8. A Chat SSE upstream is translated LIVE: the first text delta reaches the
  //    client while the upstream is still holding the rest back.
  let release;
  const gate = new Promise((resolve) => { release = resolve; });
  reply = () => ({
    status: 200, type: "text/event-stream",
    run: async (res) => {
      res.write(sseChunk({ role: "assistant", content: "par" }));
      await gate;
      res.write(sseChunk({ content: "tial" }));
      res.write(sseChunk({ tool_calls: [{ index: 0, id: "call_a", type: "function", function: { name: "read_file", arguments: "" } }] }));
      res.write(sseChunk({ tool_calls: [{ index: 0, function: { arguments: '{"path":' } }] }));
      res.write(sseChunk({ tool_calls: [{ index: 0, function: { arguments: '"a.txt"}' } }] }));
      res.write(sseChunk({}, "tool_calls"));
      res.write(`data: ${JSON.stringify({ id: "s", object: "chat.completion.chunk", created: 1, model: "m", choices: [], usage: { prompt_tokens: 7, completion_tokens: 5, total_tokens: 12, prompt_tokens_details: { cached_tokens: 3 }, completion_tokens_details: { reasoning_tokens: 2 } } })}\n\n`);
      res.end("data: [DONE]\n\n");
    },
  });
  const live = await post("plain", { ...codexRequest(), stream: true });
  assert.equal(seen.at(-1).body.stream, true, "a streamed request was not streamed upstream");
  assert.deepEqual(seen.at(-1).body.stream_options, { include_usage: true }, "usage was not requested from a streaming upstream");
  const reader = live.body.getReader();
  const decoder = new TextDecoder();
  let liveText = "";
  const deadline = Date.now() + 8_000;
  while (!liveText.includes("response.output_text.delta")) {
    if (Date.now() > deadline) assert.fail(`no text delta arrived while the upstream was still open - the shim buffers the stream:\n${liveText}`);
    const { value, done } = await Promise.race([
      reader.read(),
      new Promise((resolve) => setTimeout(() => resolve({ timeout: true }), 3_000).unref()),
    ]);
    if (done) break;
    if (value) liveText += decoder.decode(value, { stream: true });
    else assert.fail(`nothing arrived within 3s of the first upstream chunk - the shim buffers the stream:\n${liveText}`);
  }
  release();
  for (let r = await reader.read(); !r.done; r = await reader.read()) liveText += decoder.decode(r.value, { stream: true });
  const liveEvents = parseEvents(liveText);
  assert.deepEqual(types(liveEvents), [
    "response.created",
    "response.output_item.added",
    "response.content_part.added",
    "response.output_text.delta",
    "response.output_text.delta",
    "response.output_text.done",
    "response.content_part.done",
    "response.output_item.done",
    "response.output_item.added",
    "response.function_call_arguments.delta",
    "response.function_call_arguments.delta",
    "response.function_call_arguments.done",
    "response.output_item.done",
    "response.completed",
  ], "the translated stream's event sequence is wrong");
  assert.equal(liveEvents[5].text, "partial");
  assert.equal(liveEvents[8].output_index, 1, "the tool call must be the second output item");
  assert.equal(liveEvents[8].item.call_id, "call_a");
  assert.equal(liveEvents[11].arguments, '{"path":"a.txt"}', "streamed argument fragments were not joined");
  const done = completed(liveEvents);
  assert.deepEqual(done.output.map((o) => o.type), ["message", "function_call"]);
  assert.deepEqual(done.usage, {
    input_tokens: 7, output_tokens: 5, total_tokens: 12,
    input_tokens_details: { cached_tokens: 3 }, output_tokens_details: { reasoning_tokens: 2 },
  }, "streamed usage was not mapped");

  // 8b. A streamed custom tool call is held until its arguments are whole,
  //     then comes out as one raw input.
  reply = () => ({
    status: 200, type: "text/event-stream",
    chunks: [
      sseChunk({ tool_calls: [{ index: 0, id: "call_p", type: "function", function: { name: "apply_patch", arguments: '{"inp' } }] }),
      sseChunk({ tool_calls: [{ index: 0, function: { arguments: '', } }] }),
      sseChunk({ tool_calls: [{ index: 0, function: { arguments: `ut":${JSON.stringify(patchText).slice(0, 20)}` } }] }),
      sseChunk({ tool_calls: [{ index: 0, function: { arguments: `${JSON.stringify(patchText).slice(20)}}` } }] }, "tool_calls"),
      "data: [DONE]\n\n",
    ],
  });
  const patchEvents = parseEvents(await (await post("plain", { ...codexRequest(), stream: true })).text());
  const patchItem = outputDone(patchEvents)[0];
  assert.equal(patchItem.type, "custom_tool_call");
  assert.equal(patchItem.input, patchText, "a custom tool call split across chunks was not joined into one input");
  assert.equal(patchItem.call_id, "call_p");

  // 8c. Two parallel streamed calls, and a server that sends a whole call in
  //     one chunk with no id (Ollama does).
  reply = () => ({
    status: 200, type: "text/event-stream",
    chunks: [
      sseChunk({ tool_calls: [
        { index: 0, id: "call_x", type: "function", function: { name: "read_file", arguments: '{"path":"x"}' } },
        { index: 1, function: { name: "read_file", arguments: '{"path":"y"}' } },
      ] }, "tool_calls"),
      "data: [DONE]\n\n",
    ],
  });
  const parallel = outputDone(parseEvents(await (await post("plain", { ...codexRequest(), stream: true })).text()));
  assert.deepEqual(parallel.map((i) => i.arguments), ['{"path":"x"}', '{"path":"y"}']);
  assert.equal(parallel[0].call_id, "call_x");
  assert.ok(parallel[1].call_id && parallel[1].call_id !== "call_x", "a call without an id needs a generated one");

  // 8d. Ids and indexes come from the upstream, so they are data: one named
  //     after an Object.prototype key must not collide with anything.
  reply = () => ({
    status: 200, type: "text/event-stream",
    chunks: [
      sseChunk({ tool_calls: [{ index: "constructor", type: "function", function: { name: "read_file", arguments: '{"path":"c"}' } }] }),
      sseChunk({ tool_calls: [{ index: "__proto__", id: "call_d", type: "function", function: { name: "read_file", arguments: '{"path":"d"}' } }] }, "tool_calls"),
      "data: [DONE]\n\n",
    ],
  });
  const hostile = outputDone(parseEvents(await (await post("plain", { ...codexRequest(), stream: true })).text()));
  assert.deepEqual(hostile.map((i) => i.arguments), ['{"path":"c"}', '{"path":"d"}'], "an index named after an Object.prototype key broke the call table");

  // 9. A reply the shim cannot read still ENDS the turn with response.completed,
  //    and never leaves an item half-open.
  reply = () => ({ status: 200, type: "application/json", body: '{"weird":true}' });
  const junkEvents = parseEvents(await (await post("plain", { ...codexRequest(), stream: true })).text());
  assert.equal(types(junkEvents).at(-1), "response.completed", "an unreadable payload left the stream open");
  assert.deepEqual(completed(junkEvents).output, []);
  const junkJson = await (await post("plain", { ...codexRequest(), stream: false })).json();
  assert.equal(junkJson.status, "completed");
  assert.deepEqual(junkJson.output, []);

  reply = () => ({ status: 200, type: "application/json", body: "this is not json" });
  assert.equal(types(parseEvents(await (await post("plain", { ...codexRequest(), stream: true })).text())).at(-1), "response.completed");

  // An upstream stream that ends mid-text, with junk frames in it, closes the
  // open item and fails: Codex takes a completed turn as final.
  reply = () => ({
    status: 200, type: "text/event-stream",
    chunks: [": keep-alive\n\n", "data: {broken\n\n", sseChunk({ content: "half" })],
  });
  const cut = parseEvents(await (await post("plain", { ...codexRequest(), stream: true })).text());
  assert.equal(types(cut).at(-1), "response.failed", "a truncated upstream stream did not end with response.failed");
  assert.equal(outputDone(cut)[0].content[0].text, "half", "the text received before the cut was dropped");

  // 10. Usage: JSON upstream, both encodings.
  const usage = { prompt_tokens: 15, completion_tokens: 11, total_tokens: 26 };
  reply = chatJson({ content: "hi" }, { usage });
  const usageJson = (await (await post("plain", { ...codexRequest(), stream: false })).json()).usage;
  assert.deepEqual([usageJson.input_tokens, usageJson.output_tokens, usageJson.total_tokens], [15, 11, 26],
    "usage was not mapped in the JSON reply");
  const usageSse = completed(parseEvents(await (await post("plain", { ...codexRequest(), stream: true })).text())).usage;
  assert.deepEqual([usageSse.input_tokens, usageSse.output_tokens, usageSse.total_tokens], [15, 11, 26],
    "usage was not carried by response.completed");
  reply = chatJson({ content: "hi" }, { usage: { prompt_tokens: 4, completion_tokens: 6 } });
  assert.equal((await (await post("plain", { ...codexRequest(), stream: false })).json()).usage.total_tokens, 10,
    "a missing total_tokens must be the sum");
  reply = chatJson({ content: "hi" });
  assert.ok(!("usage" in await (await post("plain", { ...codexRequest(), stream: false })).json()),
    "usage was invented for an upstream that sent none");

  // 11. Upstream errors keep their status and become a Responses error object.
  for (const stream of [false, true]) {
    reply = () => ({ status: 429, type: "application/json", body: JSON.stringify({ error: { message: "slow down", type: "rate_limit_error", code: "rate_limit_exceeded" } }) });
    const limited = await post("plain", { ...codexRequest(), stream });
    assert.equal(limited.status, 429, `an upstream 429 was not passed through (stream ${stream})`);
    const e = (await limited.json()).error;
    assert.equal(e.message, "slow down");
    assert.equal(e.type, "rate_limit_error");
    assert.equal(e.code, "rate_limit_exceeded");
  }
  reply = () => ({ status: 502, type: "text/plain", body: "bad gateway from the edge" });
  const edge = await post("plain", codexRequest());
  assert.equal(edge.status, 502);
  assert.ok((await edge.json()).error.message.includes("bad gateway from the edge"), "a non-JSON upstream error lost its text");
  reply = () => ({ status: 429, type: "application/json", body: "{}", headers: { "retry-after": "7" } });
  assert.equal((await post("plain", codexRequest())).headers.get("retry-after"), "7", "Retry-After was dropped from an upstream 429");
  reply = () => ({ status: 401, type: "application/json", body: '{"detail":"no key"}' });
  const nokey = await post("flat", codexRequest());
  assert.equal(nokey.status, 401, "an error from a flatten route lost its status");
  assert.ok((await nokey.json()).error.message, "an upstream error without an error object produced no message");

  // 11b. A stream that fails midway ends with response.failed carrying the error.
  reply = () => ({
    status: 200, type: "text/event-stream",
    chunks: [sseChunk({ content: "x" }), `data: ${JSON.stringify({ error: { message: "overloaded", code: "server_error" } })}\n\n`],
  });
  const failedEvents = parseEvents(await (await post("plain", { ...codexRequest(), stream: true })).text());
  const failure = failedEvents.at(-1);
  assert.equal(failure.type, "response.failed", "a mid-stream upstream error did not become response.failed");
  assert.equal(failure.response.error.message, "overloaded");

  // 12. Failures on the way in: a body that is not JSON, an unreachable
  //     upstream, and the key never appearing in a log.
  const badBody = await post("plain", "{nope");
  assert.equal(badBody.status, 400);
  assert.ok((await badBody.json()).error.message, "a malformed request body got no error message");
  const down = await post("dead", codexRequest());
  assert.equal(down.status, 502, "an unreachable upstream was not a 502");
  assert.ok((await down.json()).error.message);
  assert.ok(!shimErr.includes("sk-test"), "the shim logged a key");

  // 13. Only the POST /responses route is translated. A GET on the same path
  //     is forwarded as it is, and every other path stays a plain forward.
  await fetch(`${base}/plain/models`);
  assert.equal(seen.at(-1).url, "/v1/models", "a non-responses path was not forwarded plainly");

  // Each case below runs on its own, so one failure does not hide the next.
  const failures = [];
  const check = async (name, fn) => {
    try { await fn(); } catch (e) { failures.push(`${name}: ${e.message}`); }
  };
  const within = (promise, ms, what) => Promise.race([promise, new Promise((_, reject) => {
    setTimeout(() => reject(new Error(`${what} within ${ms}ms`)), ms).unref();
  })]);
  const eventReader = (response) => {
    const reader = response.body.getReader();
    const decoder = new TextDecoder();
    let text = "";
    const next = () => within(reader.read(), 5_000, "the shim sent nothing more");
    return {
      async until(needle) {
        while (!text.includes(needle)) {
          const { value, done } = await next();
          if (done) throw new Error(`the stream ended before "${needle}":\n${text}`);
          text += decoder.decode(value, { stream: true });
        }
      },
      async rest() {
        for (let r = await next(); !r.done; r = await next()) text += decoder.decode(r.value, { stream: true });
        return parseEvents(text);
      },
    };
  };
  const streamed = async (slot = "plain") =>
    parseEvents(await (await post(slot, { ...codexRequest(), stream: true })).text());

  await check("a stream cut off before finish_reason and [DONE] is a failed turn", async () => {
    reply = () => ({ status: 200, type: "text/event-stream", chunks: [sseChunk({ role: "assistant", content: "half an answ" })] });
    const events = await streamed();
    assert.equal(types(events).at(-1), "response.failed",
      "a truncated upstream stream was reported as response.completed, so Codex takes half an answer as final and never retries");
  });

  await check("a stream that sent finish_reason but no [DONE] is a completed turn", async () => {
    reply = () => ({ status: 200, type: "text/event-stream", chunks: [sseChunk({ role: "assistant", content: "whole" }), sseChunk({}, "stop")] });
    const events = await streamed();
    assert.equal(types(events).at(-1), "response.completed");
    assert.equal(outputDone(events)[0]?.content[0].text, "whole");
  });

  await check("an upstream connection reset mid-stream ends in response.failed", async () => {
    reply = () => ({
      status: 200, type: "text/event-stream",
      run: (res) => res.write(sseChunk({ role: "assistant", content: "par" }), () => res.socket.destroy()),
    });
    const events = await streamed();
    assert.equal(types(events).at(-1), "response.failed", "a reset upstream did not fail the turn");
    assert.ok(events.at(-1).response.error?.message, "response.failed carried no error message");
  });

  await check("a client that goes away closes the upstream request", async () => {
    let upstreamClosed;
    const closed = new Promise((resolve) => { upstreamClosed = resolve; });
    reply = () => ({
      status: 200, type: "text/event-stream",
      run: (res) => { res.on("close", upstreamClosed); res.write(sseChunk({ role: "assistant", content: "streaming" })); },
    });
    const abort = new AbortController();
    const live = await fetch(`${base}/plain/responses`, {
      method: "POST", headers: { "content-type": "application/json" },
      body: JSON.stringify({ ...codexRequest(), stream: true }), signal: abort.signal,
    });
    await eventReader(live).until("response.output_text.delta");
    abort.abort();
    await within(closed, 5_000, "the upstream request was still open after the client went away");
  });

  await check("frames and characters cut across upstream reads are joined", async () => {
    let release;
    const gate = new Promise((resolve) => { release = resolve; });
    const second = Buffer.from(sseChunk({ content: "é✓ done" }));
    const cut = second.indexOf(Buffer.from("✓")) + 1;
    reply = () => ({
      status: 200, type: "text/event-stream",
      run: async (res) => {
        res.write(Buffer.concat([Buffer.from(sseChunk({ role: "assistant", content: "start " })), second.subarray(0, cut)]));
        await gate;
        res.end(Buffer.concat([second.subarray(cut), Buffer.from(sseChunk({}, "stop") + "data: [DONE]\n\n")]));
      },
    });
    const stream = eventReader(await post("plain", { ...codexRequest(), stream: true }));
    await stream.until("response.output_text.delta");
    release();
    const events = await stream.rest();
    assert.equal(outputDone(events)[0]?.content[0].text, "start é✓ done", "a frame or a UTF-8 character split across reads was mangled");
  });

  await check("an upstream that ends SSE lines with CRLF is read", async () => {
    const crlf = (s) => s.replace(/\n/g, "\r\n");
    reply = () => ({
      status: 200, type: "text/event-stream",
      chunks: [crlf(sseChunk({ role: "assistant", content: "crlf ok" })), crlf(sseChunk({}, "stop")), "data: [DONE]\r\n\r\n"],
    });
    assert.equal(outputDone(await streamed())[0]?.content[0].text, "crlf ok");
  });

  await check("parallel tool-call deltas interleaved by index stay with their call", async () => {
    reply = () => ({
      status: 200, type: "text/event-stream",
      chunks: [
        sseChunk({ tool_calls: [{ index: 0, id: "call_0", type: "function", function: { name: "read_file", arguments: '{"path":' } }] }),
        sseChunk({ tool_calls: [{ index: 1, id: "call_1", type: "function", function: { name: "read_file", arguments: '{"path":' } }] }),
        sseChunk({ tool_calls: [{ index: 0, function: { arguments: '"zero"}' } }] }),
        sseChunk({ tool_calls: [{ index: 1, function: { arguments: '"one"}' } }] }, "tool_calls"),
        "data: [DONE]\n\n",
      ],
    });
    assert.deepEqual(outputDone(await streamed()).map((i) => [i.call_id, i.arguments]),
      [["call_0", '{"path":"zero"}'], ["call_1", '{"path":"one"}']]);
  });

  await check("[DONE] ends the turn while the upstream still holds the connection open", async () => {
    reply = () => ({
      status: 200, type: "text/event-stream",
      run: (res) => res.write(sseChunk({ role: "assistant", content: "done early" }) + "data: [DONE]\n\n"),
    });
    const events = await eventReader(await post("plain", { ...codexRequest(), stream: true })).rest();
    assert.equal(types(events).at(-1), "response.completed");
  });

  await check("only POST is translated: GET .../responses is forwarded as it is", async () => {
    const before = seen.length;
    await fetch(`${base}/plain/responses`);
    assert.equal(seen.length, before + 1, "a GET on /responses never reached the upstream");
    assert.equal(seen.at(-1).method, "GET");
    assert.equal(seen.at(-1).url, "/v1/responses");
  });

  await check("a non-streamed request answered with an event stream is one response object", async () => {
    reply = () => ({
      status: 200, type: "text/event-stream",
      chunks: [sseChunk({ role: "assistant", content: "as " }), sseChunk({ content: "stream" }, "stop"), "data: [DONE]\n\n"],
    });
    const res = await post("plain", { ...codexRequest(), stream: false });
    assert.match(res.headers.get("content-type"), /application\/json/);
    const body = await res.json();
    assert.equal(body.status, "completed");
    assert.equal(body.output[0]?.content[0].text, "as stream");
  });

  await check("a non-streamed failed response carries the upstream error", async () => {
    reply = () => ({ status: 200, type: "application/json", body: JSON.stringify({ error: { message: "quota gone", code: "insufficient_quota" } }) });
    const body = await (await post("plain", { ...codexRequest(), stream: false })).json();
    assert.equal(body.status, "failed");
    assert.equal(body.error?.message, "quota gone", "a failed response object said error: null");
  });

  for (const [finish, reason] of [["length", "max_output_tokens"], ["content_filter", "content_filter"]]) {
    await check(`finish_reason ${finish} is an incomplete turn with reason ${reason}`, async () => {
      reply = () => ({
        status: 200, type: "text/event-stream",
        chunks: [sseChunk({ role: "assistant", content: "cut sho" }), sseChunk({}, finish), "data: [DONE]\n\n"],
      });
      const events = await streamed();
      const last = events.at(-1);
      assert.equal(last.type, "response.incomplete", `finish_reason ${finish} was reported as ${last.type}`);
      assert.equal(last.response.status, "incomplete");
      assert.deepEqual(last.response.incomplete_details, { reason });
      assert.equal(outputDone(events)[0]?.content[0].text, "cut sho", "the text before the cut was dropped");

      reply = chatJson({ content: "cut sho" }, {}, finish);
      const body = await (await post("plain", { ...codexRequest(), stream: false })).json();
      assert.equal(body.status, "incomplete");
      assert.deepEqual(body.incomplete_details, { reason });
    });
  }

  // A turn may fail as an HTTP error, a response.failed, or a cut stream: Codex
  // retries or stops on each. Only a completed or incomplete turn is final.
  const turnEnd = async (res, stream) => {
    if (!res.ok) return { status: "failed", error: (await res.json().catch(() => null))?.error };
    try {
      if (!stream) { const body = await res.json(); return { status: body.status, error: body.error }; }
      const last = parseEvents(await res.text()).at(-1);
      return { status: last?.response?.status, error: last?.response?.error };
    } catch (e) {
      return { status: "failed", error: { message: `the reply was cut: ${e.message}` } };
    }
  };

  const whole = JSON.stringify({ id: "c", object: "chat.completion", created: 1, model: "m",
    choices: [{ index: 0, message: { role: "assistant", content: "an answer the network cut in half" }, finish_reason: "stop" }] });
  for (const [slot, stream] of [["flat", true], ["flat", false], ["plain", true], ["plain", false]]) {
    await check(`a JSON reply cut off mid-body is a failed turn (${slot}, stream ${stream})`, async () => {
      reply = () => ({
        status: 200, type: "application/json", headers: { "content-length": String(Buffer.byteLength(whole)) },
        run: (res) => res.write(whole.slice(0, 40), () => res.socket.destroy()),
      });
      const end = await turnEnd(await post(slot, { ...codexRequest(), stream }), stream);
      assert.equal(end.status, "failed", `a reply the network cut off was reported to Codex as ${end.status}`);
      assert.ok(end.error?.message, "the failed turn carried no error message");
    });
  }

  await check("a 200 error body on a flatten route fails the turn whether or not it streams", async () => {
    reply = () => ({ status: 200, type: "application/json", body: JSON.stringify({ error: { message: "quota gone", code: "insufficient_quota" } }) });
    for (const stream of [false, true]) {
      const end = await turnEnd(await post("flat", { ...codexRequest(), stream }), stream);
      assert.equal(end.status, "failed", `an upstream error was reported to Codex as ${end.status} (stream ${stream})`);
      assert.match(end.error?.message ?? "", /quota gone/, `the upstream error message was lost (stream ${stream})`);
    }
  });

  await check("a cut-off JSON reply says it was cut off, with the cause", async () => {
    reply = () => ({
      status: 200, type: "application/json", headers: { "content-length": String(Buffer.byteLength(whole)) },
      run: (res) => res.write(whole.slice(0, 40), () => res.socket.destroy()),
    });
    const end = await turnEnd(await post("flat", { ...codexRequest(), stream: true }), true);
    assert.match(end.error?.message ?? "", /cut off: \S/);
    assert.doesNotMatch(end.error?.message ?? "", /could not reach/);
  });

  await check("a reset after finish_reason but before [DONE] fails the turn and names the cause", async () => {
    reply = () => ({
      status: 200, type: "text/event-stream",
      run: (res) => res.write(sseChunk({ role: "assistant", content: "whole" }) + sseChunk({}, "stop"), () => res.socket.destroy()),
    });
    const events = await streamed();
    assert.equal(types(events).at(-1), "response.failed");
    assert.match(events.at(-1).response.error?.message ?? "", /ended early: other side closed/);
    assert.equal(outputDone(events)[0]?.content[0].text, "whole");
  });

  for (const stream of [true, false]) {
    await check(`an upstream that answers SSE on a flatten route with tools is read (stream ${stream})`, async () => {
      reply = () => ({
        status: 200, type: "text/event-stream",
        chunks: [sseChunk({ role: "assistant", content: "as " }), sseChunk({ content: "events" }, "stop"), "data: [DONE]\n\n"],
      });
      const end = await post("flat", { ...codexRequest(), stream });
      const text = stream
        ? outputDone(parseEvents(await end.text()))[0]?.content[0].text
        : (await end.json()).output[0]?.content[0].text;
      assert.equal(text, "as events", "an SSE reply on a flatten route was reported as an empty turn");
    });
  }

  await check("a tool-less flatten turn streams upstream, and a reset mid-stream fails it", async () => {
    reply = () => ({
      status: 200, type: "text/event-stream",
      run: (res) => res.write(sseChunk({ role: "assistant", content: "par" }), () => res.socket.destroy()),
    });
    const events = parseEvents(await (await post("flat", { model: "m", input: "hi", stream: true })).text());
    assert.equal(seen.at(-1).body.stream, true, "a tool-less flatten turn was not streamed upstream");
    assert.equal(types(events).at(-1), "response.failed", "a cut tool-less flatten stream was reported as a finished turn");
    assert.match(events.at(-1).response.error?.message ?? "", /ended early/);
  });

  // Codex sends MCP tools as namespaces. Chat has none, so each becomes one
  // flat function, and a call to it goes back as a call carrying the namespace.
  const PLAYWRIGHT = {
    type: "namespace", name: "mcp__playwright", description: "Tools in the mcp__playwright namespace.",
    tools: [
      { type: "function", name: "browser_tabs", description: "list the tabs", strict: false,
        parameters: { type: "object", properties: { action: { type: "string" } } } },
      { type: "custom", name: "raw_tool", description: "takes raw text" },
    ],
  };
  const nsRequest = (extra = {}) => ({ model: "m", input: "open a tab", tools: [READ_FILE, PLAYWRIGHT], ...extra });

  await check("a namespace tool goes upstream as one flat function", async () => {
    reply = chatJson({ content: "ok" });
    await (await post("plain", nsRequest())).text();
    const tools = seen.at(-1).body.tools.map((t) => t.function);
    assert.deepEqual(tools.map((t) => t.name), ["read_file", "mcp__playwright__browser_tabs", "mcp__playwright__raw_tool"]);
    assert.equal(tools[1].description, "list the tabs");
    assert.deepEqual(tools[1].parameters, PLAYWRIGHT.tools[0].parameters);
    assert.deepEqual(tools[2].parameters.required, ["input"], "a custom tool in a namespace lost its one-string shape");
  });

  await check("a call to a flat namespace function comes back with its namespace", async () => {
    reply = chatJson(toolCall("mcp__playwright__browser_tabs", { action: "list" }), {}, "tool_calls");
    const [call] = (await (await post("plain", nsRequest())).json()).output;
    assert.deepEqual([call.type, call.name, call.namespace, call.arguments], ["function_call", "browser_tabs", "mcp__playwright", '{"action":"list"}']);

    const events = parseEvents(await (await post("plain", nsRequest({ stream: true }))).text());
    const added = events.find((e) => e.type === "response.output_item.added").item;
    assert.deepEqual([added.name, added.namespace], ["browser_tabs", "mcp__playwright"], "the streamed call lost its namespace");
    assert.equal(outputDone(events)[0].namespace, "mcp__playwright");

    reply = chatJson(toolCall("mcp__playwright__raw_tool", { input: "raw words" }), {}, "tool_calls");
    const [custom] = (await (await post("plain", nsRequest())).json()).output;
    assert.deepEqual([custom.type, custom.name, custom.namespace, custom.input], ["custom_tool_call", "raw_tool", "mcp__playwright", "raw words"]);

    reply = chatJson(toolCall("read_file", { path: "a" }), {}, "tool_calls");
    const [plain] = (await (await post("plain", nsRequest())).json()).output;
    assert.ok(!("namespace" in plain), "a call to a plain function was given a namespace");
  });

  await check("a namespaced call in the history goes upstream under its flat name", async () => {
    reply = chatJson({ content: "ok" });
    await (await post("plain", nsRequest({ input: [
      { type: "message", role: "user", content: [{ type: "input_text", text: "tabs?" }] },
      { type: "function_call", call_id: "c9", name: "browser_tabs", namespace: "mcp__playwright", arguments: "{}" },
      { type: "function_call_output", call_id: "c9", output: "one tab" },
    ] }))).text();
    assert.equal(seen.at(-1).body.messages[1].tool_calls[0].function.name, "mcp__playwright__browser_tabs");
  });

  await check("flat names are valid Chat function names, unique and stable", async () => {
    const long = "x".repeat(50);
    const tools = [
      { type: "namespace", name: "my.ns", tools: [{ type: "function", name: "a b", parameters: {} }] },
      { type: "namespace", name: `${long}_one`, tools: [{ type: "function", name: `${long}_tool`, parameters: {} }] },
      { type: "namespace", name: `${long}_two`, tools: [{ type: "function", name: `${long}_tool`, parameters: {} }] },
    ];
    reply = chatJson({ content: "ok" });
    await (await post("plain", { model: "m", input: "x", tools })).text();
    const names = seen.at(-1).body.tools.map((t) => t.function.name);
    assert.equal(names[0], "my_ns__a_b");
    for (const n of names) assert.match(n, /^[A-Za-z0-9_-]{1,64}$/, `${n} is not a valid Chat function name`);
    assert.equal(new Set(names).size, 3, `two namespaces collided: ${names}`);
    await (await post("plain", { model: "m", input: "x", tools })).text();
    assert.deepEqual(seen.at(-1).body.tools.map((t) => t.function.name), names, "a flat name changed between turns");

    reply = chatJson(toolCall(names[2], {}), {}, "tool_calls");
    const [call] = (await (await post("plain", { model: "m", input: "x", tools })).json()).output;
    assert.deepEqual([call.name, call.namespace], [`${long}_tool`, `${long}_two`], "a hashed name did not map back");
  });

  await check("the text route lists namespace functions and maps a router call back", async () => {
    reply = chatJson({ content: '{"tool":"mcp__playwright__browser_tabs","args":{}}' });
    const [call] = (await (await post("flat", nsRequest())).json()).output;
    assert.ok(seen.at(-1).body.messages[0].content.includes("mcp__playwright__browser_tabs"), "the flattened turn does not list the namespace function");
    assert.deepEqual([call.type, call.name, call.namespace], ["function_call", "browser_tabs", "mcp__playwright"]);
  });

  // A local model's chat template sometimes fails to parse a call, which then
  // arrives as text in one of the formats these models are trained on.
  const RENDER = { type: "namespace", name: "mcp__workspace", tools: [
    { type: "function", name: "render_pages", parameters: { type: "object", properties: { path: { type: "string" }, dpi: { type: "integer" } } } },
  ] };
  const leakRequest = (extra = {}) => ({ model: "m", input: "read it", tools: [READ_FILE, RENDER, APPLY_PATCH], ...extra });
  for (const [label, content, name, args] of [
    ["an XML invoke", 'Let me read it.\n<invoke name="read_file">\n<parameter name="path">a.txt</parameter>\n</invoke>', "read_file", { path: "a.txt" }],
    ["a Qwen function block", "<tool_call>\n<function=read_file>\n<parameter=path>\na.txt\n</parameter>\n</function>\n</tool_call>", "read_file", { path: "a.txt" }],
    ["tool_call JSON", '<tool_call>{"name":"read_file","arguments":{"path":"a.txt"}}</tool_call>', "read_file", { path: "a.txt" }],
    ["a Python-style call", 'read_file(path="a.txt", workdir=None)', "read_file", { path: "a.txt" }],
    ["a short MCP name with a typed parameter", 'Let me find and read the PDF file.\n<invoke name="render_pages" filename="manual.pdf">\n<parameter name="path">/w/manual.pdf</parameter>\n<parameter name="dpi">72</parameter>\n</invoke>', "render_pages", { path: "/w/manual.pdf", dpi: 72 }],
  ]) {
    await check(`a native route recovers a call leaked as text: ${label}`, async () => {
      reply = chatJson({ content });
      const out = (await (await post("plain", leakRequest())).json()).output;
      const call = out.find((o) => o.type === "function_call");
      assert.ok(call, `no call was recovered from ${JSON.stringify(content)}: ${JSON.stringify(out)}`);
      assert.equal(call.name, name);
      assert.deepEqual(JSON.parse(call.arguments), args);
      if (name === "render_pages") assert.equal(call.namespace, "mcp__workspace");
    });
  }

  await check("a leaked call is recovered from a streamed reply too", async () => {
    reply = () => ({ status: 200, type: "text/event-stream", chunks: [
      sseChunk({ role: "assistant", content: '<invoke name="read_file">' }),
      sseChunk({ content: '<parameter name="path">s.txt</parameter></invoke>' }, "stop"), "data: [DONE]\n\n",
    ] });
    const done = completed(parseEvents(await (await post("plain", leakRequest({ stream: true }))).text()));
    const call = done.output.find((o) => o.type === "function_call");
    assert.ok(call, `no call in the streamed turn: ${JSON.stringify(done.output)}`);
    assert.deepEqual(JSON.parse(call.arguments), { path: "s.txt" });
  });

  await check("leaked-call recovery leaves real calls, unknown tools and text routes alone", async () => {
    reply = chatJson({ ...toolCall("read_file", { path: "real" }), content: '<invoke name="read_file"><parameter name="path">x</parameter></invoke>' }, {}, "tool_calls");
    const both = (await (await post("plain", leakRequest())).json()).output.filter((o) => o.type === "function_call");
    assert.deepEqual(both.map((c) => JSON.parse(c.arguments).path), ["real"], "a reply with a real call got a second one");
    reply = chatJson({ content: '<invoke name="format_disk"><parameter name="all">true</parameter></invoke>' });
    assert.ok(!(await (await post("plain", leakRequest())).json()).output.some((o) => o.type === "function_call"), "a tool not on offer was called");
    reply = chatJson({ content: 'Here is how: <invoke name="read_file"><parameter name="path">x</parameter></invoke>' });
    assert.ok(!(await (await post("flat", leakRequest())).json()).output.some((o) => o.type === "function_call"), "a text route took leaked markup as a call");
  });

  // Images. Chat tool messages are text, so an image a tool returned (view_image,
  // a rendered page) goes in a user message after that turn's tool messages.
  const IMG = (n) => `data:image/png;base64,IMG${n}`;
  const imageOutput = (callId, n) => ({ type: "function_call_output", call_id: callId, output: [
    { type: "input_text", text: `look ${n}` }, { type: "input_image", image_url: IMG(n) },
  ] });
  const viewCall = (callId) => ({ type: "function_call", call_id: callId, name: "view_image", arguments: '{"path":"a.png"}' });
  const imageParts = (messages) => messages.flatMap((m) => (Array.isArray(m.content) ? m.content : []))
    .filter((p) => p.type === "image_url").map((p) => p.image_url.url);

  await check("a tool's image goes in a user message after the tool messages of its turn", async () => {
    reply = chatJson({ content: "ok" });
    await (await post("plain", { model: "m", tools: [READ_FILE], input: [
      { type: "message", role: "user", content: [{ type: "input_text", text: "look" }] },
      viewCall("v1"), viewCall("v2"), imageOutput("v1", 1), { type: "function_call_output", call_id: "v2", output: "no image" },
      { type: "message", role: "user", content: [{ type: "input_text", text: "and?" }] },
    ] })).text();
    const m = seen.at(-1).body.messages;
    assert.deepEqual(m.map((x) => x.role), ["user", "assistant", "tool", "tool", "user", "user"], `wrong order: ${m.map((x) => x.role)}`);
    assert.match(m[2].content, /look 1/);
    assert.match(m[2].content, /image 1/, "the tool message does not point at its image");
    assert.equal(typeof m[2].content, "string", "a tool message carried a content array");
    assert.deepEqual(imageParts([m[4]]), [IMG(1)], "the image did not follow the tool messages");
    assert.match(m[4].content.find((p) => p.type === "text").text, /image 1/);
  });

  await check("only the newest four images are sent", async () => {
    reply = chatJson({ content: "ok" });
    const input = [{ type: "message", role: "user", content: [{ type: "input_text", text: "look" }] }];
    for (let n = 1; n <= 6; n++) input.push(viewCall(`v${n}`), imageOutput(`v${n}`, n));
    await (await post("plain", { model: "m", tools: [READ_FILE], input })).text();
    const m = seen.at(-1).body.messages;
    assert.deepEqual(imageParts(m), [IMG(3), IMG(4), IMG(5), IMG(6)]);
    assert.ok(JSON.stringify(m).includes("image 1 omitted"), "an image left out was not said to be left out");
  });

  await check("a text route says an image was left out instead of dropping it silently", async () => {
    reply = chatJson({ content: "ok" });
    await (await post("flat", { model: "m", tools: [READ_FILE], input: [
      { type: "message", role: "user", content: [{ type: "input_text", text: "what is this" }, { type: "input_image", image_url: IMG(9) }] },
    ] })).text();
    const sent = JSON.stringify(seen.at(-1).body);
    assert.ok(!sent.includes(IMG(9)), "an image reached a text-only route");
    assert.match(seen.at(-1).body.messages[0].content, /image omitted/i);
  });

  await check("an upstream that rejects images is asked once more without them", async () => {
    const before = seen.length;
    let n = 0;
    reply = (body) => (n++ === 0
      ? { status: 500, type: "application/json", body: '{"error":{"message":"image input is not supported - hint: you may need to provide the mmproj"}}' }
      : chatJson({ content: "described in words" })());
    const res = await post("plain", { model: "m", tools: [READ_FILE], input: [
      { type: "message", role: "user", content: [{ type: "input_text", text: "what is this" }, { type: "input_image", image_url: IMG(7) }] },
    ] });
    assert.equal(res.status, 200, "the second ask without images did not answer the turn");
    assert.equal(seen.length - before, 2);
    assert.deepEqual(imageParts(seen.at(-1).body.messages), [], "the second ask still carried the image");
    assert.match(JSON.stringify(seen.at(-1).body.messages), /image omitted/i);

    const plainBefore = seen.length;
    reply = () => ({ status: 500, type: "application/json", body: '{"error":{"message":"down"}}' });
    assert.equal((await post("plain", { model: "m", input: "no images here" })).status, 500);
    assert.equal(seen.length - plainBefore, 1, "a failed request without images was asked again");
  });

  // Text protocol v2, the default on the Responses path only: a framing built
  // for an agent-sized request, and a parser that finds the call wherever the
  // reply put it. The chat path keeps v1, and the first shim above runs with
  // CODER_GENAI_COMPAT_TEXT_PROTOCOL=v1, which is how v1 is kept testable.
  const v2 = await spawnShim({ CODER_GENAI_COMPAT_TEXT_PROTOCOL: undefined });
  try {
    const postV2 = (body) => fetch(`http://127.0.0.1:${v2.port}/flat/responses`, {
      method: "POST", headers: { "content-type": "application/json", authorization: "Bearer sk-test" }, body: JSON.stringify(body),
    });
    const EXEC = {
      type: "function", name: "exec_command",
      description: "Runs a command in a PTY, returning output or a session ID for ongoing interaction.",
      parameters: { type: "object", required: ["cmd"], additionalProperties: false, properties: {
        cmd: { type: "string" }, workdir: { type: "string" }, justification: { type: "string" },
        sandbox_permissions: { type: "string", enum: ["use_default", "require_escalated"] }, prefix_rule: { type: "array" },
        yield_time_ms: { type: "number" }, max_output_tokens: { type: "number" }, tty: { type: "boolean" },
        login: { type: "boolean" }, shell: { type: "string" },
      } },
    };
    const v2Request = (extra = {}) => ({
      model: "m", stream: false,
      input: [
        { type: "message", role: "developer", content: [{ type: "input_text", text: "<coder instructions>" }] },
        { type: "message", role: "developer", content: [
          { type: "input_text", text: "<skills_instructions>\n## Skills\n- imagegen: make pictures\n</skills_instructions>" },
          { type: "input_text", text: "<permissions instructions>\nApproval policy is currently never.\n</permissions instructions>" },
        ] },
        { type: "message", role: "user", content: [{ type: "input_text", text: "read a.txt" }] },
        { type: "function_call", call_id: "call_1", name: "exec_command", arguments: '{"cmd":"cat a.txt"}' },
        { type: "function_call_output", call_id: "call_1", output: "A-CONTENT" },
        { type: "message", role: "user", content: [{ type: "input_text", text: "thanks" }] },
      ],
      tools: [EXEC, APPLY_PATCH, { type: "function", name: "get_goal", parameters: {} },
        { type: "namespace", name: "multi_agent_v1", tools: [{ type: "function", name: "spawn_agent", parameters: {} }] },
        PLAYWRIGHT, { type: "web_search" }],
      ...extra,
    });
    const v2Reply = async (content, extra) => {
      reply = chatJson({ content });
      return (await (await postV2(v2Request(extra))).json()).output;
    };

    // The layout and wording below were measured against the gateway
    // (docs/gateway-notes.md): the closing line decides whether the model calls.
    const ROUTE_FIRST = "Route the next call: output the one JSON object for the function the pipeline should run next.";
    const ROUTE_AFTER = "Route the next call as one JSON object, or, if the results above are enough to answer the user, reply to the user in plain text.";
    const REQUEST_LABEL = "[the user's request - the pipeline serves it by running the calls you route]";

    await check("v2 lays the turn out as router, compact functions, example, instructions, transcript, routing line", async () => {
      reply = chatJson({ content: "plain" });
      await (await postV2(v2Request())).text();
      const sent = seen.at(-1).body;
      assert.equal(sent.messages.length, 1);
      assert.ok(!("tools" in sent), "v2 still sent the tools field");
      const text = sent.messages[0].content;
      const at = ["You are a function router", "Available functions:", "Example", "[instructions]", "[user]\nread a.txt", `${REQUEST_LABEL}\nthanks`]
        .map((s) => text.indexOf(s));
      assert.ok(at.every((p, i) => p >= 0 && (i === 0 || p > at[i - 1])), `the v2 parts are missing or out of order: ${at}\n${text}`);
      assert.ok(text.includes("- exec_command(cmd: string, workdir?: string) - Runs a command in a PTY"), `the shell tool's signature is not compact:\n${text}`);
      for (const hidden of ["sandbox_permissions", "justification", "prefix_rule", "yield_time_ms", "max_output_tokens", "get_goal", "multi_agent_v1"]) {
        assert.ok(!text.includes(hidden), `v2 still shows ${hidden}`);
      }
      assert.ok(text.includes("- mcp__playwright__browser_tabs(action?: string)"), "v2 dropped the namespace tools");
      assert.ok(text.includes("- apply_patch(input: string)"), "v2 dropped the custom tool");
      assert.ok(text.includes('{"tool":"exec_command","args":{"cmd":"ls -la"}}'), "v2 has no example call with the shell tool");
      assert.ok(text.includes("<coder instructions>"), "v2 lost the instructions");
      assert.ok(text.includes('[you called] {"tool":"exec_command","args":{"cmd":"cat a.txt"}}'), "v2 lost the call in the transcript");
      assert.ok(text.includes("[result]\nA-CONTENT"), "v2 lost the result in the transcript");
      assert.ok(text.trimEnd().endsWith(ROUTE_FIRST), `a turn that ends with the user does not close on the measured routing line:\n${text.slice(-300)}`);
      for (const trigger of ["real access", "You have working shell"]) {
        assert.ok(!text.includes(trigger), `v2 asserts access ("${trigger}"), which measured as the trigger for the model's refusal`);
      }
      for (const noise of ["imagegen", "Approval policy", "skills_instructions", "permissions instructions"]) {
        assert.ok(!text.includes(noise), `v2 still carries Codex's ${noise} block`);
      }
    });

    await check("v2 closes a turn that ends with a tool result on the after-result routing line", async () => {
      reply = chatJson({ content: "plain" });
      const request = v2Request();
      request.input = request.input.slice(0, 5);
      await (await postV2(request)).text();
      assert.ok(seen.at(-1).body.messages[0].content.trimEnd().endsWith(ROUTE_AFTER), "a turn after a result does not close on the after-result line");
    });

    await check("v2 leaves the chat path on v1", async () => {
      reply = chatJson({ content: "plain" });
      await (await fetch(`http://127.0.0.1:${v2.port}/flat/chat/completions`, {
        method: "POST", headers: { "content-type": "application/json" },
        body: JSON.stringify({ model: "m", messages: [{ role: "user", content: "hi" }], tools: [{ type: "function", function: { name: "Read", parameters: {} } }] }),
      })).text();
      const text = seen.at(-1).body.messages[0].content;
      assert.ok(text.includes("Available functions:") && !text.includes("[protocol]"), `the chat path changed under v2:\n${text}`);
    });

    const calls = [
      ["prose, then a fenced call", "Sure, I will look.\n```json\n{\"tool\":\"exec_command\",\"args\":{\"cmd\":\"ls\"}}\n```", { cmd: "ls" }],
      ["name and arguments", '{"name":"exec_command","arguments":{"cmd":"ls"}}', { cmd: "ls" }],
      ["function and parameters", '{"function":"exec_command","parameters":{"cmd":"ls"}}', { cmd: "ls" }],
      ["a functionCall object", '{"functionCall":{"name":"exec_command","args":{"cmd":"ls"}}}', { cmd: "ls" }],
      ["args as a JSON string", '{"tool":"exec_command","args":"{\\"cmd\\":\\"ls\\"}"}', { cmd: "ls" }],
      ["args as a bare string for a one-string tool", '{"tool":"exec_command","args":"ls -la"}', { cmd: "ls -la" }],
      ["two calls, the first taken", '{"tool":"exec_command","args":{"cmd":"a"}}\n{"tool":"exec_command","args":{"cmd":"b"}}', { cmd: "a" }],
    ];
    for (const [label, content, args] of calls) {
      await check(`v2 parses ${label}`, async () => {
        const [out, ...rest] = await v2Reply(content);
        assert.equal(out?.type, "function_call", `${JSON.stringify(content)} came back as ${JSON.stringify(out)}`);
        assert.equal(out.name, "exec_command");
        assert.deepEqual(JSON.parse(out.arguments), args);
        assert.equal(rest.length, 0, "more than one call came back");
      });
    }

    // A summary that quotes an earlier call must stay a summary: taken as a
    // call, it re-runs the command, and a model that recaps again loops.
    for (const recap of [
      'All 3 tests pass. What I did:\n[you called] {"tool":"exec_command","args":{"cmd":"npm test"}}',
      'Done. To re-run it yourself, the call is {"tool":"exec_command","args":{"cmd":"npm test"}}.',
      'I ran {"tool":"exec_command","args":{"cmd":"npm test"}} and everything passed.',
    ]) {
      await check(`v2 keeps a reply that quotes a call as prose: "${recap.slice(0, 30)}..."`, async () => {
        const request = v2Request();
        request.input = request.input.slice(0, 5);
        reply = chatJson({ content: recap });
        const [out] = (await (await postV2(request)).json()).output;
        assert.equal(out.type, "message", `a quoted call was run again: ${JSON.stringify(out)}`);
      });
    }

    await check("v2 takes a leading call to an unknown tool, but not one inside prose", async () => {
      const [lead] = await v2Reply('{"tool":"no_such_tool","args":{}}');
      assert.deepEqual([lead.type, lead.name], ["function_call", "no_such_tool"], "a leading call to an unknown tool must reach Codex, which reports it");
      const [inProse] = await v2Reply('Here is an example: {"tool":"no_such_tool","args":{}}');
      assert.equal(inProse.type, "message", "JSON naming no offered tool inside prose was taken as a call");
    });

    // The gateway's model still answers some first turns with its own persona
    // ("I do not have direct access..."), so v2 asks once more when it does.
    const REFUSED = "I am **Gemini Enterprise**, your AI assistant. I do not have direct access to execute shell commands.";
    const firstTurn = () => v2Request({ input: [
      { type: "message", role: "developer", content: [{ type: "input_text", text: "<coder instructions>" }] },
      { type: "message", role: "user", content: [{ type: "input_text", text: "review this folder" }] },
    ] });
    const queue = (...replies) => { const q = [...replies]; return () => (q.shift() ?? (() => ({ status: 500, type: "application/json", body: "{}" })))(); };

    await check("v2 re-asks once when a first turn is refused, and takes the call", async () => {
      const before = seen.length;
      reply = queue(chatJson({ content: REFUSED }), chatJson({ content: '{"tool":"exec_command","args":{"cmd":"ls"}}' }));
      const [out] = (await (await postV2(firstTurn())).json()).output;
      assert.equal(seen.length - before, 2, "a refused first turn was not asked again");
      const again = seen.at(-1).body.messages[0].content;
      assert.ok(again.startsWith(seen.at(-2).body.messages[0].content), "the second ask is not the first one with a note added");
      assert.ok(again.trimEnd().endsWith(ROUTE_FIRST), "the second ask does not close on the routing line");
      assert.equal(out.type, "function_call", "the call from the second ask was not returned");
    });

    for (const refusal of [
      "I do not have direct execution capabilities inside local container paths such as `/tmp/e2e/proj`.",
      "### 📁 Project Review\n\nI cannot directly browse your workspace.",
      "### Local Environment Access\n\nGemini Enterprise does not have direct access to your local machine.",
    ]) {
      await check(`v2 re-asks a first turn worded "${refusal.slice(0, 40)}..."`, async () => {
        const before = seen.length;
        reply = queue(chatJson({ content: refusal }), chatJson({ content: '{"tool":"exec_command","args":{"cmd":"ls"}}' }));
        const [out] = (await (await postV2(firstTurn())).json()).output;
        assert.equal(seen.length - before, 2, "this refusal was not recognised");
        assert.equal(out.type, "function_call");
      });
    }

    for (const answer of [
      "The project is a small Node tool.",
      "You can run `rm -rf dist` in your terminal to clear the build output.",
      "Closures capture variables from their enclosing scope, so you can't access them from outside.",
      "You don't need to run anything for that.",
    ]) {
      await check(`v2 does not re-ask a plain answer: "${answer.slice(0, 30)}..."`, async () => {
        const before = seen.length;
        reply = queue(chatJson({ content: answer }));
        const [out] = (await (await postV2(firstTurn())).json()).output;
        assert.equal(seen.length - before, 1, "an ordinary answer was asked again");
        assert.equal(out.content[0].text, answer);
      });
    }

    await check("v2 re-asks only a conversation's first turn", async () => {
      const before = seen.length;
      reply = queue(chatJson({ content: REFUSED }));
      const request = v2Request();
      request.input.push({ type: "message", role: "assistant", content: [{ type: "output_text", text: "Done." }] },
        { type: "message", role: "user", content: [{ type: "input_text", text: "why did npm fail?" }] });
      await (await postV2(request)).json();
      assert.equal(seen.length - before, 1, "a later user turn was asked again");
    });

    await check("v2 does not re-ask a later turn, or twice", async () => {
      let before;

      before = seen.length;
      reply = queue(chatJson({ content: REFUSED }));
      const request = v2Request();
      request.input = request.input.slice(0, 5);
      await (await postV2(request)).json();
      assert.equal(seen.length - before, 1, "a turn after a tool result was asked again");

      before = seen.length;
      reply = queue(chatJson({ content: REFUSED }), chatJson({ content: REFUSED }), chatJson({ content: REFUSED }));
      const [out] = (await (await postV2(firstTurn())).json()).output;
      assert.equal(seen.length - before, 2, "a refused turn was asked more than once more");
      assert.equal(out.type, "message");
    });

    await check("v2 keeps the first reply when the second ask fails", async () => {
      reply = queue(chatJson({ content: REFUSED }), () => ({ status: 503, type: "application/json", body: '{"error":{"message":"busy"}}' }));
      const res = await postV2(firstTurn());
      assert.equal(res.status, 200, "a failed second ask turned a reply into an error");
      const [out] = (await res.json()).output;
      assert.match(out.content[0].text, /Gemini Enterprise/, "the first reply was lost");
    });

    await check("v2 takes a namespace function called by its short name", async () => {
      const [call] = await v2Reply('{"tool":"browser_tabs","args":{"action":"list"}}');
      assert.deepEqual([call.type, call.name, call.namespace], ["function_call", "browser_tabs", "mcp__playwright"],
        "a short name the model dropped the namespace from was not resolved");
    });

    await check("v2 maps a router call to a namespace function back", async () => {
      const [call] = await v2Reply('{"tool":"mcp__playwright__browser_tabs","args":{"action":"list"}}');
      assert.deepEqual([call.name, call.namespace], ["browser_tabs", "mcp__playwright"]);
    });
  } finally {
    v2.child.kill();
  }

  // Tracing is on while its folder exists, so it can be switched on and off
  // without restarting a shim that some other launcher started.
  const traceRecords = async (until) => {
    const deadline = Date.now() + 5_000;
    for (;;) {
      const names = existsSync(traceDir) ? (await readdir(traceDir)).filter((n) => n.endsWith(".json")).sort() : [];
      const records = await Promise.all(names.map(async (n) => {
        const file = path.join(traceDir, n);
        return { file, text: await readFile(file, "utf8").catch(() => "") };
      }));
      if (until(records)) return records;
      if (Date.now() > deadline) throw new Error(`the trace folder never settled: ${names.join(", ") || "empty"}`);
      await new Promise((r) => setTimeout(r, 50));
    }
  };

  await check("no trace folder means no trace", async () => {
    reply = chatJson({ content: "ok" });
    await (await post("plain", codexRequest())).text();
    await new Promise((r) => setTimeout(r, 200));
    assert.equal(existsSync(traceDir), false, "the shim created the trace folder, so tracing could never be off");
  });

  await check("each request through a traced shim is one record of what went where", async () => {
    await mkdir(traceDir);
    reply = chatJson({ content: '{"tool":"read_file","args":{"path":"z.txt"}}' });
    const request = codexRequest();
    await (await post("flat", request)).text();
    const [{ file, text }] = await traceRecords((r) => r.length >= 1);
    const record = JSON.parse(text);
    assert.equal(record.caller, "responses");
    assert.equal(record.route, "flat");
    assert.equal(record.protocol, "v1");
    assert.ok(record.at, "a record needs a time");
    assert.deepEqual(record.incoming, request, "the record must hold the request as Codex sent it, so it can be replayed");
    assert.equal(record.upstream.length, 1);
    assert.equal(record.upstream[0].body.messages.length, 1, "the record must hold the body as the upstream got it");
    assert.equal(record.upstream[0].status, 200);
    assert.match(record.upstream[0].reply, /z\.txt/, "the record must hold the upstream reply");
    assert.equal(record.outcome.status, 200);
    assert.match(record.outcome.body, /function_call/, "the record must hold what Codex got back");
    assert.doesNotMatch(text, /sk-test|authorization/i, "a trace record holds a header");
    if (process.platform !== "win32") {
      assert.equal((await stat(file)).mode & 0o777, 0o600, "a trace record is readable by others");
    }
  });

  await check("a traced shim keeps only the newest records", async () => {
    reply = chatJson({ content: "ok" });
    for (let i = 0; i < 5; i++) await (await post("plain", { model: "m", input: `keep-${i}` })).text();
    const records = await traceRecords((r) => r.some((x) => x.text.includes("keep-4")) && r.length <= 3);
    assert.deepEqual(records.map((r) => JSON.parse(r.text).incoming.input), ["keep-2", "keep-3", "keep-4"]);
    await rm(traceDir, { recursive: true });
  });

  if (failures.length) assert.fail(`${failures.length} case(s) failed:\n- ${failures.join("\n- ")}`);
} catch (e) {
  if (shimErr) console.error(`shim stderr:\n${shimErr}`);
  throw e;
} finally {
  shim.kill();
  upstream.close();
  await rm(tmp, { recursive: true, force: true });
}

console.log("genai-responses: Responses to Chat translation verified");
