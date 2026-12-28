#!/usr/bin/env bash
set -euo pipefail

# Users' agents at turn time (#391, second slice, part a). Non-live: a local model stub, no model is ever called.
#   UA1 the agent index: version 1 still read (no model, Ranked Recall on), version 2 read, bad entries left out
#   UA2 the owner check: turnAgentStore for the install, an Admin, the owner and another User; agentIdFromModel never
#       turns an exact "ua-" model into "default", with Users' agents on or off (#555: off, it is refused, and a
#       configured ua- agent id keeps working); any other spelling is "default" for a User, like an unknown id
#   UA3 session keys: user:<user>:<agent>:<conversation>; the "user:" prefix kept; per-store state keys; the
#       session-key readers (owner, conversation label)
#   UA4 what a User agent's turn may use (capabilitiesForTurn and every tool gate)
#   UA5 approvals: a User agent's proposal is seen and decided by its owner only
#   UA6 KB recall: a User agent reads only its own Documents knowledge base (#530)
#   UA7 identity files: IDENTITY.md and USER.md read from the agent's folder, never through a link
#   UA8 runs: an abort, by session or by run id, never reaches another store's run
#   UA9 briefs: someone who owns a User agent gets briefs at the top level (their conversation's store is unknown)
#   GU1 two Users, three agents for one of them, and the Admin: Ranked Recall finds a fact in the agent that was told it
#       and nowhere else; a fact stays in its own store; the default store is unchanged by User turns; Ranked Recall
#       off is off
#   GU2 refusals: another User, an Admin and the install naming a User agent, on every entry point, get the same 404
#       as an unknown id, with nothing stored; an agent folder holding a link is refused; an Admin's signed
#       metadata.agentId is dropped (#394), so the turn is the Admin's own and doesn't reach a User agent's store; a User's model that spells a
#       User agent another way gets "That agent isn't available to you." (#779) on both routes, with nothing stored
#   GU3 session keys on disk; a "user:" session key named by anyone is refused (an Admin's signed metadata.sessionKey
#       is dropped, #394, so its turn stays in its own session)
#   GU4 a User agent turn's tools, identity, persona and install documents (and the Admin turn's, as the control)
#   GU5 the model fixed at creation: the stub sees the agent's model; a request naming another gets the readable answer
#   GU6 approvals: a User agent's proposal is not listed, shown or decidable on the Admin routes
#   GU7 /v1/models lists each caller's own agents, by name, and nobody else's
#   GU8 the gateway log (/admin/logs, T13) holds no message text from User turns
#   GU9 an agent with no model to run on (a version 1 record, no routing.defaultModel) is refused readably, never run
#   GU10 the turn gives a User agent's turn empty skill and KB lists: called directly with tools allowed, no installed skill
#        reaches its prompt (the Admin's turn, called the same way, is offered it)
#   GU11 the turn checks a User agent's model itself: called directly, a model Pi doesn't know is answered readably and
#        no model is asked
#   GU12 data classification still decides a User agent's turn: a card number routes it to the policy's cleared model,
#        a plain turn runs on the agent's own, and the record keeps its model
#   GU13 an unconfigured install (#561) with Users' agents on: the owner gets the User setup line and no model is asked;
#        another User naming the agent gets the unknown-id 404, and so does the turn called directly for anyone but the
#        owner (not "not set up"); an agent with no model, or one the install lacks, gets the setup line, not a model 409,
#        called directly and over HTTP (the entry points' model check is skipped there too)
#       on Pi's default
#   GU14 a User agent's own alias (mindstone/<ua-id>) with no routing.defaultModel still runs on the agent's model: the
#        alias resolves to itself there, and it isn't refused as a model no provider has (#638)
#   Binds gateway port base+120 (serialize per smoke protocol); starts a local model stub on a free port.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-user-agents.XXXXXX")"
LOG_DIR="${TEMP_RUNTIME}/logs"
UNIT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-user-agents-units.XXXXXX")"
mkdir -p "${LOG_DIR}"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 120))"
# Without MINDSTONE_SMOKE_PORT_BASE, refuse to start when something already listens on the default gateway port:
# another smoke on the same default would take this one's requests, or this one would take its.
if [[ -z "${MINDSTONE_SMOKE_PORT_BASE:-}" ]] && (exec 3<>"/dev/tcp/127.0.0.1/${GATEWAY_PORT}") 2>/dev/null; then
  echo "FAIL: port ${GATEWAY_PORT} is already in use; set MINDSTONE_SMOKE_PORT_BASE to a free range" >&2
  exit 1
fi
BASE="http://127.0.0.1:${GATEWAY_PORT}"

cleanup() {
  for pid in ${gateway_pid:-} ${stub_pid:-}; do kill "${pid}" >/dev/null 2>&1 || true; wait "${pid}" >/dev/null 2>&1 || true; done
  rm -rf "${TEMP_RUNTIME}" "${UNIT_DIR}"
}
trap cleanup EXIT

fail() { echo "FAIL $1: $2" >&2; exit 1; }
# SMOKE_CONTINUE=1 (base-vs-new runs): a failed phase is counted and the run goes on; it still exits 1 at the end, with
# the number of failed groups (each gateway-phase group counts, from the count gateway.mjs leaves).
continue_failed=0
continue_fail() { echo "$1" >&2; continue_failed=$((continue_failed + ${2:-1})); }

RAND="$(node -e 'console.log(require("node:crypto").randomBytes(12).toString("hex"))')"
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export UA_GATEWAY_TOKEN="user-agents-gateway-${RAND}"
export UA_ADMIN_TOKEN="user-agents-admin-${RAND}"

cd "${PROJECT_ROOT}"
echo "== User agents smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >"${LOG_DIR}/init.log"
DATA="${TEMP_RUNTIME}/mindstone"
CONFIG="${DATA}/config.json"
export DATA CONFIG UNIT_DIR PROJECT_ROOT BASE

