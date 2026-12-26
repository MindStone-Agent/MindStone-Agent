#!/usr/bin/env bash
set -euo pipefail

# The knowledge base re-embed covers User agents' own Documents knowledge bases (#767). Non-live: a real gateway on mock
# routing (no model is called), Users' agents on with signed identity, and a stub embedder on this machine whose vectors
# follow a topic per document, so a question that shares no word with a document finds it only by meaning. The embedder
# change is a change of memory.embeddingProvider's model (m1, then m2, then m3), which the gateway reads per request.
# Seeded, each embedded with m1 as ingest does: the install's Documents and an install KB (garage: sedans); User one's
# agents Atlas (ua-a1: bread), Beacon (ua-a2: tomatoes, Ranked Recall off), Cinder (ua-a3: its index.json a link to
# its own index moved to the host), Ember (ua-a4: violins, also holding a folder source, a URL source, a source file that became a link and
# a removed document in its index) and Flint (ua-a5: eight parts, for a removal mid-run); User two's agent Delta (ua-b1:
# boats). Rows:
#   U0 control with m1: each store's vectors say m1; the doctor counts 5 current, 1 can't be read; Atlas recalls its
#      own document by meaning
#   U1 after the change to m2, the doctor counts the User stores waiting (5) and the one that can't be read, and its
#      text holds no agent id
#   U2 a User agent's own chat (Delta's) embeds its own store again and only its own: every other store's files, the
#      install's knowledge bases included, are byte-for-byte unchanged, nothing else was sent to the embedder, and its
#      vectors are bound to its own index
#   U3 a User store's re-embed is never held back by the install's Documents being indexed (its own in-flight key):
#      Atlas's chat embeds its store again while the install's Documents index runs; Atlas then recalls by meaning
#   U4 a removal marked while a User store is embedded again stops the run: nothing more is written into that store
#   U5 an owner's chat with the install's Auto Recall off still embeds User stores again (the gate split), each in its
#      own job, Beacon (Ranked Recall off) included and Ember as well as Cinder's store that can't be read, while the
#      install's own KBs wait for its Auto Recall; Cinder's store, a link in it, is never embedded again
#   U6 only the entries a User turn may read are sent to the embedder: never a folder source's, a URL source's, a
#      linked source file's or a removed document's (#530's own rule); Ember then recalls its own document by meaning
#   U7 with the install's Auto Recall on again the install's KBs are embedded again as before and recalled by meaning;
#      the doctor then counts none waiting; every store's vectors are bound to its own index
#   U8 unit (no gateway): the re-embed refuses a target userAgentKnowledgebaseTargets didn't make, a folder other than
#      its target's, and a store whose knowledge bases folder was swapped for a link after it was resolved; the in-flight
#      key is per store
#   U16 to U18 (run after U8) after a change to m5, with Flint listed again: one owner's chat queues a job for the
#      install and for each listed User store (five of them to embed again), and at most two run at once: U16 all of
#      them finish, U17 at most
#      two are in flight at any moment (from the stub's request times), U18 a second owner's chat while they are queued
#      adds no second job for a scope already queued or running (the install's job is running then, and Flint's queued
#      and held slow, so a second job for either would send entries its first job sends)
#   U19, U20 after a change to m6, while Delta's own job is running (the stub slow for its text), an owner's chat that
#      ends still embeds the install's knowledge bases (U19) and the other User stores (U20) again without waiting for it
#   U21 after a change to m7, while Atlas's own job is running, Delta's own chat embeds Delta's store again without
#      waiting for it
#   U9 after a change to m3, the embedder refuses Atlas's and Beacon's text for one owner's chat (a counted failure
#      each, for U11); then given-up User stores: the doctor counts them, the Admin's retry for User agents (counts
#      only) clears them, a User's and an unsigned caller are refused
#   U10 Users' agents off: an owner's chat embeds no User store; turned on again, the next owner's chat embeds one
#      without waiting out the pause
#   U13 (run after U10) after a change to m4, with Users' agents off and the install's Auto Recall off, an owner's
#      chat; then Auto Recall on, and the owner's next chat embeds the install's stale knowledge bases again (the
#      pause a scan with Auto Recall off left ends when it is turned on)
#   U14 Beacon's knowledge bases folder can't be listed, between Atlas and Ember: owners' chats still embed Atlas, Ember
#      and Delta again, the doctor counts Beacon's store as one that can't be read, and no gateway log or audit line
#      names an agent's id or a path (the log gives only a count)
#   U15 unit (no gateway): Beacon's own folder swapped for a link to Delta's after the stores were listed: Beacon's
#      re-embed and reset change none of Delta's files and send nothing to the embedder
#   U22 (run after U15) the doctor counts a store whose Documents sources folder can't be listed as one that can't be
#      read: after a change to m8 (its vectors stale), and with m4 (its vectors current)
#   P1 (run after U22) after a change to m9, an owner's chat queues the jobs; the embedder changes to m10 while they are
#      queued, and no chat follows: every job that starts after the change sends its text with m10 and leaves m10
#      vectors (a job reads the config when it starts)
#   P2 after a change to m11, an owner's chat queues the jobs; Users' agents are turned off while they are queued, and
#      no chat follows: no queued store job sends a store's text or writes a store after the switch goes off (only the
#      jobs running then go on)
#   P3 after a change to m12, an owner's chat queues the jobs; Users' agents are turned off and an owner's chat follows,
#      so the queued store jobs start with the switch off; turned on again, the first owner's chat embeds those stores
#      again with no Admin's retry (a job that found its store not listed leaves no pause)
#   U23 after a change to m13, two User agents' own jobs fail (the admin audit can't be written when they end); an
#      owner's chat after them still embeds two other stores again (a job that fails frees its slot)
#   J1 to J4 (run after U23) a running job reads the config again before each batch (one entry a request): Flint's own
#      job (each entry answered after 1.5 s) is changed under once its first entry is in. Each time no later entry
#      reaches the old embedder, Flint's files are unchanged, no re-embed state or audit line is left, and Flint's next
#      chat embeds it at the new destination
#   J1 the model changes (m14 to m15); then the same for the install's job on its two-entry Documents knowledge base
#      (Users' agents off, so it runs alone)
#   J2 a registered enterprise endpoint, the same model: its address moves (the stub as 127.0.0.1, then localhost),
#      then its key changes
#   J3 Users' agents turned off; on again, Flint's next chat embeds it (the stopped job left no pause)
#   J4 its store no longer listed, its agent still listed: knowledge base recall turned off (a removal is U4)
#   J5, J6 the install's job (Users' agents off, so it runs alone) on its two-entry Documents knowledge base, after a
#      change to m21 (J5) and m22 (J6): the install's Auto Recall (J5) or knowledge base recall (J6) turned off once
#      its first entry is in; no later entry is sent, its Documents is unchanged, no audit line; turned on again, the
#      next owner's chats embed it (the stopped job left no pause)
#   U11 (run after J6) counts only: no User agent's id in the doctor, the retry's answers, the gateway log's knowledge
#      base lines or the admin audit's knowledge base lines, a failed re-embed's lines included
#   U12 the doctor reads at most 200 User stores a run and says how many more it didn't check
# SMOKE_KEEP_GOING=1 records each failure and goes on (to show which rows fail on a tree without this change); the
# exit is still 1 on any failure. Binds gateway port base+163 and the stub embedder's port base+164.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-user-agent-kb-reembed.XXXXXX")"
LOG_DIR="${TEMP_RUNTIME}/logs"
UNIT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-user-agent-kb-reembed-units.XXXXXX")"
mkdir -p "${LOG_DIR}"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 163))"
EMBED_PORT="$((SMOKE_PORT_BASE + 164))"
BASE="http://127.0.0.1:${GATEWAY_PORT}"

