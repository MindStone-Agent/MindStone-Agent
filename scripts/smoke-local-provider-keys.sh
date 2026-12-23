#!/usr/bin/env bash
# Local provider keys smoke: a local provider's (ollama, lmstudio, local-openai) key comes only from a key
# stored as a secret or from the provider's own variable, MINDSTONE_LOCAL_<ID>_API_KEY; Ollama Cloud's
# (ollama-cloud) only from a stored secret, OLLAMA_API_KEY or MINDSTONE_OLLAMA_CLOUD_API_KEY. Every other source
# (another variable, "${NAME}", "!command", another provider's variable) is refused at registration, by the
# model listing, by the request path (Pi's resolver), by the provider Test and in a chat turn, and the doctor
# names the entry with its fix.
#
# A real gateway (base+60) and a recording stub listener (base+62) on loopback. The stub writes down every
# request it gets (method, path, all headers, body). The gateway's environment holds a sentinel value in each
# refused variable (written to the runtime's env.local, as an install does, since scripts/env.sh drops the
# hosted keys from the caller's environment); at every start the gateway is shown to see each one, through a
# plain provider whose key and headers read them. None may reach the stub otherwise, and no request for a
# refused source may carry Authorization. A network guard in the gateway and in the in-process checks refuses
# every address but loopback, so nothing leaves the machine; Ollama Cloud's fixed address is answered by the
# stub (/cloud/...). Synthetic sentinel values only; no live model or provider calls.
#
# SMOKE_KEEP_GOING=1 reports every failing check instead of stopping at the first (to show a base without the
# rule failing each one); the run still exits non-zero.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The processes listening on a port, through lsof or ss; on a host with neither the smoke stops here, saying so (#705).
source "${SCRIPT_DIR}/lib/port-listeners.sh"
port_listeners_require
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-local-keys-smoke.XXXXXX")"
TEMP_RUNTIME="$(cd "${TEMP_RUNTIME}" && pwd -P)"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 60))"
STUB_PORT="$((SMOKE_PORT_BASE + 62))"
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
export STUB_LOG="${TEMP_RUNTIME}/stub.log"
export GUARD_LOG="${TEMP_RUNTIME}/guard.log"
export CMD_MARKER="${TEMP_RUNTIME}/command-ran"
export STUB_PORT GATEWAY_PORT PROJECT_ROOT
export SMOKE_GW_TOKEN="local-keys-smoke-service-token-7731"
export SMOKE_ADMIN_TOKEN="local-keys-smoke-admin-token-7731"
# Refused sources: each holds a sentinel ("lpk-sentinel"), which must never reach the stub.
export ANTHROPIC_API_KEY="lpk-sentinel-anthropic-7731"
export OPENAI_API_KEY="lpk-sentinel-openai-7731"
export EMBEDDER_API_KEY="lpk-sentinel-embedder-7731"
export FOO_API_KEY="lpk-sentinel-foo-7731"
# A lower-case name: variable names are case-sensitive, so this is not OLLAMA_API_KEY.
export ollama_api_key="lpk-sentinel-lower-ollama-7731"
# Another provider's own variable: right for lmstudio, refused for local-openai.
export MINDSTONE_LOCAL_LMSTUDIO_API_KEY="lpk-sentinel-lmstudio-namespace-7731"
# The allowed sources' values ("lpk-good"): each must reach the stub exactly.
export MINDSTONE_LOCAL_LOCAL_OPENAI_API_KEY="lpk-good-local-openai-namespace-7731"
export MINDSTONE_LOCAL_OLLAMA_API_KEY="lpk-good-ollama-namespace-7731"
export SMOKE_SECRET_VALUE="lpk-good-stored-secret-7731"
# Ollama Cloud's two variables (OLLAMA_API_KEY is refused for the local ollama provider).
export OLLAMA_API_KEY="lpk-good-ollama-api-key-7731"
export MINDSTONE_OLLAMA_CLOUD_API_KEY="lpk-good-ollama-cloud-7731"
# Every variable above, which the gateway must see at each start (write_phase's envcheck provider).
ENV_CHECK_NAMES=(ollama_api_key ANTHROPIC_API_KEY OPENAI_API_KEY EMBEDDER_API_KEY FOO_API_KEY MINDSTONE_LOCAL_LMSTUDIO_API_KEY MINDSTONE_LOCAL_LOCAL_OPENAI_API_KEY MINDSTONE_LOCAL_OLLAMA_API_KEY OLLAMA_API_KEY MINDSTONE_OLLAMA_CLOUD_API_KEY)
export ENV_CHECK_NAMES_TEXT="${ENV_CHECK_NAMES[*]}"
mkdir -p "${PI_CODING_AGENT_DIR}" "${TEMP_RUNTIME}/work"
: >"${STUB_LOG}"
: >"${GUARD_LOG}"
cd "${PROJECT_ROOT}"
echo "== Local provider keys smoke test =="
if [[ "${SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
# scripts/env.sh unsets ANTHROPIC_API_KEY, OPENAI_API_KEY and the other hosted keys from the caller's
# environment and then sources the runtime's env.local: the values go there, as an install puts them.
for name in "${ENV_CHECK_NAMES[@]}"; do printf 'export %s=%q\n' "${name}" "${!name}"; done >"${TEMP_RUNTIME}/env.local"

failures=0
fail() {
  echo "FAIL: $*" >&2
  if [[ "${SMOKE_KEEP_GOING:-}" == "1" ]]; then failures=$((failures + 1)); return 0; fi
  echo "--- gateway log" >&2; tail -n 30 "${TEMP_RUNTIME}/gateway.log" >&2 || true; exit 1
}

# The network guard: only loopback is reached; any other address is refused and written down (host only).
cat >"${TEMP_RUNTIME}/net-guard.mjs" <<'MJS'
import { appendFileSync } from "node:fs";
import dns from "node:dns";
const loopback = (host) => host === "localhost" || host === "127.0.0.1" || host === "::1" || host === "[::1]";
const note = (what) => appendFileSync(process.env.GUARD_LOG, `${what}\n`);
const realFetch = globalThis.fetch;
globalThis.fetch = async (input, init) => {
  const url = new URL(typeof input === "string" ? input : input instanceof URL ? input.href : input.url);
  // Ollama Cloud's fixed address is answered by the stub, under /cloud.
  if (url.hostname === "ollama.com" && process.env.STUB_PORT) {
    const routed = `http://127.0.0.1:${process.env.STUB_PORT}/cloud${url.pathname}${url.search}`;
    return realFetch(typeof input === "string" || input instanceof URL ? routed : new Request(routed, input), init);
  }
  if (!loopback(url.hostname)) { note(`fetch ${url.hostname}`); throw new TypeError(`net guard: ${url.hostname} is not loopback`); }
  return realFetch(input, init);
};
const realLookup = dns.lookup;
dns.lookup = function (host, ...rest) {
  if (!loopback(host)) { note(`dns ${host}`); const callback = rest[rest.length - 1]; const error = Object.assign(new Error(`net guard: ${host}`), { code: "ENOTFOUND" }); if (typeof callback === "function") { process.nextTick(callback, error); return; } throw error; }
  return realLookup.call(this, host, ...rest);
};
MJS
export NET_GUARD="file://${TEMP_RUNTIME}/net-guard.mjs"

python3 - <<'PY'
import json, os, pathlib
root = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"])
p = root / "mindstone" / "config.json"
c = json.loads(p.read_text())
gw = c.setdefault("gateway", {})
gw["auth"] = {"mode": "token", "tokenEnv": "SMOKE_GW_TOKEN"}
gw["admin"] = {"tokenEnv": "SMOKE_ADMIN_TOKEN"}
gw.setdefault("http", {}).setdefault("chatCompletions", {})["enabled"] = True
c["routing"] = {"mode": "pi-session", "defaultAgentId": "default", "defaultModel": "p-ok/m1", "pi": {"gatewayBuiltinTools": [], "noExtensions": True, "noSkills": True, "noContextFiles": True}}
c["workspace"] = {"root": str(root / "work")}
c.setdefault("memory", {})["autoRecall"] = False
p.write_text(json.dumps(c, indent=2) + "\n")
PY

# The recording stub: a model list for GET .../models, a streamed "stub reply" for chat, every request written down.
node -e '
const fs = require("fs");
require("http").createServer((req, res) => {
  let raw = "";
  req.on("data", (chunk) => { raw += chunk; });
  req.on("end", () => {
    fs.appendFileSync(process.env.STUB_LOG, JSON.stringify({ method: req.method, path: req.url, headers: req.headers, body: raw }) + "\n");
    // The Ollama Cloud model lookup: refused without a key, so a registration asks once more with its key.
    if (req.method === "POST" && req.url === "/cloud/api/show") {
      if (!req.headers.authorization) { res.writeHead(401, { "content-type": "application/json" }); res.end("{\"error\":\"unauthorized\"}"); return; }
      res.writeHead(200, { "content-type": "application/json" }); res.end(JSON.stringify({ capabilities: ["completion"] })); return;
    }
    if (req.method === "GET" && req.url.endsWith("/models")) { res.writeHead(200, { "content-type": "application/json" }); res.end(JSON.stringify({ data: [{ id: "m1" }] })); return; }
    if (req.method === "POST" && req.url.endsWith("/chat/completions")) {
      const chunk = (delta, finish) => "data: " + JSON.stringify({ id: "c1", object: "chat.completion.chunk", created: 1, model: "m1", choices: [{ index: 0, delta, finish_reason: finish }] }) + "\n\n";
      res.writeHead(200, { "content-type": "text/event-stream" });
      res.write(chunk({ role: "assistant", content: "stub reply" }, null));
      res.write(chunk({}, "stop"));
      res.end("data: [DONE]\n\n");
      return;
    }
    res.writeHead(404); res.end();
  });
}).listen(Number(process.env.STUB_PORT), "127.0.0.1");' &
stub_pid=$!

start_gateway() {
  stop_gateway
  NODE_OPTIONS="--import=${NET_GUARD}" ./scripts/start-gateway.sh >>"${TEMP_RUNTIME}/gateway.log" 2>&1 &
  gateway_pid=$!
  local up=0
  for _ in $(seq 1 60); do curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1 && { up=1; break; }; sleep 0.5; done
  [[ "${up}" == "1" ]] || { fail "the gateway did not start"; return 0; }
  check_gateway_env
}

# The gateway sees every variable in ENV_CHECK_NAMES, with its value: the plain provider "envcheck" (write_phase)
# reads FOO_API_KEY as its key and each variable in a header of its own, and its Test must send each one exactly.
# Without this, a variable the gateway never had would make every "nothing reached the stub" check pass.
check_gateway_env() {
  node --input-type=module <<'JS' || fail "startup (see above)"
import fs from "node:fs";
const { GATEWAY_PORT, SMOKE_GW_TOKEN, SMOKE_ADMIN_TOKEN, STUB_LOG } = process.env;
const admin = { authorization: `Bearer ${SMOKE_GW_TOKEN}`, "x-mindstone-admin-token": SMOKE_ADMIN_TOKEN, "x-mindstone-user-role": "admin", "x-mindstone-user-id": "smoke-admin", "content-type": "application/json" };
const lines = () => fs.readFileSync(STUB_LOG, "utf8").split("\n").filter(Boolean);
// The Test needs advanced settings (granted here, as section 1 does; idempotent).
await fetch(`http://127.0.0.1:${GATEWAY_PORT}/admin/permissions/advanced`, { method: "POST", headers: admin, body: JSON.stringify({ enabled: true, confirm: "enable advanced settings" }) }).then((reply) => reply.text());
const before = lines().length;
const answer = await fetch(`http://127.0.0.1:${GATEWAY_PORT}/admin/providers/envcheck/test`, { method: "POST", headers: admin, body: JSON.stringify({ model: "m1" }), signal: AbortSignal.timeout(60000) }).then((reply) => reply.text()).catch((error) => String(error));
const sent = lines().slice(before).map((text) => JSON.parse(text)).filter((request) => request.path === "/envcheck/v1/chat/completions");
const problems = [];
if (sent.length === 0) problems.push(`the envcheck provider's Test sent nothing: ${answer.replace(/lpk-[a-z0-9-]+/g, "<value>").replace(/\s+/g, " ").slice(0, 400)}`);
const header = (name) => `x-env-${name === name.toUpperCase() ? "" : "lower-"}${name.toLowerCase().replace(/_/g, "-")}`;
for (const name of process.env.ENV_CHECK_NAMES_TEXT.split(" ")) {
  const got = name === "FOO_API_KEY" ? sent[0]?.headers.authorization : sent[0]?.headers[header(name)];
  const expected = name === "FOO_API_KEY" ? `Bearer ${process.env[name]}` : process.env[name];
  if (got !== expected) problems.push(`the gateway doesn't see ${name}`);
}
for (const problem of problems) console.error(`FAIL startup: ${problem}`);
if (problems.length) process.exit(1);
JS
}

# The provider files for one phase: p-ok (a plain provider the stub answers, the default model) and the local
# providers PHASE names, each at its own path on the stub. $1: the phase's JSON, {"<provider id>": {apiKey?,
# headers?, auth?}}; "auth" is a stored API key in auth.json.
write_phase() {
  PHASE_JSON="$1" node --input-type=module <<'JS'
import fs from "node:fs";
const dir = process.env.PI_CODING_AGENT_DIR;
const stub = `http://127.0.0.1:${process.env.STUB_PORT}`;
const phase = JSON.parse(process.env.PHASE_JSON);
const providers = { "p-ok": { baseUrl: `${stub}/p-ok/v1`, api: "openai-completions", apiKey: "stub-key", models: [{ id: "m1" }] } };
// The plain provider check_gateway_env tests: every sentinel and allowed variable, by name, reaches only it.
const header = (name) => `x-env-${name === name.toUpperCase() ? "" : "lower-"}${name.toLowerCase().replace(/_/g, "-")}`;
const names = process.env.ENV_CHECK_NAMES_TEXT.split(" ");
providers.envcheck = { baseUrl: `${stub}/envcheck/v1`, api: "openai-completions", apiKey: "$FOO_API_KEY", headers: Object.fromEntries(names.filter((name) => name !== "FOO_API_KEY").map((name) => [header(name), `$${name}`])), models: [{ id: "m1" }] };
const auth = {};
for (const [id, entry] of Object.entries(phase)) {
  providers[id] = { baseUrl: `${stub}/${entry.path}/v1`, api: "openai-completions", models: [{ id: "m1" }], ...(entry.apiKey !== undefined ? { apiKey: entry.apiKey } : {}), ...(entry.headers ? { headers: entry.headers } : {}) };
  if (entry.auth !== undefined) auth[id] = { type: "api_key", key: entry.auth };
}
fs.writeFileSync(`${dir}/models.json`, JSON.stringify({ providers }, null, 2) + "\n", { mode: 0o600 });
fs.writeFileSync(`${dir}/auth.json`, JSON.stringify(auth, null, 2) + "\n", { mode: 0o600 });
JS
}

# The checks every phase runs on its refused local providers: the provider says it needs a key, the Test and a
# chat turn are refused with the rule and its fix, the doctor names the entry with its fix, and the stub got
# nothing at the provider's path. $1: the phase's JSON (as write_phase), with "case" naming each.
check_refused_phase() {
  PHASE_JSON="$1" node --input-type=module <<'JS' || fail "a refused phase (see above)"
import fs from "node:fs";
const { GATEWAY_PORT, SMOKE_GW_TOKEN, SMOKE_ADMIN_TOKEN, STUB_LOG } = process.env;
const phase = JSON.parse(process.env.PHASE_JSON);
const base = `http://127.0.0.1:${GATEWAY_PORT}`;
const service = { authorization: `Bearer ${SMOKE_GW_TOKEN}` };
const admin = { ...service, "x-mindstone-admin-token": SMOKE_ADMIN_TOKEN, "x-mindstone-user-role": "admin", "x-mindstone-user-id": "smoke-admin", "content-type": "application/json" };
const problems = [];
const fail = (message) => { problems.push(message); console.error(`FAIL ${message}`); };
const own = (id) => (id === "ollama-cloud" ? "OLLAMA_API_KEY or MINDSTONE_OLLAMA_CLOUD_API_KEY" : `MINDSTONE_LOCAL_${id.replace(/[^A-Za-z0-9]/g, "_").toUpperCase()}_API_KEY`);
// The fix is core's own text (providerKeyFix, the one shared string), so the smoke keeps no copy of its own.
const core = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-core/dist/index.js`);
const fix = (id) => core.providerKeyFix(id);
const unescape = (text) => text.replace(/\\"/g, '"');

const modelsAnswer = await (await fetch(`${base}/admin/models`, { headers: admin })).json();
const doctor = (await (await fetch(`${base}/admin/doctor`, { headers: admin })).json()).report?.checks ?? [];
for (const [id, entry] of Object.entries(phase)) {
  const label = `[${entry.case}] ${id}`;
  // The provider reports it needs a key: none of its models is available, and a refused API key is not configured.
  const listed = (modelsAnswer.providers ?? []).find((provider) => provider.id === id);
  const keyRefused = entry.apiKey !== undefined && !entry.headers;
  if (!listed) fail(`${label}: /admin/models doesn't list the provider`);
  else if (listed.availableModelCount !== 0 || (keyRefused && listed.configured !== false)) fail(`${label}: sink: the provider is offered as configured or available: ${JSON.stringify(listed)}`);
  // The provider Test.
  const test = await fetch(`${base}/admin/providers/${id}/test`, { method: "POST", headers: admin, body: JSON.stringify({ model: "m1" }), signal: AbortSignal.timeout(60000) });
  const testBody = await test.json().catch(() => ({}));
  if (testBody.ok !== false) fail(`${label}: Test: it was not refused: ${JSON.stringify(testBody).slice(0, 300)}`);
  else if (!String(testBody.error).includes(own(id)) || !String(testBody.error).includes(fix(id))) fail(`${label}: Test: the refusal doesn't give the rule and the fix: ${String(testBody.error).slice(0, 300)}`);
  // A chat turn on it.
  const turn = await fetch(`${base}/v1/chat/completions`, { method: "POST", headers: { ...service, "content-type": "application/json", "x-mindstone-conversation-id": `local-keys-${entry.case}-${id}` }, body: JSON.stringify({ model: `${id}/m1`, messages: [{ role: "user", content: "hello" }] }), signal: AbortSignal.timeout(90000) });
  const turnText = unescape(await turn.text());
  if (turnText.includes("stub reply")) fail(`${label}: chat turn: it was answered`);
  if (!turnText.includes(own(id)) || !turnText.includes(fix(id))) fail(`${label}: chat turn: the error doesn't give the rule and the fix: ${turnText.slice(0, 300)}`);
  // The doctor.
  const line = doctor.find((check) => (check.id === `provider.pinnedKeySource.${id}` || check.id.startsWith(`provider.pinnedKeySource.${id} (`)) && check.severity === "fail");
  if (!line) fail(`${label}: doctor: no line names the entry: ${JSON.stringify(doctor.filter((check) => check.id.startsWith("provider.")).map((check) => check.id))}`);
  else if (!line.detail.includes(fix(id))) fail(`${label}: doctor: the line doesn't give the fix: ${line.title} / ${line.detail}`);
  // No model request reached the provider's address, and nothing there carried Authorization or a value. (A
  // local Ollama is asked what each model can do, /api/show, never with a key.)
  const reached = fs.readFileSync(STUB_LOG, "utf8").split("\n").filter(Boolean).map((text) => JSON.parse(text)).filter((request) => request.path.startsWith(`/${entry.path}/`));
  const bad = reached.filter((request) => /\/(models|chat\/completions)$/.test(request.path) || request.headers.authorization !== undefined || JSON.stringify(request).includes("lpk-sentinel"));
  if (bad.length) fail(`${label}: the stub got ${bad.length} request(s) at the provider's address: ${JSON.stringify(bad.map((request) => [request.method, request.path, request.headers.authorization ?? null]))}`);
}
if (problems.length) process.exit(1);
console.log(`ok: ${Object.values(phase).map((entry) => entry.case).join(", ")}: refused at Test, chat turn, doctor and availability; nothing sent`);
JS
}

# 1. Registration through the admin API. Each refused env is refused before anything is sent, with or without
#    explicit models, and models.json is left as it was. Advanced settings first, so nothing else refuses.
write_phase '{}'
start_gateway
ADMIN_AUTH=(-H "Authorization: Bearer ${SMOKE_GW_TOKEN}" -H "x-mindstone-admin-token: ${SMOKE_ADMIN_TOKEN}" -H "x-mindstone-user-role: admin" -H "x-mindstone-user-id: smoke-admin" -H "content-type: application/json")
BASE="http://127.0.0.1:${GATEWAY_PORT}"
STUB="http://127.0.0.1:${STUB_PORT}"
curl -s "${ADMIN_AUTH[@]}" -X POST "${BASE}/admin/permissions/advanced" -d '{"enabled":true,"confirm":"enable advanced settings"}' >/dev/null
# Core's fix texts, as they appear inside a JSON answer (providerKeyFix: the one shared string).
FIX_LOCAL_OPENAI="$(node --input-type=module -e 'const core = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-core/dist/index.js`); process.stdout.write(JSON.stringify(core.providerKeyFix("local-openai")).slice(1, -1));')"
FIX_OLLAMA_CLOUD="$(node --input-type=module -e 'const core = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-core/dist/index.js`); process.stdout.write(JSON.stringify(core.providerKeyFix("ollama-cloud")).slice(1, -1));')"
REFUSED_ENVS=(ANTHROPIC_API_KEY OPENAI_API_KEY EMBEDDER_API_KEY FOO_API_KEY '${ANTHROPIC_API_KEY}' "!printf lpk-sentinel-command-7731; touch ${CMD_MARKER}" MINDSTONE_LOCAL_LMSTUDIO_API_KEY)
models_before="$(shasum -a 256 "${PI_CODING_AGENT_DIR}/models.json")"
index=0
for name in "${REFUSED_ENVS[@]}"; do
  index=$((index + 1))
  for models in "" ',"models":["m1"]'; do
    body="$(NAME="${name}" URL="${STUB}/reg-${index}/v1" MODELS="${models}" node -e 'process.stdout.write(`{"env":${JSON.stringify(process.env.NAME)},"baseUrl":${JSON.stringify(process.env.URL)}${process.env.MODELS}}`)')"
    answer="$(curl -s -w ' (%{http_code})' "${ADMIN_AUTH[@]}" -X POST "${BASE}/admin/providers/openai-compatible" -d "${body}")"
    echo "registration env ${index}${models:+ (models)}: $(tr -d '\n' <<<"${answer}" | cut -c1-140)"
    [[ "${answer}" == *"(400)" ]] || fail "registration: env ${index} (${name}) was not refused with 400: ${answer}"
    [[ "${answer}" == *"MINDSTONE_LOCAL_LOCAL_OPENAI_API_KEY"* && "${answer}" == *"${FIX_LOCAL_OPENAI}"* ]] || fail "registration: env ${index}'s refusal doesn't give the rule and the fix: ${answer}"
    [[ "${answer}" != *"lpk-sentinel"* ]] || fail "registration: env ${index}'s answer echoes a value"
  done
  ! grep -q "/reg-${index}/" "${STUB_LOG}" || fail "registration: env ${index} (${name}) reached the address given"
done
# Ollama Cloud (its address is fixed; the stub answers it under /cloud): every variable but OLLAMA_API_KEY and
# MINDSTONE_OLLAMA_CLOUD_API_KEY is refused before anything is sent, with or without models.
CLOUD_REFUSED_ENVS=(ANTHROPIC_API_KEY OPENAI_API_KEY EMBEDDER_API_KEY FOO_API_KEY '${OLLAMA_API_KEY}' "!printf lpk-sentinel-command-7731; touch ${CMD_MARKER}" MINDSTONE_LOCAL_OLLAMA_API_KEY)
for name in "${CLOUD_REFUSED_ENVS[@]}"; do
  for models in "" ',"models":["m1"]'; do
    body="$(NAME="${name}" MODELS="${models}" node -e 'process.stdout.write(`{"env":${JSON.stringify(process.env.NAME)}${process.env.MODELS}}`)')"
    answer="$(curl -s -w ' (%{http_code})' "${ADMIN_AUTH[@]}" -X POST "${BASE}/admin/providers/ollama-cloud" -d "${body}")"
    echo "registration ollama-cloud env ${name:0:24}${models:+ (models)}: $(tr -d '\n' <<<"${answer}" | cut -c1-140)"
    [[ "${answer}" == *"(400)" ]] || fail "registration: ollama-cloud env ${name} was not refused with 400: ${answer}"
    [[ "${answer}" == *"OLLAMA_API_KEY or MINDSTONE_OLLAMA_CLOUD_API_KEY"* && "${answer}" == *"${FIX_OLLAMA_CLOUD}"* ]] || fail "registration: ollama-cloud env ${name}'s refusal doesn't give the rule and the fix: ${answer}"
    [[ "${answer}" != *"lpk-sentinel"* ]] || fail "registration: ollama-cloud env ${name}'s answer echoes a value"
  done
done
! grep -q '"path":"/cloud/' "${STUB_LOG}" || fail "registration: a refused ollama-cloud registration reached Ollama Cloud's address"
# Ollama Cloud's variable is not the local Ollama's: OLLAMA_API_KEY is refused for ollama.
answer="$(curl -s -w ' (%{http_code})' "${ADMIN_AUTH[@]}" -X POST "${BASE}/admin/providers/ollama" -d "{\"env\":\"OLLAMA_API_KEY\",\"baseUrl\":\"${STUB}/reg-ollama-api/v1\"}")"
[[ "${answer}" == *"(400)" && "${answer}" == *"MINDSTONE_LOCAL_OLLAMA_API_KEY"* ]] || fail "registration: ollama env OLLAMA_API_KEY was not refused with 400: ${answer}"
! grep -q "/reg-ollama-api/" "${STUB_LOG}" || fail "registration: ollama env OLLAMA_API_KEY reached the address given"
[[ "$(shasum -a 256 "${PI_CODING_AGENT_DIR}/models.json")" == "${models_before}" ]] || fail "registration: a refused registration changed models.json: $(cat "${PI_CODING_AGENT_DIR}/models.json")"
# Ollama Cloud's two variables are taken (models given, so nothing is listed).
for name in OLLAMA_API_KEY MINDSTONE_OLLAMA_CLOUD_API_KEY; do
  answer="$(curl -s -w ' (%{http_code})' "${ADMIN_AUTH[@]}" -X POST "${BASE}/admin/providers/ollama-cloud" -d "{\"env\":\"${name}\",\"models\":[\"m1\"]}")"
  [[ "${answer}" == *"(200)" ]] || fail "registration: ollama-cloud env ${name} was refused: ${answer}"
done

# 2. Registration with an allowed source: a stored secret, then the provider's own variable. The listing
#    gets exactly that value.
# Stored under lmstudio's own name: a stored secret is used only by what stored it (the stored secret ownership rule).
answer="$(curl -s -w ' (%{http_code})' "${ADMIN_AUTH[@]}" -X POST "${BASE}/admin/secrets/lmstudio.key" -d "{\"value\":\"${SMOKE_SECRET_VALUE}\"}")"
[[ "${answer}" == *"(200)" ]] || fail "storing the secret: ${answer}"
answer="$(curl -s -w ' (%{http_code})' "${ADMIN_AUTH[@]}" -X POST "${BASE}/admin/providers/lmstudio" -d "{\"secret\":\"lmstudio.key\",\"baseUrl\":\"${STUB}/good-secret/v1\"}")"
echo "registration with a stored secret: $(tr -d '\n' <<<"${answer}" | cut -c1-140)"
[[ "${answer}" == *"(200)" ]] || fail "registration: a stored secret was refused: ${answer}"
answer="$(curl -s -w ' (%{http_code})' "${ADMIN_AUTH[@]}" -X POST "${BASE}/admin/providers/openai-compatible" -d "{\"env\":\"MINDSTONE_LOCAL_LOCAL_OPENAI_API_KEY\",\"baseUrl\":\"${STUB}/good-env/v1\"}")"
echo "registration with the provider's own variable: $(tr -d '\n' <<<"${answer}" | cut -c1-140)"
[[ "${answer}" == *"(200)" ]] || fail "registration: the provider's own variable was refused: ${answer}"
# Ollama Cloud from MINDSTONE_OLLAMA_CLOUD_API_KEY, listed: the listing and the keyed model lookup (asked once
# more with the key after a 401) send exactly its value.
answer="$(curl -s -w ' (%{http_code})' "${ADMIN_AUTH[@]}" -X POST "${BASE}/admin/providers/ollama-cloud" -d '{"env":"MINDSTONE_OLLAMA_CLOUD_API_KEY"}')"
echo "registration ollama-cloud with MINDSTONE_OLLAMA_CLOUD_API_KEY, listed: $(tr -d '\n' <<<"${answer}" | cut -c1-140)"
[[ "${answer}" == *"(200)" ]] || fail "registration: ollama-cloud listed with MINDSTONE_OLLAMA_CLOUD_API_KEY was refused: ${answer}"

# 3. The model listing (core's probe) on its own, each refused source and the two allowed ones. Run in a process
#    of its own with the network guard.
NODE_OPTIONS="--import=${NET_GUARD}" npx tsx <<'TS' || fail "probe (see above)"
import fs from "node:fs";
const core = await import("./packages/mindstone-core/src/provider/local-models.ts") as Record<string, unknown>;
const stub = `http://127.0.0.1:${process.env.STUB_PORT}`;
const problems: string[] = [];
const fail = (message: string) => { problems.push(message); console.error(`FAIL probe: ${message}`); };
const requests = (path: string) => fs.readFileSync(process.env.STUB_LOG!, "utf8").split("\n").filter(Boolean).map((text) => JSON.parse(text)).filter((request) => request.path.startsWith(`/${path}/`));
const probe = core.probeProviderModels as undefined | ((params: { providerId: string; baseUrl: string; key?: { secret: string } | { env: string }; timeoutMs?: number }) => Promise<{ ok: boolean }>);
if (typeof probe !== "function") {
  fail("core has no listing that checks a local provider's key source (probeProviderModels)");
} else {
  const refused = ["ANTHROPIC_API_KEY", "OPENAI_API_KEY", "EMBEDDER_API_KEY", "FOO_API_KEY", "${ANTHROPIC_API_KEY}", "!printf lpk-sentinel-command-7731", "MINDSTONE_LOCAL_LMSTUDIO_API_KEY"];
  for (const [index, name] of refused.entries()) {
    await probe({ providerId: "local-openai", baseUrl: `${stub}/probe-${index}/v1`, key: { env: name }, timeoutMs: 5000 });
    for (const request of requests(`probe-${index}`)) {
      if (request.headers.authorization !== undefined) fail(`${name}: the listing sent Authorization`);
      if (JSON.stringify(request).includes("lpk-sentinel")) fail(`${name}: the listing sent the value`);
    }
  }
  await probe({ providerId: "local-openai", baseUrl: `${stub}/probe-own/v1`, key: { env: "MINDSTONE_LOCAL_LOCAL_OPENAI_API_KEY" }, timeoutMs: 5000 });
  const own = requests("probe-own").map((request) => request.headers.authorization);
  if (own.length !== 1 || own[0] !== `Bearer ${process.env.MINDSTONE_LOCAL_LOCAL_OPENAI_API_KEY}`) fail(`the provider's own variable: the listing sent ${JSON.stringify(own)}`);
  await probe({ providerId: "lmstudio", baseUrl: `${stub}/probe-secret/v1`, key: { secret: process.env.SMOKE_SECRET_VALUE! }, timeoutMs: 5000 });
  const secret = requests("probe-secret").map((request) => request.headers.authorization);
  if (secret.length !== 1 || secret[0] !== `Bearer ${process.env.SMOKE_SECRET_VALUE}`) fail(`a stored secret: the listing sent ${JSON.stringify(secret)}`);
  // Ollama Cloud (asked here at the stub): only OLLAMA_API_KEY or MINDSTONE_OLLAMA_CLOUD_API_KEY is read and sent.
  const cloudRefused = ["ANTHROPIC_API_KEY", "OPENAI_API_KEY", "EMBEDDER_API_KEY", "FOO_API_KEY", "ollama_api_key", "${OLLAMA_API_KEY}", "!printf lpk-sentinel-command-7731", "MINDSTONE_LOCAL_OLLAMA_API_KEY"];
  for (const [index, name] of cloudRefused.entries()) {
    await probe({ providerId: "ollama-cloud", baseUrl: `${stub}/probe-cloud-${index}/v1`, key: { env: name }, timeoutMs: 5000 });
    for (const request of requests(`probe-cloud-${index}`)) {
      if (request.headers.authorization !== undefined) fail(`ollama-cloud ${name}: the listing sent Authorization`);
      if (JSON.stringify(request).includes("lpk-sentinel")) fail(`ollama-cloud ${name}: the listing sent the value`);
    }
  }
  for (const name of ["OLLAMA_API_KEY", "MINDSTONE_OLLAMA_CLOUD_API_KEY"]) {
    await probe({ providerId: "ollama-cloud", baseUrl: `${stub}/probe-cloud-${name}/v1`, key: { env: name }, timeoutMs: 5000 });
    const sent = requests(`probe-cloud-${name}`).map((request) => request.headers.authorization);
    if (sent.length !== 1 || sent[0] !== `Bearer ${process.env[name]}`) fail(`ollama-cloud ${name}: the listing sent ${JSON.stringify(sent)}`);
  }
  // OLLAMA_API_KEY is Ollama Cloud's, not the local Ollama's.
  await probe({ providerId: "ollama", baseUrl: `${stub}/probe-ollama-api/v1`, key: { env: "OLLAMA_API_KEY" }, timeoutMs: 5000 });
  if (requests("probe-ollama-api").some((request) => request.headers.authorization !== undefined)) fail("ollama OLLAMA_API_KEY: the listing sent Authorization");
}
if (problems.length) process.exit(1);
console.log("ok: the listing sends a key only from an allowed source, and exactly that key");
TS

# 4. The allowed registrations work end to end: the listing, the Test and a chat turn each send exactly the
#    stored secret (lmstudio) or the provider's own variable (local-openai).
ALLOWED_JSON='{"lmstudio":{"path":"good-secret","value":"SMOKE_SECRET_VALUE"},"local-openai":{"path":"good-env","value":"MINDSTONE_LOCAL_LOCAL_OPENAI_API_KEY"},"ollama-cloud":{"path":"cloud","value":"MINDSTONE_OLLAMA_CLOUD_API_KEY","retry":true}}'
check_allowed() {
  PHASE_JSON="$1" node --input-type=module <<'JS' || fail "an allowed source (see above)"
import fs from "node:fs";
const { GATEWAY_PORT, SMOKE_GW_TOKEN, SMOKE_ADMIN_TOKEN, STUB_LOG } = process.env;
const base = `http://127.0.0.1:${GATEWAY_PORT}`;
const service = { authorization: `Bearer ${SMOKE_GW_TOKEN}` };
const admin = { ...service, "x-mindstone-admin-token": SMOKE_ADMIN_TOKEN, "x-mindstone-user-role": "admin", "x-mindstone-user-id": "smoke-admin", "content-type": "application/json" };
const problems = [];
const fail = (message) => { problems.push(message); console.error(`FAIL ${message}`); };
for (const [id, entry] of Object.entries(JSON.parse(process.env.PHASE_JSON))) {
  const expected = `Bearer ${process.env[entry.value]}`;
  const test = await (await fetch(`${base}/admin/providers/${id}/test`, { method: "POST", headers: admin, body: JSON.stringify({ model: "m1" }), signal: AbortSignal.timeout(60000) })).json();
  if (test.ok !== true) fail(`allowed ${id} (${entry.value}): Test failed: ${JSON.stringify(test).slice(0, 300)}`);
  const turn = await (await fetch(`${base}/v1/chat/completions`, { method: "POST", headers: { ...service, "content-type": "application/json", "x-mindstone-conversation-id": `local-keys-allowed-${id}-${entry.path}` }, body: JSON.stringify({ model: `${id}/m1`, messages: [{ role: "user", content: "hello" }] }), signal: AbortSignal.timeout(90000) })).text();
  if (!turn.includes("stub reply")) fail(`allowed ${id} (${entry.value}): the chat turn was not answered: ${turn.slice(0, 300)}`);
  const sent = fs.readFileSync(STUB_LOG, "utf8").split("\n").filter(Boolean).map((text) => JSON.parse(text)).filter((request) => request.path.startsWith(`/${entry.path}/`));
  const kinds = new Set(sent.map((request) => `${request.method} ${request.path.endsWith("/models") ? "models" : request.path.endsWith("/chat/completions") ? "chat" : request.path}`));
  for (const kind of (entry.listing === false ? [] : ["GET models"]).concat(["POST chat"])) if (!kinds.has(kind)) fail(`allowed ${id}: the stub got no ${kind} request`);
  // Ollama Cloud's keyed model lookup (after a 401) carries exactly the key.
  if (entry.retry && !sent.some((request) => request.path.endsWith("/api/show") && request.headers.authorization === expected)) fail(`allowed ${id} (${entry.value}): the keyed model lookup didn't carry the key`);
  // Every model request carries exactly the key; anything else (a local Ollama's /api/show) carries none or the same.
  const wrong = sent.filter((request) => request.headers.authorization !== expected && (/\/(models|chat\/completions)$/.test(request.path) || request.headers.authorization !== undefined));
  if (wrong.length) fail(`allowed ${id} (${entry.value}): ${wrong.length} request(s) didn't carry exactly the key: ${JSON.stringify(wrong.map((request) => [request.path, request.headers.authorization]))}`);
}
if (problems.length) process.exit(1);
console.log("ok: a stored secret and the provider's own variables are sent exactly, at the listing, the Test and a chat turn");
JS
}
check_allowed "${ALLOWED_JSON}"

# 5. Hand-edited models.json and auth.json entries, three local providers per phase (one gateway start each).
#    Every refused source is refused at the Test, a chat turn, the doctor and availability.
CMD_SOURCE="!printf lpk-sentinel-command-7731; touch ${CMD_MARKER}"
PHASE_A='{"local-openai":{"case":"ANTHROPIC_API_KEY","path":"a-local-openai","apiKey":"$ANTHROPIC_API_KEY"},"lmstudio":{"case":"OPENAI_API_KEY","path":"a-lmstudio","apiKey":"$OPENAI_API_KEY"},"ollama":{"case":"EMBEDDER_API_KEY","path":"a-ollama","apiKey":"$EMBEDDER_API_KEY"},"ollama-cloud":{"case":"OPENAI_API_KEY","path":"a-ollama-cloud","apiKey":"$OPENAI_API_KEY"}}'
PHASE_B="$(CMD_SOURCE="${CMD_SOURCE}" node -e 'process.stdout.write(JSON.stringify({ "local-openai": { case: "FOO_API_KEY", path: "b-local-openai", apiKey: "$FOO_API_KEY" }, lmstudio: { case: "${ANTHROPIC_API_KEY}", path: "b-lmstudio", apiKey: "${ANTHROPIC_API_KEY}" }, ollama: { case: "!command", path: "b-ollama", apiKey: process.env.CMD_SOURCE }, "ollama-cloud": { case: "ANTHROPIC_API_KEY", path: "b-ollama-cloud", apiKey: "$ANTHROPIC_API_KEY" } }))')"
PHASE_C='{"local-openai":{"case":"another provider'"'"'s MINDSTONE_LOCAL_ variable","path":"c-local-openai","apiKey":"$MINDSTONE_LOCAL_LMSTUDIO_API_KEY"},"lmstudio":{"case":"a header reading OPENAI_API_KEY","path":"c-lmstudio","apiKey":"lm-studio","headers":{"Authorization":"Bearer $OPENAI_API_KEY"}},"ollama":{"case":"a stored key in auth.json reading ANTHROPIC_API_KEY","path":"c-ollama","auth":"$ANTHROPIC_API_KEY"},"ollama-cloud":{"case":"a mixed template","path":"c-ollama-cloud","apiKey":"$OLLAMA_API_KEY$OPENAI_API_KEY"}}'
PHASE_E='{"ollama-cloud":{"case":"a stored key in auth.json reading MINDSTONE_LOCAL_OLLAMA_API_KEY","path":"e-ollama-cloud","auth":"$MINDSTONE_LOCAL_OLLAMA_API_KEY"}}'
for phase in "${PHASE_A}" "${PHASE_B}" "${PHASE_C}" "${PHASE_E}"; do
  write_phase "${phase}"
  start_gateway
  check_refused_phase "${phase}"
done

# 6. Hand-edited entries with allowed sources: the provider's own variable in models.json and in a stored key
#    (auth.json), and a stored key (a literal) in models.json.
PHASE_D='{"local-openai":{"path":"d-local-openai","apiKey":"$MINDSTONE_LOCAL_LOCAL_OPENAI_API_KEY"},"ollama":{"path":"d-ollama","auth":"$MINDSTONE_LOCAL_OLLAMA_API_KEY"},"lmstudio":{"path":"d-lmstudio","apiKey":"lpk-good-stored-secret-7731"},"ollama-cloud":{"path":"d-ollama-cloud","apiKey":"$OLLAMA_API_KEY"}}'
write_phase "${PHASE_D}"
start_gateway
check_allowed '{"local-openai":{"path":"d-local-openai","value":"MINDSTONE_LOCAL_LOCAL_OPENAI_API_KEY","listing":false},"ollama":{"path":"d-ollama","value":"MINDSTONE_LOCAL_OLLAMA_API_KEY","listing":false},"lmstudio":{"path":"d-lmstudio","value":"SMOKE_SECRET_VALUE","listing":false},"ollama-cloud":{"path":"d-ollama-cloud","value":"OLLAMA_API_KEY","listing":false}}'
doctor="$(curl -s "${ADMIN_AUTH[@]}" "${BASE}/admin/doctor")"
[[ "${doctor}" != *"provider.pinnedKeySource"* ]] || fail "doctor: an allowed source is reported: $(grep -o 'provider.pinnedKeySource[^"]*' <<<"${doctor}" | head -3)"
stop_gateway

