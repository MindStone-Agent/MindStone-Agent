#!/usr/bin/env bash
set -euo pipefail

# Files sent in a Teams 1:1 chat reach the agent (#785, slice a: documents). Non-live: a real gateway, a stub Teams
# service that also stands in for SharePoint's download (scripts/stub-teams-server.mjs, named as the files origin with
# MINDSTONE_TEAMS_STUB_FILES_ORIGIN, honored only with MINDSTONE_TEAMS_ALLOW_STUB=1) and a local model stub.
#   FU  units: the SharePoint host rule on the parsed hostname (lookalikes, userinfo, a port, punycode, http), the stub
#       origin honored only with the stub flag, a token's scope, tenant and host (never across a redirect to another
#       host, never without one for a URL that isn't pre-authorized), the name cleaning, and the golden row: the
#       "Attached document(s):" block byte-equal to the Console's (scripts/fixtures/teams-files-console-golden.json)
#   F1  a text file in a 1:1 message reaches the turn in the Console's shape; a file-only message too
#   F2  addresses refused without a request: not SharePoint, http, no tempauth; F2r a redirect to 127.0.0.1, 10.x,
#       169.254.169.254 and 168.63.129.16; F2s a redirect to http; F2t a sixth redirect (five are followed)
#   F3  over the size cap, by its length and with no length; F4 an unsupported type (by extension, by response type);
#       F5 more than 5 files; F6 not UTF-8; F7 a download that fails
#   F2 to F7: the fixed line (naming the file), nothing stored, no model call
#   M   two good files and a bad one: refused, naming the bad one, no model call, nothing stored
#   N   names in the refusal: markdown, HTML, a link, a line break and 300 characters, neutralized
#   F9  a file in a group chat: never fetched
#   FS  (#837) a client-secret install never asks for a file token: no download carries Authorization, every token
#       request is for the Bot Framework scope, and an address with no tempauth is refused with no token request
#   FL  the downloadUrl's and a redirect's query (a marker) appear nowhere: logs, audit, stored files, replies
#   F8  (approval) each refusal is the exact constant alone, audited by id; other text under those ids refused
#   C   (classification) a file's text is classified as the message is
# Binds gateway port base+166 and stub port base+167; the model stub takes a free port.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=lib/port-listeners.sh
source "${SCRIPT_DIR}/lib/port-listeners.sh"
port_listeners_require
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-teams-files.XXXXXX")"
LOG_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-teams-files-logs.XXXXXX")"
UNIT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-teams-files-unit.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 166))"
TEAMS_STUB_PORT="$((SMOKE_PORT_BASE + 167))"
export BASE="http://127.0.0.1:${GATEWAY_PORT}"
export TEAMS_STUB_URL="http://127.0.0.1:${TEAMS_STUB_PORT}"

cleanup() {
  for pid in ${gateway_pid:-} ${stub_pid:-} ${model_pid:-}; do kill "${pid}" >/dev/null 2>&1 || true; wait "${pid}" >/dev/null 2>&1 || true; done
  rm -rf "${TEMP_RUNTIME}" "${LOG_DIR}" "${UNIT_DIR}"
}
trap cleanup EXIT
fail() { echo "FAIL $1: $2" >&2; exit 1; }

require_port_free "${GATEWAY_PORT}"
require_port_free "${TEAMS_STUB_PORT}"

# Per-run, made-up values: nothing here is a real credential.
RAND="$(node -e 'console.log(require("node:crypto").randomBytes(12).toString("hex"))')"
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export TF_GATEWAY_TOKEN="teams-files-gateway-${RAND}"
export TF_ADMIN_TOKEN="teams-files-admin-${RAND}"
export STUB_TEAMS_PORT="${TEAMS_STUB_PORT}"
export MINDSTONE_TEAMS_ALLOW_STUB=1
export TEAMS_SMOKE_APP_ID="11111111-2222-3333-4444-555555555555"
export TEAMS_SMOKE_APP_PASSWORD="teams-files-secret-${RAND}"
export TEAMS_SMOKE_TENANT_ID="aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
export STUB_TEAMS_APP_ID="${TEAMS_SMOKE_APP_ID}"
export STUB_TEAMS_APP_PASSWORD="${TEAMS_SMOKE_APP_PASSWORD}"
export MINDSTONE_TEAMS_STUB_FILES_ORIGIN="${TEAMS_STUB_URL}"
export LOG_DIR UNIT_DIR PROJECT_ROOT

cd "${PROJECT_ROOT}"
echo "== Teams files smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >"${LOG_DIR}/init.log"
export DATA="${TEMP_RUNTIME}/mindstone"
export CONFIG="${DATA}/config.json"

node scripts/smoke-teams-files.mjs units || fail FU "see above"

