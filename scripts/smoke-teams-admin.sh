#!/usr/bin/env bash
set -euo pipefail

# Microsoft Teams set up through the admin API (#405 part 1), the routes the Console uses. Non-live:
#   U1 the write check (teamsChannelConfigIssues): GUIDs, lower-case object ids, no "*", plain value or
#      ref (not both), allowedServiceUrls https on a documented Bot Connector host or a loopback stub
#   G1 auth: no admin credential is 401; the test route without the advanced-settings permission is 403
#   G2 PATCH channels.teams: invalid settings refused 422 while on (field names only, never the value),
#      stored with warnings while off; enabling still needs the permission (403); each host-only field
#      (the id and secret refs, openIdMetadataUrl) refused by the Teams host-only rule, as a host setting
#   G3 the client secret: POST /admin/secrets only, never echoed; a plain value in a patch is 400;
#      GET /admin/config shows the app and tenant ids, the tokenFile reference and never the secret
#   G4 POST /admin/connectors/teams/test: a real client-credentials request to the stub's token endpoint;
#      ok with the right secret, refused (invalid_client) with a wrong one, neither the secret nor the token in
#      the answer; audited as connector_tested
#   G5 after a restart the connector runs on the plain app and tenant ids: an allowed sender is answered,
#      another sender denied, a request with no token rejected, and GET /admin/status shows the counts
#   G6 turning it off is free; nothing secret in config answers, the audit log, the gateway log or status
#   G7 a hand-edited config naming an id both ways fails visibly at startup and serves no route (the 401 on
#      /api/messages is then the gateway's own, not the connector's)
#   #415 review: a section with no `enabled` key is on; a stored problem in a field this write doesn't change is a
#   warning, not a refusal; the app id is used in lower case (saved in upper case, Test and replies still work); Test
#   asks the token endpoint every time (never a cached token) and is rate-limited (429); a secret value in Test's
#   detail is masked. Where the secret may go and which secret may be read: smoke-teams-secret-refs.sh.
#   The stub stands in for Microsoft only because this script sets MINDSTONE_TEAMS_ALLOW_STUB=1 for the gateway.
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
APP_ID="1111abcd-2222-3333-4444-5555deadbeef"
TENANT_ID="aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
SECRET="teams-admin-secret-${RAND}"
WRONG_SECRET="teams-admin-wrong-${RAND}"
OWNER_AAD="0f0f0f0f-1111-2222-3333-444444444444"
OTHER_AAD="9e9e9e9e-5555-6666-7777-888888888888"
APP_ID_UPPER="$(printf '%s' "${APP_ID}" | tr 'a-f' 'A-F')"
export STUB_PORT STUB_TEAMS_PORT="${STUB_PORT}" STUB_TEAMS_APP_ID="${APP_ID}" STUB_TEAMS_APP_PASSWORD="${SECRET}"
# The local stub may stand in for Microsoft only with this flag in the gateway's own environment.
export MINDSTONE_TEAMS_ALLOW_STUB=1

cd "${PROJECT_ROOT}"
echo "== Teams admin setup smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >"${LOG_DIR}/init.log"
CONFIG="${TEMP_RUNTIME}/mindstone/config.json"
AUDIT="${TEMP_RUNTIME}/mindstone/admin/audit.jsonl"

