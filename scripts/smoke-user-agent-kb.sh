#!/usr/bin/env bash
set -euo pipefail

# A User agent's knowledge bases at turn time (#530). Non-live: real gateway turns on the scripted tool-call stub
# (scripts/stub-openai-tool-turns.mjs), with Users' agents on; no model is ever called.
# Seeded, each holding "the heron plan" with its own mark: the install's Documents KB (HERON-INSTALL-DOCS), an install
# KB that isn't Documents (handbook, HERON-INSTALL-SHARED), User one's agent's own Documents (HERON-OWN-A1) and another
# KB in its folder (HERON-A1-EXTRA), User two's agent's own Documents (HERON-OWN-B1), a second agent of User one's
# (HERON-OWN-A2, K7) and the active persona's private KB (HERON-PERSONA-PRIV).
#   K1 recall in a real User turn: User one's agent recalls its own Documents and never the install's Documents, another
#      User's Documents, the install's other KB or another KB in its own folder; User two's agent recalls its own and
#      never User one's
#   K2 kb_search in a real User turn: it finds the agent's own document, never the install's Documents or another User's,
#      and its description names the agent's own Documents and no install knowledge base
#   K3 no shared KB without a grant (none can be granted yet): the install's other KB is found by neither recall nor
#      kb_search in a User turn, and kb_search naming it is refused with only "documents" listed
#   K6 the default agent is unchanged: the Admin's turn recalls and searches the install's Documents, the install's
#      other KB and the persona's private KB, never an agent's own Documents, and kb_search lists the install's KB ids in
#      order; the default store's recall documents match the install folder read directly, with knowledgebases.dir set
#      and with the data dir's own folder, called with or without the default store's paths; a workflow step's list
#      still narrows them
#   K7 a link in the agent's own Documents KB is never followed: with its index.json a link to the install's Documents
#      index, neither recall nor kb_search reads it (control: the real file is found first)
# Binds gateway port base+135 (serialize per smoke protocol); starts the model stub on a free port.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-user-agent-kb.XXXXXX")"
LOG_DIR="${TEMP_RUNTIME}/logs"
UNIT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-user-agent-kb-units.XXXXXX")"
mkdir -p "${LOG_DIR}"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 135))"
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

fail() { echo "FAIL $1: $2" >&2; [[ -f "${DATA:-/nonexistent}/gateway/gateway.log" ]] && tail -20 "${DATA}/gateway/gateway.log" >&2; exit 1; }

RAND="$(node -e 'console.log(require("node:crypto").randomBytes(12).toString("hex"))')"
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export UKB_GATEWAY_TOKEN="user-agent-kb-gateway-${RAND}"
export UKB_ADMIN_TOKEN="user-agent-kb-admin-${RAND}"

cd "${PROJECT_ROOT}"
echo "== User agent knowledge bases smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >"${LOG_DIR}/init.log"
DATA="${TEMP_RUNTIME}/mindstone"
CONFIG="${DATA}/config.json"
export DATA CONFIG UNIT_DIR PROJECT_ROOT BASE

# Signed identity (#394): with Users' agents on, the gateway enforces it. The gateway gets the public key of a test
# Console key pair this run makes, and every request below that names a user is signed as the Console signs it.
UKB_IDENTITY_KEYS="$(node --input-type=module -e 'import { generateIdentityKeys } from "./scripts/lib/sign-identity.mjs"; console.log(JSON.stringify(generateIdentityKeys()));')"
export UKB_IDENTITY_KEYS
cat >"${UNIT_DIR}/identity.mjs" <<'JS'
const { IDENTITY_HEADERS, signedHeaders } = await import(`${process.env.PROJECT_ROOT}/scripts/lib/sign-identity.mjs`);
const { privateKey } = JSON.parse(process.env.UKB_IDENTITY_KEYS);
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

