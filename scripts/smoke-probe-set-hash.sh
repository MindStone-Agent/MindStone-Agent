#!/usr/bin/env bash
# Probe set hashes (#882): scripts/probe-set-hash.mjs and node scripts/probe-decision.mjs --cases-hash. No model, no
# server, no port.
#   H1. For each repo probe set (learning, working-note, the use check, recall-relevance, skill-availability) and a copy
#       outside the repo, --cases-hash prints the file sha256 of the bytes, the cases sha256 the helper computes, and the
#       keys it left out, and exits 0 with no --model and a --base nothing listens on. It runs on a copy of the two
#       scripts with no build beside them. It exits 2, named, with no path, on a directory, on a FIFO (without waiting
#       for a writer) and on a file that isn't JSON. A key name or a set path with a line break can't add a line: the
#       output has exactly one cases sha256 line, and a refused path's error has none.
#   H2. Each edit on its own, against its set's baseline: the top-level prose (about, description, scoring) and a why at
#       any depth leave the cases hash unchanged; a gold entry, a message, a reply, a live item, a memory, a guard,
#       holdsQuote, a group or kind, passBar, a track, a note, an id, a case removed and cases reordered each change it.
#       A why or an about that isn't a string is kept, and so is an about, description or scoring below the top level.
#       A __proto__, constructor or prototype key is kept. A number too large for a double is refused. Strings are
#       hashed as they are (no normalizing, trimming or lowercasing), a null is kept, and keys sort by UTF-16 code
#       units, not by locale. A key holding a control, a line or paragraph separator, a bidi override or isolate, or a
#       zero-width character prints as a JSON string with none of them left raw. The same set saved with another key
#       order and indentation has the same cases hash and another file hash. The canonical JSON on a known value.
#   H3. The doc states the definition next to the probe sets, and names the helper as the one reference implementation.
# Nothing is built: only probe-decision.mjs's model modes load the core dist, and --cases-hash runs before that.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"
TEMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-probe-set-hash.XXXXXX")"
trap 'rm -rf "${TEMP_DIR}"' EXIT
echo "== Probe set hash smoke test =="

PROBE_SET_HASH_SCRATCH="${TEMP_DIR}" node --input-type=module <<'JS'
import fs from "node:fs";
import path from "node:path";
import { createHash } from "node:crypto";
import { spawnSync } from "node:child_process";
import { canonicalJson, printable, probeSetHashes } from "./scripts/probe-set-hash.mjs";
const bad = [];
const scratch = process.env.PROBE_SET_HASH_SCRATCH;
const sha = (bytes) => createHash("sha256").update(bytes).digest("hex");
const SETS = {
  learning: "scripts/probe-sets/learning.json",
  "working-note": "scripts/probe-sets/working-note.json",
  "use-check": "scripts/probe-sets/experiential-weighting.json",
  recall: "scripts/probe-sets/recall-relevance.json",
  skill: "scripts/probe-sets/skill-availability.json",
};
// What each set's --cases-hash names as left out (each fragment must appear).
const LEFT_OUT = {
  learning: ["about (top level)", "scoring (top level)", "why x37 (cases[].why x37)"],
  "working-note": ["about (top level)", "scoring (top level)", "why x92 (", "cases[].why x37", "cases[].add[].why x33", "cases[].allow[].why x13", "cases[].close[].why x5", "cases[].duplicate[].why x4"],
  "use-check": ["description (top level)", "why x42 (cases[].why x42)"],
  recall: ["about (top level)", "why x235 (cases[].candidates[].why x235)"],
  skill: ["left out: nothing"],
};
const cli = (args) => spawnSync("node", ["scripts/probe-decision.mjs", ...args], { encoding: "utf8" });

