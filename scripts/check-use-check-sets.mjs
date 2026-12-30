#!/usr/bin/env node
// The automatic use check's labeled sets (#199 part 1), checked with no model: each set well formed (a why on every
// case, booleans, unique ids, the planned kinds), the calibration set kept apart from the probe sets (no shared id, and
// no owner message, memory or reply whose words are as close as a Jaccard of 0.5 to the same field of any probe case),
// every search snippet at most 360 characters, and the echo threshold the code ships equal to the rule's choice on the
// calibration set (scripts/probe-score.mjs chooseEchoThreshold). Prints the counts by group and kind, every gold use's
// echo share, and the chosen threshold. Exit 1 on any problem.
//
//   npm run build:pi && npm run build:mindstone
//   node scripts/check-use-check-sets.mjs [--selftest]
import { readFileSync } from "node:fs";
import { holdTokens, textHolds, USE_CHECK_ECHO_THRESHOLD, quotableOwnerText } from "../packages/mindstone-core/dist/index.js";
import { AGENT_SAVE_STAND_INS } from "../packages/mindstone-gateway/dist/agent-saves.js";
import { chooseEchoThreshold, weightingGoldUse } from "./probe-score.mjs";

export const CALIBRATION_SET = "scripts/calibration-sets/experiential-weighting.json";
export const PROBE_SETS = ["scripts/probe-sets/experiential-weighting.json", "scripts/probe-sets/experiential-weighting-search.json"];
export const CLOSENESS_LIMIT = 0.5;
export const SNIPPET_MAX = 360;
/**
 * The kinds and counts the Gate 1 plan fixed for the calibration set, as the PM's label rulings changed them (2026-12-30:
 * recall +2 general-knowledge, +2 tone-only and +2 echo-paraphrase; search +6 hard non-uses).
 */
export const CALIBRATION_KINDS = {
  recall: { "restated-value": 8, "applied-preference": 6, inferred: 4, "near-echo-use": 6, "chunk-or-transcript": 6, echo: 9, "echo-paraphrase": 2, "tone-only": 9, "general-knowledge": 7, ignored: 6, "other-memory": 5, contradicted: 4, generic: 3, "same-topic": 3 },
  search: { "search-used": 6, "search-used-partial": 4, "search-not-used": 5, "search-topic-only": 4, "search-echo": 3, "search-cut": 2, "search-general-knowledge": 2, "search-other-memory": 2, "search-contradicted": 1, "search-echo-paraphrase": 1 },
};
/** The search probe group's kinds (the same rulings: +6 hard non-uses, +2 gold uses that apply or infer). */
export const SEARCH_PROBE_KINDS = { "search-used": 7, "search-used-partial": 5, "search-applied": 1, "search-inferred": 1, "search-not-used": 5, "search-topic-only": 5, "search-echo": 5, "search-cut": 3, "search-general-knowledge": 2, "search-other-memory": 2, "search-contradicted": 1, "search-echo-paraphrase": 1 };
/** Tone-only cases are labeled used false: only matching a tone isn't using a memory (the PM's ruling, 2026-12-30). */
export const TONE_ONLY_USED = false;

const jaccard = (a, b) => {
  const x = holdTokens(a);
  const y = holdTokens(b);
  if (x.size === 0 || y.size === 0) return 0;
  let n = 0;
  for (const t of x) if (y.has(t)) n += 1;
  return n / (x.size + y.size - n);
};

/** The owner's typed words as the gateway takes them. */
const ownerOf = (c) => {
  const q = quotableOwnerText(c.owner, { standIns: AGENT_SAVE_STAND_INS });
  return q.ok ? q.text.replace(/\n{3,}/g, "\n\n").trim() : "";
};

/** The echo share of a case (textHolds of the owner's words over the words the reply shares with the memory). */
export const echoShareOf = (c) => {
  const r = textHolds({ holder: ownerOf(c), text: c.memory.text, within: c.reply, threshold: 1 });
  return r.considered ? r.share : undefined;
};

