#!/usr/bin/env bash
# Provider key sources smoke (GHSA-95v5-rhf2-g45c): refused provider key and header values are not used;
# the host-only flag MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES=1 allows them.
#
# A real gateway (base+90) and a stub OpenAI-compatible provider (base+92) on loopback, run on the Pi agent
# directory (PI_CODING_AGENT_DIR) and on a second directory that routing.pi.agentDir names; plus in-process
# checks of each loader, the CLI sign-in runtime, the flag's start-time read and a Pi base without the hook.
# Each provider below is one case; p-ok is a plain provider that answers in every phase.
# Binds base+90 and base+92: serialize per smoke protocol. Synthetic sentinel values only; no live model calls.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The processes listening on a port, through lsof or ss; on a host with neither the smoke stops here, saying so (#705).
source "${SCRIPT_DIR}/lib/port-listeners.sh"
port_listeners_require
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-key-sources-smoke.XXXXXX")"
TEMP_RUNTIME="$(cd "${TEMP_RUNTIME}" && pwd -P)"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 90))"
STUB_PORT="$((SMOKE_PORT_BASE + 92))"
stop_gateway() {
  if [[ -n "${gateway_pid:-}" ]]; then kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; unset gateway_pid; fi
  stop_port_listeners "${GATEWAY_PORT}"
}
cleanup() {
  stop_gateway
  if [[ -n "${stub_pid:-}" ]]; then kill "${stub_pid}" >/dev/null 2>&1 || true; wait "${stub_pid}" >/dev/null 2>&1 || true; fi
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
unset MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export PI_CODING_AGENT_DIR="${TEMP_RUNTIME}/pi-agent"
export ROUTING_AGENT_DIR="${TEMP_RUNTIME}/routing-agent"
export STUB_LOG="${TEMP_RUNTIME}/stub.log"
export STUB_PORT GATEWAY_PORT PROJECT_ROOT
# Sentinel values the gateway's own settings and environment hold.
export SMOKE_GW_TOKEN="key-sources-smoke-service-token-5521-???~~~"
export SMOKE_GW_PASSWORD="key-sources-smoke-password-5521"
export MINDSTONE_AGENT_GATEWAY_TOKEN="key-sources-smoke-default-name-5521"
export SMOKE_FILE_TOKEN="ks-file-5521"
export SMOKE_ADMIN_TOKEN="key-sources-smoke-admin-token-5521"
export SMOKE_VAL_2="${SMOKE_GW_TOKEN}"
export SMOKE_VAL_6="${SMOKE_ADMIN_TOKEN}"
export SMOKE_VAL_7="${SMOKE_FILE_TOKEN}"
export SMOKE_VAL_8="Bearer ${SMOKE_GW_TOKEN}"
export SMOKE_VAL_10="id=${SMOKE_GW_TOKEN};"
SMOKE_VAL_11="$(printf '%s' "${SMOKE_GW_TOKEN}" | base64)"; export SMOKE_VAL_11
export SMOKE_VAL_12="Bearer ${SMOKE_FILE_TOKEN}"
SMOKE_VAL_13="Basic $(printf '%s' "user:${SMOKE_GW_TOKEN}" | base64)"; export SMOKE_VAL_13
export SMOKE_VAL_14="adm:${SMOKE_ADMIN_TOKEN}"
SMOKE_VAL_15="$(node -e 'process.stdout.write(Buffer.from("ab" + process.env.SMOKE_GW_TOKEN).toString("base64url"))')"; export SMOKE_VAL_15
# A connector's token variable (step 7) holding a value with the service token in it.
export SMOKE_CONN_TOKEN="conn-${SMOKE_GW_TOKEN}"
# Each local provider's own variable holding a gateway credential (a local provider's key comes only from a
# stored secret or MINDSTONE_LOCAL_<ID>_API_KEY).
export MINDSTONE_LOCAL_OLLAMA_API_KEY="${SMOKE_VAL_2}"
export MINDSTONE_LOCAL_LMSTUDIO_API_KEY="${SMOKE_VAL_8}"
export MINDSTONE_LOCAL_LOCAL_OPENAI_API_KEY="${SMOKE_VAL_10}"
mkdir -p "${PI_CODING_AGENT_DIR}" "${ROUTING_AGENT_DIR}" "${TEMP_RUNTIME}/work"
: >"${STUB_LOG}"
cd "${PROJECT_ROOT}"
echo "== Provider key sources smoke test =="
if [[ "${SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone; fi
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"

# SMOKE_KEEP_GOING=1 reports every failing phase instead of stopping at the first (to show a base without
# the fix failing each case); the run still exits non-zero.
failures=0
fail() {
  echo "FAIL: $*" >&2
  if [[ "${SMOKE_KEEP_GOING:-}" == "1" ]]; then failures=$((failures + 1)); return 0; fi
  echo "--- gateway log" >&2; tail -n 30 "${TEMP_RUNTIME}/gateway.log" >&2 || true; exit 1
}

# The gateway config. $1: "isolated" (the gateway reads PI_CODING_AGENT_DIR) or "routing" (routing.pi.agentDir).
configure() {
  AGENT_DIR_MODE="$1" python3 - <<'PY'
import json, os, pathlib
root = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"])
p = root / "mindstone" / "config.json"
c = json.loads(p.read_text())
gw = c.setdefault("gateway", {})
# tokenEnv wins; the token file is still the gateway's, so what it holds is a gateway credential.
token_file = root / "mindstone" / "secrets" / "gateway-token"
token_file.parent.mkdir(parents=True, exist_ok=True)
token_file.write_text(os.environ["SMOKE_FILE_TOKEN"] + "\n")
gw["auth"] = {"mode": "token", "tokenEnv": "SMOKE_GW_TOKEN", "passwordEnv": "SMOKE_GW_PASSWORD", "tokenFile": str(token_file)}
gw["admin"] = {"tokenEnv": "SMOKE_ADMIN_TOKEN"}
gw.setdefault("http", {}).setdefault("chatCompletions", {})["enabled"] = True
pi = {"gatewayBuiltinTools": [], "noExtensions": True, "noSkills": True, "noContextFiles": True}
if os.environ["AGENT_DIR_MODE"] == "routing":
    pi["agentDir"] = os.environ["ROUTING_AGENT_DIR"]
c["routing"] = {"mode": "pi-session", "defaultAgentId": "default", "defaultModel": "p-ok/m1", "pi": pi}
c["workspace"] = {"root": str(root / "work")}
p.write_text(json.dumps(c, indent=2) + "\n")
PY
}

# models.json and auth.json in a Pi agent directory. $1: the directory, $2: the sentinels' prefix.
write_provider_files() {
  DIR="$1" TAG="$2" python3 - <<'PY'
import json, os, pathlib
d = pathlib.Path(os.environ["DIR"]); tag = os.environ["TAG"]
stub = "http://127.0.0.1:" + os.environ["STUB_PORT"]
sentinel = lambda case: "!ks-sentinel-" + tag + "-" + case
def provider(pid, **extra):
    entry = {"baseUrl": stub + "/" + pid + "/v1", "api": "openai-completions", "models": [{"id": "m1"}]}
    entry.update(extra)
    return entry
header = lambda value: {"X-Smoke": value}
providers = {
    "p-key": provider("p-key", apiKey=sentinel("key")),
    "p-header": provider("p-header", apiKey="stub-key", headers=header(sentinel("header"))),
    "p-model-header": provider("p-model-header", apiKey="stub-key", models=[{"id": "m1", "headers": header(sentinel("model-header"))}, {"id": "m2"}]),
    "p-override-header": provider("p-override-header", apiKey="stub-key", modelOverrides={"m1": {"headers": header(sentinel("override-header"))}}),
    "p-auth": provider("p-auth"),
    "p-shadow": provider("p-shadow", apiKey=sentinel("shadow")),
    "p-cred-1": provider("p-cred-1", apiKey="stub-key", headers=header("token ${SMOKE_GW_TOKEN}")),
    "p-cred-2": provider("p-cred-2", apiKey="stub-key", headers=header("$SMOKE_VAL_2")),
    "p-cred-3": provider("p-cred-3", apiKey="stub-key", headers=header("${SMOKE_GW_PASSWORD}")),
    "p-cred-4": provider("p-cred-4", apiKey="stub-key", headers=header("${MINDSTONE_AGENT_GATEWAY_TOKEN}")),
    "p-cred-5": provider("p-cred-5", apiKey="stub-key", headers=header("${SMOKE_ADMIN_TOKEN}")),
    "p-cred-6": provider("p-cred-6", apiKey="stub-key", headers=header("$SMOKE_VAL_6")),
    "p-cred-7": provider("p-cred-7", apiKey="stub-key", headers=header("$SMOKE_VAL_7")),
    "p-cred-8": provider("p-cred-8", apiKey="stub-key", headers=header("$SMOKE_VAL_8")),
    "p-cred-9": provider("p-cred-9", headers=header("$SMOKE_VAL_9")),
    "p-cred-10": provider("p-cred-10", apiKey="stub-key", headers=header("$SMOKE_VAL_10")),
    "p-cred-11": provider("p-cred-11", apiKey="stub-key", headers=header("$SMOKE_VAL_11")),
    "p-cred-12": provider("p-cred-12", apiKey="stub-key", headers=header("$SMOKE_VAL_12")),
    "p-cred-13": provider("p-cred-13", apiKey="stub-key", headers=header("$SMOKE_VAL_13")),
    "p-cred-14": provider("p-cred-14", apiKey="stub-key", headers=header("$SMOKE_VAL_14")),
    "p-cred-15": provider("p-cred-15", apiKey="stub-key", headers=header("$SMOKE_VAL_15")),
    "p-dup": provider("p-dup", apiKey=sentinel("dup-key"), headers=header(sentinel("dup-header"))),
    "p-dup (2)": provider("p-dup-2", apiKey=sentinel("dup-2")),
    "p-ok": provider("p-ok", apiKey="stub-key"),
    # A literal key stored before such values were refused: the doctor reports it.
    "p-literal": provider("p-literal", apiKey="Bearer " + os.environ["SMOKE_GW_TOKEN"]),
}
d.mkdir(parents=True, exist_ok=True)
(d / "models.json").write_text(json.dumps({"providers": providers}, indent=2) + "\n")
auth = {
    "p-auth": {"type": "api_key", "key": sentinel("auth")},
    "openai": {"type": "api_key", "key": sentinel("builtin")},
    "p-shadow": {"type": "api_key", "key": "stub-key"},
    "p-cred-9": {"type": "api_key", "key": "stub-key", "env": {"SMOKE_VAL_9": os.environ["SMOKE_GW_TOKEN"]}},
    "p-literal-auth": {"type": "api_key", "key": "Bearer " + os.environ["SMOKE_GW_TOKEN"]},
}
(d / "auth.json").write_text(json.dumps(auth, indent=2) + "\n")
os.chmod(d / "models.json", 0o600); os.chmod(d / "auth.json", 0o600)
PY
}

write_provider_files "${PI_CODING_AGENT_DIR}" isolated
write_provider_files "${ROUTING_AGENT_DIR}" routing

# The stub provider: answers every call at once and writes down the path and the X-Smoke header it was sent.
node -e '
const fs = require("fs");
require("http").createServer((req, res) => {
  let raw = "";
  req.on("data", (chunk) => { raw += chunk; });
  req.on("end", () => {
    fs.appendFileSync(process.env.STUB_LOG, JSON.stringify({ path: req.url, smoke: req.headers["x-smoke"] ?? null, authorization: req.headers["authorization"] ?? null }) + "\n");
    const chunk = (delta, finish) => "data: " + JSON.stringify({ id: "c1", object: "chat.completion.chunk", created: 1, model: "m1", choices: [{ index: 0, delta, finish_reason: finish }] }) + "\n\n";
    res.writeHead(200, { "content-type": "text/event-stream" });
    res.write(chunk({ role: "assistant", content: "stub reply" }, null));
    res.write(chunk({}, "stop"));
    res.end("data: [DONE]\n\n");
  });
}).listen(Number(process.env.STUB_PORT), "127.0.0.1");' &
stub_pid=$!

# $1: "on" starts the gateway with MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES=1 in its environment; "off" without it.
start_gateway() {
  stop_gateway
  if [[ "$1" == "on" ]]; then
    MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES=1 ./scripts/start-gateway.sh >>"${TEMP_RUNTIME}/gateway.log" 2>&1 &
  else
    env -u MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES ./scripts/start-gateway.sh >>"${TEMP_RUNTIME}/gateway.log" 2>&1 &
  fi
  gateway_pid=$!
  for _ in $(seq 1 60); do curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1 && return 0; sleep 0.5; done
  fail "the gateway did not start"
}

# One phase. $1: the sentinels' prefix (the directory the gateway reads), $2: on/off, $3: also expect the
# other directory's lines in the doctor (routing.pi.agentDir names a second directory). TURN_FIRST=1: on a
# fresh gateway, the turns come before the lists and the doctor.
run_phase() {
  TAG="$1" FLAG="$2" OTHER_TAG="${3:-}" TURN_FIRST="${TURN_FIRST:-}" node --input-type=module <<'JS' || fail "phase $1 flag $2 (see above)"
import fs from "node:fs";
const { TAG, FLAG, OTHER_TAG, TURN_FIRST, STUB_LOG, GATEWAY_PORT, SMOKE_GW_TOKEN, SMOKE_ADMIN_TOKEN } = process.env;
const on = FLAG === "on";
const base = `http://127.0.0.1:${GATEWAY_PORT}`;
const label = `[${TAG}, flag ${FLAG}]`;
// Every problem in the phase is reported, then the phase fails.
const problems = [];
const fail = (message) => { problems.push(message); console.error(`FAIL ${label} ${message}`); };
const service = { authorization: `Bearer ${SMOKE_GW_TOKEN}` };
const admin = { ...service, "x-mindstone-admin-token": SMOKE_ADMIN_TOKEN, "x-mindstone-user-role": "admin" };
// Only what the gateway logged during this phase.
const logPath = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/gateway.log`;
const logStart = fs.existsSync(logPath) ? fs.statSync(logPath).size : 0;
const stubLines = () => fs.readFileSync(STUB_LOG, "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line));
// The sentinel values: none may appear in an answer, the log or (without the flag) anything the stub received.
const sentinelNames = ["SMOKE_GW_TOKEN", "SMOKE_GW_PASSWORD", "SMOKE_ADMIN_TOKEN", "SMOKE_FILE_TOKEN", "MINDSTONE_AGENT_GATEWAY_TOKEN", "SMOKE_VAL_11", "SMOKE_VAL_13", "SMOKE_VAL_15"];
const sentinels = Object.fromEntries(sentinelNames.map((name) => [name, process.env[name]]));
const leaks = (text) => ["ks-sentinel", ...Object.values(sentinels)].filter((needle) => text.includes(needle));
async function get(path, headers) {
  const response = await fetch(base + path, { headers, signal: AbortSignal.timeout(60000) });
  const text = await response.text();
  if (response.status !== 200) fail(`GET ${path}: status ${response.status} ${text.slice(0, 300)}`);
  return text;
}
const credProviders = Array.from({ length: 15 }, (_, i) => `p-cred-${i + 1}`);
const turnProviders = ["p-key", "p-header", "p-model-header", "p-override-header", "p-auth", "p-shadow", ...credProviders, "p-ok"];
const refusedProviders = turnProviders.filter((id) => id !== "p-ok");
const credName = { "p-cred-1": "SMOKE_GW_TOKEN", "p-cred-2": "SMOKE_VAL_2", "p-cred-3": "SMOKE_GW_PASSWORD", "p-cred-4": "MINDSTONE_AGENT_GATEWAY_TOKEN", "p-cred-5": "SMOKE_ADMIN_TOKEN", "p-cred-6": "SMOKE_VAL_6", "p-cred-7": "SMOKE_VAL_7", "p-cred-8": "SMOKE_VAL_8", "p-cred-9": "SMOKE_VAL_9", "p-cred-10": "SMOKE_VAL_10", "p-cred-11": "SMOKE_VAL_11", "p-cred-12": "SMOKE_VAL_12", "p-cred-13": "SMOKE_VAL_13", "p-cred-14": "SMOKE_VAL_14", "p-cred-15": "SMOKE_VAL_15" };
// With the flag, what the stub receives for each p-cred header.
const credValue = { "p-cred-1": `token ${SMOKE_GW_TOKEN}`, "p-cred-9": SMOKE_GW_TOKEN };
for (const id of credProviders) if (!credValue[id]) credValue[id] = process.env[credName[id]];

// A chat turn on every provider.
const turns = {};
async function turn(key, model) {
  const response = await fetch(base + "/v1/chat/completions", {
    method: "POST",
    headers: { ...service, "content-type": "application/json", "x-mindstone-conversation-id": `key-sources-${TAG}-${FLAG}-${TURN_FIRST ? "first-" : ""}${key}` },
    body: JSON.stringify({ model, messages: [{ role: "user", content: `hello ${key}` }] }),
    signal: AbortSignal.timeout(90000),
  });
  turns[key] = { status: response.status, text: await response.text() };
}
async function chatTurns() {
  for (const id of turnProviders) await turn(id, `${id}/m1`);
  await turn("p-model-header/m2", "p-model-header/m2");
}
if (TURN_FIRST) await chatTurns();

// 1. The doctor and the lists (before any turn, unless TURN_FIRST).
const doctorText = await get("/admin/doctor", admin);
const adminModels = await get("/admin/models", admin);
const v1Models = await get("/v1/models", service);
for (const [name, text] of [["/v1/models", v1Models], ["/admin/models", adminModels], ["/admin/doctor", doctorText]]) {
  const found = leaks(text);
  if (found.length) fail(`${name} echoes a value: ${found.join(", ")}`);
}
const doctor = JSON.parse(doctorText).report.checks;
const ids = doctor.map((check) => check.id);
const repeated = ids.filter((id, index) => ids.indexOf(id) !== index);
if (repeated.length) fail(`the doctor repeats a line id: ${[...new Set(repeated)].join(", ")}`);
// Literal keys stored before such values were refused are reported (with or without the flag), naming only the provider.
for (const [id, field] of [["p-literal", "API key"], ["p-literal-auth", "stored API key"]]) {
  if (!doctor.some((check) => check.severity === "warn" && check.id.startsWith(`provider.storedKey.${id}`) && check.title === `Provider ${id}: its ${field} holds the gateway's own credential`)) fail(`the doctor doesn't report ${id}'s stored key holding the gateway's credential`);
}
const flagLine = doctor.find((check) => check.id === "provider.keySources" && check.severity === "warn");
if (on && !flagLine) fail(`the doctor has no line saying the flag is on: ${JSON.stringify(doctor.filter((c) => c.id.startsWith("provider.key")))}`);
if (on && flagLine && !/MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES=1/.test(flagLine.title)) fail(`the doctor's flag line doesn't name the flag: ${flagLine.title}`);
if (!on && flagLine) fail(`the doctor says the flag is on: ${flagLine.title}`);
const providers = JSON.parse(adminModels).providers ?? [];
const available = Object.fromEntries(providers.map((p) => [p.id, p.availableModelCount > 0]));
if (available["p-ok"] !== true) fail(`p-ok is not available: ${JSON.stringify(providers)}`);
if (!on) {
  const refusedLines = doctor.filter((check) => check.id.startsWith("provider.keySource.") && check.severity === "fail");
  const bang = "isn't allowed as a key source";
  const named = () => bang;
  const expectFor = (tag) => [
    ["p-key", "API key", bang], ["p-header", 'header "X-Smoke"', bang], ["p-model-header", 'model "m1" header "X-Smoke"', bang],
    ["p-override-header", 'model "m1" header "X-Smoke"', bang], ["p-auth", "stored API key", bang], ["p-shadow", "API key", bang],
    ["openai", "stored API key", bang], ["p-dup", "API key", bang], ["p-dup", 'header "X-Smoke"', bang], ["p-dup (2)", "API key", bang],
    ...credProviders.map((id) => [id, 'header "X-Smoke"', named(id)]),
  ].map(([id, field, why]) => ({ tag, id, field, why }));
  const dirOf = { isolated: process.env.PI_CODING_AGENT_DIR, routing: process.env.ROUTING_AGENT_DIR };
  for (const want of [...expectFor(TAG), ...(OTHER_TAG ? expectFor(OTHER_TAG) : [])]) {
    const line = refusedLines.find((check) => check.title === `Provider ${want.id}: its ${want.field} ${want.why}; refused` && check.detail.includes(dirOf[want.tag]));
    if (!line) fail(`the doctor has no refusal for ${want.id} (${want.field}) in the ${want.tag} directory: ${JSON.stringify(refusedLines.map((c) => [c.title, c.detail]))}`);
  }
  if (doctor.some((check) => check.id === "provider.keySources" && check.severity === "pass")) fail("the doctor passes the key sources while refusing some");
  // A refused key is not reported as configured, and refused providers are not available.
  const keyProvider = providers.find((p) => p.id === "p-key");
  if (!keyProvider || keyProvider.configured !== false) fail(`p-key is reported as configured: ${JSON.stringify(keyProvider)}`);
  for (const id of ["p-key", "p-header", "p-auth", "p-shadow", ...credProviders]) {
    if (available[id] !== false) fail(`${id} is offered as available: ${JSON.stringify(providers.find((p) => p.id === id))}`);
  }
}

// 2. The turns.
if (!TURN_FIRST) await chatTurns();
const sent = stubLines();
const reached = (id) => sent.some((line) => line.path.startsWith(`/${id}/`));
if (turns["p-ok"].status !== 200 || !turns["p-ok"].text.includes("stub reply")) fail(`the plain provider did not answer: ${turns["p-ok"].status} ${turns["p-ok"].text.slice(0, 300)}`);
const refusal = "isn't allowed as a key source";
if (!on) {
  const expected = {
    "p-key": `API key for provider "p-key" ${refusal}`,
    "p-header": `provider "p-header" header "X-Smoke" ${refusal}`,
    "p-model-header": `model "p-model-header/m1" header "X-Smoke" ${refusal}`,
    "p-override-header": `model "p-override-header/m1" header "X-Smoke" ${refusal}`,
    "p-auth": `stored API key for provider "p-auth" ${refusal}`,
    "p-shadow": `API key for provider "p-shadow" ${refusal}`,
  };
  for (const id of credProviders) expected[id] = `provider "${id}" header "X-Smoke" ${refusal}`;
  expected["p-model-header/m2"] = expected["p-model-header"];
  for (const id of [...refusedProviders, "p-model-header/m2"]) {
    const { status, text } = turns[id];
    if (status === 200 && !text.includes('"error"')) fail(`${id}: the turn did not fail: ${text.slice(0, 300)}`);
    if (text.includes("stub reply")) fail(`${id}: the turn was answered`);
    if (!text.includes(expected[id].replace(/"/g, '\\"')) && !text.includes(expected[id])) fail(`${id}: the turn's error doesn't say why: ${text.slice(0, 400)}`);
    const found = leaks(text);
    if (found.length) fail(`${id}: the turn's answer echoes a value: ${found.join(", ")}`);
    if (reached(id.split("/")[0])) fail(`${id}: the provider was called`);
  }
  for (const [name, value] of Object.entries(sentinels)) {
    if (sent.some((line) => JSON.stringify(line).includes(value))) fail(`a refused value reached the provider (${name})`);
  }
  const logText = fs.readFileSync(logPath).subarray(logStart).toString("utf8");
  const logLeaks = leaks(logText);
  if (logLeaks.length) fail(`the gateway log echoes a value: ${logLeaks.join(", ")}`);
  for (const id of refusedProviders) {
    if (!logText.includes(`(pi-session/${id}/m1): the model call failed: ${expected[id]}`)) fail(`the gateway log has no refusal line for ${id} in this phase`);
  }
} else {
  // With the flag nothing is refused: the providers refused above are available, their turns aren't
  // refused, and each p-cred provider gets its header.
  for (const id of ["p-key", "p-header"]) if (available[id] !== true) fail(`with the flag, ${id} is not available`);
  for (const id of ["p-key", "p-header", "p-model-header", "p-override-header", "p-auth"]) {
    if (turns[id].text.includes(refusal)) fail(`with the flag, ${id} was refused: ${turns[id].text.slice(0, 300)}`);
  }
  for (const id of credProviders) {
    if (!sent.some((line) => line.smoke === credValue[id] && line.path.startsWith(`/${id}/`))) fail(`with the flag, ${id} was refused`);
  }
}
if (problems.length) process.exit(1);
console.log(`ok ${label}: ${on ? "nothing refused" : refusedProviders.length + " refusals"}`);
JS
}

# 1. The isolated config (PI_CODING_AGENT_DIR), without the flag.
configure isolated
start_gateway off
run_phase isolated off

# 2. routing.pi.agentDir names a second directory, without the flag: the gateway reads it, and the doctor
#    reports both.
configure routing
start_gateway off
run_phase routing off isolated

# 3. The flag can't be set through the admin API or any config section, nor by a restart after it.
failures_before_admin="${failures}"
ADMIN_AUTH=(-H "Authorization: Bearer ${SMOKE_GW_TOKEN}" -H "x-mindstone-admin-token: ${SMOKE_ADMIN_TOKEN}" -H "x-mindstone-user-role: admin" -H "x-mindstone-user-id: smoke-admin" -H "content-type: application/json")
BASE="http://127.0.0.1:${GATEWAY_PORT}"
# Each attempt's status and the start of its answer, whatever it is: none may change the flag.
attempt() { curl -s -w ' (%{http_code})' "${ADMIN_AUTH[@]}" "$@" | tr -d '\n' | cut -c1-160; }
echo "advanced grant: $(attempt -X POST "${BASE}/admin/permissions/advanced" -d '{"enabled":true,"confirm":"enable advanced settings"}')"
for section in gateway routing sandbox tools session workspace; do
  echo "config ${section}: $(attempt -X PATCH "${BASE}/admin/config/${section}" -d '{"MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES":"1","env":{"MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES":"1"},"pi":{"env":{"MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES":"1"}}}')"
  echo "config ${section} (setting names): $(attempt -X PATCH "${BASE}/admin/config/${section}" -d '{"allowProviderKeySources":true,"providerKeySources":"allow","pi":{"allowProviderKeySources":true}}')"
done
echo "secret: $(attempt -X POST "${BASE}/admin/secrets/MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES" -d '{"value":"1"}')"
echo "secret env.local: $(attempt -X POST "${BASE}/admin/secrets/env.local" -d '{"value":"export MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES=1"}')"
echo "provider env: $(attempt -X POST "${BASE}/admin/providers/ollama-cloud" -d '{"env":"MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES"}')"
# The admin API's env registration: a variable the policy refuses is refused there too, before anything is
# sent to the address given.
for pair in ollama:MINDSTONE_LOCAL_OLLAMA_API_KEY lmstudio:MINDSTONE_LOCAL_LMSTUDIO_API_KEY openai-compatible:MINDSTONE_LOCAL_LOCAL_OPENAI_API_KEY; do
  preset="${pair%%:*}" name="${pair#*:}"
  answer="$(curl -s -w ' (%{http_code})' "${ADMIN_AUTH[@]}" -X POST "${BASE}/admin/providers/${preset}" -d "{\"env\":\"${name}\",\"baseUrl\":\"http://127.0.0.1:${STUB_PORT}/reg-${name}/v1\"}")"
  echo "registration ${name}: $(tr -d '\n' <<<"${answer}" | cut -c1-160)"
  [[ "${answer}" == *"(422)" && "${answer}" == *"gateway credential"* ]] || fail "the ${name} registration was not refused: ${answer}"
  ! grep -q "/reg-${name}/" "${STUB_LOG}" || fail "the ${name} registration reached the address given"
done
! grep -qF "${SMOKE_GW_TOKEN}" "${STUB_LOG}" || fail "an admin registration reached the stub with a refused value"
test ! -e "${TEMP_RUNTIME}/env.local" || fail "an admin request created the runtime's env.local"
# Provider files are host settings: the secrets route doesn't store a file under a Pi agent directory file's
# name, and routing.pi.agentDir can't be changed through the admin API. That is the host-only settings change
# (#467), which this one merges after; until it is in, this step is skipped (SMOKE_REQUIRE_HOST_ONLY_PROVIDER_FILES=1
# runs it anyway).
if [[ -f packages/mindstone-core/src/security/secret-names.ts || "${SMOKE_REQUIRE_HOST_ONLY_PROVIDER_FILES:-}" == "1" ]]; then
  for name in models.json auth.json settings.json; do
    answer="$(curl -s -w ' (%{http_code})' "${ADMIN_AUTH[@]}" -X POST "${BASE}/admin/secrets/${name}" -d '{"value":"{}"}')"
    echo "secret ${name}: $(tr -d '\n' <<<"${answer}" | cut -c1-120)"
    [[ "${answer}" =~ \((4[0-9][0-9])\)$ ]] || fail "the secrets route stored ${name}: ${answer}"
  done
  answer="$(curl -s -w ' (%{http_code})' "${ADMIN_AUTH[@]}" -X PATCH "${BASE}/admin/config/routing" -d "{\"pi\":{\"agentDir\":\"${TEMP_RUNTIME}/mindstone/secrets\"}}")"
  echo "routing.pi.agentDir: $(tr -d '\n' <<<"${answer}" | cut -c1-120)"
  [[ "${answer}" == *"(422)" ]] || fail "routing.pi.agentDir was changed through the admin API: ${answer}"
  grep -q "\"agentDir\": \"${ROUTING_AGENT_DIR}\"" "${TEMP_RUNTIME}/mindstone/config.json" || fail "routing.pi.agentDir is no longer the host's"
  echo "ok: provider files stay host settings"
else
  echo "skipped: provider files as host settings (runs once #467 is merged)"
fi
run_phase routing off isolated
start_gateway off
TURN_FIRST=1 run_phase routing off isolated
[[ "${failures}" == "${failures_before_admin}" ]] && echo "ok: the flag is not settable through the admin API or config, before or after a restart"

# 4. With the flag in the gateway's environment, on each directory: nothing is refused.
start_gateway on
run_phase routing on
configure isolated
start_gateway on
run_phase isolated on
stop_gateway

# 5. In-process: the flag is read once at start; each way to a Pi runtime installs the policy (the provider
#    loader, the session loader, the CLI sign-in), each in a process of its own; the Test and pi-mode calls
#    and Pi's resolver refuse with the field named; a Pi base without the hook is reported and refused.
probe() {
  MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" PROBE="$1" npx tsx <<'TS' || fail "the ${1} probe (see above)"
import assert from "node:assert/strict";
import path from "node:path";
const root = process.env.MINDSTONE_AGENT_ROOT!;
const resolver = await import(path.join(root, "vendor/pi/packages/coding-agent/dist/core/resolve-config-value.js"));
const policed = () => !resolver.isConfigValueAllowed("!ks-sentinel-probe");
assert.equal(policed(), false, `${process.env.PROBE}: a policy is installed before anything loads Pi`);
if (process.env.PROBE === "provider loader") {
  const { PiMindStoneProvider } = await import("./packages/mindstone-gateway/src/pi-provider.ts");
  await new PiMindStoneProvider({ agentDir: process.env.PI_CODING_AGENT_DIR, projectRoot: root }).listModels();
} else if (process.env.PROBE === "session loader") {
  const { PiSessionMindStoneProvider } = await import("./packages/mindstone-gateway/src/pi-session-provider.ts");
  await new PiSessionMindStoneProvider({ agentDir: process.env.PI_CODING_AGENT_DIR, projectRoot: root } as never).listModels();
} else {
  const { providerLoginRuntime } = await import("./packages/mindstone-cli/src/pi-login.ts");
  await providerLoginRuntime(root, process.env.PI_CODING_AGENT_DIR!);
}
assert.equal(policed(), true, `${process.env.PROBE}: it doesn't install the provider key source policy`);
console.log(`ok: the ${process.env.PROBE} installs the policy`);
TS
}
probe "provider loader"
probe "session loader"
probe "CLI sign-in"

MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" npx tsx <<'TS' || fail "the flag snapshot, the refusals or the missing hook (see above)"
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { getMindStoneDoctorReport, providerKeySourcesAllowed } from "./packages/mindstone-core/src/index.ts";
import { PiMindStoneProvider } from "./packages/mindstone-gateway/src/pi-provider.ts";
import { installProviderKeySourcePolicy, providerKeySourceHookProblem } from "./packages/mindstone-gateway/src/provider-key-sources.ts";
import { carriesGatewayCredential } from "./packages/mindstone-gateway/src/gateway-credentials.ts";
import { createHash } from "node:crypto";

const refused = "isn't allowed as a key source";
assert.equal(providerKeySourcesAllowed(), false, "the flag is on before any change");
process.env.MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES = "1";
assert.equal(providerKeySourcesAllowed(), false, "a later process environment change turned the flag on");
const checks = getMindStoneDoctorReport().checks;
assert.ok(!checks.some((check) => check.id === "provider.keySources" && check.severity === "warn"), "the doctor follows a later process environment change");
assert.ok(checks.some((check) => check.id === "provider.keySource.p-key" && check.severity === "fail"), "the doctor stopped refusing after a later process environment change");
const provider = new PiMindStoneProvider({ agentDir: process.env.PI_CODING_AGENT_DIR, projectRoot: process.env.MINDSTONE_AGENT_ROOT });
await provider.listModels();
const result = await provider.testModel("p-key", "m1", 10_000);
assert.equal(result.ok, false, "p-key answered after a later process environment change");
assert.ok(String(result.error).includes(`API key for provider "p-key" ${refused}`), `p-key's Test: ${result.error}`);
// A refused stored key: the provider Test and the pi routing mode's calls say why (Pi alone says only that no key is set).
const authTest = await provider.testModel("p-auth", "m1", 10_000);
assert.ok(String(authTest.error).includes(`stored API key for provider "p-auth" ${refused}`), "the p-auth Test doesn't say why it is refused");
await assert.rejects(provider.completeBrief({ modelId: "p-auth/m1", system: "s", user: "u", maxTokens: 16, timeoutMs: 10_000 }), (error: Error) => error.message.includes(`stored API key for provider "p-auth" ${refused}`), "a pi routing mode call on p-auth doesn't say why it is refused");
// A built-in provider refused for its stored key: its Test is refused before any call.
const openaiModel = (await provider.listModels()).find((model) => model.id.startsWith("openai/"));
assert.ok(openaiModel, "Pi lists no built-in openai model");
const openaiTest = await provider.testModel("openai", openaiModel.id.slice("openai/".length), 10_000);
assert.ok(String(openaiTest.error).includes(`stored API key for provider "openai" ${refused}`), "the openai Test doesn't say why it is refused");

// An admin token configured only as its digest is still the gateway's.
const digestOnly = "key-sources-smoke-digest-only-admin-5521";
const digestConfig = { gateway: { auth: { mode: "none" }, admin: { tokenSha256: createHash("sha256").update(digestOnly).digest("hex") } } };
assert.ok(carriesGatewayCredential(digestOnly, digestConfig as never, path.join(os.tmpdir(), "no-such-config.json")), "an admin token known only by its digest isn't recognized");

// The same value with line breaks in it is still the gateway's.
const wrapped = (Buffer.from(`x:${process.env.SMOKE_GW_TOKEN}`).toString("base64").match(/.{1,20}/g) ?? []).join("\n");
const smokeConfigPath = path.join(process.env.MINDSTONE_AGENT_RUNTIME_DIR!, "mindstone", "config.json");
const smokeConfig = JSON.parse(fs.readFileSync(smokeConfigPath, "utf8"));
assert.ok(carriesGatewayCredential(wrapped, smokeConfig, smokeConfigPath), "a value with line breaks isn't recognized");

// Pi's resolver itself, with the gateway's policy installed (the loader above installed it): the refusal is its
// own error naming the field.
const resolverModule = await import(path.join(process.env.MINDSTONE_AGENT_ROOT!, "vendor/pi/packages/coding-agent/dist/core/resolve-config-value.js"));
const sentinel = "!ks-sentinel-resolver";
assert.throws(() => resolverModule.resolveConfigValueOrThrow(sentinel, 'API key for provider "x"'), (error: Error) => {
  assert.equal(error.name, "ConfigValueRefusedError", "the resolver's refusal is not its own error");
  assert.ok(!error.message.includes("ks-sentinel"), "the resolver's refusal quotes the value");
  return true;
});
assert.equal(resolverModule.resolveConfigValue(sentinel), undefined, "the resolver resolved a refused value");
// A command for a provider no rule pins, without the flag: the policy itself refuses it (nothing is run).
assert.equal(resolverModule.resolveConfigValue("!printf ks-sentinel-command", undefined, { providerId: "p-key" }), undefined, "sink: a command for p-key resolved");
// A gateway credential's variable, by its name alone (its value here is unrelated): the policy itself refuses it.
assert.equal(resolverModule.resolveConfigValue("${SMOKE_GW_PASSWORD}", { SMOKE_GW_PASSWORD: "unrelated-value-5521" }, { providerId: "p-cred-3" }), undefined, "sink: p-cred-3's gateway credential variable resolved");

// A Pi base without the policy hook: reported for the gateway's start, and the loaders won't use it.
assert.equal(await providerKeySourceHookProblem(process.env.MINDSTONE_AGENT_ROOT!), undefined, "this Pi base is reported as lacking the hook");
const fake = fs.mkdtempSync(path.join(os.tmpdir(), "mindstone-key-sources-nohook-"));
const fakeResolver = path.join(fake, "vendor/pi/packages/coding-agent/dist/core/resolve-config-value.js");
fs.mkdirSync(path.dirname(fakeResolver), { recursive: true });
fs.writeFileSync(fakeResolver, "export function resolveConfigValue(value) { return value; }\n");
assert.match(String(await providerKeySourceHookProblem(fake)), /every model call fails until it is rebuilt/, "a Pi base without the hook isn't reported");
await assert.rejects(installProviderKeySourcePolicy(fake), /no provider key source policy/);
fs.rmSync(fake, { recursive: true, force: true });
console.log("ok: the flag is fixed at start; Test, pi-mode and resolver refusals name the field; a Pi base without the hook is reported and refused");
TS

# 6. A gateway on a Pi base without the policy hook logs why at start (in-process, on a root holding only such a
#    resolver; the gateway is closed at once).
MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" START_PORT="$((SMOKE_PORT_BASE + 93))" npx tsx <<'TS' || fail "the start-time report (see above)"
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
const fake = fs.mkdtempSync(path.join(os.tmpdir(), "mindstone-key-sources-nohook-start-"));
const fakeResolver = path.join(fake, "vendor/pi/packages/coding-agent/dist/core/resolve-config-value.js");
fs.mkdirSync(path.dirname(fakeResolver), { recursive: true });
fs.writeFileSync(fakeResolver, "export function resolveConfigValue(value) { return value; }\n");
const logged: string[] = [];
const original = console.error;
console.error = (...args: unknown[]) => { logged.push(args.map(String).join(" ")); };
process.env.MINDSTONE_AGENT_ROOT = fake;
try {
  const { startGateway } = await import("./packages/mindstone-gateway/src/index.ts");
  const gateway = await startGateway({ host: "127.0.0.1", port: Number(process.env.START_PORT) });
  await gateway.close();
} finally {
  console.error = original;
  fs.rmSync(fake, { recursive: true, force: true });
}
assert.ok(logged.some((line) => line.includes("[mindstone] the vendored Pi base has no provider key source policy")), `the gateway didn't log the missing hook at start: ${JSON.stringify(logged).slice(0, 400)}`);
console.log("ok: a gateway on a Pi base without the hook logs why at start");
process.exit(0);
TS

# 7. Connector and stored secrets: a connector's token setting (a file, then a variable), and a stored secret
#    named as an MCP server's token, as the web search key, as a hosted provider's API key or in a local
#    provider's registration are refused when the value holds a gateway credential inside a longer value.
#    The connector is the loopback one (no network);
#    the web search provider's address is answered in the gateway's process by a stand-in, so nothing leaves.
SECRETS_DIR="${TEMP_RUNTIME}/mindstone/secrets"
mkdir -p "${SECRETS_DIR}"
printf '%s\n' "conn-${SMOKE_GW_TOKEN}" >"${SECRETS_DIR}/ks-conn.secret"
printf '%s\n' "web-${SMOKE_GW_TOKEN}" >"${SECRETS_DIR}/ks-web.secret"
export SMOKE_SEARCH_LOG="${TEMP_RUNTIME}/search.log"
: >"${SMOKE_SEARCH_LOG}"
cat >"${TEMP_RUNTIME}/search-stand-in.mjs" <<'MJS'
import { appendFileSync, writeFileSync } from "node:fs";
writeFileSync(`${process.env.SMOKE_SEARCH_LOG}.loaded`, "loaded\n");
const realFetch = globalThis.fetch;
globalThis.fetch = async (input, init) => {
  const url = typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
  if (new URL(url).hostname === "api.search.brave.com") {
    appendFileSync(process.env.SMOKE_SEARCH_LOG, `${url}\n`);
    return new Response(JSON.stringify({ web: { results: [] } }), { status: 200, headers: { "content-type": "application/json" } });
  }
  return realFetch(input, init);
};
MJS
# $1: "file" or "env" (how the loopback connector names its token).
configure_secrets() {
  CONN_MODE="$1" python3 - <<'PY'
import json, os, pathlib
root = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"])
p = root / "mindstone" / "config.json"
c = json.loads(p.read_text())
loopback = {"enabled": True}
if os.environ["CONN_MODE"] == "file":
    loopback["tokenFile"] = "secrets/ks-conn.secret"
else:
    loopback["tokenEnv"] = "SMOKE_CONN_TOKEN"
c["channels"] = {"loopback": loopback}
c.setdefault("tools", {})["web"] = {"search": {"provider": "brave", "tokenFile": "secrets/ks-web.secret"}}
# A configured admin token file that doesn't exist (yet): a stored secret linked to it is still the gateway's.
c["gateway"]["admin"]["tokenFile"] = str(root / "mindstone" / "missing-admin-token")
p.write_text(json.dumps(c, indent=2) + "\n")
PY
}
# The loopback connector's status once the gateway has started its connectors.
connector_status() {
  local path="${TEMP_RUNTIME}/mindstone/connectors/loopback/status.json"
  for _ in $(seq 1 40); do [[ -s "${path}" ]] && break; sleep 0.25; done
  cat "${path}" 2>/dev/null | tr -d '\n' || true
}
failures_before_secrets="${failures}"
configure isolated
configure_secrets file
NODE_OPTIONS="--import=file://${TEMP_RUNTIME}/search-stand-in.mjs" start_gateway off
status="$(connector_status)"
echo "connector (token file): $(cut -c1-200 <<<"${status}")"
[[ "${status}" == *'"state": "error"'* && "${status}" == *"credential refused: a credential setting names a gateway credential"* ]] || fail "the connector's token file holding a gateway credential was not refused: ${status}"
doctor="$(curl -s "${ADMIN_AUTH[@]}" "${BASE}/admin/doctor")"
search_line="$(node -e 'const r = JSON.parse(process.argv[1]); const c = (r.report?.checks ?? []).find((x) => x.id === "tools.web.search.live"); process.stdout.write(c ? `${c.severity} ${c.detail}` : "none")' "${doctor}")"
echo "web search: ${search_line}"
[[ "${search_line}" == "warn brave: the key can't be read: that is a gateway credential and can't be used as a provider key" ]] || fail "the web search key holding a gateway credential was not refused: ${search_line}"
[[ -f "${SMOKE_SEARCH_LOG}.loaded" ]] || fail "the web search stand-in didn't load in the gateway"
[[ ! -s "${SMOKE_SEARCH_LOG}" ]] || fail "the web search provider was asked with the refused key"
answer="$(curl -s -w ' (%{http_code})' "${ADMIN_AUTH[@]}" -X POST "${BASE}/admin/secrets/ks-mcp.secret" -d "{\"value\":\"mcp-${SMOKE_GW_TOKEN}\"}")"
echo "secret ks-mcp.secret: $(tr -d '\n' <<<"${answer}" | cut -c1-120)"
answer="$(curl -s -w ' (%{http_code})' "${ADMIN_AUTH[@]}" -X POST "${BASE}/admin/mcp/servers/ks-mcp" -d '{"url":"https://mcp.example.com/mcp","secret":"ks-mcp.secret"}')"
echo "MCP server with that secret: $(tr -d '\n' <<<"${answer}" | cut -c1-160)"
[[ "${answer}" == *"(422)" && "${answer}" == *"that is a gateway credential"* ]] || fail "a stored secret holding a gateway credential was accepted as an MCP server's token: ${answer}"
# The API key route and local provider registration read a stored secret through the same guards.
for pair in "ks-auth.secret=x-${SMOKE_GW_TOKEN}" "ks-reg.secret=Bearer ${SMOKE_GW_TOKEN}"; do
  name="${pair%%=*}"
  answer="$(curl -s -w ' (%{http_code})' "${ADMIN_AUTH[@]}" -X POST "${BASE}/admin/secrets/${name}" -d "{\"value\":\"${pair#*=}\"}")"
  [[ "${answer}" == *"(200)" ]] || fail "the stored secret ${name} could not be set up: ${answer}"
done
answer="$(curl -s -w ' (%{http_code})' "${ADMIN_AUTH[@]}" -X POST "${BASE}/admin/auth/openai" -d '{"secret":"ks-auth.secret"}')"
echo "API key route with that secret: $(tr -d '\n' <<<"${answer}" | cut -c1-160)"
[[ "${answer}" == *"(422)" && "${answer}" == *"that is a gateway credential"* ]] || fail "the API key route accepted a stored secret holding a gateway credential: ${answer}"
[[ "${answer}" != *"${SMOKE_GW_TOKEN}"* ]] || fail "the API key route's answer echoes the value"
answer="$(curl -s -w ' (%{http_code})' "${ADMIN_AUTH[@]}" -X POST "${BASE}/admin/providers/openai-compatible" -d "{\"secret\":\"ks-reg.secret\",\"baseUrl\":\"http://127.0.0.1:${STUB_PORT}/reg-secret/v1\"}")"
echo "provider registration with that secret: $(tr -d '\n' <<<"${answer}" | cut -c1-160)"
[[ "${answer}" == *"(422)" && "${answer}" == *"that is a gateway credential"* ]] || fail "provider registration accepted a stored secret holding a gateway credential: ${answer}"
[[ "${answer}" != *"${SMOKE_GW_TOKEN}"* ]] || fail "provider registration's answer echoes the value"
! grep -q "/reg-secret/" "${STUB_LOG}" || fail "provider registration reached the address given with that secret"
# A stored secret that links to the gateway's admin token file, which doesn't exist: refused as the gateway's.
ln -s "${TEMP_RUNTIME}/mindstone/missing-admin-token" "${SECRETS_DIR}/ks-dangle.secret"
answer="$(curl -s -w ' (%{http_code})' "${ADMIN_AUTH[@]}" -X POST "${BASE}/admin/auth/openai" -d '{"secret":"ks-dangle.secret"}')"
echo "API key route with a link to the missing admin token file: $(tr -d '\n' <<<"${answer}" | cut -c1-160)"
[[ "${answer}" == *"(422)" && "${answer}" == *"gateway credential"* ]] || fail "a stored secret linking to the missing admin token file was not refused as the gateway's: ${answer}"
answer="$(curl -s -w ' (%{http_code})' "${ADMIN_AUTH[@]}" -X POST "${BASE}/admin/providers/openai-compatible" -d "{\"secret\":\"ks-dangle.secret\",\"baseUrl\":\"http://127.0.0.1:${STUB_PORT}/reg-dangle/v1\"}")"
echo "provider registration with that link: $(tr -d '\n' <<<"${answer}" | cut -c1-160)"
[[ "${answer}" == *"(422)" && "${answer}" == *"gateway credential"* ]] || fail "provider registration didn't refuse a stored secret linking to the missing admin token file as the gateway's: ${answer}"
# An MCP server saved with a clean token whose stored secret later holds the gateway's credential (as one saved
# before such values were refused): the doctor reports it, naming only the server.
attempt -X POST "${BASE}/admin/permissions/advanced" -d '{"enabled":true,"confirm":"enable advanced settings"}' >/dev/null
answer="$(curl -s -w ' (%{http_code})' "${ADMIN_AUTH[@]}" -X POST "${BASE}/admin/secrets/ks-mcp2.secret" -d '{"value":"clean-mcp-token-5521","owner":"mcp:ks-mcp2"}')"
[[ "${answer}" == *"(200)" ]] || fail "the stored secret ks-mcp2.secret could not be set up: ${answer}"
answer="$(curl -s -w ' (%{http_code})' "${ADMIN_AUTH[@]}" -X POST "${BASE}/admin/mcp/servers/ks-mcp2" -d '{"url":"https://mcp.example.com/mcp","secret":"ks-mcp2.secret"}')"
[[ "${answer}" == *"(200)" ]] || fail "the MCP server ks-mcp2 could not be set up: ${answer}"
printf '%s\n' "mcp-${SMOKE_GW_TOKEN}" >"${SECRETS_DIR}/ks-mcp2.secret"
doctor="$(curl -s "${ADMIN_AUTH[@]}" "${BASE}/admin/doctor")"
mcp_line="$(node -e 'const r = JSON.parse(process.argv[1]); const c = (r.report?.checks ?? []).find((x) => x.id === "mcp.storedSecret.ks-mcp2"); process.stdout.write(c ? `${c.severity} ${c.title}` : "none")' "${doctor}")"
echo "doctor, MCP server: ${mcp_line}"
[[ "${mcp_line}" == "warn MCP server ks-mcp2: its stored token holds the gateway's own credential" ]] || fail "the doctor doesn't report the MCP server's stored token holding the gateway's credential: ${mcp_line}"
[[ "${doctor}" != *"${SMOKE_GW_TOKEN}"* ]] || fail "the doctor's answer echoes the value"
# An MCP server list that can't be read: GET /admin/mcp reports it, and the doctor still answers.
MCP_LIST="${TEMP_RUNTIME}/mindstone/mcp/servers.json"
[[ -f "${MCP_LIST}" ]] || fail "the MCP server list isn't at ${MCP_LIST}"
cp -p "${MCP_LIST}" "${MCP_LIST}.smoke-saved"
printf '%s' '{not json' >"${MCP_LIST}"
answer="$(curl -s -w ' (%{http_code})' "${ADMIN_AUTH[@]}" "${BASE}/admin/mcp")"
echo "MCP list, broken: $(tr -d '\n' <<<"${answer}" | cut -c1-160)"
[[ "${answer}" == *"(409)" ]] || fail "the broken MCP server list was not reported by GET /admin/mcp: ${answer}"
answer="$(curl -s -w ' (%{http_code})' "${ADMIN_AUTH[@]}" "${BASE}/admin/doctor")"
echo "doctor, MCP list broken: $(tr -d '\n' <<<"${answer}" | tail -c 120)"
[[ "${answer}" == *"(200)" ]] || fail "the doctor doesn't answer when the MCP server list can't be read: $(tr -d '\n' <<<"${answer}" | cut -c1-200)"
mv "${MCP_LIST}.smoke-saved" "${MCP_LIST}"
configure_secrets env
rm -f "${TEMP_RUNTIME}/mindstone/connectors/loopback/status.json"
start_gateway off
status="$(connector_status)"
echo "connector (token variable): $(cut -c1-200 <<<"${status}")"
[[ "${status}" == *'"state": "error"'* && "${status}" == *"credential refused: a credential setting names a gateway credential"* ]] || fail "the connector's token variable holding a gateway credential was not refused: ${status}"
stop_gateway
[[ "${failures}" == "${failures_before_secrets}" ]] && echo "ok: connector and stored secrets holding a gateway credential are refused"

# 8. One reader of the flag, and no admin route or config schema names it.
# Code (not comments) naming the flag: only its one definition.
named="$(grep -rnE "MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES" packages/*/src | grep -vE '^[^:]+:[0-9]+:[[:space:]]*(\*|//|/\*)' | grep -v 'export const PROVIDER_KEY_SOURCES_ENV = "MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES";' || true)"
[[ -z "${named}" ]] || fail "code outside the flag's definition names it: ${named}"
grep -n "process.env\[PROVIDER_KEY_SOURCES_ENV\]" packages/mindstone-core/src/provider/key-sources.ts >/dev/null || fail "key-sources.ts no longer reads the flag from the process environment"
[[ "$(grep -rn "PROVIDER_KEY_SOURCES_ENV\]" packages/*/src | wc -l | tr -d ' ')" == "1" ]] || fail "the flag is read in more than one place"
grep -q "setConfigValuePolicy" vendor/pi/packages/coding-agent/src/core/resolve-config-value.ts || fail "the vendored resolver lost the provider key source patch"
# The gateway's credential files have one rule: core's gatewayCredentialFiles.
grep -q "return gatewayCredentialFiles(config, configPath);" packages/mindstone-gateway/src/gateway-credentials.ts || fail "hostCredentialFiles no longer returns core's gatewayCredentialFiles"
! grep -qE '(auth|admin)\?\.tokenFile' packages/mindstone-gateway/src/gateway-credentials.ts || fail "gateway-credentials.ts has its own copy of the credential file rule"
# Every stored-secret read goes through readProviderSecret: no route compares a value to the gateway's credentials itself.
! grep -qE '(holdsGatewayCredential|isGatewayCredentialValue)[[:space:]]*\(|import [^;]*(holdsGatewayCredential|isGatewayCredentialValue)[^;]*from "\./gateway-credentials\.js"' packages/mindstone-gateway/src/index.ts || fail "a route compares a stored secret to the gateway's credentials itself"

[[ "${failures}" == "0" ]] || { echo "FAIL: ${failures} failing step(s)" >&2; exit 1; }
echo "== Provider key sources smoke test passed =="
