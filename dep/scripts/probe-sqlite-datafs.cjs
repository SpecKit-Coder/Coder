'use strict';
// Runs inside the container under test; dep/scripts/probe-sqlite-datafs.sh is the driver.
// Roles: info, prepare, writer, reader, cycles. Output lines are tab-separated and tagged
// (INFO, ROW, READER, NOTE) so the bash side can build a table without a JSON parser.
const fs = require('node:fs');
const path = require('node:path');
const { spawn, execFileSync } = require('node:child_process');
const Database = require('better-sqlite3');

const BATCH = 40;
const PAD = 'x'.repeat(256);
const SYNC = process.env.PROBE_SYNC || 'FULL';
const BUSY_TIMEOUT_MS = 5000;

const args = process.argv.slice(2);
const role = args[0];
const opt = (name, fallback) => {
  const i = args.indexOf(`--${name}`);
  return i > 0 && i + 1 < args.length ? args[i + 1] : fallback;
};
const file = opt('db', '/data/vision/probe/vision.db');
const mode = opt('mode', 'wal');

const sleep = (ms) => Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);
const codeOf = (e) => (e && e.code) || 'UNKNOWN';
const tally = (t, code) => { t[code] = (t[code] || 0) + 1; };
const fmt = (t) => {
  const keys = Object.keys(t).sort();
  return keys.length ? keys.map((k) => `${k}=${t[k]}`).join(' ') : '-';
};
const out = (...cols) => process.stdout.write(`${cols.join('\t')}\n`);

function mountFacts(dir) {
  const st = fs.statfsSync(dir);
  let statName = '?';
  try {
    statName = execFileSync('stat', ['-f', '-c', '%T', dir], { encoding: 'utf8' }).trim();
  } catch { /* busybox stat has no -f -c */ }
  let fstype = '?';
  let source = '?';
  for (const line of fs.readFileSync('/proc/self/mountinfo', 'utf8').split('\n')) {
    const [head, tail] = line.split(' - ');
    if (!tail || head.split(' ')[4] !== dir) continue;
    [fstype, source] = tail.split(' ');
  }
  return { type: `0x${Number(st.type).toString(16)}`, statName, fstype, source };
}

function prepare() {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  let db;
  try {
    db = new Database(file, { timeout: BUSY_TIMEOUT_MS });
    const got = String(db.pragma(`journal_mode = ${mode}`, { simple: true })).toLowerCase();
    db.exec('CREATE TABLE IF NOT EXISTS rows (batch INTEGER NOT NULL, seq INTEGER NOT NULL, pad TEXT NOT NULL, PRIMARY KEY (batch, seq))');
    return { effective: got, error: '' };
  } catch (e) {
    return { effective: 'error', error: `${codeOf(e)}: ${e.message}` };
  } finally {
    if (db) db.close();
  }
}

function verify(ackedTop) {
  const v = { integrity: '', rows: 0, issues: [] };
  let db;
  try {
    db = new Database(file, { timeout: BUSY_TIMEOUT_MS });
    v.integrity = db.pragma('integrity_check').map((r) => r.integrity_check).join('; ');
    const t = db.prepare('SELECT COUNT(*) AS c, COUNT(DISTINCT batch) AS d, COALESCE(MAX(batch), 0) AS m FROM rows').get();
    const torn = db.prepare('SELECT COUNT(*) AS n FROM (SELECT batch FROM rows GROUP BY batch HAVING COUNT(*) <> ?)').get(BATCH).n;
    v.rows = t.c;
    if (torn) v.issues.push(`${torn} torn batch(es)`);
    if (t.d !== t.m) v.issues.push(`gap: ${t.d} batches, top ${t.m}`);
    if (t.m < ackedTop) v.issues.push(`acknowledged commit lost: top ${t.m} < ${ackedTop}`);
  } catch (e) {
    v.integrity = `${codeOf(e)}: ${e.message}`;
  } finally {
    if (db) db.close();
  }
  return v;
}

