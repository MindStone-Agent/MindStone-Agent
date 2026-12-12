#!/usr/bin/env bash
# The gateway keeps the last config it read, and config writes are atomic.
#   S. No gateway source calls loadMindStoneConfig( around the last-good reader.
#   F. First start with no config, and with one that doesn't load: /health answers; the service-token routes (sessions,
#      history, an owner chat turn, an admin route) and a WebSocket upgrade answer 503, with the token or without. A
#      config written afterwards is read without a restart.
#   L. A running gateway whose config.json then doesn't load (unparseable, a JSON number, removed). For each, without
#      the token: /chat/history, /chat/sessions, an owner chat turn and an admin route (with the admin credential) are
#      401, and a WebSocket upgrade is refused. With the token the gateway keeps serving on the last config:
#      - the history reads; the admin gate still holds (a USER role with the admin credential: 403);
#      - a chat turn and the model list, which need the whole config (classification, routing.nonOwnerAgents), are
#        refused (503 config_error), never run without those settings;
#      - the sandbox egress allow-list file keeps its list;
#      - the provider key source policy still refuses the gateway's token variable;
#      - the log says once that the file doesn't load (never its text), and once that it loads again.
#   W. Atomic writes: a reader parses config.json in a loop while the CLI's writer (writeMindStoneConfig) rewrites it
#      300 times and while admin config writes run; no read is ever a partial file. A config kept 0600 stays 0600 and
#      one reached through a link keeps the link.
# Binds gateway port base+141. SKIP_BUILD=1 skips the build. Every assertion prints "ok" or "FAIL"; the run goes on after
# a failure and exits 1 at the end if any failed.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-config-read-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 141))"
stop_gateway() {
  if [[ -n "${gateway_pid:-}" ]]; then kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; fi
  gateway_pid=""
}
cleanup() {
  stop_gateway
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export PI_CODING_AGENT_DIR="${TEMP_RUNTIME}/pi-agent"
export CFG_SMOKE_TOKEN="config-read-smoke-service-token"
export CFG_SMOKE_ADMIN_TOKEN="config-read-smoke-admin-credential"
export MINDSTONE_EGRESS_ALLOW_FILE="${TEMP_RUNTIME}/egress-allow.txt"
export PROJECT_ROOT
CONFIG="${TEMP_RUNTIME}/mindstone/config.json"
GOOD="${TEMP_RUNTIME}/config.good.json"
LOG="${TEMP_RUNTIME}/gateway.log"
export CONFIG GOOD LOG
cd "${PROJECT_ROOT}"
echo "== Gateway config read smoke test =="
if [[ "${SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"

failed=0
block() { "$@" || failed=$((failed + 1)); }
say() { if [[ "$1" == ok ]]; then echo "ok $2"; else echo "FAIL $2"; failed=$((failed + 1)); fi; }

# S. Every config read in the gateway goes through the last-good reader (readGatewayConfigFile): no source file of the
# gateway calls loadMindStoneConfig( itself (a new direct read, from a merge or a new route, fails here).
direct="$(grep -n "loadMindStoneConfig(" packages/mindstone-gateway/src/*.ts packages/mindstone-gateway/src/connectors/*.ts || true)"
[[ -z "${direct}" ]] && say ok "S no gateway source reads the config file around the last-good reader" || say fail "S no gateway source reads the config file around the last-good reader: ${direct}"

# The config every phase starts from: token auth, the admin credential, mock routing, two agents with Console users
# limited to the default one, classification on, one egress domain.
python3 - <<'PY'
import json, os, pathlib
p = pathlib.Path(os.environ["CONFIG"])
c = json.loads(p.read_text())
gw = c.setdefault("gateway", {})
gw["auth"] = {"mode": "token", "tokenEnv": "CFG_SMOKE_TOKEN"}
gw["admin"] = {"tokenEnv": "CFG_SMOKE_ADMIN_TOKEN"}
gw["http"] = {"chatCompletions": {"enabled": True}}
c["routing"] = {"mode": "mock", "defaultAgentId": "default", "defaultModel": "mindstone/mock", "mock": {"responsePrefix": "config-read-smoke"}, "nonOwnerAgents": []}
c.setdefault("agents", {})["research"] = {**c["agents"]["default"], "id": "research"}
c["classification"] = {"enabled": True}
c.setdefault("sandbox", {})["egress"] = {"allow": ["kept.example.com"]}
p.write_text(json.dumps(c, indent=2) + "\n")
pathlib.Path(os.environ["GOOD"]).write_text(p.read_text())
PY

start_gateway() {
  echo "--- start $(date +%s)" >>"${LOG}"
  ./scripts/start-gateway.sh >>"${LOG}" 2>&1 &
  gateway_pid=$!
  for _ in $(seq 1 60); do curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1 && return 0; sleep 0.25; done
  echo "FAIL the gateway did not start"; tail -n 30 "${LOG}"; exit 1
}

cat >"${TEMP_RUNTIME}/client.mjs" <<'JS'
import { readFileSync } from "node:fs";
export const base = `http://127.0.0.1:${process.env.MINDSTONE_AGENT_GATEWAY_PORT}`;
export const TOKEN = { authorization: `Bearer ${process.env.CFG_SMOKE_TOKEN}` };
export const ADMIN_CREDENTIAL = { "x-mindstone-admin-token": process.env.CFG_SMOKE_ADMIN_TOKEN };
let failures = 0;
export function check(name, condition, detail = "") {
  if (condition) console.log(`ok ${name}`);
  else {
    failures += 1;
    console.log(`FAIL ${name}: ${typeof detail === "string" ? detail : JSON.stringify(detail)}`.slice(0, 500));
  }
}
export function finish() {
  if (failures) process.exit(1);
}
export async function send(method, path, headers = {}, body) {
  try {
    const response = await fetch(`${base}${path}`, { method, headers: { ...(body !== undefined ? { "content-type": "application/json" } : {}), ...headers }, body: body === undefined ? undefined : JSON.stringify(body), signal: AbortSignal.timeout(10_000) });
    const text = await response.text();
    let json;
    try { json = JSON.parse(text); } catch { json = { text }; }
    return { status: response.status, body: json };
  } catch (error) {
    return { status: 0, body: { error: error.message } };
  }
}
export const chatBody = (model = "mindstone/default", content = "hello") => ({ model, messages: [{ role: "user", content }] });
/** "open", "refused" (the upgrade was answered with an error), or "error". */
export function upgrade(headers = {}) {
  return new Promise((resolve) => {
    const ws = new WebSocket(`${base.replace("http", "ws")}/rpc`, { headers });
    const timer = setTimeout(() => resolve("timeout"), 5000);
    ws.addEventListener("open", () => { clearTimeout(timer); ws.close(); resolve("open"); }, { once: true });
    ws.addEventListener("error", () => { clearTimeout(timer); resolve("refused"); }, { once: true });
  });
}
export const log = () => { try { return readFileSync(process.env.LOG, "utf8"); } catch { return ""; } };
JS
client() { (cd "${TEMP_RUNTIME}" && node --input-type=module -); }

# ---------------------------------------------------------------------------------------------------------------------
echo "-- F: first start with no config, then with one that doesn't load"
for variant in missing unparseable; do
  if [[ "${variant}" == missing ]]; then rm -f "${CONFIG}"; else printf '{ "gateway": ' >"${CONFIG}"; fi
  start_gateway
  VARIANT="${variant}" block client <<'JS'
import { ADMIN_CREDENTIAL, TOKEN, chatBody, check, finish, send, upgrade } from "./client.mjs";
const v = process.env.VARIANT;
const health = await send("GET", "/health");
check(`F ${v}: /health answers`, health.status === 200, health);
for (const [label, headers] of [["without the token", {}], ["with the token", TOKEN]]) {
  const sessions = await send("GET", "/chat/sessions", headers);
  check(`F ${v}: sessions ${label}: 503`, sessions.status === 503, sessions);
  const history = await send("GET", "/chat/history?sessionKey=agent%3Adefault%3Amain", headers);
  check(`F ${v}: history ${label}: 503`, history.status === 503, history);
  const turn = await send("POST", "/v1/chat/completions", headers, chatBody());
  check(`F ${v}: owner chat turn ${label}: 503`, turn.status === 503, turn);
  const admin = await send("GET", "/admin/status", { ...headers, ...ADMIN_CREDENTIAL, "x-mindstone-user-role": "admin" });
  check(`F ${v}: admin route ${label}: 503`, admin.status === 503, admin);
  check(`F ${v}: WebSocket upgrade ${label}: refused`, (await upgrade(headers)) === "refused");
}
finish();
JS
  cp "${GOOD}" "${CONFIG}"
  VARIANT="${variant}" block client <<'JS'
import { TOKEN, check, finish, send } from "./client.mjs";
const without = await send("GET", "/chat/sessions");
const withToken = await send("GET", "/chat/sessions", TOKEN);
check(`F ${process.env.VARIANT}: a config written afterwards is read without a restart`, without.status === 401 && withToken.status === 200, { without: without.status, withToken: withToken.status });
finish();
JS
  stop_gateway
done

# ---------------------------------------------------------------------------------------------------------------------
echo "-- L: a running gateway whose config then doesn't load"
cp "${GOOD}" "${CONFIG}"
start_gateway
block client <<'JS'
import { TOKEN, chatBody, check, finish, send } from "./client.mjs";
const seeded = await send("POST", "/chat/inject", TOKEN, { sessionKey: "agent:default:main", role: "user", text: "seeded before the config broke" });
check("L setup: a session to read", seeded.status === 201, seeded);
const turn = await send("POST", "/v1/chat/completions", TOKEN, chatBody());
check("L setup: classification is on (a reply carries its classification)", turn.status === 200 && turn.body.mindstone?.classification !== undefined, turn.body.mindstone);
finish();
JS
for _ in $(seq 1 20); do [[ -s "${MINDSTONE_EGRESS_ALLOW_FILE}" ]] && break; sleep 0.25; done
grep -q "kept.example.com" "${MINDSTONE_EGRESS_ALLOW_FILE}" 2>/dev/null && say ok "L setup: the egress allow-list file has the domain" || say fail "L setup: the egress allow-list file has the domain"

for variant in unparseable number missing; do
  case "${variant}" in
    unparseable) printf '{ "gateway": { "auth": ' >"${CONFIG}" ;;
    number) printf '5\n' >"${CONFIG}" ;;
    missing) rm -f "${CONFIG}" ;;
  esac
  VARIANT="${variant}" block client <<'JS'
import { readFileSync } from "node:fs";
import { ADMIN_CREDENTIAL, TOKEN, chatBody, check, finish, send, upgrade } from "./client.mjs";
const v = process.env.VARIANT;
// Without the token: still refused, as with the last config that loaded.
check(`L ${v}: history without the token: 401`, (await send("GET", "/chat/history?sessionKey=agent%3Adefault%3Amain")).status === 401);
check(`L ${v}: sessions without the token: 401`, (await send("GET", "/chat/sessions")).status === 401);
check(`L ${v}: owner chat turn without the token: 401`, (await send("POST", "/v1/chat/completions", {}, chatBody())).status === 401);
check(`L ${v}: admin route with only the admin credential: 401`, (await send("GET", "/admin/status", { ...ADMIN_CREDENTIAL, "x-mindstone-user-role": "admin" })).status === 401);
check(`L ${v}: WebSocket upgrade without the token: refused`, (await upgrade({})) === "refused");
// With the token: the last config that loaded.
const history = await send("GET", "/chat/history?sessionKey=agent%3Adefault%3Amain", TOKEN);
check(`L ${v}: with the token, the history still reads`, history.status === 200 && history.body.entries?.some((e) => e.text === "seeded before the config broke"), history.status);
// A chat turn needs the whole config (routing, classification, which agents a Console user may address): it is refused
// while the file doesn't load, never run without those settings.
const turn = await send("POST", "/v1/chat/completions", TOKEN, chatBody());
check(`L ${v}: with the token, an owner chat turn is refused while the file doesn't load (no turn without classification)`, turn.status === 503 && turn.body.error?.code === "config_error", turn);
const userGate = await send("GET", "/admin/status", { ...TOKEN, ...ADMIN_CREDENTIAL, "x-mindstone-user-role": "user", "x-mindstone-user-id": "u1" });
check(`L ${v}: the admin gate still refuses a USER role: 403`, userGate.status === 403, userGate);
const adminOk = await send("GET", "/admin/status", { ...TOKEN, ...ADMIN_CREDENTIAL, "x-mindstone-user-role": "admin", "x-mindstone-user-id": "a1" });
check(`L ${v}: control: the admin role with the admin credential reads /admin/status`, adminOk.status === 200, adminOk.status);
const named = await send("POST", "/v1/chat/completions", { ...TOKEN, "x-mindstone-user-id": "u1", "x-mindstone-user-role": "user", "x-mindstone-conversation-id": `c-${v}` }, chatBody("mindstone/research"));
check(`L ${v}: a Console user's turn naming another agent is refused, never run without routing.nonOwnerAgents`, named.status === 503 && named.body.error?.code === "config_error", named);
const models = await send("GET", "/v1/models", { ...TOKEN, "x-mindstone-user-id": "u1", "x-mindstone-user-role": "user" });
check(`L ${v}: a Console user's model list is refused, never listed without routing.nonOwnerAgents`, models.status === 503, models);
finish();
JS
  grep -q "kept.example.com" "${MINDSTONE_EGRESS_ALLOW_FILE}" 2>/dev/null && say ok "L ${variant}: the egress allow-list keeps its domain" || say fail "L ${variant}: the egress allow-list keeps its domain"
  cp "${GOOD}" "${CONFIG}"
  curl -s -H "authorization: Bearer ${CFG_SMOKE_TOKEN}" "http://127.0.0.1:${GATEWAY_PORT}/chat/sessions" >/dev/null
done
# The provider key source policy, in one process that read the config before it broke.
block client <<'JS'
import { rmSync, writeFileSync, readFileSync } from "node:fs";
import { check, finish } from "./client.mjs";
const { providerKeySourcePolicy } = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-gateway/dist/provider-key-sources.js`);
const ask = () => providerKeySourcePolicy.allows({ kind: "env", name: "CFG_SMOKE_TOKEN" });
check("L the provider key source policy refuses the gateway's token variable", ask() === false);
const good = readFileSync(process.env.CONFIG, "utf8");
for (const [v, write] of [["unparseable", () => writeFileSync(process.env.CONFIG, '{ "gateway": ')], ["number", () => writeFileSync(process.env.CONFIG, "5\n")], ["missing", () => rmSync(process.env.CONFIG)]]) {
  write();
  check(`L ${v}: the provider key source policy still refuses the gateway's token variable`, ask() === false);
  writeFileSync(process.env.CONFIG, good);
  ask();
}
finish();
JS
stops="$(grep -c "\[config\] .* doesn't load; the gateway keeps the last config" "${LOG}" || true)"
again="$(grep -c "\[config\] .* loads again" "${LOG}" || true)"
[[ "${stops}" -ge 3 && "${stops}" == "${again}" ]] && say ok "L the log says when the file stops and starts loading (${stops} times each)" || say fail "L the log says when the file stops and starts loading (stops ${stops}, again ${again})"
grep -q '"auth": $\|{ "gateway"' "${LOG}" && say fail "L the log never holds the file's text" || say ok "L the log never holds the file's text"
stop_gateway

