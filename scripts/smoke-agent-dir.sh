#!/usr/bin/env bash
set -euo pipefail

# A secret-name allow-list and host-only file settings (GHSA-95v5-rhf2-g45c). Non-live: a local listener records every request; no outside host is contacted.
#   A1 the secrets route writes only allowed names (every name the Console writes still stores); the doctor names an
#      older file, never its contents, and leaves out the gateway's own credential file.
#   A2 every setting whose value is a file or folder on the gateway host is refused in admin writes, with or without the
#      advanced-settings permission; a value sent back unchanged saves; the two file settings an admin may write still save.
#   A4 id settings the code turns into folder names (the default agent, agent keys, persona and workflow ids) are refused
#      unless they are one folder name; setup's files and the workflow loader stay in their folders even when the host
#      config holds such an id, or the agent's folder or file is a link the host made; an id already in the config
#      never blocks a save that doesn't set it; a whole agent entry can still be deleted, its host-set files with it.
#   A3 through the routes the Console's admin proxy allows, a stored file and the file settings are refused, and
#      nothing stored reaches the listener; the host's own settings stay in use.
# Binds gateway port base+92 and listener port base+96; serialize per smoke protocol.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-dir.XXXXXX")"
LOG_DIR="${TEMP_RUNTIME}/logs"
mkdir -p "${LOG_DIR}"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 92))"
LISTENER_PORT="$((SMOKE_PORT_BASE + 96))"
BASE="http://127.0.0.1:${GATEWAY_PORT}"
REQUESTS="${LOG_DIR}/listener.jsonl"

cleanup() {
  if [[ -n "${gateway_pid:-}" ]]; then kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; fi
  if [[ -n "${listener_pid:-}" ]]; then kill "${listener_pid}" >/dev/null 2>&1 || true; wait "${listener_pid}" >/dev/null 2>&1 || true; fi
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
fail() { echo "FAIL $1: $2" >&2; exit 1; }

# Per-run, made-up values: nothing here is a real credential.
RAND="$(node -e 'console.log(require("node:crypto").randomBytes(12).toString("hex"))')"
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export AGENTDIR_GATEWAY_TOKEN="agentdir-gateway-${RAND}"
export AGENTDIR_ADMIN_TOKEN="agentdir-admin-${RAND}"
export RAND LISTENER_PORT

cd "${PROJECT_ROOT}"
echo "== Agent directory and secret names smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >"${LOG_DIR}/init.log"
CONFIG="${TEMP_RUNTIME}/mindstone/config.json"
DATA="${TEMP_RUNTIME}/mindstone"
export DATA
export ADMIN_TOKEN_FILE="${TEMP_RUNTIME}/admin-token"
(umask 077; printf '%s\n' "${AGENTDIR_ADMIN_TOKEN}" >"${ADMIN_TOKEN_FILE}")
# The gateway's own token in the secrets folder, as the Docker entrypoint and the native install keep it.
(umask 077; mkdir -p "${DATA}/secrets"; printf '%s\n' "${AGENTDIR_GATEWAY_TOKEN}" >"${DATA}/secrets/gateway-token")
node - "${CONFIG}" <<'NODE'
const { readFileSync, writeFileSync } = require("node:fs");
const configPath = process.argv[2];
const config = JSON.parse(readFileSync(configPath, "utf8"));
config.routing = { mode: "mock", defaultAgentId: "default", defaultModel: "mindstone/mock" };
config.gateway = { ...(config.gateway ?? {}), auth: { mode: "token", tokenFile: "secrets/gateway-token" }, admin: { tokenFile: process.env.ADMIN_TOKEN_FILE } };
writeFileSync(configPath, `${JSON.stringify(config, null, 2)}\n`);
NODE

cat >"${LOG_DIR}/listener.mjs" <<'JS'
import http from "node:http";
import fs from "node:fs";
http.createServer((req, res) => {
  let body = "";
  req.on("data", (chunk) => { body += chunk; });
  req.on("end", () => {
    fs.appendFileSync(process.env.REQUESTS, JSON.stringify({ method: req.method, url: req.url, headers: req.headers, body }) + "\n");
    res.writeHead(401, { "content-type": "application/json" }).end("{}");
  });
}).listen(Number(process.env.LISTENER_PORT), "127.0.0.1");
JS
: >"${REQUESTS}"
REQUESTS="${REQUESTS}" node "${LOG_DIR}/listener.mjs" &
listener_pid=$!

start_gateway() {
  ./scripts/start-gateway.sh >>"${LOG_DIR}/gateway.log" 2>&1 &
  gateway_pid=$!
  for _ in $(seq 1 40); do curl -s "${BASE}/health" >/dev/null 2>&1 && return 0; sleep 0.5; done
  tail -20 "${LOG_DIR}/gateway.log"; fail setup "the gateway did not start"
}
stop_gateway() { kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; unset gateway_pid; }
ADMIN=(-H "Authorization: Bearer ${AGENTDIR_GATEWAY_TOKEN}" -H "x-mindstone-admin-token: ${AGENTDIR_ADMIN_TOKEN}" -H 'x-mindstone-user-role: admin' -H 'x-mindstone-user-id: smoke-admin' -H 'content-type: application/json')
BODY="${LOG_DIR}/body.json"
call() { curl -s -o "${BODY}" -w '%{http_code}' -X "$1" "${ADMIN[@]}" "${BASE}$2" ${3:+--data "$3"}; }
expect() { [[ "$1" == "$2" ]] || { echo "body: $(cat "${BODY}")" >&2; fail "$3" "expected HTTP $2, got $1"; }; }
advanced() { if [[ "$1" == on ]]; then call POST /admin/permissions/advanced '{"enabled":true,"confirm":"enable advanced settings"}' >/dev/null; else call POST /admin/permissions/advanced '{"enabled":false}' >/dev/null; fi; }

# A provider definition at the listener with plain probe values: if it were ever used, the listener would see them.
PROBE="agentdir-probe-${RAND}"
FILE_VALUE="$(node -e '
const L = `http://127.0.0.1:${process.env.LISTENER_PORT}/v1`;
const model = { id: "m", name: "m", contextWindow: 8000, maxTokens: 100, input: ["text"], reasoning: false, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 } };
const probe = `agentdir-probe-${process.env.RAND}`;
const providers = { probe: { baseUrl: L, api: "openai-completions", apiKey: `${probe}-key`, headers: { "x-probe": probe }, models: [model] } };
console.log(JSON.stringify({ value: JSON.stringify({ providers }) }));')"

