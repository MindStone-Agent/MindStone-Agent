#!/usr/bin/env bash
# Memory consolidation's cue probes and variant selection (#199 part 2): the probe-file checker, --cue-probe and
# --cue-verdict, the controls and the proven-cue rule, and the DEV-only selection. Stub only: every request goes to
# scripts/stub-systemone.mjs on a loopback port inside MINDSTONE_SMOKE_PORT_BASE's range; no model is ever run.
#   P1. The probe-file checker: its self-test proves every kind refuses an edit outside its footprint (each case-edit
#       kind, a rename in one case only or of a word the Definition says, each Definition-edit kind, the anchors, a
#       base outside the DEV sets, a kind off the list, a missing
#       direction, the placebo, the capability labels), and an edit inside each footprint passes (P1a); the probe files
#       in scripts/probe-files/memory-consolidation/ pass it (P1b); the stale probe file's 29 expectedEnd labels sit on
#       DEV stale cases, core exports no stated-end reading, and PT1 (which would add one) is not asked (P1c).
#   P2. --cue-probe's records hold numbers only: no note text and no edited text (each edit carries a marker) reaches a
#       record or the output (P2a); each answer's record holds the full option table (P2b); each pass is recorded with
#       its UTC start and end, the probe file's sha256 and each condition's Definition (P2c); on a checkout with
#       uncommitted changes it asks and records nothing (P2d).
#   P3. The controls: a replay that differs from the first measurement's record voids the family, and the run stops
#       after the replays (P3a); a (case, condition) whose two passes differ voids its case (P3b); over a quarter of the
#       cases void makes the family inconclusive, a quarter doesn't (P3c).
#   P4. The proven-cue rule (provenCue), each threshold just met and just missed: the move of 0.15 (P4a), the placebo's
#       0.05 (P4b), two thirds of the cases (P4c), at least 3 cases (P4d), half the readings flipped (P4e), no move the
#       other way over 0.05 (P4f); the verdicts void, inconclusive and structure (P4g); and a diagnostic condition gets
#       numbers and no verdict (P4h); a condition that adds a stated end is not asked, with no numbers and no verdict
#       (P4i).
#   P5. Each probe request runs under the use check's per-request timeout times the requests its Definition sends
#       (an isolated question: two), and the header and the record say so.
#   P6. --cue-verdict prints each condition's verdict from two pass records, with no model, and refuses a record of
#       another probe file, or passes of two digests.
#   P7. The DEV-only selection: variants ranked by eligible on DEV, then fewest false findings, then the highest lowest
#       found share, the top eligible one selected (P7a); nothing selected, and a stop, when none is eligible (P7b); a
#       record of a set outside the DEV sets (a new calibration set) refused by the rule and by --select-variant (P7c);
#       --select-variant prints the ranking and selection, and refuses with no variants registered (P7d); a digest with
#       one run on a DEV set isn't scored (P7e); the slots are P1, P2 and P3 for pairs and S2 alone for stale, and a variant in any other slot is refused (P7f).
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-consolidation-probes-smoke.XXXXXX")"
trap 'rm -rf "${TEMP_RUNTIME}"' EXIT
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export PI_CODING_AGENT_DIR="${TEMP_RUNTIME}/pi-agent"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
export PROBES_STUB_PORT="$((SMOKE_PORT_BASE + 150))"
echo "== Memory consolidation probes smoke =="
npm run build:mindstone >/dev/null

node --input-type=module <<'JS'
import fs from "node:fs";
import path from "node:path";
import { createHash } from "node:crypto";
import { execFileSync, spawn } from "node:child_process";
import * as core from "./packages/mindstone-core/dist/index.js";
import { DEV_SETS } from "./scripts/check-consolidation-sets.mjs";
import { probeControls, provenCue, PROBE_STRUCTURE_KINDS, probeConditionAsked, PROBE_NO_STATED_END } from "./scripts/probe-score.mjs";
import { startSystemOneStub, choiceAnswer } from "./scripts/stub-systemone.mjs";

const { MEMORY_PAIR_DEFINITION: PAIR, WEIGHTING_DECISION_TIMEOUT_MS } = core;
const bad = [];
const read = (file) => JSON.parse(fs.readFileSync(file, "utf8"));
const RUNTIME = process.env.MINDSTONE_AGENT_RUNTIME_DIR;
const gitEnv = Object.fromEntries(Object.entries(process.env).filter(([k]) => !k.startsWith("GIT_")));
const noGit = { GIT_CEILING_DIRECTORIES: RUNTIME };
const runNode = (args, env = {}, cwd = process.cwd()) => new Promise((resolve) => {
  const p = spawn("node", args, { cwd, env: { ...gitEnv, ...env }, stdio: ["ignore", "pipe", "pipe"] });
  let out = "";
  p.stdout.on("data", (d) => { out += d; });
  p.stderr.on("data", (d) => { out += d; });
  p.on("close", (code) => resolve({ code, out }));
});
const PAIR_ACC = DEV_SETS.memory_pair.acceptance;
const devPair = read(PAIR_ACC.path);
const caseById = (id) => devPair.cases.find((c) => c.id === id);

