#!/usr/bin/env bash
# MCP server secret smoke (#643): saving an MCP server again through the admin API, and what happens to the
# stored secret it was saved with, against a recording stub MCP server on this machine.
#   - a save without "secret" keeps the saved secret: the answer, GET /admin/mcp and the token the stub receives
#     on discover all still name it
#   - "secret": null removes it: GET /admin/mcp names none and the stub receives no Authorization
#   - a new secret name replaces the saved one, and the stub receives the new token
#   - a saved secret is kept only at its address: a new address without "secret" is refused, and nothing changes
#   - a secret that is neither a name nor null (a number, true, an object, an empty string) is refused as before,
#     and the saved secret stays
#   - every save is audited, with the secret it leaves and, when one was removed, its name; a refused save is not
#   - no token value in GET /admin/mcp, servers.json or the audit log
# Every check that fails prints "FAIL [<tag>] ..."; scripts/smoke-mcp-secret-mutation.sh reads the tag.
# The stub records a sha256 of each Authorization header, never the header, and the smoke compares hashes.
# Binds gateway port base+146 and a stub on base+147. Serialize per smoke protocol. Synthetic secrets only;
# stub providers only (mock routing); no outside network.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-mcp-secret-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 146))"
STUB_PORT="$((SMOKE_PORT_BASE + 147))"
cleanup() {
  for pid in "${gateway_pid:-}" "${stub_pid:-}"; do
    if [[ -n "${pid}" ]]; then kill "${pid}" >/dev/null 2>&1 || true; wait "${pid}" >/dev/null 2>&1 || true; fi
  done
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export PI_CODING_AGENT_DIR="${TEMP_RUNTIME}/pi-agent"
export MCP_SECRET_SMOKE_TOKEN="mcp-secret-smoke-service-token"
export MCP_SECRET_SMOKE_ADMIN_TOKEN="mcp-secret-smoke-admin-token"
# The stub is on this machine over plain http: allowed only with the host's own opt-in.
export MINDSTONE_ENTERPRISE_PRIVATE_HOSTS=1
unset MINDSTONE_DECKS_MCP_URL MINDSTONE_STACK_MCP_URLS
cd "${PROJECT_ROOT}"
echo "== MCP server secret smoke test =="
if [[ "${SMOKE_SKIP_BUILD:-}" != "1" ]]; then
  npm run build:mindstone >"${TEMP_RUNTIME}/build.log" 2>&1 || { tail -20 "${TEMP_RUNTIME}/build.log"; echo "FAIL [setup] the build" >&2; exit 1; }
fi
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
DATA="${TEMP_RUNTIME}/mindstone"
AUDIT="${DATA}/admin/audit.jsonl"
BASE="http://127.0.0.1:${GATEWAY_PORT}"
STUB="http://127.0.0.1:${STUB_PORT}"
BODY="${TEMP_RUNTIME}/body.json"
STUB_LOG="${TEMP_RUNTIME}/stub.log"
# Two synthetic tokens, stored as two secrets.
TOKEN_A="carry-smoke-first-0643"
TOKEN_B="carry-smoke-second-0643"

python3 - <<'PY'
import json, os, pathlib
p = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]) / "mindstone" / "config.json"
c = json.loads(p.read_text())
gw = c.setdefault("gateway", {})
gw["auth"] = {"mode": "token", "tokenEnv": "MCP_SECRET_SMOKE_TOKEN"}
gw["admin"] = {"tokenEnv": "MCP_SECRET_SMOKE_ADMIN_TOKEN"}
c["routing"] = {"mode": "mock", "defaultAgentId": "default", "defaultModel": "mindstone/mock"}
p.write_text(json.dumps(c, indent=2) + "\n")
PY