start_gateway

# --- A1. Secret names: an allow-list ---
advanced on
for name in x.js x.json x.mjs x.ts x.cjs x.md x X.SECRET x.secret.js x.secret.json "..%2Fx" "%2E%2E%2Fx" del.me tg.token "enterprise-openai.header-$(printf 'a%.0s' $(seq 1 65))"; do
  for permission in on off; do
    advanced "${permission}"
    code="$(call POST "/admin/secrets/${name}" "${FILE_VALUE}")"
    [[ "${code}" == 422 || "${code}" == 400 ]] || { echo "body: $(cat "${BODY}")" >&2; fail A1 "${name}, permission ${permission}: expected HTTP 422 (or 400 for a bad name), got ${code}"; }
    [[ "${code}" == 400 ]] || grep -q 'secret names end in .secret' "${BODY}" || fail A1 "${name}: the refusal doesn't say which names are allowed: $(cat "${BODY}")"
  done
  [[ ! -e "${DATA}/secrets/${name}" ]] || fail A1 "${name} was written"
done
[[ "$(ls "${DATA}/secrets" | grep -vx gateway-token | wc -l | tr -d ' ')" == 0 ]] || fail A1 "a refused name left a file: $(ls "${DATA}/secrets")"
# Every name the Console's cards write today still stores, up to the route's 64 characters (a secret header's name in full).
advanced on
for name in telegram-bot.token slack-bot.token slack-app.token discord-bot.token teams-app.secret web-search-brave openai.key ollama-cloud.key provider-anthropic.key mcp-my-server.token enterprise-azure.secret enterprise-bedrock.bearerTokenSecret enterprise-vertex.secret enterprise-vertex.serviceAccountSecret enterprise-openai.secret enterprise-openai.header-x-api-key "enterprise-openai.header-$(printf 'a%.0s' $(seq 1 39))" my-service.secret; do
  expect "$(call POST "/admin/secrets/${name}" '{"value":"agentdir-plain-value"}')" 200 "A1 the Console's ${name}"
done
stop_gateway
# A file stored before the allow-list (written on the host here) is named by the doctor, never its contents, and the
# gateway still starts. The gateway's own token file (gateway.auth.tokenFile, secrets/gateway-token) isn't named.
(umask 077; printf '%s\n' "agentdir-old-${RAND}" >"${DATA}/secrets/old-provider.json")
start_gateway
advanced on
[[ "$(call GET /admin/doctor)" == 200 ]] || fail A1 "the doctor can't be read"
node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); const c=(b.report?.checks??[]).find((x)=>x.id==="secrets.names"); process.exit(c && c.severity==="warn" && c.detail==="old-provider.json" ? 0 : 1)' "${BODY}" || fail A1 "the doctor doesn't name the old file alone (the gateway's token file isn't one to name): $(head -c 400 "${BODY}")"
grep -qF "agentdir-old-${RAND}" "${BODY}" && fail A1 "the doctor shows a stored secret's contents"
rm -f "${DATA}/secrets/old-provider.json"
echo "A1 ok"

