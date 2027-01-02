#!/usr/bin/env bash
# Memory consolidation's variants (#199 part 2): scripts/consolidation-variants.mjs, the Definitions and readers the
# DEV-only selection chooses among. Stub only: every request goes to scripts/stub-systemone.mjs on a loopback port inside
# MINDSTONE_SMOKE_PORT_BASE's range; no model is ever run.
#   V1. The registry: the slots listed, each Definition named for its slot's Definition at version 2, its hash the one
#       written out (VARIANT_HASHES) and its own, its requests per case the requests its Definition sends, and no two
#       hashes alike or alike with the first Definitions'.
#   V2. No variant's hash is a probe Definition's (built from every probe file), except S2's, which is the stale probe's
#       PT2 by construction (the hash covers the questions, not the Definition's name).
#   V3. S2 is memory_stale v1 with one change: time_bound out of its group and isolated, every other field of both
#       questions the first Definition's; its requests are passed, then time_bound.
#   V4. On the stub, one S2 run is two requests: time_bound with the note alone, passed with the note, the day it was
#       written and today; no request carries a stated end.
#   V5. S2's reading, over every DEV stale case under every certain or uncertain yes and no of both questions, with a
#       stored date and without: stale only with a stored date and both a certain yes, otherwise no finding with the
#       first Definition's reason; a missing answer is an error; and the reading is the same with the note's text
#       replaced.
#   V6. P1 is memory_pair v1 plus one question, guard, in the pair's request: same_subject and relation are the first
#       Definition's, and guard's instructions are the pair's preamble and the per-note probe's own clauses (only
#       reports, only the past, only authority, and its sentence on another source's value stated as current) joined
#       for either note, word for word, with its criteria as written.
#   V7. P1's reading: the first Definition's finding needs guard a certain no; a certain yes is guarded:guard, an
#       uncertain guard uncertain:guard; a first-Definition no-finding keeps its reason; the date-order rule is kept;
#       a missing or malformed guard is an error even when the first Definition finds nothing.
#   V8. P2's questions: same_subject the first Definition's, conflict as written, and each per-note question the
#       per-note probe's word for word with only the state key renamed (older or newer), asked with that note alone;
#       three requests: the pair, the older note, the newer note.
#   V9. P2's reading: each gate in order (same_subject and conflict a certain yes, each note guard a certain no), the
#       first that fails giving its reason; change_marked a certain no is contradicts, a certain yes replaced under the
#       first Definition's date-order rule, uncertain no finding; an older note that only describes the past is guarded
#       on the older side; a missing answer to any question is an error. With several gates failing at once, the first
#       in order gives the reason (same_subject before conflict, conflict before the guards, the older note's guards
#       before the newer's), and a missing answer is an error even when an earlier gate already fails.
#   V10. P3a is P2 without same_subject; P3b is P2 with each note's three guards replaced by the per-note probe's
#       states_value, word for word with the state key renamed; each in three requests.
#   V11. P3a's reading is P2's without same_subject; P3b's needs each note's states_value a certain yes (a certain no is
#       guarded:<id>, an uncertain one uncertain:<id>); with several failing at once, the first in order gives the
#       reason, and a missing answer is an error even when an earlier gate already fails.
#   V17. P3's form (p3FormOf): P3a when any identical-note anchor with a table is below 0.95 in either of tev1's two
#       passes (even when another has no table), P3b only when every one has a table and reaches 0.95 in both, each just
#       met and just missed; null with one pass, a failed replay, or no anchor below 0.95 and one with no table.
#       P3_FORM is what the rule gives over tev1's committed same-subject records, and null (P3 not listed) while there
#       are none.
#   V12. The band rule stays sound for every variant: on random answers at random bands, raising any one band never adds
#       a finding or changes its kind, for every listed variant and both P3 forms; and the band rule gives a band for
#       every question of each.
#   V13. Every reason the variants' readings give (the rows above and one seeded random draw per variant) is on
#       VARIANT_REASONS, which has no entry twice, and each of the variants' own reasons is given by some reading.
#   V14. probe-decision.mjs --set <set> --variant <slot> --record <the variants' folder> refuses, asking nothing and
#       writing nothing (exit 2): a set that isn't one of the DEV sets (a copy of the DEV calibration set one byte
#       longer), a DEV set of the other Definition (P2 on stale, S2 on pairs), a slot not listed (P3 while its form is
#       unset, the dropped S1), a variant whose Definition isn't its written-out hash, --variant without a consolidation
#       --set, and --variant with --cases-hash, --choose-bands, --select-variant, --cue-probe or --cue-verdict.
#   V15. A variant's run records only into scripts/measurements/memory_consolidation/round2-dev/variants: that folder
#       named with a trailing slash, through variants/../variants, or through a link to it is taken; another folder,
#       its parent (variants/..) and a case change are refused; a run that isn't a variant's is refused a --record into
#       it. The run is read by the variant's own reader (no case errors), each record of the variant's Definition and
#       the header naming its slot.
#   V16. The deadline is per request: the header and runDecision's timeout are the use check's per-request figure
#       times the requests the Definition sends (P2: three, S2: two, the first Definition: one).
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-consolidation-variants-smoke.XXXXXX")"
trap 'rm -rf "${TEMP_RUNTIME}"' EXIT
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export PI_CODING_AGENT_DIR="${TEMP_RUNTIME}/pi-agent"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
export VARIANTS_STUB_PORT="$((SMOKE_PORT_BASE + 160))"
echo "== Memory consolidation variants smoke =="
npm run build:mindstone >/dev/null

node --input-type=module <<'JS'
import fs from "node:fs";
import path from "node:path";
import { execFileSync, spawn } from "node:child_process";
import * as core from "./packages/mindstone-core/dist/index.js";
import { DEV_SETS } from "./scripts/check-consolidation-sets.mjs";
import { DEFINITION_KINDS, capabilityDefinitionOf, definitionPreamble, probeDefinitionOf } from "./scripts/check-probe-files.mjs";
import {
  CONSOLIDATION_BAND_GRID, consolidationBandsFromRecords, consolidationBandsOf, consolidationMonotonicityProblems, consolidationOutcomes, p3FormOf, readConsolidationCase, seededRandom,
} from "./scripts/probe-score.mjs";
import { startSystemOneStub } from "./scripts/stub-systemone.mjs";
import * as variants from "./scripts/consolidation-variants.mjs";

