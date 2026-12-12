#!/usr/bin/env bash
set -euo pipefail

# A User's own agents through /user/agents (#391, MSA-2 part b). Non-live: a local model stub, no model is ever called.
#   UR1 the index writer: version 2 written whole (temp file and rename, 0600) under its lock; a version 1 file's
#       entries carried forward and still read; an entry the reader leaves out kept; a file in an unknown version, one
#       that isn't JSON, an index.json link and an agents folder link refused with nothing written
#   UR2 new ids: ua- and 12 letters and digits; never a config agent id, an index id or anything already in the agents
#       folder (a folder, a dangling link, another case); the doctor's list of folders with no record
#   UR3 the models a User may choose: routing.defaultModel alone with no list; a list's members the install can run;
#       none (readably) with neither, or with a list that can't be read; never every model
#   UR4 fields: names, etags, the cap setting and its validation
#   GR1 two Users: create, list, rename, purpose, Ranked Recall, delete; files and modes on disk; each sees only their
#       own; a created agent answers its owner only; the default store is unchanged by all of it
#   GR2 refusals: each code, readable; another User's id, an unknown, a removed and a malformed id get the same 404
#       bytes, with nothing changed; an owner key in the body is ignored; the routes off, without the admin credential,
#       and without a user
#   GR3 the cap: 5 and the readable refusal; ten creates at once make 5; multiUser.maxAgentsPerUser; the index lock held
#   GR4 the model: only the allowed choice offered; another refused; fixed after creation (the route and the turn);
#       no routing.defaultModel and no list refuses creation readably
#   GR5 links: an index.json link and an agents folder link refuse creation, with nothing written through them
#   GR6 removing an agent while it answers is refused; afterwards its folder and record are gone and its id is a 404
#   GR7 an Admin owns a ua- agent: only that Admin reaches it; the install caller has no User agents
#   GR8 the owner's approvals queue: an agent's memory proposals, its owner's only; approving writes into its own
#       memory folder (never through a link), notes the decision in its own store, and indexes it there
#   GR9 a version 1 index on disk: its agent is listed and answers after the first write makes the file version 2
#   GR10 the audit log: ids only, never a name or a purpose
#   Binds gateway port base+130 (serialize per smoke protocol); starts a local model stub on a free port.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-user-agent-routes.XXXXXX")"
LOG_DIR="${TEMP_RUNTIME}/logs"
UNIT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-user-agent-routes-units.XXXXXX")"
OUTSIDE="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-user-agent-routes-outside.XXXXXX")"
mkdir -p "${LOG_DIR}"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 130))"
BASE="http://127.0.0.1:${GATEWAY_PORT}"

cleanup() {
  for pid in ${gateway_pid:-} ${stub_pid:-}; do kill "${pid}" >/dev/null 2>&1 || true; wait "${pid}" >/dev/null 2>&1 || true; done
  rm -rf "${TEMP_RUNTIME}" "${UNIT_DIR}" "${OUTSIDE}"
}
trap cleanup EXIT

fail() { echo "FAIL $1: $2" >&2; exit 1; }

RAND="$(node -e 'console.log(require("node:crypto").randomBytes(12).toString("hex"))')"
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export UR_GATEWAY_TOKEN="user-agent-routes-gateway-${RAND}"
export UR_ADMIN_TOKEN="user-agent-routes-admin-${RAND}"

cd "${PROJECT_ROOT}"
echo "== User agent routes smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >"${LOG_DIR}/init.log"
DATA="${TEMP_RUNTIME}/mindstone"
CONFIG="${DATA}/config.json"
export DATA CONFIG UNIT_DIR PROJECT_ROOT BASE OUTSIDE

