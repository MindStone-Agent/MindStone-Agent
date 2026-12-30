#!/usr/bin/env bash
set -euo pipefail

# Teams turns reach the sender's own agent (#491). Non-live: the real gateway, a local stub Bot Connector
# (scripts/stub-teams-server.mjs) and a local model stub (scripts/stub-memory-learning.mjs), with Users' agents on and
# the Console's signed identity enforced.
#   TL1  link: a User's one-time code, sent to the bot in a 1:1 chat, links that Teams account; no model call
#   TL2  a reused code, and a used code from another sender: refused, nothing linked
#   TL3  an expired code: refused and removed
#   TL4  a code in a group chat: answered with the 1:1 line (when mentioned), thrown away, never stored
#   TL5  rate limits: the 6th code an account asks for in 10 minutes, the 6th confirm a sender sends
#   TL6  a code from account X sent by sender Y links Y to X only
#   TL7  a sender not on allowedSenders: no answer, the code stays unused (the allowlist comes first)
#   TL8  one link per account: a new code from another sender moves the link
#   TR1  a linked sender's 1:1 message runs on the User's first agent, as a User turn in its store
#   TR2  the agent chosen in the Console; another User's agent and a missing one get the same refusal
#   TR3  a linked sender's group chat message stays on the connector's agent
#   TR4  an Admin's default is the connector's agent
#   TR5  a chosen agent that is no longer the User's: the fixed line, nothing stored, no model call
#   TR6  the Admin's revoke (what the Console sends when it disables or deletes an account): the next message is
#        answered as an unlinked sender's
#   TR7  the User's unlink
#   TR8  the routes' access: unsigned refused, a User can't list or revoke links
#   TR12 a choice made with /agent that is later removed: Teams answers it with its one line, as the Console's turn
#        gives one answer to a removed agent, another User's and an unknown id (#779 parity)
#   TR10 a links file that can't be read: a linked sender is never answered as an unlinked one
#   TR9  the owner reset of a User's Teams conversation (#531): off with classification off; the owner's own
#        agent only, one answer for another User's agent and a missing one; the next message is in a new session
#   TR11 after that reset, the owner's working note PUT, GET and DELETE and plan GET and DELETE reach the note and plan
#        the next Teams turn reads (each followed by a real Teams turn)
#   TL9  no code is ever written to a file, a log or a prompt
#   TA1-TA9 (#772) /agent in a 1:1 chat: the list (own agents only), a switch (saved where the Console reads it,
#        audited by id), the Console's choice shown, another person's agent answered like a missing one, an ambiguous
#        name, group chats never switching, an unlinked sender, an Admin's shared agent, and replies held for approval
#   TA10-TA17 (#772) an exact name over one it begins, a unique start, /agent inside other text, a blank name, rich
#        text, a choice that is gone, an Admin's "shared" beside their own Shared, and a switch whose audit line fails
#   TA18-TA19 (#772) a rich-text message of several paragraphs is ordinary; a gone choice with no agents to choose
#   TA20-TA21 (#772) a switch audited but not saved (macOS only); a long /agent message parsed in linear time
#   TL11 a live code inside other text: thrown away, never stored, never given to a model
#   TL14 a live code typed another way (spaces, no separators, en dashes, entities, slashes, angle brackets, full-width
#        forms, a zero-width space, digits for letters, after other four-letter words): thrown away
#   TL15 a 100,000-character run of "<" is answered quickly (no backtracking)
#   TL16 an unwritable audit: the link is made, the unreviewed notice isn't sent, nothing blames the links file
#   TL12 with replies held for approval, a linked sender is answered as before linking (no User reply in the
#        install's approval queue)
#   TL13 with Users' agents off: nothing is taken for a code, and a person's unlink still works
# Binds gateway port base+156 and stub port base+157; the model stub takes a free port.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=lib/port-listeners.sh
source "${SCRIPT_DIR}/lib/port-listeners.sh"
port_listeners_require
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-teams-links.XXXXXX")"
LOG_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-teams-links-logs.XXXXXX")"
UNIT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-teams-links-unit.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 156))"
TEAMS_STUB_PORT="$((SMOKE_PORT_BASE + 157))"
export BASE="http://127.0.0.1:${GATEWAY_PORT}"
export TEAMS_STUB_URL="http://127.0.0.1:${TEAMS_STUB_PORT}"

