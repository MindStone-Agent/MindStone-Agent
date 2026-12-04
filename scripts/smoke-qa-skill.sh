#!/usr/bin/env bash
set -euo pipefail

# QA skill smoke: the built-in QA skill is listed on a fresh install, becomes a
# draft, installs, loads, and is in the owner's prompt in full beside the
# Integration Builder and a third skill of about 9,000 characters. Also: what
# the doctor and the prompt say when the installed skills are over the budget.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-qa-skill-smoke.XXXXXX")"
cleanup() { rm -rf "${TEMP_RUNTIME}"; }
trap cleanup EXIT

export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
cd "${PROJECT_ROOT}"

echo "== QA skill smoke test =="
npm run build:mindstone >/dev/null
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
SKILLS_DIR="${TEMP_RUNTIME}/mindstone/skills"

doctor_check() {
  # Prints "<status> <detail>" for one doctor check, from the doctor's text report.
  local out
  out="$(./scripts/mindstone doctor 2>&1 || true)"
  awk -v id="$1" '
    index($0, "] " id ":") { match($0, /\[[a-z]+\]/); status = substr($0, RSTART + 1, RLENGTH - 2); getline detail; print status " " detail; found = 1 }
    END { if (!found) { print "missing"; } }
  ' <<<"${out}"
}

# 1. Listed as a built-in before anything is installed.
LIST_JSON="$(./scripts/mindstone skill list --json)"
LIST_JSON="${LIST_JSON}" node -e '
const list = JSON.parse(process.env.LIST_JSON);
const skills = Array.isArray(list) ? list : list.skills;
const qa = skills.find((s) => s.id === "qa");
if (!qa || qa.source !== "builtin") throw new Error("qa is not listed as a built-in: " + JSON.stringify(qa));
if (qa.label !== "QA" || !qa.version) throw new Error("qa label or version missing");
'

[[ "$(doctor_check skills.promptBudget)" == missing ]] || { echo "skills.promptBudget should be absent with nothing installed" >&2; exit 1; }

# 2. Draft from the built-in, then install: the approval step is the same as for any skill.
./scripts/mindstone skill build --from-builtin qa --json >/dev/null
grep -q '"origin": "builtin:qa"' "${SKILLS_DIR}/drafts/qa/skill.json"
test ! -e "${SKILLS_DIR}/qa/skill.json"
./scripts/mindstone skill install qa --json >/dev/null
test -f "${SKILLS_DIR}/qa/skill.json"
test -f "${SKILLS_DIR}/qa/SKILL.md"

# 3. Loads as installed, with its instructions.
LOAD_JSON="$(./scripts/mindstone skill load qa --json)"
grep -q '"source": "installed"' <<<"${LOAD_JSON}"
LOAD_OUT="$(./scripts/mindstone skill load qa)"
grep -q "Independence is the active ingredient" <<<"${LOAD_OUT}"
grep -q "QA receipt" <<<"${LOAD_OUT}"

# 4. The doctor: catalog and prompt budget pass with QA and the Integration Builder installed.
./scripts/mindstone skill build --from-builtin integration-builder --json >/dev/null
./scripts/mindstone skill install integration-builder --json >/dev/null
CATALOG="$(doctor_check skills.catalog)"
[[ "${CATALOG}" == pass* ]] || { echo "skills.catalog: ${CATALOG}" >&2; exit 1; }
BUDGET="$(doctor_check skills.promptBudget)"
[[ "${BUDGET}" == pass* ]] || { echo "skills.promptBudget: ${BUDGET}" >&2; exit 1; }
grep -Eq "2 installed skill\(s\), 12[0-9]{3} of 24000 characters" <<<"${BUDGET}" || { echo "budget line: ${BUDGET}" >&2; exit 1; }

# 5. In the owner's prompt, in full; sizes; and the over-budget case.
MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" SKILLS_DIR="${SKILLS_DIR}" npx tsx <<'TS'
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import {
  QA_SKILL,
  QA_SKILL_MARKDOWN_LIMIT,
  SKILLS_PROMPT_BUDGET,
  buildMindStoneSkillDraft,
  buildMindStoneSkillsPrompt,
  builtinMindStoneSkills,
  formatQaSkillMarkdown,
  installMindStoneSkill,
  loadMindStoneSkill,
  renderMindStoneSkillForPrompt,
} from "./packages/mindstone-core/src/index.ts";

const skillsDir = process.env.SKILLS_DIR as string;
const markdown = formatQaSkillMarkdown();

// The text itself: within its own limit, plain ASCII, the parts an agent needs.
assert.ok(markdown.length <= QA_SKILL_MARKDOWN_LIMIT, `SKILL.md is ${markdown.length} characters, over ${QA_SKILL_MARKDOWN_LIMIT}`);
assert.ok(/^[\x09\x0a\x20-\x7e]*$/.test(markdown), "SKILL.md has a character outside plain ASCII");
for (const part of ["## Your position", "## When review is required", "## Verdicts", "## Trusting a check", "## Briefs", "ROUND 1.", "CLOSING.", "## Receipt", "self-check, not a review"]) {
  assert.ok(markdown.includes(part), `SKILL.md is missing: ${part}`);
}
assert.equal(QA_SKILL.id, "qa");
assert.equal(QA_SKILL_MARKDOWN_LIMIT, 8000);
for (const part of ["write no receipt for it", "a fresh conversation with no memory of this one", "persona switch is still self-review", "Never for a self-check"]) {
  assert.ok(markdown.includes(part), `SKILL.md is missing: ${part}`);
}
assert.ok(builtinMindStoneSkills().some((skill) => skill.artifact.id === "qa" && skill.skillMarkdown === markdown));