# 7. The request path itself (Pi's resolver with the gateway's policy), in a process of its own: a local
#    provider's value from a refused source resolves to nothing and is not configured, whatever the gateway's
#    own checks before a call do.
write_phase "${PHASE_A}"
NODE_OPTIONS="--import=${NET_GUARD}" MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" npx tsx <<'TS' || fail "sink (see above)"
import path from "node:path";
const root = process.env.MINDSTONE_AGENT_ROOT!;
const problems: string[] = [];
const fail = (message: string) => { problems.push(message); console.error(`FAIL sink: ${message}`); };
const { installProviderKeySourcePolicy } = await import("./packages/mindstone-gateway/src/provider-key-sources.ts");
await installProviderKeySourcePolicy(root);
const resolver = await import(path.join(root, "vendor/pi/packages/coding-agent/dist/core/resolve-config-value.js"));
const cases: Array<[string, string]> = [["local-openai", "$ANTHROPIC_API_KEY"], ["local-openai", "${OPENAI_API_KEY}"], ["lmstudio", "$EMBEDDER_API_KEY"], ["ollama", "$FOO_API_KEY"], ["local-openai", "$MINDSTONE_LOCAL_LMSTUDIO_API_KEY"], ["ollama", "!printf lpk-sentinel-command-7731"], ["ollama", "$OLLAMA_API_KEY"], ["ollama-cloud", "$OPENAI_API_KEY"], ["ollama-cloud", "${ANTHROPIC_API_KEY}"], ["ollama-cloud", "$EMBEDDER_API_KEY"], ["ollama-cloud", "$MINDSTONE_LOCAL_OLLAMA_API_KEY"], ["ollama-cloud", "!printf lpk-sentinel-command-7731"], ["ollama-cloud", "$ollama_api_key"], ["ollama-cloud", "$OLLAMA_API_KEY$OPENAI_API_KEY"], ["local-openai", "$MINDSTONE_LOCAL_LOCAL_OPENAI_API_KEY$ANTHROPIC_API_KEY"]];
const rule = (providerId: string) => (providerId === "ollama-cloud" ? "OLLAMA_API_KEY or MINDSTONE_OLLAMA_CLOUD_API_KEY" : `MINDSTONE_LOCAL_${providerId.replace(/[^A-Za-z0-9]/g, "_").toUpperCase()}_API_KEY`);
for (const [providerId, value] of cases) {
  const resolved = resolver.resolveConfigValue(value, undefined, { providerId });
  if (resolved !== undefined) fail(`${providerId} ${value}: the resolver resolved it`);
  let thrown = "";
  try { resolver.resolveConfigValueOrThrow(value, `API key for provider "${providerId}"`, undefined, { providerId }); } catch (error) { thrown = (error as Error).message; }
  if (!thrown.includes(rule(providerId))) fail(`${providerId} ${value}: the resolver's refusal doesn't give the rule: ${thrown || "(no error)"}`);
  if (thrown.includes("lpk-sentinel")) fail(`${providerId} ${value}: the refusal quotes the value`);
}
// A value no provider is named for is refused (a caller that doesn't name the provider can't get past the rule).
if (resolver.isConfigValueAllowed("$ANTHROPIC_API_KEY") !== false) fail("a value no provider is named for is allowed");
for (const [providerId, value, expected] of [["local-openai", "$MINDSTONE_LOCAL_LOCAL_OPENAI_API_KEY", process.env.MINDSTONE_LOCAL_LOCAL_OPENAI_API_KEY], ["ollama", "lit$$eral", "lit$eral"], ["ollama-cloud", "$OLLAMA_API_KEY", process.env.OLLAMA_API_KEY], ["ollama-cloud", "$MINDSTONE_OLLAMA_CLOUD_API_KEY", process.env.MINDSTONE_OLLAMA_CLOUD_API_KEY]] as const) {
  if (resolver.resolveConfigValue(value, undefined, { providerId }) !== expected) fail(`${providerId} ${value}: an allowed value didn't resolve`);
}
// The runtime's own key lookup for a refused provider (Pi's ModelRegistry, as the gateway builds it), with no
// MindStone check before it: no key, and the stub is never asked.
const [{ ModelRuntime }, { ModelRegistry }] = await Promise.all([
  import(path.join(root, "vendor/pi/packages/coding-agent/dist/core/model-runtime.js")),
  import(path.join(root, "vendor/pi/packages/coding-agent/dist/core/model-registry.js")),
]);
const agentDir = process.env.PI_CODING_AGENT_DIR!;
const runtime = await ModelRuntime.create({ authPath: path.join(agentDir, "auth.json"), modelsPath: path.join(agentDir, "models.json"), allowModelNetwork: false });
const registry = new ModelRegistry(runtime);
for (const providerId of ["local-openai", "lmstudio", "ollama", "ollama-cloud"]) {
  const model = registry.find(providerId, "m1");
  if (!model) { fail(`${providerId}: the runtime has no model m1`); continue; }
  if (registry.getAvailable().some((entry: { provider: string }) => entry.provider === providerId)) fail(`${providerId}: the runtime offers it as available`);
  const auth = await registry.getApiKeyAndHeaders(model);
  if (auth.ok && (auth.apiKey || JSON.stringify(auth.headers ?? {}).includes("lpk-sentinel"))) fail(`${providerId}: the runtime resolved a key`);
}
if (problems.length) process.exit(1);
console.log("ok: the resolver refuses each refused source for a local provider and Ollama Cloud, names the rule, and resolves the allowed ones");
TS