cleanup() {
  # TA20 makes links.json immutable; a row that exits before its finally would leave it so, and rm would fail.
  [[ "$(uname -s)" == "Darwin" ]] && chflags -R nouchg "${TEMP_RUNTIME}" 2>/dev/null || true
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
export TL_GATEWAY_TOKEN="teams-links-gateway-${RAND}"
export TL_ADMIN_TOKEN="teams-links-admin-${RAND}"
export STUB_TEAMS_PORT="${TEAMS_STUB_PORT}"
export MINDSTONE_TEAMS_ALLOW_STUB=1
export TEAMS_SMOKE_APP_ID="11111111-2222-3333-4444-555555555555"
export TEAMS_SMOKE_APP_PASSWORD="teams-links-secret-${RAND}"
export TEAMS_SMOKE_TENANT_ID="aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
export STUB_TEAMS_APP_ID="${TEAMS_SMOKE_APP_ID}"
export STUB_TEAMS_APP_PASSWORD="${TEAMS_SMOKE_APP_PASSWORD}"
export LOG_DIR UNIT_DIR PROJECT_ROOT

cd "${PROJECT_ROOT}"
echo "== Teams links smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >"${LOG_DIR}/init.log"
export DATA="${TEMP_RUNTIME}/mindstone"
export CONFIG="${DATA}/config.json"

TL_IDENTITY_KEYS="$(node --input-type=module -e 'import { generateIdentityKeys } from "./scripts/lib/sign-identity.mjs"; console.log(JSON.stringify(generateIdentityKeys()));')"
export TL_IDENTITY_KEYS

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
  TL_CLASSIFICATION="$1" TL_SEND_POLICY="${2:-}" TL_MULTI_USER="${3:-on}" python3 - <<'PY'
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
c["multiUser"] = {"enabled": os.environ["TL_MULTI_USER"] == "on"}
c.setdefault("gateway", {})["auth"] = {"mode": "token", "tokenEnv": "TL_GATEWAY_TOKEN"}
c["gateway"]["consoleIdentity"] = {"publicKeys": [json.loads(os.environ["TL_IDENTITY_KEYS"])["publicKey"]]}
c["gateway"]["admin"] = {"tokenEnv": "TL_ADMIN_TOKEN"}
# TR12 compares a Teams reply with the Console's turn, which comes in on chat completions.
c["gateway"]["http"] = {**c["gateway"].get("http", {}), "chatCompletions": {"enabled": True}}
c["session"] = {"mode": "per_surface"}
if os.environ["TL_CLASSIFICATION"] == "on":
    c["classification"] = {"enabled": True}
else:
    c.pop("classification", None)
c["channels"] = {"teams": {
  "enabled": True, "appIdEnv": "TEAMS_SMOKE_APP_ID", "tokenEnv": "TEAMS_SMOKE_APP_PASSWORD", "tenantIdEnv": "TEAMS_SMOKE_TENANT_ID",
  "tokenUrl": stub + "/tenant/oauth2/v2.0/token", "openIdMetadataUrl": stub + "/v1/.well-known/openidconfiguration",
  "allowedServiceUrls": [stub + "/teams/"],
  # Every smoke sender but U (TL7).
  "allowedSenders": ["0a0a0a0a-0000-4000-8000-00000000000a", "0b0b0b0b-0000-4000-8000-00000000000b", "0c0c0c0c-0000-4000-8000-00000000000c",
                     "0d0d0d0d-0000-4000-8000-00000000000d", "0e0e0e0e-0000-4000-8000-00000000000e", "0f0f0f0f-0000-4000-8000-00000000000f"],
  "queueDrainMs": 250}}
if os.environ["TL_SEND_POLICY"]:
    c["channels"]["teams"]["sendPolicy"] = os.environ["TL_SEND_POLICY"]
json.dump(c, open(p, "w"), indent=2)
PY
}
write_config off

python3 - <<'PY'
import json, os
d = os.environ["DATA"]
def rec(i, owner, name, created, model="stub/chat"):
    return {"id": i, "ownerKey": owner, "name": name, "description": "", "model": model, "rankedRecall": False, "enabledPersonas": [], "skills": [], "sandbox": None, "createdAt": created, "updatedAt": created}
