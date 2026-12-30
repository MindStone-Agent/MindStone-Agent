#!/usr/bin/env bash
# The Agents page's read routes (#539): GET /admin/agents and GET /admin/agents/options. Stub models only (three
# local stub providers); no Docker, no live model.
#   R1  the three-agent fixture (default; research_bot; a hand-made agent with no identityPath) gives three views that
#       match the config, with nameIsPlaceholder true for the hand-made agent only
#   R2  options: only models the install's list allows whose provider is configured (never an unconfigured
#       provider's), with pages and readsImages; the default for a new agent; personas; the agents; the rules; no model
#       to offer means canCreate false with a reason
#   R3  the default agent's model is read as a turn reads it (the exact key, not the alias), and a turn on it runs
#       there; its persona follows the alias; the agent connectors answer as can't be removed
#   R4  talking to other agents: the switch and each pair, read with the turn's own rule (one-way named with its
#       setting), with delegation off install-wide reported in options and the per-agent view kept
#   R5  "options" is a route, never an agent: only GET answers it; other methods are 405 without the options; no read
#       route names one agent; the config refuses a new agent (or default agent) called "options"
#   R6  Users' agents (ua- ids) are never listed or resolved on the admin routes, an Admin's own included
#   R7  the admin gate: no admin credential is 401, a non-admin role 403
#   R8  each agent's etag is strong, stable, and changes only with that agent (its entry, its title, what it shows)
#   R9  an agent with a turn running can't be removed now (removable.reason "running")
#   R10 who may use each agent, by routing.nonOwnerAgents
#   R11 the identity's state and the placeholder name; an id the Console can't put in a path is read-only
#   R12 a config file that doesn't load is a 503 with code config_unreadable
#   R13 a model whose provider isn't configured shows available:false
#   R14 pagesForTokens: whole pages rounded down; nothing for a size that isn't a positive number
# Binds gateway port base+136; stubs pick free ports. Failures print "FAIL R<n>: ...". Synthetic keys only.
# AG1_CONTINUE=1 records every failing check and goes on (the mutation check reads which ones failed).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-agents-read.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 136))"
cleanup() {
  for pid in ${gateway_pid:-} ${alpha_pid:-} ${beta_pid:-} ${gamma_pid:-} ${slow_chat_pid:-}; do kill "${pid}" >/dev/null 2>&1 || true; done
  rm -rf "${TEMP_RUNTIME}"
}
# The exit status survives the cleanup, and a run that never reached its end exits 1 even when bash reports 0 (bash
# 3.2 can exit 0 from a script it stopped part way), so a stop part way is never read as a pass.
completed=""
trap 'status=$?; cleanup; [[ ${status} -ne 0 || -n "${completed}" ]] || status=1; exit "${status}"' EXIT
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}" PROJECT_ROOT
cd "${PROJECT_ROOT}"
echo "== Agents read API smoke test =="
[[ -n "${SMOKE_SKIP_BUILD:-}" ]] || npm run build:mindstone
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
DATA="${TEMP_RUNTIME}/mindstone"
CONFIG="${DATA}/config.json"
PERMS="${DATA}/admin/permissions.json"
BODY="${TEMP_RUNTIME}/body.json"
export DATA CONFIG BODY
checks=0
failed=""
fail() {
  echo "FAIL $1: $2" >&2
  # A setup failure always stops the run: nothing after it would mean anything.
  if [[ -n "${AG1_CONTINUE:-}" && "$1" != setup ]]; then failed="${failed} $1"; return 0; fi
  [[ -s "${BODY}" ]] && echo "  last body: $(head -c 800 "${BODY}")" >&2
  tail -n 15 "${TEMP_RUNTIME}/gateway.log" >&2 2>/dev/null || true
  exit 1
}
pass() { checks=$((checks + 1)); }

# --- Stub providers: alpha (reads images) and beta answer at once; gamma holds each answer until a file exists. ---
start_stub() {
  STUB_OPENAI_SENTINEL="$2" node "${PROJECT_ROOT}/scripts/stub-openai-server.mjs" >"${TEMP_RUNTIME}/$1.json" &
  echo $!
}
alpha_pid="$(start_stub alpha ALPHA-ANSWERED)"
beta_pid="$(start_stub beta BETA-ANSWERED)"
export RELEASE_FILE="${TEMP_RUNTIME}/release-gamma"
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
    const created = Math.floor(Date.now() / 1000);
    const base = { id: "chatcmpl-slow", object: "chat.completion.chunk", created, model: parsed.model ?? "stub-model" };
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
server.listen(0, "127.0.0.1", () => console.log(JSON.stringify({ port: server.address().port })));
JS
node "${TEMP_RUNTIME}/slow-stub.mjs" >"${TEMP_RUNTIME}/gamma.json" &
gamma_pid=$!
for _ in $(seq 1 50); do [[ -s "${TEMP_RUNTIME}/alpha.json" && -s "${TEMP_RUNTIME}/beta.json" && -s "${TEMP_RUNTIME}/gamma.json" ]] && break; sleep 0.1; done
port() { node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).port)' "$1"; }
export ALPHA_URL="http://127.0.0.1:$(port "${TEMP_RUNTIME}/alpha.json")/v1" BETA_URL="http://127.0.0.1:$(port "${TEMP_RUNTIME}/beta.json")/v1" GAMMA_URL="http://127.0.0.1:$(port "${TEMP_RUNTIME}/gamma.json")/v1"
# Context windows that aren't whole pages (650 tokens each): 65,600 is 100.9 pages, shown as 100.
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
AG1_IDENTITY_KEYS="$(node --input-type=module -e 'import { generateIdentityKeys } from "./scripts/lib/sign-identity.mjs"; console.log(JSON.stringify(generateIdentityKeys()));')"
export AG1_IDENTITY_KEYS GATEWAY_BASE="http://127.0.0.1:${GATEWAY_PORT}"
cat >"${TEMP_RUNTIME}/call.mjs" <<'JS'
// call.mjs METHOD PATH [BODY] [ROLE] [USER]: the status on stdout, the body in $BODY. ROLE "none" sends no identity;
// "noadmin" sends no admin credential. Requests that name a user are signed as the Console signs them.
import { writeFileSync } from "node:fs";
const { signedHeaders } = await import(`${process.env.PROJECT_ROOT}/scripts/lib/sign-identity.mjs`);
const [method, target, bodyArg = "", role = "admin", user = "smoke-admin"] = process.argv.slice(2);
// A GET or HEAD never carries a body (fetch refuses one), whatever the caller passed.
const body = bodyArg === "" || method === "GET" || method === "HEAD" ? undefined : bodyArg;
const headers = { authorization: "Bearer agents-smoke-token", "content-type": "application/json" };
if (role !== "noadmin") headers["x-mindstone-admin-token"] = "agents-smoke-admin-credential";
if (role !== "none") {
  const identity = { "x-mindstone-user-id": user, "x-mindstone-user-role": role === "noadmin" ? "admin" : role };
  const chat = target.split("?")[0] === "/v1/chat/completions" || target.split("?")[0] === "/v1/models";
  const scope = chat ? { scope: "chat", model: body ? JSON.parse(body).model ?? null : null } : { scope: "request", method, target, body: body ?? null };
  Object.assign(headers, signedHeaders({ privateKey: JSON.parse(process.env.AG1_IDENTITY_KEYS).privateKey, headers: identity, ...scope }));
}
const response = await fetch(`${process.env.GATEWAY_BASE}${target}`, { method, headers, body });
writeFileSync(process.env.BODY, await response.text());
console.log(response.status);
JS
call() { node "${TEMP_RUNTIME}/call.mjs" "$@"; }
agents() { [[ "$(call GET /admin/agents)" == 200 ]] || fail "$1" "GET /admin/agents did not answer 200"; }
options() { [[ "$(call GET /admin/agents/options)" == 200 ]] || fail "$1" "GET /admin/agents/options did not answer 200"; }
# js <expr over b, the parsed body>: true or not.
js() { node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); const v=(id)=>b.agents.find((a)=>a.id===id); process.exit(eval(process.argv[2])?0:1)' "${BODY}" "$1"; }
# edit <JS over c, the config>
edit() {
  EDIT="$1" node -e '
const fs = require("fs"); const p = process.env.CONFIG;
const c = JSON.parse(fs.readFileSync(p, "utf8")); eval(process.env.EDIT); fs.writeFileSync(p, JSON.stringify(c, null, 2));'
}
chat() {
  call POST /v1/chat/completions "{\"model\":\"$1\",\"messages\":[{\"role\":\"user\",\"content\":\"which model answers?\"}]}" >/dev/null
  node -e 'let s=require("fs").readFileSync(process.argv[1],"utf8");try{process.stdout.write(JSON.parse(s).choices?.[0]?.message?.content??s)}catch{process.stdout.write(s)}' "${BODY}"
}

