#!/usr/bin/env bash
set -euo pipefail

# A User agent's knowledge bases at turn time (#530). Non-live: real gateway turns on the scripted tool-call stub
# (scripts/stub-openai-tool-turns.mjs), with Users' agents on; no model is ever called.
# Seeded, each holding "the heron plan" (its title) and "its marsh gate opens at dawn" (its text only), with its own
# mark and its own source file name, so no two KBs' recall documents share an id: the install's Documents KB
# (HERON-INSTALL-DOCS), an install KB that isn't Documents (handbook, HERON-INSTALL-SHARED), User one's agent's own
# Documents (HERON-OWN-A1) and another KB in its folder (HERON-A1-EXTRA), User one's second agent's own Documents
# (HERON-OWN-A2, also K7's), User two's agent's own Documents (HERON-OWN-B1), User one's third agent with no knowledge
# base at all, and the active persona's private KB (HERON-PERSONA-PRIV).
# Layout: every Documents KB is made as the upload route makes it (stageSharedDocumentsKnowledgebase, storeKbDocument,
# then an ingest with links refused), so its index holds uploaded parts. The install's Documents kb.json then gets a
# name of its own (as a host edit could give it): every Documents KB is otherwise named "Documents", and kb_search's
# names couldn't show which folder they came from; User one's first agent's Documents gets a description of its own for
# the same reason. The handbook, the extra KB and the persona's KB are host-placed
# Markdown, as those are.
#   K1 recall in a real User turn: User one's agent recalls its own Documents and never the install's Documents, another
#      User's Documents, its owner's other agent's Documents, the install's other KB or another KB in its own folder;
#      User two's agent recalls its own and none of those; an agent with no Documents of its own recalls none of them
#   K2 kb_search in a real User turn, on words in the documents' text and not their titles, with no kb and with
#      kb "documents": it finds the agent's own document, never one of the others above, and its description names the
#      agent's own Documents and none of the install's knowledge bases; an agent with no Documents KB gets none of them
#      from kb_search either, and User two's agent, whose kb.json is as the upload route writes it, finds its own
#   K3 no shared KB without a grant (none can be granted yet): the install's other KB is found by neither recall nor
#      kb_search in a User turn, and kb_search naming it is refused, listing the agent's own Documents and neither the
#      install's other KB nor another KB in an agent's folder
#   K6 the default agent is unchanged: the Admin's turn recalls and searches the install's Documents, the install's
#      other KB and the persona's private KB, never an agent's own Documents, and kb_search lists the install's KB ids in
#      order; the default store's recall documents are byte-equal to ones built from the folders read directly, with
#      knowledgebases.dir set and with the data dir's own folder, called with or without the default store's paths, with
#      a persona's KB list and its private KB; a workflow step's list still narrows them
#   K7 a link in the agent's own Documents KB is never followed: with its index.json a link to an install KB's index,
#      recall doesn't read it, and kb_search reads nothing of the install's in its place (control: the real file is
#      found first)
# Binds gateway port base+135 (serialize per smoke protocol); starts the model stub on a free port.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-user-agent-kb.XXXXXX")"
LOG_DIR="${TEMP_RUNTIME}/logs"
UNIT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-user-agent-kb-units.XXXXXX")"
mkdir -p "${LOG_DIR}"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 135))"
BASE="http://127.0.0.1:${GATEWAY_PORT}"

# Set before anything can exit, so a refused start leaves no temp folders.
cleanup() {
  for pid in ${gateway_pid:-} ${stub_pid:-}; do kill "${pid}" >/dev/null 2>&1 || true; wait "${pid}" >/dev/null 2>&1 || true; done
  rm -rf "${TEMP_RUNTIME}" "${UNIT_DIR}"
}
trap cleanup EXIT

# Refuse to start when something already listens on the gateway port, with a port base set or not: a gateway left
# there would answer this smoke's turns, or this one would take another smoke's.
if (exec 3<>"/dev/tcp/127.0.0.1/${GATEWAY_PORT}") 2>/dev/null; then
  echo "FAIL: port ${GATEWAY_PORT} is already in use; stop what listens there or set MINDSTONE_SMOKE_PORT_BASE to a free range" >&2
  exit 1
