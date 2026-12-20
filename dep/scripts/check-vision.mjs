import { spawnSync } from 'node:child_process';
import { existsSync, readdirSync, readFileSync, statSync, writeFileSync } from 'node:fs';
import path from 'node:path';
import process from 'node:process';
import { fileURLToPath } from 'node:url';
import { gzipSync } from 'node:zlib';

const usage = 'usage: node check-vision.mjs [--root REPOSITORY_ROOT] [--budgets [--update]]';

const DEPENDENCY_FIELDS = ['dependencies', 'devDependencies', 'peerDependencies', 'optionalDependencies'];
const SKIPPED_DIRECTORIES = new Set(['node_modules', 'dist', 'coverage', 'test-results', 'playwright-report']);
const SOURCE_FILE = /\.(?:[cm]?[jt]s|[jt]sx)$/;

// Twin of vision/tooling/eslint/src/boundaries.js: the lint sees one file at a time, this sees
// the whole tree, and a direction changed in only one of them should fail here first.
const PROTOTYPE = {
  pattern: /(^|\/)(vision-)?prototype(\/|$)/,
  message: 'prototype/ is a frozen reference: copy code out of it, never import it.',
};
const WEB_TO_SERVER = {
  pattern: /^@vision\/(server|db)(\/|$)/,
  message: 'apps/web reaches server code only through @vision/models types.',
};
const SERVER_TO_WEB = {
  pattern: /^@vision\/web(\/|$)/,
  message: 'apps/server never imports apps/web.',
};
const BOUNDARY_SCOPES = [
  { prefix: '', forbidden: [PROTOTYPE] },
  { prefix: 'apps/web/', forbidden: [WEB_TO_SERVER] },
  { prefix: 'apps/server/', forbidden: [SERVER_TO_WEB] },
];

// Twin of vision/tooling/eslint/src/fs-writes.js, kept separate on purpose: the lint can be
// reconfigured or switched off for a file, and this reads the whole tree regardless. The names
// and the writers are compared between the two by vision/tooling/eslint/src/fs-writes.test.ts.
const FS_MODULES = new Set(['fs', 'node:fs', 'fs/promises', 'node:fs/promises']);
const FS_WRITE_VERBS = [
  'appendFile',
  'chmod',
  'chown',
  'copyFile',
  'cp',
  'fchmod',
  'fchown',
  'fdatasync',
  'fsync',
  'ftruncate',
  'futimes',
  'lchmod',
  'lchown',
  'link',
  'lutimes',
  'mkdir',
  'mkdtemp',
  'mkdtempDisposable',
  'open',
  'rename',
  'rm',
  'rmdir',
  'symlink',
  'truncate',
  'unlink',
  'utimes',
  'write',
  'writeFile',
  'writev',
];
const FS_WRITE_NAMES = new Set([
  ...FS_WRITE_VERBS,
  ...FS_WRITE_VERBS.map((verb) => `${verb}Sync`),
  'createWriteStream',
  'WriteStream',
  'FileWriteStream',
  'Utf8Stream',
  'promises',
]);
const FS_WRITERS = ['apps/server/src/services/source/', 'apps/server/src/services/platform/boot/data-dirs.ts'];
const TEST_FILE = /\.test\.[cm]?[jt]sx?$/;

// The web app's stylesheets. Legacy per-area files are the ported prototype's and only ever leave the
// list; each one wraps itself in `@layer components` so a Tailwind utility (layer utilities) beats it.
// The foundation files are the ones that are not legacy: the Tailwind entry (the tokens it maps live
// in packages/ui, outside this root).
const CSS_ROOT = 'apps/web/src';
const CSS_LIST = 'apps/web/legacy-css.json';
const LEGACY_LAYER = 'components';

// The themes of the token file, the single source of the token sets in @vision/ui. Tokens a theme
// block omits fall back to the dark block, as they do in the browser, so a theme is checked with those
// inherited values in place.
const TOKEN_FILES = ['packages/ui/src/tokens.css'];
const THEMES = ['dark', 'light', 'high-contrast'];
const TEXT_TOKENS = ['--fg', '--muted', '--subtle'];
const MIN_CONTRAST = 4.5;
// Every opaque colour token has a role here and a token without one fails, so a new colour gets a
// decision. A surface is a background that text is set on directly: the workbench regions, tabs,
// widgets, menus, inputs, cards, the canvas backdrop, secondary buttons and list rows (hover, selected,
// selected without focus). Text descendants of a selected row keep their own muted or subtle colour,
// which is why the list rows are surfaces for all three text tokens.
const SURFACE_TOKENS = [
  '--editor-bg',
  '--sidebar-bg',
  '--activity-bg',
  '--titlebar-bg',
  '--statusbar-bg',
  '--panel-bg',
  '--tab-inactive-bg',
  '--tab-active-bg',
  '--widget-bg',
  '--menu-bg',
  '--input-bg',
  '--card-bg',
  '--card-bg-2',
  '--canvas-bg',
  '--button-secondary',
  '--list-hover',
  '--list-active',
  '--list-inactive-active',
];
// The hover fill of a secondary button carries its --fg label; the only muted text drawn on it is the
// disabled send button, which WCAG 1.4.3 exempts. Measured: --muted there is 5.32:1 in dark, 4.64:1 in
// light and 6.72:1 in high contrast, --subtle 4.23:1 in dark and 3.58:1 in light.
const FG_ONLY_SURFACES = ['--button-secondary-hover'];
// A foreground drawn on one known fill, checked in every theme: badge, button and accent labels (a
// literal #fff until the high-contrast theme turned their fills cyan and light red) and the code
// gutter's line numbers, which sit on the editor background (dark measured 3.59:1 before it was
// raised). The error, running and review fills are their own tokens because --error, --st-running and
// --st-review are also text colours: white on them was MEASURED 3.35:1, 3.07:1 and 3.03:1 in dark.
const COLOUR_PAIRS = [
  ['--badge-fg', '--badge-bg'],
  ['--on-accent', '--accent'],
  ['--on-accent', '--accent-hover'],
  ['--on-accent', '--activity-badge-bg'],
  ['--on-accent', '--error-fill'],
  ['--on-accent', '--running-fill'],
  ['--on-accent', '--review-fill'],
  ['--list-active-fg', '--list-active'],
  ['--line-number', '--editor-bg'],
  ['--line-number-active', '--editor-bg'],
];
// Code text is drawn on the translucent diff fills, which sit on the editor background in the editor,
// the agents review and the chat edit cards; the strong fills mark changed words on top of the base
// fill, and in the search replace preview on the sidebar. A surface is its layers composited in order.
const DIFF_SURFACES = ['add', 'del'].flatMap((side) => [
  { layers: ['--editor-bg', `--diff-${side}-bg`], texts: ['--fg', '--line-number'], syntax: true },
  { layers: ['--editor-bg', `--diff-${side}-bg`, `--diff-${side}-strong`], texts: ['--fg'], syntax: true },
  { layers: ['--sidebar-bg', `--diff-${side}-strong`], texts: ['--fg'], syntax: false },
]);
const SYNTAX_PREFIX = '--syn-';
// Status, agent status and git colours label file names, counts, tabs and roster rows, and keep their
// colour when the row is hovered or selected, so each one is held to every surface; a trailing * is a
// prefix. MEASURED before this check: --git-deleted 3.87:1 on the dark sidebar, --error 3.56:1 on the
// high-contrast selected row.
const STATUS_TEXT_TOKENS = ['--error', '--warning', '--success', '--info', '--st-*', '--git-*'];
// Opaque colours this rule does not check, by role; a trailing * is a prefix.
const UNCHECKED_COLOURS = [
  // text in other colours: emphasis and syntax
  '--fg-strong',
  '--syn-*',
  // fills under code text, whose own colours are syntax colours
  '--selection',
  '--selection-inactive',
  '--current-line',
  // borders, icons, indicators and markers
  '--input-border',
  '--canvas-dot',
  '--border',
  '--border-strong',
  '--sash-hover',
  '--focus',
  '--activity-active',
  '--activity-inactive',
  '--activity-indicator',
  '--tab-active-border-top',
  '--current-line-border',
  '--indent-guide',
  '--diff-gutter-*',
  '--ico-*',
  '--mark-*',
];

// One tRPC link per router (XR-28): apps/web/src/transport/router-modes.json marks each router real or
// mock. A real router is mounted by the server and implements every procedure of its contract; a
// mock router has its contract in @vision/models, a handler in the web app and a key in mockRouters.
// Every router of contractRouter has a mode, since the client answers an unlisted one as a mock. The
// first four are real by decision.
const ROUTER_MODES_FILE = 'apps/web/src/transport/router-modes.json';
const ROUTER_MODES = new Set(['real', 'mock']);
const REAL_ROUTERS = ['system', 'settings', 'workbench', 'capabilities'];
const CONTRACT_DIRECTORY = 'packages/models/src';
const SERVER_ROUTERS_DIRECTORY = 'apps/server/src/routers';
const MOCK_HANDLERS_DIRECTORY = 'apps/web/src/transport/mock';
const CONTRACT_ROUTER_FILE = `${CONTRACT_DIRECTORY}/contract.ts`;
const MOCK_ROUTERS_FILE = `${MOCK_HANDLERS_DIRECTORY}/routers.ts`;

const DB_DIRECTORY = 'packages/db';
const DB_SCHEMA_FILE = `${DB_DIRECTORY}/src/schema.ts`;
const TABLE_OWNERS_FILE = `${DB_DIRECTORY}/src/table-owners.ts`;
const MIGRATIONS_DIRECTORY = `${DB_DIRECTORY}/drizzle`;
const MIGRATIONS_JOURNAL = `${MIGRATIONS_DIRECTORY}/meta/_journal.json`;
const SETTINGS_FILE = `${CONTRACT_DIRECTORY}/settings.ts`;
const ENV_DIRECTORY = 'apps/server/src/services/platform/config';
const ENV_SCHEMA_FILE = `${ENV_DIRECTORY}/env-schema.ts`;
const ENV_HELP_FILE = `${ENV_DIRECTORY}/env-help.ts`;
const KNIP_CONFIG = 'knip.json';
const KNIP_PACKAGE = 'node_modules/knip/package.json';
// Budgets (--budgets): vision/budgets.json holds the prototype baseline and, beside it, what the built
// web app measured and the limit for each figure, which is the measurement plus 10 %. The sizes are read
// from apps/web/dist, where index.html decides what is initial. Time to interactive is the median of
// cold loads to the vision:ready mark, taken by tooling/e2e/src/budgets.spec.ts, which prints it as a
// VISION_TTI line. A median over its limit is measured again, up to TTI_ATTEMPTS in all, because load
// on the machine slows a run without the app having regressed; a real regression is over every time.
// --update takes both measurements again and rewrites the measured and limit figures.
const BUDGETS_FILE = 'budgets.json';
const DIST_DIRECTORY = 'apps/web/dist';
const BUDGET_SIZES = ['initialJs', 'largestLazyJs', 'initialCss'];
const SIZE_FIELDS = ['bytes', 'gzipBytes'];
const HEADROOM = { numerator: 11, denominator: 10 };
const TTI_BIN = 'tooling/e2e/node_modules/.bin/playwright';
const TTI_LINE = 'VISION_TTI ';
const TTI_ATTEMPTS = 3;
const TTI_ARGS = ['test', '--config', 'tooling/e2e', 'budgets', '--workers=1'];
const BUDGETS_METHOD =
  'Sizes are read from the built apps/web/dist: index.html names the initial files (script, modulepreload, stylesheet) and every other file under assets/ is lazy; gzip is zlib level 6. tti.medianMs is the median of cold loads of the built app on a local server, from navigation start to the vision:ready mark (tooling/e2e/src/budgets.spec.ts). Each limit is its measurement plus 10 %, rounded up. Refresh both with: cd vision && corepack pnpm build && node ../dep/scripts/check-vision.mjs --budgets --update';