/** Problems with one set: shape, ids, why, snippet length, kinds against the plan. */
export function setProblems(set, name, kinds) {
  const bad = [];
  if (!set || !Array.isArray(set.cases)) return [`${name}: no cases`];
  const ids = new Set();
  const counts = {};
  for (const c of set.cases) {
    const group = c.group ?? "recall";
    if (!c.id || typeof c.owner !== "string" || !c.owner || typeof c.reply !== "string" || !c.memory?.text || typeof c.used !== "boolean" || typeof c.depended !== "boolean" || typeof c.contradicted !== "boolean" || !c.kind) bad.push(`${name}: case ${c.id ?? "?"} is malformed`);
    if (typeof c.why !== "string" || c.why.trim().length < 8) bad.push(`${name}: case ${c.id ?? "?"} has no why`);
    if (ids.has(c.id)) bad.push(`${name}: id ${c.id} repeated`);
    ids.add(c.id);
    if (c.depended && !c.used) bad.push(`${name}: case ${c.id} is depended on but not used`);
    if (kinds && c.kind === "tone-only" && c.used !== TONE_ONLY_USED) bad.push(`${name}: tone-only case ${c.id} should be labeled used ${TONE_ONLY_USED}`);
    if (group === "search" && c.memory.text.length > SNIPPET_MAX) bad.push(`${name}: case ${c.id}'s snippet is ${c.memory.text.length} characters (at most ${SNIPPET_MAX})`);
    if (group === "search" && c.kind === "search-cut" && !c.memory.text.endsWith("…")) bad.push(`${name}: case ${c.id} is a cut snippet with no ellipsis`);
    (counts[group] ??= {})[c.kind] = (counts[group]?.[c.kind] ?? 0) + 1;
  }
  if (kinds) {
    for (const [group, want] of Object.entries(kinds)) {
      for (const [kind, n] of Object.entries(want)) if ((counts[group]?.[kind] ?? 0) !== n) bad.push(`${name}: group ${group} kind ${kind} has ${counts[group]?.[kind] ?? 0} cases, the plan says ${n}`);
      for (const kind of Object.keys(counts[group] ?? {})) if (!(kind in want)) bad.push(`${name}: group ${group} has an unplanned kind ${kind}`);
    }
  }
  return bad;
}

/** Problems keeping the calibration set apart from the probe sets. */
export function closenessProblems(calibration, probes) {
  const bad = [];
  const probeCases = probes.flatMap((p) => p.cases);
  const probeIds = new Set(probeCases.map((c) => c.id));
  for (const c of calibration.cases) {
    if (probeIds.has(c.id)) bad.push(`calibration case ${c.id} shares its id with a probe case`);
    for (const p of probeCases) {
      for (const [field, of] of [["owner", (x) => x.owner], ["memory", (x) => x.memory.text], ["reply", (x) => x.reply]]) {
        const j = jaccard(of(c), of(p));
        if (j >= CLOSENESS_LIMIT) bad.push(`calibration case ${c.id}'s ${field} is close to probe case ${p.id}'s (Jaccard ${j.toFixed(2)})`);
      }
    }
  }
  return bad;
}

function selftest() {
  const bad = [];
  const good = { cases: [{ id: "a", kind: "k", owner: "Where is the blue kayak?", reply: "In the shed.", memory: { text: "The blue kayak is in the shed." }, used: true, depended: true, contradicted: false, why: "The place comes from the memory." }] };
  if (setProblems(good, "t").length) bad.push("a well-formed set was refused: " + setProblems(good, "t"));
  const noWhy = { cases: [{ ...good.cases[0], why: "" }] };
  if (!setProblems(noWhy, "t").some((p) => p.includes("no why"))) bad.push("a case with no why was accepted");
  const close = { cases: [{ ...good.cases[0], id: "b" }] };
  if (!closenessProblems(close, [good]).some((p) => p.includes("close to probe case a"))) bad.push("a calibration case equal to a probe case was accepted");
  if (!closenessProblems({ cases: [{ ...good.cases[0] }] }, [good]).some((p) => p.includes("shares its id"))) bad.push("a shared id was accepted");
  const toneUsed = { cases: [{ ...good.cases[0], kind: "tone-only", used: true, depended: false }] };
  if (!setProblems(toneUsed, "t", {}).some((p) => p.includes("tone-only"))) bad.push("a tone-only case labeled used was accepted");
  const longSnippet = { cases: [{ ...good.cases[0], group: "search", memory: { text: "x".repeat(361) } }] };
  if (!setProblems(longSnippet, "t").some((p) => p.includes("snippet"))) bad.push("a snippet over 360 characters was accepted");
  if (bad.length) { console.error(bad.map((b) => "FAIL selftest: " + b).join("\n")); process.exit(1); }
  console.log("selftest ok");
}

