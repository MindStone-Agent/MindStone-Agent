#!/usr/bin/env bash
set -euo pipefail

# Approval cards in Teams (#786). Non-live: a real gateway, the stub Teams service (scripts/stub-teams-server.mjs) as
# the Bot Connector (it signs the activities and records replies and card edits), and a scripted model
# (scripts/stub-openai-tool-turns.mjs) whose owner turns ask for a sandbox domain (Q-NET-DOMAIN), a memory file only
# (Q-MEMORY-ONLY) or three approvals at once (Q-THREE-APPROVALS). Users' agents are on and the Console's signed
# identity is enforced; Teams links are made as a person makes them (a code from the Console, sent to the bot 1:1).
#   C1  the linked Admin (in ownerSenders) asks for a domain: the reply text (no attachment), then the card as its own
#       activity: one Adaptive Card 1.5, Approve and Reject as Action.Execute (verb mindstone.approval) with
#       Action.Submit fallbacks, data {c, d}, and only the title, the Console's summary, the domain and the agent;
#       cards.json holds it with the card activity's id
#   C2  no card: an owner with no link (the link line added), a linked User (the same line), the linked Admin's
#       memory-only turn (a kind with no card); the Console line is the same in each reply
#   C2g a linked Admin who isn't an owner, in a group chat, raising a calendar change: no card
#   C2p an approval the Console decided before its card was made (the turn held on a typing send): no card
#   C3  a press that fails verification (no bearer, a bad signature, an expired token, a serviceurl claim that differs,
#       a channel that isn't msteams, another tenant, a serviceUrl not allowlisted): refused, nothing changed
#   C4  another allowed person pressing the holder's card in the same channel, and the holder pressing it from another
#       conversation: TEAMS_CARD_NOT_YOURS_TEXT, nothing changed
#   C15 an early refusal (not the holder) is audited: why, where and who pressed, never the card id
#   C5  the holder demoted, then unlinked: TEAMS_CARD_ADMIN_ONLY_TEXT, nothing changed
#   C6  Approve without the advanced-settings permission: TEAMS_CARD_ADVANCED_TEXT as a message (the card kept),
#       nothing changed, the refusal audited with via "teams"; C7 presses the same card again
#   C7  Approve: applied (sandbox.egress.allow and the proxy's file), decidedBy console:<Admin>, decidedVia "teams",
#       the audit line with via and the conversation, the transcript event "(from Teams)", the invoke's "Approved at"
#       card, the card's own activity edited with no summary (the reply's text never); a Reject in the channel
#       likewise; GET /admin/approvals/<id>
#   C8  the same activity again (the redelivered line), a used card ("Already approved at"), an unknown card id, data
#       that isn't a card id or a choice (a plain 200): nothing changed
#   C9b a card whose approval the Console decided first: "Already approved at", nothing changed
#   C10 the Action.Submit fallback: the answer as a reply line, and the edit
#   C13 a turn that raised three approvals: one card, the reply ends with teamsCardMoreText(2)
#   C14 a used card (usedAt set, as a test fixture) with its approval pending: "Already used at", nothing changed
#   C16 a calendar change's card in the owner channel: "create a event via calendar", never the data
#   C17 in the 1:1 chat the summary is shown with markdown and "://" neutralized
#   CP  parity: the same approve through the Console's route and through a card, on two copies of one runtime: the
#       approvals file, the allow list, the new audit lines and the new transcript events are the same, but for the
#       times, decidedVia, the audit's via and conversation, and "(from Teams)"
#   C3s a holder no longer on allowedSenders: TEAMS_CARD_NOT_YOURS_TEXT, nothing changed, audited; by Action.Submit no
#       reply line (an allowed sender's is the control)
#   C2h replies held for approval (sendPolicy approval_required): no card made or sent, the reply held as before
#   C18 Users' agents off: no card and no link line on an owner turn; a press reads no link
#   C9  an expired card (MINDSTONE_TEAMS_CARD_TTL_MS): TEAMS_CARD_EXPIRED_TEXT, still pending
#   C11 a decision past the budget (MINDSTONE_TEAMS_CARD_BUDGET_MS, the admin write lock held by a provider-key
#       removal waiting on Pi's auth.json lock): TEAMS_CARD_STILL_DECIDING_TEXT as a message, then decided once the
#       lock frees
#   C12 no card id in any log, audit line, transcript or reply text, anywhere under the runtime but cards.json and the
#       delivery queue; the model's reason never on a card or an edit; every edit is of a card's own activity
# The Console's signed Admin list (#786 S1; POST /admin/teams/admins, pushed by this smoke as mindstone-console with the
# smoke's Console key, request scope; the main phases push one when the last is a minute old):
#   L1  no list at all: no card (the Console line as before)
#   L2  a list without the linked Admin (their link still admin): no card, and a press is refused, after one push
#   L9  any signed request with a new role refreshes the link (role user: no card; admin again: a card)
#   L7  another purpose: 400 purpose, nothing changed
#   L8  a list signed as a person, or with a chat signature: refused, nothing changed
#   L5  issuedAt +20 s taken, +40 s and -40 s refused (400 skew), the signature at the real time
#   L4  validity from receipt: a list issued 25 s ago, received now, is fresh for the TTL from now
#   L3  a stale list: no card (the Console line), and a press answers TEAMS_CARD_PAUSED_TEXT as a message, audited
#   L6  an equal and an older sequence: 409 behind with both numbers; doctor names it; after
#       `mindstone channels teams-admins reset` (audited) the next push, sequence 1, is taken
#   L12 a clock stepped back (core, in process): a list received 60 s "ahead" is stale, 4 s ahead counts (the 5 s
#       slack), 10 s behind counts; doctor's status agrees. A card issued 60 s ahead (cards.json) answers expired
#   L13 an older signature never changes a role: user (now), then admin signed 20 s back, leaves it user; admin now
#       raises it; the same through GET /user/teams/link
#   L14 a live code follows a demotion: issued as an Admin, the account demoted, redeemed: the link is a User's, no card
#   L11 re-checked under the admin write lock: a press waiting on the lock, its Admin taken off the list meanwhile, is
#       refused (not_allowed, audited), nothing applied; with them still listed, the same press decides
#   L15 out of order, same role: admin signed now (no change), then user signed 10 s earlier: stays admin; mirrored
#   L16 a late link-code request: user signed now, then a code asked as admin signed 10 s earlier: the code makes a
#       User's link, no card (L14 is the other order: a code issued as admin, then a demotion)
#   L18 a demotion that couldn't be written to the codes (the links file's folder read-only for that request): the
#       code is still an Admin's, and redeeming it takes the later signed role: a User's link
#   L18b the same, with the demotion signed in the code's own second: still a User's link
#   L20 a press waiting on the lock while the links file can't be read: TEAMS_CARD_UNAVAILABLE_TEXT as a message,
#       audited "unavailable", nothing applied
#   L14b L14 redeemed after a restart (the newest-signature memory gone): the demotion was written into the code itself
#   L19 a late link-code request, redeemed after a restart (the newest-signature memory is gone): the code itself
#       holds the newest signed role, a User's
#   L17 paused while waiting (list phase): a press waiting on the lock while its list goes stale answers
#       TEAMS_CARD_PAUSED_TEXT as a message, audited "paused", nothing applied
# Binds gateway port base+172 and stub port base+173; the model stub takes a free port.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=lib/port-listeners.sh
source "${SCRIPT_DIR}/lib/port-listeners.sh"
port_listeners_require
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-teams-cards.XXXXXX")"
LOG_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-teams-cards-logs.XXXXXX")"
UNIT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-teams-cards-unit.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 172))"
TEAMS_STUB_PORT="$((SMOKE_PORT_BASE + 173))"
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
export TC_GATEWAY_TOKEN="teams-cards-gateway-${RAND}"
export TC_ADMIN_TOKEN="teams-cards-admin-${RAND}"
export STUB_TEAMS_PORT="${TEAMS_STUB_PORT}"
export MINDSTONE_TEAMS_ALLOW_STUB=1
export TEAMS_SMOKE_APP_ID="11111111-2222-3333-4444-555555555555"
export TEAMS_SMOKE_APP_PASSWORD="teams-cards-secret-${RAND}"
export TEAMS_SMOKE_TENANT_ID="aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
export STUB_TEAMS_APP_ID="${TEAMS_SMOKE_APP_ID}"
export STUB_TEAMS_APP_PASSWORD="${TEAMS_SMOKE_APP_PASSWORD}"
export LOG_DIR UNIT_DIR PROJECT_ROOT
# The sandbox is on (a network proposal needs it) but never reached: nothing listens on port 9.
printf 'teams-cards-sandbox-token-%s\n' "${RAND}" >"${UNIT_DIR}/sandbox-token"
export MINDSTONE_SANDBOX_TOKEN_FILE="${UNIT_DIR}/sandbox-token" MINDSTONE_SANDBOX_URL="http://127.0.0.1:9"
export MINDSTONE_EGRESS_ALLOW_FILE="${TEMP_RUNTIME}/egress/allow.json"