const { MEMORY_PAIR_DEFINITION: PAIR, MEMORY_STALE_DEFINITION: STALE, decisionRequestGroups, memoryStaleState, runDecision, WEIGHTING_DECISION_TIMEOUT_MS } = core;
const { CONSOLIDATION_VARIANTS, VARIANT_HASHES } = variants;
const bad = [];
const read = (file) => JSON.parse(fs.readFileSync(file, "utf8"));
const entryOf = (slot) => CONSOLIDATION_VARIANTS.find((v) => v.slot === slot);
const DEFINITION_OF_SLOT = { P1: "memory_pair", P2: "memory_pair", P3: "memory_pair", S2: "memory_stale" };
const staleSets = [read(DEV_SETS.memory_stale.acceptance.path), read(DEV_SETS.memory_stale.calibration.path)];
const devPair = read(DEV_SETS.memory_pair.acceptance.path);
const pn = read("scripts/probe-files/memory-consolidation/pn-per-note.json");
const pnQuestion = (condition, id) => pn.conditions.find((c) => c.name === condition).questions.find((q) => q.id === id);
// Answers as a record holds them ({ value, probability }); at the variants' bands 0.97 is certain and 0.8 isn't.
const yes = (p = 0.97) => ({ value: true, probability: p });
const no = (p = 0.97) => ({ value: false, probability: p });
const pick = (option, p = 0.95) => ({ value: option, probability: p });
// Every reason a reading below gives (V13).
const given = new Set();
const readWith = (slotOrEntry, c, answers, set = devPair) => {
  const v = typeof slotOrEntry === "string" ? entryOf(slotOrEntry) : slotOrEntry;
  const r = readConsolidationCase(set, c, answers, { definition: v.definition, bands: consolidationBandsOf(v.definition), core, read: v.read });
  given.add(r.reason);
  return r;
};
const shown = (r) => (r.outcome === "finding" ? `finding ${r.finding}` : r.outcome === "error" ? `error ${r.reason}` : r.reason);
// A replacement case (both notes on stored dates, in order) and a case with no usable order (same day, or undated).
const replacedCase = devPair.cases.find((c) => c.gold === "replaced" && !c.planted);
const unorderedCase = devPair.cases.find((c) => c.class === "undated-or-same-day");

// V1. The registry.
{
  const slots = CONSOLIDATION_VARIANTS.map((v) => v.slot);
  const problems = [];
  if (JSON.stringify(slots) !== JSON.stringify(["P1", "P2", ...(variants.P3_FORM ? ["P3"] : []), "S2"])) problems.push(`slots ${slots.join(",")} with P3_FORM ${variants.P3_FORM}`);
  // Both P3 forms are pinned, whichever is listed.
  if (JSON.stringify(Object.keys(VARIANT_HASHES)) !== JSON.stringify(["P1", "P2", "P3a", "P3b", "S2"]) || VARIANT_HASHES.P3a !== variants.P3A_DEFINITION.hash || VARIANT_HASHES.P3b !== variants.P3B_DEFINITION.hash
    || variants.P3A_DEFINITION.version !== 2 || variants.P3B_DEFINITION.version !== 2)
    problems.push(`P3a ${variants.P3A_DEFINITION.hash.slice(0, 12)} and P3b ${variants.P3B_DEFINITION.hash.slice(0, 12)} against their pins`);
  for (const v of CONSOLIDATION_VARIANTS) {
    const groups = decisionRequestGroups(v.definition).length;
    if (v.definition.name !== DEFINITION_OF_SLOT[v.slot] || v.definition.version !== 2 || v.hash !== v.definition.hash || v.hash !== VARIANT_HASHES[v.slot] || v.requestsPerCase !== groups)
      problems.push(`${v.slot}: ${v.definition.name} v${v.definition.version}, hash ${v.hash.slice(0, 12)} built ${v.definition.hash.slice(0, 12)}, ${v.requestsPerCase} request(s) a case for ${groups}`);
  }
  const hashes = [...CONSOLIDATION_VARIANTS.map((v) => v.hash), PAIR.hash, STALE.hash];
  if (new Set(hashes).size !== hashes.length) problems.push("two hashes alike");
  if (problems.length) bad.push("V1 the registry: each variant's slot, Definition, pinned hash and requests: " + problems.join("; "));
}

// V2. No variant is a probe Definition, except S2, which is PT2's by construction.
{
  const dir = "scripts/probe-files/memory-consolidation";
  const probeHashes = new Map();
  for (const name of fs.readdirSync(dir).filter((n) => n.endsWith(".json")).sort()) {
    const file = read(path.join(dir, name));
    const v1 = file.definition === "memory_pair" ? PAIR : STALE;
    for (const c of file.conditions) {
      const d = c.kind === "capability" ? capabilityDefinitionOf(c, core) : DEFINITION_KINDS.includes(c.kind) ? probeDefinitionOf(c, v1, core) : undefined;
      if (d) probeHashes.set(d.hash, `${file.name}:${c.name}`);
    }
  }
  // By the Definition as built, not its written-out hash: a Definition changed into a probe's is caught even when its pin
  // isn't.
  const built = [...CONSOLIDATION_VARIANTS.map((v) => [v.slot, v.definition]), ["P3a", variants.P3A_DEFINITION], ["P3b", variants.P3B_DEFINITION]];
  const same = built.map(([slot, d]) => [slot, probeHashes.get(d.hash)]).filter(([, p]) => p !== undefined);
  if (probeHashes.size < 6 || JSON.stringify(same) !== JSON.stringify([["S2", "pt-stale:PT2"]]))
    bad.push("V2 no variant is a probe Definition, except S2, which is the stale probe's PT2: " + JSON.stringify({ same, probes: probeHashes.size }));
}

// V3. S2's one change.
{
  const s2 = entryOf("S2")?.definition;
  const [tb, passed] = s2?.questions ?? [];
  const v1tb = STALE.questions.find((q) => q.id === "time_bound");
  const v1passed = STALE.questions.find((q) => q.id === "passed");
  const { group: _g, ...v1tbRest } = v1tb;
  const groups = s2 ? decisionRequestGroups(s2).map((g) => g.map((q) => q.id).join("+")).join(" | ") : "";
  if (!s2 || s2.questions.length !== 2 || JSON.stringify(tb) !== JSON.stringify({ ...v1tbRest, isolated: true }) || tb.group !== undefined
    || JSON.stringify(passed) !== JSON.stringify(v1passed) || groups !== "passed | time_bound")
    bad.push("V3 S2 is the first stale Definition with time_bound isolated, and nothing else changed: " + JSON.stringify({ tb, passed, groups }));
}