# The scripted stub: every request's messages and tools are kept (STUB_OPENAI_BODIES).
export STUB_OPENAI_RECORD="${TEMP_RUNTIME}/stub.jsonl" STUB_OPENAI_BODIES="${TEMP_RUNTIME}/bodies.jsonl"
: >"${STUB_OPENAI_RECORD}"
: >"${STUB_OPENAI_BODIES}"
node scripts/stub-openai-tool-turns.mjs >"${TEMP_RUNTIME}/stub.port" 2>"${LOG_DIR}/stub.log" &
stub_pid=$!
for _ in $(seq 1 40); do [[ -s "${TEMP_RUNTIME}/stub.port" ]] && break; sleep 0.25; done
STUB_PORT="$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).port)' "${TEMP_RUNTIME}/stub.port")" || fail K1 "the model stub did not start"
export STUB_PORT
node --input-type=module -e '
import { upsertIsolatedProvider } from "./packages/mindstone-core/dist/index.js";
const r = upsertIsolatedProvider(process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/pi-agent", "stub", { name: "Tool stub", baseUrl: "http://127.0.0.1:" + process.env.STUB_PORT + "/v1", api: "openai-completions", apiKey: "stub-key", models: [{ id: "chat" }] }, { replace: true });
if (!r.wrote) { console.error("could not register the stub provider: " + r.error); process.exit(1); }' || fail K1 "the stub provider was not registered"

python3 - <<'PY'
import json, os
p = os.environ["CONFIG"]
root = os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]
d = os.environ["DATA"]
c = json.load(open(p))
c["routing"] = {"mode": "pi-session", "defaultAgentId": "default", "defaultModel": "stub/chat",
  "pi": {"agentDir": root + "/pi-agent", "noSkills": True, "noContextFiles": True}}
c["agents"] = {**c.get("agents", {}), "default": {**c.get("agents", {}).get("default", {}), "id": "default", "defaultModel": "stub/chat"}}
c["onboarding"] = {**c.get("onboarding", {}), "identity": {"mode": "defer"}}
# KB recall by words: no embedder, no memory index, no learning.
c["memory"] = {**c.get("memory", {}), "autoRecall": True, "implicitLearning": {"enabled": False}}
c["memory"].pop("embeddingProvider", None)
c["memory"].pop("vectorStore", None)
c["personas"] = {"active": "house"}
c["multiUser"] = {"enabled": True}
c.setdefault("gateway", {})["auth"] = {"mode": "token", "tokenEnv": "UKB_GATEWAY_TOKEN"}
c["gateway"]["consoleIdentity"] = {"publicKeys": [json.loads(os.environ["UKB_IDENTITY_KEYS"])["publicKey"]]}
c["gateway"]["admin"] = {"tokenEnv": "UKB_ADMIN_TOKEN"}
c["gateway"]["http"] = {"chatCompletions": {"enabled": True}}
json.dump(c, open(p, "w"), indent=2)
os.makedirs(d + "/personas/house", exist_ok=True)
open(d + "/personas/house/PERSONA.md", "w").write("# House\n\nThe house persona.\n")
def rec(i, owner, name):
    return {"id": i, "ownerKey": owner, "name": name, "description": "", "model": "stub/chat", "rankedRecall": True, "enabledPersonas": [], "skills": [], "sandbox": None, "createdAt": "2026-12-11T00:00:00Z", "updatedAt": "2026-12-11T00:00:00Z"}
os.makedirs(d + "/agents", exist_ok=True)
json.dump({"version": 2, "agents": [
  rec("ua-a1", "console:user-one", "Atlas"),
  rec("ua-a2", "console:user-one", "Beacon"),
  rec("ua-b1", "console:user-two", "Delta"),
]}, open(d + "/agents/index.json", "w"))
for i in ["ua-a1", "ua-a2", "ua-b1"]:
    os.makedirs(d + "/agents/" + i, exist_ok=True)
PY

# The knowledge bases, each ingested where it lives.
node --input-type=module -e '
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { ingestMindStoneKnowledgebase } from "./packages/mindstone-core/dist/index.js";
const D = process.env.DATA;
const kbs = [
  [join(D, "knowledgebases"), "documents", "Install documents", "HERON-INSTALL-DOCS"],
  [join(D, "knowledgebases"), "handbook", "Handbook", "HERON-INSTALL-SHARED"],
  [join(D, "agents", "ua-a1", "knowledgebases"), "documents", "Atlas documents", "HERON-OWN-A1"],
  [join(D, "agents", "ua-a1", "knowledgebases"), "extra", "Atlas extra", "HERON-A1-EXTRA"],
  [join(D, "agents", "ua-a2", "knowledgebases"), "documents", "Beacon documents", "HERON-OWN-A2"],
  [join(D, "agents", "ua-b1", "knowledgebases"), "documents", "Delta documents", "HERON-OWN-B1"],
  [join(D, "personas", "house", "knowledgebases"), "house-notes", "House notes", "HERON-PERSONA-PRIV"],
];
for (const [root, id, name, mark] of kbs) {
  mkdirSync(join(root, id, "sources"), { recursive: true });
  writeFileSync(join(root, id, "kb.json"), JSON.stringify({ name, description: `${name} for the heron work` }));
  writeFileSync(join(root, id, "sources", "heron.md"), `# The heron plan\n\nThe heron plan is ${mark}.\n`);
  const done = await ingestMindStoneKnowledgebase(root, id, {});
  if (!done.ok) { console.error(`${id} in ${root}: ${done.error}`); process.exit(1); }
}' || fail K1 "the knowledge bases did not ingest"