# --- U1. The write check ---
MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" npx tsx -e '
import assert from "node:assert/strict";
import { teamsChannelConfigIssues as check, teamsChannelConfigProblems as problems, teamsHostOnlyChanges as hostOnly, isDocumentedTeamsServiceUrl as documented } from "'"${PROJECT_ROOT}"'/packages/mindstone-gateway/src/connectors/teams.ts";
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
for (const url of ["https://smba.trafficmanager.net/teams/", "https://smba.trafficmanager.net/", "https://smba.infra.gcc.teams.microsoft.com/teams", "http://127.0.0.1:19892/teams/", "http://localhost:1/teams/"]) {
  assert.ok(documented(url), `${url} refused`);
}
// GCC High and DoD are not supported yet (#415 review): their hosts are not accepted.
for (const url of ["https://smba.infra.gov.teams.microsoft.us/teams", "https://smba.infra.dod.teams.microsoft.us/teams"]) assert.ok(!documented(url), `${url} accepted`);
// A loopback stub only with the stub flag.
delete process.env.MINDSTONE_TEAMS_ALLOW_STUB;
for (const url of ["http://127.0.0.1:19892/teams/", "http://localhost:1/teams/", "https://[::1]:8443/"]) assert.ok(!documented(url), `${url} accepted without the stub flag`);
process.env.MINDSTONE_TEAMS_ALLOW_STUB = "1";
assert.deepEqual(check({ ...ok, allowedServiceUrls: ["https://smba.trafficmanager.net/teams/", "https://smba.infra.gcc.teams.microsoft.com/teams"] }), []);
// #415 review: every field the connector reads is checked, and missing ones too.
fails({ toolSenders: ["*"] }, "a wildcard tool sender");
fails({ pairedSenders: ["Someone"] }, "a non-GUID paired sender");
fails({ appId: undefined }, "no app id at all");
fails({ tenantId: undefined }, "no tenant id at all");
fails({ tokenFile: undefined }, "no client secret at all");
fails({ openIdMetadataUrl: "https://keys.example/meta" }, "signing keys from another host");
const T = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee";
assert.deepEqual(check({ ...ok, tokenUrl: `https://login.microsoftonline.com/${T}/oauth2/v2.0/token` }), [], "the tenant Entra token endpoint");
// GCC High and DoD are not supported yet: their Entra token host is not accepted either.
fails({ tokenUrl: `https://login.microsoftonline.us/${T}/oauth2/v2.0/token` }, "the US Government Entra token endpoint");
for (const url of [`https://login.microsoftonline.com.example/${T}/oauth2/v2.0/token`, `https://login.microsoftonline.com/bbbbbbbb-bbbb-cccc-dddd-eeeeeeeeeeee/oauth2/v2.0/token`, `https://login.microsoftonline.com:8443/${T}/oauth2/v2.0/token`,
  `https://login.microsoftonline.com/${T}/oauth2/v2.0/token?x=1`, `http://login.microsoftonline.com/${T}/oauth2/v2.0/token`, `https://example.com/${T}/oauth2/v2.0/token`, "https://169.254.169.254/latest", 42]) {
  fails({ tokenUrl: url }, `tokenUrl ${url}`);
}
delete process.env.MINDSTONE_TEAMS_ALLOW_STUB;
fails({ tokenUrl: "http://127.0.0.1:1/t" }, "a loopback tokenUrl without the stub flag");
fails({ openIdMetadataUrl: "http://127.0.0.1:1/meta" }, "a loopback openIdMetadataUrl without the stub flag");
process.env.MINDSTONE_TEAMS_ALLOW_STUB = "1";
assert.deepEqual(check({ ...ok, tokenUrl: "http://127.0.0.1:1/t" }), [], "a loopback tokenUrl with the stub flag");
// A service URL with a path is advice (replies from other regions would be refused), never a refusal.
const pathed = problems({ ...ok, allowedServiceUrls: ["https://smba.trafficmanager.net/teams/"] });
assert.ok(pathed.length === 1 && pathed[0].warning === true && /root/.test(pathed[0].error), "a service URL with a path: " + JSON.stringify(pathed));
assert.deepEqual(problems({ ...ok, allowedServiceUrls: ["https://smba.trafficmanager.net/"] }), [], "a host root");
// Host-only fields: any new value is refused, except the Teams secret own stored file; removing one is allowed.
assert.deepEqual(hostOnly({}, { tokenFile: "secrets/teams-app.secret" }), []);
assert.deepEqual(hostOnly({}, { tokenFile: "secrets/other.secret", tokenEnv: "X", openIdMetadataUrl: "https://login.botframework.com/v1/.well-known/openidconfiguration" }), ["tokenEnv", "tokenFile", "openIdMetadataUrl"]);
assert.deepEqual(hostOnly({ tokenEnv: "X" }, { tokenEnv: "X" }), [], "unchanged");
assert.deepEqual(hostOnly({ tokenEnv: "X" }, { tokenEnv: null }), [], "removed");
assert.deepEqual(hostOnly({}, { appIdFile: "/etc/hosts", tenantIdEnv: "HOME" }), ["appIdFile", "tenantIdEnv"], "the id refs");
assert.deepEqual(hostOnly({ appIdEnv: "A" }, { appIdEnv: null, appIdFile: null, tenantIdEnv: null, tenantIdFile: null }), [], "the card clears the id refs");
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
const t = { enabled: enabled === "true", appId: process.env.APP_ID, tenantId: process.env.TENANT_ID, tokenFile: "secrets/teams-app.secret", allowedServiceUrls: [process.env.STUB_SERVICE],
  ownerSenders: [process.env.OWNER_AAD], allowedSenders: [process.env.OWNER_AAD], queueDrainMs: 250, ...(extra ? JSON.parse(extra) : {}) };