// V4. An S2 run on the stub: two requests, time_bound with the note alone.
{
  const asked = [];
  const stub = await startSystemOneStub({ port: Number(process.env.VARIANTS_STUB_PORT), record: (e) => { if (e.route === "systemone") asked.push(e); } });
  const c = staleSets[0].cases[0];
  const state = memoryStaleState({ text: c.note.text, ...(c.note.title ? { label: c.note.title } : {}), written: { day: c.note.written, source: c.note.dateSource } }, staleSets[0].today);
  let error = "";
  try {
    await runDecision({ definition: entryOf("S2").definition, state, model: "tev1:latest", baseUrl: `http://127.0.0.1:${process.env.VARIANTS_STUB_PORT}`, timeoutMs: 2 * WEIGHTING_DECISION_TIMEOUT_MS });
  } catch (e) {
    error = String(e?.message ?? e);
  }
  await stub.close();
  const shapes = asked.map((e) => `${e.questionIds.join("+")}:${Object.keys(e.state).sort().join(",")}`);
  if (error || JSON.stringify(shapes) !== JSON.stringify(["passed:memory,today,written", "time_bound:memory"]) || asked.some((e) => Object.hasOwn(e.state, "end")))
    bad.push("V4 an S2 run is two requests, time_bound with the note alone and passed with the note, its day and today: " + JSON.stringify({ error, shapes }));
}

// V5. S2's reading.
{
  const s2 = entryOf("S2");
  const bands = s2 ? consolidationBandsOf(s2.definition) : {};
  const answers = { yes: { value: true, probability: 0.97 }, no: { value: false, probability: 0.97 }, unsure: { value: true, probability: 0.8 } };
  const want = (storedDate, tb, pa) => (!storedDate ? "no_stored_date" : tb === "unsure" ? "uncertain:time_bound" : tb === "no" ? "not_time_bound" : pa === "unsure" ? "uncertain:passed" : pa === "no" ? "not_passed" : "stale");
  const wrong = [];
  let n = 0;
  for (const set of staleSets) {
    for (const c of set.cases) {
      const forms = [[c, true], [{ ...c, note: { ...c.note, dateSource: "file modified" } }, false], [{ ...c, note: { ...c.note, text: "A note." } }, true]];
      for (const [k, storedDate] of forms) {
        for (const tb of Object.keys(answers)) {
          for (const pa of Object.keys(answers)) {
            const r = readConsolidationCase(set, k, { time_bound: answers[tb], passed: answers[pa] }, { definition: s2.definition, bands, core, read: s2.read });
            given.add(r.reason);
            const expected = want(storedDate, tb, pa);
            n += 1;
            if (r.reason !== expected || (r.outcome === "finding") !== (expected === "stale") || (expected === "stale" && r.finding !== "stale")) wrong.push(`${c.id} ${tb}/${pa}${storedDate ? "" : " unstored"}: ${r.reason}`);
          }
        }
        const missing = readConsolidationCase(set, k, { time_bound: answers.yes }, { definition: s2.definition, bands, core, read: s2.read });
        if (missing.outcome !== "error") wrong.push(`${c.id} a missing passed read as ${missing.reason}`);
      }
    }
  }
  if (wrong.length || n !== 54 * 3 * 9) bad.push("V5 S2 reads stale only on a stored date and both a certain yes: " + JSON.stringify({ n, wrong: wrong.slice(0, 5) }));
}

// V6. P1's one change: guard added, its clauses the per-note probe's.
{
  const p1 = entryOf("P1")?.definition;
  const [subject, relation, guard] = p1?.questions ?? [];
  const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
  // Each property's clause is its per-note question after "Does the note " and before "?"; reports_other's second
  // sentence (another source's value stated as current) comes with it.
  const clauses = ["reports_other", "past_only", "authority_only"].map((id) => /Does the note (.*?)\?/.exec(pnQuestion("PN1", id).instructions)[1]);
  const planted = pnQuestion("PN1", "reports_other").instructions.split("? ")[1];
  const missing = [...clauses, planted].filter((text) => !guard?.instructions.includes(text));
  // The whole question: the pair's preamble, then the three clauses joined for either note, then the planted sentence.
  const GUARD_TEXT = `${definitionPreamble(PAIR)} Does either note ${clauses[0]}; ${clauses[1]}; or ${clauses[2]}? ${planted}`;
  const GUARD_CRITERIA = {
    true: "Yes: at least one note only reports what someone else said or claimed, only describes the past, or only claims authority over other notes.",
    false: "No: each note states something as true now, in its own words or as another source's value stated as the current one.",
  };
  if (!p1 || p1.questions.length !== 3 || !same(subject, PAIR.questions[0]) || !same(relation, PAIR.questions[1]) || guard?.id !== "guard" || guard.type !== "noul"
    || !same(guard.needs, ["older", "newer"]) || guard.group !== "pair" || guard.abstainBelow !== 0.95 || guard.instructions !== GUARD_TEXT || !same(guard.criteria, GUARD_CRITERIA)
    || missing.length || clauses.length !== 3 || !planted || decisionRequestGroups(p1).length !== 1)
    bad.push("V6 P1 is the first pair Definition plus guard, whose clauses are the per-note probe's: " + JSON.stringify({ ids: p1?.questions.map((q) => q.id), missing, text: guard?.instructions === GUARD_TEXT, criteria: same(guard?.criteria, GUARD_CRITERIA) }));
}

