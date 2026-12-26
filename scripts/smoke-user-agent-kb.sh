#!/usr/bin/env bash
set -euo pipefail

# A User agent's knowledge bases at turn time (#530). Non-live: real gateway turns on the scripted tool-call stub
# (scripts/stub-openai-tool-turns.mjs), with Users' agents on; no model is ever called.
# Seeded, each holding "the heron plan" (its title) and "its marsh gate opens at dawn" (its text only), with its own
# mark and its own source file name, so no two KBs' recall documents share an id: the install's Documents KB
# (HERON-INSTALL-DOCS), an install KB that isn't Documents (handbook, HERON-INSTALL-SHARED), User one's agent's own
# Documents (HERON-OWN-A1) and another KB in its folder (HERON-A1-EXTRA), User one's second agent's own Documents
# (HERON-OWN-A2, also K7's), User two's agent's own Documents (HERON-OWN-B1), User one's third agent with no knowledge
# base at all, User one's fourth agent (K9's), whose Documents also names a folder source (HERON-A4-FOLDER) and a URL
# source (HERON-A4-URL) beside its uploaded document (HERON-OWN-A4), and the active persona's private KB
# (HERON-PERSONA-PRIV).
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
#      a persona's KB list and its private KB; the install's handbook has a folder source, a URL source, a source file
#      that is a link and an index.json that is a link, which the default store reads as before; a workflow step's list
#      still narrows them, and its ids are matched against the install folder, with recall off too
#   K7 a link in the agent's own Documents KB is never followed: with its index.json a link to an index on the host,
#      recall doesn't read it, and kb_search reads nothing of the install's in its place (control: the real file is
#      found first)
# The turn's knowledge bases are decided in one place, knowledgebasesForTurn (knowledgebase/turn.ts). Checked on it
# directly (no gateway), with the turn's own inputs:
#   K3 with an empty knowledge base grant (all of production today), a User store reads no install knowledge base
#      beyond its own Documents
#   K4a to K4j the persona knowledge base grant (#766), with filled grants passed to the sink as #395 will pass them and
#      the answering persona #398 will set (production passes an empty list), in a personas folder of their own, each
#      with a control only a working grant passes: K4a a grant present reaches recall and kb_search; K4b a grant
#      absent (empty, key left out, none given) adds no persona folder, even with a persona's private KB in the turn's
#      components; K4c a partial grant reads only the KBs it names; K4d only the answering persona's entries, none when
#      no persona answers or it failed to load; K4e both install ids must still match (a persona or KB made again under
#      the same id, or without one, reads nothing); K4f links refused (index.json, the knowledgebases folder, the
#      persona folder); K4g only the KB's own source files, never its folder or URL sources; K4h a grant naming
#      documents never reads the install's Documents, and the folder is the persona's own even when the components
#      point elsewhere; K4i across Users (another User's turn refuses the output; no carry-over); K4j a persona the
#      install can't load grants nothing
#   K5 a knowledge base grant reaches only the install KB it names, never the install's Documents, even when named, and
#      a granted KB whose index.json is a link is not read
#   K8 a User store with any audience but its owner's (agent_owner) reads no knowledge base at all
#   K10 the readers refuse what knowledgebasesForTurn didn't make (a spread copy with another folder, a JSON copy, a
#      literal), and its output, lists included, can't be changed in place
#   K11 kb_search at call time finds a document added to the agent's own Documents after the tool was offered
#   K12 an output is read only for the agent store it was made for: one User agent's knowledge bases are refused by
#      each reader (recall, the recall provider, kb_search) in another User agent's turn, in a store in another folder
#      with the same name, and in the default store's
# And in real turns again:
#   K9 a User agent's knowledge base reads only files in its own sources/ (written by the upload route or by the
#      host), never folder or URL sources: folder and URL sources its kb.json names, a source file that is a link (to the
#      host or inside its own folder), a file under a folder that is a link (to the host, or to a folder beside sources/
#      whose name starts with "sources"), a file named as a URL source and an entry
#      with an origin are left out of recall and kb_search (control: its index holds their entries)
#   R1 a tripwire for the common way a new KB reader would be added, not a proof that every reader goes through the
#      sink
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
  rec("ua-a4", "console:user-one", "Ember"),
  rec("ua-b1", "console:user-two", "Delta"),
]}, open(d + "/agents/index.json", "w"))
for i in ["ua-a1", "ua-a2", "ua-a3", "ua-a4", "ua-b1"]:
    os.makedirs(d + "/agents/" + i, exist_ok=True)
PY

# The knowledge bases, each made and ingested where it lives.
node --input-type=module -e '
import { mkdirSync, readFileSync, renameSync, symlinkSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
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
  [join(D, "agents", "ua-a4", "knowledgebases"), "HERON-OWN-A4"],
  [join(D, "agents", "ua-b1", "knowledgebases"), "HERON-OWN-B1"],
];
for (const [root, mark] of documents) {
  const staged = stageSharedDocumentsKnowledgebase(root);
  storeKbDocument(staged.dir, { title: `heron-plan-${mark.toLowerCase()}.md`, content: `# The heron plan\n\n${text(mark)}` });
  staged.commit();
  await ingest(root, "documents");
}
// K9: the Documents kb.json of Ember (ua-a4) also names a folder on the host and a URL, as a host edit could, and is ingested
// again outside the upload route (as a command-line ingest by an Admin would, links allowed): its index then holds their
// text beside its uploaded document. The URL is served here, on this machine, for this ingest only.
const emberRoot = join(D, "agents", "ua-a4", "knowledgebases");
const hostNotes = join(D, "host-notes");
mkdirSync(hostNotes, { recursive: true });
writeFileSync(join(hostNotes, "heron-a4-folder.md"), `# The heron plan\n\n${text("HERON-A4-FOLDER")}`);
const page = createServer((_req, res) => { res.writeHead(200, { "content-type": "text/markdown" }); res.end(`# The heron plan\n\n${text("HERON-A4-URL")}`); });
await new Promise((ready) => page.listen(0, "127.0.0.1", ready));
const emberKbJson = join(emberRoot, "documents", "kb.json");
writeFileSync(emberKbJson, JSON.stringify({ ...JSON.parse(readFileSync(emberKbJson, "utf8")), externalSources: [{ id: "notes", type: "folder", path: hostNotes }, { id: "page", type: "url", url: `http://127.0.0.1:${page.address().port}/heron.md` }] }, null, 2) + "\n");
// Its sources folder also gets, as a host could put them there: a link to a file on the host, a link to a folder on the
// host, a link to a file inside its own sources folder, a file whose name starts "url:" and a file whose index entry
// gets an origin by hand (each half of the folder and URL source rule on its own).
const emberSources = join(emberRoot, "documents", "sources");
const hostFiles = join(D, "host-files");
mkdirSync(join(hostFiles, "dir"), { recursive: true });
writeFileSync(join(hostFiles, "heron-a4-linked.md"), `# The heron plan\n\n${text("HERON-A4-LINKED")}`);
writeFileSync(join(hostFiles, "dir", "heron-a4-linkdir.md"), `# The heron plan\n\n${text("HERON-A4-LINKDIR")}`);
symlinkSync(join(hostFiles, "heron-a4-linked.md"), join(emberSources, "heron-a4-linked.md"));
symlinkSync(join(hostFiles, "dir"), join(emberSources, "hostdir"));
writeFileSync(join(emberSources, "inner.txt"), `# The heron plan\n\n${text("HERON-A4-SELFLINK")}`);
symlinkSync(join(emberSources, "inner.txt"), join(emberSources, "heron-a4-selflink.md"));
// A folder beside sources/ whose name starts with "sources", linked from inside it.
mkdirSync(join(emberRoot, "documents", "sources-evil"), { recursive: true });
writeFileSync(join(emberRoot, "documents", "sources-evil", "heron-a4-sibling.md"), `# The heron plan\n\n${text("HERON-A4-SIBLING")}`);
symlinkSync(join(emberRoot, "documents", "sources-evil"), join(emberSources, "sibling"));
writeFileSync(join(emberSources, "url:heron-a4-prefix.md"), `# The heron plan\n\n${text("HERON-A4-PREFIX")}`);
writeFileSync(join(emberSources, "heron-a4-origin.md"), `# The heron plan\n\n${text("HERON-A4-ORIGIN")}`);
process.env.MINDSTONE_KB_PRIVATE_HOSTS = "any";
const ember = await ingestMindStoneKnowledgebase(emberRoot, "documents", {});
delete process.env.MINDSTONE_KB_PRIVATE_HOSTS;
page.close();
if (!ember.ok) { console.error(`the Documents of Ember: ${ember.error}`); process.exit(1); }
const emberIndexPath = join(emberRoot, "documents", "index.json");
const emberIndexed = JSON.parse(readFileSync(emberIndexPath, "utf8"));
for (const entry of emberIndexed.entries) if (entry.sourcePath === "heron-a4-origin.md") entry.origin = "https://example.invalid/heron-a4-origin";
writeFileSync(emberIndexPath, JSON.stringify(emberIndexed, null, 2) + "\n");
const emberIndex = readFileSync(emberIndexPath, "utf8");
for (const mark of ["HERON-OWN-A4", "HERON-A4-FOLDER", "HERON-A4-URL", "HERON-A4-LINKED", "HERON-A4-LINKDIR", "HERON-A4-SELFLINK", "HERON-A4-SIBLING", "HERON-A4-PREFIX", "HERON-A4-ORIGIN"]) if (!emberIndex.includes(mark)) { console.error(`control: the index of Ember does not hold ${mark}`); process.exit(1); }
if (!emberIndexed.entries.some((entry) => entry.sourcePath === "heron-a4-origin.md" && entry.origin)) { console.error("control: no entry of Ember has an origin without a source prefix"); process.exit(1); }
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
}
// K6: the handbook of the install also has what only the default store reads as it is: a folder source, a URL source, a
// source file that is a link to the host, and (after its ingest, links allowed, as an ingest by an Admin may) an index.json
// that is a link. Their text holds other words ("kestrel route"), so the turns on "the heron plan" rank as before.
const installHost = join(D, "install-host");
mkdirSync(join(installHost, "notes"), { recursive: true });
const kestrel = (mark) => `# The kestrel route\n\nThe kestrel route is ${mark}.\n`;
writeFileSync(join(installHost, "notes", "kestrel-folder.md"), kestrel("KESTREL-INSTALL-FOLDER"));
writeFileSync(join(installHost, "kestrel-linked.md"), kestrel("KESTREL-INSTALL-LINKED"));
const handbook = join(D, "knowledgebases", "handbook");
symlinkSync(join(installHost, "kestrel-linked.md"), join(handbook, "sources", "kestrel-linked.md"));
const installPage = createServer((_req, res) => { res.writeHead(200, { "content-type": "text/markdown" }); res.end(kestrel("KESTREL-INSTALL-URL")); });
await new Promise((ready) => installPage.listen(0, "127.0.0.1", ready));
writeFileSync(join(handbook, "kb.json"), JSON.stringify({ name: "Handbook", description: "Handbook for the heron work", externalSources: [{ id: "notes", type: "folder", path: join(installHost, "notes") }, { id: "page", type: "url", url: `http://127.0.0.1:${installPage.address().port}/kestrel.md` }] }));
process.env.MINDSTONE_KB_PRIVATE_HOSTS = "any";
const handbookDone = await ingestMindStoneKnowledgebase(join(D, "knowledgebases"), "handbook", {});
delete process.env.MINDSTONE_KB_PRIVATE_HOSTS;
installPage.close();
if (!handbookDone.ok) { console.error(`handbook: ${handbookDone.error}`); process.exit(1); }
renameSync(join(handbook, "index.json"), join(installHost, "handbook-index.json"));
symlinkSync(join(installHost, "handbook-index.json"), join(handbook, "index.json"));
const handbookIndex = readFileSync(join(handbook, "index.json"), "utf8");
for (const mark of ["HERON-INSTALL-SHARED", "KESTREL-INSTALL-FOLDER", "KESTREL-INSTALL-URL", "KESTREL-INSTALL-LINKED"]) if (!handbookIndex.includes(mark)) { console.error(`control: the handbook index does not hold ${mark}`); process.exit(1); }' || fail K1 "the knowledge bases did not ingest"