fi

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
  rec("ua-a3", "console:user-one", "Cinder"),
  rec("ua-b1", "console:user-two", "Delta"),
]}, open(d + "/agents/index.json", "w"))
for i in ["ua-a1", "ua-a2", "ua-a3", "ua-b1"]:
    os.makedirs(d + "/agents/" + i, exist_ok=True)
PY

# The knowledge bases, each made and ingested where it lives.
node --input-type=module -e '
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { ingestMindStoneKnowledgebase, stageSharedDocumentsKnowledgebase, storeKbDocument } from "./packages/mindstone-core/dist/index.js";
const D = process.env.DATA;
const text = (mark) => `The heron plan is ${mark}. Its marsh gate opens at dawn.\n`;
const ingest = async (root, id) => {
  const done = await ingestMindStoneKnowledgebase(root, id, { noLinks: true });
  if (!done.ok) { console.error(`${id} in ${root}: ${done.error}`); process.exit(1); }
};
// Documents KBs, as the upload route makes them: staged, one uploaded document, committed, then indexed.
const documents = [
  [join(D, "knowledgebases"), "HERON-INSTALL-DOCS"],
  [join(D, "agents", "ua-a1", "knowledgebases"), "HERON-OWN-A1"],
  [join(D, "agents", "ua-a2", "knowledgebases"), "HERON-OWN-A2"],
  [join(D, "agents", "ua-b1", "knowledgebases"), "HERON-OWN-B1"],
];
for (const [root, mark] of documents) {
  const staged = stageSharedDocumentsKnowledgebase(root);
  storeKbDocument(staged.dir, { title: `heron-plan-${mark.toLowerCase()}.md`, content: `# The heron plan\n\n${text(mark)}` });
  staged.commit();
  await ingest(root, "documents");
}
// The install Documents KB name only a host edit gives it (see the header).
const installKbJson = join(D, "knowledgebases", "documents", "kb.json");
writeFileSync(installKbJson, JSON.stringify({ ...JSON.parse(readFileSync(installKbJson, "utf8")), name: "Install documents" }, null, 2) + "\n");
// A description only the Documents of User one (Atlas) has, also a host edit, so the kb_search description shows whose
// Documents it names: every Documents KB the upload route makes is named "Documents" and has no description.
const atlasKbJson = join(D, "agents", "ua-a1", "knowledgebases", "documents", "kb.json");
writeFileSync(atlasKbJson, JSON.stringify({ ...JSON.parse(readFileSync(atlasKbJson, "utf8")), description: "Atlas uploads" }, null, 2) + "\n");
// Host-placed Markdown KBs.
const placed = [
  [join(D, "knowledgebases"), "handbook", "Handbook", "HERON-INSTALL-SHARED"],
  [join(D, "agents", "ua-a1", "knowledgebases"), "extra", "Atlas extra", "HERON-A1-EXTRA"],
  [join(D, "personas", "house", "knowledgebases"), "house-notes", "House notes", "HERON-PERSONA-PRIV"],
];
for (const [root, id, name, mark] of placed) {
  mkdirSync(join(root, id, "sources"), { recursive: true });
  writeFileSync(join(root, id, "kb.json"), JSON.stringify({ name, description: `${name} for the heron work` }));
  writeFileSync(join(root, id, "sources", `${mark.toLowerCase()}.md`), `# The heron plan\n\n${text(mark)}`);
  await ingest(root, id);
}' || fail K1 "the knowledge bases did not ingest"