cd "${PROJECT_ROOT}"
echo "== Teams approval cards smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >"${LOG_DIR}/init.log"
export DATA="${TEMP_RUNTIME}/mindstone"
export CONFIG="${DATA}/config.json"
mkdir -p "${TEMP_RUNTIME}/work"

TC_IDENTITY_KEYS="$(node --input-type=module -e 'import { generateIdentityKeys } from "./scripts/lib/sign-identity.mjs"; console.log(JSON.stringify(generateIdentityKeys()));')"
export TC_IDENTITY_KEYS

export STUB_OPENAI_RECORD="${LOG_DIR}/model-stub.jsonl"
: >"${STUB_OPENAI_RECORD}"
# Q-NET-SLOW (C2p) answers after 3 s.
STUB_OPENAI_SLOW_MS=3000 node scripts/stub-openai-tool-turns.mjs >"${UNIT_DIR}/model-stub.json" 2>"${LOG_DIR}/model-stub.log" &
model_pid=$!
for _ in $(seq 1 50); do [[ -s "${UNIT_DIR}/model-stub.json" ]] && break; sleep 0.1; done
MODEL_STUB_PORT="$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).port)' "${UNIT_DIR}/model-stub.json")" || fail setup "the model stub did not start"
export MODEL_STUB_PORT
node --input-type=module -e '
import { upsertIsolatedProvider } from "./packages/mindstone-core/dist/index.js";
const r = upsertIsolatedProvider(process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/pi-agent", "stub", { name: "Tool turns stub", baseUrl: "http://127.0.0.1:" + process.env.MODEL_STUB_PORT + "/v1", api: "openai-completions", apiKey: "stub-key", models: [{ id: "m1" }] }, { replace: true });
if (!r.wrote) { console.error("could not register the stub provider: " + r.error); process.exit(1); }' || fail setup "the stub provider was not registered"

# $1: the send policy ("" or approval_required); $2: "restricted" leaves the Admin (A) off allowedSenders; $3: "off"
# turns Users' agents off.
write_config() {
  TC_SEND_POLICY="${1:-}" TC_ALLOW="${2:-all}" TC_MULTI_USER="${3:-on}" python3 - <<'PY'
import json, os
p = os.environ["CONFIG"]
root = os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]
stub = os.environ["TEAMS_STUB_URL"]
c = json.load(open(p))
c["routing"] = {"mode": "pi-session", "defaultAgentId": "default", "defaultModel": "stub/m1",
  "pi": {"agentDir": root + "/pi-agent", "noSkills": True, "noContextFiles": True}}
c["agents"] = {**c.get("agents", {}), "default": {**c.get("agents", {}).get("default", {}), "id": "default", "defaultModel": "stub/m1"}}
c["onboarding"] = {**c.get("onboarding", {}), "identity": {"mode": "defer"}}
c["memory"] = {**c.get("memory", {}), "vectorStore": "sqlite-vec", "autoRecall": False}
c["memory"].pop("embeddingProvider", None)
c["multiUser"] = {"enabled": os.environ["TC_MULTI_USER"] == "on"}
c.setdefault("gateway", {})["auth"] = {"mode": "token", "tokenEnv": "TC_GATEWAY_TOKEN"}
c["gateway"]["consoleIdentity"] = {"publicKeys": [json.loads(os.environ["TC_IDENTITY_KEYS"])["publicKey"]]}
c["gateway"]["admin"] = {"tokenEnv": "TC_ADMIN_TOKEN"}
c["session"] = {"mode": "per_surface"}
c["sandbox"] = {**c.get("sandbox", {}), "enabled": True}
c["workspace"] = {"root": root + "/work"}
A, B, O, L, E, G, H = "0a0a0a0a-0000-4000-8000-00000000000a", "0b0b0b0b-0000-4000-8000-00000000000b", "0c0c0c0c-0000-4000-8000-00000000000c", "0d0d0d0d-0000-4000-8000-00000000000d", "0e0e0e0e-0000-4000-8000-00000000000e", "0f0f0f0f-0000-4000-8000-00000000000f", "01010101-0000-4000-8000-000000000001"
I, J, K, M = "02020202-0000-4000-8000-000000000002", "03030303-0000-4000-8000-000000000003", "04040404-0000-4000-8000-000000000004", "05050505-0000-4000-8000-000000000005"
# E: a linked Admin who is allowed but not an owner (C2g). G: an owner who links with a code issued before a demotion
# (L14). H: an owner who links with a code from a late, older-signed link-code request (L16). I and J: owners who link
# with codes whose account was demoted while the links file couldn't be written (L18), or across a restart (L19). K: the
# same as I, with the demotion signed in the code's own second (L18b). M: L14 redeemed after a restart (L14b).
allowed = [B, O, L, E, G, H, I, J, K, M] if os.environ["TC_ALLOW"] == "restricted" else [A, B, O, L, E, G, H, I, J, K, M]
c["channels"] = {"teams": {
  "enabled": True, "appIdEnv": "TEAMS_SMOKE_APP_ID", "tokenEnv": "TEAMS_SMOKE_APP_PASSWORD", "tenantIdEnv": "TEAMS_SMOKE_TENANT_ID",
  "tokenUrl": stub + "/tenant/oauth2/v2.0/token", "openIdMetadataUrl": stub + "/v1/.well-known/openidconfiguration",
  "allowedServiceUrls": [stub + "/teams/"],
  "allowedSenders": allowed,
  "ownerSenders": [A, B, O, L, G, H, I, J, K, M],
  "ownerChannels": ["19:cards-owner-channel@thread.tacv2"],
  "queueDrainMs": 250}}
if os.environ["TC_SEND_POLICY"]:
    c["channels"]["teams"]["sendPolicy"] = os.environ["TC_SEND_POLICY"]
json.dump(c, open(p, "w"), indent=2)
PY
}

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
phase() {
  node scripts/smoke-teams-approval-cards.mjs "$1" || { tail -30 "${LOG_DIR}/gateway.log" >&2; fail "$1" "see above"; }
}

