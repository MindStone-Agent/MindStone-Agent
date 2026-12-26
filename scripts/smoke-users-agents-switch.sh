#!/usr/bin/env bash
set -euo pipefail

# The switch for Users' agents (#555, slice A): PUT /admin/users-agents, `mindstone config --section multiUser`, and the
# gateway's boot id. Non-live: a local model stub, no model is ever called outside this machine.
#   R0 the switch reads off on a fresh install: GET /admin/users-agents, /user/agents a 404, a bootId on status
#   RM a mock install: its listed mindstone/mock is answered; mindstone/Mock is refused with no side effects; so are
#      mindstone/title and mindstone/summary on /v1/responses (service token and Admin), while on chat completions they
#      are answered and an exact listed model on /v1/responses is answered
#   R3m off (Rule A): from the service token and an Admin, an id that isn't exactly in the caller's model list (another
#      case, full-width, an invisible U+034F, a Cyrillic lookalike, junk, a misspelled default) is refused on chat, a
#      stream and responses, on the model and on metadata.agentId: no model call and nothing written (no transcript,
#      Pi session, memory or usage row); the exact ua- id gets "Users' agents are off on this install" for every caller
#   R3t title and summary requests (#555) on chat completions: from the service token, plain or streamed, and from an
#      unsigned Admin (no Console key, switch off), a metadata.agentId that isn't `default`, a configured agent or an
#      exact ua- id is refused like an unlisted model, with no model call and no usage row (a signed Admin's
#      metadata.agentId is dropped: default agent, no row under the id); no
#      metadata.agentId (plain and streamed), and `default`, are answered with one model call; a User's title naming
#      zq-7x9q is answered as today
#   R6 generic config writes can't touch multiUser: PATCH /admin/config/multiUser (any case) is a 404, and a multiUser
#      key carried in every editable section is refused; the config file is unchanged
#   R7 permission: without the advanced-settings permission 403 advanced; a signed role USER refused by the admin gate
#   R2 refused without a key: no gateway.consoleIdentity, 409 console_key_missing with the plain sentence; config, marker
#      and index unchanged; audited `refused`
#   R2b refused when the request isn't verified with a configured key (core planUsersAgentsChange): no kid, an unknown kid
#   P  the doctor's would-fail checks refuse turning on (ua- config ids, a bad marker, the turn pause variable)
#   R1 on: 200, the flag in the file, the marker version 1 with its steps (0600), audit users_agents_turned_on with the
#      kid, the PUT answers this process's bootId; /user/agents 200
#   R4 the cap: 1 with an owner who has 2: both kept, limits {max 1, remaining 0}, create 409, overCapOwners 1, audited
#   R5 the cap refused: 0, 1001, 2.5, "5", null, true each 422 cap_invalid, the file unchanged; 1000 accepted
#   R8 the new process: status bootId A, restart answers A, then status B (not A) with multiUser on and migration 1, and
#      the doctor's answer carries B with multiUser.migration and multiUser.identity pass
#   R3 off: 200; every /user route the same 404 bytes as before; a mindstone/ua- turn by its owner gets "Users' agents
#      are off on this install", with no model call and nothing written (no transcript, Pi session, memory or usage
#      row); the agents folder, index and marker unchanged; the Admin's default turn works; a user: session key named
#      while off leaves the agent's folder unread; R3m's refusals for that real id; a User's lookalike of their own
#      agent's id (and an unknown id) is answered by the default agent (#137), never reaching their agent or another's
#   R12 turn-on race: paused inside the migration, /user/agents is a 404 and a ua- turn is refused; a cap change from
#      the CLI made meanwhile is kept (the write re-plans on the config as it is then); after, 200; on, R3m's refusals
#      and the User's lookalikes again
#   R9 the CLI: refused without a key (exit 1, nothing changed), on with a key, the cap's rule, --yes needed and the
#      "what changes" text shown, alone only, a missing --config path refused with nothing created
#   R9e the CLI turns off with the Console key removed, and with a key no Console holds; turning on still needs a key
#   R9f --dry-run writes nothing and runs no migration
#   R13 one setting: the route and the CLI leave the same multiUser JSON and audit lines of the same shape
# Binds gateway port base+152 (serialize per smoke protocol); starts a local model stub on a free port.
# SMOKE_CONTINUE=1: a failed check ends its group only, and every group is tried (for the fail-first run on main).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-users-agents-switch.XXXXXX")"
UNIT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-users-agents-switch-units.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 152))"
BASE="http://127.0.0.1:${GATEWAY_PORT}"
if [[ -z "${MINDSTONE_SMOKE_PORT_BASE:-}" ]] && (exec 3<>"/dev/tcp/127.0.0.1/${GATEWAY_PORT}") 2>/dev/null; then
  echo "FAIL: port ${GATEWAY_PORT} is already in use; set MINDSTONE_SMOKE_PORT_BASE to a free range" >&2
  exit 1
fi
SUP_STOP="${UNIT_DIR}/supervisor.stop"

stop_gateway() {
  touch "${SUP_STOP}"
  local pids
  pids="$(port_listener_pids "${GATEWAY_PORT}" 2>/dev/null || true)"
  for pid in ${pids}; do kill -TERM "${pid}" 2>/dev/null || true; done
  if [[ -n "${sup_pid:-}" ]]; then
    for _ in $(seq 1 300); do kill -0 "${sup_pid}" 2>/dev/null || break; sleep 0.1; done
    kill "${sup_pid}" 2>/dev/null || true
    wait "${sup_pid}" 2>/dev/null || true
  fi
}
cleanup() {
  stop_gateway
  for pid in ${stub_pid:-}; do kill "${pid}" >/dev/null 2>&1 || true; wait "${pid}" >/dev/null 2>&1 || true; done
  if [[ "${SMOKE_KEEP:-}" == "1" ]]; then echo "kept: ${TEMP_RUNTIME} ${UNIT_DIR}" >&2; else rm -rf "${TEMP_RUNTIME}" "${UNIT_DIR}"; fi
}
# The exit status survives the trap: macOS bash 3.2 exits 0 after an unbound-variable error in a script with an EXIT
# trap, so a run that didn't reach its last line is a failure here unless it already exited non-zero.
trap 'status=$?; cleanup; if [[ "${status}" -eq 0 && "${SMOKE_REACHED_END:-}" != "1" ]]; then echo "Users agents switch smoke stopped before its end." >&2; status=1; fi; exit "${status}"' EXIT

fail() { echo "FAIL $1: $2" >&2; exit 1; }
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib/port-listeners.sh"

RAND="$(node -e 'console.log(require("node:crypto").randomBytes(12).toString("hex"))')"
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export UA_GATEWAY_TOKEN="users-agents-switch-gateway-${RAND}"
export UA_ADMIN_TOKEN="users-agents-switch-admin-${RAND}"
# The gateway runs with the switch's test pause variable (R12) and never with the turn pause variable (a pre-check).
unset MINDSTONE_TEST_TURN_PAUSE_FILE
export MINDSTONE_TEST_USERS_AGENTS_PAUSE_FILE="${UNIT_DIR}/switch-pause"

cd "${PROJECT_ROOT}"
echo "== Users agents switch smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >"${UNIT_DIR}/init.log"
DATA="${TEMP_RUNTIME}/mindstone"
CONFIG="${DATA}/config.json"
export DATA CONFIG UNIT_DIR PROJECT_ROOT BASE GATEWAY_PORT