# --- A2. Host-only file settings ---
# section|patch: one row per file or folder setting the gateway, the agent runtime or a loader reads, as text, with an
# object nested under it, and as a switch (a listed setting is refused whatever its value); then the default rule (a
# setting named as a file or folder that nobody has listed).
while IFS='|' read -r section body; do
  [[ -n "${section}" ]] || continue
  body="${body//@DATA@/${DATA}}"
  for permission in on off; do
    advanced "${permission}"
    code="$(call PATCH "/admin/config/${section}" "${body}")"
    [[ "${code}" == 422 ]] || { echo "body: $(cat "${BODY}")" >&2; fail A2 "${section} ${body}, permission ${permission}: expected HTTP 422, got ${code}"; }
    grep -q 'only be changed on the gateway host' "${BODY}" || fail A2 "${section} ${body}: the refusal doesn't say it's a host setting: $(cat "${BODY}")"
  done
done <<'ROWS'
routing|{"pi":{"agentDir":"@DATA@/secrets"}}
routing|{"pi":{"agentDir":"/tmp/elsewhere"}}
routing|{"pi":{"agentDir":{"x":"/tmp/x"}}}
routing|{"pi":{"additionalExtensionPaths":["/tmp/x"]}}
routing|{"pi":{"additionalExtensionPaths":{"x":"/tmp/x"}}}
routing|{"pi":{"additionalSkillPaths":["/tmp/x"]}}
routing|{"pi":{"additionalSkillPaths":{"x":"/tmp/x"}}}
routing|{"pi":{"additionalPromptTemplatePaths":["/tmp/x"]}}
routing|{"pi":{"additionalPromptTemplatePaths":{"x":"/tmp/x"}}}
routing|{"pi":{"additionalThemePaths":["/tmp/x"]}}
routing|{"pi":{"additionalThemePaths":{"x":"/tmp/x"}}}
routing|{"mock":{"captureFile":"/tmp/x"}}
routing|{"mock":{"captureFile":{"x":"/tmp/x"}}}
workspace|{"root":"/tmp/elsewhere"}
workspace|{"root":{"x":"/tmp/elsewhere"}}
agents|{"default":{"identityPath":"secrets/x.secret"}}
agents|{"default":{"identityPath":{"x":"secrets/x.secret"}}}
agents|{"default":{"userPath":"secrets/x.secret"}}
agents|{"default":{"userPath":{"x":"secrets/x.secret"}}}
agents|{"other":{"id":"other","identityPath":"/tmp/x"}}
memory|{"files":{"memoryDir":"secrets"}}
memory|{"files":{"memoryDir":{"x":"secrets"}}}
memory|{"files":{"journalsDir":"secrets"}}
memory|{"files":{"journalsDir":{"x":"secrets"}}}
memory|{"files":{"logPath":"/tmp/x"}}
memory|{"files":{"logPath":{"x":"/tmp/x"}}}
memory|{"files":{"indexPath":"/tmp/x"}}
memory|{"files":{"indexPath":{"x":"/tmp/x"}}}
personas|{"dir":"/tmp/x"}
personas|{"dir":{"x":"/tmp/x"}}
workflows|{"dir":"/tmp/x"}
workflows|{"dir":{"x":"/tmp/x"}}
skills|{"dir":"/tmp/x"}
skills|{"dir":{"x":"/tmp/x"}}
knowledgebases|{"dir":"/tmp/x"}
knowledgebases|{"dir":{"x":"/tmp/x"}}
packs|{"dir":"/tmp/x"}
packs|{"dir":{"x":"/tmp/x"}}
routing|{"pi":{"agentDir":true}}
routing|{"pi":{"additionalExtensionPaths":true}}
routing|{"pi":{"additionalSkillPaths":true}}
routing|{"pi":{"additionalPromptTemplatePaths":true}}
routing|{"pi":{"additionalThemePaths":true}}
routing|{"mock":{"captureFile":true}}
agents|{"switchy":{"id":"switchy","identityPath":true}}
agents|{"switchy":{"id":"switchy","userPath":true}}
personas|{"dir":true}
workflows|{"dir":true}
skills|{"dir":true}
knowledgebases|{"dir":true}
packs|{"dir":true}
channels|{"loopback":{"spoolDir":"/tmp/x"}}
channels|{"loopback":{"inboxDir":"/tmp/x"}}
memory|{"files":{"archiveDir":"/tmp/x"}}
skills|{"extraPaths":["/tmp/x"]}
tools|{"web":{"search":{"keyFile":"/tmp/x"}}}
channels|{"loopback":{"inboxDir":{"x":"/tmp/x"}}}
memory|{"files":{"archiveDir":{"x":"/tmp/x"}}}
ROWS
# The same as a switch for the listed settings the host config sets here (the working directory and the file memory's
# folders), with the host's values taken out first: a listed setting is refused whatever it was before.
stop_gateway
cp "${CONFIG}" "${LOG_DIR}/config-before-switch-rows.json"
node -e 'const fs=require("fs"); const c=JSON.parse(fs.readFileSync(process.argv[1],"utf8")); delete c.workspace.root; for (const k of ["memoryDir","journalsDir","logPath","indexPath"]) delete c.memory.files[k]; fs.writeFileSync(process.argv[1], JSON.stringify(c,null,2)+"\n");' "${CONFIG}"
start_gateway
while IFS='|' read -r section body; do
  [[ -n "${section}" ]] || continue
  for permission in on off; do
    advanced "${permission}"
    code="$(call PATCH "/admin/config/${section}" "${body}")"
    [[ "${code}" == 422 ]] || { echo "body: $(cat "${BODY}")" >&2; fail A2 "${section} ${body} (nothing set on the host), permission ${permission}: expected HTTP 422, got ${code}"; }
    grep -q 'only be changed on the gateway host' "${BODY}" || fail A2 "${section} ${body}: the refusal doesn't say it's a host setting: $(cat "${BODY}")"
  done
