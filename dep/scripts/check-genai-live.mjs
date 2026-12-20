// Live check that a genai turn ANSWERS and ENDS for the agent this image ships.
//
// check-genai-compat.mjs and check-genai-responses.mjs assert the bytes the shim emits. This is the half they
// cannot be: the consumer is the real Codex, whose chunk and event parsers are not ours, and
// "the bytes look right" is what was believed while every session against this gateway came back empty. Each
// caller gets the whole chain: the repo's renderer and genai template write its config, its launcher exports the
// key and starts the shim, and the installed binary talks to a stand-in gateway that, like the real one, reads
// only the last message and ignores `tools`.
//
// A caller whose binary is not installed is skipped with a message; inside the image it is.
import { spawn, spawnSync } from "node:child_process";
import { existsSync } from "node:fs";
import { createServer } from "node:http";
import { mkdtemp, mkdir, readFile, rm } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import os from "node:os";
import path from "node:path";

const here = path.dirname(fileURLToPath(import.meta.url));
const repo = path.join(here, "..", "..");
const bin = path.join(repo, "dep", "docker", "bin");

const KEY = "sk-live-check";
const PROSE = "Hello from the stand-in gateway.";
const TOOL_TRIGGER = "PROOF-TOOL-TURN";
const SHELL_CMD = "echo PROOF-$((40+2))";
const EXECUTED = "PROOF-42";

// The result only exists once the shell has run it, so a reply that carries it proves the tool result went
// back to the model; the command text on its own reads PROOF-$((40+2)).
const callers = {
  codex: {
    installed: () => existsSync(process.env.CODER_CODEX_BIN || "/opt/nodetools/bin/codex"),
    missing: `no codex at ${process.env.CODER_CODEX_BIN || "/opt/nodetools/bin/codex"}`,
    renderer: "coder-render-codex",
    tool: { name: "exec_command", args: { cmd: SHELL_CMD } },
    start(prompt, env, cwd) {
      return spawn("bash", [path.join(bin, "codex"), "exec", "--skip-git-repo-check", prompt], { cwd, env, stdio: ["ignore", "pipe", "pipe"], detached: true });
    },
  },
};

const CALL_BUDGET = 6;
const LOOP_STOP = "LOOP-STOPPED";

function startGateway(tool) {
  const calls = [];
  let toolCallsIssued = 0;
  const server = createServer((req, res) => {
    let raw = "";
    req.on("data", (c) => (raw += c));
    req.on("end", () => {
      if (req.method !== "POST") {
        res.writeHead(200, { "content-type": "application/json" });
        return res.end('{"object":"list","data":[]}');
      }
      let body = {};
      try { body = JSON.parse(raw); } catch { /* not ours */ }
      const flat = body.messages?.at(-1)?.content ?? "";
      calls.push({ auth: req.headers.authorization, messages: (body.messages ?? []).length, tools: (body.tools ?? []).length, text: String(flat) });
      // v1 lists `- name: ...`, v2 `- name(params) - ...`; v2 has also
      // labelled a result `[result of name]`, which the pattern still takes.
      const wantsTool = flat.includes(TOOL_TRIGGER) && (flat.includes(`- ${tool.name}:`) || flat.includes(`- ${tool.name}(`));
      let content = PROSE;
      if (new RegExp(`\\[result(?: of [^\\]]+)?\\]\\n[\\s\\S]*${EXECUTED}`).test(flat)) {
        content = `RESULT-SEEN ${EXECUTED}`;
      } else if (wantsTool && toolCallsIssued >= 3) {
        content = LOOP_STOP;
      } else if (wantsTool) {
        toolCallsIssued++;
        content = JSON.stringify({ tool: tool.name, args: tool.args });
      }

      if (body.stream === true) {
        res.writeHead(200, { "content-type": "text/event-stream" });
        const frame = (delta, finish) => `data: ${JSON.stringify({
          id: "c", object: "chat.completion.chunk", created: 1, model: body.model,
          choices: [{ index: 0, delta, finish_reason: finish ?? null }],
        })}\n\n`;
        res.write(frame({ role: "assistant", content }));
        res.write(frame({}, "stop"));
        res.end("data: [DONE]\n\n");
      } else {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({
          id: "c", object: "chat.completion", created: 1, model: body.model,
          choices: [{ index: 0, message: { role: "assistant", content }, finish_reason: "stop" }],
          usage: { prompt_tokens: 15, completion_tokens: 11, total_tokens: 26 },
        }));
      }
    });
  });
  return new Promise((resolve) => {
    server.listen(0, "127.0.0.1", () => resolve({
      server, calls, issued: () => toolCallsIssued, port: server.address().port,
    }));
  });
}