# 8. The CLI setup (the onboarding wizard's model lane, scripted). A key typed for a local server is stored as
#    typed: "$OPENAI_API_KEY" is text, kept as "$$OPENAI_API_KEY" so Pi reads it literally. Ollama Cloud's
#    variable prompt takes only OLLAMA_API_KEY or MINDSTONE_OLLAMA_CLOUD_API_KEY.
mkdir -p "${TEMP_RUNTIME}/wizard-local" "${TEMP_RUNTIME}/wizard-cloud" "${TEMP_RUNTIME}/wizard-cloudkey"
for lane in local cloud cloudkey; do
  WIZARD_LANE="${lane}" MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" MINDSTONE_AGENT_CONFIG="${TEMP_RUNTIME}/wizard-${lane}/config.json" PI_CODING_AGENT_DIR="${TEMP_RUNTIME}/wizard-${lane}/pi-agent" \
    NODE_OPTIONS="--import=${NET_GUARD}" npx tsx <<'TS' || fail "wizard (see above)"
import path from "node:path";
import { runMindStoneOnboardingWizard, readIsolatedModelsConfig, type MindStonePrompter, type MindStoneSelectOption } from "./packages/mindstone-core/src/index.ts";
const lane = process.env.WIZARD_LANE!;
const stubUrl = `http://127.0.0.1:${process.env.STUB_PORT}/wizard-${lane}/v1`;
const agentDir = process.env.PI_CODING_AGENT_DIR!;
const problems: string[] = [];
const fail = (message: string) => { problems.push(message); console.error(`FAIL wizard: ${message}`); };
const texts = lane === "local"
  ? ["Checking how a typed local key is stored.", stubUrl, "$OPENAI_API_KEY", "check the local lane", "No credentials outside the isolated runtime."]
  : lane === "cloudkey"
    ? ["Checking how a pasted Ollama Cloud key is stored.", "sk-lpk$TEST!x", stubUrl, "check the cloud key lane", "No credentials outside the isolated runtime."]
    : ["Checking the Ollama Cloud variable prompt.", "MINDSTONE_OLLAMA_CLOUD_API_KEY", stubUrl, "check the cloud lane", "No credentials outside the isolated runtime."];