cleanup() {
  for pid in ${gateway_pid:-} ${embed_pid:-}; do kill "${pid}" >/dev/null 2>&1 || true; wait "${pid}" >/dev/null 2>&1 || true; done
  rm -rf "${TEMP_RUNTIME}" "${UNIT_DIR}"
}
trap cleanup EXIT

for port in "${GATEWAY_PORT}" "${EMBED_PORT}"; do
  if (exec 3<>"/dev/tcp/127.0.0.1/${port}") 2>/dev/null; then
    echo "FAIL: port ${port} is already in use; stop what listens there or set MINDSTONE_SMOKE_PORT_BASE to a free range" >&2
    exit 1
  fi
done

fail() { echo "FAIL $1: $2" >&2; [[ -f "${DATA:-/nonexistent}/gateway/gateway.log" ]] && tail -20 "${DATA}/gateway/gateway.log" >&2; exit 1; }

RAND="$(node -e 'console.log(require("node:crypto").randomBytes(12).toString("hex"))')"
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export UKR_GATEWAY_TOKEN="user-agent-kb-reembed-gateway-${RAND}"
export UKR_ADMIN_TOKEN="user-agent-kb-reembed-admin-${RAND}"
export EMBEDDER_BASE_URL="http://127.0.0.1:${EMBED_PORT}/v1"
export EMBEDDER_TIMEOUT_MS=20000
export EMBED_PORT
export STUB="http://127.0.0.1:${EMBED_PORT}"

