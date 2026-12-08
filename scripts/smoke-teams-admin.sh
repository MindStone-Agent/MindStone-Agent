#!/usr/bin/env bash
set -euo pipefail

# Microsoft Teams set up through the admin API (#405 part 1), the routes the Console uses. Non-live:
#   U1 the write check (teamsChannelConfigIssues): GUIDs, lower-case object ids, no "*", plain value or
#      ref (not both), allowedServiceUrls https on a documented Bot Connector host or a loopback stub
#   G1 auth: no admin credential is 401; the test route without the advanced-settings permission is 403
#   G2 PATCH channels.teams: invalid settings refused 422 while on (field names only, never the value),
#      stored with warnings while off; enabling still needs the permission (403)
#   G3 the client secret: POST /admin/secrets only, never echoed; a plain value in a patch is 400;
#      GET /admin/config shows the app and tenant ids, the tokenFile reference and never the secret
#   G4 POST /admin/connectors/teams/test: a real client-credentials request to the stub's token endpoint;
#      ok with the right secret, refused (invalid_client) with a wrong one, neither the secret nor the token in
#      the answer; audited as connector_tested
#   G5 after a restart the connector runs on the plain app and tenant ids: an allowed sender is answered,
#      another sender denied, a request with no token rejected, and GET /admin/status shows the counts
#   G6 turning it off is free; nothing secret in config answers, the audit log, the gateway log or status
#   G7 a hand-edited config naming an id both ways fails visibly at startup and serves no route
#   Binds gateway port base+96 + stub port base+92 — serialize per smoke protocol.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-teams-admin.XXXXXX")"
LOG_DIR="${TEMP_RUNTIME}/logs"
mkdir -p "${LOG_DIR}"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 96))"
STUB_PORT="$((SMOKE_PORT_BASE + 92))"
STUB_URL="http://127.0.0.1:${STUB_PORT}"
BASE="http://127.0.0.1:${GATEWAY_PORT}"

