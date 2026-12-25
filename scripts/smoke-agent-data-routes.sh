#!/usr/bin/env bash
set -euo pipefail

# An agent's own data outside the turn (#531, slice 1): the one sink (agentDataStore), the conversation plan and the
# working note on the admin routes (the default store) and on `/user/agents/<ua-id>/…` (the caller's own User agent).
# Non-live: no model is called, and nothing leaves the machine.
#   Who: User one owns ua-a1, User two owns ua-b1, the Admin owns ua-c1; ua-gone1 (User one's) is marked removed. Each
#   store, the default one included, holds a plan and a working note for conversation c1 under its own session key,
#   each with its own mark; ua-a1 also holds one under a key of User two's (c9), which no route may reach.
#   Signed identity (#394): every request that names a user is signed with a test Console key pair this run makes
#   (scripts/lib/sign-identity.mjs), in the request scope. A request with no identity headers is the install caller.
#   D0 the default store as today: the admin plan and working note routes, for the Admin, a User and the install
#      caller, with Users' agents on and off. Each answer is recorded (D0_OUT); with D0_BASE (a file a run against the
#      base commit recorded), every answer and the default store's file list must be the same bytes
#   I  the `/user` data routes take a signed User identity only: the service token with no signature gets 401
#      identity_signature_required, and headers sent unsigned, a signature that doesn't verify and one in the chat scope
#      are refused by the identity check, each before any agent is looked up (no audit line, nothing changed), for a
#      real id and an unknown id alike
#   P  the plan: each owner reads and clears their own agent's plan; the other User and the Admin get the 404 on it,
#      with nothing cleared; a conversation is keyed from the caller, so User two's conversation on User one's agent
#      is never found; the admin route reads and clears the default store only, as today
#   W  the working note: each owner reads their own agent's note; a `sessionKey` query on the owner route is ignored;
#      the other User and the Admin get the 404; the admin route reads the default store only, so a key naming a User
#      agent's conversation answers as an unknown key does
#   X  one answer for an agent the caller can't use: another User's id, the Admin's, an unknown id, a removed one and
#      a malformed one get the same status, body and headers (compared byte for byte, with only Date left out) on every
#      route and method, and each audit line says agent_unavailable
#   T  the agent id in the path: `..`, `%2e%2e`, double-encoded and encoded-slash traversal, a non-ua- id and an
#      over-long id never reach a store
#   OFF with Users' agents off, the data routes are the gateway's plain "not found", for a real id and an unknown one
#   S  the guard (a source scan, run last): every per-agent helper call in agent-data-routes.ts reads `store.paths`;
#      every other call in packages/mindstone-gateway/src is on an exact allowlist; each data route calls the sink
#      first; only the sink builds an AgentDataStore; the sink checks the id's format before its lookup
#   Binds gateway port base+152 (serialize per smoke protocol).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-data-routes.XXXXXX")"
LOG_DIR="${TEMP_RUNTIME}/logs"
UNIT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-data-routes-units.XXXXXX")"
mkdir -p "${LOG_DIR}"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 152))"
BASE="http://127.0.0.1:${GATEWAY_PORT}"
# Without MINDSTONE_SMOKE_PORT_BASE, refuse to start when something already listens on the default gateway port.
if [[ -z "${MINDSTONE_SMOKE_PORT_BASE:-}" ]] && (exec 3<>"/dev/tcp/127.0.0.1/${GATEWAY_PORT}") 2>/dev/null; then
  echo "FAIL: port ${GATEWAY_PORT} is already in use; set MINDSTONE_SMOKE_PORT_BASE to a free range" >&2
  exit 1
fi

cleanup() {
  for pid in ${gateway_pid:-}; do kill "${pid}" >/dev/null 2>&1 || true; wait "${pid}" >/dev/null 2>&1 || true; done
  if [[ "${SMOKE_KEEP:-}" == "1" ]]; then echo "kept: ${TEMP_RUNTIME}" >&2; else rm -rf "${TEMP_RUNTIME}" "${UNIT_DIR}"; fi
}
# The exit status survives the trap: macOS bash 3.2 exits 0 after an unbound-variable error in a script with an EXIT
# trap, so a run that didn't reach its last line is a failure here unless it already exited non-zero.
trap 'status=$?; cleanup; if [[ "${status}" -eq 0 && "${SMOKE_REACHED_END:-}" != "1" ]]; then echo "Agent data routes smoke stopped before its end." >&2; status=1; fi; exit "${status}"' EXIT

fail() { echo "FAIL $1: $2" >&2; exit 1; }

RAND="$(node -e 'console.log(require("node:crypto").randomBytes(12).toString("hex"))')"
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export AD_GATEWAY_TOKEN="agent-data-gateway-${RAND}"
export AD_ADMIN_TOKEN="agent-data-admin-${RAND}"

cd "${PROJECT_ROOT}"
echo "== Agent data routes smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >"${LOG_DIR}/init.log"
DATA="${TEMP_RUNTIME}/mindstone"
CONFIG="${DATA}/config.json"
D0_OUT="${D0_OUT:-${TEMP_RUNTIME}/d0.jsonl}"
export DATA CONFIG UNIT_DIR PROJECT_ROOT BASE D0_OUT

AD_IDENTITY_KEYS="$(node --input-type=module -e 'import { generateIdentityKeys } from "./scripts/lib/sign-identity.mjs"; console.log(JSON.stringify(generateIdentityKeys()));')"
export AD_IDENTITY_KEYS

python3 - <<'PY'
import json, os
p = os.environ["CONFIG"]
c = json.load(open(p))
c["multiUser"] = {"enabled": True}
c.setdefault("gateway", {})["auth"] = {"mode": "token", "tokenEnv": "AD_GATEWAY_TOKEN"}
c["gateway"]["admin"] = {"tokenEnv": "AD_ADMIN_TOKEN"}
c["gateway"]["consoleIdentity"] = {"publicKeys": [json.loads(os.environ["AD_IDENTITY_KEYS"])["publicKey"]]}
json.dump(c, open(p, "w"), indent=2)
PY

