#!/usr/bin/env bash
# The Agents page's write routes (#674): POST /admin/agents, PATCH and DELETE /admin/agents/<id>, and the model rule on
# the raw config routes. Stub models only (three local stub providers); no Docker, no live model.
#   W1  create: 201 with the view, the entry as the gateway builds it (an explicit model, its own identity file, the
#       default agent's USER.md), "Admins only" by default, with no advanced-settings permission on a fresh install
#   W1b a change writes only the fields it names; other settings in the entry stay
#   W2  names: the rule (empty, too long, a line break, an invisible character) and unique in any case
#   W3  ids: made from the name; agent-<n>; "ua-", "options" and "new" refused; a key or folder in any case refused;
#       the raw config route refuses a new agent (or default agent) called "new", in any case
#   W4  fields: purpose, persona, pair ids, host-set fields, the identity (its refused characters, variation
#       selectors, marks either side of a line break), unknown or mistyped fields
#   W5  models: only the form's models (the install's list, a configured provider, the exact id); the model is locked
#       without confirmModelChange, and changing it is free for an Admin and audited with both ids
#   W6  who can use it: "Everyone" needs the permission (list unset and set); "Admins only" fills the list and leaves the
#       others as they were; the same access is no change; the default agent's access is fixed
#   W7  etags: strong If-Match required; a stale one refused; a rename changes the agent's etag, not the config's; the
#       etag is compared under the lock (two changes in process); the lock: five changes in process, built with the
#       gateway's own lock binding (admin-write-lock.ts) and held inside the read-check-write section until all five
#       reach it, and a check of index.ts's text: the write route hands the routes the deps that binding builds, and
#       index.ts has no admin write lock of its own (a text check, not a proof about what runs)
#   W8  rename: the title line only; a pending file stays pending under its new name; /admin/status shows it; a file set
#       on the host (outside agents/, through a link, a link anywhere below agents/, a file that isn't an agent's
#       IDENTITY.md, or none) is refused
#   W9  identity at create: starter (formed) or formation (pending, with the forming line); the formation prompt seeds
#       the given name, never the onboarding name seed; activation keeps the name; a named title alone is formed
#   W10 remove: refusals (default, the connectors' agent, a running turn); every list cleared and kept as []; the
#       agent's own folder and formation record moved; shared, linked or host-set files left; nothing else written;
#       the removal recorded; the same name made again forms again
#   W11 the raw routes: a model outside the list refused on both keys; clearing and aliases; a new agent with no model
#   W12 audit: one line per write, ids only; every refusal audited with its code
#   W13 order and the other refusals: the config unreadable, the etag before the fields, unknown ids, empty changes,
#       methods; every documented code was seen
#   W14 the doctor names agents left out of a set routing.nonOwnerAgents
#   W15 the admin gate on the write routes; every code seen is in docs/gateway/API_REFERENCE.md
#   W16 agent ids that differ only in letter case: no write adds one; the doctor names a pair; neither is renamed or
#       removed (the view says why), so agents/default and agents/victim stay as they are
#   W16b only on a disk that ignores case (NOT APPLICABLE elsewhere): another agent's path spelled in another case
#       keeps a folder in place; folded twins ("aſsistant", "ﬁle", "ß") never move, read or take another agent's folder:
#       a twin's chat sees no other agent's pending identity; a rename never writes through a folder spelled another way
#   W16d only on a disk that ignores case: a folder is told by the disk's identity of it, not a real path's spelling
#       (Linux's realpath keeps the given case): a removal leaves a folder another agent's path spells in another case,
#       and a path that spells the agents folder Agents, or a folder below it through a link named agents, is refused
#   W16c Unicode forms (NFD and NFC): an agent whose folder is stored in the other form is never moved by a removal
#   W17 configured identity and user paths go through one resolver (any disk): a hand-made twin whose identityPath
#       spells another agent's folder in another case forms nothing, claims no record and activates nothing; the
#       doctor names it; a path through a link into the agents folder is never renamed or read through
#   W18 an agents folder that can't be read refuses a create at once (409 id_taken), and the gateway keeps answering;
#       a rename through a folder below it that can't be listed is refused (N/A as root); W19 the agent-<n> ids stop at agent-1000
#   W20 only the resolver resolves identityPath and userPath (check-agent-file-paths), and the check fires on a copy
#       with a planted reader of each form; a Promise's resolve and a literal undefined aren't path calls or names, and
#       node:path's relative under another name and node:path's join from a destructured await import are (T1 to T4, #862)
#   W21 a path outside the agent's folder (absolute, or with ..) still loads and the doctor names it; a create never
#       copies one (it notes the new agent has no owner profile); the raw routes take none
#   P1-P9 talking to other agents, as plan section 7.5 lists them; P10 and P11 a list emptied by pair changes; P12 the
#       runtime: an agent whose mayAsk is [] asks no one, and one with none set follows the install
# The disk is the oracle: W16b, W16c and W16d build the twins on the disk this run's TMPDIR is on.
# Binds the gateway on port base+137 and the stubs on base+138, base+139 and base+145. Failures print "FAIL <id>: ...".
# AG2_CONTINUE=1 records every failing check and goes on (the mutation check reads which ones failed). Synthetic keys only.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The processes listening on a port, through lsof or ss; on a host with neither the smoke stops here, saying so (#705).
source "${SCRIPT_DIR}/lib/port-listeners.sh"
port_listeners_require
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-agents-write.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 137))"
cleanup() {
  for pid in ${gateway_pid:-} ${alpha_pid:-} ${beta_pid:-} ${gamma_pid:-} ${slow_chat_pid:-}; do kill "${pid}" >/dev/null 2>&1 || true; done
  # W18 makes the agents folder unreadable; a run stopped there still removes everything.
  chmod 755 "${TEMP_RUNTIME}/mindstone/agents" "${TEMP_RUNTIME}/mindstone/agents/research_bot" 2>/dev/null || true
  rm -rf "${TEMP_RUNTIME}"
}
# The exit status survives the cleanup, and a run that never reached its end exits 1 even when bash reports 0 (bash
# 3.2 can exit 0 from a script it stopped part way), so a stop part way is never read as a pass.
completed=""
trap 'status=$?; cleanup; [[ ${status} -ne 0 || -n "${completed}" ]] || status=1; exit "${status}"' EXIT
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}" PROJECT_ROOT
cd "${PROJECT_ROOT}"
echo "== Agents write API smoke test =="
[[ -n "${SMOKE_SKIP_BUILD:-}" ]] || npm run build:mindstone
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
DATA="${TEMP_RUNTIME}/mindstone"
CONFIG="${DATA}/config.json"
PERMS="${DATA}/admin/permissions.json"
AUDIT="${DATA}/admin/audit.jsonl"
BODY="${TEMP_RUNTIME}/body.json"
CODES="${TEMP_RUNTIME}/codes.txt"
BODIES="${TEMP_RUNTIME}/model-bodies.jsonl"
OUTSIDE="${TEMP_RUNTIME}/outside"
: >"${CODES}"
export DATA CONFIG BODY CODES OUTSIDE
checks=0
failed=""
fail() {
  echo "FAIL $1: $2" >&2
  # A setup failure always stops the run: nothing after it would mean anything.
  if [[ -n "${AG2_CONTINUE:-}" && "$1" != setup ]]; then failed="${failed} $1"; return 0; fi
  [[ -s "${BODY}" ]] && echo "  last body: $(head -c 800 "${BODY}")" >&2
  tail -n 15 "${TEMP_RUNTIME}/gateway.log" >&2 2>/dev/null || true
  exit 1
}
pass() { checks=$((checks + 1)); }

