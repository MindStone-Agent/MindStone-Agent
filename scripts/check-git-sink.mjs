#!/usr/bin/env node
// The one-sink check (#613): MindStone runs git on the host only through its sealed helper, one per side, never
// directly: sgit in install-stack.sh (and its copy in install.sh), Invoke-Git in install-stack.ps1, and
// sandbox/git-sealed.mjs for the exec server. A guard against the common ways of spawning git, not a proof that no
// other way exists: it fails, naming file:line, on the spawn forms below, and on no other.
//   - shell (install-stack.sh, install.sh, deploy/**/*.sh, scripts/*.sh that aren't tests): git as a command word (at
//     the start, or after ; | & ( $( ` { !, if, elif, while, until, then, do, else; after command -p or --; after
//     builtin, time, nohup, exec, xargs, sudo, nice, timeout, xcrun or stdbuf, each with its options, an option's own
//     argument (-I {}, -o L, -s KILL, -a NAME) and a number (timeout 5); after env with its options (-u NAME, -C DIR)
//     and assignments; after NAME=value), with or without a folder before it; "git" quoted as a word; a
//     variable set to git, or to git's path ($(command -v git), $(which git), $(type -P git)); ${NAME:-git} and the
//     like; a quoted command starting with git given to eval or to sh, bash, zsh or dash -c. Quoted text, comments
//     and here-document bodies are otherwise text, not commands ($(...) and `...` inside "..." are code).
//   - JavaScript and TypeScript (sandbox/**, packages/*/src/**, scripts/*.mjs|ts that aren't tests): spawn, spawnSync,
//     exec, execSync, execFile, execFileSync or fork of "git" or a path ending /git (or a command string starting with
//     git); any string that is exactly "git" or a path ending /git (a constant, a default, an argument to another
//     runner); a command string starting with git right after "-c" (a shell's); a $`git ...` template (zx, Bun); any
//     import or require of a git library (simple-git, isomorphic-git, nodegit, dugite, es-git).
//   - PowerShell (install-stack.ps1): git run as a program ($S.Git, git or git.exe after &, -FilePath or
//     Start-Process; a bare git at the start of a statement; Invoke-Expression or iex with git; $S.Git copied into
//     another variable; -FilePath of a variable named for git) outside Invoke-Git.
// Not read: vendor/ (code the gateway runs in its container), node_modules, built files, and the tests and tools in
// scripts/ (smoke-*, test-*, check-*, stub-*, eval-*, probe-*, bench-*, gen-*, report-*, persona-*, tool-use-*).
// --selftest: plants each form above and proves each fires (and each allowed form doesn't), then checks this tree.
import { readdirSync, readFileSync, statSync } from "node:fs";
import { join, relative } from "node:path";
import { fileURLToPath } from "node:url";

const ROOT = join(fileURLToPath(new URL(".", import.meta.url)), "..");
const SKIP_SCRIPT = /^(smoke|test|check|stub|eval|probe|bench|gen|report|persona|tool-use)-/;