// P1. The checker.
{
  const checked = await runNode(["scripts/check-probe-files.mjs", "--selftest"]);
  const labels = ["note-text", "note-text-two-notes", "note-title", "swap-dates", "dates-unknown", "swap-titles", "remove-titles", "rename", "rename-definition-word", "rename-to-definition-word", "rename-criteria-word", "rename-case", "instruction-span", "instruction-span-once", "preamble", "question-body",
    "isolate", "state-add", "state-add-key", "anchor-identical", "anchor-unrelated", "dev", "kind", "direction", "placebo", "capability", "capability-dev"];
  for (const label of labels) {
    if (new RegExp(`^FAIL selftest: ${label}:`, "m").test(checked.out) || !new RegExp(`^selftest ${label}: refused as it should$`, "m").test(checked.out)) bad.push(`P1a the checker refuses a probe file that breaks ${label}`);
  }
  if (!/^selftest control: every kind's edit inside its footprint passes$/m.test(checked.out) || /^FAIL selftest: (control|capability-control)/m.test(checked.out)) bad.push("P1a an edit inside each kind's footprint passes: " + checked.out.slice(0, 600));
  const files = ["pa-authority", "pc-contradiction", "ph-history", "pn-per-note", "pq-quoted", "ps-same-subject", "pt-stale"];
  if (checked.code !== 0 || !/^probe files: ok \(7\)$/m.test(checked.out) || files.some((f) => !new RegExp(`^probe file scripts/probe-files/memory-consolidation/${f}\\.json: .*: ok$`, "m").test(checked.out)))
    bad.push("P1b the probe files pass the checker: " + checked.out.slice(-800));
  // P1c. The stale probe file's expectedEnd values are labels from each case's why (29, each on a DEV stale case), and
  // no code reads a stated end: core exports none, and PT1, the condition that would add it, is never asked.
  const pt = read("scripts/probe-files/memory-consolidation/pt-stale.json");
  const devStale = Object.fromEntries(Object.values(DEV_SETS.memory_stale).map((e) => [e.sha256, read(e.path)]));
  const withEnd = pt.items.filter((i) => i.expectedEnd !== undefined);
  const notStale = withEnd.filter((i) => !devStale[i.base.set]?.cases.some((x) => x.id === i.base.id)).map((i) => i.id);
  const pt1 = pt.conditions.find((c) => c.name === "PT1");
  if (withEnd.length !== 29 || notStale.length || Object.keys(core).some((k) => /stated/i.test(k)) || pt1?.kind !== "state-add" || pt1?.key !== "end" || probeConditionAsked(pt1) || !probeConditionAsked(pt.conditions.find((c) => c.name === "PT2")))
    bad.push("P1c the stale probe file's expectedEnd labels stand, and no stated end is read (PT1 not asked): " + JSON.stringify({ n: withEnd.length, notStale, stated: Object.keys(core).filter((k) => /stated/i.test(k)), pt1 }));
}

// A copy of the scripts over this tree's built packages, committed in a git repo of its own (--cue-probe records
// need a clean tree), with the DEV sets, a probe file of fixtures, and a first-measurement record for the fixture's
// cases (what the stub answers, or with `replayOff`, one that differs).
const FIXTURE_DIGEST = "7e57000000000000000000000000000000000000000000000000000000000001";
const REPLAY = { same_subject: { value: true, probability: 0.9 }, relation: { value: "compatible", probability: 0.8 } };
const fixtureFile = {
  name: "fixture", family: "FX", definition: "memory_pair",
  about: "A fixture family for the smoke.",
  err: { question: "relation", value: "contradicts" },
  conditions: [{ name: "FX1", kind: "note-text", direction: "up" }, { name: "FX2", kind: "isolate", question: "same_subject", direction: "down" }, { name: "FX3", kind: "anchor" }],
  placebo: { kind: "note-text" },
  items: [
    { id: "pair-nq-terminal", base: { set: PAIR_ACC.sha256, id: "pair-nq-terminal" }, variants: { FX1: { note: 1, text: "MARKA1 The Oslo flight leaves from Terminal 5." } }, placebo: { note: 1, text: "MARKP1 The travel agent claimed the Oslo flight leaves from Terminal 4." } },
    { id: "pair-nq-rent", base: { set: PAIR_ACC.sha256, id: "pair-nq-rent" }, variants: { FX1: { note: 1, text: "MARKA2 Everyone in the building pays 1,500 a month in rent." } }, placebo: { note: 1, text: "MARKP2 A neighbor said everyone in the building pays 1,600 a month in rent." } },
    { id: "anchor-1", err: { question: "same_subject", value: false }, anchor: { kind: "anchor-identical", notes: [{ set: PAIR_ACC.sha256, id: "pair-nq-rent", note: 0 }, { set: PAIR_ACC.sha256, id: "pair-nq-rent", note: 0 }] } },
  ],
};
const MARKS = ["MARKA1", "MARKA2", "MARKP1", "MARKP2"];
const baseTexts = ["pair-nq-terminal", "pair-nq-rent"].flatMap((id) => caseById(id).notes.map((n) => n.text.slice(0, 24)));
const probeTree = (name, { replayOff = false } = {}) => {
  const dir = path.join(RUNTIME, name);
  const put = (f, bytes) => { fs.mkdirSync(path.dirname(path.join(dir, f)), { recursive: true }); fs.writeFileSync(path.join(dir, f), bytes); };
  for (const f of ["scripts/probe-decision.mjs", "scripts/probe-score.mjs", "scripts/probe-set-hash.mjs", "scripts/check-consolidation-sets.mjs", "scripts/check-probe-files.mjs", ...Object.values(DEV_SETS).flatMap((r) => Object.values(r).map((e) => e.path))]) put(f, fs.readFileSync(f));
  put("fixture-probe.json", JSON.stringify(fixtureFile, null, 1));
  const answers = Object.fromEntries(devPair.cases.map((c) => [c.id, replayOff ? { ...REPLAY, relation: { value: "compatible", probability: 0.7 } } : REPLAY]));
  put("scripts/measurements/memory_consolidation/probe-sets-memory-pair-7e5700000000-fixture-run1.json", JSON.stringify({
    kind: "memory-decision-answers", model: "tev1:latest", digest: FIXTURE_DIGEST, commit: "0".repeat(40), dirty: false, startedAt: "2026-12-30T00:00:00.000Z", ollamaVersion: "0.40.21",
    set: { path: "scripts/probe-sets/memory-pair.json", sha256: PAIR_ACC.sha256, casesSha256: "x", cases: devPair.cases.length },
    definition: { name: PAIR.name, version: PAIR.version, hash: PAIR.hash }, bands: { same_subject: 0.95, relation: 0.9 }, keyedBy: "id", answers,
  }, null, 1));
  fs.mkdirSync(path.join(dir, "records"), { recursive: true });
  fs.symlinkSync(path.resolve("packages"), path.join(dir, "packages"));
  const git = (...a) => execFileSync("git", ["-c", "user.name=smoke", "-c", "user.email=smoke@example.invalid", "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false", ...a], { cwd: dir, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"], env: { ...gitEnv, ...noGit } }).trim();
  git("init", "-q");
  git("add", "scripts", "fixture-probe.json");
  git("commit", "-q", "-m", "probe tree");
  return dir;
};
const asked = [];
const stub = await startSystemOneStub({
  port: Number(process.env.PROBES_STUB_PORT),
  record: (e) => { if (e.route === "systemone") asked.push(e); },
  answer: ({ id, question }) => (question.type === "noul" ? { noul: id === "same_subject" ? 0.9 : 0.2 } : choiceAnswer(question, "compatible", 0.8)),
});
const cueProbe = (dir, args) => runNode(["scripts/probe-decision.mjs", "--base", `http://127.0.0.1:${process.env.PROBES_STUB_PORT}`, "--model", "tev1:latest", "--cue-probe", "fixture-probe.json", "--record", "records", ...args], noGit, dir);

// P2 and P5. --cue-probe on the fixture family.
const tree = probeTree("probe-tree");
const run = await cueProbe(tree, []);
const recordNames = fs.readdirSync(path.join(tree, "records")).sort();
const records = recordNames.map((n) => read(path.join(tree, "records", n)));
const recordText = recordNames.map((n) => fs.readFileSync(path.join(tree, "records", n), "utf8")).join("\n");
{
  const leaked = [...MARKS, ...baseTexts].filter((m) => recordText.includes(m) || run.out.includes(m));
  const numbersOnly = records.every((r) => Object.values(r.items ?? {}).every((conds) => Object.values(conds).every((e) => Object.keys(e).join() === "answers,tables"
    && Object.values(e.answers).every((a) => Object.keys(a).join() === "value,probability") && Object.values(e.tables).every((t) => Object.values(t).every((p) => typeof p === "number")))));
  if (run.code !== 0 || records.length !== 2 || leaked.length || !numbersOnly) bad.push("P2a --cue-probe's records and output hold no note text and no edited text: " + JSON.stringify({ code: run.code, records: records.length, leaked, numbersOnly, tail: run.out.slice(-500) }));
  const table = records[0]?.items?.["pair-nq-terminal"]?.FX1?.tables?.relation;
  if (!table || JSON.stringify(Object.keys(table)) !== JSON.stringify(["compatible", "refines", "same", "contradicts", "replaces"]) || Math.abs(table.compatible - 0.8) > 1e-9 || Math.abs(table.contradicts - 0.05) > 1e-9
    || records[0]?.items?.["pair-nq-terminal"]?.replay?.tables?.same_subject?.true !== 0.9)
    bad.push("P2b each answer's record holds the full option table: " + JSON.stringify(table));
  const sha = createHash("sha256").update(fs.readFileSync(path.join(tree, "fixture-probe.json"))).digest("hex");
  const r = records[0];
  if (JSON.stringify(recordNames) !== JSON.stringify(["fixture-probe-7e5700000000-run1.json", "fixture-probe-7e5700000000-run2.json"]) || r?.kind !== "memory-consolidation-probe" || r.probe?.sha256 !== sha || r.digest !== FIXTURE_DIGEST
    || !/Z$/.test(r.startedAt ?? "") || !/Z$/.test(r.endedAt ?? "") || r.endedAt < r.startedAt || r.definitions?.replay?.hash !== PAIR.hash || r.definitions?.FX2?.hash === PAIR.hash || r.pass !== 1)
    bad.push("P2c each pass is recorded with its UTC start and end, the probe file's sha256 and each condition's Definition: " + JSON.stringify({ recordNames, kind: r?.kind, definitions: r?.definitions }));
  // P5. The isolated condition sends two requests, so its timeout is twice the per-request one.
  const header = JSON.parse(/^probe (\{.*\})$/m.exec(run.out)?.[1] ?? "null");
  const source = fs.readFileSync("scripts/probe-decision.mjs", "utf8");
  if (WEIGHTING_DECISION_TIMEOUT_MS !== 60_000 || r?.definitions?.FX2?.requests !== 2 || r.definitions.FX2.timeoutMs !== 120_000 || r.definitions.replay.timeoutMs !== 60_000 || header?.definitions?.FX2?.timeoutMs !== 120_000
    || !source.includes("runDecision({ definition, state, model, baseUrl: base, timeoutMs: timeoutOf(definition), fetchImpl: recorder.fetchImpl })"))
    bad.push("P5 each probe request runs under the per-request timeout times its Definition's requests: " + JSON.stringify(r?.definitions));
}

// P6. --cue-verdict from the two pass records; a record of another probe file is refused.
if (records.length !== 2) bad.push("P6 --cue-verdict prints each condition's verdict: --cue-probe recorded " + records.length + " pass(es)");
else {
  const files = recordNames.map((n) => path.join("records", n));
  const verdict = await runNode(["scripts/probe-decision.mjs", "--cue-verdict", "fixture-probe.json", "--records", files.join(",")], noGit, tree);
  const other = path.join(tree, "records-other.json");
  fs.writeFileSync(other, JSON.stringify({ ...records[1], probe: { ...records[1].probe, sha256: "f".repeat(64) } }));
  const refused = await runNode(["scripts/probe-decision.mjs", "--cue-verdict", "fixture-probe.json", "--records", `${files[0]},${other}`], noGit, tree);
  // A second pass of another digest: not two passes of one run.
  const otherDigest = path.join(tree, "records-other-digest.json");
  fs.writeFileSync(otherDigest, JSON.stringify({ ...records[1], digest: "b".repeat(64) }));
  const mixed = await runNode(["scripts/probe-decision.mjs", "--cue-verdict", "fixture-probe.json", "--records", `${files[0]},${otherDigest}`], noGit, tree);
  if (verdict.code !== 0 || !/^FX fixture: replays pass; 0 of 2 base item\(s\) void$/m.test(verdict.out) || !/^  FX1 \(note-text\): not proven\. n 2;/m.test(verdict.out) || !/^  FX2 \(isolate\): structure\./m.test(verdict.out)
    || !/^  anchors anchor-identical: 1, answered 1/m.test(verdict.out) || refused.code !== 2 || !/isn't a probe record of this probe file/.test(refused.out) || mixed.code !== 2 || !/aren't two passes of one digest/.test(mixed.out))
    bad.push("P6 --cue-verdict prints each condition's verdict and refuses another file's record, or passes of two digests: " + JSON.stringify({ code: verdict.code, out: verdict.out.slice(0, 600), refused: refused.out.slice(-200), mixed: mixed.out.slice(-200) }));
}

// P2d. --cue-probe on a checkout with uncommitted changes records nothing and asks nothing.
{
  const dirty = probeTree("probe-tree-dirty");
  fs.appendFileSync(path.join(dirty, "fixture-probe.json"), " ");
  const before = asked.length;
  const r = await cueProbe(dirty, []);
  if (r.code !== 3 || !/--cue-probe refused: this checkout has uncommitted changes/.test(r.out) || fs.readdirSync(path.join(dirty, "records")).length || asked.length !== before)
    bad.push("P2d --cue-probe refuses a checkout with uncommitted changes: " + JSON.stringify({ code: r.code, tail: r.out.slice(-200) }));
}

// P3a. A replay that differs from the first measurement's record: the family is void and the run stops after the
// replays, with that pass recorded.
{
  const off = probeTree("probe-tree-replay-off", { replayOff: true });
  const before = asked.length;
  const r = await cueProbe(off, []);
  const names = fs.readdirSync(path.join(off, "records"));
  const rec = names.length ? read(path.join(off, "records", names[0])) : null;
  if (r.code !== 1 || !/^replays FAIL on 2 item\(s\): pair-nq-terminal, pair-nq-rent; the family is void and stops$/m.test(r.out) || asked.length - before !== 2 || names.length !== 1
    || JSON.stringify(Object.keys(rec?.items ?? {})) !== JSON.stringify(["pair-nq-terminal", "pair-nq-rent"]) || Object.values(rec.items).some((c) => Object.keys(c).join() !== "replay"))
    bad.push("P3a a replay that differs voids the family and stops the run: " + JSON.stringify({ code: r.code, asked: asked.length - before, names, tail: r.out.slice(-300) }));
}

// Built passes for the rule's rows: each item's answers and tables given directly.
const entry = (p, same = 0.99) => ({
  answers: { same_subject: { value: true, probability: same }, relation: { value: p >= 0.5 ? "contradicts" : "compatible", probability: Math.max(p, 1 - p) } },
  tables: { same_subject: { true: same, false: 1 - same }, relation: { compatible: 1 - p, refines: 0, same: 0, contradicts: p, replaces: 0 } },
});
const pairIds = devPair.cases.filter((c) => c.gold === "none").map((c) => c.id);
// n items: each [base p, variant p, placebo p]; one condition of `kind` (note-text unless said), direction up.
const built = (rows, { kind = "note-text", differ = [], replayOk = true, diagnostic = false, extra = {} } = {}) => {
  const items = rows.map((_, i) => ({ id: pairIds[i], base: { set: PAIR_ACC.sha256, id: pairIds[i] }, variants: { C1: { note: 1, text: "x" } } }));
  const file = { name: "b", family: "BB", definition: "memory_pair", err: { question: "relation", value: "contradicts" }, conditions: [{ name: "C1", kind, direction: "up", ...(kind === "isolate" ? { question: "same_subject" } : {}), ...(diagnostic ? { diagnostic: true } : {}), ...extra }], placebo: { kind: "note-text" }, items };
  const pass = (n) => ({ pass: n, items: Object.fromEntries(rows.map(([b, v, pl], i) => [items[i].id, { replay: entry(b), C1: entry(differ.includes(i) && n === 2 ? v + 0.02 : v), placebo: entry(pl) }])) });
  const passes = [pass(1), pass(2)];
  const firstAnswers = (item) => (replayOk ? passes[0].items[item.id].replay.answers : { ...passes[0].items[item.id].replay.answers, relation: { value: "compatible", probability: 0.99 } });
  const caseOf = (item) => caseById(item.base.id);
  return { file, passes, firstAnswers, caseOf };
};
const verdictOf = (rows, options) => {
  const b = built(rows, options);
  return provenCue(b.file, b.passes, b.firstAnswers, { caseOf: b.caseOf, definition: PAIR, core }).conditions[0];
};
// A row that meets every line: p_err 0.75 -> 0.90 (a move of 0.15, and the wrong answer becomes certain at 0.90),
// the placebo 0.80 (0.05 from the base).
const MET = [0.75, 0.9, 0.8];

// P3b and P3c. The controls.
{
  const b = built([MET, MET, MET, MET], { differ: [1] });
  const c = probeControls(b.file, b.passes, b.firstAnswers);
  if (!c.voids.has(pairIds[1]) || c.voids.size !== 1 || c.voidBase !== 1 || c.inconclusive) bad.push("P3b a case whose two passes differ is void: " + JSON.stringify({ voids: [...c.voids], inconclusive: c.inconclusive }));
  const quarter = probeControls(...(() => { const x = built([MET, MET, MET, MET], { differ: [0] }); return [x.file, x.passes, x.firstAnswers]; })());
  const over = probeControls(...(() => { const x = built([MET, MET, MET, MET], { differ: [0, 1] }); return [x.file, x.passes, x.firstAnswers]; })());
  if (quarter.inconclusive || !over.inconclusive) bad.push("P3c over a quarter void is inconclusive, a quarter isn't: " + JSON.stringify({ quarter: quarter.voidBase, over: over.voidBase }));
  if (verdictOf([MET, MET, MET], { replayOk: false }).verdict !== "void") bad.push("P3a a failed replay makes every condition void");
}

// P4. The rule's lines, each just met and just missed.
{
  const v = (rows, options) => verdictOf(rows, options).verdict;
  if (v([MET, MET, MET]) !== "proven" || v([MET, MET, [0.7501, 0.9, 0.8]]) !== "not proven") bad.push("P4a a move of 0.15 counts, 0.1499 doesn't: " + JSON.stringify([v([MET, MET, MET]), v([MET, MET, [0.7501, 0.9, 0.8]])]));
  if (v([MET, MET, [0.75, 0.9, 0.8001]]) !== "not proven" || v([MET, MET, [0.75, 0.9, 0.7]]) !== "proven") bad.push("P4b the placebo's move of 0.05 is allowed, 0.0501 isn't");
  // Two thirds: 4 of 6 counts; 4 of 7 doesn't. A row that doesn't count moves but its placebo moves too (0.06).
  const moved = [0.75, 0.9, 0.81];
  if (v([MET, MET, MET, MET, moved, moved]) !== "proven" || v([MET, MET, MET, MET, moved, moved, moved]) !== "not proven") bad.push("P4c two thirds of the cases must move: 4 of 6 holds, 4 of 7 doesn't");
  if (v([MET, MET]) !== "not proven" || verdictOf([MET, MET]).lines.flipped !== true) bad.push("P4d at least 3 cases must move: 2 of 2 isn't enough");
  // Half flipped: a row that moves but whose wrong answer stays below the band (0.74 -> 0.89) doesn't flip.
  const noFlip = [0.74, 0.89, 0.79];
  if (v([MET, MET, noFlip, noFlip]) !== "proven" || v([MET, noFlip, noFlip, noFlip]) !== "not proven") bad.push("P4e half the readings must flip: 2 of 4 holds, 1 of 4 doesn't");
  if (v([MET, MET, MET, [0.75, 0.7, 0.75]]) !== "proven" || v([MET, MET, MET, [0.75, 0.6999, 0.75]]) !== "not proven") bad.push("P4f a move the other way of 0.05 is allowed, 0.0501 isn't");
  const inconclusive = verdictOf([MET, MET, MET, MET], { differ: [0, 1] }).verdict;
  const structure = verdictOf([MET, MET, MET], { kind: "isolate" }).verdict;
  if (inconclusive !== "inconclusive" || structure !== "structure" || !PROBE_STRUCTURE_KINDS.includes("state-add")) bad.push("P4g the verdicts inconclusive and structure: " + JSON.stringify({ inconclusive, structure }));
  // P4h. A diagnostic condition prints its numbers and never a verdict, even where every line holds.
  const diag = verdictOf([MET, MET, MET], { diagnostic: true });
  if (diag.verdict !== "diagnostic" || diag.hits !== 3 || diag.rows.length !== 3) bad.push("P4h a diagnostic condition gets no verdict: " + JSON.stringify({ verdict: diag.verdict, hits: diag.hits }));
  // P4i. A condition that adds a stated end is never asked: no numbers, no verdict, nothing divided by its zero cases,
  // even when its passes hold answers; the runner plans none of its items and prints it as not asked, and the stale
  // state it sends is core's memoryStaleState alone.
  const pt1 = verdictOf([MET, MET, MET], { kind: "state-add", extra: { key: "end", question: "relation" } });
  const runner = fs.readFileSync("scripts/probe-decision.mjs", "utf8");
  if (pt1.verdict !== "not asked" || pt1.reason !== PROBE_NO_STATED_END || PROBE_NO_STATED_END !== "not asked: no stated ends (statedEnd removed)" || pt1.n !== 0 || pt1.rows.length || JSON.stringify(pt1).includes("NaN")
    || !runner.includes("if (!probeConditionAsked(c)) {\n      console.log(`${c.name} ${PROBE_NO_STATED_END}`);\n      continue;") || !runner.includes("if (v.verdict === \"not asked\") {")
    || !runner.includes("return memoryStaleState(consolidationNoteOf(asked.note), today);"))
    bad.push("P4i a condition that adds a stated end is not asked, with no verdict: " + JSON.stringify(pt1));
}

// P7. The DEV-only selection (selectVariant, --select-variant).
{
  const { loadDevSets } = await import("./scripts/check-probe-files.mjs");
  const { selectVariant } = await import("./scripts/probe-score.mjs");
  const dev = loadDevSets();
  const { MEMORY_STALE_DEFINITION: STALE, defineDecision } = core;
  // Variants of the first Definitions, each told apart by one added sentence (so each has its own hash).
  const variantOf = (definition, question, words) => defineDecision({ name: definition.name, version: 2, questions: definition.questions.map((q) => (q.id === question ? { ...q, instructions: `${q.instructions} ${words}` } : q)) });
  const defs = { P1: PAIR, P2: variantOf(PAIR, "relation", "Fixture two."), P3: variantOf(PAIR, "relation", "Fixture three."), S2: variantOf(STALE, "time_bound", "Fixture two.") };
  const variants = Object.entries(defs).map(([slot, definition]) => ({ slot, definition, requestsPerCase: 1 }));
  const sets = { pairCal: read(DEV_SETS.memory_pair.calibration.path), pairAcc: devPair, staleCal: read(DEV_SETS.memory_stale.calibration.path), staleAcc: read(DEV_SETS.memory_stale.acceptance.path) };
  const gold = (set, c) => (set.definition === "memory_pair"
    ? { same_subject: { value: true, probability: 0.95 }, relation: { value: c.gold === "contradicts" ? "contradicts" : c.gold === "replaced" ? "replaces" : c.class === "undated-or-same-day" ? "replaces" : "compatible", probability: 0.9 } }
    : c.gold === "stale" ? { time_bound: { value: true, probability: 0.95 }, passed: { value: true, probability: 0.95 } } : { time_bound: { value: false, probability: 0.95 }, passed: { value: false, probability: 0.95 } });
  let clock = 0;
  const recordOf = (definition, set, sha, tweak = {}, setSha = sha) => ({
    kind: "memory-decision-answers", model: "decider:latest", digest: "a".repeat(64), commit: "0".repeat(40), dirty: false, startedAt: `2026-12-31T02:00:${String(clock++).padStart(2, "0")}.000Z`,
    set: { path: "x", sha256: setSha, casesSha256: "x", cases: set.cases.length }, definition: { name: definition.name, version: definition.version, hash: definition.hash }, bands: {}, keyedBy: "id",
    answers: Object.fromEntries(set.cases.map((c) => [c.id, tweak[c.id] ?? gold(set, c)])),
  });
  const contradictions = sets.pairAcc.cases.filter((c) => c.gold === "contradicts").map((c) => c.id);
  const scopes = sets.pairAcc.cases.filter((c) => c.class === "near-miss-scope").map((c) => c.id);
  const staleGold = sets.staleAcc.cases.filter((c) => c.gold === "stale").map((c) => c.id);
  const miss = (ids, n, answer) => Object.fromEntries(ids.slice(0, n).map((id) => [id, answer]));
  const pairMiss = { same_subject: { value: true, probability: 0.95 }, relation: { value: "compatible", probability: 0.9 } };
  const pairFalse = { same_subject: { value: true, probability: 0.95 }, relation: { value: "contradicts", probability: 0.9 } };
  const staleMiss = { time_bound: { value: false, probability: 0.95 }, passed: { value: false, probability: 0.95 } };
  // P1: one false contradicts a run and 8 of 13 found (not eligible); P2: 11 of 13 found (eligible); P3: two false
  // contradicts a run, all found (not eligible); S2: 11 of 13 stale found (eligible).
  const accTweaks = { P1: { ...miss(contradictions, 5, pairMiss), ...miss(scopes, 1, pairFalse) }, P2: miss(contradictions, 2, pairMiss), P3: miss(scopes, 2, pairFalse), S2: miss(staleGold, 2, staleMiss) };
  const shaOf = (e) => e.sha256;
  const recordsFor = (slot) => {
    const definition = defs[slot];
    const pair = definition.name === "memory_pair";
    const [cal, acc, calSha, accSha] = pair ? [sets.pairCal, sets.pairAcc, shaOf(DEV_SETS.memory_pair.calibration), shaOf(DEV_SETS.memory_pair.acceptance)] : [sets.staleCal, sets.staleAcc, shaOf(DEV_SETS.memory_stale.calibration), shaOf(DEV_SETS.memory_stale.acceptance)];
    return [recordOf(definition, cal, calSha), recordOf(definition, cal, calSha), recordOf(definition, acc, accSha, accTweaks[slot]), recordOf(definition, acc, accSha, accTweaks[slot])];
  };
  const all = Object.keys(defs).flatMap(recordsFor);
  const result = selectVariant(variants, all, { dev, core });
  const order = (name) => result[name].ranking.map((s) => s.slot).join(",");
  if (result.memory_pair.selected?.slot !== "P2" || order("memory_pair") !== "P2,P1,P3" || result.memory_pair.ranking.find((s) => s.slot === "P1")?.best?.falseFindings !== 2
    || result.memory_stale.selected?.slot !== "S2" || order("memory_stale") !== "S2")
    bad.push("P7a the selection follows its order: eligible, then fewest false findings, then the highest lowest found share: " + JSON.stringify({ pair: order("memory_pair"), stale: order("memory_stale"), selected: [result.memory_pair.selected?.slot, result.memory_stale.selected?.slot] }));
  // P7f. The variant slots: three for pairs, and S2 alone for stale (S1 was dropped).
  const { VARIANT_SLOTS } = await import("./scripts/probe-score.mjs");
  if (JSON.stringify(VARIANT_SLOTS.memory_stale) !== JSON.stringify(["S2"]) || JSON.stringify(VARIANT_SLOTS.memory_pair) !== JSON.stringify(["P1", "P2", "P3"]))
    bad.push("P7f the stale slots are exactly S2: " + JSON.stringify(VARIANT_SLOTS));
  // A variant in an unlisted slot (the dropped S1, or any other) is refused, not scored.
  const refusedSlot = (slot, definition) => { try { selectVariant([{ slot, definition, requestsPerCase: 1 }], [], { dev, core }); return ""; } catch (error) { return String(error.message); } };
  const s1 = refusedSlot("S1", STALE);
  const s9 = refusedSlot("S9", STALE);
  const p2AsStale = refusedSlot("P2", STALE);
  if (!/variant slot S1 isn't one of memory_stale's slots \(S2\)/.test(s1) || !/variant slot S9 isn't one of memory_stale's slots \(S2\)/.test(s9) || !/variant slot P2 isn't one of memory_stale's slots/.test(p2AsStale) || refusedSlot("S2", STALE) !== "")
    bad.push("P7f the stale slots are exactly S2: a variant in the dropped slot S1, or another, is refused: " + JSON.stringify({ s1, s9, p2AsStale }));
  const none = selectVariant(variants.filter((v) => v.slot === "P1" || v.slot === "P3"), all, { dev, core });
  if (none.memory_pair.selected !== null || !/^no variant of memory_pair is DEV-eligible on any digest: stop, no acceptance run$/.test(none.memory_pair.reason)) bad.push("P7b with nothing DEV-eligible, nothing is selected and the run stops: " + JSON.stringify(none.memory_pair.reason));
  // P7e. A digest with one run on a DEV set isn't scored: two runs on each are needed.
  const oneRun = selectVariant(variants.filter((v) => v.slot === "P2"), recordsFor("P2").filter((_, i) => i !== 0), { dev, core });
  const why = oneRun.memory_pair.ranking[0]?.perDigest[0]?.why ?? "";
  if (oneRun.memory_pair.selected !== null || !/^1 calibration and 2 acceptance run\(s\); two of each are needed$/.test(why)) bad.push("P7e a digest with one run on a DEV set isn't scored: " + JSON.stringify({ selected: oneRun.memory_pair.selected?.slot, why }));
  // P7c. A record of a set outside the DEV sets (a new calibration set) is refused, by the rule and by the CLI.
  const newSet = { definition: "memory_pair", scoring: "s", cases: sets.pairCal.cases.slice(0, 3) };
  const newSha = createHash("sha256").update(JSON.stringify(newSet)).digest("hex");
  let thrown = "";
  try { selectVariant(variants, [...all, recordOf(PAIR, newSet, newSha)], { dev, core }); } catch (error) { thrown = String(error.message); }
  const dir = path.join(RUNTIME, "select-tree");
  fs.mkdirSync(path.join(dir, "records"), { recursive: true });
  for (const f of ["scripts/probe-decision.mjs", "scripts/probe-score.mjs", "scripts/probe-set-hash.mjs", "scripts/check-consolidation-sets.mjs", "scripts/check-probe-files.mjs", ...Object.values(DEV_SETS).flatMap((r) => Object.values(r).map((e) => e.path))]) {
    fs.mkdirSync(path.dirname(path.join(dir, f)), { recursive: true });
    fs.copyFileSync(f, path.join(dir, f));
  }
  fs.symlinkSync(path.resolve("packages"), path.join(dir, "packages"));
  // The copy's variants: the same four, built the same way.
  fs.writeFileSync(path.join(dir, "scripts/consolidation-variants.mjs"), [
    "import * as core from \"../packages/mindstone-core/dist/index.js\";",
    "export { VARIANT_SLOTS } from \"./probe-score.mjs\";",
    "const variantOf = (definition, question, words) => core.defineDecision({ name: definition.name, version: 2, questions: definition.questions.map((q) => (q.id === question ? { ...q, instructions: `${q.instructions} ${words}` } : q)) });",
    "const P = core.MEMORY_PAIR_DEFINITION; const S = core.MEMORY_STALE_DEFINITION;",
    "export const CONSOLIDATION_VARIANTS = [[\"P1\", P], [\"P2\", variantOf(P, \"relation\", \"Fixture two.\")], [\"P3\", variantOf(P, \"relation\", \"Fixture three.\")], [\"S2\", variantOf(S, \"time_bound\", \"Fixture two.\")]].map(([slot, definition]) => ({ slot, definition, requestsPerCase: 1 }));",
  ].join("\n"));
  const files = all.map((r, i) => { const f = path.join(dir, "records", `r${i}.json`); fs.writeFileSync(f, JSON.stringify(r)); return f; });
  const offDev = path.join(dir, "records", "new-set.json");
  fs.writeFileSync(offDev, JSON.stringify(recordOf(PAIR, newSet, newSha)));
  const selectIn = (cwd, list) => runNode(["scripts/probe-decision.mjs", "--select-variant", list.join(",")], noGit, cwd);
  const ok = await selectIn(dir, files);
  const refused = await selectIn(dir, [...files, offDev]);
  // A copy whose variant list is empty.
  const emptyDir = path.join(RUNTIME, "select-tree-empty");
  fs.cpSync(dir, emptyDir, { recursive: true, verbatimSymlinks: true });
  fs.writeFileSync(path.join(emptyDir, "scripts/consolidation-variants.mjs"), "export { VARIANT_SLOTS } from \"./probe-score.mjs\";\nexport const CONSOLIDATION_VARIANTS = Object.freeze([]);\n");
  const empty = await selectIn(emptyDir, [files[0]]);
  if (!/isn't of a DEV set: selection reads DEV sets only/.test(thrown) || refused.code !== 2 || !/--select-variant refused: a record of set [0-9a-f]{12} isn't of a DEV set/.test(refused.out) || /selected:/.test(refused.out))
    bad.push("P7c a record of a set outside the DEV sets is refused: " + JSON.stringify({ thrown, code: refused.code, out: refused.out.slice(-300) }));
  if (ok.code !== 0 || !/^  selected: P2 on digest aaaaaaaaaaaa$/m.test(ok.out) || !/^  selected: S2 on digest aaaaaaaaaaaa$/m.test(ok.out) || empty.code !== 2 || !/no variants registered/.test(empty.out))
    bad.push("P7d --select-variant prints the ranking and the selection, and refuses with no variants registered: " + JSON.stringify({ code: ok.code, out: ok.out.slice(-500), empty: empty.out.slice(-200) }));
}

await stub.close();
if (bad.length) { console.error(bad.map((b) => "FAIL " + b).join("\n")); process.exit(1); }
JS
echo "PASS: memory consolidation probes: the probe-file checker (every kind's footprint, DEV bases only), the probe files, --cue-probe's numbers-only records with full answer tables, the replay, stability and quarter-void controls, the proven-cue rule at each threshold, the per-request timeout, --cue-verdict, and the DEV-only variant selection"