# --- Fixtures: three User agents (and one marked removed), a plan and a working note per store ---
cat >"${UNIT_DIR}/fixtures.mjs" <<'JS'
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
const core = await import(process.env.PROJECT_ROOT + "/packages/mindstone-core/dist/index.js");
const gateway = await import(process.env.PROJECT_ROOT + "/packages/mindstone-gateway/dist/index.js");
const D = process.env.DATA;
const config = { multiUser: { enabled: true } };
const owners = { "ua-a1": "user-one", "ua-b1": "user-two", "ua-c1": "admin-one", "ua-gone1": "user-one" };
for (const [id, user] of Object.entries(owners)) {
  const made = core.createUserAgent(D, { ownerKey: core.consoleUserOwnerKey(user), name: `Agent ${id}`, description: "", model: "stub/chat", rankedRecall: true, maxPerOwner: 5, configAgentIds: ["default"], newId: () => id });
  if (!made.ok) { console.error(`FAIL setup: ${id} not made: ${JSON.stringify(made)}`); process.exit(1); }
}
// ua-gone1: a removal that started (marked removed), so its id is taken and it is gone for everyone.
const indexPath = join(D, "agents", "index.json");
const index = JSON.parse(readFileSync(indexPath, "utf8"));
index.agents = index.agents.map((entry) => (entry.id === "ua-gone1" ? { ...entry, removed: true, removedAt: "2026-12-20T00:00:00Z" } : entry));
writeFileSync(indexPath, JSON.stringify(index, null, 2));
const part = core.consoleSessionKeyPart;
// A User agent's conversation, as the turn keys it: user:<user part>:<agent id>:<conversation part>.
const userKey = (user, id, conversation) => `user:${part(user)}:${id}:${part(conversation)}`;
const now = new Date("2026-12-20T00:00:00Z");
const plant = (paths, sessionKey, mark) => {
  core.writeTodoItems({ sessionKey, items: [{ text: `PLAN-MARK-${mark}`, status: "pending" }], now }, paths);
  core.writeWorkingNote({ version: 1, sessionKey, items: [{ id: `wn-${mark}`, class: "fact", text: `NOTE-MARK-${mark}`, source_entry_ids: ["e1"], answer: { class: "fact", importance: 0.5 }, models: { decision: "stub/decider", writer: "stub/decider" }, created: now.toISOString(), expires: "2027-12-20T00:00:00Z" }], pending: [], updatedAt: now.toISOString() }, paths);
};
for (const id of ["ua-a1", "ua-b1", "ua-c1"]) plant(core.pathsForAgent(id, { config }), userKey(owners[id], id, "c1"), id);
// In User one's store, under a key of User two's: no route may ever reach it.
plant(core.pathsForAgent("ua-a1", { config }), userKey("user-two", "ua-a1", "c9"), "ua-a1-foreign");
// The default store: the Admin's conversations and a User's (with an Admin agent), as the Console keys them today.
const defaultPaths = core.defaultAgentPaths();
plant(defaultPaths, gateway.consoleConversationSessionKey("admin-one", "c1"), "default-admin");
plant(defaultPaths, gateway.consoleConversationSessionKey("admin-one", "c-del"), "default-admin-del");
plant(defaultPaths, gateway.consoleConversationSessionKey("non-owner:user-one", "c1"), "default-user-one");
plant(defaultPaths, gateway.consoleConversationSessionKey("non-owner:user-one", "c-del"), "default-user-one-del");
console.log("fixtures ok");
process.exit(0);
JS
node "${UNIT_DIR}/fixtures.mjs" || fail setup "the fixtures were not written"

start_gateway() {
  mkdir -p "${DATA}/gateway"
  local up
  ./scripts/start-gateway.sh >>"${DATA}/gateway/gateway.log" 2>&1 &
  gateway_pid=$!
  for _ in $(seq 1 60); do curl -s "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
  curl -s "${BASE}/health" >/dev/null || fail "$1" "the gateway did not start"
  # A request signature dated within 2 s of the gateway process's start is refused (identity_signature_before_restart).
  up="$(date +%s)"
  while [[ "$(date +%s)" -le "$((up + 3))" ]]; do sleep 0.25; done
}
start_gateway setup

cat >"${UNIT_DIR}/gateway.mjs" <<'JS'
import { createHash } from "node:crypto";
import { appendFileSync, existsSync, lstatSync, readdirSync, readFileSync, writeFileSync } from "node:fs";
import { join, relative } from "node:path";
import { connect } from "node:net";
const { IDENTITY_HEADERS, signedHeaders } = await import(`${process.env.PROJECT_ROOT}/scripts/lib/sign-identity.mjs`);
const { privateKey } = JSON.parse(process.env.AD_IDENTITY_KEYS);
const D = process.env.DATA;
const core = await import(process.env.PROJECT_ROOT + "/packages/mindstone-core/dist/index.js");
const { consoleConversationSessionKey } = await import(process.env.PROJECT_ROOT + "/packages/mindstone-gateway/dist/index.js");
// SMOKE_CONTINUE=1 (a run against the base commit): a failed check ends its group only, and every group is tried.
const CONTINUE = process.env.SMOKE_CONTINUE === "1";
class GroupFail extends Error {}
const F = (group, what) => { console.error(`FAIL ${group}: ${what}`); if (!CONTINUE) process.exit(1); throw new GroupFail(what); };
let failed = 0;
const group = async (name, run) => {
  try { await run(); console.log(`${name} ok`); } catch (error) {
    failed += 1;
    if (!(error instanceof GroupFail)) console.error(`FAIL ${name}: it threw ${error?.stack ?? error}`);
    if (!CONTINUE) process.exit(1);
  }
};
const AUTH = { authorization: `Bearer ${process.env.AD_GATEWAY_TOKEN}` };
const ADMIN_TOKEN = { "x-mindstone-admin-token": process.env.AD_ADMIN_TOKEN };
const as = (user, role = "user") => ({ ...ADMIN_TOKEN, "x-mindstone-user-role": role, "x-mindstone-user-id": user });
const ONE = as("user-one");
const TWO = as("user-two");
const ADMIN = as("admin-one", "admin");
const identityOf = (headers) => Object.fromEntries(Object.entries(headers).filter(([name]) => IDENTITY_HEADERS.includes(name.toLowerCase())));
/** The headers as sent: signed in the request scope when they name a user, as the Console signs them. */
const signFor = (method, target, headers) => (Object.keys(identityOf(headers)).length === 0 ? headers : { ...headers, ...signedHeaders({ privateKey, headers: identityOf(headers), scope: "request", method, target, body: null }) });
/**
 * One request over a raw socket (connection: close), so the answer's bytes are read as sent: the status line and every
 * header in order, and the body. `sign: false` sends the headers unsigned; `signature` sends that header as it is.
 */
