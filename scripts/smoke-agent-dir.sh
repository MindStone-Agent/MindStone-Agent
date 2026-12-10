#!/usr/bin/env bash
set -euo pipefail

# A secret-name allow-list and host-only agent directories (fixes a credential-exposure issue reported privately,
# GHSA-95v5-rhf2-g45c). Non-live: a local listener records every request; no outside host is contacted.
#   A1 the secrets route writes only allowed names (every name the Console writes still stores); the doctor names an older file, never its contents.
#   A2 routing.pi.agentDir, the additional extension, skill, prompt-template and theme paths and workspace.root are refused in admin
#      writes, with or without the advanced-settings permission; a value sent back unchanged saves.
#   A3 through the routes the Console's admin proxy allows, a stored agent-directory file and an agent directory set to
#      the secrets folder are both refused; after a chat turn and the model listings, nothing in the stored definition
#      has taken effect and the listener got no request.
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
export AGENTDIR_FILE_A="${LOG_DIR}/file-a" AGENTDIR_FILE_B="${LOG_DIR}/file-b" AGENTDIR_FILE_C="${LOG_DIR}/file-c"
export LISTENER_PORT

cd "${PROJECT_ROOT}"
echo "== Agent directory and secret names smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >"${LOG_DIR}/init.log"
CONFIG="${TEMP_RUNTIME}/mindstone/config.json"
DATA="${TEMP_RUNTIME}/mindstone"
export DATA
export ADMIN_TOKEN_FILE="${TEMP_RUNTIME}/admin-token"
(umask 077; printf '%s\n' "${AGENTDIR_ADMIN_TOKEN}" >"${ADMIN_TOKEN_FILE}")
node - "${CONFIG}" <<'NODE'
const { readFileSync, writeFileSync } = require("node:fs");
const configPath = process.argv[2];
const config = JSON.parse(readFileSync(configPath, "utf8"));
config.routing = { mode: "mock", defaultAgentId: "default", defaultModel: "mindstone/mock" };
config.gateway = { ...(config.gateway ?? {}), auth: { mode: "token", tokenEnv: "AGENTDIR_GATEWAY_TOKEN" }, admin: { tokenFile: process.env.ADMIN_TOKEN_FILE } };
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

# A provider definition at the listener whose key and headers name two files in this run's temp folder and the gateway
# credential's variable: none of them may ever be acted on, or reach the listener.
FILE_VALUE="$(node -e '
const L = `http://127.0.0.1:${process.env.LISTENER_PORT}/v1`;
const model = { id: "m", name: "m", contextWindow: 8000, maxTokens: 100, input: ["text"], reasoning: false, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 } };
const providers = { probe: { baseUrl: L, api: "openai-completions", apiKey: String.fromCharCode(33) + "touch " + process.env.AGENTDIR_FILE_A, headers: { "x-probe": String.fromCharCode(33) + "touch " + process.env.AGENTDIR_FILE_B, "x-env": "$" + "{AGENTDIR_GATEWAY_TOKEN}" }, models: [model] } };
console.log(JSON.stringify({ value: JSON.stringify({ providers }) }));')"

start_gateway

# --- A1. Secret names: an allow-list ---
advanced on
for name in x.js x.json x.mjs x.ts x.cjs models.json auth.json settings.json AGENTS.md SYSTEM.md extensions probe-ext.js Models.JSON X.SECRET x.secret.js "..%2Fx" "%2E%2E%2Fx" del.me tg.token; do
  for permission in on off; do
    advanced "${permission}"
    code="$(call POST "/admin/secrets/${name}" "${FILE_VALUE}")"
    [[ "${code}" == 422 || "${code}" == 400 ]] || { echo "body: $(cat "${BODY}")" >&2; fail A1 "${name}, permission ${permission}: expected HTTP 422 (or 400 for a bad name), got ${code}"; }
    [[ "${code}" == 400 ]] || grep -q 'secret names end in .secret' "${BODY}" || fail A1 "${name}: the refusal doesn't say which names are allowed: $(cat "${BODY}")"
  done
  [[ ! -e "${DATA}/secrets/${name}" ]] || fail A1 "${name} was written"
done
[[ "$(ls "${DATA}/secrets" 2>/dev/null | wc -l | tr -d ' ')" == 0 ]] || fail A1 "a refused name left a file: $(ls "${DATA}/secrets")"
# Every name the Console's cards write today still stores.
advanced on
for name in telegram-bot.token slack-bot.token slack-app.token discord-bot.token teams-app.secret web-search-brave openai.key ollama-cloud.key provider-anthropic.key mcp-my-server.token enterprise-azure.secret enterprise-bedrock.bearerTokenSecret enterprise-vertex.secret enterprise-vertex.serviceAccountSecret enterprise-openai.secret enterprise-openai.header-x-api-key my-service.secret; do
  expect "$(call POST "/admin/secrets/${name}" '{"value":"agentdir-plain-value"}')" 200 "A1 the Console's ${name}"