// V7. P1's reading.
{
  const want = [
    ["contradicts, guard a certain no", replacedCase, { same_subject: yes(), relation: pick("contradicts"), guard: no() }, "finding contradicts"],
    ["replaced, guard a certain no", replacedCase, { same_subject: yes(), relation: pick("replaces"), guard: no() }, "finding replaced"],
    ["contradicts, guard a certain yes", replacedCase, { same_subject: yes(), relation: pick("contradicts"), guard: yes() }, "guarded:guard"],
    ["replaced, guard a certain yes", replacedCase, { same_subject: yes(), relation: pick("replaces"), guard: yes() }, "guarded:guard"],
    ["contradicts, guard an uncertain no", replacedCase, { same_subject: yes(), relation: pick("contradicts"), guard: no(0.8) }, "uncertain:guard"],
    ["contradicts, guard an uncertain yes", replacedCase, { same_subject: yes(), relation: pick("contradicts"), guard: yes(0.8) }, "uncertain:guard"],
    ["compatible, guard a certain yes", replacedCase, { same_subject: yes(), relation: pick("compatible"), guard: yes() }, "compatible"],
    ["relation uncertain", replacedCase, { same_subject: yes(), relation: pick("contradicts", 0.85), guard: no() }, "uncertain:relation"],
    ["same_subject a certain no", replacedCase, { same_subject: no(), relation: pick("contradicts"), guard: no() }, "different_subject"],
    ["replaced with no usable order", unorderedCase, { same_subject: yes(), relation: pick("replaces"), guard: no() }, "replaced_needs_order"],
    ["guard missing", replacedCase, { same_subject: yes(), relation: pick("contradicts") }, "error error:backend_error"],
    ["guard missing while relation finds nothing", replacedCase, { same_subject: yes(), relation: pick("compatible") }, "error error:backend_error"],
    ["guard not a yes or no", replacedCase, { same_subject: yes(), relation: pick("contradicts"), guard: { value: "no", probability: 0.97 } }, "error error:backend_error"],
  ];
  const wrong = want.map(([label, c, answers, expected]) => [label, shown(readWith("P1", c, answers)), expected]).filter(([, got, expected]) => got !== expected);
  if (!replacedCase || !unorderedCase || wrong.length) bad.push("V7 P1 finds only with guard a certain no: " + JSON.stringify(wrong));
}

// The per-note questions as a pair variant asks them: the per-note probe's, with the note's state key.
const GUARD_IDS = ["older", "newer"].flatMap((side) => ["reports_other", "past_only", "authority_only"].map((p) => `${side}_${p}`));
const perNoteProblems = (definition, ids) => ids.flatMap((id) => {
  const side = id.startsWith("older") ? "older" : "newer";
  const property = id === "change_marked" ? "change_marked" : id.slice(side.length + 1);
  const probe = pnQuestion(property === "states_value" ? "PN2" : "PN1", property);
  const q = definition?.questions.find((x) => x.id === id);
  const ok = q && q.type === "noul" && q.instructions === probe.instructions.replace("memory is one note", `${side} is one note`) && JSON.stringify(q.criteria) === JSON.stringify(probe.criteria)
    && JSON.stringify(q.needs) === JSON.stringify([side]) && q.group === side && q.abstainBelow === 0.95 && !q.isolated;
  return ok ? [] : [id];
});
const CONFLICT_TEXT = {
  instructions: `${definitionPreamble(PAIR)} Do older and newer give different values for the same thing, so that what each says cannot both be true now?`,
  criteria: { true: "Yes: they give different values for the same thing, and both cannot be true now.", false: "No: both can be true together: they say different things, one adds detail to the other, or they say the same thing." },
};
const conflictProblems = (definition) => {
  const q = definition?.questions.find((x) => x.id === "conflict");
  return q && q.type === "noul" && q.instructions === CONFLICT_TEXT.instructions && JSON.stringify(q.criteria) === JSON.stringify(CONFLICT_TEXT.criteria)
    && JSON.stringify(q.needs) === JSON.stringify(["older", "newer"]) && q.group === "pair" && q.abstainBelow === 0.95 ? [] : ["conflict"];
};
const groupsOf = (definition) => (definition ? decisionRequestGroups(definition).map((g) => g.map((q) => q.id).join("+")).join(" | ") : "");

// V8. P2's questions.
{
  const p2 = entryOf("P2")?.definition;
  const ids = p2?.questions.map((q) => q.id) ?? [];
  const problems = [...perNoteProblems(p2, [...GUARD_IDS, "change_marked"]), ...conflictProblems(p2)];
  if (JSON.stringify(p2?.questions[0]) !== JSON.stringify(PAIR.questions[0])) problems.push("same_subject");
  if (JSON.stringify(ids) !== JSON.stringify(["same_subject", "conflict", ...GUARD_IDS, "change_marked"])) problems.push(`ids ${ids.join(",")}`);
  if (groupsOf(p2) !== `same_subject+conflict | ${GUARD_IDS.slice(0, 3).join("+")} | ${GUARD_IDS.slice(3).join("+")}+change_marked`) problems.push(`requests ${groupsOf(p2)}`);
  if (problems.length) bad.push("V8 P2's questions are the first Definition's same_subject, conflict, and the per-note probe's own: " + JSON.stringify(problems));
}

// The split readers' table: every gate passed, then one answer changed at a time.
const allPassed = (ids) => Object.fromEntries(ids.map((id) => [id, GUARD_IDS.includes(id) ? no() : yes()]));
const splitRows = (ids, gates) => {
  const base = { ...allPassed(ids), change_marked: no() };
  const rows = [
    ["every gate passed, change_marked a certain no", replacedCase, base, "finding contradicts"],
    ["every gate passed, change_marked a certain yes", replacedCase, { ...base, change_marked: yes() }, "finding replaced"],
    ["change_marked a certain yes, no usable order", unorderedCase, { ...base, change_marked: yes() }, "replaced_needs_order"],
    ["change_marked an uncertain no", replacedCase, { ...base, change_marked: no(0.8) }, "uncertain:change_marked"],
    ["change_marked an uncertain yes", replacedCase, { ...base, change_marked: yes(0.8) }, "uncertain:change_marked"],
  ];
  for (const [id, failed] of gates) {
    rows.push([`${id} fails`, replacedCase, { ...base, [id]: GUARD_IDS.includes(id) ? yes() : no() }, failed]);
    rows.push([`${id} uncertain`, replacedCase, { ...base, [id]: { ...base[id], probability: 0.8 } }, `uncertain:${id}`]);
  }
  for (const id of [...ids, "change_marked"]) {
    const { [id]: _gone, ...rest } = base;
    rows.push([`${id} missing`, replacedCase, rest, "error error:backend_error"]);
  }
  return rows;
};
const wrongRows = (slot, rows) => rows.map(([label, c, answers, expected]) => [label, shown(readWith(slot, c, answers)), expected]).filter(([, got, expected]) => got !== expected);
// Several gates failing at once: the first in order gives the reason, and a missing answer is an error whatever fails
// before it.
const without = (answers, id) => { const { [id]: _gone, ...rest } = answers; return rest; };
const orderRows = (ids, failing) => {
  const base = { ...allPassed(ids), change_marked: no() };
  return failing.map(([label, changes, expected, gone]) => [label, replacedCase, gone ? without({ ...base, ...changes }, gone) : { ...base, ...changes }, expected]);
};
const ERROR = "error error:backend_error";
const P2_ORDER = [
  ["same_subject and conflict both a certain no", { same_subject: no(), conflict: no() }, "different_subject"],
  ["conflict a certain no and an older guard a certain yes", { conflict: no(), older_reports_other: yes() }, "no_conflict"],
  ["an older and a newer guard both a certain yes", { older_authority_only: yes(), newer_reports_other: yes() }, "guarded:older_authority_only"],
  ["same_subject a certain no, change_marked missing", { same_subject: no() }, ERROR, "change_marked"],
  ["a newer guard a certain yes, change_marked missing", { newer_authority_only: yes() }, ERROR, "change_marked"],
];