const raw = (method, target, headers = {}, options = {}) => new Promise((resolve, reject) => {
  const url = new URL(process.env.BASE);
  const sent = options.sign === false ? headers : signFor(method, target, headers);
  const all = { host: url.host, connection: "close", ...AUTH, ...sent, ...(options.signature ? { "x-mindstone-identity-signature": options.signature } : {}) };
  const head = `${method} ${target} HTTP/1.1\r\n${Object.entries(all).map(([k, v]) => `${k}: ${v}`).join("\r\n")}\r\n\r\n`;
  const socket = connect(Number(url.port), url.hostname, () => socket.write(head));
  const chunks = [];
  socket.on("data", (c) => chunks.push(c));
  socket.on("error", reject);
  socket.on("close", () => {
    const text = Buffer.concat(chunks).toString("utf8");
    const split = text.indexOf("\r\n\r\n");
    const headText = text.slice(0, split);
    let body = text.slice(split + 4);
    if (/\r\ntransfer-encoding:\s*chunked/i.test(headText)) {
      let out = "";
      for (let rest = body; ; ) { const nl = rest.indexOf("\r\n"); const size = parseInt(rest.slice(0, nl), 16); if (!size) break; out += rest.slice(nl + 2, nl + 2 + size); rest = rest.slice(nl + 2 + size + 2); }
      body = out;
    }
    let json; try { json = JSON.parse(body); } catch {}
    // Headers that must differ between two answers, and only these, are left out of a comparison: Date.
    const compared = headText.split("\r\n").filter((line) => !/^date:/i.test(line)).join("\r\n");
    resolve({ status: Number(headText.split(" ")[1]), text: body, json, head: headText, compared });
  });
});
const editConfig = (change) => { const c = JSON.parse(readFileSync(process.env.CONFIG, "utf8")); change(c); writeFileSync(process.env.CONFIG, JSON.stringify(c, null, 2)); };
const walk = (dir, out = []) => { if (!existsSync(dir)) return out; for (const name of readdirSync(dir)) { const p = join(dir, name); const s = lstatSync(p, { throwIfNoEntry: false }); if (!s) continue; if (s.isDirectory()) walk(p, out); else out.push(p); } return out; };
/** Every file of the stores (todos, working notes) with its hash. */
const snapshot = (dirs) => JSON.stringify(Object.fromEntries(dirs.flatMap((dir) => walk(dir)).sort().map((f) => [relative(D, f), createHash("sha256").update(readFileSync(f)).digest("hex")])));
const STORE_DIRS = ["todos", "working-notes", "agents/ua-a1/todos", "agents/ua-a1/working-notes", "agents/ua-b1/todos", "agents/ua-b1/working-notes", "agents/ua-c1/todos", "agents/ua-c1/working-notes"].map((d) => join(D, d));
const DEFAULT_DIRS = ["todos", "working-notes"].map((d) => join(D, d));
const auditLines = () => (existsSync(join(D, "admin", "audit.jsonl")) ? readFileSync(join(D, "admin", "audit.jsonl"), "utf8").split("\n").filter(Boolean).map((l) => JSON.parse(l)) : []);
const UNAVAILABLE = JSON.stringify({ ok: false, error: "there is no agent with that id that this request can use", code: "agent_unavailable" });
const part = core.consoleSessionKeyPart;
const userKey = (user, id, conversation) => `user:${part(user)}:${id}:${part(conversation)}`;
const plan = (id, conversation) => `/user/agents/${id}/conversations/${conversation}/plan`;
const note = (id, conversation) => `/user/agents/${id}/conversations/${conversation}/working-note`;
const items = (r) => JSON.stringify(r.json?.items ?? []);
const unavailable = (r) => r.status === 404 && JSON.stringify(r.json) === UNAVAILABLE;
// Whether a request reached an agent's plan: a plan, or the answer that only comes once the owner check passed (P).
const reachedPlan = (r) => r.status === 200 || r.text.includes("MARK") || r.json?.error === "no plan for that conversation" || r.json?.cleared === true;
// Whether a request reached an agent's working note: any 200 (a note, or one that doesn't exist yet) (W).
const reachedNote = (r) => r.status === 200 || r.text.includes("MARK");

