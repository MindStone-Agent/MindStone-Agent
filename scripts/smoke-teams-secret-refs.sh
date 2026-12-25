#!/usr/bin/env bash
set -euo pipefail

# Teams client secret references (#415 review; GHSA-95v5-rhf2-g45c). Non-live: a local listener records every request; no Microsoft host is contacted.
# R1/R2 production, R3/R4 with the stub flag. Binds gateway port base+84 and listener port base+83; serialize per
# smoke protocol.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-teams-refs.XXXXXX")"
LOG_DIR="${TEMP_RUNTIME}/logs"
mkdir -p "${LOG_DIR}"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 84))"
LISTENER_PORT="$((SMOKE_PORT_BASE + 83))"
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
export REFS_GATEWAY_TOKEN="refs-gateway-${RAND}"
export REFS_OTHER_CONNECTOR_TOKEN="refs-other-connector-${RAND}"
# App id refs' values that aren't GUIDs and aren't any credential: plain text, and a GUID with text after it.
export REFS_APP_ID_NOT_GUID="refs-app-id-${RAND}"
export REFS_APP_ID_GUID_PLUS="0f0f0f0f-1111-2222-3333-444444444444-${RAND}"
ADMIN_TOKEN="refs-admin-${RAND}"
TEAMS_SECRET="refs-teams-secret-${RAND}"
APP_ID="11111111-2222-3333-4444-555555555555"
TENANT_ID="aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
unset MINDSTONE_TEAMS_ALLOW_STUB

cd "${PROJECT_ROOT}"
echo "== Teams client secret references smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >"${LOG_DIR}/init.log"
CONFIG="${TEMP_RUNTIME}/mindstone/config.json"
DATA="${TEMP_RUNTIME}/mindstone"
mkdir -p "${DATA}/secrets" "${TEMP_RUNTIME}/host"
(umask 077; printf '%s\n' "${ADMIN_TOKEN}" >"${TEMP_RUNTIME}/host/admin-token"; printf '%s\n' "${REFS_OTHER_CONNECTOR_TOKEN}" >"${DATA}/secrets/other-connector.token")
node - "${CONFIG}" "${TEMP_RUNTIME}/host/admin-token" <<'NODE'
const { readFileSync, writeFileSync } = require("node:fs");
const [configPath, adminTokenFile] = process.argv.slice(2);
const config = JSON.parse(readFileSync(configPath, "utf8"));
config.routing = { mode: "mock", defaultAgentId: "default", defaultModel: "mindstone/mock" };
config.gateway = { ...(config.gateway ?? {}), auth: { mode: "token", tokenEnv: "REFS_GATEWAY_TOKEN" }, admin: { tokenFile: adminTokenFile } };
// Another connector, off, with its own token by env and by file.
config.channels = { telegram: { enabled: false, tokenEnv: "REFS_OTHER_CONNECTOR_TOKEN" }, slack: { enabled: false, tokenFile: "secrets/other-connector.token" } };
writeFileSync(configPath, `${JSON.stringify(config, null, 2)}\n`);
NODE

# The listener: answers every request as a refusing token endpoint would, and records each one.
cat >"${LOG_DIR}/listener.mjs" <<'JS'
import http from "node:http";
import fs from "node:fs";
http.createServer((req, res) => {
  let body = "";
  req.on("data", (chunk) => { body += chunk; });
  req.on("end", () => {
    fs.appendFileSync(process.env.REQUESTS, JSON.stringify({ method: req.method, url: req.url, body }) + "\n");
    res.writeHead(400, { "content-type": "application/json" }).end(JSON.stringify({ error: "invalid_client" }));
  });
}).listen(Number(process.env.LISTENER_PORT), "127.0.0.1");
JS
: >"${REQUESTS}"
REQUESTS="${REQUESTS}" LISTENER_PORT="${LISTENER_PORT}" node "${LOG_DIR}/listener.mjs" &
listener_pid=$!
for _ in $(seq 1 40); do curl -s "${LISTENER}/ready" >/dev/null 2>&1 && break; sleep 0.25; done
: >"${REQUESTS}"

start_gateway() {
  ./scripts/start-gateway.sh >>"${LOG_DIR}/gateway.log" 2>&1 &
  gateway_pid=$!
  for _ in $(seq 1 40); do curl -s "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
}
stop_gateway() { kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; unset gateway_pid; }

