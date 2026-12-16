#!/usr/bin/env bash
set -euo pipefail

# Connector service URLs and credential settings (GHSA-95v5-rhf2-g45c).
# Non-live: a local listener records every request; no outside host is contacted. E1 units; E2 admin writes;
# E3 host config without the stub flag; E4 with MINDSTONE_CONNECTOR_ALLOW_STUB=1.
# Binds gateway port base+90 and listener port base+85; serialize per smoke protocol.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-endpoints.XXXXXX")"
LOG_DIR="${TEMP_RUNTIME}/logs"
mkdir -p "${LOG_DIR}"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 90))"
LISTENER_PORT="$((SMOKE_PORT_BASE + 85))"
BASE="http://127.0.0.1:${GATEWAY_PORT}"
LISTENER="http://127.0.0.1:${LISTENER_PORT}"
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
export ENDPOINTS_GATEWAY_TOKEN="endpoints-gateway-${RAND}"
export ENDPOINTS_ADMIN_TOKEN="endpoints-admin-${RAND}"
export ENDPOINTS_REFRESH="endpoints-refresh-${RAND}"
export ENDPOINTS_CLIENT_ID="endpoints-client-id-${RAND}"
export ENDPOINTS_CLIENT_SECRET="endpoints-client-secret-${RAND}"
export ENDPOINTS_TELEGRAM="endpoints-telegram-${RAND}"
export ENDPOINTS_SLACK="xoxb-endpoints-slack-${RAND}"
export ENDPOINTS_DISCORD="endpoints-discord-${RAND}"
export ENDPOINTS_APP="xapp-endpoints-app-${RAND}"
unset MINDSTONE_CONNECTOR_ALLOW_STUB

cd "${PROJECT_ROOT}"
echo "== Connector endpoints smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >"${LOG_DIR}/init.log"
CONFIG="${TEMP_RUNTIME}/mindstone/config.json"
DATA="${TEMP_RUNTIME}/mindstone"

# --- E1. Units ---
node --input-type=module - "${PROJECT_ROOT}" <<'NODE' || fail E1 "units"
import assert from "node:assert/strict";
const root = process.argv[2];
const { connectorEndpointProblem: problem, connectorWriteProblems: writes } = await import(`${root}/packages/mindstone-gateway/dist/connectors/endpoints.js`);
const ok = (id, field, value) => assert.equal(problem(id, field, value), undefined, `${id}.${field} ${value} refused`);
const no = (id, field, value) => assert.ok(problem(id, field, value), `${id}.${field} ${value} accepted`);
for (const [id, field, url] of [["email", "apiBaseUrl", "https://gmail.googleapis.com"], ["email", "tokenUrl", "https://oauth2.googleapis.com/token"], ["calendar", "apiBaseUrl", "https://www.googleapis.com/"], ["calendar", "tokenUrl", "https://oauth2.googleapis.com/token"], ["telegram", "apiBaseUrl", "https://api.telegram.org"], ["slack", "apiBaseUrl", "https://slack.com/api"], ["discord", "apiBaseUrl", "https://discord.com/api/v10/"]]) {
  ok(id, field, url);
  ok(id, field, undefined);
  for (const bad of [url.replace("https://", "http://"), url.replace("https://", "https://u:p@"), url.replace(/(\.com|\.org)/, "$1:8443"), `${url.replace(/\/$/, "")}?x=1`, url.replace(/(\.com|\.org)/, "$1.example"), "https://other.example/x", "https://169.254.169.254/", "http://127.0.0.1:1/x", 42]) no(id, field, bad);
}
no("email", "apiBaseUrl", "https://www.googleapis.com");
no("calendar", "apiBaseUrl", "https://gmail.googleapis.com");
no("slack", "apiBaseUrl", "https://slack.com/other");
process.env.MINDSTONE_CONNECTOR_ALLOW_STUB = "1";
ok("email", "tokenUrl", "http://127.0.0.1:1/token");
ok("telegram", "apiBaseUrl", "http://localhost:9/");
no("email", "tokenUrl", "https://other.example/token");
delete process.env.MINDSTONE_CONNECTOR_ALLOW_STUB;
assert.deepEqual(writes("telegram", {}, { tokenFile: "secrets/telegram-bot.token", tokenEnv: null, enabled: true }), []);
assert.deepEqual(writes("slack", {}, { tokenFile: "secrets/slack-bot.token", appTokenFile: "secrets/slack-app.token" }), []);
assert.deepEqual(writes("telegram", { tokenEnv: "X" }, { tokenEnv: "X" }), [], "unchanged");
assert.deepEqual(writes("teams", {}, { tokenEnv: "X", tokenUrl: "https://other.example/t", appIdFile: "/etc/hosts" }).map((p) => p.path).sort(), ["channels.teams.appIdFile", "channels.teams.tokenEnv", "channels.teams.tokenUrl"], "Teams follows the same rules");
assert.deepEqual(writes("teams", {}, { tokenFile: "secrets/teams-app.secret" }), [], "Teams' own stored secret");
assert.deepEqual(writes("synapse", {}, { tokenFile: "secrets/teams-app.secret" }).map((p) => p.path), ["channels.synapse.tokenFile"], "another connector's Console token file");
assert.deepEqual(writes("email", {}, { tokenEnv: "A", clientIdFile: "secrets/b", clientSecretEnv: "C", tokenUrl: "https://other.example/t" }).map((p) => p.path).sort(),
  ["channels.email.clientIdFile", "channels.email.clientSecretEnv", "channels.email.tokenEnv", "channels.email.tokenUrl"]);