write_config
start_gateway main
phase main
stop_gateway

# CP: one runtime, copied; the same approve through the Console's route on one copy and through a card on the other.
# The copy goes back to the same path, so every absolute path in the config and the stores is the same in both.
rsync -a "${TEMP_RUNTIME}/" "${UNIT_DIR}/cp-snapshot/"
start_gateway CP
phase cp-console
stop_gateway
rsync -a --delete "${TEMP_RUNTIME}/" "${UNIT_DIR}/cp-console-runtime/"
rsync -a --delete "${UNIT_DIR}/cp-snapshot/" "${TEMP_RUNTIME}/"
start_gateway CP
phase cp-teams
stop_gateway
phase cp-compare
rm -rf "${UNIT_DIR}/cp-snapshot" "${UNIT_DIR}/cp-console-runtime"

# C3s: the Admin off allowedSenders.
write_config "" restricted
start_gateway restricted
phase restricted
stop_gateway

# C2h: replies held for approval.
write_config approval_required
start_gateway held
phase held
stop_gateway

# C18: Users' agents off: no Teams link is read, so no card and no link line.
write_config "" all off
start_gateway single
phase single
stop_gateway

# C9 and C11: a short card life and a short decide budget (honored only with MINDSTONE_TEAMS_ALLOW_STUB=1).
write_config
export MINDSTONE_TEAMS_CARD_TTL_MS=4000 MINDSTONE_TEAMS_CARD_BUDGET_MS=1000
start_gateway short
phase short
stop_gateway
unset MINDSTONE_TEAMS_CARD_TTL_MS MINDSTONE_TEAMS_CARD_BUDGET_MS

# L3 to L8: the Console's Admin list, with a 6 s life (MINDSTONE_TEAMS_ADMIN_LIST_TTL_MS, honored only with the stub
# flag; the in-process doctor reads it too).
export MINDSTONE_TEAMS_ADMIN_LIST_TTL_MS=6000
start_gateway list
phase list
stop_gateway
unset MINDSTONE_TEAMS_ADMIN_LIST_TTL_MS

# C12: every card id, against everything the gateway wrote.
phase leak

echo "Teams approval cards smoke test passed"