os.makedirs(d + "/agents", exist_ok=True)
# ua-x2 is listed first and made later: the default is the oldest (ua-x1), never the first in the file.
json.dump({"version": 2, "agents": [
  rec("ua-x2", "console:user-x", "Xavier two", "2026-12-02T00:00:00Z"),
  rec("ua-x1", "console:user-x", "Xavier one", "2026-12-01T00:00:00Z"),
  rec("ua-y1", "console:user-y", "Yara one", "2026-12-01T00:00:00Z"),
  # #772: a name that begins another (Al, Alpha), and a User agent named Shared (an Admin's /agent keyword).
  rec("ua-y2", "console:user-y", "Al", "2026-12-02T00:00:00Z"),
  rec("ua-y3", "console:user-y", "Alpha", "2026-12-03T00:00:00Z"),
  rec("ua-y4", "console:user-y", "Shared", "2026-12-04T00:00:00Z"),
  # A User's "shared" is a name like any other: with two that begin with it, the exact one wins.
  rec("ua-y5", "console:user-y", "Shared two", "2026-12-05T00:00:00Z"),
  # On a model the install doesn't have (TR5): answered in words, nothing stored.
  rec("ua-x3", "console:user-x", "Xavier three", "2026-12-03T00:00:00Z", "stub/missing"),
  # An Admin with a User agent of their own: their Teams default is still the connector's agent (TR4).
  rec("ua-a1", "console:user-a", "Admin one", "2026-12-01T00:00:00Z"),
]}, open(d + "/agents/index.json", "w"))
for i, mark in [("ua-x3", "IDENT-X3-MARK"), ("ua-x1", "IDENT-X1-MARK"), ("ua-x2", "IDENT-X2-MARK"), ("ua-y1", "IDENT-Y1-MARK"), ("ua-y2", "IDENT-Y2-MARK"), ("ua-y3", "IDENT-Y3-MARK"), ("ua-y4", "IDENT-Y4-MARK"), ("ua-y5", "IDENT-Y5-MARK"), ("ua-a1", "IDENT-A1-MARK")]:
    os.makedirs(d + "/agents/" + i, exist_ok=True)
    open(d + "/agents/" + i + "/IDENTITY.md", "w").write("# " + i + "\n\n" + mark + ": this agent's identity.\n")
PY

node scripts/stub-teams-server.mjs >"${LOG_DIR}/teams-stub.log" 2>&1 &
stub_pid=$!
for _ in $(seq 1 40); do curl -s "${TEAMS_STUB_URL}/_test/sent" >/dev/null 2>&1 && break; sleep 0.25; done
curl -s "${TEAMS_STUB_URL}/_test/sent" >/dev/null || fail setup "the Teams stub did not start"

start_gateway() {
  ./scripts/start-gateway.sh >>"${LOG_DIR}/gateway.log" 2>&1 &
  gateway_pid=$!
  for _ in $(seq 1 60); do curl -s "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
  curl -s "${BASE}/health" >/dev/null || fail "$1" "the gateway did not start"
  # A request signature dated within 2 s of the gateway process's start is refused (#394): wait 3 s past its first answer.
  local up
  up="$(date +%s)"
  while [[ "$(date +%s)" -le "$((up + 3))" ]]; do sleep 0.25; done
  for _ in $(seq 1 60); do grep -q '"state": "running"' "${DATA}/connectors/teams/status.json" 2>/dev/null && return 0; sleep 0.25; done
  fail "$1" "the Teams connector did not start: $(cat "${DATA}/connectors/teams/status.json" 2>/dev/null || echo '<no status>')"
}
stop_gateway() {
  kill "${gateway_pid}" >/dev/null 2>&1 || true
  wait "${gateway_pid}" >/dev/null 2>&1 || true
  unset gateway_pid
}

start_gateway setup
node scripts/smoke-teams-links.mjs links || fail TL "see above"
stop_gateway

# TR9 needs classification on; a new process also starts with no rate-limit counts.
write_config on
start_gateway TR9
node scripts/smoke-teams-links.mjs reset || fail TR9/TR11 "see above"
stop_gateway

# TL12: replies held for approval.
write_config on approval_required
start_gateway TL12
node scripts/smoke-teams-links.mjs approval || fail TL12 "see above"
stop_gateway

# TL13: Users' agents off.
write_config off "" off
start_gateway TL13
node scripts/smoke-teams-links.mjs off || fail TL13 "see above"
stop_gateway

echo "Teams links smoke test passed"
