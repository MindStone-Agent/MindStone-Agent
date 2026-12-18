#!/usr/bin/env bash
# The Agents page's write routes (#674): POST /admin/agents, PATCH and DELETE /admin/agents/<id>, and the model rule on
# the raw config routes. Stub models only (three local stub providers); no Docker, no live model.
#   W1  create: 201 with the view, the entry as the gateway builds it (an explicit model, its own identity file, the
#       default agent's USER.md), "Admins only" by default, with no advanced-settings permission on a fresh install
#   W1b a change writes only the fields it names; other settings in the entry stay
#   W2  names: the rule (empty, too long, a line break, an invisible character) and unique in any case
#   W3  ids: made from the name; agent-<n>; "ua-", "options" and "new" refused; a key or folder in any case refused;
#       the raw config route refuses a new agent (or default agent) called "new", in any case
#   W4  fields: purpose, persona, pair ids, host-set fields, the identity, unknown or mistyped fields
#   W5  models: only the form's models (the install's list, a configured provider, the exact id); the model is locked
#       without confirmModelChange, and changing it is free for an Admin and audited with both ids
#   W6  who can use it: "Everyone" needs the permission (list unset and set); "Admins only" fills the list and leaves the
#       others as they were; the same access is no change; the default agent's access is fixed
#   W7  etags: strong If-Match required; a stale one refused; a rename changes the agent's etag, not the config's
#   W8  rename: the title line only; a pending file stays pending under its new name; /admin/status shows it; a file set
#       on the host (outside agents/, through a link, or none) is refused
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
#   P1-P9 talking to other agents, as plan section 7.5 lists them
# Binds the gateway on port base+137 and the stubs on base+138, base+139 and base+145. Failures print "FAIL <id>: ...".
# AG2_CONTINUE=1 records every failing check and goes on (the mutation check reads which ones failed). Synthetic keys only.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-agents-write.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 137))"
cleanup() {
  for pid in ${gateway_pid:-} ${alpha_pid:-} ${beta_pid:-} ${gamma_pid:-} ${slow_chat_pid:-}; do kill "${pid}" >/dev/null 2>&1 || true; done
  rm -rf "${TEMP_RUNTIME}"
}
# The exit status survives the cleanup, so a stop part way is never read as a pass.
trap 'status=$?; cleanup; exit "${status}"' EXIT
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
export DATA CONFIG BODY CODES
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
const response = await fetch(`${process.env.GATEWAY_BASE}${target}`, { method, headers, body });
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

env -i HOME="${HOME}" PATH="${PATH}" MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}" MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}" AG2_SMOKE_TOKEN="agents-smoke-token" AG2_SMOKE_ADMIN="agents-smoke-admin-credential" \
  ./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 60); do curl -sf "${GATEWAY_BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
curl -sf "${GATEWAY_BASE}/health" >/dev/null 2>&1 || fail setup "the gateway did not start"
# A request signature dated within 2 s of the gateway's start is refused as from before a restart (#394).
sleep 3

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

# --- W2: names ---
reset
for name in '""' '"   "' "\"$(printf 'x%.0s' $(seq 1 61))\"" '"two\nlines"' '"in​visible"' '42'; do
  status="$(call POST /admin/agents "{\"name\":${name},\"purpose\":\"x\",\"model\":\"alpha/stub-model\",\"identity\":{\"mode\":\"formation\"}}")"
  expect "${status}" 422 name_invalid W2 "the name ${name}"
  js 'b.field === "name"' || fail W2 "name_invalid is not by the name field"
