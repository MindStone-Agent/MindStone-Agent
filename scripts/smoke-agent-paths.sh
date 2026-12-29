#!/usr/bin/env bash
set -euo pipefail

# Where each agent's data lives (#391, first slice). Non-live (mock routing, no model calls):
#   U1 (P1) the default store is today's paths, byte for byte: with no path settings and with every
#      MINDSTONE_AGENT_* / PI_CODING_AGENT_SESSION_DIR setting, with and without the memory.files and
#      knowledgebases.dir overrides, each per-agent path for "default", a configured agent and an unknown
#      non-"ua-" id equals the path written out here as today's join, and equals the helper called with no paths
#   U2 (P2) a User agent's store is confined: every per-agent path and every file its helpers write is under
#      <dataDir>/agents/<id>/ (the env and config overrides don't apply to it) and nothing in the default store
#      changes; refused ids (bad pattern, unlisted, any while multiUser is off) are a typed AgentPathsError;
#      a "ua-" config key works only while multiUser is off; an unknown non-"ua-" id is the default store; an
#      entry this disk treats as the agent's name ("ß" for "ss", "ſ", "ﬁ"; probed per pair) refused, never read or written
#   U3 (P3) the agent index and migration marker readers, and the doctor's multi-user lines (a fresh install
#      has no multi-user warning); a new "ua-" config key is refused, an existing one never blocks a save
#   U6 (#504 review) the web tools read the conversation level in the turn's own store
#   U4 (P4) one recall-index queue per agent store: configured agents share the default store's, a User agent
#      has its own, and a blocked queue doesn't hold another store's
#   U5 (P6) turnAgentStore: every refusal is a typed AgentPathsError, a listed User agent included for anyone but its
#      owner (the install's own client owns none), the agent's own store for its owner, the default store for any other id
#   G1 (P5, P6) the gateway with multiUser off: turns on every surface run in the default store and create
#      nothing under <dataDir>/agents/ (no "ua-" folder, no index.json); a "ua-" id is refused with a 404
#      before anything is stored; an unknown non-"ua-" id on /chat/send is refused with nothing stored (#779)
#   G2 (P6) with multiUser on: an unlisted and a listed User agent are refused the same way; the refusal body
#      is the same bytes for all four reasons on each surface, and the gateway keeps serving
#   G3 (#504 review) a listed User agent's own turn, sent by its owner (#391's second slice: the owner check): every write in its store,
#      no delegation offered, the default store unchanged
#   G4 (#504 review) a not-routed turn's prompt window and event in the turn's store; a connector whose default agent
#      can't be used stores nothing
#   G5 a connector whose default agent is a listed User agent refuses it too: a connector has no User, so it owns none
#   U7 (#504 review) the core chat turn refuses a User agent id with nothing written; U8 kb_search logs to the turn's store
#   Binds gateway port base+100 (serialize per smoke protocol); G3 starts a local model stub on a free port.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-agent-paths.XXXXXX")"
LOG_DIR="${TEMP_RUNTIME}/logs"
UNIT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-agent-paths-units.XXXXXX")"
mkdir -p "${LOG_DIR}"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 100))"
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

RAND="$(node -e 'console.log(require("node:crypto").randomBytes(12).toString("hex"))')"
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export AGENT_PATHS_GATEWAY_TOKEN="agent-paths-gateway-${RAND}"

cd "${PROJECT_ROOT}"
echo "== Agent paths smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >"${LOG_DIR}/init.log"
DATA="${TEMP_RUNTIME}/mindstone"
CONFIG="${DATA}/config.json"
export DATA CONFIG UNIT_DIR PROJECT_ROOT
# A test Console key pair, made in this run (#394): with multiUser on the gateway enforces signed identity, so G3 and
# G4 give the gateway its public key and sign the owner's turns as the Console does (scripts/lib/sign-identity.mjs).
AGENT_PATHS_IDENTITY_KEYS="$(node --input-type=module -e 'import { generateIdentityKeys } from "./scripts/lib/sign-identity.mjs"; console.log(JSON.stringify(generateIdentityKeys()));')"
export AGENT_PATHS_IDENTITY_KEYS

# --- U1 (P1). The default store, byte for byte ---
npx tsx -e '
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, rmSync, writeFileSync } from "node:fs";
import { isAbsolute, join, resolve } from "node:path";
(async () => {
const core = await import(process.env.PROJECT_ROOT + "/packages/mindstone-core/src/index.ts");
const gw = await import(process.env.PROJECT_ROOT + "/packages/mindstone-gateway/src/index.ts");
const conv = await import(process.env.PROJECT_ROOT + "/packages/mindstone-gateway/src/console-conversation-path.ts");
const F = (what) => { console.error(`FAIL U1: ${what}`); process.exit(1); };
const eq = (got, want, what) => { if (got !== want) F(`${what}: got ${JSON.stringify(got)}, want ${JSON.stringify(want)}`); };
const sha = (s) => createHash("sha256").update(s).digest("hex");
const KEY = "agent:default:webchat:internal:smoke";
const FIELDS = ["root", "runtimeDir", "piAgentDir", "piSessionDir", "dataDir", "tokenDir", "vectorDir", "transcriptDir", "memoryDir", "journalDir", "logPath", "memoryIndexPath"];
const base = process.env.UNIT_DIR + "/u1";
const combos = [
  { name: "no path settings", env: { MINDSTONE_AGENT_ROOT: base + "/root", MINDSTONE_AGENT_RUNTIME_DIR: base + "/rt" } },
  { name: "every path setting", env: {
    MINDSTONE_AGENT_ROOT: base + "/root2", MINDSTONE_AGENT_RUNTIME_DIR: base + "/rt2", MINDSTONE_AGENT_DATA_DIR: base + "/data2",
    PI_CODING_AGENT_DIR: base + "/pi-agent2", PI_CODING_AGENT_SESSION_DIR: base + "/vol/pi-sessions2", MINDSTONE_AGENT_TOKEN_DIR: base + "/tokens2",
    MINDSTONE_AGENT_VECTOR_DIR: base + "/vol/vectors2", MINDSTONE_AGENT_TRANSCRIPT_DIR: base + "/vol/transcripts2", MINDSTONE_AGENT_MEMORY_DIR: base + "/vol/memory2",
    MINDSTONE_AGENT_JOURNAL_DIR: base + "/vol/journals2", MINDSTONE_AGENT_LOG_PATH: base + "/vol/LOG2.md", MINDSTONE_AGENT_MEMORY_INDEX_PATH: base + "/vol/memory2/INDEX.md" } },
];
const configs = [
  { name: "no overrides", config: { agents: { default: {}, helper: {} } } },
  { name: "memory.files and knowledgebases.dir set", config: { agents: { default: {}, helper: {} }, memory: { files: { memoryDir: "custom-memory", journalsDir: base + "/abs-journals", logPath: "custom/LOG.md", indexPath: "custom-memory/IDX.md" } }, knowledgebases: { dir: base + "/kbs" } } },
];
const ALL_ENV = [...new Set(combos.flatMap((c) => Object.keys(c.env)))];
for (const combo of combos) {
  for (const name of ALL_ENV) delete process.env[name];
  Object.assign(process.env, combo.env);
  const e = combo.env;
  // Today, written out: runtime.ts and each helper as they were before #391.
  const runtimeDir = e.MINDSTONE_AGENT_RUNTIME_DIR;
  const D = e.MINDSTONE_AGENT_DATA_DIR ?? `${runtimeDir}/mindstone`;
  const T = e.MINDSTONE_AGENT_TRANSCRIPT_DIR ?? `${D}/transcripts`;
  const V = e.MINDSTONE_AGENT_VECTOR_DIR ?? `${D}/vectors`;
  const M = e.MINDSTONE_AGENT_MEMORY_DIR ?? `${D}/memory`;
  const S = e.PI_CODING_AGENT_SESSION_DIR ?? `${runtimeDir}/pi-sessions`;
  for (const { name: cname, config } of configs) {
    const at = `${combo.name}, ${cname}`;
    const rt = core.runtimePathsFromEnv();
    const files = config.memory?.files ?? {};
    const memFiles = files.memoryDir ? (isAbsolute(files.memoryDir) ? files.memoryDir : resolve(D, files.memoryDir)) : M;
    const kbRoot = resolve(config.knowledgebases?.dir ?? join(D, "knowledgebases"));
    for (const id of ["default", "helper", "someone-else", undefined]) {
      const p = core.pathsForAgent(id, { config });
      const label = `${at}, agent ${id ?? "(none)"}`;
      for (const field of FIELDS) eq(p[field], rt[field], `${label}: ${field}`);
      eq(p.store, "default", `${label}: store`);
      eq(core.agentDataDir(p), D, `${label}: the per-agent data folder`);
      eq(core.agentStoreKey(p), "default", `${label}: store key`);
      for (const paths of [undefined, rt, p]) {
        const how = `${label} (${paths === undefined ? "no paths" : paths === rt ? "runtime paths" : "agent paths"})`;
        eq(core.transcriptPathForSession(KEY, paths ? { paths } : {}), join(T, `${Buffer.from(KEY).toString("base64url")}.jsonl`), `${how}: transcript`);
        eq(core.sqliteMemoryDatabasePath(paths), join(V, "memory.sqlite"), `${how}: memory index`);
        eq(core.workingNoteFile(KEY, paths), join(D, "working-notes", `${sha(KEY)}.json`), `${how}: working note`);
        eq(core.todoFile(KEY, paths), join(D, "todos", `${sha(KEY)}.json`), `${how}: plan`);
        eq(core.agentSaveLedgerFile(KEY, paths), join(D, "agent-saves", `${sha(KEY)}.json`), `${how}: agent-saves ledger`);
        eq(core.experientialStatePath(paths), join(D, "memory-weights", "state.json"), `${how}: weights state`);
        eq(core.experientialLogPath(paths), join(D, "logs", "memory-weights.jsonl"), `${how}: weights log`);
        eq(core.currentHandoffPath(paths), join(T, ".handoff.md"), `${how}: handoff`);
        eq(core.recallUsageLogPathFor(paths ?? rt), join(D, "logs", "recall-usage.jsonl"), `${how}: recall-usage log`);
        eq(core.learnedMemoryRoot(config, paths), join(memFiles, "learned"), `${how}: learned memories`);
        eq(core.fileMemoryDirectory({ config, ...(paths ? { paths } : {}) }).dir, memFiles, `${how}: memory files`);
        eq(core.documentsKbRoot(config, paths), kbRoot, `${how}: Documents KB folder`);
        eq(conv.conversationPathFile(core.agentDataDir(paths ?? rt), KEY), `${D}/console/paths/${sha(KEY).slice(0, 40)}.json`, `${how}: Console conversation path`);
        eq(gw.piSessionRunnerOptions(config, "owner", false, paths ? { paths: core.agentPathsOf(paths) } : undefined).sessionDir, S, `${how}: Pi sessions`);
      }
    }
    eq(core.recallUsageLogPath(process.env), join(D, "logs", "recall-usage.jsonl"), `${at}: recall-usage log from the environment`);
    // Memory discovery reads the folders the config names for the default store (memory, journals, the log).
    const J = files.journalsDir ? (isAbsolute(files.journalsDir) ? files.journalsDir : resolve(D, files.journalsDir)) : (e.MINDSTONE_AGENT_JOURNAL_DIR ?? `${D}/journals`);
    const L = files.logPath ? (isAbsolute(files.logPath) ? files.logPath : resolve(D, files.logPath)) : (e.MINDSTONE_AGENT_LOG_PATH ?? `${D}/LOG.md`);
    const tag = sha(at).slice(0, 8);
    mkdirSync(memFiles, { recursive: true });
    mkdirSync(J, { recursive: true });
    mkdirSync(join(L, ".."), { recursive: true });
    writeFileSync(join(memFiles, `u1-${tag}.md`), `---\nname: u1_${tag}\ndescription: U1 memory ${tag}.\n---\n\nU1-MEMORY-${tag}\n`);
    writeFileSync(join(J, `2026-12-10-${tag}.md`), `# Journal\n\nU1-JOURNAL-${tag}\n`);
    writeFileSync(L, `# Log\n\nU1-LOG-${tag}\n`);
    for (const paths of [undefined, rt, core.pathsForAgent("default", { config })]) {
      const texts = core.discoverFileMemoryDocuments({ config, ...(paths ? { paths } : {}) }).map((doc) => doc.text).join("\n");
      for (const want of [`U1-MEMORY-${tag}`, `U1-JOURNAL-${tag}`, `U1-LOG-${tag}`]) if (!texts.includes(want)) F(`${at} (${paths === undefined ? "no paths" : paths === rt ? "runtime paths" : "agent paths"}): memory discovery did not find ${want}`);
    }
    // The classification sidecar: its key file is made where it always was.
    rmSync(join(D, "classification"), { recursive: true, force: true });
    core.conversationHmac(KEY, { paths: core.pathsForAgent("default", { config }) });
    if (!existsSync(join(D, "classification", "conversation.key"))) F(`${at}: the classification sidecar is not in ${D}/classification`);
  }
}
for (const name of ALL_ENV) delete process.env[name];
console.log("U1 ok");
})().catch((error) => { console.error(error); process.exit(1); });
' || fail U1 "default-store paths"