/** Shell text with quoted text, comments and here-document bodies blanked (lines kept), and the quoted words. */
export function shellCode(text) {
  const out = [];
  const quotedWords = [];
  const stack = ["code"];
  const heredocs = [];
  let i = 0;
  let word = true;
  let quoted = "";
  let quoteStart = 0;
  const top = () => stack[stack.length - 1];
  while (i < text.length) {
    const c = text[i];
    const ctx = top();
    if (c === "\n" && heredocs.length && (ctx === "code" || ctx === "sub")) {
      out.push("\n");
      i++;
      while (heredocs.length) {
        const { tag, dash } = heredocs.shift();
        while (i < text.length) {
          const end = text.indexOf("\n", i);
          const line = text.slice(i, end === -1 ? text.length : end);
          out.push(" ".repeat(line.length) + (end === -1 ? "" : "\n"));
          i = end === -1 ? text.length : end + 1;
          if ((dash ? line.replace(/^\t+/, "") : line) === tag) break;
        }
      }
      word = true;
      continue;
    }
    if (ctx === "sq" || ctx === "ansi") {
      if (ctx === "ansi" && c === "\\") { out.push(c === "\n" ? "\n" : " ", text[i + 1] === "\n" ? "\n" : " "); i += 2; continue; }
      if (c === "'") { stack.pop(); quotedWords.push({ at: quoteStart, text: quoted }); out.push("'"); i++; word = false; continue; }
      quoted += c;
      out.push(c === "\n" ? "\n" : " ");
      i++;
      continue;
    }
    if (ctx === "dq") {
      if (c === "\\") { out.push(" ", text[i + 1] === "\n" ? "\n" : " "); quoted += text[i + 1] ?? ""; i += 2; continue; }
      if (c === '"') { stack.pop(); quotedWords.push({ at: quoteStart, text: quoted }); out.push('"'); i++; word = false; continue; }
      if (c === "$" && text[i + 1] === "(") { stack.push("sub"); out.push("$("); i += 2; word = true; quoted += "\0"; continue; }
      if (c === "`") { stack.push("bq"); out.push("`"); i++; word = true; quoted += "\0"; continue; }
      quoted += c;
      out.push(c === "\n" ? "\n" : " ");
      i++;
      continue;
    }
    // code, sub ($( inside "..."), bq (`...`)
    if (c === "\\") { out.push(c, text[i + 1] ?? ""); i += 2; word = false; continue; }
    if (c === "#" && word) {
      const end = text.indexOf("\n", i);
      const len = (end === -1 ? text.length : end) - i;
      out.push(" ".repeat(len));
      i += len;
      continue;
    }
    if (c === "'") { stack.push("sq"); quoted = ""; quoteStart = i; out.push("'"); i++; continue; }
    if (c === "$" && text[i + 1] === "'") { stack.push("ansi"); quoted = ""; quoteStart = i; out.push("$'"); i += 2; continue; }
    if (c === '"') { stack.push("dq"); quoted = ""; quoteStart = i; out.push('"'); i++; continue; }
    if (c === "<" && text[i + 1] === "<" && text[i + 2] === "<") { out.push("<<<"); i += 3; word = true; continue; }
    if (c === "<" && text[i + 1] === "<") {
      const m = /^<<(-?)\s*(['"]?)([A-Za-z_][A-Za-z0-9_]*)\2/.exec(text.slice(i));
      if (m) { heredocs.push({ tag: m[3], dash: m[1] === "-" }); out.push(m[0]); i += m[0].length; word = false; continue; }
    }
    if (c === "$" && text[i + 1] === "(") { stack.push(ctx === "code" ? "code" : "sub"); out.push("$("); i += 2; word = true; continue; }
    if (c === "(" ) { stack.push(ctx === "code" ? "code" : "sub"); out.push(c); i++; word = true; continue; }
    if (c === ")") {
      if (stack.length > 1) stack.pop();
      out.push(c);
      i++;
      word = false;
      continue;
    }
    if (c === "`") {
      if (ctx === "bq") stack.pop();
      else stack.push("bq");
      out.push(c);
      i++;
      word = true;
      continue;
    }
    out.push(c);
    i++;
    word = /[\s;&|{]/.test(c);
  }
  return { code: out.join(""), quotedWords };
}

const SHELL_GIT = new RegExp(
  String.raw`(?:^|[;&|(\x60{!]|\$\(|\b(?:then|do|else|if|elif|while|until)\b)\s*` +
  String.raw`(?:command(?:\s+(?:-p|--))*\s+|(?:builtin|time|nohup|exec|xargs|sudo|nice|timeout|xcrun|stdbuf)(?:\s+(?:--|-\S+(?:\s+(?!(?:\S*\/)?git(?:\s|$))[^-\s]\S*)?|\d\S*))*\s+|env(?:\s+(?:--|-[uC]\s+\S+|-\S+|[A-Za-z_][A-Za-z0-9_]*=\S*))*\s+|[A-Za-z_][A-Za-z0-9_]*=\S*\s+)*` +
  String.raw`(?:\S*/)?git(?=\s|$|;|\)|&|\|)`,
);
const SHELL_GIT_VAR = /(?:^|\s)[A-Za-z_][A-Za-z0-9_]*=(?:\S*\/)?git(?=\s|$|;)/;
// On the raw line (quotes kept): ${NAME:-git} and the like, and a variable set to git's path.
const SHELL_GIT_DEFAULT = /\$\{[A-Za-z_][A-Za-z0-9_]*:?[-=+?](?:\S*\/)?git\}/;
const SHELL_GIT_LOOKUP = /[A-Za-z_][A-Za-z0-9_]*=["']?\$\(\s*(?:command\s+-v|which|type\s+-[Pp])\s+git\s*\)/;

/** Findings in a shell file's TEXT: [{line, why}]. ALLOW: a line that is the helper's own definition. */
export function scanShell(text, allow = (line) => /^sgit\(\) \{/.test(line)) {
  const { code, quotedWords } = shellCode(text);
  const findings = [];
  const raw = text.split("\n");
  code.split("\n").forEach((line, n) => {
    if (allow(raw[n] ?? "")) return;
    const rawCode = /^\s*#/.test(raw[n] ?? "") ? "" : (raw[n] ?? "");
    if (SHELL_GIT.test(line)) findings.push({ line: n + 1, why: "git run directly, not through the sealed helper" });
    else if (SHELL_GIT_VAR.test(line)) findings.push({ line: n + 1, why: "a variable set to git" });
    else if (SHELL_GIT_DEFAULT.test(rawCode)) findings.push({ line: n + 1, why: "a parameter defaulting to git" });
    else if (SHELL_GIT_LOOKUP.test(rawCode)) findings.push({ line: n + 1, why: "a variable set to git's path" });
  });
  for (const q of quotedWords) {
    const line = text.slice(0, q.at).split("\n").length;
    if (allow(raw[line - 1] ?? "")) continue;
    if (/^(?:\S*\/)?git(?:\.exe)?$/.test(q.text)) findings.push({ line, why: 'git quoted as a word ("git")' });
    else if (/^\s*(?:\S*\/)?git(?:\s|;|$)/.test(q.text) && /(?:\beval|\b(?:ba|z|da)?sh(?:\s+-\S+)*\s+-c)\s*\$?$/.test(text.slice(Math.max(0, q.at - 60), q.at))) {
      findings.push({ line, why: "a git command given to eval or a shell" });
    }
  }
  return findings;
}

const JS_SPAWN = /\b(?:spawn|spawnSync|exec|execSync|execFile|execFileSync|fork)\s*\(\s*(?:\[\s*)?(["'`])((?:\\.|(?!\1)[^\\])*)\1/g;
const JS_STRING = /(["'`])((?:\\.|(?!\1)[^\\\n])*)\1/g;
const JS_LIBRARY = /(?:from\s+|require\s*\(\s*|import\s*\(\s*)["'](?:simple-git|isomorphic-git|nodegit|dugite|es-git)(?:\/[^"']*)?["']/;

/** Findings in a JavaScript or TypeScript file's TEXT. */
export function scanJs(text) {
  const findings = [];
  const lineOf = (at) => text.slice(0, at).split("\n").length;
  for (const m of text.matchAll(JS_SPAWN)) {
    if (/^(?:\S*\/)?git(?:\.exe)?(?:\s|$)/.test(m[2])) findings.push({ line: lineOf(m.index), why: "git spawned directly, not through sandbox/git-sealed.mjs" });
  }
  const seen = new Set(findings.map((f) => f.line));
  for (const m of text.matchAll(JS_STRING)) {
    const line = lineOf(m.index);
    if (seen.has(line)) continue;
    const before = text.slice(Math.max(0, m.index - 40), m.index);
    if (/^(?:\S*\/)?git(?:\.exe)?$/.test(m[2])) { findings.push({ line, why: 'the string "git", which a runner could be given' }); seen.add(line); }
    else if (/^(?:\S*\/)?git\s/.test(m[2]) && /["']-c["']\s*,\s*$/.test(before)) { findings.push({ line, why: "a git command given to a shell" }); seen.add(line); }
    else if (m[1] === "`" && /^(?:\S*\/)?git[\s`]/.test(m[2]) && /\$\s*$/.test(before)) { findings.push({ line, why: "a $`git ...` command" }); seen.add(line); }
  }
  text.split("\n").forEach((line, n) => { if (JS_LIBRARY.test(line)) findings.push({ line: n + 1, why: "a git library" }); });
  return findings;
}

/** Findings in install-stack.ps1's TEXT: git run as a program outside Invoke-Git. */
export function scanPs1(text) {
  const findings = [];
  let inHelper = false;
  let depth = 0;
  let hereString = "";
  text.split("\n").forEach((line, n) => {
    // A here-string (@' ... '@, @" ... "@) is text.
    if (hereString) { if (line.startsWith(hereString)) hereString = ""; return; }
    if (/@['"]\s*$/.test(line)) { hereString = `${line.trim().slice(-1)}@`; }
    if (/^\s*function\s+Invoke-Git\b/.test(line)) { inHelper = true; depth = 0; }
    if (inHelper) {
      depth += (line.match(/\{/g) ?? []).length - (line.match(/\}/g) ?? []).length;
      if (depth <= 0 && /\}/.test(line)) inHelper = false;
      return;
    }
    const code = line.replace(/#.*$/, "");
    // Strings taken out, for a git that starts a statement.
    const bare = code.replace(/'[^']*'/g, "''").replace(/"(?:`.|[^"`])*"/g, '""');
    if (/(?:-FilePath\s+\$S\.Git\b|-FilePath\s+\$\w*git\w*|&\s*\$S\.Git\b|&\s*['"]?(?:\S*[\\/])?git(?:\.exe)?['"]?(?:\s|$)|Start-Process\s+(?:-FilePath\s+)?['"]?(?:\$S\.Git|(?:\S*[\\/])?git(?:\.exe)?)['"]?|(?:Invoke-Expression|\biex\b)[^\n]*\bgit\b|\$\w+\s*=\s*\$S\.Git\b)/i.test(code) ||
      /(?:^|[;|{]\s*)\s*(?:git|git\.exe)\s+[^=\s]/.test(bare)) {
      findings.push({ line: n + 1, why: "git run as a program outside Invoke-Git" });
    }
  });
  return findings;
}

function walk(dir, keep, files = []) {
  let entries;
  try { entries = readdirSync(dir, { withFileTypes: true }); } catch { return files; }
  for (const e of entries) {
    if (e.name === "node_modules" || e.name === "dist" || e.name === ".git") continue;
    const p = join(dir, e.name);
    if (e.isDirectory()) walk(p, keep, files);
    else if (keep(p)) files.push(p);
  }
  return files;
}

/** The product's files this check reads, under ROOT. */
export function productFiles(root = ROOT) {
  const files = [join(root, "install-stack.sh"), join(root, "install.sh"), join(root, "install-stack.ps1")];
  walk(join(root, "sandbox"), (p) => /\.(mjs|cjs|js|sh)$/.test(p), files);
  walk(join(root, "deploy"), (p) => /\.(sh|mjs|js)$/.test(p), files);
  let packages = [];
  try { packages = readdirSync(join(root, "packages")); } catch { /* none */ }
  for (const pkg of packages) walk(join(root, "packages", pkg, "src"), (p) => /\.(ts|mts|cts|js|mjs|cjs|tsx)$/.test(p) && !/\.d\.ts$/.test(p), files);
  walk(join(root, "scripts"), (p) => {
    const rel = relative(join(root, "scripts"), p);
    if (/^(fixtures|eval-sets|probe-sets)\//.test(rel)) return false;
    const name = rel.split("/").pop();
    return /\.(sh|mjs|js|ts|mts)$/.test(name) && !SKIP_SCRIPT.test(name);
  }, files);
  return files.filter((f) => { try { return statSync(f).isFile(); } catch { return false; } });
}

export function scanFile(file, text) {
  if (/install-stack\.ps1$/.test(file)) return scanPs1(text);
  if (/\.sh$/.test(file)) return scanShell(text);
  if (/sandbox\/git-sealed\.mjs$/.test(file)) return [];
  return scanJs(text);
}

export function check(root = ROOT) {
  const found = [];
  for (const file of productFiles(root)) {
    for (const f of scanFile(file, readFileSync(file, "utf8"))) found.push(`${relative(root, file)}:${f.line}: ${f.why}`);
  }
  return found;
}

function selftest() {
  const fails = [];
  const fires = (label, findings, line) => { if (!findings.some((f) => line === undefined || f.line === line)) fails.push(`did not fire: ${label}`); };
  const quiet = (label, findings) => { if (findings.length) fails.push(`fired on an allowed form: ${label} (${findings.map((f) => f.line).join(",")})`); };
  // Planted raw spawns, each must fire.
  const sh = [
    ["git at the start of a line", "git status"],
    ["git in $( )", 'x="$(git -C /p rev-parse HEAD)"'],
    ["git after &&", "true && git fetch"],
    ["git after env -u", "env -u GIT_DIR GIT_X=1 git ls-files"],
    ["git after an assignment", "LC_ALL=C git config --list"],
    ["git by its path", "/usr/bin/git status"],
    ["git after command", "command git status"],
    ["git in backticks", "x=`git status`"],
    ["git in $( ) inside a string", 'echo "now at $(git rev-parse HEAD)"'],
    ["git quoted as a word", '"git" status'],
    ["git after then", "if true; then git status; fi"],
    ["a variable set to git", "G=git; $G status"],
    ["git after xargs", "echo x | xargs git add"],
    ["if git", "if git status; then :; fi"],
    ["elif git", "if false; then :; elif git status; then :; fi"],
    ["while git", "while git status; do break; done"],
    ["until git", "until git status; do :; done"],
    ["! git", "! git status"],
    ["sudo git", "sudo -u x git status"],
    ["nice git", "nice -n 5 git status"],
    ["timeout git", "timeout 5 git status"],
    ["xcrun git", "xcrun git status"],
    ["exec -a git", "exec -a x git status"],
    ["stdbuf git", "stdbuf -oL git status"],
    ["${GIT:-git}", '"${GIT:-git}" status'],
    ["git's path in a variable", 'G="$(command -v git)"; "$G" status'],
    ["which git in a variable", "G=$(which git)"],
    ["eval of git", 'eval "git status"'],
    ["bash -c git", "bash -c 'git status'"],
    ["command -p git", "command -p git status"],
    ["command -- git", "command -- git status"],
    ["time -p git", "time -p git status"],
    ["timeout -s KILL 5 git", "timeout -s KILL 5 git status"],
    ["stdbuf -o L git", "stdbuf -o L git status"],
    ["xargs -I {} git", "echo x | xargs -I {} git {}"],
    ["nohup -- git", "nohup -- git status"],
    ["exec -c git", "exec -c git status"],
    ["env -C / git", "env -C / git status"],
  ];
  for (const [label, line] of sh) fires(`shell: ${label}`, scanShell(`#!/bin/bash\n${line}\n`), 2);
  const allowed = [
    ["the helper's own definition", 'sgit() { ( cd / && exec env -u GIT_DIR git -c core.hooksPath=/dev/null "$@" ); }'],
    ["a call of the helper", 'out="$(sgit -C "${d}" ls-files --stage)"'],
    ["git in a message", 'fail "it has no .git: run git init there first"'],
    ["git in a comment", "x=1 # git status here"],
    ["a comment line", "# git status"],
    ["git in a here-document", "cat <<EOF\n  Update: git pull in your checkout\nEOF"],
    ["command -v git", "command -v git >/dev/null"],
    ["git-lfs", "git-lfs version"],
    ["a word ending git", "sgit --version"],
  ];
  for (const [label, line] of allowed) quiet(`shell: ${label}`, scanShell(`#!/bin/bash\n${line}\n`));
  const js = [
    ['spawn("git")', 'const c = spawn("git", ["status"]);'],
    ["spawnSync with a path", "spawnSync('/usr/bin/git', ['status']);"],
    ["execSync of a command string", 'execSync("git status --porcelain");'],
    ["exec of a template", "exec(`git -C ${dir} status`);"],
    ["execFileSync", 'execFileSync("git", ["rev-parse"]);'],
    ["an array spawn", 'Bun.spawn(["git", "status"]);'],
    ["simple-git", 'import simpleGit from "simple-git";'],
    ["isomorphic-git by require", 'const git = require("isomorphic-git");'],
    ["a constant set to git", 'const GIT = "git"; spawn(GIT, []);'],
    ["a default of git", 'spawn(process.env.GIT ?? "git", []);'],
    ["execa of git", 'await execa("git", ["status"]);'],
    ["env given git", 'spawn("/usr/bin/env", ["git", "status"]);'],
    ["a shell given git", 'execFile("sh", ["-c", "git status"]);'],
    ["zx template", "await $`git status`;"],
  ];
  for (const [label, line] of js) fires(`js: ${label}`, scanJs(`// x\n${line}\n`), 2);
  quiet("js: bash -c running the agent's command", scanJs('spawn("/bin/bash", ["-c", body.command]);'));
  quiet("js: a message about git", scanJs('settle({ ok: false, why: `git can\'t be started` });'));
  quiet("js: a message starting with git", scanJs('return { why: "git runs its hooks from the folder" };'));
  quiet("ps1: git in a message", scanPs1('        Exit-Install "use git -C x config core.autocrlf false; git -C x reset"'));
  quiet("ps1: a hash key named Git", scanPs1("    $S = @{ Docker = ''; Git = ''; Sid = '' }"));
  quiet("ps1: git in a here-string", scanPs1("    $h = @'\ngit status\n'@"));
  const ps = [
    ["$S.Git by -FilePath", "        $r = Invoke-Native -FilePath $S.Git -ArgumentList @('status') -Capture"],
    ["& git", "        & git status"],
    ["& $S.Git", "        & $S.Git status"],
    ["a bare git", "        git status"],
    ["$S.Git copied", "        $g = $S.Git"],
    ["-FilePath of a git variable", "        Invoke-Native -FilePath $gitPath -ArgumentList @('status')"],
    ["Invoke-Expression of git", '        Invoke-Expression "git status"'],
  ];
  for (const [label, line] of ps) fires(`ps1: ${label}`, scanPs1(`    function Invoke-Git([string[]]$A) {\n        return Invoke-Native -FilePath $S.Git -ArgumentList $A -Capture -SafeGit\n    }\n${line}\n`), 4);
  quiet("ps1: Invoke-Git's own body", scanPs1("    function Invoke-Git([string[]]$A) {\n        return Invoke-Native -FilePath $S.Git -ArgumentList $A -Capture -SafeGit\n    }\n"));
  // A raw spawn planted in a copy of each real helper's file fires at its line.
  const inst = readFileSync(join(ROOT, "install-stack.sh"), "utf8").replace(/\nmain "\$@"\n?$/, "\n");
  const n = inst.split("\n").length;
  fires("planted in install-stack.sh", scanShell(`${inst}x="$(git -C /tmp status)"\nmain "$@"\n`), n);
  // Every shell file read: a raw spawn planted at its end still fires (the reading of its quotes ends where it began).
  for (const file of productFiles().filter((f) => /\.sh$/.test(f))) {
    const text = readFileSync(file, "utf8");
    fires(`planted at the end of ${relative(ROOT, file)}`, scanShell(`${text}${text.endsWith("\n") ? "" : "\n"}git status\n`), text.split("\n").length + (text.endsWith("\n") ? 0 : 1));
  }
  const server = readFileSync(join(ROOT, "sandbox/server.mjs"), "utf8");
  fires("planted in sandbox/server.mjs", scanJs(`${server}\nspawn("git", ["status"]);\n`), server.split("\n").length + 1);
  const ps1 = readFileSync(join(ROOT, "install-stack.ps1"), "utf8");
  fires("planted in install-stack.ps1", scanPs1(`${ps1}\n$x = Invoke-Native -FilePath $S.Git -ArgumentList @('status') -Capture\n`), ps1.split("\n").length + 1);
  // And this tree passes.
  const found = check();
  if (found.length) fails.push(...found.map((f) => `this tree: ${f}`));
  if (fails.length) { for (const f of fails) console.error(`FAIL: ${f}`); process.exit(1); }
  console.log("check-git-sink self-test passed: every planted raw git spawn fires, no allowed form does, and this tree passes.");
}

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1]) {
  if (process.argv.includes("--selftest")) selftest();
  else {
    const found = check();
    if (found.length) {
      for (const f of found) console.error(f);
      console.error(`${found.length} git spawn(s) outside the sealed helpers (sgit, Invoke-Git, sandbox/git-sealed.mjs).`);
      process.exit(1);
    }
    console.log(`check-git-sink passed: ${productFiles().length} files, git runs only through the sealed helpers.`);
  }
}