# A local model stub: every call is recorded, so a turn that must not reach a model can be checked.
export STUB_RECORD="${UNIT_DIR}/stub.jsonl"
: >"${STUB_RECORD}"
cat >"${UNIT_DIR}/stub.mjs" <<'JS'
import { createServer } from "node:http";
import { appendFileSync } from "node:fs";
const server = createServer((req, res) => {
  const chunks = [];
  req.on("data", (c) => chunks.push(c));
  req.on("end", () => {
    let parsed = {};
    try { parsed = JSON.parse(Buffer.concat(chunks).toString("utf8") || "{}"); } catch {}
    appendFileSync(process.env.STUB_RECORD, `${JSON.stringify({ url: req.url, model: parsed.model, at: Date.now() })}\n`);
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
  });
});
server.listen(0, "127.0.0.1", () => console.log(JSON.stringify({ port: server.address().port })));
JS
node "${UNIT_DIR}/stub.mjs" >"${UNIT_DIR}/stub.json" 2>"${UNIT_DIR}/stub.log" &
stub_pid=$!
for _ in $(seq 1 50); do [[ -s "${UNIT_DIR}/stub.json" ]] && break; sleep 0.1; done
STUB_PORT="$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).port)' "${UNIT_DIR}/stub.json")" || fail R0 "the model stub did not start"
export STUB_PORT
node --input-type=module -e '
import { upsertIsolatedProvider } from "./packages/mindstone-core/dist/index.js";
const r = upsertIsolatedProvider(process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/pi-agent", "stub", { name: "Ollama stub", baseUrl: "http://127.0.0.1:" + process.env.STUB_PORT + "/v1", api: "openai-completions", apiKey: "stub-key", models: [{ id: "chat", contextWindow: 32000 }] }, { replace: true });
if (!r.wrote) { console.error("could not register the stub provider: " + r.error); process.exit(1); }' || fail R0 "the stub provider was not registered"

# Signed identity (#394): a test Console key pair made for this run.
UA_IDENTITY_KEYS="$(node --input-type=module -e 'import { generateIdentityKeys } from "./scripts/lib/sign-identity.mjs"; console.log(JSON.stringify(generateIdentityKeys()));')"
export UA_IDENTITY_KEYS

python3 - <<'PY'
import json, os
from datetime import datetime, timezone
p = os.environ["CONFIG"]
root = os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]
c = json.load(open(p))
c["routing"] = {"mode": "pi-session", "defaultAgentId": "default", "defaultModel": "stub/chat",
  "pi": {"agentDir": root + "/pi-agent", "noSkills": True, "noContextFiles": True}}
