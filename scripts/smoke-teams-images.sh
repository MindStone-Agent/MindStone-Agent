#!/usr/bin/env bash
set -euo pipefail

# Images pasted into a Teams message reach the turn as a Console turn's images do (#785, slice b). Non-live: a real
# gateway, the stub Teams service (scripts/stub-teams-server.mjs) as the Bot API holding the inline images and a storage
# host it redirects to (its own origin under another host name, both named with MINDSTONE_TEAMS_STUB_FILES_ORIGIN,
# honored only with MINDSTONE_TEAMS_ALLOW_STUB=1), and two model stubs: "seer" reads images, "plain" doesn't.
#   IU  units: the inline-image path, the under-serviceUrl rule, the format from the bytes, the token asked for only
#       after the address is checked and sent only to the serviceUrl's host
#   I1  a 1:1 image reaches a model that reads images, fetched with the bot token; an image-only message too; the
#       stored text holds the image note, never the data
#   I4  a group chat message that mentions the bot, I5 a channel message: their images are read
#   I4n a group chat message that doesn't mention the bot: not answered, its image never fetched
#   I6  an image off the serviceUrl (another origin, a path outside it, dot segments): refused, never fetched; an
#       attachment that isn't an inline image: skipped
#   I7  a redirect to a storage host: followed, without the token
#   I8  over 5 MiB, bytes that aren't an image, a failed download: refused, no model call, nothing stored
#   I9  5 images: 4 read, the fifth noted as a Console turn's, never fetched
#   I10 an image and a document in one 1:1 message: the block, the text, the image
#   ID  an image sent in the message (a data: address): read as a Console turn's image part, never fetched; svg gets
#       the reader's note; data: and hosted images share the 4-image count; an activity over 256 KiB: 413, no turn
#   I12 an activity whose serviceUrl isn't allowlisted, with an image: refused, nothing fetched
#   FLi the bot token (a marker) only in requests to the serviceUrl's host; it and the images' path and query markers
#       nowhere the gateway writes
#   I2  (plain) a model that can't see images: the no-vision note, no image sent
#   I3  (described) a vision model set: it describes the image, the answering model gets the description
#   IA  (approval) an image refused: the exact constant alone, audited by id; the new wording on the allowlist
# Binds gateway port base+168 and stub port base+169; the model stubs take free ports.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=lib/port-listeners.sh
source "${SCRIPT_DIR}/lib/port-listeners.sh"
port_listeners_require
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-teams-images.XXXXXX")"
LOG_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-teams-images-logs.XXXXXX")"
UNIT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-teams-images-unit.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 168))"
TEAMS_STUB_PORT="$((SMOKE_PORT_BASE + 169))"
export BASE="http://127.0.0.1:${GATEWAY_PORT}"
export TEAMS_STUB_URL="http://127.0.0.1:${TEAMS_STUB_PORT}"