ADMIN=(-H "Authorization: Bearer ${REFS_GATEWAY_TOKEN}" -H "x-mindstone-admin-token: ${ADMIN_TOKEN}" -H 'x-mindstone-user-role: admin' -H 'x-mindstone-user-id: smoke-admin' -H 'content-type: application/json')
BODY="${LOG_DIR}/body.json"
call() { curl -s -o "${BODY}" -w '%{http_code}' -X "$1" "${ADMIN[@]}" "${BASE}$2" ${3:+--data "$3"}; }
expect() { [[ "$1" == "$2" ]] || { echo "body: $(cat "${BODY}")" >&2; fail "$3" "expected HTTP $2, got $1"; }; }
# nothing_sent <step>: the listener got no request at all since it was last cleared.
nothing_sent() {
  if [[ -s "${REQUESTS}" ]]; then
    local what="a request"
    for value in "${REFS_GATEWAY_TOKEN}" "${ADMIN_TOKEN}" "${REFS_OTHER_CONNECTOR_TOKEN}" "${TEAMS_SECRET}"; do grep -qF "client_secret=${value}" "${REQUESTS}" && what="a token request carrying one of the run's credentials"; done
    fail "$1" "the listener got ${what}"
  fi
}
# set_teams <json>: writes channels.teams on the host (a hand edit), merging the other channels as they are.
set_teams() {
  node -e 'const fs=require("fs"); const c=JSON.parse(fs.readFileSync(process.argv[1],"utf8")); c.channels.teams=JSON.parse(process.argv[2]); fs.writeFileSync(process.argv[1], JSON.stringify(c,null,2)+"\n");' "${CONFIG}" "$1"
}
drop_teams() {
  node -e 'const fs=require("fs"); const c=JSON.parse(fs.readFileSync(process.argv[1],"utf8")); delete c.channels.teams; fs.writeFileSync(process.argv[1], JSON.stringify(c,null,2)+"\n");' "${CONFIG}"
}
teams_json() { # teams_json <enabled> <extra json>
  node -e 'const [on, extra] = process.argv.slice(1); console.log(JSON.stringify({ enabled: on === "true", appId: process.env.APP_ID, tenantId: process.env.TENANT_ID, ...JSON.parse(extra) }));' "$@"
}
export APP_ID TENANT_ID LISTENER

# --- R1, R2: production (no stub flag) ---
start_gateway
expect "$(call POST /admin/permissions/advanced '{"enabled":true,"confirm":"enable advanced settings"}')" 200 R1
for on in false true; do
  for extra in "{\"tokenEnv\":\"REFS_GATEWAY_TOKEN\",\"tokenUrl\":\"${LISTENER}/t\"}" "{\"tokenEnv\":\"REFS_GATEWAY_TOKEN\"}" "{\"tokenFile\":\"${TEMP_RUNTIME}/host/admin-token\",\"tokenUrl\":\"${LISTENER}/t\"}" "{\"tokenFile\":\"secrets/teams-app.secret\",\"tokenUrl\":\"${LISTENER}/t\"}" "{\"tokenFile\":\"secrets/teams-app.secret\",\"tokenUrl\":\"https://login.microsoftonline.com.example/${TENANT_ID}/oauth2/v2.0/token\"}" "{\"tokenFile\":\"secrets/teams-app.secret\",\"tokenUrl\":\"https://login.microsoftonline.com/bbbbbbbb-bbbb-cccc-dddd-eeeeeeeeeeee/oauth2/v2.0/token\"}" "{\"tokenFile\":\"secrets/teams-app.secret\",\"openIdMetadataUrl\":\"${LISTENER}/meta\"}"; do
    drop_teams
    : >"${REQUESTS}"
    patch="{\"teams\":$(teams_json "${on}" "${extra}")}"
    code="$(call PATCH /admin/config/channels "${patch}")"
    cp "${BODY}" "${LOG_DIR}/patch.json"
    # Test first, so whatever the write did, what Test would send is checked.
    call POST /admin/connectors/teams/test '{}' >/dev/null
    nothing_sent "R1 Teams ${on}, ${extra}"
    [[ "${code}" == 422 ]] || { echo "body: $(cat "${LOG_DIR}/patch.json")" >&2; fail R1 "Teams ${on}: the write ${extra} was not refused (HTTP ${code})"; }
    for value in "${REFS_GATEWAY_TOKEN}" "${ADMIN_TOKEN}"; do grep -qF "${value}" "${LOG_DIR}/patch.json" && fail R1 "the refusal quotes a credential"; done
  done