# --- U2 (P2). A User agent's store is confined; refusals are typed ---
npx tsx -e '
import { existsSync, mkdirSync, readdirSync, statSync, symlinkSync, writeFileSync, readFileSync } from "node:fs";
import { join, relative, sep } from "node:path";
(async () => {
const core = await import(process.env.PROJECT_ROOT + "/packages/mindstone-core/src/index.ts");
const gw = await import(process.env.PROJECT_ROOT + "/packages/mindstone-gateway/src/index.ts");
const fileStore = await import(process.env.PROJECT_ROOT + "/packages/mindstone-gateway/src/file-store.ts");
const conv = await import(process.env.PROJECT_ROOT + "/packages/mindstone-gateway/src/console-conversation-path.ts");
const F = (what) => { console.error(`FAIL U2: ${what}`); process.exit(1); };
const base = process.env.UNIT_DIR + "/u2";
// Every path setting in use: none of them may reach a User agent.
Object.assign(process.env, {
  MINDSTONE_AGENT_ROOT: base + "/root", MINDSTONE_AGENT_RUNTIME_DIR: base + "/rt", MINDSTONE_AGENT_DATA_DIR: base + "/data",
  PI_CODING_AGENT_SESSION_DIR: base + "/vol/pi-sessions", MINDSTONE_AGENT_VECTOR_DIR: base + "/vol/vectors", MINDSTONE_AGENT_TRANSCRIPT_DIR: base + "/vol/transcripts",
  MINDSTONE_AGENT_MEMORY_DIR: base + "/vol/memory", MINDSTONE_AGENT_JOURNAL_DIR: base + "/vol/journals", MINDSTONE_AGENT_LOG_PATH: base + "/vol/LOG.md", MINDSTONE_AGENT_MEMORY_INDEX_PATH: base + "/vol/memory/INDEX.md",
});
const rt = core.runtimePathsFromEnv();
const D = rt.dataDir;
mkdirSync(join(D, "agents"), { recursive: true });
const NOW = new Date().toISOString();
writeFileSync(join(D, "agents", "index.json"), JSON.stringify({ version: 1, agents: [
  { id: "ua-abc1", ownerKey: "user:one", name: "One", createdAt: NOW },
  { id: "ua-def2", ownerKey: "user:two", name: "Two", createdAt: NOW },
  { id: "ua-bad3", name: "No owner", createdAt: NOW },
  { id: "ua-BAD", ownerKey: "user:x", name: "Bad id", createdAt: NOW },
  { id: "ua-out1", ownerKey: "user:three", name: "Linked out", createdAt: NOW },
  { id: "ua-alias", ownerKey: "user:four", name: "Linked to another", createdAt: NOW },
  { id: "ua-dang1", ownerKey: "user:five", name: "Dangling link", createdAt: NOW },
  { id: "ua-deep1", ownerKey: "user:six", name: "Link inside", createdAt: NOW },
  { id: "ua-case1", ownerKey: "user:seven", name: "Case twin", createdAt: NOW },
  { id: "ua-ss1", ownerKey: "user:eight", name: "Fold ss", createdAt: NOW },
  { id: "ua-s1", ownerKey: "user:eight", name: "Fold s", createdAt: NOW },
  { id: "ua-fi1", ownerKey: "user:eight", name: "Fold fi", createdAt: NOW },
] }));
const on = { multiUser: { enabled: true }, agents: { default: {}, helper: {} }, memory: { files: { memoryDir: base + "/override-memory", journalsDir: "override-journals" } }, knowledgebases: { dir: base + "/override-kbs" } };
const off = { ...on, multiUser: { enabled: false } };
// Seed the default store, then remember every file in it (the agents folder aside).
mkdirSync(rt.memoryDir, { recursive: true });
writeFileSync(join(rt.memoryDir, "owner-note.md"), "---\nname: owner_note\ndescription: Default store only.\n---\n\nDEFAULT-STORE-SENTINEL\n");
const walk = (dir, out = []) => { try { for (const name of readdirSync(dir)) { const p = join(dir, name); if (statSync(p).isDirectory()) walk(p, out); else out.push(p); } } catch {} return out; };
const defaultFiles = () => [...walk(base)].filter((p) => !p.startsWith(join(D, "agents") + sep)).sort().map((p) => `${p}:${statSync(p).size}`).join("\n");
const before = defaultFiles();

const p = core.pathsForAgent("ua-abc1", { config: on });
const R = join(D, "agents", "ua-abc1");
const inside = (path, what) => { if (!(path + sep).startsWith(R + sep) || relative(R, path).startsWith("..")) F(`${what} is outside the agent folder: ${path}`); };
if (p.store !== "user" || p.agentRoot !== R || core.agentStoreKey(p) !== "ua-abc1") F("ua-abc1 is not its own store");
for (const field of ["vectorDir", "transcriptDir", "piSessionDir", "memoryDir", "journalDir", "logPath", "memoryIndexPath", "agentRoot"]) inside(p[field], field);
for (const field of ["root", "runtimeDir", "dataDir", "tokenDir", "piAgentDir"]) if (p[field] !== rt[field]) F(`install field ${field} changed for a User agent`);
const KEY = "agent:ua-abc1:webchat:internal:u";
for (const [what, path] of [
  ["transcript", core.transcriptPathForSession(KEY, { paths: p })], ["memory index", core.sqliteMemoryDatabasePath(p)], ["working note", core.workingNoteFile(KEY, p)],
  ["plan", core.todoFile(KEY, p)], ["agent-saves ledger", core.agentSaveLedgerFile(KEY, p)], ["weights state", core.experientialStatePath(p)], ["weights log", core.experientialLogPath(p)], ["handoff", core.currentHandoffPath(p)],
  ["recall-usage log", core.recallUsageLogPathFor(p)], ["learned memories", core.learnedMemoryRoot(on, p)], ["memory files", core.fileMemoryDirectory({ config: on, paths: p }).dir],
  ["Documents KB", core.documentsKbRoot(on, p)], ["Console conversation path", conv.conversationPathFile(core.agentDataDir(p), KEY)],
  ["Pi sessions", gw.piSessionRunnerOptions(on, "owner", false, { paths: p }).sessionDir], ["files", core.agentDataDir(p)],
]) inside(path, what);
// What its helpers write lands there, and the default store is untouched.
core.appendTranscriptEntry({ sessionKey: KEY, agentId: "ua-abc1", role: "user", text: "hello" }, { paths: p });
core.writeWorkingNote(core.emptyWorkingNote(KEY), p);
core.writeTodoItems({ sessionKey: KEY, items: [{ text: "a step", status: "pending" }] }, p);
core.conversationHmac(KEY, { paths: p });
core.logRecallUsage("manual", "a query", [{ id: "x", chunkId: "x#0", kind: "memory", score: 1, text: "t", metadata: {} }], new Set(), p);
fileStore.storeFileBytes({ dataDir: core.agentDataDir(p), name: "a.txt", bytes: Buffer.from("file"), source: { kind: "mcp" }, maxBytes: 1000, ttlHours: 1 });
const docs = core.discoverFileMemoryDocuments({ config: on, paths: p });
if (docs.some((doc) => doc.text.includes("DEFAULT-STORE-SENTINEL"))) F("a User agent read the default store memory files");
const written = walk(R);
for (const path of written) inside(path, "a written file");
for (const want of ["transcripts", "working-notes", "todos", "classification", "logs", "files"]) if (!written.some((path) => path.startsWith(join(R, want) + sep))) F(`nothing written under ${want}/`);
if (defaultFiles() !== before) F("the default store changed while only the User agent was written");
// A second User agent is its own store.
const p2 = core.pathsForAgent("ua-def2", { config: on });
if (p2.agentRoot === p.agentRoot || core.transcriptPathForSession(KEY, { paths: p2 }) === core.transcriptPathForSession(KEY, { paths: p })) F("two User agents share a store");

// Refused: a typed AgentPathsError, never the default store.
const refused = [
  ["ua-ABC", on, "invalid_agent_id"], ["ua-", on, "invalid_agent_id"], ["ua-a.b", on, "invalid_agent_id"], ["ua-a/b", on, "invalid_agent_id"],
  ["ua-../x", on, "invalid_agent_id"], ["ua-a\\b", on, "invalid_agent_id"], ["ua-zzz9", on, "unknown_agent"], ["ua-bad3", on, "unknown_agent"],
  ["ua-abc1", off, "multi_user_off"], ["ua-abc1", undefined, "multi_user_off"], ["ua-zzz9", off, "multi_user_off"],
];
for (const [id, config, code] of refused) {
  const tried = core.tryPathsForAgent(id, { config });
  if (tried.ok) F(`${JSON.stringify(id)} (${config?.multiUser?.enabled ? "on" : "off"}) got a store: ${tried.paths.agentRoot}`);
  if (!(tried.error instanceof core.AgentPathsError) || tried.error.code !== code) F(`${JSON.stringify(id)}: refused as ${tried.error?.code}, want ${code}`);
  if (tried.error.message.includes(D)) F(`${JSON.stringify(id)}: the refusal names a path`);
  let thrown;
  try { core.pathsForAgent(id, { config }); } catch (error) { thrown = error; }
  if (!(thrown instanceof core.AgentPathsError) || thrown.code !== code) F(`pathsForAgent(${JSON.stringify(id)}) did not throw an AgentPathsError ${code}`);
}
// A "ua-" config key: a configured agent while multiUser is off, refused with it on.
const legacy = { ...off, agents: { default: {}, "ua-legacy": {} } };
const kept = core.tryPathsForAgent("ua-legacy", { config: legacy });
if (!kept.ok || kept.paths.store !== "default") F("an existing ua- config key stopped working with multiUser off");
if (core.tryPathsForAgent("ua-legacy", { config: { ...legacy, multiUser: { enabled: true } } }).ok) F("a ua- config key runs with multiUser on");
// One confinement root: a listed agent whose folder is a link out of agents/, to the folder of another agent, or to nowhere
// is refused; a real folder in its place is fine.
mkdirSync(base + "/elsewhere", { recursive: true });
symlinkSync(base + "/elsewhere", join(D, "agents", "ua-out1"));
symlinkSync(join(D, "agents", "ua-abc1"), join(D, "agents", "ua-alias"));
symlinkSync(base + "/nowhere", join(D, "agents", "ua-dang1"));
for (const id of ["ua-out1", "ua-alias", "ua-dang1"]) {
  const linked = core.tryPathsForAgent(id, { config: on });
  if (linked.ok || linked.error.code !== "store_outside") F(`${id}: a linked agent folder was not refused (${linked.ok ? linked.paths.agentRoot : linked.error.code})`);
}
if (!core.tryPathsForAgent("ua-abc1", { config: on }).ok) F("a real agent folder was refused");
// A link inside the folder: its transcripts folder leads to the default store.
mkdirSync(join(D, "agents", "ua-deep1"), { recursive: true });
symlinkSync(rt.transcriptDir, join(D, "agents", "ua-deep1", "transcripts"));
const deep = core.tryPathsForAgent("ua-deep1", { config: on });
if (deep.ok || deep.error.code !== "store_outside") F(`ua-deep1: a store folder that is a link was not refused (${deep.ok ? "ok" : deep.error.code})`);
// A folder that differs only in case: on a case-insensitive disk it is ua-case1, so ua-case1 is refused. The folder of
// an agent is found by its exact name in the agents folder (agentFolder), so it is refused on every disk, whatever
// realpath returns there (Linux returns the name as given, even in a casefold folder).
mkdirSync(join(D, "agents", "UA-CASE1"), { recursive: true });
const twin = core.tryPathsForAgent("ua-case1", { config: on });
if (twin.ok || twin.error.code !== "store_outside") F(`ua-case1: a folder named in another case was taken as its store (${twin.ok ? twin.paths.agentRoot : twin.error.code})`);
// Spellings this disk may treat as the name of an agent that the listing rule alone does not ("\u00df" for "ss", "\u017f" for
// "s", "\ufb01" for "fi" on macOS APFS and Linux casefold). Probed per pair the way the mutation suites probe case: the
// other spelling is made, and this disk folds it when the plain name then exists. Where it folds, the store is refused
// (the disk is asked when no entry has the exact name); on every disk, that folder is never read or written through
// the store. This holds the guarantee the retired "P2 a folder in another case taken as the store" (realpath swap) held.
mkdirSync(join(base, "fold-probe"), { recursive: true });
for (const [plain, other] of [["ua-ss1", "ua-\u00df1"], ["ua-s1", "ua-\u017f1"], ["ua-fi1", "ua-\ufb011"]]) {
  mkdirSync(join(base, "fold-probe", other));
  const folds = existsSync(join(base, "fold-probe", plain));
  mkdirSync(join(D, "agents", other));
  writeFileSync(join(D, "agents", other, "IDENTITY.md"), "# TWIN-SECRET\n");
  const resolved = core.tryPathsForAgent(plain, { config: on });
  // What a turn does with the store it resolved: read its identity, write its todos.
  let readSecret = false;
  if (resolved.ok) {
    readSecret = String(core.loadUserAgentIdentity(plain, resolved.paths.agentRoot, "x").identity?.identityMarkdown ?? "").includes("TWIN-SECRET");
    core.writeTodoItems({ sessionKey: "agent:fold:main", items: [{ text: "planted", status: "pending" }] }, resolved.paths);
  }
  const left = readdirSync(join(D, "agents", other)).join(",");
  if (readSecret || left !== "IDENTITY.md") F(`${plain}: its store reached ${JSON.stringify(other)}, which this disk treats as its name (secret read ${readSecret}, that folder now holds ${left})`);
  if (folds && (resolved.ok || resolved.error.code !== "store_outside")) F(`${plain}: ${JSON.stringify(other)} in its place was not refused on a disk that folds them (${resolved.ok ? resolved.paths.agentRoot : resolved.error.code})`);
}
// With User agents on, the prefix in another case is refused; off, such an id is the default store as before.
const upper = core.tryPathsForAgent("UA-abc1", { config: on });
if (upper.ok || upper.error.code !== "invalid_agent_id") F(`UA-abc1 with multiUser on was not refused (${upper.ok ? upper.paths.store : upper.error.code})`);
const upperOff = core.tryPathsForAgent("UA-abc1", { config: off });
if (!upperOff.ok || upperOff.paths.store !== "default") F("UA-abc1 with multiUser off left the default store");
// An unknown id without the prefix: the default store, as before, on and off.
for (const config of [on, off, undefined]) {
  const someone = core.tryPathsForAgent("someone-else", { config });
  if (!someone.ok || someone.paths.store !== "default" || someone.paths.transcriptDir !== rt.transcriptDir) F("an unknown non-ua id left the default store");
}
console.log("U2 ok");
})().catch((error) => { console.error(error); process.exit(1); });
' || fail U2 "User agent confinement"

