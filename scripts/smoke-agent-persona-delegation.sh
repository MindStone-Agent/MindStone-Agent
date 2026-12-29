#!/usr/bin/env bash
# An agent's own persona and its delegation switches (#534, #417 item 3): agents.<id>.persona and
# agents.<id>.delegation.{askable, mayAsk, askSelf}, on the pi-session route with a stub model.
#   P1      each agent answers with its own persona; the reply metadata names it ("agent:<id>")
#   P2      the in-process chat path (`mindstone chat`, the TUI, runMindStone) answers with it too
#   PR1-PR8 the persona order: request-named > workflow step > agent persona > route rules > personas.active,
#           one case per adjacent pair; an agent persona that doesn't load fails closed (no fallback);
#           a persona set under routing.defaultAgentId's key answers a Console turn addressed as default (PR8)
#           and one under `default` answers a turn addressed by routing.defaultAgentId (PR9)
#   W1      with no workflow configured, the agent's persona's workflows are the candidates
#   D1-D5   askable false hides an agent from the others' delegate enum (and naming it is refused); mayAsk
#           narrows; the switches never widen routing.delegation.agents; they apply on non-owner turns; a
#           malformed mayAsk asks no one
#   S1-S5   askSelf: true offers self without the listing; false removes a listed self; unset keeps the
#           listing rule; askable false doesn't remove self; a non-owner turn with nonOwner off gets no self
#   C1-C8   a delegated child answers with its own agent's persona and that persona's skills, capped at the
#           parent turn's skills, knowledge bases (global and private), tools, recall and audience; an agent
#           with no persona of its own answers with its parent's persona and components, as before; C9-C11: a
#           parent's workflow-step KB list, another persona's private KBs and a child persona with no lists
#   G1      an id an agent names counts as in use: a persona can't be created under it (the #105 guard)
#   V1-V5, A1-A3, R1-R2  validation (incl. spaces-only and a letter-case variant), the admin API (free keys,
#           nothing else loosened) and the doctor lines
# AG3_CONTINUE=1 reports every failing check instead of stopping at the first (the base-vs-new run).
# AG3_FINGERPRINT_OUT=<file> runs only a scenario with none of the new fields and writes every model
# request (messages and tools), normalized, to <file>, for a byte-for-byte comparison with another build;
# AG3_FINGERPRINT_PROBE=1 sets one new field in that scenario, to show the comparison can fail.
# Binds gateway port base+127; the model stub picks a free port. Synthetic strings only.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-persona-delegation-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 127))"
cleanup() {
  for pid in ${gateway_pid:-} ${stub_pid:-}; do kill "${pid}" >/dev/null 2>&1 || true; done
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
fail() { echo "FAIL $*" >&2; tail -n 30 "${TEMP_RUNTIME}/gateway.log" >&2 || true; exit 1; }
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export PI_CODING_AGENT_DIR="${TEMP_RUNTIME}/pi-agent"
export AG3_TOKEN="ag3-smoke-service-token" AG3_ADMIN_TOKEN="ag3-smoke-admin-token"
cd "${PROJECT_ROOT}"
echo "== Agent persona and delegation smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
export STUB_OPENAI_RECORD="${TEMP_RUNTIME}/stub.jsonl"
export STUB_OPENAI_SENTINELS="PERSONA-PP,PERSONA-PQ,PERSONA-PALL,PERSONA-PBETA,PERSONA-PRULE,PERSONA-PACTIVE,PERSONA-PWF,PERSONA-PREQ,PERSONA-PAGENTWF,PERSONA-PSTEPTWO,The alpha-skill sentinel,The beta-skill sentinel,The gamma-skill sentinel,KBA-7301,KBB-7302,QPRIV-7305,PERSONA-PTWO,P2PRIV-7306"
if [[ -n "${AG3_FINGERPRINT_OUT:-}" ]]; then export STUB_OPENAI_BODIES="${TEMP_RUNTIME}/bodies.jsonl"; : >"${STUB_OPENAI_BODIES}"; fi
: >"${STUB_OPENAI_RECORD}"
node scripts/stub-openai-tool-turns.mjs >"${TEMP_RUNTIME}/stub.json" &
stub_pid=$!
for _ in $(seq 1 50); do [[ -s "${TEMP_RUNTIME}/stub.json" ]] && break; sleep 0.1; done
export STUB_PORT="$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).port)' "${TEMP_RUNTIME}/stub.json")"
node --input-type=module -e '
import { upsertIsolatedProvider } from "./packages/mindstone-core/dist/index.js";
const result = upsertIsolatedProvider(process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/pi-agent", "stub", { baseUrl: "http://127.0.0.1:" + process.env.STUB_PORT + "/v1", api: "openai-completions", apiKey: "stub-key", models: [{ id: "m1" }] }, { replace: true });
if (!result.wrote) { console.error("could not register the stub provider: " + result.error); process.exit(1); }'

# Fixtures: skills, personas, knowledge bases, workflows, and three agents with none of the new fields.
python3 - <<'PY'
import json, os, pathlib
root = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"])
data = root / "mindstone"
p = data / "config.json"
c = json.loads(p.read_text())
c.setdefault("gateway", {})["auth"] = {"mode": "token", "tokenEnv": "AG3_TOKEN"}
c["gateway"]["admin"] = {"tokenEnv": "AG3_ADMIN_TOKEN"}
c["gateway"]["http"] = {"chatCompletions": {"enabled": True}}
c["routing"] = {"mode": "pi-session", "defaultAgentId": "default", "defaultModel": "stub/m1", "pi": {"agentDir": str(root / "pi-agent"), "gatewayBuiltinTools": ["read"], "noContextFiles": True}}
# The "Available to turn on" block (#462) quotes the skills a turn's list leaves out, with their descriptions; this
# smoke checks which skills a turn has (by those descriptions), so the block is off here. smoke-skill-availability.sh
# checks the block.
c["skills"] = {**c.get("skills", {}), "listAvailable": False}
c["agents"] = {
    "default": {**c.get("agents", {}).get("default", {}), "id": "default", "defaultModel": "stub/m1"},
    "helper": {"id": "helper", "defaultModel": "stub/m1", "description": "Answers delegated questions"},
    "third": {"id": "third", "defaultModel": "stub/m1", "description": "A third agent"},
}
# Room for every knowledge-base hit: earlier conversations that quote the same question must not crowd them out.
c["memory"] = {**c.get("memory", {}), "autoRecall": True, "skipped": True, "recall": {"maxResults": 100}}
c.pop("personas", None)
c.pop("workflows", None)
c["workspace"] = {"root": str(root / "work")}
(root / "work").mkdir(parents=True, exist_ok=True)
p.write_text(json.dumps(c, indent=2) + "\n")

def write(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)

for skill in ["alpha-skill", "beta-skill", "gamma-skill"]:
    write(data / "skills" / skill / "skill.json", json.dumps({"id": skill, "label": skill, "description": f"The {skill} sentinel."}))
    write(data / "skills" / skill / "SKILL.md", f"# {skill}\n\nbody\n")

def persona(pid, sentinel, skills=None, kbs=None, workflows=None):
    d = data / "personas" / pid
    write(d / "PERSONA.md", f"# {pid}\n\nPersona sentinel {sentinel}.\n")
    if skills is not None: write(d / "skills.json", json.dumps(skills))
    if kbs is not None: write(d / "knowledgebases.json", json.dumps(kbs))
    if workflows is not None: write(d / "workflows.json", json.dumps(workflows))

persona("pp", "PERSONA-PP", skills=["alpha-skill"], kbs=["kb-a"])
persona("pq", "PERSONA-PQ", skills=["alpha-skill", "beta-skill"], kbs=["kb-a", "kb-b"])
persona("pall", "PERSONA-PALL")
persona("pbeta", "PERSONA-PBETA", skills=["beta-skill"])
persona("prule", "PERSONA-PRULE")
persona("pactive", "PERSONA-PACTIVE")
persona("pwf", "PERSONA-PWF")
persona("preq", "PERSONA-PREQ")
persona("pwf2", "PERSONA-PSTEPTWO")
persona("pagentwf", "PERSONA-PAGENTWF", workflows=["agent-wf"])
persona("pp2", "PERSONA-PTWO")

def kb(base, kb_id, fact):
    write(base / kb_id / "kb.json", json.dumps({"name": kb_id, "version": "0.1.0"}))
    write(base / kb_id / "sources" / "notes.md", f"# Notes\n\nThe reference code is {fact} for this collection.\n")

kb(data / "knowledgebases", "kb-a", "KBA-7301")
kb(data / "knowledgebases", "kb-b", "KBB-7302")
kb(data / "personas" / "pq" / "knowledgebases", "qnotes", "QPRIV-7305")
kb(data / "personas" / "pp2" / "knowledgebases", "p2notes", "P2PRIV-7306")

def workflow(wid, steps):
    write(data / "workflows" / wid / "workflow.json", json.dumps({"name": wid, "version": "0.1.0", "steps": steps}))

workflow("wf-step", [{"id": "to-pwf", "kind": "route", "when": {"messagePrefix": "Q-ECHO pr"}, "personaId": "pwf"}])
workflow("agent-wf", [{"id": "to-pwf2", "kind": "route", "when": {"messagePrefix": "Q-ECHO w1"}, "personaId": "pwf2"}])
workflow("wf-kb", [{"id": "kb-step", "kind": "route", "when": {"messagePrefix": "M-CALL"}, "personaId": "pall", "knowledgebases": ["kb-a"]}])
PY
for kb_id in kb-a kb-b; do ./scripts/mindstone kb ingest "${kb_id}" --json >/dev/null; done
./scripts/mindstone kb ingest --persona pq qnotes --json >/dev/null
./scripts/mindstone kb ingest --persona pp2 p2notes --json >/dev/null
[[ -f "${TEMP_RUNTIME}/mindstone/personas/pq/knowledgebases/qnotes/index.json" ]] || fail "setup: the private KB was not indexed"

./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 40); do curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1 && break; sleep 0.5; done
curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null || fail "setup: the gateway did not start"

BASE="http://127.0.0.1:${GATEWAY_PORT}" node --input-type=module <<'JS' || fail "agent persona and delegation checks (see above)"
import fs from "node:fs";
import { execFileSync } from "node:child_process";
const root = process.env.MINDSTONE_AGENT_RUNTIME_DIR;
const continueMode = process.env.AG3_CONTINUE === "1";
const failed = [];
const passed = [];
const check = (id, ok, message) => {
  if (ok) { if (!passed.includes(id)) passed.push(id); return; }
  console.error(`FAIL ${id}: ${message}`);
  failed.push(id);
  if (!continueMode) process.exit(1);
};
const records = () => fs.readFileSync(process.env.STUB_OPENAI_RECORD, "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line));
const asked = (trigger) => records().filter((r) => r.trigger === trigger && r.tools);
const first = (trigger) => asked(trigger)[0];
const has = (record, sentinel) => Boolean(record?.sentinels?.includes(sentinel));
const configPath = `${root}/mindstone/config.json`;
const readConfig = () => JSON.parse(fs.readFileSync(configPath, "utf8"));
const setConfig = (change) => { const c = readConfig(); change(c); fs.writeFileSync(configPath, JSON.stringify(c, null, 2)); };
const original = readConfig();
// Every case starts from the fixture's config, with only its own changes.
const reset = (change = () => {}) => { const c = structuredClone(original); change(c); fs.writeFileSync(configPath, JSON.stringify(c, null, 2)); };
const auth = { authorization: `Bearer ${process.env.AG3_TOKEN}` };
async function chat(role, conversation, text, model = "mindstone/default") {
  const res = await fetch(`${process.env.BASE}/v1/chat/completions`, {
    method: "POST",
    headers: { ...auth, "content-type": "application/json", "x-mindstone-user-role": role, "x-mindstone-user-id": `smoke-${role}`, "x-mindstone-conversation-id": conversation },
    body: JSON.stringify({ model, stream: false, messages: [{ role: "user", content: text }] }),
  });
  const raw = await res.text();
  if (res.status !== 200) { console.error(`${conversation}: status ${res.status} ${raw.slice(0, 300)}`); return ""; }
  return JSON.parse(raw).choices?.[0]?.message?.content ?? "";
}
async function appRun(agent, body) {
  const res = await fetch(`${process.env.BASE}/agents/${agent}/runs`, { method: "POST", headers: { ...auth, "content-type": "application/json" }, body: JSON.stringify(body) });
  return { status: res.status, body: await res.json().catch(() => ({})) };
}
async function adminPatch(section, body) {
  const res = await fetch(`${process.env.BASE}/admin/config/${section}`, {
    method: "PATCH",
    headers: { ...auth, "content-type": "application/json", "x-mindstone-admin-token": process.env.AG3_ADMIN_TOKEN, "x-mindstone-user-role": "admin", "x-mindstone-user-id": "smoke-admin" },
    body: JSON.stringify(body),
  });
  return { status: res.status, body: await res.json().catch(() => ({})) };
}
const transcripts = () => fs.readdirSync(`${root}/mindstone/transcripts`).flatMap((name) => fs.readFileSync(`${root}/mindstone/transcripts/${name}`, "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line)));
const assistantEntry = (conversation, agentId, child) => transcripts().filter((e) => e.role === "assistant" && e.agentId === agentId && typeof e.sessionKey === "string" && e.sessionKey.split(":").includes(conversation) && e.sessionKey.includes(":mindstone-delegate:") === child).at(-1);
const delegateCall = (agent, task) => `M-CALL delegate ${JSON.stringify({ agent, task })}`;
const QUESTION = "Which reference code applies for this collection?";
const ALL_SKILLS = ["The alpha-skill sentinel", "The beta-skill sentinel", "The gamma-skill sentinel"];
const sameList = (a, b) => JSON.stringify(a ?? null) === JSON.stringify(b ?? null);

// ---- I1: the fingerprint of a build with none of the new fields set.
if (process.env.AG3_FINGERPRINT_OUT) {
  // AG3_FINGERPRINT_PROBE=1 sets one new field (third can't be asked), to show the comparison can fail.
  if (process.env.AG3_FINGERPRINT_PROBE === "1") original.agents.third.delegation = { askable: false };
  reset((c) => { c.personas = { routes: [{ sourceSubstrate: "openai", personaId: "pp" }] }; });
  await chat("admin", "fp1", "Q-ECHO fingerprint plain");
  await chat("admin", "fp2", delegateCall("helper", `C-ECHO fingerprint child ${QUESTION}`));
  reset((c) => { c.personas = { active: "pq" }; c.routing.delegation = { agents: ["default", "helper"] }; });
  await chat("admin", "fp3", delegateCall("default", "C-ECHO fingerprint self"));
  reset((c) => { c.routing.delegation = { nonOwner: true, agents: ["helper"] }; c.personas = { active: "pall" }; });
  await chat("user", "fp4", delegateCall("helper", `C-ECHO fingerprint non-owner ${QUESTION}`));
  reset((c) => { c.workflows = { active: "wf-step" }; });
  await chat("admin", "fp5", "Q-ECHO pr fingerprint workflow");
  await appRun("default", { input: "Q-ECHO fingerprint request", personaId: "preq" });
  await chat("admin", "fp6", "Q-ECHO fingerprint helper", "mindstone/helper");
  // The two runs differ only in where they run: the checkout and the temporary runtime folder.
  const normalize = (text) => text
    .split(process.cwd()).join("<CHECKOUT>")
    .split(root).join("<ROOT>")
    .replace(/[^"\s]*mindstone-agent-persona-delegation-smoke\.[A-Za-z0-9]+/g, "<ROOT>")
    .replace(/\b\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z?\b/g, "<TIME>")
    .replace(/\b\d{4}-\d{2}-\d{2}\b/g, "<DATE>")
    .replace(/\b\d{1,2}:\d{2}(:\d{2})?\b/g, "<CLOCK>")
    .replace(/\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b/gi, "<UUID>")
    .replace(/\b[0-9a-f]{12,}\b/gi, "<HEX>")
    .replace(/\b\d{10,}\b/g, "<NUM>");
  const lines = fs.readFileSync(process.env.STUB_OPENAI_BODIES, "utf8").trim().split("\n").filter(Boolean).map((line) => normalize(JSON.stringify(JSON.parse(line), null, 1)));
  fs.writeFileSync(process.env.AG3_FINGERPRINT_OUT, lines.join("\n") + "\n");
  console.log(`fingerprint: ${lines.length} model requests written`);
  process.exit(0);
}

// ---- P1: each agent answers with its own persona.
reset((c) => { c.agents.default.persona = "pp"; c.agents.helper.persona = "pq"; });
await chat("admin", "p1a", "Q-ECHO p1 default");
await chat("admin", "p1b", "Q-ECHO p1 helper", "mindstone/helper");
check("P1", has(first("Q-ECHO p1 default"), "PERSONA-PP") && !has(first("Q-ECHO p1 default"), "PERSONA-PQ"), "default should answer with its persona pp: " + JSON.stringify(first("Q-ECHO p1 default")?.sentinels));
check("P1", has(first("Q-ECHO p1 helper"), "PERSONA-PQ") && !has(first("Q-ECHO p1 helper"), "PERSONA-PP"), "helper should answer with its persona pq: " + JSON.stringify(first("Q-ECHO p1 helper")?.sentinels));
const p1Entry = assistantEntry("p1b", "helper", false);
check("P1", p1Entry?.metadata?.personaContext?.personaId === "pq" && p1Entry?.metadata?.personaContext?.reason === "agent:helper", "helper's reply metadata should name pq, activated via agent:helper: " + JSON.stringify(p1Entry?.metadata?.personaContext && { ...p1Entry.metadata.personaContext, promptText: undefined }));

// ---- P2: the in-process chat path (mindstone chat, the TUI, runMindStone) answers with the agent's persona.
reset((c) => { c.agents.helper.persona = "pq"; });
try {
  execFileSync("./scripts/mindstone", ["chat", "--once", "Q-ECHO p2 cli", "--agent", "helper", "--json"], { stdio: ["ignore", "pipe", "pipe"], timeout: 120_000 });
} catch (error) {
  console.error("P2: mindstone chat failed: " + String(error?.stderr ?? error).slice(0, 300));
}
check("P2", has(first("Q-ECHO p2 cli"), "PERSONA-PQ"), "the CLI chat turn as helper should answer with pq: " + JSON.stringify(first("Q-ECHO p2 cli")?.sentinels));

// ---- PR1: a persona the request names beats a workflow step.
reset((c) => { c.agents.default.persona = "pp"; c.workflows = { active: "wf-step" }; });
const pr1 = await appRun("default", { input: "Q-ECHO pr1 request", personaId: "preq" });
check("PR1", pr1.status === 200 && has(first("Q-ECHO pr1 request"), "PERSONA-PREQ") && !has(first("Q-ECHO pr1 request"), "PERSONA-PWF") && !has(first("Q-ECHO pr1 request"), "PERSONA-PP"), "the request's persona should answer, over the workflow step and the agent's persona: " + pr1.status + " " + JSON.stringify(first("Q-ECHO pr1 request")?.sentinels));
// ---- PR2: a workflow step beats the agent's persona.
await chat("admin", "pr2", "Q-ECHO pr2 workflow");
check("PR2", has(first("Q-ECHO pr2 workflow"), "PERSONA-PWF") && !has(first("Q-ECHO pr2 workflow"), "PERSONA-PP"), "the workflow step's persona should beat the agent's: " + JSON.stringify(first("Q-ECHO pr2 workflow")?.sentinels));
// ---- PR3: the agent's persona beats a matching route rule.
reset((c) => { c.agents.default.persona = "pp"; c.personas = { routes: [{ sourceSubstrate: "openai", personaId: "prule" }] }; });
await chat("admin", "pr3", "Q-ECHO pr3 route");
check("PR3", has(first("Q-ECHO pr3 route"), "PERSONA-PP") && !has(first("Q-ECHO pr3 route"), "PERSONA-PRULE"), "the agent's persona should beat a matching route rule: " + JSON.stringify(first("Q-ECHO pr3 route")?.sentinels));
// ---- PR4: a route rule still applies to an agent with no persona of its own.
await chat("admin", "pr4", "Q-ECHO pr4 third", "mindstone/third");
check("PR4", has(first("Q-ECHO pr4 third"), "PERSONA-PRULE"), "a route rule should answer an agent with no persona: " + JSON.stringify(first("Q-ECHO pr4 third")?.sentinels));
// ---- PR5: a route rule beats personas.active (agent with no persona).
reset((c) => { c.agents.default.persona = "pp"; c.personas = { active: "pactive", routes: [{ sourceSubstrate: "openai", personaId: "prule" }] }; });
await chat("admin", "pr5", "Q-ECHO pr5 third", "mindstone/third");
check("PR5", has(first("Q-ECHO pr5 third"), "PERSONA-PRULE") && !has(first("Q-ECHO pr5 third"), "PERSONA-PACTIVE"), "a route rule should beat personas.active: " + JSON.stringify(first("Q-ECHO pr5 third")?.sentinels));
// ---- PR6: the agent's persona beats personas.active.
reset((c) => { c.agents.default.persona = "pp"; c.personas = { active: "pactive" }; });
await chat("admin", "pr6", "Q-ECHO pr6 active");
check("PR6", has(first("Q-ECHO pr6 active"), "PERSONA-PP") && !has(first("Q-ECHO pr6 active"), "PERSONA-PACTIVE"), "the agent's persona should beat personas.active: " + JSON.stringify(first("Q-ECHO pr6 active")?.sentinels));
// ---- PR7: an agent persona that doesn't load fails closed: no skills, no fallback to a rule.
reset((c) => { c.agents.helper.persona = "no-such-persona"; c.personas = { active: "pactive", routes: [{ sourceSubstrate: "openai", personaId: "prule" }] }; });
await chat("admin", "pr7", "Q-ECHO pr7 broken", "mindstone/helper");
const pr7 = first("Q-ECHO pr7 broken");
check("PR7", Boolean(pr7) && !has(pr7, "PERSONA-PRULE") && !has(pr7, "PERSONA-PACTIVE") && ALL_SKILLS.every((s) => !has(pr7, s)), "a broken agent persona should fail closed, with no rule's persona and no skills: " + JSON.stringify(pr7?.sentinels));
check("PR7", transcripts().some((e) => e.metadata?.event === "persona_load_failed" && e.metadata?.personaId === "no-such-persona" && e.sessionKey?.split(":").includes("pr7")), "the failed load should be recorded");
// ---- PR8: a persona set under routing.defaultAgentId's key answers a Console turn addressed as default.
reset((c) => { c.routing.defaultAgentId = "main"; const d = c.agents.default; delete c.agents.default; c.agents.main = { ...d, id: "main", persona: "pbeta" }; });
await chat("admin", "pr8", "Q-ECHO pr8 alias");
check("PR8", has(first("Q-ECHO pr8 alias"), "PERSONA-PBETA"), "a persona under the defaultAgentId key should answer mindstone/default: " + JSON.stringify(first("Q-ECHO pr8 alias")?.sentinels));
// ---- PR9: the alias the other way: a persona under `default` answers a turn that runs as routing.defaultAgentId
// (a connector's or an App Engine run's agent; a Console turn for an unlisted "mindstone/main" runs as default).
reset((c) => { c.routing.defaultAgentId = "main"; c.agents.default.persona = "pbeta"; });
const pr9 = await appRun("main", { input: "Q-ECHO pr9 alias" });
check("PR9", pr9.status === 200 && has(first("Q-ECHO pr9 alias"), "PERSONA-PBETA"), "a persona under the default key should answer a run as main: " + pr9.status + " " + JSON.stringify(first("Q-ECHO pr9 alias")?.sentinels));
// ---- W1: the agent's persona's workflows are the candidates when none is configured.
reset((c) => { c.agents.helper.persona = "pagentwf"; });
await chat("admin", "w1", "Q-ECHO w1 agent workflow", "mindstone/helper");
check("W1", has(first("Q-ECHO w1 agent workflow"), "PERSONA-PSTEPTWO") && !has(first("Q-ECHO w1 agent workflow"), "PERSONA-PAGENTWF"), "the agent persona's workflow step should route the turn: " + JSON.stringify(first("Q-ECHO w1 agent workflow")?.sentinels));

// ---- D1: askable false hides an agent from every other agent's delegate enum.
reset((c) => { c.agents.helper.delegation = { askable: false }; });
await chat("admin", "d1a", "Q-ECHO d1 default");
await chat("admin", "d1b", "Q-ECHO d1 third", "mindstone/third");
check("D1", sameList(first("Q-ECHO d1 default")?.delegateEnum, ["third"]), "default's delegate enum should leave out helper: " + JSON.stringify(first("Q-ECHO d1 default")?.delegateEnum));
check("D1", sameList(first("Q-ECHO d1 third")?.delegateEnum, ["default"]), "third's delegate enum should leave out helper: " + JSON.stringify(first("Q-ECHO d1 third")?.delegateEnum));
await chat("admin", "d1c", delegateCall("helper", "C-ECHO d1 hidden"));
const d1Parent = asked(delegateCall("helper", "C-ECHO d1 hidden")).at(-1);
check("D1", (d1Parent?.toolMessages ?? []).some((m) => m.includes("is not an agent you can delegate to") || m.includes("must be equal to one of the allowed values")) && !first("C-ECHO d1 hidden"), "naming a hidden agent should be refused, and it should never be asked: " + JSON.stringify(d1Parent?.toolMessages));
// ---- D2: mayAsk narrows.
reset((c) => { c.agents.default.delegation = { mayAsk: ["third"] }; });
await chat("admin", "d2", "Q-ECHO d2 narrow");
check("D2", sameList(first("Q-ECHO d2 narrow")?.delegateEnum, ["third"]), "mayAsk [third] should leave only third: " + JSON.stringify(first("Q-ECHO d2 narrow")?.delegateEnum));
// ---- D3: the switches never widen routing.delegation.agents.
reset((c) => { c.routing.delegation = { agents: ["helper"] }; c.agents.default.delegation = { mayAsk: ["helper", "third"] }; });
await chat("admin", "d3", "Q-ECHO d3 widen");
check("D3", sameList(first("Q-ECHO d3 widen")?.delegateEnum, ["helper"]), "mayAsk should not add an agent routing.delegation.agents leaves out: " + JSON.stringify(first("Q-ECHO d3 widen")?.delegateEnum));
// ---- D4: the switches apply on a non-owner turn.
reset((c) => { c.routing.delegation = { nonOwner: true, agents: ["helper", "third"] }; c.agents.helper.delegation = { askable: false }; });
await chat("user", "d4", "Q-ECHO d4 user");
check("D4", sameList(first("Q-ECHO d4 user")?.delegateEnum, ["third"]), "a non-owner turn's enum should leave out a hidden agent: " + JSON.stringify(first("Q-ECHO d4 user")?.delegateEnum));
// ---- D5: a malformed mayAsk asks no one.
reset((c) => { c.agents.default.delegation = { mayAsk: "helper" }; });
await chat("admin", "d5", "Q-ECHO d5 malformed");
check("D5", Boolean(first("Q-ECHO d5 malformed")) && !first("Q-ECHO d5 malformed").tools.includes("delegate"), "a malformed mayAsk should leave no one to ask: " + JSON.stringify(first("Q-ECHO d5 malformed")?.delegateEnum));

// ---- S1: askSelf true offers self without the listing, and the child answers.
reset((c) => { c.agents.default.delegation = { askSelf: true }; });
await chat("admin", "s1a", "Q-ECHO s1 enum");
check("S1", first("Q-ECHO s1 enum")?.delegateEnum?.includes("default"), "askSelf true should offer default itself: " + JSON.stringify(first("Q-ECHO s1 enum")?.delegateEnum));
await chat("admin", "s1b", delegateCall("default", "C-ECHO s1 self"));
check("S1", (asked(delegateCall("default", "C-ECHO s1 self")).at(-1)?.toolMessages ?? []).some((m) => m.includes("CHILD-ANSWER-OK")), "self-delegation with askSelf true should answer");
// ---- S2: askSelf false removes a listed self.
reset((c) => { c.routing.delegation = { agents: ["default", "helper"] }; c.agents.default.delegation = { askSelf: false }; });
await chat("admin", "s2", "Q-ECHO s2 off");
check("S2", sameList(first("Q-ECHO s2 off")?.delegateEnum, ["helper"]), "askSelf false should remove the listed self: " + JSON.stringify(first("Q-ECHO s2 off")?.delegateEnum));
// ---- S3: unset keeps the listing rule.
reset();
await chat("admin", "s3a", "Q-ECHO s3 unlisted");
check("S3", sameList(first("Q-ECHO s3 unlisted")?.delegateEnum, ["helper", "third"]), "with askSelf unset and no listing, self should not be offered: " + JSON.stringify(first("Q-ECHO s3 unlisted")?.delegateEnum));
reset((c) => { c.routing.delegation = { agents: ["default", "helper"] }; });
await chat("admin", "s3b", "Q-ECHO s3 listed");
check("S3", sameList(first("Q-ECHO s3 listed")?.delegateEnum, ["default", "helper"]), "with askSelf unset and self listed, self should be offered: " + JSON.stringify(first("Q-ECHO s3 listed")?.delegateEnum));
// ---- S4: askable false doesn't remove the agent's own askSelf.
reset((c) => { c.agents.default.delegation = { askable: false, askSelf: true }; });
await chat("admin", "s4", "Q-ECHO s4 self");
check("S4", first("Q-ECHO s4 self")?.delegateEnum?.includes("default"), "askable false should not stop an agent asking itself: " + JSON.stringify(first("Q-ECHO s4 self")?.delegateEnum));
// ---- S5: a non-owner turn with askSelf true and nonOwner off gets no self.
await chat("user", "s5", "Q-ECHO s5 user");
check("S5", Boolean(first("Q-ECHO s5 user")) && !first("Q-ECHO s5 user").tools.includes("delegate"), "a non-owner turn with nonOwner off should get no delegate tool: " + JSON.stringify(first("Q-ECHO s5 user")?.delegateEnum));

// ---- C1, C3, C4, C5: A (persona pp) delegates to B (persona pq).
reset((c) => { c.agents.default.persona = "pp"; c.agents.helper.persona = "pq"; });
await chat("admin", "cx1", delegateCall("helper", `C-ECHO c1 ${QUESTION}`));
const c1Parent = first(delegateCall("helper", `C-ECHO c1 ${QUESTION}`));
const c1Child = first(`C-ECHO c1 ${QUESTION}`);
check("C1", has(c1Child, "PERSONA-PQ") && !has(c1Child, "PERSONA-PP"), "the child should answer with its own agent's persona pq: " + JSON.stringify(c1Child?.sentinels));
const c1Entry = assistantEntry("cx1", "helper", true);
check("C1", c1Entry?.metadata?.personaContext?.personaId === "pq" && c1Entry?.metadata?.personaContext?.reason === "agent:helper", "the child's reply metadata should name pq: " + JSON.stringify(c1Entry?.metadata?.personaContext?.personaId));
check("C3", has(c1Child, "The alpha-skill sentinel") && !has(c1Child, "The beta-skill sentinel"), "the child should keep only the skills its parent had (alpha): " + JSON.stringify(c1Child?.sentinels));
check("C4", has(c1Parent, "KBA-7301") && !has(c1Parent, "KBB-7302"), "control: the parent should recall kb-a only: " + JSON.stringify(c1Parent?.sentinels));
check("C4", has(c1Child, "KBA-7301") && !has(c1Child, "KBB-7302"), "the child should recall only knowledge bases its parent could (kb-a): " + JSON.stringify(c1Child?.sentinels));
check("C5", !has(c1Child, "QPRIV-7305"), "the child should not get its persona's private KB, which its parent couldn't reach: " + JSON.stringify(c1Child?.sentinels));
check("C6", Boolean(c1Child) && c1Child.tools.every((tool) => c1Parent.tools.includes(tool)) && !c1Child.tools.includes("delegate"), "an owner's child should have no tool its parent lacked: " + JSON.stringify({ parent: c1Parent?.tools, child: c1Child?.tools }));
// Controls: helper answering directly has both global KBs and its private one.
await chat("admin", "cx5direct", `Q-ECHO c5 ${QUESTION}`, "mindstone/helper");
const direct = first(`Q-ECHO c5 ${QUESTION}`);
check("C4", has(direct, "KBA-7301") && has(direct, "KBB-7302"), "control: pq's own turn recalls both global KBs: " + JSON.stringify(direct?.sentinels));
check("C5", has(direct, "QPRIV-7305"), "control: pq's own turn recalls its private KB: " + JSON.stringify(direct?.sentinels));
// The same persona on both sides: the parent reached pq's private KB, so the child may too.
reset((c) => { c.agents.default.persona = "pq"; c.agents.helper.persona = "pq"; });
await chat("admin", "cx5same", delegateCall("helper", `C-ECHO c5same ${QUESTION}`));
check("C5", has(first(`C-ECHO c5same ${QUESTION}`), "QPRIV-7305"), "a child on its parent's own persona keeps that persona's private KB: " + JSON.stringify(first(`C-ECHO c5same ${QUESTION}`)?.sentinels));
// ---- C2: a parent with every skill; the child has exactly its persona's skills.
reset((c) => { c.agents.default.persona = "pall"; c.agents.helper.persona = "pbeta"; });
await chat("admin", "cx2", delegateCall("helper", "C-ECHO c2 skills"));
const c2Parent = first(delegateCall("helper", "C-ECHO c2 skills"));
const c2Child = first("C-ECHO c2 skills");
check("C2", ALL_SKILLS.every((s) => has(c2Parent, s)), "control: the parent (pall) should have every skill: " + JSON.stringify(c2Parent?.sentinels));
check("C2", has(c2Child, "PERSONA-PBETA") && has(c2Child, "The beta-skill sentinel") && !has(c2Child, "The alpha-skill sentinel") && !has(c2Child, "The gamma-skill sentinel"), "the child should have exactly its persona's skill (beta): " + JSON.stringify(c2Child?.sentinels));
const c2Entry = assistantEntry("cx2", "helper", true);
check("C2", c2Entry?.metadata?.personaComponents?.personaId === "pbeta" && sameList(c2Entry?.metadata?.personaComponents?.skills, ["beta-skill"]), "the child's reply metadata should name pbeta and its skills: " + JSON.stringify(c2Entry?.metadata?.personaComponents));
// ---- C6: a non-owner parent's child keeps the non-owner audience, even on its own persona.
reset((c) => { c.agents.default.persona = "pp"; c.agents.helper.persona = "pq"; c.routing.delegation = { nonOwner: true, agents: ["helper"] }; });
await chat("user", "cx6", delegateCall("helper", `C-ECHO c6 ${QUESTION}`));
const c6Parent = first(delegateCall("helper", `C-ECHO c6 ${QUESTION}`));
const c6Child = first(`C-ECHO c6 ${QUESTION}`);
check("C6", Boolean(c6Parent) && Boolean(c6Child) && has(c6Child, "PERSONA-PQ"), "control: the non-owner's child should run as pq: " + JSON.stringify(c6Child?.sentinels));
check("C6", Boolean(c6Child) && c6Child.tools.every((tool) => c6Parent.tools.includes(tool)) && !c6Child.tools.includes("read"), "a non-owner's child should have no tool its parent lacked: " + JSON.stringify({ parent: c6Parent?.tools, child: c6Child?.tools }));
check("C6", Boolean(c6Child) && !has(c6Child, "KBA-7301") && !has(c6Child, "KBB-7302") && !has(c6Child, "QPRIV-7305"), "a non-owner's child should recall nothing, as its parent can't: " + JSON.stringify(c6Child?.sentinels));
check("C6", transcripts().some((e) => e.role === "assistant" && e.agentId === "helper" && e.sessionKey?.includes(":mindstone-delegate:") && e.sessionKey.split(":").includes("cx6") && e.sessionKey.includes("non-owner%3A")), "the non-owner's child session should sit inside the non-owner's key");
// ---- C7: an agent with no persona of its own answers with its parent's persona and components.
reset((c) => { c.agents.default.persona = "pp"; });
await chat("admin", "cx7", delegateCall("helper", `C-ECHO c7 ${QUESTION}`));
const c7Child = first(`C-ECHO c7 ${QUESTION}`);
check("C7", has(c7Child, "PERSONA-PP") && has(c7Child, "The alpha-skill sentinel") && !has(c7Child, "The beta-skill sentinel") && has(c7Child, "KBA-7301") && !has(c7Child, "KBB-7302"), "a child of an agent with no persona should answer as its parent's persona, with its parent's components: " + JSON.stringify(c7Child?.sentinels));
const c7Entry = assistantEntry("cx7", "helper", true);
check("C7", c7Entry?.metadata?.personaContext?.personaId === "pp" && c7Entry?.metadata?.personaContext?.reason === "forced:request", "the inheriting child's metadata should name pp as before: " + JSON.stringify(c7Entry?.metadata?.personaContext?.reason));
// ---- C8: a parent whose persona failed to load gives a child on its own persona nothing.
reset((c) => { c.agents.default.persona = "no-such-persona"; c.agents.helper.persona = "pq"; });
await chat("admin", "cx8", delegateCall("helper", `C-ECHO c8 ${QUESTION}`));
const c8Child = first(`C-ECHO c8 ${QUESTION}`);
check("C8", Boolean(c8Child) && has(c8Child, "PERSONA-PQ") && ALL_SKILLS.every((s) => !has(c8Child, s)) && !has(c8Child, "KBA-7301") && !has(c8Child, "KBB-7302") && !has(c8Child, "QPRIV-7305"), "a child of a parent with no skills or KBs should get none: " + JSON.stringify(c8Child?.sentinels));

// ---- C9: a parent turn narrowed by a workflow step's KB list narrows the child on its own persona too.
reset((c) => { c.workflows = { active: "wf-kb" }; c.agents.helper.persona = "pq"; });
await chat("admin", "cx9", delegateCall("helper", `C-ECHO c9 ${QUESTION}`));
const c9Parent = first(delegateCall("helper", `C-ECHO c9 ${QUESTION}`));
const c9Child = first(`C-ECHO c9 ${QUESTION}`);
check("C9", has(c9Parent, "PERSONA-PALL") && has(c9Parent, "KBA-7301") && !has(c9Parent, "KBB-7302"), "control: the workflow step should answer the parent as pall with kb-a only: " + JSON.stringify(c9Parent?.sentinels));
check("C9", has(c9Child, "PERSONA-PQ") && has(c9Child, "KBA-7301") && !has(c9Child, "KBB-7302"), "the child should keep the parent's step KB list (kb-a only): " + JSON.stringify(c9Child?.sentinels));
// ---- C10: a parent that searched another persona's private KBs gives the child none of its own persona's.
reset((c) => { c.agents.default.persona = "pp2"; c.agents.helper.persona = "pq"; });
await chat("admin", "cx10", delegateCall("helper", `C-ECHO c10 ${QUESTION}`));
const c10Parent = first(delegateCall("helper", `C-ECHO c10 ${QUESTION}`));
const c10Child = first(`C-ECHO c10 ${QUESTION}`);
check("C10", has(c10Parent, "P2PRIV-7306"), "control: the parent (pp2) should recall its own private KB: " + JSON.stringify(c10Parent?.sentinels));
check("C10", Boolean(c10Child) && has(c10Child, "PERSONA-PQ") && !has(c10Child, "QPRIV-7305") && !has(c10Child, "P2PRIV-7306"), "the child should get neither persona's private KB: " + JSON.stringify(c10Child?.sentinels));
// ---- C11: a child persona with no lists of its own is capped by the parent's lists.
reset((c) => { c.agents.default.persona = "pp"; c.agents.helper.persona = "pall"; });
await chat("admin", "cx11", delegateCall("helper", `C-ECHO c11 ${QUESTION}`));
const c11Child = first(`C-ECHO c11 ${QUESTION}`);
check("C11", has(c11Child, "PERSONA-PALL") && has(c11Child, "The alpha-skill sentinel") && !has(c11Child, "The beta-skill sentinel") && !has(c11Child, "The gamma-skill sentinel") && has(c11Child, "KBA-7301") && !has(c11Child, "KBB-7302"), "a child persona with no lists should get only the parent's (alpha, kb-a): " + JSON.stringify(c11Child?.sentinels));

// ---- G1: an id an agent names counts as in use (#105): a persona can't be created under it.
reset((c) => { c.agents.helper.persona = "ghost"; c.personas = { active: "ghost-active" }; });
const createPersona = async (id) => {
  const res = await fetch(`${process.env.BASE}/admin/personas`, {
    method: "POST",
    headers: { ...auth, "content-type": "application/json", "x-mindstone-admin-token": process.env.AG3_ADMIN_TOKEN, "x-mindstone-user-role": "admin", "x-mindstone-user-id": "smoke-admin" },
    body: JSON.stringify({ id, name: id, personaMarkdown: "# x\n\nA persona." }),
  });
  return { status: res.status, body: await res.json().catch(() => ({})) };
};
let created = await createPersona("ghost-active");
check("G1", created.status === 409 && JSON.stringify(created.body).includes("persona_referenced"), "control: an id personas.active names is refused: " + created.status + " " + JSON.stringify(created.body).slice(0, 200));
created = await createPersona("ghost");
check("G1", created.status === 409 && JSON.stringify(created.body).includes("persona_referenced"), "an id an agent's persona names should be refused like personas.active's: " + created.status + " " + JSON.stringify(created.body).slice(0, 200));
check("G1", !fs.existsSync(`${root}/mindstone/personas/ghost`), "no persona folder should be made under the agent's id");

// ---- V1-V3: validateMindStoneConfig.
const { validateMindStoneConfig, getMindStoneDoctorReport } = await import(`${process.cwd()}/packages/mindstone-core/dist/index.js`);
const withAgents = (change) => { const c = structuredClone(original); change(c); return c; };
const issuesOf = (config, before) => validateMindStoneConfig(config, before === undefined ? {} : { before });
check("V1", issuesOf(withAgents((c) => { c.agents.helper.persona = "../pq"; })).some((i) => i.startsWith("agents.helper.persona")), "a persona that isn't one folder name should be refused");
check("V1", issuesOf(withAgents((c) => { c.agents.helper.persona = 5; })).some((i) => i.startsWith("agents.helper.persona")), "a persona that isn't a string should be refused");
check("V1", issuesOf(withAgents((c) => { c.agents.helper.persona = "   "; })).some((i) => i.startsWith("agents.helper.persona is only spaces")), "a persona of spaces only should be refused");
check("V1", issuesOf(withAgents((c) => { c.agents.helper.persona = ""; c.agents.third.persona = null; })).length === 0, "control: an empty string and null both mean no persona");
check("V1", issuesOf(withAgents((c) => { c.agents.helper.persona = null; c.agents.default.persona = "pq"; })).length === 0, "control: null and a persona id are valid: " + JSON.stringify(issuesOf(withAgents((c) => { c.agents.helper.persona = null; c.agents.default.persona = "pq"; }))));
check("V2", issuesOf(withAgents((c) => { c.agents.default.delegation = { mayAsk: ["helper", "nobody"] }; })).some((i) => i.includes("mayAsk names an agent that isn't configured") && i.includes("nobody")), "mayAsk naming an unknown agent should be refused");
check("V2", issuesOf(withAgents((c) => { c.agents.default.delegation = { mayAsk: ["helper", "default"] }; })).length === 0, "control: mayAsk naming configured agents is valid");
const stale = withAgents((c) => { c.agents.default.delegation = { mayAsk: ["gone"] }; });
check("V2", issuesOf(withAgents((c) => { c.agents.default.delegation = { mayAsk: ["gone"] }; c.agents.helper.description = "changed"; }), stale).length === 0, "an unchanged stale mayAsk should not block an unrelated save");
for (const [label, delegation] of [["askable", { askable: "no" }], ["askSelf", { askSelf: 1 }], ["mayAsk", { mayAsk: "some" }], ["not an object", true], ["unknown key", { askable: true, other: 1 }]]) {
  check("V3", issuesOf(withAgents((c) => { c.agents.helper.delegation = delegation; })).some((i) => i.startsWith("agents.helper.delegation")), `a wrong type (${label}) should be refused`);
}
check("V3", issuesOf(withAgents((c) => { c.agents.helper.delegation = { askable: false, askSelf: true, mayAsk: "all" }; })).length === 0, "control: well-typed switches are valid");

// ---- V4, A1-A3: the admin API.
reset();
let r = await adminPatch("agents", { helper: { persona: "no-such-persona" } });
check("V4", r.status === 422 && JSON.stringify(r.body).includes("agents.helper.persona"), "an unknown persona should be refused with 422 naming the field: " + r.status + " " + JSON.stringify(r.body).slice(0, 300));
r = await adminPatch("agents", { helper: { persona: "pq" } });
check("A1", r.status === 200 && readConfig().agents.helper.persona === "pq", "setting an agent's persona should not need advanced settings: " + r.status + " " + JSON.stringify(r.body).slice(0, 300));
r = await adminPatch("agents", { helper: { persona: null } });
check("A1", r.status === 200, "clearing an agent's persona should not need advanced settings: " + r.status);
r = await adminPatch("agents", { helper: { delegation: { askable: false, mayAsk: ["third"], askSelf: true } } });
check("A2", r.status === 200 && readConfig().agents.helper.delegation?.askSelf === true, "the delegation switches should not need advanced settings: " + r.status + " " + JSON.stringify(r.body).slice(0, 300));
r = await adminPatch("agents", { helper: { delegation: { mayAsk: ["nobody"] } } });
check("V4", r.status === 422, "mayAsk naming an unknown agent should be refused by the admin API: " + r.status);
// ---- V5: the id must be the persona folder's own name, letter case included (macOS and Linux agree).
const { personaFolderCaseMismatch } = await import(`${process.cwd()}/packages/mindstone-core/dist/index.js`);
const personasDir = `${root}/mindstone/personas`;
check("V5", typeof personaFolderCaseMismatch === "function" && personaFolderCaseMismatch(personasDir, "PQ") === "pq" && personaFolderCaseMismatch(personasDir, "pq") === undefined && personaFolderCaseMismatch(personasDir, "nope") === undefined, "the case check should name the folder for PQ and nothing for pq or a missing id");
// Names that fold to the id beyond ASCII letter case (APFS folds a long s to s, and the Kelvin sign to K):
// compared by Unicode compatibility form, so every file system gives the same answer.
const foldDir = `${root}/case-fold-probe`;
for (const name of ["pq", "\u017fhadow", "\u212aelvin"]) { fs.mkdirSync(`${foldDir}/${name}`, { recursive: true }); fs.writeFileSync(`${foldDir}/${name}/PERSONA.md`, "# x\n"); }
check("V5", typeof personaFolderCaseMismatch === "function" && personaFolderCaseMismatch(foldDir, "shadow") === "\u017fhadow" && personaFolderCaseMismatch(foldDir, "kelvin") === "\u212aelvin" && personaFolderCaseMismatch(foldDir, "PQ") === "pq", "folders that fold to the id beyond letter case should be named: " + (typeof personaFolderCaseMismatch === "function" ? JSON.stringify([personaFolderCaseMismatch(foldDir, "shadow"), personaFolderCaseMismatch(foldDir, "kelvin")]) : "no helper"));
fs.rmSync(foldDir, { recursive: true, force: true });
r = await adminPatch("agents", { helper: { persona: "PQ" } });
check("V5", r.status === 422 && JSON.stringify(r.body).includes("agents.helper.persona"), "a letter-case variant of a persona id should be refused: " + r.status + " " + JSON.stringify(r.body).slice(0, 200));
r = await adminPatch("agents", { helper: { persona: "" } });
check("V5", r.status === 200, "control: clearing with an empty string is free: " + r.status + " " + JSON.stringify(r.body).slice(0, 200));
r = await adminPatch("agents", { helper: { somethingNew: true } });
check("A3", r.status === 403, "another agents key should still need advanced settings: " + r.status + " " + JSON.stringify(r.body).slice(0, 200));
r = await adminPatch("agents", { helper: { delegation: { askable: true, unknownSwitch: true } } });
check("A3", r.status === 403 || r.status === 422, "an unknown delegation key should not be free: " + r.status);

// ---- R1-R2: doctor lines, only when set.
reset();
const doctor = () => getMindStoneDoctorReport({ env: process.env }).checks;
check("R1", !doctor().some((c) => c.id === "agents.persona" || c.id === "agents.delegation"), "with nothing set, the doctor should have no agents.persona or agents.delegation line");
reset((c) => { c.agents.helper.persona = "no-such-persona"; c.agents.third.persona = "pq"; });
let line = doctor().find((c) => c.id === "agents.persona");
check("R1", line?.severity === "warn" && line.detail?.includes("agents.helper.persona") && !line.detail.includes("agents.third"), "the doctor should warn about helper's persona only: " + JSON.stringify(line));
reset((c) => { c.agents.helper.persona = "   "; });
line = doctor().find((c) => c.id === "agents.persona");
check("R1", line?.severity === "warn" && line.detail?.includes("agents.helper.persona is only spaces"), "the doctor should report a persona of spaces only: " + JSON.stringify(line));
reset((c) => { c.agents.helper.persona = "PQ"; });
line = doctor().find((c) => c.id === "agents.persona");
// On a file system that folds letter case (macOS), "PQ" loads the folder "pq"; elsewhere it doesn't load at all.
const caseFolds = fs.existsSync(`${root}/mindstone/personas/PQ/PERSONA.md`);
check("R1", line?.severity === "warn" && line.detail?.includes("agents.helper.persona") && line.detail.includes(caseFolds ? "differs in letter case" : "doesn't load"), "the doctor should report a letter-case variant: " + JSON.stringify(line));
reset((c) => { c.agents.helper.delegation = { mayAsk: ["nobody"] }; });
line = doctor().find((c) => c.id === "agents.delegation");
check("R2", line?.severity === "warn" && line.detail?.includes("nobody"), "the doctor should warn about a mayAsk naming no agent: " + JSON.stringify(line));
reset((c) => { c.agents.helper.delegation = { askable: false }; });
line = doctor().find((c) => c.id === "agents.delegation");
check("R2", line?.severity === "pass", "control: valid switches pass: " + JSON.stringify(line));

reset();
console.log(`passed: ${passed.filter((id) => !failed.includes(id)).join(" ")}`);
if (failed.length) { console.error(`failed: ${[...new Set(failed)].join(" ")}`); process.exit(1); }
console.log("agent persona and delegation checks passed");
JS
if [[ -n "${AG3_FINGERPRINT_OUT:-}" ]]; then echo "PASS: fingerprint written to ${AG3_FINGERPRINT_OUT}"; exit 0; fi
echo "PASS: each agent answers with its own persona in the ruled order; askable, mayAsk and askSelf shape the delegate tool; a delegated child answers with its own persona, capped at its parent's skills, knowledge bases, tools and audience; validation, the admin API and the doctor check the new fields"