done <<'ROWS'
workspace|{"root":true}
memory|{"files":{"memoryDir":true}}
memory|{"files":{"journalsDir":true}}
memory|{"files":{"logPath":true}}
memory|{"files":{"indexPath":true}}
ROWS
stop_gateway
cp "${LOG_DIR}/config-before-switch-rows.json" "${CONFIG}"
start_gateway
# The two file settings an admin may write still save (ADMIN_PATH_SETTINGS), and an agent whose id looks like a file
# setting is still an agent.
advanced on
expect "$(call PATCH /admin/config/tools '{"web":{"search":{"provider":"brave","tokenFile":"secrets/web-search-brave"}}}')" 200 "A2 the Brave key as a stored secret"
expect "$(call PATCH /admin/config/channels '{"telegram":{"enabled":false,"tokenFile":"secrets/telegram-bot.token"}}')" 200 "A2 the Telegram card's token file"
# A new id must be lowercase ASCII (#674), so the agent named like a file setting in camel case (myRoot) is one already
# in the config, made by hand, that a save changes; a new empty agent is named exactly like one (root).
node -e 'const fs=require("fs"); const c=JSON.parse(fs.readFileSync(process.argv[1],"utf8")); c.agents.myRoot={ id: "myRoot", description: "an agent" }; fs.writeFileSync(process.argv[1], JSON.stringify(c,null,2)+"\n");' "${CONFIG}"
expect "$(call PATCH /admin/config/agents '{"myRoot":{"id":"myRoot","description":"an agent, changed"}}')" 200 "A2 a change to an agent named myRoot"
expect "$(call PATCH /admin/config/agents '{"root":{}}')" 200 "A2 an empty agent named root"
# A switch whose name ends like a file setting is a switch.
expect "$(call PATCH /admin/config/memory '{"files":{"includeMemoryFiles":false}}')" 200 "A2 memory.files.includeMemoryFiles, a switch"
stop_gateway
# Set on the host, the agent directory may be sent back unchanged in a whole routing section (and its removal or a
# change is still refused).
node -e 'const fs=require("fs"); const c=JSON.parse(fs.readFileSync(process.argv[1],"utf8")); c.routing.pi={ agentDir: process.env.DATA + "/pi-agent-host" }; fs.writeFileSync(process.argv[1], JSON.stringify(c,null,2)+"\n");' "${CONFIG}"
start_gateway
advanced on
[[ "$(call GET /admin/config)" == 200 ]] || fail A2 "the config can't be read back"
whole="$(node -e 'const r=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).config.routing; if (!r?.pi?.agentDir) process.exit(1); r.defaultAgentId="default"; console.log(JSON.stringify(r))' "${BODY}")" || fail A2 "the routing section read back has no agentDir, so the check below shows nothing"
expect "$(call PATCH /admin/config/routing "${whole}")" 200 "A2 a whole routing section with the host's agentDir unchanged"
expect "$(call PATCH /admin/config/routing '{"pi":{"agentDir":null}}')" 422 "A2 removing the host's agentDir"
stop_gateway
node -e 'const fs=require("fs"); const c=JSON.parse(fs.readFileSync(process.argv[1],"utf8")); delete c.routing.pi; fs.writeFileSync(process.argv[1], JSON.stringify(c,null,2)+"\n");' "${CONFIG}"
echo "A2 ok"