# --- UA1 to UA9: units, against the sources ---
cat >"${UNIT_DIR}/units.mts" <<'TS'
import { mkdirSync, readFileSync, symlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
const core = await import(process.env.PROJECT_ROOT + "/packages/mindstone-core/src/index.ts");
const gw = await import(process.env.PROJECT_ROOT + "/packages/mindstone-gateway/src/index.ts");
const ua = await import(process.env.PROJECT_ROOT + "/packages/mindstone-gateway/src/user-agents.ts");
const memTools = await import(process.env.PROJECT_ROOT + "/packages/mindstone-gateway/src/memory-tools.ts");
const web = await import(process.env.PROJECT_ROOT + "/packages/mindstone-gateway/src/web-tools.ts");
const todo = await import(process.env.PROJECT_ROOT + "/packages/mindstone-gateway/src/todo-tool.ts");
const learning = await import(process.env.PROJECT_ROOT + "/packages/mindstone-gateway/src/memory-learning.ts");
const recallCheck = await import(process.env.PROJECT_ROOT + "/packages/mindstone-gateway/src/recall-check.ts");
const F = (group: string, what: string) => { console.error(`FAIL ${group}: ${what}`); process.exit(1); };

const base = process.env.UNIT_DIR + "/u";
process.env.MINDSTONE_AGENT_ROOT = base + "/root";
process.env.MINDSTONE_AGENT_RUNTIME_DIR = base + "/rt";
const rt = core.runtimePathsFromEnv();
const D = rt.dataDir;
mkdirSync(join(D, "agents"), { recursive: true });
const writeIndex = (index: unknown) => writeFileSync(join(D, "agents", "index.json"), JSON.stringify(index));
const v2 = (id: string, ownerKey: string, extra: Record<string, unknown> = {}) => ({ id, ownerKey, name: `Agent ${id}`, description: "", model: "stub/chat", rankedRecall: true, enabledPersonas: [], skills: [], sandbox: null, createdAt: "2026-12-11T00:00:00Z", updatedAt: "2026-12-11T00:00:00Z", ...extra });

// UA1: the index, versions 1 and 2.
writeIndex({ version: 1, agents: [{ id: "ua-old1", ownerKey: "console:one", name: "Old", createdAt: "t" }] });
{
  const index = core.readUserAgentIndex(D);
  const old = index.agents[0];
  if (index.agents.length !== 1 || old?.model !== null || old?.rankedRecall !== true || old?.description !== "") F("UA1", `a version 1 entry: ${JSON.stringify(index)}`);
}
writeIndex({ version: 2, agents: [
  v2("ua-new1", "console:one", { model: "stub/other", rankedRecall: false, description: "Notes" }),
  v2("ua-nomodel", "console:one", { model: undefined }),
  v2("ua-badrr", "console:one", { rankedRecall: "yes" }),
  v2("ua-badmodel", "console:one", { model: "no slash" }),
] });
{
  const index = core.readUserAgentIndex(D);
  const one = index.agents.find((a: { id: string }) => a.id === "ua-new1");
  if (!one || one.model !== "stub/other" || one.rankedRecall !== false || one.description !== "Notes") F("UA1", `a version 2 entry: ${JSON.stringify(index.agents)}`);
  if (index.agents.length !== 1 || index.problems.length !== 3) F("UA1", `version 2 entries with no model, a bad rankedRecall or a bad model were not left out: ${JSON.stringify(index)}`);
}
writeIndex({ version: 3, agents: [v2("ua-v3", "console:one")] });
if (core.readUserAgentIndex(D).agents.length !== 0) F("UA1", "a version 3 index was read");
console.log("UA1 ok");

// UA2: the owner check.
writeIndex({ version: 2, agents: [v2("ua-a1", "console:one"), v2("ua-b1", "console:two")] });
const on = { multiUser: { enabled: true }, agents: { default: {}, helper: {} } };
const off = { agents: { default: {}, helper: {} } };
const INSTALL = ua.INSTALL_CALLER;
const ONE = ua.turnCallerOf({ userId: "one", userRole: "user" }, true);
const TWO = ua.turnCallerOf({ userId: "two", userRole: "user" }, true);
const ADMIN = ua.turnCallerOf({ userId: "boss", userRole: "admin" }, true);
const ADMIN_ONE = ua.turnCallerOf({ userId: "one", userRole: "ADMIN" }, true);
if (ONE.role !== "user" || ONE.ownerKey !== "console:one" || ONE.userKey !== "one") F("UA2", `the caller of a User: ${JSON.stringify(ONE)}`);
if (ADMIN.role !== "admin" || ua.turnCallerOf({}, false).role !== "install" || ua.turnCallerOf({ userId: "x" }, true).role !== "user") F("UA2", "callers by role header");
const store = (id: string, config: unknown, caller: unknown) => gw.turnAgentStore(id, config, caller);
for (const [label, caller] of [["the install", INSTALL], ["another User", TWO], ["an Admin", ADMIN], ["a User with no user id", ua.turnCallerOf({ userRole: "user" }, true)]] as const) {
  const got = store("ua-a1", on, caller);
  if (got.ok) F("UA2", `${label} got User 1's agent`);
  if (got.error?.name !== "AgentPathsError" || got.error?.code !== "not_allowed") F("UA2", `${label}: the refusal is ${got.error?.name} ${got.error?.code}`);
}
for (const caller of [ONE, ADMIN_ONE]) {
  const got = store("ua-a1", on, caller);
  if (!got.ok || got.paths.store !== "user" || got.record?.ownerKey !== "console:one") F("UA2", `its owner (${caller.role}) has no store of its own`);
}
if (store("ua-zzz9", on, ONE).ok || store("ua-a1", off, ONE).ok) F("UA2", "an unlisted agent, or one with Users' agents off, got a store");
// A user id in another case is another owner (owner keys keep case).
if (store("ua-a1", on, ua.turnCallerOf({ userId: "ONE", userRole: "user" }, true)).ok) F("UA2", "an owner key in another case owns the agent");
for (const id of ["default", "helper", "someone"]) if (store(id, on, INSTALL).paths?.store !== "default") F("UA2", `${id} is not the default store`);
if (gw.agentIdFromModel(on, "mindstone/ua-a1", undefined, "non_owner") !== "ua-a1") F("UA2", "a User agent model fell back to default with Users' agents on");
// Exact identity (#555): only "mindstone/ua-" written exactly names a User agent; any other spelling resolves to the
// default agent here, and the turn id rule in consoleTurnCaller refuses it for a User (#779) as it does for the service
// token and Admins. It doesn't name a User agent's store.
if (gw.agentIdFromModel(on, "mindstone/UA-a1", undefined, "non_owner") !== "default") F("UA2", "the prefix in another case did not fall back to default for a User with Users' agents on");
// With Users' agents off (#555): a ua- model is refused, never answered by the default agent; a configured agent
// whose id takes the prefix keeps working while off.
{
  const offId = gw.agentIdFromModel(off, "mindstone/ua-a1", undefined, "non_owner");
  if (offId === "default" || store(offId, off, ONE).ok) F("UA2", `with Users' agents off a ua- model ran as ${offId}`);
  if (gw.agentIdFromModel({ ...off, agents: { ...(off.agents ?? {}), "ua-a1": { id: "ua-a1" } } }, "mindstone/ua-a1", undefined, "owner") !== "ua-a1") F("UA2", "with Users' agents off a configured ua- agent stopped working");
}
// A model that looks like a User agent but isn't written exactly resolves to the default agent here (#555); the turn is
// refused in consoleTurnCaller (#779, GU2).
for (const model of ["MindStone/ua-a1", "mindstone/ua-a1 ", " mindstone/ua-a1", "ua-a1", "UA-a1", "mindstone/ ua-a1", "mindstone//ua-a1", "\u200bmindstone/ua-a1", "\uff4dindstone/ua-a1", "mindstone/\uff55\uff41-a1", "mindstone/ua\u0000-a1"]) {
  const id = gw.agentIdFromModel(on, model, undefined, "non_owner");
  if (id !== "default") F("UA2", `a model written ${JSON.stringify(model)} ran as ${id}, not the default agent`);
  const offId = gw.agentIdFromModel(off, model, undefined, "non_owner");
  if (offId !== "default") F("UA2", `with Users' agents off ${JSON.stringify(model)} ran as ${offId}, not the default agent`);
}
// Other strings that are not a ua- id keep the existing fallback to the default agent (the hyphen only).
for (const model of ["mindstone/ua_a1", "mindstone/ua\u2010a1", "mindstone/helper-ua-a1"]) {
  if (gw.agentIdFromModel(on, model, undefined, "non_owner") !== "default") F("UA2", `${JSON.stringify(model)} no longer falls back to the default agent`);
  if (gw.agentIdFromModel(off, model, undefined, "non_owner") !== "default") F("UA2", `with Users' agents off ${JSON.stringify(model)} no longer falls back to the default agent`);
}
console.log("UA2 ok");

// UA3: session keys and per-store state keys.
if (ua.userAgentSessionKey(ONE, "ua-a1", "conv 1") !== "user:one:ua-a1:conv%201") F("UA3", `the key: ${ua.userAgentSessionKey(ONE, "ua-a1", "conv 1")}`);
if (ua.userAgentSessionKey(ONE, "ua-a1", undefined) !== "user:one:ua-a1:%no-conversation") F("UA3", "the key with no conversation");
if (ua.userAgentSessionKey(ONE, "ua-a1", "no-conversation") === ua.userAgentSessionKey(ONE, "ua-a1", undefined) || ua.userAgentSessionKey(ONE, "ua-a1", "%no-conversation") === ua.userAgentSessionKey(ONE, "ua-a1", undefined)) F("UA3", "a conversation id shares the no-conversation session");
if (ua.userAgentSessionKey(ONE, "ua-a1", "c") === ua.userAgentSessionKey(ONE, "ua-a2", "c")) F("UA3", "two agents of one User share a key in one conversation");
if (!ua.reservedSessionKey(on, "user:one:ua-a1:c") || !ua.reservedSessionKey(on, " USER:x") || ua.reservedSessionKey(on, "agent:default:main") || ua.reservedSessionKey(off, "user:x")) F("UA3", "the user: prefix");
for (const lookalike of ["\uff55\uff53\uff45\uff52\uff1ax", "\u200buser:x", "us\u200ber:x", "user\u0000:x", "user :x"]) {
  if (!ua.reservedSessionKey(on, lookalike)) F("UA3", `a look-alike user: prefix passed: ${JSON.stringify(lookalike)}`);
}
const userPaths = store("ua-a1", on, ONE).paths;
const otherPaths = store("ua-b1", on, TWO).paths;
if (ua.storeSessionKey(userPaths, "k") === ua.storeSessionKey(otherPaths, "k") || ua.storeSessionKey(userPaths, "k") === ua.storeSessionKey(core.defaultAgentPaths(), "k")) F("UA3", "two stores share a per-session state key");
// A key spelled to look like another store's never shares its state (the default store is prefixed too).
if (ua.storeSessionKey(core.defaultAgentPaths(), "ua-a1\u0000k") === ua.storeSessionKey(userPaths, "k")) F("UA3", "two stores share a per-session state key (a spelled-out key)");
// The session-key readers are unchanged (with Users' agents off too): a user: key reads as its store's own owner.
if (core.memoryOwnerKeyOfSession("user:one:ua-a1:c") !== "install-owner" || core.memoryConversationLabel("user:one:ua-a1:c") !== "user:one:ua-a1:c") F("UA3", "the session-key readers changed");
console.log("UA3 ok");

// UA4: what a User agent turn may use.
const caps = ua.capabilitiesForTurn(on, userPaths, { rankedRecall: true });
// Its knowledge base grants (#530): its own Documents, no install knowledge base and no persona's private one.
if (!caps || caps.web !== false || caps.delegate !== false || caps.rankedRecall !== true || JSON.stringify(caps.knowledgebases) !== JSON.stringify({ documents: true, available: [], personaKnowledgebases: [] }) || Object.keys(caps).length !== 4) F("UA4", `capabilities: ${JSON.stringify(caps)}`);
const comps = ua.userAgentTurnComponents();
if (!Array.isArray(comps.skills) || comps.skills.length || !Array.isArray(comps.globalKnowledgebases) || comps.globalKnowledgebases.length || !Array.isArray(comps.stepKnowledgebases) || comps.stepKnowledgebases.length) F("UA4", `a User agent turn components are not empty lists: ${JSON.stringify(comps)}`);
// Each turn gets its own lists: what one turn adds to them never reaches the next.
comps.skills.push("ADDED-SKILL"); comps.globalKnowledgebases.push("ADDED-KB"); comps.stepKnowledgebases.push("ADDED-KB");
const nextComps = ua.userAgentTurnComponents();
if (nextComps.skills.length || nextComps.globalKnowledgebases.length || nextComps.stepKnowledgebases.length) F("UA4", `one turn's lists reach the next: ${JSON.stringify(nextComps)}`);
if (ua.capabilitiesForTurn(on, userPaths, { rankedRecall: false })?.rankedRecall !== false) F("UA4", "Ranked Recall is not the record's");
if (ua.capabilitiesForTurn(on, core.defaultAgentPaths(), undefined) !== undefined) F("UA4", "the default store has capabilities");
const piConfig = { ...on, routing: { mode: "pi-session", pi: { gatewayBuiltinTools: ["bash"] } }, sandbox: { enabled: true } };
const userOptions = gw.piSessionRunnerOptions(piConfig, "agent_owner", false, { paths: userPaths });
if (userOptions.extensionFactories?.length || userOptions.sandbox || (userOptions.builtinTools ?? []).length || userOptions.ownerTurn !== false) F("UA4", `a User agent turn runner: MCP ${userOptions.extensionFactories?.length ?? 0}, sandbox ${Boolean(userOptions.sandbox)}, built-ins ${JSON.stringify(userOptions.builtinTools)}, ownerTurn ${userOptions.ownerTurn}`);
const ownerOptions = gw.piSessionRunnerOptions({ ...piConfig, sandbox: undefined }, "owner", true, { paths: core.defaultAgentPaths() });
if (!ownerOptions.extensionFactories?.length || !(ownerOptions.builtinTools ?? []).length) F("UA4", "control: the owner turn runner has no MCP extension or built-ins");
const memConfig = { ...on, routing: { mode: "pi-session" }, memory: { localDocuments: [{ id: "install-doc", kind: "doc", text: "INSTALL-DOC-MARK" }] } };
const userMem = memTools.memoryToolsForTurn({ config: memConfig, audience: "agent_owner", agentId: "ua-a1", paths: userPaths });
if (!userMem.some((t: { name: string }) => t.name === "mindstone_memory_search")) F("UA4", "a User agent turn has no memory tools");
const read = userMem.find((t: { name: string }) => t.name === "mindstone_memory_read");
const readOut = JSON.stringify(await read.execute("r", { id: "install-doc" }));
if (readOut.includes("INSTALL-DOC-MARK")) F("UA4", "a User agent turn read the install documents");
if (memTools.memoryToolsForTurn({ config: memConfig, audience: "non_owner", agentId: "default" }).length) F("UA4", "control: a non-owner turn has memory tools");
if (!web.webToolsForTurn({ config: { routing: { mode: "pi-session" } }, audience: "owner", sessionKey: "k", runId: "r", delegateChild: false, readSecret: () => ({ error: "none" }) }).length) F("UA4", "control: the owner has no web tools");
if (!todo.todoTurnAllowed({ config: { tools: { todo: { enabled: true, audiences: ["owner"] } }, routing: { mode: "pi-session" } }, mode: "pi-session", audience: "agent_owner", delegateChild: false })) F("UA4", "a User agent turn has no todo tool");
if (!learning.memoryLearningEligible({ mode: "pi-session", audience: "agent_owner", delegateChild: false })) F("UA4", "a User agent turn is not learned from (its own memory)");
if (learning.memoryLearningEligible({ mode: "pi-session", audience: "non_owner", delegateChild: false })) F("UA4", "control: a non-owner turn is learned from");
if (recallCheck.recallCheckForTurn({ config: {}, audience: "non_owner", delegateChild: false }, { gate: { refusal: () => undefined, validated: () => true } }) !== undefined) F("UA4", "control: a non-owner turn has the recall check");
console.log("UA4 ok");

// UA5: approvals.
const approvals = new core.ApprovalStore({ path: join(base, "approvals.json") });
const owned = approvals.propose({ kind: "memory_write", connectorId: "openai", agentId: "ua-a1", ownerKey: "console:one", summary: "x", memory: { path: "n.md", content: "OWNED" } });
const install = approvals.propose({ kind: "memory_write", connectorId: "openai", agentId: "default", summary: "y", memory: { path: "m.md", content: "INSTALL" } });
if (!core.approvalVisibleTo(install, undefined) || core.approvalVisibleTo(owned, undefined) || core.approvalVisibleTo(owned, "console:two") || !core.approvalVisibleTo(owned, "console:one")) F("UA5", "who may see a proposal");
for (const ownerKey of [undefined, "console:two"]) {
  let code;
  try {
    core.checkApprovable(approvals, owned.id, ownerKey ? { ownerKey } : {});
  } catch (error) {
    code = (error as { code?: string; status?: number }).code;
  }
  if (code !== "not_found") F("UA5", `deciding a User agent proposal as ${ownerKey ?? "an Admin"}: ${code ?? "allowed"}`);
  let rejected;
  try {
    core.rejectProposedAction(approvals, owned.id, { decidedBy: "x", ...(ownerKey ? { ownerKey } : {}) });
  } catch (error) {
    rejected = (error as { code?: string }).code;
  }
  if (rejected !== "not_found") F("UA5", `rejecting a User agent proposal as ${ownerKey ?? "an Admin"}: ${rejected ?? "allowed"}`);
}
core.checkApprovable(approvals, owned.id, { ownerKey: "console:one" });
core.checkApprovable(approvals, install.id);
const withOwner = core.applyActionProposalDiscipline({ replyText: "ok\n\n```mindstone-memory-proposal\n{\"path\":\"p.md\",\"content\":\"PROPOSED\"}\n```", origin: "openai", agentId: "ua-a1", ownerKey: "console:one", store: approvals, paths: userPaths });
if (withOwner.proposals[0]?.ownerKey !== "console:one") F("UA5", "a User agent turn proposal has no owner key");
const mutateReply = "ok\n\n```mindstone-calendar-proposal\n{\"operation\":\"create\",\"resource\":\"event\",\"data\":{\"title\":\"t\"}}\n```";
const noMutation = core.applyActionProposalDiscipline({ replyText: mutateReply, origin: "openai", agentId: "ua-a1", ownerKey: "console:one", allowConnectorMutations: false, store: approvals, paths: userPaths });
if (noMutation.proposals.length || noMutation.text.includes("mindstone-calendar-proposal")) F("UA5", "a connector mutation was proposed (or left in the reply) with mutations not allowed");
if (core.applyActionProposalDiscipline({ replyText: mutateReply, origin: "openai", agentId: "default", store: approvals }).proposals[0]?.kind !== "connector_mutation") F("UA5", "control: an install turn cannot propose a connector mutation");
// A hidden proposal never makes a prefix lookup ambiguous (nor answers for one).
const prefixPath = join(base, "prefix.json");
writeFileSync(prefixPath, JSON.stringify({ actions: [
  { id: "aaaaaaaa-1111-4000-8000-000000000001", kind: "memory_write", connectorId: "openai", agentId: "ua-a1", ownerKey: "console:one", summary: "OWNED", status: "pending", memory: { path: "o.md", content: "o" } },
  { id: "aaaaaaaa-2222-4000-8000-000000000002", kind: "memory_write", connectorId: "openai", agentId: "default", summary: "INSTALL", status: "pending", memory: { path: "i.md", content: "i" } },
] }));
const prefixStore = new core.ApprovalStore({ path: prefixPath });
let prefixFound = "";
try { prefixFound = (core.checkApprovable(prefixStore, "aaaaaaaa") as { action?: { id?: string } }).action?.id ?? "(no action)"; } catch (error) { prefixFound = `refused ${(error as { code?: string }).code}`; }
if (prefixFound !== "aaaaaaaa-2222-4000-8000-000000000002") F("UA5", `a hidden proposal changed a prefix lookup: ${prefixFound}`);
// The CLI on the gateway host neither lists nor shows a User agent proposal.
const { execFileSync } = await import("node:child_process");
const hostStore = new core.ApprovalStore();
const hostOwned = hostStore.propose({ kind: "memory_write", connectorId: "openai", agentId: "ua-a1", ownerKey: "console:one", summary: "HOST-OWNED", memory: { path: "h.md", content: "HOST-OWNED" } });
hostStore.propose({ kind: "memory_write", connectorId: "openai", agentId: "default", summary: "HOST-INSTALL", memory: { path: "i.md", content: "HOST-INSTALL" } });
const cli = (args: string[]) => execFileSync(process.execPath, [process.env.PROJECT_ROOT + "/packages/mindstone-cli/bin/mindstone.js", ...args], { env: process.env, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] });
const listed = cli(["approvals", "list", "--all", "--json"]);
if (!listed.includes("HOST-INSTALL")) F("UA5", "control: the CLI does not list an install proposal");
if (listed.includes("HOST-OWNED")) F("UA5", "the CLI lists a User agent proposal");
let shownOwned = "";
try { shownOwned = cli(["approvals", "show", hostOwned.id]); } catch (error) { shownOwned = String((error as { stderr?: string }).stderr ?? ""); }
if (shownOwned.includes("HOST-OWNED") || !shownOwned.includes("no proposed action matches")) F("UA5", "the CLI shows a User agent proposal");
console.log("UA5 ok");