mkdir -p "${DATA}/agents/default" "${DATA}/agents/research_bot" "${DATA}/personas/scholar" "${DATA}/admin"
# Keep the IDENTITY.md that scripts/init-runtime.sh really wrote (R11 reads it as a fresh install's) before the fixture replaces it.
cp "${DATA}/agents/default/IDENTITY.md" "${TEMP_RUNTIME}/installer-identity.md"
printf '# Sage\n\nSage answers first and keeps the notes.\n' >"${DATA}/agents/default/IDENTITY.md"
printf '# Researcher\n\nResearcher finds sources.\n' >"${DATA}/agents/research_bot/IDENTITY.md"
printf '# Scholar\n\nA careful scholar.\n' >"${DATA}/personas/scholar/PERSONA.md"
printf '{"name":"Scholar","description":"Reads closely."}\n' >"${DATA}/personas/scholar/metadata.json"
printf '["note-taking","citations"]\n' >"${DATA}/personas/scholar/skills.json"
printf '{"advancedSettings":false}\n' >"${PERMS}"
BASE_EDIT='
c.gateway = { ...(c.gateway ?? {}), auth: { mode: "token", tokenEnv: "AG1_SMOKE_TOKEN" }, admin: { tokenEnv: "AG1_SMOKE_ADMIN" }, http: { chatCompletions: { enabled: true }, responses: { enabled: true } }, consoleIdentity: { publicKeys: [JSON.parse(process.env.AG1_IDENTITY_KEYS).publicKey] } };
c.routing = { mode: "pi-session", defaultAgentId: "default", defaultModel: "beta/stub-model", pi: { agentDir: process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/pi-agent" } };
c.memory = { ...(c.memory ?? {}), autoRecall: false };
delete c.multiUser;
c.agents = {
  default: { id: "default", identityPath: "agents/default/IDENTITY.md", userPath: "agents/default/USER.md", defaultModel: "beta/stub-model", description: "Answers first." },
  research_bot: { id: "research_bot", identityPath: "agents/research_bot/IDENTITY.md", defaultModel: "alpha/stub-model", description: "Finds sources.", persona: "scholar" },
  handmade: { id: "handmade", description: "Made by hand." },
};'
edit "${BASE_EDIT}"

env -i HOME="${HOME}" PATH="${PATH}" MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}" MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}" AG1_SMOKE_TOKEN="agents-smoke-token" AG1_SMOKE_ADMIN="agents-smoke-admin-credential" \
  ./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 60); do curl -sf "${GATEWAY_BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
curl -sf "${GATEWAY_BASE}/health" >/dev/null 2>&1 || fail setup "the gateway did not start"
# A request signature dated within 2 s of the gateway's start is refused as from before a restart (#394).
sleep 3