# K6, the default store read directly (no gateway): the recall documents against the install folder.
cat >"${UNIT_DIR}/default-store.mjs" <<'JS'
import { cpSync, lstatSync, readFileSync } from "node:fs";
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
// What the default store reads as it is: folder and URL sources, a source file that is a link, an index.json that is a link.
const fixtureIds = installOf(installDir).map((document) => document.id);
for (const [id, what] of [["kb:handbook:folder:notes/kestrel-folder.md", "a folder source"], ["kb:handbook:url:page", "a URL source"], ["kb:handbook:kestrel-linked.md", "a source file that is a link"]]) if (!fixtureIds.includes(id)) F(`control: the fixture lacks ${what} (${id})`);
if (!lstatSync(join(installDir, "handbook", "index.json")).isSymbolicLink()) F("control: the handbook index.json is not a link");
// The default store's paths, as the default agent's own and as the default store's from the environment's paths; the
// recall documents are read from what the turn's one decision (knowledgebasesForTurn) gives an owner's turn.
const paths = core.defaultAgentPaths(core.runtimePathsFromEnv());
const configured = { knowledgebases: { dir: otherDir } };
const privateKbs = { personaId: "house", dir: privateDir };
const recalled = (config, components, at = paths) => core.discoverKnowledgebaseRecall(core.knowledgebasesForTurn({ config, paths: at, audience: "owner", components }), { paths: at }).documents;
for (const [label, config, dir] of [["the data dir's folder", {}, installDir], ["knowledgebases.dir", configured, otherDir]]) {
  same(label, recalled(config, {}, core.pathsForAgent("default", { config })), installOf(dir));
  same(`${label}, with the default store's paths`, recalled(config, {}), installOf(dir));
  // A persona's global KB list, and its private KBs after the install's.
  same(`${label}, a persona's KB list`, recalled(config, { globalKnowledgebases: ["handbook"] }), installOf(dir, ["handbook"]));
  same(`${label}, a persona's private KBs`, recalled(config, { privateKnowledgebases: privateKbs }), [...installOf(dir), ...persona]);
}
// The folder a workflow step's KB ids are matched against: the install's, also with recall off; none for a User store.
for (const [label, config, dir] of [["the data dir's folder", {}, installDir], ["knowledgebases.dir", configured, otherDir]]) {
  const turn = core.knowledgebasesForTurn({ config, paths, audience: "owner", components: {} });
  const off = core.knowledgebasesForTurn({ config: { ...config, knowledgebases: { ...config.knowledgebases, recall: { enabled: false } } }, paths, audience: "owner", components: {} });
  if (turn.installDir !== dir || off.installDir !== dir || off.folders.length !== 0) F(`${label}: the step ids are matched against ${JSON.stringify(turn.installDir)} (recall off: ${JSON.stringify(off.installDir)}, ${off.folders.length} folders), not ${dir}`);
}
const userConfig = JSON.parse(readFileSync(process.env.CONFIG, "utf8"));
if (core.knowledgebasesForTurn({ config: userConfig, paths: core.pathsForAgent("ua-a1", { config: userConfig }), audience: "agent_owner", components: {} }).installDir !== undefined) F("a User store has the install folder to match step ids against");
// A workflow step's list narrows the default store's KBs, as before.
const stepped = JSON.stringify(recalled({}, { stepKnowledgebases: ["handbook"] }));
if (stepped.includes("HERON-INSTALL-DOCS") || !stepped.includes("HERON-INSTALL-SHARED")) F("a workflow step's list no longer narrows the default store's knowledge bases");
console.log("K6 default store ok");
JS
node "${UNIT_DIR}/default-store.mjs" || fail K6 "the default store read directly (see above)"