console.log(JSON.stringify({ teams: t }));' "$@"
}
export APP_ID TENANT_ID STUB_TOKEN_URL STUB_METADATA STUB_SERVICE OWNER_AAD APP_ID_UPPER
# The stub's token and signing-key URLs are host settings (an admin write can't set openIdMetadataUrl): written to
# the config file here, as the gateway host would.
host_stub_urls() {
  node -e 'const fs=require("fs"); const c=JSON.parse(fs.readFileSync(process.argv[1],"utf8")); c.channels.teams={ ...(c.channels.teams||{}), tokenUrl: process.env.STUB_TOKEN_URL, openIdMetadataUrl: process.env.STUB_METADATA }; fs.writeFileSync(process.argv[1], JSON.stringify(c,null,2)+"\n");' "${CONFIG}"
}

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
# Each host-only field is refused by the Teams host-only rule first (#415 review), as a host setting: not as a
# validation problem such as "set appId or appIdEnv, not both" (which would tell the Admin to drop appId), and not
# only by the general connector check that runs after it (#574, #620 review).
for field in appIdEnv appIdFile tenantIdEnv tenantIdFile tokenEnv tokenFile openIdMetadataUrl; do
  case "${field}" in
    *Env) value="TEAMS_ADMIN_HOST_ONLY_VALUE"; want="set on the gateway host" ;;
    tokenFile) value="secrets/other.secret"; want="set on the gateway host (from the Console, only secrets/teams-app.secret)" ;;
    *File) value="secrets/teams-ids.secret"; want="set on the gateway host" ;;
    *) value="${STUB_METADATA}"; want="set on the gateway host" ;;
  esac
  expect "$(call PATCH /admin/config/channels "$(teams_patch true "{\"${field}\":\"${value}\"}")")" 422 "G2 ${field}"
  FIELD="${field}" WANT="${want}" body_check 'b.error.startsWith("where the Teams client secret and ids are read from") && b.errors.some((e) => e.path === "channels.teams." + process.env.FIELD && e.error === process.env.WANT)' G2 "channels.teams.${field} from the Console isn't refused by the Teams host-only rule"
done
expect "$(call PATCH /admin/config/channels "$(teams_patch true '{"allowedServiceUrls":["https://example.com/teams/"]}')")" 422 G2
expect "$(call PATCH /admin/config/channels "$(teams_patch true '{"allowedSenders":["*"]}')")" 422 G2
# A section with no enabled key is on, as the connector reads it: an invalid one is refused, not stored with warnings.
expect "$(call PATCH /admin/config/channels '{"teams":{"appId":"not-a-guid","tenantId":"aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee","tokenFile":"secrets/teams-app.secret"}}')" 422 G2
# The stub's URLs through the API: openIdMetadataUrl is a host setting, refused on or off.
expect "$(call PATCH /admin/config/channels "$(teams_patch false "{\"openIdMetadataUrl\":\"${STUB_METADATA}\"}")")" 422 G2
body_check 'b.errors.some((e) => e.path === "channels.teams.openIdMetadataUrl")' G2 "the host-only refusal doesn't name the field"
node -e 'const c=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); process.exit(c.channels && c.channels.teams ? 1 : 0)' "${CONFIG}" || fail G2 "a refused patch was written"
# Off, an invalid section is stored with warnings (a broken section can always be turned off).
expect "$(call PATCH /admin/config/channels "$(teams_patch false '{"allowedSenders":["not-an-id"]}')")" 200 G2
body_check 'Array.isArray(b.warnings) && b.warnings.some((w) => /allowedSenders/.test(w))' G2 "no warning for an invalid section that is off"
grep -q '"reason":"teams_invalid"' "${AUDIT}" || fail G2 "the refusals are not audited"
host_stub_urls