// What was installed is the built-in's text, unchanged.
assert.equal(readFileSync(`${skillsDir}/qa/SKILL.md`, "utf8").trim(), markdown.trim());
const loaded = loadMindStoneSkill(skillsDir, "qa");
assert.ok(loaded.ok && loaded.skill.source === "installed");

// In the prompt in full, beside the Integration Builder.
let prompt = buildMindStoneSkillsPrompt(skillsDir);
assert.deepEqual(prompt.inPrompt, ["integration-builder", "qa"]);
assert.deepEqual(prompt.listedOnly, []);
assert.ok(prompt.promptText.includes("Independence is the active ingredient"), "QA instructions are not in the prompt");
// Asked to create a skill, the agent is told to give the way to the Approvals page as a link the Console opens.
assert.ok(prompt.promptText.includes("[Approvals](/mindstone/approvals)"), "the skill-proposal instruction has no link to the Approvals page");
assert.ok(buildMindStoneSkillsPrompt(`${skillsDir}-none`).promptText.includes("[Approvals](/mindstone/approvals)"), "with no skills installed the proposal instruction lost its link");
assert.ok(prompt.promptText.includes("A QA receipt as text"), "QA outputs are not in the prompt");
const qaBlock = renderMindStoneSkillForPrompt(loaded.skill.artifact, loaded.skill.skillMarkdown ?? "").length;
const ib = loadMindStoneSkill(skillsDir, "integration-builder");
assert.ok(ib.ok);
const ibBlock = renderMindStoneSkillForPrompt(ib.skill.artifact, ib.skill.skillMarkdown ?? "").length;
assert.equal(prompt.used, qaBlock + ibBlock);
assert.equal(prompt.budget, SKILLS_PROMPT_BUDGET);
assert.equal(SKILLS_PROMPT_BUDGET, 24_000);
assert.ok(prompt.promptText.includes("not independent, and you must say so"), "the QA safety notes are not in the prompt");
// The sizes the guide states.
assert.ok(qaBlock > 9200 && qaBlock < 9400 && ibBlock > 2850 && ibBlock < 2950, `sizes moved: qa ${qaBlock}, integration-builder ${ibBlock}`);

// A third skill of 9,100 characters (a house-style skill is about that size) still leaves all three in full.
const filler = (id: string, size: number) => {
  const built = buildMindStoneSkillDraft({ skillsDir, id, label: id, description: "filler", skillMarkdown: "x".repeat(size), force: true });
  assert.ok(built.ok, JSON.stringify(built));
  assert.ok(installMindStoneSkill(skillsDir, id, { force: true }).ok);
};
filler("house-style", 9_100);
prompt = buildMindStoneSkillsPrompt(skillsDir);
assert.deepEqual(prompt.inPrompt, ["house-style", "integration-builder", "qa"]);
assert.deepEqual(prompt.listedOnly, []);
assert.ok(prompt.used <= SKILLS_PROMPT_BUDGET);
console.log(`sizes in the prompt: qa ${qaBlock}, integration-builder ${ibBlock}, all three ${prompt.used} of ${SKILLS_PROMPT_BUDGET}`);

// Over the budget: skills load in order of id, so the last one is listed by name only, and the agent is told.
filler("big-skill", 8_000);
prompt = buildMindStoneSkillsPrompt(skillsDir);
assert.deepEqual(prompt.listedOnly, ["qa"]);
assert.ok(!prompt.promptText.includes("Independence is the active ingredient"));
assert.ok(prompt.promptText.includes("over the prompt budget"));
assert.ok(prompt.promptText.includes("instructions aren't loaded"));
assert.ok(prompt.promptText.includes("- qa: QA."));
console.log("qa skill prompt checks passed");
TS

# 6. The doctor says which skill is over the budget.
BUDGET="$(doctor_check skills.promptBudget)"
[[ "${BUDGET}" == warn* ]] || { echo "skills.promptBudget should warn when over: ${BUDGET}" >&2; exit 1; }
grep -q "budget of 24000 characters" <<<"${BUDGET}" && grep -q "name and description of: qa" <<<"${BUDGET}" || { echo "over-budget line does not name qa: ${BUDGET}" >&2; exit 1; }

# 7. With an active persona that lists only qa, the doctor measures what a turn loads: qa fits.
node <<'NODE'
const { mkdirSync, writeFileSync, readFileSync } = require("node:fs");
const runtime = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone`;
const configPath = `${runtime}/config.json`;
const config = JSON.parse(readFileSync(configPath, "utf8"));
config.personas = { active: "reviewer" };
writeFileSync(configPath, `${JSON.stringify(config, null, 2)}\n`);
const dir = `${runtime}/personas/reviewer`;
mkdirSync(dir, { recursive: true });
writeFileSync(`${dir}/PERSONA.md`, "# Reviewer\n\nReviews work.");
writeFileSync(`${dir}/metadata.json`, JSON.stringify({ name: "Reviewer" }));
writeFileSync(`${dir}/skills.json`, JSON.stringify(["qa"]));
NODE
BUDGET="$(doctor_check skills.promptBudget)"
[[ "${BUDGET}" == pass* ]] || { echo "with a persona that lists only qa the budget check should pass: ${BUDGET}" >&2; exit 1; }
grep -q "1 skill(s) in the prompt, .* of 24000 characters (the active persona's skill list)" <<<"${BUDGET}" || { echo "persona budget line: ${BUDGET}" >&2; exit 1; }

echo "PASS: QA skill listed, drafted, installed, loaded, in the prompt in full, and the over-budget case is said"