cd "${PROJECT_ROOT}"
echo "== User agent knowledge base re-embed smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >"${LOG_DIR}/init.log"
DATA="${TEMP_RUNTIME}/mindstone"
CONFIG="${DATA}/config.json"
export DATA CONFIG UNIT_DIR PROJECT_ROOT BASE

# The stub embedder: one dimension a topic, so meaning matches with no shared words. Every text it is sent is kept,
# with the model it was asked for, the Host and Authorization headers it came with (`host`, `key`), and the times it came
# in (`t`) and was answered (`end`). `refuse` (a text) answers 400
# for a request holding it (a list: any of them); `slow` ({ text, ms }, or a list of them) waits that long before answering a
# request holding its text; `delay` (ms) waits that long before answering any request.
cat >"${UNIT_DIR}/embedder.mjs" <<'JS'
import { createServer } from "node:http";
const TOPICS = [
  /\b(sedan|tire|tires|automobile|wheels|vehicle)\b/i,
  /\b(bread|oven|bake|dough|kitchen|flour|loaves)\b/i,
  /\b(tomato|tomatoes|soil|garden|seedlings|loamy)\b/i,
  /\b(sail|hull|boat|vessel|mast|harbor)\b/i,
  /\b(violin|cello|orchestra|strings|bow)\b/i,
  /\b(lantern|candle|wick|glow)\b/i,
  /mindstone embedding health check/i,
];
const state = { refuse: undefined, slow: undefined, delay: 0, requests: [] };
const vectorFor = (text) => {
  const vector = TOPICS.map((pattern) => (pattern.test(text) ? 1 : 0));
  vector.push(vector.every((value) => value === 0) ? 1 : 0);
  return vector;
};
createServer((req, res) => {
  const chunks = [];
  req.on("data", (chunk) => chunks.push(chunk));
  req.on("end", () => {
    const raw = Buffer.concat(chunks).toString("utf8");
    const json = (status, body) => { res.writeHead(status, { "content-type": "application/json" }); res.end(JSON.stringify(body)); };
    if (req.url === "/_test/state") return json(200, state);
    if (req.url === "/_test/set") { Object.assign(state, JSON.parse(raw)); return json(200, {}); }
    if (req.url === "/_test/clear") { state.requests = []; return json(200, {}); }
    if (req.method !== "POST" || req.url !== "/v1/embeddings") return json(404, {});
    const body = JSON.parse(raw);
    const input = Array.isArray(body.input) ? body.input : [body.input];
    const request = { model: body.model, input, t: Date.now(), host: req.headers.host, key: req.headers.authorization };
    state.requests.push(request);
    const send = (status, payload) => { request.end = Date.now(); json(status, payload); };
    if ([].concat(state.refuse ?? []).some((refused) => input.some((text) => text.includes(refused)))) return send(400, { error: { message: "refused" } });
    const answer = () => send(200, { object: "list", model: body.model, data: input.map((text, index) => ({ object: "embedding", index, embedding: vectorFor(text) })) });
    const wait = Math.max(state.delay ?? 0, ...[].concat(state.slow ?? []).filter((slow) => input.some((text) => text.includes(slow.text))).map((slow) => slow.ms));
    if (wait > 0) setTimeout(answer, wait);
    else answer();
  });
}).listen(Number(process.env.EMBED_PORT), "127.0.0.1", () => console.log("stub embedder up"));
JS
node "${UNIT_DIR}/embedder.mjs" >"${LOG_DIR}/embedder.log" 2>&1 &
embed_pid=$!
for _ in $(seq 1 40); do curl -s "${STUB}/_test/state" >/dev/null 2>&1 && break; sleep 0.25; done
curl -s "${STUB}/_test/state" >/dev/null || fail U0 "the stub embedder did not start"

UKR_IDENTITY_KEYS="$(node --input-type=module -e 'import { generateIdentityKeys } from "./scripts/lib/sign-identity.mjs"; console.log(JSON.stringify(generateIdentityKeys()));')"
export UKR_IDENTITY_KEYS