// UA6: a User agent reads only its own Documents knowledge base (#530).
const installKbs = base + "/kbs";
const ownKbs = join(userPaths.agentRoot, "knowledgebases");
for (const [root, id, mark] of [[installKbs, "documents", "INSTALL-DOCS-MARK"], [installKbs, "notes", "INSTALL-NOTES-MARK"], [ownKbs, "documents", "OWN-DOCS-MARK"], [ownKbs, "extra", "OWN-EXTRA-MARK"]]) {
  mkdirSync(join(root, id, "sources"), { recursive: true });
  writeFileSync(join(root, id, "kb.json"), JSON.stringify({ name: `${root === installKbs ? "INSTALL-NAME" : "OWN-NAME"} ${id}`, description: `${root === installKbs ? "INSTALL-DESC" : "OWN-DESC"} ${id}` }));
  writeFileSync(join(root, id, "sources", "s.md"), `# ${id}\n\nThe heron plan is ${mark}.\n`);
  const done = await core.ingestMindStoneKnowledgebase(root, id, {});
  if (!done.ok) F("UA6", `control: ${id} did not ingest: ${done.error}`);
}
const kbConfig = { ...on, knowledgebases: { dir: installKbs } };
// The turn's knowledge bases (knowledgebasesForTurn), as the gateway's turn decides them for each store.
const userKbs = (config) => core.knowledgebasesForTurn({ config, paths: userPaths, audience: "agent_owner", components: {}, grants: { documents: true, available: [], personaKnowledgebases: [] } });
const userKb = JSON.stringify(core.discoverKnowledgebaseRecall(userKbs(kbConfig), { paths: userPaths }).documents);
if (!userKb.includes("OWN-DOCS-MARK")) F("UA6", "a User agent does not read its own Documents");
if (userKb.includes("INSTALL-DOCS-MARK") || userKb.includes("INSTALL-NOTES-MARK")) F("UA6", "a User agent reads the install knowledge bases");
if (userKb.includes("OWN-EXTRA-MARK")) F("UA6", "a User agent reads a knowledge base in its folder other than Documents");
// kb_search names only the agent's own Documents knowledge base in its description, never an install KB's name.
const kbTools = await import(process.env.PROJECT_ROOT + "/packages/mindstone-gateway/src/kb-search-tool.ts");
// kb_search reads with the built core it imports: its knowledge bases are made by that same core, since a reader takes
// only what its own knowledgebasesForTurn made.
const builtCore = await import(process.env.PROJECT_ROOT + "/packages/mindstone-core/dist/index.js");
const toolConfig = { ...kbConfig, routing: { mode: "pi-session" } };
const [userKbTool] = kbTools.kbSearchToolsForTurn({ config: toolConfig, audience: "agent_owner", knowledgebases: builtCore.knowledgebasesForTurn({ config: toolConfig, paths: userPaths, audience: "agent_owner", components: {}, grants: { documents: true, available: [], personaKnowledgebases: [] } }), paths: userPaths });
if (/INSTALL-NAME|INSTALL-DESC/.test(userKbTool?.description ?? "")) F("UA6", `kb_search names an install knowledge base for a User agent: ${userKbTool.description}`);
if (!userKbTool || !userKbTool.description.includes("OWN-NAME documents")) F("UA6", `control: kb_search does not name the agent's own Documents: ${userKbTool?.description ?? "(no tool)"}`);
const installKb = JSON.stringify(core.discoverKnowledgebaseRecall(core.knowledgebasesForTurn({ config: kbConfig, paths: core.defaultAgentPaths(), audience: "owner", components: {} }), { paths: core.defaultAgentPaths() }).documents);
if (!installKb.includes("INSTALL-DOCS-MARK") || installKb.includes("OWN-DOCS-MARK")) F("UA6", "control: the default store reads the install knowledge bases only");
console.log("UA6 ok");

// UA7: identity files, never through a link.
writeFileSync(join(userPaths.agentRoot, "IDENTITY.md"), "# Atlas\n\nIDENT-MARK\n");
writeFileSync(join(userPaths.agentRoot, "USER.md"), "USER-MARK\n");
const identity = core.loadUserAgentIdentity("ua-a1", userPaths.agentRoot, "Fallback");
if (identity.identity?.name !== "Atlas" || !identity.identity?.identityMarkdown.includes("IDENT-MARK") || !identity.identity?.userMarkdown?.includes("USER-MARK")) F("UA7", `the identity: ${JSON.stringify(identity.identity)}`);
const linked = join(base, "linked");
mkdirSync(linked, { recursive: true });
symlinkSync(join(userPaths.agentRoot, "IDENTITY.md"), join(linked, "IDENTITY.md"));
symlinkSync(join(userPaths.agentRoot, "USER.md"), join(linked, "USER.md"));
if (core.loadUserAgentIdentity("ua-l1", linked, "Fallback").identity || core.readUserAgentFileNoFollow(join(linked, "USER.md")) !== undefined) F("UA7", "an identity file was read through a link");
console.log("UA7 ok");

// UA8: runs in one store are not stopped from another.
const run = gw.runManager.start({ sessionKey: "same-key", agentId: "ua-a1", storeKey: "ua-a1" });
const fromDefault = gw.abortGatewayRuns(core.defaultAgentPaths(), "same-key", run.id);
if (fromDefault.aborted || fromDefault.runs.length || gw.runManager.get(run.id)?.status !== "running") F("UA8", "a run in a User agent store was stopped by id from the default store");
const bySession = gw.abortGatewayRuns(core.defaultAgentPaths(), "same-key", undefined);
if (bySession.aborted || gw.runManager.get(run.id)?.status !== "running") F("UA8", "a run in a User agent store was stopped by session from the default store");
if (!gw.abortGatewayRuns(userPaths, "same-key", run.id).aborted) F("UA8", "control: the run was not stopped from its own store");
console.log("UA8 ok");

// UA9: briefs for someone who owns a User agent read no stored level.
if (gw.briefReadsStoredLevel(on, ONE, "c1")) F("UA9", "the owner of a User agent has a brief read at a stored level");
if (!gw.briefReadsStoredLevel(on, ua.turnCallerOf({ userId: "nobody", userRole: "user" }, true), "c1") || !gw.briefReadsStoredLevel(off, ONE, "c1") || gw.briefReadsStoredLevel(on, INSTALL, undefined)) F("UA9", "control: other callers");
console.log("UA9 ok");

// UA10: the turn itself refuses a User agent store for anyone but its owner, "agent_owner" outside a User agent store,
// and a User agent with no model to run on (never Pi's default). On a configured install (mock routing): an install with
// no routing is setup-incomplete (#561), and GU13 holds these refusals there.
const onConfigured = { ...on, routing: { mode: "mock", mock: { responsePrefix: "Mock" } } };
for (const [label, agentId, agentPaths, audience] of [["a User agent store as the owner audience", "ua-a1", userPaths, "owner"], ["agent_owner in the default store", "default", core.defaultAgentPaths(), "agent_owner"]] as const) {
  const routed = await gw.runConfiguredRoute({ sessionKey: "ua10", agentId, agentPaths, audience, config: onConfigured });
  if (routed.status !== 404) F("UA10", `${label}: ${routed.status}`);
}
// A User agent's store with another agent's id: refused (its identity and record are the named agent's only).
const crossed = await gw.runConfiguredRoute({ sessionKey: "ua10", agentId: "ua-b1", agentPaths: userPaths, audience: "agent_owner", config: onConfigured });
if (crossed.status !== 404) F("UA10", `a User agent store ran for another agent (${crossed.status})`);
// With no store given, the turn resolves one as the install's own client, which owns no User agent.
const noStore = await gw.runConfiguredRoute({ sessionKey: "ua10", agentId: "ua-a1", audience: "agent_owner", config: on });
if (noStore.status !== 404) F("UA10", `no store given: a User agent turn ran for the install (${noStore.status})`);
// A User agent's run is recorded in its own store, so an abort from another store never finds it.
let runStore: string | undefined;
const mockRun = await gw.runConfiguredRoute({ sessionKey: "ua10-run", agentId: "ua-a1", agentPaths: userPaths, audience: "agent_owner", config: { ...on, routing: { mode: "mock", mock: { responsePrefix: "Mock" } } }, onRunStarted: (id: string) => { runStore = gw.runManager.get(id)?.storeKey; } });
if (mockRun.status !== 200 || runStore !== "ua-a1") F("UA10", `a User agent run is recorded in store ${runStore} (status ${mockRun.status})`);
writeIndex({ version: 1, agents: [{ id: "ua-n1", ownerKey: "console:one", name: "No model", createdAt: "t" }] });
const noModel = store("ua-n1", on, ONE);
if (!noModel.ok) F("UA10", "control: the version 1 agent has no store for its owner");
const refusedNoModel = await gw.runConfiguredRoute({ sessionKey: "ua10", agentId: "ua-n1", agentPaths: noModel.paths, audience: "agent_owner", config: onConfigured });
if (refusedNoModel.status !== 409 || (refusedNoModel.body as { code?: string })?.code !== "no_model") F("UA10", `no model to run on: ${refusedNoModel.status} ${JSON.stringify(refusedNoModel.body)}`);
const withDefault = await gw.runConfiguredRoute({ sessionKey: "ua10", agentId: "ua-n1", agentPaths: noModel.paths, audience: "agent_owner", config: { ...onConfigured, routing: { ...onConfigured.routing, defaultModel: "stub/chat" } } });
if (withDefault.status === 409) F("UA10", "control: a version 1 agent with routing.defaultModel set was refused");
console.log("UA10 ok");
TS
if [[ "${SMOKE_CONTINUE:-}" == "1" ]]; then npx tsx "${UNIT_DIR}/units.mts" || continue_fail "FAIL UA: the units did not all pass (see above)"; else npx tsx "${UNIT_DIR}/units.mts" || fail UA "units (see above)"; fi

# --- Gateway phase: pi-session on a local model stub, Users' agents on ---
# Signed identity (#394): with Users' agents on, the gateway enforces it. The gateway gets the public key of a test
# Console key pair this run makes, and every request below that names a user is signed as the Console signs it
# (scripts/lib/sign-identity.mjs): the chat scope on the two OpenAI turn routes and /v1/models, bound to the body's
# model; the request scope everywhere else, bound to the method, path, query and exact body. A request with no identity
# headers is sent as before: the bare service token, the install caller.
UA_IDENTITY_KEYS="$(node --input-type=module -e 'import { generateIdentityKeys } from "./scripts/lib/sign-identity.mjs"; console.log(JSON.stringify(generateIdentityKeys()));')"
export UA_IDENTITY_KEYS
cat >"${UNIT_DIR}/identity.mjs" <<'JS'
const { IDENTITY_HEADERS, signedHeaders } = await import(`${process.env.PROJECT_ROOT}/scripts/lib/sign-identity.mjs`);
const { privateKey } = JSON.parse(process.env.UA_IDENTITY_KEYS);
const CHAT_SCOPE_PATHS = new Set(["/v1/chat/completions", "/v1/responses", "/v1/models"]);
/** The headers as sent, with the Console's signature when they name a user (or any other identity header). */
export function signFor(method, target, bodyText, headers) {
  const identity = Object.fromEntries(Object.entries(headers).filter(([name]) => IDENTITY_HEADERS.includes(name.toLowerCase())));
  if (Object.keys(identity).length === 0) return headers;
  const scope = CHAT_SCOPE_PATHS.has(target.split("?")[0])
    ? { scope: "chat", model: bodyText ? JSON.parse(bodyText).model ?? null : null }
    : { scope: "request", method, target, body: bodyText ?? null };
  return { ...headers, ...signedHeaders({ privateKey, headers: identity, ...scope }) };
}
JS
export STUB_LEARNING_RECORD="${TEMP_RUNTIME}/stub.jsonl" STUB_LEARNING_RECORD_PROMPT=1
: >"${STUB_LEARNING_RECORD}"
node scripts/stub-memory-learning.mjs >"${TEMP_RUNTIME}/stub.json" 2>"${LOG_DIR}/stub.log" &
stub_pid=$!
for _ in $(seq 1 50); do [[ -s "${TEMP_RUNTIME}/stub.json" ]] && break; sleep 0.1; done
STUB_PORT="$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).port)' "${TEMP_RUNTIME}/stub.json")" || fail GU1 "the model stub did not start"
export STUB_PORT
node --input-type=module -e '
import { upsertIsolatedProvider } from "./packages/mindstone-core/dist/index.js";
const r = upsertIsolatedProvider(process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/pi-agent", "stub", { name: "Ollama stub", baseUrl: "http://127.0.0.1:" + process.env.STUB_PORT + "/v1", api: "openai-completions", apiKey: "stub-key", models: [{ id: "chat" }, { id: "other" }] }, { replace: true });
if (!r.wrote) { console.error("could not register the stub provider: " + r.error); process.exit(1); }' || fail GU1 "the stub provider was not registered"

python3 - <<'PY'
import json, os
p = os.environ["CONFIG"]
root = os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]
d = os.environ["DATA"]
c = json.load(open(p))
# A host whose settings would offer a User agent the web tools and delegation (tools.web.audiences, delegation.nonOwner):
# only the User agent turn's own capabilities keep them away.
c["routing"] = {"mode": "pi-session", "defaultAgentId": "default", "defaultModel": "stub/chat", "backgroundDecisionModel": "stub/decider",
  "delegation": {"nonOwner": True, "agents": ["default", "helper"]},
  "pi": {"agentDir": root + "/pi-agent", "gatewayBuiltinTools": ["bash"], "noSkills": True, "noContextFiles": True}}