export STUB_LEARNING_RECORD="${LOG_DIR}/model-stub.jsonl" STUB_LEARNING_RECORD_PROMPT=1
: >"${STUB_LEARNING_RECORD}"
node scripts/stub-memory-learning.mjs >"${UNIT_DIR}/model-stub.json" 2>"${LOG_DIR}/model-stub.log" &
model_pid=$!
for _ in $(seq 1 50); do [[ -s "${UNIT_DIR}/model-stub.json" ]] && break; sleep 0.1; done
MODEL_STUB_PORT="$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).port)' "${UNIT_DIR}/model-stub.json")" || fail setup "the model stub did not start"
export MODEL_STUB_PORT
node --input-type=module -e '
import { upsertIsolatedProvider } from "./packages/mindstone-core/dist/index.js";
const r = upsertIsolatedProvider(process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/pi-agent", "stub", { name: "Ollama stub", baseUrl: "http://127.0.0.1:" + process.env.MODEL_STUB_PORT + "/v1", api: "openai-completions", apiKey: "stub-key", models: [{ id: "chat" }] }, { replace: true });
if (!r.wrote) { console.error("could not register the stub provider: " + r.error); process.exit(1); }' || fail setup "the stub provider was not registered"

write_config() {
  TF_SEND_POLICY="${1:-}" TF_CLASSIFICATION="${2:-off}" python3 - <<'PY'
import json, os
p = os.environ["CONFIG"]
root = os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]
stub = os.environ["TEAMS_STUB_URL"]
c = json.load(open(p))
c["routing"] = {"mode": "pi-session", "defaultAgentId": "default", "defaultModel": "stub/chat",
  "pi": {"agentDir": root + "/pi-agent", "noSkills": True, "noContextFiles": True}}
c["agents"] = {**c.get("agents", {}), "default": {**c.get("agents", {}).get("default", {}), "id": "default", "defaultModel": "stub/chat"}}
c["onboarding"] = {**c.get("onboarding", {}), "identity": {"mode": "defer"}}
c["memory"] = {**c.get("memory", {}), "vectorStore": "sqlite-vec", "autoRecall": False}
c["memory"].pop("embeddingProvider", None)
c.setdefault("gateway", {})["auth"] = {"mode": "token", "tokenEnv": "TF_GATEWAY_TOKEN"}
c["gateway"]["admin"] = {"tokenEnv": "TF_ADMIN_TOKEN"}
c["session"] = {"mode": "per_surface"}
c["channels"] = {"teams": {
  "enabled": True, "appIdEnv": "TEAMS_SMOKE_APP_ID", "tokenEnv": "TEAMS_SMOKE_APP_PASSWORD", "tenantIdEnv": "TEAMS_SMOKE_TENANT_ID",
  "tokenUrl": stub + "/tenant/oauth2/v2.0/token", "openIdMetadataUrl": stub + "/v1/.well-known/openidconfiguration",
  "allowedServiceUrls": [stub + "/teams/"],
  "allowedSenders": ["0a0a0a0a-0000-4000-8000-00000000000a"],
  "queueDrainMs": 250}}
if os.environ["TF_CLASSIFICATION"] == "on":
    c["classification"] = {"enabled": True}
else:
    c.pop("classification", None)
if os.environ["TF_SEND_POLICY"]:
    c["channels"]["teams"]["sendPolicy"] = os.environ["TF_SEND_POLICY"]
json.dump(c, open(p, "w"), indent=2)
PY
}

node scripts/stub-teams-server.mjs >"${LOG_DIR}/teams-stub.log" 2>&1 &
stub_pid=$!
for _ in $(seq 1 50); do curl -s "${TEAMS_STUB_URL}/_test/stats" >/dev/null 2>&1 && break; sleep 0.1; done
curl -s "${TEAMS_STUB_URL}/_test/stats" >/dev/null || fail setup "the Teams stub did not start"

start_gateway() {
  ./scripts/start-gateway.sh >>"${LOG_DIR}/gateway.log" 2>&1 &
  gateway_pid=$!
  for _ in $(seq 1 60); do curl -s "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
  curl -s "${BASE}/health" >/dev/null || fail "$1" "the gateway did not start"
  for _ in $(seq 1 60); do grep -q '"state": "running"' "${DATA}/connectors/teams/status.json" 2>/dev/null && return 0; sleep 0.25; done
  fail "$1" "the Teams connector did not start: $(cat "${DATA}/connectors/teams/status.json" 2>/dev/null || echo '<no status>')"
}
stop_gateway() {
  kill "${gateway_pid}" >/dev/null 2>&1 || true
  wait "${gateway_pid}" >/dev/null 2>&1 || true
  unset gateway_pid
}

write_config
start_gateway main
node scripts/smoke-teams-files.mjs main || { tail -30 "${LOG_DIR}/gateway.log" >&2; fail main "see above"; }
stop_gateway

write_config approval_required
start_gateway approval
node scripts/smoke-teams-files.mjs approval || { tail -30 "${LOG_DIR}/gateway.log" >&2; fail approval "see above"; }
stop_gateway

write_config "" on
start_gateway classification
node scripts/smoke-teams-files.mjs classification || { tail -30 "${LOG_DIR}/gateway.log" >&2; fail classification "see above"; }
stop_gateway

# FL: no downloadUrl or redirect query anywhere the gateway writes.
node scripts/smoke-teams-files.mjs leak || fail FL "see above"

echo "Teams files smoke test passed"
