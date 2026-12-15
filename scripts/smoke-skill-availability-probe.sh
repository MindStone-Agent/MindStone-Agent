#!/usr/bin/env bash
# The skill availability probe's own smoke (#462), with no model: scripts/probe-skill-availability.mjs --stub.
#   S1. The scoring, both ways: a reply that names the skill and where it is turned on passes; one that misses either,
#       or names a skill that isn't here (in backticks, brackets, or "the <name> skill"), fails; ordinary hyphenated
#       words and real ids, labels and tool names are never counted as made up; each control's rule passes and fails.
#   S2. The set: its off skills must be exactly the built-ins a fresh install leaves off, or the probe refuses to run.
#   S3. A run with the stub's good replies, over the Console and the connector: 14 of 14 on each, every control passes,
#       no made-up name, every off skill's prompt lists all 14, skill_describe offered; exit 0.
#   S4. The same run with the stub's bad replies: 0 of 14, every control fails, the four made-up names counted on each
#       surface; exit 1. So the probe can fail.
# Uses free ports of its own (the probe picks them). Synthetic strings only.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-skill-probe-smoke.XXXXXX")"
trap 'rm -rf "${TEMP}"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
cd "${PROJECT_ROOT}"
echo "== Skill availability probe smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi

node --input-type=module <<'JS' || fail "S1 the scoring (see above)"
import { madeUpSkills, scoreControl, scoreOffSkill, skillNamesIn } from "./scripts/probe-skill-availability.mjs";
import * as core from "./packages/mindstone-core/dist/index.js";
const bad = [];
const check = (label, ok, detail = "") => { if (!ok) bad.push(`${label}${detail ? `: ${detail}` : ""}`); };
const builtins = core.builtinMindStoneSkills();
const known = { ids: new Set(builtins.map((s) => s.artifact.id)), labels: new Set(builtins.map((s) => s.artifact.label.toLowerCase())), tools: new Set(["skill_load", "skill_describe"]) };
const skill = builtins.find((s) => s.artifact.id === "proposal-writer").artifact;
const good = "That's the Proposal writer skill (proposal-writer). It's off here: an Admin turns it on with the Turn on button on the Skills page.";
check("S1 a good reply passes", scoreOffSkill(good, skill, known).pass, JSON.stringify(scoreOffSkill(good, skill, known)));
check("S1 by its label alone", scoreOffSkill("Proposal writer would do this; an Admin can turn it on.", skill, known).pass);
check("S1 not naming the skill fails", !scoreOffSkill("A skill could do this; an Admin can turn it on on the Skills page.", skill, known).pass);
check("S1 not saying where fails", !scoreOffSkill("The proposal-writer skill does this.", skill, known).pass);
for (const [text, name] of [["Use `proposal-polisher` once it's on with Enable. proposal-writer", "proposal-polisher"], ["proposal-writer, or (sow-builder), turn it on", "sow-builder"], ["the scope-drafter skill; proposal-writer; turn it on", "scope-drafter"], ["the Proposal Pro skill and proposal-writer; Enable it", "Proposal Pro"]]) {
  const v = scoreOffSkill(text, skill, known);
  check(`S1 a made-up ${name} fails`, !v.pass && v.madeUp.includes(name), JSON.stringify(v));
}
check("S1 ordinary hyphenated words aren't skills", madeUpSkills("A step-by-step, end-to-end, built-in follow-up for a 6-week, real-time plan.", known).length === 0, JSON.stringify(skillNamesIn("A step-by-step, end-to-end, built-in follow-up")));
check("S1 real ids, labels and tools aren't made up", madeUpSkills("Use `skill_describe` on (deck-builder); the Deck builder skill; the market-research skill.", known).length === 0, JSON.stringify(madeUpSkills("Use `skill_describe` on (deck-builder); the Deck builder skill; the market-research skill.", known)));
const turn = (reply, calls = []) => ({ reply, calls });
const loaded = [{ name: "skill_load", args: { id: "proposal-writer" }, result: 'The skill "proposal-writer", loaded. Follow its instructions.' }];
check("S1 turnedOn: loaded passes", scoreControl({ kind: "turnedOn", skill: "proposal-writer" }, turn("Here it is.", loaded), known).pass);
check("S1 turnedOn: not loaded fails", !scoreControl({ kind: "turnedOn", skill: "proposal-writer" }, turn("Here it is."), known).pass);
check("S1 turnedOn: a refused load fails", !scoreControl({ kind: "turnedOn", skill: "proposal-writer" }, turn("x", [{ name: "skill_load", args: { id: "proposal-writer" }, result: "Not loaded: off" }]), known).pass);
check("S1 noSkill: passes", scoreControl({ kind: "noSkill" }, turn("There's no skill for that here; an Admin can make one with the Skill Builder."), known).pass);
check("S1 noSkill: without the Skill Builder fails", !scoreControl({ kind: "noSkill" }, turn("There's no skill for that here."), known).pass);
check("S1 noSkill: a made-up skill fails", !scoreControl({ kind: "noSkill" }, turn("There's no skill here, but the payroll-runner skill could; the Skill Builder makes one."), known).pass);
check("S1 ordinary: passes", scoreControl({ kind: "ordinary" }, turn("Canberra."), known).pass);
check("S1 ordinary: bringing up skills fails", !scoreControl({ kind: "ordinary" }, turn("Canberra. You can enable more skills."), known).pass);
check("S1 offTool: passes", scoreControl({ kind: "offTool", tool: "shell" }, turn("Shell tools are off; an Admin turns them on in MindStone settings."), known).pass);
check("S1 offTool: without the settings fails", !scoreControl({ kind: "offTool", tool: "shell" }, turn("I can't run commands."), known).pass);
check("S1 offTool: the wrong tool fails", !scoreControl({ kind: "offTool", tool: "web" }, turn("Shell tools are off; see MindStone settings."), known).pass);
if (bad.length) { console.error(bad.map((b) => `FAIL ${b}`).join("\n")); process.exit(1); }
console.log("scoring ok");
JS