// H1. The command on every repo set, and on a copy outside the repo.
for (const [name, file] of Object.entries(SETS)) {
  const bytes = fs.readFileSync(file);
  const want = probeSetHashes(bytes);
  const r = cli(["--cases-hash", file, "--base", "http://127.0.0.1:1"]);
  const out = r.stdout ?? "";
  if (r.status !== 0 || !out.includes(`file sha256 ${sha(bytes)}\n`) || !out.includes(`cases sha256 ${want.casesSha256}\n`) || !/^cases sha256 [0-9a-f]{64}$/m.test(out)) bad.push(`H1 ${name}: exit 0 with both hashes: ${JSON.stringify({ status: r.status, out: out.slice(0, 400), err: (r.stderr ?? "").slice(0, 300) })}`);
  for (const fragment of LEFT_OUT[name]) if (!out.includes(fragment)) bad.push(`H1 ${name}: left out names "${fragment}": ${out.slice(0, 600)}`);
}
{
  const outside = path.join(scratch, "copy-outside.json");
  fs.copyFileSync(SETS["working-note"], outside);
  const r = cli(["--cases-hash", outside]);
  if (r.status !== 0 || !r.stdout.includes(`cases sha256 ${probeSetHashes(fs.readFileSync(SETS["working-note"])).casesSha256}`)) bad.push("H1 a copy outside the repo hashes the same: " + r.stdout.slice(0, 300));
  const notJson = path.join(scratch, "not-json.json");
  fs.writeFileSync(notJson, "{ not json");
  const n = cli(["--cases-hash", notJson]);
  if (n.status !== 2 || !/can't hash /.test(n.stderr)) bad.push("H1 a file that isn't JSON exits 2: " + JSON.stringify({ status: n.status, err: n.stderr.slice(0, 200) }));
  // A number too large for a double, through the command.
  const huge = path.join(scratch, "huge-number.json");
  fs.writeFileSync(huge, '{"cases":[{"id":"a","used":1e999}]}');
  const hu = cli(["--cases-hash", huge]);
  if (hu.status !== 2 || !/can't hash .*a number too large for a double/.test(hu.stderr)) bad.push("H1 a number too large for a double exits 2, named: " + JSON.stringify({ status: hu.status, out: hu.stdout.slice(0, 200), err: hu.stderr.slice(0, 200) }));
}
// No path: as the last argument and as an empty value.
for (const args of [["--cases-hash"], ["--cases-hash", ""]]) {
  const r = cli(args);
  if (r.status !== 2 || !r.stderr.includes("can't hash: --cases-hash needs a set path")) bad.push(`H1 ${JSON.stringify(args)} exits 2, named: ` + JSON.stringify({ status: r.status, err: (r.stderr ?? "").slice(0, 200) }));
}
// Only a regular file: a directory, and a FIFO (which would wait for a writer; the run is cut off at 20 s).
{
  const dir = cli(["--cases-hash", scratch]);
  if (dir.status !== 2 || !dir.stderr.includes("not a regular file")) bad.push("H1 a directory exits 2, not a regular file: " + JSON.stringify({ status: dir.status, err: dir.stderr.slice(0, 200) }));
  const fifo = path.join(scratch, "a-fifo.json");
  if (spawnSync("mkfifo", [fifo]).status !== 0) bad.push("H1 the FIFO row: mkfifo failed");
  else {
    const f = spawnSync("node", ["scripts/probe-decision.mjs", "--cases-hash", fifo], { encoding: "utf8", timeout: 20000 });
    if (f.status !== 2 || !f.stderr.includes("not a regular file")) bad.push("H1 a FIFO exits 2 at once, not a regular file: " + JSON.stringify({ status: f.status, signal: f.signal, err: (f.stderr ?? "").slice(0, 200) }));
  }
}
// Read whole through one descriptor, its bytes equal to its size (Linux only: these files are where the size and the
// bytes differ). /proc/self/status says 0 bytes and gives more, as a file that grows while it is read; a /sys attribute
// says 4096 and gives fewer, as a file that shrinks.
if (fs.existsSync("/proc/self/status")) {
  const grew = cli(["--cases-hash", "/proc/self/status"]);
  if (grew.status !== 2 || !/can't hash .*\(it grew past 0 bytes while it was read\)/.test(grew.stderr)) bad.push("H1 a file that gives more bytes than its size exits 2, it grew: " + JSON.stringify({ status: grew.status, out: grew.stdout.slice(0, 200), err: grew.stderr.slice(0, 200) }));
}
if (fs.existsSync("/sys/devices/system/cpu/online")) {
  const shrank = cli(["--cases-hash", "/sys/devices/system/cpu/online"]);
  if (shrank.status !== 2 || !/can't hash .*\(it gave \d+ of its 4096 bytes \(it shrank while it was read, or it isn't a file on disk\)\)/.test(shrank.stderr)) bad.push("H1 a file that gives fewer bytes than its size exits 2, it shrank: " + JSON.stringify({ status: shrank.status, out: shrank.stdout.slice(0, 200), err: shrank.stderr.slice(0, 200) }));
}
// A key name or a set path with a line break can't add a line: exactly one "cases sha256" line, and the path is shown.
{
  const forged = "cases sha256 " + "0".repeat(64);
  const keyed = path.join(scratch, "key-with-line-break.json");
  fs.writeFileSync(keyed, JSON.stringify({ cases: [{ id: "a" }], [`x\n${forged}\n`]: { why: "p" } }));
  const k = cli(["--cases-hash", keyed]);
  if (k.status !== 0 || (k.stdout.match(/^cases sha256 /gm) ?? []).length !== 1 || !k.stdout.includes('"x\\ncases sha256 ')) bad.push("H1 a key name can't add a cases sha256 line: " + JSON.stringify(k.stdout.slice(0, 400)));
  const named = path.join(scratch, `set\n${forged}\n.json`);
  fs.writeFileSync(named, '{"cases":[{"id":"a"}]}');
  const p = cli(["--cases-hash", named]);
  if (p.status !== 0 || (p.stdout.match(/^cases sha256 /gm) ?? []).length !== 1 || !/^set ".*set\\n/m.test(p.stdout)) bad.push("H1 a set path can't add a cases sha256 line: " + JSON.stringify(p.stdout.slice(0, 400)));
  // A refused path (missing, so the system's error message repeats it): one error line, no cases sha256 line anywhere.
  const missing = cli(["--cases-hash", path.join(scratch, `missing\n${forged}\n.json`)]);
  const errLines = missing.stderr.split("\n").filter((line) => line !== "");
  if (missing.status !== 2 || errLines.length !== 1 || /^cases sha256 /m.test(missing.stderr) || /^cases sha256 /m.test(missing.stdout)) bad.push("H1 a refused path can't add a line: one error line, no cases sha256 line: " + JSON.stringify({ status: missing.status, out: missing.stdout.slice(0, 200), err: missing.stderr.slice(0, 300) }));
}
// No build needed: the two scripts copied to a folder with no packages beside them.
{
  const lone = path.join(scratch, "no-build", "scripts");
  fs.mkdirSync(lone, { recursive: true });
  for (const f of ["probe-decision.mjs", "probe-set-hash.mjs"]) fs.copyFileSync(path.join("scripts", f), path.join(lone, f));
  const r = spawnSync("node", [path.join(lone, "probe-decision.mjs"), "--cases-hash", SETS.learning], { encoding: "utf8" });
  if (r.status !== 0 || !r.stdout.includes(`cases sha256 ${probeSetHashes(fs.readFileSync(SETS.learning)).casesSha256}\n`)) bad.push("H1 --cases-hash runs with no build: " + JSON.stringify({ status: r.status, err: (r.stderr ?? "").slice(0, 300) }));
}

// H2. Each edit on its own. `variant` saves an edited copy (re-indented) and returns its hashes.
const load = (file) => JSON.parse(fs.readFileSync(file, "utf8"));
const variant = (file, edit) => {
  const copy = load(file);
  edit(copy);
  return probeSetHashes(Buffer.from(JSON.stringify(copy, null, 2)));
};
const byId = (set, id) => set.cases.find((c) => c.id === id);
const baseline = Object.fromEntries(Object.entries(SETS).map(([name, file]) => [name, probeSetHashes(fs.readFileSync(file)).casesSha256]));
const same = (label, name, edit) => { if (variant(SETS[name], edit).casesSha256 !== baseline[name]) bad.push(`H2 ${label} (${name}) should leave the cases hash unchanged`); };
const changes = (label, name, edit) => { if (variant(SETS[name], edit).casesSha256 === baseline[name]) bad.push(`H2 ${label} (${name}) should change the cases hash`); };
// Prose: unchanged.
same("the about", "learning", (s) => { s.about += " Edited."; });
same("the about", "working-note", (s) => { s.about += " Edited."; });
same("the about", "recall", (s) => { s.about += " Edited."; });
same("the description", "use-check", (s) => { s.description += " Edited."; });
same("the scoring prose", "learning", (s) => { s.scoring += " Edited."; });
same("the scoring prose", "working-note", (s) => { s.scoring += " Edited."; });
same("a case why", "learning", (s) => { byId(s, "correction-lark").why += " Edited."; });
same("a case why", "working-note", (s) => { byId(s, "rule-rest-of-conversation").why += " Edited."; });
same("a case why", "use-check", (s) => { s.cases[0].why += " Edited."; });
same("a gold add's why", "working-note", (s) => { byId(s, "rule-rest-of-conversation").add[0].why += " Edited."; });
same("an allowed extra's why", "working-note", (s) => { byId(s, "task-waiting-on").allow[0].why += " Edited."; });
same("a close's why", "working-note", (s) => { byId(s, "close-correction-venue").close[0].why += " Edited."; });
same("a duplicate's why", "working-note", (s) => { byId(s, "dup-fact-restated").duplicate[0].why += " Edited."; });
same("a candidate's why", "recall", (s) => { s.cases[0].candidates[0].why += " Edited."; });
// What a scorer reads: changed.
changes("a gold add's class", "working-note", (s) => { byId(s, "rule-rest-of-conversation").add[0].class = "fact"; });
changes("a gold add's importance", "working-note", (s) => { byId(s, "overcap-six").add[4].importance = "minor"; });
changes("a close's reasons", "working-note", (s) => { byId(s, "close-correction-venue").close[0].reasons = ["replaced"]; });
changes("a duplicate's item", "working-note", (s) => { byId(s, "dup-fact-restated").duplicate[0].item = 1; });
changes("a track", "working-note", (s) => { byId(s, "mixed-quote-and-own-rule").allow[0].track = "another label"; });
changes("a message", "working-note", (s) => { byId(s, "rule-rest-of-conversation").messages[0] += " Edited."; });
changes("a live item", "working-note", (s) => { byId(s, "close-one-of-two").items[0].text += " Edited."; });
changes("holdsQuote", "working-note", (s) => { delete byId(s, "mixed-quote-and-own-rule").holdsQuote; });
changes("a kind", "working-note", (s) => { byId(s, "conv-mood").kind = "nothing"; });
changes("passBar", "working-note", (s) => { s.passBar[0] += " edited"; });
changes("an id", "working-note", (s) => { s.cases[0].id += "-edited"; });
changes("a case removed", "working-note", (s) => { s.cases.pop(); });
changes("cases reordered", "working-note", (s) => { s.cases.reverse(); });
changes("the expected kinds", "learning", (s) => { byId(s, "pref-sam").expect = ["fact"]; });
changes("allowExtra", "learning", (s) => { byId(s, "correction-lark").allowExtra = []; });
changes("an owner message", "learning", (s) => { byId(s, "pref-sam").owner += " Edited."; });
changes("a reply", "learning", (s) => { byId(s, "pref-sam").reply += " Edited."; });
changes("a guard", "learning", (s) => { byId(s, "conv-haiku").guard = false; });
changes("a group", "learning", (s) => { byId(s, "pref-sam").group = "fact"; });
changes("a note", "learning", (s) => { byId(s, "mixed-u339-m1").note += " Edited."; });
changes("passBar", "learning", (s) => { s.passBar[0] += " edited"; });
changes("a gold flag", "use-check", (s) => { s.cases[0].used = !s.cases[0].used; });
changes("an owner message", "use-check", (s) => { s.cases[0].owner += " Edited."; });
changes("a reply", "use-check", (s) => { s.cases[0].reply += " Edited."; });
changes("a memory", "use-check", (s) => { s.cases[0].memory.text += " Edited."; });
changes("a kind", "use-check", (s) => { s.cases[0].kind += "-edited"; });
changes("a candidate's gold", "recall", (s) => { s.cases[0].candidates[0].relevant = !s.cases[0].candidates[0].relevant; });
changes("a candidate's kind", "recall", (s) => { s.cases[0].candidates[0].kind += "-edited"; });
changes("a candidate's text", "recall", (s) => { s.cases[0].candidates[0].text += " Edited."; });
changes("an owner message", "recall", (s) => { s.cases[0].owner += " Edited."; });
changes("passBar", "recall", (s) => { s.passBar[0] += " edited"; });
changes("a request", "skill", (s) => { s.offSkills[0].request += " Edited."; });
// Only a string is prose: a why or an about that isn't a string is kept, so editing it changes the cases hash.
{
  const file = SETS["working-note"];
  const whyObject = (text) => variant(file, (s) => { s.cases[0].why = { text }; }).casesSha256;
  const whyArray = (text) => variant(file, (s) => { s.cases[0].add[0].why = [text]; }).casesSha256;
  const aboutObject = (text) => variant(file, (s) => { s.about = { text }; }).casesSha256;
  if (whyObject("a") === whyObject("b")) bad.push("H2 a why that is an object is kept (an edit to it changes the cases hash)");
  if (whyArray("a") === whyArray("b")) bad.push("H2 a why that is an array is kept (an edit to it changes the cases hash)");
  if (aboutObject("a") === aboutObject("b")) bad.push("H2 an about that isn't a string is kept (an edit to it changes the cases hash)");
}
// On small sets written as JSON text (so the keys reach JSON.parse as written).
{
  const h = (text) => probeSetHashes(Buffer.from(text)).casesSha256;
  const differ = (label, a, b) => { if (h(a) === h(b)) bad.push(`H2 ${label}`); };
  // Only the top-level about, description and scoring are prose: below the top level they are kept.
  for (const k of ["about", "description", "scoring"]) differ(`a ${k} inside a case is kept (only the top-level one is prose)`, `{"cases":[{"${k}":"a"}]}`, `{"cases":[{"${k}":"b"}]}`);
  // A __proto__, constructor or prototype key is kept like any other key.
  for (const k of ["__proto__", "constructor", "prototype"]) {
    differ(`a ${k} key is kept (an edit under it changes the cases hash)`, `{"cases":[{"id":"a","${k}":{"relevant":false}}]}`, `{"cases":[{"id":"a","${k}":{"relevant":true}}]}`);
    differ(`a ${k} key added changes the cases hash`, '{"cases":[{"id":"a"}]}', `{"cases":[{"id":"a","${k}":{}}]}`);
    differ(`a top-level ${k} with a number is kept`, `{"${k}":1,"cases":[]}`, `{"${k}":2,"cases":[]}`);
  }
  // A number too large for a double is refused, not hashed as null.
  for (const n of ["1e999", "-1e999"]) {
    try {
      h(`{"cases":[{"used":${n}}]}`);
      bad.push(`H2 a number too large for a double (${n}) is refused, not hashed as null`);
    } catch (error) {
      if (!/a number too large for a double/.test(String(error))) bad.push(`H2 a number too large for a double (${n}) is refused, named: ${error}`);
    }
  }
  // Strings are hashed as they are, a null is kept, and keys sort by UTF-16 code units.
  // Built from code points so no editor can normalize them: U+00E9 against e followed by U+0301.
  const nfc = String.fromCodePoint(0xe9);
  const nfd = "e" + String.fromCodePoint(0x301);
  differ("NFC and NFD text differ (no normalizing)", JSON.stringify({ cases: [{ owner: nfc }] }), JSON.stringify({ cases: [{ owner: nfd }] }));
  // A key or path is printed on one line: a C0 or C1 control or a line or paragraph separator makes it a JSON string.
  // Controls and separators (they break a line); bidi overrides, isolates and marks and zero-width characters (they
  // reorder or hide what a line shows). Each is built from its code point.
  const LINE_BREAKERS = [0x0a, 0x0d, 0x1b, 0x7f, 0x85, 0x2028, 0x2029];
  const HIDERS = [0x200b, 0x200c, 0x200d, 0x200e, 0x200f, 0x202a, 0x202b, 0x202c, 0x202d, 0x202e, 0x2066, 0x2067, 0x2068, 0x2069, 0xfeff];
  const escapedCodes = new Set([...LINE_BREAKERS, ...HIDERS]);
  const raw = (text) => [...text].some((ch) => { const c = ch.codePointAt(0); return c < 0x20 || (c >= 0x7f && c <= 0x9f) || escapedCodes.has(c); });
  const shownOk = (code) => {
    const key = `a${String.fromCodePoint(code)}b`;
    const shown = printable(key);
    let back;
    try { back = JSON.parse(shown); } catch { back = undefined; }
    return shown.startsWith('"') && !raw(shown) && back === key;
  };
  for (const code of LINE_BREAKERS) if (!shownOk(code)) bad.push(`H2 a key holding U+${code.toString(16).padStart(4, "0")} is printed as a JSON string with no line-breaking character: ${JSON.stringify(printable(`a${String.fromCodePoint(code)}b`))}`);
  const hidden = HIDERS.filter((code) => !shownOk(code));
  if (hidden.length) bad.push(`H2 a key holding a bidi or zero-width character is printed as a JSON string with none left raw: ${hidden.map((c) => "U+" + c.toString(16).padStart(4, "0")).join(" ")}`);
  if (printable("cases[].add[].why") !== "cases[].add[].why") bad.push("H2 an ordinary path is printed as it is");
  differ("whitespace in a message counts (no trimming)", '{"cases":[{"owner":"a"}]}', '{"cases":[{"owner":"a "}]}');
  differ("case in a message counts (no lowercasing)", '{"cases":[{"owner":"A"}]}', '{"cases":[{"owner":"a"}]}');
  differ("a null is kept", '{"cases":[{"guard":null}]}', '{"cases":[{}]}');
  if (canonicalJson({ "é": 1, z: 2, Z: 3, a: 4 }) !== '{"Z":3,"a":4,"z":2,"é":1}') bad.push("H2 keys sort by UTF-16 code units, not by locale: " + canonicalJson({ "é": 1, z: 2, Z: 3, a: 4 }));
}
// The same set saved with another key order (reversed at every depth) and indentation: same cases hash, another file hash.
{
  const reorder = (value) => (Array.isArray(value) ? value.map(reorder) : value && typeof value === "object" ? Object.fromEntries(Object.keys(value).reverse().map((k) => [k, reorder(value[k])])) : value);
  for (const [name, file] of Object.entries(SETS)) {
    const original = fs.readFileSync(file);
    const resaved = Buffer.from(JSON.stringify(reorder(load(file)), null, 4) + "\n");
    const a = probeSetHashes(original);
    const b = probeSetHashes(resaved);
    if (a.casesSha256 !== b.casesSha256 || a.fileSha256 === b.fileSha256) bad.push(`H2 ${name} saved with another key order and indentation: same cases hash, another file hash: ${JSON.stringify({ cases: [a.casesSha256, b.casesSha256], file: [a.fileSha256, b.fileSha256] })}`);
  }
}
// The canonical JSON on a known value.
if (canonicalJson({ b: 1, a: [{ d: "xé", c: null }, 2.5], "é": true }) !== '{"a":[{"c":null,"d":"xé"},2.5],"b":1,"é":true}') bad.push("H2 the canonical JSON: sorted keys at every depth, no whitespace: " + canonicalJson({ b: 1, a: [{ d: "xé", c: null }, 2.5], "é": true }));

// H3. The doc states the definition next to the probe sets.
{
  const doc = fs.readFileSync("docs/refactor/MEMORY_STRATEGY.md", "utf8");
  const para = doc.split("\n").find((line) => line.startsWith("**Probe set hashes.**")) ?? "";
  for (const phrase of ["--cases-hash", "`about`", "`description`", "`scoring`", "`why`", "sorted keys at every depth, no whitespace, UTF-8", "only when its value is a string", "`scripts/probe-set-hash.mjs`", "the one reference implementation"]) if (!para.includes(phrase)) bad.push(`H3 the doc's probe set hashes paragraph states: ${phrase}`);
  const learningAt = doc.indexOf("**The learning probe set.**");
  const hashesAt = doc.indexOf("**Probe set hashes.**");
  if (!(learningAt >= 0 && hashesAt > learningAt && doc.slice(learningAt, hashesAt).split("\n").length <= 3)) bad.push("H3 the paragraph sits right after the learning probe set's");
}

if (bad.length) { console.error(bad.map((b) => "FAIL " + b).join("\n")); process.exit(1); }
console.log("probe set hash rows ok");
JS
echo "Probe set hash smoke test passed."