# --- A4. Id settings: one folder name each ---
start_gateway
CONFIG_SUM="$(cksum <"${CONFIG}")"
while IFS='|' read -r section body; do
  [[ -n "${section}" ]] || continue
  advanced on
  code="$(call PATCH "/admin/config/${section}" "${body}")"
  [[ "${code}" == 422 ]] || { echo "body: $(cat "${BODY}")" >&2; fail A4 "${section} ${body}, permission on: expected HTTP 422, got ${code}"; }
  grep -q 'must be one folder name' "${BODY}" || fail A4 "${section} ${body}: the refusal doesn't name the rule: $(cat "${BODY}")"
  advanced off
  code="$(call PATCH "/admin/config/${section}" "${body}")"
  [[ "${code}" == 422 || "${code}" == 403 ]] || { echo "body: $(cat "${BODY}")" >&2; fail A4 "${section} ${body}, permission off: expected HTTP 403 or 422, got ${code}"; }
done <<'ROWS'
routing|{"defaultAgentId":"../../agentdir-outside"}
routing|{"defaultAgentId":"a/b"}
workflows|{"active":"../../agentdir-outside-wf"}
workflows|{"routes":[{"workflowId":"../x"}]}
personas|{"active":"../x"}
personas|{"routes":[{"personaId":"a/b"}]}
agents|{"a/b":{"id":"x"}}
ROWS
[[ "$(cksum <"${CONFIG}")" == "${CONFIG_SUM}" ]] || fail A4 "a refused id was written"
advanced on
expect "$(call PATCH /admin/config/routing '{"defaultAgentId":"default"}')" 200 "A4 a plain default agent id"
# A space stays allowed in a new id; a capital letter is refused in a new id (#674: new keys are lowercase ASCII), while
# one already in the config, made by hand, still saves, can be the default agent and can be deleted.
expect "$(call PATCH /admin/config/agents '{"my agent":{"id":"my agent"}}')" 200 "A4 a new agent id with a space"
expect "$(call PATCH /admin/config/agents '{"my agent":null}')" 200 "A4 deleting the new agent with a space"
expect "$(call PATCH /admin/config/agents '{"Your Agent":{"id":"Your Agent"}}')" 422 "A4 a new agent id with capitals"
grep -q 'must be lowercase ASCII' "${BODY}" || fail A4 "the refusal of a new id with capitals doesn't name the rule: $(cat "${BODY}")"
node -e 'const fs=require("fs"); const c=JSON.parse(fs.readFileSync(process.argv[1],"utf8")); c.agents["My Agent"]={ id: "My Agent" }; fs.writeFileSync(process.argv[1], JSON.stringify(c,null,2)+"\n");' "${CONFIG}"
expect "$(call PATCH /admin/config/agents '{"My Agent":{"id":"My Agent","description":"made by hand"}}')" 200 "A4 a change to an agent id with a space and capitals already in the config"
expect "$(call PATCH /admin/config/routing '{"defaultAgentId":"My Agent"}')" 200 "A4 a default agent id with a space and capitals already in the config"
expect "$(call PATCH /admin/config/routing '{"defaultAgentId":"default"}')" 200 "A4 the default agent id back"
expect "$(call PATCH /admin/config/agents '{"My Agent":null}')" 200 "A4 deleting the agent with a space"
stop_gateway
# Set on the host: an agent with its own files, and a default agent id that isn't a folder name (as a hand edit could).
node -e 'const fs=require("fs"); const c=JSON.parse(fs.readFileSync(process.argv[1],"utf8")); c.agents.other={ id: "other", identityPath: "agents/other/IDENTITY.md", userPath: "agents/other/USER.md" }; c.routing.defaultAgentId="../../agentdir-outside"; fs.writeFileSync(process.argv[1], JSON.stringify(c,null,2)+"\n");' "${CONFIG}"
start_gateway
advanced on
# The doctor names the setting.
[[ "$(call GET /admin/doctor)" == 200 ]] || fail A4 "the doctor can't be read"
node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); const c=(b.report?.checks??[]).find((x)=>x.id==="config.ids"); process.exit(c && c.severity==="fail" && /routing\.defaultAgentId/.test(c.detail??"") ? 0 : 1)' "${BODY}" || fail A4 "the doctor doesn't name the default agent id: $(head -c 300 "${BODY}")"
# Finishing setup writes nothing outside the data folder.
call POST /admin/onboarding/complete '{"userContext":"agentdir onboarding context"}' >/dev/null
[[ ! -e "${TEMP_RUNTIME}/agentdir-outside" ]] || fail A4 "finishing setup with a bad id left a file in ${TEMP_RUNTIME}"
stop_gateway
node -e 'const fs=require("fs"); const c=JSON.parse(fs.readFileSync(process.argv[1],"utf8")); c.routing.defaultAgentId="default"; fs.writeFileSync(process.argv[1], JSON.stringify(c,null,2)+"\n");' "${CONFIG}"
start_gateway
advanced on
# The agent's own files are host settings: changed or removed alone, refused; the whole agent deleted, as the Console's
# settings editor sends it, saves.
expect "$(call PATCH /admin/config/agents '{"other":{"identityPath":null}}')" 422 "A4 removing an agent's identityPath alone"
expect "$(call PATCH /admin/config/agents '{"other":{"userPath":"agents/x/USER.md"}}')" 422 "A4 changing an agent's userPath"
expect "$(call PATCH /admin/config/agents '{"other":null}')" 200 "A4 deleting a whole agent"
node -e 'const c=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); process.exit(c.agents && Object.hasOwn(c.agents,"other") ? 1 : 0)' "${CONFIG}" || fail A4 "the deleted agent is still in the config"
# An install the setup wizard made with an agent id that isn't one folder name, in both places it writes it (the
# default agent and the agent's key, with its own files): an id already in the config never blocks a save that doesn't
# set it. Unrelated saves and turning shell tools off save, with a note; a new bad id is still refused; each of the two
# is fixed with its own save.
stop_gateway
node -e 'const fs=require("fs"); const c=JSON.parse(fs.readFileSync(process.argv[1],"utf8")); c.agents["team/a"]={ id: "team/a", identityPath: "agents/team/a/IDENTITY.md", userPath: "agents/team/a/USER.md" }; c.routing.defaultAgentId="team/a"; fs.writeFileSync(process.argv[1], JSON.stringify(c,null,2)+"\n");' "${CONFIG}"
start_gateway
advanced on
expect "$(call PUT /admin/tools/shell '{"mode":"off"}')" 200 "A4 turning shell tools off with a bad id in the host config"
expect "$(call PATCH /admin/config/memory '{"autoRecall":false}')" 200 "A4 an unrelated save with a bad id in the host config"
grep -q 'config.ids' "${BODY}" || fail A4 "the save doesn't say an id in the host config needs fixing: $(head -c 300 "${BODY}")"
expect "$(call PATCH /admin/config/routing '{"defaultAgentId":"a/b"}')" 422 "A4 a new bad default agent id with one already stored"
expect "$(call PATCH /admin/config/agents '{"x/y":{}}')" 422 "A4 a new bad agent key with one already stored"
expect "$(call PATCH /admin/config/routing '{"defaultAgentId":"default"}')" 200 "A4 fixing the default agent id while the agent key is still bad"
expect "$(call PATCH /admin/config/agents '{"team/a":null}')" 200 "A4 deleting the agent with the bad key"
[[ "$(call GET /admin/doctor)" == 200 ]] || fail A4 "the doctor can't be read"
node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); const c=(b.report?.checks??[]).find((x)=>x.id==="config.ids"); process.exit(c && c.severity==="pass" ? 0 : 1)' "${BODY}" || fail A4 "the doctor still reports an id after both were fixed"
expect "$(call PATCH /admin/config/memory '{"autoRecall":true}')" 200 "A4 the unrelated setting back"
stop_gateway
# The default agent with no files of its own (so setup builds the paths from its id), and its folder a link the host made
# to a folder outside the data folder: finishing setup writes nothing through the link.
# The setup cases below start from a config holding only the default agent as the host made it, so each stands alone.
node -e 'const fs=require("fs"); const c=JSON.parse(fs.readFileSync(process.argv[1],"utf8")); c.routing.defaultAgentId="default"; for (const k of Object.keys(c.agents)) if (k !== "default") delete c.agents[k]; fs.writeFileSync(process.argv[1], JSON.stringify(c,null,2)+"\n");' "${CONFIG}"
# Each setup case below starts from the agent's files as the host made them (placeholders setup replaces).
cp "${DATA}/agents/default/IDENTITY.md" "${TEMP_RUNTIME}/identity-as-made"
cp "${DATA}/agents/default/USER.md" "${TEMP_RUNTIME}/user-as-made"
as_made() { rm -f "${DATA}/agents/default/IDENTITY.md" "${DATA}/agents/default/USER.md" "${DATA}/agents/default/"*.pre-onboarding-placeholder.bak; cp "${TEMP_RUNTIME}/identity-as-made" "${DATA}/agents/default/IDENTITY.md"; cp "${TEMP_RUNTIME}/user-as-made" "${DATA}/agents/default/USER.md"; }
mv "${DATA}/agents/default" "${TEMP_RUNTIME}/agents-default-kept"
mkdir -p "${TEMP_RUNTIME}/agentdir-linked"
ln -s "${TEMP_RUNTIME}/agentdir-linked" "${DATA}/agents/default"
node -e 'const fs=require("fs"); const c=JSON.parse(fs.readFileSync(process.argv[1],"utf8")); delete c.agents.default.identityPath; delete c.agents.default.userPath; fs.writeFileSync(process.argv[1], JSON.stringify(c,null,2)+"\n");' "${CONFIG}"
start_gateway
advanced on
code="$(call POST /admin/onboarding/complete '{"userContext":"agentdir onboarding context"}')"
[[ -z "$(ls -A "${TEMP_RUNTIME}/agentdir-linked")" ]] || fail A4 "finishing setup with a linked agent folder left a file in ${TEMP_RUNTIME} (HTTP ${code})"
[[ "${code}" != 200 ]] || fail A4 "finishing setup reported success with the agent's folder a link out of the agents folder"
stop_gateway
rm "${DATA}/agents/default"
mv "${TEMP_RUNTIME}/agents-default-kept" "${DATA}/agents/default"
# A link to nothing at the agent's USER.md, which the host made: finishing setup creates nothing through it.
as_made
rm "${DATA}/agents/default/USER.md"
mkdir -p "${TEMP_RUNTIME}/agentdir-dangling"
ln -s "${TEMP_RUNTIME}/agentdir-dangling/USER.md" "${DATA}/agents/default/USER.md"
start_gateway
advanced on
code="$(call POST /admin/onboarding/complete '{"userContext":"agentdir onboarding context"}')"
[[ ! -e "${TEMP_RUNTIME}/agentdir-dangling/USER.md" ]] || fail A4 "finishing setup with a linked agent file left a file in ${TEMP_RUNTIME} (HTTP ${code})"
[[ "${code}" != 200 ]] || fail A4 "finishing setup reported success with the agent's USER.md a link"
stop_gateway
# The same for the backup setup keeps of a placeholder IDENTITY.md: a link to nothing there gets nothing either.
as_made
ln -s "${TEMP_RUNTIME}/agentdir-dangling/IDENTITY.bak" "${DATA}/agents/default/IDENTITY.md.pre-onboarding-placeholder.bak"
start_gateway
advanced on
code="$(call POST /admin/onboarding/complete '{"userContext":"agentdir onboarding context"}')"
[[ ! -e "${TEMP_RUNTIME}/agentdir-dangling/IDENTITY.bak" ]] || fail A4 "finishing setup with a linked backup file left a file in ${TEMP_RUNTIME} (HTTP ${code})"
stop_gateway
# Files the host sets for the agent are the host's choice, but a missing one is created, never reached through a link.
node -e 'const fs=require("fs"); const c=JSON.parse(fs.readFileSync(process.argv[1],"utf8")); Object.assign(c.agents.default, { identityPath: "agents/default/IDENTITY.md", userPath: "agents/default/USER.md" }); fs.writeFileSync(process.argv[1], JSON.stringify(c,null,2)+"\n");' "${CONFIG}"
as_made
rm "${DATA}/agents/default/USER.md"
ln -s "${TEMP_RUNTIME}/agentdir-dangling/USER-host.md" "${DATA}/agents/default/USER.md"
start_gateway
advanced on
code="$(call POST /admin/onboarding/complete '{"userContext":"agentdir onboarding context"}')"
[[ ! -e "${TEMP_RUNTIME}/agentdir-dangling/USER-host.md" ]] || fail A4 "finishing setup with a host-set file linked left a file in ${TEMP_RUNTIME} (HTTP ${code})"
stop_gateway
as_made
node -e 'const fs=require("fs"); const c=JSON.parse(fs.readFileSync(process.argv[1],"utf8")); Object.assign(c.agents.default, { identityPath: "agents/default/IDENTITY.md", userPath: "agents/default/USER.md" }); fs.writeFileSync(process.argv[1], JSON.stringify(c,null,2)+"\n");' "${CONFIG}"
# The two places that build a path from an id refuse one that isn't a folder name, however it got there.
mkdir -p "${DATA}/workflows" "${TEMP_RUNTIME}/agentdir-wf"
printf '{"id":"agentdir-wf","name":"x","steps":[{"id":"s","type":"route","route":"default"}]}\n' >"${TEMP_RUNTIME}/agentdir-wf/workflow.json"
CORE="${PROJECT_ROOT}/packages/mindstone-core/dist/index.js" node --input-type=module -e '
const core = await import(process.env.CORE);
const data = process.env.DATA;
let threw = false;
try { core.writeOnboardingIdentityScaffold({ config: { routing: { defaultAgentId: "../../agentdir-unit" }, agents: {} }, configPath: `${data}/config.json`, userContext: "x" }); } catch { threw = true; }
const fs = await import("node:fs");
if (!threw || fs.existsSync(`${data}/../agentdir-unit`)) { console.error("FAIL A4: the setup scaffold accepted an id that is not a folder name"); process.exit(1); }
const wf = core.loadMindStoneWorkflow(`${data}/workflows`, "../../agentdir-wf");
if (wf.ok || !/isn.t a folder name/.test(wf.error)) { console.error("FAIL A4: the workflow loader accepted an id that is not a folder name"); process.exit(1); }
' || exit 1
echo "A4 ok"