function freePort() {
  return new Promise((resolve) => {
    const s = createServer();
    s.listen(0, "127.0.0.1", () => { const p = s.address().port; s.close(() => resolve(p)); });
  });
}

// A turn must END on its own. A timeout is not flakiness, it is the bug, so it is fatal.
// setTimeout fires at once for a delay past 2^31-1, which would kill every turn before it starts.
const MAX_TIMER_MS = 2 ** 31 - 1;
const budgetEnv = process.env.GENAI_LIVE_BUDGET_MS;
const BUDGET_MS = budgetEnv === undefined || budgetEnv === "" ? 120_000 : Number(budgetEnv);
if (!Number.isInteger(BUDGET_MS) || BUDGET_MS < 1 || BUDGET_MS > MAX_TIMER_MS) {
  console.error(`GENAI_LIVE_BUDGET_MS must be a whole number of milliseconds from 1 to ${MAX_TIMER_MS}, got '${budgetEnv}'`);
  process.exit(2);
}
const REAP_MS = 2_000;

// Codex is a Node wrapper that starts the native binary as a child. Killing only the wrapper reparents the
// native process and leaves it holding our pipes, so `close` never fires. Each caller leads its own process
// group; a timeout kills the group, and so does the end of every turn, because Codex leaves a plugin clone
// running in CODEX_HOME that would race the cleanup of the scratch folder.
function run(caller, prompt, env, cwd) {
  return new Promise((resolve) => {
    const child = caller.start(prompt, env, cwd);
    let stdout = "";
    let stderr = "";
    let timedOut = false;
    let done = false;
    const started = Date.now();
    const killGroup = () => { try { process.kill(-child.pid, "SIGKILL"); } catch { /* already gone */ } };
    const finish = (code, signal) => {
      if (done) return;
      done = true;
      clearTimeout(timer);
      killGroup();
      child.stdout.destroy();
      child.stderr.destroy();
      resolve({ stdout, stderr, code, signal, timedOut, ms: Date.now() - started });
    };
    child.stdout.on("data", (d) => (stdout += d));
    child.stderr.on("data", (d) => (stderr += d));
    const timer = setTimeout(() => {
      timedOut = true;
      killGroup();
      setTimeout(() => finish(null, "SIGKILL"), REAP_MS);
    }, BUDGET_MS);
    child.on("close", finish);
  });
}

const failures = new Set();
const bad = (who, m) => { failures.add(who); console.error(`  FAIL ${who}: ${m}`); };