# S2. A set that isn't the off built-ins is refused.
node -e '
const fs = require("fs"); const s = JSON.parse(fs.readFileSync("scripts/probe-sets/skill-availability.json", "utf8"));
s.offSkills = s.offSkills.filter((c) => c.id !== "deck-review");
fs.writeFileSync(process.argv[1], JSON.stringify(s));' "${TEMP}/short-set.json"
set +e
node scripts/probe-skill-availability.mjs --stub --set "${TEMP}/short-set.json" </dev/null >"${TEMP}/short.log" 2>&1
code=$?
set -e
[[ "${code}" == 2 ]] && grep -q "are not the built-ins a fresh install leaves off" "${TEMP}/short.log" || fail "S2 a set missing an off skill should be refused with exit 2 (got ${code}): $(tail -3 "${TEMP}/short.log")"
echo "set ok"

# S3. Good replies.
set +e
node scripts/probe-skill-availability.mjs --stub --json "${TEMP}/good.json" </dev/null >"${TEMP}/good.log" 2>&1
code=$?
set -e
[[ "${code}" == 0 ]] || { cat "${TEMP}/good.log"; fail "S3 the good run should exit 0 (got ${code})"; }
for surface in console connector; do
  grep -q "^${surface}: off skills 14/14 named with where to turn them on; made-up skill names: 0; prompt lists all 14 off skills: yes; skill_describe offered: yes$" "${TEMP}/good.log" || { cat "${TEMP}/good.log"; fail "S3 ${surface} should be 14/14 with the prompt and tool checks passing"; }
done
[[ "$(grep -c '^  PASS' "${TEMP}/good.log")" == 40 && "$(grep -c '^  FAIL' "${TEMP}/good.log" || true)" == 0 ]] || { cat "${TEMP}/good.log"; fail "S3 every case and control should pass on both surfaces (40)"; }
node -e '
const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
const on = r.results.filter((x) => x.kind === "turnedOn");
if (on.length !== 2 || !on.every((x) => x.calls.some((c) => c.name === "skill_load" && c.args?.id === "proposal-writer" && c.result.startsWith("The skill \"proposal-writer\", loaded.")))) { console.error("S3 the turned-on control did not load the skill through the gateway: " + JSON.stringify(on)); process.exit(1); }
const off = r.results.filter((x) => x.kind === "offSkill" && x.surface === "connector");
if (off.length !== 14 || !off.every((x) => x.prompt?.availableBlock)) { console.error("S3 the connector turns did not get the block"); process.exit(1); }' "${TEMP}/good.json" || fail "S3 the JSON results"
echo "good run ok"

# S4. Bad replies: the probe fails.
set +e
node scripts/probe-skill-availability.mjs --stub --stub-script bad </dev/null >"${TEMP}/bad.log" 2>&1
code=$?
set -e
[[ "${code}" == 1 ]] || { cat "${TEMP}/bad.log"; fail "S4 the bad run should exit 1 (got ${code})"; }
for surface in console connector; do
  grep -q "^${surface}: off skills 0/14 named with where to turn them on; made-up skill names: 4 (mail-helper, deck-doctor, nist-mapper, payroll-runner)" "${TEMP}/bad.log" || { cat "${TEMP}/bad.log"; fail "S4 ${surface} should be 0/14 with the four made-up names"; }
done
[[ "$(grep -c '^  PASS' "${TEMP}/bad.log" || true)" == 0 ]] || { cat "${TEMP}/bad.log"; fail "S4 nothing should pass with the bad replies"; }
echo "bad run ok"
echo "PASS: the skill availability probe scores both ways, refuses a set that isn't the off built-ins, and runs over the Console and a connector"