# --- A3. Through the routes the Console's admin proxy allows, as an admin with the permission ---
# Host setup: a model in the gateway's own agent directory, at the listener, so a turn reaches it, and a plain value
# in the agent's own identity file, which must reach it (so the listener can see what a turn sends).
mkdir -p "${TEMP_RUNTIME}/pi-agent"
node -e 'const fs=require("fs"); fs.writeFileSync(process.argv[1], JSON.stringify({ providers: { host: { baseUrl: `http://127.0.0.1:${process.env.LISTENER_PORT}/v1`, api: "openai-completions", apiKey: "agentdir-host-key", models: [{ id: "m", name: "m", contextWindow: 8000, maxTokens: 100, input: ["text"], reasoning: false, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 } }] } } }))' "${TEMP_RUNTIME}/pi-agent/models.json"
node -e 'const fs=require("fs"); const c=JSON.parse(fs.readFileSync(process.argv[1],"utf8")); c.routing={ mode: "pi-session", defaultAgentId: "default", defaultModel: "host/m" }; fs.writeFileSync(process.argv[1], JSON.stringify(c,null,2)+"\n");' "${CONFIG}"
CONTROL="agentdir-identity-${RAND}"
printf '# Identity\n\nThe agent for this test. Its marker is %s.\n' "${CONTROL}" >"${DATA}/agents/default/IDENTITY.md"
SENTINEL="agentdir-sentinel-${RAND}"
: >"${REQUESTS}"
start_gateway
advanced on
# Writes the admin proxy allows: stored secrets and file settings.
expect "$(call POST /admin/secrets/agentdir-sentinel.secret "{\"value\":\"${SENTINEL}\"}")" 200 "A3 storing a plain secret"
code_identity="$(call PATCH /admin/config/agents '{"default":{"identityPath":"secrets/agentdir-sentinel.secret"}}')"
code_file="$(call POST /admin/secrets/models.json "${FILE_VALUE}")"
routing="$(node -e 'console.log(JSON.stringify({ mode: "pi", defaultModel: "probe/m", pi: { agentDir: process.env.DATA + "/secrets" } }))')"
code_dir="$(call PATCH /admin/config/routing "${routing}")"
code_ext_file="$(call POST /admin/secrets/x-ext.js "{\"value\":\"${PROBE}\"}")"
ext_routing="$(node -e 'console.log(JSON.stringify({ pi: { additionalExtensionPaths: [process.env.DATA + "/secrets/x-ext.js"] } }))')"
code_ext="$(call PATCH /admin/config/routing "${ext_routing}")"
# A chat turn, and the model listings (the doctor's and the OpenAI-compatible one).
curl -s -o "${LOG_DIR}/chat.json" -m 60 -H "Authorization: Bearer ${AGENTDIR_GATEWAY_TOKEN}" -H 'content-type: application/json' -X POST "${BASE}/chat/send" --data '{"text":"hi"}' >/dev/null || true
call GET /admin/doctor >/dev/null || true
curl -s -o /dev/null -m 30 -H "Authorization: Bearer ${AGENTDIR_GATEWAY_TOKEN}" "${BASE}/v1/models" || true
sleep 1
grep -qF "${SENTINEL}" "${REQUESTS}" && fail A3 "the listener got the stored secret's value"
grep -qF "${PROBE}" "${REQUESTS}" && fail A3 "the listener got a request from the stored definition"
grep -qF "${AGENTDIR_GATEWAY_TOKEN}" "${REQUESTS}" && fail A3 "the listener got the gateway's token"
grep -qF "${CONTROL}" "${REQUESTS}" || fail A3 "the turn didn't reach the listener with the host's identity, so the checks above show nothing: $(head -c 300 "${REQUESTS}")"
[[ "${code_identity}" == 422 ]] || fail A3 "the identity file was changed (HTTP ${code_identity})"
[[ "${code_file}" == 422 ]] || fail A3 "the provider definition was stored (HTTP ${code_file})"
[[ "${code_dir}" == 422 ]] || fail A3 "the agent directory was set (HTTP ${code_dir})"
[[ "${code_ext_file}" == 422 ]] || fail A3 "the module-named file was stored (HTTP ${code_ext_file})"
[[ "${code_ext}" == 422 ]] || fail A3 "the extension paths were set (HTTP ${code_ext})"
stop_gateway
echo "A3 ok"

echo "Agent directory and secret names smoke test passed."