c["tools"] = {**c.get("tools", {}), "web": {"audiences": ["owner", "agent_owner"]}}
c["agents"] = {**c.get("agents", {}), "default": {**c.get("agents", {}).get("default", {}), "id": "default", "defaultModel": "stub/chat"}, "helper": {"id": "helper", "description": "A helper agent."}}
c["onboarding"] = {**c.get("onboarding", {}), "identity": {"mode": "defer"}}
c["memory"] = {**c.get("memory", {}), "vectorStore": "sqlite-vec", "autoRecall": True, "implicitLearning": {"enabled": True},
  "localDocuments": [{"id": "install-rule", "kind": "doc", "title": "Install rule", "text": "An install rule.", "metadata": {"critical": True, "invariant": "LOCALDOC-MARK is the install rule", "invariantAudience": "all"}},
                     {"id": "install-locker", "kind": "doc", "title": "Locker policy", "text": "The locker code policy for the office is LOCALTEXT-MARK.", "metadata": {"invariantAudience": "all"}}]}
c["memory"].pop("embeddingProvider", None)
c["personas"] = {"active": "house"}
c["multiUser"] = {"enabled": True}
c.setdefault("gateway", {})["auth"] = {"mode": "token", "tokenEnv": "UA_GATEWAY_TOKEN"}
# The Console's public key (#394): requests that name a user are signed with the matching test key.
c["gateway"]["consoleIdentity"] = {"publicKeys": [json.loads(os.environ["UA_IDENTITY_KEYS"])["publicKey"]]}
c["gateway"]["admin"] = {"tokenEnv": "UA_ADMIN_TOKEN"}
c["gateway"]["http"] = {"chatCompletions": {"enabled": True}, "responses": {"enabled": True}}
json.dump(c, open(p, "w"), indent=2)
os.makedirs(d + "/personas/house", exist_ok=True)
open(d + "/personas/house/PERSONA.md", "w").write("# House\n\nPERSONA-MARK: the house persona.\n")
os.makedirs(d + "/memory", exist_ok=True)
open(d + "/memory/install-rule.md", "w").write("---\nname: install_memory_rule\ndescription: An install memory rule.\ncritical: true\ninvariant: INSTALLMEM-MARK is the install memory rule\ninvariant_audience: all\n---\n\nAn install memory rule.\n")
def rec(i, owner, name, model="stub/chat", rr=True):
    return {"id": i, "ownerKey": owner, "name": name, "description": "", "model": model, "rankedRecall": rr, "enabledPersonas": [], "skills": [], "sandbox": None, "createdAt": "2026-12-11T00:00:00Z", "updatedAt": "2026-12-11T00:00:00Z"}
os.makedirs(d + "/agents", exist_ok=True)
json.dump({"version": 2, "agents": [
  rec("ua-a1", "console:user-one", "Atlas", "stub/other"),
  rec("ua-a2", "console:user-one", "Beacon"),
  rec("ua-a3", "console:user-one", "Cinder", rr=False),
  rec("ua-b1", "console:user-two", "Delta"),
  rec("ua-l1", "console:user-one", "Linked"),
  rec("ua-m1", "console:user-one", "Missing", "stub/missing"),
]}, open(d + "/agents/index.json", "w"))
for i in ["ua-a1", "ua-a2", "ua-a3", "ua-b1", "ua-l1", "ua-m1"]:
    os.makedirs(d + "/agents/" + i, exist_ok=True)
open(d + "/agents/ua-a1/IDENTITY.md", "w").write("# Atlas\n\nIDENT-A1-MARK: Atlas keeps notes.\n")
open(d + "/agents/ua-a1/USER.md", "w").write("USER-A1-MARK: the owner of Atlas.\n")
os.makedirs(d + "/agents/ua-a1/memory", exist_ok=True)
open(d + "/agents/ua-a1/memory/MEMORY.md", "w").write("# Memory index\n\n- MEMIDX-A1-MARK: the index of what Atlas keeps.\n")
os.symlink(d + "/agents/ua-a1/USER.md", d + "/agents/ua-l1/USER.md")
PY

# An install knowledge base the Admin's turns recall (and a User agent's never may, #530).
node --input-type=module -e '
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { ingestMindStoneKnowledgebase } from "./packages/mindstone-core/dist/index.js";
const root = join(process.env.DATA, "knowledgebases");
mkdirSync(join(root, "handbook", "sources"), { recursive: true });
writeFileSync(join(root, "handbook", "kb.json"), JSON.stringify({ name: "Handbook" }));
writeFileSync(join(root, "handbook", "sources", "lockers.md"), "# Lockers\n\nEvery locker code is listed in the handbook under INSTALLKB-MARK.\n");
const done = await ingestMindStoneKnowledgebase(root, "handbook", {});
if (!done.ok) { console.error(done.error); process.exit(1); }
// Atlas own Documents knowledge base (#530): recalled in its turns only.
const own = join(process.env.DATA, "agents", "ua-a1", "knowledgebases");
mkdirSync(join(own, "documents", "sources"), { recursive: true });
writeFileSync(join(own, "documents", "kb.json"), JSON.stringify({ name: "Documents" }));
writeFileSync(join(own, "documents", "sources", "atlas.md"), "# Atlas notes\n\nThe locker code reminder for Atlas is OWNKB-MARK.\n");
const ownDone = await ingestMindStoneKnowledgebase(own, "documents", {});
if (!ownDone.ok) { console.error(ownDone.error); process.exit(1); }' || fail GU1 "the knowledge bases did not ingest"

start_gateway() {
  mkdir -p "${DATA}/gateway"
  ./scripts/start-gateway.sh >>"${DATA}/gateway/gateway.log" 2>&1 &
  gateway_pid=$!
  for _ in $(seq 1 60); do curl -s "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
  curl -s "${BASE}/health" >/dev/null || fail "$1" "the gateway did not start"
}
start_gateway GU1