const PROCEDURE_ENDS = new Set(['query', 'mutation', 'subscription']);

const CONTROL_WORDS = new Set(['if', 'while', 'for', 'with']);
const REGEX_PRECEDING_WORDS = new Set([
  'return', 'typeof', 'instanceof', 'in', 'of', 'new', 'delete', 'void', 'throw', 'case', 'do', 'else', 'yield', 'await',
]);

function posix(relativePath) {
  return relativePath.split(path.sep).join('/');
}

function isDirectory(candidate) {
  try {
    return statSync(candidate).isDirectory();
  } catch {
    return false;
  }
}

function listDirectories(directory) {
  return readdirSync(directory, { withFileTypes: true })
    .filter((entry) => entry.isDirectory() && !entry.name.startsWith('.') && entry.name !== 'node_modules')
    .map((entry) => entry.name)
    .sort();
}

// tsc reads tsconfig.json as JSONC, so comments and trailing commas are legal there.
function stripJsonc(text) {
  let out = '';
  for (let i = 0; i < text.length; i++) {
    const c = text[i];
    if (c === '"') {
      let j = i + 1;
      while (j < text.length && text[j] !== '"') j += text[j] === '\\' ? 2 : 1;
      out += text.slice(i, j + 1);
      i = j;
    } else if (c === '/' && text[i + 1] === '/') {
      while (i + 1 < text.length && text[i + 1] !== '\n') i++;
    } else if (c === '/' && text[i + 1] === '*') {
      const end = text.indexOf('*/', i + 2);
      i = end === -1 ? text.length : end + 1;
    } else if (c === '}' || c === ']') {
      out = out.replace(/,(\s*)$/, '$1') + c;
    } else {
      out += c;
    }
  }
  return out;
}

function readJson(file) {
  if (!existsSync(file)) return { missing: true };
  try {
    return { value: JSON.parse(stripJsonc(readFileSync(file, 'utf8'))) };
  } catch (error) {
    return { error: error.message };
  }
}

