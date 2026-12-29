#!/usr/bin/env bash
set -euo pipefail

# Teams progress on long replies (#784): a typing indicator while a turn the bot answers runs, sent directly and never
# retried, and one "still working" line past the channel's threshold. Non-live: a real gateway, a stub Teams service
# (scripts/stub-teams-server.mjs) and a local model stub (scripts/stub-memory-learning.mjs, LEARN-SLOWREPLY and
# LEARN-SLOWFAIL), with the threshold set to 11 s.
#   P0 a fast 1:1 turn: the reply only, no "still working" line, no typing after the reply
#   P1 a 1:1 turn of 24 s (LEARN-VERYSLOW): typing sent, sent again every few seconds, the first send failing is not retried before the
#      next one is due, and nothing after the reply
#   P2 a turn that fails: typing stops, no line
#   P3 exactly one "still working" line past the threshold (none at twice it), before the reply, not before 11 s
#      (the configured value)
#   P5b the audit file can't be written: no audit line, so the line isn't sent, and the log says why
#   P5 replies held for approval: the line is still sent (it is on the exact-constants allowlist), audited by id and
#      conversation, never text; typing stops once the turn ends; the allowlist refuses other text under that id
#   P6 a channel turn: no typing (Teams doesn't show one there), the line once
#   P7 a group message the bot doesn't answer: no typing, no line
#   P8 a group chat turn the bot answers: typing as in a 1:1 chat, the line once
#   P3b the first send at the threshold fails: the line is one attempt, so it never lands after the reply
#   P9 typing sends slower than the 4 s between them: the end of the turn waits for every one on its way
#   PT typing is held to a reply's conversation checks (a known conversation, its tenant, an allowlisted serviceUrl)
#   PU the threshold's default (30 s) when unset, the configured one, and 9, 3601, 10.5 and "20" refused by the
#      Teams config check (10 and 3600 accepted)
# Binds gateway port base+164 and stub port base+165; the model stub takes a free port.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=lib/port-listeners.sh
source "${SCRIPT_DIR}/lib/port-listeners.sh"
port_listeners_require
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-teams-progress.XXXXXX")"
LOG_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-teams-progress-logs.XXXXXX")"
UNIT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-teams-progress-unit.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 164))"
TEAMS_STUB_PORT="$((SMOKE_PORT_BASE + 165))"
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
export TP_GATEWAY_TOKEN="teams-progress-gateway-${RAND}"
export TP_ADMIN_TOKEN="teams-progress-admin-${RAND}"
export STUB_TEAMS_PORT="${TEAMS_STUB_PORT}"
export MINDSTONE_TEAMS_ALLOW_STUB=1
export TEAMS_SMOKE_APP_ID="11111111-2222-3333-4444-555555555555"
export TEAMS_SMOKE_APP_PASSWORD="teams-progress-secret-${RAND}"
export TEAMS_SMOKE_TENANT_ID="aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
export STUB_TEAMS_APP_ID="${TEAMS_SMOKE_APP_ID}"
export STUB_TEAMS_APP_PASSWORD="${TEAMS_SMOKE_APP_PASSWORD}"
export STUB_SLOW_REPLY_MS=13000 STUB_SLOW_FAIL_MS=3000
export LOG_DIR UNIT_DIR PROJECT_ROOT

cd "${PROJECT_ROOT}"
echo "== Teams progress smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >"${LOG_DIR}/init.log"
export DATA="${TEMP_RUNTIME}/mindstone"
export CONFIG="${DATA}/config.json"

node scripts/smoke-teams-progress.mjs units || fail PU "see above"

export STUB_LEARNING_RECORD="${LOG_DIR}/model-stub.jsonl"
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
  TP_SEND_POLICY="${1:-}" python3 - <<'PY'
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
c.setdefault("gateway", {})["auth"] = {"mode": "token", "tokenEnv": "TP_GATEWAY_TOKEN"}
c["gateway"]["admin"] = {"tokenEnv": "TP_ADMIN_TOKEN"}
c["session"] = {"mode": "per_surface"}
c["channels"] = {"teams": {
  "enabled": True, "appIdEnv": "TEAMS_SMOKE_APP_ID", "tokenEnv": "TEAMS_SMOKE_APP_PASSWORD", "tenantIdEnv": "TEAMS_SMOKE_TENANT_ID",
  "tokenUrl": stub + "/tenant/oauth2/v2.0/token", "openIdMetadataUrl": stub + "/v1/.well-known/openidconfiguration",
  "allowedServiceUrls": [stub + "/teams/"],
  "allowedSenders": ["0a0a0a0a-0000-4000-8000-00000000000a"],
  "stillWorkingAfterSeconds": 11,
  "queueDrainMs": 250}}
if os.environ["TP_SEND_POLICY"]:
    c["channels"]["teams"]["sendPolicy"] = os.environ["TP_SEND_POLICY"]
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
start_gateway P1
node scripts/smoke-teams-progress.mjs main || { tail -30 "${LOG_DIR}/gateway.log" >&2; fail main "see above"; }
stop_gateway

write_config approval_required
start_gateway P5
node scripts/smoke-teams-progress.mjs approval || { tail -30 "${LOG_DIR}/gateway.log" >&2; fail approval "see above"; }
stop_gateway

echo "Teams progress smoke test passed"