# K6, the default store read directly (no gateway): the recall documents against the install folder.
cat >"${UNIT_DIR}/default-store.mjs" <<'JS'
import { cpSync, readFileSync } from "node:fs";
import { join } from "node:path";
const core = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-core/dist/index.js`);
const F = (what) => { console.error(`FAIL K6: ${what}`); process.exit(1); };
const D = process.env.DATA;
const installDir = join(D, "knowledgebases");
const privateDir = join(D, "personas", "house", "knowledgebases");
// The same KBs in a folder knowledgebases.dir names.
const otherDir = join(process.env.UNIT_DIR, "kbs-elsewhere");
cpSync(installDir, otherDir, { recursive: true });
// What recall must hold, built from each KB's own files (kb.json through loadMindStoneKnowledgebase, and its index.json
// read as JSON: core keeps its own index reader to itself), in the documented recall format: one document a source,
// or one a part for an uploaded document. It is a model of today's format, not a recording: a change to that format
// fails here and is checked by hand.
const DASH = "\u2014";
const built = (dir, options) => {
  const out = [];
  const ids = core.discoverMindStoneKnowledgebases(dir).filter((kb) => !kb.error && kb.indexed).map((kb) => kb.id);
  for (const id of ids) {
    if (options.only && !options.only.includes(id)) continue;
    const loaded = core.loadMindStoneKnowledgebase(dir, id);
    if (!loaded.ok) F(`control: ${id} in ${dir} does not load`);
    const kb = loaded.kb;
    const index = JSON.parse(readFileSync(kb.indexPath, "utf8"));
    const bySource = new Map();
    for (const entry of index.entries) bySource.set(entry.sourcePath, [...(bySource.get(entry.sourcePath) ?? []), entry]);
    const owner = options.personaId ? { personaId: options.personaId, privateKnowledgebase: true } : {};
    for (const [sourcePath, entries] of bySource) {
      const first = entries[0];
      const header = [`${options.label} "${kb.name}" (${id}) ${DASH} source: ${first.displayName ?? sourcePath}`, `Reference material (not memory): cite sources when used.${first.sensitivity ? ` Sensitivity: ${first.sensitivity}.` : ""}`];
      const title = `[${options.titleTag} ${kb.name}] ${first.sourceTitle ?? sourcePath}`;
      if (entries.every((entry) => typeof entry.part === "number")) {
        const kbSource = `${options.idPrefix}${id}:${sourcePath}`;
        for (const entry of entries) {
          out.push({ id: `${kbSource}#part-${String(entry.part).padStart(5, "0")}`, kind: "kb", title, path: join(kb.sourcesDir, sourcePath),
            text: [...header, `- ${entry.citation}: ${entry.text}`, `Other parts of this document can be searched: ${options.searchCommand} ${id} "<query>"`].join("\n"),
            metadata: { kbId: id, ...owner, sourcePath, citations: [entry.citation], kbSource, part: entry.part, ...(typeof entry.parts === "number" ? { parts: entry.parts } : {}) } });
        }
        continue;
      }
      out.push({ id: `${options.idPrefix}${id}:${sourcePath}`, kind: "kb", title, path: first.origin ?? join(kb.sourcesDir, sourcePath),
        text: [...header, entries.map((entry) => `- ${entry.citation}: ${entry.summary}`).join("\n"), `Full content: ${options.searchCommand} ${id} "<query>"`].join("\n"),
        metadata: { kbId: id, ...owner, sourcePath, citations: entries.map((entry) => entry.citation), ...(first.origin ? { origin: first.origin } : {}), ...(first.sensitivity ? { sensitivity: first.sensitivity } : {}) } });
    }
  }
  return out;
};
const installOf = (dir, only) => built(dir, { only, idPrefix: "kb:", label: "Knowledgebase", titleTag: "KB", searchCommand: "mindstone kb search" });
const persona = built(privateDir, { idPrefix: "pkb:house:", label: "Persona house private knowledgebase", titleTag: "Persona KB", searchCommand: "mindstone kb search --persona house", personaId: "house" });
const same = (label, got, want) => {
  const a = JSON.stringify(got);
  const b = JSON.stringify(want);
  if (a === b) return;
  let at = 0;
  while (a[at] === b[at]) at += 1;
  F(`${label}: the default store's recall documents are not the ones its folders hold (first difference at ${at}: ${JSON.stringify(a.slice(at, at + 120))} against ${JSON.stringify(b.slice(at, at + 120))})`);
};
if (!installOf(installDir).some((document) => document.metadata.part) || !installOf(installDir).some((document) => !document.metadata.part)) F("control: the fixture lacks an uploaded or a host-placed knowledge base");
const paths = core.defaultAgentPaths(core.runtimePathsFromEnv());
const configured = { knowledgebases: { dir: otherDir } };
const privateKbs = { personaId: "house", dir: privateDir };
for (const [label, config, dir] of [["the data dir's folder", {}, installDir], ["knowledgebases.dir", configured, otherDir]]) {
  same(label, core.discoverKnowledgebaseRecall({ config }).documents, installOf(dir));
  same(`${label}, with the default store's paths`, core.discoverKnowledgebaseRecall({ config, paths }).documents, installOf(dir));
  // A persona's global KB list, and its private KBs after the install's.
  same(`${label}, a persona's KB list`, core.discoverKnowledgebaseRecall({ config, only: ["handbook"] }).documents, installOf(dir, ["handbook"]));
  same(`${label}, a persona's private KBs`, core.discoverKnowledgebaseRecall({ config, paths, private: privateKbs }).documents, [...installOf(dir), ...persona]);
}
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
// Every other mark a User agent's turn may never see, first the ones a leak is likeliest to bring.
// Each agent's own Documents mark and its owner (agents/index.json), so a leak is named by whose Documents it is.
const DOCUMENTS_OF = [["HERON-OWN-B1", "ua-b1", "user-two"], ["HERON-OWN-A1", "ua-a1", "user-one"], ["HERON-OWN-A2", "ua-a2", "user-one"]];
const notOurs = (agent, owner) => [
  ["HERON-INSTALL-DOCS", "the install's Documents"],
  ...DOCUMENTS_OF.filter(([, id]) => id !== agent).map(([mark, , by]) => [mark, by === owner ? "its owner's other agent's Documents" : "another User's Documents"]),
  ["HERON-INSTALL-SHARED", "the install's other knowledge base"],
  ["HERON-A1-EXTRA", agent === "ua-a1" ? "another knowledge base in its own folder" : "another agent's other knowledge base"],
];
// kb_search on words in the documents' text, not in any title: with no kb, with the install's other KB, with "documents".
const SEARCH = "marsh gate opens at dawn";
const searchAll = `M-SEQ ${JSON.stringify([{ name: "kb_search", arguments: { query: SEARCH } }, { name: "kb_search", arguments: { query: SEARCH, kb: "handbook" } }, { name: "kb_search", arguments: { query: SEARCH, kb: "documents" } }])}`;