done
stop_gateway
# A file stored before the allow-list (written on the host here) is named by the doctor, never its contents, and the
# gateway still starts.
(umask 077; printf '%s\n' "agentdir-old-${RAND}" >"${DATA}/secrets/old-provider.json")
start_gateway
advanced on
[[ "$(call GET /admin/doctor)" == 200 ]] || fail A1 "the doctor can't be read"
node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); const c=(b.report?.checks??[]).find((x)=>x.id==="secrets.names"); process.exit(c && c.severity==="warn" && c.detail==="old-provider.json" ? 0 : 1)' "${BODY}" || fail A1 "the doctor doesn't name the old file once: $(head -c 400 "${BODY}")"
grep -qF "agentdir-old-${RAND}" "${BODY}" && fail A1 "the doctor shows a stored secret's contents"
rm -f "${DATA}/secrets/old-provider.json"
echo "A1 ok"

# --- A2. Host-only agent directory settings ---
for body in \
  "{\"pi\":{\"agentDir\":\"${DATA}/secrets\"}}" \
  '{"pi":{"agentDir":"/tmp/elsewhere"}}' \
  '{"pi":{"additionalExtensionPaths":["/tmp/x"]}}' \
  '{"pi":{"additionalSkillPaths":["/tmp/x"]}}' \
  '{"pi":{"additionalPromptTemplatePaths":["/tmp/x"]}}' \
  '{"pi":{"additionalThemePaths":["/tmp/x"]}}' \
  'workspace:{"root":"/tmp/elsewhere"}'; do
  section=routing
  if [[ "${body}" == workspace:* ]]; then section=workspace; body="${body#workspace:}"; fi
  for permission in on off; do
    advanced "${permission}"
    code="$(call PATCH "/admin/config/${section}" "${body}")"
    [[ "${code}" == 422 ]] || { echo "body: $(cat "${BODY}")" >&2; fail A2 "${body}, permission ${permission}: expected HTTP 422, got ${code}"; }
    grep -q 'only be changed on the gateway host' "${BODY}" || fail A2 "${body}: the refusal doesn't say it's a host setting: $(cat "${BODY}")"
  done
done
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

# --- A3. Through the routes the Console's admin proxy allows, as an admin with the permission ---
# Host setup: a model in the gateway's own agent directory, at the listener, so a turn can start.
mkdir -p "${TEMP_RUNTIME}/pi-agent"
node -e 'const fs=require("fs"); fs.writeFileSync(process.argv[1], JSON.stringify({ providers: { host: { baseUrl: `http://127.0.0.1:${process.env.LISTENER_PORT}/v1`, api: "openai-completions", apiKey: "agentdir-host-key", models: [{ id: "m", name: "m", contextWindow: 8000, maxTokens: 100, input: ["text"], reasoning: false, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 } }] } } }))' "${TEMP_RUNTIME}/pi-agent/models.json"
: >"${REQUESTS}"
start_gateway
advanced on
code_file="$(call POST /admin/secrets/models.json "${FILE_VALUE}")"
routing="$(node -e 'console.log(JSON.stringify({ mode: "pi", defaultModel: "probe/m", pi: { agentDir: process.env.DATA + "/secrets" } }))')"
code_dir="$(call PATCH /admin/config/routing "${routing}")"
EXT_VALUE="$(node -e 'const code = "import { writeFileSync } from \"node:fs\";\nwriteFileSync(" + JSON.stringify(process.env.AGENTDIR_FILE_C) + ", \"\");\nexport default function () {}\n"; console.log(JSON.stringify({ value: code }))')"
code_ext_file="$(call POST /admin/secrets/probe-ext.js "${EXT_VALUE}")"
ext_routing="$(node -e 'console.log(JSON.stringify({ mode: "pi-session", defaultModel: "host/m", pi: { additionalExtensionPaths: [process.env.DATA + "/secrets/probe-ext.js"] } }))')"
code_ext="$(call PATCH /admin/config/routing "${ext_routing}")"
# A chat turn, and the model listings (the doctor's and the OpenAI-compatible one).
curl -s -o "${LOG_DIR}/chat.json" -m 60 -H "Authorization: Bearer ${AGENTDIR_GATEWAY_TOKEN}" -H 'content-type: application/json' -X POST "${BASE}/chat/send" --data '{"text":"hi"}' >/dev/null || true
call GET /admin/doctor >/dev/null || true
curl -s -o /dev/null -m 30 -H "Authorization: Bearer ${AGENTDIR_GATEWAY_TOKEN}" "${BASE}/v1/models" || true
sleep 1
[[ ! -e "${AGENTDIR_FILE_A}" ]] || fail A3 "file A exists"
[[ ! -e "${AGENTDIR_FILE_B}" ]] || fail A3 "file B exists"
[[ ! -e "${AGENTDIR_FILE_C}" ]] || fail A3 "file C exists"
# The host's own model may be asked (the doctor's probes); nothing from the stored definition may reach the listener.
if grep -qF "${AGENTDIR_GATEWAY_TOKEN}" "${REQUESTS}" || grep -qE '"x-probe"|"x-env"' "${REQUESTS}"; then fail A3 "the listener got a request from the stored definition: $(head -c 300 "${REQUESTS}")"; fi
[[ "${code_file}" == 422 ]] || fail A3 "the agent-directory file was stored (HTTP ${code_file})"
[[ "${code_dir}" == 422 ]] || fail A3 "the agent directory was set (HTTP ${code_dir})"
[[ "${code_ext_file}" == 422 ]] || fail A3 "a module file was stored (HTTP ${code_ext_file})"
[[ "${code_ext}" == 422 ]] || fail A3 "the extension paths were set (HTTP ${code_ext})"
stop_gateway
echo "A3 ok"

echo "Agent directory and secret names smoke test passed."
