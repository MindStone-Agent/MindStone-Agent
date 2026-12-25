#!/usr/bin/env bash
# The gateway keeps the last config it read, and config writes are atomic.
#   S. Every gateway decision reads through one reader: no gateway source calls loadMindStoneConfig( around it.
#   F. First start with no config, and with one that doesn't load (unparseable, a JSON list): /health answers; the
#      service-token routes (sessions, history, an owner chat turn, an admin route) and a WebSocket upgrade answer 503,
#      with the token or without; the log says once why. A config written afterwards is read without a restart.
#   L. A running gateway whose config.json then doesn't load (unparseable, a JSON number, a JSON list, removed). For
#      each, without the token: /chat/history, /chat/sessions, an owner chat turn and an admin route (with the admin
#      credential) are 401, and a WebSocket upgrade is refused. With the token the gateway keeps serving on the last
#      config:
#      - the history reads; the admin gate still holds (a USER role with the admin credential: 403);
#      - the OpenAI-compatible routes (a chat completion, the model list) are refused (503 config_error), never run
#        without the whole config (classification, routing.nonOwnerAgents);
#      - other turns (/chat/send, RPC chat.send, /agents/default/runs) run on the last config that loaded;
#      - /status reports the file as it is (ok: false, with the config error);
#      - the sandbox egress allow-list file keeps its list;
#      - the provider key source policy still refuses the gateway's token variable;
#      - the log says once that the file doesn't load (never its text), and once that it loads again.
#      A config that loads replaces the last one (a new service token takes effect without a restart). The doctor
#      names a config that isn't a JSON object as that.
#   C. Data classification for a model call outside any turn's scope, in a gateway process whose file stops loading
#      before any such call: still refused, on the last config that loaded.
#   W. Atomic writes: a reader parses config.json in a loop while the CLI's writer (writeMindStoneConfig) rewrites it
#      300 times, while admin config writes run and while the approval egress writer adds and removes a domain; no read
#      is ever a partial file. A config kept 0600 stays 0600, and one reached through a link keeps the link (the CLI
#      writer and the Docker entrypoint).
# Binds gateway ports base+141 and base+142. SKIP_BUILD=1 skips the build. Every assertion prints "ok" or "FAIL"; the
# run goes on after a failure and exits 1 at the end if any failed.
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
export CFG_SMOKE_TOKEN_2="config-read-smoke-service-token-2"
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
# file_mode <path>: the file's mode as octal digits (600). GNU stat first: on Linux `stat -f` means file-system
# status and prints a report for the path before failing on the format, so the mode read with BSD's `stat -f %Lp`
# first held that report too (#608). The BSD/macOS form is the fallback.
file_mode() {
  local mode
  mode="$(stat -c '%a' "$1" 2>/dev/null || true)"
  [[ "${mode}" =~ ^[0-7]+$ ]] || mode="$(stat -f '%Lp' "$1" 2>/dev/null || true)"
  printf '%s' "${mode}"
}

# S. Every gateway decision reads through the last-good reader (readGatewayConfigFile): no source file of the gateway
# calls loadMindStoneConfig( itself (a new direct read, from a merge or a new route, fails here). Status and doctor
# report the file as it is, through core.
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
: >"${LOG}"
for variant in missing unparseable array; do
  case "${variant}" in
    missing) rm -f "${CONFIG}" ;;
    unparseable) printf '{ "gateway": ' >"${CONFIG}" ;;
    array) printf '[]\n' >"${CONFIG}" ;;
  esac
  log_from="$(($(wc -l <"${LOG}") + 1))"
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
  before_first_load="$(tail -n +"${log_from}" "${LOG}" | grep -c "\[config\] .* doesn't load; requests behind the service-token check answer 503 until it does" || true)"
  [[ "${before_first_load}" == 1 ]] && say ok "F ${variant}: the log says once why requests answer 503 before the first load" || say fail "F ${variant}: the log says once why requests answer 503 before the first load (${before_first_load} times)"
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
L_LOG_FROM="$(($(wc -l <"${LOG}") + 1))"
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