function writer() {
  const emit = (s) => fs.writeSync(1, `${s}\n`);
  let db;
  try {
    db = new Database(file, { timeout: BUSY_TIMEOUT_MS });
    db.pragma(`synchronous = ${SYNC}`);
    // The default (1000 pages) never checkpoints in a run this small, and a kill during a
    // checkpoint is the WAL case most likely to fail.
    db.pragma('wal_autocheckpoint = 16');
    const next = db.prepare('SELECT COALESCE(MAX(batch), 0) + 1 AS n FROM rows');
    const ins = db.prepare('INSERT INTO rows (batch, seq, pad) VALUES (?, ?, ?)');
    let batch = next.get().n;
    for (;;) {
      try {
        db.exec('BEGIN IMMEDIATE');
        for (let i = 0; i < BATCH / 2; i++) ins.run(batch, i, PAD);
        emit(`M ${batch}`);
        // Keeps the transaction open long enough for the driver's kill to land inside it.
        sleep(2);
        for (let i = BATCH / 2; i < BATCH; i++) ins.run(batch, i, PAD);
        db.exec('COMMIT');
        emit(`C ${batch}`);
        batch += 1;
      } catch (e) {
        emit(`E ${codeOf(e)}`);
        try { db.exec('ROLLBACK'); } catch { /* no transaction was open */ }
        sleep(20);
        batch = next.get().n;
      }
    }
  } catch (e) {
    emit(`F ${codeOf(e)}`);
    process.exit(3);
  }
}

function reader() {
  const stats = { reads: 0, torn: 0, errors: {} };
  let db = null;
  let stopping = false;
  const open = () => {
    try {
      db = new Database(file, { timeout: BUSY_TIMEOUT_MS });
    } catch (e) {
      tally(stats.errors, codeOf(e));
      db = null;
    }
  };
  const finish = () => {
    if (db) db.close();
    const v = verify(0);
    out('READER', stats.reads, stats.torn, fmt(stats.errors), v.integrity === 'ok' ? 'ok' : v.integrity, v.rows);
    process.exit(0);
  };
  const tick = () => {
    if (stopping) return finish();
    if (!db) open();
    if (db) {
      try {
        const r = db.prepare('SELECT COUNT(*) AS c, COALESCE(MAX(batch), 0) AS m FROM rows').get();
        stats.reads += 1;
        if (r.c !== r.m * BATCH) stats.torn += 1;
      } catch (e) {
        tally(stats.errors, codeOf(e));
        if (/CORRUPT|NOTADB|IOERR/.test(codeOf(e))) { db.close(); db = null; }
      }
    }
    return setTimeout(tick, 1);
  };
  process.on('SIGTERM', () => { stopping = true; });
  while (!fs.existsSync(file)) sleep(50);
  tick();
}

function bench(seconds) {
  const benchFile = path.join(path.dirname(file), 'bench.db');
  const db = new Database(benchFile);
  db.pragma(`journal_mode = ${mode}`);
  db.pragma(`synchronous = ${SYNC}`);
  db.exec('CREATE TABLE rows (batch INTEGER, seq INTEGER, pad TEXT)');
  const ins = db.prepare('INSERT INTO rows VALUES (?, ?, ?)');
  const end = Date.now() + seconds * 1000;
  let tx = 0;
  const start = Date.now();
  while (Date.now() < end) {
    db.exec('BEGIN');
    for (let i = 0; i < BATCH; i++) ins.run(tx, i, PAD);
    db.exec('COMMIT');
    tx += 1;
  }
  const rate = (tx / ((Date.now() - start) / 1000)).toFixed(0);
  db.close();
  for (const suffix of ['', '-wal', '-shm', '-journal']) fs.rmSync(benchFile + suffix, { force: true });
  return rate;
}