# --- R1: the done-when fixture ---
agents R1
js 'b.ok === true && Array.isArray(b.agents) && b.agents.map((a) => a.id).join() === "default,research_bot,handmade"' || fail R1 "the agents are not exactly default, research_bot, handmade"
js 'b.agents.every((a) => Object.keys(a).sort().join() === "access,addressable,answersConnectors,askSelf,etag,id,identity,isDefault,kind,model,name,nameIsPlaceholder,owner,pairView,persona,purpose,removable,talks")' || fail R1 "an agent view has other fields than the contract's"
js 'b.agents.every((a) => a.kind === "configured" && a.owner === null && /^"[0-9a-f]{32}"$/.test(a.etag)) && new Set(b.agents.map((a) => a.etag)).size === 3' || fail R1 "kind, owner or the strong etags are wrong"
js 'v("default").name === "Sage" && v("default").nameIsPlaceholder === false && v("default").purpose === "Answers first." && v("default").identity === "formed"' || fail R1 "the default agent's name, purpose or identity is wrong"
js 'v("research_bot").name === "Researcher" && v("research_bot").nameIsPlaceholder === false && v("research_bot").purpose === "Finds sources."' || fail R1 "research_bot's name or purpose is wrong"
js 'v("handmade").name === "MindStone (handmade)" && v("handmade").nameIsPlaceholder === true && v("handmade").purpose === "Made by hand." && v("handmade").identity === "missing"' || fail R1 "the hand-made agent (no identityPath) is not a placeholder name with no identity"
js 'JSON.stringify(v("default").model) === JSON.stringify({ id: "beta/stub-model", provider: "beta", contextWindowTokens: 130000, pages: 200, follows: "own", allowed: true, available: true })' || fail R1 "the default agent's model is wrong: $(node -e 'console.log(JSON.stringify(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).agents?.[0]?.model))' "${BODY}")"
js 'JSON.stringify(v("research_bot").model) === JSON.stringify({ id: "alpha/stub-model", provider: "alpha", contextWindowTokens: 65600, pages: 100, follows: "own", allowed: true, available: true })' || fail R1 "research_bot's model is wrong"
js 'v("handmade").model.id === "beta/stub-model" && v("handmade").model.follows === "install-default"' || fail R1 "the hand-made agent does not follow the install's default model"
js 'v("research_bot").persona && v("research_bot").persona.id === "scholar" && v("research_bot").persona.name === "Scholar" && v("default").persona === null && v("handmade").persona === null' || fail R1 "the personas are wrong"
js 'v("default").access === "always" && v("research_bot").access === "everyone" && v("handmade").access === "everyone"' || fail R1 "who may use each agent is wrong"
js 'v("default").isDefault && v("default").answersConnectors && !v("research_bot").isDefault && !v("handmade").answersConnectors && b.agents.every((a) => a.addressable === true)' || fail R1 "the default or addressable flags are wrong"
js 'JSON.stringify(v("default").removable) === JSON.stringify({ ok: false, reason: "default" }) && v("research_bot").removable.ok === true && v("handmade").removable.ok === true' || fail R1 "removable is wrong"
js 'b.agents.every((a) => a.talks.state === "on" && a.pairView.length === 2 && a.pairView.every((p) => p.state === "on")) && v("research_bot").pairView.find((p) => p.id === "handmade").name === "MindStone (handmade)"' || fail R1 "with no switches set every pair should be on"
pass

# --- R2: options ---
call GET /admin/models >/dev/null; cp "${BODY}" "${TEMP_RUNTIME}/models.json"
options R2
cp "${BODY}" "${TEMP_RUNTIME}/options.json"
node -e '
const fs = require("fs");
const admin = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
const o = JSON.parse(fs.readFileSync(process.argv[2], "utf8"));
const configured = new Set(admin.providers.filter((p) => p.configured).map((p) => p.id));
const problems = [];
// The control: Pi lists models of providers with no key here, so a check that lets them through would show.
if (!admin.models.some((m) => !configured.has(m.provider))) problems.push("control: /admin/models lists no model of an unconfigured provider");
for (const m of o.models) if (!configured.has(m.provider)) problems.push(`a model of an unconfigured provider is offered: ${m.id}`);
const ids = o.models.map((m) => m.id).sort().join();
if (ids !== "alpha/stub-model,beta/stub-model,gamma/stub-model") problems.push(`the models offered are ${ids}`);
const alpha = o.models.find((m) => m.id === "alpha/stub-model");
const beta = o.models.find((m) => m.id === "beta/stub-model");
if (!alpha || alpha.pages !== 100 || alpha.contextWindowTokens !== 65600 || alpha.readsImages !== true || alpha.provider !== "alpha") problems.push("the option for alpha is wrong");
if (!beta || beta.pages !== 200 || beta.readsImages !== false) problems.push("the option for beta is wrong");
if (o.defaultModelForNew !== "beta/stub-model") problems.push("defaultModelForNew is not routing.defaultModel");
const scholar = o.personas.find((p) => p.id === "scholar");
if (!scholar || scholar.name !== "Scholar" || scholar.skills.join() !== "note-taking,citations") problems.push("the scholar persona or its skills are missing");
if (JSON.stringify(o.agents) !== JSON.stringify([{ id: "default", name: "Sage" }, { id: "research_bot", name: "Researcher" }, { id: "handmade", name: "MindStone (handmade)" }])) problems.push("options.agents is wrong");
if (JSON.stringify(o.limits) !== JSON.stringify({ max: null, remaining: null }) || o.canCreate !== true || "reason" in o || "code" in o) problems.push("limits or canCreate is wrong");
if (o.nameRule !== "1 to 60 characters of plain text on one line") problems.push("nameRule is not the User routes text");
if (o.modelNote !== "This agent\u0027s model was chosen when it was created and stays fixed, so its memory window and behavior stay consistent. As an Admin, you can change it with Change model.") problems.push("modelNote is not the Admin text");
if (!/"options"/.test(o.idRule) || !/"new"/.test(o.idRule) || !/"ua-"/.test(o.idRule)) problems.push("idRule does not name the reserved ids");
if (JSON.stringify(o.delegationAvailable) !== JSON.stringify({ ok: true })) problems.push("delegationAvailable is wrong");
const keys = Object.keys(o).sort().join();
if (keys !== "agents,canCreate,defaultModelForNew,delegationAvailable,idRule,limits,modelNote,models,nameRule,ok,personas") problems.push(`options has the fields ${keys}`);
if (problems.length) { console.error(problems.join("; ")); process.exit(1); }' "${TEMP_RUNTIME}/models.json" "${TEMP_RUNTIME}/options.json" 2>"${TEMP_RUNTIME}/r2.txt" || fail R2 "$(cat "${TEMP_RUNTIME}/r2.txt")"
# The install's list narrows the offer, the default for a new agent follows it, and an agent outside it is flagged.
edit 'c.routing.availableModels = ["alpha/stub-model"]'
options R2
js 'b.models.map((m) => m.id).join() === "alpha/stub-model" && b.defaultModelForNew === "alpha/stub-model" && b.canCreate === true' || fail R2 "the install's list does not narrow the offer"
agents R2
js 'v("default").model.allowed === false && v("research_bot").model.allowed === true' || fail R2 "an agent on a model outside the list is not flagged allowed:false"
# Nothing to offer: canCreate is false, with the reason and its code.
edit 'c.routing.availableModels = ["zeta/not-installed"]'
options R2
js 'b.models.length === 0 && b.defaultModelForNew === null && b.canCreate === false && b.code === "no_models" && typeof b.reason === "string" && b.reason.length > 20' || fail R2 "with no model to offer, canCreate is not false with a reason"
edit 'delete c.routing.availableModels'
# An agent with no model of its own and no install default runs on Pi's own choice, which a list can't check.
edit 'delete c.routing.defaultModel'
agents R2
js 'v("handmade").model.id === null && v("handmade").model.provider === null && v("handmade").model.follows === "install-default" && v("handmade").model.allowed === true' || fail R2 "an agent with no model at all is not shown as Pi's own choice, allowed with no list"
edit 'c.routing.availableModels = ["alpha/stub-model"]'
agents R2
js 'v("handmade").model.id === null && v("handmade").model.allowed === false' || fail R2 "an agent with no model at all is shown allowed under a list, which can't check it"
edit "${BASE_EDIT}"
pass