// --- D0: the admin routes, recorded for the base-vs-new comparison, and their own answers checked ---
await group("D0", async () => {
  const before = snapshot(DEFAULT_DIRS);
  const rows = [];
  const record = async (label, method, target, headers) => {
    const r = await raw(method, target, headers);
    rows.push({ label, status: r.status, body: r.text });
    return r;
  };
  for (const multiUser of [true, false]) {
    editConfig((c) => { c.multiUser.enabled = multiUser; });
    const on = multiUser ? "on" : "off";
    const adminPlan = await record(`${on} admin plan`, "GET", "/admin/conversations/c1/plan", ADMIN);
    if (adminPlan.status !== 200 || !items(adminPlan).includes("PLAN-MARK-default-admin")) F("D0", `the Admin's own plan on the admin route (${on}): ${adminPlan.status} ${JSON.stringify(adminPlan.json) ?? adminPlan.text}`);
    const userPlan = await record(`${on} user plan`, "GET", "/admin/conversations/c1/plan", ONE);
    if (userPlan.status !== 200 || !items(userPlan).includes("PLAN-MARK-default-user-one")) F("D0", `a User's plan in the default store on the admin route (${on}): ${userPlan.status} ${JSON.stringify(userPlan.json) ?? userPlan.text}`);
    await record(`${on} admin plan unknown`, "GET", "/admin/conversations/c-none/plan", ADMIN);
    await record(`${on} admin plan no user`, "GET", "/admin/conversations/c1/plan", ADMIN_TOKEN);
    await record(`${on} admin plan put`, "PUT", "/admin/conversations/c1/plan", ADMIN);
    await record(`${on} admin note`, "GET", `/admin/memory/working-note?sessionKey=${encodeURIComponent(consoleConversationSessionKey("admin-one", "c1"))}`, ADMIN);
    await record(`${on} admin note unknown`, "GET", "/admin/memory/working-note?sessionKey=agent%3Adefault%3Aconsole%3Anone", ADMIN);
    await record(`${on} admin note bad key`, "GET", "/admin/memory/working-note", ADMIN);
    await record(`${on} user on admin note`, "GET", "/admin/memory/working-note?sessionKey=x", ONE);
  }
  editConfig((c) => { c.multiUser.enabled = true; });
  // Clearing on the admin route: the default store only, as today.
  for (const [label, headers, mark] of [["admin", ADMIN, "default-admin-del"], ["user", ONE, "default-user-one-del"]]) {
    const cleared = await record(`clear ${label}`, "DELETE", "/admin/conversations/c-del/plan", headers);
    const again = await record(`clear ${label} again`, "DELETE", "/admin/conversations/c-del/plan", headers);
    if (cleared.status !== 200 || again.status !== 404) F("D0", `clearing the ${label}'s plan (${mark}) on the admin route: ${cleared.status} then ${again.status}`);
  }
  const after = snapshot(DEFAULT_DIRS);
  rows.push({ label: "default store files after", files: Object.keys(JSON.parse(after)) });
  if (before === after) F("D0", "control: the admin clears changed nothing in the default store");
  writeFileSync(process.env.D0_OUT, rows.map((row) => JSON.stringify(row)).join("\n") + "\n");
  if (process.env.D0_BASE) {
    const base = readFileSync(process.env.D0_BASE, "utf8").split("\n").filter(Boolean);
    const mine = readFileSync(process.env.D0_OUT, "utf8").split("\n").filter(Boolean);
    if (base.length !== mine.length) F("D0", `the base run recorded ${base.length} answers, this one ${mine.length}`);
    base.forEach((line, i) => { if (line !== mine[i]) F("D0", `answer ${i + 1} differs from the base: base ${line} new ${mine[i]}`); });
    console.log(`D0 base-vs-new: ${mine.length} answers, every one the same bytes`);
  }
});

// --- I: a signed User identity on the /user data routes ---
await group("I", async () => {
  const before = snapshot(STORE_DIRS);
  const audits = auditLines().length;
  for (const [method, target] of [["GET", plan("ua-a1", "c1")], ["DELETE", plan("ua-a1", "c1")], ["GET", note("ua-a1", "c1")], ["GET", plan("ua-nope1", "c1")]]) {
    const bare = await raw(method, target, ADMIN_TOKEN);
    if (bare.status !== 401 || bare.json?.code !== "identity_signature_required") F("I", `the service token with no signature, ${method} ${target}: ${bare.status} ${JSON.stringify(bare.json) ?? bare.text}`);
    const unsigned = await raw(method, target, ONE, { sign: false });
    if (unsigned.status !== 401 || unsigned.json?.code !== "identity_signature_required") F("I", `headers sent unsigned, ${method} ${target}: ${unsigned.status} ${JSON.stringify(unsigned.json) ?? unsigned.text}`);
    const signed = signFor(method, target, ONE);
    const sig = signed["x-mindstone-identity-signature"];
    const tampered = await raw(method, target, { ...ONE, "x-mindstone-user-id": "user-two" }, { sign: false, signature: sig });
    if (tampered.status !== 401 || tampered.json?.code !== "identity_signature_invalid") F("I", `a signature that doesn't verify, ${method} ${target}: ${tampered.status} ${JSON.stringify(tampered.json) ?? tampered.text}`);
    const chatScope = signedHeaders({ privateKey, headers: identityOf(ONE), scope: "chat", model: "mindstone/ua-a1" })["x-mindstone-identity-signature"];
    const chat = await raw(method, target, ONE, { sign: false, signature: chatScope });
    if (chat.status !== 403 || chat.json?.code !== "identity_signature_scope") F("I", `a chat-scope signature, ${method} ${target}: ${chat.status} ${JSON.stringify(chat.json) ?? chat.text}`);
  }
  if (snapshot(STORE_DIRS) !== before) F("I", "a refused request changed a store");
  if (auditLines().length !== audits) F("I", "a refused request reached an agent lookup (an audit line was written)");
});