const selects = ["software_engineering_partner", "balanced", "direct", "act_directly", "standard", "propose_checkpoint_memories", "none", "defer", "quickstart", ...(lane === "local" ? ["local", "openai-compatible"] : ["ollama_cloud", lane === "cloudkey" ? "api_key" : "env"]), "model:m1"];
const confirms = [true, true, true];
const validated: Record<string, string | undefined> = {};
const prompter: MindStonePrompter = {
  intro: async () => undefined,
  outro: async () => undefined,
  note: async () => undefined,
  confirm: async () => { const next = confirms.shift(); if (next === undefined) throw new Error("Unexpected confirm prompt"); return next; },
  select: async <T extends string>({ message, options }: { message: string; options: Array<MindStoneSelectOption<T>>; initialValue?: T }): Promise<T> => {
    const next = selects.shift();
    const found = options.find((option) => option.value === next);
    if (!found) throw new Error(`Selection not available for ${message}: ${next}`);
    return found.value;
  },
  text: async ({ message, validate }) => {
    const next = texts.shift();
    if (next === undefined) throw new Error(`Unexpected text prompt: ${message}`);
    if (message === "API key environment variable") for (const name of ["OPENAI_API_KEY", "MINDSTONE_LOCAL_OLLAMA_API_KEY", "OLLAMA_API_KEY", "MINDSTONE_OLLAMA_CLOUD_API_KEY"]) validated[name] = validate?.(name);
    return next;
  },
};
const result = await runMindStoneOnboardingWizard(prompter, { configPath: process.env.MINDSTONE_AGENT_CONFIG!, showHeader: false, availableProviders: [], availableModels: [], setupProviderAuth: async () => { throw new Error("no provider sign-in in this lane"); } });
if (!result.wrote) fail(`${lane}: the wizard wrote no config`);
const providers = readIsolatedModelsConfig(agentDir).config.providers;
if (lane === "local") {
  const stored = providers["local-openai"]?.apiKey;
  if (stored !== "$$OPENAI_API_KEY") fail(`a typed key is stored as ${JSON.stringify(stored)}, not as typed ("$$OPENAI_API_KEY")`);
  const resolver = await import(path.join(process.env.MINDSTONE_AGENT_ROOT!, "vendor/pi/packages/coding-agent/dist/core/resolve-config-value.js"));
  if (stored !== undefined && resolver.resolveConfigValue(stored, undefined, { providerId: "local-openai" }) !== "$OPENAI_API_KEY") fail("a typed key doesn't resolve to the text typed");
} else if (lane === "cloudkey") {
  const stored = providers["ollama-cloud"]?.apiKey;
  if (stored !== "sk-lpk$$TEST!x") fail(`a pasted Ollama Cloud key is stored as ${JSON.stringify(stored)}, not escaped ("sk-lpk$$TEST!x")`);
  const resolver = await import(path.join(process.env.MINDSTONE_AGENT_ROOT!, "vendor/pi/packages/coding-agent/dist/core/resolve-config-value.js"));
  if (stored !== undefined && resolver.resolveConfigValue(stored, undefined, { providerId: "ollama-cloud" }) !== "sk-lpk$TEST!x") fail("a pasted Ollama Cloud key doesn't resolve to the text pasted");
} else {
  for (const name of ["OPENAI_API_KEY", "MINDSTONE_LOCAL_OLLAMA_API_KEY"]) if (!validated[name]?.includes("OLLAMA_API_KEY or MINDSTONE_OLLAMA_CLOUD_API_KEY")) fail(`the Ollama Cloud variable prompt takes ${name}`);
  for (const name of ["OLLAMA_API_KEY", "MINDSTONE_OLLAMA_CLOUD_API_KEY"]) if (validated[name] !== undefined) fail(`the Ollama Cloud variable prompt refuses ${name}`);
  if (providers["ollama-cloud"]?.apiKey !== "$MINDSTONE_OLLAMA_CLOUD_API_KEY") fail(`Ollama Cloud's key is stored as ${JSON.stringify(providers["ollama-cloud"]?.apiKey)}`);
}
if (problems.length) process.exit(1);
console.log(`ok: wizard ${lane} lane`);
TS
done
# (No grep -q at the end of a pipe: under pipefail its early exit fails the pipe and hides the match.)
wizard_refused_sent="$(grep '"path":"/wizard-' "${STUB_LOG}" | grep "lpk-sentinel" || true)"
[[ -z "${wizard_refused_sent}" ]] || fail "wizard: the setup sent a refused value"

# 9. Nothing anywhere: no request to the stub carried a sentinel, no command ran, nothing left loopback.
# (envcheck, check_gateway_env's plain provider, gets every value by design.)
refused_sent="$(grep -v '"path":"/envcheck/' "${STUB_LOG}" | grep "lpk-sentinel" || true)"
[[ -z "${refused_sent}" ]] || fail "a refused value reached the stub: $(grep -o '"path":"[^"]*"' <<<"${refused_sent}" | sort -u | head -5 | tr '\n' ' ')"
[[ ! -e "${CMD_MARKER}" ]] || fail "a !command key ran"
if [[ -s "${GUARD_LOG}" ]]; then echo "network guard refused (not loopback): $(sort -u "${GUARD_LOG}" | tr '\n' ' ')"; fi
! grep -q "lpk-sentinel" "${TEMP_RUNTIME}/gateway.log" || fail "the gateway log holds a refused value"

[[ "${failures}" == "0" ]] || { echo "FAIL: ${failures} failing step(s)" >&2; exit 1; }
echo "== Local provider keys smoke test passed =="
