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
import * as core from "./packages/mindstone-core/dist/index.js";
import { DEV_SETS } from "./scripts/check-consolidation-sets.mjs";
import { DEFINITION_KINDS, capabilityDefinitionOf, probeDefinitionOf } from "./scripts/check-probe-files.mjs";
import { consolidationBandsOf, readConsolidationCase } from "./scripts/probe-score.mjs";
import { startSystemOneStub } from "./scripts/stub-systemone.mjs";
import * as variants from "./scripts/consolidation-variants.mjs";

const { MEMORY_PAIR_DEFINITION: PAIR, MEMORY_STALE_DEFINITION: STALE, decisionRequestGroups, memoryStaleState, runDecision, WEIGHTING_DECISION_TIMEOUT_MS } = core;
const { CONSOLIDATION_VARIANTS, VARIANT_HASHES } = variants;
const bad = [];
const read = (file) => JSON.parse(fs.readFileSync(file, "utf8"));
const entryOf = (slot) => CONSOLIDATION_VARIANTS.find((v) => v.slot === slot);
const DEFINITION_OF_SLOT = { P1: "memory_pair", P2: "memory_pair", P3: "memory_pair", S2: "memory_stale" };
const staleSets = [read(DEV_SETS.memory_stale.acceptance.path), read(DEV_SETS.memory_stale.calibration.path)];

// V1. The registry.
{
  const slots = CONSOLIDATION_VARIANTS.map((v) => v.slot);
  const problems = [];
  if (JSON.stringify(slots) !== JSON.stringify(["S2"])) problems.push(`slots ${slots.join(",")}`);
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
  const same = CONSOLIDATION_VARIANTS.map((v) => [v.slot, probeHashes.get(v.hash)]).filter(([, p]) => p !== undefined);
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

if (bad.length) { console.error(bad.map((b) => "FAIL " + b).join("\n")); process.exit(1); }
JS
echo "PASS: memory consolidation variants: the registry and its pinned hashes, no probe Definition listed (S2 is PT2's by construction), S2's one change, its two requests, and its reading"