python3 - <<'PY'
import json, os
p = os.environ["CONFIG"]
d = os.environ["DATA"]
c = json.load(open(p))
c["routing"] = {"mode": "mock", "defaultAgentId": "default", "defaultModel": "mindstone/mock", "mock": {"responsePrefix": "reembed"}}
c["session"] = {"mode": "single", "defaultSessionKey": "agent:default:main"}
c["onboarding"] = {**c.get("onboarding", {}), "identity": {"mode": "defer"}}
c["memory"] = {"autoRecall": True, "embeddingProvider": "ollama:m1", "implicitLearning": {"enabled": False}}
c["multiUser"] = {"enabled": True}
c.setdefault("gateway", {})["auth"] = {"mode": "token", "tokenEnv": "UKR_GATEWAY_TOKEN"}
c["gateway"]["consoleIdentity"] = {"publicKeys": [json.loads(os.environ["UKR_IDENTITY_KEYS"])["publicKey"]]}
c["gateway"]["admin"] = {"tokenEnv": "UKR_ADMIN_TOKEN"}
c["gateway"]["http"] = {"chatCompletions": {"enabled": True}}
json.dump(c, open(p, "w"), indent=2)
def rec(i, owner, name, ranked=True):
    return {"id": i, "ownerKey": owner, "name": name, "description": "", "model": "mindstone/mock", "rankedRecall": ranked, "enabledPersonas": [], "skills": [], "sandbox": None, "createdAt": "2026-12-11T00:00:00Z", "updatedAt": "2026-12-11T00:00:00Z"}
os.makedirs(d + "/agents", exist_ok=True)
json.dump({"version": 2, "agents": [
  rec("ua-a1", "console:user-one", "Atlas"),
  rec("ua-a2", "console:user-one", "Beacon", False),
  rec("ua-a3", "console:user-one", "Cinder"),
  rec("ua-a4", "console:user-one", "Ember"),
  rec("ua-b1", "console:user-two", "Delta"),
  rec("ua-a5", "console:user-one", "Flint"),
]}, open(d + "/agents/index.json", "w"))
for i in ["ua-a1", "ua-a2", "ua-a3", "ua-a4", "ua-b1", "ua-a5"]:
    os.makedirs(d + "/agents/" + i, exist_ok=True)
PY