for variant in unparseable number array missing; do
  case "${variant}" in
    unparseable) printf '{ "gateway": { "auth": ' >"${CONFIG}" ;;
    number) printf '5\n' >"${CONFIG}" ;;
    array) printf '[]\n' >"${CONFIG}" ;;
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
// Other turns run on the last config that loaded: its mock routing answers, and its classification labels the message.
const ranOnLast = (r, body) => r.status === 200 && body?.ok === true && body?.provider === "mock" && body?.userEntry?.classification !== undefined;
const chatSend = await send("POST", "/chat/send", TOKEN, { text: `chat send while ${v}` });
check(`L ${v}: with the token, /chat/send runs on the last config that loaded`, ranOnLast(chatSend, chatSend.body), chatSend);
const rpcSend = await send("POST", "/rpc", TOKEN, { jsonrpc: "2.0", id: 1, method: "chat.send", params: { message: `rpc chat.send while ${v}` } });
check(`L ${v}: with the token, RPC chat.send runs on the last config that loaded`, ranOnLast(rpcSend, rpcSend.body?.result), rpcSend);
const run = await send("POST", "/agents/default/runs", TOKEN, { input: `agent run while ${v}` });
check(`L ${v}: with the token, /agents/default/runs runs on the last config that loaded`, ranOnLast(run, run.body), run);
// Status reports the file as it is.
const status = await send("GET", "/status", TOKEN);
check(`L ${v}: /status reports the file as it is (ok: false, with the config error)`, status.body?.ok === false && typeof status.body?.config?.error === "string" && status.body.config.error.length > 0, { status: status.status, ok: status.body?.ok, config: status.body?.config });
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
// Each call names a provider: the policy refuses any value no provider is named for before it reads the config (#631),
// so an unnamed call would be refused whatever the config held, and these checks could never fail. openai isn't a
// pinned provider, so its answer comes from the config. The unrelated variable is the control: it is allowed, so a
// refusal of the token variable comes from the config's credential names, not from the fail-closed rule.
const PROVIDER = { providerId: "openai" };
const ask = () => providerKeySourcePolicy.allows({ kind: "env", name: "CFG_SMOKE_TOKEN" }, PROVIDER);
const askOther = () => providerKeySourcePolicy.allows({ kind: "env", name: "CFG_SMOKE_UNRELATED_KEY" }, PROVIDER);
check("L control: the provider key source policy allows a variable the config doesn't name as a credential", askOther() === true);
check("L control: with no provider named, the policy refuses (#631), so each check below names one", providerKeySourcePolicy.allows({ kind: "env", name: "CFG_SMOKE_UNRELATED_KEY" }) === false);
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
stops="$(tail -n +"${L_LOG_FROM}" "${LOG}" | grep -c "\[config\] .* doesn't load; the gateway keeps the last config" || true)"
again="$(tail -n +"${L_LOG_FROM}" "${LOG}" | grep -c "\[config\] .* loads again" || true)"
[[ "${stops}" -ge 4 && "${stops}" == "${again}" ]] && say ok "L the log says when the file stops and starts loading (${stops} times each)" || say fail "L the log says when the file stops and starts loading (stops ${stops}, again ${again})"
grep -q '"auth": $\|{ "gateway"' "${LOG}" && say fail "L the log never holds the file's text" || say ok "L the log never holds the file's text"
# A config that loads replaces the last one: a new service token takes effect without a restart.
python3 - <<'PY'
import json, os, pathlib
p = pathlib.Path(os.environ["CONFIG"]); c = json.loads(p.read_text())
c["gateway"]["auth"] = {"mode": "token", "tokenEnv": "CFG_SMOKE_TOKEN_2"}
p.write_text(json.dumps(c, indent=2) + "\n")
PY
block client <<'JS'
import { TOKEN, check, finish, send } from "./client.mjs";
const NEW = { authorization: `Bearer ${process.env.CFG_SMOKE_TOKEN_2}` };
check("L a config that loads replaces the last one: the old token is refused", (await send("GET", "/chat/sessions", TOKEN)).status === 401);
check("L a config that loads replaces the last one: the new token is accepted", (await send("GET", "/chat/sessions", NEW)).status === 200);
finish();
JS
cp "${GOOD}" "${CONFIG}"
stop_gateway
# The doctor names a config that parses but isn't a JSON object as that, not as one that doesn't parse.
printf '[]\n' >"${CONFIG}"
block client <<'JS'
import { check, finish } from "./client.mjs";
const { getMindStoneDoctorReport } = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-core/dist/index.js`);
const parse = getMindStoneDoctorReport().checks.find((c) => c.id === "config.parse");
check("L array: the doctor says the config is not a JSON object", parse?.severity === "fail" && parse?.title === "Config is a JSON object", parse);
finish();
JS
cp "${GOOD}" "${CONFIG}"

# ---------------------------------------------------------------------------------------------------------------------
echo "-- C: classification for a model call outside any turn's scope, while the file doesn't load"
cp "${GOOD}" "${CONFIG}"
# Run in a subshell: env.sh sets the runtime paths the gateway reads, as start-gateway.sh does.
classification_phase() (
  # shellcheck disable=SC1091
  source ./scripts/env.sh
  MINDSTONE_AGENT_GATEWAY_PORT="$((SMOKE_PORT_BASE + 142))" client
)
block classification_phase <<'JS'
import { readFileSync, rmSync, writeFileSync } from "node:fs";
import { check, finish } from "./client.mjs";
const root = process.env.PROJECT_ROOT;
const { startGateway } = await import(`${root}/packages/mindstone-gateway/dist/index.js`);
const { checkClassifiedModelCall } = await import(`${root}/packages/mindstone-core/dist/index.js`);
const good = readFileSync(process.env.CONFIG, "utf8");
const gateway = await startGateway({ host: "127.0.0.1", port: Number(process.env.MINDSTONE_AGENT_GATEWAY_PORT) });
const refused = () => { try { checkClassifiedModelCall("openai/config-read-smoke"); return false; } catch { return true; } };
try {
  // The file stops loading before any out-of-scope call has been checked in this process.
  rmSync(process.env.CONFIG);
  check("C removed before any model call: an out-of-scope model call is still refused", refused());
  writeFileSync(process.env.CONFIG, '{ "classification": ');
  check("C unparseable before any model call: an out-of-scope model call is still refused", refused());
  writeFileSync(process.env.CONFIG, good);
  check("C control: with the file loading, an out-of-scope model call is refused", refused());
  const off = JSON.parse(good); off.classification = { enabled: false };
  writeFileSync(process.env.CONFIG, JSON.stringify(off, null, 2) + "\n");
  check("C control: with classification off in the file, an out-of-scope model call is allowed", !refused());
  rmSync(process.env.CONFIG);
  check("C control: removed after classification was turned off, the last config that loaded still allows it", !refused());
} finally {
  writeFileSync(process.env.CONFIG, good);
  await gateway.close();
}
finish();
process.exit(0);
JS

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
mode="$(file_mode "${CONFIG}")"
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
# The approval egress writer (changeSandboxEgressDomain): 300 adds and removes of a domain in a large config.
block client <<'JS'
import { readFileSync } from "node:fs";
import { check, finish } from "./client.mjs";
const { writeMindStoneConfig } = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-core/dist/index.js`);
const good = JSON.parse(readFileSync(process.env.GOOD, "utf8"));
writeMindStoneConfig(process.env.CONFIG, { ...good, padding: { note: "x".repeat(400_000) } });
check("W setup: a large config for the egress writer", readFileSync(process.env.CONFIG, "utf8").length > 400_000);
finish();
JS
reader egress
block client <<'JS'
import { check, finish } from "./client.mjs";
const { changeSandboxEgressDomain } = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-core/dist/index.js`);
let changed = 0;
for (let i = 0; i < 150; i += 1) {
  if (changeSandboxEgressDomain(process.env.CONFIG, "added.example.com", "add").changed) changed += 1;
  if (changeSandboxEgressDomain(process.env.CONFIG, "added.example.com", "remove").changed) changed += 1;
}
check("W the egress writer finished 300 writes", changed === 300, `${changed} of 300`);
finish();
JS
touch "${TEMP_RUNTIME}/stop"; wait "${reader_pid}"
EGRESS_READS="$(cat "${TEMP_RUNTIME}/reads-egress.json")"
node -e 'const r = JSON.parse(process.argv[1]); process.exit(r.reads >= 50 && r.torn === 0 && r.missing === 0 ? 0 : 1)' "${EGRESS_READS}" && say ok "W concurrent reads never see a partial file (approval egress writer: ${EGRESS_READS})" || say fail "W concurrent reads never see a partial file (approval egress writer: ${EGRESS_READS})"
mode="$(file_mode "${CONFIG}")"
[[ "${mode}" == 600 ]] && say ok "W a 0600 config stays 0600 after the egress writer" || say fail "W a 0600 config stays 0600 after the egress writer (now ${mode})"
cp "${GOOD}" "${CONFIG}"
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
# The Docker entrypoint's merge (run here with a no-op command in place of the gateway) on a config reached through a
# link: the link stays, its target gets the merge, and no temporary file is left.
ENTRYPOINT_ADMIN_SHA="$(node -e 'process.stdout.write(require("node:crypto").createHash("sha256").update(process.argv[1]).digest("hex"))' "config-read-smoke-entrypoint-admin")"
if MINDSTONE_AGENT_GATEWAY_TOKEN="config-read-smoke-entrypoint-token" MINDSTONE_ADMIN_TOKEN_SHA256="${ENTRYPOINT_ADMIN_SHA}" \
  ./scripts/docker-gateway-entrypoint.sh true >"${TEMP_RUNTIME}/entrypoint.log" 2>&1 </dev/null; then
  say ok "W setup: the Docker entrypoint ran"
else
  say fail "W setup: the Docker entrypoint ran: $(tail -n 5 "${TEMP_RUNTIME}/entrypoint.log")"
fi
block client <<'JS'
import { lstatSync, readFileSync, readdirSync } from "node:fs";
import { check, finish } from "./client.mjs";
const runtime = process.env.MINDSTONE_AGENT_RUNTIME_DIR;
check("W the Docker entrypoint keeps a linked config's link", lstatSync(process.env.CONFIG).isSymbolicLink());
const target = JSON.parse(readFileSync(`${runtime}/config.target.json`, "utf8"));
check("W the Docker entrypoint's merge lands in the link's target", target.gateway?.auth?.tokenFile === "secrets/gateway-token", target.gateway?.auth);
const leftovers = [...readdirSync(runtime), ...readdirSync(`${runtime}/mindstone`)].filter((name) => name.includes(".entrypoint."));
check("W the Docker entrypoint leaves no temporary file", leftovers.length === 0, leftovers);
finish();
JS

if [[ "${failed}" -gt 0 ]]; then
  echo "Gateway config read smoke test: ${failed} failed"
  exit 1
fi
echo "Gateway config read smoke test passed."