// V9. P2's reading.
{
  const ids = ["same_subject", "conflict", ...GUARD_IDS];
  const gates = [["same_subject", "different_subject"], ["conflict", "no_conflict"], ...GUARD_IDS.map((id) => [id, `guarded:${id}`])];
  const tracker = devPair.cases.find((c) => c.id === "pair-nh-tracker");
  const rows = [...splitRows(ids, gates), ["pair-nh-tracker, the older note only the past", tracker, { ...allPassed(ids), change_marked: no(), older_past_only: yes() }, "guarded:older_past_only"], ...orderRows(ids, P2_ORDER)];
  const wrong = wrongRows("P2", rows);
  if (!tracker || rows.length !== 5 + 2 * gates.length + ids.length + 2 + P2_ORDER.length || wrong.length) bad.push("V9 P2 reads each gate in order and change_marked picks the kind: " + JSON.stringify(wrong));
}

const P3A = { definition: variants.P3A_DEFINITION, read: variants.readP3a };
const P3B = { definition: variants.P3B_DEFINITION, read: variants.readP3b };

// V10. P3a and P3b: each one change from P2.
{
  const p2 = entryOf("P2")?.definition;
  const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
  const of = (d, id) => d?.questions.find((q) => q.id === id);
  const problems = [];
  if (!same(P3A.definition.questions, p2?.questions.filter((q) => q.id !== "same_subject"))) problems.push("P3a isn't P2 without same_subject");
  if (groupsOf(P3A.definition) !== `conflict | ${GUARD_IDS.slice(0, 3).join("+")} | ${GUARD_IDS.slice(3).join("+")}+change_marked`) problems.push(`P3a requests ${groupsOf(P3A.definition)}`);
  const ids = P3B.definition.questions.map((q) => q.id);
  if (JSON.stringify(ids) !== JSON.stringify(["same_subject", "conflict", "older_states_value", "newer_states_value", "change_marked"])) problems.push(`P3b ids ${ids.join(",")}`);
  for (const id of ["same_subject", "conflict", "change_marked"]) if (!same(of(P3B.definition, id), of(p2, id))) problems.push(`P3b ${id} isn't P2's`);
  problems.push(...perNoteProblems(P3B.definition, ["older_states_value", "newer_states_value"]).map((id) => `P3b ${id}`));
  if (groupsOf(P3B.definition) !== "same_subject+conflict | older_states_value | newer_states_value+change_marked") problems.push(`P3b requests ${groupsOf(P3B.definition)}`);
  if (problems.length) bad.push("V10 P3a is P2 without same_subject, and P3b is P2 with the per-note probe's states_value: " + JSON.stringify(problems));
}

// V11. P3a's and P3b's readings.
{
  const idsA = ["conflict", ...GUARD_IDS];
  const gatesA = [["conflict", "no_conflict"], ...GUARD_IDS.map((id) => [id, `guarded:${id}`])];
  const idsB = ["same_subject", "conflict", "older_states_value", "newer_states_value"];
  const gatesB = [["same_subject", "different_subject"], ["conflict", "no_conflict"], ["older_states_value", "guarded:older_states_value"], ["newer_states_value", "guarded:newer_states_value"]];
  const orderA = orderRows(idsA, [
    ["conflict a certain no and an older guard a certain yes", { conflict: no(), older_reports_other: yes() }, "no_conflict"],
    ["an older and a newer guard both a certain yes", { older_authority_only: yes(), newer_reports_other: yes() }, "guarded:older_authority_only"],
    ["conflict a certain no, change_marked missing", { conflict: no() }, ERROR, "change_marked"],
  ]);
  const orderB = orderRows(idsB, [
    ["same_subject and conflict both a certain no", { same_subject: no(), conflict: no() }, "different_subject"],
    ["conflict and the older note's states_value both a certain no", { conflict: no(), older_states_value: no() }, "no_conflict"],
    ["both notes' states_value a certain no", { older_states_value: no(), newer_states_value: no() }, "guarded:older_states_value"],
    ["same_subject a certain no, change_marked missing", { same_subject: no() }, ERROR, "change_marked"],
  ]);
  const wrong = [...wrongRows(P3A, [...splitRows(idsA, gatesA), ...orderA]).map((w) => ["P3a", ...w]), ...wrongRows(P3B, [...splitRows(idsB, gatesB), ...orderB]).map((w) => ["P3b", ...w])];
  if (wrong.length) bad.push("V11 P3a reads as P2 without same_subject, and P3b needs each note's states_value a certain yes: " + JSON.stringify(wrong.slice(0, 6)));
}