c["agents"] = {**c.get("agents", {}), "default": {**c.get("agents", {}).get("default", {}), "id": "default", "defaultModel": "stub/chat"}}
c["onboarding"] = {**c.get("onboarding", {}), "identity": {"mode": "defer"}}
c["memory"] = {**c.get("memory", {}), "vectorStore": "sqlite-vec"}
c["memory"].pop("embeddingProvider", None)
c.pop("multiUser", None)
c.setdefault("gateway", {})["auth"] = {"mode": "token", "tokenEnv": "UA_GATEWAY_TOKEN"}
c["gateway"]["admin"] = {"tokenEnv": "UA_ADMIN_TOKEN"}
c["gateway"]["consoleIdentity"] = {"publicKeys": [json.loads(os.environ["UA_IDENTITY_KEYS"])["publicKey"]]}
c["gateway"]["http"] = {"chatCompletions": {"enabled": True}, "responses": {"enabled": True}}
# No release check: nothing leaves this machine.
c["updates"] = {"check": False}
json.dump(c, open(p, "w"), indent=2)
os.makedirs(os.environ["DATA"] + "/admin", exist_ok=True)
json.dump({"advancedSettings": True, "grantedAt": datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")}, open(os.environ["DATA"] + "/admin/permissions.json", "w"))
PY

# The gateway under a stub supervisor (as smoke-admin-api's): it exits 75 on POST /admin/restart and the loop starts
# it again, so R8 sees a real new process.
mkdir -p "${DATA}/gateway"
( while [[ ! -e "${SUP_STOP}" && -d "${TEMP_RUNTIME}" ]]; do INVOCATION_ID=stub-invocation MINDSTONE_AGENT_SUPERVISOR=systemd ./scripts/start-gateway.sh >>"${UNIT_DIR}/gateway.log" 2>&1 || true; done ) &
sup_pid=$!
for _ in $(seq 1 60); do curl -s "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
curl -s "${BASE}/health" >/dev/null || fail R0 "the gateway did not start"
# A request signature dated within 2 s of the gateway's start is refused (#394): wait past it.
up="$(date +%s)"; while [[ "$(date +%s)" -le "$((up + 3))" ]]; do sleep 0.25; done

cat >"${UNIT_DIR}/smoke.mjs" <<'JS'
import { createHash } from "node:crypto";
import { existsSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync, lstatSync } from "node:fs";
import { join, relative } from "node:path";
import { spawn, spawnSync } from "node:child_process";
import { DatabaseSync } from "node:sqlite";
const { IDENTITY_HEADERS, signedHeaders } = await import(`${process.env.PROJECT_ROOT}/scripts/lib/sign-identity.mjs`);
const core = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-core/dist/index.js`);
const { EDITABLE_SECTIONS } = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-gateway/dist/admin-api.js`);
const KEYS = JSON.parse(process.env.UA_IDENTITY_KEYS);
const D = process.env.DATA;
const CONFIG = process.env.CONFIG;
const CONTINUE = process.env.SMOKE_CONTINUE === "1";
class GroupFail extends Error {}
// Under SMOKE_CONTINUE a failed group still fails the run: the exit code is set here and kept.
const F = (group, what) => { console.error(`FAIL ${group}: ${what}`); process.exitCode = 1; if (!CONTINUE) process.exit(1); throw new GroupFail(what); };
const group = async (name, run) => {
  try { await run(); console.log(`${name} ok`); } catch (error) {
    if (!(error instanceof GroupFail)) console.error(`FAIL ${name}: it threw ${error?.stack ?? error}`);
    process.exitCode = 1;
    if (!CONTINUE) process.exit(1);
  }
};
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const auth = { authorization: `Bearer ${process.env.UA_GATEWAY_TOKEN}`, "content-type": "application/json" };
const ADMIN_TOKEN = { "x-mindstone-admin-token": process.env.UA_ADMIN_TOKEN };
const ADMIN = { ...ADMIN_TOKEN, "x-mindstone-user-role": "admin", "x-mindstone-user-id": "admin-one" };
const CHAT_SCOPE = new Set(["/v1/chat/completions", "/v1/responses", "/v1/models"]);
const signFor = (method, target, bodyText, headers) => {
  const identity = Object.fromEntries(Object.entries(headers).filter(([n]) => IDENTITY_HEADERS.includes(n.toLowerCase())).map(([n, v]) => [n.toLowerCase(), v]));
  if (Object.keys(identity).length === 0) return headers;
  const scope = CHAT_SCOPE.has(target.split("?")[0]) ? { scope: "chat", model: bodyText ? JSON.parse(bodyText).model ?? null : null } : { scope: "request", method, target, body: bodyText ?? null };
  return { ...headers, ...signedHeaders({ privateKey: KEYS.privateKey, headers: identity, ...scope }) };
};
const send = async (signed, method, path, headers = {}, body) => {
  const text = body === undefined ? undefined : JSON.stringify(body);
  const all = { ...auth, ...headers };
  const res = await fetch(process.env.BASE + path, { method, headers: signed ? signFor(method, path, text ?? null, all) : all, ...(text === undefined ? {} : { body: text }) });
  const out = await res.text();
  let json; try { json = JSON.parse(out); } catch {}
  return { status: res.status, text: out, json, type: res.headers.get("content-type") ?? "" };
};
const call = (...args) => send(true, ...args);
const unsignedCall = (...args) => send(false, ...args);
const as = (user, role = "user") => ({ ...ADMIN_TOKEN, "x-mindstone-user-role": role, "x-mindstone-user-id": user });
const put = (body, headers = ADMIN) => call("PUT", "/admin/users-agents", headers, body);
const sha = (path) => existsSync(path) ? createHash("sha256").update(readFileSync(path)).digest("hex") : "absent";
const cfg = () => JSON.parse(readFileSync(CONFIG, "utf8"));
const MARKER = join(D, "admin", "multi-user-migration.json");
const INDEX = join(D, "agents", "index.json");
const audit = () => existsSync(join(D, "admin", "audit.jsonl")) ? readFileSync(join(D, "admin", "audit.jsonl"), "utf8").split("\n").filter(Boolean).map((l) => JSON.parse(l)) : [];
const lastAudit = (action) => audit().filter((e) => e.action === action).at(-1);
const stubCalls = () => readFileSync(process.env.STUB_RECORD, "utf8").split("\n").filter(Boolean).length;
// Every file under the runtime folder but the gateway's own logs and state, the admin audit log and the stub's record:
// what a turn writes (transcripts, Pi sessions, memory, the usage ledger) shows here.
const manifest = (root = process.env.MINDSTONE_AGENT_RUNTIME_DIR) => {
  const out = new Map();
  const walk = (dir) => {
    for (const name of readdirSync(dir)) {
      const path = join(dir, name);
      const rel = relative(root, path);
      // The gateway's own logs and start record are written whatever a turn does.
      if (rel === "mindstone/gateway" || rel === "mindstone/admin/audit.jsonl" || rel.endsWith(".log")) continue;
      const st = lstatSync(path);
      if (st.isDirectory()) { out.set(rel + "/", "dir"); walk(path); }
      else out.set(rel, createHash("sha256").update(readFileSync(path)).digest("hex"));
    }
  };
  walk(root);
  return out;
};
const manifestDiff = (a, b) => [...new Set([...a.keys(), ...b.keys()])].filter((k) => a.get(k) !== b.get(k)).sort();
// One turn that must have no side effects: no model call, and nothing written (named by kind, then every path).
const noSideEffects = async (group, label, send) => {
  const callsBefore = stubCalls();
  const before = manifest();
  const r = await send();
  await sleep(1000);
  const effects = [];
  if (stubCalls() !== callsBefore) effects.push(`the model was called ${stubCalls() - callsBefore} time(s)`);
  const changed = manifestDiff(before, manifest());
  const kinds = [["transcript", /transcript/i], ["Pi session", /pi-session|sessions?\//i], ["memory", /memory/i], ["usage row", /usage/i]].filter(([, re]) => changed.some((path) => re.test(path))).map(([kind]) => kind);
  if (changed.length) effects.push(`written (${kinds.join(", ") || "other"}): ${changed.slice(0, 12).join(", ")}`);
  if (effects.length) F(group, `side effects of a turn while off (${label}): ${effects.join("; ")}`);
  if (r.text.includes("STUB-REPLY-OK")) F(group, `answered by the default agent (${label})`);
  return r;
};
// Ids that aren't exactly in a caller's model list (#555, Rule A): another case, full-width letters, an invisible
// combining character (U+034F), a Cyrillic lookalike, junk, and a misspelling.
const lookalikes = (id) => [["case", id.toUpperCase()], ["full-width", id.replace("ua-", "\uff55\uff41-")], ["invisible U+034F", id.replace("ua-", "u\u034fa-")], ["Cyrillic a", id.replace("ua-", "u\u0430-")], ["junk", "zq-7x9q"], ["misspelled default", "defualt"]];
const installChat = (body) => unsignedCall("POST", "/v1/chat/completions", {}, body);
const installResponses = (body) => unsignedCall("POST", "/v1/responses", {}, body);
const adminHeaders = { "x-mindstone-user-role": "admin", "x-mindstone-user-id": "admin-one", "x-mindstone-conversation-id": "conv-1" };
const REFUSED = /model_not_found|isn't in your model list|multi_user_off|agent_unavailable|Users' agents are off on this install/;
// The service token and an Admin (Rule A): every lookalike refused, with no model call and nothing written, on chat, a
// stream and responses, on the model and (the install caller's only) on metadata.agentId. The exact id while off gets
// the off answer, for every caller.
const strictTurns = async (group, id, off = true) => {
  for (const [name, spelled] of [["exact", id], ...lookalikes(id)]) {
    const model = `mindstone/${spelled}`;
    const sends = [
      ["install chat", () => installChat({ model, messages: [{ role: "user", content: "hello" }] })],
      ["install stream", () => installChat({ model, stream: true, messages: [{ role: "user", content: "hello" }] })],
      ["install responses", () => installResponses({ model, input: "hello" })],
      ["Admin chat", () => call("POST", "/v1/chat/completions", adminHeaders, { model, messages: [{ role: "user", content: "hello" }] })],
      ["Admin stream", () => call("POST", "/v1/chat/completions", adminHeaders, { model, stream: true, messages: [{ role: "user", content: "hello" }] })],
      ["Admin responses", () => call("POST", "/v1/responses", adminHeaders, { model, input: "hello" })],
      ["metadata chat", () => installChat({ model: "mindstone/default", metadata: { agentId: spelled }, messages: [{ role: "user", content: "hello" }] })],
      ["metadata stream", () => installChat({ model: "mindstone/default", metadata: { agentId: spelled }, stream: true, messages: [{ role: "user", content: "hello" }] })],
      ["metadata responses", () => installResponses({ model: "mindstone/default", metadata: { agentId: spelled }, input: "hello" })],
    ];
    for (const [surface, send] of sends) {
      const r = await noSideEffects(group, `${name}, ${surface}`, send);
      if (!REFUSED.test(r.text)) F(group, `${name}, ${surface}: not refused: ${r.status} ${r.text.slice(0, 200)}`);
      // A notice (the model list's refusal, or the off answer) streams as a stream; the owner check's 404 is JSON.
      if (surface === "Admin stream" && !r.text.includes("agent_unavailable") && (!r.type.includes("text/event-stream") || !r.text.includes("data: [DONE]"))) F(group, `the refusal's stream form (${name}): ${r.type} ${r.text.slice(0, 120)}`);
    }
    if (name === "exact" && off) {
      for (const send of [() => installChat({ model, messages: [{ role: "user", content: "hello" }] }), () => chat("user-one", model, "hello")]) {
        const r = await noSideEffects(group, "exact, off answer", send);
        if (!r.text.includes("Users' agents are off on this install")) F(group, `exact: the answer doesn't say Users' agents are off: ${r.status} ${r.text.slice(0, 200)}`);
      }
      const s = await noSideEffects(group, "exact, User stream", () => chat("user-one", model, "hello", "user", { stream: true }));
      if (!s.type.includes("text/event-stream") || !s.text.includes("data: [DONE]") || !s.text.includes("Users' agents are off on this install")) F(group, `the off answer's stream form (exact): ${s.type} ${s.text.slice(0, 120)}`);
    }
  }
};
// Users (#137, #675): a lookalike of their own agent's id gets the default agent's answer, the same as an unknown id,
// so nothing tells them which hidden ids exist; it never reaches their agent or another User's.
const userLookalikes = async (group, id) => {
  const agentsBefore = manifest(join(D, "agents"));
  for (const [name, spelled] of lookalikes(id)) {
    const r = await chat("user-one", `mindstone/${spelled}`, "hello");
    if (r.status !== 200 || !r.text.includes("STUB-REPLY-OK")) F(group, `a User's ${name} was not answered by the default agent like an unknown id: ${r.status} ${r.text.slice(0, 200)}`);
  }
  const changed = manifestDiff(agentsBefore, manifest(join(D, "agents")));
  if (changed.length) F(group, `a User's lookalike reached a User agent's store: ${changed.join(", ")}`);
};

const status = () => call("GET", "/admin/status", ADMIN);
const chat = (user, model, text, role = "user", extra = {}) => call("POST", "/v1/chat/completions", { "x-mindstone-user-role": role, "x-mindstone-user-id": user, "x-mindstone-conversation-id": "conv-1" }, { model, messages: [{ role: "user", content: text }], ...extra });
const responses = (user, model, text, role = "user") => call("POST", "/v1/responses", { "x-mindstone-user-role": role, "x-mindstone-user-id": user, "x-mindstone-conversation-id": "conv-1" }, { model, input: text });
// The CLI runs as a child process the event loop keeps serving (never spawnSync): a long blocking stretch would leave
// fetch holding keep-alive sockets the gateway already closed.
const CLI = (args, env = {}) => new Promise((resolveRun) => {
  const child = spawn(process.execPath, [`${process.env.PROJECT_ROOT}/packages/mindstone-cli/dist/index.js`, "config", "--section", "multiUser", ...args], { env: { ...process.env, ...env } });
  let stdout = "", stderr = "";
  child.stdout.on("data", (c) => { stdout += c; });
  child.stderr.on("data", (c) => { stderr += c; });
  child.on("close", (status) => resolveRun({ status, stdout, stderr }));
});
const withoutKeyAsync = async (run) => {
  const kept = readFileSync(CONFIG, "utf8");
  const c = JSON.parse(kept);
  delete c.gateway.consoleIdentity;
  writeFileSync(CONFIG, JSON.stringify(c, null, 2));
  try { return await run(); } finally { writeFileSync(CONFIG, kept); }
};
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
let bootA;
let userAgents404;
const userAgentIds = [];

await group("R0", async () => {
  const got = await call("GET", "/admin/users-agents", ADMIN);
  if (got.status !== 200 || got.json?.enabled !== false || got.json?.maxAgentsPerUser !== 5) F("R0", `the switch doesn't read off: ${got.status} ${got.text}`);
  if (JSON.stringify(got.json.consoleKeyIds) !== JSON.stringify([KEYS.kid])) F("R0", `the Console key ids: ${JSON.stringify(got.json.consoleKeyIds)}`);
  const s = await status();
  bootA = s.json?.bootId;
  if (!UUID.test(bootA ?? "") || got.json.bootId !== bootA) F("R0", `no bootId on status and the switch: ${s.text.slice(0, 300)}`);
  if (s.json.multiUser?.enabled !== false) F("R0", `status multiUser: ${JSON.stringify(s.json.multiUser)}`);
  const health = await unsignedCall("GET", "/health");
  if (health.text.includes(bootA)) F("R0", "the bootId is on /health, which needs no credential");
  const ua = await call("GET", "/user/agents", as("user-one"));
  if (ua.status !== 404) F("R0", `/user/agents with Users' agents off: ${ua.status}`);
  userAgents404 = ua.text;
});

await group("RM", async () => {
  // A mock install (#555, only an exact listed id is answered): its listed model mindstone/mock is answered, and
  // mindstone/Mock is refused, with no side effects.
  const kept = readFileSync(CONFIG, "utf8");
  const c = JSON.parse(kept);
  c.routing = { ...c.routing, mode: "mock", defaultModel: "mindstone/mock" };
  writeFileSync(CONFIG, JSON.stringify(c, null, 2));
  try {
    const ok = await installChat({ model: "mindstone/mock", messages: [{ role: "user", content: "hello mock" }] });
    if (ok.status !== 200 || REFUSED.test(ok.text)) F("RM", `mindstone/mock on a mock install was not answered: ${ok.status} ${ok.text.slice(0, 200)}`);
    // The answered turn's background work (the recall index) settles first, so the refused turn's check sees only itself.
    for (let i = 0, last = ""; i < 20; i += 1) { await sleep(500); const now = JSON.stringify([...manifest()]); if (now === last) break; last = now; }
    const bad = await noSideEffects("RM", "mindstone/Mock", () => installChat({ model: "mindstone/Mock", messages: [{ role: "user", content: "hello" }] }));
    if (!REFUSED.test(bad.text)) F("RM", `mindstone/Mock was not refused: ${bad.status} ${bad.text.slice(0, 200)}`);
    // The gateway's own title and summary ids have a branch on chat completions only; on /v1/responses they are ordinary
    // unlisted models, refused from the service token and an Admin with no model call and nothing written.
    for (const model of ["mindstone/title", "mindstone/summary"]) {
      for (const [who, send] of [["service token", (body) => installResponses(body)], ["Admin", (body) => call("POST", "/v1/responses", adminHeaders, body)]]) {
        const r = await noSideEffects("RM", `responses ${model}, ${who}`, () => send({ model, input: "hello" }));
        if (!REFUSED.test(r.text)) F("RM", `responses ${model}, ${who}: not refused: ${r.status} ${r.text.slice(0, 200)}`);
      }
    }
    // Controls: the same two models on chat completions keep their answers, and an exact listed model on /v1/responses is answered.
    for (const model of ["mindstone/title", "mindstone/summary"]) {
      const r = await installChat({ model, messages: [{ role: "user", content: "How do I rotate a gateway token?" }, { role: "assistant", content: "Use the admin page." }] });
      if (r.status !== 200 || REFUSED.test(r.text)) F("RM", `${model} on chat completions was not answered: ${r.status} ${r.text.slice(0, 200)}`);
    }
    const listed = await installResponses({ model: "mindstone/mock", input: "hello mock" });
    if (listed.status !== 200 || REFUSED.test(listed.text)) F("RM", `mindstone/mock on /v1/responses was not answered: ${listed.status} ${listed.text.slice(0, 200)}`);
    // The answered controls' background work (the recall index) settles before the next group's checks.
    for (let i = 0, last = ""; i < 20; i += 1) { await sleep(500); const now = JSON.stringify([...manifest()]); if (now === last) break; last = now; }
  } finally { writeFileSync(CONFIG, kept); }
});

await group("R3m", async () => {
  // Off from the start (no switch used yet): a User agent's id that doesn't exist, and every lookalike, both paths.
  await strictTurns("R3m", "ua-abcdef123456");
});

await group("R3t", async () => {
  // Title and summary requests (#555): from the service token, a metadata.agentId that isn't exactly `default`, a
  // configured agent id or an exact ua- id is refused like an unlisted model, before any model call, with no usage row
  // (a signed Admin's metadata.agentId is dropped; an unsigned Admin's is checked, below). Controls: no metadata.agentId
  // (plain and streamed), and `default`, are answered with one model call each.
  const usageRows = () => {
    const path = join(D, "usage", "usage.sqlite");
    if (!existsSync(path)) return 0;
    const db = new DatabaseSync(path, { readOnly: true });
    try { return Number(db.prepare("SELECT COUNT(*) AS n FROM usage_calls").get().n); } finally { db.close(); }
  };
  const bodies = {
    "mindstone/title": (extra) => ({ model: "mindstone/title", messages: [{ role: "user", content: "How do I rotate a gateway token?" }], ...extra }),
    "mindstone/summary": (extra) => ({ model: "mindstone/summary", messages: [{ role: "user", content: "How do I rotate a gateway token?" }, { role: "assistant", content: "Use the admin page." }], ...extra }),
  };
  const callers = [
    ["service token", (body) => installChat(body)],
    ["Admin", (body) => call("POST", "/v1/chat/completions", adminHeaders, body)],
  ];
  // A signed Admin request's metadata.agentId is dropped before routing (#394: the agent comes from what was signed),
  // so an Admin can't name an id here: the request is the default agent's, never under the named id. The check is that
  // no usage row carries the named id and nothing is refused wrongly.
  const rowsUnder = (id) => {
    const path = join(D, "usage", "usage.sqlite");
    if (!existsSync(path)) return 0;
    const db = new DatabaseSync(path, { readOnly: true });
    try { return Number(db.prepare("SELECT COUNT(*) AS n FROM usage_calls WHERE agent_id = ?").get(id).n); } finally { db.close(); }
  };
  let controlRows = 0;
  for (const [model, make] of Object.entries(bodies)) {
    for (const [who, send] of callers) {
      for (const named of ["zq-7x9q", "Research", "UA-abcdef123456"]) {
        const label = `${model}, ${who}, metadata.agentId ${named}`;
        const callsBefore = stubCalls();
        const rowsBefore = usageRows();
        const r = await send(make({ metadata: { agentId: named } }));
        await sleep(500);
        if (who === "Admin") {
          if (r.status !== 200 || REFUSED.test(r.text)) F("R3t", `${label}: the Admin's request was not answered as the default agent's: ${r.status} ${r.text.slice(0, 200)}`);
          if (stubCalls() - callsBefore !== 1) F("R3t", `${label}: ${stubCalls() - callsBefore} model call(s), not 1`);
          if (rowsUnder(named) !== 0) F("R3t", `${label}: a usage row was written under ${named}`);
          continue;
        }
        if (!REFUSED.test(r.text)) F("R3t", `${label}: not refused: ${r.status} ${r.text.slice(0, 200)}`);
        if (r.text.includes("STUB-REPLY-OK")) F("R3t", `${label}: answered by the model: ${r.text.slice(0, 200)}`);
        if (stubCalls() !== callsBefore) F("R3t", `${label}: the model was called ${stubCalls() - callsBefore} time(s)`);
        if (usageRows() !== rowsBefore) F("R3t", `${label}: ${usageRows() - rowsBefore} usage row(s) written`);
      }
      // Controls: no metadata.agentId (plain and streamed), and `default`, are answered with one model call each.
      for (const [name, extra] of [["no metadata.agentId", {}], ["metadata.agentId default", { metadata: { agentId: "default" } }], ["no metadata.agentId, stream", { stream: true }]]) {
        const label = `${model}, ${who}, ${name}`;
        const callsBefore = stubCalls();
        const rowsBefore = usageRows();
        const r = await send(make(extra));
        await sleep(500);
        if (r.status !== 200 || REFUSED.test(r.text)) F("R3t", `${label}: control was not answered: ${r.status} ${r.text.slice(0, 200)}`);
        if (extra.stream === true && (!r.type.includes("text/event-stream") || !r.text.includes("STUB-REPLY-OK"))) F("R3t", `${label}: the streamed control's answer: ${r.type} ${r.text.slice(0, 200)}`);
        if (stubCalls() - callsBefore !== 1) F("R3t", `${label}: control made ${stubCalls() - callsBefore} model call(s), not 1`);
        controlRows += usageRows() - rowsBefore;
      }
    }
  }
  // The row counter can see a row: the answered controls wrote some, so the refused ones writing none means something.
  if (controlRows < 1) F("R3t", "the usage counter saw no row for any answered control, so its zero for the refused ones proves nothing");
  // The streamed form from the service token: refused too, with no model call and no usage row.
  for (const model of Object.keys(bodies)) {
    const label = `${model}, service token stream`;
    const callsBefore = stubCalls();
    const rowsBefore = usageRows();
    const r = await installChat(bodies[model]({ stream: true, metadata: { agentId: "zq-7x9q" } }));
    await sleep(500);
    if (!REFUSED.test(r.text)) F("R3t", `${label}: not refused: ${r.status} ${r.text.slice(0, 200)}`);
    if (r.text.includes("STUB-REPLY-OK")) F("R3t", `${label}: answered by the model: ${r.text.slice(0, 200)}`);
    if (stubCalls() !== callsBefore) F("R3t", `${label}: the model was called ${stubCalls() - callsBefore} time(s)`);
    if (usageRows() !== rowsBefore) F("R3t", `${label}: ${usageRows() - rowsBefore} usage row(s) written`);
  }
  // An unsigned Admin (no Console key, switch off, so identity isn't enforced): its metadata.agentId is kept, so it is
  // checked like the service token's, plain and streamed.
  await withoutKeyAsync(async () => {
    for (const model of Object.keys(bodies)) {
      for (const stream of [false, true]) {
        const label = `${model}, unsigned Admin${stream ? " stream" : ""}`;
        const callsBefore = stubCalls();
        const rowsBefore = usageRows();
        const r = await unsignedCall("POST", "/v1/chat/completions", adminHeaders, bodies[model]({ ...(stream ? { stream: true } : {}), metadata: { agentId: "zq-7x9q" } }));
        await sleep(500);
        if (!REFUSED.test(r.text)) F("R3t", `${label}: not refused: ${r.status} ${r.text.slice(0, 200)}`);
        if (r.text.includes("STUB-REPLY-OK")) F("R3t", `${label}: answered by the model: ${r.text.slice(0, 200)}`);
        if (stubCalls() !== callsBefore) F("R3t", `${label}: the model was called ${stubCalls() - callsBefore} time(s)`);
        if (usageRows() !== rowsBefore) F("R3t", `${label}: ${usageRows() - rowsBefore} usage row(s) written`);
      }
    }
  });
  // A User's title request naming zq-7x9q behaves as today: the id is dropped (a User's metadata.agentId never routes),
  // the title is answered with one model call.
  for (const model of Object.keys(bodies)) {
    const callsBefore = stubCalls();
    const r = await call("POST", "/v1/chat/completions", { "x-mindstone-user-role": "user", "x-mindstone-user-id": "user-one", "x-mindstone-conversation-id": "conv-1" }, bodies[model]({ metadata: { agentId: "zq-7x9q" } }));
    await sleep(500);
    if (r.status !== 200 || REFUSED.test(r.text)) F("R3t", `a User's ${model} naming zq-7x9q was not answered as today: ${r.status} ${r.text.slice(0, 200)}`);
    if (stubCalls() - callsBefore !== 1) F("R3t", `a User's ${model} naming zq-7x9q made ${stubCalls() - callsBefore} model call(s), not 1`);
  }
});

await group("R6", async () => {
  const before = sha(CONFIG);
  for (const section of ["multiUser", "multiuser", "MultiUser", "MULTIUSER"]) {
    const got = await call("PATCH", `/admin/config/${section}`, ADMIN, { enabled: true });
    if (got.status !== 404) F("R6", `a generic write of ${section}.enabled answered ${got.status}: ${got.text}`);
  }
  const answers = [];
  for (const section of EDITABLE_SECTIONS) {
    const got = await call("PATCH", `/admin/config/${section}`, ADMIN, { multiUser: { enabled: true } });
    answers.push(`${section}:${got.status}`);
    if (got.status >= 200 && got.status < 300) F("R6", `a multiUser key carried in ${section} was accepted: ${got.text}`);
  }
  const gw = await call("PATCH", "/admin/config/gateway", ADMIN, { multiUser: { enabled: true } });
  if (gw.status !== 422 || !JSON.stringify(gw.json?.errors ?? []).includes("multiUser")) F("R6", `a multiUser key in gateway isn't refused as host-only: ${gw.status} ${gw.text}`);
  if (sha(CONFIG) !== before || core.multiUserEnabled(cfg())) F("R6", "a generic write changed the config");
  console.log(`R6 answers: ${answers.join(" ")}`);
});

await group("R7", async () => {
  const before = sha(CONFIG);
  writeFileSync(join(D, "admin", "permissions.json"), JSON.stringify({ advancedSettings: false }));
  try {
    const got = await put({ enabled: true });
    if (got.status !== 403 || got.json?.code !== "advanced") F("R7", `without the advanced-settings permission: ${got.status} ${got.text}`);
  } finally {
    writeFileSync(join(D, "admin", "permissions.json"), JSON.stringify({ advancedSettings: true, grantedAt: new Date().toISOString() }));
  }
  const user = await put({ enabled: true }, as("user-one"));
  if (user.status !== 403) F("R7", `a signed role USER: ${user.status} ${user.text}`);
  if (sha(CONFIG) !== before || existsSync(MARKER)) F("R7", "a refused switch changed something");
});

await group("R2", async () => {
  await withoutKeyAsync(async () => {
    const before = sha(CONFIG);
    const got = await unsignedCall("PUT", "/admin/users-agents", ADMIN, { enabled: true });
    if (got.status !== 409 || got.json?.code !== "console_key_missing" || got.json?.error !== core.USERS_AGENTS_TEXT.keyMissing) F("R2", `turned on without a Console key, or not with its sentence: ${got.status} ${got.text}`);
    if (sha(CONFIG) !== before || existsSync(MARKER) || existsSync(INDEX)) F("R2", "a refusal changed the config, the marker or the index");
    const refused = lastAudit("refused");
    if (refused?.target !== "users_agents" || refused?.reason !== "console_key_missing") F("R2", `not audited: ${JSON.stringify(refused)}`);
  });
});

await group("R2b", async () => {
  const c = cfg();
  for (const kid of [undefined, "0123456789abcdef"]) {
    const plan = core.planUsersAgentsChange(c, { enabled: true }, { source: "console", verifiedConsoleKeyId: kid, env: {} }, D);
    if (plan.ok || plan.code !== "console_not_signing" || plan.text !== core.USERS_AGENTS_TEXT.notSigning) F("R2b", `a request verified with ${kid ?? "no key"} was accepted: ${JSON.stringify(plan).slice(0, 200)}`);
  }
  const good = core.planUsersAgentsChange(c, { enabled: true }, { source: "console", verifiedConsoleKeyId: KEYS.kid, env: {} }, D);
  if (!good.ok || good.kid !== KEYS.kid) F("R2b", `the configured key's request refused: ${JSON.stringify(good).slice(0, 200)}`);
  // The CLI and the installer can't see the Console: a usable key is enough there.
  if (!core.planUsersAgentsChange(c, { enabled: true }, { source: "cli", env: {} }, D).ok) F("R2b", "the CLI with a usable key refused");
});

await group("P", async () => {
  const c = cfg();
  const facts = { source: "console", verifiedConsoleKeyId: KEYS.kid, env: {} };
  for (const id of ["ua-old", "UA-Bot", "Ua-bot"]) {
    const reserved = core.planUsersAgentsChange({ ...c, agents: { ...c.agents, [id]: { id } } }, { enabled: true }, facts, D);
    if (reserved.ok || reserved.code !== "reserved_ids" || reserved.text !== core.USERS_AGENTS_TEXT.reservedIds) F("P", `a ${id} config id: ${JSON.stringify(reserved).slice(0, 200)}`);
  }
  const paused = core.planUsersAgentsChange(c, { enabled: true }, { ...facts, env: { MINDSTONE_TEST_TURN_PAUSE_FILE: "/x" } }, D);
  if (paused.ok || paused.code !== "test_pause_set") F("P", `the turn pause variable: ${JSON.stringify(paused).slice(0, 200)}`);
  writeFileSync(MARKER, "{ not json");
  try {
    const bad = core.planUsersAgentsChange(c, { enabled: true }, facts, D);
    if (bad.ok || bad.code !== "marker_bad") F("P", `a bad marker: ${JSON.stringify(bad).slice(0, 200)}`);
  } finally { rmSync(MARKER, { force: true }); }
});

await group("R1", async () => {
  const read = await call("GET", "/admin/users-agents", ADMIN);
  const got = await call("PUT", "/admin/users-agents", { ...ADMIN, "if-match": read.json?.etag ?? "" }, { enabled: true });
  if (got.status !== 200 || got.json?.enabled !== true || got.json?.restartRequired !== true) F("R1", `turning on: ${got.status} ${got.text}`);
  if (got.json.bootId !== bootA) F("R1", `the PUT didn't answer this process's bootId: ${got.json.bootId} vs ${bootA}`);
  if (!existsSync(MARKER)) F("R1", "no migration marker");
  const marker = JSON.parse(readFileSync(MARKER, "utf8"));
  if (marker.version !== 1 || JSON.stringify(Object.keys(marker.steps).sort()) !== JSON.stringify(["approvalsOwner", "defaultStore"])) F("R1", `the marker: ${JSON.stringify(marker)}`);
  if ((statSync(MARKER).mode & 0o777) !== 0o600) F("R1", "the marker is not mode 0600");
  if (JSON.stringify(got.json.migration) !== JSON.stringify({ version: 1, steps: Object.keys(marker.steps) })) F("R1", `the answer's migration: ${JSON.stringify(got.json.migration)}`);
  if (cfg().multiUser?.enabled !== true) F("R1", "the flag isn't in the file");
  const on = lastAudit("users_agents_turned_on");
  if (!on || on.kid !== KEYS.kid || on.source !== "console" || on.userId !== "admin-one" || on.cap !== 5 || on.migration?.version !== 1) F("R1", `the audit line: ${JSON.stringify(on)}`);
  const stale = await call("PUT", "/admin/users-agents", { ...ADMIN, "if-match": read.json.etag }, { maxAgentsPerUser: 6 });
  if (stale.status !== 412) F("R1", `a stale etag: ${stale.status}`);
  const ua = await call("GET", "/user/agents", as("user-one"));
  if (ua.status !== 200) F("R1", `/user/agents after turning on: ${ua.status} ${ua.text}`);
});

await group("R4", async () => {
  for (const name of ["First", "Second"]) {
    const made = await call("POST", "/user/agents", as("user-one"), { name, model: "stub/chat" });
    if (made.status !== 201 && made.status !== 200) F("R4", `creating an agent: ${made.status} ${made.text}`);
    userAgentIds.push(made.json?.agent?.id ?? made.json?.id);
  }
  // Another User's agent, which no lookalike may reach (R3, R12).
  const theirs = await call("POST", "/user/agents", as("user-two"), { name: "Theirs", model: "stub/chat" });
  if (theirs.status !== 201) F("R4", `creating another User's agent: ${theirs.status} ${theirs.text}`);
  const got = await put({ maxAgentsPerUser: 1 });
  if (got.status !== 200 || got.json?.maxAgentsPerUser !== 1 || cfg().multiUser?.maxAgentsPerUser !== 1) F("R4", `cap unchanged: ${got.status} ${got.text}`);
  if (got.json.overCapOwners !== 1 || got.json.restartRequired !== false) F("R4", `the answer: ${got.text}`);
  const line = lastAudit("users_agents_cap_changed");
  if (!line || line.from !== 5 || line.to !== 1 || line.overCapOwners !== 1 || line.source !== "console") F("R4", `the audit line: ${JSON.stringify(line)}`);
  const list = await call("GET", "/user/agents", as("user-one"));
  if ((list.json?.agents ?? []).length !== 2) F("R4", `a lowered cap removed an agent: ${list.text.slice(0, 300)}`);
  const options = await call("GET", "/user/agents/options", as("user-one"));
  if (JSON.stringify(options.json?.limits) !== JSON.stringify({ max: 1, remaining: 0 })) F("R4", `limits: ${JSON.stringify(options.json?.limits)}`);
  const third = await call("POST", "/user/agents", as("user-one"), { name: "Third", model: "stub/chat" });
  if (third.status !== 409 || third.json?.code !== "limit_reached") F("R4", `a create over the cap: ${third.status} ${third.text}`);
});

await group("R5", async () => {
  for (const value of [0, 1001, 2.5, "5", null, true]) {
    const before = sha(CONFIG);
    const got = await put({ maxAgentsPerUser: value });
    if (got.status !== 422 || got.json?.code !== "cap_invalid") F("R5", `${JSON.stringify(value)} accepted: ${got.status} ${got.text}`);
    if (!String(got.json.error).includes("a whole number from 1 to 1000")) F("R5", `the rule isn't said: ${got.text}`);
    if (sha(CONFIG) !== before) F("R5", `${JSON.stringify(value)} changed the file`);
  }
  const top = await put({ maxAgentsPerUser: 1000 });
  if (top.status !== 200 || cfg().multiUser.maxAgentsPerUser !== 1000) F("R5", `1000 refused: ${top.text}`);
  const back = await put({ maxAgentsPerUser: 1 });
  if (back.status !== 200) F("R5", `back to 1: ${back.text}`);
});

await group("R8", async () => {
  const a = (await status()).json?.bootId;
  if (a !== bootA) F("R8", `status bootId changed without a restart: ${a} vs ${bootA}`);
  const restart = await call("POST", "/admin/restart", ADMIN, {});
  if (restart.status !== 202 || restart.json?.bootId !== a) F("R8", `the restart didn't answer the old bootId: ${restart.status} ${restart.text}`);
  let b;
  let seen = 0;
  const until = Date.now() + 60_000;
  while (Date.now() < until) {
    await sleep(500);
    let s;
    try { s = await status(); } catch { continue; }
    if (s.status !== 200) continue;
    seen += 1;
    if (s.json.bootId !== a) { b = s.json; break; }
  }
  if (!b) F("R8", `bootId unchanged across a restart (${seen} answers, all ${a})`);
  if (!UUID.test(b.bootId) || b.multiUser?.enabled !== true || b.multiUser?.migrationVersion !== 1) F("R8", `the new process's status: ${JSON.stringify({ bootId: b.bootId, multiUser: b.multiUser })}`);
  // A signature dated within 2 s of the new process's start is refused (#394): the status poll above waits past it.
  await sleep(3000);
  const doctor = await call("GET", "/admin/doctor", ADMIN);
  if (doctor.status !== 200 || doctor.json?.bootId !== b.bootId) F("R8", `the doctor's answer doesn't carry the new bootId: ${doctor.status} ${doctor.json?.bootId}`);
  const line = (id) => doctor.json.report.checks.find((c) => c.id === id || c.name === id || c.key === id);
  for (const id of ["multiUser.migration", "multiUser.identity"]) {
    const found = line(id);
    if (found?.severity !== "pass") F("R8", `${id}: ${JSON.stringify(found)}`);
  }
  bootA = b.bootId;
});

await group("R3", async () => {
  const agentsBefore = manifest(join(D, "agents"));
  const markerBefore = sha(MARKER);
  const got = await put({ enabled: false });
  if (got.status !== 200 || got.json?.enabled !== false || got.json?.restartRequired !== true || cfg().multiUser?.enabled !== false) F("R3", `turning off: ${got.status} ${got.text}`);
  const off = lastAudit("users_agents_turned_off");
  if (!off || off.source !== "console" || off.userId !== "admin-one") F("R3", `the audit line: ${JSON.stringify(off)}`);
  const id = userAgentIds[0];
  for (const [method, path, body] of [["GET", "/user/agents"], ["POST", "/user/agents", { name: "X", model: "stub/chat" }], ["GET", "/user/agents/options"], ["PATCH", `/user/agents/${id}`, { name: "Y" }], ["DELETE", `/user/agents/${id}`], ["GET", `/user/agents/${id}/approvals`]]) {
    const r = await call(method, path, as("user-one"), body);
    if (r.status !== 404 || r.text !== userAgents404) F("R3", `${method} ${path} with Users' agents off: ${r.status} ${r.text}`);
  }
  // The owner's own conversation with their real agent, and the install caller naming it, every spelling and surface.
  await strictTurns("R3", id);
  await userLookalikes("R3", id);
  const admin = await chat("admin-one", "mindstone/default", "hello", "admin");
  if (admin.status !== 200 || !admin.text.includes("STUB-REPLY-OK")) F("R3", `the Admin's default turn: ${admin.status} ${admin.text.slice(0, 300)}`);
  // The install caller naming a User agent's session key while off: the default store's own session, never the agent's.
  const named = await unsignedCall("POST", "/v1/chat/completions", {}, { model: "mindstone/default", metadata: { sessionKey: `user:console:user-one:${id}:conv-1` }, messages: [{ role: "user", content: "hello" }] });
  if (named.status >= 500) F("R3", `a user: session key while off: ${named.status}`);
  const agentsDiff = manifestDiff(agentsBefore, manifest(join(D, "agents")));
  if (agentsDiff.length) F("R3", `the agents folder changed: ${agentsDiff.join(", ")}`);
  if (sha(MARKER) !== markerBefore) F("R3", "the marker changed");
});

await group("R12", async () => {
  const pause = process.env.MINDSTONE_TEST_USERS_AGENTS_PAUSE_FILE;
  writeFileSync(pause, "");
  rmSync(`${pause}.reached`, { force: true });
  const pending = put({ enabled: true });
  const until = Date.now() + 15_000;
  while (!existsSync(`${pause}.reached`) && Date.now() < until) await sleep(50);
  try {
    if (!existsSync(`${pause}.reached`)) F("R12", "control: the migration never reached its pause");
    const ua = await call("GET", "/user/agents", as("user-one"));
    if (ua.status !== 404) F("R12", `/user answered mid-migration: ${ua.status}`);
    if (cfg().multiUser?.enabled !== false) F("R12", "the flag was written before the migration finished");
    const callsBefore = stubCalls();
    const turn = await chat("user-one", `mindstone/${userAgentIds[0]}`, "mid-migration");
    if (stubCalls() !== callsBefore || turn.text.includes("STUB-REPLY-OK")) F("R12", `a ua- turn mid-migration reached a model: ${turn.text.slice(0, 200)}`);
    // A change from the CLI while the Console's turn-on is in its migration: the switch's file lock is free then, so it
    // lands, and the Console's write, planned again on the config as it is now, keeps it.
    const cli = await CLI(["--max-agents-per-user", "3", "--yes", "--json"]);
    if (cli.status !== 0 || cfg().multiUser?.maxAgentsPerUser !== 3) F("R12", `control: the CLI's cap change mid-migration: exit ${cli.status} ${cli.stdout}${cli.stderr}`);
  } finally {
    rmSync(pause, { force: true });
  }
  const done = await pending;
  // On again: the service token and an Admin are refused for every lookalike, and a User's lookalike of their own
  // agent is answered by the default agent like an unknown id, never by their agent or another User's.
  await strictTurns("R12", userAgentIds[0], false);
  await userLookalikes("R12", userAgentIds[0]);
  if (done.status !== 200 || done.json?.enabled !== true) F("R12", `turning on after the pause: ${done.status} ${done.text}`);
  if (cfg().multiUser?.maxAgentsPerUser !== 3 || done.json.maxAgentsPerUser !== 3) F("R12", `a CLI change made during the migration was lost: the cap is ${cfg().multiUser?.maxAgentsPerUser}, answered ${done.json.maxAgentsPerUser}`);
  const capLine = lastAudit("users_agents_cap_changed");
  if (capLine?.source !== "cli" || capLine.to !== 3 || lastAudit("users_agents_turned_on")?.source !== "console") F("R12", `the audit lines: ${JSON.stringify(capLine)}`);
  if ((await put({ maxAgentsPerUser: 1 })).status !== 200) F("R12", "the cap back to 1");
  const ua = await call("GET", "/user/agents", as("user-one"));
  if (ua.status !== 200 || (ua.json?.agents ?? []).length !== 2) F("R12", `after turning on again the agents didn't come back: ${ua.status} ${ua.text.slice(0, 200)}`);
});

await group("R9", async () => {
  const off = await CLI(["--users-agents", "off", "--yes", "--json"]);
  if (off.status !== 0 || cfg().multiUser?.enabled !== false) F("R9", `the CLI turning off: ${off.status} ${off.stdout}${off.stderr}`);
  await withoutKeyAsync(async () => {
    const before = sha(CONFIG);
    const r = await CLI(["--users-agents", "on", "--yes", "--json"]);
    const out = (() => { try { return JSON.parse(r.stdout); } catch { return {}; } })();
    if (r.status !== 1 || out.code !== "console_key_missing" || out.error !== core.USERS_AGENTS_TEXT.keyMissing) F("R9b", `CLI turned on without a key: exit ${r.status} ${r.stdout}${r.stderr}`);
    if (sha(CONFIG) !== before) F("R9b", "CLI turned on without a key: the config changed");
  });
  rmSync(MARKER, { force: true });
  const on = await CLI(["--users-agents", "on", "--yes", "--json"]);
  if (on.status !== 0 || cfg().multiUser?.enabled !== true) F("R9", `the CLI turning on: exit ${on.status} ${on.stdout}${on.stderr}`);
  if (!existsSync(MARKER) || JSON.parse(readFileSync(MARKER, "utf8")).version !== 1) F("R9", "the CLI's turn-on wrote no marker");
  const line = lastAudit("users_agents_turned_on");
  if (line?.source !== "cli" || line.userId !== null || line.kid !== null) F("R9", `the CLI's audit line: ${JSON.stringify(line)}`);
  const human = await CLI(["--max-agents-per-user", "4", "--yes"]);
  if (human.status !== 0 || !human.stdout.includes("up to 4 agents")) F("R9", `the CLI's words: ${human.stdout}${human.stderr}`);
  for (const bad of ["1001", "0", "2.5", "x"]) {
    const before = sha(CONFIG);
    const r = await CLI(["--max-agents-per-user", bad, "--yes", "--json"]);
    if (r.status !== 1 || !r.stdout.includes("cap_invalid") || sha(CONFIG) !== before) F("R9c", `the CLI accepted cap ${bad}: exit ${r.status} ${r.stdout}`);
  }
  const five = await CLI(["--max-agents-per-user", "5", "--yes", "--json"]);
  if (five.status !== 0 || cfg().multiUser.maxAgentsPerUser !== 5) F("R9c", `the CLI's cap 5: ${five.stdout}${five.stderr}`);
  const before = sha(CONFIG);
  const unconfirmed = await CLI(["--users-agents", "off"]);
  if (unconfirmed.status !== 1 || sha(CONFIG) !== before) F("R9d", `without --yes: exit ${unconfirmed.status}`);
  // What changes, said before anything applies (the ticket's "says what changes before it applies").
  for (const line of core.USERS_AGENTS_TEXT.turnOff) if (!unconfirmed.stdout.includes(line)) F("R9d", `turning off without --yes doesn't say: ${line}`);
  if (!unconfirmed.stderr.includes("Nothing was changed: add --yes to apply.")) F("R9d", `without --yes: ${unconfirmed.stderr}`);
  await CLI(["--users-agents", "off", "--yes"]);
  const onAsk = await CLI(["--users-agents", "on"]);
  for (const line of core.USERS_AGENTS_TEXT.turnOn) if (!onAsk.stdout.includes(line)) F("R9d", `turning on without --yes doesn't say: ${line}`);
  if (onAsk.status !== 1 || cfg().multiUser?.enabled !== false) F("R9d", "turning on without --yes applied");
  if ((await CLI(["--users-agents", "on", "--yes"])).status !== 0) F("R9d", "back on");
  // A missing --config path: refused, and no file is made there.
  const missing = join(process.env.UNIT_DIR, "no-such", "config.json");
  const gone = await CLI(["--users-agents", "off", "--yes", "--config", missing]);
  if (gone.status !== 1 || existsSync(missing) || !gone.stderr.includes("There is no MindStone config at")) F("R9d", `a missing --config path: exit ${gone.status}, made: ${existsSync(missing)} ${gone.stderr}`);
  const goneEnv = await CLI(["--users-agents", "off", "--yes"], { MINDSTONE_AGENT_CONFIG: missing });
  if (goneEnv.status !== 1 || existsSync(missing)) F("R9d", `a missing MINDSTONE_AGENT_CONFIG path: exit ${goneEnv.status}`);
  const mixed = spawnSync(process.execPath, [`${process.env.PROJECT_ROOT}/packages/mindstone-cli/dist/index.js`, "config", "--sections", "multiUser,gateway", "--users-agents", "off", "--yes"], { encoding: "utf8" });
  if (mixed.status !== 1 || sha(CONFIG) !== before) F("R9d", `with another section: exit ${mixed.status}`);
});

await group("R9e", async () => {
  // Turning off needs no Console key: an install whose Console can't sign can always be turned off from the host.
  const foreign = JSON.parse(spawnSync(process.execPath, ["--input-type=module", "-e", `import { generateIdentityKeys } from "${process.env.PROJECT_ROOT}/scripts/lib/sign-identity.mjs"; console.log(JSON.stringify(generateIdentityKeys()));`], { encoding: "utf8" }).stdout);
  for (const [label, edit] of [["the Console key removed", (c) => { delete c.gateway.consoleIdentity; }], ["a key no Console holds", (c) => { c.gateway.consoleIdentity = { publicKeys: [foreign.publicKey] }; }]]) {
    if ((await CLI(["--users-agents", "on", "--yes"])).status !== 0 || cfg().multiUser?.enabled !== true) F("R9e", `control: on before ${label}`);
    const kept = readFileSync(CONFIG, "utf8");
    const c = JSON.parse(kept);
    edit(c);
    writeFileSync(CONFIG, JSON.stringify(c, null, 2));
    try {
      const off = await CLI(["--users-agents", "off", "--yes", "--json"]);
      if (off.status !== 0 || cfg().multiUser?.enabled !== false) F("R9e", `the CLI couldn't turn off with ${label}: exit ${off.status} ${off.stdout}${off.stderr}`);
      const line = lastAudit("users_agents_turned_off");
      if (line?.source !== "cli") F("R9e", `with ${label}: the audit line ${JSON.stringify(line)}`);
      // The cap needs no key either.
      const cap = await CLI(["--max-agents-per-user", "4", "--yes", "--json"]);
      if (cap.status !== 0 || cfg().multiUser?.maxAgentsPerUser !== 4) F("R9e", `the CLI couldn't change the cap with ${label}: exit ${cap.status} ${cap.stdout}${cap.stderr}`);
      const on = await CLI(["--users-agents", "on", "--yes", "--json"]);
      // Turning on still needs a usable key: refused with the key removed; with a key no Console holds it is usable,
      // and only a request the Console signs could show it isn't the Console's.
      if (label === "the Console key removed" && (on.status !== 1 || cfg().multiUser?.enabled !== false)) F("R9e", `turned on with ${label}: exit ${on.status}`);
    } finally {
      const now = JSON.parse(readFileSync(CONFIG, "utf8"));
      const restored = JSON.parse(kept);
      restored.multiUser = now.multiUser;
      writeFileSync(CONFIG, JSON.stringify(restored, null, 2));
    }
  }
});

await group("R9f", async () => {
  for (const args of [["--users-agents", "off"], ["--users-agents", "on"], ["--max-agents-per-user", "9"]]) {
    if ((await CLI(["--users-agents", args[1] === "on" ? "off" : "on", "--yes"])).status !== 0) F("R9f", "control: the starting state");
    const before = sha(CONFIG);
    rmSync(MARKER, { force: true });
    const auditBefore = audit().length;
    const r = await CLI([...args, "--yes", "--dry-run"]);
    if (r.status !== 0 || sha(CONFIG) !== before || existsSync(MARKER) || audit().length !== auditBefore) F("R9f", `--dry-run wrote (${args.join(" ")}): exit ${r.status}, config ${sha(CONFIG) === before ? "kept" : "changed"}, marker ${existsSync(MARKER) ? "written" : "absent"}`);
    if (!r.stdout.includes("Dry run:") || !r.stdout.includes("Nothing was written.")) F("R9f", `--dry-run doesn't say so: ${r.stdout}`);
  }
  // The form a script uses: --dry-run --json, on and off, writes nothing either.
  for (const want of ["on", "off"]) {
    if ((await CLI(["--users-agents", want === "on" ? "off" : "on", "--yes"])).status !== 0) F("R9f", "control: the starting state");
    const before = sha(CONFIG);
    rmSync(MARKER, { force: true });
    const auditBefore = audit().length;
    const r = await CLI(["--users-agents", want, "--yes", "--dry-run", "--json"]);
    const out = (() => { try { return JSON.parse(r.stdout); } catch { return {}; } })();
    if (r.status !== 0 || out.dryRun !== true || out.enabled !== (want === "on") || sha(CONFIG) !== before || existsSync(MARKER) || audit().length !== auditBefore) F("R9f", `--dry-run --json wrote (${want}): exit ${r.status}, ${r.stdout.slice(0, 120)}, config ${sha(CONFIG) === before ? "kept" : "changed"}, marker ${existsSync(MARKER) ? "written" : "absent"}, audit +${audit().length - auditBefore}`);
  }
  // A refusal is said, and nothing is written.
  await withoutKeyAsync(async () => {
    await CLI(["--users-agents", "off", "--yes"]);
    const before = sha(CONFIG);
    const auditBefore = audit().length;
    const r = await CLI(["--users-agents", "on", "--dry-run", "--json"]);
    if (r.status !== 1 || !r.stdout.includes("console_key_missing") || sha(CONFIG) !== before || audit().length !== auditBefore) F("R9f", `a refused --dry-run: exit ${r.status} ${r.stdout}, audit +${audit().length - auditBefore}`);
  });
  if ((await CLI(["--users-agents", "on", "--max-agents-per-user", "5", "--yes"])).status !== 0) F("R9f", "back on");
});

await group("R13", async () => {
  const keys = (entry) => Object.keys(entry ?? {}).sort().join(",");
  const pick = (action) => lastAudit(action);
  // Through the gateway's route.
  if ((await put({ enabled: false, maxAgentsPerUser: 5 })).status !== 200) F("R13", "the route turning off");
  if ((await put({ enabled: true, maxAgentsPerUser: 7 })).status !== 200) F("R13", "the route turning on");
  const routeJson = JSON.stringify(cfg().multiUser);
  const routeOn = pick("users_agents_turned_on");
  const routeCap = pick("users_agents_cap_changed");
  // Through the CLI.
  if ((await CLI(["--users-agents", "off", "--max-agents-per-user", "5", "--yes"])).status !== 0) F("R13", "the CLI turning off");
  if ((await CLI(["--users-agents", "on", "--max-agents-per-user", "7", "--yes"])).status !== 0) F("R13", "the CLI turning on");
  const cliJson = JSON.stringify(cfg().multiUser);
  const cliOn = pick("users_agents_turned_on");
  const cliCap = pick("users_agents_cap_changed");
  if (routeJson !== cliJson) F("R13", `the setting differs: route ${routeJson}, CLI ${cliJson}`);
  if (routeOn.source !== "console" || cliOn.source !== "cli") F("R13", "the sources");
  if (keys(routeOn) !== keys(cliOn) || keys(routeCap) !== keys(cliCap)) F("R13", `the CLI's audit line shape differs: ${keys(routeOn)} vs ${keys(cliOn)}; ${keys(routeCap)} vs ${keys(cliCap)}`);
});
JS

node "${UNIT_DIR}/smoke.mjs"
stop_gateway
SMOKE_REACHED_END=1
echo "Users agents switch smoke test passed."