# --- G3. The client secret ---
expect "$(call POST /admin/secrets/teams-app.secret "{\"value\":\"${SECRET}\"}")" 200 G3
no_secret_in "${BODY}" G3
expect "$(call PATCH /admin/config/channels "$(teams_patch true "{\"appPassword\":\"${SECRET}\"}")")" 400 G3
no_secret_in "${BODY}" G3
# The app id saved in upper case: the connector uses it in lower case (Test, the token audience).
expect "$(call PATCH /admin/config/channels "$(teams_patch true "{\"appId\":\"${APP_ID_UPPER}\"}")")" 200 G3
body_check 'b.restartRequired === true && b.changed.includes("channels.teams.enabled")' G3 "saving Teams doesn't ask for a restart"
expect "$(call GET /admin/config)" 200 G3
body_check '(t => t.appId === process.env.APP_ID_UPPER && t.tenantId === process.env.TENANT_ID && t.tokenFile === "secrets/teams-app.secret" && t.enabled === true && t.allowedSenders[0] === process.env.OWNER_AAD)(b.config.channels.teams)' G3 "the saved settings don't read back"
no_secret_in "${BODY}" G3
grep -q '"action":"config_patched","section":"channels"' "${AUDIT}" || fail G3 "the save is not audited"
# A stored problem in a field this write doesn't change (here a hand-edited bad toolSenders entry) doesn't block
# narrowing allowedSenders: it comes back as a warning.
node -e 'const fs=require("fs"); const c=JSON.parse(fs.readFileSync(process.argv[1],"utf8")); c.channels.teams.toolSenders=["not-an-id"]; fs.writeFileSync(process.argv[1], JSON.stringify(c,null,2)+"\n");' "${CONFIG}"
wider="$(node -e 'console.log(JSON.stringify({ teams: { allowedSenders: [process.env.OWNER_AAD, process.argv[1]] } }))' "${OTHER_AAD}")"
narrower="$(node -e 'console.log(JSON.stringify({ teams: { allowedSenders: [process.env.OWNER_AAD] } }))')"
expect "$(call PATCH /admin/config/channels "${wider}")" 200 G3
expect "$(call PATCH /admin/config/channels "${narrower}")" 200 G3
body_check 'Array.isArray(b.warnings) && b.warnings.some((w) => /toolSenders/.test(w))' G3 "the stored problem isn't a warning"
# The same problem in a field the write changes is refused.
expect "$(call PATCH /admin/config/channels '{"teams":{"toolSenders":["still-not-an-id"]}}')" 422 G3
node -e 'const fs=require("fs"); const c=JSON.parse(fs.readFileSync(process.argv[1],"utf8")); delete c.channels.teams.toolSenders; fs.writeFileSync(process.argv[1], JSON.stringify(c,null,2)+"\n");' "${CONFIG}"
# A field and the settings that supply it count as one: with the secret set on the host (tokenEnv) and no tokenFile,
# removing tokenEnv while Teams is on leaves no secret, and is refused naming it.
node -e 'const fs=require("fs"); const c=JSON.parse(fs.readFileSync(process.argv[1],"utf8")); delete c.channels.teams.tokenFile; c.channels.teams.tokenEnv="TEAMS_ADMIN_HOST_SECRET"; fs.writeFileSync(process.argv[1], JSON.stringify(c,null,2)+"\n");' "${CONFIG}"
expect "$(call PATCH /admin/config/channels '{"teams":{"tokenEnv":null}}')" 422 G3
body_check 'b.errors.some((e) => e.path === "channels.teams.tokenFile")' G3 "removing the host secret ref isn't refused as a missing secret"
node -e 'const fs=require("fs"); const c=JSON.parse(fs.readFileSync(process.argv[1],"utf8")); delete c.channels.teams.tokenEnv; c.channels.teams.tokenFile="secrets/teams-app.secret"; fs.writeFileSync(process.argv[1], JSON.stringify(c,null,2)+"\n");' "${CONFIG}"
# A stored tokenUrl that isn't allowed doesn't block a save that leaves it alone (here, an unrelated change); only a
# save that changes it is refused for it.
node -e 'const fs=require("fs"); const c=JSON.parse(fs.readFileSync(process.argv[1],"utf8")); c.channels.teams.tokenUrl="https://other.example/t"; fs.writeFileSync(process.argv[1], JSON.stringify(c,null,2)+"\n");' "${CONFIG}"
expect "$(call PATCH /admin/config/channels "${wider}")" 200 G3
expect "$(call PATCH /admin/config/channels '{"teams":{"tokenUrl":"https://other.example/u"}}')" 422 G3
expect "$(call PATCH /admin/config/channels "${narrower}")" 200 G3
# tokenUrl names the tenant: with Teams on and the tenant's own Entra tokenUrl stored, a write that changes the tenant
# makes it wrong, and is refused naming tokenUrl (#415 review, round 3), while leaving the tenant alone saves.
node -e 'const fs=require("fs"); const c=JSON.parse(fs.readFileSync(process.argv[1],"utf8")); c.channels.teams.tokenUrl="https://login.microsoftonline.com/"+process.env.TENANT_ID+"/oauth2/v2.0/token"; fs.writeFileSync(process.argv[1], JSON.stringify(c,null,2)+"\n");' "${CONFIG}"
expect "$(call PATCH /admin/config/channels "${wider}")" 200 G3
expect "$(call PATCH /admin/config/channels '{"teams":{"tenantId":"bbbbbbbb-cccc-dddd-eeee-ffffffffffff"}}')" 422 G3
body_check 'b.errors.some((e) => e.path === "channels.teams.tokenUrl")' G3 "a tenant change that makes the stored tokenUrl wrong isn't refused naming tokenUrl"
expect "$(call PATCH /admin/config/channels "${narrower}")" 200 G3
# The on-or-off tokenUrl rule stays "this write changes tokenUrl itself": turning Teams off in the same write as a
# tenant change saves, with tokenUrl as a warning (a broken section can always be turned off); putting the tenant
# back while turning Teams on again saves.
expect "$(call PATCH /admin/config/channels '{"teams":{"enabled":false,"tenantId":"bbbbbbbb-cccc-dddd-eeee-ffffffffffff"}}')" 200 G3
body_check 'Array.isArray(b.warnings) && b.warnings.some((w) => /tokenUrl/.test(w))' G3 "a tenant change with Teams turned off isn't a tokenUrl warning"
expect "$(call PATCH /admin/config/channels "$(node -e 'console.log(JSON.stringify({ teams: { enabled: true, tenantId: process.env.TENANT_ID } }))')")" 200 G3
host_stub_urls