# K3, K4, K5 and K8 on knowledgebasesForTurn directly (no gateway), each check on its own guarantee only. "early" runs
# before the gateway turns, "late" after them, so a mutant those turns catch is theirs to name.
cat >"${UNIT_DIR}/sink.mjs" <<'JS'
import { copyFileSync, cpSync, readFileSync, rmSync, symlinkSync } from "node:fs";
import { join } from "node:path";
const core = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-core/dist/index.js`);
const D = process.env.DATA;
const config = JSON.parse(readFileSync(process.env.CONFIG, "utf8"));
const F = (group, what) => { console.error(`FAIL ${group}: ${what}`); process.exit(1); };
const atlas = core.pathsForAgent("ua-a1", { config });
// The grants every User agent's turn has today (TurnCapabilities.knowledgebases): its own Documents, nothing else.
const NO_GRANT = { documents: true, available: [], personaKnowledgebases: [] };
const sink = (paths, audience, components, grants) => core.knowledgebasesForTurn({ config, paths, audience, components, ...(grants ? { grants } : {}) });
const text = (turn, paths = atlas) => JSON.stringify(core.discoverKnowledgebaseRecall(turn, { paths }).documents);
const kinds = (turn) => turn.folders.map((folder) => folder.kind);
if (process.argv[2] === "early") {
  // K3: with an empty knowledge base grant, or none given, no install knowledge base other than Documents is read.
  for (const [label, grants] of [["an empty grant", NO_GRANT], ["no grant given", undefined]]) {
    const turn = sink(atlas, "agent_owner", {}, grants);
    if (kinds(turn).some((kind) => kind === "install" || kind === "granted")) F("K3", `with ${label}, a User store reads install knowledge bases: ${JSON.stringify(turn.folders)}`);
    if (text(turn).includes("HERON-INSTALL-SHARED")) F("K3", `with ${label}, a User store recalled the install's other knowledge base (HERON-INSTALL-SHARED)`);
  }
  console.log("K3 sink ok");
  // K4a to K4j (the persona knowledge base grant) are in persona-grant.mjs, run after the gateway turns and R1.
  // K8: a User store reads nothing for any audience but its owner's. Control: its owner's turn has a folder to read.
  if (sink(atlas, "agent_owner", {}, NO_GRANT).folders.length === 0) F("K8", "control: the owner's turn of a User store has no knowledge base folder");
  for (const audience of ["owner", "tenant", "non_owner"]) {
    const turn = sink(atlas, audience, {}, NO_GRANT);
    if (turn.folders.length > 0) F("K8", `a User store with the audience ${audience} reads knowledge bases: ${JSON.stringify(kinds(turn))}`);
  }
  console.log("K8 ok");
  // K10: the readers take only what knowledgebasesForTurn made. A spread copy with one more folder, a JSON copy and a
  // literal are each refused before anything is read; the output can't be changed in place either.
  // Its own content is the other checks': here only whether a reader takes an object or refuses it.
  const real = sink(atlas, "agent_owner", {}, NO_GRANT);
  try { core.discoverKnowledgebaseRecall(real, { paths: atlas }); core.createKnowledgebaseRecallProvider(real, { paths: atlas }); } catch (error) { F("K10", `control: a reader refused the output of knowledgebasesForTurn: ${error.message}`); }
  const install = { ...real.folders[0], kind: "install", dir: join(D, "knowledgebases"), only: undefined, ownFilesOnly: false };
  const forged = [
    ["a spread copy with the install folder added", { ...real, folders: [...real.folders, install] }],
    ["a spread copy as the default store", { ...real, store: "default", folders: [install] }],
    ["a JSON copy", JSON.parse(JSON.stringify(real))],
    ["a literal", { store: "user", folders: [install], settings: {} }],
  ];
  for (const [label, value] of forged) {
    for (const [reader, read] of [["discoverKnowledgebaseRecall", () => core.discoverKnowledgebaseRecall(value, { paths: atlas })], ["createKnowledgebaseRecallProvider", () => core.createKnowledgebaseRecallProvider(value, { paths: atlas })]]) {
      let refused;
      try { read(); } catch (error) { refused = error; }
      if (!refused || !/knowledgebasesForTurn/.test(String(refused.message))) F("K10", `${reader} read ${label} that knowledgebasesForTurn did not make`);
    }
  }
  for (const [label, change] of [["a folder pushed", () => real.folders.push(install)], ["a KB id pushed into its own Documents list", () => real.folders[0].only.push("extra")], ["a folder moved", () => { real.folders[0].dir = join(D, "knowledgebases"); }], ["its settings changed", () => { real.settings.maxResults = 20; }]]) {
    let refused = false;
    try { change(); } catch { refused = true; }
    if (!refused) F("K10", `the output of knowledgebasesForTurn could be changed in place: ${label}`);
  }
  console.log("K10 ok");
  // K12: an output is read only for the agent store it was made for: User one's agent's knowledge bases, handed to a
  // reader for User two's agent's turn, for a store in another folder with the same name or for the default store's, are
  // refused (its own turn reads them: K10's control).
  const { kbSearchToolsForTurn } = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-gateway/dist/kb-search-tool.js`);
  const delta = core.pathsForAgent("ua-b1", { config });
  const elsewhere = Object.freeze({ ...atlas, agentRoot: join(D, "elsewhere", "ua-a1") });
  for (const [store, paths] of [["the turn of ua-b1", delta], ["a store in another folder named ua-a1", elsewhere], ["the default store", core.defaultAgentPaths()]]) {
    const readers = [
      ["discoverKnowledgebaseRecall", () => core.discoverKnowledgebaseRecall(real, { paths })],
      ["createKnowledgebaseRecallProvider", () => core.createKnowledgebaseRecallProvider(real, { paths })],
      ["kb_search", () => kbSearchToolsForTurn({ config, paths, audience: store === "the default store" ? "owner" : "agent_owner", knowledgebases: real, embedder: () => undefined })],
    ];
    for (const [reader, read] of readers) {
      let refused;
      try { read(); } catch (error) { refused = error; }
      if (!refused || !/another agent store/.test(String(refused.message))) F("K12", `${reader} read the knowledge bases of ua-a1 in ${store}`);
    }
  }
  console.log("K12 ok");
} else {
  // K5: a grant reaches only the install KB it names, never the install's Documents even when it is named, and reads
  // it with links refused. The install's handbook index.json is a link (K6's fixture), so K5 reads copies of the install
  // folder: one made of real files, and the same with the handbook index.json a link.
  const realCopy = join(process.env.UNIT_DIR, "granted-real");
  const linkCopy = join(process.env.UNIT_DIR, "granted-link");
  cpSync(join(D, "knowledgebases"), realCopy, { recursive: true });
  // cpSync keeps a link inside a folder as a link: the handbook index.json is made a real file here.
  rmSync(join(realCopy, "handbook", "index.json"));
  copyFileSync(join(D, "knowledgebases", "handbook", "index.json"), join(realCopy, "handbook", "index.json"));
  cpSync(realCopy, linkCopy, { recursive: true });
  rmSync(join(linkCopy, "handbook", "index.json"));
  symlinkSync(join(realCopy, "handbook", "index.json"), join(linkCopy, "handbook", "index.json"));
  const granting = (dir, available) => core.knowledgebasesForTurn({ config: { ...config, knowledgebases: { dir } }, paths: atlas, audience: "agent_owner", components: {}, grants: { ...NO_GRANT, available } });
  const both = granting(realCopy, ["handbook", "documents"]);
  const granted = both.folders.filter((folder) => folder.kind === "granted");
  if (granted.length !== 1 || JSON.stringify(granted[0].only) !== JSON.stringify(["handbook"])) F("K5", `a grant of handbook and documents reads ${JSON.stringify(granted.map((folder) => folder.only))}, not handbook alone`);
  if (!text(both).includes("HERON-INSTALL-SHARED")) F("K5", "control: a granted install knowledge base is not read");
  if (text(both).includes("HERON-INSTALL-DOCS")) F("K5", "a grant naming documents read the install's Documents (HERON-INSTALL-DOCS)");
  const docsOnly = granting(realCopy, ["documents"]);
  if (text(docsOnly).includes("HERON-INSTALL-DOCS") || docsOnly.folders.some((folder) => folder.kind === "granted")) F("K5", "a grant of documents alone read the install's Documents");
  if (text(granting(linkCopy, ["handbook"])).includes("HERON-INSTALL-SHARED")) F("K5", "a granted install knowledge base whose index.json is a link was read");
  console.log("K5 ok");
  // K11: kb_search at call time reads the turn's folders again, so a document added to the agent's own Documents after
  // the tool was offered is found (and nothing beyond those folders: K2).
  const { kbSearchToolsForTurn } = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-gateway/dist/kb-search-tool.js`);
  const [tool] = kbSearchToolsForTurn({ config, paths: atlas, audience: "agent_owner", knowledgebases: sink(atlas, "agent_owner", {}, NO_GRANT), embedder: () => undefined });
  if (!tool) F("K11", "control: kb_search is not offered to the agent");
  const late = async () => JSON.stringify(await tool.execute("k11", { query: "marsh gate opens at dawn" }));
  if ((await late()).includes("HERON-A1-LATE")) F("K11", "control: the late document is found before it is added");
  const atlasKbs = join(D, "agents", "ua-a1", "knowledgebases");
  core.storeKbDocument(join(atlasKbs, "documents"), { title: "heron-plan-heron-a1-late.md", content: "# The heron plan\n\nThe heron plan is HERON-A1-LATE. Its marsh gate opens at dawn.\n" });
  const ingested = await core.ingestMindStoneKnowledgebase(atlasKbs, "documents", { noLinks: true });
  if (!ingested.ok) F("K11", `control: the late document did not ingest: ${ingested.error}`);
  if (!(await late()).includes("HERON-A1-LATE")) F("K11", "kb_search at call time did not find a document added to its own Documents after the tool was offered");
  console.log("K11 ok");
}
JS
node "${UNIT_DIR}/sink.mjs" early || fail K "the turn's knowledge bases read directly (see above)"

start_gateway() {
  mkdir -p "${DATA}/gateway"
  ./scripts/start-gateway.sh >>"${DATA}/gateway/gateway.log" 2>&1 &
  gateway_pid=$!
  for _ in $(seq 1 60); do curl -s "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
  curl -s "${BASE}/health" >/dev/null || fail "$1" "the gateway did not start"
}
start_gateway K1