# The recording stub: answers every request, with or without a token, and logs a sha256 of the Authorization it got.
STUB_PORT="${STUB_PORT}" STUB_LOG="${STUB_LOG}" node -e '
const fs = require("fs");
const { createHash } = require("crypto");
require("http").createServer((req, res) => {
  let raw = "";
  req.on("data", (chunk) => { raw += chunk; });
  req.on("end", () => {
    let message = {};
    try { message = JSON.parse(raw || "{}"); } catch {}
    const auth = req.headers.authorization;
    fs.appendFileSync(process.env.STUB_LOG, JSON.stringify({ method: req.method, url: req.url, rpc: message.method ?? null, authHash: auth === undefined ? null : createHash("sha256").update(auth).digest("hex") }) + "\n");
    if (req.method === "DELETE") { res.writeHead(204); res.end(); return; }
    if (message.method === "initialize") { res.writeHead(200, { "content-type": "application/json", "mcp-session-id": "carry-session" }); res.end(JSON.stringify({ jsonrpc: "2.0", id: message.id, result: { protocolVersion: "2025-06-18", capabilities: { tools: {} }, serverInfo: { name: "carry-stub", version: "1" } } })); return; }
    if (message.method === "notifications/initialized") { res.writeHead(202); res.end(); return; }
    if (message.method === "tools/list") { res.writeHead(200, { "content-type": "application/json" }); res.end(JSON.stringify({ jsonrpc: "2.0", id: message.id, result: { tools: [{ name: "echo", description: "Echo the text back.", inputSchema: { type: "object", properties: { text: { type: "string" } } } }] } })); return; }
    res.writeHead(200, { "content-type": "application/json" }); res.end(JSON.stringify({ jsonrpc: "2.0", id: message.id, error: { code: -32601, message: "no such method" } }));
  });
}).listen(Number(process.env.STUB_PORT), "127.0.0.1");' &
stub_pid=$!

./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 120); do curl -sf "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
curl -sf "${BASE}/health" >/dev/null 2>&1 || { tail -20 "${TEMP_RUNTIME}/gateway.log" >&2; echo "FAIL [setup] the gateway did not answer /health within 60 s" >&2; exit 1; }
for _ in $(seq 1 40); do curl -s -o /dev/null "${STUB}/" && break; sleep 0.25; done
curl -s -o /dev/null "${STUB}/" || { echo "FAIL [setup] the stub MCP server did not start" >&2; exit 1; }

