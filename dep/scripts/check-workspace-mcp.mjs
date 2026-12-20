// Contract check for dep/docker/bin/coder-workspace-mcp, driven the way Codex
// drives an MCP server: newline-delimited JSON-RPC over stdio, one server
// started in a workspace root. Every assertion is about what goes over the pipe
// and what lands on disk.
//
// The document cases need mammoth, exceljs, jszip and the turndown pair (from
// /opt/nodetools in the image, or NODE_PATH), and the PDF cases need poppler.
// Without them those cases print SKIP; --require-all makes a SKIP a failure,
// which is how the image runs it.
import { strict as assert } from "node:assert";
import { spawn, spawnSync } from "node:child_process";
import { existsSync, readFileSync, symlinkSync } from "node:fs";
import { mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { createRequire } from "node:module";
import { fileURLToPath } from "node:url";
import os from "node:os";
import path from "node:path";

const here = path.dirname(fileURLToPath(import.meta.url));
const serverPath = path.join(here, "..", "docker", "bin", "coder-workspace-mcp");
const requireAll = process.argv.includes("--require-all");

const searchPaths = ["/opt/nodetools/lib/node_modules", ...(process.env.NODE_PATH ?? "").split(path.delimiter).filter(Boolean)];
const req = createRequire(import.meta.url);
const load = (name) => { try { return req(req.resolve(name, { paths: searchPaths })); } catch { return null; } };
const JSZip = load("jszip");
const ExcelJS = load("exceljs");
const haveDocs = Boolean(JSZip && ExcelJS && load("mammoth") && load("turndown") && load("@joplin/turndown-plugin-gfm"));
const havePoppler = ["pdftotext", "pdftoppm", "pdfinfo"].every((t) => spawnSync(t, ["-v"]).error === undefined);

const root = await mkdtemp(path.join(os.tmpdir(), "workspace-mcp-"));
const outside = await mkdtemp(path.join(os.tmpdir(), "workspace-out-"));
const server = spawn(process.execPath, [serverPath, "--root", root], { cwd: root, stdio: ["pipe", "pipe", "pipe"] });
let serverErr = "";
server.stderr.on("data", (d) => (serverErr += d));

const replies = [];
const waiters = [];
let exited = null;
server.on("exit", (code, signal) => { exited = code ?? signal; waiters.splice(0).forEach((w) => w()); });
let buffer = "";
server.stdout.on("data", (d) => {
  buffer += d;
  for (let at = buffer.indexOf("\n"); at !== -1; at = buffer.indexOf("\n")) {
    const line = buffer.slice(0, at).trim();
    buffer = buffer.slice(at + 1);
    if (!line) continue;
    replies.push(JSON.parse(line));
    waiters.splice(0).forEach((w) => w());
  }
});
const nextReply = async (match, ms = 20_000) => {
  const deadline = Date.now() + ms;
  for (;;) {
    const i = replies.findIndex(match);
    if (i !== -1) return replies.splice(i, 1)[0];
    if (exited !== null) throw new Error(`the server exited (${exited}):\n${serverErr}`);
    if (Date.now() > deadline) throw new Error(`no reply within ${ms}ms:\n${serverErr}`);
    await new Promise((resolve) => { waiters.push(resolve); setTimeout(resolve, 200); });
  }
};
let nextId = 1;
const send = (msg) => server.stdin.write(`${typeof msg === "string" ? msg : JSON.stringify(msg)}\n`);
const rpc = async (method, params) => {
  const id = nextId++;
  send({ jsonrpc: "2.0", id, method, params });
  return nextReply((r) => r.id === id);
};
const call = async (name, args) => {
  const r = await rpc("tools/call", { name, arguments: args });
  if (r.error) throw new Error(`tools/call ${name} answered a protocol error: ${JSON.stringify(r.error)}`);
  return r.result;
};
const text = (result) => result.content.filter((c) => c.type === "text").map((c) => c.text).join("\n");

const failures = [];
const skipped = [];
const check = async (name, fn) => {
  try { await fn(); } catch (e) { failures.push(`${name}: ${e.message}`); }
};
const needs = (ok, what, name) => {
  if (ok) return true;
  (requireAll ? failures : skipped).push(`${name}: needs ${what}`);
  return false;
};

function makePdf(pages) {
  const objs = [];
  const fontId = 3 + pages.length * 2;
  objs[1] = "<< /Type /Catalog /Pages 2 0 R >>";
  objs[2] = `<< /Type /Pages /Kids [${pages.map((_, i) => `${3 + i * 2} 0 R`).join(" ")}] /Count ${pages.length} >>`;
  pages.forEach((t, i) => {
    const pageId = 3 + i * 2;
    objs[pageId] = `<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 200] /Resources << /Font << /F1 ${fontId} 0 R >> >> /Contents ${pageId + 1} 0 R >>`;
    const stream = t ? `BT /F1 18 Tf 20 100 Td (${t}) Tj ET` : "0 0 1 rg 20 20 100 100 re f";
    objs[pageId + 1] = `<< /Length ${stream.length} >>\nstream\n${stream}\nendstream`;
  });
  objs[fontId] = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>";
  let out = "%PDF-1.4\n";
  const offsets = [];
  for (let i = 1; i < objs.length; i++) {
    offsets[i] = Buffer.byteLength(out, "latin1");
    out += `${i} 0 obj\n${objs[i]}\nendobj\n`;
  }
  const xref = Buffer.byteLength(out, "latin1");
  out += `xref\n0 ${objs.length}\n0000000000 65535 f \n${offsets.slice(1).map((o) => `${String(o).padStart(10, "0")} 00000 n \n`).join("")}`;
  out += `trailer\n<< /Size ${objs.length} /Root 1 0 R >>\nstartxref\n${xref}\n%%EOF\n`;
  return Buffer.from(out, "latin1");
}

const W = 'xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"';
const P = 'xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"';
const REL = "http://schemas.openxmlformats.org/officeDocument/2006/relationships";
const rels = (list) => `<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">${list.map(([id, type, target]) => `<Relationship Id="${id}" Type="${REL}/${type}" Target="${target}"/>`).join("")}</Relationships>`;
const zip = async (files) => {
  const z = new JSZip();
  for (const [name, body] of Object.entries(files)) z.file(name, body);
  return z.generateAsync({ type: "nodebuffer" });
};
const cell = (t) => `<w:tc><w:p><w:r><w:t>${t}</w:t></w:r></w:p></w:tc>`;
const slide = (...paras) => `<p:sld ${P}><p:cSld><p:spTree><p:sp><p:txBody>${paras.map((t) => `<a:p><a:r><a:t>${t}</a:t></a:r></a:p>`).join("")}</p:txBody></p:sp></p:spTree></p:cSld></p:sld>`;

try {
  await check("initialize answers with the client's protocol version and a tools capability", async () => {
    const r = await rpc("initialize", { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "codex", version: "0" } });
    assert.equal(r.result.protocolVersion, "2025-06-18");
    assert.ok(r.result.capabilities.tools, "no tools capability");
    assert.equal(r.result.serverInfo.name, "coder-workspace");
    send({ jsonrpc: "2.0", method: "notifications/initialized" });
    assert.deepEqual((await rpc("ping")).result, {}, "a notification got a reply, or ping is not answered");
  });

  await check("tools/list offers the four tools, each taking a path", async () => {
    const { tools } = (await rpc("tools/list", {})).result;
    assert.deepEqual(tools.map((t) => t.name).sort(), ["edit_file", "read_document", "render_pages", "write_file"]);
    for (const t of tools) {
      assert.equal(t.inputSchema.type, "object", `${t.name} has no object schema`);
      assert.ok(t.inputSchema.required.includes("path"), `${t.name} does not require a path`);
      assert.ok(t.description, `${t.name} has no description`);
    }
  });

  await check("write_file and read_document round-trip a text file under a relative path", async () => {
    const r = await call("write_file", { path: "notes/a.txt", content: "first line\nTOKEN-RT\n" });
    assert.ok(!r.isError, text(r));
    assert.equal(await readFile(path.join(root, "notes", "a.txt"), "utf8"), "first line\nTOKEN-RT\n");
    const back = await call("read_document", { path: "notes/a.txt" });
    assert.ok(!back.isError, text(back));
    assert.match(text(back), /TOKEN-RT/);
  });

  await check("edit_file replaces one exact snippet, and refuses a missing or ambiguous one", async () => {
    await writeFile(path.join(root, "e.txt"), "alpha beta\nbeta gamma\n");
    const one = await call("edit_file", { path: "e.txt", old_string: "alpha", new_string: "ALPHA" });
    assert.ok(!one.isError, text(one));
    assert.equal(await readFile(path.join(root, "e.txt"), "utf8"), "ALPHA beta\nbeta gamma\n");
    const many = await call("edit_file", { path: "e.txt", old_string: "beta", new_string: "B" });
    assert.ok(many.isError, "an ambiguous snippet was replaced");
    assert.match(text(many), /2/, "the refusal does not say how many matches there were");
    const none = await call("edit_file", { path: "e.txt", old_string: "nowhere", new_string: "x" });
    assert.ok(none.isError, "a missing snippet was not refused");
    const all = await call("edit_file", { path: "e.txt", old_string: "beta", new_string: "B", replace_all: true });
    assert.ok(!all.isError, text(all));
    assert.equal(await readFile(path.join(root, "e.txt"), "utf8"), "ALPHA B\nB gamma\n");
    await writeFile(path.join(root, "crlf.txt"), "one\r\ntwo\r\n");
    const crlf = await call("edit_file", { path: "crlf.txt", old_string: "one\ntwo", new_string: "1\n2" });
    assert.ok(!crlf.isError, `a snippet written with LF did not match a CRLF file: ${text(crlf)}`);
    assert.equal(await readFile(path.join(root, "crlf.txt"), "utf8"), "1\r\n2\r\n", "the file lost its CRLF line endings");
  });

  await check("paths outside the workspace root are refused", async () => {
    const up = await call("write_file", { path: "../escape.txt", content: "x" });
    assert.ok(up.isError, "a ../ path was written");
    assert.ok(!existsSync(path.join(root, "..", "escape.txt")), "a file was written outside the root");
    await writeFile(path.join(outside, "secret.txt"), "OUTSIDE");
    assert.ok((await call("read_document", { path: path.join(outside, "secret.txt") })).isError, "an absolute path outside the root was read");
    assert.ok((await call("write_file", { path: path.join(outside, "new.txt"), content: "x" })).isError, "an absolute path outside the root was written");
  });

  await check("a symlink that points out of the root is refused", async () => {
    try {
      symlinkSync(outside, path.join(root, "link"), "dir");
    } catch (e) {
      if (needs(false, `symlinks (${e.code})`, "symlink escape")) return;
      return;
    }
    assert.ok((await call("read_document", { path: "link/secret.txt" })).isError, "a file was read through a symlink out of the root");
    assert.ok((await call("write_file", { path: "link/new.txt", content: "x" })).isError, "a file was written through a symlink out of the root");
    assert.ok(!existsSync(path.join(outside, "new.txt")));
  });

  // Codex keeps only the head and tail of a tool result over its 10K-token
  // budget, so a window stays under it and says where to read on at both ends.
  await check("a long document is cut, says so at both ends, and an offset reads on", async () => {
    const body = Array.from({ length: 5000 }, (_, i) => `line ${String(i).padStart(4, "0")}`).join("\n");
    await writeFile(path.join(root, "long.txt"), body);
    const first = text(await call("read_document", { path: "long.txt", max_chars: 1000 }));
    assert.ok(first.startsWith(`[characters 0-1000 of ${body.length}; call again with offset=1000 for the rest]`), `no hint at the top:\n${first.slice(0, 120)}`);
    assert.ok(first.includes(body.slice(0, 1000)), "the first part is not the start of the file");
    assert.match(first, new RegExp(`\\[truncated at 1000 of ${body.length} characters; call again with offset=1000\\]$`));
    const second = text(await call("read_document", { path: "long.txt", offset: 1000, max_chars: 1000 }));
    assert.ok(second.includes(body.slice(1000, 2000)), "offset did not read on from where the first part stopped");
    const whole = text(await call("read_document", { path: "long.txt" }));
    assert.match(whole, /offset=24000\]$/, "the default window is not 24000 characters");
    const asked = text(await call("read_document", { path: "long.txt", max_chars: 200000 }));
    assert.match(asked, /offset=30000\]$/, "a window over 30000 characters was not capped");
  });

  await check("edit_file refuses a file that is not UTF-8 rather than rewrite its bytes", async () => {
    const latin = Buffer.from("caf\xe9 menu\nline two\n", "latin1");
    await writeFile(path.join(root, "latin.txt"), latin);
    const r = await call("edit_file", { path: "latin.txt", old_string: "line two", new_string: "line 2" });
    assert.ok(r.isError, "a CP1252 file was edited as UTF-8");
    assert.match(text(r), /UTF-8/);
    assert.ok((await readFile(path.join(root, "latin.txt"))).equals(latin), "the file's bytes changed");
  });

  await check("a UTF-16 text file with a BOM is read as text", async () => {
    await writeFile(path.join(root, "ps5.txt"), Buffer.concat([Buffer.from([0xff, 0xfe]), Buffer.from("PS5-OUTPUT\r\n", "utf16le")]));
    const r = await call("read_document", { path: "ps5.txt" });
    assert.ok(!r.isError, text(r));
    assert.match(text(r), /PS5-OUTPUT/);
  });

  await check("edit_file keeps a CRLF file CRLF when the new text has LF", async () => {
    await writeFile(path.join(root, "mixed.txt"), "a();\r\nb();\r\n");
    const r = await call("edit_file", { path: "mixed.txt", old_string: "a();", new_string: "a();\nz();" });
    assert.ok(!r.isError, text(r));
    assert.equal(await readFile(path.join(root, "mixed.txt"), "utf8"), "a();\r\nz();\r\nb();\r\n");
  });

  await check("a binary file is refused, with a hint", async () => {
    await writeFile(path.join(root, "blob.bin"), Buffer.from([0x50, 0x4b, 0x00, 0x01, 0xff, 0x00]));
    const r = await call("read_document", { path: "blob.bin" });
    assert.ok(r.isError, "a binary file was returned as text");
    assert.match(text(r), /binary/i);
  });

  await check("a legacy Office format is refused by name", async () => {
    await writeFile(path.join(root, "old.doc"), Buffer.from([0xd0, 0xcf, 0x11, 0xe0]));
    const r = await call("read_document", { path: "old.doc" });
    assert.ok(r.isError);
    assert.match(text(r), /\.doc/);
  });

  await check("protocol errors: an unknown tool, an unknown method, a line that is not JSON", async () => {
    const tool = await rpc("tools/call", { name: "no_such_tool", arguments: {} });
    assert.equal(tool.error?.code, -32602, `an unknown tool answered ${JSON.stringify(tool)}`);
    assert.equal((await rpc("no/such/method", {})).error?.code, -32601);
    send("{not json");
    const parse = await nextReply((r) => r.id === null);
    assert.equal(parse.error?.code, -32700);
    assert.deepEqual((await rpc("ping")).result, {}, "the server stopped after a bad line");
  });

  await check("a client that closes stdin still gets every reply it asked for", async () => {
    const once = spawn(process.execPath, [serverPath, "--root", root], { cwd: root, stdio: ["pipe", "pipe", "pipe"] });
    let out = "";
    once.stdout.on("data", (d) => (out += d));
    const done = new Promise((resolve) => once.on("exit", resolve));
    once.stdin.end([
      { jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2025-06-18" } },
      { jsonrpc: "2.0", id: 2, method: "tools/list" },
      { jsonrpc: "2.0", id: 3, method: "tools/call", params: { name: "read_document", arguments: { path: "long.txt", max_chars: 10 } } },
    ].map((m) => JSON.stringify(m)).join("\n") + "\n");
    await done;
    const ids = out.trim().split("\n").filter(Boolean).map((l) => JSON.parse(l).id).sort();
    assert.deepEqual(ids, [1, 2, 3], `replies lost when stdin closed: ${out}`);
  });

  if (needs(haveDocs, "mammoth, exceljs, jszip, turndown and @joplin/turndown-plugin-gfm", "documents")) {
    await check("a .docx comes back as Markdown, tables included", async () => {
      await writeFile(path.join(root, "memo.docx"), await zip({
        "[Content_Types].xml": '<?xml version="1.0" encoding="UTF-8"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/></Types>',
        "_rels/.rels": rels([["rId1", "officeDocument", "word/document.xml"]]),
        "word/document.xml": `<w:document ${W}><w:body><w:p><w:r><w:t>DOCX-TOKEN-1</w:t></w:r></w:p><w:tbl><w:tr>${cell("Name")}${cell("Leaving")}</w:tr><w:tr>${cell("Ada")}${cell("yes")}</w:tr></w:tbl></w:body></w:document>`,
      }));
      const r = await call("read_document", { path: "memo.docx" });
      assert.ok(!r.isError, text(r));
      assert.match(text(r), /DOCX-TOKEN-1/);
      assert.match(text(r), /\|\s*Ada\s*\|\s*yes\s*\|/, `the table did not come back as a Markdown table:\n${text(r)}`);
    });

    await check("an .xlsx comes back sheet by sheet, with dates and formula results", async () => {
      const book = new ExcelJS.Workbook();
      const budget = book.addWorksheet("Budget");
      budget.addRow(["Item", "Due", "Total"]);
      budget.addRow(["laptop", new Date(Date.UTC(2026, 9, 1)), { formula: "2*21", result: 42 }]);
      book.addWorksheet("Other").addRow(["XLSX-OTHER"]);
      await book.xlsx.writeFile(path.join(root, "book.xlsx"));
      const all = text(await call("read_document", { path: "book.xlsx" }));
      assert.match(all, /## Sheet: Budget/);
      assert.match(all, /\|\s*Item\s*\|\s*Due\s*\|\s*Total\s*\|/);
      assert.match(all, /\|\s*laptop\s*\|\s*2026-10-01\s*\|\s*42\s*\|/, `a date or a formula result is wrong:\n${all}`);
      assert.match(all, /XLSX-OTHER/);
      const one = text(await call("read_document", { path: "book.xlsx", sheet: "Other" }));
      assert.match(one, /XLSX-OTHER/);
      assert.doesNotMatch(one, /laptop/, "sheet did not limit the result to that sheet");

      const big = new ExcelJS.Workbook();
      const rows = big.addWorksheet("Rows");
      for (let i = 0; i < 2001; i++) rows.addRow([`r${i}`]);
      await big.xlsx.writeFile(path.join(root, "rows.xlsx"));
      assert.match(text(await call("read_document", { path: "rows.xlsx", max_chars: 30000 })), /only the first 2000 rows/,
        "a sheet one row past the cap was cut without saying so");
    });

    await check("a .pptx comes back in slide order with speaker notes", async () => {
      await writeFile(path.join(root, "deck.pptx"), await zip({
        "[Content_Types].xml": '<?xml version="1.0" encoding="UTF-8"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="xml" ContentType="application/xml"/></Types>',
        "ppt/presentation.xml": `<p:presentation ${P}><p:sldIdLst><p:sldId id="256" r:id="rId2"/><p:sldId id="257" r:id="rId1"/></p:sldIdLst></p:presentation>`,
        "ppt/_rels/presentation.xml.rels": rels([["rId1", "slide", "slides/slide1.xml"], ["rId2", "slide", "slides/slide2.xml"]]),
        "ppt/slides/slide1.xml": slide("SHOWN-SECOND"),
        "ppt/slides/slide2.xml": slide("SHOWN-FIRST", "Fish &amp; chips"),
        "ppt/slides/_rels/slide2.xml.rels": rels([["rId9", "notesSlide", "../notesSlides/notesSlide1.xml"]]),
        "ppt/notesSlides/notesSlide1.xml": `<p:notes ${P}><p:cSld><p:spTree><p:sp><p:txBody><a:p><a:r><a:t>NOTES-TOKEN</a:t></a:r></a:p></p:txBody></p:sp></p:spTree></p:cSld></p:notes>`,
      }));
      const t = text(await call("read_document", { path: "deck.pptx" }));
      const at = ["## Slide 1", "SHOWN-FIRST", "Fish & chips", "NOTES-TOKEN", "## Slide 2", "SHOWN-SECOND"].map((s) => t.indexOf(s));
      assert.ok(at.every((p, i) => p >= 0 && (i === 0 || p > at[i - 1])), `slides out of order, or text or notes missing (${at}):\n${t}`);
      const two = text(await call("read_document", { path: "deck.pptx", pages: "2" }));
      assert.match(two, /SHOWN-SECOND/);
      assert.doesNotMatch(two, /SHOWN-FIRST/, "pages did not pick the slide");
    });

    await check("a .pptx whose parts are named by absolute paths is read", async () => {
      await writeFile(path.join(root, "abs.pptx"), await zip({
        "[Content_Types].xml": '<?xml version="1.0" encoding="UTF-8"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="xml" ContentType="application/xml"/></Types>',
        "ppt/presentation.xml": `<p:presentation ${P}><p:sldIdLst><p:sldId id="256" r:id="rId1"/></p:sldIdLst></p:presentation>`,
        "ppt/_rels/presentation.xml.rels": rels([["rId1", "slide", "/ppt/slides/slide1.xml"]]),
        "ppt/slides/slide1.xml": slide("ABSOLUTE-SLIDE"),
        "ppt/slides/_rels/slide1.xml.rels": rels([["rId9", "notesSlide", "/ppt/notesSlides/notesSlide1.xml"]]),
        "ppt/notesSlides/notesSlide1.xml": `<p:notes ${P}><p:cSld><p:spTree><p:sp><p:txBody><a:p><a:r><a:t>ABSOLUTE-NOTES</a:t></a:r></a:p></p:txBody></p:sp></p:spTree></p:cSld></p:notes>`,
      }));
      const t = text(await call("read_document", { path: "abs.pptx" }));
      assert.match(t, /ABSOLUTE-SLIDE/, `a slide named by an absolute path read as empty:\n${t}`);
      assert.match(t, /ABSOLUTE-NOTES/, "notes named by an absolute path were lost");
    });
  }

  if (needs(havePoppler, "poppler-utils (pdftotext, pdftoppm, pdfinfo)", "pdf")) {
    await writeFile(path.join(root, "two.pdf"), makePdf(["PAGE-ONE-TOKEN", "PAGE-TWO-TOKEN"]));
    await writeFile(path.join(root, "scan.pdf"), makePdf([null]));

    await check("a .pdf comes back page by page, and pages picks some", async () => {
      const all = text(await call("read_document", { path: "two.pdf" }));
      assert.ok(all.indexOf("## Page 1") < all.indexOf("PAGE-ONE-TOKEN") && all.indexOf("PAGE-ONE-TOKEN") < all.indexOf("## Page 2")
        && all.indexOf("## Page 2") < all.indexOf("PAGE-TWO-TOKEN"), `pages out of order:\n${all}`);
      assert.match(all, /2 pages/);
      const second = text(await call("read_document", { path: "two.pdf", pages: "2" }));
      assert.match(second, /PAGE-TWO-TOKEN/);
      assert.doesNotMatch(second, /PAGE-ONE-TOKEN/);
    });

    await check("a .pdf with no text layer points at render_pages", async () => {
      const r = await call("read_document", { path: "scan.pdf" });
      assert.match(text(r), /render_pages/);
    });

    await check("render_pages returns each page as a PNG image", async () => {
      const r = await call("render_pages", { path: "two.pdf", pages: "1-2", dpi: 72 });
      assert.ok(!r.isError, text(r));
      const images = r.content.filter((c) => c.type === "image");
      assert.equal(images.length, 2);
      for (const img of images) {
        assert.equal(img.mimeType, "image/png");
        const png = Buffer.from(img.data, "base64");
        assert.equal(png.subarray(1, 4).toString("ascii"), "PNG");
        assert.ok(png.readUInt32BE(16) > 100, "the rendered page is implausibly narrow");
      }
      assert.match(text(r), /page 1/i);
      const tooMany = await call("render_pages", { path: "two.pdf", pages: "1-9" });
      assert.ok(!tooMany.isError, "pages past the end were an error rather than clipped");
      assert.equal(tooMany.content.filter((c) => c.type === "image").length, 2);
      assert.ok((await call("render_pages", { path: "notes/a.txt" })).isError, "a text file was rendered");
    });
  }

  if (skipped.length) console.log(`SKIP: ${skipped.join("; ")}`);
  if (failures.length) assert.fail(`${failures.length} case(s) failed:\n- ${failures.join("\n- ")}`);
} catch (e) {
  if (serverErr) console.error(`server stderr:\n${serverErr}`);
  throw e;
} finally {
  // Windows will not remove a folder that a running process has as its cwd.
  if (exited === null) await new Promise((resolve) => { server.once("exit", resolve); server.kill(); });
  await rm(root, { recursive: true, force: true, maxRetries: 5 });
  await rm(outside, { recursive: true, force: true, maxRetries: 5 });
}

console.log("workspace-mcp: tools and confinement verified");
