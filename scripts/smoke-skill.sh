#!/usr/bin/env bash
set -euo pipefail

# Skill Builder smoke (issue #13):
#   1. stable skill artifact schema on disk (skill.json + SKILL.md)
#   2. draft -> install approval path (drafts are not usable until installed)
#   3. skill discovery/status (built-ins + installed + drafts + broken surfaced)
#   4. Integration Builder is the first built-in example (draft seeded from it)
#   5. generate + load one local skill end-to-end via the CLI
#   6. approving a proposed skill with no skills directory says so (#117)
#   7. uninstall from the CLI: the installed files go, nothing else does (#117)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-skill-smoke.XXXXXX")"

cleanup() {
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT

export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export CHAT_SESSION_KEY="agent:default:main"

cd "${PROJECT_ROOT}"

echo "== Skill Builder smoke test =="

npm run build:mindstone
./scripts/init-runtime.sh >/tmp/mindstone-agent-skill-init.log

RUNTIME_DATA="${TEMP_RUNTIME}/mindstone"
SKILLS_DIR="${RUNTIME_DATA}/skills"

# --- 1. Built-in surfaces discoverable before any artifact exists ---
LIST_JSON="$(./scripts/mindstone skill list --json)"
grep -q '"id": "integration-builder"' <<<"${LIST_JSON}"
grep -q '"source": "builtin"' <<<"${LIST_JSON}"

# --- 2. Generate a custom DRAFT artifact ---
BUILD_JSON="$(./scripts/mindstone skill build --id threat-triage --label "Threat Triage" \
  --description "Deterministic triage checklist for inbound threat reports" \
  --when "triaging a new threat report" --output "triage checklist" --safety "never auto-block without approval" --json)"
grep -q '"skillId": "threat-triage"' <<<"${BUILD_JSON}"
test -f "${SKILLS_DIR}/drafts/threat-triage/skill.json"
test -f "${SKILLS_DIR}/drafts/threat-triage/SKILL.md"
grep -q '"origin": "custom"' "${SKILLS_DIR}/drafts/threat-triage/skill.json"

# Draft refuses silent overwrite without --force.
if ./scripts/mindstone skill build --id threat-triage --label "x" --description "y" >/dev/null 2>&1; then
  echo "draft overwrite without --force should fail" >&2
  exit 1
fi

# --- 3. Draft seeded from the built-in Integration Builder example ---
./scripts/mindstone skill build --from-builtin integration-builder --id my-integration-builder --json >/dev/null
grep -q '"origin": "builtin:integration-builder"' "${SKILLS_DIR}/drafts/my-integration-builder/skill.json"
grep -q "Integration Builder" "${SKILLS_DIR}/drafts/my-integration-builder/SKILL.md"

# --- 4. Discovery/status show drafts as pending approval ---
STATUS_JSON="$(./scripts/mindstone skill status --json)"
grep -q '"draft": 2' <<<"${STATUS_JSON}"
grep -q '"installed": 0' <<<"${STATUS_JSON}"

# --- 5. Approval path: install promotes the draft ---
./scripts/mindstone skill install threat-triage --json >/dev/null
test -f "${SKILLS_DIR}/threat-triage/skill.json"
test ! -d "${SKILLS_DIR}/drafts/threat-triage"
STATUS_JSON="$(./scripts/mindstone skill status --json)"
grep -q '"installed": 1' <<<"${STATUS_JSON}"
grep -q '"draft": 1' <<<"${STATUS_JSON}"

# Installing an id with no draft fails loudly.
if ./scripts/mindstone skill install no-such-skill >/dev/null 2>&1; then
  echo "installing a missing draft should fail" >&2
  exit 1
fi

# --- 6. Load the installed skill (SKILL.md is the loadable surface) ---
LOAD_OUT="$(./scripts/mindstone skill load threat-triage)"
grep -q "Threat Triage" <<<"${LOAD_OUT}"
grep -q "never auto-block without approval" <<<"${LOAD_OUT}"
LOAD_JSON="$(./scripts/mindstone skill load threat-triage --json)"
grep -q '"source": "installed"' <<<"${LOAD_JSON}"

# --- 7. Broken artifact surfaces an error instead of vanishing ---
mkdir -p "${SKILLS_DIR}/broken-skill"
echo "{ not json" > "${SKILLS_DIR}/broken-skill/skill.json"
LIST_JSON="$(./scripts/mindstone skill list --json)"
grep -q '"id": "broken-skill"' <<<"${LIST_JSON}"
grep -q '"error"' <<<"${LIST_JSON}"

# --- 8. Persona skills[] refs resolve against the skill catalog ---
node <<'NODE'
const { mkdirSync, writeFileSync } = require("node:fs");
const runtime = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone`;
const { readFileSync } = require("node:fs");
const configPath = `${runtime}/config.json`;
const config = JSON.parse(readFileSync(configPath, "utf8"));
config.personas = { active: "triage-analyst" };
writeFileSync(configPath, `${JSON.stringify(config, null, 2)}\n`);
const dir = `${runtime}/personas/triage-analyst`;
mkdirSync(dir, { recursive: true });
writeFileSync(`${dir}/PERSONA.md`, "# Triage Analyst\n\nPersona sentinel.");
writeFileSync(`${dir}/metadata.json`, JSON.stringify({ name: "Triage Analyst" }));
writeFileSync(`${dir}/skills.json`, JSON.stringify(["threat-triage", "integration-builder", "ghost-skill"]));
NODE
STATUS_JSON="$(./scripts/mindstone skill status --json)"
grep -q '"id": "threat-triage",' <<<"${STATUS_JSON}"
grep -q '"status": "installed"' <<<"${STATUS_JSON}"
grep -q '"status": "builtin"' <<<"${STATUS_JSON}"
grep -q '"status": "missing"' <<<"${STATUS_JSON}"

# --- 9. Unit-level loader assertions (installed wins over draft; validation errors surface) ---
MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" npx tsx <<'TS'
import assert from "node:assert/strict";
import {
  buildMindStoneSkillDraft,
  discoverMindStoneSkills,
  installMindStoneSkill,
  loadMindStoneSkill,
  resolveSkillRefs,
} from "./packages/mindstone-core/src/index.ts";

const skillsDir = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/skills`;

const skills = discoverMindStoneSkills(skillsDir);
assert.ok(skills.find((skill) => skill.id === "integration-builder" && skill.source === "builtin"));
assert.ok(skills.find((skill) => skill.id === "threat-triage" && skill.source === "installed"));
assert.ok(skills.find((skill) => skill.id === "my-integration-builder" && skill.source === "draft"));
assert.ok(skills.find((skill) => skill.id === "broken-skill")?.error, "broken skill.json must surface an error");

const loaded = loadMindStoneSkill(skillsDir, "threat-triage");
assert.ok(loaded.ok);
assert.equal(loaded.skill.source, "installed");
assert.equal(loaded.skill.artifact.label, "Threat Triage");
assert.ok(loaded.skill.skillMarkdown?.includes("Threat Triage"));

// Draft shadowed by install: drafting the same id again (force) then loading resolves installed first.
const rebuilt = buildMindStoneSkillDraft({ skillsDir, id: "threat-triage", label: "Shadow", description: "shadow draft", force: true });
assert.ok(rebuilt.ok);
const shadowed = loadMindStoneSkill(skillsDir, "threat-triage");
assert.ok(shadowed.ok && shadowed.skill.source === "installed", "installed artifact must win over a draft of the same id");

const refs = resolveSkillRefs(["threat-triage", "integration-builder", "ghost-skill"], skillsDir);
assert.deepEqual(refs.map((ref) => ref.status), ["installed", "builtin", "missing"]);

const badInstall = installMindStoneSkill(skillsDir, "definitely-missing");
assert.ok(!badInstall.ok);
console.log("skill artifact assertions passed");
TS

# --- 10. Approving a skill with no skills directory says so (#117) ---
MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" npx tsx <<'TS'
import assert from "node:assert/strict";
import { existsSync, mkdtempSync } from "node:fs";
import { join } from "node:path";
import {
  applyActionProposalDiscipline,
  ApprovalActionError,
  ApprovalStore,
  approveProposedAction,
  checkApprovable,
} from "./packages/mindstone-core/src/index.ts";

const dir = mkdtempSync(join(process.env.MINDSTONE_AGENT_RUNTIME_DIR!, "skill-no-dir-"));
const skillsDir = join(dir, "skills");
const memoryDir = join(dir, "memory");
const bare = new ApprovalStore({ path: join(dir, "bare.json") });
const replyText = "Here.\n```mindstone-skill-proposal\n" + JSON.stringify({ id: "no-dir-skill", label: "Label", description: "About" }) + "\n```";
const card = applyActionProposalDiscipline({ replyText, origin: "unit", allowSkill: true, store: bare }).proposals[0]!;
assert.equal(card.kind, "skill_install");
// The action stays pending and nothing is written.
let refusal: unknown;
try {
  approveProposedAction(bare, checkApprovable(bare, card.id), { decidedBy: "unit", memoryDir });
} catch (error) {
  refusal = error;
}
assert.ok(refusal instanceof ApprovalActionError, `approving with no skills directory should be refused: ${String(refusal)}`);
assert.equal(refusal.message, "approving a skill needs the skills directory (the skillsDir option; the gateway and the CLI take it from skills.dir in the config, or the data directory's skills folder)");
assert.equal(refusal.publicMessage, refusal.message);
assert.equal(refusal.code, "no_skills_dir");
assert.equal(refusal.status, 422);
assert.ok(!refusal.message.includes("no matching payload") && !/(^|[\s(])\//.test(refusal.message) && !refusal.message.includes(dir), "the refusal names no payload and no host path");
assert.equal(bare.get(card.id)?.status, "pending", "the refused action should stay pending");
assert.equal(bare.get(card.id)?.decidedBy, undefined, "the refused action should carry no decision");
assert.ok(!existsSync(skillsDir) && !existsSync(join(process.env.MINDSTONE_AGENT_RUNTIME_DIR!, "mindstone", "skills", "no-dir-skill")), "nothing should be written for the refused approval");
// Control: the same card approves once the directory is given.
assert.equal(approveProposedAction(bare, checkApprovable(bare, card.id), { decidedBy: "unit", memoryDir, skillsDir }).outcome, "approved");
assert.ok(existsSync(join(skillsDir, "no-dir-skill", "skill.json")));
console.log("skills directory assertions passed");
TS

# --- 11. Uninstall from the CLI (#117): the installed files go, nothing else does ---
tree_sum() { (cd "${SKILLS_DIR}" && find . -mindepth 1 \( -path "./$1" -o -path "./$1/*" \) -prune -o -print | sort | while read -r entry; do if [[ -f "${entry}" && ! -L "${entry}" ]]; then shasum -a 256 "${entry}"; else echo "${entry}"; fi; done | shasum -a 256); }
./scripts/mindstone skill build --id threat-triage --label "Threat Triage v2" --description "A newer draft" --force --json >/dev/null
BEFORE="$(tree_sum threat-triage)"
UNINSTALL_JSON="$(./scripts/mindstone skill uninstall threat-triage --json)"
grep -q '"ok": true' <<<"${UNINSTALL_JSON}" && grep -q '"skillId": "threat-triage"' <<<"${UNINSTALL_JSON}" || { echo "uninstall result: ${UNINSTALL_JSON}" >&2; exit 1; }
if grep -q "$(basename "${TEMP_RUNTIME}")" <<<"${UNINSTALL_JSON}"; then echo "the uninstall result names a host path: ${UNINSTALL_JSON}" >&2; exit 1; fi
test ! -e "${SKILLS_DIR}/threat-triage"
[[ "$(tree_sum threat-triage)" == "${BEFORE}" ]] || { echo "the uninstall changed something outside the skill's folder" >&2; exit 1; }
grep -q "Threat Triage v2" "${SKILLS_DIR}/drafts/threat-triage/skill.json"
# The active persona still lists it: status resolves the id to its draft now, and nothing fails.
STATUS_JSON="$(./scripts/mindstone skill status --json)"
STATUS_JSON="${STATUS_JSON}" node -e 'const s=JSON.parse(process.env.STATUS_JSON); const r=s.personaRefs.skills.find((x)=>x.id==="threat-triage"); if (!r || r.status !== "draft" || s.counts.installed !== 0) { console.error("after the uninstall: " + JSON.stringify({ counts: s.counts, refs: s.personaRefs.skills })); process.exit(1); }'
# Again: refused, by name, with no host path.
uninstall_refused() { # uninstall_refused <expected message part> <id>
  if ./scripts/mindstone skill uninstall "$2" >"${TEMP_RUNTIME}/uninstall.out" 2>&1; then echo "mindstone skill uninstall $2 should fail" >&2; exit 1; fi
  grep -qF -- "$1" "${TEMP_RUNTIME}/uninstall.out" || { echo "mindstone skill uninstall $2 failed without '$1': $(cat "${TEMP_RUNTIME}/uninstall.out")" >&2; exit 1; }
  if grep -q "$(basename "${TEMP_RUNTIME}")" "${TEMP_RUNTIME}/uninstall.out"; then echo "mindstone skill uninstall $2 names a host path: $(cat "${TEMP_RUNTIME}/uninstall.out")" >&2; exit 1; fi
}
uninstall_refused 'no installed skill named "threat-triage"' threat-triage
uninstall_refused 'no installed skill named "my-integration-builder"' my-integration-builder
uninstall_refused 'no installed skill named "integration-builder"' integration-builder
uninstall_refused 'reserved for the draft area' drafts
uninstall_refused 'Invalid skill id' ../skills/broken-skill
uninstall_refused 'Invalid skill id' drafts/threat-triage
uninstall_refused 'Invalid skill id' Threat-Triage
uninstall_refused 'Usage: mindstone skill uninstall' ""
ln -s "${SKILLS_DIR}/broken-skill" "${SKILLS_DIR}/linked-skill"
uninstall_refused 'is a link' linked-skill
test -L "${SKILLS_DIR}/linked-skill" && test -f "${SKILLS_DIR}/broken-skill/skill.json"
rm "${SKILLS_DIR}/linked-skill"
[[ "$(tree_sum threat-triage)" == "${BEFORE}" ]] || { echo "a refused uninstall changed something" >&2; exit 1; }
# Install again from the draft: installed once more.
./scripts/mindstone skill install threat-triage --json >/dev/null
grep -q "Threat Triage v2" "${SKILLS_DIR}/threat-triage/skill.json"
grep -q '"source": "installed"' <<<"$(./scripts/mindstone skill load threat-triage --json)"
# A folder listed as installed but broken can be uninstalled too.
./scripts/mindstone skill uninstall broken-skill >/dev/null
test ! -e "${SKILLS_DIR}/broken-skill"
test -f "${SKILLS_DIR}/threat-triage/skill.json" && test -d "${SKILLS_DIR}/drafts/my-integration-builder"

echo "Skill Builder smoke test passed."
