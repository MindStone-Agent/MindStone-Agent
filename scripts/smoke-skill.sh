#!/usr/bin/env bash
set -euo pipefail

# Skill Builder smoke (issue #13):
#   1. stable skill artifact schema on disk (skill.json + SKILL.md)
#   2. draft -> install approval path (drafts are not usable until installed)
#   3. skill discovery/status (built-ins + installed + drafts + broken surfaced)
#   4. Integration Builder is the first built-in example (draft seeded from it)
#   5. generate + load one local skill end-to-end via the CLI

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

# --- 10. Pending cap for chat proposals, and approving with no skills directory (#117) ---
MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" npx tsx <<'TS'
import assert from "node:assert/strict";
import { existsSync, mkdtempSync, readdirSync } from "node:fs";
import { join } from "node:path";
import {
  applyActionProposalDiscipline,
  ApprovalActionError,
  ApprovalStore,
  approveProposedAction,
  checkApprovable,
  MAX_PENDING_PERSONAS,
  MAX_PENDING_SKILLS,
  rejectProposedAction,
} from "./packages/mindstone-core/src/index.ts";

const dir = mkdtempSync(join(process.env.MINDSTONE_AGENT_RUNTIME_DIR!, "skill-cap-"));
const skillsDir = join(dir, "skills");
const memoryDir = join(dir, "memory");
const fence = (id: string) => "Here.\n```mindstone-skill-proposal\n" + JSON.stringify({ id, label: `Label ${id}`, description: `About ${id}` }) + "\n```";
const propose = (store: ApprovalStore, id: string, extra: Record<string, unknown> = {}) =>
  applyActionProposalDiscipline({ replyText: fence(id), origin: "unit", allowSkill: true, store, ...extra });
const pendingSkills = (store: ApprovalStore) => store.pending().filter((a) => a.kind === "skill_install").map((a) => a.skill!.id);
const CAP_NOTE = "(The skill proposal wasn't saved: too many skill proposals are already waiting on the Approvals page. Approve or reject those first.)";