cleanup() {
  for pid in ${gateway_pid:-} ${stub_pid:-} ${seer_pid:-} ${plain_pid:-}; do kill "${pid}" >/dev/null 2>&1 || true; wait "${pid}" >/dev/null 2>&1 || true; done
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
export TF_GATEWAY_TOKEN="teams-images-gateway-${RAND}"
export TF_ADMIN_TOKEN="teams-images-admin-${RAND}"
export STUB_TEAMS_PORT="${TEAMS_STUB_PORT}"
export MINDSTONE_TEAMS_ALLOW_STUB=1
export TEAMS_SMOKE_APP_ID="11111111-2222-3333-4444-555555555555"
export TEAMS_SMOKE_APP_PASSWORD="teams-images-secret-${RAND}"
export TEAMS_SMOKE_TENANT_ID="aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
export STUB_TEAMS_APP_ID="${TEAMS_SMOKE_APP_ID}"
export STUB_TEAMS_APP_PASSWORD="${TEAMS_SMOKE_APP_PASSWORD}"
export MINDSTONE_TEAMS_STUB_FILES_ORIGIN="${TEAMS_STUB_URL},http://localhost:${TEAMS_STUB_PORT}"
export TEAMS_STUB_OTHER_URL="http://localhost:${TEAMS_STUB_PORT}"
# FLi: every bot token the stub issues starts with this.
export STUB_TEAMS_TOKEN_MARK="TBTOK-7c2e9a"
export LOG_DIR UNIT_DIR PROJECT_ROOT

cd "${PROJECT_ROOT}"
echo "== Teams images smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >"${LOG_DIR}/init.log"
export DATA="${TEMP_RUNTIME}/mindstone"
export CONFIG="${DATA}/config.json"

node scripts/smoke-teams-images.mjs units || fail IU "see above"

export SEER_BODIES="${LOG_DIR}/seer-bodies.jsonl" PLAIN_BODIES="${LOG_DIR}/plain-bodies.jsonl"
STUB_OPENAI_SENTINEL=SEER-SAW STUB_OPENAI_RECORD_BODIES="${SEER_BODIES}" node scripts/stub-openai-server.mjs >"${UNIT_DIR}/seer.json" 2>"${LOG_DIR}/seer.log" &
seer_pid=$!
STUB_OPENAI_SENTINEL=PLAIN-ANSWERED STUB_OPENAI_RECORD_BODIES="${PLAIN_BODIES}" node scripts/stub-openai-server.mjs >"${UNIT_DIR}/plain.json" 2>"${LOG_DIR}/plain.log" &
plain_pid=$!
for _ in $(seq 1 50); do [[ -s "${UNIT_DIR}/seer.json" && -s "${UNIT_DIR}/plain.json" ]] && break; sleep 0.1; done
stub_port() { node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).port)' "$1"; }
SEER_PORT="$(stub_port "${UNIT_DIR}/seer.json")" || fail setup "the seer model stub did not start"
PLAIN_PORT="$(stub_port "${UNIT_DIR}/plain.json")" || fail setup "the plain model stub did not start"
export SEER_PORT PLAIN_PORT
node --input-type=module -e '
import { upsertIsolatedProvider } from "./packages/mindstone-core/dist/index.js";
const agentDir = process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/pi-agent";
for (const [id, port, input] of [["seer", process.env.SEER_PORT, ["text", "image"]], ["plain", process.env.PLAIN_PORT, ["text"]]]) {
  const r = upsertIsolatedProvider(agentDir, id, { name: id, baseUrl: "http://127.0.0.1:" + port + "/v1", api: "openai-completions", apiKey: id + "-synthetic-key", models: [{ id: "stub-model", input }] });
  if (!r.wrote) { console.error("could not register " + id + ": " + r.error); process.exit(1); }
}' || fail setup "the model stubs were not registered"

write_config() {
  TF_SEND_POLICY="${1:-}" TF_MODEL="${2:-seer/stub-model}" TF_VISION="${3:-}" python3 - <<'PY'
import json, os
p = os.environ["CONFIG"]
root = os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]
stub = os.environ["TEAMS_STUB_URL"]
c = json.load(open(p))
c["routing"] = {"mode": "pi-session", "defaultAgentId": "default", "defaultModel": os.environ["TF_MODEL"],
  "pi": {"agentDir": root + "/pi-agent", "noSkills": True, "noContextFiles": True}}
if os.environ["TF_VISION"]:
    c["routing"]["visionModel"] = os.environ["TF_VISION"]
c["agents"] = {**c.get("agents", {}), "default": {**c.get("agents", {}).get("default", {}), "id": "default", "defaultModel": "mindstone/default"}}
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
node scripts/smoke-teams-images.mjs main || { tail -30 "${LOG_DIR}/gateway.log" >&2; fail main "see above"; }
stop_gateway

write_config "" plain/stub-model
start_gateway plain
node scripts/smoke-teams-images.mjs plain || { tail -30 "${LOG_DIR}/gateway.log" >&2; fail plain "see above"; }
stop_gateway

write_config "" plain/stub-model seer/stub-model
start_gateway described
node scripts/smoke-teams-images.mjs described || { tail -30 "${LOG_DIR}/gateway.log" >&2; fail described "see above"; }
stop_gateway

write_config approval_required
start_gateway approval
node scripts/smoke-teams-images.mjs approval || { tail -30 "${LOG_DIR}/gateway.log" >&2; fail approval "see above"; }
stop_gateway

# FLi: the bot token and the images' markers nowhere the gateway writes.
node scripts/smoke-teams-images.mjs leak || fail FLi "see above"

echo "Teams images smoke test passed"