function workspacePatterns(yaml) {
  const patterns = [];
  let inPackages = false;
  for (const raw of yaml.split(/\r?\n/)) {
    const line = raw.replace(/\s+#.*$/, '');
    if (line.trim() === '' || line.trim().startsWith('#')) continue;
    if (/^packages:\s*$/.test(line)) {
      inPackages = true;
      continue;
    }
    const item = /^\s*-\s*(.+?)\s*$/.exec(line);
    if (inPackages && item) patterns.push(item[1].replace(/^(['"])(.*)\1$/, '$2'));
    else if (!/^\s/.test(line)) inPackages = false;
  }
  return patterns;
}

function expandPattern(base, pattern) {
  let current = [base];
  for (const segment of pattern.split('/').filter(Boolean)) {
    if (segment === '**') throw new Error(`workspace pattern "${pattern}" uses **, which this check does not expand`);
    const next = [];
    for (const directory of current) {
      if (segment.includes('*')) {
        const escaped = segment.replace(/[.+?^${}()|[\]\\]/g, '\\$&').replace(/\*/g, '[^/]*');
        const matcher = new RegExp(`^${escaped}$`);
        for (const entry of listDirectories(directory)) {
          if (matcher.test(entry)) next.push(path.join(directory, entry));
        }
      } else if (isDirectory(path.join(directory, segment))) {
        next.push(path.join(directory, segment));
      }
    }
    current = next;
  }
  return current;
}

function discoverWorkspaces(vision) {
  const workspaceFile = path.join(vision, 'pnpm-workspace.yaml');
  const problems = [];
  if (!existsSync(workspaceFile)) return { workspaces: [], problems };
  const included = new Map();
  const excluded = new Set();
  for (const pattern of workspacePatterns(readFileSync(workspaceFile, 'utf8'))) {
    const negated = pattern.startsWith('!');
    const bare = negated ? pattern.slice(1) : pattern;
    let matches = [];
    try {
      matches = expandPattern(vision, bare);
    } catch (error) {
      problems.push(error.message);
    }
    for (const match of matches) {
      if (negated) {
        excluded.add(match);
        continue;
      }
      const looksLikeWorkspace = ['package.json', 'tsconfig.json', 'src'].some((name) =>
        existsSync(path.join(match, name)),
      );
      if (looksLikeWorkspace || !bare.includes('*')) included.set(match, true);
    }
  }
  const workspaces = [...included.keys()]
    .filter((directory) => !excluded.has(directory))
    .sort()
    .map((abs) => {
      const pkg = readJson(path.join(abs, 'package.json'));
      const tsconfig = readJson(path.join(abs, 'tsconfig.json'));
      return {
        abs,
        dir: posix(path.relative(vision, abs)),
        pkg: pkg.value,
        pkgState: pkg,
        tsconfig: tsconfig.value,
        tsconfigState: tsconfig,
      };
    });
  return { workspaces, problems };
}

function loadContext(repo) {
  const vision = path.join(repo, 'vision');
  const exists = isDirectory(vision);
  const { workspaces, problems } = exists ? discoverWorkspaces(vision) : { workspaces: [], problems: [] };
  return {
    repo,
    vision,
    exists,
    workspaces,
    problems,
    rootPackage: exists ? readJson(path.join(vision, 'package.json')) : { missing: true },
    rootTsconfig: exists ? readJson(path.join(vision, 'tsconfig.json')) : { missing: true },
  };
}

function shown(ctx, absolute) {
  return posix(path.relative(ctx.repo, absolute));
}

// A reference that resolves to the workspace's own directory is a split of its own tsconfig (a
// tsconfig.node.json beside it), not a dependency on another workspace.
function referencedDirectories(ctx, baseDirectory, tsconfig) {
  const directories = new Set();
  for (const reference of tsconfig.references ?? []) {
    if (typeof reference?.path !== 'string') continue;
    const target = path.resolve(baseDirectory, reference.path);
    const directory = target.endsWith('.json') ? path.dirname(target) : target;
    if (directory !== baseDirectory) directories.add(posix(path.relative(ctx.vision, directory)));
  }
  return directories;
}

function dependencyNames(pkg) {
  return DEPENDENCY_FIELDS.flatMap((field) => Object.keys(pkg?.[field] ?? {}));
}

function workspaceDependencies(workspace, byName) {
  const dirs = new Map();
  for (const name of dependencyNames(workspace.pkg)) {
    const target = byName.get(name);
    if (target) dirs.set(target.dir, name);
  }
  return dirs;
}

function indexByName(workspaces) {
  const byName = new Map();
  for (const workspace of workspaces) {
    if (typeof workspace.pkg?.name === 'string') byName.set(workspace.pkg.name, workspace);
  }
  return byName;
}

function findCycles(edges) {
  const state = new Map();
  const stack = [];
  const cycles = [];
  const visit = (node) => {
    state.set(node, 'open');
    stack.push(node);
    for (const next of edges.get(node) ?? []) {
      if (state.get(next) === 'open') cycles.push([...stack.slice(stack.indexOf(next)), next]);
      else if (!state.has(next)) visit(next);
    }
    stack.pop();
    state.set(node, 'done');
  };
  for (const node of edges.keys()) if (!state.has(node)) visit(node);
  return cycles;
}

// A quote in JSX text ("don't") must not swallow the rest of the file, so strings end at the line break.
function tokenize(source) {
  const tokens = [];
  const n = source.length;
  let line = 1;
  let i = 0;

  const skipQuoted = (start) => {
    const quote = source[start];
    let j = start + 1;
    while (j < n && source[j] !== quote && source[j] !== '\n') j += source[j] === '\\' ? 2 : 1;
    return source[j] === quote ? j + 1 : j;
  };
  const skipExpression = (start) => {
    let depth = 1;
    let j = start;
    while (j < n && depth > 0) {
      const ch = source[j];
      if (ch === '{') depth++;
      if (ch === '}') depth--;
      if (ch === '\n') line++;
      j = ch === '"' || ch === "'" ? skipQuoted(j) : ch === '`' ? skipTemplate(j) : j + 1;
    }
    return j;
  };
  const skipTemplate = (start) => {
    let j = start + 1;
    while (j < n && source[j] !== '`') {
      if (source[j] === '\\') j += 2;
      else if (source[j] === '$' && source[j + 1] === '{') j = skipExpression(j + 2);
      else {
        if (source[j] === '\n') line++;
        j++;
      }
    }
    return j + 1;
  };
  const controlParens = [];
  const regexAllowed = (previous) =>
    previous === undefined ||
    (previous.type === 'punct' && previous.value === ')' && previous.closesControl === true) ||
    (previous.type === 'punct' && !')]}<'.includes(previous.value)) ||
    (previous.type === 'word' && REGEX_PRECEDING_WORDS.has(previous.value));

  while (i < n) {
    const c = source[i];
    const next = source[i + 1];
    if (c === '\n') {
      line++;
      i++;
    } else if (/\s/.test(c)) {
      i++;
    } else if (c === '/' && next === '/') {
      while (i < n && source[i] !== '\n') i++;
    } else if (c === '/' && next === '*') {
      const end = source.indexOf('*/', i + 2);
      const stop = end === -1 ? n : end + 2;
      for (let k = i; k < stop; k++) if (source[k] === '\n') line++;
      i = stop;
    } else if (c === '"' || c === "'") {
      const end = skipQuoted(i);
      const closed = source[end - 1] === c && end - i >= 2;
      tokens.push({ type: 'string', value: source.slice(i + 1, closed ? end - 1 : end), line });
      i = end;
    } else if (c === '`') {
      const startLine = line;
      const end = skipTemplate(i);
      const text = source.slice(i + 1, end - 1);
      tokens.push({ type: text.includes('${') ? 'template' : 'string', value: text, line: startLine });
      i = end;
    } else if (c === '/' && regexAllowed(tokens.at(-1))) {
      let j = i + 1;
      let inClass = false;
      while (j < n && source[j] !== '\n') {
        const ch = source[j];
        if (ch === '\\') {
          j += 2;
          continue;
        }
        if (ch === '[') inClass = true;
        else if (ch === ']') inClass = false;
        else if (ch === '/' && !inClass) break;
        j++;
      }
      if (source[j] === '/') {
        j++;
        while (/[a-z]/i.test(source[j] ?? '')) j++;
        tokens.push({ type: 'regex', value: '', line });
        i = j;
      } else {
        tokens.push({ type: 'punct', value: c, line });
        i++;
      }
    } else if (/[\p{L}_$]/u.test(c)) {
      let j = i + 1;
      while (j < n && /[\p{L}\p{N}_$]/u.test(source[j])) j++;
      tokens.push({ type: 'word', value: source.slice(i, j), line });
      i = j;
    } else if (/[0-9]/.test(c)) {
      let j = i + 1;
      while (j < n && /[\w.]/.test(source[j])) j++;
      tokens.push({ type: 'number', value: source.slice(i, j), line });
      i = j;
    } else {
      const previous = tokens.at(-1);
      if (c === '(') controlParens.push(previous?.type === 'word' && CONTROL_WORDS.has(previous.value));
      tokens.push({ type: 'punct', value: c, line, closesControl: c === ')' ? controlParens.pop() === true : false });
      i++;
    }
  }
  return tokens;
}

function clauseSource(tokens, start) {
  for (let j = start; j < tokens.length; j++) {
    const token = tokens[j];
    const inClause = token.type === 'word' || (token.type === 'punct' && '{},*'.includes(token.value));
    if (!inClause) return undefined;
    const following = tokens[j + 1];
    if (token.type === 'word' && token.value === 'from' && following?.type === 'string') return following;
  }
  return undefined;
}

function importSpecifiers(source) {
  const tokens = tokenize(source);
  const found = [];
  const add = (token) => {
    if (token?.type === 'string') found.push({ specifier: token.value, line: token.line });
  };
  tokens.forEach((token, index) => {
    if (token.type !== 'word') return;
    const previous = tokens[index - 1];
    if (previous?.type === 'punct' && previous.value === '.') return;
    const next = tokens[index + 1];
    const isPunct = (candidate, value) => candidate?.type === 'punct' && candidate.value === value;
    if (token.value === 'import') {
      if (isPunct(next, '(')) add(tokens[index + 2]);
      else if (isPunct(next, '.')) return;
      else if (next?.type === 'string') add(next);
      else add(clauseSource(tokens, index + 1));
    } else if (token.value === 'export') {
      const startsClause = isPunct(next, '*') || isPunct(next, '{') || (next?.type === 'word' && next.value === 'type');
      if (startsClause) add(clauseSource(tokens, index + 1));
    } else if (token.value === 'require' && isPunct(next, '(')) {
      add(tokens[index + 2]);
    }
  });
  return found;
}

function clauseTokens(tokens, start) {
  for (let j = start; j < tokens.length; j++) {
    const token = tokens[j];
    const inClause = token.type === 'word' || (token.type === 'punct' && '{},*'.includes(token.value));
    if (!inClause) return undefined;
    const following = tokens[j + 1];
    if (token.type === 'word' && token.value === 'from' && following?.type === 'string') {
      return { source: following.value, clause: tokens.slice(start, j) };
    }
  }
  return undefined;
}

// Names a clause takes from its module: 'everything' for a default, namespace or default re-export,
// which reach every write API, and each named specifier otherwise. A type-only clause takes nothing.
function clauseImports(clause) {
  const isPunct = (token, value) => token?.type === 'punct' && token.value === value;
  if (clause[0]?.type === 'word' && clause[0].value === 'type' && clause.length > 1 && !isPunct(clause[1], ',')) {
    return [];
  }
  const taken = [];
  const open = clause.findIndex((token) => isPunct(token, '{'));
  const outside = open === -1 ? clause : clause.slice(0, open);
  if (outside.some((token) => isPunct(token, '*') || (token.type === 'word' && token.value !== 'as'))) {
    taken.push('everything');
  }
  if (open === -1) return taken;
  const items = [[]];
  for (const token of clause.slice(open + 1)) {
    if (isPunct(token, '}')) break;
    if (isPunct(token, ',')) items.push([]);
    else if (token.type === 'word') items.at(-1).push(token.value);
  }
  for (const [first, second] of items) {
    if (first === undefined || (first === 'type' && second !== undefined && second !== 'as')) continue;
    if (first === 'default') taken.push('everything');
    else if (FS_WRITE_NAMES.has(first)) taken.push(first);
  }
  return taken;
}

function fsWriteImports(source) {
  const tokens = tokenize(source);
  const found = [];
  const isPunct = (token, value) => token?.type === 'punct' && token.value === value;
  tokens.forEach((token, index) => {
    if (token.type !== 'word' || isPunct(tokens[index - 1], '.')) return;
    const next = tokens[index + 1];
    const statement = (specifier, names) => {
      if (FS_MODULES.has(specifier)) for (const name of names) found.push({ line: token.line, what: `${name} from "${specifier}"` });
    };
    if ((token.value === 'require' || token.value === 'import') && isPunct(next, '(')) {
      const argument = tokens[index + 2];
      if (argument?.type === 'string') statement(argument.value, ['everything']);
    } else if (token.value === 'import' || token.value === 'export') {
      const startsClause =
        token.value === 'import'
          ? next?.type !== 'string' && !isPunct(next, '.')
          : isPunct(next, '*') || isPunct(next, '{') || (next?.type === 'word' && next.value === 'type');
      const parsed = startsClause ? clauseTokens(tokens, index + 1) : undefined;
      if (parsed) statement(parsed.source, clauseImports(parsed.clause));
    }
  });
  return found;
}

function* filesMatching(directory, pattern) {
  for (const entry of readdirSync(directory, { withFileTypes: true }).sort((a, b) => (a.name < b.name ? -1 : 1))) {
    if (entry.isDirectory()) {
      if (!entry.name.startsWith('.') && !SKIPPED_DIRECTORIES.has(entry.name)) {
        yield* filesMatching(path.join(directory, entry.name), pattern);
      }
    } else if (entry.isFile() && pattern.test(entry.name)) {
      yield path.join(directory, entry.name);
    }
  }
}

function sourceFiles(directory) {
  return filesMatching(directory, SOURCE_FILE);
}

function skipCssString(css, start) {
  const quote = css[start];
  let i = start + 1;
  while (i < css.length && css[i] !== quote && css[i] !== '\n') i += css[i] === '\\' ? 2 : 1;
  return css[i] === quote ? i + 1 : i;
}

function skipCssComment(css, start) {
  const end = css.indexOf('*/', start + 2);
  return end === -1 ? css.length : end + 2;
}

// Index just past the brace that closes the one at `open`, or the end of the text when it never closes.
function closingBrace(css, open) {
  let depth = 0;
  let i = open;
  while (i < css.length) {
    const c = css[i];
    if (c === '/' && css[i + 1] === '*') i = skipCssComment(css, i);
    else if (c === '"' || c === "'") i = skipCssString(css, i);
    else {
      if (c === '{') depth++;
      if (c === '}' && --depth === 0) return i + 1;
      i++;
    }
  }
  return css.length;
}

// The top-level constructs of a stylesheet, comments dropped: a block has a prelude and a body, a
// statement (an at-rule ending in a semicolon, or stray text at the end) only a prelude.
function cssBlocks(css) {
  const blocks = [];
  let prelude = '';
  let i = 0;
  while (i < css.length) {
    const c = css[i];
    if (c === '/' && css[i + 1] === '*') {
      i = skipCssComment(css, i);
    } else if (c === '"' || c === "'") {
      const end = skipCssString(css, i);
      prelude += css.slice(i, end);
      i = end;
    } else if (c === '{') {
      const end = closingBrace(css, i);
      blocks.push({ prelude: prelude.trim(), body: css.slice(i + 1, css[end - 1] === '}' ? end - 1 : end) });
      prelude = '';
      i = end;
    } else if (c === ';') {
      blocks.push({ prelude: prelude.trim() });
      prelude = '';
      i++;
    } else {
      prelude += c;
      i++;
    }
  }
  if (prelude.trim() !== '') blocks.push({ prelude: prelude.trim() });
  return blocks;
}

function isLayerWrapped(css, layer) {
  const blocks = cssBlocks(css);
  return blocks.length === 1 && blocks[0].body !== undefined && new RegExp(`^@layer\\s+${layer}$`).test(blocks[0].prelude);
}

function cssDeclarations(body) {
  const declarations = [];
  let current = '';
  let depth = 0;
  for (let i = 0; i < body.length; i++) {
    const c = body[i];
    if (c === '/' && body[i + 1] === '*') {
      i = skipCssComment(body, i) - 1;
      continue;
    }
    if (c === '"' || c === "'") {
      const end = skipCssString(body, i);
      current += body.slice(i, end);
      i = end - 1;
      continue;
    }
    if (c === '(') depth++;
    if (c === ')') depth--;
    if (c === ';' && depth === 0) {
      declarations.push(current);
      current = '';
    } else {
      current += c;
    }
  }
  declarations.push(current);
  return declarations
    .map((declaration) => /^\s*(--[\w-]+)\s*:([\s\S]*)$/.exec(declaration))
    .filter(Boolean)
    .map((match) => [match[1], match[2].trim()]);
}

// Declarations of every `:root` and `:root[data-theme='x']` selector, in source order: plain `:root`
// ones apply to every theme, the others to their own.
function tokenBlocks(css) {
  const base = new Map();
  const themed = new Map(THEMES.map((theme) => [theme, new Map()]));
  for (const block of cssBlocks(css)) {
    if (block.body === undefined || block.prelude.startsWith('@')) continue;
    const declarations = cssDeclarations(block.body);
    for (const selector of block.prelude.split(',')) {
      const match = /^:root(?:\[data-theme=(["']?)([\w-]+)\1\])?$/.exec(selector.replace(/\s+/g, ''));
      if (!match) continue;
      const target = match[2] === undefined ? base : themed.get(match[2]);
      if (target) for (const [name, value] of declarations) target.set(name, value);
    }
  }
  return { base, themed };
}

function parseColor(value) {
  const hex = /^#([0-9a-f]{3,4}|[0-9a-f]{6}|[0-9a-f]{8})$/i.exec(value);
  if (hex) {
    const digits = hex[1].length <= 4 ? [...hex[1]].map((digit) => digit + digit).join('') : hex[1];
    const [r, g, b, a] = [0, 2, 4, 6].map((at) => (digits.length > at ? Number.parseInt(digits.slice(at, at + 2), 16) : 255));
    return { r, g, b, a: a / 255 };
  }
  const rgb = /^rgba?\(\s*([\d.]+)[\s,]+([\d.]+)[\s,]+([\d.]+)\s*(?:[/,]\s*([\d.]+)(%?))?\s*\)$/i.exec(value);
  if (!rgb) return undefined;
  const alpha = rgb[4] === undefined ? 1 : Number(rgb[4]) / (rgb[5] === '%' ? 100 : 1);
  return { r: Number(rgb[1]), g: Number(rgb[2]), b: Number(rgb[3]), a: alpha };
}

function luminance({ r, g, b }) {
  const channel = (value) => {
    const srgb = value / 255;
    return srgb <= 0.04045 ? srgb / 12.92 : ((srgb + 0.055) / 1.055) ** 2.4;
  };
  return 0.2126 * channel(r) + 0.7152 * channel(g) + 0.0722 * channel(b);
}

function compositeOver({ r, g, b, a }, backdrop) {
  const mix = (top, bottom) => top * a + bottom * (1 - a);
  return { r: mix(r, backdrop.r), g: mix(g, backdrop.g), b: mix(b, backdrop.b), a: 1 };
}

function contrastRatio(first, second) {
  const [lighter, darker] = [luminance(first), luminance(second)].sort((a, b) => b - a);
  return (lighter + 0.05) / (darker + 0.05);
}

// A var() chain down to a literal; undefined when the name is absent or the chain loops.
function resolveToken(tokens, name, seen = new Set()) {
  const value = tokens.get(name);
  if (value === undefined || seen.has(name)) return undefined;
  const reference = /^var\(\s*(--[\w-]+)\s*\)$/.exec(value);
  return reference ? resolveToken(tokens, reference[1], new Set(seen).add(name)) : value;
}

function nearestPackageRoot(ctx, file, cache) {
  let directory = path.dirname(file);
  const visited = [];
  let root = ctx.vision;
  while (directory.startsWith(ctx.vision)) {
    if (cache.has(directory)) {
      root = cache.get(directory);
      break;
    }
    visited.push(directory);
    if (existsSync(path.join(directory, 'package.json'))) {
      root = directory;
      break;
    }
    directory = path.dirname(directory);
  }
  for (const seen of visited) cache.set(seen, root);
  return root;
}

const isPunct = (token, value) => token?.type === 'punct' && token.value === value;

// The object literal that opens at tokens[open], as { key: node } where a node is a nested literal or
// null for any other expression; what a key's value is does not matter here, only where it ends.
const valueStarts = new WeakMap();

function objectLiteral(tokens, open) {
  const entries = new Map();
  const starts = new Map();
  valueStarts.set(entries, starts);
  let i = open + 1;
  while (i < tokens.length && !isPunct(tokens[i], '}')) {
    const key = tokens[i];
    const keyed = (key.type === 'word' || key.type === 'string') && isPunct(tokens[i + 1], ':');
    const shorthand = key.type === 'word' && (isPunct(tokens[i + 1], ',') || isPunct(tokens[i + 1], '}'));
    i += keyed ? 2 : 0;
    const valueStart = i;
    let node = null;
    if (keyed && isPunct(tokens[i], '{')) {
      const nested = objectLiteral(tokens, i);
      node = nested.entries;
      i = nested.end;
    }
    let depth = 0;
    while (i < tokens.length && !(depth === 0 && (isPunct(tokens[i], ',') || isPunct(tokens[i], '}')))) {
      if ('([{'.includes(tokens[i].value) && tokens[i].type === 'punct') depth++;
      if (')]}'.includes(tokens[i].value) && tokens[i].type === 'punct') depth--;
      i++;
    }
    if (keyed || shorthand) {
      entries.set(key.value, node);
      starts.set(key.value, valueStart);
    }
    if (isPunct(tokens[i], ',')) i++;
  }
  return { entries, end: i + 1 };
}

function topLevelLiteral(source, matchesStart) {
  const tokens = tokenize(source);
  for (let i = 0; i < tokens.length; i++) {
    const open = matchesStart(tokens, i);
    if (open !== undefined) return { tokens, entries: objectLiteral(tokens, open).entries };
  }
  return undefined;
}

const topLevelObject = (source, matchesStart) => topLevelLiteral(source, matchesStart)?.entries;

const wordsAt = (tokens, i, words) => words.every((word, k) => tokens[i + k]?.type === 'word' && tokens[i + k].value === word);

const exportedStart = (name) => (tokens, i) =>
  wordsAt(tokens, i, ['export', 'const', name]) && isPunct(tokens[i + 3], '=') && isPunct(tokens[i + 4], '{') ? i + 4 : undefined;

const exportedObject = (source, name) => topLevelObject(source, exportedStart(name));

// Dotted paths of the procedures of a contract: the literals that have an input and an output.
function contractProcedures(entries, prefix = []) {
  return [...entries].flatMap(([key, node]) => {
    if (node === null) return [];
    return node.has('input') && node.has('output') ? [[...prefix, key]] : contractProcedures(node, [...prefix, key]);
  });
}

// The keys of the object literal a const is initialised with, directly or as the argument of a call
// such as router({ ... }); a type annotation before the `=` is skipped.
const initialisedStart = (name) => (tokens, i) => {
  if (!wordsAt(tokens, i, [name])) return undefined;
  let at = i + 1;
  if (isPunct(tokens[at], ':')) while (at < tokens.length && !isPunct(tokens[at], '=') && !isPunct(tokens[at], ';')) at++;
  if (!isPunct(tokens[at], '=')) return undefined;
  at++;
  while (tokens[at]?.type === 'word' || isPunct(tokens[at], '.') || isPunct(tokens[at], '(')) at++;
  return isPunct(tokens[at], '{') ? at : undefined;
};

function initialisedKeys(source, name) {
  const entries = topLevelObject(source, initialisedStart(name));
  return entries && [...entries.keys()];
}

const mountedRouters = (source) => initialisedKeys(source, 'appRouter');

function usesPath(source, root, procedure) {
  const wanted = [root, ...procedure];
  const tokens = tokenize(source);
  return tokens.some((_, i) =>
    wanted.every((name, k) => (k === 0 ? tokens[i]?.type === 'word' && tokens[i].value === name : isPunct(tokens[i + 2 * k - 1], '.') && tokens[i + 2 * k]?.value === name)),
  );
}


function readSource(ctx, relative) {
  const file = path.join(ctx.vision, relative);
  return { file: shown(ctx, file), source: existsSync(file) ? readFileSync(file, 'utf8') : undefined };
}

function sourceFilesIn(ctx, relative) {
  const directory = path.join(ctx.vision, relative);
  if (!isDirectory(directory)) return [];
  return readdirSync(directory)
    .filter((name) => SOURCE_FILE.test(name) && !TEST_FILE.test(name))
    .sort()
    .map((name) => `${relative}/${name}`);
}

const isZodExpression = (tokens, at) =>
  tokens[at]?.type === 'word' && ((tokens[at].value === 'z' && isPunct(tokens[at + 1], '.')) || /Schema$/.test(tokens[at].value));

function contractInputProblems(tokens, entries, dotted) {
  const starts = valueStarts.get(entries);
  if (entries.has('input') || entries.has('output')) {
    if (!entries.has('input')) return [`${dotted} declares an output but no input`];
    if (!entries.has('output')) return [`${dotted} declares an input but no output`];
    return isZodExpression(tokens, starts.get('input')) ? [] : [`${dotted}.input is not a Zod schema (z.… or a …Schema)`];
  }
  return [...entries].flatMap(([key, node]) => (node === null ? [] : contractInputProblems(tokens, node, `${dotted}.${key}`)));
}

// The `procedure…` chains that end in query, mutation or subscription without an `.input(…)`.
function chainsWithoutInput(source) {
  const tokens = tokenize(source);
  const lines = [];
  tokens.forEach((token, i) => {
    if (token.type !== 'word' || token.value !== 'procedure' || !isPunct(tokens[i + 1], '.')) return;
    const calls = [];
    let at = i + 1;
    while (isPunct(tokens[at], '.') && tokens[at + 1]?.type === 'word') {
      calls.push(tokens[at + 1].value);
      at += 2;
      if (isPunct(tokens[at], '(')) {
        let depth = 0;
        do {
          if (isPunct(tokens[at], '(')) depth++;
          if (isPunct(tokens[at], ')')) depth--;
          at++;
        } while (at < tokens.length && depth > 0);
      }
    }
    if (calls.some((call) => PROCEDURE_ENDS.has(call)) && !calls.includes('input')) lines.push(token.line);
  });
  return lines;
}

function stringValues(tokens, entries) {
  const starts = valueStarts.get(entries);
  return new Map([...entries.keys()].map((key) => [key, tokens[starts.get(key)]?.type === 'string' ? tokens[starts.get(key)].value : undefined]));
}

function stringsOf(source, name) {
  const tokens = tokenize(source);
  const at = tokens.findIndex((_, i) => wordsAt(tokens, i, [name]) && isPunct(tokens[i + 1], '=') && isPunct(tokens[i + 2], '['));
  if (at === -1) return undefined;
  const strings = [];
  for (let i = at + 3; i < tokens.length && !isPunct(tokens[i], ']'); i++) if (tokens[i].type === 'string') strings.push(tokens[i].value);
  return strings;
}

function callStrings(source, callee) {
  const tokens = tokenize(source);
  return tokens.flatMap((token, i) =>
    token.type === 'word' && token.value === callee && isPunct(tokens[i + 1], '(') && tokens[i + 2]?.type === 'string'
      ? [tokens[i + 2].value]
      : [],
  );
}

const duplicates = (names) => [...new Set(names.filter((name, i) => names.indexOf(name) !== i))];
const difference = (names, others) => names.filter((name) => !others.includes(name));

function git(ctx, ...args) {
  const result = spawnSync('git', ['-c', 'safe.directory=*', '-C', ctx.repo, ...args], { encoding: 'utf8' });
  return result.status === 0 ? result.stdout : undefined;
}

const rules = [
  {
    id: 'graph.structure',
    run(ctx) {
      const failures = [...ctx.problems];
      if (!ctx.exists) return { failures: [`${shown(ctx, ctx.vision)}/ does not exist`] };
      for (const [name, state] of [
        ['package.json', ctx.rootPackage],
        ['tsconfig.json', ctx.rootTsconfig],
      ]) {
        if (state.missing) failures.push(`vision/${name} is missing`);
        else if (state.error) failures.push(`vision/${name} does not parse: ${state.error}`);
      }
      if (!existsSync(path.join(ctx.vision, 'pnpm-workspace.yaml'))) failures.push('vision/pnpm-workspace.yaml is missing');
      else if (ctx.workspaces.length === 0) failures.push('vision/pnpm-workspace.yaml matches no workspace');
      const names = new Map();
      for (const workspace of ctx.workspaces) {
        for (const [file, state] of [
          ['package.json', workspace.pkgState],
          ['tsconfig.json', workspace.tsconfigState],
        ]) {
          const where = shown(ctx, path.join(workspace.abs, file));
          if (state.missing) failures.push(`${where} is missing`);
          else if (state.error) failures.push(`${where} does not parse: ${state.error}`);
        }
        const name = workspace.pkg?.name;
        if (workspace.pkgState.value !== undefined && typeof name !== 'string') {
          failures.push(`${shown(ctx, path.join(workspace.abs, 'package.json'))} has no name`);
        } else if (typeof name === 'string') {
          if (names.has(name)) failures.push(`${name} is declared by both ${names.get(name)} and ${workspace.dir}`);
          names.set(name, workspace.dir);
        }
      }
      return { failures, summary: `${ctx.workspaces.length} workspaces each have a package.json and a tsconfig.json` };
    },
  },
  {
    id: 'graph.references',
    run(ctx) {
      if (!ctx.exists) return { failures: [], summary: 'no vision/ directory' };
      const failures = [];
      const byName = indexByName(ctx.workspaces);
      for (const workspace of ctx.workspaces) {
        if (!workspace.pkg || !workspace.tsconfig) continue;
        const dependencies = workspaceDependencies(workspace, byName);
        const references = referencedDirectories(ctx, workspace.abs, workspace.tsconfig);
        for (const [dir, name] of dependencies) {
          if (!references.has(dir)) {
            failures.push(`${workspace.dir} depends on ${name} but its tsconfig.json does not reference ${dir}`);
          }
        }
        for (const dir of references) {
          if (!dependencies.has(dir)) {
            failures.push(`${workspace.dir} references ${dir} but its package.json does not depend on it`);
          }
        }
      }
      if (ctx.rootTsconfig.value) {
        const references = referencedDirectories(ctx, ctx.vision, ctx.rootTsconfig.value);
        const known = new Set(ctx.workspaces.map((workspace) => workspace.dir));
        for (const dir of known) {
          if (!references.has(dir)) {
            failures.push(`vision/tsconfig.json does not reference ${dir}; root typecheck, test and build only see referenced projects`);
          }
        }
        for (const dir of references) {
          if (!known.has(dir)) failures.push(`vision/tsconfig.json references ${dir}, which is not a workspace`);
        }
      }
      return { failures, summary: 'tsconfig references match package dependencies, and the root references every workspace' };
    },
  },
  {
    id: 'graph.cycle',
    run(ctx) {
      if (!ctx.exists) return { failures: [], summary: 'no vision/ directory' };
      const byName = indexByName(ctx.workspaces);
      const edges = new Map();
      for (const workspace of ctx.workspaces) {
        const targets = new Set(workspaceDependencies(workspace, byName).keys());
        if (workspace.tsconfig) {
          for (const dir of referencedDirectories(ctx, workspace.abs, workspace.tsconfig)) targets.add(dir);
        }
        edges.set(workspace.dir, targets);
      }
      const failures = findCycles(edges).map((cycle) => `dependency cycle: ${cycle.join(' -> ')}`);
      return { failures, summary: 'the workspace graph has no cycle' };
    },
  },
  {
    id: 'graph.boundary',
    run(ctx) {
      if (!ctx.exists) return { failures: [], summary: 'no vision/ directory' };
      const failures = [];
      for (const workspace of ctx.workspaces) {
        for (const scope of BOUNDARY_SCOPES) {
          if (scope.prefix === '' || !`${workspace.dir}/`.startsWith(scope.prefix)) continue;
          for (const name of dependencyNames(workspace.pkg)) {
            const hit = scope.forbidden.find(({ pattern }) => pattern.test(name));
            if (hit) failures.push(`${workspace.dir}/package.json depends on ${name}: ${hit.message}`);
          }
        }
      }
      const packageRoots = new Map();
      let files = 0;
      let imports = 0;
      for (const file of sourceFiles(ctx.vision)) {
        const relative = posix(path.relative(ctx.vision, file));
        // The lint's own tests keep forbidden specifiers inside fixture strings on purpose.
        if (relative.startsWith('tooling/eslint/') && /\.test\.[cm]?tsx?$/.test(relative)) continue;
        files++;
        const packageRoot = nearestPackageRoot(ctx, file, packageRoots);
        const forbidden = BOUNDARY_SCOPES.filter(({ prefix }) => relative.startsWith(prefix)).flatMap(
          (scope) => scope.forbidden,
        );
        for (const { specifier, line } of importSpecifiers(readFileSync(file, 'utf8'))) {
          imports++;
          const where = `${shown(ctx, file)}:${line}`;
          const hit = forbidden.find(({ pattern }) => pattern.test(specifier));
          if (hit) {
            failures.push(`${where} imports "${specifier}": ${hit.message}`);
            continue;
          }
          if (specifier.startsWith('.') || path.isAbsolute(specifier)) {
            const fromRoot = path.relative(packageRoot, path.resolve(path.dirname(file), specifier));
            if (fromRoot === '..' || fromRoot.startsWith(`..${path.sep}`) || path.isAbsolute(fromRoot)) {
              failures.push(`${where} imports "${specifier}", which leaves its package; reach other packages through their package name`);
            }
          }
        }
      }
      return { failures, summary: `${imports} imports in ${files} source files stay inside the boundaries` };
    },
  },
  {
    id: 'graph.fs-write',
    run(ctx) {
      if (!ctx.exists) return { failures: [], summary: 'no vision/ directory' };
      const failures = [];
      let files = 0;
      for (const file of sourceFiles(ctx.vision)) {
        const relative = posix(path.relative(ctx.vision, file));
        if (TEST_FILE.test(relative)) continue;
        if (FS_WRITERS.some((writer) => (writer.endsWith('/') ? relative.startsWith(writer) : relative === writer))) continue;
        files++;
        for (const { line, what } of fsWriteImports(readFileSync(file, 'utf8'))) {
          failures.push(
            `${shown(ctx, file)}:${line} imports ${what}: only ${FS_WRITERS.join(' and ')} may write to the filesystem; change source through SourceWriter`,
          );
        }
      }
      return { failures, summary: `${files} source files outside the writers import no filesystem write API` };
    },
  },
  {
    id: 'css.legacy',
    run(ctx) {
      const root = path.join(ctx.vision, CSS_ROOT);
      if (!ctx.exists || !isDirectory(root)) return { failures: [], summary: `no ${CSS_ROOT} directory` };
      const listFile = path.join(ctx.vision, CSS_LIST);
      const list = readJson(listFile);
      const where = shown(ctx, listFile);
      if (list.missing) return { failures: [`${where} is missing`] };
      if (list.error) return { failures: [`${where} does not parse: ${list.error}`] };
      const failures = [];
      const entries = (key) => {
        const value = list.value?.[key];
        if (!Array.isArray(value) || value.some((entry) => typeof entry !== 'string')) {
          failures.push(`${where} needs "${key}" to be an array of paths relative to ${CSS_ROOT}`);
          return [];
        }
        return value;
      };
      const legacy = entries('legacy');
      const foundation = entries('foundation');
      const listed = new Map();
      for (const [kind, names] of [['legacy', legacy], ['foundation', foundation]]) {
        for (const name of names) {
          if (listed.has(name)) failures.push(`${where} lists ${name} more than once`);
          else listed.set(name, kind);
        }
      }
      const found = new Set();
      for (const file of filesMatching(root, /\.css$/)) found.add(posix(path.relative(root, file)));
      for (const name of [...found].sort()) {
        if (!listed.has(name)) {
          failures.push(
            `${CSS_ROOT}/${name} is not in ${where}: style new UI with utilities in packages/ui or apps/web/src/features, and the legacy list only shrinks`,
          );
        }
      }
      for (const [name, kind] of listed) {
        if (!found.has(name)) failures.push(`${where} lists ${kind} file ${name}, which does not exist: delete the entry`);
        else if (kind === 'legacy' && !isLayerWrapped(readFileSync(path.join(root, name), 'utf8'), LEGACY_LAYER)) {
          failures.push(
            `${CSS_ROOT}/${name} is not one @layer ${LEGACY_LAYER} block, so its rules would beat utilities`,
          );
        }
      }
      return {
        failures,
        summary: `${legacy.length} legacy stylesheets are listed, exist and sit in @layer ${LEGACY_LAYER}; ${foundation.length} foundation file${foundation.length === 1 ? '' : 's'}; no other .css under ${CSS_ROOT}`,
      };
    },
  },
  {
    id: 'css.contrast',
    run(ctx) {
      if (!ctx.exists) return { failures: [], summary: 'no vision/ directory' };
      const failures = [];
      const base = new Map();
      const themed = new Map(THEMES.map((theme) => [theme, new Map()]));
      for (const name of TOKEN_FILES) {
        const file = path.join(ctx.vision, name);
        if (!existsSync(file)) {
          failures.push(`${shown(ctx, file)} is missing, so text contrast cannot be checked`);
          continue;
        }
        const parsed = tokenBlocks(readFileSync(file, 'utf8'));
        for (const [token, value] of parsed.base) base.set(token, value);
        for (const theme of THEMES) for (const [token, value] of parsed.themed.get(theme)) themed.get(theme).set(token, value);
      }
      if (failures.length > 0) return { failures };
      const pairTokens = COLOUR_PAIRS.flat();
      const classified = new Set([...TEXT_TOKENS, ...SURFACE_TOKENS, ...FG_ONLY_SURFACES, ...pairTokens]);
      const listed = (list, token) => list.some((entry) => (entry.endsWith('*') ? token.startsWith(entry.slice(0, -1)) : token === entry));
      const isClassified = (token) => classified.has(token) || listed(STATUS_TEXT_TOKENS, token) || listed(UNCHECKED_COLOURS, token);
      const unclassified = new Set();
      const resolved = new Map();
      for (const theme of THEMES) {
        if (themed.get(theme).size === 0) {
          failures.push(`no :root[data-theme='${theme}'] block in ${TOKEN_FILES.join(' or ')}`);
          continue;
        }
        const tokens = new Map([...base, ...themed.get(theme)]);
        const color = (token) => {
          const literal = resolveToken(tokens, token);
          return literal === undefined ? undefined : parseColor(literal);
        };
        const named = [...TEXT_TOKENS, ...SURFACE_TOKENS, ...FG_ONLY_SURFACES, ...pairTokens];
        for (const token of new Set(named)) {
          const value = color(token);
          if (value === undefined) failures.push(`${theme}: ${token} is not defined as a colour this check can read`);
          else if (value.a < 1) failures.push(`${theme}: ${token} is translucent, so its contrast depends on what is behind it`);
        }
        for (const token of tokens.keys()) if (color(token)?.a === 1 && !isClassified(token)) unclassified.add(token);
        resolved.set(theme, { tokens, color });
      }
      for (const token of unclassified) {
        failures.push(`${token} is an opaque colour with no role in check-vision.mjs: add it to SURFACE_TOKENS, COLOUR_PAIRS, STATUS_TEXT_TOKENS or UNCHECKED_COLOURS`);
      }
      let lowest;
      const statusColours = new Set();
      const contrastFailures = [];
      const check = (theme, { tokens, color }, text, surface) => {
        const [foreground, background] = [color(text), color(surface)];
        if (!foreground || !background || foreground.a < 1 || background.a < 1) return undefined;
        const ratio = contrastRatio(foreground, background);
        const where = `${theme}: ${text} ${resolveToken(tokens, text)} on ${surface} ${resolveToken(tokens, surface)}`;
        return { ratio, where };
      };
      for (const [theme, view] of resolved) {
        const surfaces = [
          ...SURFACE_TOKENS.map((surface) => [surface, TEXT_TOKENS]),
          ...FG_ONLY_SURFACES.map((surface) => [surface, ['--fg']]),
        ];
        for (const [surface, texts] of surfaces) {
          for (const text of texts) {
            const result = check(theme, view, text, surface);
            if (!result) continue;
            if (!lowest || result.ratio < lowest.ratio) lowest = { ...result, theme, text, surface };
            if (result.ratio < MIN_CONTRAST) contrastFailures.push(`${result.where} is ${result.ratio.toFixed(2)}:1, needs ${MIN_CONTRAST}:1`);
          }
        }
        for (const [text, background] of COLOUR_PAIRS) {
          const result = check(theme, view, text, background);
          if (result && result.ratio < MIN_CONTRAST) contrastFailures.push(`${result.where} is ${result.ratio.toFixed(2)}:1, needs ${MIN_CONTRAST}:1`);
        }
        const statusTexts = [...view.tokens.keys()].filter((token) => listed(STATUS_TEXT_TOKENS, token) && view.color(token)?.a === 1);
        for (const text of statusTexts) {
          statusColours.add(text);
          for (const surface of SURFACE_TOKENS) {
            const result = check(theme, view, text, surface);
            if (result && result.ratio < MIN_CONTRAST) contrastFailures.push(`${result.where} is ${result.ratio.toFixed(2)}:1, needs ${MIN_CONTRAST}:1`);
          }
        }
      }
      let fillPairs = 0;
      for (const [theme, view] of resolved) {
        for (const { layers, texts, syntax } of DIFF_SURFACES) {
          const colours = layers.map((layer) => view.color(layer));
          if (colours.some((colour) => !colour) || colours[0].a < 1) {
            contrastFailures.push(`${theme}: ${layers.join(' or ')} is not a colour this check can read`);
            continue;
          }
          const surface = colours.slice(1).reduce((below, colour) => compositeOver(colour, below), colours[0]);
          const names = syntax ? [...texts, ...[...view.tokens.keys()].filter((token) => token.startsWith(SYNTAX_PREFIX))] : texts;
          for (const token of names) {
            const foreground = view.color(token);
            if (!foreground || foreground.a < 1) continue;
            fillPairs++;
            const ratio = contrastRatio(foreground, surface);
            if (ratio < MIN_CONTRAST) {
              contrastFailures.push(`${theme}: ${token} ${resolveToken(view.tokens, token)} on ${layers.slice(1).reverse().join(' over ')} over ${layers[0]} is ${ratio.toFixed(2)}:1, needs ${MIN_CONTRAST}:1`);
            }
          }
        }
      }
      failures.push(...contrastFailures.slice(0, 30));
      if (contrastFailures.length > 30) failures.push(`... and ${contrastFailures.length - 30} more`);
      return {
        failures,
        summary: lowest
          ? `${TEXT_TOKENS.join(', ')} reach ${MIN_CONTRAST}:1 on ${SURFACE_TOKENS.length} surface tokens (--fg on ${FG_ONLY_SURFACES.length} more), as do ${statusColours.size} status and git colours, and ${COLOUR_PAIRS.length} foreground pairs and ${fillPairs} text colours on the diff fills hold in ${THEMES.length} themes (lowest ${lowest.ratio.toFixed(2)}:1, ${lowest.theme} ${lowest.text} on ${lowest.surface})`
          : 'no theme to check',
      };
    },
  },
  {
    id: 'graph.routers',
    run(ctx) {
      if (!ctx.exists) return { failures: [], summary: 'no vision/ directory' };
      const modesFile = path.join(ctx.vision, ROUTER_MODES_FILE);
      const modes = readJson(modesFile);
      const where = shown(ctx, modesFile);
      if (modes.missing) return { failures: [`${where} is missing`] };
      if (modes.error) return { failures: [`${where} does not parse: ${modes.error}`] };
      if (typeof modes.value !== 'object' || modes.value === null || Array.isArray(modes.value)) {
        return { failures: [`${where} must be an object of router name to "real" or "mock"`] };
      }
      const failures = [];
      const read = (relative) => {
        const file = path.join(ctx.vision, relative);
        return { file: shown(ctx, file), source: existsSync(file) ? readFileSync(file, 'utf8') : undefined };
      };
      for (const name of REAL_ROUTERS) {
        if (modes.value[name] !== 'real') failures.push(`${where}: ${name} is marked ${modes.value[name] ?? 'absent'}, but system, settings, workbench and capabilities are real (XR-28)`);
      }
      const index = read(`${SERVER_ROUTERS_DIRECTORY}/index.ts`);
      const mounted = index.source === undefined ? undefined : mountedRouters(index.source);
      const contractRouter = read(CONTRACT_ROUTER_FILE);
      const typed = contractRouter.source === undefined ? undefined : initialisedKeys(contractRouter.source, 'contractRouter');
      if (contractRouter.source === undefined) failures.push(`${contractRouter.file} is missing: the web client is typed from its contractRouter`);
      else if (typed === undefined) failures.push(`${contractRouter.file} has no contractRouter = t.router({ ... }) to read the typed routers from`);
      else {
        for (const name of typed) {
          if (!ROUTER_MODES.has(modes.value[name])) failures.push(`${contractRouter.file} types router ${name}, which ${where} does not mark real or mock: an unlisted router would be answered as a mock`);
        }
      }
      const mockRegistry = read(MOCK_ROUTERS_FILE);
      const served = mockRegistry.source === undefined ? undefined : initialisedKeys(mockRegistry.source, 'mockRouters');
      const names = Object.keys(modes.value).sort();
      let real = 0;
      let mock = 0;
      for (const name of names) {
        const mode = modes.value[name];
        if (!ROUTER_MODES.has(mode)) {
          failures.push(`${where} marks ${name} as "${mode}": expected "real" or "mock"`);
          continue;
        }
        const contract = read(`${CONTRACT_DIRECTORY}/${name}.ts`);
        const exportName = `${name}Contract`;
        const declared = contract.source === undefined ? undefined : exportedObject(contract.source, exportName);
        let procedures = [];
        if (contract.source === undefined) failures.push(`${contract.file} is missing: router ${name} needs its contract`);
        else if (declared === undefined) failures.push(`${contract.file} does not export ${exportName}`);
        else {
          procedures = contractProcedures(declared);
          if (procedures.length === 0) failures.push(`${contract.file}: ${exportName} declares no procedure`);
        }
        if (mode === 'real') {
          real++;
          const implementation = read(`${SERVER_ROUTERS_DIRECTORY}/${name}.ts`);
          if (implementation.source === undefined) {
            failures.push(`${implementation.file} is missing: real router ${name} needs a server implementation`);
          } else {
            for (const procedure of procedures) {
              if (!usesPath(implementation.source, exportName, procedure)) {
                failures.push(`${implementation.file} does not implement ${name}.${procedure.join('.')} of ${exportName}`);
              }
            }
          }
          if (mounted !== undefined && !mounted.includes(name)) failures.push(`${index.file} does not mount real router ${name}`);
        } else {
          mock++;
          const handler = read(`${MOCK_HANDLERS_DIRECTORY}/${name}.ts`);
          if (handler.source === undefined) failures.push(`${handler.file} is missing: mock router ${name} needs a handler`);
          else if (!usesPath(handler.source, exportName, [])) failures.push(`${handler.file} does not use ${exportName}: a mock handler implements its router's contract`);
          if (mockRegistry.source === undefined) failures.push(`${mockRegistry.file} is missing: it lists the mock routers the page answers`);
          else if (served === undefined) failures.push(`${mockRegistry.file} has no mockRouters = { ... } to read the served mock routers from`);
          else if (!served.includes(name)) failures.push(`${mockRegistry.file} does not list mock router ${name} in mockRouters, so no handler answers its calls`);
        }
      }
      if (index.source === undefined) failures.push(`${index.file} is missing, so no router is mounted`);
      else if (mounted === undefined) failures.push(`${index.file} has no appRouter = router({ ... }) to read the mounted routers from`);
      else {
        for (const name of mounted) {
          if (modes.value[name] !== 'real') failures.push(`${index.file} mounts ${name}, which ${where} does not mark real`);
        }
      }
      return { failures, summary: `${names.length} routers: ${real} real are mounted and implement their whole contract, ${mock} mock have a contract, a handler and a mockRouters entry, and ${typed?.length ?? 0} typed routers all have a mode` };
    },
  },
  {
    id: 'structure.router-inputs',
    run(ctx) {
      if (!ctx.exists) return { failures: [], summary: 'no vision/ directory' };
      const failures = [];
      let procedures = 0;
      let contracts = 0;
      for (const relative of sourceFilesIn(ctx, CONTRACT_DIRECTORY)) {
        const { file, source } = readSource(ctx, relative);
        for (const [, name] of source.matchAll(/export\s+const\s+(\w+Contract)\s*=\s*\{/g)) {
          const literal = topLevelLiteral(source, exportedStart(name));
          if (!literal) continue;
          contracts++;
          const problems = contractInputProblems(literal.tokens, literal.entries, name);
          procedures += contractProcedures(literal.entries).length;
          failures.push(...problems.map((problem) => `${file}: ${problem}`));
        }
      }
      if (contracts === 0) failures.push(`${shown(ctx, path.join(ctx.vision, CONTRACT_DIRECTORY))} has no exported <name>Contract object, so no contract input was checked`);
      const routerFiles = sourceFilesIn(ctx, SERVER_ROUTERS_DIRECTORY);
      if (routerFiles.length === 0) failures.push(`${shown(ctx, path.join(ctx.vision, SERVER_ROUTERS_DIRECTORY))} has no router source file, so no router input was checked`);
      for (const relative of [CONTRACT_ROUTER_FILE, ...routerFiles]) {
        const { file, source } = readSource(ctx, relative);
        if (source === undefined) continue;
        for (const line of chainsWithoutInput(source)) failures.push(`${file}:${line} has a procedure with no .input(…): a router validates every call with a Zod schema (z.void() when it takes none)`);
      }
      return { failures, summary: `${procedures} contract procedures declare a Zod input and every router procedure validates one` };
    },
  },
  {
    id: 'structure.table-owners',
    run(ctx) {
      if (!ctx.exists) return { failures: [], summary: 'no vision/ directory' };
      const schema = readSource(ctx, DB_SCHEMA_FILE);
      if (schema.source === undefined) return { failures: [`${schema.file} is missing: it declares the tables TABLE_OWNERS must name`] };
      const owners = readSource(ctx, TABLE_OWNERS_FILE);
      if (owners.source === undefined) return { failures: [`${owners.file} is missing: it names the owner of every table`] };
      const literal = topLevelLiteral(owners.source, initialisedStart('TABLE_OWNERS'));
      if (!literal) return { failures: [`${owners.file} has no TABLE_OWNERS = { ... } to read the owners from`] };
      const failures = [];
      const owned = stringValues(literal.tokens, literal.entries);
      const declared = callStrings(schema.source, 'sqliteTable');
      const migrationDirectory = path.join(ctx.vision, MIGRATIONS_DIRECTORY);
      const created = new Set();
      const sqlFiles = isDirectory(migrationDirectory) ? readdirSync(migrationDirectory).filter((name) => name.endsWith('.sql')).sort() : [];
      for (const name of sqlFiles) {
        const sql = readFileSync(path.join(migrationDirectory, name), 'utf8');
        for (const [, table] of sql.matchAll(/CREATE\s+TABLE\s+(?:IF\s+NOT\s+EXISTS\s+)?[`"[]?(\w+)/gi)) {
          if (table.startsWith('__new_')) continue;
          created.add(table);
          if (!owned.has(table)) failures.push(`${shown(ctx, path.join(migrationDirectory, name))} creates table ${table}, which TABLE_OWNERS does not name`);
        }
        for (const [, table] of sql.matchAll(/DROP\s+TABLE\s+(?:IF\s+EXISTS\s+)?[`"[]?(\w+)/gi)) created.delete(table);
      }
      for (const table of declared) {
        if (!owned.has(table)) failures.push(`${schema.file} declares table ${table}, which TABLE_OWNERS does not name`);
      }
      for (const [table, owner] of owned) {
        if (owner === undefined) failures.push(`${owners.file}: TABLE_OWNERS.${table} must be a string literal`);
        else if (!table.startsWith(`${owner}_`)) failures.push(`${owners.file}: table ${table} is owned by ${owner} but does not start with ${owner}_`);
        if (!declared.includes(table)) failures.push(`${owners.file}: TABLE_OWNERS names ${table}, which ${schema.file} does not declare`);
      }
      return { failures, summary: `${declared.length} tables are each named in TABLE_OWNERS under an owner prefix, and the ${sqlFiles.length} migrations create no other` };
    },
  },
  {
    id: 'structure.settings-keys',
    run(ctx) {
      if (!ctx.exists) return { failures: [], summary: 'no vision/ directory' };
      const { file, source } = readSource(ctx, SETTINGS_FILE);
      if (source === undefined) return { failures: [`${file} is missing: it declares the setting keys`] };
      const keys = stringsOf(source, 'settingKeys');
      const registry = initialisedKeys(source, 'settingsRegistry');
      if (keys === undefined) return { failures: [`${file} has no settingKeys = [ ... ] to read the setting keys from`] };
      if (registry === undefined) return { failures: [`${file} has no settingsRegistry = { ... } to read the registered settings from`] };
      const entries = callStrings(source, 'entryOf');
      const failures = [];
      for (const [label, names] of [['settingKeys', keys], ['settingsRegistry', registry], ['the settingEntrySchema union', entries]]) {
        for (const name of duplicates(names)) failures.push(`${file}: ${name} is listed twice in ${label}`);
      }
      for (const [label, names] of [['settingsRegistry', registry], ['the settingEntrySchema union', entries]]) {
        for (const name of difference(keys, names)) failures.push(`${file}: setting ${name} is in settingKeys but not in ${label}`);
        for (const name of difference(names, keys)) failures.push(`${file}: setting ${name} is in ${label} but not in settingKeys`);
      }
      return { failures, summary: `${keys.length} setting keys are unique and each has a registry entry and a settingEntrySchema variant` };
    },
  },
  {
    id: 'structure.env-help',
    run(ctx) {
      if (!ctx.exists) return { failures: [], summary: 'no vision/ directory' };
      const schema = readSource(ctx, ENV_SCHEMA_FILE);
      if (schema.source === undefined) return { failures: [`${schema.file} is missing: it declares the environment variables --help must describe`] };
      const help = readSource(ctx, ENV_HELP_FILE);
      if (help.source === undefined) return { failures: [`${help.file} is missing: it describes every variable of the env schema for --help`] };
      const variables = initialisedKeys(schema.source, 'envSchema');
      const literal = topLevelLiteral(help.source, initialisedStart('envHelp'));
      if (variables === undefined) return { failures: [`${schema.file} has no envSchema = z.object({ ... }) to read the variables from`] };
      if (!literal) return { failures: [`${help.file} has no envHelp = { ... } to read the descriptions from`] };
      const described = stringValues(literal.tokens, literal.entries);
      const failures = [];
      for (const name of difference(variables, [...described.keys()])) failures.push(`${schema.file} reads ${name}, which ${help.file} does not describe`);
      for (const name of difference([...described.keys()], variables)) failures.push(`${help.file} describes ${name}, which ${schema.file} does not read`);
      for (const [name, text] of described) {
        if (variables.includes(name) && !text?.trim()) failures.push(`${help.file}: the description of ${name} must be a non-empty string literal`);
      }
      return { failures, summary: `${variables.length} environment variables are each described for --help, and none is described that is not read` };
    },
  },
  {
    id: 'structure.migrations',
    run(ctx) {
      if (!ctx.exists) return { failures: [], summary: 'no vision/ directory' };
      const directory = path.join(ctx.vision, MIGRATIONS_DIRECTORY);
      if (!isDirectory(directory)) return { failures: [`${shown(ctx, directory)} is missing: it holds the migrations that must stay append-only`] };
      const journalFile = path.join(ctx.vision, MIGRATIONS_JOURNAL);
      const journal = readJson(journalFile);
      const where = shown(ctx, journalFile);
      if (journal.missing) return { failures: [`${where} is missing`] };
      if (journal.error) return { failures: [`${where} does not parse: ${journal.error}`] };
      if (!Array.isArray(journal.value?.entries)) return { failures: [`${where} needs an "entries" array`] };
      const failures = [];
      const entries = journal.value.entries;
      const listed = entries.map((entry) => entry?.tag);
      entries.forEach((entry, position) => {
        if (entry?.idx !== position) failures.push(`${where}: entry ${position} (${entry?.tag}) has idx ${entry?.idx}, expected ${position}: migrations are numbered without a gap`);
        if (typeof entry?.tag !== 'string' || !entry.tag.startsWith(String(position).padStart(4, '0') + '_')) failures.push(`${where}: entry ${position} has tag ${entry?.tag}, expected one that starts with ${String(position).padStart(4, '0')}_`);
        else if (!existsSync(path.join(directory, `${entry.tag}.sql`))) failures.push(`${where} lists ${entry.tag}, but ${MIGRATIONS_DIRECTORY}/${entry.tag}.sql is missing`);
      });
      for (const name of readdirSync(directory).filter((file) => file.endsWith('.sql')).sort()) {
        if (!listed.includes(name.slice(0, -4))) failures.push(`${MIGRATIONS_DIRECTORY}/${name} is not in ${where}: generate a migration with drizzle-kit instead of writing one by hand`);
      }
      const pathspec = `${shown(ctx, directory)}/*.sql`;
      const changed = git(ctx, 'diff', 'HEAD', '--name-only', '--diff-filter=MDR', '--', pathspec);
      const rewritten = git(ctx, 'log', '--name-only', '--diff-filter=MDR', '--pretty=format:', '--', pathspec);
      for (const name of new Set([...(changed ?? '').split('\n'), ...(rewritten ?? '').split('\n')].filter(Boolean))) {
        failures.push(`${name} was changed or removed after it was added: migrations are append-only, so add a new one`);
      }
      const committed = git(ctx, 'show', `HEAD:${where}`);
      if (committed !== undefined) {
        let before = [];
        try {
          before = JSON.parse(committed).entries ?? [];
        } catch {}
        before.forEach((entry, position) => {
          const now = entries[position];
          if (now?.tag !== entry.tag || now?.when !== entry.when) failures.push(`${where}: entry ${position} (${entry.tag}) was changed or removed: only new entries may be appended`);
        });
      }
      return { failures, summary: `${entries.length} migrations are numbered in order, match their files, and none has changed since it was added` };
    },
  },
  {
    id: 'structure.knip',
    run(ctx) {
      if (!ctx.exists) return { failures: [], summary: 'no vision/ directory' };
      const config = path.join(ctx.vision, KNIP_CONFIG);
      if (!existsSync(config)) return { failures: [`${shown(ctx, config)} is missing: knip needs the workspace entry points it checks from`] };
      const declared = ['dependencies', 'devDependencies'].some((field) => ctx.rootPackage.value?.[field]?.knip !== undefined);
      if (!declared) return { failures: [`${shown(ctx, path.join(ctx.vision, 'package.json'))} does not list knip as a dependency: add it with pnpm add -D -w knip`] };
      if (!isDirectory(path.join(ctx.vision, 'node_modules'))) return { skip: `${shown(ctx, ctx.vision)}/node_modules is not installed, so knip was not run: pnpm install in vision/ first` };
      const packageFile = path.join(ctx.vision, KNIP_PACKAGE);
      const manifest = readJson(packageFile);
      if (manifest.missing || manifest.error) return { failures: [`${shown(ctx, packageFile)} is ${manifest.missing ? 'missing' : `unreadable (${manifest.error})`}: vision/package.json depends on knip, so run pnpm install`] };
      const entry = typeof manifest.value.bin === 'string' ? manifest.value.bin : manifest.value.bin?.knip;
      const bin = path.join(path.dirname(packageFile), entry ?? 'bin/knip.js');
      if (!existsSync(bin)) return { failures: [`${shown(ctx, bin)} is missing: vision/package.json depends on knip, so run pnpm install`] };
      const result = spawnSync(process.execPath, [bin, '--no-progress'], { cwd: ctx.vision, encoding: 'utf8' });
      if (result.error) return { failures: [`knip could not be run: ${result.error.message}`] };
      if (result.status === 0) return { failures: [], summary: `knip ran clean on the ${KNIP_CONFIG} gates: unused files, unused dependencies, unlisted dependencies, unused binaries, unresolved imports and duplicate exports (unused exports and types are not gated)` };
      const lines = `${result.stdout}${result.stderr}`.split('\n').filter(Boolean);
      if (lines.length === 0) return { failures: [`knip exited ${result.status ?? result.signal} with no output`] };
      return { failures: [...lines.slice(0, 40), ...(lines.length > 40 ? [`… ${lines.length - 40} more lines from knip`] : [])] };
    },
  },
];

const withHeadroom = (value) => Math.ceil((value * HEADROOM.numerator) / HEADROOM.denominator);
const isCount = (value) => Number.isFinite(value) && value >= 0;

function readBudgets(ctx) {
  const file = path.join(ctx.vision, BUDGETS_FILE);
  const where = shown(ctx, file);
  const read = readJson(file);
  if (read.missing) return { where, problem: `${where} is missing` };
  if (read.error) return { where, problem: `${where} does not parse: ${read.error}` };
  if (typeof read.value?.budgets?.limits !== 'object' || read.value.budgets.limits === null) return { where, value: read.value, problem: `${where} needs a "budgets" object with "measured" and "limits"` };
  return { where, value: read.value };
}

function initialReferences(html) {
  const references = [];
  for (const [tag] of html.matchAll(/<(?:script|link)\b[^>]*>/gi)) {
    const attribute = (name) => tag.match(new RegExp(`\\s${name}\\s*=\\s*["']([^"']*)["']`, 'i'))?.[1];
    const rel = attribute('rel');
    const source = /^<script/i.test(tag) ? attribute('src') : rel === 'modulepreload' || rel === 'stylesheet' ? attribute('href') : undefined;
    if (source && !/^[a-z][a-z0-9+.-]*:/i.test(source)) references.push(source.replace(/^\.?\//, ''));
  }
  return references;
}

function measureFiles(files) {
  const contents = files.map((file) => readFileSync(file));
  return { chunks: files.length, bytes: contents.reduce((sum, c) => sum + c.length, 0), gzipBytes: contents.reduce((sum, c) => sum + gzipSync(c, { level: 6 }).length, 0) };
}

function measureBundle(ctx) {
  const dist = path.join(ctx.vision, DIST_DIRECTORY);
  const where = shown(ctx, dist);
  if (!isDirectory(dist)) return { failures: [`${where} is missing: build the web app first (cd vision && corepack pnpm build)`] };
  const index = path.join(dist, 'index.html');
  if (!existsSync(index)) return { failures: [`${shown(ctx, index)} is missing: the initial files are the ones it loads`] };
  const initial = new Set();
  const failures = [];
  for (const reference of initialReferences(readFileSync(index, 'utf8'))) {
    const file = path.join(dist, reference);
    if (existsSync(file)) initial.add(file);
    else failures.push(`${shown(ctx, index)} loads ${reference}, which ${where} does not contain`);
  }
  if (failures.length > 0) return { failures };
  const assetsDirectory = path.join(dist, 'assets');
  const assets = isDirectory(assetsDirectory) ? [...filesMatching(assetsDirectory, /\.(?:js|css)$/)] : [];
  const initialOf = (extension) => [...initial].filter((file) => file.endsWith(extension));
  const lazyJs = assets.filter((file) => file.endsWith('.js') && !initial.has(file));
  const largest = lazyJs.map((file) => ({ file, bytes: statSync(file).size })).sort((a, b) => b.bytes - a.bytes)[0];
  return {
    failures,
    measured: {
      initialJs: measureFiles(initialOf('.js')),
      largestLazyJs: largest ? { chunk: path.basename(largest.file).replace(/-[A-Za-z0-9_-]{8}\.js$/, '').replace(/\.js$/, ''), file: path.basename(largest.file), ...measureFiles([largest.file]) } : { chunk: 'none', file: 'none', chunks: 0, bytes: 0, gzipBytes: 0 },
      initialCss: measureFiles(initialOf('.css')),
    },
  };
}

function measureTti(ctx) {
  const bin = path.join(ctx.vision, TTI_BIN);
  const where = shown(ctx, bin);
  if (!existsSync(bin)) return { failures: [`${where} is missing: pnpm install in vision/ first, then install a Playwright Chromium`] };
  const result = spawnSync(bin, TTI_ARGS, { cwd: ctx.vision, encoding: 'utf8' });
  if (result.error) return { failures: [`the time-to-interactive run could not start: ${result.error.message}`] };
  const output = `${result.stdout}${result.stderr}`;
  if (result.status !== 0) return { failures: [`the time-to-interactive run exited ${result.status ?? result.signal}:`, ...output.split('\n').filter(Boolean).slice(-30)] };
  const line = output.split('\n').find((text) => text.startsWith(TTI_LINE));
  if (line === undefined) return { failures: [`the time-to-interactive run exited 0 but printed no ${TTI_LINE.trim()} line`] };
  let measurement;
  try {
    measurement = JSON.parse(line.slice(TTI_LINE.length));
  } catch (error) {
    return { failures: [`the ${TTI_LINE.trim()} line does not parse: ${error.message}`] };
  }
  if (!(measurement?.medianMs > 0)) return { failures: [`the ${TTI_LINE.trim()} line has no usable medianMs: ${line}`] };
  return { failures: [], measured: { medianMs: measurement.medianMs, samples: Array.isArray(measurement.samples) ? measurement.samples : [measurement.medianMs] } };
}

function limitProblems(budgets, section) {
  const failures = [];
  const where = `${budgets.where} budgets.${section}`;
  const holder = budgets.value.budgets[section];
  if (typeof holder !== 'object' || holder === null) return [`${where} is missing`];
  for (const name of BUDGET_SIZES) {
    for (const field of SIZE_FIELDS) {
      if (!isCount(holder[name]?.[field])) failures.push(`${where}.${name}.${field} must be a number`);
    }
  }
  const tti = section === 'measured' ? holder.tti?.medianMs : holder.tti?.ms;
  if (!(tti > 0)) failures.push(`${where}.tti.${section === 'measured' ? 'medianMs' : 'ms'} must be a positive number`);
  return failures;
}

const budgetRules = [
  {
    id: 'budgets.limits',
    run(ctx) {
      const budgets = readBudgets(ctx);
      if (budgets.problem) return { failures: [budgets.problem] };
      const failures = [];
      if (typeof budgets.value.chunkBaseline !== 'object' || budgets.value.chunkBaseline === null) failures.push(`${budgets.where} has no chunkBaseline: the prototype baseline is kept beside the budgets`);
      failures.push(...limitProblems(budgets, 'measured'), ...limitProblems(budgets, 'limits'));
      if (failures.length > 0) return { failures };
      const { measured, limits } = budgets.value.budgets;
      for (const name of BUDGET_SIZES) {
        for (const field of SIZE_FIELDS) {
          if (limits[name][field] !== withHeadroom(measured[name][field])) failures.push(`${budgets.where} budgets.limits.${name}.${field} is ${limits[name][field]}, not its measurement ${measured[name][field]} plus 10 % (${withHeadroom(measured[name][field])}): refresh with --budgets --update`);
        }
      }
      if (limits.tti.ms !== withHeadroom(measured.tti.medianMs)) failures.push(`${budgets.where} budgets.limits.tti.ms is ${limits.tti.ms}, not its measurement ${measured.tti.medianMs} plus 10 % (${withHeadroom(measured.tti.medianMs)}): refresh with --budgets --update`);
      return { failures, summary: `${budgets.where} keeps the prototype baseline, and every limit is its measurement plus 10 %` };
    },
  },
  {
    id: 'budgets.bundle',
    run(ctx) {
      const budgets = readBudgets(ctx);
      if (budgets.problem) return { failures: [`no limits to compare with: ${budgets.problem}`] };
      const bundle = measureBundle(ctx);
      if (bundle.failures.length > 0) return { failures: bundle.failures };
      const failures = [];
      for (const name of BUDGET_SIZES) {
        for (const field of SIZE_FIELDS) {
          const limit = budgets.value.budgets.limits[name]?.[field];
          const size = bundle.measured[name][field];
          if (!isCount(limit)) failures.push(`${budgets.where} budgets.limits.${name}.${field} is not a number`);
          else if (size > limit) failures.push(`${name}.${field} is ${size}${name === 'largestLazyJs' ? ` (${bundle.measured[name].file})` : ''}, over its budget of ${limit}`);
        }
      }
      const { initialJs, largestLazyJs, initialCss } = bundle.measured;
      return { failures, summary: `initial JS ${initialJs.gzipBytes} B gzip, largest lazy chunk ${largestLazyJs.chunk} ${largestLazyJs.gzipBytes} B gzip, initial CSS ${initialCss.gzipBytes} B gzip: all within budget` };
    },
  },
  {
    id: 'budgets.tti',
    run(ctx) {
      const budgets = readBudgets(ctx);
      if (budgets.problem) return { failures: [`no limit to compare with: ${budgets.problem}`] };
      const limit = budgets.value.budgets.limits.tti?.ms;
      if (!(limit > 0)) return { failures: [`${budgets.where} budgets.limits.tti.ms must be a positive number`] };
      const attempts = [];
      while (attempts.length < TTI_ATTEMPTS) {
        const run = measureTti(ctx);
        if (run.failures.length > 0) return { failures: run.failures };
        attempts.push(run.measured);
        if (run.measured.medianMs <= limit) break;
      }
      const last = attempts[attempts.length - 1];
      if (last.medianMs > limit) {
        const shown = attempts.map((attempt, i) => `attempt ${i + 1}: ${attempt.medianMs} ms [${attempt.samples.join(', ')}]`);
        return { failures: [`tti.ms is over its budget of ${limit} on all ${attempts.length} measurements of the cold loads to vision:ready, ${shown.join('; ')}`] };
      }
      const retried = attempts.length > 1 ? `, on attempt ${attempts.length} of ${TTI_ATTEMPTS} after ${attempts.slice(0, -1).map((attempt) => `${attempt.medianMs} ms`).join(' and ')}` : '';
      return { failures: [], summary: `vision:ready after ${last.medianMs} ms (median of ${last.samples.length} cold loads), within the budget of ${limit} ms${retried}` };
    },
  },
];

function updateBudgets(ctx) {
  const file = path.join(ctx.vision, BUDGETS_FILE);
  const where = shown(ctx, file);
  const read = readJson(file);
  if (read.missing || read.error) {
    console.log(`  FAIL  budgets.update              ${where} ${read.missing ? 'is missing' : `does not parse: ${read.error}`}: it holds the prototype baseline that stays beside the budgets`);
    return 1;
  }
  const bundle = measureBundle(ctx);
  const run = bundle.failures.length > 0 ? { failures: [] } : measureTti(ctx);
  const failures = [...bundle.failures, ...run.failures];
  if (failures.length > 0) {
    console.log(`  FAIL  budgets.update              nothing written: ${failures.length} problem(s)`);
    for (const failure of failures) console.log(`        ${failure}`);
    return 1;
  }
  const measured = { ...bundle.measured, tti: { medianMs: run.measured.medianMs, samples: run.measured.samples.length } };
  const limits = Object.fromEntries([
    ...BUDGET_SIZES.map((name) => [name, Object.fromEntries(SIZE_FIELDS.map((field) => [field, withHeadroom(measured[name][field])]))]),
    ['tti', { ms: withHeadroom(measured.tti.medianMs) }],
  ]);
  const budgets = { method: BUDGETS_METHOD, headroom: '10 %', measured, limits };
  writeFileSync(file, `${JSON.stringify({ ...read.value, budgets }, null, 2)}\n`);
  console.log(`  ok    budgets.update              ${where}: initial JS ${measured.initialJs.bytes} B (${measured.initialJs.gzipBytes} gzip), largest lazy chunk ${measured.largestLazyJs.chunk} ${measured.largestLazyJs.bytes} B, initial CSS ${measured.initialCss.bytes} B, vision:ready ${measured.tti.medianMs} ms; each limit is its measurement plus 10 %`);
  return 0;
}

function main(argv) {
  let repo = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..', '..');
  let budgets = false;
  let update = false;
  for (let i = 0; i < argv.length; i++) {
    if (argv[i] === '--root' && argv[i + 1]) repo = path.resolve(argv[++i]);
    else if (argv[i] === '--budgets') budgets = true;
    else if (argv[i] === '--update') update = true;
    else {
      console.error(usage);
      return 2;
    }
  }
  if (update && !budgets) {
    console.error(usage);
    return 2;
  }
  const ctx = loadContext(repo);
  if (update) return updateBudgets(ctx);
  const active = budgets ? budgetRules : rules;
  let failed = 0;
  let skipped = 0;
  for (const rule of active) {
    let result;
    try {
      result = rule.run(ctx);
    } catch (error) {
      result = { failures: [`the rule crashed: ${error.stack}`] };
    }
    if (result.skip) {
      skipped++;
      console.log(`  ${'skip'.padEnd(4)}  ${rule.id.padEnd(24)}  ${result.skip}`);
    } else if (result.failures.length === 0) {
      console.log(`  ${'ok'.padEnd(4)}  ${rule.id.padEnd(24)}  ${result.summary}`);
    } else {
      failed++;
      console.log(`  ${'FAIL'.padEnd(4)}  ${rule.id.padEnd(24)}  ${result.failures.length} problem(s)`);
      for (const failure of result.failures) console.log(`        ${failure}`);
    }
  }
  console.log(failed === 0 ? `check-vision.mjs: ok (${active.length - skipped} rules${skipped > 0 ? `, ${skipped} skipped` : ''})` : `check-vision.mjs: ${failed} of ${active.length} rules failed`);
  return failed === 0 ? 0 : 1;
}

process.exitCode = main(process.argv.slice(2));