// --- P: the plan ---
await group("P", async () => {
  for (const [who, headers, id] of [["User one", ONE, "ua-a1"], ["User two", TWO, "ua-b1"], ["the Admin", ADMIN, "ua-c1"]]) {
    const own = await raw("GET", plan(id, "c1"), headers);
    if (own.status !== 200 || items(own) !== JSON.stringify([{ text: `PLAN-MARK-${id}`, status: "pending" }])) F("P", `${who} reading their own agent's plan: ${own.status} ${JSON.stringify(own.json) ?? own.text}`);
  }
  for (const [who, headers, id] of [["User two", TWO, "ua-a1"], ["the Admin", ADMIN, "ua-a1"], ["User one", ONE, "ua-b1"], ["User one", ONE, "ua-c1"]]) {
    for (const conversation of ["c1", "c9"]) {
      const other = await raw("GET", plan(id, conversation), headers);
      if (reachedPlan(other)) F("P", `${who} reading ${id}'s plan (${conversation}) reached it: ${other.status} ${JSON.stringify(other.json) ?? other.text}`);
    }
  }
  // A conversation is the caller's own: User one naming User two's conversation id on their agent finds no plan.
  const foreign = await raw("GET", plan("ua-a1", "c9"), ONE);
  if (foreign.status !== 404 || foreign.text.includes("MARK")) F("P", `User one reached the plan under User two's key in their store: ${foreign.status} ${JSON.stringify(foreign.json) ?? foreign.text}`);
  // Clearing: never for someone else's agent; the owner's clears only their own.
  const before = snapshot(STORE_DIRS);
  for (const [headers, id] of [[TWO, "ua-a1"], [ADMIN, "ua-a1"], [ONE, "ua-b1"]]) {
    for (const conversation of ["c1", "c9"]) {
      const r = await raw("DELETE", plan(id, conversation), headers);
      if (reachedPlan(r)) F("P", `clearing ${id}'s plan (${conversation}) as someone else reached it: ${r.status} ${JSON.stringify(r.json) ?? r.text}`);
    }
  }
  if (snapshot(STORE_DIRS) !== before) F("P", "a clear of someone else's agent's plan changed a store");
  const cleared = await raw("DELETE", plan("ua-a1", "c1"), ONE);
  if (cleared.status !== 200 || JSON.stringify(cleared.json) !== JSON.stringify({ ok: true, cleared: true })) F("P", `User one clearing their own agent's plan: ${cleared.status} ${JSON.stringify(cleared.json) ?? cleared.text}`);
  const left = JSON.parse(snapshot(STORE_DIRS));
  const changed = Object.keys(JSON.parse(before)).filter((file) => JSON.parse(before)[file] !== left[file]);
  const expected = relative(D, core.todoFile(userKey("user-one", "ua-a1", "c1"), core.pathsForAgent("ua-a1", { config: { multiUser: { enabled: true } } })));
  if (changed.length !== 1 || changed[0] !== expected) F("P", `clearing User one's plan changed ${JSON.stringify(changed)}, not only ${expected}`);
  const gone = await raw("GET", plan("ua-a1", "c1"), ONE);
  const again = await raw("DELETE", plan("ua-a1", "c1"), ONE);
  if (gone.status !== 404 || again.status !== 404 || gone.text !== again.text || unavailable(gone)) F("P", `a cleared plan: ${gone.status} ${JSON.stringify(gone.json) ?? gone.text} / ${again.status} ${JSON.stringify(again.json) ?? again.text}`);
  const method = await raw("PUT", plan("ua-a1", "c1"), ONE);
  if (method.status !== 405) F("P", `PUT on the owner's plan route: ${method.status}`);
  const badConversation = await raw("GET", plan("ua-a1", "%0A"), ONE);
  if (badConversation.status !== 400) F("P", `a conversation id with a line break: ${badConversation.status}`);
  // The admin route never shows a User agent's plan, whoever asks.
  for (const headers of [ADMIN, ONE]) {
    const r = await raw("GET", "/admin/conversations/c1/plan", headers);
    if (r.text.includes("PLAN-MARK-ua-")) F("P", `the admin plan route showed a User agent's plan: ${r.text}`);
  }
});

// --- W: the working note ---
await group("W", async () => {
  for (const [who, headers, id] of [["User one", ONE, "ua-a1"], ["User two", TWO, "ua-b1"], ["the Admin", ADMIN, "ua-c1"]]) {
    const own = await raw("GET", note(id, "c1"), headers);
    if (own.status !== 200 || own.json?.exists !== true || own.json.items?.map((item) => item.text).join() !== `NOTE-MARK-${id}`) F("W", `${who} reading their own agent's working note: ${own.status} ${JSON.stringify(own.json) ?? own.text}`);
  }
  // A session key in the request is never used on the owner route: User one asking c1 with User two's key gets c1.
  const keyed = await raw("GET", `${note("ua-a1", "c1")}?sessionKey=${encodeURIComponent(userKey("user-two", "ua-a1", "c9"))}`, ONE);
  if (keyed.status !== 200 || keyed.json?.items?.map((item) => item.text).join() !== "NOTE-MARK-ua-a1") F("W", `a sessionKey query on the owner route was used: ${keyed.status} ${JSON.stringify(keyed.json) ?? keyed.text}`);
  const foreign = await raw("GET", note("ua-a1", "c9"), ONE);
  if (foreign.status !== 200 || foreign.json?.exists !== false || foreign.text.includes("MARK")) F("W", `User one reached the note under User two's key in their store: ${foreign.status} ${JSON.stringify(foreign.json) ?? foreign.text}`);
  for (const [who, headers, id] of [["User two", TWO, "ua-a1"], ["the Admin", ADMIN, "ua-a1"], ["User one", ONE, "ua-b1"], ["User one", ONE, "ua-c1"]]) {
    for (const conversation of ["c1", "c9"]) {
      const other = await raw("GET", note(id, conversation), headers);
      if (reachedNote(other)) F("W", `${who} reading ${id}'s working note (${conversation}) reached it: ${other.status} ${JSON.stringify(other.json) ?? other.text}`);
    }
  }
  const method = await raw("DELETE", note("ua-a1", "c1"), ONE);
  if (method.status !== 405) F("W", `DELETE on the owner's working note route: ${method.status}`);
  // The admin route reads the default store only: a key naming User one's conversation answers as an unknown key does.
  const named = await raw("GET", `/admin/memory/working-note?sessionKey=${encodeURIComponent(userKey("user-one", "ua-a1", "c1"))}`, ADMIN);
  const unknown = await raw("GET", `/admin/memory/working-note?sessionKey=${encodeURIComponent(userKey("user-one", "ua-zz9", "c1"))}`, ADMIN);
  const without = (r) => JSON.stringify({ ...r.json, sessionKey: undefined });
  if (named.status !== 200 || named.json?.exists !== false || named.text.includes("MARK") || without(named) !== without(unknown)) F("W", `the admin route reached a User agent's note: ${named.status} ${JSON.stringify(named.json) ?? named.text}`);
});