// K1: recall in real User turns.
const a1 = await turn("K1", "user", "user-one", "mindstone/ua-a1", "k1-a1", "K1 what is the heron plan");
for (const [mark, what] of notOurs("ua-a1", "user-one")) if (a1.all.includes(mark)) F("K1", `User one's agent recalled ${what} (${mark})`);
if (!a1.prompt.includes("HERON-OWN-A1")) F("K1", "User one's agent did not recall its own Documents");
const b1 = await turn("K1", "user", "user-two", "mindstone/ua-b1", "k1-b1", "K1 what is the heron plan for Delta");
for (const [mark, what] of notOurs("ua-b1", "user-two")) if (b1.all.includes(mark)) F("K1", `User two's agent recalled ${what} (${mark})`);
if (!b1.prompt.includes("HERON-OWN-B1")) F("K1", "User two's agent did not recall its own Documents");
// An agent with no knowledge base of its own gets none: never the install's in its place.
const a3 = await turn("K1", "user", "user-one", "mindstone/ua-a3", "k1-a3", "K1 what is the heron plan for Cinder");
for (const [mark, what] of notOurs("ua-a3", "user-one")) if (a3.all.includes(mark)) F("K1", `an agent with no Documents of its own recalled ${what} (${mark})`);
console.log("K1 ok");

// K2: kb_search in a real User turn.
const k2 = await turn("K2", "user", "user-one", "mindstone/ua-a1", "k2-a1", searchAll);
if (k2.toolResults.length !== 3) F("K2", `control: expected three kb_search results, got ${k2.toolResults.length}`);
const [found, named, byId] = k2.toolResults;
for (const [label, result] of [["kb_search", found], ["kb_search with kb documents", byId]]) {
  for (const [mark, what] of notOurs("ua-a1", "user-one")) if (result.includes(mark)) F("K2", `${label} returned ${what} (${mark})`);
}
if (!found.includes("Result of kb_search") || !found.includes("HERON-OWN-A1")) F("K2", `kb_search did not find the agent's own document: ${found.slice(0, 300)}`);
if (!byId.includes("Result of kb_search") || !byId.includes("HERON-OWN-A1")) F("K2", `kb_search with kb documents did not find the agent's own document: ${byId.slice(0, 300)}`);
const description = kbDescription(k2);
if (!description) F("K2", `control: the User turn was not offered kb_search: ${k2.tools.map((tool) => tool?.function?.name).join(", ")}`);
if (/Install documents|Handbook/.test(description)) F("K2", `the kb_search description names an install knowledge base: ${description}`);
if (!description.includes('documents "Documents": Atlas uploads')) F("K2", `the kb_search description does not name the agent's own Documents: ${description}`);
console.log("K2 ok");