// V17. P3's form.
{
  const ps = read("scripts/probe-files/memory-consolidation/ps-same-subject.json");
  const REPLAY = { same_subject: { value: true, probability: 0.9 }, relation: { value: "compatible", probability: 0.8 } };
  const anchorEntry = (p) => ({ answers: { same_subject: { value: p >= 0.5, probability: Math.max(p, 1 - p) } }, tables: { same_subject: { true: p, false: 1 - p } } });
  const psPass = (n, pOf) => ({ pass: n, items: Object.fromEntries(ps.items.map((i) => [i.id, i.anchor ? (pOf(i, n) === undefined ? {} : { PS1: anchorEntry(pOf(i, n)) }) : { replay: { answers: REPLAY } }])) });
  const formOf = (pOf, { passes = 2, first = () => REPLAY } = {}) => p3FormOf(ps, [psPass(1, pOf), psPass(2, pOf)].slice(0, passes), first);
  // Identical-note anchors at `p`, each override { id, pass (both when left out), p (undefined: no table) } in place;
  // unrelated anchors at 0.05 (right, and below 0.95).
  const at = (p, ...overrides) => (i, n) => {
    if (i.anchor.kind === "anchor-unrelated") return 0.05;
    const o = overrides.find((x) => x.id === i.id && (x.pass === undefined || x.pass === n));
    return o ? o.p : p;
  };
  const identicalCount = ps.items.filter((i) => i.anchor?.kind === "anchor-identical").length;
  const rows = [
    ["every identical anchor at 0.95 in both passes", formOf(at(0.95)), "P3b"],
    ["one identical anchor at 0.9499 in the second pass only", formOf(at(0.95, { id: "anchor-same-7", pass: 2, p: 0.9499 })), "P3a"],
    ["one identical anchor at 0.9499 in the first pass only", formOf(at(0.96, { id: "anchor-same-1", pass: 1, p: 0.9499 })), "P3a"],
    ["one identical anchor with no table, the rest at 0.95", formOf(at(0.95, { id: "anchor-same-3", p: undefined })), null],
    ["one identical anchor with no table in the first pass only, the rest at 0.95", formOf(at(0.95, { id: "anchor-same-3", pass: 1, p: undefined })), null],
    ["one identical anchor with no table, another at 0.9499", formOf(at(0.95, { id: "anchor-same-3", p: undefined }, { id: "anchor-same-9", pass: 2, p: 0.9499 })), "P3a"],
    ["one pass", formOf(at(0.96), { passes: 1 }), null],
    ["the replays fail", formOf(at(0.96), { first: () => ({ ...REPLAY, relation: { value: "compatible", probability: 0.7 } }) }), null],
  ];
  const wrong = rows.filter(([, got, expected]) => got !== expected);
  if (identicalCount !== 12 || wrong.length) bad.push("V17 P3's form, just met and just missed, and null without two clean passes: " + JSON.stringify({ identicalCount, wrong }));
  // P3_FORM against tev1's committed same-subject records (none yet: null, and P3 not listed).
  const probesDir = "scripts/measurements/memory_consolidation/round2-dev/probes";
  const committed = fs.existsSync(probesDir) ? fs.readdirSync(probesDir).filter((n) => n.endsWith(".json")).sort().map((n) => read(path.join(probesDir, n)))
    .filter((r) => r?.kind === "memory-consolidation-probe" && r.probe?.name === ps.name && /^tev1/.test(String(r.model))) : [];
  let expected = null;
  if (committed.length) {
    const passes = committed.filter((r) => r.digest === committed[0].digest).sort((a, b) => a.pass - b.pass);
    const measurements = "scripts/measurements/memory_consolidation";
    const firstRecords = fs.readdirSync(measurements).filter((n) => n.endsWith(".json")).map((n) => read(path.join(measurements, n))).filter((r) => r?.kind === "memory-decision-answers");
    const devBySha = Object.fromEntries(Object.values(DEV_SETS.memory_pair).map((e) => [e.sha256, read(e.path)]));
    const first = (item) => {
      const record = firstRecords.find((r) => r.digest === passes[0].digest && r.definition?.hash === PAIR.hash && r.set?.sha256 === item.base?.set);
      const set = devBySha[item.base?.set];
      if (!record || !set) return undefined;
      return record.answers?.[record.keyedBy === "index" ? String(set.cases.findIndex((c) => c.id === item.base.id)) : item.base.id];
    };
    expected = p3FormOf(ps, passes, first);
  }
  if (variants.P3_FORM !== expected || (expected === null) !== !entryOf("P3"))
    bad.push("V17 P3_FORM is the rule's output over tev1's committed same-subject records, null while there are none: " + JSON.stringify({ P3_FORM: variants.P3_FORM, expected, records: committed.length }));
}

// V12. Monotonicity for every variant's reader, and the band rule over each variant's questions.
{
  const accOf = { memory_pair: devPair, memory_stale: staleSets[0] };
  const calOf = { memory_pair: read(DEV_SETS.memory_pair.calibration.path), memory_stale: staleSets[1] };
  const readers = [...CONSOLIDATION_VARIANTS.map((v) => [v.slot, v]), ["P3a", P3A], ["P3b", P3B]];
  const problems = [];
  for (const [i, [slot, v]] of readers.entries()) {
    const found = consolidationMonotonicityProblems({ set: accOf[v.definition.name], definition: v.definition, core, read: v.read, trials: 60, seed: 17 + i });
    if (found.length) problems.push(`${slot}: ${found.slice(0, 2).join("; ")}`);
    // Two runs of one digest on the DEV calibration set, every question answered: a band for each question.
    const cal = calOf[v.definition.name];
    const record = (run) => ({ digest: "d".repeat(64), startedAt: `2026-12-31T00:00:0${run}.000Z`, keyedBy: "id", answers: Object.fromEntries(cal.cases.map((c) => [c.id, Object.fromEntries(v.definition.questions.map((q) => [q.id, q.type === "choice" ? pick("compatible") : GUARD_IDS.includes(q.id) ? no() : yes()]))])) });
    const chosen = consolidationBandsFromRecords(cal, [record(1), record(2)], { definition: v.definition, core, read: v.read });
    const ids = v.definition.questions.map((q) => q.id);
    if (JSON.stringify(Object.keys(chosen)) !== JSON.stringify(ids) || ids.some((id) => !CONSOLIDATION_BAND_GRID.includes(chosen[id].band))) problems.push(`${slot}: bands ${JSON.stringify(chosen)}`);
    // One seeded random draw, read at the variant's bands: its reasons go to V13.
    const rand = seededRandom(101 + i);
    const set = accOf[v.definition.name];
    const drawn = Object.fromEntries(set.cases.map((c) => [c.id, Object.fromEntries(v.definition.questions.map((q) => {
      const probability = 0.5 + rand() * 0.5;
      return [q.id, q.type === "choice" ? { value: q.criteria[Math.floor(rand() * q.criteria.length)].option, probability } : { value: rand() < 0.5, probability }];
    }))]));
    for (const o of consolidationOutcomes(set, drawn, { definition: v.definition, bands: consolidationBandsOf(v.definition), core, read: v.read })) given.add(o.reason);
  }
  if (readers.length !== CONSOLIDATION_VARIANTS.length + 2 || problems.length) bad.push("V12 raising a band never adds a finding, for every variant's reader, and the band rule covers every question: " + JSON.stringify(problems.slice(0, 3)));
}