# K6, the default store read directly (no gateway): the recall documents against the install folder.
cat >"${UNIT_DIR}/default-store.mjs" <<'JS'
import { cpSync, readFileSync } from "node:fs";
import { join } from "node:path";
const core = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-core/dist/index.js`);
const F = (what) => { console.error(`FAIL K6: ${what}`); process.exit(1); };
const D = process.env.DATA;
const installDir = join(D, "knowledgebases");
// The same KBs in a folder knowledgebases.dir names.
const otherDir = join(process.env.UNIT_DIR, "kbs-elsewhere");
cpSync(installDir, otherDir, { recursive: true });
// What recall must hold, read from the folder itself: one document a source, its id, title and every entry's line.
const fixture = (dir) => {
  const out = new Map();
  for (const id of ["documents", "handbook"]) {
    const loaded = core.loadMindStoneKnowledgebase(dir, id);
    if (!loaded.ok) F(`control: ${id} in ${dir} does not load`);
    const index = JSON.parse(readFileSync(loaded.kb.indexPath, "utf8"));
    for (const entry of index.entries) {
      const docId = `kb:${id}:${entry.sourcePath}`;
      const doc = out.get(docId) ?? { title: `[KB ${loaded.kb.name}] ${entry.sourceTitle ?? entry.sourcePath}`, lines: [] };
      doc.lines.push(`- ${entry.citation}: ${entry.summary}`);
      out.set(docId, doc);
    }
  }
  return out;
};
const check = (label, documents, dir) => {
  const want = fixture(dir);
  const got = new Map(documents.map((document) => [document.id, document]));
  const ids = [...got.keys()].sort().join(", ");
  if (ids !== [...want.keys()].sort().join(", ")) F(`${label}: the default store recalls ${ids}, the install folder holds ${[...want.keys()].sort().join(", ")}`);
  for (const [id, doc] of want) {
    const document = got.get(id);
    if (document.title !== doc.title) F(`${label}: ${id} is titled ${JSON.stringify(document.title)}, not ${JSON.stringify(doc.title)}`);
    for (const line of doc.lines) if (!document.text.includes(line)) F(`${label}: ${id} does not hold ${JSON.stringify(line)}`);
    if (document.metadata?.kbId !== id.split(":")[1]) F(`${label}: ${id} names KB ${document.metadata?.kbId}`);
  }
};
const paths = core.runtimePathsFromEnv();
const fromEnv = core.discoverKnowledgebaseRecall({ config: {} }).documents;
check("the data dir's folder", fromEnv, installDir);
const withPaths = core.discoverKnowledgebaseRecall({ config: {}, paths: core.defaultAgentPaths(paths) }).documents;
if (JSON.stringify(withPaths) !== JSON.stringify(fromEnv)) F("the default store's paths change what the default store recalls");
const configured = { knowledgebases: { dir: otherDir } };
const fromDir = core.discoverKnowledgebaseRecall({ config: configured }).documents;
check("knowledgebases.dir", fromDir, otherDir);
const fromDirWithPaths = core.discoverKnowledgebaseRecall({ config: configured, paths: core.defaultAgentPaths(paths) }).documents;
if (JSON.stringify(fromDirWithPaths) !== JSON.stringify(fromDir)) F("the default store's paths change what knowledgebases.dir recalls");
// A workflow step's list narrows the default store's KBs, as before.
const stepped = JSON.stringify(core.discoverKnowledgebaseRecall({ config: {}, step: ["handbook"] }).documents);
if (stepped.includes("HERON-INSTALL-DOCS") || !stepped.includes("HERON-INSTALL-SHARED")) F("a workflow step's list no longer narrows the default store's knowledge bases");
console.log("K6 default store ok");
JS
node "${UNIT_DIR}/default-store.mjs" || fail K6 "the default store read directly (see above)"

start_gateway() {
  mkdir -p "${DATA}/gateway"
  ./scripts/start-gateway.sh >>"${DATA}/gateway/gateway.log" 2>&1 &
  gateway_pid=$!
  for _ in $(seq 1 60); do curl -s "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
  curl -s "${BASE}/health" >/dev/null || fail "$1" "the gateway did not start"
}
start_gateway K1

cat >"${UNIT_DIR}/gateway.mjs" <<'JS'
import { readFileSync, rmSync, symlinkSync } from "node:fs";
import { join } from "node:path";
import { signFor } from "./identity.mjs";
const D = process.env.DATA;
const F = (group, what) => { console.error(`FAIL ${group}: ${what}`); process.exit(1); };
const auth = { authorization: `Bearer ${process.env.UKB_GATEWAY_TOKEN}`, "content-type": "application/json" };
const who = (role, user, conv) => ({ "x-mindstone-user-role": role, "x-mindstone-user-id": user, "x-mindstone-conversation-id": conv });
const bodies = () => readFileSync(process.env.STUB_OPENAI_BODIES, "utf8").split("\n").filter(Boolean).map((line) => JSON.parse(line));
const textOf = (content) => (typeof content === "string" ? content : Array.isArray(content) ? content.map((part) => (typeof part === "string" ? part : part?.text ?? "")).join("") : "");
// One turn: what the model was sent for it (every request: the prompt, the tool results and the tools offered).
const turn = async (group, role, user, model, conv, text) => {
  const before = bodies().length;
  const body = JSON.stringify({ model, messages: [{ role: "user", content: text }] });
  const res = await fetch(process.env.BASE + "/v1/chat/completions", { method: "POST", headers: signFor("POST", "/v1/chat/completions", body, { ...auth, ...who(role, user, conv) }), body });
  const reply = await res.text();
  if (res.status !== 200) F(group, `control: the turn was not answered: ${res.status} ${reply.slice(0, 300)}`);
  const sent = bodies().slice(before).filter((row) => row.trigger === text);
  if (!sent.length) F(group, `control: the model was never sent the turn ${JSON.stringify(text.slice(0, 80))}`);
  return {
    all: JSON.stringify(sent.map((row) => row.messages)),
    prompt: JSON.stringify(sent[0].messages),
    tools: sent[0].tools,
    // Each request repeats the turn's earlier tool results: the last one holds them all, in order.
    toolResults: sent.at(-1).messages.filter((message) => message?.role === "tool").map((message) => textOf(message.content)),
  };
};
const kbDescription = (sent) => sent.tools.find((tool) => tool?.function?.name === "kb_search")?.function?.description;
const OTHERS_OF_A1 = [["HERON-INSTALL-DOCS", "the install's Documents"], ["HERON-OWN-B1", "another User's Documents"], ["HERON-INSTALL-SHARED", "the install's other knowledge base"], ["HERON-A1-EXTRA", "another knowledge base in its own folder"]];
const searchBoth = (query) => `M-SEQ ${JSON.stringify([{ name: "kb_search", arguments: { query } }, { name: "kb_search", arguments: { query, kb: "handbook" } }])}`;

// K1: recall in real User turns.
const a1 = await turn("K1", "user", "user-one", "mindstone/ua-a1", "k1-a1", "K1 what is the heron plan");
for (const [mark, what] of OTHERS_OF_A1) if (a1.all.includes(mark)) F("K1", `User one's agent recalled ${what} (${mark})`);
if (!a1.prompt.includes("HERON-OWN-A1")) F("K1", "User one's agent did not recall its own Documents");
const b1 = await turn("K1", "user", "user-two", "mindstone/ua-b1", "k1-b1", "K1 what is the heron plan for Delta");
if (b1.all.includes("HERON-OWN-A1")) F("K1", "User two's agent recalled another User's Documents (HERON-OWN-A1)");
if (b1.all.includes("HERON-INSTALL-DOCS")) F("K1", "User two's agent recalled the install's Documents (HERON-INSTALL-DOCS)");
if (!b1.prompt.includes("HERON-OWN-B1")) F("K1", "User two's agent did not recall its own Documents");
console.log("K1 ok");