# --- R13: a model whose provider has no key is shown as not available ---
UNCONFIGURED="$(node -e '
const admin = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
const configured = new Set(admin.providers.filter((p) => p.configured).map((p) => p.id));
const m = admin.models.find((m) => !configured.has(m.provider) && /^[^/\s]+\/\S+$/.test(m.id));
process.stdout.write(m ? m.id : "");' "${TEMP_RUNTIME}/models.json")"
[[ -n "${UNCONFIGURED}" ]] || fail R13 "no unconfigured provider's model to test with"
export UNCONFIGURED
edit 'c.agents.handmade.defaultModel = process.env.UNCONFIGURED'
agents R13
js 'v("handmade").model.id === process.env.UNCONFIGURED && v("handmade").model.available === false && v("handmade").model.allowed === true && v("handmade").model.follows === "own" && v("research_bot").model.available === true' || fail R13 "a model whose provider isn't configured is not shown available:false"
edit 'delete c.agents.handmade.defaultModel'
pass

# --- R3: the default agent's model, as a turn reads it (#545's residual), and its alias ---
edit 'c.routing.defaultAgentId = "main"; c.agents.default = { id: "default", identityPath: "agents/default/IDENTITY.md", description: "Answers first." }; c.agents.main = { id: "main", defaultModel: "alpha/stub-model", persona: "scholar" }'
agents R3
js 'v("default").model.id === "beta/stub-model" && v("default").model.follows === "install-default"' || fail R3 "the default agent's model is read through its alias, not as a turn reads it"
js 'v("main").model.id === "alpha/stub-model" && v("main").model.follows === "own"' || fail R3 "the alias agent's own model is wrong"
js 'v("default").persona && v("default").persona.id === "scholar"' || fail R3 "the default agent's persona does not follow the alias, as a turn's does"
js 'v("default").isDefault && v("main").isDefault && v("main").answersConnectors && !v("default").answersConnectors' || fail R3 "the default and connector flags are wrong with an alias"
js 'JSON.stringify(v("main").removable) === JSON.stringify({ ok: false, reason: "connectors" }) && JSON.stringify(v("default").removable) === JSON.stringify({ ok: false, reason: "default" })' || fail R3 "the agent connectors answer as is removable"
js 'b.agents.map((a) => a.id).slice(0, 2).sort().join() === "default,main" && !v("default").pairView.some((p) => p.id === "main")' || fail R3 "the default agents are not first, or default pairs with its own alias"
# What runs: a turn on mindstone/default answers on the install default (beta), one on mindstone/main on alpha.
reply="$(chat mindstone/default)"
[[ "${reply}" == *BETA-ANSWERED* ]] || fail R3 "a turn on the default agent did not run on the model its view shows: ${reply:0:200}"
reply="$(chat mindstone/main)"
[[ "${reply}" == *ALPHA-ANSWERED* ]] || fail R3 "a turn on main did not run on its own model: ${reply:0:200}"
edit "${BASE_EDIT}"
pass