assert.equal(MAX_PENDING_SKILLS, MAX_PENDING_PERSONAS, "the skill cap is the persona cap's number");
const store = new ApprovalStore({ path: join(dir, "cap.json") });
// Up to the cap, each proposal is recorded.
for (let i = 0; i < MAX_PENDING_SKILLS; i += 1) {
  const kept = propose(store, `cap-skill-${i}`);
  assert.equal(kept.proposals.length, 1, `proposal ${i + 1} of ${MAX_PENDING_SKILLS} should be recorded`);
  assert.ok(!kept.text.includes("wasn't saved"), `proposal ${i + 1} should carry no refusal: ${kept.text}`);
}
// The next one is dropped: said in the reply, recorded in the transcript, nothing added.
const over = propose(store, "cap-skill-over", { sessionKey: "unit:skill-cap" });
assert.equal(over.proposals.length, 0, "a proposal past the cap should not be recorded");
assert.equal(over.text, `Here.\n\n${CAP_NOTE}`, "a capped skill proposal should be said in the reply");
assert.ok(
  over.events.some((e) => e.metadata?.event === "skill_proposal_dropped" && e.metadata?.reason === "too_many_pending_skills"),
  `a capped skill proposal should be recorded: ${JSON.stringify(over.events.map((e) => e.metadata))}`,
);
assert.deepEqual(pendingSkills(store), ["cap-skill-0", "cap-skill-1", "cap-skill-2"].slice(0, MAX_PENDING_SKILLS));
// Two blocks at the cap: one note, the cap's, and nothing about the second block.
const twoOver = applyActionProposalDiscipline({ replyText: `${fence("cap-two-a")}\n${fence("cap-two-b")}`, origin: "unit", allowSkill: true, store });
assert.equal(twoOver.proposals.length, 0);
assert.ok(twoOver.text.includes(CAP_NOTE) && !twoOver.text.includes("Only one skill proposal"), `two capped blocks: ${twoOver.text}`);
// The cap is per agent.
assert.equal(propose(store, "cap-other-agent", { agentId: "other-agent" }).proposals.length, 1, "the cap is per agent");
// A turn that may not propose a skill says nothing about the cap.
const notAllowed = applyActionProposalDiscipline({ replyText: fence("cap-not-allowed"), origin: "unit", store });
assert.equal(notAllowed.text, "Here.", "a reply that may not propose a skill gets no cap note");
// After one is rejected, a new one is accepted; then the cap holds again.
const first = store.pending().find((a) => a.skill?.id === "cap-skill-0")!;
rejectProposedAction(store, first.id, { decidedBy: "unit" });
assert.equal(propose(store, "cap-after-reject").proposals.length, 1, "a rejected proposal should free a place");
assert.equal(propose(store, "cap-over-again").proposals.length, 0, "the cap should hold again once full");
// After one is approved, a new one is accepted.
const second = store.pending().find((a) => a.skill?.id === "cap-skill-1")!;
const approved = approveProposedAction(store, checkApprovable(store, second.id), { decidedBy: "unit", memoryDir, skillsDir });
assert.equal(approved.outcome, "approved");
assert.ok(existsSync(join(skillsDir, "cap-skill-1", "skill.json")), "control: the approved skill is installed");
assert.equal(propose(store, "cap-after-approve").proposals.length, 1, "an approved proposal should free a place");
// A persona's skill cards have their own cap and take no place here.
const linked = new ApprovalStore({ path: join(dir, "linked.json") });
const parent = linked.propose({ kind: "persona_create", connectorId: "unit", createdAt: new Date().toISOString(), summary: "persona", persona: { id: "cap-persona", name: "Cap persona", voice: "v" } });
for (let i = 0; i < MAX_PENDING_SKILLS; i += 1) {
  linked.propose({ kind: "skill_install", connectorId: "unit", createdAt: new Date().toISOString(), summary: "component", skill: { id: `linked-${i}`, label: "L", description: "D", whenToUse: [], outputs: [], safetyNotes: [] }, parentApprovalId: parent.id });
}
assert.equal(propose(linked, "plain-beside-linked").proposals.length, 1, "a persona's skill cards should not count toward the plain skill cap");

// Approving a skill_install with no skills directory says so; the action stays pending and nothing is written.
const bare = new ApprovalStore({ path: join(dir, "bare.json") });
const card = propose(bare, "no-dir-skill").proposals[0]!;
let refusal: unknown;
try {
  approveProposedAction(bare, checkApprovable(bare, card.id), { decidedBy: "unit", memoryDir });
} catch (error) {
  refusal = error;
}
assert.ok(refusal instanceof ApprovalActionError, `approving with no skills directory should be refused: ${String(refusal)}`);
assert.equal(refusal.message, "approving a skill needs the skills directory (the skillsDir option; the gateway and the CLI take it from skills.dir in the config)");
assert.equal(refusal.publicMessage, refusal.message);
assert.equal(refusal.code, "no_skills_dir");
assert.equal(refusal.status, 422);
assert.ok(!refusal.message.includes("no matching payload") && !/(^|[\s(])\//.test(refusal.message) && !refusal.message.includes(dir), "the refusal names no payload and no host path");
assert.equal(bare.get(card.id)?.status, "pending", "the refused action should stay pending");
assert.equal(bare.get(card.id)?.decidedBy, undefined, "the refused action should carry no decision");
assert.ok(!existsSync(join(skillsDir, "no-dir-skill")) && !existsSync(join(process.env.MINDSTONE_AGENT_RUNTIME_DIR!, "mindstone", "skills", "no-dir-skill")), "nothing should be written for the refused approval");
assert.deepEqual(readdirSync(skillsDir).sort(), ["cap-skill-1"], "only the control's skill is installed");
// Control: the same card approves once the directory is given.
assert.equal(approveProposedAction(bare, checkApprovable(bare, card.id), { decidedBy: "unit", memoryDir, skillsDir }).outcome, "approved");
assert.ok(existsSync(join(skillsDir, "no-dir-skill", "skill.json")));
console.log("skill proposal cap and skills directory assertions passed");
TS

echo "Skill Builder smoke test passed."