done
expect "$(call POST /admin/secrets/teams-app.secret "{\"value\":\"${TEAMS_SECRET}\"}")" 200 R1
# The tenant's own Entra endpoint is a tokenUrl the connector accepts. Like every connector's token URL, it is set on
# the gateway host (written to the config here, not through the admin API), and with the stored secret by its own file
# Test reads it without refusing it.
entra_extra="{\"tokenFile\":\"secrets/teams-app.secret\",\"tokenUrl\":\"https://login.microsoftonline.com/${TENANT_ID}/oauth2/v2.0/token\"}"
set_teams "$(teams_json false "${entra_extra}")"
# R2: a loopback tokenUrl or openIdMetadataUrl in the host config is refused at Test without the stub flag.
for extra in "{\"tokenFile\":\"secrets/teams-app.secret\",\"tokenUrl\":\"${LISTENER}/t\"}" "{\"tokenFile\":\"secrets/teams-app.secret\",\"tokenUrl\":\"${LISTENER}/t\",\"openIdMetadataUrl\":\"${LISTENER}/meta\"}"; do
  for on in false true; do
    set_teams "$(teams_json "${on}" "${extra}")"
    : >"${REQUESTS}"
    expect "$(call POST /admin/connectors/teams/test '{}')" 200 R2
    node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); process.exit(b.test && b.test.ok === false ? 0 : 1)' "${BODY}" || fail R2 "Teams ${on}: a hand-edited ${extra} passed Test"
    nothing_sent "R2 Teams ${on}, ${extra}"
  done
done
stop_gateway

# --- R3, R4: with the stub flag ---
export MINDSTONE_TEAMS_ALLOW_STUB=1
start_gateway
expect "$(call POST /admin/permissions/advanced '{"enabled":true,"confirm":"enable advanced settings"}')" 200 R3
# Positive control: the Teams secret reaches a loopback stub, so the listener does record what it is sent.
control_extra="{\"tokenFile\":\"secrets/teams-app.secret\",\"tokenUrl\":\"${LISTENER}/t\"}"
set_teams "$(teams_json false "${control_extra}")"
: >"${REQUESTS}"
expect "$(call POST /admin/connectors/teams/test '{}')" 200 R3
grep -qF "client_secret=${TEAMS_SECRET}" "${REQUESTS}" || fail R3 "control: the Teams secret didn't reach the stub token endpoint"
# A client secret reference to a gateway credential or another connector's token is refused at Test.
for on in false true; do
  for ref in '{"tokenEnv":"REFS_GATEWAY_TOKEN"}' "{\"tokenFile\":\"${TEMP_RUNTIME}/host/admin-token\"}" '{"tokenEnv":"REFS_OTHER_CONNECTOR_TOKEN"}' '{"tokenFile":"secrets/other-connector.token"}'; do
    ref_extra="$(node -e 'console.log(JSON.stringify({ ...JSON.parse(process.argv[1]), tokenUrl: process.env.LISTENER + "/t" }))' "${ref}")"
    set_teams "$(teams_json "${on}" "${ref_extra}")"
    : >"${REQUESTS}"
    expect "$(call POST /admin/connectors/teams/test '{}')" 422 "R3 Teams ${on}, ${ref}"
    node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); process.exit(/gateway credential|another connector/.test(b.error) ? 0 : 1)' "${BODY}" || fail R3 "the refusal doesn't say why: $(cat "${BODY}")"
    nothing_sent "R3 Teams ${on}, ${ref}"
  done
done
# An app id read from a ref that is not a GUID is refused at Test.
appid_extra="{\"tokenFile\":\"secrets/teams-app.secret\",\"tokenUrl\":\"${LISTENER}/t\"}"
set_teams "$(node -e 'const t = JSON.parse(process.argv[1]); delete t.appId; console.log(JSON.stringify({ ...t, appIdEnv: "REFS_GATEWAY_TOKEN" }))' "$(teams_json true "${appid_extra}")")"
: >"${REQUESTS}"
# Refused either way: Test answers that the app id isn't a GUID, or, where every connector's credential settings are
# checked before Test runs (MindStone-Agent#467), that the setting names a gateway credential.
code="$(call POST /admin/connectors/teams/test '{}')"
case "${code}" in
  200) node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); process.exit(b.test && b.test.ok === false && /app id must be/.test(b.test.detail) ? 0 : 1)' "${BODY}" || fail R3 "a non-GUID app id from a ref passed Test: $(cat "${BODY}")" ;;
  422) node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); process.exit(/gateway credential/.test(b.error) ? 0 : 1)' "${BODY}" || fail R3 "the refusal doesn't say why: $(cat "${BODY}")" ;;
  *) fail R3 "a gateway credential as the app id: expected HTTP 200 or 422, got ${code}" ;;