function runWriter(cycle) {
  return new Promise((resolve) => {
    const child = spawn(process.execPath, [__filename, 'writer', '--db', file], { stdio: ['ignore', 'pipe', 'inherit'] });
    const byTimer = cycle % 2 === 0;
    const target = 2 + Math.floor(Math.random() * 24);
    const errors = {};
    let buffered = '';
    let markers = 0;
    let acked = 0;
    let inTx = false;
    let killTimer = null;
    let killed = false;
    let fatal = '';
    const kill = () => {
      if (killed) return;
      killed = true;
      child.kill('SIGKILL');
    };
    const guard = setTimeout(kill, 15000);
    child.stdout.on('data', (chunk) => {
      buffered += chunk;
      let nl;
      while ((nl = buffered.indexOf('\n')) >= 0) {
        const [tag, arg] = buffered.slice(0, nl).split(' ');
        buffered = buffered.slice(nl + 1);
        if (tag === 'M') {
          inTx = true;
          markers += 1;
          if (!byTimer && markers >= target) kill();
          if (byTimer && !killTimer) killTimer = setTimeout(kill, 10 + Math.random() * 150);
        } else if (tag === 'C') {
          inTx = false;
          acked = Number(arg);
        } else if (tag === 'E') {
          tally(errors, arg);
          inTx = false;
        } else if (tag === 'F') {
          fatal = arg;
        }
      }
    });
    child.on('exit', (code, signal) => {
      clearTimeout(guard);
      clearTimeout(killTimer);
      resolve({ acked, inTx, errors, fatal, unexpectedExit: signal !== 'SIGKILL' });
    });
  });
}

function startReader() {
  const child = spawn(process.execPath, [__filename, 'reader', '--db', file], { stdio: ['ignore', 'pipe', 'inherit'] });
  let text = '';
  child.stdout.on('data', (c) => { text += c; });
  const exited = new Promise((resolve) => child.on('exit', resolve));
  return {
    async stop() {
      child.kill('SIGTERM');
      const timer = setTimeout(() => child.kill('SIGKILL'), 20000);
      await exited;
      clearTimeout(timer);
      const line = text.split('\n').find((l) => l.startsWith('READER\t'));
      return line ? line.split('\t').slice(1) : ['0', '0', 'reader produced no summary', 'no', '-1'];
    },
  };
}

async function cycles() {
  const label = opt('label', '?');
  const scenario = opt('scenario', 'same-container');
  const count = Number(opt('cycles', '25'));
  const benchSeconds = Number(opt('bench', '0'));
  const prep = prepare();
  const notes = [];
  if (prep.error) notes.push(`prepare: ${prep.error}`);
  let tps = '-';
  let integrityFail = 0;
  let issues = 0;
  let midTx = 0;
  let rows = 0;
  let ackedTop = 0;
  const writerErrors = {};
  let local = null;
  if (!prep.error) {
    if (benchSeconds > 0) tps = bench(benchSeconds);
    if (opt('local-reader', 'no') === 'yes') local = startReader();
    for (let i = 1; i <= count; i++) {
      const r = await runWriter(i);
      if (r.unexpectedExit) notes.push(`cycle ${i}: writer ended by itself (${r.fatal || 'no code'})`);
      if (r.inTx) midTx += 1;
      ackedTop = Math.max(ackedTop, r.acked);
      for (const k of Object.keys(r.errors)) writerErrors[k] = (writerErrors[k] || 0) + r.errors[k];
      const v = verify(ackedTop);
      rows = v.rows;
      if (v.integrity !== 'ok') { integrityFail += 1; notes.push(`cycle ${i}: integrity_check: ${v.integrity}`); }
      if (v.issues.length) { issues += 1; notes.push(`cycle ${i}: ${v.issues.join(', ')}`); }
    }
  }
  const rd = local ? await local.stop() : [];
  out('ROW', label, mode, scenario, prep.effective, prep.error ? 0 : count, midTx, integrityFail, issues,
    fmt(writerErrors), tps, rows, ...rd);
  for (const n of notes) out('NOTE', `${label}/${mode}/${scenario}`, n);
}

if (role === 'info') {
  const dir = path.dirname(file);
  const m = mountFacts(dir);
  const mem = new Database(':memory:');
  out('INFO', m.type, m.statName, m.fstype, m.source,
    mem.prepare('SELECT sqlite_version() AS v').get().v, require('better-sqlite3/package.json').version);
} else if (role === 'prepare') {
  const p = prepare();
  out('PREPARE', p.effective, p.error || '-');
} else if (role === 'writer') {
  writer();
} else if (role === 'reader') {
  reader();
} else if (role === 'cycles') {
  cycles();
} else {
  process.stderr.write(`unknown role: ${role}\n`);
  process.exit(2);
}