// K2: kb_search in a real User turn.
const k2 = await turn("K2", "user", "user-one", "mindstone/ua-a1", "k2-a1", searchBoth("heron plan"));
if (k2.toolResults.length !== 2) F("K2", `control: expected two kb_search results, got ${k2.toolResults.length}`);
const [found, named] = k2.toolResults;
for (const [mark, what] of OTHERS_OF_A1) if (found.includes(mark)) F("K2", `kb_search returned ${what} (${mark})`);
if (!found.includes("Result of kb_search") || !found.includes("HERON-OWN-A1")) F("K2", `kb_search did not find the agent's own document: ${found.slice(0, 300)}`);
const description = kbDescription(k2);
if (!description) F("K2", `control: the User turn was not offered kb_search: ${k2.tools.map((tool) => tool?.function?.name).join(", ")}`);
if (/Install documents|Handbook|House notes/.test(description)) F("K2", `the kb_search description names an install knowledge base: ${description}`);
if (!description.includes('documents "Atlas documents"')) F("K2", `the kb_search description does not name the agent's own Documents: ${description}`);
console.log("K2 ok");

// K3: no shared KB without a grant (no grant exists yet): the install's other KB is never read in a User turn.
for (const [label, sent] of [["recall", a1], ["kb_search", k2]]) if (sent.all.includes("HERON-INSTALL-SHARED")) F("K3", `a User turn's ${label} read the install's other knowledge base`);
if (named.includes("HERON-INSTALL-SHARED") || !named.includes("Not searched: there is no knowledge base") || !/This conversation can search: documents\.$/.test(named.trim())) F("K3", `kb_search naming the install's other knowledge base: ${named.slice(0, 300)}`);
console.log("K3 ok");