# --- G4. The test route ---
expect "$(call POST /admin/connectors/teams/test '{"x":1}')" 400 G4
expect "$(call POST /admin/connectors/teams/test '{}')" 200 G4
body_check 'b.test.ok === true && !/stub-bot-token/.test(JSON.stringify(b))' G4 "the test failed with the right secret, or echoed the token"
no_secret_in "${BODY}" G4
expect "$(call POST /admin/secrets/teams-app.secret "{\"value\":\"${WRONG_SECRET}\"}")" 200 G4
expect "$(call POST /admin/connectors/teams/test '{}')" 200 G4
body_check 'b.test.ok === false && /invalid_client/.test(b.test.detail)' G4 "a wrong secret passed the test"
no_secret_in "${BODY}" G4
# A secret value that shows up in what Test answers is masked (here a stored secret that equals the endpoint's error code).
expect "$(call POST /admin/secrets/teams-app.secret '{"value":"invalid_client"}')" 200 G4
expect "$(call POST /admin/connectors/teams/test '{}')" 200 G4
body_check 'b.test.ok === false && b.test.detail.includes("(***)") && !b.test.detail.includes("invalid_client")' G4 "a secret value in Test's detail is not masked"
expect "$(call POST /admin/secrets/teams-app.secret "{\"value\":\"${SECRET}\"}")" 200 G4
node -e 'const l=require("fs").readFileSync(process.argv[1],"utf8").trim().split("\n").map(JSON.parse).filter(e=>e.action==="connector_tested"); process.exit(l.length===3 && l[0].ok===true && l[1].ok===false && l.every(e=>e.userId==="smoke-admin"&&e.connector==="teams"&&e.tokenHost===`127.0.0.1:${process.env.STUB_PORT}`) ? 0 : 1)' "${AUDIT}" || fail G4 "the tests are not audited as connector_tested with the token host"
# Test asks the token endpoint every time: two passing tests are two token requests, never a cached token
# (a secret revoked since would otherwise still pass).
before="$(curl -s "${STUB_URL}/_test/stats" | node -e 'process.stdin.on("data",(d)=>console.log(JSON.parse(d).tokenRequests))')"
expect "$(call POST /admin/connectors/teams/test '{}')" 200 G4
body_check 'b.test.ok === true' G4 "the test failed with the right secret"
expect "$(call POST /admin/connectors/teams/test '{}')" 200 G4
after="$(curl -s "${STUB_URL}/_test/stats" | node -e 'process.stdin.on("data",(d)=>console.log(JSON.parse(d).tokenRequests))')"
[[ "$((after - before))" == 2 ]] || fail G4 "two tests made $((after - before)) token requests (a cached token passed)"