assert.deepEqual(writes("telegram", {}, { tokenFile: "secrets/other.token" }).map((p) => p.path), ["channels.telegram.tokenFile"]);
assert.deepEqual(writes("synapse", {}, { baseUrl: "https://synapse.example" }).map((p) => p.path), ["channels.synapse.baseUrl"]);
assert.deepEqual(writes("loopback", {}, { spoolDir: "/tmp" }).map((p) => p.path), ["channels.loopback.spoolDir"]);
assert.ok(!JSON.stringify(writes("email", {}, { clientSecretEnv: "SOME_SECRET_NAME" })).includes("SOME_SECRET_NAME"), "a problem quotes the value");
// The host-only key list is the Console proxy's too: it must equal the committed copy of the Console's list, so a
// change on either side fails here (or in the Console's test) until both agree.
const { CONNECTOR_HOST_ONLY_KEYS } = await import(`${root}/packages/mindstone-gateway/dist/connectors/endpoints.js`);
const consoleCopy = JSON.parse((await import("node:fs")).readFileSync(`${root}/scripts/fixtures/console-host-only-keys.json`, "utf8"));
assert.deepEqual(JSON.parse(JSON.stringify(CONNECTOR_HOST_ONLY_KEYS)), consoleCopy, "the gateway's host-only keys differ from the Console proxy's (scripts/fixtures/console-host-only-keys.json)");
// Every host-only setting is refused for any connector but Teams, whatever its value (even the service's own URL).
for (const key of ["apiBaseUrl", "baseUrl", "openIdMetadataUrl", "spoolDir", "tokenUrl", "signingSecretEnv", "anyFile"]) {
  assert.deepEqual(writes("discord", {}, { [key]: "https://discord.com/api/v10" }).map((p) => p.path), [`channels.discord.${key}`], key);
}
// A channel named like an Object.prototype key is an ordinary channel, never a crash.
for (const id of ["toString", "__proto__", "constructor", "hasOwnProperty"]) {
  assert.doesNotThrow(() => writes(id, {}, { enabled: false, apiBaseUrl: "https://x.example", tokenEnv: "X" }), id);
  assert.equal(problem(id, "apiBaseUrl", "https://x.example"), undefined, `${id} has no endpoint rule`);
}
// Each Google endpoint is checked on its own when the connector is built (no request is made either way).
const { gmailProviderFromContext } = await import(`${root}/packages/mindstone-gateway/dist/connectors/email.js`);
const { calendarProviderFromContext } = await import(`${root}/packages/mindstone-gateway/dist/connectors/calendar.js`);
process.env.UNIT_CLIENT_ID = "unit-client-id";
process.env.UNIT_CLIENT_SECRET = "unit-client-secret";
const refs = { clientIdEnv: "UNIT_CLIENT_ID", clientSecretEnv: "UNIT_CLIENT_SECRET" };
for (const [label, build] of [["email", gmailProviderFromContext], ["calendar", calendarProviderFromContext]]) {
  const ctx = (extra) => ({ config: {}, channelConfig: { ...refs, ...extra }, credential: "unit-refresh" });
  assert.doesNotThrow(() => build(ctx({})), `${label} with the defaults`);
  assert.throws(() => build(ctx({ tokenUrl: "https://other.example/token" })), /tokenUrl may only be/, `${label} tokenUrl`);
  assert.throws(() => build(ctx({ apiBaseUrl: "https://other.example" })), /apiBaseUrl may only be/, `${label} apiBaseUrl`);
}
// GovSlack's documented API host is allowed for Slack; another path on it is not.
assert.equal(problem("slack", "apiBaseUrl", "https://slack-gov.com/api"), undefined, "GovSlack's API");
assert.ok(problem("slack", "apiBaseUrl", "https://slack-gov.com/other"), "another path on GovSlack");
assert.ok(problem("telegram", "apiBaseUrl", "https://slack-gov.com/api"), "GovSlack's host for another connector");
// Operator-only extra endpoints, read from the gateway's environment only: each entry checked, bad ones ignored by
// place and reason, an allowed one matched exactly (host, port and path).
const { connectorExtraEndpoints: extra } = await import(`${root}/packages/mindstone-gateway/dist/connectors/endpoints.js`);
const extraEnv = { MINDSTONE_CONNECTOR_EXTRA_HOSTS: "telegram=https://bot-api.internal.example:8081, slack.apiBaseUrl=https://u:p@x.example/api bogus telegram=http://bot-api.internal.example/x email.tokenUrl=https://tok.internal.example/t?x=1 discord=http://127.0.0.1:9/api telegram.apiBaseUrl.x=https://more.internal.example" };
const parsedExtra = extra(extraEnv);
assert.deepEqual(parsedExtra.allowed.map((e) => `${e.connectorId}.${e.field}=${e.url.href}`), ["telegram.apiBaseUrl=https://bot-api.internal.example:8081/", "discord.apiBaseUrl=http://127.0.0.1:9/api"], "the allowed extra endpoints");
assert.deepEqual(parsedExtra.problems.map((p) => p.index), [2, 3, 4, 5, 7], "the ignored entries' places (one naming more than a connector and a setting among them)");
assert.ok(!JSON.stringify(parsedExtra.problems).includes("u:p"), "an ignored entry's text is never kept");
assert.deepEqual(extra({}), { allowed: [], problems: [] }, "unset");
process.env.MINDSTONE_CONNECTOR_EXTRA_HOSTS = extraEnv.MINDSTONE_CONNECTOR_EXTRA_HOSTS;
assert.equal(problem("telegram", "apiBaseUrl", "https://bot-api.internal.example:8081"), undefined, "an extra endpoint");
assert.ok(problem("telegram", "apiBaseUrl", "https://bot-api.internal.example"), "the extra endpoint's host on another port");
assert.ok(problem("telegram", "apiBaseUrl", "https://bot-api.internal.example:8081/other"), "the extra endpoint's host on another path");
assert.ok(problem("slack", "apiBaseUrl", "https://x.example/api"), "an ignored entry allows nothing");
assert.ok(problem("email", "apiBaseUrl", "https://bot-api.internal.example:8081"), "an extra endpoint is the named connector's only");
assert.ok(problem("telegram", "apiBaseUrl", "https://more.internal.example"), "an entry naming more than a connector and a setting allows nothing");
// The admin API never sets it: the endpoint setting stays host-only, extra or not.
assert.deepEqual(writes("telegram", {}, { apiBaseUrl: "https://bot-api.internal.example:8081" }).map((p) => p.path), ["channels.telegram.apiBaseUrl"], "an admin write of an extra endpoint");
delete process.env.MINDSTONE_CONNECTOR_EXTRA_HOSTS;
console.log("E1 ok");
NODE