# --- R4: talking to other agents ---
edit 'c.agents.default.delegation = { askSelf: true };
c.agents.research_bot.delegation = { mayAsk: ["default"] };
c.agents.quiet = { id: "quiet", delegation: { askable: false } };
c.agents.writer = { id: "writer", delegation: { askable: false, mayAsk: [] } };'
agents R4
cp "${BODY}" "${TEMP_RUNTIME}/r4.json"
node -e '
const b = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
const v = (id) => b.agents.find((a) => a.id === id);
const pair = (a, o) => v(a).pairView.find((p) => p.id === o);
const want = {
  default: { research_bot: "on", handmade: "on", quiet: "one-way", writer: "off" },
  research_bot: { default: "on", handmade: "one-way", quiet: "one-way", writer: "off" },
  handmade: { default: "on", research_bot: "one-way", quiet: "one-way", writer: "off" },
  quiet: { default: "one-way", research_bot: "one-way", handmade: "one-way", writer: "off" },
  writer: { default: "off", research_bot: "off", handmade: "off", quiet: "off" },
};
const problems = [];
for (const [a, row] of Object.entries(want)) for (const [o, state] of Object.entries(row)) {
  const p = pair(a, o);
  if (!p || p.state !== state) problems.push(`${a} with ${o} is ${p?.state} (want ${state})`);
  if (p && p.state === "one-way" && !p.reason) problems.push(`${a} with ${o} is one-way with no reason`);
  if (p && p.state !== "one-way" && "reason" in p) problems.push(`${a} with ${o} has a reason while ${p.state}`);
}
// The setting responsible is named: research_bot asks only default (its mayAsk); quiet takes no asks (its askable).
if (!/agents\.research_bot\.delegation\.mayAsk/.test(pair("research_bot", "handmade")?.reason ?? "") || !/agents\.research_bot\.delegation\.mayAsk/.test(pair("handmade", "research_bot")?.reason ?? "")) problems.push("the research_bot-handmade reason does not name the mayAsk of research_bot");
if (!/agents\.quiet\.delegation\.askable/.test(pair("default", "quiet")?.reason ?? "") || !/agents\.quiet\.delegation\.askable/.test(pair("quiet", "default")?.reason ?? "")) problems.push("the default-quiet reason does not name the askable of quiet");
const talks = Object.fromEntries(b.agents.map((a) => [a.id, a.talks.state]));
if (JSON.stringify(talks) !== JSON.stringify({ default: "on", research_bot: "on", handmade: "on", quiet: "config", writer: "off" })) problems.push(`the switches read ${JSON.stringify(talks)}`);
if (!/askable/.test(v("quiet").talks.reason ?? "") || "reason" in v("writer").talks) problems.push("the switch reasons are wrong");
if (v("default").askSelf !== true || b.agents.some((a) => a.id !== "default" && a.askSelf !== false)) problems.push("askSelf is wrong");
if (problems.length) { console.error(problems.join("; ")); process.exit(1); }' "${TEMP_RUNTIME}/r4.json" 2>"${TEMP_RUNTIME}/r4.txt" || fail R4 "$(cat "${TEMP_RUNTIME}/r4.txt")"
# The install's list (routing.delegation.agents) limits who may be asked: a pair it cuts reads one-way, naming it.
edit "${BASE_EDIT}"; edit 'c.routing.delegation = { agents: ["research_bot", "handmade"] }'
agents R4
js 'v("default").pairView.find((p) => p.id === "research_bot").state === "one-way" && /routing\.delegation\.agents/.test(v("default").pairView.find((p) => p.id === "research_bot").reason) && v("research_bot").pairView.find((p) => p.id === "handmade").state === "on"' || fail R4 "a pair the install's list cuts is not one-way naming routing.delegation.agents"
# Off install-wide: options says so, and each agent's own view is kept (what a turn would do once it is back on).
edit "${BASE_EDIT}"; edit 'c.routing.delegation = { enabled: false }'
options R4
js 'b.delegationAvailable.ok === false && /routing\.delegation\.enabled/.test(b.delegationAvailable.reason)' || fail R4 "options does not say delegation is off install-wide"
agents R4
js 'b.agents.every((a) => a.pairView.every((p) => p.state === "on"))' || fail R4 "turning delegation off install-wide changed each agent's own view"
edit 'c.routing.delegation = {}; c.routing.mode = "pi"'
options R4
js 'b.delegationAvailable.ok === false && /pi-session/.test(b.delegationAvailable.reason)' || fail R4 "options does not say delegation needs the pi-session route"
edit "${BASE_EDIT}"; edit 'c.routing.pi.noExtensions = true'
options R4
js 'b.delegationAvailable.ok === false && /noExtensions/.test(b.delegationAvailable.reason)' || fail R4 "options does not say routing.pi.noExtensions stops delegation"
edit "${BASE_EDIT}"; edit 'c.agents.handmade.delegation = "yes"'
agents R4
js 'v("handmade").talks.state === "off" && /isn.t an object/.test(v("handmade").talks.reason) && v("handmade").pairView.every((p) => p.state === "off")' || fail R4 "a delegation that isn't an object does not read as off"
edit "${BASE_EDIT}"
pass

# --- R5: "options" is a route word, never an agent ---
for method in PATCH DELETE POST PUT; do
  status="$(call "${method}" /admin/agents/options '{"name":"x"}')"
  [[ "${status}" == 405 ]] || fail R5 "${method} /admin/agents/options answered ${status}, not 405"
  js 'b.ok === false && b.code === "method_not_allowed" && !("models" in b) && !("agents" in b)' || fail R5 "${method} /admin/agents/options answered with something other than the refusal"
done
# POST /admin/agents and PATCH or DELETE /admin/agents/<id> are the write routes (smoke-agents-write-api.sh).
for method in PUT DELETE; do
  [[ "$(call "${method}" /admin/agents '{"name":"x"}')" == 405 ]] || fail R5 "${method} /admin/agents is not 405"
  js 'b.code === "method_not_allowed" && !("agents" in b)' || fail R5 "${method} /admin/agents is not the refusal"
done
for method in GET PUT; do
  [[ "$(call "${method}" /admin/agents/research_bot '{"name":"x"}')" == 404 ]] || fail R5 "${method} /admin/agents/research_bot is not 404 (no read route names one agent)"
done
options R5
js 'Array.isArray(b.models) && b.models.length === 3' || fail R5 "GET /admin/agents/options is not the options"
# The raw config route refuses a new agent called "options", in any case, with or without advanced settings.
cp "${CONFIG}" "${TEMP_RUNTIME}/config-before-r5.json"
[[ "$(call PATCH /admin/config/agents '{"options":{"id":"options"}}')" == 422 ]] || fail R5 "a new agent called options was not refused"
[[ "$(call PATCH /admin/config/agents '{"Options":{"id":"Options"}}')" == 422 ]] && js '/uses as a route/.test(JSON.stringify(b))' || fail R5 "a new agent called Options was not refused as a route word (a capital letter is refused on its own too, #674)"
[[ "$(call PATCH /admin/config/routing '{"defaultAgentId":"options"}')" == 422 ]] || fail R5 "routing.defaultAgentId options was not refused"
[[ "$(call PATCH /admin/config/routing '{"defaultAgentId":"OPTIONS"}')" == 422 ]] && js '/uses as a route/.test(JSON.stringify(b))' || fail R5 "routing.defaultAgentId OPTIONS was not refused as a route word"
[[ "$(call PATCH /admin/config/routing '{"defaultAgentId":"Options"}')" == 422 ]] && js '/uses as a route/.test(JSON.stringify(b))' || fail R5 "routing.defaultAgentId Options was not refused as a route word"
[[ "$(call POST /admin/permissions/advanced '{"enabled":true,"confirm":"enable advanced settings"}')" == 200 ]] || fail R5 "granting advanced settings for the test failed"
[[ "$(call PATCH /admin/config/agents '{"options":{"id":"options"}}')" == 422 ]] || fail R5 "a new agent called options was not refused with advanced settings"
printf '{"advancedSettings":false}\n' >"${PERMS}"
cmp -s "${CONFIG}" "${TEMP_RUNTIME}/config-before-r5.json" || fail R5 "a refused change was written"
# The positive control: the same route takes another new agent.
[[ "$(call PATCH /admin/config/agents '{"optionsbot":{"id":"optionsbot"}}')" == 200 ]] || fail R5 "the control (a new agent optionsbot) was refused"
# One already in the config (hand-made) never blocks another save, is listed read-only, and the route stays the options.
# A default agent id of options already in the config (hand-made) never blocks an unrelated save either.
edit "${BASE_EDIT}"; edit 'c.routing.defaultAgentId = "options"'
[[ "$(call PATCH /admin/config/routing '{"defaultModel":"alpha/stub-model"}')" == 200 ]] || fail R5 "an existing default agent id of options blocks an unrelated save"
edit "${BASE_EDIT}"; edit 'c.agents.options = { id: "options" }'
[[ "$(call PATCH /admin/config/agents '{"handmade":{"description":"Still made by hand."}}')" == 200 ]] || fail R5 "an existing agent called options blocks an unrelated save"
agents R5
js 'v("options") && v("options").addressable === false && v("research_bot").addressable === true' || fail R5 "an existing agent called options is not shown read-only"
options R5
js 'Array.isArray(b.models) && Array.isArray(b.personas)' || fail R5 "GET /admin/agents/options answered something other than the options while an agent is called options"
[[ "$(call PATCH /admin/agents/options '{"description":"x"}')" == 405 ]] || fail R5 "PATCH /admin/agents/options is not 405 while an agent is called options"
edit "${BASE_EDIT}"
pass