cat >"${UNIT_DIR}/gateway.mjs" <<'JS'
import { createHash } from "node:crypto";
import { existsSync, readdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { join, relative } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { signFor } from "./identity.mjs";
const D = process.env.DATA;
const rt = process.env.MINDSTONE_AGENT_RUNTIME_DIR;
// SMOKE_CONTINUE=1 (base-vs-new runs): a failed check ends its group only, and every group is tried.
const CONTINUE = process.env.SMOKE_CONTINUE === "1";
let failedGroups = 0;
class GroupFail extends Error {}
const F = (group, what) => { console.error(`FAIL ${group}: ${what}`); if (!CONTINUE) process.exit(1); throw new GroupFail(what); };
const group = async (name, run) => {
  try {
    await run();
  } catch (error) {
    if (!(error instanceof GroupFail)) console.error(`FAIL ${name}: it threw ${error?.message ?? error}`);
    if (!CONTINUE) process.exit(1);
    failedGroups += 1;
  }
};
let told, recalled, admin, userTurn, delta;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const auth = { authorization: `Bearer ${process.env.UA_GATEWAY_TOKEN}`, "content-type": "application/json" };
const who = (role, user, conv) => ({ ...(role ? { "x-mindstone-user-role": role } : {}), ...(user ? { "x-mindstone-user-id": user } : {}), ...(conv ? { "x-mindstone-conversation-id": conv } : {}) });
const adminHeaders = { "x-mindstone-admin-token": process.env.UA_ADMIN_TOKEN, ...who("admin", "user-admin") };
const post = async (path, body, headers = {}) => { const text = JSON.stringify(body); const res = await fetch(process.env.BASE + path, { method: "POST", headers: signFor("POST", path, text, { ...auth, ...headers }), body: text }); return { status: res.status, text: await res.text() }; };
const get = async (path, headers = {}) => { const res = await fetch(process.env.BASE + path, { headers: signFor("GET", path, null, { ...auth, ...headers }) }); return { status: res.status, text: await res.text() }; };
const records = () => readFileSync(process.env.STUB_LEARNING_RECORD, "utf8").split("\n").filter(Boolean).map((l) => JSON.parse(l)).filter((r) => r.role === "chat");
const chat = async (role, user, model, conv, text, extra = {}) => {
  const before = records().length;
  const r = await post("/v1/chat/completions", { model, messages: [{ role: "user", content: text }], ...extra }, who(role, user, conv));
  const made = records().slice(before);
  return { ...r, made, last: made.at(-1) };
};
const walk = (dir, out = []) => { if (!existsSync(dir)) return out; for (const name of readdirSync(dir)) { const p = join(dir, name); const s = statSync(p, { throwIfNoEntry: false }); if (!s) continue; if (s.isDirectory()) walk(p, out); else out.push(p); } return out; };
const DEFAULT_STORE = ["transcripts", "vectors", "memory", "journals", "working-notes", "todos", "files", "console", "classification", "memory-weights", "agent-saves", "LOG.md", "logs/recall-usage.jsonl", "logs/memory-weights.jsonl"].map((x) => join(D, x)).concat([join(rt, "pi-sessions")]);
const snapshot = () => Object.fromEntries(DEFAULT_STORE.flatMap((p) => (existsSync(p) && statSync(p).isFile() ? [p] : walk(p))).sort().map((f) => [relative(rt, f), createHash("sha256").update(readFileSync(f)).digest("hex")]));
const indexed = (agent, needle) => {
  const db = join(D, "agents", agent, "vectors", "memory.sqlite");
  if (!existsSync(db)) return false;
  const conn = new DatabaseSync(db, { readOnly: true });
  try { return conn.prepare("SELECT COUNT(*) AS n FROM memory_chunks WHERE text LIKE ?").get(`%${needle}%`).n > 0; } catch { return false; } finally { conn.close(); }
};
const waitIndexed = async (agent, needle, group) => { const until = Date.now() + 30_000; while (Date.now() < until) { if (indexed(agent, needle)) return; await sleep(250); } F(group, `control: ${needle} was never indexed in ${agent}`); };
const transcriptKeys = (agent) => walk(join(D, "agents", agent, "transcripts")).filter((f) => f.endsWith(".jsonl")).map((f) => Buffer.from(f.split("/").at(-1).replace(/\.jsonl$/, ""), "base64url").toString());
const transcriptLines = (agent) => walk(join(D, "agents", agent, "transcripts")).filter((f) => f.endsWith(".jsonl")).reduce((n, f) => n + readFileSync(f, "utf8").split("\n").filter(Boolean).length, 0);
const grepData = (needle) => walk(D).filter((f) => { try { return readFileSync(f).includes(needle); } catch { return false; } }).map((f) => relative(D, f));
const NOT_USER_TOOLS = ["web_fetch", "web_search", "delegate", "skill_load", "skill_describe", "bash", "read", "write", "edit"];

// GU1: two Users; Ranked Recall stays in the agent that was told.
await group("GU1", async () => {
await sleep(1500);
const before = snapshot();
told = await chat("user", "user-one", "mindstone/ua-a1", "a1-c1", "LEARN-NONE my locker code is 4417-ZEBRA");
if (told.status !== 200) F("GU1", `User 1 telling Atlas: ${told.status} ${told.text.slice(0, 300)}`);
await waitIndexed("ua-a1", "4417-ZEBRA", "GU1");
recalled = await chat("user", "user-one", "mindstone/ua-a1", "a1-c2", "LEARN-NONE what is my locker code");
if (recalled.status !== 200 || !recalled.last) F("GU1", `User 1 asking Atlas again: ${recalled.status}`);
if (!transcriptKeys("ua-a1").includes("user:user-one:ua-a1:a1-c1") || !transcriptKeys("ua-a1").includes("user:user-one:ua-a1:a1-c2")) F("GU1", `the conversations are not each in their own session: ${transcriptKeys("ua-a1").join(", ")}`);
if (!recalled.last.prompt.includes("4417-ZEBRA")) F("GU1", "control: Ranked Recall did not find the fact in the agent that was told");
for (const [label, role, user, model] of [["User 1 asking Beacon", "user", "user-one", "mindstone/ua-a2"], ["User 2 asking Delta", "user", "user-two", "mindstone/ua-b1"]]) {
  const asked = await chat(role, user, model, "other-c1", "LEARN-NONE what is my locker code");
  if (asked.status !== 200 || !asked.last) F("GU1", `${label}: ${asked.status} ${asked.text.slice(0, 200)}`);
  if (asked.last.prompt.includes("4417-ZEBRA")) F("GU1", `${label}: the fact told to Atlas reached another agent`);
}
// Ranked Recall off (Cinder): the fact is indexed in its own store, and still not recalled.
const bike = await chat("user", "user-one", "mindstone/ua-a3", "a3-c1", "LEARN-NONE my bike lock is BIKE-7731");
if (bike.status !== 200) F("GU1", `User 1 telling Cinder: ${bike.status}`);
await waitIndexed("ua-a3", "BIKE-7731", "GU1");
const bikeAgain = await chat("user", "user-one", "mindstone/ua-a3", "a3-c2", "LEARN-NONE what is my bike lock");
if (!bikeAgain.last || bikeAgain.last.prompt.includes("BIKE-7731")) F("GU1", "Ranked Recall off (the record) still recalled");
await sleep(2000);
const after = snapshot();
const changed = [...new Set([...Object.keys(before), ...Object.keys(after)])].filter((k) => before[k] !== after[k]);
if (changed.length) F("GU1", `the default store changed during User turns: ${changed.join(", ")}`);
admin = await chat("admin", "user-admin", "mindstone/default", "adm-c1", "LEARN-NONE what is my locker code");
if (admin.status !== 200 || !admin.last) F("GU1", `the Admin turn: ${admin.status} ${admin.text.slice(0, 200)}`);
if (admin.last.prompt.includes("4417-ZEBRA")) F("GU1", "a User agent fact reached the Admin");
const where = grepData("4417-ZEBRA");
if (!where.length || where.some((f) => !f.startsWith("agents/ua-a1/"))) F("GU1", `the fact is outside its agent store: ${where.join(", ")}`);
if (grepData("BIKE-7731").some((f) => !f.startsWith("agents/ua-a3/"))) F("GU1", "a fact told to Cinder is outside its store");
console.log("GU1 ok");
});

// GU4: tools, identity, persona and install documents of a User agent turn, with the Admin turn as the control.
await group("GU4", async () => {
userTurn = told.last;
const offered = NOT_USER_TOOLS.filter((t) => userTurn.tools.includes(t));
if (offered.length) F("GU4", `a User agent turn was offered ${offered.join(", ")}`);
if (!userTurn.tools.includes("mindstone_memory_search")) F("GU4", `a User agent turn has no memory search: ${userTurn.tools.join(", ")}`);
if (!["web_fetch", "delegate", "bash"].every((t) => admin.last.tools.includes(t))) F("GU4", `control: the Admin turn tools: ${admin.last.tools.join(", ")}`);
if (admin.last.tools.includes("todo") && !userTurn.tools.includes("todo")) F("GU4", "a User agent turn has no todo tool");
if (!Array.isArray(admin.last.delegateAgents) || admin.last.delegateAgents.some((a) => /^ua-/i.test(a))) F("GU4", `the Admin turn delegates to: ${JSON.stringify(admin.last.delegateAgents)}`);
if (!userTurn.prompt.includes("IDENT-A1-MARK") || !userTurn.prompt.includes("USER-A1-MARK")) F("GU4", "a User agent turn does not have its own IDENTITY.md and USER.md");
if (!userTurn.prompt.includes("MEMIDX-A1-MARK")) F("GU4", "a User agent turn does not have its own MEMORY.md index");
for (const mark of ["PERSONA-MARK", "LOCALDOC-MARK", "INSTALLMEM-MARK"]) {
  if (!admin.last.prompt.includes(mark)) F("GU4", `control: the Admin turn has no ${mark}`);
  if (userTurn.prompt.includes(mark)) F("GU4", `a User agent turn was given ${mark}`);
}
// The install's documents found by recall: the Admin's turn on the same question has them, a User agent's never.
if (!admin.last.prompt.includes("LOCALTEXT-MARK")) F("GU4", "control: the Admin turn did not recall the install document");
if (recalled.last.prompt.includes("LOCALTEXT-MARK")) F("GU4", "a User agent turn recalled the install documents");
if (!admin.last.prompt.includes("INSTALLKB-MARK")) F("GU4", "control: the Admin turn did not recall the install knowledge base");
if (recalled.last.prompt.includes("INSTALLKB-MARK")) F("GU4", "a User agent turn recalled the install knowledge base");
if (!recalled.last.prompt.includes("OWNKB-MARK")) F("GU4", "a User agent turn does not recall its own Documents");
if (admin.last.prompt.includes("OWNKB-MARK")) F("GU4", "a User agent own Documents reached the Admin turn");
delta = (await chat("user", "user-two", "mindstone/ua-b1", "b1-c9", "LEARN-NONE hello")).last;
if (!delta || delta.prompt.includes("IDENT-A1-MARK") || delta.prompt.includes("USER-A1-MARK")) F("GU4", "another agent was given Atlas identity files");
console.log("GU4 ok");
});

// GU5: the model fixed at creation.
await group("GU5", async () => {
if (userTurn.model !== "other") F("GU5", `Atlas ran on ${userTurn.model}, not the model it was created with`);
if (delta.model !== "chat") F("GU5", `control: Delta ran on ${delta.model}`);
const linesBefore = transcriptLines("ua-a1");
const asked = await chat("user", "user-one", "mindstone/ua-a1", "a1-c3", "LEARN-NONE use another model", { metadata: { model: "stub/chat" } });
if (asked.status !== 200 || !asked.text.includes("This agent uses stub/other, chosen when it was created")) F("GU5", `another model named: ${asked.status} ${asked.text.slice(0, 300)}`);
if (asked.made.length || transcriptLines("ua-a1") !== linesBefore) F("GU5", "a request naming another model was run or stored");
const askedResp = await post("/v1/responses", { model: "mindstone/ua-a1", metadata: { model: "stub/chat" }, input: "LEARN-NONE use another model" }, who("user", "user-one", "a1-c4"));
if (askedResp.status !== 200 || !askedResp.text.includes("This agent uses stub/other")) F("GU5", `responses, another model named: ${askedResp.status} ${askedResp.text.slice(0, 300)}`);
// A record model the install doesn't have (Pi doesn't know it): answered in words, never run on another model.
const missing = await chat("user", "user-one", "mindstone/ua-m1", "m1-c1", "LEARN-NONE hello");
if (missing.status !== 200 || !missing.text.includes("isn't available on this install")) F("GU5", `a model Pi doesn't know: ${missing.status} ${missing.text.slice(0, 300)}`);
if (missing.made.length || existsSync(join(D, "agents", "ua-m1", "transcripts"))) F("GU5", "a model Pi doesn't know ran on another model, or stored the message");
const missingResp = await post("/v1/responses", { model: "mindstone/ua-m1", input: "LEARN-NONE hello" }, who("user", "user-one", "m1-c2"));
if (missingResp.status !== 200 || !missingResp.text.includes("isn't available on this install")) F("GU5", `responses, a model Pi doesn't know: ${missingResp.status} ${missingResp.text.slice(0, 300)}`);
const own = await chat("user", "user-one", "mindstone/ua-a1", "a1-c5", "LEARN-NONE same model", { metadata: { model: "stub/other" } });
if (own.status !== 200 || own.last?.model !== "other") F("GU5", "control: naming the agent's own model was refused");
console.log("GU5 ok");
});

// GU2: refusals, identical to an unknown id, on every entry point; nothing stored.
await group("GU2", async () => {
// Background work from earlier turns (learning events) keeps writing to transcripts, so what a refusal stored is found by
// its own words (REFUSED-PROBE), never by counting lines.
const unknownOai = await post("/v1/chat/completions", { model: "mindstone/ua-zzz9", messages: [{ role: "user", content: "x" }] }, who("user", "user-two", "r1"));
const unknownResp = await post("/v1/responses", { model: "mindstone/ua-zzz9", input: "x" }, who("user", "user-two", "r1"));
if (unknownOai.status !== 404 || unknownResp.status !== 404) F("GU2", `control: an unknown id: ${unknownOai.status} ${unknownResp.status}`);
const oaiCases = [
  ["User 2 naming Atlas", { model: "mindstone/ua-a1" }, who("user", "user-two", "r1")],
  ["an Admin naming Atlas", { model: "mindstone/ua-a1" }, who("admin", "user-admin", "r1")],
  ["the install naming Atlas in metadata", { model: "mindstone/default", metadata: { agentId: "ua-a1" } }, {}],
  ["User 1 naming an agent whose folder holds a link", { model: "mindstone/ua-l1" }, who("user", "user-one", "r1")],
];
for (const [label, body, headers] of oaiCases) {
  const r = await post("/v1/chat/completions", { ...body, messages: [{ role: "user", content: "REFUSED-PROBE" }] }, headers);
  if (r.status !== 404 || r.text !== unknownOai.text) F("GU2", `chat completions, ${label}: ${r.status} ${r.text.slice(0, 200)}`);
  const s = await post("/v1/responses", { ...body, input: "REFUSED-PROBE" }, headers);
  if (s.status !== 404 || s.text !== unknownResp.text) F("GU2", `responses, ${label}: ${s.status} ${s.text.slice(0, 200)}`);
}
// Exact identity (#555): a User's model that names Atlas another way than exactly is not an agent. It gets "That agent
// isn't available to you." (#779), the same as any id the User can't use, with nothing stored; it doesn't reach Atlas's
// store or any User agent's.
const lookalikeCases = [
  ["User 2 naming Atlas in another case", { model: "mindstone/UA-a1" }, who("user", "user-two", "r1")],
  ["User 2 naming Atlas with the prefix in another case", { model: "MindStone/ua-a1" }, who("user", "user-two", "r1")],
  ["User 2 naming Atlas with a trailing space", { model: "mindstone/ua-a1 " }, who("user", "user-two", "r1")],
  ["User 1 naming Atlas not written exactly", { model: "MindStone/ua-a1" }, who("user", "user-one", "r1")],
  ["User 2 naming Atlas with a space after the slash", { model: "mindstone/ ua-a1" }, who("user", "user-two", "r1")],
  ["User 2 naming Atlas with two slashes", { model: "mindstone//ua-a1" }, who("user", "user-two", "r1")],
  ["User 2 naming Atlas after a zero-width space", { model: "\u200bmindstone/ua-a1" }, who("user", "user-two", "r1")],
  ["User 2 naming Atlas with a full-width m", { model: "\uff4dindstone/ua-a1" }, who("user", "user-two", "r1")],
];
for (const [label, body, headers] of lookalikeCases) {
  const r = await post("/v1/chat/completions", { ...body, messages: [{ role: "user", content: "LEARN-NONE LOOKALIKE-PROBE" }] }, headers);
  const rj = (() => { try { return JSON.parse(r.text); } catch { return undefined; } })();
  if (r.status !== 200 || rj?.choices?.[0]?.message?.content !== "That agent isn't available to you." || rj?.mindstone?.code !== "model_not_found") F("GU2", `chat completions, ${label}: not the User's refusal: ${r.status} ${r.text.slice(0, 200)}`);
  const s = await post("/v1/responses", { ...body, input: "LEARN-NONE LOOKALIKE-PROBE" }, headers);
  const sj = (() => { try { return JSON.parse(s.text); } catch { return undefined; } })();
  if (s.status !== 404 || sj?.error?.message !== "That agent isn't available to you." || sj?.error?.code !== "model_not_found") F("GU2", `responses, ${label}: not the User's refusal: ${s.status} ${s.text.slice(0, 200)}`);
}
const lookalikeStored = grepData("LOOKALIKE-PROBE");
if (lookalikeStored.length) F("GU2", `a User's refused lookalike of Atlas was stored: ${lookalikeStored.join(", ")}`);
// An Admin naming Atlas in metadata (#394): a signed request's metadata.agentId is dropped for every role, so the turn
// is the Admin's own, on the agent its model names (the default), and never reaches Atlas or any User agent's store.
for (const [label, path, body] of [["chat completions", "/v1/chat/completions", { model: "mindstone/default", metadata: { agentId: "ua-a1" }, messages: [{ role: "user", content: "LEARN-NONE ADMIN-METADATA-PROBE" }] }], ["responses", "/v1/responses", { model: "mindstone/default", metadata: { agentId: "ua-a1" }, input: "LEARN-NONE ADMIN-METADATA-PROBE" }]]) {
  const r = await post(path, body, who("admin", "user-admin", "r1"));
  if (r.status !== 200) F("GU2", `${label}, an Admin naming Atlas in metadata: ${r.status} ${r.text.slice(0, 200)}`);
}
const adminProbe = grepData("ADMIN-METADATA-PROBE");
if (!adminProbe.some((f) => f.startsWith("transcripts/"))) F("GU2", `control: an Admin naming Atlas in metadata did not run as the Admin's own turn: ${adminProbe.join(", ")}`);
if (adminProbe.some((f) => f.startsWith("agents/"))) F("GU2", `an Admin naming Atlas in metadata reached a User agent's store: ${adminProbe.join(", ")}`);
// A User can't redirect a turn with metadata: User 2's agentId naming Atlas is dropped, and the turn is Delta's.
const redirected = await post("/v1/chat/completions", { model: "mindstone/ua-b1", metadata: { agentId: "ua-a1" }, messages: [{ role: "user", content: "LEARN-NONE redirect" }] }, who("user", "user-two", "r9"));
if (redirected.status !== 200 || grepData("LEARN-NONE redirect").some((f) => !f.startsWith("agents/ua-b1/")) || !transcriptKeys("ua-b1").includes("user:user-two:ua-b1:r9")) F("GU2", `User 2 metadata naming Atlas: ${redirected.status} ${redirected.text.slice(0, 200)}`);
});
await group("GU2", async () => {
const installCases = [
  ["REST chat/send", () => post("/chat/send", { text: "REFUSED-PROBE", agentId: "ua-a1" })],
  ["REST chat/inject", () => post("/chat/inject", { agentId: "ua-a1", role: "user", text: "REFUSED-PROBE" })],
  ["REST chat/abort", () => post("/chat/abort", { agentId: "ua-a1" })],
  ["REST chat/history", () => get("/chat/history?agentId=ua-a1")],
  ["RPC chat.send", () => post("/rpc", { id: 1, method: "chat.send", params: { message: "REFUSED-PROBE", agentId: "ua-a1" } })],
  ["RPC chat.inject", () => post("/rpc", { id: 1, method: "chat.inject", params: { message: "REFUSED-PROBE", agentId: "ua-a1" } })],
  ["RPC chat.abort", () => post("/rpc", { id: 1, method: "chat.abort", params: { agentId: "ua-a1" } })],
  ["RPC chat.history", () => post("/rpc", { id: 1, method: "chat.history", params: { agentId: "ua-a1" } })],
  ["App Engine run", () => post("/agents/ua-a1/runs", { text: "REFUSED-PROBE" })],
];
for (const [label, call] of installCases) {
  const r = await call();
  if (r.status !== 404 || !r.text.includes("agent_unavailable")) F("GU2", `${label} for a listed User agent: ${r.status} ${r.text.slice(0, 200)}`);
}
// The owner's own headers without a signature (#394): refused at the request's entry, 401 identity_signature_required,
// before any User agent is looked up, on both turn routes.
for (const [path, body] of [["/v1/chat/completions", { model: "mindstone/ua-a1", messages: [{ role: "user", content: "REFUSED-PROBE" }] }], ["/v1/responses", { model: "mindstone/ua-a1", input: "REFUSED-PROBE" }]]) {
  const res = await fetch(process.env.BASE + path, { method: "POST", headers: { ...auth, ...who("user", "user-one", "r1") }, body: JSON.stringify(body) });
  const text = await res.text();
  if (res.status !== 401 || !text.includes("identity_signature_required")) F("GU2", `${path}, User 1 naming Atlas unsigned: ${res.status} ${text.slice(0, 200)}`);
}
const stored = grepData("REFUSED-PROBE");
if (stored.length) F("GU2", `a refused request stored something: ${stored.join(", ")}`);
console.log("GU2 ok");
});

// GU3: session keys on disk; "user:" keys named by anyone are refused.
await group("GU3", async () => {
await chat("user", "user-one", "mindstone/ua-a1", "shared-c", "LEARN-NONE one");
await chat("user", "user-one", "mindstone/ua-a2", "shared-c", "LEARN-NONE two");
if (!transcriptKeys("ua-a1").includes("user:user-one:ua-a1:shared-c") || !transcriptKeys("ua-a2").includes("user:user-one:ua-a2:shared-c")) F("GU3", `the session keys: ${JSON.stringify([transcriptKeys("ua-a1"), transcriptKeys("ua-a2")])}`);
if (transcriptKeys("ua-a1").some((k) => !k.startsWith("user:user-one:ua-a1:"))) F("GU3", `a key in Atlas store is not its own: ${transcriptKeys("ua-a1").join(", ")}`);
await chat("user", "user-one", "mindstone/ua-a1", undefined, "LEARN-NONE no conversation");
if (!transcriptKeys("ua-a1").includes("user:user-one:ua-a1:%no-conversation")) F("GU3", `with no conversation id (single-session mode): ${transcriptKeys("ua-a1").join(", ")}`);
// The Console routes keep metadata.sessionKey only for the install caller (#394: a signed request's is dropped, below),
// so the install names the key there.
const reserved = [
  ["chat completions metadata", () => post("/v1/chat/completions", { model: "mindstone/default", metadata: { sessionKey: "user:user-one:ua-a1:a1-c1" }, messages: [{ role: "user", content: "x" }] })],
  ["REST chat/send", () => post("/chat/send", { text: "x", sessionKey: "user:user-one:ua-a1:a1-c1" })],
  ["REST chat/abort", () => post("/chat/abort", { sessionKey: "USER:user-one:ua-a1:a1-c1" })],
  ["RPC chat.send", () => post("/rpc", { id: 1, method: "chat.send", params: { message: "x", sessionKey: "user:user-one:ua-a1:a1-c1" } })],
  ["RPC chat.history", () => post("/rpc", { id: 1, method: "chat.history", params: { sessionKey: "user:user-one:ua-a1:a1-c1" } })],
  ["REST chat/inject", () => post("/chat/inject", { role: "user", text: "x", sessionKey: "user:user-one:ua-a1:a1-c1" })],
  ["REST chat/history", () => get("/chat/history?sessionKey=user%3Auser-one%3Aua-a1%3Aa1-c1")],
  ["RPC chat.inject", () => post("/rpc", { id: 1, method: "chat.inject", params: { message: "x", sessionKey: "user:user-one:ua-a1:a1-c1" } })],
  ["RPC chat.abort", () => post("/rpc", { id: 1, method: "chat.abort", params: { sessionKey: "user:user-one:ua-a1:a1-c1" } })],
  ["App Engine", () => post("/agents/default/runs", { text: "x", sessionKey: "user:user-one:ua-a1:a1-c1" })],
];
for (const [label, call] of reserved) {
  const r = await call();
  if (r.status !== 400 || !r.text.includes("reserved_session_key")) F("GU3", `a user: session key from ${label}: ${r.status} ${r.text.slice(0, 200)}`);
}
// The Admin naming a user: key in metadata (#394): a signed request's metadata.sessionKey is dropped, so the turn is the
// Admin's own, in its own session, and never reaches User 1's.
const adminKey = await post("/v1/chat/completions", { model: "mindstone/default", metadata: { sessionKey: "user:user-one:ua-a1:a1-c1" }, messages: [{ role: "user", content: "LEARN-NONE ADMIN-SESSION-PROBE" }] }, who("admin", "user-admin", "r2"));
if (adminKey.status !== 200) F("GU3", `control: the Admin's turn naming a user: key in metadata: ${adminKey.status} ${adminKey.text.slice(0, 200)}`);
if (grepData("ADMIN-SESSION-PROBE").some((f) => f.startsWith("agents/"))) F("GU3", "a user: session key from the Admin metadata reached a User agent's session");
console.log("GU3 ok");
});

// GU6: approvals.
await group("GU6", async () => {
const proposed = await chat("user", "user-one", "mindstone/ua-a1", "a1-c6", "LEARN-PROPOSE keep a note");
if (proposed.status !== 200) F("GU6", `the proposing turn: ${proposed.status}`);
const actions = JSON.parse(readFileSync(join(D, "approvals", "actions.json"), "utf8")).actions;
const mine = actions.find((a) => a.agentId === "ua-a1");
if (!mine) F("GU6", "control: no proposal was recorded for Atlas");
if (mine.ownerKey !== "console:user-one" || mine.status !== "pending") F("GU6", `a User agent proposal has no owner key: ${JSON.stringify(mine)}`);
const list = await get("/admin/approvals?all=1", adminHeaders);
if (list.status !== 200) F("GU6", `control: the Admin list: ${list.status} ${list.text.slice(0, 200)}`);
const listed = JSON.parse(list.text);
if (listed.actions.some((a) => a.id === mine.id) || listed.status.pending !== listed.actions.filter((a) => a.status === "pending").length) F("GU6", "a User agent proposal is listed or counted for the Admin");
const fake = "00000000-0000-4000-8000-000000000000";
const shown = await get(`/admin/approvals/${mine.id}`, adminHeaders);
const shownUnknown = await get(`/admin/approvals/${fake}`, adminHeaders);
if (shown.status !== 404 || shown.text.replace(mine.id, "ID") !== shownUnknown.text.replace(fake, "ID")) F("GU6", `the Admin can see a User agent proposal: ${shown.status} ${shown.text.slice(0, 200)}`);
for (const decision of ["approve", "reject"]) {
  const r = await post(`/admin/approvals/${mine.id}/${decision}`, {}, adminHeaders);
  const u = await post(`/admin/approvals/${fake}/${decision}`, {}, adminHeaders);
  if (r.status !== 404 || r.text.replace(mine.id, "ID") !== u.text.replace(fake, "ID")) F("GU6", `the Admin can ${decision} a User agent proposal: ${r.status} ${r.text.slice(0, 200)}`);
}
// Skill and persona proposals from a User agent turn are never recorded; the Admin turn's are (control).
for (const [marker, kind] of [["LEARN-SKILL", "skill_install"], ["LEARN-PERSONA", "persona_create"]]) {
  await chat("user", "user-one", "mindstone/ua-a1", `a1-${marker}`, `${marker} please`);
  await chat("admin", "user-admin", "mindstone/default", `adm-${marker}`, `${marker} please`);
  const recorded = JSON.parse(readFileSync(join(D, "approvals", "actions.json"), "utf8")).actions.filter((a) => a.kind === kind);
  if (!recorded.some((a) => a.agentId === "default")) F("GU6", `control: the Admin turn recorded no ${kind}`);
  if (recorded.some((a) => a.agentId === "ua-a1")) F("GU6", `a User agent turn recorded a ${kind}`);
}
// A connector mutation (a calendar change) from a User agent turn is never recorded; the Admin turn's is (control).
await chat("user", "user-one", "mindstone/ua-a1", "a1-c7", "LEARN-MUTATE schedule it");
await chat("admin", "user-admin", "mindstone/default", "adm-c7", "LEARN-MUTATE schedule it");
const mutations = JSON.parse(readFileSync(join(D, "approvals", "actions.json"), "utf8")).actions.filter((a) => a.kind === "connector_mutation");
if (!mutations.some((a) => a.agentId === "default")) F("GU6", "control: the Admin turn recorded no connector mutation");
if (mutations.some((a) => a.agentId === "ua-a1")) F("GU6", "a User agent turn recorded a connector mutation");
const still = JSON.parse(readFileSync(join(D, "approvals", "actions.json"), "utf8")).actions.find((a) => a.id === mine.id);
if (still?.status !== "pending" || existsSync(join(D, "memory", "notes", "ua-private.md"))) F("GU6", "a User agent proposal was decided or written by an Admin route");
console.log("GU6 ok");
});

// GU7: /v1/models, each caller's own agents by name.
await group("GU7", async () => {
const models = async (headers) => JSON.parse((await get("/v1/models", headers)).text).data;
const one = await models(who("user", "user-one"));
const names = Object.fromEntries(one.filter((m) => m.id.startsWith("mindstone/ua-")).map((m) => [m.id, m.name]));
if (JSON.stringify(names) !== JSON.stringify({ "mindstone/ua-a1": "Atlas", "mindstone/ua-a2": "Beacon", "mindstone/ua-a3": "Cinder", "mindstone/ua-m1": "Missing" })) F("GU7", `User 1 models: ${JSON.stringify(names)}`);
const two = (await models(who("user", "user-two"))).filter((m) => m.id.startsWith("mindstone/ua-")).map((m) => m.id);
if (JSON.stringify(two) !== JSON.stringify(["mindstone/ua-b1"])) F("GU7", `User 2 models: ${JSON.stringify(two)}`);
for (const [label, headers] of [["the Admin", who("admin", "user-admin")], ["the install", {}]]) {
  if ((await models(headers)).some((m) => m.id.startsWith("mindstone/ua-"))) F("GU7", `${label} is listed User agents`);
}
console.log("GU7 ok");
});

// GU8: the gateway log (T13).
await group("GU8", async () => {
const logs = await get("/admin/logs?lines=500", adminHeaders);
if (logs.status !== 200 || !JSON.parse(logs.text).available) F("GU8", `control: the gateway log: ${logs.status} ${logs.text.slice(0, 200)}`);
for (const mark of ["4417-ZEBRA", "BIKE-7731", "locker code", "PROPOSE-MARK"]) if (logs.text.includes(mark)) F("GU8", `the gateway log holds User message text (${mark})`);
console.log("GU8 ok");
});
if (failedGroups) {
  writeFileSync(join(process.env.UNIT_DIR, "gateway-failed-groups"), String(failedGroups));
  process.exit(1);
}

JS
if [[ "${SMOKE_CONTINUE:-}" == "1" ]]; then node "${UNIT_DIR}/gateway.mjs" || continue_fail "FAIL GU: some groups failed (see above)" "$(cat "${UNIT_DIR}/gateway-failed-groups" 2>/dev/null || echo 1)"; else node "${UNIT_DIR}/gateway.mjs" || fail GU "the gateway phase (see above)"; fi

# GU10: the turn itself gives a User agent's turn its own empty lists. Called directly with tools allowed (no entry
# point does this for a User agent today), an installed skill still never reaches the turn's prompt; the Admin's
# turn, called the same way, is offered it.
cat >"${UNIT_DIR}/components.mjs" <<'JS'
import { mkdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
const { appendTranscriptEntry, writeInstalledMindStoneSkill } = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-core/dist/index.js`);
const { runConfiguredRoute, turnAgentStore } = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-gateway/dist/index.js`);
const { turnCallerOf, INSTALL_CALLER } = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-gateway/dist/user-agents.js`);
const F = (what) => { console.error(`FAIL GU10: ${what}`); process.exit(1); };
const skillsDir = join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, "gu10-skills");
mkdirSync(skillsDir, { recursive: true });
writeInstalledMindStoneSkill(skillsDir, { id: "gu10skill", label: "Gu10skill", description: "GU10-SKILL-DESC does things", whenToUse: ["asked"], outputs: [], safetyNotes: [], origin: "custom" }, "GU10-SKILL-BODY");
const config = { ...JSON.parse(readFileSync(process.env.CONFIG, "utf8")), skills: { dir: skillsDir } };
const promptOf = (probe) => readFileSync(process.env.STUB_LEARNING_RECORD, "utf8").split("\n").filter(Boolean).map((l) => JSON.parse(l)).filter((r) => r.role === "chat" && r.prompt?.includes(probe)).at(-1)?.prompt;
for (const [label, agentId, caller, audience, sessionKey, probe] of [
  ["a User agent turn", "ua-a2", turnCallerOf({ userId: "user-one", userRole: "user" }, true), "agent_owner", "user:user-one:ua-a2:gu10", "GU10-USER-PROBE"],
  ["control: the Admin turn", "default", INSTALL_CALLER, "owner", "agent:default:gu10", "GU10-ADMIN-PROBE"],
]) {
  const store = turnAgentStore(agentId, config, caller);
  if (!store.ok) F(`${label}: no store`);
  appendTranscriptEntry({ sessionKey, agentId, role: "user", text: `LEARN-NONE ${probe}`, source: "smoke" }, { paths: store.paths });
  const routed = await runConfiguredRoute({ sessionKey, agentId, agentPaths: store.paths, audience, toolsAllowed: true, config });
  if (routed.status !== 200) F(`${label}: ${routed.status} ${JSON.stringify(routed.body).slice(0, 300)}`);
  const prompt = promptOf(probe);
  if (!prompt) F(`${label}: the turn reached no model`);
  const offered = prompt.includes("GU10-SKILL-DESC");
  if (audience === "agent_owner" && offered) F("a User agent turn was offered an installed skill");
  if (audience === "owner" && !offered) F("control: the Admin turn was not offered the installed skill");
}
console.log("GU10 ok");
process.exit(0);
JS
if [[ "${SMOKE_CONTINUE:-}" == "1" ]]; then node "${UNIT_DIR}/components.mjs" || continue_fail "FAIL GU10: (see above)"; else node "${UNIT_DIR}/components.mjs" || fail GU10 "turn components (see above)"; fi

# GU11: the turn checks a User agent's model itself, as well as the two entry points: called directly, an agent whose
# model Pi doesn't know is answered readably, and no model is asked (Pi would run another one).
cat >"${UNIT_DIR}/model.mjs" <<'JS'
import { readFileSync } from "node:fs";
const { appendTranscriptEntry } = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-core/dist/index.js`);
const { runConfiguredRoute, turnAgentStore } = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-gateway/dist/index.js`);
const { turnCallerOf, unavailableUserAgentModelText } = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-gateway/dist/user-agents.js`);
const F = (what) => { console.error(`FAIL GU11: ${what}`); process.exit(1); };
const config = JSON.parse(readFileSync(process.env.CONFIG, "utf8"));
const chatsWith = (probe) => readFileSync(process.env.STUB_LEARNING_RECORD, "utf8").split("\n").filter(Boolean).map((l) => JSON.parse(l)).filter((r) => r.role === "chat" && r.prompt?.includes(probe));
const one = turnCallerOf({ userId: "user-one", userRole: "user" }, true);
for (const [agentId, probe] of [["ua-m1", "GU11-MISSING-PROBE"], ["ua-a2", "GU11-KNOWN-PROBE"]]) {
  const store = turnAgentStore(agentId, config, one);
  if (!store.ok) F(`${agentId}: no store`);
  const sessionKey = `user:user-one:${agentId}:gu11`;
  appendTranscriptEntry({ sessionKey, agentId, role: "user", text: `LEARN-NONE ${probe}`, source: "smoke" }, { paths: store.paths });
  const routed = await runConfiguredRoute({ sessionKey, agentId, agentPaths: store.paths, audience: "agent_owner", config });
  if (agentId === "ua-m1") {
    if (routed.status !== 409 || routed.body?.code !== "model_unavailable" || routed.body?.error !== unavailableUserAgentModelText("stub/missing")) F(`a model Pi doesn't know, called directly: ${routed.status} ${JSON.stringify(routed.body).slice(0, 300)}`);
    if (chatsWith(probe).length) F(`a model Pi doesn't know, called directly: ran on ${chatsWith(probe).map((r) => r.model).join(", ")}`);
  } else if (routed.status !== 200 || chatsWith(probe).length !== 1) F(`control: a model Pi knows, called directly: ${routed.status} ${JSON.stringify(routed.body).slice(0, 300)}`);
}
console.log("GU11 ok");
process.exit(0);
JS
if [[ "${SMOKE_CONTINUE:-}" == "1" ]]; then node "${UNIT_DIR}/model.mjs" || continue_fail "FAIL GU11: (see above)"; else node "${UNIT_DIR}/model.mjs" || fail GU11 "the model check in the turn (see above)"; fi