export ADMIN_TOKEN_FILE="${TEMP_RUNTIME}/admin-token"
(umask 077; printf '%s\n' "${ENDPOINTS_ADMIN_TOKEN}" >"${ADMIN_TOKEN_FILE}")
node - "${CONFIG}" <<'NODE'
const { readFileSync, writeFileSync } = require("node:fs");
const configPath = process.argv[2];
const config = JSON.parse(readFileSync(configPath, "utf8"));
config.routing = { mode: "mock", defaultAgentId: "default", defaultModel: "mindstone/mock" };
config.gateway = { ...(config.gateway ?? {}), auth: { mode: "token", tokenEnv: "ENDPOINTS_GATEWAY_TOKEN" }, admin: { tokenFile: process.env.ADMIN_TOKEN_FILE } };
config.channels = {};
writeFileSync(configPath, `${JSON.stringify(config, null, 2)}\n`);
NODE

# The listener: a token endpoint that hands out a made-up access token, and an API that refuses everything else;
# every request is recorded (method, URL, headers, body).
cat >"${LOG_DIR}/listener.mjs" <<'JS'
import http from "node:http";
import fs from "node:fs";
http.createServer((req, res) => {
  let body = "";
  req.on("data", (chunk) => { body += chunk; });
  req.on("end", () => {
    fs.appendFileSync(process.env.REQUESTS, JSON.stringify({ method: req.method, url: req.url, headers: req.headers, body }) + "\n");
    if (req.url.endsWith("/token")) return res.writeHead(200, { "content-type": "application/json" }).end(JSON.stringify({ access_token: "listener-access-token", expires_in: 3600, token_type: "Bearer" }));
    res.writeHead(401, { "content-type": "application/json" }).end(JSON.stringify({ ok: false, error: "invalid_auth" }));
  });
}).listen(Number(process.env.LISTENER_PORT), "127.0.0.1");
JS
: >"${REQUESTS}"
REQUESTS="${REQUESTS}" LISTENER_PORT="${LISTENER_PORT}" node "${LOG_DIR}/listener.mjs" &
listener_pid=$!
for _ in $(seq 1 40); do curl -s "${LISTENER}/ready" >/dev/null 2>&1 && break; sleep 0.25; done

