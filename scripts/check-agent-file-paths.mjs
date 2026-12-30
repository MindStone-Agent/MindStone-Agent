#!/usr/bin/env node
// One resolver for an agent's identity and user files (#674): packages/mindstone-core/src/identity/agent-file.ts
// (resolveAgentFile) is meant to be the only place that turns an agent's `identityPath` or `userPath` into a path.
// This check is a tripwire for the common shape of another place doing it, not a proof that none does: it fails,
// naming the file and line, when a TypeScript source under packages/*/src (other than the resolver's) matches one of
// three rules, on code lines only (comments are skipped):
//   R1  a path call whose arguments, on that same line, name identityPath or userPath. A path call is one of the
//       project's own (PROJECT_CALLS: resolvePathRelativeToConfig, resolvePath, realOrParent, readText), or one of
//       node:path's and node:fs's (NODE_CALLS: resolve, join, relative, dirname, basename, isAbsolute, the listed
//       synchronous node:fs calls) called as `path.<name>(` or `fs.<name>(`, or by a name the file binds to one of
//       them from node:path, path, node:fs or fs (or the posix and win32 forms of path): a static import, under that
//       name or another (`relative as relativePath`, a default import before the braces too), or a destructured
//       `await import(...)` or `require(...)` (`const { join } = await import("node:path")`, `join: j`). A bare
//       `resolve(` in a file where nothing binds the name `resolve` that way (the gateway imports node:path's as
//       `resolvePath`) is a Promise's resolve or another function, not a path call (#862);
//   R2  one of the two alias forms, `const own = <chain>.identityPath` (or let, var) and `{ identityPath: own }`,
//       whose name a path call is then given, on one line, anywhere in the same file. A literal (`undefined`, `null`,
//       `true`, `false`, `NaN`, `Infinity`, `this`) is a value, not a name, so `{ userPath: undefined }` makes no
//       alias (#862);
//   R3  the setting's name as a string ("identityPath", 'userPath', or in backquotes), as a computed key reads it.
// It does not follow a value through a local helper, a call split over lines, a ternary, another destructuring shape
// or a loop; it does not know a node call reached through a namespace or default import under another name
// (`import * as nodePath`, then `nodePath.join(`); it reads bindings from the whole text, comments and strings
// included; and it does not know the asynchronous, promise or stream fs calls. EXCEPTIONS lists each other line
// that names a setting as text without reading it, with its reason.
// Usage: node scripts/check-agent-file-paths.mjs [<root>]
import { readdirSync, readFileSync, statSync } from "node:fs";
import { join, relative, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const root = resolve(process.argv[2] ?? join(fileURLToPath(new URL(".", import.meta.url)), ".."));
const RESOLVER = "packages/mindstone-core/src/identity/agent-file.ts";
/** Lines that name a setting as text and resolve nothing: file, the exact line (trimmed), and why. */
const EXCEPTIONS = [
  {
    file: "packages/mindstone-gateway/src/agents-write.ts",
    line: 'const HOST_SET_FIELDS = ["identityPath", "userPath"];',
    why: "the field names a request body may not carry (refused with host_only); nothing is read from the config",
  },
  {
    file: "packages/mindstone-core/src/wizard/config.ts",
    line: '}): Promise<Pick<MindStoneOnboardingResult, "identityPath" | "userPath" | "identityCreated" | "userCreated">> {',
    why: "a type: the fields of setup's result, paths already resolved through resolveAgentFile",
  },
];

const SETTING = /\b(identityPath|userPath)\b/;
const SETTING_STRING = /(["'`])(identityPath|userPath)\1/;
/** The project's own path calls: a path call wherever they are called. */
const PROJECT_CALLS = ["resolvePathRelativeToConfig", "resolvePath", "realOrParent", "readText"];
/** node:path's and node:fs's: a path call as `path.<name>(` or `fs.<name>(`, or by a name the file binds it to. */
const NODE_CALLS = ["resolve", "join", "relative", "dirname", "basename", "isAbsolute", "existsSync", "readFileSync", "writeFileSync", "appendFileSync", "openSync", "lstatSync", "statSync", "realpathSync", "readlinkSync", "mkdirSync", "rmSync", "renameSync", "unlinkSync", "copyFileSync"];
const NODE_MODULES = new Set(["node:path", "path", "node:path/posix", "path/posix", "node:path/win32", "path/win32", "node:fs", "fs"]);
/** The local names a file binds NODE_CALLS to from node:path, path, node:fs or fs (or path's posix and win32 forms): a static import (`relative as
 * relativePath`, a default import before the braces too) or a destructured `await import(...)` or `require(...)`
 * (`join: j`). Each form is its pattern for the braces and module, and its pattern for one name inside them. */
const BINDINGS = [
  [/\bimport\s*(?:type\s+)?(?:\w+\s*,\s*)?\{([^}]*)\}\s*from\s*["']([^"']+)["']/g, /^\s*(?:type\s+)?(\w+)(?:\s+as\s+(\w+))?\s*$/],
  [/\b(?:const|let|var)\s*\{([^}]*)\}\s*=\s*(?:await\s+import|require)\s*\(\s*["']([^"']+)["']\s*\)/g, /^\s*(\w+)(?:\s*:\s*(\w+))?\s*$/],
];
function nodeImports(text) {
  const names = new Set();
  for (const [form, specifier] of BINDINGS) for (const m of text.matchAll(form)) {
    if (!NODE_MODULES.has(m[2])) continue;
    for (const part of m[1].split(",")) {
      const spec = specifier.exec(part);
      if (spec && NODE_CALLS.includes(spec[1])) names.add(spec[2] ?? spec[1]);
    }
  }
  return names;
}
/** A file's path calls, as one pattern: its project calls, `path.`/`fs.` calls, and the node calls it binds by name. */
function pathCallPattern(text) {
  const bare = [...new Set([...PROJECT_CALLS, ...nodeImports(text)])].map((name) => (name === "realpathSync" ? "realpathSync(?:\\.native)?" : name)).join("|");
  const node = NODE_CALLS.map((name) => (name === "realpathSync" ? "realpathSync(?:\\.native)?" : name)).join("|");
  return new RegExp(`(?:(?:^|[^.\\w])(${bare})|\\b(?:path|fs)\\.(${node}))\\s*\\(`, "g");
}
/** Values, not names: never an alias. */
const LITERALS = new Set(["undefined", "null", "true", "false", "NaN", "Infinity", "this"]);
const ALIAS = [
  // The value itself: a property chain that ends in the setting (`config?.agents?.[id]?.identityPath`), not a call given it.
  /\b(?:const|let|var)\s+(\w+)\s*(?::[^=]+)?=\s*[\w$?.[\]"'`]*\.(?:identityPath|userPath)\b(?![\w(])/g,
  /\b(?:identityPath|userPath)\s*:\s*(\w+)\s*[,}]/g,
];

/** Every .ts file under packages/<package>/src, tests and built output left out. */
function sources() {
  const files = [];
  const walk = (dir) => {
    for (const name of readdirSync(dir)) {
      const path = join(dir, name);
      if (statSync(path).isDirectory()) {
        if (name !== "node_modules" && name !== "dist") walk(path);
      } else if (name.endsWith(".ts") && !name.endsWith(".d.ts") && !/\.test\.ts$/.test(name)) files.push(path);
    }
  };
  for (const pkg of readdirSync(join(root, "packages"))) {
    const src = join(root, "packages", pkg, "src");
    try {
      if (statSync(src).isDirectory()) walk(src);
    } catch {
      // A package with no src folder.
    }
  }
  return files;
}

/** The text inside each path call's parentheses on a line (to its closing one, or the line's end). */
function callArguments(line, pathCall) {
  const found = [];
  for (const match of line.matchAll(pathCall)) {
    let depth = 1;
    let at = match.index + match[0].length;
    const start = at;
    for (; at < line.length && depth > 0; at += 1) {
      if (line[at] === "(") depth += 1;
      else if (line[at] === ")") depth -= 1;
    }
    found.push(line.slice(start, at));
  }
  return found;
}

/** Code lines only: a line comment, a block comment line and a JSDoc line are skipped. */
function codeLines(text) {
  return text.split("\n").map((line, index) => ({ number: index + 1, line, trimmed: line.trim() }))
    .filter(({ trimmed }) => trimmed && !trimmed.startsWith("//") && !trimmed.startsWith("*") && !trimmed.startsWith("/*"));
}

const files = sources();
if (files.length === 0) {
  console.error(`check-agent-file-paths: no TypeScript sources under ${join(root, "packages")}; nothing was checked`);
  process.exit(1);
}
const findings = [];
let resolverSeen = false;
for (const path of files) {
  const file = relative(root, path).split("\\").join("/");
  if (file === RESOLVER) {
    resolverSeen = true;
    continue;
  }
  const text = readFileSync(path, "utf8");
  const lines = codeLines(text);
  const pathCall = pathCallPattern(text);
  const excepted = ({ trimmed }) => EXCEPTIONS.some((entry) => entry.file === file && entry.line === trimmed);
  const aliases = new Set();
  for (const entry of lines) {
    // A name that is the setting's own is R1's already.
    for (const pattern of ALIAS) for (const match of entry.trimmed.matchAll(pattern)) if (!SETTING.test(match[1]) && !LITERALS.has(match[1])) aliases.add(match[1]);
  }
  for (const entry of lines) {
    if (excepted(entry)) continue;
    const args = callArguments(entry.trimmed, pathCall);
    if (args.some((text) => SETTING.test(text))) findings.push(`${file}:${entry.number}: R1 a path call is given identityPath or userPath: ${entry.trimmed.slice(0, 160)}`);
    for (const alias of aliases) {
      if (args.some((text) => new RegExp(`\\b${alias}\\b`).test(text))) findings.push(`${file}:${entry.number}: R2 a path call is given ${alias}, which holds identityPath or userPath: ${entry.trimmed.slice(0, 160)}`);
    }
    if (SETTING_STRING.test(entry.trimmed)) findings.push(`${file}:${entry.number}: R3 the setting's name as a string (a computed read): ${entry.trimmed.slice(0, 160)}`);
  }
}
if (!resolverSeen) {
  console.error(`check-agent-file-paths: the resolver (${RESOLVER}) is not in the tree, so nothing resolves these files`);
  process.exit(1);
}
if (findings.length > 0) {
  console.error(`check-agent-file-paths: ${findings.length} place(s) resolve an agent's identityPath or userPath outside ${RESOLVER}; use resolveAgentFile:`);
  for (const finding of findings) console.error(`  ${finding}`);
  process.exit(1);
}
console.log(`PASS: check-agent-file-paths: ${files.length} source files; none but ${RESOLVER} matches R1, R2 or R3 (a tripwire, not a proof)`);