# --- R7: the admin gate ---
[[ "$(call GET /admin/agents "" noadmin)" == 401 ]] || fail R7 "GET /admin/agents without the admin credential is not 401"
[[ "$(call GET /admin/agents "" user smoke-user)" == 403 ]] || fail R7 "GET /admin/agents as a non-admin is not 403"
js '!("agents" in b)' || fail R7 "a refused caller got agents"
[[ "$(call GET /admin/agents/options "" user smoke-user)" == 403 ]] || fail R7 "GET /admin/agents/options as a non-admin is not 403"
pass

# --- R8: etags ---
agents R8; cp "${BODY}" "${TEMP_RUNTIME}/e1.json"
agents R8; cp "${BODY}" "${TEMP_RUNTIME}/e2.json"
etags() { node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); console.log(b.agents.map((a)=>a.id+"="+a.etag).join(" "))' "$1"; }
[[ "$(etags "${TEMP_RUNTIME}/e1.json")" == "$(etags "${TEMP_RUNTIME}/e2.json")" ]] || fail R8 "the etags change between two reads"
etag_of() { node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); console.log(b.agents.find((a)=>a.id===process.argv[2]).etag)' "$1" "$2"; }
# A save elsewhere in the config changes no agent's etag.
edit 'c.memory.autoRecall = true; c.routing.visionModel = "alpha/stub-model"'
agents R8; cp "${BODY}" "${TEMP_RUNTIME}/e3.json"
[[ "$(etags "${TEMP_RUNTIME}/e3.json")" == "$(etags "${TEMP_RUNTIME}/e1.json")" ]] || fail R8 "a change outside the agents changed an agent's etag"
# A change to research_bot's entry changes its etag only.
edit 'c.agents.research_bot.description = "Finds better sources."'
agents R8; cp "${BODY}" "${TEMP_RUNTIME}/e4.json"
[[ "$(etag_of "${TEMP_RUNTIME}/e4.json" research_bot)" != "$(etag_of "${TEMP_RUNTIME}/e1.json" research_bot)" ]] || fail R8 "research_bot's etag did not change with its entry"
[[ "$(etag_of "${TEMP_RUNTIME}/e4.json" default)" == "$(etag_of "${TEMP_RUNTIME}/e1.json" default)" && "$(etag_of "${TEMP_RUNTIME}/e4.json" handmade)" == "$(etag_of "${TEMP_RUNTIME}/e1.json" handmade)" ]] || fail R8 "another agent's etag changed with research_bot's entry"
# A rename (IDENTITY.md's title) changes that agent's etag, not the others', and writes no config.
call GET /admin/config >/dev/null; config_etag="$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).etag)' "${BODY}")"
printf '# Scout\n\nScout finds sources.\n' >"${DATA}/agents/research_bot/IDENTITY.md"
agents R8; cp "${BODY}" "${TEMP_RUNTIME}/e5.json"
js 'v("research_bot").name === "Scout"' || fail R8 "the rename is not shown"
[[ "$(etag_of "${TEMP_RUNTIME}/e5.json" research_bot)" != "$(etag_of "${TEMP_RUNTIME}/e4.json" research_bot)" ]] || fail R8 "a rename did not change the agent's etag"
[[ "$(etag_of "${TEMP_RUNTIME}/e5.json" default)" == "$(etag_of "${TEMP_RUNTIME}/e4.json" default)" && "$(etag_of "${TEMP_RUNTIME}/e5.json" handmade)" == "$(etag_of "${TEMP_RUNTIME}/e4.json" handmade)" ]] || fail R8 "renaming research_bot changed another agent's etag"
call GET /admin/config >/dev/null
[[ "$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).etag)' "${BODY}")" == "${config_etag}" ]] || fail R8 "a rename changed the whole-config etag"
# A switch that changes a pair changes both agents' etags (both views changed), and not the third's.
edit 'c.agents.handmade.delegation = { mayAsk: ["default"] }'
agents R8; cp "${BODY}" "${TEMP_RUNTIME}/e6.json"
[[ "$(etag_of "${TEMP_RUNTIME}/e6.json" research_bot)" != "$(etag_of "${TEMP_RUNTIME}/e5.json" research_bot)" && "$(etag_of "${TEMP_RUNTIME}/e6.json" handmade)" != "$(etag_of "${TEMP_RUNTIME}/e5.json" handmade)" ]] || fail R8 "a pair's change did not change both agents' etags"
[[ "$(etag_of "${TEMP_RUNTIME}/e6.json" default)" == "$(etag_of "${TEMP_RUNTIME}/e5.json" default)" ]] || fail R8 "a pair's change changed a third agent's etag"
printf '# Researcher\n\nResearcher finds sources.\n' >"${DATA}/agents/research_bot/IDENTITY.md"
edit "${BASE_EDIT}"
pass

# --- R10: who may use each agent ---
edit 'c.routing.nonOwnerAgents = ["research_bot"]'
agents R10
js 'v("default").access === "always" && v("research_bot").access === "everyone" && v("handmade").access === "admins"' || fail R10 "routing.nonOwnerAgents is not read as the gateway reads it"
edit 'c.routing.nonOwnerAgents = "research_bot"'
agents R10
js 'v("default").access === "always" && v("research_bot").access === "admins" && v("handmade").access === "admins"' || fail R10 "a routing.nonOwnerAgents that isn't a list does not limit Users to default"
edit "${BASE_EDIT}"
agents R10
js 'b.agents.every((a) => a.access === (a.id === "default" ? "always" : "everyone"))' || fail R10 "with routing.nonOwnerAgents unset every agent is not open to everyone"
pass