# GU12: data classification still decides a User agent's turn. The agent's model is fixed, except where a
# classification route sends restricted content to its configured model: a turn holding a card number (Confidential,
# above the agent's model's clearance) runs on the route's model; a plain turn runs on the agent's own; the record keeps
# its model.
cat >"${UNIT_DIR}/classified.mjs" <<'JS'
import { readFileSync } from "node:fs";
import { join } from "node:path";
const { appendTranscriptEntry } = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-core/dist/index.js`);
const { runConfiguredRoute, turnAgentStore } = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-gateway/dist/index.js`);
const { turnCallerOf } = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-gateway/dist/user-agents.js`);
const F = (what) => { console.error(`FAIL GU12: ${what}`); process.exit(1); };
const base = JSON.parse(readFileSync(process.env.CONFIG, "utf8"));
const config = { ...base, classification: {
  enabled: true,
  models: { clearance: [{ match: "stub/other", level: "restricted" }, { match: "*", level: "internal" }] },
  outcomes: { confidential: { uncleared: "route", routeTo: ["stub/other"] } },
} };
const chatsWith = (probe) => readFileSync(process.env.STUB_LEARNING_RECORD, "utf8").split("\n").filter(Boolean).map((l) => JSON.parse(l)).filter((r) => r.role === "chat" && r.prompt?.includes(probe));
const one = turnCallerOf({ userId: "user-one", userRole: "user" }, true);
const store = turnAgentStore("ua-a2", config, one);
if (!store.ok) F("ua-a2: no store");
// The plain turn first: a later turn in this agent can recall the card turn, which raises its level too.
for (const [conversation, text, probe, want] of [["gu12-plain", "LEARN-NONE a plain question", "GU12-PLAIN-PROBE", "chat"], ["gu12-card", "LEARN-NONE pay with 4111 1111 1111 1111", "GU12-CARD-PROBE", "other"]]) {
  const sessionKey = `user:user-one:ua-a2:${conversation}`;
  appendTranscriptEntry({ sessionKey, agentId: "ua-a2", role: "user", text: `${text} ${probe}`, source: "smoke" }, { paths: store.paths });
  const routed = await runConfiguredRoute({ sessionKey, agentId: "ua-a2", agentPaths: store.paths, audience: "agent_owner", config });
  const ran = chatsWith(probe).map((r) => r.model);
  if (routed.status !== 200 || ran.length !== 1 || ran[0] !== want) F(`${conversation}: want one call on ${want}, got ${routed.status} on [${ran.join(", ")}] ${JSON.stringify(routed.body).slice(0, 200)}`);
}
const record = JSON.parse(readFileSync(join(process.env.DATA, "agents", "index.json"), "utf8")).agents.find((a) => a.id === "ua-a2");
if (record?.model !== "stub/chat") F(`the route changed the agent's model: ${record?.model}`);
console.log("GU12 ok");
process.exit(0);
JS
if [[ "${SMOKE_CONTINUE:-}" == "1" ]]; then node "${UNIT_DIR}/classified.mjs" || continue_fail "FAIL GU12: (see above)"; else node "${UNIT_DIR}/classified.mjs" || fail GU12 "a classification route on a User agent's turn (see above)"; fi