ADMIN=(-H "Authorization: Bearer ${MCP_SECRET_SMOKE_TOKEN}" -H "x-mindstone-admin-token: ${MCP_SECRET_SMOKE_ADMIN_TOKEN}" -H 'x-mindstone-user-role: admin' -H 'x-mindstone-user-id: smoke-admin' -H 'content-type: application/json')
post() { curl -s -o "${BODY}" -w '%{http_code}' -X POST "${ADMIN[@]}" -d "$2" "${BASE}$1"; }
get() { curl -s -o "${BODY}" -w '%{http_code}' "${ADMIN[@]}" "${BASE}$1"; }
expect() { local got="$1" want="$2" label="$3"; [[ "${got}" == "${want}" ]] || { echo "FAIL ${label}: expected ${want}, got ${got}: $(head -c 600 "${BODY}")" >&2; exit 1; }; }
# field PATH prints the JSON value at a dotted path of the last body ("undefined" when there is none).
field() { node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); const v=process.argv[2].split(".").reduce((o,k)=>o==null?o:o[k],b); process.stdout.write(typeof v==="string"?v:JSON.stringify(v)??"undefined")' "${BODY}" "$1"; }
is() { local got; got="$(field "$1")"; [[ "${got}" == "$2" ]] || { echo "FAIL $3: ${1} is ${got}, expected $2: $(head -c 600 "${BODY}")" >&2; exit 1; }; }
# auth_hash TOKEN: the sha256 of the Authorization header that carries TOKEN.
auth_hash() { node -e 'process.stdout.write(require("crypto").createHash("sha256").update("Bearer " + process.argv[1]).digest("hex"))' "$1"; }
HASH_A="$(auth_hash "${TOKEN_A}")"
HASH_B="$(auth_hash "${TOKEN_B}")"
# stored URL SECRET LABEL: GET /admin/mcp shows the one server at URL with SECRET ("undefined" for none).
stored() {
  expect "$(get /admin/mcp)" 200 "$3 (GET /admin/mcp)"
  is servers.0.url "$1" "$3 (GET /admin/mcp url)"
  is servers.0.secret "$2" "$3 (GET /admin/mcp secret)"
}
# discover_sends HASH LABEL: discover answers, and every POST the stub received carried the Authorization whose
# sha256 is HASH ("none": no Authorization at all). The header itself is never printed.
discover_sends() {
  : >"${STUB_LOG}"
  expect "$(post /admin/mcp/servers/carry/discover '{}')" 200 "$2 (discover)"
  node -e '
const lines = require("fs").readFileSync(process.argv[1], "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l));
const posts = lines.filter((l) => l.method === "POST");
const want = process.argv[2] === "none" ? null : process.argv[2];
if (posts.length < 3) { console.error("the stub got " + posts.length + " POSTs, not initialize, initialized and tools/list"); process.exit(1); }
const off = posts.filter((l) => l.authHash !== want);
if (off.length) { console.error(off.length + " of " + posts.length + " POSTs carried " + (want === null ? "an Authorization header" : "no Authorization or a different one") + " (" + off.map((l) => l.rpc + "=" + (l.authHash === null ? "none" : l.authHash === want ? "match" : "other")).join(", ") + ")"); process.exit(1); }' "${STUB_LOG}" "$1" 2>"${TEMP_RUNTIME}/why" || { echo "FAIL $2: $(cat "${TEMP_RUNTIME}/why")" >&2; exit 1; }
}
# audited N ACTION SECRET REMOVED LABEL: there are N save lines for the server, and the last is ACTION with SECRET and
# secretRemoved REMOVED ("-" for absent).
audited() {
  node -e '
const [file, n, action, secret, removed] = process.argv.slice(1);
const saves = require("fs").readFileSync(file, "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l))
  .filter((l) => (l.action === "mcp_server_added" || l.action === "mcp_server_changed") && l.mcpServer === "carry");
const last = saves[saves.length - 1] || {};
const bad = [];
if (saves.length !== Number(n)) bad.push(saves.length + " save lines, expected " + n);
if (last.action !== action) bad.push("the last is " + last.action + ", expected " + action);
if ((last.secret ?? "-") !== secret) bad.push("its secret is " + (last.secret ?? "-") + ", expected " + secret);
if ((last.secretRemoved ?? "-") !== removed) bad.push("its secretRemoved is " + (last.secretRemoved ?? "-") + ", expected " + removed);
if (bad.length) { console.error(bad.join("; ")); process.exit(1); }' "${AUDIT}" "$1" "$2" "$3" "$4" 2>"${TEMP_RUNTIME}/why" || { echo "FAIL $5: $(cat "${TEMP_RUNTIME}/why")" >&2; exit 1; }
}

expect "$(post /admin/permissions/advanced '{"enabled":true,"confirm":"enable advanced settings"}')" 200 "[setup] granting advanced settings"
expect "$(post /admin/secrets/mcp-carry.token '{"value":"'"${TOKEN_A}"'"}')" 200 "[setup] storing the first token"
expect "$(post /admin/secrets/mcp-carry2.token '{"value":"'"${TOKEN_B}"'"}')" 200 "[setup] storing the second token"
URL="${STUB}/mcp"

# Saved with a secret: the stub gets its token.
expect "$(post /admin/mcp/servers/carry '{"url":"'"${URL}"'","secret":"mcp-carry.token"}')" 200 "[setup] adding the server with a secret"
is server.secret mcp-carry.token "[setup] the added server names its secret"
audited 1 mcp_server_added mcp-carry.token - "[audit] adding the server is audited with its secret"
discover_sends "${HASH_A}" "[setup] discover sends the saved token"

# Saved again with the address only: the secret is kept.
expect "$(post /admin/mcp/servers/carry '{"url":"'"${URL}"'"}')" 200 "[keep] saving again with the address only"
is server.secret mcp-carry.token "[keep] a save without secret keeps the saved secret (the answer)"
stored "${URL}" mcp-carry.token "[keep] a save without secret keeps the saved secret"
audited 2 mcp_server_changed mcp-carry.token - "[audit] an address-only save is audited with the secret it kept"
discover_sends "${HASH_A}" "[keep] after an address-only save, discover still sends the saved token"

# A new address without "secret" while one is saved: refused, and nothing changes.
expect "$(post /admin/mcp/servers/carry '{"url":"'"${STUB}"'/other"}')" 400 "[address] a new address without secret, while one is saved"
tail -1 "${AUDIT}" | grep -q '"action":"refused".*"reason":"secret_address_changed".*"mcpServer":"carry"' || { echo "FAIL [address] the refusal is not audited with its reason: $(tail -1 "${AUDIT}" | head -c 300)" >&2; exit 1; }
grep -q 'send \\"secret\\" again' "${BODY}" || { echo "FAIL [address] the refusal should say to send secret again: $(head -c 400 "${BODY}")" >&2; exit 1; }
stored "${URL}" mcp-carry.token "[address] a refused new address leaves the server as it was"
audited 2 mcp_server_changed mcp-carry.token - "[audit] a refused save is not audited as a save"

# A new name replaces the saved one.
expect "$(post /admin/mcp/servers/carry '{"url":"'"${URL}"'","secret":"mcp-carry2.token"}')" 200 "[replace] saving with another secret"
is server.secret mcp-carry2.token "[replace] the answer names the new secret"
stored "${URL}" mcp-carry2.token "[replace] a new secret replaces the saved one"
audited 3 mcp_server_changed mcp-carry2.token - "[audit] replacing the secret is audited with the new one"
discover_sends "${HASH_B}" "[replace] discover sends the new token, not the old one"

# null removes it.
expect "$(post /admin/mcp/servers/carry '{"url":"'"${URL}"'","secret":null}')" 200 "[remove] saving with secret null"
is server.secret undefined "[remove] the answer names no secret after secret null"
stored "${URL}" undefined "[remove] secret null removes the saved secret"
audited 4 mcp_server_changed - mcp-carry2.token "[audit] removing the secret is audited with the name removed"
discover_sends none "[remove] after secret null, discover sends no Authorization"

# With none saved, a save without "secret" keeps none.
expect "$(post /admin/mcp/servers/carry '{"url":"'"${URL}"'"}')" 200 "[keep] an address-only save with no secret saved"
stored "${URL}" undefined "[keep] an address-only save with no secret saved adds none"
audited 5 mcp_server_changed - - "[audit] an address-only save with no secret is audited without one"

# A secret that isn't a name or null is refused, as before, and the saved secret stays.
expect "$(post /admin/mcp/servers/carry '{"url":"'"${URL}"'","secret":"mcp-carry.token"}')" 200 "[setup] saving the first secret again"
audited 6 mcp_server_changed mcp-carry.token - "[audit] saving the first secret again is audited"
for bad in '42' 'true' '{}' '[]' '""' '"../etc/passwd"'; do
  expect "$(post /admin/mcp/servers/carry '{"url":"'"${URL}"'","secret":'"${bad}"'}')" 400 "[refuse-type] a secret of ${bad} is refused"
  grep -q 'secret must be the name of a stored secret' "${BODY}" || { echo "FAIL [refuse-type] the refusal of ${bad} should say what a secret is: $(head -c 400 "${BODY}")" >&2; exit 1; }
done
stored "${URL}" mcp-carry.token "[refuse-type] refused secrets leave the saved secret"
audited 6 mcp_server_changed mcp-carry.token - "[audit] refused secrets are not audited as saves"
discover_sends "${HASH_A}" "[refuse-type] after refused secrets, discover still sends the saved token"

# No token value anywhere the Console, the file or the audit can show it.
expect "$(get /admin/mcp)" 200 "[leak] the MCP list"
for token in "${TOKEN_A}" "${TOKEN_B}"; do
  if grep -q "${token}" "${BODY}"; then echo "FAIL [leak] GET /admin/mcp showed a token" >&2; exit 1; fi
  if grep -q "${token}" "${DATA}/mcp/servers.json"; then echo "FAIL [leak] servers.json holds a token" >&2; exit 1; fi
  if grep -q "${token}" "${AUDIT}"; then echo "FAIL [leak] the audit log holds a token" >&2; exit 1; fi
done

echo "PASS: MCP server secret (#643): an omitted secret keeps the saved one (answer, list, token on discover), null removes it (no Authorization), a name replaces it, a new address without secret is refused, a non-name is refused and the secret stays, every save audited, no token in the list, file or audit"