# --- U3 (P3). The readers, the doctor lines, the reserved prefix ---
npx tsx -e '
import { generateKeyPairSync } from "node:crypto";
import { cpSync, mkdirSync, rmSync, writeFileSync, readFileSync } from "node:fs";
import { join } from "node:path";
(async () => {
const core = await import(process.env.PROJECT_ROOT + "/packages/mindstone-core/src/index.ts");
const F = (what) => { console.error(`FAIL U3: ${what}`); process.exit(1); };
const D = process.env.UNIT_DIR + "/u3";
mkdirSync(join(D, "admin"), { recursive: true });
const marker = (text) => { writeFileSync(join(D, "admin", "multi-user-migration.json"), text); return core.readMultiUserMigrationMarker(D); };
rmSync(join(D, "admin", "multi-user-migration.json"), { force: true });
if (core.readMultiUserMigrationMarker(D).state !== "absent") F("no marker is not absent");
if (marker(JSON.stringify({ version: 1, steps: { identity: "2026-12-10T00:00:00Z" } })).state !== "ok") F("a version 1 marker is not read");
for (const [text, what] of [["{", "unreadable JSON"], [JSON.stringify({ version: 2, steps: {} }), "version 2"], [JSON.stringify({ version: 1, steps: { a: 1 } }), "a step time not text"], ["[]", "a list"]]) {
  if (marker(text).state !== "bad") F(`a marker with ${what} is not bad`);
}
mkdirSync(join(D, "agents"), { recursive: true });
writeFileSync(join(D, "agents", "index.json"), JSON.stringify({ version: 1, agents: [
  { id: "ua-a1", ownerKey: "k", name: "n", createdAt: "t" }, { id: "ua-a1", ownerKey: "k", name: "n", createdAt: "t" }, { id: "default", ownerKey: "k", name: "n", createdAt: "t" }, { id: "ua-b2", ownerKey: "", name: "n", createdAt: "t" },
] }));
const index = core.readUserAgentIndex(D);
if (index.agents.map((a) => a.id).join(",") !== "ua-a1" || index.problems.length !== 3) F(`the index: ${JSON.stringify(index)}`);
if (JSON.stringify(index.problems).includes("default")) F("an index problem names a value");
writeFileSync(join(D, "agents", "index.json"), "{");
if (core.readUserAgentIndex(D).agents.length !== 0 || core.readUserAgentIndex(D).problems.length !== 1) F("an unreadable index lists agents");

// The doctor, on a copy of the smoke runtime (a fresh install).
const doctorFor = (mutate, extraEnv = {}) => {
  const rt = process.env.UNIT_DIR + "/u3-rt-" + Math.random().toString(36).slice(2);
  cpSync(process.env.MINDSTONE_AGENT_RUNTIME_DIR, rt, { recursive: true });
  const data = rt + "/mindstone";
  const config = JSON.parse(readFileSync(data + "/config.json", "utf8"));
  mutate?.(config, data);
  writeFileSync(data + "/config.json", JSON.stringify(config));
  const env = { ...process.env, MINDSTONE_AGENT_RUNTIME_DIR: rt, ...extraEnv };
  delete env.MINDSTONE_AGENT_DATA_DIR;
  const report = core.getMindStoneDoctorReport({ env, providerDiscovery: () => ({ ok: true, providers: [] }), embeddingProbe: () => undefined });
  const line = (id) => report.checks.find((c) => c.id === id);
  return { report, line };
};
const fresh = doctorFor();
const multi = fresh.report.checks.filter((c) => c.id.startsWith("multiUser.") || c.id.startsWith("config.agentIds"));
if (multi.length !== 2 || multi.some((c) => c.severity !== "pass")) F(`a fresh install: ${JSON.stringify(multi)}`);
const sev = (d, id) => d.line(id)?.severity;
if (sev(doctorFor((c) => { c.multiUser = { enabled: true }; }), "multiUser.migration") !== "warn") F("on with no marker is not a warning");
if (sev(doctorFor((c, data) => { c.multiUser = { enabled: true }; mkdirSync(data + "/admin", { recursive: true }); writeFileSync(data + "/admin/multi-user-migration.json", JSON.stringify({ version: 1, steps: {} })); }), "multiUser.migration") !== "pass") F("on with a v1 marker does not pass");
if (sev(doctorFor((c, data) => { mkdirSync(data + "/admin", { recursive: true }); writeFileSync(data + "/admin/multi-user-migration.json", "{"); }), "multiUser.migration") !== "fail") F("an unreadable marker does not fail");
if (sev(doctorFor((c, data) => { c.multiUser = { enabled: true }; writeFileSync(data + "/agents/index.json", JSON.stringify({ version: 1, agents: [{ id: "ua-X" }] })); }), "multiUser.agents") !== "warn") F("index problems are not a warning");
if (sev(doctorFor((c) => { c.agents = { ...c.agents, "ua-old": {} }; }), "config.agentIds.reserved") !== "warn") F("an existing ua- key with multiUser off is not a warning");
if (sev(doctorFor((c) => { c.agents = { ...c.agents, "ua-old": {} }; c.multiUser = { enabled: true }; }), "config.agentIds.reserved") !== "fail") F("a ua- key with multiUser on does not fail");
if (sev(doctorFor((c) => { c.routing = { ...c.routing, defaultAgentId: "ua-x1" }; }), "config.agentIds.reserved") !== "warn") F("a ua- default agent id with multiUser off is not a warning");
// The test-only switch is gone (#391, second slice): setting its old variable adds no doctor line. With User agents on, the
// doctor says whether the user a request names can be verified (#394): it passes only with a usable Console public key.
if (doctorFor(undefined, { MINDSTONE_TEST_USER_AGENT_TURNS: "1" }).line("multiUser.testTurns")) F("the doctor still has a line for the removed test switch");
const consoleKey = "ed25519:" + generateKeyPairSync("ed25519").publicKey.export({ format: "der", type: "spki" }).subarray(12).toString("base64");
if (sev(doctorFor((c) => { c.multiUser = { enabled: true }; c.gateway = { ...c.gateway, consoleIdentity: { publicKeys: [consoleKey] } }; }), "multiUser.identity") !== "pass") F("on with a Console key: the user a request names is not reported verified");
if (sev(doctorFor((c) => { c.multiUser = { enabled: true }; }), "multiUser.identity") !== "fail") F("on with no Console key: the doctor does not fail saying the user cannot be verified");
if (sev(doctorFor((c) => { c.multiUser = { enabled: true }; c.gateway = { ...c.gateway, consoleIdentity: { publicKeys: [] } }; }), "multiUser.identity") !== "fail") F("on with an empty key list: the doctor does not fail saying the user cannot be verified");
if (doctorFor(undefined).line("multiUser.identity") || doctorFor(undefined).line("multiUser.identityUnsigned")) F("off: a line about the forwarded user");

// F3: a new ua- key is refused; one already there never blocks a save.
const withKey = { agents: { default: {}, "ua-new": {} } };
if (!core.validateMindStoneConfig(withKey, { before: { agents: { default: {} } } }).some((i) => i.includes("ua-"))) F("a new ua- agent key was accepted");
if (core.validateMindStoneConfig({ ...withKey, gateway: { port: 1234 } }, { before: withKey }).some((i) => i.includes("ua-"))) F("an existing ua- key blocked an unrelated save");
if (!core.validateMindStoneConfig(withKey).some((i) => i.includes("ua-"))) F("a ua- key passed a whole-config check");
if (core.validateMindStoneConfig({ agents: { default: {}, helper: {} } }, { before: { agents: { default: {} } } }).length) F("a plain new agent key was refused");
if (!core.validateMindStoneConfig({ multiUser: { enabled: "yes" } }).some((i) => i.includes("multiUser.enabled"))) F("multiUser.enabled as text was accepted");
// The default agent id too, change-only.
if (!core.validateMindStoneConfig({ routing: { defaultAgentId: "ua-x1" } }, { before: { routing: { defaultAgentId: "default" } } }).some((i) => i.includes("routing.defaultAgentId"))) F("a new ua- default agent id was accepted");
if (core.validateMindStoneConfig({ routing: { defaultAgentId: "ua-x1" }, gateway: { port: 1234 } }, { before: { routing: { defaultAgentId: "ua-x1" } } }).some((i) => i.includes("ua-"))) F("an existing ua- default agent id blocked an unrelated save");
// In any case: on a case-insensitive disk UA-ABC1 is the folder of User agent ua-abc1.
if (!core.validateMindStoneConfig({ agents: { default: {}, "UA-ABC1": {} } }, { before: { agents: { default: {} } } }).some((i) => i.includes("ua-"))) F("a new UA- agent key was accepted");
if (!core.validateMindStoneConfig({ routing: { defaultAgentId: "Ua-x1" } }, { before: { routing: { defaultAgentId: "default" } } }).some((i) => i.includes("routing.defaultAgentId"))) F("a new Ua- default agent id was accepted");
console.log("U3 ok");
})().catch((error) => { console.error(error); process.exit(1); });
' || fail U3 "readers, doctor and reserved prefix"