async function check(who, caller) {
  const { server, calls, issued, port } = await startGateway(caller.tool);
  const tmp = await mkdtemp(path.join(os.tmpdir(), `genai-live-${who}-`));
  const shimLog = path.join(tmp, "shim.log");
  try {
    const project = path.join(tmp, "project");
    await mkdir(project, { recursive: true });
    await mkdir(path.join(tmp, "codex-home"));

    const env = {
      ...process.env,
      PATH: `${bin}:${process.env.PATH}`,
      CODER_BIN: bin,
      CODER_LLM_KEY_DIR: path.join(tmp, "keys"),
      CODER_LLM_TEMPLATES: path.join(repo, "dep", "docker", "llm", "providers"),
      CODER_GENAI_COMPAT_ROUTES_DIR: path.join(tmp, "genai-compat.d"),
      CODER_GENAI_COMPAT_PORT: String(await freePort()),
      CODER_GENAI_COMPAT_LOG: shimLog,
      CODER_CODEX_ARGS_DIR: path.join(tmp, "codex"),
      CODER_CODEX_INSTRUCTIONS: path.join(repo, "dep", "docker", "llm", "codex", "instructions.md"),
      PLAYWRIGHT_BROWSERS_PATH: path.join(tmp, "no-browser"),
      CODER_WORKDIR: project,
      CODEX_HOME: path.join(tmp, "codex-home"),
    };

    // The image's own renderer and genai template, pointed at the stand-in. A template that stops routing
    // through the shim fails here.
    const render = spawnSync("bash", [path.join(bin, caller.renderer)], {
      encoding: "utf8",
      env: { ...env, CODER_LLM_NAMES: "genai", CODER_LLM_URLS: `http://127.0.0.1:${port}/v1/`, CODER_LLM_KEYS: KEY },
    });
    if (render.status !== 0) throw new Error(`${caller.renderer} failed:\n${render.stdout}${render.stderr}`);

    const hello = await run(caller, "Hello", env, project);
    const proseCalls = calls.length;
    if (hello.timedOut) {
      bad(who, `prose turn never finished - killed after ${BUDGET_MS}ms and ${proseCalls} gateway calls`);
    } else {
      if (!hello.stdout.includes(PROSE)) bad(who, `the reply never reached the user. stdout:\n${hello.stdout}\nstderr:\n${hello.stderr}`);
      if (hello.code !== 0) bad(who, `prose turn exited ${hello.code}:\n${hello.stderr}`);
    }
    if (!proseCalls) bad(who, "the gateway was never called - the shim did not start, or the agent did not route through it");
    if (calls.some((c) => c.auth !== `Bearer ${KEY}`)) {
      bad(who, `the gateway saw Authorization ${JSON.stringify(calls.find((c) => c.auth !== `Bearer ${KEY}`)?.auth)} - the launcher did not export the key`);
    }
    if (calls.some((c) => c.messages !== 1 || c.tools !== 0)) {
      bad(who, "a request reached the gateway unflattened - it would lose everything but the last message");
    }
    if (proseCalls > CALL_BUDGET) bad(who, `${proseCalls} gateway calls for one prompt - the agent is re-asking instead of finishing`);
    // Codex's bundled GPT prompt is what made the gateway's model refuse (docs/gateway-notes.md §7), so the
    // genai catalog must have swapped in the coder instructions.
    if (who === "codex" && calls.length) {
      const sent = calls[0].text;
      if (!sent.includes("You are the coding agent of the Codex CLI")) bad(who, "the gateway was not sent the coder instructions - the genai catalog kept Codex's own prompt");
      if (sent.includes("based on GPT-5")) bad(who, "the gateway was sent Codex's bundled GPT-5 prompt");
    }
    if (hello.timedOut) return;

    // The tool round trip is why the shim buffers: the synthesized tool call has to survive well enough for the
    // agent to run it and send the result back, which is the only way RESULT-SEEN can appear.
    const tool = await run(caller, `${TOOL_TRIGGER}: run the shell command \`${SHELL_CMD}\` and report what it prints`, env, project);
    const toolCalls = calls.length - proseCalls;
    if (tool.timedOut) {
      bad(who, `tool turn never finished - killed after ${BUDGET_MS}ms and ${toolCalls} gateway calls`);
    } else if (!tool.stdout.includes(`RESULT-SEEN ${EXECUTED}`)) {
      bad(who, `the tool result never came back to the model. stdout:\n${tool.stdout}\nstderr:\n${tool.stderr}`);
    }
    if (issued() > 1) bad(who, `the tool call was asked for ${issued()} times - its result never reached the model`);
    if (issued() === 0) bad(who, `the gateway never saw the ${caller.tool.name} tool advertised - the agent did not send its tools through the shim`);
    if (toolCalls > CALL_BUDGET) bad(who, `${toolCalls} gateway calls for the tool turn - the agent loop is re-asking instead of finishing`);

    if (!failures.has(who)) console.log(`genai live: ${who} verified (${calls.length} gateway calls, prose ${hello.ms}ms, tool ${tool.ms}ms)`);
  } finally {
    // The launcher logs a line for every shim it starts, and the two turns can start more than one.
    const pids = [...(await readFile(shimLog, "utf8").catch(() => "")).matchAll(/\(pid (\d+),/g)].map((m) => Number(m[1]));
    for (const pid of new Set(pids)) { try { process.kill(pid); } catch { /* already gone */ } }
    if (failures.has(who) && pids.length === 0) console.error(`  ${who}: the launcher never started the shim (no listening line in its log)`);
    server.close();
    await rm(tmp, { recursive: true, force: true, maxRetries: 10, retryDelay: 200 });
  }
}

const present = Object.entries(callers).filter(([who, c]) => {
  const ok = c.installed();
  if (!ok) console.log(`genai live: SKIP ${who} (${c.missing}; it runs in the image)`);
  return ok;
});

for (const [who, caller] of present) {
  try { await check(who, caller); } catch (e) { bad(who, e.message); }
}

process.exit(failures.size ? 1 : 0);