// --- X: one answer for every agent the caller can't use ---
await group("X", async () => {
  const before = snapshot(STORE_DIRS);
  const ids = ["ua-b1", "ua-c1", "ua-nope1", "ua-gone1", "UA-B1", "ua_b1", "ua-b1x", "default"];
  for (const [method, make] of [["GET", (id) => plan(id, "c1")], ["DELETE", (id) => plan(id, "c1")], ["GET", (id) => note(id, "c1")], ["PUT", (id) => plan(id, "c1")], ["POST", (id) => note(id, "c1")]]) {
    const audits = auditLines().length;
    const answers = [];
    for (const id of ids) answers.push({ id, r: await raw(method, make(id), ONE) });
    const first = answers[0].r;
    if (!unavailable(first)) F("X", `${method} on another User's agent: ${first.status} ${JSON.stringify(first.json) ?? first.text}`);
    for (const { id, r } of answers) {
      if (r.status !== first.status || r.text !== first.text) F("X", `${method} ${make(id)} answered ${r.status} ${JSON.stringify(r.json) ?? r.text}, another User's agent ${first.status} ${JSON.stringify(first.json) ?? first.text}`);
      if (r.compared !== first.compared) F("X", `${method} ${make(id)}: the headers differ from another User's agent's (Date left out):\n${r.compared}\n---\n${first.compared}`);
    }
    const lines = auditLines().slice(audits);
    if (lines.length !== ids.length || lines.some((line) => line.action !== "refused" || line.reason !== "agent_unavailable" || line.status !== 404)) F("X", `${method}: the audit lines for the refusals: ${JSON.stringify(lines)}`);
  }
  // Another User's real id and an id that doesn't exist, as the Admin and as User two too.
  for (const [headers, real] of [[ADMIN, "ua-a1"], [TWO, "ua-a1"]]) {
    const a = await raw("GET", plan(real, "c1"), headers);
    const b = await raw("GET", plan("ua-zzzzzzzzzzzz", "c1"), headers);
    if (a.status !== b.status || a.text !== b.text || a.compared !== b.compared) F("X", `a real agent and an unknown one answered differently:\n${a.compared}\n${a.text}\n---\n${b.compared}\n${b.text}`);
  }
  if (snapshot(STORE_DIRS) !== before) F("X", "a refused request changed a store");
});

// --- T: the agent id segment ---
await group("T", async () => {
  const before = snapshot(STORE_DIRS);
  const plain = await raw("GET", "/user/no-such-route", ONE);
  // `..` and `%2e%2e` are taken out by the URL parser before any route, so the path names no agent route at all.
  for (const target of ["/user/agents/../conversations/c1/plan", "/user/agents/%2e%2e/conversations/c1/plan", "/user/agents/%2E%2E/conversations/c1/plan"]) {
    const r = await raw("GET", target, ONE);
    if (r.status !== 404 || r.text !== plain.text) F("T", `${target}: ${r.status} ${JSON.stringify(r.json) ?? r.text}`);
  }
  // Landing on another agent through `..` is still that agent's owner check.
  for (const target of ["/user/agents/ua-a1/../ua-b1/conversations/c1/plan", "/user/agents/ua-a1/%2e%2e/ua-b1/conversations/c1/plan"]) {
    const r = await raw("GET", target, ONE);
    if (!unavailable(r)) F("T", `${target} reached another User's agent: ${r.status} ${JSON.stringify(r.json) ?? r.text}`);
  }
  for (const id of ["%252e%252e", "ua-a1%2F..%2Fua-b1", "ua-a1%2f..%2fua-b1", "..%2Fua-a1", "%2e%2e%2fua-a1", "default", "ua-" + "a".repeat(62), "ua-" + "a".repeat(200), "ua-a1%00", "%75a-a1"]) {
    const r = await raw("GET", plan(id, "c1"), ONE);
    if (!unavailable(r)) F("T", `the agent id ${id}: ${r.status} ${JSON.stringify(r.json) ?? r.text}`);
  }
  if (snapshot(STORE_DIRS) !== before) F("T", "a traversal request changed a store");
});

// --- OFF: with Users' agents off, the routes don't exist ---
await group("OFF", async () => {
  editConfig((c) => { c.multiUser.enabled = false; });
  try {
    const plain = await raw("GET", "/user/agents", ONE);
    if (plain.status !== 404) F("OFF", `control: /user/agents with Users' agents off: ${plain.status}`);
    for (const [method, target] of [["GET", plan("ua-a1", "c1")], ["DELETE", plan("ua-a1", "c1")], ["GET", note("ua-a1", "c1")], ["GET", plan("ua-nope1", "c1")]]) {
      const r = await raw(method, target, ONE);
      if (r.status !== 404 || r.text !== plain.text || r.compared !== plain.compared) F("OFF", `${method} ${target} with Users' agents off: ${r.status} ${JSON.stringify(r.json) ?? r.text}`);
    }
  } finally {
    editConfig((c) => { c.multiUser.enabled = true; });
  }
});

if (failed) { console.error(`${failed} group(s) failed`); process.exit(1); }
JS
# SMOKE_CONTINUE=1: the guard below still runs after a failed group, so a run against the base commit names every one.
groups_failed=0
if [[ "${SMOKE_CONTINUE:-}" == "1" ]]; then node "${UNIT_DIR}/gateway.mjs" || groups_failed=1; else node "${UNIT_DIR}/gateway.mjs"; fi