// K6: the default agent, unchanged.
const admin = await turn("K6", "admin", "user-admin", "mindstone/default", "k6-recall", "K6 what is the heron plan");
for (const mark of ["HERON-INSTALL-DOCS", "HERON-INSTALL-SHARED", "HERON-PERSONA-PRIV"]) if (!admin.prompt.includes(mark)) F("K6", `the Admin's turn did not recall ${mark}`);
for (const mark of ["HERON-OWN-A1", "HERON-OWN-A2", "HERON-OWN-B1", "HERON-A1-EXTRA"]) if (admin.all.includes(mark)) F("K6", `the Admin's turn recalled an agent's own knowledge base (${mark})`);
const adminSearch = await turn("K6", "admin", "user-admin", "mindstone/default", "k6-search", `M-CALL kb_search ${JSON.stringify({ query: "heron plan" })}`);
const adminResult = adminSearch.toolResults[0] ?? "";
for (const mark of ["HERON-INSTALL-DOCS", "HERON-INSTALL-SHARED", "HERON-PERSONA-PRIV"]) if (!adminResult.includes(mark)) F("K6", `the Admin's kb_search did not find ${mark}`);
for (const mark of ["HERON-OWN-A1", "HERON-OWN-A2", "HERON-OWN-B1", "HERON-A1-EXTRA"]) if (adminSearch.all.includes(mark)) F("K6", `the Admin's kb_search read an agent's own knowledge base (${mark})`);
const listed = /Knowledge bases you can search here: ([^.]*)\./.exec(kbDescription(adminSearch) ?? "")?.[1] ?? "";
const listedIds = listed.split("; ").map((entry) => entry.split(/[ :]/)[0]);
if (listedIds.join(",") !== "documents,handbook,house-notes") F("K6", `the Admin's kb_search lists ${JSON.stringify(listedIds)}, not documents, handbook and the persona's house-notes, in that order (${listed})`);
console.log("K6 ok");

// K7: a link in an agent's own Documents KB is never followed. Control first: the real file is found.
const real = await turn("K7", "user", "user-one", "mindstone/ua-a2", "k7-real", "K7 what is the heron plan for Beacon");
if (!real.prompt.includes("HERON-OWN-A2")) F("K7", "control: Beacon does not recall its own Documents");
const ownIndex = join(D, "agents", "ua-a2", "knowledgebases", "documents", "index.json");
rmSync(ownIndex);
symlinkSync(join(D, "knowledgebases", "documents", "index.json"), ownIndex);
const linkedRecall = await turn("K7", "user", "user-one", "mindstone/ua-a2", "k7-link", "K7 what is the heron plan for Beacon now");
const linkedSearch = await turn("K7", "user", "user-one", "mindstone/ua-a2", "k7-link-search", `M-CALL kb_search ${JSON.stringify({ query: "heron plan for Beacon" })}`);
for (const [label, sent] of [["recall", linkedRecall], ["kb_search", linkedSearch]]) {
  if (sent.all.includes("HERON-INSTALL-DOCS")) F("K7", `${label} followed a link in the agent's own Documents to the install's Documents`);
}
console.log("K7 ok");
JS
node "${UNIT_DIR}/gateway.mjs" || fail K "the gateway checks (see above)"

echo "User agent knowledge bases smoke test passed."