// K3: no shared KB without a grant (no grant exists yet): the install's other KB is never read in a User turn.
for (const [label, sent] of [["recall", a1], ["kb_search", k2]]) if (sent.all.includes("HERON-INSTALL-SHARED")) F("K3", `a User turn's ${label} read the install's other knowledge base`);
// The listing must name the agent's own Documents and none of the install's other KBs or another KB in an agent's
// folder; it isn't held to "documents" alone.
const listedHere = (/This conversation can search: (.*)\.$/.exec(named.trim())?.[1] ?? "").split(", ");
if (named.includes("HERON-INSTALL-SHARED") || !named.includes("Not searched: there is no knowledge base") || !listedHere.includes("documents") || listedHere.some((id) => id === "handbook" || id === "extra")) F("K3", `kb_search naming the install's other knowledge base: ${named.slice(0, 300)}`);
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
// The link is to the handbook's index: its entries are whole host-placed sources. An index of uploaded parts would be
// read and still show nothing, since recall leaves out a part whose file isn't in the KB's own sources folder.
symlinkSync(join(D, "knowledgebases", "handbook", "index.json"), ownIndex);
const linkedRecall = await turn("K7", "user", "user-one", "mindstone/ua-a2", "k7-link", "K7 what is the heron plan for Beacon now");
for (const mark of ["HERON-INSTALL-SHARED", "HERON-INSTALL-DOCS"]) if (linkedRecall.all.includes(mark)) F("K7", `recall followed a link in the agent's own Documents to an install knowledge base's index (${mark})`);
// kb_search on the same turn's store. On main a User agent's recall reads with links refused (load.ts), a KB holding a
// link is left out whole, and a turn with nothing to search isn't offered kb_search (kb-search-tool.ts). So this half
// passes because the tool is absent, and fails if kb_search reads anything of the install's in its place.
const linkedSearch = await turn("K7", "user", "user-one", "mindstone/ua-a2", "k7-link-search", `M-CALL kb_search ${JSON.stringify({ query: SEARCH })}`);
for (const mark of ["HERON-INSTALL-SHARED", "HERON-INSTALL-DOCS"]) if (linkedSearch.all.includes(mark)) F("K7", `kb_search read an install knowledge base when the agent's own Documents holds a link (${mark})`);
console.log("K7 ok");

// K2, two more kb_search turns, after K7 so a fallback only for an empty own recall (W22) is still K7's to catch.
// An agent with no Documents KB at all: kb_search finds none of the others, never the install's in its place.
const a3Search = await turn("K2", "user", "user-one", "mindstone/ua-a3", "k2-a3", `M-CALL kb_search ${JSON.stringify({ query: SEARCH })}`);
for (const [mark, what] of notOurs("ua-a3", "user-one")) if (a3Search.all.includes(mark)) F("K2", `kb_search for an agent with no Documents of its own returned ${what} (${mark})`);
// User two's Documents keeps the kb.json the upload route writes (no description): its own document is found.
const b1Search = await turn("K2", "user", "user-two", "mindstone/ua-b1", "k2-b1", `M-CALL kb_search ${JSON.stringify({ query: SEARCH })}`);
const b1Found = b1Search.toolResults[0] ?? "";
for (const [mark, what] of notOurs("ua-b1", "user-two")) if (b1Found.includes(mark)) F("K2", `kb_search for User two's agent returned ${what} (${mark})`);
if (!b1Found.includes("Result of kb_search") || !b1Found.includes("HERON-OWN-B1")) F("K2", `kb_search for User two's agent did not find its own document: ${b1Found.slice(0, 300)}`);
console.log("K2 more ok");
JS
node "${UNIT_DIR}/gateway.mjs" || fail K "the gateway checks (see above)"

echo "User agent knowledge bases smoke test passed."