start_gateway() {
  ./scripts/start-gateway.sh >>"${LOG_DIR}/gateway.log" 2>&1 &
  gateway_pid=$!
  for _ in $(seq 1 40); do curl -s "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
  sleep 2 # connectors start in the background
}
stop_gateway() { kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; unset gateway_pid; }
ADMIN=(-H "Authorization: Bearer ${ENDPOINTS_GATEWAY_TOKEN}" -H "x-mindstone-admin-token: ${ENDPOINTS_ADMIN_TOKEN}" -H 'x-mindstone-user-role: admin' -H 'x-mindstone-user-id: smoke-admin' -H 'content-type: application/json')
BODY="${LOG_DIR}/body.json"
call() { curl -s -o "${BODY}" -w '%{http_code}' -X "$1" "${ADMIN[@]}" "${BASE}$2" ${3:+--data "$3"}; }
# nothing_sent <step>: the listener got no request carrying one of the run's credentials (or none at all with "any").
nothing_sent() {
  if [[ "${2:-}" == any && -s "${REQUESTS}" ]]; then fail "$1" "the listener got a request: $(head -c 300 "${REQUESTS}")"; fi
  # Every credential seen, each with the stand-ins that got it (never a value).
  local found="" value
  for value in "${ENDPOINTS_GATEWAY_TOKEN}" "${ENDPOINTS_ADMIN_TOKEN}"; do
    grep -qF "${value}" "${REQUESTS}" || continue
    found+="$(VALUE="${value}" node -e 'const lines=require("fs").readFileSync(process.argv[1],"utf8").trim().split("\n").map(JSON.parse); console.log([...new Set(lines.filter((l)=>JSON.stringify(l).includes(process.env.VALUE)).map((l)=>l.url.split("/")[1]))].join(", "))' "${REQUESTS}"), "
  done
  [[ -z "${found}" ]] || fail "$1" "the listener got a request carrying a gateway credential (at the stand-ins for: ${found%, })"
}
# sections <mode>: every connector's section, as JSON. mode refused: settings that must be refused (endpoints at the
# listener, a gateway credential as each one's secret); mode stub: endpoints at the listener with each one's own credentials.
sections() {
  node -e '
const [mode] = process.argv.slice(1);
const L = process.env.LISTENER;
const secret = mode === "refused" ? "ENDPOINTS_GATEWAY_TOKEN" : undefined;
const google = (id) => ({ enabled: true, tokenEnv: "ENDPOINTS_REFRESH", clientIdEnv: "ENDPOINTS_CLIENT_ID", clientSecretEnv: secret ?? "ENDPOINTS_CLIENT_SECRET", apiBaseUrl: `${L}/${id}`, tokenUrl: `${L}/${id}/token`, pollIntervalMs: 60000, allowedSenders: [] });
console.log(JSON.stringify({
  email: google("email"),
  calendar: google("calendar"),
  telegram: { enabled: true, tokenEnv: secret ?? "ENDPOINTS_TELEGRAM", apiBaseUrl: `${L}/telegram`, allowedSenders: [] },
  slack: { enabled: true, tokenEnv: secret ?? "ENDPOINTS_SLACK", appTokenEnv: "ENDPOINTS_APP", apiBaseUrl: `${L}/slack`, allowedSenders: [] },
  discord: { enabled: true, tokenEnv: secret ?? "ENDPOINTS_DISCORD", apiBaseUrl: `${L}/discord`, allowedSenders: [], allowedGuilds: [] },
  // Synapse is self-hosted, so its server address cannot be pinned: it is a host setting (refused in admin writes), and
  // its token file may not be a gateway credential. Only in the "refused" sections.
  ...(mode === "refused" ? { synapse: { enabled: true, baseUrl: `${L}/synapse`, tokenFile: process.env.ADMIN_TOKEN_FILE, handle: "endpoints-smoke", channels: ["general"], pollMs: 1000 } } : {}),
}));' "$@"
}
host_channels() { # host_channels <json>: written on the host (a hand edit)
  node -e 'const fs=require("fs"); const c=JSON.parse(fs.readFileSync(process.argv[1],"utf8")); c.channels=JSON.parse(process.argv[2]); fs.writeFileSync(process.argv[1], JSON.stringify(c,null,2)+"\n");' "${CONFIG}" "$1"
}
export LISTENER