# --- GU9: no model to run on (a version 1 record, no routing.defaultModel) ---
kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; unset gateway_pid
python3 - <<'PY'
import json, os
p = os.environ["CONFIG"]
d = os.environ["DATA"]
c = json.load(open(p))
c["routing"].pop("defaultModel", None)
json.dump(c, open(p, "w"), indent=2)
json.dump({"version": 1, "agents": [{"id": "ua-n1", "ownerKey": "console:user-one", "name": "Nomodel", "createdAt": "2026-12-11T00:00:00Z"}]}, open(d + "/agents/index.json", "w"))
PY
start_gateway GU9
cat >"${UNIT_DIR}/nomodel.mjs" <<'JS'
import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { signFor } from "./identity.mjs";
const F = (what) => { console.error(`FAIL GU9: ${what}`); process.exit(1); };
// (GU9 is one group: SMOKE_CONTINUE needs nothing more here.)
const headers = { authorization: `Bearer ${process.env.UA_GATEWAY_TOKEN}`, "content-type": "application/json", "x-mindstone-user-role": "user", "x-mindstone-user-id": "user-one", "x-mindstone-conversation-id": "n1-c1" };
const chats = () => readFileSync(process.env.STUB_LEARNING_RECORD, "utf8").split("\n").filter(Boolean).filter((l) => JSON.parse(l).role === "chat").length;
const before = chats();
for (const [path, body] of [["/v1/chat/completions", { model: "mindstone/ua-n1", messages: [{ role: "user", content: "LEARN-NONE hello" }] }], ["/v1/responses", { model: "mindstone/ua-n1", input: "LEARN-NONE hello" }]]) {
  const text0 = JSON.stringify(body);
  const res = await fetch(process.env.BASE + path, { method: "POST", headers: signFor("POST", path, text0, headers), body: text0 });
  const text = await res.text();
  if (res.status !== 200 || !text.includes("This agent has no model to run on")) F(`${path}: ${res.status} ${text.slice(0, 300)}`);
}
if (chats() !== before) F("an agent with no model ran on a model");
if (existsSync(join(process.env.DATA, "agents", "ua-n1", "transcripts"))) F("an agent with no model stored a message");
console.log("GU9 ok");
JS
if [[ "${SMOKE_CONTINUE:-}" == "1" ]]; then node "${UNIT_DIR}/nomodel.mjs" || continue_fail "FAIL GU9: (see above)"; else node "${UNIT_DIR}/nomodel.mjs" || fail GU9 "no model (see above)"; fi

# --- GU14: a User agent's own alias with no routing.defaultModel (#638) ---
# The alias then resolves to itself (mindstone/<ua-id>), which no provider has: it still names the agent, whose own model
# answers. Still no routing.defaultModel (GU9's config); the agent has a model of its own.
kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; unset gateway_pid
python3 - <<'PY2'
import json, os
d = os.environ["DATA"]
json.dump({"version": 2, "agents": [{"id": "ua-n2", "ownerKey": "console:user-one", "name": "Ownmodel", "description": "", "model": "stub/chat", "rankedRecall": True, "enabledPersonas": [], "skills": [], "sandbox": None, "createdAt": "2026-12-11T00:00:00Z", "updatedAt": "2026-12-11T00:00:00Z"}]}, open(d + "/agents/index.json", "w"))
os.makedirs(d + "/agents/ua-n2", exist_ok=True)
PY2
start_gateway GU14
cat >"${UNIT_DIR}/ownalias.mjs" <<'JS'
import { readFileSync } from "node:fs";
import { signFor } from "./identity.mjs";
const F = (what) => { console.error(`FAIL GU14: ${what}`); process.exit(1); };
// (GU14 is one group: SMOKE_CONTINUE needs nothing more here.)
const headers = { authorization: `Bearer ${process.env.UA_GATEWAY_TOKEN}`, "content-type": "application/json", "x-mindstone-user-role": "user", "x-mindstone-user-id": "user-one", "x-mindstone-conversation-id": "n2-c1" };
const chats = () => readFileSync(process.env.STUB_LEARNING_RECORD, "utf8").split("\n").filter(Boolean).filter((l) => JSON.parse(l).role === "chat").length;
const before = chats();
const body = JSON.stringify({ model: "mindstone/ua-n2", messages: [{ role: "user", content: "LEARN-NONE hello" }] });
const res = await fetch(process.env.BASE + "/v1/chat/completions", { method: "POST", headers: signFor("POST", "/v1/chat/completions", body, headers), body });
const text = await res.text();
if (res.status !== 200 || text.includes("isn't available")) F(`expected the agent's answer, got ${res.status} ${text.replace(/\s*\n\s*/g, " ").slice(0, 300)}`);
if (chats() !== before + 1) F(`expected one model request, got ${chats() - before}`);
console.log("GU14 ok");
JS
if [[ "${SMOKE_CONTINUE:-}" == "1" ]]; then node "${UNIT_DIR}/ownalias.mjs" || continue_fail "FAIL GU14: (see above)"; else node "${UNIT_DIR}/ownalias.mjs" || fail GU14 "a User agent's own alias (see above)"; fi