# --- R11: identity and name ---
printf '# MindStone Agent Identity Pending\n\nThis identity is pending.\n' >"${DATA}/agents/research_bot/IDENTITY.md"
agents R11
js 'v("research_bot").name === "MindStone (research_bot)" && v("research_bot").nameIsPlaceholder === true && v("research_bot").identity === "pending"' || fail R11 "setup's pending identity is not a placeholder name and a pending identity"
printf '# MindStone Agent\n\nSet up by smoke on 2026-12-15T10:00:00Z.\n' >"${DATA}/agents/research_bot/IDENTITY.md"
agents R11
js 'v("research_bot").name === "MindStone (research_bot)" && v("research_bot").nameIsPlaceholder === true && v("research_bot").identity === "pending"' || fail R11 "setup's fresh-install title (MindStone Agent) is not a placeholder name with a pending identity"
# The installer's own template (written by init-runtime.sh above, not copied into this test): a placeholder name.
cp "${TEMP_RUNTIME}/installer-identity.md" "${DATA}/agents/research_bot/IDENTITY.md"
agents R11
js 'v("research_bot").name === "MindStone (research_bot)" && v("research_bot").nameIsPlaceholder === true && v("research_bot").identity === "pending"' || fail R11 "the installer's own IDENTITY.md (Default MindStone Agent) is not a placeholder name with a pending identity"
printf '# Wren\n\nThis identity scaffold was created by `mindstone onboard`. First activation should replace it. Identity pending.\n' >"${DATA}/agents/research_bot/IDENTITY.md"
agents R11
js 'v("research_bot").name === "MindStone (research_bot)" && v("research_bot").nameIsPlaceholder === true && v("research_bot").identity === "pending"' || fail R11 "a pending onboard scaffold under a title that is not setup's is not a placeholder name"
printf '# mindstone agent\n\nPlain text.\n' >"${DATA}/agents/research_bot/IDENTITY.md"
agents R11
js 'v("research_bot").nameIsPlaceholder === true && v("research_bot").identity === "formed"' || fail R11 "setup's title in another case is not a placeholder"
# An empty identity file is still pending.
: >"${DATA}/agents/research_bot/IDENTITY.md"
agents R11
js 'v("research_bot").identity === "pending" && v("research_bot").nameIsPlaceholder === true' || fail R11 "an empty identity file does not read as pending"
# Hidden characters (a right-to-left override, a zero-width space) are taken out of a name, and a name stops at 80 characters.
node -e 'require("fs").writeFileSync(process.argv[1], "# Re\u202Esear\u200Bcher\n\nText.\n")' "${DATA}/agents/research_bot/IDENTITY.md"
agents R11
js 'v("research_bot").name === "Researcher" && v("research_bot").nameIsPlaceholder === false' || fail R11 "hidden characters are not taken out of the name"
node -e 'require("fs").writeFileSync(process.argv[1], "# " + "N".repeat(100) + "\n\nText.\n")' "${DATA}/agents/research_bot/IDENTITY.md"
agents R11
js 'v("research_bot").name === "N".repeat(80)' || fail R11 "a 100-character title is not cut to 80 characters"
# The default agent with no identity file: the stand-in "MindStone", flagged a placeholder, its identity missing.
mv "${DATA}/agents/default/IDENTITY.md" "${TEMP_RUNTIME}/default-identity.md"
agents R11
js 'v("default").name === "MindStone" && v("default").nameIsPlaceholder === true && v("default").identity === "missing"' || fail R11 "the default agent with no identity file is not the placeholder MindStone"
mv "${TEMP_RUNTIME}/default-identity.md" "${DATA}/agents/default/IDENTITY.md"
printf '# Researcher\n\nResearcher finds sources.\n' >"${DATA}/agents/research_bot/IDENTITY.md"
# A hand-made agent's file where formation reads it (no identityPath): formed, but its name still comes only from identityPath.
mkdir -p "${DATA}/agents/handmade"; printf '# Crafted\n\nCrafted by hand.\n' >"${DATA}/agents/handmade/IDENTITY.md"
agents R11
js 'v("handmade").identity === "formed" && v("handmade").nameIsPlaceholder === true' || fail R11 "a hand-made agent's file where formation reads it is not formed (or its name is read from it)"
rm -f "${DATA}/agents/handmade/IDENTITY.md"
# An id that isn't one folder name (here, starting with ".") never has a path built from it: its identity reads as missing
# even with a formed file where that path would point.
mkdir -p "${DATA}/agents/.dotted"; printf '# Dotted\n\nA formed identity.\n' >"${DATA}/agents/.dotted/IDENTITY.md"
edit 'c.agents[".dotted"] = { id: ".dotted" }'
agents R11
js 'v(".dotted") && v(".dotted").identity === "missing"' || fail R11 "an identity path was built from an id that isn't one folder name"
edit "${BASE_EDIT}"
# An id the Console can't put in a path is listed read-only.
edit 'c.agents["two words"] = { id: "two words" }'
agents R11
js 'v("two words") && v("two words").addressable === false && v("two words").name === "MindStone (two words)"' || fail R11 "an agent whose id can't be a path is not read-only"
edit "${BASE_EDIT}"
pass

# --- R9: a running turn ---
edit 'c.agents.slowbot = { id: "slowbot", defaultModel: "gamma/stub-model" }'
agents R9
js 'v("slowbot").removable.ok === true' || fail R9 "the control: slowbot is not removable before its turn"
rm -f "${RELEASE_FILE}"
BODY="${TEMP_RUNTIME}/slow-chat.json" node "${TEMP_RUNTIME}/call.mjs" POST /v1/chat/completions '{"model":"mindstone/slowbot","messages":[{"role":"user","content":"take your time"}]}' >/dev/null 2>&1 &
slow_chat_pid=$!
seen=""
for _ in $(seq 1 60); do
  call GET /admin/agents >/dev/null
  if js 'JSON.stringify(v("slowbot").removable) === JSON.stringify({ ok: false, reason: "running" })'; then seen=1; break; fi
  sleep 0.25