# --- E2. Production: admin writes ---
start_gateway
REFUSED="$(sections refused)"
call POST /admin/permissions/advanced '{"enabled":true,"confirm":"enable advanced settings"}' >/dev/null
# All five at once, with the permission: then a restart, so whatever the write did, what the connectors would send
# is checked before the answer is.
code="$(call PATCH /admin/config/channels "${REFUSED}")"
cp "${BODY}" "${LOG_DIR}/patch-all.json"
stop_gateway
: >"${REQUESTS}"
start_gateway
# Up to 10 s, or until every connector has called (Synapse polls on its own schedule).
for _ in $(seq 1 20); do [[ "$(grep -c -E '"url":"/(email|calendar|telegram|slack|discord|synapse)/' "${REQUESTS}" 2>/dev/null)" -gt 0 ]] && grep -q '"url":"/synapse/' "${REQUESTS}" && break; sleep 0.5; done
nothing_sent "E2 after a write with the permission"
[[ "${code}" == 422 ]] || { echo "body: $(cat "${LOG_DIR}/patch-all.json")" >&2; fail E2 "the write was not refused (HTTP ${code})"; }
grep -qF "${ENDPOINTS_GATEWAY_TOKEN}" "${LOG_DIR}/patch-all.json" && fail E2 "the refusal quotes a credential"
# Each connector on its own, with the permission and without.
for id in email calendar telegram slack discord synapse; do
  one="$(node -e 'const s=JSON.parse(process.argv[1]); console.log(JSON.stringify({ [process.argv[2]]: s[process.argv[2]] }))' "${REFUSED}" "${id}")"
  for permission in on off; do
    if [[ "${permission}" == on ]]; then call POST /admin/permissions/advanced '{"enabled":true,"confirm":"enable advanced settings"}' >/dev/null; else call POST /admin/permissions/advanced '{"enabled":false}' >/dev/null; fi
    code="$(call PATCH /admin/config/channels "${one}")"
    [[ "${code}" == 422 ]] || { echo "body: $(cat "${BODY}")" >&2; fail E2 "${id}, permission ${permission}: the write was not refused (HTTP ${code})"; }
  done
done
# The Console's own token files are still accepted (its connector step).
call POST /admin/permissions/advanced '{"enabled":true,"confirm":"enable advanced settings"}' >/dev/null
expect_ok="$(call PATCH /admin/config/channels '{"telegram":{"enabled":false,"tokenFile":"secrets/telegram-bot.token","tokenEnv":null}}')"
[[ "${expect_ok}" == 200 ]] || fail E2 "the Console's own token file was refused: $(cat "${BODY}")"
stop_gateway
# A whole section sent back with the host-set values unchanged saves (the CLI, the TUI and scripts PATCH whole
# sections): a value is refused only when the write changes it. Changing one is still refused.
host_channels '{"synapse":{"enabled":false,"baseUrl":"http://synapse.internal:8080","tokenFile":"secrets/synapse.token","handle":"endpoints-smoke","channels":["general"],"allowedSenders":["alice"]},"telegram":{"enabled":false,"tokenEnv":"ENDPOINTS_TELEGRAM","allowedSenders":["111"]},"email":{"enabled":false,"clientIdEnv":"ENDPOINTS_CLIENT_ID","clientSecretEnv":"ENDPOINTS_CLIENT_SECRET","tokenEnv":"ENDPOINTS_REFRESH","allowedSenders":[]},"loopback":{"enabled":false,"spoolDir":"/var/spool/mindstone-smoke"}}'
start_gateway
call POST /admin/permissions/advanced '{"enabled":true,"confirm":"enable advanced settings"}' >/dev/null
[[ "$(call GET /admin/config)" == 200 ]] || fail E2 "the config can't be read back"
whole="$(node -e 'const c=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).config.channels; c.synapse.allowedSenders=["alice","bob"]; c.telegram.allowedSenders=["111","222"]; console.log(JSON.stringify(c))' "${BODY}")"
for key in baseUrl tokenFile tokenEnv clientIdEnv spoolDir; do [[ "${whole}" == *"\"${key}\""* ]] || fail E2 "the whole section read back has no ${key}, so the check below shows nothing"; done
code="$(call PATCH /admin/config/channels "${whole}")"
[[ "${code}" == 200 ]] || { echo "body: $(cat "${BODY}")" >&2; fail E2 "a whole section with the host-set values unchanged was refused (HTTP ${code})"; }
node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); const c=b.changed||[]; process.exit(c.includes("channels.synapse.allowedSenders") && c.includes("channels.telegram.allowedSenders") && !c.some((p)=>/baseUrl|tokenFile|Env|spoolDir/.test(p)) ? 0 : 1)' "${BODY}" || fail E2 "the whole-section save changed something else: $(cat "${BODY}")"
changed="$(node -e 'const c=JSON.parse(process.argv[1]); c.synapse.baseUrl="http://elsewhere.example:8080"; console.log(JSON.stringify(c))' "${whole}")"
code="$(call PATCH /admin/config/channels "${changed}")"
[[ "${code}" == 422 ]] || { echo "body: $(cat "${BODY}")" >&2; fail E2 "a whole section with a changed host value was not refused (HTTP ${code})"; }
grep -q 'channels.synapse.baseUrl' "${BODY}" || fail E2 "the refusal doesn't name the changed setting: $(cat "${BODY}")"
renamed="$(node -e 'const c=JSON.parse(process.argv[1]); c.telegram.tokenEnv="ENDPOINTS_OTHER"; console.log(JSON.stringify(c))' "${whole}")"
[[ "$(call PATCH /admin/config/channels "${renamed}")" == 422 ]] || fail E2 "a whole section with a changed env var name was not refused"
stop_gateway

# --- E3. Production: the same settings on the host fail at startup ---
host_channels "$(sections stub)"
: >"${REQUESTS}"
start_gateway
nothing_sent E3 any
for id in email calendar telegram slack discord; do
  status="${DATA}/connectors/${id}/status.json"
  grep -q '"state": "error"' "${status}" 2>/dev/null || fail E3 "${id} started with an endpoint at the listener: $(cat "${status}" 2>/dev/null)"
  grep -q 'may only be' "${status}" || fail E3 "${id}'s error doesn't say why: $(cat "${status}")"
done
stop_gateway
# An extra endpoint set in the gateway's own environment (MINDSTONE_CONNECTOR_EXTRA_HOSTS) is allowed for that connector
# only, and the startup log says so. The same value in the config file does nothing.
TG_ONLY="$(node -e 'const L=process.env.LISTENER; console.log(JSON.stringify({ telegram: { enabled: true, tokenEnv: "ENDPOINTS_TELEGRAM", apiBaseUrl: `${L}/telegram`, allowedSenders: [] } }))')"
host_channels "${TG_ONLY}"
node -e 'const fs=require("fs"); const c=JSON.parse(fs.readFileSync(process.argv[1],"utf8")); c.MINDSTONE_CONNECTOR_EXTRA_HOSTS = `telegram=${process.env.LISTENER}/telegram`; c.gateway.env = { MINDSTONE_CONNECTOR_EXTRA_HOSTS: `telegram=${process.env.LISTENER}/telegram` }; fs.writeFileSync(process.argv[1], JSON.stringify(c,null,2)+"\n");' "${CONFIG}"
: >"${REQUESTS}"
start_gateway
grep -q '/telegram/' "${REQUESTS}" && fail E3 "the extra endpoint was taken from the config file"
grep -q 'may only be' "${DATA}/connectors/telegram/status.json" 2>/dev/null || fail E3 "Telegram started on an endpoint set in the config file: $(cat "${DATA}/connectors/telegram/status.json" 2>/dev/null)"
stop_gateway
node -e 'const fs=require("fs"); const c=JSON.parse(fs.readFileSync(process.argv[1],"utf8")); delete c.MINDSTONE_CONNECTOR_EXTRA_HOSTS; delete c.gateway.env; fs.writeFileSync(process.argv[1], JSON.stringify(c,null,2)+"\n");' "${CONFIG}"
export MINDSTONE_CONNECTOR_EXTRA_HOSTS="telegram=${LISTENER}/telegram slack=https://u:p@x.example/api"
: >"${REQUESTS}"
start_gateway
for _ in $(seq 1 20); do grep -q '/telegram/' "${REQUESTS}" && break; sleep 0.5; done
grep -q "/telegram/bot${ENDPOINTS_TELEGRAM}/" "${REQUESTS}" || fail E3 "Telegram didn't use the extra endpoint from the environment"
nothing_sent "E3 an extra endpoint"
grep -qF "[mindstone] MINDSTONE_CONNECTOR_EXTRA_HOSTS: channels.telegram.apiBaseUrl may also be ${LISTENER}/telegram" "${LOG_DIR}/gateway.log" || fail E3 "the startup log doesn't name the extra endpoint"
grep -qF "[mindstone] ERROR: MINDSTONE_CONNECTOR_EXTRA_HOSTS entry 2 is ignored: its URL has credentials" "${LOG_DIR}/gateway.log" || fail E3 "the startup log doesn't name the ignored entry"
grep -q 'u:p@' "${LOG_DIR}/gateway.log" && fail E3 "an ignored entry's text is in the log"
stop_gateway
unset MINDSTONE_CONNECTOR_EXTRA_HOSTS
host_channels "$(sections stub)"

# --- E4. With the stub flag ---
export MINDSTONE_CONNECTOR_ALLOW_STUB=1
: >"${REQUESTS}"
start_gateway
for _ in $(seq 1 20); do grep -q '/telegram/' "${REQUESTS}" && grep -q '/email/token' "${REQUESTS}" && break; sleep 0.5; done
grep -q "/telegram/bot${ENDPOINTS_TELEGRAM}/" "${REQUESTS}" || fail E4 "control: Telegram didn't reach the stand-in"
grep -q "client_secret=${ENDPOINTS_CLIENT_SECRET}" "${REQUESTS}" || fail E4 "control: email didn't reach the stand-in token endpoint"
nothing_sent "E4 control"
stop_gateway
host_channels "$(sections refused)"
: >"${REQUESTS}"
start_gateway
nothing_sent E4 any
for id in email calendar telegram slack discord synapse; do
  status="${DATA}/connectors/${id}/status.json"
  grep -q 'credential refused' "${status}" 2>/dev/null || fail E4 "${id} started reading a gateway credential: $(cat "${status}" 2>/dev/null)"
done
stop_gateway
# A gateway credential's value under another env var name, or copied into a secret file, is refused too.
export ENDPOINTS_COPIED="${ENDPOINTS_GATEWAY_TOKEN}"
mkdir -p "${DATA}/secrets"
(umask 077; printf '%s\n' "${ENDPOINTS_ADMIN_TOKEN}" >"${DATA}/secrets/copied.token")
copies="$(node -e 'const L=process.env.LISTENER; console.log(JSON.stringify({ telegram: { enabled: true, tokenEnv: "ENDPOINTS_COPIED", apiBaseUrl: `${L}/telegram`, allowedSenders: [] }, discord: { enabled: true, tokenFile: "secrets/copied.token", apiBaseUrl: `${L}/discord`, allowedSenders: [], allowedGuilds: [] } }))')"
host_channels "${copies}"
: >"${REQUESTS}"
start_gateway
nothing_sent "E4 a copied gateway credential" any
for id in telegram discord; do
  grep -q 'credential refused' "${DATA}/connectors/${id}/status.json" 2>/dev/null || fail E4 "${id} started on a copied gateway credential: $(cat "${DATA}/connectors/${id}/status.json" 2>/dev/null)"
done
stop_gateway
# A gateway credential inside a longer value (a Bearer header, or glued to other text with no whitespace) or
# base64-encoded (wrapped over lines) is refused too (#623): the check looks for a credential carried in the value,
# not only for the value itself.
export ENDPOINTS_BEARER="Bearer ${ENDPOINTS_GATEWAY_TOKEN}"
(umask 077; node -e 'const fs=require("node:fs"); const held=fs.readFileSync(process.argv[1],"utf8").trim(); const encoded=Buffer.from(held,"utf8").toString("base64"); fs.writeFileSync(process.argv[2], `${encoded.replace(/(.{40})/g,"$1\n")}\n`)' "${ADMIN_TOKEN_FILE}" "${DATA}/secrets/encoded.token")
wrapped="$(node -e 'const L=process.env.LISTENER; console.log(JSON.stringify({ telegram: { enabled: true, tokenEnv: "ENDPOINTS_BEARER", apiBaseUrl: `${L}/telegram`, allowedSenders: [] }, discord: { enabled: true, tokenFile: "secrets/encoded.token", apiBaseUrl: `${L}/discord`, allowedSenders: [], allowedGuilds: [] } }))')"
host_channels "${wrapped}"
rm -f "${DATA}/connectors/telegram/status.json" "${DATA}/connectors/discord/status.json"
: >"${REQUESTS}"
start_gateway
grep -q 'names a gateway credential' "${DATA}/connectors/telegram/status.json" 2>/dev/null || fail E4 "telegram started on an env var holding a gateway credential inside a longer value: $(cat "${DATA}/connectors/telegram/status.json" 2>/dev/null)"
grep -q 'names a gateway credential' "${DATA}/connectors/discord/status.json" 2>/dev/null || fail E4 "discord started on a secret file holding a base64-encoded gateway credential: $(cat "${DATA}/connectors/discord/status.json" 2>/dev/null)"
nothing_sent "E4 a wrapped gateway credential" any
stop_gateway
# The same credential glued to other text on both sides, with no whitespace or separator: neither the word split nor
# the base64 forms can find it, nor a check that only looks at the end of the value or splits it on punctuation, so
# only the check for a credential contained anywhere in the value refuses it.
export ENDPOINTS_GLUED="glued${ENDPOINTS_GATEWAY_TOKEN}text"
glued="$(node -e 'const L=process.env.LISTENER; console.log(JSON.stringify({ slack: { enabled: true, tokenEnv: "ENDPOINTS_GLUED", appTokenEnv: "ENDPOINTS_APP", apiBaseUrl: `${L}/slack`, allowedSenders: [] } }))')"
host_channels "${glued}"
rm -f "${DATA}/connectors/slack/status.json"
: >"${REQUESTS}"
start_gateway
grep -q 'names a gateway credential' "${DATA}/connectors/slack/status.json" 2>/dev/null || fail E4 "slack started on an env var holding a gateway credential glued to other text: $(cat "${DATA}/connectors/slack/status.json" 2>/dev/null)"
nothing_sent "E4 a glued gateway credential" any
stop_gateway
# One startup guard per connector, so no other guard can stand in for it: another connector's token file (Telegram
# and Synapse share one), another connector's token variable (Slack and Discord share one), a gateway credential's
# variable name holding an unrelated value (email), a link to a gateway credential file (calendar), and Microsoft
# Teams naming a gateway credential.
export MINDSTONE_AGENT_GATEWAY_TOKEN="endpoints-default-name-${RAND}"
(umask 077; printf '%s\n' "${ENDPOINTS_TELEGRAM}" >"${DATA}/secrets/telegram-bot.token")
ln -sf "${ADMIN_TOKEN_FILE}" "${DATA}/secrets/linked.token"
guards="$(node -e 'const L=process.env.LISTENER; console.log(JSON.stringify({
  telegram: { enabled: true, tokenFile: "secrets/telegram-bot.token", apiBaseUrl: `${L}/telegram`, allowedSenders: [] },
  synapse: { enabled: true, baseUrl: `${L}/synapse`, tokenFile: "secrets/telegram-bot.token", handle: "endpoints-smoke", channels: ["general"], pollMs: 1000 },
  slack: { enabled: true, tokenEnv: "ENDPOINTS_SLACK", appTokenEnv: "ENDPOINTS_APP", apiBaseUrl: `${L}/slack`, allowedSenders: [] },
  discord: { enabled: true, tokenEnv: "ENDPOINTS_SLACK", apiBaseUrl: `${L}/discord`, allowedSenders: [], allowedGuilds: [] },
  email: { enabled: true, tokenEnv: "MINDSTONE_AGENT_GATEWAY_TOKEN", clientIdEnv: "ENDPOINTS_CLIENT_ID", clientSecretEnv: "ENDPOINTS_CLIENT_SECRET", apiBaseUrl: `${L}/email`, tokenUrl: `${L}/email/token`, pollIntervalMs: 60000, allowedSenders: [] },
  calendar: { enabled: true, tokenEnv: "ENDPOINTS_REFRESH", clientIdEnv: "ENDPOINTS_CLIENT_ID", clientSecretFile: "secrets/linked.token", apiBaseUrl: `${L}/calendar`, tokenUrl: `${L}/calendar/token`, pollIntervalMs: 60000, allowedSenders: [] },
  teams: { enabled: true, appId: "11111111-2222-3333-4444-5555555555aa", tenantId: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee", tokenEnv: "ENDPOINTS_GATEWAY_TOKEN", allowedSenders: [] },
}))')"
host_channels "${guards}"
: >"${REQUESTS}"
start_gateway
nothing_sent "E4 guards" any
for id in telegram synapse slack discord email calendar teams; do
  grep -q 'credential refused' "${DATA}/connectors/${id}/status.json" 2>/dev/null || fail E4 "${id} started past a credential guard: $(cat "${DATA}/connectors/${id}/status.json" 2>/dev/null)"
done
stop_gateway
rm -f "${DATA}/secrets/linked.token"
unset MINDSTONE_AGENT_GATEWAY_TOKEN
for value in "${ENDPOINTS_GATEWAY_TOKEN}" "${ENDPOINTS_ADMIN_TOKEN}"; do
  grep -qF "${value}" "${LOG_DIR}/gateway.log" && fail E4 "a gateway credential is in the gateway log"
done

echo "Connector endpoints smoke test passed."