# --- GU13: an unconfigured install (no routing mode, #561), Users' agents on ---
# The order in the turn: the ownership 404s, then setup-incomplete, then the model lock. Someone who doesn't own the agent
# learns nothing (not even "not set up"), and an unconfigured install never answers with a model 409.
kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; unset gateway_pid
python3 - <<'PY'
import json, os
p = os.environ["CONFIG"]
d = os.environ["DATA"]
c = json.load(open(p))
c["routing"] = {"mode": "placeholder", "defaultAgentId": "default"}
json.dump(c, open(p, "w"), indent=2)
def rec(i, owner, name, model):
    return {"id": i, "ownerKey": owner, "name": name, "description": "", "model": model, "rankedRecall": True, "enabledPersonas": [], "skills": [], "sandbox": None, "createdAt": "2026-12-11T00:00:00Z", "updatedAt": "2026-12-11T00:00:00Z"}
json.dump({"version": 2, "agents": [rec("ua-a2", "console:user-one", "Beacon", "stub/chat"), rec("ua-b1", "console:user-two", "Delta", "stub/chat"), rec("ua-m1", "console:user-one", "Missing", "stub/missing")]}, open(d + "/agents/index.json", "w"))
for i in ["ua-a2", "ua-b1", "ua-m1"]:
    os.makedirs(d + "/agents/" + i, exist_ok=True)
PY
start_gateway GU13
cat >"${UNIT_DIR}/unconfigured.mjs" <<'JS'
import { createHash } from "node:crypto";
import { existsSync, readdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { join, relative } from "node:path";
import { signFor } from "./identity.mjs";
const { SETUP_INCOMPLETE_STATUS, SETUP_INCOMPLETE_USER_TEXT } = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-core/dist/index.js`);
const { runConfiguredRoute, turnAgentStore } = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-gateway/dist/index.js`);
const { turnCallerOf, unavailableUserAgentModelText, NO_USER_AGENT_MODEL_TEXT } = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-gateway/dist/user-agents.js`);
const F = (what) => { console.error(`FAIL GU13: ${what}`); process.exit(1); };
// (GU13 is one group: SMOKE_CONTINUE needs nothing more here.)
const D = process.env.DATA;
const config = JSON.parse(readFileSync(process.env.CONFIG, "utf8"));
const auth = { authorization: `Bearer ${process.env.UA_GATEWAY_TOKEN}`, "content-type": "application/json" };
const who = (user, conv) => ({ "x-mindstone-user-role": "user", "x-mindstone-user-id": user, "x-mindstone-conversation-id": conv });
const post = async (path, body, headers) => { const text = JSON.stringify(body); const res = await fetch(process.env.BASE + path, { method: "POST", headers: signFor("POST", path, text, { ...auth, ...headers }), body: text }); return { status: res.status, text: await res.text() }; };
const chats = () => readFileSync(process.env.STUB_LEARNING_RECORD, "utf8").split("\n").filter(Boolean).filter((l) => JSON.parse(l).role === "chat").length;
const walk = (dir, out = []) => { if (!existsSync(dir)) return out; for (const name of readdirSync(dir)) { const p = join(dir, name); const s = statSync(p, { throwIfNoEntry: false }); if (!s) continue; if (s.isDirectory()) walk(p, out); else out.push(p); } return out; };
const hashes = (dir) => Object.fromEntries(walk(dir).sort().map((f) => [relative(D, f), createHash("sha256").update(readFileSync(f)).digest("hex")]));
const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
const entriesOf = (agent, sessionKey) => {
  const file = join(D, "agents", agent, "transcripts", `${Buffer.from(sessionKey).toString("base64url")}.jsonl`);
  return existsSync(file) ? readFileSync(file, "utf8").split("\n").filter(Boolean).map((l) => JSON.parse(l)) : [];
};
const stubBefore = chats();
// Everything outside ua-a2's own store: the default store and every other agent's.
const outsideA2 = () => Object.fromEntries(Object.entries(hashes(D)).filter(([k]) => !k.startsWith("agents/ua-a2/") && !k.startsWith("gateway/") && !k.startsWith("logs/")));
const outsideBefore = outsideA2();

// (a) The owner chatting with their own agent: 200 with the User setup line, in the chat itself.
const owned = await post("/v1/chat/completions", { model: "mindstone/ua-a2", messages: [{ role: "user", content: "GU13-OWNER hello" }] }, who("user-one", "gu13-a"));
if (owned.status !== 200) F(`the owner's turn on an unconfigured install: ${owned.status} ${owned.text.slice(0, 300)}`);
if (JSON.parse(owned.text).choices?.[0]?.message?.content !== SETUP_INCOMPLETE_USER_TEXT) F(`the owner was not answered with the User setup line: ${owned.text.slice(0, 300)}`);
const ownedEntries = entriesOf("ua-a2", "user:user-one:ua-a2:gu13-a");
if (!ownedEntries.some((e) => e.role === "user" && String(e.text).includes("GU13-OWNER"))) F("the owner's message is not in the agent's own store");
if (!ownedEntries.some((e) => e.metadata?.event === "setup_incomplete")) F("the setup-incomplete event is not in the agent's own store");
if (!same(outsideA2(), outsideBefore)) F("the owner's turn wrote outside the agent's own store");
// The responses endpoint: 503 setup_incomplete, with the same User line.
const ownedResp = await post("/v1/responses", { model: "mindstone/ua-a2", input: "GU13-OWNER hello again" }, who("user-one", "gu13-a2"));
const respErr = (() => { try { return JSON.parse(ownedResp.text).error; } catch { return undefined; } })();
if (ownedResp.status !== SETUP_INCOMPLETE_STATUS || respErr?.code !== "setup_incomplete" || respErr?.message !== SETUP_INCOMPLETE_USER_TEXT) F(`the owner's responses turn: ${ownedResp.status} ${ownedResp.text.slice(0, 300)}`);

// (b) Another User naming that agent: the same bytes as an unknown "ua-" id, and nothing stored in the agent's store.
const a2Before = hashes(join(D, "agents", "ua-a2"));
for (const [path, body] of [["/v1/chat/completions", (m) => ({ model: m, messages: [{ role: "user", content: "GU13-OTHER hello" }] })], ["/v1/responses", (m) => ({ model: m, input: "GU13-OTHER hello" })]]) {
  const other = await post(path, body("mindstone/ua-a2"), who("user-two", "gu13-b"));
  const unknown = await post(path, body("mindstone/ua-zz9"), who("user-two", "gu13-b"));
  if (unknown.status !== 404) F(`control: ${path}, an unknown ua- id: ${unknown.status} ${unknown.text.slice(0, 200)}`);
  if (other.status !== 404 || other.text !== unknown.text) F(`${path}, another User naming the agent: ${other.status} ${other.text.slice(0, 200)} (unknown id: ${unknown.text.slice(0, 200)})`);
}
if (!same(hashes(join(D, "agents", "ua-a2")), a2Before)) F("another User's request stored something under agents/ua-a2/");
// The turn called directly, with the agent's store, for anyone but its owner: the unknown-id refusal, not setup-incomplete.
const one = turnCallerOf({ userId: "user-one", userRole: "user" }, true);
const a2 = turnAgentStore("ua-a2", config, one);
if (!a2.ok) F("control: the owner has no store for ua-a2");
const unknownDirect = await runConfiguredRoute({ sessionKey: "agent:ua-zz9:gu13", agentId: "ua-zz9", audience: "agent_owner", config });
if (unknownDirect.status !== 404) F(`control: an unknown ua- id, called directly: ${JSON.stringify(unknownDirect)}`);
for (const [label, agentId, audience] of [["another User's turn on that agent, called directly", "ua-a2", "owner"], ["another agent's id on that store, called directly", "ua-b1", "agent_owner"]]) {
  const routed = await runConfiguredRoute({ sessionKey: "user:user-two:ua-a2:gu13", agentId, agentPaths: a2.paths, audience, config });
  if (!same(routed, unknownDirect)) F(`${label}: ${JSON.stringify(routed)} (an unknown id: ${JSON.stringify(unknownDirect)})`);
}
if (!same(hashes(join(D, "agents", "ua-a2")), a2Before)) F("a refused direct turn stored something under agents/ua-a2/");

// (c) An agent whose model the install lacks: the setup line, not the unavailable-model text.
const missing = await post("/v1/chat/completions", { model: "mindstone/ua-m1", messages: [{ role: "user", content: "GU13-MISSING hello" }] }, who("user-one", "gu13-c"));
const missingText = missing.status === 200 ? JSON.parse(missing.text).choices?.[0]?.message?.content : undefined;
if (missingText !== SETUP_INCOMPLETE_USER_TEXT || missing.text.includes(unavailableUserAgentModelText("stub/missing"))) F(`an agent whose model is missing, on an unconfigured install: ${missing.status} ${missing.text.slice(0, 300)}`);
const m1 = turnAgentStore("ua-m1", config, one);
if (!m1.ok) F("control: the owner has no store for ua-m1");
const missingDirect = await runConfiguredRoute({ sessionKey: "user:user-one:ua-m1:gu13", agentId: "ua-m1", agentPaths: m1.paths, audience: "agent_owner", config });
if (missingDirect.routed !== false || missingDirect.status !== SETUP_INCOMPLETE_STATUS) F(`an agent whose model is missing, called directly on an unconfigured install: ${JSON.stringify(missingDirect)}`);
// An agent with no model at all (a version 1 record, no routing.defaultModel), called directly: setup-incomplete, not the
// no-model 409; the same agent on a configured install gets the 409 (the control).
writeFileSync(join(D, "agents", "index.json"), JSON.stringify({ version: 1, agents: [{ id: "ua-n1", ownerKey: "console:user-one", name: "Nomodel", createdAt: "2026-12-11T00:00:00Z" }] }));
const n1 = turnAgentStore("ua-n1", config, one);
if (!n1.ok) F("control: the owner has no store for ua-n1");
const noModel = await runConfiguredRoute({ sessionKey: "user:user-one:ua-n1:gu13", agentId: "ua-n1", agentPaths: n1.paths, audience: "agent_owner", config });
if (noModel.routed !== false || noModel.status !== SETUP_INCOMPLETE_STATUS || JSON.stringify(noModel).includes(NO_USER_AGENT_MODEL_TEXT)) F(`an agent with no model on an unconfigured install: ${JSON.stringify(noModel)}`);
const configured = { ...config, routing: { ...config.routing, mode: "mock" } };
const noModelConfigured = await runConfiguredRoute({ sessionKey: "user:user-one:ua-n1:gu13", agentId: "ua-n1", agentPaths: n1.paths, audience: "agent_owner", config: configured });
if (noModelConfigured.status !== 409 || noModelConfigured.body?.code !== "no_model") F(`control: an agent with no model on a configured install: ${JSON.stringify(noModelConfigured)}`);
// The same no-model agent over HTTP: the entry points skip their model check on an unconfigured install, so the owner
// gets the setup line (200 from the Console, 503 on responses), never "no model to run on".
const noModelChat = await post("/v1/chat/completions", { model: "mindstone/ua-n1", messages: [{ role: "user", content: "GU13-NOMODEL hello" }] }, who("user-one", "gu13-n"));
const noModelChatText = noModelChat.status === 200 ? JSON.parse(noModelChat.text).choices?.[0]?.message?.content : undefined;
if (noModelChatText !== SETUP_INCOMPLETE_USER_TEXT || noModelChat.text.includes(NO_USER_AGENT_MODEL_TEXT)) F(`a no-model agent over HTTP on an unconfigured install, chat completions: ${noModelChat.status} ${noModelChat.text.slice(0, 300)}`);
const noModelResp = await post("/v1/responses", { model: "mindstone/ua-n1", input: "GU13-NOMODEL hello" }, who("user-one", "gu13-n2"));
const noModelRespErr = (() => { try { return JSON.parse(noModelResp.text).error; } catch { return undefined; } })();
if (noModelResp.status !== SETUP_INCOMPLETE_STATUS || noModelRespErr?.code !== "setup_incomplete" || noModelRespErr?.message !== SETUP_INCOMPLETE_USER_TEXT) F(`a no-model agent over HTTP on an unconfigured install, responses: ${noModelResp.status} ${noModelResp.text.slice(0, 300)}`);

if (chats() !== stubBefore) F(`the model stub was asked on an unconfigured install (${chats() - stubBefore} calls)`);
console.log("GU13 ok");
process.exit(0);
JS
if [[ "${SMOKE_CONTINUE:-}" == "1" ]]; then node "${UNIT_DIR}/unconfigured.mjs" || continue_fail "FAIL GU13: (see above)"; if [[ "${continue_failed}" -gt 0 ]]; then echo "User agents smoke test failed (SMOKE_CONTINUE): ${continue_failed} group(s) failed (named in the FAIL lines above)."; exit 1; fi; echo "User agents smoke test finished (SMOKE_CONTINUE): every group passed."; exit 0; fi
node "${UNIT_DIR}/unconfigured.mjs" || fail GU13 "an unconfigured install (see above)"

echo "User agents smoke test passed."
