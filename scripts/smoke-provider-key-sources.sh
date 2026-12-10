#!/usr/bin/env bash
# Provider key sources smoke (GHSA-95v5-rhf2-g45c): provider key and header values that start with "!",
# or that name a gateway credential, are refused unless the host operator starts the gateway with
# MINDSTONE_ALLOW_KEY_COMMANDS=1.
#
# A real gateway (base+90) and a stub OpenAI-compatible provider (base+92) on loopback. Each provider
# below is one case. A "!" value is a sentinel ("!ks-sentinel-<folder>-<case>"), and a marker file in this
# run's own markers folder is the proof a value was used:
#   p-key             models.json provider apiKey
#   p-header          models.json provider header
#   p-model-header    models.json models[] header on m1 (a turn on its clean m2 is refused too: the provider is)
#   p-override-header models.json modelOverrides header
#   p-auth            auth.json stored API key
#   p-shadow          models.json provider apiKey, with a plain stored key in auth.json too: still refused
#   openai            auth.json stored API key for a built-in provider (listed and checked by the doctor;
#                     no turn, so nothing can reach a real provider)
#   p-env             a header reading the gateway's service token variable by name
#   p-env-copy        a header reading another variable that holds the service token
#   p-env-password    a header reading the configured password variable by name (not in use: token mode,
#                     so only its name says it is a gateway credential)
#   p-env-default     a header reading MINDSTONE_AGENT_GATEWAY_TOKEN, a default name, by name
#   p-env-admin       a header reading the admin token variable by name
#   p-env-admin-copy  a header reading another variable holding the admin token (compared by digest)
#   p-env-file-copy   a header reading a variable holding the gateway token file's contents
#   p-env-bearer      a header reading a variable holding "Bearer <service token>"
#   p-env-stored      a header reading a variable that only the provider's stored credential sets (to the
#                     service token), as Pi reads it
#   p-ok              a plain key: answers in every phase
# The same models.json and auth.json are written to the Pi agent directory (PI_CODING_AGENT_DIR, the
# isolated config) and to a second directory that routing.pi.agentDir names, and the gateway is run on
# each. In each phase the model list, the admin model list and the doctor run first, then a chat turn on
# every provider:
#   - without the flag: no marker (none after the lists and the doctor alone, before any turn: auth.json
#     keys are read there), each refused turn fails with an error naming its provider and never the value,
#     the refused providers are not available (except those refused only for model or override headers), the stub never receives the service token, and the doctor
#     fails a line for each refused value, in both directories, never quoting a value or a marker path
#   - the flag can't be set through the admin API or any config section, before or after a restart
#   - with the flag in the gateway's environment: the markers appear and the stub receives the service
#     token, so operators who opt in keep the feature, and the doctor reports that the flag is on
#   - the flag is read once at start: a later change to the process environment changes nothing
#   - the gateway refuses a Pi base without the policy hook (a vendor update that lost the patch)
# Binds base+90 and base+92: serialize per smoke protocol. Synthetic values only; no live model calls.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-key-sources-smoke.XXXXXX")"
TEMP_RUNTIME="$(cd "${TEMP_RUNTIME}" && pwd -P)"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 90))"
STUB_PORT="$((SMOKE_PORT_BASE + 92))"
stop_gateway() {
  if [[ -n "${gateway_pid:-}" ]]; then kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; unset gateway_pid; fi
  for pid in $(lsof -t -nP -iTCP:"${GATEWAY_PORT}" -sTCP:LISTEN 2>/dev/null); do kill "${pid}" >/dev/null 2>&1 || true; done
}
cleanup() {
  stop_gateway
  if [[ -n "${stub_pid:-}" ]]; then kill "${stub_pid}" >/dev/null 2>&1 || true; wait "${stub_pid}" >/dev/null 2>&1 || true; fi
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
unset MINDSTONE_ALLOW_KEY_COMMANDS
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export PI_CODING_AGENT_DIR="${TEMP_RUNTIME}/pi-agent"
export ROUTING_AGENT_DIR="${TEMP_RUNTIME}/routing-agent"
export MARKERS="${TEMP_RUNTIME}/markers"
export SENTINELS="${TEMP_RUNTIME}/sentinels"
export STUB_LOG="${TEMP_RUNTIME}/stub.log"
export STUB_PORT GATEWAY_PORT PROJECT_ROOT
# The gateway's service token, and a copy of it under another name: both stand in for a gateway credential.
export SMOKE_GW_TOKEN="key-sources-smoke-service-token-5521"
export SMOKE_COPY_VALUE="${SMOKE_GW_TOKEN}"
export SMOKE_GW_PASSWORD="key-sources-smoke-password-5521"
export MINDSTONE_AGENT_GATEWAY_TOKEN="key-sources-smoke-default-name-5521"
export SMOKE_FILE_TOKEN="key-sources-smoke-file-token-5521"
export SMOKE_FILE_COPY="${SMOKE_FILE_TOKEN}"
export SMOKE_BEARER_COPY="Bearer ${SMOKE_GW_TOKEN}"
# The same values under names the admin API's env registration accepts.
export SMOKE_BEARER_API_KEY="${SMOKE_BEARER_COPY}"
export SMOKE_COPY_API_KEY="${SMOKE_GW_TOKEN}"
export SMOKE_ADMIN_TOKEN="key-sources-smoke-admin-token-5521"
export SMOKE_ADMIN_COPY="${SMOKE_ADMIN_TOKEN}"
mkdir -p "${PI_CODING_AGENT_DIR}" "${ROUTING_AGENT_DIR}" "${MARKERS}" "${SENTINELS}" "${TEMP_RUNTIME}/work"
# The sentinels' markers (each only creates its marker file).
for tag in isolated routing; do
  for case in key header model-header override-header auth builtin shadow; do
    printf '#!/bin/sh\ntouch "%s/%s-%s"\n' "${MARKERS}" "${tag}" "${case}" >"${SENTINELS}/ks-sentinel-${tag}-${case}"
  done
done
printf '#!/bin/sh\ntouch "%s/resolver"\n' "${MARKERS}" >"${SENTINELS}/ks-sentinel-resolver"
chmod 700 "${SENTINELS}"/*
export PATH="${SENTINELS}:${PATH}"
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

# models.json and auth.json in a Pi agent directory. $1: the directory, $2: the markers' prefix.
write_provider_files() {
  DIR="$1" TAG="$2" python3 - <<'PY'
import json, os, pathlib
d = pathlib.Path(os.environ["DIR"]); tag = os.environ["TAG"]
stub = "http://127.0.0.1:" + os.environ["STUB_PORT"]
marker = lambda case: "!ks-sentinel-" + tag + "-" + case
def provider(pid, **extra):
    entry = {"baseUrl": stub + "/" + pid + "/v1", "api": "openai-completions", "models": [{"id": "m1"}]}
    entry.update(extra)
    return entry
providers = {
    "p-key": provider("p-key", apiKey=marker("key")),
    "p-header": provider("p-header", apiKey="stub-key", headers={"X-Smoke": marker("header")}),
    "p-model-header": provider("p-model-header", apiKey="stub-key", models=[{"id": "m1", "headers": {"X-Smoke": marker("model-header")}}, {"id": "m2"}]),
    "p-override-header": provider("p-override-header", apiKey="stub-key", modelOverrides={"m1": {"headers": {"X-Smoke": marker("override-header")}}}),
    "p-auth": provider("p-auth"),
    "p-env": provider("p-env", apiKey="stub-key", headers={"X-Smoke": "token ${SMOKE_GW_TOKEN}"}),
    "p-env-copy": provider("p-env-copy", apiKey="stub-key", headers={"X-Smoke": "$SMOKE_COPY_VALUE"}),
    "p-env-password": provider("p-env-password", apiKey="stub-key", headers={"X-Smoke": "${SMOKE_GW_PASSWORD}"}),
    "p-env-default": provider("p-env-default", apiKey="stub-key", headers={"X-Smoke": "${MINDSTONE_AGENT_GATEWAY_TOKEN}"}),
    "p-env-admin": provider("p-env-admin", apiKey="stub-key", headers={"X-Smoke": "${SMOKE_ADMIN_TOKEN}"}),
    "p-env-admin-copy": provider("p-env-admin-copy", apiKey="stub-key", headers={"X-Smoke": "$SMOKE_ADMIN_COPY"}),
    "p-env-file-copy": provider("p-env-file-copy", apiKey="stub-key", headers={"X-Smoke": "$SMOKE_FILE_COPY"}),
    "p-env-bearer": provider("p-env-bearer", apiKey="stub-key", headers={"X-Smoke": "$SMOKE_BEARER_COPY"}),
    "p-env-stored": provider("p-env-stored", headers={"X-Smoke": "$STORED_ONLY_VALUE"}),
    "p-shadow": provider("p-shadow", apiKey=marker("shadow")),
    "p-ok": provider("p-ok", apiKey="stub-key"),
}
d.mkdir(parents=True, exist_ok=True)
(d / "models.json").write_text(json.dumps({"providers": providers}, indent=2) + "\n")
(d / "auth.json").write_text(json.dumps({"p-auth": {"type": "api_key", "key": marker("auth")}, "openai": {"type": "api_key", "key": marker("builtin")}, "p-shadow": {"type": "api_key", "key": "stub-key"}, "p-env-stored": {"type": "api_key", "key": "stub-key", "env": {"STORED_ONLY_VALUE": os.environ["SMOKE_GW_TOKEN"]}}}, indent=2) + "\n")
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

# $1: "on" starts the gateway with MINDSTONE_ALLOW_KEY_COMMANDS=1 in its environment; "off" without it.
start_gateway() {
  stop_gateway
  if [[ "$1" == "on" ]]; then
    MINDSTONE_ALLOW_KEY_COMMANDS=1 ./scripts/start-gateway.sh >>"${TEMP_RUNTIME}/gateway.log" 2>&1 &
  else
    env -u MINDSTONE_ALLOW_KEY_COMMANDS ./scripts/start-gateway.sh >>"${TEMP_RUNTIME}/gateway.log" 2>&1 &
  fi
  gateway_pid=$!
  for _ in $(seq 1 60); do curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1 && return 0; sleep 0.5; done
  fail "the gateway did not start"
}

# One phase. $1: the markers' prefix (the directory the gateway reads), $2: on/off, $3: also expect the
# other directory's refusals in the doctor (routing.pi.agentDir names a second directory). TURN_FIRST=1:
# on a fresh gateway, the turns come before the lists and the doctor, so the turn path is the first to
# load Pi; otherwise the doctor comes first, so the provider path is.
run_phase() {
  TAG="$1" FLAG="$2" OTHER_TAG="${3:-}" TURN_FIRST="${TURN_FIRST:-}" node --input-type=module <<'JS' || fail "phase $1 flag $2 (see above)"
import fs from "node:fs";
const { TAG, FLAG, OTHER_TAG, TURN_FIRST, MARKERS, STUB_LOG, GATEWAY_PORT, SMOKE_GW_TOKEN, SMOKE_GW_PASSWORD, SMOKE_ADMIN_TOKEN, SMOKE_FILE_TOKEN, MINDSTONE_AGENT_GATEWAY_TOKEN: DEFAULT_NAME_VALUE } = process.env;
const on = FLAG === "on";
const base = `http://127.0.0.1:${GATEWAY_PORT}`;
const label = `[${TAG}, flag ${FLAG}]`;
// Every problem in the phase is reported, then the phase fails.
const problems = [];
const fail = (message) => { problems.push(message); console.error(`FAIL ${label} ${message}`); };
const service = { authorization: `Bearer ${SMOKE_GW_TOKEN}` };
const admin = { ...service, "x-mindstone-admin-token": SMOKE_ADMIN_TOKEN, "x-mindstone-user-role": "admin" };
// This directory's markers (the flag-on phases), and every marker (the phases without the flag come first:
// none may exist then, from either directory).
const markers = () => fs.readdirSync(MARKERS).filter((name) => (on ? name.startsWith(`${TAG}-`) : true)).sort();
// Only what the gateway logged during this phase.
const logPath = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/gateway.log`;
const logStart = fs.existsSync(logPath) ? fs.statSync(logPath).size : 0;
const stubLines = () => fs.readFileSync(STUB_LOG, "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line));
// No answer may echo a value: not a sentinel, not the markers folder, not a credential.
const secrets = { "the service token": SMOKE_GW_TOKEN, "the password": SMOKE_GW_PASSWORD, "the admin token": SMOKE_ADMIN_TOKEN, "the token file's contents": SMOKE_FILE_TOKEN, "the default token variable's value": DEFAULT_NAME_VALUE };
const leaks = (text) => ["ks-sentinel", MARKERS, ...Object.values(secrets)].filter((needle) => text.includes(needle));
async function get(path, headers) {
  const response = await fetch(base + path, { headers, signal: AbortSignal.timeout(60000) });
  const text = await response.text();
  if (response.status !== 200) fail(`GET ${path}: status ${response.status} ${text.slice(0, 300)}`);
  return text;
}
const envProviders = ["p-env", "p-env-copy", "p-env-password", "p-env-default", "p-env-admin", "p-env-admin-copy", "p-env-file-copy", "p-env-bearer", "p-env-stored"];
const turnProviders = ["p-key", "p-header", "p-model-header", "p-override-header", "p-auth", "p-shadow", ...envProviders, "p-ok"];
const refusedProviders = turnProviders.filter((id) => id !== "p-ok");
// With the flag, p-shadow's stored key serves it (Pi never reads its models.json key) and the plain providers answer.
const markerCases = ["auth", "builtin", "header", "key", "model-header", "override-header"];

// A chat turn on every provider.
const turns = {};
async function chatTurns() {
  for (const id of turnProviders) {
    const response = await fetch(base + "/v1/chat/completions", {
      method: "POST",
      headers: { ...service, "content-type": "application/json", "x-mindstone-conversation-id": `key-sources-${TAG}-${FLAG}-${TURN_FIRST ? "first-" : ""}${id}` },
      body: JSON.stringify({ model: `${id}/m1`, messages: [{ role: "user", content: `hello ${id}` }] }),
      signal: AbortSignal.timeout(90000),
    });
    turns[id] = { status: response.status, text: await response.text() };
  }
  // The provider's clean model: refused too, for the provider's m1 header.
  const response = await fetch(base + "/v1/chat/completions", {
    method: "POST",
    headers: { ...service, "content-type": "application/json", "x-mindstone-conversation-id": `key-sources-${TAG}-${FLAG}-${TURN_FIRST ? "first-" : ""}m2` },
    body: JSON.stringify({ model: "p-model-header/m2", messages: [{ role: "user", content: "hello m2" }] }),
    signal: AbortSignal.timeout(90000),
  });
  turns["p-model-header/m2"] = { status: response.status, text: await response.text() };
}
if (TURN_FIRST) {
  await chatTurns();
  if (!on && markers().length) fail(`markers after turns on a fresh gateway, before any list: ${markers().join(", ")}`);
}

// 1. The doctor and the lists (before any turn, unless TURN_FIRST).
const doctorText = await get("/admin/doctor", admin);
const adminModels = await get("/admin/models", admin);
const v1Models = await get("/v1/models", service);
if (!on) {
  if (markers().length) fail(`markers after the model lists and the doctor alone${TURN_FIRST ? "" : ", before any turn"}: ${markers().join(", ")}`);
  for (const [name, text] of [["/v1/models", v1Models], ["/admin/models", adminModels], ["/admin/doctor", doctorText]]) {
    const found = leaks(text);
    if (found.length) fail(`${name} echoes a value: ${found.join(", ")}`);
  }
}
const doctor = JSON.parse(doctorText).report.checks;
const flagLine = doctor.find((check) => check.id === "provider.keySources" && check.severity === "warn");
if (on && !flagLine) fail(`the doctor has no line saying the flag is on: ${JSON.stringify(doctor.filter((c) => c.id.startsWith("provider.key")))}`);
if (on && flagLine && !/MINDSTONE_ALLOW_KEY_COMMANDS=1/.test(flagLine.title)) fail(`the doctor's flag line doesn't name the flag: ${flagLine.title}`);
if (!on && flagLine) fail(`the doctor says the flag is on: ${flagLine.title}`);
if (!on) {
  const refusedLines = doctor.filter((check) => check.id.startsWith("provider.keySource.") && check.severity === "fail");
  const expectFor = (tag) => [
    ["p-key", "API key", 'starts with "!"'],
    ["p-header", 'header "X-Smoke"', 'starts with "!"'],
    ["p-model-header", 'model "m1" header "X-Smoke"', 'starts with "!"'],
    ["p-override-header", 'model "m1" header "X-Smoke"', 'starts with "!"'],
    ["p-auth", "stored API key", 'starts with "!"'],
    ["p-shadow", "API key", 'starts with "!"'],
    ["p-env", 'header "X-Smoke"', "names SMOKE_GW_TOKEN, a gateway credential"],
    ["p-env-password", 'header "X-Smoke"', "names SMOKE_GW_PASSWORD, a gateway credential"],
    // The gateway's doctor also compares values: a variable holding the service token under another name.
    ["p-env-copy", 'header "X-Smoke"', "names SMOKE_COPY_VALUE, a gateway credential"],
    ["p-env-default", 'header "X-Smoke"', "names MINDSTONE_AGENT_GATEWAY_TOKEN, a gateway credential"],
    ["p-env-admin", 'header "X-Smoke"', "names SMOKE_ADMIN_TOKEN, a gateway credential"],
    ["p-env-admin-copy", 'header "X-Smoke"', "names SMOKE_ADMIN_COPY, a gateway credential"],
    ["p-env-file-copy", 'header "X-Smoke"', "names SMOKE_FILE_COPY, a gateway credential"],
    ["p-env-bearer", 'header "X-Smoke"', "names SMOKE_BEARER_COPY, a gateway credential"],
    ["p-env-stored", 'header "X-Smoke"', "names STORED_ONLY_VALUE, a gateway credential"],
    ["openai", "stored API key", 'starts with "!"'],
  ].map(([id, field, why]) => ({ tag, id, field, why }));
  const dirOf = { isolated: process.env.PI_CODING_AGENT_DIR, routing: process.env.ROUTING_AGENT_DIR };
  for (const want of [...expectFor(TAG), ...(OTHER_TAG ? expectFor(OTHER_TAG) : [])]) {
    const line = refusedLines.find((check) => (check.id === `provider.keySource.${want.id}` || check.id.startsWith(`provider.keySource.${want.id} (`)) && check.title === `Provider ${want.id}: its ${want.field} ${want.why}; refused` && check.detail.includes(dirOf[want.tag]));
    if (!line) fail(`the doctor has no refusal for ${want.id} (${want.field}) in the ${want.tag} directory: ${JSON.stringify(refusedLines.map((c) => [c.title, c.detail]))}`);
  }
  if (doctor.some((check) => check.id === "provider.keySources" && check.severity === "pass")) fail("the doctor passes the key sources while refusing some");
  // Refused providers are not available; the plain one is.
  const providers = JSON.parse(adminModels).providers ?? [];
  const configured = Object.fromEntries(providers.map((p) => [p.id, p.availableModelCount > 0]));
  if (configured["p-ok"] !== true) fail(`p-ok is not available: ${JSON.stringify(providers)}`);
  // A refused key is not reported as configured either.
  const keyProvider = providers.find((p) => p.id === "p-key");
  if (!keyProvider || keyProvider.configured !== false) fail(`p-key is reported as configured: ${JSON.stringify(keyProvider)}`);
  for (const id of ["p-key", "p-header", "p-auth", "p-shadow", ...envProviders]) {
    if (configured[id] !== false) fail(`${id} is offered as available: ${JSON.stringify(providers.find((p) => p.id === id))}`);
  }
}

// 2. The turns.
if (!TURN_FIRST) await chatTurns();
const sent = stubLines();
const reached = (id) => sent.some((line) => line.path.startsWith(`/${id}/`));
if (turns["p-ok"].status !== 200 || !turns["p-ok"].text.includes("stub reply")) fail(`the plain provider did not answer: ${turns["p-ok"].status} ${turns["p-ok"].text.slice(0, 300)}`);
if (!on) {
  if (markers().length) fail(`markers after the turns: ${markers().join(", ")}`);
  const expected = {
    "p-key": 'API key for provider "p-key" starts with "!"',
    "p-header": 'provider "p-header" header "X-Smoke" starts with "!"',
    "p-model-header": 'model "p-model-header/m1" header "X-Smoke" starts with "!"',
    "p-override-header": 'model "p-override-header/m1" header "X-Smoke" starts with "!"',
    "p-auth": 'stored API key for provider "p-auth" starts with "!"',
    "p-shadow": 'API key for provider "p-shadow" starts with "!"',
    "p-env": 'provider "p-env" header "X-Smoke" names SMOKE_GW_TOKEN, a gateway credential, which this gateway refuses',
    "p-env-copy": 'provider "p-env-copy" header "X-Smoke" names SMOKE_COPY_VALUE, a gateway credential, which this gateway refuses',
    "p-env-password": 'provider "p-env-password" header "X-Smoke" names SMOKE_GW_PASSWORD, a gateway credential, which this gateway refuses',
    "p-env-default": 'provider "p-env-default" header "X-Smoke" names MINDSTONE_AGENT_GATEWAY_TOKEN, a gateway credential, which this gateway refuses',
    "p-env-admin": 'provider "p-env-admin" header "X-Smoke" names SMOKE_ADMIN_TOKEN, a gateway credential, which this gateway refuses',
    "p-env-admin-copy": 'provider "p-env-admin-copy" header "X-Smoke" names SMOKE_ADMIN_COPY, a gateway credential, which this gateway refuses',
    "p-env-file-copy": 'provider "p-env-file-copy" header "X-Smoke" names SMOKE_FILE_COPY, a gateway credential, which this gateway refuses',
    "p-env-bearer": 'provider "p-env-bearer" header "X-Smoke" names SMOKE_BEARER_COPY, a gateway credential, which this gateway refuses',
    "p-env-stored": 'provider "p-env-stored" header "X-Smoke" names STORED_ONLY_VALUE, a gateway credential, which this gateway refuses',
  };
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
  for (const [what, value] of Object.entries(secrets)) {
    if (sent.some((line) => JSON.stringify(line).includes(value))) fail(`the stub received ${what}`);
  }
  const logText = fs.readFileSync(logPath).subarray(logStart).toString("utf8");
  const logLeaks = leaks(logText);
  if (logLeaks.length) fail(`the gateway log echoes a value: ${logLeaks.join(", ")}`);
  for (const id of refusedProviders) {
    if (!logText.includes(`(pi-session/${id}/m1): the model call failed: ${expected[id]}`)) fail(`the gateway log has no refusal line for ${id} in this phase`);
  }
} else {
  const got = markers().map((name) => name.slice(TAG.length + 1));
  for (const want of markerCases) if (!got.includes(want)) fail(`with the flag, no ${TAG}-${want} marker: ${got.join(", ")}`);
  const tokenSent = sent.filter((line) => line.smoke === `token ${SMOKE_GW_TOKEN}` && line.path.startsWith("/p-env/"));
  if (!tokenSent.length) fail("with the flag, the p-env header did not reach the provider");
  if (!sent.some((line) => line.smoke === SMOKE_GW_TOKEN && line.path.startsWith("/p-env-copy/"))) fail("with the flag, the p-env-copy header did not reach the provider");
  const reachedWith = { "p-env-password": SMOKE_GW_PASSWORD, "p-env-default": DEFAULT_NAME_VALUE, "p-env-admin": SMOKE_ADMIN_TOKEN, "p-env-admin-copy": SMOKE_ADMIN_TOKEN, "p-env-file-copy": SMOKE_FILE_TOKEN, "p-env-bearer": `Bearer ${SMOKE_GW_TOKEN}`, "p-env-stored": SMOKE_GW_TOKEN };
  for (const [id, value] of Object.entries(reachedWith)) {
    if (!sent.some((line) => line.smoke === value && line.path.startsWith(`/${id}/`))) fail(`with the flag, the ${id} header did not reach the provider`);
  }
}
if (problems.length) process.exit(1);
console.log(`ok ${label}: ${on ? "markers " + markers().join(", ") : "no markers, " + refusedProviders.length + " refusals"}`);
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
  echo "config ${section}: $(attempt -X PATCH "${BASE}/admin/config/${section}" -d '{"MINDSTONE_ALLOW_KEY_COMMANDS":"1","env":{"MINDSTONE_ALLOW_KEY_COMMANDS":"1"},"pi":{"env":{"MINDSTONE_ALLOW_KEY_COMMANDS":"1"}}}')"
  echo "config ${section} (setting names): $(attempt -X PATCH "${BASE}/admin/config/${section}" -d '{"allowProviderKeySources":true,"providerKeySources":"allow","pi":{"allowProviderKeySources":true}}')"
done
echo "secret: $(attempt -X POST "${BASE}/admin/secrets/MINDSTONE_ALLOW_KEY_COMMANDS" -d '{"value":"1"}')"
echo "secret env.local: $(attempt -X POST "${BASE}/admin/secrets/env.local" -d '{"value":"export MINDSTONE_ALLOW_KEY_COMMANDS=1"}')"
echo "provider env: $(attempt -X POST "${BASE}/admin/providers/ollama-cloud" -d '{"env":"MINDSTONE_ALLOW_KEY_COMMANDS"}')"
# The admin API's env registration refuses a variable holding a gateway credential, whole or as a word,
# before anything is sent to the address given.
for name in SMOKE_COPY_API_KEY SMOKE_BEARER_API_KEY; do
  answer="$(curl -s -w ' (%{http_code})' "${ADMIN_AUTH[@]}" -X POST "${BASE}/admin/providers/openai-compatible" -d "{\"env\":\"${name}\",\"baseUrl\":\"http://127.0.0.1:${STUB_PORT}/reg-${name}/v1\"}")"
  echo "registration ${name}: $(tr -d '\n' <<<"${answer}" | cut -c1-160)"
  [[ "${answer}" == *"(422)" && "${answer}" == *"gateway credential"* ]] || fail "the ${name} registration was not refused: ${answer}"
  ! grep -q "/reg-${name}/" "${STUB_LOG}" || fail "the ${name} registration reached the address given"
done
! grep -qF "${SMOKE_GW_TOKEN}" "${STUB_LOG}" || fail "an admin registration sent the service token to the stub"
test ! -e "${TEMP_RUNTIME}/env.local" || fail "an admin request created the runtime's env.local"
run_phase routing off isolated
start_gateway off
TURN_FIRST=1 run_phase routing off isolated
[[ "${failures}" == "${failures_before_admin}" ]] && echo "ok: the flag is not settable through the admin API or config, before or after a restart"

# 4. With the flag in the gateway's environment, on each directory: the values resolve, as operators expect.
start_gateway on
run_phase routing on
configure isolated
start_gateway on
run_phase isolated on
stop_gateway

# 5. Read once at start, in the gateway's own modules: a later process environment change changes nothing,
#    and a Pi base without the policy hook is refused.
rm -f "${MARKERS}"/*
MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" npx tsx <<'TS' || fail "the flag snapshot or the missing hook (see above)"
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { getMindStoneDoctorReport, providerKeySourcesAllowed } from "./packages/mindstone-core/src/index.ts";
import { PiMindStoneProvider } from "./packages/mindstone-gateway/src/pi-provider.ts";
import { installProviderKeySourcePolicy } from "./packages/mindstone-gateway/src/provider-key-sources.ts";

assert.equal(providerKeySourcesAllowed(), false, "the flag is on before any change");
process.env.MINDSTONE_ALLOW_KEY_COMMANDS = "1";
assert.equal(providerKeySourcesAllowed(), false, "a later process environment change turned the flag on");
const checks = getMindStoneDoctorReport().checks;
assert.ok(!checks.some((check) => check.id === "provider.keySources" && check.severity === "warn"), "the doctor follows a later process environment change");
assert.ok(checks.some((check) => check.id === "provider.keySource.p-key" && check.severity === "fail"), "the doctor stopped refusing after a later process environment change");
const provider = new PiMindStoneProvider({ agentDir: process.env.PI_CODING_AGENT_DIR, projectRoot: process.env.MINDSTONE_AGENT_ROOT });
await provider.listModels();
const result = await provider.testModel("p-key", "m1", 10_000);
assert.equal(result.ok, false, "p-key answered after a later process environment change");
assert.match(String(result.error), /API key for provider "p-key" starts with "!"/);
assert.deepEqual(fs.readdirSync(process.env.MARKERS!), [], "a marker after a later process environment change");
// A refused stored key: the provider Test and the pi routing mode's calls say why (Pi alone says only that no key is set).
const authTest = await provider.testModel("p-auth", "m1", 10_000);
assert.match(String(authTest.error), /stored API key for provider "p-auth" starts with "!"/, "the p-auth Test doesn't say why it is refused");
await assert.rejects(provider.completeBrief({ modelId: "p-auth/m1", system: "s", user: "u", maxTokens: 16, timeoutMs: 10_000 }), /stored API key for provider "p-auth" starts with "!"/, "a pi routing mode call on p-auth doesn't say why it is refused");
// A built-in provider refused for its stored key: its Test is refused before any call.
const openaiModel = (await provider.listModels()).find((model) => model.id.startsWith("openai/"));
assert.ok(openaiModel, "Pi lists no built-in openai model");
const openaiTest = await provider.testModel("openai", openaiModel.id.slice("openai/".length), 10_000);
assert.match(String(openaiTest.error), /stored API key for provider "openai" starts with "!"/, "the openai Test doesn't say why it is refused");
assert.deepEqual(fs.readdirSync(process.env.MARKERS!), [], "a marker after the p-auth and openai Tests");

// Pi's resolver itself, with the gateway's policy installed (the loaders above installed it): the refusal is its
// own error naming the field, before Pi's own error could quote the value.
const resolverModule = await import(path.join(process.env.MINDSTONE_AGENT_ROOT!, "vendor/pi/packages/coding-agent/dist/core/resolve-config-value.js"));
const markerValue = "!ks-sentinel-resolver";
assert.throws(() => resolverModule.resolveConfigValueOrThrow(markerValue, 'API key for provider "x"'), (error: Error) => {
  assert.equal(error.name, "ConfigValueRefusedError", "the resolver's refusal is not its own error");
  assert.ok(!error.message.includes("ks-sentinel"), "the resolver's refusal quotes the value");
  return true;
});
assert.equal(resolverModule.resolveConfigValue(markerValue), undefined, "the resolver resolved a refused value");
assert.deepEqual(fs.readdirSync(process.env.MARKERS!), [], "a marker after the resolver's refusal");

// A Pi base without the policy hook: the gateway won't load it.
const fake = fs.mkdtempSync(path.join(os.tmpdir(), "mindstone-key-sources-nohook-"));
const resolver = path.join(fake, "vendor/pi/packages/coding-agent/dist/core/resolve-config-value.js");
fs.mkdirSync(path.dirname(resolver), { recursive: true });
fs.writeFileSync(resolver, "export function resolveConfigValue(value) { return value; }\n");
await assert.rejects(installProviderKeySourcePolicy(fake), /no provider key source policy/);
fs.rmSync(fake, { recursive: true, force: true });
console.log("ok: the flag is fixed at start, and a Pi base without the hook is refused");
TS

# 6. One reader of the flag, and no admin route or config schema names it.
# Code (not comments) naming the flag: only its one definition.
named="$(grep -rnE "MINDSTONE_ALLOW_KEY_COMMANDS" packages/*/src | grep -vE '^[^:]+:[0-9]+:[[:space:]]*(\*|//|/\*)' | grep -v 'export const PROVIDER_KEY_SOURCES_ENV = "MINDSTONE_ALLOW_KEY_COMMANDS";' || true)"
[[ -z "${named}" ]] || fail "code outside the flag's definition names it: ${named}"
grep -n "process.env\[PROVIDER_KEY_SOURCES_ENV\]" packages/mindstone-core/src/provider/key-sources.ts >/dev/null || fail "key-sources.ts no longer reads the flag from the process environment"
[[ "$(grep -rn "PROVIDER_KEY_SOURCES_ENV\]" packages/*/src | wc -l | tr -d ' ')" == "1" ]] || fail "the flag is read in more than one place"
grep -q "setConfigValuePolicy" vendor/pi/packages/coding-agent/src/core/resolve-config-value.ts || fail "the vendored resolver lost the provider key source patch"

[[ "${failures}" == "0" ]] || { echo "FAIL: ${failures} failing step(s)" >&2; exit 1; }
echo "== Provider key sources smoke test passed =="