done
status="$(call POST /admin/agents '{"name":" RESEARCHER ","purpose":"x","model":"alpha/stub-model","identity":{"mode":"formation"}}')"
expect "${status}" 409 name_taken W2 "a name another agent has, in another case"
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
status="$(call POST /admin/agents "{\"name\":\"Fielder\",\"model\":\"alpha/stub-model\",\"purpose\":\"x\"}")"; expect "${status}" 422 identity_invalid W4 "no identity"
status="$(call POST /admin/agents "{${F},\"purpose\":\"x\",\"color\":\"blue\"}")"; expect "${status}" 422 field_invalid W4 "an unknown field"
status="$(call POST /admin/agents "{${F},\"purpose\":\"x\",\"access\":\"all\"}")"; expect "${status}" 422 field_invalid W4 "an access that isn't one"
status="$(patch research_bot '{"talks":"yes"}')"; expect "${status}" 422 field_invalid W4 "talks that isn't true or false"
cmp -s "${CONFIG}" "${TEMP_RUNTIME}/config-before-w4.json" || fail W4 "a refused change was written"
[[ ! -e "${DATA}/agents/fielder" ]] || fail W4 "a refused create made a folder"
status="$(call POST /admin/agents "{\"name\":\"Fielder\",\"model\":\"alpha/stub-model\",\"purpose\":\"x\",\"identity\":{\"mode\":\"starter\",\"text\":\"$(printf 'z%.0s' $(seq 1 4000))\"}}")"; expect "${status}" 201 - W4 "the control: a starter identity of 4,000 characters"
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
js 'b.field === "access"' || fail W6 "advanced is not by the access field"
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
status="$(patch handmade '{"name":"Crafted"}')"; expect "${status}" 422 identity_host_set W8 "renaming an agent with no identity file set"
js '/has no identity file set; set agents\.handmade\.identityPath on the gateway host/.test(b.error)' || fail W8 "the no-identity-file refusal doesn't say so"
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
cp "${DATA}/agents/default/IDENTITY.md" "${TEMP_RUNTIME}/default-before.md"
status="$(remove sharer)"; expect "${status}" 200 - W10 "removing an agent that shares the default agent's file"
cmp -s "${DATA}/agents/default/IDENTITY.md" "${TEMP_RUNTIME}/default-before.md" && [[ -d "${DATA}/agents/default" ]] || fail W10 "removing a sharer touched agents/default/"
status="$(remove linkfolder)"; expect "${status}" 200 - W10 "removing an agent whose folder is a link out"
[[ -L "${DATA}/agents/linkfolder" && -f "${OUTSIDE}/folder/IDENTITY.md" ]] || fail W10 "a linked folder or its target was moved"
js 'b.kept.identity === "left"' || fail W10 "a linked folder is not reported left"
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
status="$(patch research_bot '{}')"; expect "${status}" 422 nothing_to_change W13 "an empty change"
status="$(patch research_bot '{"confirmOneWay":true}')"; expect "${status}" 422 nothing_to_change W13 "a confirm with nothing to change"
# A change that leaves the config invalid is refused whole, with its problems: a hand-edited list naming no agent is
# rewritten by a pair change, and the config's own check refuses it.
edit 'c.agents.research_bot.delegation = { mayAsk: ["handmade", "default", "ghost"] }'
cp "${CONFIG}" "${TEMP_RUNTIME}/config-before-invalid.json"
status="$(patch research_bot '{"pairs":{"off":["handmade"]}}')"; expect "${status}" 422 invalid W13 "a change that leaves a list naming no agent"
cmp -s "${CONFIG}" "${TEMP_RUNTIME}/config-before-invalid.json" || fail W13 "an invalid change was written"
js 'Array.isArray(b.errors) && b.errors.length > 0' || fail W13 "invalid has no errors list"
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

# --- W15b and the tally: every documented code was seen, and every code seen is in the API reference ---
DOC_CODES="config_unreadable not_found method_not_allowed etag_required stale name_invalid name_taken id_taken reserved_id purpose_invalid model_not_allowed model_locked persona_unknown delegate_unknown one_way_confirm pair_needs_switch pair_set_by_install identity_host_set host_only running is_default answers_connectors advanced nothing_to_change invalid identity_invalid field_invalid"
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
echo "PASS: the agents write API (${checks} check groups)"