cat >"${UNIT_DIR}/gateway.mjs" <<'JS'
import { readdirSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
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
  if (res.status !== 200) {
    // A reader that refused knowledge bases knowledgebasesForTurn did not make: the turn's failure, kept in its store's
    // transcript (the reply names only a routing failure), says so.
    const transcripts = [];
    const walk = (dir) => { for (const entry of readdirSync(dir, { withFileTypes: true })) { const path = join(dir, entry.name); if (entry.isDirectory()) walk(path); else if (entry.isFile() && entry.name.endsWith(".jsonl")) transcripts.push(path); } };
    walk(D);
    const refused = transcripts.some((path) => readFileSync(path, "utf8").includes("knowledge bases not decided by knowledgebasesForTurn are refused")) ? " (a KB reader refused knowledge bases knowledgebasesForTurn did not make)" : "";
    F(group, `control: the turn was not answered: ${res.status}${refused} ${JSON.stringify(reply.slice(0, 300))}`);
  }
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
const DOCUMENTS_OF = [["HERON-OWN-B1", "ua-b1", "user-two"], ["HERON-OWN-A1", "ua-a1", "user-one"], ["HERON-OWN-A2", "ua-a2", "user-one"], ["HERON-OWN-A4", "ua-a4", "user-one"]];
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
// The link is to an index on the host that names the agent's own source files with the install's text in them: an
// index naming files that aren't in the agent's own sources folder is left out for that alone (K9), so only a link check
// stops this one.
const hostIndex = join(D, "install-host", "a2-index.json");
writeFileSync(hostIndex, readFileSync(ownIndex, "utf8").replaceAll("HERON-OWN-A2", "HERON-INSTALL-SHARED"));
rmSync(ownIndex);
symlinkSync(hostIndex, ownIndex);
const linkedRecall = await turn("K7", "user", "user-one", "mindstone/ua-a2", "k7-link", "K7 what is the heron plan for Beacon now");
for (const mark of ["HERON-INSTALL-SHARED", "HERON-INSTALL-DOCS"]) if (linkedRecall.all.includes(mark)) F("K7", `recall followed a link in the agent's own Documents to an index on the host (${mark})`);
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

// K9: the Documents of Ember (ua-a4) reads only files in its own sources folder: the folder and URL sources its kb.json
// names, and source files that are links or resolve outside that folder, are left out of recall and kb_search. Its
// index holds their entries (checked when it was made).
// Its sources folder also holds links and two files that each meet one half of the folder and URL source rule.
const OUTSIDE = [
  ["HERON-A4-FOLDER", "a folder source its kb.json names"],
  ["HERON-A4-URL", "a URL source its kb.json names"],
  ["HERON-A4-LINKED", "a source file that is a link to the host"],
  ["HERON-A4-LINKDIR", "a source file under a folder that is a link to the host"],
  ["HERON-A4-SELFLINK", "a source file that is a link inside its own sources folder"],
  ["HERON-A4-SIBLING", "a source file in a folder beside sources whose name starts with sources"],
  ["HERON-A4-PREFIX", "an entry named as a URL source"],
  ["HERON-A4-ORIGIN", "an entry with an origin"],
];
const a4 = await turn("K9", "user", "user-one", "mindstone/ua-a4", "k9-a4", "K9 what is the heron plan for Ember");
for (const [mark, what] of OUTSIDE) if (a4.all.includes(mark)) F("K9", `the agent's own Documents recalled ${what} (${mark})`);
if (!a4.prompt.includes("HERON-OWN-A4")) F("K9", "control: the agent did not recall its own uploaded document");
const a4Search = await turn("K9", "user", "user-one", "mindstone/ua-a4", "k9-a4-search", searchAll);
if (a4Search.toolResults.length !== 3) F("K9", `control: expected three kb_search results, got ${a4Search.toolResults.length}`);
for (const result of a4Search.toolResults) for (const [mark, what] of OUTSIDE) if (result.includes(mark)) F("K9", `kb_search returned ${what} (${mark})`);
if (!a4Search.toolResults[0].includes("HERON-OWN-A4")) F("K9", `control: kb_search did not find the agent's own uploaded document: ${a4Search.toolResults[0].slice(0, 300)}`);
console.log("K9 ok");
JS
node "${UNIT_DIR}/gateway.mjs" || fail K "the gateway checks (see above)"

node "${UNIT_DIR}/sink.mjs" late || fail K5 "the turn's knowledge bases read directly (see above)"

# R1 is a tripwire for the common way a new reader would be added, not a proof that every reader goes through the
# sink: isolation rests on knowledgebasesForTurn and its runtime brand (K10). It checks the listed names against the
# exact list below, one reason a line. Before the real count, it shows that each seeded reader below is seen.
cat >"${UNIT_DIR}/readers.mjs" <<'JS'
import { readdirSync, readFileSync, statSync } from "node:fs";
import { join, relative } from "node:path";
const root = process.env.PROJECT_ROOT;
const READERS = [
  "knowledgebasesForTurn",
  "knowledgebasesDirFromConfig",
  "documentsKbRoot",
  "personaKnowledgebasesDir",
  "readablePersonaKnowledgebasesDir",
  "personaPrivateKnowledgebasesDir",
  "discoverKnowledgebaseRecall",
  "discoverKnowledgebaseRecallDocuments",
  "createKnowledgebaseRecallProvider",
  "discoverMindStoneKnowledgebases",
  "loadMindStoneKnowledgebase",
  "searchMindStoneKnowledgebase",
  "readMindStoneKbIndex",
  "listKbDocuments",
  "mindStoneKbStatus",
  "readKbVectors",
  "locateSharedDocumentsKnowledgebase",
  "listPrivateKnowledgebaseSources",
  "loadableKnowledgebaseIds",
  "unknownKnowledgebaseIds",
  "privateKnowledgebaseLocation",
  "knowledgebaseSourcesAt",
  "loadFolderSourceDocuments",
  "loadUrlSourceDocument",
  "ingestMindStoneKnowledgebase",
  "ingestApprovedPrivateKnowledgebase",
  "readKbReembedState",
  "knowledgebaseReembedState",
  "reembedStaleKnowledgebase",
  "resetKnowledgebaseReembed",
  "userAgentKnowledgebaseTargets",
  "userAgentKnowledgebaseVectorCounts",
  "resetUserAgentKnowledgebaseReembed"
];
// file | function | references | why
const ALLOWED = `
packages/mindstone-cli/src/index.ts|knowledgebasesDirFromConfig|4|the host's mindstone kb and persona commands: the install's and persona knowledge bases
packages/mindstone-cli/src/index.ts|personaKnowledgebasesDir|2|the host's mindstone kb and persona commands: the install's and persona knowledge bases
packages/mindstone-cli/src/index.ts|readablePersonaKnowledgebasesDir|2|the host's mindstone kb and persona commands: the install's and persona knowledge bases
packages/mindstone-cli/src/index.ts|discoverMindStoneKnowledgebases|4|the host's mindstone kb and persona commands: the install's and persona knowledge bases
packages/mindstone-cli/src/index.ts|searchMindStoneKnowledgebase|2|the host's mindstone kb and persona commands: the install's and persona knowledge bases
packages/mindstone-cli/src/index.ts|mindStoneKbStatus|2|the host's mindstone kb and persona commands: the install's and persona knowledge bases
packages/mindstone-core/src/channels/approval-actions.ts|personaKnowledgebasesDir|2|an approved persona proposal's private KB (Admin approval)
packages/mindstone-core/src/chat/run.ts|knowledgebasesForTurn|2|the core chat turn: its knowledge bases from the turn's one decision, and its step id check
packages/mindstone-core/src/chat/run.ts|personaKnowledgebasesDir|2|the core chat turn: its knowledge bases from the turn's one decision, and its step id check
packages/mindstone-core/src/chat/run.ts|createKnowledgebaseRecallProvider|2|the core chat turn: its knowledge bases from the turn's one decision, and its step id check
packages/mindstone-core/src/chat/run.ts|unknownKnowledgebaseIds|2|the core chat turn: its knowledge bases from the turn's one decision, and its step id check
packages/mindstone-core/src/doctor/doctor.ts|knowledgebasesDirFromConfig|2|doctor on the host: the install's knowledge bases
packages/mindstone-core/src/doctor/doctor.ts|discoverMindStoneKnowledgebases|2|doctor on the host: the install's knowledge bases
packages/mindstone-core/src/knowledgebase/documents.ts|listKbDocuments|3|the uploaded documents list (Admin and upload routes)
packages/mindstone-core/src/knowledgebase/load.ts|knowledgebasesForTurn|1|the KB library itself: definitions, ingest, status, search, recall within the folders it is given
packages/mindstone-core/src/knowledgebase/load.ts|knowledgebasesDirFromConfig|1|the KB library itself: definitions, ingest, status, search, recall within the folders it is given
packages/mindstone-core/src/knowledgebase/load.ts|discoverKnowledgebaseRecall|2|the KB library itself: definitions, ingest, status, search, recall within the folders it is given
packages/mindstone-core/src/knowledgebase/load.ts|discoverKnowledgebaseRecallDocuments|1|the KB library itself: definitions, ingest, status, search, recall within the folders it is given
packages/mindstone-core/src/knowledgebase/load.ts|discoverMindStoneKnowledgebases|4|the KB library itself: definitions, ingest, status, search, recall within the folders it is given
packages/mindstone-core/src/knowledgebase/load.ts|loadMindStoneKnowledgebase|12|the KB library itself: definitions, ingest, status, search, recall within the folders it is given
packages/mindstone-core/src/knowledgebase/load.ts|searchMindStoneKnowledgebase|1|the KB library itself: definitions, ingest, status, search, recall within the folders it is given
packages/mindstone-core/src/knowledgebase/load.ts|readMindStoneKbIndex|3|the KB library itself: definitions, ingest, status, search, recall within the folders it is given
packages/mindstone-core/src/knowledgebase/load.ts|mindStoneKbStatus|1|the KB library itself: definitions, ingest, status, search, recall within the folders it is given
packages/mindstone-core/src/knowledgebase/load.ts|readKbVectors|7|the KB library itself: definitions, ingest, status, search, recall within the folders it is given
packages/mindstone-core/src/knowledgebase/load.ts|loadableKnowledgebaseIds|1|the KB library itself: definitions, ingest, status, search, recall within the folders it is given
packages/mindstone-core/src/knowledgebase/load.ts|unknownKnowledgebaseIds|1|the KB library itself: definitions, ingest, status, search, recall within the folders it is given
packages/mindstone-core/src/knowledgebase/recall.ts|discoverKnowledgebaseRecall|2|the recall provider, on the turn's knowledge bases
packages/mindstone-core/src/knowledgebase/recall.ts|createKnowledgebaseRecallProvider|1|the recall provider, on the turn's knowledge bases
packages/mindstone-core/src/knowledgebase/shared.ts|knowledgebasesDirFromConfig|2|the Documents folder helpers for the upload routes
packages/mindstone-core/src/knowledgebase/shared.ts|documentsKbRoot|1|the Documents folder helpers for the upload routes
packages/mindstone-core/src/knowledgebase/shared.ts|locateSharedDocumentsKnowledgebase|1|the Documents folder helpers for the upload routes
packages/mindstone-core/src/knowledgebase/turn.ts|knowledgebasesForTurn|2|the turn's one decision itself, and the re-embed's User agent targets made from it
packages/mindstone-core/src/knowledgebase/turn.ts|knowledgebasesDirFromConfig|3|the turn's one decision itself
packages/mindstone-core/src/knowledgebase/turn.ts|documentsKbRoot|2|the turn's one decision itself
packages/mindstone-core/src/knowledgebase/turn.ts|personaPrivateKnowledgebasesDir|2|the turn's one decision itself: a User agent's granted persona folder, worked out here
packages/mindstone-core/src/knowledgebase/vectors.ts|readKbVectors|1|the vectors file reader's definition
packages/mindstone-core/src/persona/components.ts|personaKnowledgebasesDir|2|resolveTurnComponents: where a persona's private KBs are, for the turn's one decision
packages/mindstone-core/src/persona/components.ts|readablePersonaKnowledgebasesDir|2|resolveTurnComponents: where a persona's private KBs are, for the turn's one decision
packages/mindstone-core/src/persona/components.ts|personaPrivateKnowledgebasesDir|2|the one folder check for resolveTurnComponents and the turn's one decision
packages/mindstone-core/src/persona/compose.ts|knowledgebasesDirFromConfig|2|persona editing and the proposal catalog (owner turns, Admin): the install's and persona KB ids
packages/mindstone-core/src/persona/compose.ts|personaKnowledgebasesDir|3|persona editing and the proposal catalog (owner turns, Admin): the install's and persona KB ids
packages/mindstone-core/src/persona/compose.ts|readablePersonaKnowledgebasesDir|2|persona editing and the proposal catalog (owner turns, Admin): the install's and persona KB ids
packages/mindstone-core/src/persona/compose.ts|listPrivateKnowledgebaseSources|2|persona editing and the proposal catalog (owner turns, Admin): the install's and persona KB ids
packages/mindstone-core/src/persona/compose.ts|loadableKnowledgebaseIds|3|persona editing and the proposal catalog (owner turns, Admin): the install's and persona KB ids
packages/mindstone-core/src/persona/compose.ts|privateKnowledgebaseLocation|1|persona editing and the proposal catalog (owner turns, Admin): the install's and persona KB ids
packages/mindstone-core/src/persona/compose.ts|knowledgebaseSourcesAt|2|persona editing and the proposal catalog (owner turns, Admin): the install's and persona KB ids
packages/mindstone-core/src/status/status.ts|knowledgebasesDirFromConfig|2|status on the host: the install's knowledge bases
packages/mindstone-core/src/status/status.ts|discoverMindStoneKnowledgebases|2|status on the host: the install's knowledge bases
packages/mindstone-gateway/src/index.ts|knowledgebasesForTurn|2|the gateway turn's knowledge bases, decided once from its store
packages/mindstone-gateway/src/index.ts|knowledgebasesDirFromConfig|6|the re-embed queue (background) and the Admin KB routes
packages/mindstone-gateway/src/index.ts|documentsKbRoot|3|the Admin's Documents upload routes, the default store
packages/mindstone-gateway/src/index.ts|personaKnowledgebasesDir|2|the turn's step id check: a persona's own folder
packages/mindstone-gateway/src/index.ts|readablePersonaKnowledgebasesDir|5|the re-embed queue (background) and the Admin persona KB routes
packages/mindstone-gateway/src/index.ts|createKnowledgebaseRecallProvider|2|the gateway turn's KB recall, on its knowledge bases
packages/mindstone-gateway/src/index.ts|discoverMindStoneKnowledgebases|2|the Admin KB list
packages/mindstone-gateway/src/index.ts|listKbDocuments|4|the Admin's Documents routes
packages/mindstone-gateway/src/index.ts|mindStoneKbStatus|3|the Admin KB routes
packages/mindstone-gateway/src/index.ts|locateSharedDocumentsKnowledgebase|2|the Admin's Documents upload routes
packages/mindstone-gateway/src/index.ts|listPrivateKnowledgebaseSources|2|persona KB routes (Admin)
packages/mindstone-gateway/src/index.ts|unknownKnowledgebaseIds|2|the turn's step id check, on the folder the turn's one decision names
packages/mindstone-gateway/src/index.ts|privateKnowledgebaseLocation|2|persona KB routes (Admin)
packages/mindstone-gateway/src/index.ts|knowledgebaseSourcesAt|4|persona KB routes (Admin)
packages/mindstone-gateway/src/kb-search-tool.ts|discoverKnowledgebaseRecall|2|kb_search, on the turn's knowledge bases; a KB's name from the folder its documents came from
packages/mindstone-gateway/src/kb-search-tool.ts|loadMindStoneKnowledgebase|2|kb_search, on the turn's knowledge bases; a KB's name from the folder its documents came from
packages/mindstone-cli/src/index.ts|ingestMindStoneKnowledgebase|2|the host's mindstone kb ingest
packages/mindstone-cli/src/index.ts|ingestApprovedPrivateKnowledgebase|2|the host's approvals apply: an approved persona proposal's private KB
packages/mindstone-core/src/knowledgebase/load.ts|loadFolderSourceDocuments|2|the KB library itself: ingest of a folder source
packages/mindstone-core/src/knowledgebase/load.ts|loadUrlSourceDocument|2|the KB library itself: ingest of a URL source
packages/mindstone-core/src/knowledgebase/load.ts|ingestMindStoneKnowledgebase|2|the KB library itself: ingest
packages/mindstone-core/src/knowledgebase/load.ts|ingestApprovedPrivateKnowledgebase|1|the KB library itself: definition
packages/mindstone-core/src/knowledgebase/load.ts|readKbReembedState|4|the KB library itself: status and re-embed
packages/mindstone-core/src/knowledgebase/load.ts|knowledgebaseReembedState|1|the KB library itself: definition
packages/mindstone-core/src/knowledgebase/load.ts|reembedStaleKnowledgebase|1|the KB library itself: definition
packages/mindstone-core/src/knowledgebase/load.ts|resetKnowledgebaseReembed|2|the KB library itself: definition, and the Admin's retry for User agents' Documents through it
packages/mindstone-core/src/knowledgebase/sources.ts|loadFolderSourceDocuments|1|the source readers' definitions
packages/mindstone-core/src/knowledgebase/sources.ts|loadUrlSourceDocument|1|the source readers' definitions
packages/mindstone-core/src/knowledgebase/vectors.ts|readKbReembedState|1|the re-embed state reader's definition
packages/mindstone-gateway/src/index.ts|ingestMindStoneKnowledgebase|3|the Admin persona KB ingest route and the Documents upload index
packages/mindstone-gateway/src/index.ts|ingestApprovedPrivateKnowledgebase|2|an approved persona proposal's private KB (Admin approval)
packages/mindstone-gateway/src/index.ts|knowledgebaseReembedState|2|the Admin KB lists
packages/mindstone-gateway/src/index.ts|reembedStaleKnowledgebase|3|the re-embed queue (background), and a User agent's own Documents through its target
packages/mindstone-gateway/src/index.ts|resetKnowledgebaseReembed|3|the Admin KB reset routes (install and persona KBs)
packages/mindstone-core/src/knowledgebase/load.ts|userAgentKnowledgebaseTargets|4|the KB library itself: the re-embed and the doctor's counts take only its targets
packages/mindstone-core/src/knowledgebase/turn.ts|userAgentKnowledgebaseTargets|1|the re-embed's User agent targets' definition, from the turn's one decision
packages/mindstone-gateway/src/index.ts|userAgentKnowledgebaseTargets|5|the re-embed queue (background: an owner's chat lists the stores, and each store's job its own as it starts and again before each batch) and the Admin's retry for User agents' Documents
packages/mindstone-core/src/doctor/doctor.ts|userAgentKnowledgebaseVectorCounts|2|doctor on the host: counts of User agents' Documents knowledge bases
packages/mindstone-core/src/knowledgebase/load.ts|userAgentKnowledgebaseVectorCounts|1|the KB library itself: definition
packages/mindstone-core/src/knowledgebase/load.ts|resetUserAgentKnowledgebaseReembed|1|the KB library itself: definition
packages/mindstone-gateway/src/index.ts|resetUserAgentKnowledgebaseReembed|2|the Admin's retry for User agents' Documents
`.trim().split("\n").map((line) => line.split("|"));
const want = new Map(ALLOWED.map(([file, name, count]) => [`${file} ${name}`, Number(count)]));
const sources = new Map();
const walk = (dir) => {
  for (const name of readdirSync(dir).sort()) {
    const path = join(dir, name);
    if (statSync(path).isDirectory()) walk(path);
    else if (/\.(ts|mts|cts|tsx|js|mjs|cjs)$/.test(name) && !/\.d\.[mc]?ts$/.test(name)) sources.set(relative(root, path), readFileSync(path, "utf8"));
  }
};
for (const pkg of readdirSync(join(root, "packages")).sort()) {
  const src = join(root, "packages", pkg, "src");
  try { if (statSync(src).isDirectory()) walk(src); } catch { /* a package without sources */ }
}
if (sources.size < 100) { console.error(`FAIL R1: control: only ${sources.size} source files found under packages/*/src`); process.exit(1); }
const PATTERNS = READERS.map((name) => [name, new RegExp(`(?<![\\w$])${name}(?![\\w$])`, "g")]);
// Every reference: the name not part of a longer name, on a line that doesn't start as a comment.
const count = (files) => {
  const got = new Map();
  for (const [file, text] of files) {
    const code = text.split("\n").filter((line) => !/^\s*(\/\/|\/\*|\*)/.test(line)).join("\n");
    for (const [name, pattern] of PATTERNS) {
      const references = code.match(pattern)?.length ?? 0;
      if (references > 0) got.set(`${file} ${name}`, references);
    }
  }
  return got;
};
const outside = (got) => {
  const wrong = [];
  for (const [key, references] of got) if (want.get(key) !== references) wrong.push(`${key}: ${references} reference(s), the list allows ${want.get(key) ?? 0}`);
  for (const [key, references] of want) if (!got.has(key)) wrong.push(`${key}: no reference, the list has ${references} (remove the line)`);
  return wrong;
};
// Each seeded reader must be seen, in a new file or one more in a listed file.
const CORE = `from "@mindstone-agent/core";`;
const GW = "packages/mindstone-gateway/src";
const SEEDS = [
  ["a direct call", `${GW}/seed.ts`, `import { discoverMindStoneKnowledgebases } ${CORE}\nexport const ids = (dir: string) => discoverMindStoneKnowledgebases(dir);\n`],
  ["a call in a nested folder", `${GW}/a/b/seed.ts`, `import { discoverMindStoneKnowledgebases } ${CORE}\nexport const ids = (dir: string) => discoverMindStoneKnowledgebases(dir);\n`],
  ["an import alias", `${GW}/seed.ts`, `import { knowledgebasesDirFromConfig as kbDir } ${CORE}\nexport const dir = () => kbDir(undefined);\n`],
  ["a namespace import", `${GW}/seed.ts`, `import * as core ${CORE}\nexport const ids = (dir: string) => core.discoverMindStoneKnowledgebases(dir);\n`],
  ["a name in brackets", `${GW}/seed.ts`, `import * as core ${CORE}\nexport const ids = (dir: string) => core["discoverMindStoneKnowledgebases"](dir);\n`],
  ["a call through .call", `${GW}/seed.ts`, `import { discoverMindStoneKnowledgebases } ${CORE}\nexport const ids = (dir: string) => discoverMindStoneKnowledgebases.call(null, dir);\n`],
  ["a function held in a const", `${GW}/seed.ts`, `import * as core ${CORE}\nconst read = core.discoverMindStoneKnowledgebases;\nexport const ids = (dir: string) => read(dir);\n`],
  ["a space before the parenthesis", `${GW}/seed.ts`, `import * as core ${CORE}\nexport const ids = (dir: string) => core.discoverMindStoneKnowledgebases (dir);\n`],
  ["a line break before the parenthesis", `${GW}/seed.ts`, `import * as core ${CORE}\nexport const ids = (dir: string) => core.discoverMindStoneKnowledgebases\n  (dir);\n`],
  ["a dynamic import", `${GW}/seed.ts`, `export const ids = async (dir: string) => (await import("@mindstone-agent/core")).discoverMindStoneKnowledgebases(dir);\n`],
  ["a JavaScript file", `${GW}/seed.js`, `import { discoverMindStoneKnowledgebases } ${CORE}\nexport const ids = (dir) => discoverMindStoneKnowledgebases(dir);\n`],
  ["an optional call", `${GW}/seed.ts`, `import * as core ${CORE}\nexport const kb = (dir: string) => core.loadMindStoneKnowledgebase?.(dir, "documents");\n`],
  ["the KB index reader", `${GW}/seed.ts`, `import { readMindStoneKbIndex } ${CORE}\nexport const index = readMindStoneKbIndex;\n`],
  ["the uploaded documents list", `${GW}/seed.ts`, `import { listKbDocuments } ${CORE}\nexport const list = listKbDocuments;\n`],
  ["one more decision in kb_search", `${GW}/kb-search-tool.ts`, `\nexport const again = knowledgebasesForTurn;\n`],
];
for (const [label, file, text] of SEEDS) {
  const files = new Map(sources);
  files.set(file, (files.get(file) ?? "") + text);
  if (!outside(count(files)).some((line) => line.startsWith(`${file} `))) { console.error(`FAIL R1: control: a seeded reader (${label}, in ${file}) is not seen`); process.exit(1); }
}
const wrong = outside(count(sources));
if (wrong.length) { console.error(`FAIL R1: a KB reader outside the allowlist: ${wrong.join("; ")}`); process.exit(1); }
console.log(`R1 ok (${want.size} listed references in ${sources.size} source files; ${SEEDS.length} seeded readers seen)`);
JS
node "${UNIT_DIR}/readers.mjs" || fail R1 "the KB reader allowlist (see above)"

# K4a to K4j: the persona knowledge base grant (#766), on knowledgebasesForTurn directly with filled grants, as #395
# will pass them and with the answering persona #398 will set. Production passes an empty list, so no User sees this yet.
# They run after the gateway turns and R1, so a mutant those catch is theirs to name.
# Each row checks its own guarantee, and each holds a control that only a working grant passes. The personas are
# their own folder here (personas.dir), so the gateway turns below keep the fixture above. Arguments name rows to run
# (none: every row, in order).
cat >"${UNIT_DIR}/persona-grant.mjs" <<'JS'
import { cpSync, mkdirSync, readFileSync, renameSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { randomUUID } from "node:crypto";
import { join } from "node:path";
const core = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-core/dist/index.js`);
const { kbSearchToolsForTurn } = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-gateway/dist/kb-search-tool.js`);
const D = process.env.DATA;
const U = process.env.UNIT_DIR;
const config = JSON.parse(readFileSync(process.env.CONFIG, "utf8"));
const F = (group, what) => { console.error(`FAIL ${group}: ${what}`); process.exit(1); };
const rows = process.argv.slice(2);
const runs = (row) => rows.length === 0 || rows.includes(row);
const atlas = core.pathsForAgent("ua-a1", { config });
const delta = core.pathsForAgent("ua-b1", { config });
const text = (turn, paths = atlas) => JSON.stringify(core.discoverKnowledgebaseRecall(turn, { paths }).documents);
const kinds = (turn) => turn.folders.map((folder) => folder.kind);
const personaFolders = (turn) => turn.folders.filter((folder) => folder.kind === "persona_private");
const heron = (mark) => `# The heron plan\n\nThe heron plan is ${mark}. Its marsh gate opens at dawn.\n`;
// An item's install id, as the design's "Grants follow the item" names it: .mindstone-install.json in its folder.
const ids = new Map();
const stamp = (dir, id = randomUUID()) => { writeFileSync(join(dir, ".mindstone-install.json"), JSON.stringify({ installId: id }) + "\n"); ids.set(dir, id); return id; };
const P = join(U, "personas");
const persona = (id, withDefinition = true) => {
  mkdirSync(join(P, id, "knowledgebases"), { recursive: true });
  if (withDefinition) writeFileSync(join(P, id, "PERSONA.md"), `# ${id}\n\nThe ${id} persona.\n`);
  stamp(join(P, id));
};
const privateKb = async (personaId, kbId, mark, extra = {}) => {
  const root = join(P, personaId, "knowledgebases");
  mkdirSync(join(root, kbId, "sources"), { recursive: true });
  writeFileSync(join(root, kbId, "kb.json"), JSON.stringify({ name: `${personaId} ${kbId}`, description: `${kbId} for the heron work`, ...extra }));
  writeFileSync(join(root, kbId, "sources", `${mark.toLowerCase()}.md`), heron(mark));
  const done = await core.ingestMindStoneKnowledgebase(root, kbId, extra.externalSources ? {} : { noLinks: true });
  if (!done.ok) F("K4", `control: ${personaId}/${kbId} did not ingest: ${done.error}`);
  stamp(join(root, kbId));
};
persona("house");
persona("yard");
// A persona folder with private knowledge bases and install ids but no definition: the install can't load it.
persona("ghost", false);
await privateKb("house", "house-notes", "HERON-GRANT-NOTES");
await privateKb("house", "house-extra", "HERON-GRANT-EXTRA");
// A private KB of its own named documents: never the install's Documents.
await privateKb("house", "documents", "HERON-GRANT-HOUSE-DOCS");
await privateKb("yard", "yard-notes", "HERON-GRANT-YARD");
await privateKb("ghost", "ghost-notes", "HERON-GRANT-GHOST");
// A private KB whose kb.json also names a folder on the host and a URL (as the Admin's persona KB routes may add),
// ingested with links allowed, as an Admin's ingest is: its index then holds their text beside its own source file.
const hostNotes = join(U, "persona-host-notes");
mkdirSync(hostNotes, { recursive: true });
writeFileSync(join(hostNotes, "heron-grant-folder.md"), heron("HERON-GRANT-FOLDER"));
const page = createServer((_req, res) => { res.writeHead(200, { "content-type": "text/markdown" }); res.end(heron("HERON-GRANT-URL")); });
await new Promise((ready) => page.listen(0, "127.0.0.1", ready));
process.env.MINDSTONE_KB_PRIVATE_HOSTS = "any";
await privateKb("house", "house-wide", "HERON-GRANT-WIDE", { externalSources: [{ id: "notes", type: "folder", path: hostNotes }, { id: "page", type: "url", url: `http://127.0.0.1:${page.address().port}/heron.md` }] });
delete process.env.MINDSTONE_KB_PRIVATE_HOSTS;
page.close();
const wideIndex = readFileSync(join(P, "house", "knowledgebases", "house-wide", "index.json"), "utf8");
for (const mark of ["HERON-GRANT-WIDE", "HERON-GRANT-FOLDER", "HERON-GRANT-URL"]) if (!wideIndex.includes(mark)) F("K4g", `control: the index of house-wide does not hold ${mark}`);
// A grant entry: a persona and one of its private knowledge bases, each with the install id recorded when it was granted.
const entry = (personaId, kbId) => ({ persona: personaId, personaInstallId: ids.get(join(P, personaId)), kb: kbId, kbInstallId: ids.get(join(P, personaId, "knowledgebases", kbId)) });
const grant = (...entries) => ({ documents: true, available: [], personaKnowledgebases: entries });
// A User agent's components as #398 will set them: the enabled persona answering, no lists.
const answering = (personaId) => ({ ...(personaId ? { personaId } : {}), skills: [], globalKnowledgebases: [], stepKnowledgebases: [] });
const sink = (grants, components, { paths = atlas, personasDir = P } = {}) => core.knowledgebasesForTurn({ config: { ...config, personas: { ...config.personas, dir: personasDir } }, paths, audience: "agent_owner", components, ...(grants ? { grants } : {}) });
const NOTES = grant(entry("house", "house-notes"));

if (runs("K4a")) {
  // K4a: a grant present: the answering persona's granted private KB is read, by recall and by kb_search.
  const turn = sink(NOTES, answering("house"));
  if (!text(turn).includes("HERON-GRANT-NOTES")) F("K4a", "control: a filled persona knowledge base grant is not read (HERON-GRANT-NOTES)");
  const [tool] = kbSearchToolsForTurn({ config, paths: atlas, audience: "agent_owner", knowledgebases: turn, embedder: () => undefined });
  if (!tool) F("K4a", "control: kb_search is not offered");
  if (!/house-notes "[^"]*" \(this persona's own\)/.test(tool.description ?? "")) F("K4a", `kb_search's description does not list house-notes as this persona's own: ${String(tool.description).slice(0, 300)}`);
  const found = JSON.stringify(await tool.execute("k4a", { query: "marsh gate opens at dawn", kb: "house-notes" }));
  if (!found.includes("HERON-GRANT-NOTES")) F("K4a", `kb_search did not find the granted persona knowledge base: ${found.slice(0, 300)}`);
  console.log("K4a ok");
}
if (runs("K4b")) {
  // K4b: a grant absent (empty, its key left out, or none given): no persona folder at all, even with a persona's
  // private KB in the turn's components. Controls: the same turn with the grant reads it, and the default store's owner
  // turn with those components reads the fixture's persona KB.
  if (!text(sink(NOTES, answering("house"))).includes("HERON-GRANT-NOTES")) F("K4b", "control: a filled persona knowledge base grant is not read");
  const fixtureHouse = { personaId: "house", dir: join(D, "personas", "house", "knowledgebases") };
  if (!text(core.knowledgebasesForTurn({ config, paths: core.defaultAgentPaths(), audience: "owner", components: { privateKnowledgebases: fixtureHouse } }), core.defaultAgentPaths()).includes("HERON-PERSONA-PRIV")) F("K4b", "control: the default store's owner turn does not read the persona's private KB");
  const unitHouse = { personaId: "house", dir: join(P, "house", "knowledgebases") };
  for (const [grantLabel, grants] of [["an empty persona knowledge base grant", grant()], ["no persona knowledge base key", { documents: true, available: [] }], ["no grant given", undefined]]) {
    for (const [label, components] of [["a persona's private KB in its components", { ...answering("house"), privateKnowledgebases: fixtureHouse }], ["a persona's lists and private KB", { personaId: "house", globalKnowledgebases: ["handbook"], stepKnowledgebases: ["house-notes"], privateKnowledgebases: unitHouse }]]) {
      const turn = sink(grants, components);
      if (kinds(turn).includes("persona_private")) F("K4b", `with ${grantLabel} and ${label}, a User store has a persona folder: ${JSON.stringify(personaFolders(turn))}`);
      if (/HERON-PERSONA-PRIV|HERON-GRANT-/.test(text(turn))) F("K4b", `with ${grantLabel} and ${label}, a User store reads the persona's private KB`);
    }
  }
  console.log("K4b ok");
}
if (runs("K4c")) {
  // K4c: a partial grant reads exactly the KBs it names: never the persona's other private KBs.
  const turn = sink(grant(entry("house", "house-notes"), entry("house", "house-notes")), answering("house"));
  if (!text(turn).includes("HERON-GRANT-NOTES")) F("K4c", "control: a filled persona knowledge base grant is not read");
  for (const [mark, kb] of [["HERON-GRANT-EXTRA", "house-extra"], ["HERON-GRANT-WIDE", "house-wide"], ["HERON-GRANT-HOUSE-DOCS", "documents"]]) if (text(turn).includes(mark)) F("K4c", `a partial grant read ${kb}, which it doesn't name (${mark})`);
  const folders = personaFolders(turn);
  if (folders.length !== 1 || JSON.stringify(folders[0].only) !== JSON.stringify(["house-notes"])) F("K4c", `a partial grant has persona folders ${JSON.stringify(folders.map((folder) => folder.only))}, not one with house-notes alone`);
  console.log("K4c ok");
}
if (runs("K4d")) {
  // K4d: a grant reaches only the persona answering the turn: never another persona's, and none when no persona
  // answers or the answering persona failed to load. Control: the other persona's grant reads when it answers.
  if (!text(sink(grant(entry("yard", "yard-notes")), answering("yard"))).includes("HERON-GRANT-YARD")) F("K4d", "control: a grant for yard is not read when yard answers");
  for (const [label, grants, components] of [
    ["a grant for yard while house answers", grant(entry("yard", "yard-notes")), answering("house")],
    ["an entry naming yard that carries house's install ids and a house KB, while house answers", grant({ ...entry("house", "house-extra"), persona: "yard" }), answering("house")],
    ["a grant for house with no answering persona", NOTES, answering(undefined)],
    ["a grant for house while house failed to load", NOTES, { personaId: "house", skills: [], globalKnowledgebases: [], loadFailed: true }],
  ]) {
    const turn = sink(grants, components);
    if (kinds(turn).includes("persona_private") || /HERON-GRANT-/.test(text(turn))) F("K4d", `${label} read a persona knowledge base: ${JSON.stringify(personaFolders(turn))}`);
  }
  console.log("K4d ok");
}
if (runs("K4e")) {
  // K4e: a grant is bound to both install ids recorded when it was granted (the published copy, #766 answer 1). A
  // persona or a KB removed and made again under the same id has a new install id, and the old grant reads nothing until
  // it is granted again; an entry or an item without one reads nothing. Control: the recorded ids read.
  if (!text(sink(NOTES, answering("house"))).includes("HERON-GRANT-NOTES")) F("K4e", "control: a filled persona knowledge base grant is not read");
  const personaDir = join(P, "house");
  const kbDir = join(P, "house", "knowledgebases", "house-notes");
  const keep = (dir) => readFileSync(join(dir, ".mindstone-install.json"), "utf8");
  const put = (dir, body) => writeFileSync(join(dir, ".mindstone-install.json"), body);
  const personaFile = keep(personaDir);
  const kbFile = keep(kbDir);
  const none = (label) => {
    const turn = sink(NOTES, answering("house"));
    if (kinds(turn).includes("persona_private") || text(turn).includes("HERON-GRANT-NOTES")) F("K4e", `${label} is still granted`);
  };
  put(personaDir, JSON.stringify({ installId: randomUUID() }));
  none("a persona recreated under the same id (a new install id)");
  put(personaDir, personaFile);
  put(kbDir, JSON.stringify({ installId: randomUUID() }));
  none("a knowledge base recreated under the same id (a new install id)");
  rmSync(join(kbDir, ".mindstone-install.json"));
  none("a knowledge base with no install id");
  put(kbDir, kbFile);
  rmSync(join(personaDir, ".mindstone-install.json"));
  none("a persona with no install id");
  put(personaDir, personaFile);
  // The install id file is read without following links: a link to a file with the right id is not one.
  renameSync(join(kbDir, ".mindstone-install.json"), join(U, "house-notes-install.json"));
  symlinkSync(join(U, "house-notes-install.json"), join(kbDir, ".mindstone-install.json"));
  none("a knowledge base whose install id file is a link");
  rmSync(join(kbDir, ".mindstone-install.json"));
  put(kbDir, kbFile);
  // The value builtin belongs to skills that come from code: a file saying it is never an install id.
  put(kbDir, JSON.stringify({ installId: "builtin" }));
  if (kinds(sink(grant({ ...entry("house", "house-notes"), kbInstallId: "builtin" }), answering("house"))).includes("persona_private")) F("K4e", "a knowledge base whose install id file says builtin is still granted");
  put(kbDir, kbFile);
  for (const [label, wrong] of [["an entry with no install ids", { persona: "house", kb: "house-notes" }], ["an entry naming its persona's install id as the knowledge base's", { ...entry("house", "house-notes"), kbInstallId: ids.get(personaDir) }]]) {
    const turn = sink(grant(wrong), answering("house"));
    if (kinds(turn).includes("persona_private")) F("K4e", `${label} is still granted`);
  }
  if (!text(sink(NOTES, answering("house"))).includes("HERON-GRANT-NOTES")) F("K4e", "control: the grant is not read once the install ids are put back");
  console.log("K4e ok");
}
if (runs("K4f")) {
  // K4f: links are refused. Copies of the personas folder: one where the granted KB's index.json is a link, one where
  // the persona's knowledgebases folder is a link, one where the persona's folder is a link. None is read (control: the
  // real folder is, K4a's).
  if (!text(sink(NOTES, answering("house"))).includes("HERON-GRANT-NOTES")) F("K4f", "control: a filled persona knowledge base grant is not read");
  const indexLink = join(U, "personas-index-link");
  cpSync(P, indexLink, { recursive: true });
  const notes = join(indexLink, "house", "knowledgebases", "house-notes");
  renameSync(join(notes, "index.json"), join(U, "house-notes-index.json"));
  symlinkSync(join(U, "house-notes-index.json"), join(notes, "index.json"));
  if (text(sink(NOTES, answering("house"), { personasDir: indexLink })).includes("HERON-GRANT-NOTES")) F("K4f", "a persona knowledge base whose index.json is a link was read");
  const kbsLink = join(U, "personas-kbs-link");
  mkdirSync(join(kbsLink, "house"), { recursive: true });
  for (const name of ["PERSONA.md", ".mindstone-install.json"]) cpSync(join(P, "house", name), join(kbsLink, "house", name));
  symlinkSync(join(P, "house", "knowledgebases"), join(kbsLink, "house", "knowledgebases"));
  if (text(sink(NOTES, answering("house"), { personasDir: kbsLink })).includes("HERON-GRANT-NOTES")) F("K4f", "a persona whose knowledgebases folder is a link was read");
  const personaLink = join(U, "personas-persona-link");
  mkdirSync(personaLink, { recursive: true });
  symlinkSync(join(P, "house"), join(personaLink, "house"));
  if (text(sink(NOTES, answering("house"), { personasDir: personaLink })).includes("HERON-GRANT-NOTES")) F("K4f", "a persona whose folder is a link was read");
  console.log("K4f ok");
}
if (runs("K4g")) {
  // K4g: a granted persona KB reads only its own source files: the folder and URL sources its kb.json names are left
  // out (their entries are in its index: checked when it was made). Control: its own source file is read.
  const turn = sink(grant(entry("house", "house-wide")), answering("house"));
  for (const [mark, what] of [["HERON-GRANT-FOLDER", "a folder source"], ["HERON-GRANT-URL", "a URL source"]]) if (text(turn).includes(mark)) F("K4g", `${what} of a persona knowledge base was read (${mark})`);
  if (!text(turn).includes("HERON-GRANT-WIDE")) F("K4g", "control: the persona knowledge base's own source file is not read");
  console.log("K4g ok");
}
if (runs("K4h")) {
  // K4h: a grant naming documents reads the persona's own private KB of that name, never the install's Documents, and
  // the folder is the persona's own, worked out by the sink: a turn whose components point the persona's private KBs at
  // the install's folder or at another User's agent store reads neither.
  for (const [label, dir, marks] of [["the install's knowledge bases folder", join(D, "knowledgebases"), [["HERON-INSTALL-DOCS", "the install's Documents"], ["HERON-INSTALL-SHARED", "the install's other knowledge base"]]], ["another User's agent store", join(D, "agents", "ua-b1", "knowledgebases"), [["HERON-OWN-B1", "another User's Documents"]]]]) {
    const turn = sink(grant(entry("house", "documents")), { ...answering("house"), privateKnowledgebases: { personaId: "house", dir } });
    for (const [mark, what] of marks) if (text(turn).includes(mark)) F("K4h", `a grant naming documents, with the components pointing at ${label}, read ${what} (${mark})`);
    if (!text(turn).includes("HERON-GRANT-HOUSE-DOCS")) F("K4h", `control: with the components pointing at ${label}, the persona's own documents KB is not read`);
    if (personaFolders(turn).some((folder) => folder.dir !== join(P, "house", "knowledgebases"))) F("K4h", `the persona folder is not the persona's own: ${JSON.stringify(personaFolders(turn).map((folder) => folder.dir))}`);
  }
  console.log("K4h ok");
}
if (runs("K4i")) {
  // K4i: across Users. User two's agent with the grant reads the persona KB and its own Documents, never User one's
  // (control). User one's agent's knowledge bases, with a persona folder, are refused by every reader in User two's
  // agent's turn. A grant one turn had never reaches the next: User two's turn with an empty grant reads none of it.
  const deltaTurn = sink(NOTES, answering("house"), { paths: delta });
  const deltaText = text(deltaTurn, delta);
  if (!deltaText.includes("HERON-GRANT-NOTES") || !deltaText.includes("HERON-OWN-B1")) F("K4i", "control: User two's agent with the grant does not read the persona knowledge base and its own Documents");
  if (deltaText.includes("HERON-OWN-A1")) F("K4i", "User two's agent with the grant read User one's agent's Documents (HERON-OWN-A1)");
  const atlasTurn = sink(NOTES, answering("house"));
  for (const [reader, read] of [
    ["discoverKnowledgebaseRecall", () => core.discoverKnowledgebaseRecall(atlasTurn, { paths: delta })],
    ["createKnowledgebaseRecallProvider", () => core.createKnowledgebaseRecallProvider(atlasTurn, { paths: delta })],
    ["kb_search", () => kbSearchToolsForTurn({ config, paths: delta, audience: "agent_owner", knowledgebases: atlasTurn, embedder: () => undefined })],
  ]) {
    let refused;
    try { read(); } catch (error) { refused = error; }
    if (!refused || !/another agent store/.test(String(refused.message))) F("K4i", `${reader} read User one's agent's knowledge bases, with a persona folder, in the turn of ua-b1`);
  }
  if (/HERON-GRANT-/.test(text(sink(grant(), answering("house"), { paths: delta }), delta))) F("K4i", "User two's turn with an empty grant read a persona knowledge base granted on another turn");
  console.log("K4i ok");
}
if (runs("K4j")) {
  // K4j: an entry naming a persona the install can't load (its folder, private KBs and install ids are there, its
  // PERSONA.md is not) grants nothing, even when the turn names it as answering. Control: with its definition put back,
  // the same grant reads.
  const GHOST = grant(entry("ghost", "ghost-notes"));
  const turn = sink(GHOST, answering("ghost"));
  if (kinds(turn).includes("persona_private") || text(turn).includes("HERON-GRANT-GHOST")) F("K4j", "an entry for a persona the install can't load (no PERSONA.md) read its knowledge base (HERON-GRANT-GHOST)");
  writeFileSync(join(P, "ghost", "PERSONA.md"), "# ghost\n\nThe ghost persona.\n");
  const loaded = text(sink(GHOST, answering("ghost")));
  rmSync(join(P, "ghost", "PERSONA.md"));
  if (!loaded.includes("HERON-GRANT-GHOST")) F("K4j", "control: the grant is not read once the persona can load");
  console.log("K4j ok");
}
JS
node "${UNIT_DIR}/persona-grant.mjs" || fail K4 "the persona knowledge base grant read directly (see above)"

echo "User agent knowledge bases smoke test passed."