# The knowledge bases, each made where it lives and embedded with m1 as ingest embeds them.
cat >"${UNIT_DIR}/seed.mjs" <<'JS'
import { mkdirSync, readFileSync, renameSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { join } from "node:path";
const core = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-core/dist/index.js`);
const D = process.env.DATA;
const config = JSON.parse(readFileSync(process.env.CONFIG, "utf8"));
const embedder = core.createMemoryEmbeddingProvider(config);
const F = (what) => { console.error(what); process.exit(1); };
const ingest = async (root, id, options = { noLinks: true }) => {
  const done = await core.ingestMindStoneKnowledgebase(root, id, { ...options, embedder });
  if (!done.ok) F(`${id} in ${root}: ${done.error}`);
  if (done.vectors?.state !== "ready") F(`${id} in ${root}: not embedded at ingest: ${JSON.stringify(done.vectors)}`);
};
// Documents KBs, as the upload route makes them: staged, uploaded documents, committed, then indexed.
const uploaded = async (root, docs) => {
  const staged = core.stageSharedDocumentsKnowledgebase(root);
  const stored = docs.map((doc) => core.storeKbDocument(staged.dir, doc));
  staged.commit();
  await ingest(root, "documents");
  return stored;
};
const store = (id) => join(D, "agents", id, "knowledgebases");
await uploaded(join(D, "knowledgebases"), [{ title: "install-docs.md", content: "# Install notes\n\nThe lantern wick needs trimming. MARK-INSTALL-DOCS\n" }]);
mkdirSync(join(D, "knowledgebases", "garage", "sources"), { recursive: true });
writeFileSync(join(D, "knowledgebases", "garage", "kb.json"), JSON.stringify({ name: "Garage", version: "0.1.0" }));
writeFileSync(join(D, "knowledgebases", "garage", "sources", "fleet.md"), "# Fleet\n\nSedan tire rotation every 5000 miles. MARK-INSTALL-GARAGE\n");
await ingest(join(D, "knowledgebases"), "garage", {});
await uploaded(store("ua-a1"), [{ title: "atlas.md", content: "# Atlas notes\n\nBake bread in a hot oven. MARK-A1\n" }]);
await uploaded(store("ua-a2"), [{ title: "beacon.md", content: "# Beacon notes\n\nTomato plants want rich soil. MARK-A2\n" }]);
await uploaded(store("ua-b1"), [{ title: "delta.md", content: "# Delta notes\n\nSail the boat along the hull markers. MARK-B1\n" }]);
await uploaded(store("ua-a3"), [{ title: "cinder.md", content: "# Cinder notes\n\nThe candle glow fades. MARK-A3\n" }]);
// Flint: eight parts, so a run over it takes a while when the embedder is slow for it.
await uploaded(store("ua-a5"), Array.from({ length: 8 }, (_, n) => ({ title: `flint-${n}.md`, content: `# Flint part ${n}\n\nThe lantern part ${n}. MARK-A5\n` })));
// Cinder: its index.json moved to the host and linked back, as a host could put it there (after it was embedded). The
// link's target is its own index, so every entry still names a file in its own sources folder: only the link rule
// leaves it out.
const cinderIndex = join(store("ua-a3"), "documents", "index.json");
renameSync(cinderIndex, join(D, "host-cinder-index.json"));
symlinkSync(join(D, "host-cinder-index.json"), cinderIndex);
// Ember: its own uploaded document, a second one removed after indexing, a folder source and a URL source its kb.json
// names (a host edit, indexed outside the upload route with links allowed, as an Admin command-line ingest would), and
// a source file that became a link to the host after it was indexed.
const ember = store("ua-a4");
const [, removed] = await uploaded(ember, [{ title: "ember.md", content: "# Ember notes\n\nThe violin needs new strings. MARK-A4-OWN\n" }, { title: "ember-old.md", content: "# Ember old\n\nThe violin bow was rehaired. MARK-A4-REMOVED\n" }]);
const hostNotes = join(D, "host-notes");
mkdirSync(hostNotes, { recursive: true });
writeFileSync(join(hostNotes, "ember-folder.md"), "# Folder notes\n\nThe violin case is blue. MARK-A4-FOLDER\n");
const page = createServer((_req, res) => { res.writeHead(200, { "content-type": "text/markdown" }); res.end("# Page notes\n\nThe violin tuner is digital. MARK-A4-URL\n"); });
await new Promise((ready) => page.listen(0, "127.0.0.1", ready));
const emberKbJson = join(ember, "documents", "kb.json");
writeFileSync(emberKbJson, JSON.stringify({ ...JSON.parse(readFileSync(emberKbJson, "utf8")), externalSources: [{ id: "notes", type: "folder", path: hostNotes }, { id: "page", type: "url", url: `http://127.0.0.1:${page.address().port}/ember.md` }] }, null, 2) + "\n");
const emberSources = join(ember, "documents", "sources");
writeFileSync(join(emberSources, "ember-linked.md"), "# Linked notes\n\nThe violin chin rest. MARK-A4-LINKED\n");
process.env.MINDSTONE_KB_PRIVATE_HOSTS = "any";
await ingest(ember, "documents", {});
delete process.env.MINDSTONE_KB_PRIVATE_HOSTS;
page.close();
const hostFile = join(D, "host-linked.md");
renameSync(join(emberSources, "ember-linked.md"), hostFile);
symlinkSync(hostFile, join(emberSources, "ember-linked.md"));
rmSync(join(emberSources, `${removed.id}.md`));
const emberIndex = readFileSync(join(ember, "documents", "index.json"), "utf8");
for (const mark of ["MARK-A4-OWN", "MARK-A4-REMOVED", "MARK-A4-FOLDER", "MARK-A4-URL", "MARK-A4-LINKED"]) if (!emberIndex.includes(mark)) F(`control: the index of Ember does not hold ${mark}`);
JS
node "${UNIT_DIR}/seed.mjs" || fail U0 "the knowledge bases were not made"

start_gateway() {
  mkdir -p "${DATA}/gateway"
  ./scripts/start-gateway.sh >>"${DATA}/gateway/gateway.log" 2>&1 &
  gateway_pid=$!
  for _ in $(seq 1 60); do curl -s "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
  curl -s "${BASE}/health" >/dev/null || fail "$1" "the gateway did not start"
}
start_gateway U0
# A signature made within two seconds of the gateway's start is refused as one from before a restart.
sleep 3

node "${PROJECT_ROOT}/scripts/smoke-user-agent-kb-reembed-checks.mjs" || fail U "the re-embed checks (see above)"
echo "User agent knowledge base re-embed smoke test passed."