# --- U4 (P4) and U5 (P6). One queue per store; turnAgentStore ---
npx tsx -e '
import { existsSync, mkdirSync, readdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { join } from "node:path";
(async () => {
const core = await import(process.env.PROJECT_ROOT + "/packages/mindstone-core/src/index.ts");
const gw = await import(process.env.PROJECT_ROOT + "/packages/mindstone-gateway/src/index.ts");
const F = (tag, what) => { console.error(`FAIL ${tag}: ${what}`); process.exit(1); };
const base = process.env.UNIT_DIR + "/u4";
process.env.MINDSTONE_AGENT_RUNTIME_DIR = base;
delete process.env.MINDSTONE_AGENT_DATA_DIR;
const D = core.runtimePathsFromEnv().dataDir;
mkdirSync(join(D, "agents"), { recursive: true });
writeFileSync(join(D, "agents", "index.json"), JSON.stringify({ version: 1, agents: [{ id: "ua-abc1", ownerKey: "user:one", name: "One", createdAt: "t" }] }));
const on = { multiUser: { enabled: true }, agents: { default: {}, helper: {} } };
const qDefault = gw.recallIndexQueueOf(core.defaultAgentPaths());
if (gw.recallIndexQueueOf(core.pathsForAgent("helper", { config: on })) !== qDefault) F("U4", "a configured agent has a queue apart from the default store");
const qUser = gw.recallIndexQueueOf(core.pathsForAgent("ua-abc1", { config: on }));
if (qUser === qDefault) F("U4", "a User agent shares the default store queue");
const keys = gw.recallIndexQueueKeys();
if (!keys.includes("default") || !keys.includes("ua-abc1") || keys.length !== 2) F("U4", `queue keys: ${keys.join(",")}`);
qUser.tail = new Promise(() => {});
const raced = await Promise.race([qDefault.tail.then(() => "free"), new Promise((r) => setTimeout(() => r("held"), 500))]);
if (raced !== "free") F("U4", "a blocked User agent queue held the default store");
console.log("U4 ok");

// U5: every refusal typed, a listed User agent included for anyone but its owner; anything else is the default store.
const INSTALL = { role: "install" };
const OWNER = { role: "user", userId: "one", userKey: "one", ownerKey: "user:one" };
const OTHER = { role: "user", userId: "two", userKey: "two", ownerKey: "user:two" };
const ADMIN = { role: "admin", userId: "boss", userKey: "boss", ownerKey: "console:boss" };
const storeOf = (id, config, caller = INSTALL) => {
  try {
    return gw.turnAgentStore(id, config, caller);
  } catch (error) {
    F("U5", `turnAgentStore threw for ${id} instead of returning a refusal: ${error?.message ?? error}`);
  }
};
if (core.USER_AGENT_TURNS_TEST_ENV !== undefined) F("U5", "the test-only switch still exists");
for (const [id, config, code, caller] of [["ua-ABC", on, "invalid_agent_id"], ["ua-zzz9", on, "unknown_agent", OWNER], ["ua-abc1", { ...on, multiUser: { enabled: false } }, "multi_user_off", OWNER], ["ua-abc1", on, "not_allowed"], ["ua-abc1", on, "not_allowed", OTHER], ["ua-abc1", on, "not_allowed", ADMIN], ["ua-abc1", on, "not_allowed", { role: "user", userId: "one" }]]) {
  const store = storeOf(id, config, caller);
  if (store.ok) F("U5", `${id} got a turn store (${caller?.role ?? "install"} ${caller?.ownerKey ?? ""})`);
  // The gateway is built against core'"'"'s package (dist), this check against its source: the class is matched by name.
  if (!(store.error instanceof Error) || store.error.name !== "AgentPathsError" || store.error.code !== code) F("U5", `${id}: ${store.error?.name} ${store.error?.code}, want AgentPathsError ${code}`);
}
for (const id of ["default", "helper", "someone-else"]) {
  const store = storeOf(id, on);
  if (!store.ok || store.paths.store !== "default") F("U5", `${id} is not the default store`);
}
// Its owner (by owner key, whatever the role) gets its own store; setting the variable of the removed switch changes nothing.
const own = storeOf("ua-abc1", on, OWNER);
if (!own.ok || own.paths.store !== "user" || own.paths.agentRoot !== join(D, "agents", "ua-abc1") || own.record?.ownerKey !== "user:one") F("U5", "its owner has no store of its own");
process.env.MINDSTONE_TEST_USER_AGENT_TURNS = "1";
if (storeOf("ua-abc1", on).ok || storeOf("ua-abc1", on, OTHER).ok) F("U5", "the variable of the removed test switch let a User agent through");
delete process.env.MINDSTONE_TEST_USER_AGENT_TURNS;
console.log("U5 ok");

// U6: the web tools read the level of the conversation in the turn'"'"'s own store (#504 review). The default store holds
// the same session key at a higher level: a User agent'"'"'s turn must not take it.
const web = await import(process.env.PROJECT_ROOT + "/packages/mindstone-gateway/src/web-tools.ts");
const wcfg = { routing: { mode: "pi-session" }, classification: { enabled: true } };
const loaded = core.classificationPolicyFor(wcfg);
const policy = loaded.policy;
const classified = { loaded, ledger: { level: policy.order.bottom, labels: [] }, fullLedger: { level: policy.order.bottom, labels: [] }, outcome: { outcome: "allow" }, history: "session", actor: { audience: "owner", agentId: "ua-abc1" }, rewindRequired: false };
const S = "agent:default:main";
const userPaths = core.pathsForAgent("ua-abc1", { config: on });
const defaultPaths = core.defaultAgentPaths();
// A web_fetch offered at the lowest level, then stopped above the ceiling: the refusal event names the conversation by
// the turn'"'"'s store key, and nothing is made in the default store'"'"'s classification folder.
const turnLevel = { ...classified, ledger: { level: policy.order.bottom, labels: [] } };
const [fetchTool] = web.webToolsForTurn({ config: wcfg, audience: "owner", classified: turnLevel, sessionKey: S, paths: userPaths, surface: "smoke", readSecret: () => ({ error: "none" }), resolve: async () => { F("U6", "a stopped web_fetch looked a name up"); } });
if (!fetchTool) F("U6", "control: no web_fetch at the lowest level");
turnLevel.ledger.level = "confidential";
await fetchTool.execute("u6", { url: "https://example.com/" });
const eventsFile = join(defaultPaths.dataDir, "admin", "classification-events.jsonl");
const lastEvent = existsSync(eventsFile) ? readFileSync(eventsFile, "utf8").trim().split("\n").map((l) => JSON.parse(l)).at(-1) : undefined;
if (lastEvent?.flow !== "tool_egress") F("U6", `control: no refusal event: ${JSON.stringify(lastEvent)}`);
if (existsSync(join(defaultPaths.dataDir, "classification", "conversation.key"))) F("U6", "a User agent turn made the default store conversation key");
if (lastEvent.conversation !== core.conversationHmac(S, { paths: userPaths })) F("U6", "the refusal event conversation id is not from the turn store");
core.raiseConversationLevel(policy, { sessionKey: S, level: "confidential", reasons: ["smoke"] }, { paths: defaultPaths });
const offer = (paths) => web.webToolsForTurn({ config: wcfg, audience: "owner", classified, sessionKey: S, paths, surface: "smoke", readSecret: () => ({ error: "none" }) }).map((t) => t.name);
if (offer(defaultPaths).length !== 0) F("U6", "control: the default store above the ceiling still offers the web tools");
if (offer(userPaths).join(",") !== "web_fetch") F("U6", `a User agent turn read the default store level: offered ${JSON.stringify(offer(userPaths))}`);
core.raiseConversationLevel(policy, { sessionKey: S, level: "confidential", reasons: ["smoke"] }, { paths: userPaths });
if (offer(userPaths).length !== 0) F("U6", "a User agent turn missed a raise in its own store");
console.log("U6 ok");

// U7: the core chat turn (the terminal and the in-process API) refuses a User agent id before anything is read or written.
const walkU = (dir, out = []) => { if (!existsSync(dir)) return out; for (const name of readdirSync(dir)) { const p = join(dir, name); if (statSync(p).isDirectory()) walkU(p, out); else out.push(`${p}:${statSync(p).size}`); } return out; };
const treeU = () => walkU(base).sort().join("\n");
const u7Provider = new gw.MockMindStoneProvider({});
const u7Model = u7Provider.listModels()[0];
if (!u7Model) F("U7", "control: the mock provider lists no model");
for (const id of ["ua-abc1", "ua-zzz9"]) {
  const beforeTurn = treeU();
  let thrown;
  try {
    await core.runMindStoneChatTurn({ agentId: id, sessionKey: "agent:default:main", message: "U7-MARKER", config: on, provider: u7Provider, model: u7Model });
  } catch (error) {
    thrown = error;
  }
  if (!thrown) F("U7", `the core chat turn ran for ${id}`);
  if (thrown.name !== "AgentPathsError") F("U7", `the core chat turn failed for ${id} with something other than a refusal: ${thrown?.message ?? thrown}`);
  if (treeU() !== beforeTurn) F("U7", `the refused core chat turn for ${id} wrote something`);
}
console.log("U7 ok");

// U8: kb_search writes its recall-usage line to the turn store. A User agent searches its own Documents KB only (#530):
// an install KB holding the same words is never searched.
const kbRoot = join(userPaths.agentRoot, "knowledgebases");
mkdirSync(join(kbRoot, "documents", "sources"), { recursive: true });
writeFileSync(join(kbRoot, "documents", "kb.json"), JSON.stringify({ name: "Documents" }));
writeFileSync(join(kbRoot, "documents", "sources", "n.md"), "# Notes\n\nThe Kestrelquill plan is KB-MARK.\n");
const ingested = await core.ingestMindStoneKnowledgebase(kbRoot, "documents", {});
if (!ingested.ok) F("U8", `control: the KB did not ingest: ${ingested.error}`);
const installKbs = base + "/kbs";
mkdirSync(join(installKbs, "notes", "sources"), { recursive: true });
writeFileSync(join(installKbs, "notes", "kb.json"), JSON.stringify({ name: "Notes" }));
writeFileSync(join(installKbs, "notes", "sources", "n.md"), "# Notes\n\nThe Kestrelquill plan is INSTALL-KB-MARK.\n");
if (!(await core.ingestMindStoneKnowledgebase(installKbs, "notes", {})).ok) F("U8", "control: the install KB did not ingest");
const kbs = await import(process.env.PROJECT_ROOT + "/packages/mindstone-gateway/src/kb-search-tool.ts");
const kbConfig = { routing: { mode: "pi-session" }, knowledgebases: { dir: installKbs } };
// kb_search reads with the built core it imports, so its knowledge bases are made by that core (a reader takes only
// what its own knowledgebasesForTurn made).
const builtCore = await import(process.env.PROJECT_ROOT + "/packages/mindstone-core/dist/index.js");
const kbTurn = builtCore.knowledgebasesForTurn({ config: kbConfig, paths: userPaths, audience: "agent_owner", components: {}, grants: { documents: true, available: [], personaKnowledgebases: [] } });
const [kbTool] = kbs.kbSearchToolsForTurn({ config: kbConfig, audience: "agent_owner", knowledgebases: kbTurn, embedder: () => undefined, paths: userPaths });
if (!kbTool) F("U8", "control: kb_search not offered");
const found = JSON.stringify(await kbTool.execute("u8", { query: "Kestrelquill plan" }));
if (found.includes("INSTALL-KB-MARK")) F("U8", "a User agent searched the install knowledge bases");
const userLog = join(userPaths.agentRoot, "logs", "recall-usage.jsonl");
const defaultLog = join(defaultPaths.dataDir, "logs", "recall-usage.jsonl");
if (!existsSync(userLog) || !readFileSync(userLog, "utf8").includes("Kestrelquill")) F("U8", "the kb_search line is not in the turn store");
if (existsSync(defaultLog) && readFileSync(defaultLog, "utf8").includes("Kestrelquill")) F("U8", "the kb_search line went to the default store");
console.log("U8 ok");
})().catch((error) => { console.error(error); process.exit(1); });
' || fail U4 "queues and turn store"

# --- G1 (P5, P6). The gateway with multiUser off ---
python3 - <<'PY'
import json, os
p = os.environ["CONFIG"]
c = json.load(open(p))
c["routing"] = {"mode": "mock", "defaultAgentId": "default", "defaultModel": "mindstone/mock", "mock": {"responsePrefix": "Mock response"}}
c.setdefault("gateway", {})["auth"] = {"mode": "token", "tokenEnv": "AGENT_PATHS_GATEWAY_TOKEN"}
c["gateway"]["http"] = {"chatCompletions": {"enabled": True}, "responses": {"enabled": True}}
c["agents"] = {**c.get("agents", {}), "helper": {}}
json.dump(c, open(p, "w"), indent=2)
PY
AGENTS_BEFORE="$(cd "${DATA}/agents" && find . | sort)"
./scripts/start-gateway.sh >>"${LOG_DIR}/gateway.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 40); do curl -s "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
curl -s "${BASE}/health" >/dev/null || fail G1 "the gateway did not start"
AUTH=(-H "Authorization: Bearer ${AGENT_PATHS_GATEWAY_TOKEN}" -H 'content-type: application/json')
post() { curl -s -o "${LOG_DIR}/body" -w '%{http_code}' -X POST "${AUTH[@]}" -d "$2" "${BASE}$1"; }
get() { curl -s -o "${LOG_DIR}/body" -w '%{http_code}' "${AUTH[@]}" "${BASE}$1"; }
SURFACES="rest rpc oai resp app rinject rabort rhist pinject pabort phist"
transcripts() { find "${DATA}/transcripts" -name '*.jsonl' | sort | xargs -I{} sh -c 'wc -l < "{}"' | tr -d ' ' | tr '\n' ,; }

# Turns on every surface, in the default store.
[[ "$(post /chat/send '{"text":"hello from rest"}')" == 200 ]] || fail G1 "a REST turn: $(cat "${LOG_DIR}/body")"
grep -q 'Mock response' "${LOG_DIR}/body" || fail G1 "the REST turn has no reply"
[[ "$(post /chat/send '{"text":"hello helper","agentId":"helper"}')" == 200 ]] || fail G1 "a configured agent's turn"
[[ "$(post /rpc '{"id":1,"method":"chat.send","params":{"message":"hello from rpc"}}')" == 200 ]] || fail G1 "an RPC turn: $(cat "${LOG_DIR}/body")"
[[ "$(post /v1/chat/completions '{"model":"mindstone/default","messages":[{"role":"user","content":"hello from completions"}]}')" == 200 ]] || fail G1 "a chat completions turn: $(cat "${LOG_DIR}/body")"
[[ "$(post /v1/responses '{"model":"mindstone/default","input":"hello from responses"}')" == 200 ]] || fail G1 "a responses turn: $(cat "${LOG_DIR}/body")"
[[ "$(post /agents/default/runs '{"text":"hello from an app"}')" == 200 ]] || fail G1 "an App Engine run: $(cat "${LOG_DIR}/body")"
# An unknown id without the prefix (#779): refused, 404 model_not_found, with nothing stored and no model asked.
G1_TRANSCRIPTS_BEFORE="$(transcripts)"
[[ "$(post /chat/send '{"text":"hello someone","agentId":"someone-else"}')" == 404 ]] || fail G1 "an unknown non-ua agent id was not refused: $(cat "${LOG_DIR}/body")"
BODY_FILE="${LOG_DIR}/body" node -e '
const b = JSON.parse(require("node:fs").readFileSync(process.env.BODY_FILE, "utf8"));
if (b.ok !== false || b.code !== "model_not_found" || b.persisted) process.exit(1);
' || fail G1 "the unknown non-ua id was not refused with model_not_found: $(tr -d '\n' < "${LOG_DIR}/body" | cut -c1-400)"
[[ "$(transcripts)" == "${G1_TRANSCRIPTS_BEFORE}" ]] || fail G1 "the refused unknown non-ua id stored something"

# A "ua-" id with multiUser off: refused before anything is stored.
COUNT_BEFORE="$(transcripts)"
refuse_all() { # $1 = id, $2 = reason label
  [[ "$(post /chat/send "{\"text\":\"to $1\",\"agentId\":\"$1\"}")" == 404 ]] || fail "$3" "REST turn for $1 ($2): $(cat "${LOG_DIR}/body")"
  cp "${LOG_DIR}/body" "${LOG_DIR}/refusal-rest-$2"
  [[ "$(post /rpc "{\"id\":7,\"method\":\"chat.send\",\"params\":{\"message\":\"to $1\",\"agentId\":\"$1\"}}")" == 404 ]] || fail "$3" "RPC turn for $1 ($2): $(cat "${LOG_DIR}/body")"
  cp "${LOG_DIR}/body" "${LOG_DIR}/refusal-rpc-$2"
  [[ "$(post /v1/chat/completions "{\"model\":\"mindstone/default\",\"metadata\":{\"agentId\":\"$1\"},\"messages\":[{\"role\":\"user\",\"content\":\"to $1\"}]}")" == 404 ]] || fail "$3" "chat completions for $1 ($2): $(cat "${LOG_DIR}/body")"
  cp "${LOG_DIR}/body" "${LOG_DIR}/refusal-oai-$2"
  [[ "$(post /v1/responses "{\"model\":\"mindstone/default\",\"metadata\":{\"agentId\":\"$1\"},\"input\":\"to $1\"}")" == 404 ]] || fail "$3" "responses for $1 ($2): $(cat "${LOG_DIR}/body")"
  cp "${LOG_DIR}/body" "${LOG_DIR}/refusal-resp-$2"
  [[ "$(post /agents/$1/runs '{"text":"to an app"}')" == 404 ]] || fail "$3" "App Engine run for $1 ($2): $(cat "${LOG_DIR}/body")"
  cp "${LOG_DIR}/body" "${LOG_DIR}/refusal-app-$2"
  # The transcript routes too: nothing injected, stopped or read for an agent with no store this request may use.
  [[ "$(post /chat/inject "{\"agentId\":\"$1\",\"role\":\"user\",\"text\":\"injected for $1\"}")" == 404 ]] || fail "$3" "REST chat/inject for $1 ($2): $(cat "${LOG_DIR}/body")"
  cp "${LOG_DIR}/body" "${LOG_DIR}/refusal-rinject-$2"
  [[ "$(post /chat/abort "{\"agentId\":\"$1\"}")" == 404 ]] || fail "$3" "REST chat/abort for $1 ($2): $(cat "${LOG_DIR}/body")"
  cp "${LOG_DIR}/body" "${LOG_DIR}/refusal-rabort-$2"
  [[ "$(get "/chat/history?agentId=$1")" == 404 ]] || fail "$3" "REST chat/history for $1 ($2): $(cat "${LOG_DIR}/body")"
  cp "${LOG_DIR}/body" "${LOG_DIR}/refusal-rhist-$2"
  [[ "$(post /rpc "{\"id\":7,\"method\":\"chat.inject\",\"params\":{\"message\":\"injected for $1\",\"agentId\":\"$1\"}}")" == 404 ]] || fail "$3" "RPC chat.inject for $1 ($2): $(cat "${LOG_DIR}/body")"
  cp "${LOG_DIR}/body" "${LOG_DIR}/refusal-pinject-$2"
  [[ "$(post /rpc "{\"id\":7,\"method\":\"chat.abort\",\"params\":{\"agentId\":\"$1\"}}")" == 404 ]] || fail "$3" "RPC chat.abort for $1 ($2): $(cat "${LOG_DIR}/body")"
  cp "${LOG_DIR}/body" "${LOG_DIR}/refusal-pabort-$2"
  [[ "$(post /rpc "{\"id\":7,\"method\":\"chat.history\",\"params\":{\"agentId\":\"$1\"}}")" == 404 ]] || fail "$3" "RPC chat.history for $1 ($2): $(cat "${LOG_DIR}/body")"
  cp "${LOG_DIR}/body" "${LOG_DIR}/refusal-phist-$2"
  for surface in ${SURFACES}; do grep -q agent_unavailable "${LOG_DIR}/refusal-${surface}-$2" || fail "$3" "the ${surface} 404 for $1 ($2) is not the agent refusal: $(cat "${LOG_DIR}/refusal-${surface}-$2")"; done
}
refuse_all "ua-ABC" invalid_agent_id G1
refuse_all "ua-abc1" multi_user_off G1
[[ "$(transcripts)" == "${COUNT_BEFORE}" ]] || fail G1 "a refused turn stored something"
grep -q 'agent_unavailable' "${LOG_DIR}/refusal-rest-invalid_agent_id" || fail G1 "the refusal has no code: $(cat "${LOG_DIR}/refusal-rest-invalid_agent_id")"
if cat "${LOG_DIR}"/refusal-* | grep -qE "${DATA}|ua-ABC|ua-abc1|multiUser|multi_user|invalid_agent"; then fail G1 "a refusal names a path, the id or the reason"; fi
[[ "$(post /chat/send '{"text":"still here"}')" == 200 ]] || fail G1 "the gateway stopped serving after a refusal"

# Nothing under <dataDir>/agents/ with multiUser off.
AGENTS_AFTER="$(cd "${DATA}/agents" && find . | sort)"
[[ "${AGENTS_AFTER}" == "${AGENTS_BEFORE}" ]] || fail G1 "turns with multiUser off changed <dataDir>/agents/: $(diff <(echo "${AGENTS_BEFORE}") <(echo "${AGENTS_AFTER}") | tr '\n' ' ')"
ls -d "${DATA}"/agents/ua-* >/dev/null 2>&1 && fail G1 "a ua- folder exists"
[[ ! -e "${DATA}/agents/index.json" ]] || fail G1 "index.json exists"
echo "G1 ok"

# --- G2 (P6). multiUser on: unlisted and listed User agents refused the same way ---
python3 - <<'PY'
import json, os
p = os.environ["CONFIG"]
c = json.load(open(p))
c["multiUser"] = {"enabled": True}
json.dump(c, open(p, "w"), indent=2)
d = os.environ["DATA"]
json.dump({"version": 1, "agents": [{"id": "ua-abc1", "ownerKey": "console:smoke-owner", "name": "One", "createdAt": "2026-12-10T00:00:00Z"}]}, open(d + "/agents/index.json", "w"))
PY
COUNT_BEFORE="$(transcripts)"
refuse_all "ua-zzz9" unknown_agent G2
refuse_all "ua-abc1" not_allowed G2
[[ "$(transcripts)" == "${COUNT_BEFORE}" ]] || fail G2 "a refused turn stored something"
ls -d "${DATA}"/agents/ua-* >/dev/null 2>&1 && fail G2 "a refused User agent got a folder"
if cat "${LOG_DIR}"/refusal-* | grep -qE "ua-zzz9|unknown_agent|not_allowed"; then fail G2 "a refusal names the id or the reason"; fi
for surface in ${SURFACES}; do
  for reason in multi_user_off unknown_agent not_allowed; do
    cmp -s "${LOG_DIR}/refusal-${surface}-${reason}" "${LOG_DIR}/refusal-${surface}-invalid_agent_id" \
      || fail G2 "the ${surface} refusal for ${reason} differs: $(cat "${LOG_DIR}/refusal-${surface}-${reason}") vs $(cat "${LOG_DIR}/refusal-${surface}-invalid_agent_id")"
  done
done
[[ "$(post /chat/send '{"text":"still here with multiUser on"}')" == 200 ]] || fail G2 "the default agent stopped working with multiUser on"
echo "G2 ok"

# --- G3 (S2-3). A listed User agent's own turn, sent by its owner: every write is in its store ---
# A real pi-session turn on a local model stub (no live model): learning (the stub's decision model keeps a fact and
# its writer writes it), the recall index (sqlite) and the Pi session all run. Sent by the agent's owner (a Console
# user, role user), every file the turn writes must be under <dataDir>/agents/ua-abc1/, and the default store unchanged.
kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; unset gateway_pid
export STUB_LEARNING_RECORD="${TEMP_RUNTIME}/stub.jsonl"
: >"${STUB_LEARNING_RECORD}"
node scripts/stub-memory-learning.mjs >"${TEMP_RUNTIME}/stub.json" 2>"${LOG_DIR}/stub.log" &
stub_pid=$!
for _ in $(seq 1 50); do [[ -s "${TEMP_RUNTIME}/stub.json" ]] && break; sleep 0.1; done
STUB_PORT="$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).port)' "${TEMP_RUNTIME}/stub.json")" || fail G3 "the model stub did not start"
export STUB_PORT
node --input-type=module -e '
import { upsertIsolatedProvider } from "./packages/mindstone-core/dist/index.js";
const r = upsertIsolatedProvider(process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/pi-agent", "stub", { name: "Ollama stub", baseUrl: "http://127.0.0.1:" + process.env.STUB_PORT + "/v1", api: "openai-completions", apiKey: "stub-key", models: [{ id: "chat" }] }, { replace: true });
if (!r.wrote) { console.error("could not register the stub provider: " + r.error); process.exit(1); }' || fail G3 "the stub provider was not registered"
python3 - <<'PY'
import json, os
p = os.environ["CONFIG"]
root = os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]
c = json.load(open(p))
c["routing"] = {"mode": "pi-session", "defaultAgentId": "default", "defaultModel": "stub/chat", "backgroundDecisionModel": "stub/decider",
  "pi": {"agentDir": root + "/pi-agent", "gatewayBuiltinTools": [], "noSkills": True, "noContextFiles": True}}
c["agents"] = {**c.get("agents", {}), "default": {**c.get("agents", {}).get("default", {}), "id": "default", "defaultModel": "stub/chat"}}
c["onboarding"] = {**c.get("onboarding", {}), "identity": {"mode": "defer"}}
c["memory"] = {**c.get("memory", {}), "vectorStore": "sqlite-vec", "autoRecall": True, "implicitLearning": {"enabled": True}}
c["memory"].pop("embeddingProvider", None)
c["multiUser"] = {"enabled": True}
# The Console's public key (#394): the owner's turns below are signed with the matching test key.
c.setdefault("gateway", {})["consoleIdentity"] = {"publicKeys": [json.loads(os.environ["AGENT_PATHS_IDENTITY_KEYS"])["publicKey"]]}
json.dump(c, open(p, "w"), indent=2)
PY
if [[ "$(cat "${DATA}/agents/index.json" 2>/dev/null)" != *ua-abc1* ]]; then fail G3 "ua-abc1 is not listed"; fi
./scripts/start-gateway.sh >>"${LOG_DIR}/gateway-g3.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 40); do curl -s "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
curl -s "${BASE}/health" >/dev/null || fail G3 "the gateway did not start"
# Signed identity is enforced with the Console's key (#394): the start log says so, and has no line saying the user
# can't be verified.
grep -q "\[identity\] Console identity is enforced with 1 key(s)" "${LOG_DIR}/gateway-g3.log" || fail G3 "the start log does not say signed identity is enforced with the Console's key"
if grep -q "can't be verified" "${LOG_DIR}/gateway-g3.log"; then fail G3 "the start log says the user a request names can't be verified, with the Console's key configured"; fi
BASE="${BASE}" node --input-type=module <<'JS' || fail G3 "a User agent turn (see above)"
import { createHash } from "node:crypto";
import { existsSync, readdirSync, readFileSync, statSync } from "node:fs";
import { join, relative } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { signedHeaders } from "./scripts/lib/sign-identity.mjs";
const F = (what) => { console.error(`FAIL G3: ${what}`); process.exit(1); };
// The owner's identity headers, signed as the Console signs a chat turn (#394): the chat scope, bound to the model.
const owner = (conversationId, model) => signedHeaders({ privateKey: JSON.parse(process.env.AGENT_PATHS_IDENTITY_KEYS).privateKey, scope: "chat", model, headers: { "x-mindstone-user-role": "user", "x-mindstone-user-id": "smoke-owner", "x-mindstone-conversation-id": conversationId } });
const rt = process.env.MINDSTONE_AGENT_RUNTIME_DIR;
const D = process.env.DATA;
const R = join(D, "agents", "ua-abc1");
const walk = (dir, out = []) => { if (!existsSync(dir)) return out; for (const name of readdirSync(dir)) { const p = join(dir, name); if (statSync(p).isDirectory()) walk(p, out); else out.push(p); } return out; };
// The default store: every per-agent folder and file it has.
const DEFAULT_STORE = ["transcripts", "vectors", "memory", "journals", "working-notes", "todos", "files", "console", "classification", "memory-weights", "agent-saves", "LOG.md", "logs/recall-usage.jsonl", "logs/memory-weights.jsonl"].map((x) => join(D, x)).concat([join(rt, "pi-sessions")]);
const snapshot = () => {
  const files = DEFAULT_STORE.flatMap((p) => (existsSync(p) && statSync(p).isFile() ? [p] : walk(p)));
  return Object.fromEntries(files.sort().map((f) => [relative(rt, f), createHash("sha256").update(readFileSync(f)).digest("hex")]));
};
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
await sleep(1500);
const before = snapshot();
const res = await fetch(`${process.env.BASE}/v1/chat/completions`, {
  method: "POST",
  headers: { authorization: `Bearer ${process.env.AGENT_PATHS_GATEWAY_TOKEN}`, "content-type": "application/json", ...owner("ua-conv-1", "mindstone/ua-abc1") },
  body: JSON.stringify({ model: "mindstone/ua-abc1", messages: [{ role: "user", content: "LEARN-FACT my favourite colour is teal" }] }),
});
const raw = await res.text();
if (res.status !== 200) F(`the User agent turn: ${res.status} ${raw.slice(0, 300)}`);
const reply = JSON.parse(raw).choices?.[0]?.message?.content ?? "";
if (!reply.trim()) F("the User agent turn has no reply");
// Its own store: the transcript with the message and the reply, the learning decision, the learned memory, the
// recall index and the Pi session.
const entries = () => walk(join(R, "transcripts")).filter((f) => f.endsWith(".jsonl")).flatMap((f) => readFileSync(f, "utf8").split("\n").filter(Boolean).map((l) => JSON.parse(l)));
const until = Date.now() + 30_000;
let have = {};
while (Date.now() < until) {
  const e = entries();
  have = {
    message: e.some((x) => x.role === "user" && String(x.text ?? "").includes("LEARN-FACT")),
    reply: e.some((x) => x.role === "assistant"),
    decision: e.some((x) => x.metadata?.event === "memory_decision"),
    learned: walk(join(R, "memory", "learned")).some((f) => f.endsWith(".md")),
    index: existsSync(join(R, "vectors", "memory.sqlite")),
    // The turn itself in its own recall index (the queue after the reply), from its own transcript.
    turnIndexed: (() => {
      if (!existsSync(join(R, "vectors", "memory.sqlite"))) return false;
      const db = new DatabaseSync(join(R, "vectors", "memory.sqlite"), { readOnly: true });
      try {
        return db.prepare("SELECT COUNT(*) AS n FROM memory_sources s JOIN memory_chunks c ON c.source_id = s.id WHERE s.id LIKE 'transcript:%' AND c.text LIKE '%LEARN-FACT%'").get().n > 0;
      } catch {
        return false;
      } finally {
        db.close();
      }
    })(),
    piSession: walk(join(R, "pi-sessions")).length > 0,
  };
  if (Object.values(have).every(Boolean)) break;
  await sleep(250);
}
for (const [what, ok] of Object.entries(have)) if (!ok) F(`the User agent store has no ${what} (store: ${walk(R).map((f) => relative(R, f)).join(", ") || "empty"})`);
await sleep(2000);
// A second User agent turn whose reply proposes a memory write: the proposal event is in the User store.
const res2 = await fetch(`${process.env.BASE}/v1/chat/completions`, {
  method: "POST",
  headers: { authorization: `Bearer ${process.env.AGENT_PATHS_GATEWAY_TOKEN}`, "content-type": "application/json", ...owner("ua-conv-2", "mindstone/ua-abc1") },
  body: JSON.stringify({ model: "mindstone/ua-abc1", messages: [{ role: "user", content: "LEARN-PROPOSE keep a note" }] }),
});
if (res2.status !== 200) F(`the proposing User agent turn: ${res2.status} ${(await res2.text()).slice(0, 300)}`);
if (!entries().some((x) => x.metadata?.event === "approval_proposed")) F("the User agent store has no approval proposed event");
// No delegation from a User agent turn: no request the turn made offered the delegate tool.
const record = readFileSync(process.env.STUB_LEARNING_RECORD, "utf8").split("\n").filter(Boolean).map((l) => JSON.parse(l)).filter((r) => r.role === "chat");
if (record.length === 0) F("no chat request was recorded");
if (record.some((r) => !Array.isArray(r.tools))) F("the stub did not record the tools offered");
if (record.some((r) => r.tools.includes("delegate"))) F(`a User agent turn was offered delegation: ${JSON.stringify(record.map((r) => r.tools))}`);
// Nothing else under agents/, and the default store unchanged.
const others = readdirSync(join(D, "agents")).filter((n) => !["default", "ua-abc1", "index.json"].includes(n));
if (others.length) F(`other entries under agents/: ${others.join(", ")}`);
const after = snapshot();
const changed = [...new Set([...Object.keys(before), ...Object.keys(after)])].filter((k) => before[k] !== after[k]);
if (changed.length) F(`the default store changed during the User agent turn: ${changed.join(", ")}`);
JS
echo "G3 ok"

# --- G4 (#504 review). Not routed, and a connector's refused agent: still the turn's store, or nothing ---
# A placeholder gateway (no provider routes the turn): a User agent's message, sent by its owner, and the prompt window
# answered for it are in its own store. A connector whose default agent is an unlisted "ua-" id stores nothing.
for pid in ${gateway_pid:-} ${stub_pid:-}; do kill "${pid}" >/dev/null 2>&1 || true; wait "${pid}" >/dev/null 2>&1 || true; done
unset gateway_pid stub_pid
python3 - <<'PY'
import json, os
p = os.environ["CONFIG"]
c = json.load(open(p))
c["routing"] = {"mode": "placeholder", "defaultAgentId": "ua-x1", "defaultModel": "stub/chat"}
c["multiUser"] = {"enabled": True}
c["channels"] = {**c.get("channels", {}), "loopback": {"enabled": True, "allowedSenders": ["owner1"], "ownerSenders": ["owner1"], "pollMs": 100}}
json.dump(c, open(p, "w"), indent=2)
PY
./scripts/start-gateway.sh >>"${LOG_DIR}/gateway-g4.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 40); do curl -s "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
curl -s "${BASE}/health" >/dev/null || fail G4 "the gateway did not start"
DEFAULT_BEFORE="$(transcripts)"
# The owner's turn, signed as the Console signs a chat turn (#394): the chat scope, bound to the model the body names.
owner_signature() { node --input-type=module -e 'import { signIdentity } from "./scripts/lib/sign-identity.mjs"; console.log(signIdentity({ privateKey: JSON.parse(process.env.AGENT_PATHS_IDENTITY_KEYS).privateKey, scope: "chat", model: process.argv[1], headers: { "x-mindstone-user-role": "user", "x-mindstone-user-id": "smoke-owner", "x-mindstone-conversation-id": "pw-conv" } }));' "$1"; }
post_as_owner() { curl -s -o "${LOG_DIR}/body" -w '%{http_code}' -X POST "${AUTH[@]}" -H "x-mindstone-user-role: user" -H "x-mindstone-user-id: smoke-owner" -H "x-mindstone-conversation-id: pw-conv" -H "x-mindstone-identity-signature: $(owner_signature mindstone/ua-abc1)" -d "$2" "${BASE}$1"; }
# The owner's Console turn (#561): an unconfigured install answers it in the chat, with the User setup line.
[[ "$(post_as_owner /v1/chat/completions '{"model":"mindstone/ua-abc1","messages":[{"role":"user","content":"PW-MARKER for the prompt window"}]}')" == 200 ]] || fail G4 "the owner's not-routed Console turn: $(tr -d '\n' < "${LOG_DIR}/body" | cut -c1-300)"
BODY_FILE="${LOG_DIR}/body" node -e '
const b = JSON.parse(require("node:fs").readFileSync(process.env.BODY_FILE, "utf8"));
const want = "This agent isn'"'"'t set up yet. Ask your Admin to finish setup in the Console.";
if (b.choices?.[0]?.message?.content !== want) { console.error(`FAIL G4: the owner was not answered with the User setup line: ${JSON.stringify(b).slice(0, 300)}`); process.exit(1); }
' || exit 1
# The same owner on the responses endpoint: no Console conversion, so 503 setup_incomplete with the prompt window it read.
[[ "$(post_as_owner /v1/responses '{"model":"mindstone/ua-abc1","input":"PW-MARKER for the prompt window"}')" == 503 ]] || fail G4 "a not-routed User agent turn: $(tr -d '\n' < "${LOG_DIR}/body" | cut -c1-300)"
grep -Eq '"code": ?"setup_incomplete"' "${LOG_DIR}/body" || fail G4 "the not-routed User agent turn is not setup_incomplete: $(tr -d '\n' < "${LOG_DIR}/body" | cut -c1-300)"
BODY_FILE="${LOG_DIR}/body" node -e '
const fs = require("node:fs");
const path = require("node:path");
const fail = (m) => { console.error(`FAIL G4: ${m}`); process.exit(1); };
const b = JSON.parse(fs.readFileSync(process.env.BODY_FILE, "utf8"));
const pw = (b.mindstone ?? b).promptWindow;
if (!(pw?.promptEntries >= 1)) fail(`the prompt window was read from another store: ${JSON.stringify(pw)}`);
const dir = path.join(process.env.DATA, "agents", "ua-abc1", "transcripts");
const lines = fs.existsSync(dir) ? fs.readdirSync(dir).flatMap((f) => fs.readFileSync(path.join(dir, f), "utf8").split("\n").filter(Boolean).map((l) => JSON.parse(l))) : [];
if (!lines.some((e) => e.role === "user" && String(e.text).includes("PW-MARKER"))) fail("the message is not in the User agent store");
if (!lines.some((e) => e.metadata?.event === "setup_incomplete")) fail("the not-routed event is not in the User agent store");
' || exit 1
# The connector: its default agent (ua-x1) is unlisted, so the message is neither stored nor answered.
mkdir -p "${DATA}/connectors/loopback"
printf '%s\n' '{"messageId":"c1","text":"C1-MARKER from a connector","senderId":"owner1","chatId":"dm-owner1","chatType":"direct"}' >> "${DATA}/connectors/loopback/inbox.jsonl"
for _ in $(seq 1 50); do grep -q "a message was not stored or answered" "${LOG_DIR}/gateway-g4.log" && break; sleep 0.1; done
grep -q "a message was not stored or answered" "${LOG_DIR}/gateway-g4.log" || fail G4 "the connector did not refuse its unlisted default agent"
if grep -rq "C1-MARKER" "${DATA}/transcripts" "${DATA}/agents" 2>/dev/null; then fail G4 "a connector stored a message for an agent it can't use"; fi
[[ "$(transcripts)" == "${DEFAULT_BEFORE}" ]] || fail G4 "the default store's transcripts changed"
# REST on the same unconfigured install: 503 setup_incomplete, never not_implemented.
[[ "$(post /chat/send '{"text":"REST on an unconfigured install"}')" == 503 ]] || fail G4 "a not-routed REST turn: $(tr -d '\n' < "${LOG_DIR}/body" | cut -c1-300)"
grep -Eq '"code": ?"setup_incomplete"' "${LOG_DIR}/body" || fail G4 "the not-routed REST turn is not setup_incomplete: $(tr -d '\n' < "${LOG_DIR}/body" | cut -c1-300)"
echo "G4 ok"

# --- G5. A connector whose default agent is a listed User agent: refused too (a connector has no User) ---
# Before #391's second slice a test-only switch let this run (and its session rotation was read from the agent's store). With the
# owner check, a connector owns no User agent: the message is neither stored nor answered, in any store.
for pid in ${gateway_pid:-}; do kill "${pid}" >/dev/null 2>&1 || true; wait "${pid}" >/dev/null 2>&1 || true; done
unset gateway_pid
python3 - <<'PY'
import json, os
p = os.environ["CONFIG"]
c = json.load(open(p))
c["routing"] = {"mode": "placeholder", "defaultAgentId": "ua-abc1", "defaultModel": "stub/chat"}
json.dump(c, open(p, "w"), indent=2)
PY
: >"${LOG_DIR}/gateway-g5.log"
./scripts/start-gateway.sh >>"${LOG_DIR}/gateway-g5.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 40); do curl -s "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
curl -s "${BASE}/health" >/dev/null || fail G5 "the gateway did not start"
[[ "$(cat "${DATA}/agents/index.json" 2>/dev/null)" == *ua-abc1* ]] || fail G5 "control: ua-abc1 is not listed"
DEFAULT_BEFORE="$(transcripts)"
printf '%s\n' '{"messageId":"g5a","text":"G5-ONE from a connector","senderId":"owner1","chatId":"dm-owner1","chatType":"direct"}' >> "${DATA}/connectors/loopback/inbox.jsonl"
for _ in $(seq 1 50); do grep -q "a message was not stored or answered" "${LOG_DIR}/gateway-g5.log" && break; sleep 0.1; done
grep -q "a message was not stored or answered" "${LOG_DIR}/gateway-g5.log" || fail G5 "the connector did not refuse its listed User agent default"
if grep -rq "G5-ONE" "${DATA}/transcripts" "${DATA}/agents" 2>/dev/null; then fail G5 "a connector stored a message for a User agent"; fi
[[ "$(transcripts)" == "${DEFAULT_BEFORE}" ]] || fail G5 "the default store's transcripts changed"
echo "G5 ok"

echo "Agent paths smoke test passed."