# ---------------------------------------------------------------------------------------------------------------------
echo "-- W: atomic writes"
cp "${GOOD}" "${CONFIG}"
chmod 600 "${CONFIG}"
start_gateway
# A reader that parses the file in a loop until told to stop, counting reads and partial ones.
cat >"${TEMP_RUNTIME}/reader.mjs" <<'JS'
import { existsSync, readFileSync, writeFileSync } from "node:fs";
const [file, stop, out] = process.argv.slice(2);
let reads = 0, torn = 0, missing = 0;
while (!existsSync(stop)) {
  let text;
  try { text = readFileSync(file, "utf8"); } catch { missing += 1; continue; }
  reads += 1;
  try { JSON.parse(text); } catch { torn += 1; }
}
writeFileSync(out, JSON.stringify({ reads, torn, missing }));
JS
reader() { rm -f "${TEMP_RUNTIME}/stop"; node "${TEMP_RUNTIME}/reader.mjs" "${CONFIG}" "${TEMP_RUNTIME}/stop" "${TEMP_RUNTIME}/reads-$1.json" & reader_pid=$!; }
# The CLI's writer: 300 rewrites of a large config.
reader cli
block client <<'JS'
import { readFileSync } from "node:fs";
import { check, finish } from "./client.mjs";
const { writeMindStoneConfig } = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-core/dist/index.js`);
const good = JSON.parse(readFileSync(process.env.GOOD, "utf8"));
for (let i = 0; i < 300; i += 1) writeMindStoneConfig(process.env.CONFIG, { ...good, padding: { note: "x".repeat(200_000 + (i % 7) * 50_000), i } });
writeMindStoneConfig(process.env.CONFIG, good);
check("W the CLI writer finished 300 writes", true);
finish();
JS
touch "${TEMP_RUNTIME}/stop"; wait "${reader_pid}"
CLI_READS="$(cat "${TEMP_RUNTIME}/reads-cli.json")"
node -e 'const r = JSON.parse(process.argv[1]); process.exit(r.reads >= 50 && r.torn === 0 && r.missing === 0 ? 0 : 1)' "${CLI_READS}" && say ok "W concurrent reads never see a partial file (CLI writer: ${CLI_READS})" || say fail "W concurrent reads never see a partial file (CLI writer: ${CLI_READS})"
mode="$(stat -f %Lp "${CONFIG}" 2>/dev/null || stat -c %a "${CONFIG}")"
[[ "${mode}" == 600 ]] && say ok "W a 0600 config stays 0600 after the CLI writer" || say fail "W a 0600 config stays 0600 after the CLI writer (now ${mode})"
# The admin API's writer: config writes while the reader runs.
reader admin
block client <<'JS'
import { ADMIN_CREDENTIAL, TOKEN, check, finish, send } from "./client.mjs";
const headers = { ...TOKEN, ...ADMIN_CREDENTIAL, "x-mindstone-user-role": "admin", "x-mindstone-user-id": "a1" };
let ok = 0;
for (let i = 0; i < 60; i += 1) {
  const r = await send("PATCH", "/admin/config/agents", headers, { default: { description: `write ${i}` } });
  if (r.status === 200) ok += 1;
}
check("W the admin writer finished 60 writes", ok === 60, `${ok} of 60`);
finish();
JS
touch "${TEMP_RUNTIME}/stop"; wait "${reader_pid}"
ADMIN_READS="$(cat "${TEMP_RUNTIME}/reads-admin.json")"
node -e 'const r = JSON.parse(process.argv[1]); process.exit(r.reads >= 50 && r.torn === 0 && r.missing === 0 ? 0 : 1)' "${ADMIN_READS}" && say ok "W concurrent reads never see a partial file (admin writer: ${ADMIN_READS})" || say fail "W concurrent reads never see a partial file (admin writer: ${ADMIN_READS})"
stop_gateway
# A config reached through a link keeps the link; the target gets the write.
mv "${CONFIG}" "${TEMP_RUNTIME}/config.target.json"
ln -s "${TEMP_RUNTIME}/config.target.json" "${CONFIG}"
block client <<'JS'
import { lstatSync, readFileSync } from "node:fs";
import { check, finish } from "./client.mjs";
const { writeMindStoneConfig } = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-core/dist/index.js`);
writeMindStoneConfig(process.env.CONFIG, { ...JSON.parse(readFileSync(process.env.GOOD, "utf8")), linked: true });
check("W a linked config keeps its link", lstatSync(process.env.CONFIG).isSymbolicLink());
check("W the link's target gets the write", JSON.parse(readFileSync(`${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/config.target.json`, "utf8")).linked === true);
finish();
JS

if [[ "${failed}" -gt 0 ]]; then
  echo "Gateway config read smoke test: ${failed} failed"
  exit 1
fi
echo "Gateway config read smoke test passed."