done
[[ -n "${seen}" ]] || fail R9 "slowbot's running turn did not make it not removable"
js 'v("research_bot").removable.ok === true' || fail R9 "another agent's turn made research_bot not removable"
: >"${RELEASE_FILE}"
wait "${slow_chat_pid}" 2>/dev/null || true
slow_chat_pid=""
done_seen=""
for _ in $(seq 1 40); do
  call GET /admin/agents >/dev/null
  if js 'v("slowbot").removable.ok === true'; then done_seen=1; break; fi
  sleep 0.25
done
[[ -n "${done_seen}" ]] || fail R9 "slowbot stays not removable after its turn ended"
edit "${BASE_EDIT}"
pass

# --- R12: a config file that doesn't load ---
cp "${CONFIG}" "${TEMP_RUNTIME}/config-good.json"
printf '{ not json' >"${CONFIG}"
status="$(call GET /admin/agents)"
[[ "${status}" == 503 ]] && js 'b.ok === false && b.code === "config_unreadable"' || fail R12 "GET /admin/agents with a config that doesn't load is ${status}, not 503 config_unreadable"
status="$(call GET /admin/agents/options)"
[[ "${status}" == 503 ]] && js 'b.code === "config_unreadable"' || fail R12 "GET /admin/agents/options with a config that doesn't load is ${status}, not 503"
cp "${TEMP_RUNTIME}/config-good.json" "${CONFIG}"
agents R12
pass

# --- R6: Users' agents never appear on the admin routes (Users' agents on, signed identity enforced) ---
edit 'c.multiUser = { enabled: true }; c.agents["ua-legacy1"] = { id: "ua-legacy1", description: "LEGACY-MARK" }; c.agents["UA-Upper2"] = { id: "UA-Upper2", description: "UPPER-MARK" }; c.agents["Ua-Mixed3"] = { id: "Ua-Mixed3", description: "MIXED-MARK" }'
mkdir -p "${DATA}/agents/ua-adm1abc" "${DATA}/agents/ua-usr2abc"
printf '# AdminOwnMark\n' >"${DATA}/agents/ua-adm1abc/IDENTITY.md"
printf '# UserTwoMark\n' >"${DATA}/agents/ua-usr2abc/IDENTITY.md"
node -e '
const rec = (id, ownerKey, name) => ({ id, ownerKey, name, description: name, model: "beta/stub-model", rankedRecall: true, createdAt: "2026-12-15T00:00:00Z", updatedAt: "2026-12-15T00:00:00Z" });
require("fs").writeFileSync(process.env.DATA + "/agents/index.json", JSON.stringify({ version: 2, agents: [rec("ua-adm1abc", "console:smoke-admin", "AdminOwnMark"), rec("ua-usr2abc", "console:user-two", "UserTwoMark")] }));'
# The control: the index is live, and the gateway gives the Admin their own agent on /v1/models.
[[ "$(call GET /v1/models)" == 200 ]] || fail R6 "the control: /v1/models did not answer"
js 'JSON.stringify(b).includes("mindstone/ua-adm1abc")' || fail R6 "the control: the Admin's own User agent is not live (/v1/models does not list it)"
agents R6
cp "${BODY}" "${TEMP_RUNTIME}/r6-agents.json"
js 'b.agents.length === 3 && b.agents.every((a) => !/^ua-/i.test(a.id) && a.pairView.every((p) => !/^ua-/i.test(p.id)))' || fail R6 "a ua- id is listed on /admin/agents"
for mark in ua-adm1abc ua-usr2abc AdminOwnMark UserTwoMark ua-legacy1 LEGACY-MARK UA-Upper2 UPPER-MARK Ua-Mixed3 MIXED-MARK; do
  grep -qi -- "${mark}" "${TEMP_RUNTIME}/r6-agents.json" && fail R6 "/admin/agents mentions ${mark}"
done
options R6
cp "${BODY}" "${TEMP_RUNTIME}/r6-options.json"
for mark in ua-adm1abc ua-usr2abc AdminOwnMark UserTwoMark ua-legacy1 UA-Upper2 Ua-Mixed3; do
  grep -qi -- "${mark}" "${TEMP_RUNTIME}/r6-options.json" && fail R6 "/admin/agents/options mentions ${mark}"
done
for id in ua-adm1abc ua-usr2abc ua-legacy1; do
  status="$(call GET "/admin/agents/${id}")"
  [[ "${status}" == 404 ]] || fail R6 "GET /admin/agents/${id} answered ${status}, not 404"
  js 'b.ok === false && Object.keys(b).sort().join() === "code,error,ok" && b.code === "endpoint_not_found"' || fail R6 "GET /admin/agents/${id} is not the plain unknown-endpoint refusal"
  # The write routes (#674) don't resolve a User agent either: the same not_found as an id that isn't there.
  for method in PATCH DELETE; do
    status="$(call "${method}" "/admin/agents/${id}" '{"name":"x"}')"
    [[ "${status}" == 404 ]] || fail R6 "${method} /admin/agents/${id} answered ${status}, not 404"
    js 'b.ok === false && b.code === "not_found" && Object.keys(b).sort().join() === "code,error,ok"' || fail R6 "${method} /admin/agents/${id} is not the not_found refusal"
    grep -qi -- "${id}" "${BODY}" && fail R6 "${method} /admin/agents/${id} names the id in its refusal"
  done
done
edit "${BASE_EDIT}"
pass

# --- R14: the pages helper's edges (core) ---
node --input-type=module -e '
import { pagesForTokens } from "./packages/mindstone-core/dist/index.js";
const cases = [[0, undefined], [-1, undefined], [undefined, undefined], [NaN, undefined], [Infinity, undefined], ["650", undefined], [649, 0], [650, 1], [1299, 1], [1300, 2], [65600, 100]];
const wrong = cases.filter(([tokens, want]) => pagesForTokens(tokens) !== want).map(([tokens, want]) => `${String(tokens)} gave ${pagesForTokens(tokens)}, not ${want}`);
if (wrong.length) { console.error(wrong.join("; ")); process.exit(1); }' 2>"${TEMP_RUNTIME}/r14.txt" || fail R14 "$(cat "${TEMP_RUNTIME}/r14.txt")"
pass

if [[ -n "${failed}" ]]; then echo "Failed checks:${failed}" >&2; exit 1; fi
echo "passed: ${checks} check groups"
completed=1
echo "PASS: the agents read API matches the config (${checks} check groups)"