esac
grep -qF "client_id=${REFS_GATEWAY_TOKEN}" "${REQUESTS}" && fail R3 "a gateway credential went out as client_id"
nothing_sent "R3 a gateway credential as the app id"
# An app id from a ref that holds no credential, only text that isn't a GUID: no earlier check refuses it, so this
# reaches the GUID rule itself (#574): from a variable, from a file, and a GUID with text after it (#620 review).
# Test answers that the app id isn't a GUID, and nothing goes out as client_id.
# Recorded as connector teams' (the stored secret ownership rule): a file with no owner is refused before the GUID rule.
(umask 077; printf '%s\n' "${REFS_APP_ID_NOT_GUID}" >"${DATA}/secrets/teams-app-id.secret")
node -e 'const fs = require("fs"); const file = `${process.argv[1]}/admin/secret-owners.json`; let data = { owners: {} }; try { data = JSON.parse(fs.readFileSync(file, "utf8")); } catch {} data.owners = data.owners ?? {}; data.owners["teams-app-id.secret"] = { owner: "connector:teams", storedAt: new Date().toISOString() }; fs.mkdirSync(`${process.argv[1]}/admin`, { recursive: true }); fs.writeFileSync(file, JSON.stringify(data, null, 2));' "${DATA}"
for ref in '{"appIdEnv":"REFS_APP_ID_NOT_GUID"}' '{"appIdFile":"secrets/teams-app-id.secret"}' '{"appIdEnv":"REFS_APP_ID_GUID_PLUS"}'; do
  set_teams "$(node -e 'const t = JSON.parse(process.argv[1]); delete t.appId; console.log(JSON.stringify({ ...t, ...JSON.parse(process.argv[2]) }))' "$(teams_json true "${appid_extra}")" "${ref}")"
  : >"${REQUESTS}"
  expect "$(call POST /admin/connectors/teams/test '{}')" 200 "R3 an app id ref that isn't a GUID, ${ref}"
  node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); process.exit(b.test && b.test.ok === false && /app id must be/.test(b.test.detail) ? 0 : 1)' "${BODY}" || fail R3 "a non-GUID app id from ${ref} passed Test: $(cat "${BODY}")"
  grep -qF "client_id=${REFS_APP_ID_NOT_GUID}" "${REQUESTS}" && fail R3 "a non-GUID app id from ${ref} went out as client_id"
  grep -qF "client_id=${REFS_APP_ID_GUID_PLUS}" "${REQUESTS}" && fail R3 "a GUID with text after it from ${ref} went out as client_id"
  nothing_sent "R3 an app id ref that isn't a GUID, ${ref}"
done
# A secret file holding a gateway credential's value is refused at Test.
(umask 077; printf '%s\n' "${ADMIN_TOKEN}" >"${DATA}/secrets/teams-copy.secret")
copy_extra="{\"tokenFile\":\"secrets/teams-copy.secret\",\"tokenUrl\":\"${LISTENER}/t\"}"
set_teams "$(teams_json true "${copy_extra}")"
: >"${REQUESTS}"
expect "$(call POST /admin/connectors/teams/test '{}')" 422 "R3 a copied gateway credential"
nothing_sent "R3 a copied gateway credential"
# R4: the connector doesn't start on a refused client secret reference.
start_extra="{\"tokenEnv\":\"REFS_GATEWAY_TOKEN\",\"tokenUrl\":\"${LISTENER}/t\",\"openIdMetadataUrl\":\"${LISTENER}/meta\"}"
set_teams "$(teams_json true "${start_extra}")"
stop_gateway
: >"${REQUESTS}"
start_gateway
STATUS_FILE="${DATA}/connectors/teams/status.json"
for _ in $(seq 1 60); do grep -q '"state": "error"' "${STATUS_FILE}" 2>/dev/null && break; sleep 0.25; done
grep -q 'credential refused' "${STATUS_FILE}" || fail R4 "a connector reading a gateway credential started: $(cat "${STATUS_FILE}" 2>/dev/null)"
nothing_sent R4
stop_gateway
for value in "${REFS_GATEWAY_TOKEN}" "${ADMIN_TOKEN}" "${REFS_OTHER_CONNECTOR_TOKEN}" "${TEAMS_SECRET}"; do
  grep -qF "${value}" "${LOG_DIR}/gateway.log" && fail R4 "a credential is in the gateway log"
  grep -qF "${value}" "${DATA}/admin/audit.jsonl" && fail R4 "a credential is in the audit log"
done
grep -q '"action":"connector_tested".*"tokenHost":"127.0.0.1:' "${DATA}/admin/audit.jsonl" || fail R3 "Test's audit doesn't record the token host"

echo "Teams client secret references smoke test passed."