cleanup() {
  if [[ -n "${gateway_pid:-}" ]]; then kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; fi
  if [[ -n "${stub_pid:-}" ]]; then kill "${stub_pid}" >/dev/null 2>&1 || true; wait "${stub_pid}" >/dev/null 2>&1 || true; fi
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT

fail() { echo "FAIL $1: $2" >&2; exit 1; }

# Per-run, made-up values: nothing here is a real credential.
RAND="$(node -e 'console.log(require("node:crypto").randomBytes(12).toString("hex"))')"
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export TEAMS_ADMIN_GATEWAY_TOKEN="teams-admin-gateway-${RAND}"
export TEAMS_ADMIN_ADMIN_TOKEN="teams-admin-admin-${RAND}"
APP_ID="11111111-2222-3333-4444-555555555555"
TENANT_ID="aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
SECRET="teams-admin-secret-${RAND}"
WRONG_SECRET="teams-admin-wrong-${RAND}"
OWNER_AAD="0f0f0f0f-1111-2222-3333-444444444444"
OTHER_AAD="9e9e9e9e-5555-6666-7777-888888888888"
export STUB_TEAMS_PORT="${STUB_PORT}" STUB_TEAMS_APP_ID="${APP_ID}" STUB_TEAMS_APP_PASSWORD="${SECRET}"

cd "${PROJECT_ROOT}"
echo "== Teams admin setup smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >"${LOG_DIR}/init.log"
CONFIG="${TEMP_RUNTIME}/mindstone/config.json"
AUDIT="${TEMP_RUNTIME}/mindstone/admin/audit.jsonl"

# --- U1. The write check ---
MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" npx tsx -e '
import assert from "node:assert/strict";
import { teamsChannelConfigIssues as check, isDocumentedTeamsServiceUrl as documented } from "'"${PROJECT_ROOT}"'/packages/mindstone-gateway/src/connectors/teams.ts";
const ok = { enabled: true, appId: "11111111-2222-3333-4444-555555555555", tenantId: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee", tokenFile: "secrets/teams-app.secret",
  ownerSenders: ["0f0f0f0f-1111-2222-3333-444444444444"], allowedSenders: ["0f0f0f0f-1111-2222-3333-444444444444"] };
const only = (patch, what) => { const issues = check({ ...ok, ...patch }); assert.equal(issues.length, 1, `${what}: ${JSON.stringify(issues)}`); return issues[0]; };
const fails = (patch, what) => { if (check({ ...ok, ...patch }).length === 0) { console.error(`FAIL U1: ${what} accepted`); process.exit(1); } };
assert.deepEqual(check(ok), [], "a valid section");
assert.deepEqual(check(undefined), [], "no section");
assert.deepEqual(check({ ...ok, appId: undefined, tenantId: undefined, appIdEnv: "A", tenantIdFile: "secrets/t" }), [], "refs alone");
fails({ appId: "not-a-guid" }, "a non-GUID app id");
fails({ tenantId: "contoso.onmicrosoft.com" }, "a domain as the tenant id");
fails({ appIdEnv: "TEAMS_APP_ID" }, "app id both plain and env");
fails({ tenantIdFile: "secrets/tenant" }, "tenant id both plain and file");
const upper = only({ allowedSenders: ["0F0F0F0F-1111-2222-3333-444444444444"] }, "an upper-case object id");
assert.ok(!upper.includes("0F0F0F0F"), "an issue quotes the entry");
fails({ allowedSenders: ["*"] }, "a wildcard sender");
fails({ allowedSenders: ["someone@example.com"] }, "a UPN as a sender");
fails({ allowedSenders: "0f0f0f0f-1111-2222-3333-444444444444" }, "senders as a string");
fails({ ownerSenders: ["owner"] }, "a non-GUID owner");
fails({ enabled: "yes" }, "enabled as a string");
fails({ allowedServiceUrls: [] }, "an empty service URL list");
fails({ allowedServiceUrls: ["http://smba.trafficmanager.net/teams/"] }, "plain http to a Microsoft host");
fails({ allowedServiceUrls: ["https://smba.trafficmanager.net.example.com/teams/"] }, "a look-alike host");
fails({ allowedServiceUrls: ["https://example.com/teams/"] }, "an undocumented host");
fails({ allowedServiceUrls: ["https://smba.trafficmanager.net:8443/teams/"] }, "a Microsoft host on another port");
fails({ allowedServiceUrls: ["https://smba.trafficmanager.net/teams/?x=1"] }, "a URL with a query");
fails({ allowedServiceUrls: ["https://u:p@smba.trafficmanager.net/teams/"] }, "a URL with credentials");
fails({ allowedServiceUrls: ["http://192.168.1.5/teams/"] }, "plain http to a private address");
for (const url of ["https://smba.trafficmanager.net/teams/", "https://smba.trafficmanager.net/", "https://smba.infra.gcc.teams.microsoft.com/teams", "https://smba.infra.gov.teams.microsoft.us/teams", "https://smba.infra.dod.teams.microsoft.us/teams", "http://127.0.0.1:19892/teams/", "http://localhost:1/teams/"]) {
  assert.ok(documented(url), `${url} refused`);
}
assert.deepEqual(check({ ...ok, allowedServiceUrls: ["https://smba.trafficmanager.net/teams/", "https://smba.infra.gcc.teams.microsoft.com/teams"] }), []);
console.log("U1 ok");
' || fail U1 "write check"

# --- Gateway with token auth and an admin credential, a mock model, the stub Bot Connector ---
node - <<'NODE'
const { readFileSync, writeFileSync } = require("node:fs");
const configPath = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/config.json`;
const config = JSON.parse(readFileSync(configPath, "utf8"));
config.routing = { mode: "mock", defaultAgentId: "default", defaultModel: "mindstone/mock", mock: { responsePrefix: "Mock response" } };
config.gateway = { ...(config.gateway ?? {}), auth: { mode: "token", tokenEnv: "TEAMS_ADMIN_GATEWAY_TOKEN" }, admin: { tokenEnv: "TEAMS_ADMIN_ADMIN_TOKEN" } };
config.session = { mode: "per_surface" };
config.channels = {};
writeFileSync(configPath, `${JSON.stringify(config, null, 2)}\n`);
NODE

node scripts/stub-teams-server.mjs >"${LOG_DIR}/stub.log" 2>&1 &
stub_pid=$!
for _ in $(seq 1 40); do curl -s "${STUB_URL}/_test/stats" >/dev/null 2>&1 && break; sleep 0.25; done

start_gateway() {
  ./scripts/start-gateway.sh >>"${LOG_DIR}/gateway.log" 2>&1 &
  gateway_pid=$!
  for _ in $(seq 1 40); do curl -s "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
}
stop_gateway() { kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; unset gateway_pid; }
start_gateway

ADMIN=(-H "Authorization: Bearer ${TEAMS_ADMIN_GATEWAY_TOKEN}" -H "x-mindstone-admin-token: ${TEAMS_ADMIN_ADMIN_TOKEN}" -H 'x-mindstone-user-role: admin' -H 'x-mindstone-user-id: smoke-admin' -H 'content-type: application/json')
BODY="${LOG_DIR}/body.json"
# call <method> <path> [json]: prints the status; the body is in ${BODY}
call() { curl -s -o "${BODY}" -w '%{http_code}' -X "$1" "${ADMIN[@]}" "${BASE}$2" ${3:+--data "$3"}; }
expect() { [[ "$1" == "$2" ]] || { echo "body: $(cat "${BODY}")" >&2; fail "$3" "expected HTTP $2, got $1"; }; }
# body_has <js expression on b> <check> <what>
body_check() { node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); process.exit((0,eval)("(b)=>" + process.argv[2])(b) ? 0 : 1)' "${BODY}" "$1" || { echo "body: $(cat "${BODY}")" >&2; fail "$2" "$3"; }; }
no_secret_in() { for value in "${SECRET}" "${WRONG_SECRET}"; do if grep -qF "${value}" "$1"; then fail "$2" "a client secret is in $1"; fi; done; }

STUB_TOKEN_URL="${STUB_URL}/tenant/oauth2/v2.0/token"
STUB_METADATA="${STUB_URL}/v1/.well-known/openidconfiguration"
STUB_SERVICE="${STUB_URL}/teams/"
teams_patch() {
  # teams_patch <enabled> [extra json merged in]
  node -e '
const [enabled, extra] = process.argv.slice(1);
const t = { enabled: enabled === "true", appId: process.env.APP_ID, tenantId: process.env.TENANT_ID, tokenFile: "secrets/teams-app.secret",
  tokenUrl: process.env.STUB_TOKEN_URL, openIdMetadataUrl: process.env.STUB_METADATA, allowedServiceUrls: [process.env.STUB_SERVICE],
  ownerSenders: [process.env.OWNER_AAD], allowedSenders: [process.env.OWNER_AAD], queueDrainMs: 250, ...(extra ? JSON.parse(extra) : {}) };
console.log(JSON.stringify({ teams: t }));' "$@"
}
export APP_ID TENANT_ID STUB_TOKEN_URL STUB_METADATA STUB_SERVICE OWNER_AAD

# --- G1. Auth and the permission ---
test "$(curl -s -o /dev/null -w '%{http_code}' -X POST -H "Authorization: Bearer ${TEAMS_ADMIN_GATEWAY_TOKEN}" -H 'x-mindstone-user-role: admin' -H 'x-mindstone-user-id: smoke-admin' -H 'content-type: application/json' --data '{}' "${BASE}/admin/connectors/teams/test")" = "401" || fail G1 "the test route without the admin credential"
test "$(curl -s -o /dev/null -w '%{http_code}' -X POST --data '{}' "${BASE}/admin/connectors/teams/test")" = "401" || fail G1 "the test route without any token"
expect "$(call POST /admin/connectors/teams/test '{}')" 403 G1
body_check 'b.code === "advanced"' G1 "the 403 doesn't say advanced"
# Enabling Teams without the permission: 403 naming the fields (the existing default-deny rule).
expect "$(call PATCH /admin/config/channels "$(teams_patch true)")" 403 G1

expect "$(call POST /admin/permissions/advanced '{"enabled":true,"confirm":"enable advanced settings"}')" 200 G1

# --- G2. The write check on PATCH ---
expect "$(call POST /admin/connectors/teams/test '{}')" 409 G2  # nothing saved yet
expect "$(call PATCH /admin/config/channels "$(teams_patch true '{"allowedSenders":["0F0F0F0F-1111-2222-3333-444444444444"]}')")" 422 G2
body_check 'b.errors.some((e) => /allowedSenders/.test(e.error)) && !JSON.stringify(b).includes("0F0F0F0F")' G2 "the refusal names the field without the value"
expect "$(call PATCH /admin/config/channels "$(teams_patch true '{"appId":"not-a-guid"}')")" 422 G2
expect "$(call PATCH /admin/config/channels "$(teams_patch true '{"appIdEnv":"TEAMS_APP_ID"}')")" 422 G2
expect "$(call PATCH /admin/config/channels "$(teams_patch true '{"allowedServiceUrls":["https://example.com/teams/"]}')")" 422 G2
expect "$(call PATCH /admin/config/channels "$(teams_patch true '{"allowedSenders":["*"]}')")" 422 G2
node -e 'const c=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); process.exit(c.channels && c.channels.teams ? 1 : 0)' "${CONFIG}" || fail G2 "a refused patch was written"
# Off, an invalid section is stored with warnings (a broken section can always be turned off).
expect "$(call PATCH /admin/config/channels "$(teams_patch false '{"allowedSenders":["not-an-id"]}')")" 200 G2
body_check 'Array.isArray(b.warnings) && b.warnings.some((w) => /allowedSenders/.test(w))' G2 "no warning for an invalid section that is off"
grep -q '"reason":"teams_invalid"' "${AUDIT}" || fail G2 "the refusals are not audited"

# --- G3. The client secret ---
expect "$(call POST /admin/secrets/teams-app.secret "{\"value\":\"${SECRET}\"}")" 200 G3
no_secret_in "${BODY}" G3
expect "$(call PATCH /admin/config/channels "$(teams_patch true "{\"appPassword\":\"${SECRET}\"}")")" 400 G3
no_secret_in "${BODY}" G3
expect "$(call PATCH /admin/config/channels "$(teams_patch true)")" 200 G3
body_check 'b.restartRequired === true && b.changed.includes("channels.teams.enabled")' G3 "saving Teams doesn't ask for a restart"
expect "$(call GET /admin/config)" 200 G3
body_check '(t => t.appId === process.env.APP_ID && t.tenantId === process.env.TENANT_ID && t.tokenFile === "secrets/teams-app.secret" && t.enabled === true && t.allowedSenders[0] === process.env.OWNER_AAD)(b.config.channels.teams)' G3 "the saved settings don't read back"
no_secret_in "${BODY}" G3
grep -q '"action":"config_patched","section":"channels"' "${AUDIT}" || fail G3 "the save is not audited"

# --- G4. The test route ---
expect "$(call POST /admin/connectors/teams/test '{"x":1}')" 400 G4
expect "$(call POST /admin/connectors/teams/test '{}')" 200 G4
body_check 'b.test.ok === true && !/stub-bot-token/.test(JSON.stringify(b))' G4 "the test failed with the right secret, or echoed the token"
no_secret_in "${BODY}" G4
expect "$(call POST /admin/secrets/teams-app.secret "{\"value\":\"${WRONG_SECRET}\"}")" 200 G4
expect "$(call POST /admin/connectors/teams/test '{}')" 200 G4
body_check 'b.test.ok === false && /invalid_client/.test(b.test.detail)' G4 "a wrong secret passed the test"
no_secret_in "${BODY}" G4
expect "$(call POST /admin/secrets/teams-app.secret "{\"value\":\"${SECRET}\"}")" 200 G4
node -e 'const l=require("fs").readFileSync(process.argv[1],"utf8").trim().split("\n").map(JSON.parse).filter(e=>e.action==="connector_tested"); process.exit(l.length===2 && l[0].ok===true && l[1].ok===false && l.every(e=>e.userId==="smoke-admin"&&e.connector==="teams") ? 0 : 1)' "${AUDIT}" || fail G4 "the tests are not audited as connector_tested"

# --- G5. After a restart, the connector runs on the plain ids ---
stop_gateway
start_gateway
STATUS_FILE="${TEMP_RUNTIME}/mindstone/connectors/teams/status.json"
for _ in $(seq 1 60); do grep -q '"state": "running"' "${STATUS_FILE}" 2>/dev/null && break; sleep 0.25; done
grep -q '"state": "running"' "${STATUS_FILE}" || fail G5 "the connector didn't start on the plain app and tenant ids: $(cat "${STATUS_FILE}" 2>/dev/null)"
send() { # send <aad> <text> [jwt json]
  node -e '
const [aad, text, jwt] = process.argv.slice(1);
const activity = { type: "message", id: `act-${Math.random().toString(36).slice(2)}`, timestamp: new Date().toISOString(),
  serviceUrl: process.env.STUB_SERVICE, channelId: "msteams", from: { id: "29:user", name: "Smoke User", aadObjectId: aad },
  recipient: { id: `28:${process.env.APP_ID}`, name: "MindStone" },
  conversation: { id: `a:conv-${aad.slice(0, 8)}`, conversationType: "personal", tenantId: process.env.TENANT_ID },
  channelData: { tenant: { id: process.env.TENANT_ID } }, text };
console.log(JSON.stringify({ target: process.env.TARGET, activity, jwt: jwt ? JSON.parse(jwt) : {} }));' "$@" \
  | curl -s -X POST "${STUB_URL}/_test/send" -H 'content-type: application/json' --data @-
}
export TARGET="${BASE}/api/messages"
send "${OWNER_AAD}" "hello from the owner" | grep -q '"status":200' || fail G5 "the allowed sender's activity was not accepted"
send "${OTHER_AAD}" "hello from someone else" | grep -q '"status":200' || fail G5 "the other sender's activity was not acknowledged"
send "${OWNER_AAD}" "no token" '{"omit":true}' | grep -q '"status":401' || fail G5 "a request with no token was not refused"
for _ in $(seq 1 60); do curl -s "${STUB_URL}/_test/sent" | grep -q "conv-0f0f0f0f" && break; sleep 0.25; done
curl -s "${STUB_URL}/_test/sent" | grep -q "conv-0f0f0f0f" || fail G5 "the allowed sender got no reply"
curl -s "${STUB_URL}/_test/sent" | grep -q "conv-9e9e9e9e" && fail G5 "the other sender got a reply"
sleep 1.2 # rejected counts are written at most once a second
expect "$(call GET /admin/status)" 200 G5
body_check '(c => c && c.enabled === true && c.runtime.state === "running" && c.runtime.inboundCount === 2 && c.runtime.deniedCount === 1 && c.runtime.rejectedCount === 1 && c.runtime.lastRejectReason === "missing bearer token")((b.system.connectors || []).find((x) => x.connectorId === "teams"))' G5 "GET /admin/status doesn't show the counts"
no_secret_in "${BODY}" G5

# --- G6. Off is free; nothing secret anywhere ---
expect "$(call POST /admin/permissions/advanced '{"enabled":false}')" 200 G6
expect "$(call PATCH /admin/config/channels '{"teams":{"enabled":false}}')" 200 G6
expect "$(call PATCH /admin/config/channels '{"teams":{"enabled":true}}')" 403 G6
no_secret_in "${AUDIT}" G6
no_secret_in "${CONFIG}" G6
no_secret_in "${STATUS_FILE}" G6
stop_gateway
no_secret_in "${LOG_DIR}/gateway.log" G6

# --- G7. A hand-edited config with an id set both ways fails visibly at startup ---
export TEAMS_ADMIN_OTHER_APP_ID="22222222-2222-3333-4444-555555555555"
node -e '
const fs = require("fs"); const c = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
c.channels.teams = { ...c.channels.teams, enabled: true, appIdEnv: "TEAMS_ADMIN_OTHER_APP_ID" };
fs.writeFileSync(process.argv[1], JSON.stringify(c, null, 2) + "\n");' "${CONFIG}"
start_gateway
for _ in $(seq 1 60); do grep -q '"state": "error"' "${STATUS_FILE}" 2>/dev/null && break; sleep 0.25; done
grep -q 'set appId or appIdEnv/appIdFile, not both' "${STATUS_FILE}" || fail G7 "an app id set both ways didn't fail at startup: $(cat "${STATUS_FILE}")"
test "$(curl -s -o /dev/null -w '%{http_code}' -X POST "${BASE}/api/messages")" = "401" || fail G7 "/api/messages is served by a connector that failed to start"
stop_gateway

echo "Teams admin setup smoke test passed."