# --- UR1 to UR4: units, against the sources ---
cat >"${UNIT_DIR}/units.mts" <<'TS'
import { existsSync, lstatSync, mkdirSync, readdirSync, readFileSync, renameSync, statSync, symlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
const core = await import(process.env.PROJECT_ROOT + "/packages/mindstone-core/src/index.ts");
const api = await import(process.env.PROJECT_ROOT + "/packages/mindstone-gateway/src/user-api.ts");
const F = (group: string, what: string) => { console.error(`FAIL ${group}: ${what}`); process.exit(1); };
const throwsCode = (run: () => unknown): string | undefined => { try { run(); return undefined; } catch (error) { return (error as { code?: string }).code ?? (error as Error).message; } };

const base = process.env.UNIT_DIR + "/u";
process.env.MINDSTONE_AGENT_ROOT = base + "/root";
process.env.MINDSTONE_AGENT_RUNTIME_DIR = base + "/rt";
const D = core.runtimePathsFromEnv().dataDir;
mkdirSync(D, { recursive: true });
const indexPath = join(D, "agents", "index.json");
const raw = () => JSON.parse(readFileSync(indexPath, "utf8"));
const record = (id: string, extra: Record<string, unknown> = {}) => ({ id, ownerKey: "console:one", name: `Agent ${id}`, description: "", model: "stub/chat", rankedRecall: true, createdAt: "2026-12-11T00:00:00Z", updatedAt: "2026-12-11T00:00:00Z", ...extra });
const add = (id: string) => core.updateUserAgentIndex(D, (draft: { entries: unknown[] }) => { draft.entries.push(core.userAgentIndexEntry(record(id))); return { result: undefined, write: true }; });

// UR1: the writer.
if (core.userAgentsFolder(D) !== join(D, "agents") || (statSync(join(D, "agents")).mode & 0o777) !== 0o700) F("UR1", "the agents folder was not made, mode 0700");
const BAD = { id: "Not-An-Id", note: "kept" };
writeFileSync(indexPath, JSON.stringify({ version: 1, agents: [{ id: "ua-old1", ownerKey: "console:one", name: "Old", createdAt: "2026-01-01T00:00:00Z" }, BAD] }));
add("ua-new1");
{
  const file = raw();
  if (file.version !== 2 || file.agents.length !== 3) F("UR1", `a version 1 file was not carried forward to version 2: ${JSON.stringify(file)}`);
  if (JSON.stringify(file.agents[1]) !== JSON.stringify(BAD)) F("UR1", "an entry the reader leaves out was not kept as it was");
  const index = core.readUserAgentIndex(D);
  const old = index.agents.find((a: { id: string }) => a.id === "ua-old1");
  if (!old || old.model !== null || old.rankedRecall !== true || old.name !== "Old") F("UR1", `the version 1 entry no longer reads as version 1 (no model, Ranked Recall on): ${JSON.stringify(index)}`);
  if (!index.agents.some((a: { id: string }) => a.id === "ua-new1") || index.problems.length !== 1) F("UR1", `the written index: ${JSON.stringify(index)}`);
  if ((statSync(indexPath).mode & 0o777) !== 0o600) F("UR1", "the index is not mode 0600");
}
{
  const before = statSync(indexPath).ino;
  add("ua-new2");
  if (statSync(indexPath).ino === before) F("UR1", "the index was rewritten in place, not written whole and renamed");
  if (readdirSync(join(D, "agents")).some((name) => name.includes(".tmp-") || name.endsWith(".lock"))) F("UR1", "a temp or lock file was left behind");
  if (!raw().agents.some((entry: unknown) => JSON.stringify(entry) === JSON.stringify(BAD))) F("UR1", "an entry the reader leaves out was dropped by a later write");
}
for (const [label, text] of [["an unknown version", JSON.stringify({ version: 3, agents: [] })], ["text that isn't JSON", "{ not json"]] as const) {
  const kept = readFileSync(indexPath, "utf8");
  writeFileSync(indexPath, text);
  if (throwsCode(() => add("ua-new3")) !== "index_unreadable") F("UR1", `${label} was replaced`);
  if (readFileSync(indexPath, "utf8") !== text) F("UR1", `${label} was changed`);
  writeFileSync(indexPath, kept);
}
{
  const target = join(process.env.OUTSIDE!, "index-target.json");
  writeFileSync(target, JSON.stringify({ version: 2, agents: [] }));
  renameSync(indexPath, indexPath + ".real");
  symlinkSync(target, indexPath);
  if (throwsCode(() => add("ua-new3")) !== "index_unsafe") F("UR1", "an index.json link was written through or replaced");
  if (readFileSync(target, "utf8") !== JSON.stringify({ version: 2, agents: [] }) || !lstatSync(indexPath).isSymbolicLink()) F("UR1", "an index.json link was written through or replaced");
  renameSync(indexPath + ".real", indexPath);
}
{
  const D2 = join(base, "linked-data");
  mkdirSync(D2, { recursive: true });
  mkdirSync(join(process.env.OUTSIDE!, "agents-out"));
  symlinkSync(join(process.env.OUTSIDE!, "agents-out"), join(D2, "agents"));
  if (throwsCode(() => core.userAgentsFolder(D2)) !== "agents_folder_unsafe") F("UR1", "an agents folder that is a link was used");
  if (throwsCode(() => core.createUserAgent(D2, { ownerKey: "console:one", name: "X", description: "", model: "stub/chat", rankedRecall: true, maxPerOwner: 5, configAgentIds: [] })) !== "agents_folder_unsafe") F("UR1", "an agent was made through an agents folder link");
  if (readdirSync(join(process.env.OUTSIDE!, "agents-out")).length !== 0) F("UR1", "something was written through an agents folder link");
}
console.log("UR1 ok");

// UR2: new ids.
{
  const seen = new Set<string>();
  for (let i = 0; i < 200; i += 1) seen.add(core.randomUserAgentId());
  if (seen.size !== 200 || [...seen].some((id) => !/^ua-[a-z0-9]{12}$/.test(id))) F("UR2", "a new id is not ua- and 12 lower-case letters and digits");
  mkdirSync(join(D, "agents", "ua-folder1"));
  symlinkSync(join(process.env.OUTSIDE!, "dangling-target"), join(D, "agents", "ua-dangle1"));
  mkdirSync(join(D, "agents", "UA-CASED1"));
  writeFileSync(indexPath, JSON.stringify({ version: 2, agents: [record("ua-indexed1"), { id: "ua-rawonly1", junk: true }] }));
  const ids = ["ua-UPPER", "ua-cfgkey1", "ua-indexed1", "ua-rawonly1", "ua-folder1", "ua-dangle1", "ua-cased1", "ua-fresh1"];
  let made: { ok: boolean; record?: { id: string } } | undefined;
  try {
    made = core.createUserAgent(D, { ownerKey: "console:one", name: "Fresh", description: "For tests", model: "stub/chat", rankedRecall: true, maxPerOwner: 5, configAgentIds: ["default", "UA-CFGKEY1"], newId: () => ids.shift()! });
  } catch (error) {
    F("UR2", `a new id took one already in use (a config agent id, an index id or something in the agents folder): ${(error as Error).message}`);
  }
  if (!made) throw new Error("unreachable");
  if (!made.ok || made.record?.id !== "ua-fresh1") F("UR2", `a new id took one already in use (a config agent id, an index id or something in the agents folder): ${JSON.stringify(made)} (left: ${ids.join(",")})`);
  if (existsSync(join(process.env.OUTSIDE!, "dangling-target")) || readdirSync(join(D, "agents", "ua-folder1")).length !== 0) F("UR2", "a new agent was made in a place already taken");
  const identity = readFileSync(join(D, "agents", "ua-fresh1", "IDENTITY.md"), "utf8");
  if (identity !== "# Fresh\n\nFor tests\n" || (statSync(join(D, "agents", "ua-fresh1", "IDENTITY.md")).mode & 0o777) !== 0o600 || readFileSync(join(D, "agents", "ua-fresh1", "USER.md"), "utf8") !== "") F("UR2", `the new agent's IDENTITY.md and USER.md: ${JSON.stringify(identity)}`);
  if (throwsCode(() => core.createUserAgent(D, { ownerKey: "console:one", name: "Never", description: "", model: "stub/chat", rankedRecall: true, maxPerOwner: 5, configAgentIds: [], newId: () => "ua-indexed1" })) !== "no_free_id") F("UR2", "no free id did not refuse");
  if (core.readUserAgentIndex(D).agents.some((a: { name: string }) => a.name === "Never")) F("UR2", "an agent with no free id was listed");
  const unlisted = core.unlistedUserAgentFolders(D, new Set(core.readUserAgentIndex(D).agents.map((a: { id: string }) => a.id)));
  if (!unlisted.includes("ua-folder1") || unlisted.includes("ua-fresh1")) F("UR2", `the doctor's folders with no record: ${unlisted.join(",")}`);
  core.retitleUserAgentIdentity(join(D, "agents", "ua-fresh1"), "Renamed");
  // Removing a folder: a link in its place goes as a link (its target stays); a folder in another case is never taken for it.
  mkdirSync(join(process.env.OUTSIDE!, "rm-target"));
  writeFileSync(join(process.env.OUTSIDE!, "rm-target", "keep.txt"), "keep");
  symlinkSync(join(process.env.OUTSIDE!, "rm-target"), join(D, "agents", "ua-rmlink1"));
  writeFileSync(join(D, "agents", "UA-CASED1", "keep.txt"), "keep");
  const linkGone = core.removeUserAgentFolder(D, "ua-rmlink1");
  const casedKept = !core.removeUserAgentFolder(D, "ua-cased1");
  if (!linkGone || existsSync(join(D, "agents", "ua-rmlink1")) || readFileSync(join(process.env.OUTSIDE!, "rm-target", "keep.txt"), "utf8") !== "keep") F("UR2", "removing an agent folder that is a link did not remove just the link");
  if (!casedKept || !existsSync(join(D, "agents", "UA-CASED1", "keep.txt"))) F("UR2", "removing an agent folder removed a folder of another case");
  if (readFileSync(join(D, "agents", "ua-fresh1", "IDENTITY.md"), "utf8") !== "# Renamed\n\nFor tests\n") F("UR2", "a new title did not keep the rest of IDENTITY.md");
}
console.log("UR2 ok");

// UR3: the models a User may choose.
{
  const yes = async () => true;
  const cfg = { routing: { defaultModel: "stub/chat" }, agents: { helper: {} } };
  const unset = api.installModelAllowlist(cfg);
  if (unset.kind !== "unset") F("UR3", "the install list is not unset before #546 is merged in");
  const a = await api.userModelChoices(cfg, unset, yes);
  if (!a.ok || a.models.join() !== "stub/chat") F("UR3", `with no list, the choices are not routing.defaultModel alone: ${JSON.stringify(a)}`);
  for (const [label, config] of [["no routing.defaultModel", { routing: {} }], ["an agent alias as the default", { routing: { defaultModel: "mindstone/helper" }, agents: { helper: {} } }]] as const) {
    const none = await api.userModelChoices(config, unset, yes);
    if (none.ok || none.code !== "no_models" || none.error !== api.NO_MODELS_TEXT) F("UR3", `${label}: ${JSON.stringify(none)}`);
  }
  if (!/routing\.defaultModel/.test(api.NO_MODELS_TEXT) || !/administrator/.test(api.NO_MODELS_TEXT)) F("UR3", "the no-models text does not tell the Admin what to set");
  const listed = await api.userModelChoices(cfg, { kind: "list", ids: new Set(["stub/a", "stub/b"]) }, async (m: string) => m === "stub/b");
  if (!listed.ok || listed.models.join() !== "stub/b") F("UR3", `a list's choices are not its members the install can run: ${JSON.stringify(listed)}`);
  const invalid = await api.userModelChoices(cfg, { kind: "invalid", problem: "x" }, yes);
  if (invalid.ok || invalid.code !== "model_list_invalid") F("UR3", `a list that can't be read gave choices: ${JSON.stringify(invalid)}`);
  const gone = await api.userModelChoices(cfg, unset, async () => false);
  if (gone.ok) F("UR3", "a default model the install can't run was offered");
}
console.log("UR3 ok");

// UR4: fields and the cap setting.
{
  for (const bad of ["", "   ", "a".repeat(61), "two\nlines", "tab\there", "zero​width", "bidi‮flip", 7, null]) if (!api.userAgentNameProblem(bad)) F("UR4", `the name ${JSON.stringify(bad)} was accepted`);
  for (const good of ["Research", "a".repeat(60), "Café notes", " padded "]) if (api.userAgentNameProblem(good)) F("UR4", `the name ${JSON.stringify(good)} was refused`);
  const r = { ...record("ua-e1"), description: "x" };
  const tags = new Set([r, { ...r, name: "y" }, { ...r, description: "y" }, { ...r, rankedRecall: false }, { ...r, model: "stub/other" }, { ...r, updatedAt: "later" }, { ...r, ownerKey: "console:two" }].map(api.userAgentEtag));
  if (tags.size !== 7 || ![...tags].every((t) => /^"[0-9a-f]{32}"$/.test(t as string))) F("UR4", "an etag doesn't change with every field");
  if (core.maxAgentsPerUser(undefined) !== 5 || core.maxAgentsPerUser({ multiUser: { maxAgentsPerUser: 2 } }) !== 2 || core.maxAgentsPerUser({ multiUser: { maxAgentsPerUser: "9" } }) !== 5) F("UR4", "the cap is not multiUser.maxAgentsPerUser, 5 by default");
  for (const bad of [0, 1.5, "3", 1001, -1]) if (!core.validateMindStoneConfig({ multiUser: { enabled: true, maxAgentsPerUser: bad } }).some((issue: string) => issue.includes("multiUser.maxAgentsPerUser"))) F("UR4", `multiUser.maxAgentsPerUser ${JSON.stringify(bad)} passed validation`);
  if (core.validateMindStoneConfig({ multiUser: { enabled: true, maxAgentsPerUser: 5 } }).some((issue: string) => issue.includes("maxAgentsPerUser"))) F("UR4", "multiUser.maxAgentsPerUser 5 was refused");
}
console.log("UR4 ok");
TS
if [[ "${SMOKE_CONTINUE:-}" == "1" ]]; then npx tsx "${UNIT_DIR}/units.mts" || echo "FAIL UR: the units did not all pass (see above)" >&2; else npx tsx "${UNIT_DIR}/units.mts" || fail UR "units (see above)"; fi
rm -rf "${OUTSIDE:?}"/*

# --- Gateway phase: pi-session on a local model stub, Users' agents on ---
export STUB_RECORD="${TEMP_RUNTIME}/stub.jsonl"
: >"${STUB_RECORD}"
cat >"${UNIT_DIR}/stub.mjs" <<'JS'
// An OpenAI-compatible stub: GET /v1/models (chat, other), POST /v1/chat/completions (SSE or JSON). A message holding
// HOLD-MARK is answered after STUB_HOLD_MS. Each request is recorded to STUB_RECORD: { model, user }.
import { appendFileSync } from "node:fs";
import { createServer } from "node:http";
const textOf = (c) => (typeof c === "string" ? c : Array.isArray(c) ? c.map((p) => (typeof p === "string" ? p : p?.text ?? "")).join("") : "");
const server = createServer((req, res) => {
  const chunks = [];
  req.on("data", (c) => chunks.push(c));
  req.on("end", () => {
    if (req.method === "GET" && req.url?.startsWith("/v1/models")) {
      res.writeHead(200, { "content-type": "application/json" });
      return res.end(JSON.stringify({ object: "list", data: [{ id: "chat", object: "model" }, { id: "other", object: "model" }] }));
    }
    if (!(req.method === "POST" && req.url?.startsWith("/v1/chat/completions"))) { res.writeHead(404); return res.end("{}"); }
    let parsed = {};
    try { parsed = JSON.parse(Buffer.concat(chunks).toString("utf8") || "{}"); } catch {}
    const messages = Array.isArray(parsed.messages) ? parsed.messages : [];
    const user = textOf([...messages].reverse().find((m) => m?.role === "user")?.content ?? "");
    appendFileSync(process.env.STUB_RECORD, `${JSON.stringify({ model: parsed.model, user: user.slice(-200), at: Date.now() })}\n`);
    const send = () => {
      const created = Math.floor(Date.now() / 1000);
      const content = "STUB-REPLY-OK";
      if (parsed.stream) {
        res.writeHead(200, { "content-type": "text/event-stream" });
        const base = { id: "c1", object: "chat.completion.chunk", created, model: parsed.model };
        res.write(`data: ${JSON.stringify({ ...base, choices: [{ index: 0, delta: { role: "assistant", content }, finish_reason: null }] })}\n\n`);
        res.write(`data: ${JSON.stringify({ ...base, choices: [{ index: 0, delta: {}, finish_reason: "stop" }] })}\n\n`);
        res.write(`data: ${JSON.stringify({ ...base, choices: [], usage: { prompt_tokens: 5, completion_tokens: 2, total_tokens: 7 } })}\n\n`);
        res.write("data: [DONE]\n\n");
        return res.end();
      }
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ id: "c1", object: "chat.completion", created, model: parsed.model, choices: [{ index: 0, message: { role: "assistant", content }, finish_reason: "stop" }], usage: { prompt_tokens: 5, completion_tokens: 2, total_tokens: 7 } }));
    };
    if (user.includes("HOLD-MARK")) setTimeout(send, Number(process.env.STUB_HOLD_MS ?? 3000)); else send();
  });
});
server.listen(0, "127.0.0.1", () => console.log(JSON.stringify({ port: server.address().port })));
JS
node "${UNIT_DIR}/stub.mjs" >"${TEMP_RUNTIME}/stub.json" 2>"${LOG_DIR}/stub.log" &
stub_pid=$!
for _ in $(seq 1 50); do [[ -s "${TEMP_RUNTIME}/stub.json" ]] && break; sleep 0.1; done
STUB_PORT="$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).port)' "${TEMP_RUNTIME}/stub.json")" || fail GR1 "the model stub did not start"
export STUB_PORT
node --input-type=module -e '
import { upsertIsolatedProvider } from "./packages/mindstone-core/dist/index.js";
const r = upsertIsolatedProvider(process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/pi-agent", "stub", { name: "Stub", baseUrl: "http://127.0.0.1:" + process.env.STUB_PORT + "/v1", api: "openai-completions", apiKey: "stub-key", models: [{ id: "chat", contextWindow: 32000 }, { id: "other" }] }, { replace: true });
if (!r.wrote) { console.error("could not register the stub provider: " + r.error); process.exit(1); }' || fail GR1 "the stub provider was not registered"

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
c["memory"] = {**c.get("memory", {}), "vectorStore": "sqlite-vec", "implicitLearning": {"enabled": False}}
c["memory"].pop("embeddingProvider", None)
c["multiUser"] = {"enabled": True}
c.setdefault("gateway", {})["auth"] = {"mode": "token", "tokenEnv": "UR_GATEWAY_TOKEN"}
c["gateway"]["admin"] = {"tokenEnv": "UR_ADMIN_TOKEN"}
c["gateway"]["http"] = {"chatCompletions": {"enabled": True}, "responses": {"enabled": True}}
json.dump(c, open(p, "w"), indent=2)
# A version 1 index already on disk (GR9): one agent of User 1's, and an entry the reader leaves out.
os.makedirs(d + "/agents/ua-legacy1", exist_ok=True)
json.dump({"version": 1, "agents": [{"id": "ua-legacy1", "ownerKey": "console:user-one", "name": "Legacy", "createdAt": "2026-01-01T00:00:00Z"}, {"id": "Not-An-Id", "kept": True}]}, open(d + "/agents/index.json", "w"))
PY

start_gateway() {
  mkdir -p "${DATA}/gateway"
  ./scripts/start-gateway.sh >>"${DATA}/gateway/gateway.log" 2>&1 &
  gateway_pid=$!
  for _ in $(seq 1 60); do curl -s "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
  curl -s "${BASE}/health" >/dev/null || fail "$1" "the gateway did not start"
}
start_gateway GR1

cat >"${UNIT_DIR}/gateway.mjs" <<'JS'
import { createHash } from "node:crypto";
import { existsSync, lstatSync, mkdirSync, readdirSync, readFileSync, renameSync, rmSync, statSync, symlinkSync, utimesSync, writeFileSync } from "node:fs";
import { join, relative } from "node:path";
import { DatabaseSync } from "node:sqlite";
const D = process.env.DATA;
const rt = process.env.MINDSTONE_AGENT_RUNTIME_DIR;
const OUT = process.env.OUTSIDE;
const core = await import(process.env.PROJECT_ROOT + "/packages/mindstone-core/dist/index.js");
// SMOKE_CONTINUE=1 (base-vs-new runs): a failed check ends its group only, and every group is tried.
const CONTINUE = process.env.SMOKE_CONTINUE === "1";
class GroupFail extends Error {}
const F = (group, what) => { console.error(`FAIL ${group}: ${what}`); if (!CONTINUE) process.exit(1); throw new GroupFail(what); };
const group = async (name, run) => {
  try { await run(); console.log(`${name} ok`); } catch (error) {
    if (!(error instanceof GroupFail)) console.error(`FAIL ${name}: it threw ${error?.stack ?? error}`);
    if (!CONTINUE) process.exit(1);
  }
};
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const auth = { authorization: `Bearer ${process.env.UR_GATEWAY_TOKEN}`, "content-type": "application/json" };
const ADMIN_TOKEN = { "x-mindstone-admin-token": process.env.UR_ADMIN_TOKEN };
const as = (user, role = "user") => ({ ...ADMIN_TOKEN, "x-mindstone-user-role": role, "x-mindstone-user-id": user });
const call = async (method, path, headers = {}, body) => {
  const res = await fetch(process.env.BASE + path, { method, headers: { ...auth, ...headers }, ...(body === undefined ? {} : { body: JSON.stringify(body) }) });
  const text = await res.text();
  let json; try { json = JSON.parse(text); } catch {}
  return { status: res.status, text, json };
};
const list = async (user, role) => (await call("GET", "/user/agents", as(user, role))).json?.agents ?? [];
const create = (user, body, role) => call("POST", "/user/agents", as(user, role), body);
const patch = (user, id, etag, body, role) => call("PATCH", `/user/agents/${id}`, { ...as(user, role), ...(etag ? { "if-match": etag } : {}) }, body);
const remove = (user, id, etag, role) => call("DELETE", `/user/agents/${id}`, { ...as(user, role), ...(etag ? { "if-match": etag } : {}) });
const chat = (user, model, text, role = "user", extra = {}) => call("POST", "/v1/chat/completions", { "x-mindstone-user-role": role, "x-mindstone-user-id": user, "x-mindstone-conversation-id": "c-" + model.slice(-6) }, { model, messages: [{ role: "user", content: text }], ...extra });
const stubCalls = () => readFileSync(process.env.STUB_RECORD, "utf8").split("\n").filter(Boolean).map((l) => JSON.parse(l));
const editConfig = (change) => { const c = JSON.parse(readFileSync(process.env.CONFIG, "utf8")); change(c); writeFileSync(process.env.CONFIG, JSON.stringify(c, null, 2)); };
const walk = (dir, out = []) => { if (!existsSync(dir)) return out; for (const name of readdirSync(dir)) { const p = join(dir, name); const s = lstatSync(p, { throwIfNoEntry: false }); if (!s) continue; if (s.isDirectory()) walk(p, out); else out.push(p); } return out; };
const DEFAULT_STORE = ["transcripts", "vectors", "memory", "journals", "working-notes", "todos", "files", "console", "classification", "memory-weights", "agent-saves", "LOG.md", "logs/recall-usage.jsonl", "logs/memory-weights.jsonl"].map((x) => join(D, x)).concat([join(rt, "pi-sessions")]);
const snapshot = () => JSON.stringify(Object.fromEntries(DEFAULT_STORE.flatMap((p) => (existsSync(p) && statSync(p).isFile() ? [p] : walk(p))).sort().map((f) => [relative(rt, f), createHash("sha256").update(readFileSync(f)).digest("hex")])));
const indexFile = () => JSON.parse(readFileSync(join(D, "agents", "index.json"), "utf8"));
const mode = (p) => statSync(p).mode & 0o777;
const indexed = (agent, needle) => {
  const db = join(D, "agents", agent, "vectors", "memory.sqlite");
  if (!existsSync(db)) return false;
  // The gateway's recall index queue can hold the database for a while after a write: wait for it, never read it as absent.
  let conn;
  try { conn = new DatabaseSync(db, { readOnly: true, timeout: 10_000 }); } catch { return false; }
  try { return conn.prepare("SELECT COUNT(*) AS n FROM memory_chunks WHERE text LIKE ?").get(`%${needle}%`).n > 0; } catch { return false; } finally { conn.close(); }
};
const UNKNOWN = "ua-zzzzzzzzzzzz";
const unknownChat = (await chat("user-one", `mindstone/${UNKNOWN}`, "hello")).text;
const unknownRoute = (await call("GET", `/user/agents/${UNKNOWN}/approvals`, as("user-one"))).text;
const defaultBefore = snapshot();
const ids = {};

// GR9 (first): the version 1 index is read before any write.
await group("GR9", async () => {
  if (indexFile().version !== 1) F("GR9", "control: the index on disk is not version 1");
  const mine = await list("user-one");
  if (mine.length !== 1 || mine[0].id !== "ua-legacy1" || mine[0].model.follows !== "install-default" || mine[0].model.id !== null || mine[0].rankedRecall !== true) F("GR9", `a version 1 agent is not listed as one: ${JSON.stringify(mine)}`);
});

await group("GR1", async () => {
  const options = (await call("GET", "/user/agents/options", as("user-one"))).json;
  if (!options?.ok || options.models.map((m) => m.id).join() !== "stub/chat" || options.defaultModelForNew !== "stub/chat" || options.limits.max !== 5 || options.limits.remaining !== 4 || options.rankedRecallDefault !== true || options.canCreate !== true) F("GR1", `User 1's options: ${JSON.stringify(options)}`);
  if (options.models[0].contextWindowTokens !== 32000 || options.models[0].provider !== "stub") F("GR1", `the model's size and provider are not offered: ${JSON.stringify(options.models)}`);
  const research = await create("user-one", { name: "Research", purpose: "Finds things", model: "stub/chat" });
  if (research.status !== 201 || !/^ua-[a-z0-9]{12}$/.test(research.json?.agent?.id ?? "")) F("GR1", `User 1 creating Research: ${research.status} ${research.text}`);
  const a = research.json.agent;
  if (a.kind !== "owned" || a.owner !== "you" || a.name !== "Research" || a.purpose !== "Finds things" || a.model.id !== "stub/chat" || a.model.follows !== "own" || a.rankedRecall !== true || a.persona !== null) F("GR1", `the created agent's view: ${JSON.stringify(a)}`);
  ids.research1 = a.id;
  const root = join(D, "agents", a.id);
  if (mode(root) !== 0o700 || mode(join(root, "IDENTITY.md")) !== 0o600 || mode(join(root, "USER.md")) !== 0o600 || mode(join(D, "agents", "index.json")) !== 0o600) F("GR1", "the agent's folder is not 0700, or its files and the index 0600");
  if (readFileSync(join(root, "IDENTITY.md"), "utf8") !== "# Research\n\nFinds things\n" || readFileSync(join(root, "USER.md"), "utf8") !== "") F("GR1", "the agent's IDENTITY.md and USER.md");
  const writer = await create("user-one", { name: "Writer", model: "stub/chat" });
  const research2 = await create("user-two", { name: "Research", model: "stub/chat" });
  if (writer.status !== 201 || research2.status !== 201) F("GR1", `Writer (User 1) and Research (User 2): ${writer.status} ${research2.status} ${research2.text}`);
  ids.writer1 = writer.json.agent.id;
  ids.research2 = research2.json.agent.id;
  const one = await list("user-one");
  const two = await list("user-two");
  if (one.map((x) => x.id).join() !== [ids.writer1, ids.research1, "ua-legacy1"].join()) F("GR1", `User 1's list (newest first): ${one.map((x) => x.name).join(", ")}`);
  if (two.map((x) => x.id).join() !== ids.research2) F("GR1", `User 2's list: ${two.map((x) => x.name).join(", ")}`);
  // A created agent answers its owner, on its model, and no one else.
  const before = stubCalls().length;
  const own = await chat("user-one", `mindstone/${ids.research1}`, "hello Research");
  if (own.status !== 200 || stubCalls().slice(before).at(-1)?.model !== "chat") F("GR1", `User 1 chatting with Research: ${own.status} ${own.text.slice(0, 200)}`);
  const crossed = await chat("user-two", `mindstone/${ids.research1}`, "hello");
  if (crossed.status !== 404 || crossed.text !== unknownChat) F("GR1", `User 2 chatting with User 1's Research: ${crossed.status} ${crossed.text}`);
  // Rename, purpose, Ranked Recall.
  const renamed = await patch("user-one", ids.research1, a.etag, { name: "Scout" });
  if (renamed.status !== 200 || renamed.json.agent.name !== "Scout" || renamed.json.agent.etag === a.etag) F("GR1", `renaming Research: ${renamed.status} ${renamed.text}`);
  if (readFileSync(join(root, "IDENTITY.md"), "utf8") !== "# Scout\n\nFinds things\n") F("GR1", "IDENTITY.md's title did not follow the rename");
  const described = await patch("user-one", ids.research1, renamed.json.agent.etag, { purpose: "Scouts ahead" });
  const off = await patch("user-one", ids.research1, described.json?.agent?.etag, { rankedRecall: false });
  if (described.status !== 200 || described.json.agent.purpose !== "Scouts ahead" || off.status !== 200 || off.json.agent.rankedRecall !== false) F("GR1", `purpose and Ranked Recall off: ${described.status} ${off.status} ${off.text}`);
  if (core.readUserAgentIndex(D).agents.find((x) => x.id === ids.research1)?.rankedRecall !== false) F("GR1", "Ranked Recall off is not in the record");
  const on = await patch("user-one", ids.research1, off.json.agent.etag, { rankedRecall: true });
  if (on.status !== 200 || on.json.agent.rankedRecall !== true) F("GR1", "Ranked Recall back on");
  ids.research1Etag = on.json.agent.etag;
  if ((await list("user-two")).map((x) => `${x.id}:${x.name}`).join() !== `${ids.research2}:Research`) F("GR1", "User 2's list changed with User 1's changes");
  // Ranked Recall at creation follows memory.autoRecall then, not later.
  editConfig((c) => { c.memory.autoRecall = false; });
  const quietOptions = (await call("GET", "/user/agents/options", as("user-two"))).json;
  const quiet = await create("user-two", { name: "Quiet", model: "stub/chat" });
  editConfig((c) => { delete c.memory.autoRecall; });
  if (quietOptions?.rankedRecallDefault !== false || quiet.status !== 201 || quiet.json.agent.rankedRecall !== false) F("GR1", `Ranked Recall at creation with memory.autoRecall off: ${JSON.stringify(quietOptions?.rankedRecallDefault)} ${quiet.text}`);
  if ((await list("user-two")).find((x) => x.name === "Quiet")?.rankedRecall !== false) F("GR1", "an agent's Ranked Recall changed when the install setting changed later");
  ids.quiet2 = quiet.json.agent.id;
  // Remove Writer.
  const w = one.find((x) => x.id === ids.writer1);
  const removed = await remove("user-one", ids.writer1, w.etag);
  if (removed.status !== 200 || removed.json.removed !== ids.writer1) F("GR1", `removing Writer: ${removed.status} ${removed.text}`);
  if (existsSync(join(D, "agents", ids.writer1)) || core.readUserAgentIndex(D).agents.some((x) => x.id === ids.writer1)) F("GR1", "Writer's folder or record is still there");
  if ((await chat("user-one", `mindstone/${ids.writer1}`, "hello")).text !== unknownChat) F("GR1", "a removed agent's chat is not the unknown id's 404");
  if (snapshot() !== defaultBefore) F("GR1", "the default store changed");
});

await group("GR2", async () => {
  const research = (await list("user-one")).find((x) => x.id === ids.research1);
  const indexBefore = readFileSync(join(D, "agents", "index.json"), "utf8");
  // Another User's agent, an unknown id, a removed one and a malformed one: the same bytes, nothing changed.
  for (const [label, run] of [
    ["User 2 renaming User 1's agent", () => patch("user-two", ids.research1, research.etag, { name: "Mine" })],
    ["User 2 removing User 1's agent", () => remove("user-two", ids.research1, research.etag)],
    ["User 2 reading User 1's agent's approvals", () => call("GET", `/user/agents/${ids.research1}/approvals`, as("user-two"))],
    ["User 2 approving on User 1's agent", () => call("POST", `/user/agents/${ids.research1}/approvals/abcdef12/approve`, as("user-two"), {})],
    ["an unknown id", () => patch("user-one", UNKNOWN, research.etag, { name: "X" })],
    ["a removed id", () => remove("user-one", ids.writer1, research.etag)],
    ["a malformed id", () => patch("user-one", "default", research.etag, { name: "X" })],
    ["the prefix in another case", () => remove("user-one", ids.research1.toUpperCase(), research.etag)],
  ]) {
    const r = await run();
    if (r.status !== 404 || r.text !== unknownRoute) F("GR2", `${label}: ${r.status} ${r.text}`);
  }
  // The turn's own refusal body (REST), the same bytes for every reason.
  if (JSON.stringify(JSON.parse(unknownRoute)) !== JSON.stringify({ ok: false, error: "there is no agent with that id that this request can use", code: "agent_unavailable" })) F("GR2", `the 404 is not the turn's: ${unknownRoute}`);
  if (readFileSync(join(D, "agents", "index.json"), "utf8") !== indexBefore) F("GR2", "a refused request changed the index");
  // The owner comes from the forwarded user, never the body.
  const forged = await create("user-two", { name: "Forged", model: "stub/chat", ownerKey: "console:user-one", owner: "user-one" });
  if (forged.status !== 201 || !(await list("user-two")).some((x) => x.id === forged.json.agent.id) || (await list("user-one")).some((x) => x.name === "Forged")) F("GR2", `an owner key in the body was used: ${forged.text}`);
  ids.forged2 = forged.json.agent.id;
  // Each refusal, readable.
  const readable = (r, status, code, what) => {
    if (r.status !== status || r.json?.code !== code || typeof r.json?.error !== "string" || !/[a-z].*[.)]$/i.test(r.json.error.trim())) F("GR2", `${what}: ${r.status} ${r.text}`);
  };
  readable(await create("user-one", { name: "", model: "stub/chat" }), 422, "name_invalid", "an empty name");
  readable(await create("user-one", { name: "two\nlines", model: "stub/chat" }), 422, "name_invalid", "a name with a line break");
  readable(await create("user-one", { name: "x".repeat(61), model: "stub/chat" }), 422, "name_invalid", "a long name");
  readable(await create("user-one", { name: "Ok", purpose: "a\nb", model: "stub/chat" }), 422, "purpose_invalid", "a purpose with a line break");
  readable(await create("user-one", { name: "Ok", model: "stub/chat", rankedRecall: "yes" }), 422, "ranked_recall_invalid", "Ranked Recall as text");
  readable(await create("user-one", { name: "Ok" }), 422, "model_not_allowed", "no model");
  readable(await create("user-one", { name: "scout", model: "stub/chat" }), 409, "name_taken", "a name taken in another case");
  readable(await patch("user-one", ids.research1, undefined, { name: "Y" }), 428, "etag_required", "a rename with no etag");
  readable(await patch("user-one", ids.research1, "*", { name: "Y" }), 428, "etag_required", "a rename with If-Match *");
  readable(await patch("user-one", ids.research1, '"00000000000000000000000000000000"', { name: "Y" }), 412, "stale", "a rename with an old etag");
  readable(await remove("user-one", ids.research1, '"00000000000000000000000000000000"'), 412, "stale", "a removal with an old etag");
  readable(await patch("user-one", ids.research1, research.etag, {}), 422, "nothing_to_change", "a rename with nothing to change");
  readable(await patch("user-one", ids.research1, research.etag, { name: "Legacy" }), 409, "name_taken", "a rename to another agent's name");
  readable(await patch("user-one", ids.research1, research.etag, { rankedRecall: 1 }), 422, "ranked_recall_invalid", "Ranked Recall as a number");
  readable(await patch("user-one", ids.research1, research.etag, { name: "a\nb" }), 422, "name_invalid", "a rename with a line break");
  readable(await patch("user-one", ids.research1, research.etag, { purpose: "a\u202eb" }), 422, "purpose_invalid", "a purpose change with a bidi character");
  readable(await remove("user-one", ids.research1, undefined), 428, "etag_required", "a removal with no etag");
  if ((await list("user-one")).find((x) => x.id === ids.research1)?.etag !== research.etag) F("GR2", "a refused change changed the agent");
  // The routes: off with Users' agents off (the gateway's own not found), the admin credential, a user.
  const plain = await call("GET", "/no-such-route", as("user-one"));
  editConfig((c) => { c.multiUser.enabled = false; });
  for (const [method, path] of [["GET", "/user/agents"], ["POST", "/user/agents"], ["GET", "/user/agents/options"], ["DELETE", `/user/agents/${ids.research1}`]]) {
    const r = await call(method, path, as("user-one"), method === "POST" ? { name: "Off", model: "stub/chat" } : undefined);
    if (r.status !== 404 || r.text !== plain.text) F("GR2", `with Users' agents off, ${method} ${path}: ${r.status} ${r.text}`);
  }
  editConfig((c) => { c.multiUser.enabled = true; });
  if (existsSync(join(D, "agents", ids.research1)) !== true) F("GR2", "control: Research is gone");
  // The owner key is the turn's: the forwarded user id as the turn reads it (trimmed), so a padded id is the same User.
  if ((await list(" user-one ")).map((x) => x.id).join() !== (await list("user-one")).map((x) => x.id).join()) F("GR2", "a padded user id is not the same owner as a turn reads it");
  const noAdmin = await call("GET", "/user/agents", { "x-mindstone-user-role": "user", "x-mindstone-user-id": "user-one" });
  if (noAdmin.status !== 401) F("GR2", `without the admin credential: ${noAdmin.status}`);
  const noUser = await call("GET", "/user/agents", { ...ADMIN_TOKEN, "x-mindstone-user-role": "user" });
  const install = await call("GET", "/user/agents", ADMIN_TOKEN);
  if (noUser.status !== 400 || noUser.json?.code !== "user_required" || install.status !== 400) F("GR2", `with no user (a User, the install): ${noUser.status} ${install.status}`);
});

await group("GR3", async () => {
  for (let i = 1; i <= 5; i += 1) {
    const r = await create("user-three", { name: `Three ${i}`, model: "stub/chat" });
    if (r.status !== 201) F("GR3", `User 3's agent ${i}: ${r.status} ${r.text}`);
  }
  const sixth = await create("user-three", { name: "Three 6", model: "stub/chat" });
  if (sixth.status !== 409 || sixth.json?.code !== "limit_reached" || !sixth.json.error.includes("You have 5 agents, the most allowed")) F("GR3", `a sixth agent: ${sixth.status} ${sixth.text}`);
  const full = (await call("GET", "/user/agents/options", as("user-three"))).json;
  if (full.limits.remaining !== 0 || full.canCreate !== false || full.code !== "limit_reached") F("GR3", `options at the cap: ${JSON.stringify(full)}`);
  const burst = await Promise.all(Array.from({ length: 10 }, (_, i) => create("user-four", { name: `Four ${i}`, model: "stub/chat" })));
  const made = burst.filter((r) => r.status === 201).length;
  const owned = core.readUserAgentIndex(D).agents.filter((x) => x.ownerKey === "console:user-four").length;
  if (made !== 5 || owned !== 5 || burst.some((r) => r.status !== 201 && r.json?.code !== "limit_reached")) F("GR3", `ten creates at once made ${made} (${owned} in the index): ${burst.map((r) => r.status).join(",")}`);
  editConfig((c) => { c.multiUser.maxAgentsPerUser = 2; });
  const five = [];
  for (let i = 1; i <= 3; i += 1) five.push(await create("user-five", { name: `Five ${i}`, model: "stub/chat" }));
  editConfig((c) => { delete c.multiUser.maxAgentsPerUser; });
  if (five[0].status !== 201 || five[1].status !== 201 || five[2].status !== 409 || !five[2].json.error.includes("You have 2 agents")) F("GR3", `multiUser.maxAgentsPerUser 2: ${five.map((r) => r.status).join(",")}`);
  // Another holder of the index lock: a create waits for it, then refuses readably, writing nothing.
  const lock = join(D, "agents", "index.json.lock");
  writeFileSync(lock, "another-process");
  const toucher = setInterval(() => { try { const now = new Date(); utimesSync(lock, now, now); } catch {} }, 200);
  const held = await create("user-six", { name: "Six", model: "stub/chat" });
  clearInterval(toucher);
  rmSync(lock, { force: true });
  if (held.status !== 503 || held.json?.code !== "busy" || core.readUserAgentIndex(D).agents.some((x) => x.ownerKey === "console:user-six")) F("GR3", `a create while another holds the index lock: ${held.status} ${held.text}`);
  if ((await create("user-six", { name: "Six", model: "stub/chat" })).status !== 201) F("GR3", "control: a create once the lock is free");
});

await group("GR4", async () => {
  const options = (await call("GET", "/user/agents/options", as("user-two"))).json;
  if (options.models.map((m) => m.id).join() !== "stub/chat") F("GR4", `a model other than routing.defaultModel offered with no list: ${JSON.stringify(options.models)}`);
  const other = await create("user-two", { name: "Other", model: "stub/other" });
  if (other.status !== 422 || other.json?.code !== "model_not_allowed" || !other.json.error.includes("stub/chat")) F("GR4", `a model outside the choices: ${other.status} ${other.text}`);
  const r2 = (await list("user-two")).find((x) => x.id === ids.research2);
  const fixed = await patch("user-two", ids.research2, r2.etag, { model: "stub/other" });
  if (fixed.status !== 403 || fixed.json?.code !== "model_fixed" || !fixed.json.error.includes("create a new agent")) F("GR4", `changing the model: ${fixed.status} ${fixed.text}`);
  const confirm = await patch("user-two", ids.research2, r2.etag, { confirmModelChange: true });
  if (confirm.status !== 403 || confirm.json?.code !== "admin_only") F("GR4", `confirmModelChange from a User: ${confirm.status} ${confirm.text}`);
  if (core.readUserAgentIndex(D).agents.find((x) => x.id === ids.research2)?.model !== "stub/chat") F("GR4", "the model changed");
  // The turn holds it too: another model named gets the readable answer, and no model is called.
  const before = stubCalls().length;
  const turn = await chat("user-two", `mindstone/${ids.research2}`, "use the other model", "user", { metadata: { model: "stub/other" } });
  if (turn.status !== 200 || !turn.text.includes("This agent uses stub/chat, chosen when it was created") || stubCalls().length !== before) F("GR4", `a turn naming another model: ${turn.status} ${turn.text.slice(0, 300)}`);
  // Neither routing.defaultModel nor a list: creation refused, readably, telling the Admin what to set.
  editConfig((c) => { delete c.routing.defaultModel; delete c.agents.default.defaultModel; });
  const none = await create("user-two", { name: "None", model: "stub/chat" });
  const noneOptions = (await call("GET", "/user/agents/options", as("user-two"))).json;
  editConfig((c) => { c.routing.defaultModel = "stub/chat"; c.agents.default.defaultModel = "stub/chat"; });
  if (none.status !== 503 || none.json?.code !== "no_models" || !none.json.error.includes("routing.defaultModel") || !none.json.error.includes("administrator")) F("GR4", `no default model and no list: ${none.status} ${none.text}`);
  if (noneOptions.canCreate !== false || noneOptions.models.length !== 0 || noneOptions.code !== "no_models") F("GR4", `options with no model: ${JSON.stringify(noneOptions)}`);
  if (core.readUserAgentIndex(D).agents.some((x) => x.name === "None")) F("GR4", "an agent with no model was made");
});

await group("GR5", async () => {
  const agentsDir = join(D, "agents");
  const index = join(agentsDir, "index.json");
  // index.json as a link: refused, never written through.
  const target = join(OUT, "index-target.json");
  writeFileSync(target, readFileSync(index));
  const targetText = readFileSync(target, "utf8");
  renameSync(index, index + ".real");
  symlinkSync(target, index);
  const viaLink = await create("user-two", { name: "Linked index", model: "stub/chat" });
  rmSync(index);
  renameSync(index + ".real", index);
  if (viaLink.status !== 503 || viaLink.json?.code !== "agents_unavailable" || readFileSync(target, "utf8") !== targetText) F("GR5", `a create with index.json a link: ${viaLink.status} ${viaLink.text}`);
  // The agents folder as a link: refused, nothing written where it leads.
  const away = join(D, "agents-away");
  mkdirSync(join(OUT, "agents-out"));
  renameSync(agentsDir, away);
  symlinkSync(join(OUT, "agents-out"), agentsDir);
  const viaFolder = await create("user-two", { name: "Linked folder", model: "stub/chat" });
  rmSync(agentsDir);
  renameSync(away, agentsDir);
  if (viaFolder.status !== 503 || viaFolder.json?.code !== "agents_unavailable" || readdirSync(join(OUT, "agents-out")).length !== 0) F("GR5", `a create with the agents folder a link: ${viaFolder.status} ${viaFolder.text} (${readdirSync(join(OUT, "agents-out")).join(",")})`);
  if (!(await list("user-one")).some((x) => x.id === ids.research1)) F("GR5", "control: User 1's agents after the links were put back");
});

await group("GR6", async () => {
  const research = (await list("user-one")).find((x) => x.id === ids.research1);
  const before = stubCalls().length;
  const running = chat("user-one", `mindstone/${ids.research1}`, "HOLD-MARK take your time");
  const until = Date.now() + 15_000;
  while (stubCalls().length === before && Date.now() < until) await sleep(100);
  if (stubCalls().length === before) F("GR6", "control: the held turn never reached the model");
  const refused = await remove("user-one", ids.research1, research.etag);
  if (refused.status !== 409 || refused.json?.code !== "running") F("GR6", `removing an agent while it answers: ${refused.status} ${refused.text}`);
  if ((await running).status !== 200) F("GR6", "control: the held turn did not finish");
  await sleep(1500); // the turn's own after-work (its recall index) settles first
  const removed = await remove("user-one", ids.research1, research.etag);
  if (removed.status !== 200) F("GR6", `removing it afterwards: ${removed.status} ${removed.text}`);
  if (existsSync(join(D, "agents", ids.research1)) || core.readUserAgentIndex(D).agents.some((x) => x.id === ids.research1)) F("GR6", "its folder or record is still there");
  for (const r of [await patch("user-one", ids.research1, research.etag, { name: "Back" }), await call("GET", `/user/agents/${ids.research1}/approvals`, as("user-one")), await remove("user-one", ids.research1, research.etag)]) {
    if (r.status !== 404 || r.text !== unknownRoute) F("GR6", `the removed id is not the unknown id's 404: ${r.status} ${r.text}`);
  }
  if ((await chat("user-one", `mindstone/${ids.research1}`, "hello")).text !== unknownChat) F("GR6", "a turn for the removed id is not the unknown id's 404");
});

await group("GR7", async () => {
  const before = snapshot();
  const ledger = await create("boss", { name: "Ledger", model: "stub/chat" }, "admin");
  if (ledger.status !== 201) F("GR7", `an Admin creating an agent: ${ledger.status} ${ledger.text}`);
  ids.ledger = ledger.json.agent.id;
  const boss = await list("boss", "admin");
  if (boss.map((x) => x.id).join() !== ids.ledger) F("GR7", `the Admin's list: ${boss.map((x) => x.name).join(", ")}`);
  if ((await chat("boss", `mindstone/${ids.ledger}`, "hello Ledger", "admin")).status !== 200) F("GR7", "the Admin chatting with their own agent");
  for (const [label, user, role] of [["another Admin", "other-admin", "admin"], ["a User", "user-one", "user"]]) {
    const r = await chat(user, `mindstone/${ids.ledger}`, "hello", role);
    const routeR = await patch(user, ids.ledger, ledger.json.agent.etag, { name: "Taken" }, role);
    if (r.text !== unknownChat || routeR.text !== unknownRoute) F("GR7", `${label} reaching the Admin's agent: ${r.status} ${routeR.status}`);
  }
  if ((await list("other-admin", "admin")).length !== 0) F("GR7", "another Admin lists the Admin's agent");
  if (snapshot() !== before) F("GR7", "the default store changed with an Admin's agent");
});

await group("GR8", async () => {
  // Proposals as the turns record them (part a): owner key and agent id on each.
  const legacy = "ua-legacy1";
  const two = ids.research2;
  const mine = (await create("user-one", { name: "Keeper", model: "stub/chat" })).json.agent.id;
  ids.keeper = mine;
  const store = new core.ApprovalStore({ paths: core.runtimePathsFromEnv() });
  const propose = (agentId, ownerKey, path, content, kind = "memory_write") => store.propose({ kind, connectorId: "agent", agentId, ...(ownerKey ? { ownerKey } : {}), sessionKey: `user:${(ownerKey ?? "x").split(":")[1]}:${agentId}:c1`, summary: `memory ${path}`, ...(kind === "memory_write" ? { memory: { path, content } } : { send: { connectorId: "email", to: "x", text: "y" } }), createdAt: new Date().toISOString() });
  const a = propose(mine, "console:user-one", "notes/keep.md", "APPROVE-KEEP a note.");
  const b = propose(legacy, "console:user-one", "notes/legacy.md", "LEGACY-NOTE");
  const c = propose(two, "console:user-two", "notes/two.md", "TWO-NOTE");
  const d = store.propose({ kind: "memory_write", connectorId: "agent", agentId: "default", summary: "install", memory: { path: "notes/install.md", content: "INSTALL-NOTE" } });
  const e = propose(mine, "console:user-one", "sub/deeper/linked.md", "LINKED-DIR-NOTE");
  const f = propose(mine, "console:user-one", "planted.md", "LINKED-FILE-NOTE");
  const g = propose(mine, "console:user-one", "", "", "connector_send");
  // A record naming this agent with another owner (no turn makes one): never in this owner's queue.
  const h = propose(mine, "console:user-two", "notes/odd.md", "ODD-NOTE");
  const queue = (await call("GET", `/user/agents/${mine}/approvals`, as("user-one"))).json;
  if (!queue?.ok || queue.actions.map((x) => x.id).sort().join() !== [a.id, e.id, f.id].sort().join()) F("GR8", `the owner's queue for one agent: ${JSON.stringify(queue?.actions?.map((x) => x.summary))}`);
  if (queue.actions.find((x) => x.id === a.id)?.memory?.content !== "APPROVE-KEEP a note.") F("GR8", "the owner can't read what they approve");
  if ((await call("GET", `/user/agents/${mine}/approvals`, as("user-two"))).text !== unknownRoute) F("GR8", "another User read the owner's queue");
  const unavailable = async (label, user, agent, id) => {
    const r = await call("POST", `/user/agents/${agent}/approvals/${id}/approve`, as(user), {});
    if (r.status !== 404 || r.json?.code !== "approval_unavailable") F("GR8", `${label}: ${r.status} ${r.text}`);
  };
  await unavailable("User 2 approving User 1's proposal through their own agent", "user-two", two, a.id);
  await unavailable("User 1 approving another agent's proposal through this one", "user-one", mine, b.id);
  await unavailable("User 1 approving an install proposal", "user-one", mine, d.id);
  await unavailable("User 1 approving a send proposal", "user-one", mine, g.id);
  await unavailable("User 1 approving an unknown proposal", "user-one", mine, "ffffffff-0000-0000-0000-000000000000");
  if (new core.ApprovalStore({ paths: core.runtimePathsFromEnv() }).get(a.id)?.status !== "pending") F("GR8", "a refused decision changed the proposal");
  const approved = await call("POST", `/user/agents/${mine}/approvals/${a.id}/approve`, as("user-one"), {});
  const file = join(D, "agents", mine, "memory", "notes", "keep.md");
  if (approved.status !== 200 || !existsSync(file) || readFileSync(file, "utf8") !== "APPROVE-KEEP a note.\n" || mode(file) !== 0o600) F("GR8", `approving into the agent's own memory: ${approved.status} ${approved.text}`);
  if (existsSync(join(D, "memory", "notes", "keep.md"))) F("GR8", "the approved memory reached the install's memory");
  const until = Date.now() + 60_000;
  while (!indexed(mine, "APPROVE-KEEP") && Date.now() < until) await sleep(250);
  if (!indexed(mine, "APPROVE-KEEP")) {
    const db = join(D, "agents", mine, "vectors", "memory.sqlite");
    let detail = existsSync(db) ? "db" : "no db";
    try { const conn = new DatabaseSync(db, { readOnly: true, timeout: 10_000 }); detail += ` chunks=${JSON.stringify(conn.prepare("SELECT count(*) AS n, group_concat(substr(text,1,30), ' / ') AS t FROM memory_chunks").all())} sources=${JSON.stringify(conn.prepare("SELECT id FROM memory_sources").all())}`; conn.close(); } catch (error) { detail += ` error=${error.message}`; }
    F("GR8", `the approved memory is not indexed in the agent's own store (${detail}; ${readFileSync(join(D, "gateway", "gateway.log"), "utf8").split("\n").filter((l) => /index|memory/i.test(l)).slice(-5).join(" | ")})`);
  }
  const noted = walk(join(D, "agents", mine, "transcripts")).some((p) => readFileSync(p, "utf8").includes(`approval approved: memory_write ${a.id}`));
  if (!noted) F("GR8", "the decision is not noted in the agent's own conversation");
  // Links planted below the agent's memory folder: never written through.
  const out = join(OUT, "memory-out");
  mkdirSync(out);
  symlinkSync(out, join(D, "agents", mine, "memory", "sub"));
  const viaDir = await call("POST", `/user/agents/${mine}/approvals/${e.id}/approve`, as("user-one"), {});
  if (viaDir.status !== 422 || viaDir.json?.code !== "unsafe_path" || readdirSync(out).length !== 0) F("GR8", `a proposal through a linked folder: ${viaDir.status} ${viaDir.text} (${readdirSync(out).join(",")})`);
  symlinkSync(join(out, "target.md"), join(D, "agents", mine, "memory", "planted.md"));
  const viaFile = await call("POST", `/user/agents/${mine}/approvals/${f.id}/approve`, as("user-one"), {});
  const viaFileForced = await call("POST", `/user/agents/${mine}/approvals/${f.id}/approve`, as("user-one"), { force: true });
  if (viaFile.status !== 409 || viaFileForced.status !== 422 || viaFileForced.json?.code !== "unsafe_path" || existsSync(join(out, "target.md"))) F("GR8", `a proposal onto a linked file: ${viaFile.status} ${viaFileForced.status} ${viaFileForced.text}`);
  const after = new core.ApprovalStore({ paths: core.runtimePathsFromEnv() });
  if (after.get(e.id)?.status !== "pending" || after.get(f.id)?.status !== "pending") F("GR8", "a refused link left a proposal decided");
  const rejected = await call("POST", `/user/agents/${legacy}/approvals/${b.id}/reject`, as("user-one"), { note: "not now" });
  if (rejected.status !== 200 || rejected.json?.action?.status !== "rejected") F("GR8", `rejecting on the owner's other agent: ${rejected.status} ${rejected.text}`);
  if (after.get(c.id)?.status !== "pending" || after.get(d.id)?.status !== "pending") F("GR8", "another owner's or the install's proposal changed");
});

await group("GR9", async () => {
  const file = indexFile();
  if (file.version !== 2) F("GR9", "the index is not version 2 after a write");
  const legacy = file.agents.find((x) => x?.id === "ua-legacy1");
  if (!legacy || legacy.model !== null || legacy.rankedRecall !== true || !file.agents.some((x) => x?.id === "Not-An-Id" && x.kept === true)) F("GR9", `the version 1 entries were not carried forward: ${JSON.stringify(file.agents.slice(0, 3))}`);
  const listed = (await list("user-one")).find((x) => x.id === "ua-legacy1");
  if (!listed || listed.model.follows !== "install-default") F("GR9", "the version 1 agent is not listed after the write");
  if ((await chat("user-one", "mindstone/ua-legacy1", "hello Legacy")).status !== 200) F("GR9", "the version 1 agent does not answer its owner after the write");
});

await group("GR10", async () => {
  const lines = readFileSync(join(D, "admin", "audit.jsonl"), "utf8").split("\n").filter(Boolean).map((l) => JSON.parse(l)).filter((x) => String(x.action).startsWith("user_") || x.ownerKey);
  if (!lines.some((x) => x.action === "user_agent_created") || !lines.some((x) => x.action === "user_agent_updated" && x.fields?.includes("name")) || !lines.some((x) => x.action === "user_agent_removed") || !lines.some((x) => x.action === "refused" && x.reason === "limit_reached")) F("GR10", "the audit misses a create, an update, a removal or a refusal");
  const text = JSON.stringify(lines);
  for (const word of ["Research", "Scout", "Finds things", "Scouts ahead", "Ledger", "APPROVE-KEEP"]) if (text.includes(word)) F("GR10", `the audit holds a name, a purpose or a memory (${word})`);
});
JS
node "${UNIT_DIR}/gateway.mjs"
echo "User agent routes smoke test passed."