# --- G5. After a restart, the connector runs on the plain ids ---
stop_gateway
start_gateway
# Test is rate-limited (5 a minute, counted since the gateway started): the 6th is 429 and asks nothing.
for i in 1 2 3 4 5; do expect "$(call POST /admin/connectors/teams/test '{}')" 200 "G5 test ${i} of 5"; done
before="$(curl -s "${STUB_URL}/_test/stats" | node -e 'process.stdin.on("data",(d)=>console.log(JSON.parse(d).tokenRequests))')"
expect "$(call POST /admin/connectors/teams/test '{}')" 429 G5
after="$(curl -s "${STUB_URL}/_test/stats" | node -e 'process.stdin.on("data",(d)=>console.log(JSON.parse(d).tokenRequests))')"
[[ "${after}" == "${before}" ]] || fail G5 "a rate-limited test still asked the token endpoint"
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
# Test never leaves its token for the connector: after the tests above, the reply below asks for its own token.
before_reply="$(curl -s "${STUB_URL}/_test/stats" | node -e 'process.stdin.on("data",(d)=>console.log(JSON.parse(d).tokenRequests))')"
send "${OWNER_AAD}" "hello from the owner" | grep -q '"status":200' || fail G5 "the allowed sender's activity was not accepted"
send "${OTHER_AAD}" "hello from someone else" | grep -q '"status":200' || fail G5 "the other sender's activity was not acknowledged"
send "${OWNER_AAD}" "no token" '{"omit":true}' | grep -q '"status":401' || fail G5 "a request with no token was not refused"
for _ in $(seq 1 60); do curl -s "${STUB_URL}/_test/sent" | grep -q "conv-0f0f0f0f" && break; sleep 0.25; done
curl -s "${STUB_URL}/_test/sent" | grep -q "conv-0f0f0f0f" || fail G5 "the allowed sender got no reply"
after_reply="$(curl -s "${STUB_URL}/_test/stats" | node -e 'process.stdin.on("data",(d)=>console.log(JSON.parse(d).tokenRequests))')"
[[ "$((after_reply - before_reply))" == 1 ]] || fail G5 "the reply asked for $((after_reply - before_reply)) tokens (Test's token was kept for the connector)"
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
# Both the gateway's auth and a running connector answer 401 here; the body tells them apart.
test "$(curl -s -o "${BODY}" -w '%{http_code}' -X POST "${BASE}/api/messages")" = "401" || fail G7 "/api/messages didn't answer 401"
body_check 'b.ok === false && b.error !== "unauthorized"' G7 "/api/messages is served by a connector that failed to start"
stop_gateway

echo "Teams admin setup smoke test passed."