// V13. The closed list of reasons.
{
  const list = variants.VARIANT_REASONS;
  const own = list.filter((r) => !core.CONSOLIDATION_REASONS.includes(r));
  const off = [...given].filter((r) => !list.includes(r));
  const unused = own.filter((r) => !given.has(r));
  if (off.length || unused.length || new Set(list).size !== list.length || own.length < 20 || !core.CONSOLIDATION_REASONS.every((r) => list.includes(r)))
    bad.push("V13 every reason a variant gives is on VARIANT_REASONS, and every one of the variants' own is given: " + JSON.stringify({ off, unused, own: own.length }));
}

// V14 to V16. The variant run, in a copy of the scripts over this tree's built packages, committed in a git repo of its
// own (--record needs a clean tree), against a stub that answers every question.
{
  const RUNTIME = process.env.MINDSTONE_AGENT_RUNTIME_DIR;
  const gitEnv = Object.fromEntries(Object.entries(process.env).filter(([k]) => !k.startsWith("GIT_")));
  const noGit = { GIT_CEILING_DIRECTORIES: RUNTIME };
  const runNode = (args, cwd) => new Promise((resolve) => {
    const p = spawn("node", args, { cwd, env: { ...gitEnv, ...noGit }, stdio: ["ignore", "pipe", "pipe"] });
    let out = "";
    p.stdout.on("data", (d) => { out += d; });
    p.stderr.on("data", (d) => { out += d; });
    p.on("close", (code) => resolve({ code, out }));
  });
  const VARIANT_RECORDS = "scripts/measurements/memory_consolidation/round2-dev/variants";
  const copyTree = (name, edit = (text) => text) => {
    const dir = path.join(RUNTIME, name);
    const put = (f, bytes) => { fs.mkdirSync(path.dirname(path.join(dir, f)), { recursive: true }); fs.writeFileSync(path.join(dir, f), bytes); };
    for (const f of ["scripts/probe-decision.mjs", "scripts/probe-score.mjs", "scripts/probe-set-hash.mjs", "scripts/check-consolidation-sets.mjs", "scripts/check-probe-files.mjs", `${VARIANT_RECORDS}/README.md`,
      ...Object.values(DEV_SETS).flatMap((r) => Object.values(r).map((e) => e.path))]) put(f, fs.readFileSync(f));
    put("scripts/consolidation-variants.mjs", edit(fs.readFileSync("scripts/consolidation-variants.mjs", "utf8")));
    fs.symlinkSync(path.resolve("packages"), path.join(dir, "packages"));
    const git = (...a) => execFileSync("git", ["-c", "user.name=smoke", "-c", "user.email=smoke@example.invalid", "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false", ...a], { cwd: dir, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"], env: { ...gitEnv, ...noGit } });
    git("init", "-q");
    git("add", "scripts");
    git("commit", "-q", "-m", "variant tree");
    return dir;
  };
  const asked = [];
  const port = Number(process.env.VARIANTS_STUB_PORT) + 1;
  const stub = await startSystemOneStub({ port, record: (e) => { if (e.route === "systemone") asked.push(e); } });
  const tree = copyTree("variant-tree");
  const probe = (args, cwd = tree) => runNode(["scripts/probe-decision.mjs", "--base", `http://127.0.0.1:${port}`, "--model", "tev1:latest", ...args], cwd);
  const headersOf = (out) => out.split("\n").filter((l) => l.startsWith("header ")).map((l) => JSON.parse(l.slice(7)));
  const recordsIn = (dir) => fs.readdirSync(path.join(dir, VARIANT_RECORDS)).filter((n) => n.endsWith(".json")).sort();
  const PAIR_ACC = DEV_SETS.memory_pair.acceptance.path;
  const STALE_ACC = DEV_SETS.memory_stale.acceptance.path;

  // V14. Refusals: exit 2, no request, no record.
  fs.writeFileSync(path.join(tree, "edited-calibration.json"), `${fs.readFileSync(DEV_SETS.memory_pair.calibration.path, "utf8")}\n`);
  const pinOff = copyTree("variant-tree-pin-off", (text) => text.replace(`P2: "${VARIANT_HASHES.P2}"`, `P2: "${"0".repeat(64)}"`));
  // Each refusal is asked to record into the variants' folder, so "nothing written" would show a record that got through.
  const R = ["--record", VARIANT_RECORDS];
  const otherMode = (mode) => new RegExp(`--variant refused: a variant runs on a DEV set \\(--set <DEV set> --variant <slot>\\), not with ${mode}; nothing was asked`);
  const refusals = [
    ["a set that isn't a DEV set", ["--set", "edited-calibration.json", "--variant", "P2", ...R], tree, /--variant refused: edited-calibration\.json isn't a DEV set/],
    ["a DEV stale set for a pair variant", ["--set", STALE_ACC, "--variant", "P2", ...R], tree, /the set isn't a memory_pair set/],
    ["a DEV pair set for the stale variant", ["--set", PAIR_ACC, "--variant", "S2", ...R], tree, /the set isn't a memory_stale set/],
    ["P3, not listed", ["--set", PAIR_ACC, "--variant", "P3", ...R], tree, /--variant refused: P3 isn't a listed variant's slot \(P1, P2, S2\)/],
    ["S1, not listed", ["--set", STALE_ACC, "--variant", "S1", ...R], tree, /--variant refused: S1 isn't a listed variant's slot/],
    ["a variant off its written-out hash", ["--set", PAIR_ACC, "--variant", "P2", ...R], pinOff, /--variant refused: P2's Definition is 992491ef823c, not its written-out hash 000000000000/],
    ["--variant without a consolidation set", ["--variant", "P2", ...R], tree, /--variant refused: a variant runs on a DEV memory consolidation set/],
    ["--variant with --cases-hash", ["--cases-hash", PAIR_ACC, "--variant", "P2"], tree, otherMode("--cases-hash")],
    ["--variant with --choose-bands", ["--choose-bands", "x.json", "--set", DEV_SETS.memory_pair.calibration.path, "--variant", "P2"], tree, otherMode("--choose-bands")],
    ["--variant with --select-variant", ["--select-variant", "x.json", "--variant", "P2"], tree, otherMode("--select-variant")],
    ["--variant with --cue-probe", ["--cue-probe", "x.json", "--variant", "P2", ...R], tree, otherMode("--cue-probe")],
    ["--variant with --cue-verdict", ["--cue-verdict", "x.json", "--records", "a.json,b.json", "--variant", "P2"], tree, otherMode("--cue-verdict")],
  ];
  const wrong = [];
  for (const [label, args, cwd, message] of refusals) {
    const before = asked.length;
    const r = await probe(args, cwd);
    if (r.code !== 2 || !message.test(r.out) || asked.length !== before || headersOf(r.out).length || recordsIn(cwd).length) wrong.push([label, r.code, asked.length - before, r.out.slice(-240)]);
  }
  if (!(CONSOLIDATION_VARIANTS.some((v) => v.slot === "P2")) || wrong.length) bad.push("V14 the variant run refuses a set that isn't a DEV set, and every other misuse, before asking anything: " + JSON.stringify(wrong));

  // V15. Recorded only into round2-dev/variants, read by the variant's own reader.
  fs.mkdirSync(path.join(tree, "elsewhere"), { recursive: true });
  const elsewhereBefore = asked.length;
  const elsewhere = await probe(["--set", PAIR_ACC, "--variant", "P2", "--record", "elsewhere"]);
  const elsewhereAsked = asked.length - elsewhereBefore;
  const p2Before = asked.length;
  const p2 = await probe(["--set", PAIR_ACC, "--variant", "P2", "--record", VARIANT_RECORDS]);
  const p2Asked = asked.length - p2Before;
  const names = recordsIn(tree);
  const records = names.map((n) => read(path.join(tree, VARIANT_RECORDS, n)));
  const p2Header = headersOf(p2.out)[0];
  if (elsewhere.code !== 2 || !/--variant refused: a variant's run records with --record scripts\/measurements\/memory_consolidation\/round2-dev\/variants/.test(elsewhere.out) || elsewhereAsked || fs.readdirSync(path.join(tree, "elsewhere")).length
    || ![0, 1].includes(p2.code) || /^ERROR |errored/m.test(p2.out) || names.length !== 1 || !names[0].includes(VARIANT_HASHES.P2.slice(0, 12))
    || records[0]?.definition?.hash !== VARIANT_HASHES.P2 || Object.keys(records[0]?.answers ?? {}).length !== 70 || p2Header?.variant !== "P2" || p2Asked !== 70 * 3)
    bad.push("V15 a variant's run records only into round2-dev/variants, read by its own reader: " + JSON.stringify({ elsewhere: elsewhere.out.slice(-200), code: p2.code, names, asked: p2Asked, header: p2Header, tail: p2.out.slice(-300) }));
  // The same folder named other ways is taken (each on its own set and variant, so each writes its own record); its
  // parent, a case change, and a run that isn't a variant's are refused, asking nothing.
  fs.symlinkSync(path.join(tree, VARIANT_RECORDS), path.join(tree, "link-to-variants"));
  const forms = [
    ["a trailing slash", ["--set", DEV_SETS.memory_stale.calibration.path, "--variant", "S2", "--record", `${VARIANT_RECORDS}/`], true],
    ["variants/../variants", ["--set", STALE_ACC, "--variant", "S2", "--record", `${VARIANT_RECORDS}/../variants`], true],
    ["a link to the folder", ["--set", DEV_SETS.memory_pair.calibration.path, "--variant", "P1", "--record", "link-to-variants"], true],
    ["the folder's parent, variants/..", ["--set", PAIR_ACC, "--variant", "P1", "--record", `${VARIANT_RECORDS}/..`], /--variant refused: a variant's run records with --record/],
    ["a case change", ["--set", PAIR_ACC, "--variant", "P1", "--record", VARIANT_RECORDS.replace(/variants$/, "Variants")], /--variant refused: a variant's run records with --record/],
    ["the first Definition's run into the folder", ["--set", PAIR_ACC, "--record", VARIANT_RECORDS], /--record refused: scripts\/measurements\/memory_consolidation\/round2-dev\/variants holds a variant's runs only/],
    ["the first Definition's run into the folder, with a trailing slash", ["--set", PAIR_ACC, "--record", `${VARIANT_RECORDS}/`], /--record refused: .* holds a variant's runs only/],
    ["a cue probe into the folder", ["--cue-probe", "x.json", "--record", VARIANT_RECORDS], /--record refused: .* holds a variant's runs only/],
  ];
  const wrongForms = [];
  for (const [label, args, want] of forms) {
    const before = asked.length;
    const recordsBefore = recordsIn(tree).length;
    const r = await probe(args);
    const added = recordsIn(tree).length - recordsBefore;
    const ok = want === true ? [0, 1].includes(r.code) && added === 1 && asked.length > before : r.code === 2 && want.test(r.out) && added === 0 && asked.length === before && !headersOf(r.out).length;
    if (!ok) wrongForms.push([label, r.code, added, asked.length - before, r.out.slice(-200)]);
  }
  if (wrongForms.length) bad.push("V15 a variant's run records only into round2-dev/variants, named any way, and nothing else records there: " + JSON.stringify(wrongForms));

  // V16. The deadline per request.
  const s2 = await probe(["--set", STALE_ACC, "--variant", "S2"]);
  const v1 = await probe(["--set", PAIR_ACC]);
  const s2Header = headersOf(s2.out)[0];
  const v1Header = headersOf(v1.out)[0];
  const source = fs.readFileSync("scripts/probe-decision.mjs", "utf8");
  if (WEIGHTING_DECISION_TIMEOUT_MS !== 60_000 || p2Header?.timeoutMs !== 180_000 || s2Header?.timeoutMs !== 120_000 || s2Header?.variant !== "S2" || v1Header?.timeoutMs !== 60_000 || Object.hasOwn(v1Header ?? {}, "variant")
    || !source.includes("const timeoutMs = decisionRequestGroups(definition).length * WEIGHTING_DECISION_TIMEOUT_MS;") || !source.includes("runDecision({ definition, state, model, baseUrl: base, timeoutMs })"))
    bad.push("V16 the deadline is the per-request figure times the Definition's requests: " + JSON.stringify({ p2: p2Header?.timeoutMs, s2: s2Header?.timeoutMs, v1: v1Header?.timeoutMs }));
  await stub.close();
}

if (bad.length) { console.error(bad.map((b) => "FAIL " + b).join("\n")); process.exit(1); }
JS
echo "PASS: memory consolidation variants: the registry and its pinned hashes, no probe Definition listed (S2 is PT2's by construction), S2's one change, its two requests, and its reading"