# --- Stub providers on fixed ports: alpha and beta answer at once; gamma holds each answer until a file exists. ---
start_stub() {
  STUB_OPENAI_PORT="$3" STUB_OPENAI_SENTINEL="$2" STUB_OPENAI_RECORD_BODIES="${BODIES}" node "${PROJECT_ROOT}/scripts/stub-openai-server.mjs" >"${TEMP_RUNTIME}/$1.json" &
  echo $!
}
alpha_pid="$(start_stub alpha ALPHA-ANSWERED "$((SMOKE_PORT_BASE + 138))")"
beta_pid="$(start_stub beta BETA-ANSWERED "$((SMOKE_PORT_BASE + 139))")"
export RELEASE_FILE="${TEMP_RUNTIME}/release-gamma" GAMMA_PORT="$((SMOKE_PORT_BASE + 145))"
cat >"${TEMP_RUNTIME}/slow-stub.mjs" <<'JS'
// A model stub that holds each chat answer until RELEASE_FILE exists (at most 60 s), so a turn stays running.
import { existsSync } from "node:fs";
import { createServer } from "node:http";
const server = createServer((req, res) => {
  let body = "";
  req.on("data", (chunk) => { body += chunk; });
  req.on("end", async () => {
    if (req.method === "GET" && req.url?.startsWith("/v1/models")) {
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ object: "list", data: [{ id: "stub-model", object: "model", owned_by: "stub" }] }));
      return;
    }
    for (let waited = 0; waited < 600 && !existsSync(process.env.RELEASE_FILE); waited += 1) await new Promise((r) => setTimeout(r, 100));
    let parsed = {};
    try { parsed = JSON.parse(body || "{}"); } catch {}
    const base = { id: "chatcmpl-slow", object: "chat.completion.chunk", created: Math.floor(Date.now() / 1000), model: parsed.model ?? "stub-model" };
    if (parsed.stream) {
      res.writeHead(200, { "content-type": "text/event-stream" });
      for (const chunk of [
        { ...base, choices: [{ index: 0, delta: { role: "assistant", content: "GAMMA-ANSWERED" }, finish_reason: null }] },
        { ...base, choices: [{ index: 0, delta: {}, finish_reason: "stop" }] },
      ]) res.write(`data: ${JSON.stringify(chunk)}\n\n`);
      res.end("data: [DONE]\n\n");
      return;
    }
    res.writeHead(200, { "content-type": "application/json" });
    res.end(JSON.stringify({ ...base, object: "chat.completion", choices: [{ index: 0, message: { role: "assistant", content: "GAMMA-ANSWERED" }, finish_reason: "stop" }] }));
  });
});
server.listen(Number(process.env.GAMMA_PORT), "127.0.0.1", () => console.log(JSON.stringify({ port: server.address().port })));
JS
node "${TEMP_RUNTIME}/slow-stub.mjs" >"${TEMP_RUNTIME}/gamma.json" &
gamma_pid=$!
for _ in $(seq 1 50); do [[ -s "${TEMP_RUNTIME}/alpha.json" && -s "${TEMP_RUNTIME}/beta.json" && -s "${TEMP_RUNTIME}/gamma.json" ]] && break; sleep 0.1; done
[[ -s "${TEMP_RUNTIME}/alpha.json" && -s "${TEMP_RUNTIME}/beta.json" && -s "${TEMP_RUNTIME}/gamma.json" ]] || fail setup "the stub providers did not start (ports base+138, +139, +145)"
export ALPHA_URL="http://127.0.0.1:$((SMOKE_PORT_BASE + 138))/v1" BETA_URL="http://127.0.0.1:$((SMOKE_PORT_BASE + 139))/v1" GAMMA_URL="http://127.0.0.1:${GAMMA_PORT}/v1"
node --input-type=module -e '
import { upsertIsolatedProvider } from "./packages/mindstone-core/dist/index.js";
const agentDir = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/pi-agent`;
const providers = [
  ["alpha", process.env.ALPHA_URL, { id: "stub-model", contextWindow: 65600, input: ["text", "image"] }],
  ["beta", process.env.BETA_URL, { id: "stub-model", contextWindow: 130000, input: ["text"] }],
  ["gamma", process.env.GAMMA_URL, { id: "stub-model", contextWindow: 32000 }],
];
for (const [id, url, model] of providers) {
  const result = upsertIsolatedProvider(agentDir, id, { name: id, baseUrl: url, api: "openai-completions", apiKey: `${id}-synthetic-key`, models: [model] });
  if (!result.wrote) { console.error(`registering ${id} failed: ${result.error ?? "unknown"}`); process.exit(1); }
}' || fail setup "the stub providers were not registered"

# --- Signed requests (#394): the Console's test key pair, made here; every request that names a user is signed. ---
AG2_IDENTITY_KEYS="$(node --input-type=module -e 'import { generateIdentityKeys } from "./scripts/lib/sign-identity.mjs"; console.log(JSON.stringify(generateIdentityKeys()));')"
export AG2_IDENTITY_KEYS GATEWAY_BASE="http://127.0.0.1:${GATEWAY_PORT}"
cat >"${TEMP_RUNTIME}/call.mjs" <<'JS'
// call.mjs METHOD PATH [BODY] [ROLE] [USER]: the status on stdout, the body in $BODY, a refusal's code appended to $CODES.
// IFM sets If-Match; CONV names a Console conversation. ROLE "none" sends no identity; "noadmin" sends no admin credential.
import { appendFileSync, writeFileSync } from "node:fs";
const { signedHeaders } = await import(`${process.env.PROJECT_ROOT}/scripts/lib/sign-identity.mjs`);
const [method, target, bodyArg = "", role = "admin", user = "smoke-admin"] = process.argv.slice(2);
const body = bodyArg === "" || method === "GET" || method === "HEAD" ? undefined : bodyArg;
const headers = { authorization: "Bearer agents-smoke-token", "content-type": "application/json" };
if (process.env.IFM) headers["if-match"] = process.env.IFM;
if (role !== "noadmin") headers["x-mindstone-admin-token"] = "agents-smoke-admin-credential";
if (role !== "none") {
  const identity = { "x-mindstone-user-id": user, "x-mindstone-user-role": role === "noadmin" ? "admin" : role };
  // A Console conversation (CONV): identity formation runs only in one.
  if (process.env.CONV) identity["x-mindstone-conversation-id"] = process.env.CONV;
  const chat = target.split("?")[0] === "/v1/chat/completions" || target.split("?")[0] === "/v1/models";
  const scope = chat ? { scope: "chat", model: body ? JSON.parse(body).model ?? null : null } : { scope: "request", method, target, body: body ?? null };
  Object.assign(headers, signedHeaders({ privateKey: JSON.parse(process.env.AG2_IDENTITY_KEYS).privateKey, headers: identity, ...scope }));
}
// CALL_TIMEOUT_MS: a call given no answer in time prints "no-answer" with an empty body (W18: a hang is a failed check).
let response;
try {
  response = await fetch(`${process.env.GATEWAY_BASE}${target}`, { method, headers, body, ...(process.env.CALL_TIMEOUT_MS ? { signal: AbortSignal.timeout(Number(process.env.CALL_TIMEOUT_MS)) } : {}) });
} catch (error) {
  if (!process.env.CALL_TIMEOUT_MS) throw error;
  writeFileSync(process.env.BODY, "");
  console.log("no-answer");
  process.exit(0);
}
const text = await response.text();
writeFileSync(process.env.BODY, text);
try { const parsed = JSON.parse(text); if (parsed && parsed.ok === false && typeof parsed.code === "string" && target.startsWith("/admin/agents")) appendFileSync(process.env.CODES, `${parsed.code} ${response.status}\n`); } catch {}
console.log(response.status);
JS
call() { node "${TEMP_RUNTIME}/call.mjs" "$@"; }
# js <expr over b, the parsed body; v(id) is one agent's view when b lists them>
js() { node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); const v=(id)=>(b.agents??[]).find((a)=>a.id===id); process.exit(eval(process.argv[2])?0:1)' "${BODY}" "$1"; }
# cfg <expr over c, the config on disk>
cfg() { node -e 'const c=JSON.parse(require("fs").readFileSync(process.env.CONFIG,"utf8")); process.exit(eval(process.argv[1])?0:1)' "$1"; }
edit() {
  EDIT="$1" node -e '
const fs = require("fs"); const p = process.env.CONFIG;
const c = JSON.parse(fs.readFileSync(p, "utf8")); eval(process.env.EDIT); fs.writeFileSync(p, JSON.stringify(c, null, 2));'
}
agents() { [[ "$(call GET /admin/agents)" == 200 ]] || fail "$1" "GET /admin/agents did not answer 200"; }
# etag <id>: the agent's etag now.
etag() { call GET /admin/agents >/dev/null; node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); process.stdout.write(b.agents.find((a)=>a.id===process.argv[2])?.etag ?? "none")' "${BODY}" "$1"; }
# patch <id> <body>: PATCH with the agent's current etag.
patch() { local tag; tag="$(etag "$1")"; IFM="${tag}" call PATCH "/admin/agents/$1" "$2"; }
remove() { local tag; tag="$(etag "$1")"; IFM="${tag}" call DELETE "/admin/agents/$1"; }
grant() { node -e 'require("fs").writeFileSync(process.argv[1], JSON.stringify({ advancedSettings: true, grantedBy: "smoke", grantedAt: new Date().toISOString(), expiresAt: new Date(Date.now() + 3600000).toISOString() }))' "${PERMS}"; }
ungrant() { printf '{"advancedSettings":false}\n' >"${PERMS}"; }
# expect <check> <status> <code or -> <what>: the last call's status and code.
expect() { local got="$1"; shift; local want="$1" code="$2" check="$3" what="$4"; [[ "${got}" == "${want}" ]] || { fail "${check}" "${what}: answered ${got}, not ${want}"; return 0; }; [[ "${code}" == "-" ]] || js "b.ok === false && b.code === \"${code}\"" || fail "${check}" "${what}: the code is not ${code}"; }
# A user's own model list (role user): the agents a regular user may address.
user_models() { call GET /v1/models '' user smoke-user >/dev/null; node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); process.stdout.write((b.data??[]).map((m)=>m.id).filter((id)=>id.startsWith("mindstone/")).sort().join(","))' "${BODY}"; }
chat() {
  CONV="conv-${1#mindstone/}-${RANDOM}${RANDOM}" call POST /v1/chat/completions "{\"model\":\"$1\",\"messages\":[{\"role\":\"user\",\"content\":\"$2\"}]}" >/dev/null
}

mkdir -p "${DATA}/agents/default" "${DATA}/agents/research_bot" "${DATA}/personas/scholar" "${DATA}/admin" "${OUTSIDE}"
cp "${DATA}/agents/default/IDENTITY.md" "${TEMP_RUNTIME}/installer-identity.md"
printf '# Scholar\n\nA careful scholar.\n' >"${DATA}/personas/scholar/PERSONA.md"
printf '{"name":"Scholar","description":"Reads closely."}\n' >"${DATA}/personas/scholar/metadata.json"
printf '["note-taking","citations"]\n' >"${DATA}/personas/scholar/skills.json"
[[ -f "${DATA}/agents/default/USER.md" ]] || printf '# User Context\n\nThe owner.\n' >"${DATA}/agents/default/USER.md"
BASE_EDIT='
c.gateway = { ...(c.gateway ?? {}), auth: { mode: "token", tokenEnv: "AG2_SMOKE_TOKEN" }, admin: { tokenEnv: "AG2_SMOKE_ADMIN" }, http: { chatCompletions: { enabled: true }, responses: { enabled: true } }, consoleIdentity: { publicKeys: [JSON.parse(process.env.AG2_IDENTITY_KEYS).publicKey] } };
c.routing = { mode: "pi-session", defaultAgentId: "default", defaultModel: "beta/stub-model", pi: { agentDir: process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/pi-agent" } };
c.memory = { ...(c.memory ?? {}), autoRecall: false };
c.onboarding = { identity: { mode: "defer", candidateName: "Ada", selectedAt: "2026-12-18T00:00:00.000Z" } };
delete c.multiUser;
c.agents = {
  default: { id: "default", identityPath: "agents/default/IDENTITY.md", userPath: "agents/default/USER.md", defaultModel: "beta/stub-model", description: "Answers first." },
  research_bot: { id: "research_bot", identityPath: "agents/research_bot/IDENTITY.md", defaultModel: "alpha/stub-model", description: "Finds sources.", persona: "scholar", contextWindowTokens: 65600 },
  handmade: { id: "handmade", description: "Made by hand." },
};'
# reset: the base fixture (config, identity files, no grant, nothing made or removed).
reset() {
  edit "${BASE_EDIT}"
  find "${DATA}/agents" -mindepth 1 -maxdepth 1 ! -name default ! -name research_bot -exec rm -rf {} +
  # A mutant may have removed an agent the fixture needs: its folder is made again.
  mkdir -p "${DATA}/agents/default" "${DATA}/agents/research_bot"
  cp "${TEMP_RUNTIME}/installer-identity.md" "${DATA}/agents/default/IDENTITY.md"
  printf '# Researcher\n\nResearcher finds sources.\n' >"${DATA}/agents/research_bot/IDENTITY.md"
  rm -rf "${DATA}/identity-formation" "${DATA}/admin/removed-agents.json" "${OUTSIDE}"
  mkdir -p "${OUTSIDE}"
  ungrant
}
reset

start_gateway() {
  env -i HOME="${HOME}" PATH="${PATH}" MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}" MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}" AG2_SMOKE_TOKEN="agents-smoke-token" AG2_SMOKE_ADMIN="agents-smoke-admin-credential" \
    ./scripts/start-gateway.sh >>"${TEMP_RUNTIME}/gateway.log" 2>&1 &
  gateway_pid=$!
  for _ in $(seq 1 60); do curl -sf "${GATEWAY_BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
  curl -sf "${GATEWAY_BASE}/health" >/dev/null 2>&1 || fail setup "the gateway did not start"
  # A request signature dated within 2 s of the gateway's start is refused as from before a restart (#394).
  sleep 3
}
# A gateway that stopped answering (W18) is killed by its PID, and the port is free again before a new one starts, so
# nothing of this run is left holding a port.
restart_gateway() {
  kill -9 "${gateway_pid}" >/dev/null 2>&1 || true
  wait "${gateway_pid}" 2>/dev/null || true
  local held=""
  for _ in $(seq 1 100); do
    held="$(port_listener_pids "${GATEWAY_PORT}")" || fail setup "can't tell whether port ${GATEWAY_PORT} is free after the gateway was killed"
    [[ -z "${held}" ]] && break
    sleep 0.1
  done
  [[ -z "${held}" ]] || fail setup "port ${GATEWAY_PORT} is still held after the gateway was killed (pid ${held})"
  start_gateway
}
start_gateway

STARTER='{"mode":"starter","text":"You are Research Lead. Finds and checks sources.\n# Not a title\n<!-- mindstone-identity: forming -->"}'

# --- W1: create ---
reset
USERS_BEFORE="$(user_models)"
status="$(call POST /admin/agents "{\"name\":\"Research Lead\",\"purpose\":\"Finds and checks sources.\",\"model\":\"alpha/stub-model\",\"identity\":${STARTER}}")"
expect "${status}" 201 - W1 "the first create on a fresh install, with no grant"
cp "${BODY}" "${TEMP_RUNTIME}/w1.json"
js 'b.ok === true && b.agent.id === "research-lead" && b.agent.name === "Research Lead" && b.agent.nameIsPlaceholder === false && b.agent.identity === "formed" && b.agent.purpose === "Finds and checks sources." && b.agent.access === "admins" && b.agent.model.id === "alpha/stub-model" && b.agent.model.follows === "own"' || fail W1 "the new agent's view is wrong"
cfg 'JSON.stringify(c.agents["research-lead"]) === JSON.stringify({ id: "research-lead", identityPath: "agents/research-lead/IDENTITY.md", userPath: "agents/default/USER.md", defaultModel: "alpha/stub-model", description: "Finds and checks sources." })' || fail W1 "the new entry is not the one the gateway builds: $(node -e 'console.log(JSON.stringify(JSON.parse(require("fs").readFileSync(process.env.CONFIG,"utf8")).agents["research-lead"]))')"
cfg 'JSON.stringify(c.routing.nonOwnerAgents) === JSON.stringify(["default", "research_bot", "handmade"])' || fail W1 "Admins only did not fill routing.nonOwnerAgents with the agents there before"
[[ "$(head -n 1 "${DATA}/agents/research-lead/IDENTITY.md")" == "# Research Lead" ]] || fail W1 "the identity file's title is not the name"
grep -qxF '\# Not a title' "${DATA}/agents/research-lead/IDENTITY.md" || fail W1 "a heading in the starter text was not written as text"
grep -qF '<!-- mindstone-identity: forming -->' "${DATA}/agents/research-lead/IDENTITY.md" && fail W1 "the forming line in the starter text was written as the line itself"
[[ "$(user_models)" == "${USERS_BEFORE}" ]] || fail W1 "a User's agents changed with an Admins-only create: $(user_models) vs ${USERS_BEFORE}"
agents W1
node -e 'const fs=require("fs"); const a=JSON.parse(fs.readFileSync(process.argv[1],"utf8")).agents.find((x)=>x.id==="research-lead"); const w=JSON.parse(fs.readFileSync(process.argv[2],"utf8")).agent; process.exit(JSON.stringify(a)===JSON.stringify(w)?0:1)' "${BODY}" "${TEMP_RUNTIME}/w1.json" || fail W1 "the created view is not the listed one"
pass

# --- W1b: a change writes only what it names ---
status="$(patch research_bot '{"purpose":"Finds better sources."}')"
expect "${status}" 200 - W1b "a purpose change"
cfg 'JSON.stringify(c.agents.research_bot) === JSON.stringify({ id: "research_bot", identityPath: "agents/research_bot/IDENTITY.md", defaultModel: "alpha/stub-model", description: "Finds better sources.", persona: "scholar", contextWindowTokens: 65600 })' || fail W1b "a purpose change changed other settings in the entry"
status="$(patch research_bot '{"persona":null}')"
expect "${status}" 200 - W1b "clearing the persona"
cfg '!("persona" in c.agents.research_bot) && c.agents.research_bot.contextWindowTokens === 65600' || fail W1b "clearing the persona did not clear only it"
status="$(patch research_bot '{"persona":"scholar"}')"
expect "${status}" 200 - W1b "setting the persona"
js 'b.agent.persona && b.agent.persona.id === "scholar"' || fail W1b "the persona was not set"
pass

# --- W1c: create with every optional field ---
reset
grant
status="$(call POST /admin/agents '{"name":"Quiet One","purpose":"Keeps to itself.","model":"alpha/stub-model","identity":{"mode":"formation"},"talks":false,"askSelf":true,"persona":"scholar","access":"everyone","pairs":{"off":["handmade"]}}')"
expect "${status}" 201 - W1c "a create with talks off, askSelf, a persona and Everyone, with a grant"
ungrant
cfg 'const d = c.agents["quiet-one"].delegation; d.askable === false && Array.isArray(d.mayAsk) && d.mayAsk.length === 0 && d.askSelf === true' || fail W1c "talks off and askSelf were not written: $(node -e 'console.log(JSON.stringify(JSON.parse(require("fs").readFileSync(process.env.CONFIG,"utf8")).agents["quiet-one"]))')"
cfg 'c.agents["quiet-one"].persona === "scholar"' || fail W1c "the persona was not written"
cfg 'JSON.stringify(c.routing.nonOwnerAgents) === JSON.stringify(["default", "research_bot", "handmade", "quiet-one"])' || fail W1c "Everyone did not fill the list with every agent"
status="$(call POST /admin/agents '{"name":"Picky","purpose":"x","model":"alpha/stub-model","identity":{"mode":"formation"},"pairs":{"off":["handmade"]}}')"
expect "${status}" 201 - W1c "a create with one pair off"
agents W1c
js 'v("picky").pairView.find((p) => p.id === "handmade").state === "off" && v("picky").pairView.find((p) => p.id === "research_bot").state === "on"' || fail W1c "pairs.off on create did not turn only that pair off"
# pairs.off naming an agent that can't take pairs (askable false) is refused before anything is written: making an
# agent never rewrites that agent's own list. The state on disk is what proves it.
edit 'c.agents.handmade.delegation = { askable: false }'
CONFIG_HASH="$(shasum "${CONFIG}" | cut -d' ' -f1)"
AUDIT_BEFORE="$(wc -l <"${AUDIT}" 2>/dev/null || echo 0)"
status="$(call POST /admin/agents '{"name":"Intruder","purpose":"x","model":"alpha/stub-model","identity":{"mode":"formation"},"pairs":{"off":["handmade"]}}')"
expect "${status}" 409 pair_needs_switch W1c "pairs.off naming an agent that can't take pairs"
js 'b.field === "pairs"' || fail W1c "pair_needs_switch on create is not by the pairs field"
[[ ! -e "${DATA}/agents/intruder" ]] || fail W1c "a refused create left the folder agents/intruder"
[[ "$(shasum "${CONFIG}" | cut -d' ' -f1)" == "${CONFIG_HASH}" ]] || fail W1c "a refused create changed config.json"
! tail -n +"$((AUDIT_BEFORE + 1))" "${AUDIT}" | grep -q '"agent_created"' || fail W1c "a refused create is audited as a create"
pass

# --- W2: names ---
reset
for name in '""' '"   "' "\"$(printf 'x%.0s' $(seq 1 61))\"" '"two\nlines"' '"in​visible"' '42'; do
  status="$(call POST /admin/agents "{\"name\":${name},\"purpose\":\"x\",\"model\":\"alpha/stub-model\",\"identity\":{\"mode\":\"formation\"}}")"
  expect "${status}" 422 name_invalid W2 "the name ${name}"
  js 'b.field === "name"' || fail W2 "name_invalid is not by the name field"
done
status="$(call POST /admin/agents '{"name":" RESEARCHER ","purpose":"x","model":"alpha/stub-model","identity":{"mode":"formation"}}')"
expect "${status}" 409 name_taken W2 "a name another agent has, in another case"
for name in "MindStone Agent" "mindstone agent identity pending"; do
  status="$(call POST /admin/agents "{\"name\":\"${name}\",\"purpose\":\"x\",\"model\":\"alpha/stub-model\",\"identity\":{\"mode\":\"formation\"}}")"
  expect "${status}" 422 name_invalid W2 "setup's title ${name} as a name"
done
status="$(call POST /admin/agents "{\"name\":\"$(printf 'y%.0s' $(seq 1 60))\",\"purpose\":\"x\",\"model\":\"alpha/stub-model\",\"identity\":{\"mode\":\"formation\"}}")"
expect "${status}" 201 - W2 "the control: a 60-character name"
patch default '{"name":"Sage"}' >/dev/null
status="$(patch research_bot '{"name":"sage"}')"
expect "${status}" 409 name_taken W2 "renaming to another agent's name in another case"
status="$(patch research_bot '{"name":"Researcher"}')"
expect "${status}" 200 - W2 "renaming to its own name"
pass

# --- W3: ids ---
reset
status="$(call POST /admin/agents '{"name":"Research Bot!","purpose":"x","model":"alpha/stub-model","identity":{"mode":"formation"}}')"
expect "${status}" 201 - W3 "a name with punctuation"
js 'b.agent.id === "research-bot"' || fail W3 "the id is not research-bot"
status="$(call POST /admin/agents '{"name":"日本","purpose":"x","model":"alpha/stub-model","identity":{"mode":"formation"}}')"
expect "${status}" 201 - W3 "a name with no letters for an id"
js 'b.agent.id === "agent-1"' || fail W3 "the first fallback id is not agent-1"
status="$(call POST /admin/agents '{"name":"日本語","purpose":"x","model":"alpha/stub-model","identity":{"mode":"formation"}}')"
js 'b.agent && b.agent.id === "agent-2"' || fail W3 "the second fallback id is not agent-2"
for name in "UA Helper" "Options" "new" "NEW"; do
  status="$(call POST /admin/agents "{\"name\":\"${name}\",\"purpose\":\"x\",\"model\":\"alpha/stub-model\",\"identity\":{\"mode\":\"formation\"}}")"
  expect "${status}" 422 reserved_id W3 "the name ${name}"
  if [[ "${name}" == "UA Helper" ]]; then
    js '/kept for Users\u0027 agents/.test(b.error)' || fail W3 "the ua- refusal doesn't say the prefix is kept for Users' agents"
  else
    js '/uses as a route/.test(b.error)' || fail W3 "the ${name} refusal doesn't say the id is a route"
  fi
done
edit 'c.agents["Team-Lead"] = { id: "Team-Lead", defaultModel: "alpha/stub-model" }'
status="$(call POST /admin/agents '{"name":"Team Lead","purpose":"x","model":"alpha/stub-model","identity":{"mode":"formation"}}')"
expect "${status}" 409 id_taken W3 "an id a key has in another case"
mkdir -p "${DATA}/agents/SCOUT"
status="$(call POST /admin/agents '{"name":"Scout","purpose":"x","model":"alpha/stub-model","identity":{"mode":"formation"}}')"
expect "${status}" 409 id_taken W3 "an id a folder has in another case"
js '/a folder in agents\/ already has/.test(b.error)' || fail W3 "the folder refusal is not the id rule's (the folder was found only when it was made)"
[[ -z "$(ls "${DATA}/agents/SCOUT")" ]] || fail W3 "the refused create wrote into the existing folder"
# The raw config route refuses a new agent or default agent called "new", in any case, with or without the permission.
cp "${CONFIG}" "${TEMP_RUNTIME}/config-before-w3.json"
[[ "$(call PATCH /admin/config/agents '{"new":{"id":"new","defaultModel":"alpha/stub-model"}}')" == 422 ]] || fail W3 "a new agent called new was not refused"
[[ "$(call PATCH /admin/config/agents '{"New":{"id":"New","defaultModel":"alpha/stub-model"}}')" == 422 ]] || fail W3 "a new agent called New was not refused"
[[ "$(call PATCH /admin/config/routing '{"defaultAgentId":"NEW"}')" == 422 ]] || fail W3 "routing.defaultAgentId NEW was not refused"
grant
[[ "$(call PATCH /admin/config/agents '{"new":{"id":"new","defaultModel":"alpha/stub-model"}}')" == 422 ]] || fail W3 "a new agent called new was not refused with advanced settings"
ungrant
cmp -s "${CONFIG}" "${TEMP_RUNTIME}/config-before-w3.json" || fail W3 "a refused change was written"
[[ "$(call PATCH /admin/config/agents '{"newbie":{"id":"newbie","defaultModel":"alpha/stub-model"}}')" == 200 ]] || fail W3 "the control (a new agent newbie) was refused"
# New ids are lowercase ASCII on every write path (new keys only): a capital letter or a letter outside ASCII is refused
# on both raw routes, with or without the permission; an id already in the config still saves, and may be the default.
cp "${CONFIG}" "${TEMP_RUNTIME}/config-before-w3b.json"
for change in '{"Fresh":{"id":"Fresh","defaultModel":"alpha/stub-model"}}' '{"fr\u00e9d":{"id":"fr\u00e9d","defaultModel":"alpha/stub-model"}}' '{"a\u017fsistant":{"id":"a\u017fsistant","defaultModel":"alpha/stub-model"}}'; do
  status="$(call PATCH /admin/config/agents "${change}")"
  [[ "${status}" == 422 ]] && js '/lowercase ASCII/.test(JSON.stringify(b))' || fail W3 "the raw route took the new id in ${change} (${status})"
done
[[ "$(call PATCH /admin/config/routing '{"defaultAgentId":"Fresh"}')" == 422 ]] && js '/lowercase ASCII/.test(JSON.stringify(b))' || fail W3 "routing.defaultAgentId took a new id with a capital letter"
grant
[[ "$(call PATCH /admin/config/agents '{"Fresh":{"id":"Fresh","defaultModel":"alpha/stub-model"}}')" == 422 ]] || fail W3 "a new id with a capital letter was taken with advanced settings"
ungrant
cmp -s "${CONFIG}" "${TEMP_RUNTIME}/config-before-w3b.json" || fail W3 "a refused id was written"
[[ "$(call PATCH /admin/config/agents '{"Team-Lead":{"description":"Leads the team."}}')" == 200 ]] || fail W3 "an id already in the config (Team-Lead) no longer saves"
grant
[[ "$(call PATCH /admin/config/routing '{"defaultAgentId":"Team-Lead"}')" == 200 ]] || fail W3 "an agent already in the config (Team-Lead) can't be made the default"
ungrant
edit 'c.routing.defaultAgentId = "default"'
pass

# --- W16a: case twins are never written, and neither of a pair is renamed or removed ---
reset
cp "${CONFIG}" "${TEMP_RUNTIME}/config-before-w16.json"
for change in '{"Default":{"id":"Default","defaultModel":"alpha/stub-model"}}' '{"RESEARCH_BOT":{"id":"RESEARCH_BOT","defaultModel":"alpha/stub-model"}}'; do
  status="$(call PATCH /admin/config/agents "${change}")"
  [[ "${status}" == 422 ]] && js '/differ only in letter case/.test(JSON.stringify(b))' || fail W16 "the raw route took a case twin ${change} (${status})"
done
grant
[[ "$(call PATCH /admin/config/agents '{"Handmade":{"id":"Handmade","defaultModel":"alpha/stub-model"}}')" == 422 ]] || fail W16 "the raw route took a case twin with advanced settings"
[[ "$(call PATCH /admin/config/routing '{"defaultAgentId":"DEFAULT"}')" == 422 ]] || fail W16 "routing.defaultAgentId took a case twin of default"
ungrant
cmp -s "${CONFIG}" "${TEMP_RUNTIME}/config-before-w16.json" || fail W16 "a refused twin was written"
# A lowercase ASCII id (which the id rule takes) that is a case twin of a key made by hand is refused for the twin.
edit 'c.agents.Helper = { id: "Helper", defaultModel: "alpha/stub-model" }'
cp "${CONFIG}" "${TEMP_RUNTIME}/config-before-w16b.json"
status="$(call PATCH /admin/config/agents '{"helper":{"id":"helper","defaultModel":"alpha/stub-model"}}')"
[[ "${status}" == 422 ]] && js '/differ only in letter case/.test(JSON.stringify(b))' || fail W16 "the raw route took helper, a case twin of Helper (${status})"
grant
status="$(call PATCH /admin/config/routing '{"defaultAgentId":"helper"}')"
[[ "${status}" == 422 ]] && js '/differ only in letter case/.test(JSON.stringify(b))' || fail W16 "routing.defaultAgentId took helper, a case twin of Helper (${status})"
ungrant
cmp -s "${CONFIG}" "${TEMP_RUNTIME}/config-before-w16b.json" || fail W16 "a refused lowercase twin was written"
edit 'delete c.agents.Helper' 
# A config that already has a pair (made by hand) loads and runs; the doctor names it; neither agent is renamed or removed.
mkdir -p "${DATA}/agents/victim"
printf '# Victim\n\nStays put.\n' >"${DATA}/agents/victim/IDENTITY.md"
cp "${DATA}/agents/default/IDENTITY.md" "${TEMP_RUNTIME}/w16-default.md"
cp "${DATA}/agents/default/USER.md" "${TEMP_RUNTIME}/w16-user.md"
edit 'c.agents.Default = { id: "Default", identityPath: "agents/Default/IDENTITY.md", userPath: "agents/Default/USER.md", defaultModel: "alpha/stub-model" }; c.agents.victim = { id: "victim", identityPath: "agents/victim/IDENTITY.md", defaultModel: "alpha/stub-model" }; c.agents.VICTIM = { id: "VICTIM", identityPath: "agents/VICTIM/IDENTITY.md", defaultModel: "alpha/stub-model" }'
agents W16
[[ "$(call GET /admin/doctor)" == 200 ]] && node -e 'const r=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).report; const c=r.checks.find((x)=>x.id==="config.agentIds.caseTwins"); const text=c ? Object.values(c).join(" ") : ""; process.exit(c && c.severity === "warn" && /"default" and "Default"/.test(text) && /"victim" and "VICTIM"/.test(text) ? 0 : 1)' "${BODY}" || fail W16 "the doctor does not name both case-twin pairs"
agents W16
js '["Default", "VICTIM", "victim"].every((id) => v(id).removable.ok === false && v(id).removable.reason === "case_twin")' || fail W16 "an agent of a case-twin pair is not shown as not removable for case_twin"
for id in Default VICTIM victim; do
  status="$(remove "${id}")"; expect "${status}" 409 case_twin W16 "removing ${id}, one of a case-twin pair"
  js "new RegExp('\"(Default|default|VICTIM|victim)\"').test(b.error)" || fail W16 "the case_twin refusal for ${id} does not name the other id"
  status="$(patch "${id}" '{"name":"Twin Renamed"}')"; expect "${status}" 409 case_twin W16 "renaming ${id}, one of a case-twin pair"
done
cmp -s "${DATA}/agents/default/IDENTITY.md" "${TEMP_RUNTIME}/w16-default.md" && cmp -s "${DATA}/agents/default/USER.md" "${TEMP_RUNTIME}/w16-user.md" && [[ "$(cat "${DATA}/agents/victim/IDENTITY.md")" == "$(printf '# Victim\n\nStays put.')" ]] || fail W16 "a refused twin write changed agents/default or agents/victim"
pass

# --- W16b: on a disk that ignores case, every lookup of an agent's folder is by its exact name (the disk is the oracle) ---
# The probe is this run's own folder: on a case-sensitive disk none of this can happen, and W16b is NOT APPLICABLE.
: >"${TEMP_RUNTIME}/case-probe"
enc() { node -e 'process.stdout.write(encodeURIComponent(process.argv[1]))' "$1"; }
# tree_of <folders in agents/>: each file's hash; a folder that has gone lists nothing (never a stop).
tree_of() { (cd "${DATA}/agents" && find "$@" -type f -exec shasum {} + 2>/dev/null | sort) || true; }
if [[ -e "${TEMP_RUNTIME}/CASE-PROBE" ]]; then
  # Another agent's identityPath spells this agent's folder in another case (its removal is W16d).
  reset
  printf '# Bob\n\nBob lives here.\n' >"${DATA}/agents/research_bot/BOB.md"
  edit 'c.agents.bob = { id: "bob", identityPath: "agents/Research_Bot/BOB.md", defaultModel: "alpha/stub-model" }'
  # A rename never writes through a folder its path spells another way (the folder's own name is the configured one).
  cp "${DATA}/agents/research_bot/BOB.md" "${TEMP_RUNTIME}/bob-before.md"
  status="$(patch bob '{"name":"Robert"}')"; expect "${status}" 422 identity_host_set W16b "renaming an agent whose path spells its folder in another case"
  cmp -s "${DATA}/agents/research_bot/BOB.md" "${TEMP_RUNTIME}/bob-before.md" || fail W16b "a rename wrote through a folder spelled in another case"
  # Folded twins: each pair is two agents the config tells apart, whose folder names this disk folds into one. The
  # real agent has its folder (and a pending identity); the twin has none of its own.
  reset
  mkdir -p "${DATA}/agents/assistant" "${DATA}/agents/file" "${DATA}/agents/ss" "${DATA}/agents/$(printf '\xc5\xbfcout')"
  printf '# Secret Keeper\n\n<!-- mindstone-identity: forming -->\n\nYou are Secret Keeper.\n' >"${DATA}/agents/assistant/IDENTITY.md"
  printf '# File Keeper\n\nKeeps files.\n' >"${DATA}/agents/file/IDENTITY.md"
  printf '# Double S\n\nTwo letters.\n' >"${DATA}/agents/ss/IDENTITY.md"
  edit 'for (const id of ["assistant", "aſsistant", "file", "ﬁle", "ss", "ß"]) c.agents[id] = { id, defaultModel: "alpha/stub-model" }'
  tree_of assistant file ss >"${TEMP_RUNTIME}/twins-before.txt"
  agents W16b
  js 'v("aſsistant").identity === "missing" && v("assistant").identity === "pending"' || fail W16b "the view reads another agent's folder for a twin's identity: $(node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); console.log(b.agents.map((a)=>a.id+":"+a.identity).join(" "))' "${BODY}")"
  # A twin's first chat runs no formation, and never reads the other agent's pending identity. A signed Console chat
  # names its agent as mindstone/<id> in ASCII only, so the twin that can reach a chat is the ASCII case twin "Assistant"
  # (made by hand; the config's twin rule refuses only new ones): agents/Assistant/ opens agents/assistant/ here.
  edit 'c.agents.Assistant = { id: "Assistant", defaultModel: "alpha/stub-model" }'
  : >"${BODIES}"
  chat mindstone/Assistant "hello"
  [[ -s "${BODIES}" ]] || fail W16b "the control: the twin's chat never reached the model"
  grep -qF 'Secret Keeper' "${BODIES}" && fail W16b "a twin's chat read another agent's pending identity (Assistant saw assistant's)"
  edit 'delete c.agents.Assistant'
  : >"${BODIES}"
  chat mindstone/assistant "hello"
  grep -qF 'Name (fixed, given by the owner): Secret Keeper' "${BODIES}" || fail W16b "the control: assistant's own chat does not form around its pending identity"
  # Removing each twin moves nothing: the folder the disk opens under its id is another agent's.
  for id in $'a\xc5\xbfsistant' $'\xef\xac\x81le' $'\xc3\x9f'; do
    tag="$(etag "${id}")"
    status="$(IFM="${tag}" call DELETE "/admin/agents/$(enc "${id}")")"; expect "${status}" 200 - W16b "removing the twin ${id}"
    # The disk first: the other agents' files are where they were, and nothing went to agents/.removed.
    tree_of assistant file ss >"${TEMP_RUNTIME}/twins-after.txt"
    cmp -s "${TEMP_RUNTIME}/twins-before.txt" "${TEMP_RUNTIME}/twins-after.txt" && [[ -z "$(ls -A "${DATA}/agents/.removed" 2>/dev/null)" ]] || fail W16b "removing the twin ${id} moved another agent's files: $(diff "${TEMP_RUNTIME}/twins-before.txt" "${TEMP_RUNTIME}/twins-after.txt" | head -2 | tr '\n' ' ')"
    js 'b.kept.identity === "left" && typeof b.note === "string"' || fail W16b "removing the twin ${id} is not reported left"
  done
  # A new agent's id is taken by a folder the disk opens under it (stored as "ſcout"), found before anything is made.
  status="$(call POST /admin/agents '{"name":"Scout","purpose":"x","model":"alpha/stub-model","identity":{"mode":"formation"}}')"; expect "${status}" 409 id_taken W16b "a name whose id a folded folder (ſcout) takes"
  js '/a folder in agents\/ already has/.test(b.error)' || fail W16b "the folded folder was found only when the new folder was made"
  [[ -z "$(ls -A "${DATA}/agents/$(printf '\xc5\xbfcout')")" ]] || fail W16b "the refused create wrote into the folded folder"
  # Configured paths go through the same resolver (W17 has the parts that hold on any disk). A hand-made ASCII twin
  # whose identityPath spells another agent's folder in another case reads nothing of that agent: not its pending
  # identity (formation), not its formed one (the identity loader), not its name or state (the view).
  reset
  mkdir -p "${DATA}/agents/assistant"
  printf '# Secret Keeper\n\n<!-- mindstone-identity: forming -->\n\nYou are Secret Keeper.\n' >"${DATA}/agents/assistant/IDENTITY.md"
  edit 'c.agents.assistant = { id: "assistant", identityPath: "agents/assistant/IDENTITY.md", defaultModel: "alpha/stub-model" }; c.agents.Assistant = { id: "Assistant", identityPath: "agents/Assistant/IDENTITY.md", defaultModel: "alpha/stub-model" }; c.agents.Research_Bot = { id: "Research_Bot", identityPath: "agents/Research_Bot/IDENTITY.md", defaultModel: "alpha/stub-model" }'
  : >"${BODIES}"
  chat mindstone/Assistant "hello"
  [[ -s "${BODIES}" ]] || fail W16b "the control: the configured twin's chat never reached the model"
  grep -qF 'Secret Keeper' "${BODIES}" && fail W16b "a twin's chat read another agent's pending identity through its configured identityPath"
  : >"${BODIES}"
  chat mindstone/Research_Bot "hello"
  [[ -s "${BODIES}" ]] || fail W16b "the control: Research_Bot's chat never reached the model"
  grep -qF 'Researcher finds sources' "${BODIES}" && fail W16b "the identity loader read another agent's identity through a configured path spelled in another case"
  agents W16b
  js 'v("Assistant").identity === "missing" && v("Research_Bot").identity === "missing" && v("Research_Bot").nameIsPlaceholder === true' || fail W16b "the view reads another agent's file through a configured path spelled in another case: $(node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); console.log(b.agents.map((a)=>a.id+":"+a.identity+":"+a.name).join(" "))' "${BODY}")"
  # Every folder below agents/ is named as the disk stores it, and a path that reaches the agents folder another way is
  # refused: a rename writes none of these (Nit-a), and each guard has a case only it refuses (Nit-b).
  reset
  mkdir -p "${DATA}/agents/research_bot/sub/deep"
  printf '# Bob\n\nBob lives deep.\n' >"${DATA}/agents/research_bot/sub/IDENTITY.md"
  printf '# Bob\n\nBob lives deeper.\n' >"${DATA}/agents/research_bot/sub/deep/IDENTITY.md"
  (cd "${DATA}/agents/research_bot" && find . -type f -exec shasum {} + | sort) >"${TEMP_RUNTIME}/bobs-before.txt"
  # Each an IDENTITY.md, so only the spelling refuses it (a rename writes no other file, W8).
  for path in agents/Research_Bot/sub/IDENTITY.md agents/research_bot/SUB/deep/IDENTITY.md AGENTS/Research_Bot/IDENTITY.md AGENTS/Research_Bot/sub/IDENTITY.md agents/../AGENTS/Research_Bot/sub/IDENTITY.md; do
    edit "c.agents.bob = { id: \"bob\", identityPath: \"${path}\", defaultModel: \"alpha/stub-model\" }"
    status="$(patch bob '{"name":"Robert"}')"; expect "${status}" 422 identity_host_set W16b "renaming bob, whose identityPath is ${path}"
  done
  (cd "${DATA}/agents/research_bot" && find . -type f -exec shasum {} + | sort) >"${TEMP_RUNTIME}/bobs-after.txt"
  cmp -s "${TEMP_RUNTIME}/bobs-before.txt" "${TEMP_RUNTIME}/bobs-after.txt" || fail W16b "a rename wrote through a folder spelled another way: $(diff "${TEMP_RUNTIME}/bobs-before.txt" "${TEMP_RUNTIME}/bobs-after.txt" | head -2 | tr '\n' ' ')"
  # Setup's files for a folded default id (aſsistant) beside another agent's folder (assistant): nothing is written
  # there. Only the disk's own folding (lstat) can see this pair; the listing rule alone takes it as missing.
  node --input-type=module -e '
import { mkdirSync, readdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { writeOnboardingIdentityScaffold } from "./packages/mindstone-core/dist/index.js";
const root = join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, "s2b");
mkdirSync(join(root, "agents", "assistant"), { recursive: true });
writeFileSync(join(root, "agents", "assistant", "IDENTITY.md"), "# Assistant\n\nThe real one.\n");
const configPath = join(root, "config.json");
const config = { routing: { defaultAgentId: "a\u017Fsistant" }, agents: { "a\u017Fsistant": { id: "a\u017Fsistant" }, assistant: { id: "assistant", identityPath: "agents/assistant/IDENTITY.md" } }, onboarding: { identity: { mode: "defer", selectedAt: "2026-12-18T00:00:00.000Z" } } };
writeFileSync(configPath, JSON.stringify(config));
let threw = false;
try { writeOnboardingIdentityScaffold({ config, configPath, createdBy: "smoke" }); } catch { threw = true; }
const held = readdirSync(join(root, "agents", "assistant")).sort().join(",");
if (!threw || held !== "IDENTITY.md") { console.error(`threw=${threw} assistant holds: ${held}`); process.exit(1); }' || fail W16b "setup wrote a folded default agent's files into another agent's folder (aſsistant beside assistant)"
  # Another agent's path names a link in the folder, spelling the folder in another case: only the folders the path
  # names show it is in the folder (the link's real path is elsewhere), and each is told by the disk's identity of it.
  reset
  printf '# Pointed\n' >"${OUTSIDE}/POINTED.md"
  ln -s "${OUTSIDE}/POINTED.md" "${DATA}/agents/research_bot/pointer.md"
  edit 'c.agents.bob = { id: "bob", identityPath: "agents/Research_Bot/pointer.md", defaultModel: "alpha/stub-model" }'
  status="$(remove research_bot)"; expect "${status}" 200 - W16b "removing research_bot while bob's path names a link in it as Research_Bot/pointer.md"
  js 'b.kept.identity === "left"' || fail W16b "a folder holding another agent's link (its path spells the folder in another case) is not reported left"
  [[ -L "${DATA}/agents/research_bot/pointer.md" ]] || fail W16b "removing research_bot moved another agent's link (its path spells the folder Research_Bot)"
  pass
else
  echo "NOT APPLICABLE: W16b (this disk is case-sensitive)"
fi

# --- W16d: on a disk that ignores case, a folder is told by the disk's identity of it, never by a real path's spelling ---
# Linux's realpath(3) keeps the case a name is given in, even in a casefold folder (macOS gives each name as stored), so
# there a real path can name a folder another way. These hold on any disk that ignores case; the mutation check runs
# their mutants only where realpath keeps the given spelling.
if [[ -e "${TEMP_RUNTIME}/CASE-PROBE" ]]; then
  # Another agent's identityPath spells this agent's folder in another case: the folder is seen to hold that file, and
  # the removal leaves it.
  reset
  printf '# Bob\n\nBob lives here.\n' >"${DATA}/agents/research_bot/BOB.md"
  edit 'c.agents.bob = { id: "bob", identityPath: "agents/Research_Bot/BOB.md", defaultModel: "alpha/stub-model" }'
  status="$(remove research_bot)"; expect "${status}" 200 - W16d "removing research_bot while bob's path names its folder as Research_Bot"
  js 'b.kept.identity === "left"' || fail W16d "a folder holding another agent's file (named in another case) is not reported left"
  [[ -f "${DATA}/agents/research_bot/BOB.md" && -f "${DATA}/agents/research_bot/IDENTITY.md" ]] || fail W16d "removing research_bot moved bob's file (its path spells the folder Research_Bot)"
  # A path that spells the agents folder itself in another case reaches it another way: the view reads nothing there.
  reset
  printf '# Bob\n\nBob lives here.\n' >"${DATA}/agents/research_bot/BOB.md"
  edit 'c.agents.bob = { id: "bob", identityPath: "Agents/research_bot/BOB.md", defaultModel: "alpha/stub-model" }'
  agents W16d
  js 'v("bob").identity === "missing"' || fail W16d "the view reads bob's file through a path that spells the agents folder Agents: $(node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); console.log(b.agents.map((a)=>a.id+":"+a.identity).join(" "))' "${BODY}")"
  # A link named agents outside the config folder leads to the agents folder: a folder below it named in another case
  # through that link is refused (each folder is looked up by its exact name, whatever realpath gives).
  mkdir -p "${OUTSIDE}/far"
  ln -s "${DATA}/agents" "${OUTSIDE}/far/agents"
  TEMP_OUTSIDE="${OUTSIDE}" edit 'c.agents.bob = { id: "bob", identityPath: process.env.TEMP_OUTSIDE + "/far/agents/Research_Bot/BOB.md", defaultModel: "alpha/stub-model" }'
  agents W16d
  js 'v("bob").identity === "missing"' || fail W16d "the view reads bob's file through a link named agents and a folder named in another case: $(node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); console.log(b.agents.map((a)=>a.id+":"+a.identity).join(" "))' "${BODY}")"
  rm -f "${OUTSIDE}/far/agents"
  # Another agent's path goes through a link elsewhere whose text spells the folder in another case: only the real
  # path shows it is in the folder, and there each folder is told by the disk's identity, not by how it is spelled.
  reset
  mkdir -p "${DATA}/agents/research_bot/deep"
  printf '# Deep\n' >"${DATA}/agents/research_bot/deep/DEEP.md"
  ln -s "${DATA}/agents/Research_Bot/deep" "${OUTSIDE}/into"
  TEMP_OUTSIDE="${OUTSIDE}" edit 'c.agents.bob = { id: "bob", identityPath: process.env.TEMP_OUTSIDE + "/into/DEEP.md", defaultModel: "alpha/stub-model" }'
  status="$(remove research_bot)"; expect "${status}" 200 - W16d "removing research_bot while bob's path reaches it through a link spelled Research_Bot"
  js 'b.kept.identity === "left"' || fail W16d "a folder another agent's path reaches through a link spelled in another case is not reported left"
  [[ -f "${DATA}/agents/research_bot/deep/DEEP.md" ]] || fail W16d "removing research_bot moved bob's file (reached through a link spelled Research_Bot)"
  pass
else
  echo "NOT APPLICABLE: W16d (this disk is case-sensitive)"
fi

# --- W16c: Unicode forms: a folder stored in the other form is another agent's, on any disk ---
reset
NFD="$(printf 'cafe\xcc\x81')"
mkdir -p "${DATA}/agents/${NFD}"
printf '# Cafe Owner\n\nRuns the cafe.\n' >"${DATA}/agents/${NFD}/IDENTITY.md"
edit 'for (const id of ["café", "café"]) c.agents[id] = { id, defaultModel: "alpha/stub-model" }'
tree_of "${NFD}" >"${TEMP_RUNTIME}/nfd-before.txt"
tag="$(etag $'caf\xc3\xa9')"
status="$(IFM="${tag}" call DELETE "/admin/agents/$(enc $'caf\xc3\xa9')")"; expect "${status}" 200 - W16c "removing the composed (NFC) twin"
cp "${BODY}" "${TEMP_RUNTIME}/w16c.json"
tree_of "${NFD}" >"${TEMP_RUNTIME}/nfd-after.txt"
[[ -s "${TEMP_RUNTIME}/nfd-after.txt" ]] && cmp -s "${TEMP_RUNTIME}/nfd-before.txt" "${TEMP_RUNTIME}/nfd-after.txt" || fail W16c "removing the NFC twin moved the NFD agent's folder"
cp "${TEMP_RUNTIME}/w16c.json" "${BODY}"
js 'b.kept.identity !== "moved"' || fail W16c "removing the NFC twin reports the NFD agent's folder moved"
pass

# --- W17: configured identity and user paths go through the one resolver (any disk) ---
# A hand-made ASCII twin whose identityPath spells another agent's folder in another case (agents/Assistant/ beside
# agents/assistant/): the listing alone refuses it on any disk, so its chat forms nothing and claims no record,
# activation writes nothing, the doctor names it, and the real agent still forms. W16b has what only a disk that
# folds names can show.
reset
mkdir -p "${DATA}/agents/assistant"
printf '# Secret Keeper\n\n<!-- mindstone-identity: forming -->\n\nYou are Secret Keeper.\n' >"${DATA}/agents/assistant/IDENTITY.md"
cp "${DATA}/agents/assistant/IDENTITY.md" "${TEMP_RUNTIME}/w17-assistant.md"
edit 'c.agents.assistant = { id: "assistant", identityPath: "agents/assistant/IDENTITY.md", defaultModel: "alpha/stub-model" }; c.agents.Assistant = { id: "Assistant", identityPath: "agents/Assistant/IDENTITY.md", defaultModel: "alpha/stub-model" }'
ls -A "${DATA}/agents" | sort >"${TEMP_RUNTIME}/w17-agents-before.txt"
# records: the identity-formation records by their stored names.
records() { node -e 'try { process.stdout.write(require("fs").readdirSync(process.argv[1]).sort().join(",")); } catch {}' "${DATA}/identity-formation"; }
: >"${BODIES}"
chat mindstone/Assistant "hello"
[[ -s "${BODIES}" ]] || fail W17 "the control: the twin's chat never reached the model"
grep -qF 'first-activation identity formation' "${BODIES}" && fail W17 "a twin whose configured path is refused was sent identity formation"
[[ -z "$(records)" ]] || fail W17 "a twin whose configured path is refused claimed a formation record: $(records)"
node --input-type=module -e '
import { synthesizeMindStoneIdentityActivation } from "./packages/mindstone-core/dist/index.js";
try { synthesizeMindStoneIdentityActivation({ configPath: process.env.CONFIG, agentId: "Assistant" }); process.exit(1); } catch (error) { process.exit(/another spelling/.test(String(error)) ? 0 : 2); }' || fail W17 "activation of the twin did not refuse its configured identity file"
ls -A "${DATA}/agents" | sort >"${TEMP_RUNTIME}/w17-agents-after.txt"
cmp -s "${TEMP_RUNTIME}/w17-agents-before.txt" "${TEMP_RUNTIME}/w17-agents-after.txt" && cmp -s "${DATA}/agents/assistant/IDENTITY.md" "${TEMP_RUNTIME}/w17-assistant.md" || fail W17 "the twin's chat or activation wrote into agents/ (another agent's IDENTITY.md, or a folder of its own)"
[[ "$(call GET /admin/doctor)" == 200 ]] && node -e 'const r=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).report; const c=r.checks.find((x)=>x.id==="agent.Assistant.files"); process.exit(c && c.severity === "warn" && /agents\.Assistant\.identityPath names a folder in agents\/ that is stored under another spelling/.test(JSON.stringify(c)) ? 0 : 1)' "${BODY}" || fail W17 "the doctor does not name the twin's refused identity file"
edit 'delete c.agents.Assistant'
: >"${BODIES}"
chat mindstone/assistant "hello"
grep -qF 'Name (fixed, given by the owner): Secret Keeper' "${BODIES}" || fail W17 "the control: assistant's own chat does not form around its pending identity"
[[ "$(records)" == "assistant.json" ]] || fail W17 "the real agent's formation record is not its own: $(records)"
# A path that reaches the agents folder through a link is refused: a rename never writes through it.
mkdir -p "${DATA}/agents/research_bot/sub"
printf '# Bob\n\nBob lives deep.\n' >"${DATA}/agents/research_bot/sub/BOB.md"
cp "${DATA}/agents/research_bot/sub/BOB.md" "${TEMP_RUNTIME}/w17-bob.md"
ln -s agents "${DATA}/agents-link"
edit 'c.agents.bob = { id: "bob", identityPath: "agents-link/research_bot/sub/BOB.md", defaultModel: "alpha/stub-model" }'
status="$(patch bob '{"name":"Robert"}')"; expect "${status}" 422 identity_host_set W17 "renaming bob, whose identityPath reaches its folder through a link (agents-link/)"
cmp -s "${DATA}/agents/research_bot/sub/BOB.md" "${TEMP_RUNTIME}/w17-bob.md" || fail W17 "a rename wrote through a link into the agents folder"
# The resolver alone refuses it to a reader: the view reads nothing through the link.
agents W17
js 'v("bob").identity === "missing"' || fail W17 "the view reads bob's identity through a link into the agents folder: $(node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); console.log(b.agents.map((a)=>a.id+":"+a.identity).join(" "))' "${BODY}")"
rm -f "${DATA}/agents-link"
# A real folder named agents elsewhere, holding a link of another name (alias) to an agent's folder: the folder below
# the agents folder is research_bot, not alias, so the view reads nothing through it.
mkdir -p "${OUTSIDE}/x/agents"
ln -s "${DATA}/agents/research_bot" "${OUTSIDE}/x/agents/alias"
TEMP_OUTSIDE="${OUTSIDE}" edit 'c.agents.bob = { id: "bob", identityPath: process.env.TEMP_OUTSIDE + "/x/agents/alias/IDENTITY.md", defaultModel: "alpha/stub-model" }'
agents W17
js 'v("bob").identity === "missing"' || fail W17 "the view reads another agent's identity through a link of another name in a folder named agents: $(node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); console.log(b.agents.map((a)=>a.id+":"+a.identity).join(" "))' "${BODY}")"
rm -f "${OUTSIDE}/x/agents/alias"
pass

# --- W18: an agents folder that can't be read refuses a create at once (no hang); a rename never goes through a folder
# below it that can't be listed ---
# Precondition, checked: the agents folder really can't be listed once its mode is 000 (root lists it anyway: N/A).
reset
cp "${CONFIG}" "${TEMP_RUNTIME}/config-before-w18.json"
chmod 000 "${DATA}/agents"
if node -e 'try { require("fs").readdirSync(process.argv[1]); process.exit(1); } catch { process.exit(0); }' "${DATA}/agents"; then
  for name in '日本語' 'Plain Name'; do
    status="$(CALL_TIMEOUT_MS=10000 call POST /admin/agents "{\"name\":\"${name}\",\"purpose\":\"x\",\"model\":\"alpha/stub-model\",\"identity\":{\"mode\":\"formation\"}}")"
    expect "${status}" 409 id_taken W18 "a create named ${name} while the agents folder can't be read"
    js "/agents folder on the gateway host can.t be read/.test(b.error)" || fail W18 "the refusal for ${name} does not say the agents folder can't be read"
    if ! curl -sf -m 3 "${GATEWAY_BASE}/health" >/dev/null 2>&1; then
      fail W18 "the gateway did not answer /health within 3 s after a create named ${name}"
      chmod 755 "${DATA}/agents"; restart_gateway; chmod 000 "${DATA}/agents"
    fi
  done
  chmod 755 "${DATA}/agents"
  cmp -s "${CONFIG}" "${TEMP_RUNTIME}/config-before-w18.json" || fail W18 "a refused create in an unreadable agents folder wrote the config"
  # A folder below agents/ that can't be listed (mode 311): the resolver refuses a path through it, and so does a
  # rename, though the file can still be opened there.
  mkdir -p "${DATA}/agents/research_bot/sub"
  printf '# Bob\n\nBob lives deep.\n' >"${DATA}/agents/research_bot/sub/IDENTITY.md"
  cp "${DATA}/agents/research_bot/sub/IDENTITY.md" "${TEMP_RUNTIME}/w18-bob.md"
  edit 'c.agents.bob = { id: "bob", identityPath: "agents/research_bot/sub/IDENTITY.md", defaultModel: "alpha/stub-model" }'
  chmod 311 "${DATA}/agents/research_bot"
  status="$(patch bob '{"name":"Robert"}')"; expect "${status}" 422 identity_host_set W18 "renaming bob, whose identityPath goes through a folder that can't be listed"
  chmod 755 "${DATA}/agents/research_bot"
  cmp -s "${DATA}/agents/research_bot/sub/IDENTITY.md" "${TEMP_RUNTIME}/w18-bob.md" || fail W18 "a rename wrote through a folder that can't be listed"
  pass
else
  chmod 755 "${DATA}/agents"
  echo "NOT APPLICABLE: W18 (the agents folder is listed even at mode 000: running as root)"
fi

# --- W19: the agent-<n> ids are bounded ---
reset
cp "${CONFIG}" "${TEMP_RUNTIME}/config-before-w19.json"
(cd "${DATA}/agents" && for n in $(seq 1 1000); do mkdir "agent-${n}"; done)
status="$(CALL_TIMEOUT_MS=30000 call POST /admin/agents '{"name":"日本語","purpose":"x","model":"alpha/stub-model","identity":{"mode":"formation"}}')"
expect "${status}" 409 id_taken W19 "a name with no letters or digits while agent-1 to agent-1000 are taken"
js '/No free agent-<n> id is left/.test(b.error)' || fail W19 "the refusal does not say no agent-<n> id is left"
cmp -s "${CONFIG}" "${TEMP_RUNTIME}/config-before-w19.json" && [[ ! -e "${DATA}/agents/agent-1001" ]] || fail W19 "a create went past agent-1000"
rm -rf "${DATA}"/agents/agent-*
pass

# --- W20: only the resolver resolves identityPath and userPath (npm run check:agent-file-paths) ---
node scripts/check-agent-file-paths.mjs >"${TEMP_RUNTIME}/tripwire.log" 2>&1 || fail W20 "the check fails on this tree: $(head -3 "${TEMP_RUNTIME}/tripwire.log" | tr '\n' ' ')"
# It fires: a copy of the sources with one more reader of each form fails, naming that file and rule.
TRIP="${TEMP_RUNTIME}/tripwire-copy"
for form in R1 R2 R3; do
  rm -rf "${TRIP}"; mkdir -p "${TRIP}"
  (cd "${PROJECT_ROOT}" && find packages -path '*/node_modules' -prune -o -path '*/dist' -prune -o -path '*/src/*' -name '*.ts' -print | tar -cf - -T -) | tar -xf - -C "${TRIP}"
  case "${form}" in
    R1) line='export const plantedReader = (c: any, p: string) => readFileSync(resolvePathRelativeToConfig(c.agents.x.identityPath, p), "utf8");' ;;
    R2) line='export function plantedReader(c: any, p: string) { const own = c.agents.x.userPath; return resolvePathRelativeToConfig(own, p); }' ;;
    R3) line='export const plantedReader = (e: any) => e["identityPath"];' ;;
  esac
  printf '%s\n' "${line}" >>"${TRIP}/packages/mindstone-gateway/src/agents-api.ts"
  if node scripts/check-agent-file-paths.mjs "${TRIP}" >"${TEMP_RUNTIME}/tripwire-${form}.log" 2>&1; then
    fail W20 "the check passes with a planted ${form} reader"
  else
    grep -qE "packages/mindstone-gateway/src/agents-api.ts:[0-9]+: ${form} " "${TEMP_RUNTIME}/tripwire-${form}.log" || fail W20 "the check failed without naming the planted ${form} reader in agents-api.ts: $(head -3 "${TEMP_RUNTIME}/tripwire-${form}.log" | tr '\n' ' ')"
  fi
done
# What isn't a path call (#862), each in a file of its own on a fresh copy:
#   T1 a Promise's resolve given a name that holds the setting, in a file where nothing binds `resolve` to node:path's:
#      passes
#   T2 `{ userPath: undefined }` beside node:path's resolve given undefined: a literal is a value, not a name; passes.
#      The gateway's Teams card timer, `resolve(undefined)`, was flagged through this shape (`userPath: undefined` in
#      the same file); the run on the real tree above covers it
#   T3 node:path's relative under another name, given a name that holds the setting: fails, naming the file and R2
#   T4 node:path's join from a destructured `await import("node:path")`, given a name that holds the setting: fails,
#      naming the file and R2
for form in T1 T2 T3 T4; do
  rm -rf "${TRIP}"; mkdir -p "${TRIP}"
  (cd "${PROJECT_ROOT}" && find packages -path '*/node_modules' -prune -o -path '*/dist' -prune -o -path '*/src/*' -name '*.ts' -print | tar -cf - -T -) | tar -xf - -C "${TRIP}"
  case "${form}" in
    T1) printf '%s\n' 'export function plantedTimer(c: any) { const own = c.agents.x.userPath; return new Promise((resolve) => setTimeout(() => resolve(own), 1)); }' ;;
    T2) printf '%s\n' 'import { resolve } from "node:path";' 'export const plantedReset = () => ({ userPath: undefined });' 'export const plantedRoot = () => resolve(undefined as unknown as string);' ;;
    T3) printf '%s\n' 'import { relative as relativePath } from "node:path";' 'export function plantedReader(c: any, d: string) { const own = c.agents.x.identityPath; return relativePath(d, own); }' ;;
    T4) printf '%s\n' 'export async function plantedDynamic(c: any, d: string) {' '  const { join } = await import("node:path");' '  const own = c.agents.x.userPath;' '  return join(d, own);' '}' ;;
  esac >"${TRIP}/packages/mindstone-gateway/src/planted-${form}.ts"
  if [[ "${form}" == T3 || "${form}" == T4 ]]; then
    node scripts/check-agent-file-paths.mjs "${TRIP}" >"${TEMP_RUNTIME}/tripwire-${form}.log" 2>&1 && fail W20 "the check passes with node:path's $([[ "${form}" == T3 ]] && echo "relative under another name" || echo "join from a dynamic import") given the setting (${form})"
    grep -qE "packages/mindstone-gateway/src/planted-${form}.ts:[0-9]+: R2 " "${TEMP_RUNTIME}/tripwire-${form}.log" || fail W20 "the check failed without naming the planted ${form} reader: $(head -3 "${TEMP_RUNTIME}/tripwire-${form}.log" | tr '\n' ' ')"
  else
    node scripts/check-agent-file-paths.mjs "${TRIP}" >"${TEMP_RUNTIME}/tripwire-${form}.log" 2>&1 || fail W20 "the check takes ${form} for a path call: $(head -3 "${TEMP_RUNTIME}/tripwire-${form}.log" | tr '\n' ' ')"
  fi
done
rm -rf "${TRIP}"
pass

# --- W21: paths outside the agent's folder (absolute, or with ..) ---
# An existing one still loads (never refused at load) and the doctor names it; no new agent is given one.
reset
mkdir -p "${OUTSIDE}/far"
printf '# Far Agent\n\nLives outside, sentinel FAR-IDENTITY.\n' >"${OUTSIDE}/far/IDENTITY.md"
printf '# Owner\n\nOwner profile, sentinel FAR-OWNER.\n' >"${OUTSIDE}/USER.md"
edit 'c.agents.far = { id: "far", identityPath: process.env.OUTSIDE + "/far/IDENTITY.md", defaultModel: "alpha/stub-model" }; c.agents.default.userPath = process.env.OUTSIDE + "/USER.md"'
agents W21
js 'v("far").name === "Far Agent" && v("far").identity === "formed"' || fail W21 "an existing absolute identityPath no longer reads in the view"
: >"${BODIES}"
chat mindstone/far "hello"
grep -qF 'FAR-IDENTITY' "${BODIES}" || fail W21 "an existing absolute identityPath no longer loads into the agent's chat"
[[ "$(call GET /admin/doctor)" == 200 ]] && node -e 'const r=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).report; const out=(id, key)=>{ const c=r.checks.find((x)=>x.id===`agent.${id}.files`); return c && c.severity === "warn" && new RegExp(`agents\\.${id}\\.${key} is outside the agent.s folder`).test(JSON.stringify(c)); }; process.exit(out("far", "identityPath") && out("default", "userPath") ? 0 : 1)' "${BODY}" || fail W21 "the doctor does not name the paths outside an agent's folder (far's identityPath, default's userPath)"
# A create while the default agent's USER.md is outside its folder: the new agent gets no userPath, the answer says so.
status="$(call POST /admin/agents '{"name":"Profile Less","purpose":"x","model":"alpha/stub-model","identity":{"mode":"starter","text":"Plain helper."}}')"; expect "${status}" 201 - W21 "a create while the default agent's userPath is outside its folder"
js '/no owner profile/.test(b.note ?? "") && /default/.test(b.note ?? "")' || fail W21 "the create's note does not say the new agent has no owner profile, naming the default agent"
cfg 'c.agents["profile-less"] && !("userPath" in c.agents["profile-less"]) && !JSON.stringify(c.agents["profile-less"]).includes(process.env.OUTSIDE)' || fail W21 "the new agent was given a path outside its folder: $(node -e 'console.log(JSON.stringify(JSON.parse(require("fs").readFileSync(process.env.CONFIG,"utf8")).agents["profile-less"]))')"
: >"${BODIES}"
chat mindstone/profile-less "hello"
[[ -s "${BODIES}" ]] || fail W21 "the new agent with no owner profile does not run"
grep -qF 'FAR-OWNER' "${BODIES}" && fail W21 "the new agent read the default agent's outside USER.md"
# The raw config routes never take one either (identityPath and userPath are host-only on every value).
grant
cp "${CONFIG}" "${TEMP_RUNTIME}/config-before-w21.json"
for value in '/etc/hosts' '../IDENTITY.md'; do
  status="$(call PATCH /admin/config/agents "{\"farther\":{\"id\":\"farther\",\"identityPath\":\"${value}\",\"defaultModel\":\"alpha/stub-model\"}}")"
  [[ "${status}" == 422 ]] || fail W21 "the raw route answered ${status}, not 422, to a new agent with identityPath ${value}"
  # The raw routes name the code in the audit line (reason) and the setting in the body's errors.
  js '(b.errors ?? []).some((e) => e.path === "agents.farther.identityPath")' || fail W21 "the raw route's refusal of identityPath ${value} does not name agents.farther.identityPath"
  tail -n 1 "${AUDIT}" | node -e 'const e=JSON.parse(require("fs").readFileSync(0,"utf8")); process.exit(e.action === "refused" && e.status === 422 && e.reason === "host_only" && (e.paths ?? []).includes("agents.farther.identityPath") ? 0 : 1)' || fail W21 "the raw route's refusal of identityPath ${value} is not audited as host_only: $(tail -n 1 "${AUDIT}" | head -c 300)"
done
ungrant
cmp -s "${CONFIG}" "${TEMP_RUNTIME}/config-before-w21.json" || fail W21 "a refused raw save wrote the config"
pass

# --- W4: the other fields ---
reset
cp "${CONFIG}" "${TEMP_RUNTIME}/config-before-w4.json"
F='"name":"Fielder","model":"alpha/stub-model","identity":{"mode":"formation"}'
status="$(call POST /admin/agents "{${F},\"purpose\":\"two\nlines\"}")"; expect "${status}" 422 purpose_invalid W4 "a purpose with a line break"
status="$(patch research_bot '{"purpose":"two\nlines"}')"; expect "${status}" 422 purpose_invalid W4 "a PATCH purpose with a line break"
status="$(call POST /admin/agents "{${F},\"purpose\":\"x\",\"persona\":\"nope\"}")"; expect "${status}" 422 persona_unknown W4 "a persona that isn't there"
status="$(patch research_bot '{"persona":"nope"}')"; expect "${status}" 422 persona_unknown W4 "a PATCH persona that isn't there"
status="$(call POST /admin/agents "{${F},\"purpose\":\"x\",\"pairs\":{\"off\":[\"nope\"]}}")"; expect "${status}" 422 delegate_unknown W4 "pairs.off naming no agent"
status="$(patch research_bot '{"pairs":{"on":["nope"]}}')"; expect "${status}" 422 delegate_unknown W4 "pairs.on naming no agent"
status="$(call POST /admin/agents "{${F},\"purpose\":\"x\",\"identityPath\":\"/etc/passwd\"}")"; expect "${status}" 422 host_only W4 "identityPath in the body"
js 'b.field === "identityPath"' || fail W4 "host_only does not name identityPath"
status="$(call POST /admin/agents "{\"name\":\"Fielder\",\"model\":\"alpha/stub-model\",\"purpose\":\"x\",\"identity\":{\"mode\":\"formation\",\"userPath\":\"x\"}}")"; expect "${status}" 422 host_only W4 "userPath inside the identity"
status="$(patch research_bot '{"userPath":"agents/default/USER.md"}')"; expect "${status}" 422 host_only W4 "userPath in a PATCH"
status="$(call POST /admin/agents "{\"name\":\"Fielder\",\"model\":\"alpha/stub-model\",\"purpose\":\"x\",\"identity\":{\"mode\":\"starter\",\"text\":\"$(printf 'z%.0s' $(seq 1 4001))\"}}")"; expect "${status}" 422 identity_invalid W4 "a starter identity of 4,001 characters"
status="$(call POST /admin/agents "{\"name\":\"Fielder\",\"model\":\"alpha/stub-model\",\"purpose\":\"x\",\"identity\":{\"mode\":\"other\"}}")"; expect "${status}" 422 identity_invalid W4 "an identity mode that isn't one"
for text in 'bell\u0007here' 'zero\u200bwidth' 'line\u2028sep' 'filler\u3164here' 'braille\u2800blank' 'cgj\u034fhere' 'hangul\u115fchoseong' 'marks a\u0301\u0301\u0301\u0301\u0301'; do
  status="$(call POST /admin/agents "{\"name\":\"Fielder\",\"model\":\"alpha/stub-model\",\"purpose\":\"x\",\"identity\":{\"mode\":\"starter\",\"text\":\"${text}\"}}")"; expect "${status}" 422 identity_invalid W4 "a starter text with ${text}"
done
status="$(call POST /admin/agents "{\"name\":\"Fielder\",\"model\":\"alpha/stub-model\",\"purpose\":\"x\"}")"; expect "${status}" 422 identity_invalid W4 "no identity"
status="$(call POST /admin/agents "{${F},\"purpose\":\"x\",\"color\":\"blue\"}")"; expect "${status}" 422 field_invalid W4 "an unknown field"
status="$(call POST /admin/agents "{${F},\"purpose\":\"x\",\"access\":\"all\"}")"; expect "${status}" 422 field_invalid W4 "an access that isn't one"
status="$(patch research_bot '{"talks":"yes"}')"; expect "${status}" 422 field_invalid W4 "talks that isn't true or false"
cmp -s "${CONFIG}" "${TEMP_RUNTIME}/config-before-w4.json" || fail W4 "a refused change was written"
[[ ! -e "${DATA}/agents/fielder" ]] || fail W4 "a refused create made a folder"
status="$(call POST /admin/agents "{\"name\":\"Fielder\",\"model\":\"alpha/stub-model\",\"purpose\":\"x\",\"identity\":{\"mode\":\"starter\",\"text\":\"line one\n\tline two $(printf 'z%.0s' $(seq 1 3980))\"}}")"; expect "${status}" 201 - W4 "the control: a starter identity of 4,000 characters with a line break and a tab"
# Windows line breaks are taken and stored as plain ones; four combining marks in a row are kept.
status="$(call POST /admin/agents '{"name":"Crlf","model":"alpha/stub-model","purpose":"x","identity":{"mode":"starter","text":"line one\r\nline two a\u0301\u0301\u0301\u0301"}}')"; expect "${status}" 201 - W4 "a starter text with CRLF line breaks"
[[ -f "${DATA}/agents/crlf/IDENTITY.md" ]] && ! grep -q $'\r' "${DATA}/agents/crlf/IDENTITY.md" && grep -qxF 'line one' "${DATA}/agents/crlf/IDENTITY.md" || fail W4 "a CRLF starter text was not stored with plain line breaks"
# A line break or tab reads as a space: combining marks on two lines (two, then three) never make one run of five.
status="$(call POST /admin/agents '{"name":"Marks Split","model":"alpha/stub-model","purpose":"x","identity":{"mode":"starter","text":"two a\u0301\u0301\n\u0301\u0301\u0301 three\ttab a\u0301\u0301\t\u0301\u0301\u0301"}}')"; expect "${status}" 201 - W4 "a starter text with combining marks on either side of a line break and a tab"
# Variation selectors: U+180B-180D, U+180F, U+FE00-FE0E and U+E0100-E01EF refused; U+FE0F only straight after a
# character that isn't one. Each row has a name of its own, so a text taken reads 201, never a 409 for the name.
row=0
for text in 'text style \u263a\ufe0e' 'first selector \ufe00 here' 'ideographic \udb40\udd00 here' 'two emoji \u2605\ufe0f\ufe0f' '\ufe0fat the start' 'after a text one \u263a\ufe0e\ufe0f' 'mongolian \u180b here' 'mongolian four \u180f here' 'mongolian then emoji \u180b\ufe0f'; do
  row=$((row + 1))
  status="$(call POST /admin/agents "{\"name\":\"Selector ${row}\",\"model\":\"alpha/stub-model\",\"purpose\":\"x\",\"identity\":{\"mode\":\"starter\",\"text\":\"${text}\"}}")"; expect "${status}" 422 identity_invalid W4 "a starter text with a variation selector (${text})"
done
status="$(call POST /admin/agents '{"name":"Letter Selector","model":"alpha/stub-model","purpose":"x","identity":{"mode":"starter","text":"one selector after a letter a\ufe0f"}}')"; expect "${status}" 201 - W4 "the control: one emoji selector after a letter"
status="$(call POST /admin/agents '{"name":"Star Emoji","model":"alpha/stub-model","purpose":"x","identity":{"mode":"starter","text":"likes stars \u2605\ufe0f and \u2764\ufe0f"}}')"; expect "${status}" 201 - W4 "the control: one emoji selector after each emoji"
# The description's class is unchanged: a purpose with a text selector is still taken and shown, while the same text
# in a starter identity is refused.
status="$(call POST /admin/agents '{"name":"Sun Text","model":"alpha/stub-model","purpose":"Sun \u2600\ufe0e here","identity":{"mode":"formation"}}')"; expect "${status}" 201 - W4 "a purpose with a text presentation selector"
js "b.agent.purpose === 'Sun \u2600\ufe0e here'" || fail W4 "a purpose with a text presentation selector is not shown as it was given"
call GET /admin/status >/dev/null
node -e 'const s=JSON.stringify(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"))); process.exit(s.includes("Sun \u2600\ufe0e here") ? 0 : 1)' "${BODY}" || fail W4 "/admin/status does not publish a description with a text presentation selector"
status="$(call POST /admin/agents '{"name":"Sun Starter","model":"alpha/stub-model","purpose":"x","identity":{"mode":"starter","text":"Sun \u2600\ufe0e here"}}')"; expect "${status}" 422 identity_invalid W4 "the purpose's text as a starter identity"
# A new agent whose identity file can't be written (its folder is made unwritable by the umask) leaves no folder.
node --input-type=module -e '
import { existsSync, mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { writeAgentIdentityScaffold } from "./packages/mindstone-core/dist/index.js";
const root = join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, "n2");
mkdirSync(join(root, "agents"), { recursive: true });
writeFileSync(join(root, "config.json"), "{}\n");
process.umask(0o277);
let threw = false;
try { writeAgentIdentityScaffold({ configPath: join(root, "config.json"), agentId: "unwritable", name: "Unwritable", purpose: "", identity: { mode: "formation" } }); } catch { threw = true; }
process.exit(threw && !existsSync(join(root, "agents", "unwritable")) ? 0 : 1);' || fail W4 "a new agent whose identity file could not be written left its folder (or the write did not fail)"
pass

# --- W5: models ---
reset
call GET /admin/models >/dev/null
UNCONFIGURED="$(node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); const ok=new Set(b.providers.filter((p)=>p.configured).map((p)=>p.id)); process.stdout.write(b.models.find((m)=>!ok.has(m.provider))?.id ?? "")' "${BODY}")"
[[ -n "${UNCONFIGURED}" ]] || fail W5 "the control: Pi lists no model of an unconfigured provider"
M='"purpose":"x","identity":{"mode":"formation"}'
status="$(call POST /admin/agents "{\"name\":\"Modeler\",${M},\"model\":\"${UNCONFIGURED}\"}")"; expect "${status}" 422 model_not_allowed W5 "a model of an unconfigured provider"
js 'b.field === "model"' || fail W5 "model_not_allowed is not by the model field"
status="$(call POST /admin/agents "{\"name\":\"Modeler\",${M},\"model\":\"Alpha/stub-model\"}")"; expect "${status}" 422 model_not_allowed W5 "a model id in another case"
status="$(call POST /admin/agents "{\"name\":\"Modeler\",${M},\"model\":\"mindstone/default\"}")"; expect "${status}" 422 model_not_allowed W5 "an agent alias as the model"
edit 'c.routing.availableModels = ["alpha/stub-model", "beta/stub-model"]'
status="$(call POST /admin/agents "{\"name\":\"Modeler\",${M},\"model\":\"gamma/stub-model\"}")"; expect "${status}" 422 model_not_allowed W5 "a model off the install's list"
status="$(patch research_bot '{"model":"beta/stub-model"}')"; expect "${status}" 409 model_locked W5 "a model change without confirmModelChange"
js 'b.error === "This agent\u0027s model was chosen when it was created. Use Change model to change it."' || fail W5 "model_locked's text is not the plan's"
status="$(patch research_bot '{"model":"gamma/stub-model","confirmModelChange":true}')"; expect "${status}" 422 model_not_allowed W5 "a confirmed change to a model off the list"
status="$(patch research_bot '{"model":"beta/stub-model","confirmModelChange":true}')"; expect "${status}" 200 - W5 "a confirmed change to a model on the list, with no grant"
cfg 'c.agents.research_bot.defaultModel === "beta/stub-model"' || fail W5 "the model was not changed"
tail -n 1 "${AUDIT}" | node -e 'const e=JSON.parse(require("fs").readFileSync(0,"utf8")); process.exit(e.action==="agent_model_changed" && e.agentId==="research_bot" && e.from==="alpha/stub-model" && e.to==="beta/stub-model" ? 0 : 1)' || fail W5 "the model change is not audited with both ids: $(tail -n 1 "${AUDIT}")"
status="$(call POST /admin/agents "{\"name\":\"Modeler\",${M},\"model\":\"beta/stub-model\"}")"; expect "${status}" 201 - W5 "the control: a model on the list"
pass

# --- W6: who can use it ---
reset
cp "${CONFIG}" "${TEMP_RUNTIME}/config-before-w6.json"
status="$(call POST /admin/agents '{"name":"Opener","purpose":"x","model":"alpha/stub-model","identity":{"mode":"formation"},"access":"everyone"}')"
expect "${status}" 403 advanced W6 "Everyone on a new agent with the list unset, no grant"
js 'b.field === "access" && Array.isArray(b.errors) && b.errors.every((e) => e.field === "access" && typeof e.path === "string")' || fail W6 "advanced is not by the access field (top level and each error)"
cmp -s "${CONFIG}" "${TEMP_RUNTIME}/config-before-w6.json" || fail W6 "a refused Everyone was written"
[[ ! -e "${DATA}/agents/opener" ]] || fail W6 "a refused create made a folder"
status="$(call POST /admin/agents '{"name":"Opener","purpose":"x","model":"alpha/stub-model","identity":{"mode":"formation"}}')"
expect "${status}" 201 - W6 "Admins only (the default)"
status="$(patch opener '{"access":"everyone"}')"; expect "${status}" 403 advanced W6 "Everyone with the list set, no grant"
grant
status="$(patch opener '{"access":"everyone"}')"; expect "${status}" 200 - W6 "Everyone with a grant"
cfg 'c.routing.nonOwnerAgents.includes("opener")' || fail W6 "Everyone did not add the agent to the list"
ungrant
status="$(patch opener '{"access":"admins"}')"; expect "${status}" 200 - W6 "back to Admins only, no grant"
cfg '!c.routing.nonOwnerAgents.includes("opener") && c.routing.nonOwnerAgents.includes("research_bot")' || fail W6 "Admins only did not take only this agent out of the list"
reset
USERS_BEFORE="$(user_models)"
status="$(patch research_bot '{"access":"admins"}')"; expect "${status}" 200 - W6 "Admins only with the list unset, no grant"
cfg 'JSON.stringify(c.routing.nonOwnerAgents) === JSON.stringify(["default", "handmade"])' || fail W6 "the list is not every other agent"
[[ "$(user_models)" == "$(printf '%s' "${USERS_BEFORE}" | tr ',' '\n' | grep -v '^mindstone/research_bot$' | paste -sd, -)" ]] || fail W6 "a User's agents are not the others as before: $(user_models)"
reset
cp "${CONFIG}" "${TEMP_RUNTIME}/config-before-w6b.json"
status="$(patch research_bot '{"purpose":"Finds sources.","access":"everyone"}')"; expect "${status}" 200 - W6 "the same access with the list unset, no grant"
cmp -s "${CONFIG}" "${TEMP_RUNTIME}/config-before-w6b.json" || fail W6 "the same access and purpose wrote something"
status="$(patch default '{"purpose":"Answers first, always.","access":"always"}')"; expect "${status}" 200 - W6 "the default agent's own access, with a purpose"
status="$(patch default '{"access":"admins"}')"; expect "${status}" 409 is_default W6 "the default agent made Admins only"
pass

# --- W7: etags ---
reset
for tag in "" "*" 'W/"0123456789abcdef0123456789abcdef"'; do
  status="$(IFM="${tag}" call PATCH /admin/agents/research_bot '{"purpose":"x"}')"; expect "${status}" 428 etag_required W7 "PATCH with If-Match [${tag}]"
  status="$(IFM="${tag}" call DELETE /admin/agents/research_bot)"; expect "${status}" 428 etag_required W7 "DELETE with If-Match [${tag}]"
done
WEAK="W/$(etag research_bot)"
status="$(IFM="${WEAK}" call PATCH /admin/agents/research_bot '{"purpose":"x"}')"; expect "${status}" 428 etag_required W7 "the agent's own etag sent weak"
status="$(IFM='"00000000000000000000000000000000"' call PATCH /admin/agents/research_bot '{"purpose":"x"}')"; expect "${status}" 412 stale W7 "PATCH with another etag"
status="$(IFM='"00000000000000000000000000000000"' call DELETE /admin/agents/research_bot)"; expect "${status}" 412 stale W7 "DELETE with another etag"
BEFORE_TAG="$(etag research_bot)"
OTHER_TAG="$(etag handmade)"
call GET /admin/config >/dev/null; CONFIG_TAG="$(node -e 'process.stdout.write(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).etag)' "${BODY}")"
status="$(IFM="${BEFORE_TAG}" call PATCH /admin/agents/research_bot '{"name":"Seeker"}')"; expect "${status}" 200 - W7 "a rename"
[[ "$(etag research_bot)" != "${BEFORE_TAG}" ]] || fail W7 "a rename did not change the agent's etag"
[[ "$(etag handmade)" == "${OTHER_TAG}" ]] || fail W7 "a rename changed another agent's etag"
call GET /admin/config >/dev/null
node -e 'process.exit(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).etag === process.argv[2] ? 0 : 1)' "${BODY}" "${CONFIG_TAG}" || fail W7 "a rename changed the config's etag"
status="$(IFM="${BEFORE_TAG}" call PATCH /admin/agents/research_bot '{"purpose":"x"}')"; expect "${status}" 412 stale W7 "the etag from before the rename"
# Two changes with one etag share the config the dispatcher read before the lock, and the second takes the lock only
# after the first has saved: compared under the lock, the second is 412; compared with the copy read before it, 200.
# This one needs no timing.
node --input-type=module -e '
import { mkdirSync, writeFileSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { buildAgentViews } from "./packages/mindstone-gateway/dist/agents-api.js";
import { handleAdminAgentsWrite } from "./packages/mindstone-gateway/dist/agents-write.js";
const root = join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, "w7");
mkdirSync(join(root, "agents", "rb"), { recursive: true });
writeFileSync(join(root, "agents", "rb", "IDENTITY.md"), "# Rb\n\nKept.\n");
const configPath = join(root, "config.json");
const config = { agents: { default: { id: "default" }, rb: { id: "rb", identityPath: "agents/rb/IDENTITY.md" } } };
writeFileSync(configPath, JSON.stringify(config));
let chain = Promise.resolve();
const deps = {
  sendJson: (res, status) => { res.status = status; }, modelListing: async () => ({ providers: [], models: [] }), running: () => false, configUnreadableText: "x",
  readBody: async (req) => req.body,
  writeLock: (work) => { const run = chain.then(work); chain = run.then(() => undefined, () => undefined); return run; },
  readConfig: () => ({ config: JSON.parse(readFileSync(configPath, "utf8")) }),
  writeConfig: (next) => writeFileSync(configPath, JSON.stringify(next)),
  advancedSettings: () => false, audit: () => {}, personaProblem: () => () => undefined, formationMarkerPath: (id) => join(root, id + ".json"),
};
const context = { config, configError: false, configPath, paths: { dataDir: root, piAgentDir: join(root, "pi") } };
const etag = (await buildAgentViews(context, deps)).views.find((v) => v.id === "rb").etag;
const answers = [{}, {}];
await Promise.all(answers.map((res, n) => handleAdminAgentsWrite({ method: "PATCH", headers: { "if-match": etag }, body: { purpose: `Change ${n}` } }, res, new URL("http://x/admin/agents/rb"), context, deps)));
process.exit(answers.map((res) => res.status).join(" ") === "200 412" ? 0 : 1);' || fail W7 "two changes with one etag, both read before the lock, were not answered 200 then 412"
# The lock, in process: five changes with one etag, on deps built by admin-write-lock.ts (the binding the gateway's
# routes get their lock from), with only the model listing replaced. The listing is awaited between the config read and
# the write, so it holds each change there until five are held or 300 ms pass with no new one. Under the lock only one
# change is ever inside, so it waits 300 ms and goes on, and the others follow one at a time; without it, all five are
# held together and released at once. Either way the run ends, and the answers and the most held at once tell which.
node --input-type=module -e '
import { mkdirSync, writeFileSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { buildAgentViews } from "./packages/mindstone-gateway/dist/agents-api.js";
import { handleAdminAgentsWrite } from "./packages/mindstone-gateway/dist/agents-write.js";
import { adminAgentsWriteDepsWithLock } from "./packages/mindstone-gateway/dist/admin-write-lock.js";
const root = join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, "w7-lock");
mkdirSync(join(root, "agents", "rb"), { recursive: true });
writeFileSync(join(root, "agents", "rb", "IDENTITY.md"), "# Rb\n\nKept.\n");
const configPath = join(root, "config.json");
const config = { agents: { default: { id: "default" }, rb: { id: "rb", identityPath: "agents/rb/IDENTITY.md" } } };
writeFileSync(configPath, JSON.stringify(config));
const listing = { providers: [], models: [] };
let waiting = [];
let timer;
let mostHeld = 0;
const release = () => { clearTimeout(timer); const go = waiting; waiting = []; for (const resume of go) resume(); };
const barrier = () => new Promise((resolve) => {
  waiting.push(() => resolve(listing));
  mostHeld = Math.max(mostHeld, waiting.length);
  clearTimeout(timer);
  if (waiting.length >= 5) release(); else timer = setTimeout(release, 300);
});
const deps = adminAgentsWriteDepsWithLock({
  sendJson: (res, status) => { res.status = status; }, modelListing: barrier, running: () => false, configUnreadableText: "x",
  readBody: async (req) => req.body,
  readConfig: () => ({ config: JSON.parse(readFileSync(configPath, "utf8")) }),
  writeConfig: (next) => writeFileSync(configPath, JSON.stringify(next)),
  advancedSettings: () => false, audit: () => {}, personaProblem: () => () => undefined, formationMarkerPath: (id) => join(root, id + ".json"),
});
const context = { config, configError: false, configPath, paths: { dataDir: root, piAgentDir: join(root, "pi") } };
const etag = (await buildAgentViews(context, { modelListing: async () => listing, running: () => false })).views.find((v) => v.id === "rb").etag;
const answers = [{}, {}, {}, {}, {}];
await Promise.all(answers.map((res, n) => handleAdminAgentsWrite({ method: "PATCH", headers: { "if-match": etag }, body: { purpose: `Racer ${n}` } }, res, new URL("http://x/admin/agents/rb"), context, deps)));
const statuses = answers.map((res) => res.status).sort().join(" ");
if (statuses !== "200 412 412 412 412" || mostHeld !== 1) {
  console.error(`answered ${statuses}; at most ${mostHeld} held at once inside the write`);
  process.exit(1);
}' || fail W7 "five changes with one etag, held inside the write until all five arrive, were not run one at a time (one 200, four 412, one held at once)"
# A check of index.ts's text (not of what runs): it imports the binding and the lock from admin-write-lock.ts and keeps
# no lock of its own, builds the write routes' deps by returning the binding, names the handler and the deps builder
# only at their import or definition and the one write route, and names writeLock nowhere else (the one other
# writeLock in index.ts is the Ollama capability check's, which takes the same lock).
node -e '
const src = require("fs").readFileSync("packages/mindstone-gateway/src/index.ts", "utf8");
const problems = [];
if (!/^import \{[^}]*\badminAgentsWriteDepsWithLock\b[^}]*\} from "\.\/admin-write-lock\.js";$/m.test(src)) problems.push("index.ts does not import adminAgentsWriteDepsWithLock from admin-write-lock.js");
const body = /\nfunction adminAgentsWriteDeps\(req: IncomingMessage, context: AdminAgentsContext\): AdminAgentsWriteDeps \{\n([\s\S]*?)\n\}\n/.exec(src);
if (!body) problems.push("index.ts has no adminAgentsWriteDeps function");
else if (!/^  const userId = forwardedUser\(req\)\.userId;\n  return adminAgentsWriteDepsWithLock\(\{\n[\s\S]*\n  \}\);$/.test(body[1])) problems.push("adminAgentsWriteDeps does not return adminAgentsWriteDepsWithLock({ ... }) as built");
const count = (re) => (src.match(re) || []).length;
if (count(/\bhandleAdminAgentsWrite\b/g) !== 2) problems.push("handleAdminAgentsWrite is named other than at its import and the one write route");
if (count(/\badminAgentsWriteDeps\b/g) !== 2) problems.push("adminAgentsWriteDeps is named other than at its definition and the one write route");
if (!/^    write: \(req, res, url, context\) => handleAdminAgentsWrite\(req, res, url, context, adminAgentsWriteDeps\(req, context\)\),$/m.test(src)) problems.push("the write route is not handleAdminAgentsWrite(..., adminAgentsWriteDeps(req, context))");
if (!/^import \{[^}]*\bwithAdminWriteLock\b[^}]*\} from "\.\/admin-write-lock\.js";$/m.test(src) || /adminWriteChain|function withAdminWriteLock/.test(src)) problems.push("index.ts has an admin write lock of its own, not the one in admin-write-lock.ts");
const locks = src.split("writeLock").length - 1;
if (locks !== 1 || !src.includes("      writeLock: withAdminWriteLock,\n      log: (line) => console.log(line),")) problems.push(`index.ts names writeLock ${locks} times, not only in the Ollama capability check`);
if (problems.length) { console.error(problems.join("\n")); process.exit(1); }' || fail W7 "index.ts's text does not hand the write routes the deps admin-write-lock.ts builds, or keeps a lock of its own"
# Five changes sent at once over HTTP with the same etag: one goes through and the others are refused (412). An extra
# end-to-end check; the requests may or may not overlap, so it is not what shows the lock holds (the two checks above do).
TAG="$(etag research_bot)"
race_pids=()
for n in 1 2 3 4 5; do (BODY="${TEMP_RUNTIME}/race-${n}.json" IFM="${TAG}" node "${TEMP_RUNTIME}/call.mjs" PATCH /admin/agents/research_bot "{\"purpose\":\"Racer ${n}\"}" >"${TEMP_RUNTIME}/race-${n}.status") & race_pids+=($!); done
# Only these five (a bare wait would wait on the stubs and the gateway too).
wait "${race_pids[@]}"
[[ "$(cat "${TEMP_RUNTIME}"/race-*.status | sort | tr '\n' ' ')" == "200 412 412 412 412 " ]] || fail W7 "five changes with one etag at once answered $(cat "${TEMP_RUNTIME}"/race-*.status | sort | tr '\n' ' '), not one 200 and four 412"
pass

# --- W8: rename ---
reset
tail -n +2 "${DATA}/agents/default/IDENTITY.md" >"${TEMP_RUNTIME}/default-body.md"
status="$(patch default '{"name":"Sage"}')"; expect "${status}" 200 - W8 "renaming the default agent's pending file"
[[ "$(head -n 1 "${DATA}/agents/default/IDENTITY.md")" == "# Sage" ]] || fail W8 "the title is not the new name"
tail -n +2 "${DATA}/agents/default/IDENTITY.md" | grep -v -xF '<!-- mindstone-identity: forming -->' | cmp -s - <(grep -v -xF '<!-- mindstone-identity: forming -->' "${TEMP_RUNTIME}/default-body.md") || fail W8 "the rename changed more than the title (and the forming line)"
agents W8
js 'v("default").name === "Sage" && v("default").nameIsPlaceholder === false && v("default").identity === "pending"' || fail W8 "the renamed pending agent is not named Sage and still pending: $(node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); const a=b.agents[0]; console.log(a.name, a.nameIsPlaceholder, a.identity)' "${BODY}")"
call GET /admin/status >/dev/null
node -e 'const s=JSON.stringify(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"))); process.exit(/"agentId":"default"[^}]*"name":"Sage"/.test(s)?0:1)' "${BODY}" || fail W8 "/admin/status does not give the default agent's new name"
tail -n +2 "${DATA}/agents/research_bot/IDENTITY.md" >"${TEMP_RUNTIME}/rb-body.md"
status="$(patch research_bot '{"name":"Seeker"}')"; expect "${status}" 200 - W8 "renaming a formed agent"
tail -n +2 "${DATA}/agents/research_bot/IDENTITY.md" | cmp -s - "${TEMP_RUNTIME}/rb-body.md" || fail W8 "renaming a formed agent changed its body"
grep -qF 'mindstone-identity: forming' "${DATA}/agents/research_bot/IDENTITY.md" && fail W8 "renaming a formed agent made it pending"
printf '# Elsewhere\n\nSet on the host.\n' >"${OUTSIDE}/IDENTITY.md"
cp "${OUTSIDE}/IDENTITY.md" "${TEMP_RUNTIME}/outside-before.md"
mkdir -p "${DATA}/agents/linked" "${OUTSIDE}/fl"
ln -s "${OUTSIDE}/IDENTITY.md" "${DATA}/agents/linked/IDENTITY.md"
printf '# Folder link\n' >"${OUTSIDE}/fl/IDENTITY.md"
ln -s "${OUTSIDE}/fl" "${DATA}/agents/folderlink"
TEMP_OUTSIDE="${OUTSIDE}" EDIT='c.agents.elsewhere = { id: "elsewhere", identityPath: process.env.TEMP_OUTSIDE + "/IDENTITY.md", defaultModel: "alpha/stub-model" }; c.agents.linked = { id: "linked", identityPath: "agents/linked/IDENTITY.md", defaultModel: "alpha/stub-model" }; c.agents.folderlink = { id: "folderlink", identityPath: "agents/folderlink/IDENTITY.md", defaultModel: "alpha/stub-model" }' node -e '
const fs = require("fs"); const p = process.env.CONFIG; const c = JSON.parse(fs.readFileSync(p, "utf8")); eval(process.env.EDIT); fs.writeFileSync(p, JSON.stringify(c, null, 2));'
status="$(patch elsewhere '{"name":"Moved"}')"; expect "${status}" 422 identity_host_set W8 "renaming an agent whose file is outside agents/"
js 'b.error === "This agent\u0027s identity file is set on the gateway host; rename it there." && b.field === "name"' || fail W8 "identity_host_set's text is not the plan's"
status="$(patch linked '{"name":"Moved"}')"; expect "${status}" 422 identity_host_set W8 "renaming an agent whose file is a link out of agents/"
status="$(patch folderlink '{"name":"Moved"}')"; expect "${status}" 422 identity_host_set W8 "renaming an agent whose folder is a link out of agents/"
cmp -s "${OUTSIDE}/IDENTITY.md" "${TEMP_RUNTIME}/outside-before.md" && [[ "$(cat "${OUTSIDE}/fl/IDENTITY.md")" == "# Folder link" ]] || fail W8 "a refused rename changed a host-set file"
# A link anywhere between agents/ and the file is refused: agents/bob-link is a link to another agent's folder, and
# agents/own/sub one folder down is a link to a third. Neither of those agents' IDENTITY.md changes.
mkdir -p "${DATA}/agents/assistant" "${DATA}/agents/own"
printf '# Assistant\n\nThe real one.\n' >"${DATA}/agents/assistant/IDENTITY.md"
ln -s research_bot "${DATA}/agents/bob-link"
ln -s "${DATA}/agents/assistant" "${DATA}/agents/own/sub"
cp "${DATA}/agents/research_bot/IDENTITY.md" "${TEMP_RUNTIME}/w8-rb.md"
cp "${DATA}/agents/assistant/IDENTITY.md" "${TEMP_RUNTIME}/w8-assistant.md"
edit 'c.agents.bob = { id: "bob", identityPath: "agents/bob-link/IDENTITY.md", defaultModel: "alpha/stub-model" }; c.agents.own = { id: "own", identityPath: "agents/own/sub/IDENTITY.md", defaultModel: "alpha/stub-model" }'
status="$(patch bob '{"name":"Linked Bob"}')"; expect "${status}" 422 identity_host_set W8 "renaming an agent whose identityPath goes through agents/bob-link, a link to another agent's folder"
status="$(patch own '{"name":"Linked Own"}')"; expect "${status}" 422 identity_host_set W8 "renaming an agent whose identityPath goes through agents/own/sub, a link one folder down"
cmp -s "${DATA}/agents/research_bot/IDENTITY.md" "${TEMP_RUNTIME}/w8-rb.md" && cmp -s "${DATA}/agents/assistant/IDENTITY.md" "${TEMP_RUNTIME}/w8-assistant.md" || fail W8 "a rename wrote through a link inside agents/ into another agent's IDENTITY.md"
cp "${TEMP_RUNTIME}/w8-rb.md" "${DATA}/agents/research_bot/IDENTITY.md"
edit 'delete c.agents.bob; delete c.agents.own'
rm -rf "${DATA}/agents/bob-link" "${DATA}/agents/own" "${DATA}/agents/assistant"
# A title goes only into an IDENTITY.md in a folder below agents/: a host-set path to any other file is refused, and
# the file is left byte for byte.
printf '{"version":2,"agents":[]}\n' >"${DATA}/agents/INDEX.JSON"
printf '# Not an agent\n\nA file in the agents folder itself.\n' >"${DATA}/agents/IDENTITY.md"
for path in agents/INDEX.JSON agents/default/USER.md agents/IDENTITY.md; do
  cp "${DATA}/${path}" "${TEMP_RUNTIME}/w8-file-before"
  edit "c.agents.odd = { id: \"odd\", identityPath: \"${path}\", defaultModel: \"alpha/stub-model\" }"
  status="$(patch odd '{"name":"Odd One"}')"; expect "${status}" 422 identity_host_set W8 "renaming an agent whose identityPath is ${path}, not an IDENTITY.md in a folder below agents/"
  cmp -s "${DATA}/${path}" "${TEMP_RUNTIME}/w8-file-before" || fail W8 "a rename wrote a title into ${path}"
  cp "${TEMP_RUNTIME}/w8-file-before" "${DATA}/${path}"
done
edit 'delete c.agents.odd'
rm -f "${DATA}/agents/INDEX.JSON" "${DATA}/agents/IDENTITY.md"
status="$(patch handmade '{"name":"Crafted"}')"; expect "${status}" 422 identity_host_set W8 "renaming an agent with no identity file set"
js '/has no identity file set; set agents\.handmade\.identityPath on the gateway host/.test(b.error)' || fail W8 "the no-identity-file refusal doesn't say so"
edit 'c.agents.nofolder = { id: "nofolder", identityPath: "agents/nofolder/IDENTITY.md", defaultModel: "alpha/stub-model" }'
status="$(patch nofolder '{"name":"Homeless"}')"; expect "${status}" 422 identity_host_set W8 "renaming an agent whose identity folder doesn't exist"
js '/identity folder doesn.t exist/.test(b.error)' || fail W8 "a missing identity folder gets the host-set sentence, not its own"
# B2: the renamed pending default still forms, around its new name.
: >"${BODIES}"
chat mindstone/default "hello"
grep -qF 'Name (fixed, given by the owner): Sage' "${BODIES}" || fail W8 "the formation prompt is not offered (with the new name) after renaming the pending default"
# A rename whose config save fails puts the identity file back: the config's folder can't take a new file.
cp "${DATA}/agents/research_bot/IDENTITY.md" "${TEMP_RUNTIME}/rb-before-undo.md"
TAG="$(etag research_bot)"
chmod a-w "${DATA}"
status="$(IFM="${TAG}" call PATCH /admin/agents/research_bot '{"name":"Undone","purpose":"Changed too."}')"
chmod u+w "${DATA}"
[[ "${status}" != 200 ]] || fail W8 "the control: a save into a read-only config folder succeeded"
cmp -s "${DATA}/agents/research_bot/IDENTITY.md" "${TEMP_RUNTIME}/rb-before-undo.md" || fail W8 "a rename whose config save failed left the new title"
# When the file then can't be put back either, the request fails with the save's own error, the undo's failure noted.
node --input-type=module -e '
import { chmodSync, mkdirSync, writeFileSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { buildAgentViews } from "./packages/mindstone-gateway/dist/agents-api.js";
import { handleAdminAgentsWrite } from "./packages/mindstone-gateway/dist/agents-write.js";
const root = join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, "n4");
const folder = join(root, "agents", "rb");
mkdirSync(folder, { recursive: true });
writeFileSync(join(folder, "IDENTITY.md"), "# Old Name\n\nKept.\n");
const configPath = join(root, "config.json");
const config = { agents: { default: { id: "default" }, rb: { id: "rb", identityPath: "agents/rb/IDENTITY.md" } } };
writeFileSync(configPath, JSON.stringify(config));
const deps = {
  sendJson: () => {}, modelListing: async () => ({ providers: [], models: [] }), running: () => false, configUnreadableText: "x",
  readBody: async () => ({ name: "New Name", purpose: "Changed too." }), writeLock: async (work) => work(),
  readConfig: () => ({ config: JSON.parse(readFileSync(configPath, "utf8")) }),
  writeConfig: () => { chmodSync(folder, 0o555); throw new Error("the save failed"); },
  advancedSettings: () => false, audit: () => {}, personaProblem: () => () => undefined, formationMarkerPath: (id) => join(root, id + ".json"),
};
const context = { config, configError: false, configPath, paths: { dataDir: root, piAgentDir: join(root, "pi") } };
const etag = (await buildAgentViews(context, deps)).views.find((v) => v.id === "rb").etag;
let message = "";
try { await handleAdminAgentsWrite({ method: "PATCH", headers: { "if-match": etag } }, {}, new URL("http://x/admin/agents/rb"), context, deps); } catch (error) { message = String(error?.message ?? error); }
chmodSync(folder, 0o755);
process.exit(/^the save failed \(note: the identity file.s new title couldn.t be put back/.test(message) ? 0 : 1);' || fail W8 "a rename whose save failed and whose file could not be put back did not fail with the save's own error, noted"
pass

# --- W9: identity at create, formation ---
reset
: >"${BODIES}"
status="$(call POST /admin/agents '{"name":"Scribe","purpose":"Writes short summaries.","model":"alpha/stub-model","identity":{"mode":"formation"}}')"
expect "${status}" 201 - W9 "a formation-mode agent"
js 'b.agent.identity === "pending" && b.agent.name === "Scribe" && b.agent.nameIsPlaceholder === false' || fail W9 "a formation-mode agent is not pending under its name"
[[ "$(head -n 1 "${DATA}/agents/scribe/IDENTITY.md")" == "# Scribe" ]] && grep -qxF '<!-- mindstone-identity: forming -->' "${DATA}/agents/scribe/IDENTITY.md" || fail W9 "the formation file has no title or forming line"
chat mindstone/scribe "hello"
grep -qF 'Name (fixed, given by the owner): Scribe' "${BODIES}" || fail W9 "the formation prompt does not seed the given name"
grep -qF 'Purpose: Writes short summaries.' "${BODIES}" || fail W9 "the formation prompt does not seed the purpose"
grep -qF 'Candidate name seed: Ada' "${BODIES}" && fail W9 "the formation prompt seeds the onboarding name for a named agent"
grep -qF 'tentative candidate names' "${BODIES}" && fail W9 "the formation prompt invites naming a named agent"
# The control: the default agent's own (unnamed) formation still gets the onboarding seed.
: >"${BODIES}"
chat mindstone/default "hello"
grep -qF 'Candidate name seed: Ada' "${BODIES}" || fail W9 "the control: the default agent's formation prompt has no onboarding seed"
node --input-type=module -e '
import { synthesizeMindStoneIdentityActivation } from "./packages/mindstone-core/dist/index.js";
const preview = synthesizeMindStoneIdentityActivation({ configPath: process.env.CONFIG, agentId: "scribe", dryRun: true });
process.exit(preview.name === "Scribe" ? 0 : 1);' || fail W9 "activation does not keep the given name"
agents W9
js 'v("research_bot").identity === "formed"' || fail W9 "a named title with no forming line is not formed"
status="$(call POST /admin/agents "{\"name\":\"Starter\",\"purpose\":\"x\",\"model\":\"alpha/stub-model\",\"identity\":{\"mode\":\"starter\",\"text\":\"You are Starter.\"}}")"
js 'b.agent && b.agent.identity === "formed"' || fail W9 "a starter identity is not formed"
pass

# --- W10: remove ---
reset
status="$(remove default)"; expect "${status}" 409 is_default W10 "removing the default agent"
edit 'c.routing.defaultAgentId = "handmade"'
status="$(remove handmade)"; expect "${status}" 409 answers_connectors W10 "removing the agent connectors answer as"
reset
edit 'c.agents.slowpoke = { id: "slowpoke", defaultModel: "gamma/stub-model" }'
rm -f "${RELEASE_FILE}"
BODY="${TEMP_RUNTIME}/slow-chat.json" node "${TEMP_RUNTIME}/call.mjs" POST /v1/chat/completions '{"model":"mindstone/slowpoke","messages":[{"role":"user","content":"take your time"}]}' >/dev/null 2>&1 &
slow_chat_pid=$!
seen=""
for _ in $(seq 1 60); do
  call GET /admin/agents >/dev/null
  if js 'v("slowpoke").removable.reason === "running"'; then seen=1; break; fi
  sleep 0.25
done
[[ -n "${seen}" ]] || fail W10 "the control: slowpoke's turn never showed as running"
status="$(remove slowpoke)"; expect "${status}" 409 running W10 "removing an agent while its turn runs"
: >"${RELEASE_FILE}"
wait "${slow_chat_pid}" 2>/dev/null || true
slow_chat_pid=""
done_seen=""
for _ in $(seq 1 40); do call GET /admin/agents >/dev/null; if js 'v("slowpoke").removable.ok === true'; then done_seen=1; break; fi; sleep 0.25; done
[[ -n "${done_seen}" ]] || fail W10 "slowpoke stays running after its turn"
status="$(remove slowpoke)"; expect "${status}" 200 - W10 "removing it once its turn ended"
# Every list naming only the removed agent is left as [] (unset would mean every agent).
reset
mkdir -p "${DATA}/agents/victim" "${DATA}/identity-formation"
printf '# Victim\n\nAbout to go.\n' >"${DATA}/agents/victim/IDENTITY.md"
printf '{"claimed":true}\n' >"${DATA}/identity-formation/victim.json"
edit 'c.agents.victim = { id: "victim", identityPath: "agents/victim/IDENTITY.md", defaultModel: "alpha/stub-model" }; c.routing.nonOwnerAgents = ["victim"]; c.routing.delegation = { agents: ["victim"] }; c.agents.research_bot.delegation = { mayAsk: ["victim"] }'
find "${DATA}" -type f ! -path '*/admin/*' ! -path '*/agents/victim/*' ! -path '*/identity-formation/*' ! -name config.json -exec shasum {} + 2>/dev/null | sort >"${TEMP_RUNTIME}/tree-before.txt"
status="$(remove victim)"; expect "${status}" 200 - W10 "removing an agent with no grant"
js 'b.removed === "victim" && b.kept.conversations === true && b.kept.memory === true && b.kept.identity === "moved"' || fail W10 "the removal's answer is wrong"
cfg '!("victim" in c.agents) && Array.isArray(c.routing.nonOwnerAgents) && c.routing.nonOwnerAgents.length === 0 && Array.isArray(c.routing.delegation.agents) && c.routing.delegation.agents.length === 0 && Array.isArray(c.agents.research_bot.delegation.mayAsk) && c.agents.research_bot.delegation.mayAsk.length === 0' || fail W10 "an emptied list was not kept as []: $(node -e 'const c=JSON.parse(require("fs").readFileSync(process.env.CONFIG,"utf8")); console.log(JSON.stringify({n:c.routing.nonOwnerAgents,d:c.routing.delegation,m:c.agents.research_bot.delegation}))')"
[[ "$(user_models)" == "mindstone/default" ]] || fail W10 "a User's agents after the removal are $(user_models), not only the default agent"
[[ ! -e "${DATA}/agents/victim" ]] || fail W10 "the removed agent's folder is still in agents/"
ls "${DATA}"/agents/.removed/victim-*/IDENTITY.md >/dev/null 2>&1 || fail W10 "the removed agent's folder is not in agents/.removed/"
ls "${DATA}"/agents/.removed/victim-*/identity-formation.json >/dev/null 2>&1 || fail W10 "the formation record was not moved"
[[ ! -e "${DATA}/identity-formation/victim.json" ]] || fail W10 "the formation record is still in place"
node -e 'const l=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); process.exit(Array.isArray(l) && l.some((e)=>e.id==="victim" && e.name==="Victim" && !isNaN(Date.parse(e.removedAt)))?0:1)' "${DATA}/admin/removed-agents.json" 2>/dev/null || fail W10 "the removal is not recorded in admin/removed-agents.json"
find "${DATA}" -type f ! -path '*/admin/*' ! -path '*/agents/victim/*' ! -path '*/agents/.removed/*' ! -path '*/identity-formation/*' ! -name config.json -exec shasum {} + 2>/dev/null | sort >"${TEMP_RUNTIME}/tree-after.txt"
cmp -s "${TEMP_RUNTIME}/tree-before.txt" "${TEMP_RUNTIME}/tree-after.txt" || fail W10 "a removal wrote outside its own files: $(diff "${TEMP_RUNTIME}/tree-before.txt" "${TEMP_RUNTIME}/tree-after.txt" | head -5)"
# The same name made again forms again (its formation record moved away), and is no longer recorded as removed.
: >"${BODIES}"
status="$(call POST /admin/agents '{"name":"Victim","purpose":"Back again.","model":"alpha/stub-model","identity":{"mode":"formation"}}')"; expect "${status}" 201 - W10 "making the same name again"
js 'b.agent.id === "victim"' || fail W10 "the remade agent's id is not victim"
chat mindstone/victim "hello"
grep -qF 'Name (fixed, given by the owner): Victim' "${BODIES}" || fail W10 "the remade agent did not form again"
node -e 'const l=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); process.exit(l.some((e)=>e.id==="victim")?1:0)' "${DATA}/admin/removed-agents.json" || fail W10 "the remade agent is still recorded as removed"
# Files that aren't only the agent's own stay where they are.
reset
mkdir -p "${DATA}/agents/holder" "${OUTSIDE}/folder"
printf '# Holder\n' >"${DATA}/agents/holder/IDENTITY.md"
printf '# Guest\n' >"${DATA}/agents/holder/guest.md"
printf '# Linked out\n' >"${OUTSIDE}/folder/IDENTITY.md"
ln -s "${OUTSIDE}/folder" "${DATA}/agents/linkfolder"
edit 'c.agents.holder = { id: "holder", identityPath: "agents/holder/IDENTITY.md", defaultModel: "alpha/stub-model" }; c.agents.guest = { id: "guest", identityPath: "agents/holder/guest.md", defaultModel: "alpha/stub-model" }; c.agents.sharer = { id: "sharer", identityPath: "agents/default/IDENTITY.md", defaultModel: "alpha/stub-model" }; c.agents.linkfolder = { id: "linkfolder", identityPath: "agents/linkfolder/IDENTITY.md", defaultModel: "alpha/stub-model" }'
status="$(remove holder)"; expect "${status}" 200 - W10 "removing an agent whose folder holds another agent's file"
js 'b.kept.identity === "left" && typeof b.note === "string"' || fail W10 "a folder holding another agent's file is not reported left"
[[ -f "${DATA}/agents/holder/guest.md" && -f "${DATA}/agents/holder/IDENTITY.md" ]] || fail W10 "a folder holding another agent's file was moved"
# Another agent's path names a link in the folder to a file elsewhere: the folder is still seen to hold it.
mkdir -p "${DATA}/agents/porter" "${OUTSIDE}/pointed"
printf '# Porter\n' >"${DATA}/agents/porter/IDENTITY.md"
printf '# Pointed\n' >"${OUTSIDE}/pointed/IDENTITY.md"
ln -s "${OUTSIDE}/pointed/IDENTITY.md" "${DATA}/agents/porter/pointer.md"
edit 'c.agents.porter = { id: "porter", identityPath: "agents/porter/IDENTITY.md", defaultModel: "alpha/stub-model" }; c.agents.pointed = { id: "pointed", identityPath: "agents/porter/pointer.md", defaultModel: "alpha/stub-model" }'
status="$(remove porter)"; expect "${status}" 200 - W10 "removing an agent whose folder holds another agent's link to a file elsewhere"
js 'b.kept.identity === "left"' || fail W10 "a folder holding another agent's link (to a file elsewhere) is not reported left"
[[ -L "${DATA}/agents/porter/pointer.md" && -f "${DATA}/agents/porter/IDENTITY.md" ]] || fail W10 "a folder holding another agent's link was moved"
# Another agent's path goes through a link elsewhere into a folder inside it: the folder is still seen to hold its file.
mkdir -p "${DATA}/agents/inner/deep"
printf '# Inner\n' >"${DATA}/agents/inner/IDENTITY.md"
printf '# Outer\n' >"${DATA}/agents/inner/deep/OUTER.md"
ln -s "${DATA}/agents/inner/deep" "${OUTSIDE}/into"
TEMP_OUTSIDE="${OUTSIDE}" edit 'c.agents.inner = { id: "inner", identityPath: "agents/inner/IDENTITY.md", defaultModel: "alpha/stub-model" }; c.agents.outer = { id: "outer", identityPath: process.env.TEMP_OUTSIDE + "/into/OUTER.md", defaultModel: "alpha/stub-model" }'
status="$(remove inner)"; expect "${status}" 200 - W10 "removing an agent whose folder another agent's path reaches through a link elsewhere"
js 'b.kept.identity === "left"' || fail W10 "a folder another agent's path reaches through a link elsewhere is not reported left"
[[ -f "${DATA}/agents/inner/deep/OUTER.md" && -f "${DATA}/agents/inner/IDENTITY.md" ]] || fail W10 "a folder another agent's path reaches through a link elsewhere was moved"
cp "${DATA}/agents/default/IDENTITY.md" "${TEMP_RUNTIME}/default-before.md"
status="$(remove sharer)"; expect "${status}" 200 - W10 "removing an agent that shares the default agent's file"
cmp -s "${DATA}/agents/default/IDENTITY.md" "${TEMP_RUNTIME}/default-before.md" && [[ -d "${DATA}/agents/default" ]] || fail W10 "removing a sharer touched agents/default/"
status="$(remove linkfolder)"; expect "${status}" 200 - W10 "removing an agent whose folder is a link out"
js 'b.kept.identity === "left"' || fail W10 "a linked folder is not reported left"
# The removal record can't be written (its path is a folder): the removal stands, says so, and is audited.
rm -f "${DATA}/admin/removed-agents.json"; mkdir -p "${DATA}/admin/removed-agents.json"
edit 'c.agents.unrecorded = { id: "unrecorded", defaultModel: "alpha/stub-model" }'
status="$(remove unrecorded)"; expect "${status}" 200 - W10 "removing an agent while its record can't be written"
js '/removed-agents\.json/.test(b.note ?? "")' || fail W10 "a record that couldn't be written isn't in the note"
cfg '!("unrecorded" in c.agents)' || fail W10 "the removal didn't stand when its record failed"
tail -n 1 "${AUDIT}" | grep -q '"agent_removed"' || fail W10 "the removal isn't audited when its record failed"
rm -rf "${DATA}/admin/removed-agents.json"
[[ -L "${DATA}/agents/linkfolder" && -f "${OUTSIDE}/folder/IDENTITY.md" ]] || fail W10 "a linked folder or its target was moved"
pass

# --- W11: the raw routes ---
reset
edit 'c.routing.availableModels = ["alpha/stub-model"]; c.routing.defaultModel = "alpha/stub-model"; c.agents.research_bot.defaultModel = "alpha/stub-model"'
raw() { call PATCH "/admin/config/$1" "$2"; }
status="$(raw agents '{"research_bot":{"defaultModel":"beta/stub-model"}}')"; [[ "${status}" == 422 ]] && js 'b.code === "model_not_allowed"' || fail W11 "agents.*.defaultModel off the list answered ${status}"
status="$(raw routing '{"defaultModel":"beta/stub-model"}')"; [[ "${status}" == 422 ]] && js 'b.code === "model_not_allowed"' || fail W11 "routing.defaultModel off the list answered ${status}"
edit 'c.agents.handmade.defaultModel = "beta/stub-model"'
status="$(raw agents '{"handmade":{"description":"Still made by hand."}}')"; [[ "${status}" == 200 ]] || fail W11 "a stored model off the list blocks an unrelated save (${status})"
status="$(raw agents '{"research_bot":{"defaultModel":"mindstone/default"}}')"; [[ "${status}" == 200 ]] || fail W11 "an agent alias was refused (${status})"
status="$(raw agents '{"research_bot":{"defaultModel":""}}')"; [[ "${status}" == 200 ]] || fail W11 "clearing an agent's model with \"\" was refused while routing.defaultModel is set (${status})"
status="$(raw agents '{"research_bot":{"defaultModel":"alpha/stub-model"}}')"; [[ "${status}" == 200 ]] || fail W11 "the control: a model on the list was refused (${status})"
status="$(raw agents '{"research_bot":{"defaultModel":null}}')"; [[ "${status}" == 200 ]] || fail W11 "clearing an agent's model with null was refused while routing.defaultModel is set (${status})"
status="$(raw agents '{"fresh":{"id":"fresh"}}')"; [[ "${status}" == 200 ]] || fail W11 "a new agent with no model was refused while routing.defaultModel is set (${status})"
status="$(raw routing '{"defaultModel":null}')"; [[ "${status}" == 422 ]] && js 'b.code === "model_not_allowed"' || fail W11 "clearing routing.defaultModel with a list set answered ${status}"
edit 'delete c.routing.defaultModel; c.agents.research_bot.defaultModel = "alpha/stub-model"; delete c.agents.fresh'
status="$(raw agents '{"research_bot":{"defaultModel":null}}')"; [[ "${status}" == 422 ]] && js 'b.code === "model_not_allowed"' || fail W11 "clearing an agent's model with a list and no install default answered ${status}"
status="$(raw agents '{"fresh":{"id":"fresh"}}')"; [[ "${status}" == 422 ]] && js 'b.code === "model_not_allowed"' || fail W11 "a new agent with no model, a list and no install default, answered ${status}"
status="$(raw agents '{"fresh":{"id":"fresh","defaultModel":"alpha/stub-model"}}')"; [[ "${status}" == 200 ]] || fail W11 "the control: a new agent with a model on the list was refused (${status})"
edit 'delete c.routing.availableModels; c.routing.defaultModel = "beta/stub-model"'
status="$(raw routing '{"defaultModel":null}')"; [[ "${status}" == 200 ]] || fail W11 "clearing routing.defaultModel with no list was refused (${status})"
pass

# --- W12: audit ---
reset
: >"${AUDIT}"
call POST /admin/agents '{"name":"Zebrafish","purpose":"Quokka duties.","model":"alpha/stub-model","identity":{"mode":"starter","text":"Narwhal notes."}}' >/dev/null
patch zebrafish '{"name":"Zebrafish Two","purpose":"Quokka duties again."}' >/dev/null
patch zebrafish '{"model":"beta/stub-model","confirmModelChange":true}' >/dev/null
call POST /admin/agents '{"name":"","purpose":"Quokka","model":"alpha/stub-model","identity":{"mode":"formation"}}' >/dev/null
remove zebrafish >/dev/null
node -e '
const lines = require("fs").readFileSync(process.argv[1], "utf8").trim().split("\n").map((l) => JSON.parse(l)).filter((e) => e.target === "agents");
const actions = lines.map((e) => e.action).join(",");
const want = "agent_created,agent_updated,agent_model_changed,refused,agent_removed";
const problems = [];
if (actions !== want) problems.push(`the actions are ${actions}, not ${want}`);
const updated = lines.find((e) => e.action === "agent_updated");
if (!updated || JSON.stringify(updated.fields) !== JSON.stringify(["name", "purpose"])) problems.push("agent_updated does not name the fields changed");
const refused = lines.find((e) => e.action === "refused");
if (!refused || refused.reason !== "name_invalid" || refused.status !== 422) problems.push("the refusal is not audited with its code");
if (!lines.every((e) => e.userId === "smoke-admin")) problems.push("a line is not the signed user");
if (problems.length) { console.error(problems.join("; ")); process.exit(1); }' "${AUDIT}" 2>"${TEMP_RUNTIME}/w12.txt" || fail W12 "$(cat "${TEMP_RUNTIME}/w12.txt")"
grep -qE 'Zebrafish|Quokka|Narwhal' "${AUDIT}" && fail W12 "the audit holds a name, purpose or identity text"
: >"${AUDIT}"
[[ "$(call POST /admin/agents '{ not json')" == 400 ]] || fail W12 "a body that doesn't parse is not 400"
[[ "$(call PUT /admin/agents '{}')" == 405 ]] || fail W12 "PUT /admin/agents is not 405"
node -e '
const lines = require("fs").readFileSync(process.argv[1], "utf8").trim().split("\n").map((l) => JSON.parse(l)).filter((e) => e.target === "agents" && e.action === "refused");
const ok = lines.some((e) => e.status === 400 && e.reason === "invalid_body" && e.userId === "smoke-admin") && lines.some((e) => e.status === 405 && e.reason === "method_not_allowed" && e.userId === "smoke-admin");
process.exit(ok ? 0 : 1);' "${AUDIT}" || fail W12 "a 400 or 405 refusal is not audited as refused with the user: $(cat "${AUDIT}")"
pass

# --- W13: order and the other refusals ---
reset
cp "${CONFIG}" "${TEMP_RUNTIME}/config-good.json"
printf '{ not json' >"${CONFIG}"
status="$(call POST /admin/agents '{"name":"X","purpose":"x","model":"alpha/stub-model","identity":{"mode":"formation"}}')"; expect "${status}" 503 config_unreadable W13 "POST with a config that doesn't load"
status="$(IFM='"x"' call PATCH /admin/agents/research_bot '{"purpose":"x"}')"; expect "${status}" 503 config_unreadable W13 "PATCH with a config that doesn't load"
status="$(IFM='"x"' call DELETE /admin/agents/research_bot)"; expect "${status}" 503 config_unreadable W13 "DELETE with a config that doesn't load"
cp "${TEMP_RUNTIME}/config-good.json" "${CONFIG}"
status="$(IFM='"00000000000000000000000000000000"' call PATCH /admin/agents/research_bot '{"purpose":"two\nlines"}')"; expect "${status}" 412 stale W13 "a stale etag with a bad field (the etag first)"
status="$(IFM='"x"' call PATCH /admin/agents/nope '{"purpose":"x"}')"; expect "${status}" 404 not_found W13 "PATCH on an id that isn't there"
status="$(IFM='"x"' call DELETE /admin/agents/ua-abc123def456)"; expect "${status}" 404 not_found W13 "DELETE on a User agent's id"
status="$(IFM='"x"' call PATCH /admin/agents/options '{"purpose":"x"}')"; expect "${status}" 405 method_not_allowed W13 "PATCH on the options route"
status="$(call PUT /admin/agents '{}')"; expect "${status}" 405 method_not_allowed W13 "PUT /admin/agents"
# A setting edited by hand elsewhere in the config fails the config's own check: a create is refused with invalid, and
# nothing is written (the config byte for byte, and no folder).
edit 'c.usage = { enabled: true }'
cp "${CONFIG}" "${TEMP_RUNTIME}/config-before-w13.json"
status="$(call POST /admin/agents '{"name":"Checked","purpose":"x","model":"alpha/stub-model","identity":{"mode":"formation"}}')"; expect "${status}" 422 invalid W13 "a create while a hand-edited setting fails the config's own check"
cmp -s "${CONFIG}" "${TEMP_RUNTIME}/config-before-w13.json" && [[ ! -e "${DATA}/agents/checked" ]] || fail W13 "a create refused as invalid wrote the config or made a folder"
edit 'delete c.usage'
status="$(patch research_bot '{}')"; expect "${status}" 422 nothing_to_change W13 "an empty change"
status="$(patch research_bot '{"confirmOneWay":true}')"; expect "${status}" 422 nothing_to_change W13 "a confirm with nothing to change"
# A list naming an agent removed by hand ("ghost") doesn't block a change that rewrites it: the stale id is dropped.
edit 'c.agents.research_bot.delegation = { mayAsk: ["handmade", "default", "ghost"] }; c.agents.handmade.delegation = { mayAsk: ["research_bot", "ghost"] }'
status="$(patch research_bot '{"pairs":{"off":["handmade"]}}')"; expect "${status}" 200 - W13 "a pair change on agents whose lists name a removed agent"
cfg 'JSON.stringify(c.agents.research_bot.delegation.mayAsk) === JSON.stringify(["default"]) && JSON.stringify(c.agents.handmade.delegation.mayAsk) === JSON.stringify([])' || fail W13 "the stale id was not dropped from the rewritten lists: $(node -e 'const c=JSON.parse(require("fs").readFileSync(process.env.CONFIG,"utf8")); console.log(JSON.stringify([c.agents.research_bot.delegation, c.agents.handmade.delegation]))')"
pass

# --- W14: the doctor ---
reset
call POST /admin/agents '{"name":"Hidden One","purpose":"x","model":"alpha/stub-model","identity":{"mode":"formation"}}' >/dev/null
edit 'c.agents.later = { id: "later", defaultModel: "alpha/stub-model" }'
[[ "$(call GET /admin/doctor)" == 200 ]] || fail W14 "the doctor did not answer"
node -e 'const r=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).report; const c=r.checks.find((x)=>x.id==="routing.nonOwnerAgents.adminsOnly"); process.exit(c && /hidden-one/.test(c.detail ?? c.message ?? JSON.stringify(c)) && /later/.test(JSON.stringify(c)) && !/research_bot/.test(JSON.stringify(c)) ? 0 : 1)' "${BODY}" || fail W14 "the doctor does not name the agents only Admins can use: $(node -e 'const r=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).report; console.log(JSON.stringify(r.checks.filter((x)=>/nonOwner/.test(x.id))))' "${BODY}")"
pass

# --- W15: the admin gate ---
reset
cp "${CONFIG}" "${TEMP_RUNTIME}/config-before-w15.json"
[[ "$(call POST /admin/agents '{"name":"Gate","purpose":"x","model":"alpha/stub-model","identity":{"mode":"formation"}}' user smoke-user)" == 403 ]] || fail W15 "a user's POST is not 403"
[[ "$(IFM="$(etag research_bot)" call PATCH /admin/agents/research_bot '{"purpose":"x"}' user smoke-user)" == 403 ]] || fail W15 "a user's PATCH is not 403"
[[ "$(IFM="$(etag research_bot)" call DELETE /admin/agents/research_bot '' user smoke-user)" == 403 ]] || fail W15 "a user's DELETE is not 403"
[[ "$(call POST /admin/agents '{"name":"Gate","purpose":"x","model":"alpha/stub-model","identity":{"mode":"formation"}}' noadmin)" == 401 ]] || fail W15 "a POST without the admin credential is not 401"
cmp -s "${CONFIG}" "${TEMP_RUNTIME}/config-before-w15.json" && [[ ! -e "${DATA}/agents/gate" ]] || fail W15 "a refused caller wrote something"
pass

# --- P1-P9: talking to other agents (no grant in every case unless it says so) ---
P_EDIT='c.agents.ana = { id: "ana", defaultModel: "alpha/stub-model" }; c.agents.ben = { id: "ben", defaultModel: "alpha/stub-model" }; c.agents.cal = { id: "cal", defaultModel: "alpha/stub-model" };'
pair() { node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); const a=b.agents.find((x)=>x.id===process.argv[2]); process.stdout.write(a.pairView.find((p)=>p.id===process.argv[3])?.state ?? "none")' "${BODY}" "$1" "$2"; }
# P1: switch off
reset; edit "${P_EDIT} c.agents.ben.delegation = { mayAsk: [\"ana\", \"cal\"] }"
status="$(patch ana '{"talks":false}')"; expect "${status}" 200 - P1 "switch off"
cfg 'c.agents.ana.delegation.askable === false && Array.isArray(c.agents.ana.delegation.mayAsk) && c.agents.ana.delegation.mayAsk.length === 0' || fail P1 "switch off did not write askable false and mayAsk []"
cfg 'JSON.stringify(c.agents.ben.delegation.mayAsk) === JSON.stringify(["cal"])' || fail P1 "switch off left the agent in another agent's list"
agents P1
js 'v("ana").talks.state === "off" && v("ana").pairView.every((p) => p.state === "off")' || fail P1 "the view is not off with every pair off"
pass
# P2: pair off
reset; edit "${P_EDIT}"
status="$(patch ana '{"pairs":{"off":["ben"]}}')"; expect "${status}" 200 - P2 "pair off"
agents P2
[[ "$(pair ana ben)" == off && "$(pair ben ana)" == off ]] || fail P2 "the pair ana-ben is not off both ways ($(pair ana ben))"
[[ "$(pair ana cal)" == on && "$(pair ben cal)" == on ]] || fail P2 "pair off changed another pair"
pass
# P3: pair back on
status="$(patch ana '{"pairs":{"on":["ben"]}}')"; expect "${status}" 200 - P3 "pair on, no grant"
agents P3
[[ "$(pair ana ben)" == on ]] || fail P3 "the pair is not back on ($(pair ana ben))"
pass
# P4: switch back on
reset; edit "${P_EDIT} c.agents.ben.delegation = { mayAsk: [\"ana\", \"cal\"] }"
patch ana '{"talks":false}' >/dev/null
status="$(patch ana '{"talks":true}')"; expect "${status}" 200 - P4 "switch on, no grant"
cfg 'c.agents.ana.delegation.askable === true && c.agents.ana.delegation.mayAsk === "all" && c.agents.ben.delegation.mayAsk.includes("ana")' || fail P4 "switch on did not restore the default and rejoin the explicit list"
agents P4
js 'v("ana").talks.state === "on" && v("ana").pairView.every((p) => p.state === "on")' || fail P4 "not every pair is on after switch on"
pass
# P5: create joins every switch-on agent, explicit lists included
reset; edit "${P_EDIT} c.agents.ben.delegation = { mayAsk: [\"ana\", \"cal\"] }"
status="$(call POST /admin/agents '{"name":"Dee","purpose":"x","model":"alpha/stub-model","identity":{"mode":"formation"}}')"; expect "${status}" 201 - P5 "create"
cfg 'c.agents.ben.delegation.mayAsk.includes("dee")' || fail P5 "the new agent was not added to an explicit list"
agents P5
js 'v("dee").pairView.every((p) => p.state === "on")' || fail P5 "the new agent is not paired with every agent"
pass
# P6: one-way pairs
reset; edit "${P_EDIT} c.agents.ana.delegation = { mayAsk: [\"cal\", \"default\", \"research_bot\", \"handmade\"] }"
agents P6
js 'const p = v("ana").pairView.find((x) => x.id === "ben"); p.state === "one-way" && p.reasonCode === "may_ask" && /mayAsk/.test(p.reason)' || fail P6 "a mayAsk one-way pair does not read one-way with its reason and code"
status="$(patch ana '{"pairs":{"on":["ben"]}}')"; expect "${status}" 409 one_way_confirm P6 "a one-way pair saved without the confirm"
status="$(patch ana '{"pairs":{"on":["ben"]},"confirmOneWay":true}')"; expect "${status}" 200 - P6 "a one-way pair saved with the confirm"
agents P6
[[ "$(pair ana ben)" == on ]] || fail P6 "the confirmed pair is not on both ways"
reset; edit "${P_EDIT} c.agents.ben.delegation = { askable: false }"
agents P6
js 'const p = v("ana").pairView.find((x) => x.id === "ben"); p.state === "one-way" && p.reasonCode === "not_askable"' || fail P6 "an askable one-way pair does not have reasonCode not_askable"
status="$(patch ana '{"pairs":{"on":["ben"]}}')"; expect "${status}" 409 pair_needs_switch P6 "a pair on while the other's switch is set in config"
reset; edit "${P_EDIT} c.routing.delegation = { agents: [\"ana\", \"ben\", \"default\", \"research_bot\", \"handmade\"] }"
agents P6
js 'const p = v("ana").pairView.find((x) => x.id === "cal"); p.state === "one-way" && p.reasonCode === "install_list"' || fail P6 "an install-list one-way pair does not have reasonCode install_list"
status="$(patch ana '{"pairs":{"on":["cal"]},"confirmOneWay":true}')"; expect "${status}" 409 pair_set_by_install P6 "a pair limited by the install's list"
pass
# P7: askSelf, free on both routes
reset; edit "${P_EDIT}"
status="$(patch ana '{"askSelf":true}')"; expect "${status}" 200 - P7 "askSelf on, no grant"
cfg 'c.agents.ana.delegation.askSelf === true' || fail P7 "askSelf on was not written"
status="$(patch ana '{"askSelf":false}')"; expect "${status}" 200 - P7 "askSelf off, no grant"
[[ "$(call PATCH /admin/config/agents '{"ben":{"delegation":{"askSelf":true}}}')" == 200 ]] || fail P7 "the raw route's askSelf is not free"
pass
# P8: the view equals the turn's rule
reset; edit "${P_EDIT} c.agents.ben.delegation = { askable: false }; c.agents.ana.delegation = { mayAsk: [\"cal\"] }; c.routing.delegation = { agents: [\"ana\", \"ben\", \"cal\", \"default\"] }"
agents P8
node --input-type=module -e '
import { readFileSync } from "node:fs";
import { delegateAgentsForTurn } from "./packages/mindstone-gateway/dist/delegate.js";
const b = JSON.parse(readFileSync(process.env.BODY, "utf8"));
const c = JSON.parse(readFileSync(process.env.CONFIG, "utf8"));
const asks = (from, to) => delegateAgentsForTurn(c, "owner", from, () => true).includes(to);
const wrong = [];
for (const a of b.agents) for (const p of a.pairView) {
  const out = asks(a.id, p.id), back = asks(p.id, a.id);
  const want = out && back ? "on" : !out && !back ? "off" : "one-way";
  if (p.state !== want) wrong.push(`${a.id}-${p.id} is ${p.state}, the turn says ${want}`);
}
if (wrong.length) { console.error(wrong.join("; ")); process.exit(1); }' 2>"${TEMP_RUNTIME}/p8.txt" || fail P8 "$(cat "${TEMP_RUNTIME}/p8.txt")"
pass
# P9: no talk write touches routing.delegation, and none needs the grant
reset; edit "${P_EDIT} c.routing.delegation = { maxConcurrent: 2 }"
cfg_delegation() { node -e 'process.stdout.write(JSON.stringify(JSON.parse(require("fs").readFileSync(process.env.CONFIG,"utf8")).routing.delegation))'; }
BEFORE_DELEGATION="$(cfg_delegation)"
for change in '{"talks":false}' '{"talks":true}' '{"pairs":{"off":["ben"]}}' '{"pairs":{"on":["ben"]}}'; do
  status="$(patch ana "${change}")"; expect "${status}" 200 - P9 "the talk change ${change} with no grant"
done
[[ "$(cfg_delegation)" == "${BEFORE_DELEGATION}" ]] || fail P9 "a talk write changed routing.delegation: $(cfg_delegation)"
pass

# --- P10, P11: a list emptied by pair changes doesn't stop an agent taking pairs ---
reset; edit 'c.agents = { default: c.agents.default, ben: { id: "ben", defaultModel: "alpha/stub-model" } }'
status="$(patch ben '{"pairs":{"off":["default"]}}')"; expect "${status}" 200 - P10 "two agents: pair off"
agents P10
js 'v("ben").talks.state === "on" && v("default").talks.state === "on"' || fail P10 "an agent whose pairs are all off reads as switched $(node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); console.log(b.agents.map((a)=>a.id+":"+a.talks.state).join(" "))' "${BODY}"), not on"
status="$(patch ben '{"pairs":{"on":["default"]}}')"; expect "${status}" 200 - P10 "two agents: the pair back on"
agents P10
[[ "$(pair ben default)" == on ]] || fail P10 "the pair turned back on reads $(pair ben default), not on"
pass
reset; edit 'c.agents = { default: c.agents.default, ana: { id: "ana", defaultModel: "alpha/stub-model" }, ben: { id: "ben", defaultModel: "alpha/stub-model" } }'
patch ben '{"pairs":{"off":["default"]}}' >/dev/null
agents P11
SWITCHES_BEFORE="$(node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); console.log(b.agents.filter((a)=>a.id!=="ana").map((a)=>a.id+":"+a.talks.state).join(" "))' "${BODY}")"
status="$(patch ana '{"talks":false}')"; expect "${status}" 200 - P11 "ana off"
agents P11
[[ "$(node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); console.log(b.agents.filter((a)=>a.id!=="ana").map((a)=>a.id+":"+a.talks.state).join(" "))' "${BODY}")" == "${SWITCHES_BEFORE}" ]] || fail P11 "switching ana off changed another agent's switch (${SWITCHES_BEFORE} before)"
status="$(patch ana '{"talks":true}')"; expect "${status}" 200 - P11 "ana back on"
agents P11
js 'v("ana").pairView.every((p) => p.state === "on")' || fail P11 "not every one of ana's pairs is on after switching back on: $(node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); console.log(JSON.stringify(b.agents.find((a)=>a.id==="ana").pairView))' "${BODY}")"
[[ "$(pair ben default)" == off ]] || fail P11 "the ben-default pair turned off before came back"
pass

# --- P12: the runtime: an agent whose mayAsk is [] asks no one; one with none set follows the install ---
reset; edit 'c.agents.mute = { id: "mute", defaultModel: "alpha/stub-model", delegation: { mayAsk: [] } }; c.agents.free = { id: "free", defaultModel: "alpha/stub-model" }'
agents P12
js 'v("mute").talks.state === "on" && v("mute").pairView.every((p) => p.state !== "on")' || fail P12 "the control: mute does not read as on with no pair on"
: >"${BODIES}"; chat mindstone/mute "hello"
node -e 'const lines=require("fs").readFileSync(process.argv[1],"utf8").trim().split("\n").filter(Boolean).map((l)=>JSON.parse(l)); const tools=(lines.at(-1)?.tools??[]).map((t)=>t.function?.name); process.exit(lines.length && !tools.includes("delegate") ? 0 : 1)' "${BODIES}" || fail P12 "an agent whose mayAsk is [] is offered the delegate tool"
: >"${BODIES}"; chat mindstone/free "hello"
node -e 'const lines=require("fs").readFileSync(process.argv[1],"utf8").trim().split("\n").filter(Boolean).map((l)=>JSON.parse(l)); const tool=(lines.at(-1)?.tools??[]).find((t)=>t.function?.name==="delegate"); const targets=(tool?.function?.parameters?.properties?.agent?.enum??[]).slice().sort().join(","); process.exit(targets==="default,handmade,mute,research_bot"?0:1)' "${BODIES}" || fail P12 "an agent with no mayAsk is not offered every other agent the install allows"
node --input-type=module -e '
import { readFileSync } from "node:fs";
import { createDelegateTool, delegateAgentsForTurn, delegationLimits } from "./packages/mindstone-gateway/dist/delegate.js";
const c = JSON.parse(readFileSync(process.env.CONFIG, "utf8"));
const agents = delegateAgentsForTurn(c, "owner", "mute", () => true);
const tool = createDelegateTool({ agents, limits: delegationLimits(c), config: c, runChild: async () => ({ ok: true, text: "should not run" }) });
const out = await tool.execute("call-1", { agent: "free", task: "say hi" });
const text = JSON.stringify(out);
process.exit(agents.length === 0 && /is not an agent you can delegate to/.test(text) && !/should not run/.test(text) ? 0 : 1);' || fail P12 "a delegation from an agent whose mayAsk is [] was not refused"
pass

# --- W15b and the tally: every documented code was seen, and every code seen is in the API reference ---
DOC_CODES="invalid config_unreadable not_found method_not_allowed etag_required stale name_invalid name_taken id_taken reserved_id purpose_invalid model_not_allowed model_locked persona_unknown delegate_unknown one_way_confirm pair_needs_switch pair_set_by_install identity_host_set case_twin host_only running is_default answers_connectors advanced nothing_to_change identity_invalid field_invalid"
missing=""
for code in ${DOC_CODES}; do grep -q "^${code} " "${CODES}" || missing="${missing} ${code}"; done
[[ -z "${missing}" ]] || fail W13 "codes never seen:${missing}"
SECTION="$(awk '/^### Agents: the Agents page.s write routes/{on=1} on&&/^### /&&!/write routes/{on=0} on' docs/gateway/API_REFERENCE.md)"
undocumented=""
for code in $(cut -d' ' -f1 "${CODES}" | sort -u); do printf '%s' "${SECTION}" | grep -q "\`${code}\`" || undocumented="${undocumented} ${code}"; done
[[ -n "${SECTION}" && -z "${undocumented}" ]] || fail W15b "codes not in the API reference's write-routes section:${undocumented:- (no section)}"
pass

if [[ -n "${failed}" ]]; then echo "Failed checks:${failed}" >&2; exit 1; fi
echo "passed: ${checks} check groups"
completed=1
echo "PASS: the agents write API (${checks} check groups)"