# --- S: the guard, a source scan (last, so each behavior mutant is named by its own check first) ---
cat >"${UNIT_DIR}/guard.mjs" <<'JS'
import { existsSync, readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { createRequire } from "node:module";
const root = process.env.PROJECT_ROOT;
const ts = createRequire(join(root, "package.json"))("typescript");
const dir = join(root, "packages/mindstone-gateway/src");
const F = (what) => { console.error(`FAIL S: ${what}`); process.exit(1); };
// The helpers that read or write an agent's own data, and defaultAgentPaths (the default store's paths).
const HELPERS = ["listLearnedMemories", "undoLearnedMemory", "restoreLearnedMemory", "unindexMemoryFiles", "resolveWeightableMemories", "readExperientialFields", "recentWeightChanges", "readLastRecalled", "setMemoryWeightSettings", "peekWorkingNote", "readWorkingNote", "todoForConsole", "clearTodo", "readStoredFile", "removeStoredFile", "locateKbTarget", "storeKbTargetDocument", "readConversationSidecar", "readSidecarByConversation", "rotateConnectorSession", "lookupContentLevel", "readTranscriptEntries", "listTranscriptSessions", "defaultAgentPaths"];
// Every call of a helper outside agent-data-routes.ts: file, function, helper, how many. One more anywhere fails.
// Each line says why that call may resolve its own store. Later slices of #531 move the admin routes' lines into the sink.
const ALLOWED = `
classification-gate.ts classifyBrief lookupContentLevel 1 | briefs: read no stored level for an owner of a User agent (#552); per store with the briefs slice
classification-gate.ts classifyBrief readConversationSidecar 1 | the same
classification-gate.ts classifyBrief readTranscriptEntries 1 | the same
classification-gate.ts resetClassificationSession readSidecarByConversation 1 | the reset: connector conversations, default store only (Q6)
classification-gate.ts resetClassificationSession rotateConnectorSession 1 | the same
experiential-weighting.ts #weigh resolveWeightableMemories 1 | the turn's background weighing, in the turn's own store
experiential-weighting.ts countMemoryRead resolveWeightableMemories 1 | the turn's memory reads, in the turn's own store
experiential-weighting.ts execute resolveWeightableMemories 1 | the turn's memory_feedback tool, in the turn's own store
index.ts addKbDocument storeKbTargetDocument 1 | the admin Documents upload, default store (the files and Documents slice)
index.ts appendAutoCompactTranscriptEvent defaultAgentPaths 1 | the turn path's fallback when no store was passed (#504)
index.ts appendEvent defaultAgentPaths 3 | the same
index.ts executeGatewayRpc defaultAgentPaths 1 | RPC chat.sessions: the install caller, default store (X2)
index.ts executeGatewayRpc listTranscriptSessions 1 | the same
index.ts executeGatewayRpc readTranscriptEntries 1 | RPC chat.history: the install caller, through turnAgentStore (X3)
index.ts handleAdminRequest defaultAgentPaths 5 | admin learned undo, files out, approvals note, KB: default store (the memory and files slices)
index.ts handleAdminRequest listLearnedMemories 1 | admin learned list, default store (the memory slice)
index.ts handleAdminRequest readExperientialFields 1 | admin weights, default store (the memory slice)
index.ts handleAdminRequest readLastRecalled 2 | admin learned list and weights, default store (the memory slice)
index.ts handleAdminRequest readStoredFile 1 | admin files out, default store (the files slice)
index.ts handleAdminRequest recentWeightChanges 2 | admin learned list and weights, default store (the memory slice)
index.ts handleAdminRequest resolveWeightableMemories 2 | admin weights read and write, default store (the memory slice)
index.ts handleAdminRequest restoreLearnedMemory 1 | admin learned undo's put-back, default store (the memory slice)
index.ts handleAdminRequest setMemoryWeightSettings 1 | admin weight settings, default store (the memory slice)
index.ts handleAdminRequest undoLearnedMemory 1 | admin learned undo, default store (the memory slice)
index.ts handleAdminRequest unindexMemoryFiles 1 | the same
index.ts handleRequest defaultAgentPaths 1 | REST chat.sessions: the install caller, default store (X1)
index.ts handleRequest listTranscriptSessions 1 | the same
index.ts handleRequest readTranscriptEntries 2 | REST chat history: the install caller, through turnAgentStore (X3)
index.ts indexWritten defaultAgentPaths 1 | the turn path's fallback when no store was passed (#504)
index.ts level readConversationSidecar 1 | the turn's classification, in the turn's own store
index.ts locateKbTarget defaultAgentPaths 1 | the admin Documents target, default store (the files and Documents slice)
index.ts maybeRecordPromptWindowEvent readTranscriptEntries 1 | the turn, in the turn's own store
index.ts onDecision defaultAgentPaths 1 | the admin approvals note, default store (X4)
index.ts pendingIdentityFormation readTranscriptEntries 1 | the turn, in the turn's own store
index.ts piSessionRunnerOptions defaultAgentPaths 1 | the turn path's fallback when no store was passed (#504)
index.ts queueSharedDocumentsIndexAtStart locateKbTarget 1 | the start-up Documents index, default store (background job)
index.ts readEntries defaultAgentPaths 1 | the turn path's fallback when no store was passed (#504)
index.ts readEntries readTranscriptEntries 1 | the turn, in the turn's own store
index.ts removeKbDocumentBySegment locateKbTarget 1 | the admin Documents removal, default store (the files and Documents slice)
index.ts resolveProvider defaultAgentPaths 1 | the turn path's fallback when no store was passed (#504)
index.ts runConfiguredRouteUncounted readTranscriptEntries 1 | the turn, in the turn's own store
index.ts runConfiguredRouteUncounted readWorkingNote 3 | the turn's working note, in the turn's own store
index.ts runKbReindex locateKbTarget 1 | the Documents reindex job, default store (background job)
index.ts sandboxShareFile removeStoredFile 1 | the turn's share_file, in the turn's own store
index.ts sendKbDocumentList locateKbTarget 1 | the admin Documents list, default store (the files and Documents slice)
index.ts storeFile removeStoredFile 1 | the turn's MCP file store, in the turn's own store
index.ts storeKbTargetDocument defaultAgentPaths 1 | the admin Documents upload, default store (the files and Documents slice)
index.ts storeKbTargetDocument locateKbTarget 1 | the same
index.ts workingNotePromptFor readWorkingNote 1 | the turn's prompt, in the turn's own store
web-tools.ts liveLevel readConversationSidecar 1 | the turn's web tools, in the turn's own store
working-note.ts #dropUnsendable readWorkingNote 1 | the working note's background maintainer, in the turn's own store
working-note.ts #update readWorkingNote 3 | the same
`.trim().split("\n").map((line) => { const [key, reason] = line.split(" | "); if (!reason) F(`an allowlist line has no reason: ${line}`); const words = key.trim().split(" "); return { key: words.slice(0, 3).join(" "), count: Number(words[3]) }; });
const allowed = new Map(ALLOWED.map((row) => [row.key, row.count]));
const files = readdirSync(dir).filter((n) => n.endsWith(".ts") && !n.endsWith(".test.ts") && !n.endsWith(".d.ts")).sort();
const parsed = new Map(files.map((name) => [name, ts.createSourceFile(name, readFileSync(join(dir, name), "utf8"), ts.ScriptTarget.Latest, true)]));
const fnName = (sf, node) => {
  for (let n = node.parent; n; n = n.parent) {
    if ((ts.isFunctionDeclaration(n) || ts.isMethodDeclaration(n)) && n.name) return n.name.getText(sf);
    if ((ts.isArrowFunction(n) || ts.isFunctionExpression(n)) && n.parent && (ts.isVariableDeclaration(n.parent) || ts.isPropertyAssignment(n.parent))) return n.parent.name.getText(sf);
  }
  return "(top level)";
};
const calleeOf = (call) => (ts.isIdentifier(call.expression) ? call.expression.text : ts.isPropertyAccessExpression(call.expression) ? call.expression.name.text : undefined);
const each = (sf, test, out = []) => { const visit = (node) => { if (test(node)) out.push(node); ts.forEachChild(node, visit); }; visit(sf); return out; };

// 1. In agent-data-routes.ts, every helper call reads the sink's store, and nothing there resolves a store.
const routes = parsed.get("agent-data-routes.ts");
if (!routes) F("agent-data-routes.ts is missing");
const STORE_ARG = new Set(["store.paths", "agentDataDir(store.paths)", "{ paths: store.paths }"]);
let routeCalls = 0;
for (const call of each(routes, (n) => ts.isCallExpression(n))) {
  const name = calleeOf(call);
  if (["tryPathsForAgent", "pathsForAgent", "turnAgentStore", "agentDataStore", "agentStore", "runtimePathsFromEnv", "defaultAgentPaths", "agentPathsOf"].includes(name)) F(`agent-data-routes.ts resolves a store itself (${name}, line ${routes.getLineAndCharacterOfPosition(call.getStart()).line + 1})`);
  if (!HELPERS.includes(name)) continue;
  routeCalls += 1;
  if (!call.arguments.some((arg) => STORE_ARG.has(arg.getText(routes)))) F(`agent-data-routes.ts calls ${name} without the sink's store (line ${routes.getLineAndCharacterOfPosition(call.getStart()).line + 1}: ${call.getText(routes).slice(0, 120)})`);
}
if (routeCalls === 0) F("control: no helper call found in agent-data-routes.ts");

// 2. Everywhere else, the exact allowlist.
const seen = new Map();
for (const [name, sf] of parsed) {
  if (name === "agent-data-routes.ts") continue;
  for (const call of each(sf, (n) => ts.isCallExpression(n))) {
    const callee = calleeOf(call);
    if (!HELPERS.includes(callee)) continue;
    const key = `${name} ${fnName(sf, call)} ${callee}`;
    seen.set(key, (seen.get(key) ?? 0) + 1);
  }
}
for (const [key, count] of seen) if (allowed.get(key) !== count) F(`${key}: ${count} call(s), the allowlist has ${allowed.get(key) ?? 0} (a route reading an agent's data must take its store from agentDataStore)`);
for (const [key, count] of allowed) if (seen.get(key) !== count) F(`${key}: the allowlist has ${count}, the source ${seen.get(key) ?? 0} (update the allowlist with its reason)`);

// 3. Each data route calls the sink first.
const index = parsed.get("index.ts");
const userApi = parsed.get("user-api.ts");
const ifWith = (sf, text) => each(sf, (n) => ts.isIfStatement(n) && n.expression.getText(sf) === text);
const firstCall = (sf, statement) => each(statement, (n) => ts.isCallExpression(n)).map((c) => c.expression.getText(sf))[0];
const dataBlock = ifWith(userApi, "dataRoute");
if (dataBlock.length !== 1 || !ts.isBlock(dataBlock[0].thenStatement)) F("user-api.ts: the agent data routes' block (if (dataRoute) { ... }) isn't there once");
if (firstCall(userApi, dataBlock[0].thenStatement.statements[0]) !== "deps.agentDataStore") F(`user-api.ts: the agent data routes' first call is ${firstCall(userApi, dataBlock[0].thenStatement.statements[0])}, not the sink`);
const planBlock = ifWith(index, "planPath");
if (planBlock.length !== 1) F("index.ts: the admin plan route isn't there once");
const planStatements = planBlock[0].thenStatement.statements;
if (firstCall(index, planStatements[0]) !== "decideAdminAccess" || planStatements[1].getText(index).split("\n")[0] !== "if (!planGate.allowed) {" || firstCall(index, planStatements[2]) !== "agentDataStore") F(`index.ts: the admin plan route's first statements call ${planStatements.slice(0, 3).map((st) => firstCall(index, st)).join(", ")}: the admin gate, then the sink`);
const noteBlock = each(index, (n) => ts.isIfStatement(n) && n.expression.getText(index).includes(`"/admin/memory/working-note"`));
if (noteBlock.length !== 1 || firstCall(index, noteBlock[0].thenStatement.statements[0]) !== "agentDataStore") F("index.ts: the admin working note route doesn't call the sink first");

// 4. Only the sink builds an AgentDataStore: one cast to it, in agentDataStore.
const casts = [];
for (const [name, sf] of parsed) for (const node of each(sf, (n) => ts.isAsExpression(n) && n.type.getText(sf) === "AgentDataStore")) casts.push(`${name} ${fnName(sf, node)}`);
if (casts.length !== 1 || casts[0] !== "index.ts agentDataStore") F(`an AgentDataStore is built outside the sink: ${JSON.stringify(casts)}`);

// 5. The sink checks the id's format before any lookup.
const sink = each(index, (n) => ts.isFunctionDeclaration(n) && n.name?.text === "agentDataStore");
if (sink.length !== 1) F("index.ts: agentDataStore isn't there once");
const statements = sink[0].body.statements.map((s) => s.getText(index));
const format = statements.findIndex((s) => s.includes("ROUTE_USER_AGENT_ID.test(input.agentId)") && s.includes(`input.surface === "owner"`) && s.includes("return { ok: false }"));
const lookup = statements.findIndex((s) => s.includes("turnAgentStore("));
if (format < 0 || lookup < 0 || format > lookup) F("agentDataStore doesn't check the owner surface's id format before its lookup");
console.log(`S ok (${routeCalls} sink-store calls in agent-data-routes.ts; ${allowed.size} allowlisted call sites elsewhere)`);
JS
node "${UNIT_DIR}/guard.mjs"
[[ "${groups_failed}" -eq 0 ]] || fail groups "a group above failed"

SMOKE_REACHED_END=1
echo "Agent data routes smoke test passed."