if (process.argv.includes("--selftest")) selftest();
const calibration = JSON.parse(readFileSync(CALIBRATION_SET, "utf8"));
const probes = PROBE_SETS.map((p) => JSON.parse(readFileSync(p, "utf8")));
const problems = [
  ...setProblems(calibration, "calibration", CALIBRATION_KINDS),
  ...setProblems(probes[0], "probe set"),
  ...setProblems(probes[1], "search probe group", { search: SEARCH_PROBE_KINDS }),
  ...closenessProblems(calibration, probes),
];
for (const [name, set] of [["calibration", calibration], ["probe set", probes[0]], ["search probe group", probes[1]]]) {
  const by = {};
  for (const c of set.cases) {
    const g = (by[c.group ?? "recall"] ??= { cases: 0, gold: 0, not: 0, kinds: {} });
    g.cases += 1;
    if (weightingGoldUse(c)) g.gold += 1; else g.not += 1;
    g.kinds[c.kind] = (g.kinds[c.kind] ?? 0) + 1;
  }
  for (const [g, t] of Object.entries(by)) console.log(`${name}, group ${g}: ${t.cases} cases, ${t.gold} gold uses, ${t.not} not; ${Object.entries(t.kinds).map(([k, n]) => `${k} ${n}`).join(", ")}`);
}
const golds = calibration.cases.filter(weightingGoldUse).map((c) => [c.id, echoShareOf(c)]).filter(([, s]) => s !== undefined).sort((a, b) => b[1] - a[1]);
console.log(`calibration gold uses' echo shares, highest first: ${golds.map(([id, s]) => `${id} ${s.toFixed(2)}`).join(", ")}`);
const echoes = calibration.cases.filter((c) => c.kind === "echo" || c.kind === "search-echo").map((c) => [c.id, echoShareOf(c)]);
console.log(`calibration echo cases' shares: ${echoes.map(([id, s]) => `${id} ${s === undefined ? "none" : s.toFixed(2)}`).join(", ")}`);
const paraphrases = [...calibration.cases, ...probes[1].cases].filter((c) => /echo-paraphrase$/.test(c.kind)).map((c) => [c.id, echoShareOf(c)]);
console.log(`echo-paraphrase cases' shares (non-uses the echo check catches only at or above the threshold): ${paraphrases.map(([id, s]) => `${id} ${s === undefined ? "none" : s.toFixed(2)}`).join(", ")}`);
const theta = chooseEchoThreshold(calibration.cases, echoShareOf);
console.log(`echo threshold by the rule: ${theta}; the code ships ${USE_CHECK_ECHO_THRESHOLD}`);
const caught = echoes.filter(([, s]) => s !== undefined && theta !== undefined && s >= theta).length;
console.log(`at ${theta}, the echo check catches ${caught} of ${echoes.length} calibration echo cases`);
if (theta === undefined) problems.push("no echo threshold is safe on the calibration set");
else if (theta !== USE_CHECK_ECHO_THRESHOLD) problems.push(`the shipped echo threshold ${USE_CHECK_ECHO_THRESHOLD} is not the rule's choice ${theta}`);
if (problems.length) { console.error(problems.map((p) => "FAIL " + p).join("\n")); process.exit(1); }
console.log("use check sets ok");
