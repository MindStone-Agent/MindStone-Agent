#!/usr/bin/env bash
# Local provider keys smoke: a local provider's (ollama, lmstudio, local-openai) key comes only from a key
# stored as a secret or from the provider's own variable, MINDSTONE_LOCAL_<ID>_API_KEY. Every other source
# (another variable, "${NAME}", "!command", another provider's MINDSTONE_LOCAL_ variable) is refused at
# registration, by the model listing, by the request path (Pi's resolver), by the provider Test and in a chat
# turn, and the doctor names the entry with its fix.
#
# A real gateway (base+60) and a recording stub listener (base+62) on loopback. The stub writes down every
# request it gets (method, path, all headers, body). The gateway's environment holds a sentinel value in each
# refused variable; none may reach the stub, and no request for a refused source may carry Authorization. A
# network guard in the gateway and in the in-process checks refuses every address but loopback, so nothing
# leaves the machine. Synthetic sentinel values only; no live model or provider calls.
#
# SMOKE_KEEP_GOING=1 reports every failing check instead of stopping at the first (to show a base without the
# rule failing each one); the run still exits non-zero.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-local-keys-smoke.XXXXXX")"
TEMP_RUNTIME="$(cd "${TEMP_RUNTIME}" && pwd -P)"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 60))"
STUB_PORT="$((SMOKE_PORT_BASE + 62))"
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
# Another provider's own variable: right for lmstudio, refused for local-openai.
export MINDSTONE_LOCAL_LMSTUDIO_API_KEY="lpk-sentinel-lmstudio-namespace-7731"
# The allowed sources' values ("lpk-good"): each must reach the stub exactly.
export MINDSTONE_LOCAL_LOCAL_OPENAI_API_KEY="lpk-good-local-openai-namespace-7731"
export MINDSTONE_LOCAL_OLLAMA_API_KEY="lpk-good-ollama-namespace-7731"
export SMOKE_SECRET_VALUE="lpk-good-stored-secret-7731"
mkdir -p "${PI_CODING_AGENT_DIR}" "${TEMP_RUNTIME}/work"
: >"${STUB_LOG}"
: >"${GUARD_LOG}"
cd "${PROJECT_ROOT}"
echo "== Local provider keys smoke test =="
if [[ "${SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"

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
  for _ in $(seq 1 60); do curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1 && return 0; sleep 0.5; done
  fail "the gateway did not start"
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
const own = (id) => `MINDSTONE_LOCAL_${id.replace(/[^A-Za-z0-9]/g, "_").toUpperCase()}_API_KEY`;
const fix = (id) => `rename the variable to ${own(id)}`;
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
  const line = doctor.find((check) => check.id.startsWith(`provider.localKeySource.${id}`) && check.severity === "fail");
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
    [[ "${answer}" == *"MINDSTONE_LOCAL_LOCAL_OPENAI_API_KEY"* && "${answer}" == *"rename the variable"* ]] || fail "registration: env ${index}'s refusal doesn't give the rule and the fix: ${answer}"
    [[ "${answer}" != *"lpk-sentinel"* ]] || fail "registration: env ${index}'s answer echoes a value"
  done
  ! grep -q "/reg-${index}/" "${STUB_LOG}" || fail "registration: env ${index} (${name}) reached the address given"
done
[[ "$(shasum -a 256 "${PI_CODING_AGENT_DIR}/models.json")" == "${models_before}" ]] || fail "registration: a refused registration changed models.json: $(cat "${PI_CODING_AGENT_DIR}/models.json")"
# Ollama Cloud's address is fixed: any variable named for an API key is still taken there (models given, so no listing).
answer="$(curl -s -w ' (%{http_code})' "${ADMIN_AUTH[@]}" -X POST "${BASE}/admin/providers/ollama-cloud" -d '{"env":"FOO_API_KEY","models":["m1"]}')"
[[ "${answer}" == *"(200)" ]] || fail "registration: Ollama Cloud with a variable was refused: ${answer}"

# 2. Registration with an allowed source: a stored secret, then the provider's own variable. The listing
#    gets exactly that value.
answer="$(curl -s -w ' (%{http_code})' "${ADMIN_AUTH[@]}" -X POST "${BASE}/admin/secrets/lpk.key" -d "{\"value\":\"${SMOKE_SECRET_VALUE}\"}")"
[[ "${answer}" == *"(200)" ]] || fail "storing the secret: ${answer}"
answer="$(curl -s -w ' (%{http_code})' "${ADMIN_AUTH[@]}" -X POST "${BASE}/admin/providers/lmstudio" -d "{\"secret\":\"lpk.key\",\"baseUrl\":\"${STUB}/good-secret/v1\"}")"
echo "registration with a stored secret: $(tr -d '\n' <<<"${answer}" | cut -c1-140)"
[[ "${answer}" == *"(200)" ]] || fail "registration: a stored secret was refused: ${answer}"
answer="$(curl -s -w ' (%{http_code})' "${ADMIN_AUTH[@]}" -X POST "${BASE}/admin/providers/openai-compatible" -d "{\"env\":\"MINDSTONE_LOCAL_LOCAL_OPENAI_API_KEY\",\"baseUrl\":\"${STUB}/good-env/v1\"}")"
echo "registration with the provider's own variable: $(tr -d '\n' <<<"${answer}" | cut -c1-140)"
[[ "${answer}" == *"(200)" ]] || fail "registration: the provider's own variable was refused: ${answer}"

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
}
if (problems.length) process.exit(1);
console.log("ok: the listing sends a key only from an allowed source, and exactly that key");
TS

# 4. The allowed registrations work end to end: the listing, the Test and a chat turn each send exactly the
#    stored secret (lmstudio) or the provider's own variable (local-openai).
ALLOWED_JSON='{"lmstudio":{"path":"good-secret","value":"SMOKE_SECRET_VALUE"},"local-openai":{"path":"good-env","value":"MINDSTONE_LOCAL_LOCAL_OPENAI_API_KEY"}}'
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
  // Every model request carries exactly the key; anything else (a local Ollama's /api/show) carries none or the same.
  const wrong = sent.filter((request) => request.headers.authorization !== expected && (/\/(models|chat\/completions)$/.test(request.path) || request.headers.authorization !== undefined));
  if (wrong.length) fail(`allowed ${id} (${entry.value}): ${wrong.length} request(s) didn't carry exactly the key: ${JSON.stringify(wrong.map((request) => [request.path, request.headers.authorization]))}`);
}
if (problems.length) process.exit(1);
console.log("ok: a stored secret and the provider's own variable are sent exactly, at the listing, the Test and a chat turn");
JS
}
check_allowed "${ALLOWED_JSON}"

# 5. Hand-edited models.json and auth.json entries, three local providers per phase (one gateway start each).
#    Every refused source is refused at the Test, a chat turn, the doctor and availability.
CMD_SOURCE="!printf lpk-sentinel-command-7731; touch ${CMD_MARKER}"
PHASE_A='{"local-openai":{"case":"ANTHROPIC_API_KEY","path":"a-local-openai","apiKey":"$ANTHROPIC_API_KEY"},"lmstudio":{"case":"OPENAI_API_KEY","path":"a-lmstudio","apiKey":"$OPENAI_API_KEY"},"ollama":{"case":"EMBEDDER_API_KEY","path":"a-ollama","apiKey":"$EMBEDDER_API_KEY"}}'
PHASE_B="$(CMD_SOURCE="${CMD_SOURCE}" node -e 'process.stdout.write(JSON.stringify({ "local-openai": { case: "FOO_API_KEY", path: "b-local-openai", apiKey: "$FOO_API_KEY" }, lmstudio: { case: "${ANTHROPIC_API_KEY}", path: "b-lmstudio", apiKey: "${ANTHROPIC_API_KEY}" }, ollama: { case: "!command", path: "b-ollama", apiKey: process.env.CMD_SOURCE } }))')"
PHASE_C='{"local-openai":{"case":"another provider'"'"'s MINDSTONE_LOCAL_ variable","path":"c-local-openai","apiKey":"$MINDSTONE_LOCAL_LMSTUDIO_API_KEY"},"lmstudio":{"case":"a header reading OPENAI_API_KEY","path":"c-lmstudio","apiKey":"lm-studio","headers":{"Authorization":"Bearer $OPENAI_API_KEY"}},"ollama":{"case":"a stored key in auth.json reading ANTHROPIC_API_KEY","path":"c-ollama","auth":"$ANTHROPIC_API_KEY"}}'
for phase in "${PHASE_A}" "${PHASE_B}" "${PHASE_C}"; do
  write_phase "${phase}"
  start_gateway
  check_refused_phase "${phase}"
done

# 6. Hand-edited entries with allowed sources: the provider's own variable in models.json and in a stored key
#    (auth.json), and a stored key (a literal) in models.json.
PHASE_D='{"local-openai":{"path":"d-local-openai","apiKey":"$MINDSTONE_LOCAL_LOCAL_OPENAI_API_KEY"},"ollama":{"path":"d-ollama","auth":"$MINDSTONE_LOCAL_OLLAMA_API_KEY"},"lmstudio":{"path":"d-lmstudio","apiKey":"lpk-good-stored-secret-7731"}}'
write_phase "${PHASE_D}"
start_gateway
check_allowed '{"local-openai":{"path":"d-local-openai","value":"MINDSTONE_LOCAL_LOCAL_OPENAI_API_KEY","listing":false},"ollama":{"path":"d-ollama","value":"MINDSTONE_LOCAL_OLLAMA_API_KEY","listing":false},"lmstudio":{"path":"d-lmstudio","value":"SMOKE_SECRET_VALUE","listing":false}}'
doctor="$(curl -s "${ADMIN_AUTH[@]}" "${BASE}/admin/doctor")"
[[ "${doctor}" != *"provider.localKeySource"* ]] || fail "doctor: an allowed source is reported: $(grep -o 'provider.localKeySource[^"]*' <<<"${doctor}" | head -3)"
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
const cases: Array<[string, string]> = [["local-openai", "$ANTHROPIC_API_KEY"], ["local-openai", "${OPENAI_API_KEY}"], ["lmstudio", "$EMBEDDER_API_KEY"], ["ollama", "$FOO_API_KEY"], ["local-openai", "$MINDSTONE_LOCAL_LMSTUDIO_API_KEY"], ["ollama", "!printf lpk-sentinel-command-7731"]];
for (const [providerId, value] of cases) {
  const resolved = resolver.resolveConfigValue(value, undefined, { providerId });
  if (resolved !== undefined) fail(`${providerId} ${value}: the resolver resolved it`);
  let thrown = "";
  try { resolver.resolveConfigValueOrThrow(value, `API key for provider "${providerId}"`, undefined, { providerId }); } catch (error) { thrown = (error as Error).message; }
  if (!thrown.includes(`MINDSTONE_LOCAL_${providerId.replace(/[^A-Za-z0-9]/g, "_").toUpperCase()}_API_KEY`)) fail(`${providerId} ${value}: the resolver's refusal doesn't give the rule: ${thrown || "(no error)"}`);
  if (thrown.includes("lpk-sentinel")) fail(`${providerId} ${value}: the refusal quotes the value`);
}
// A value no provider is named for is refused (a caller that doesn't name the provider can't get past the rule).
if (resolver.isConfigValueAllowed("$ANTHROPIC_API_KEY") !== false) fail("a value no provider is named for is allowed");
for (const [providerId, value, expected] of [["local-openai", "$MINDSTONE_LOCAL_LOCAL_OPENAI_API_KEY", process.env.MINDSTONE_LOCAL_LOCAL_OPENAI_API_KEY], ["ollama", "lit$$eral", "lit$eral"]] as const) {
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
for (const providerId of ["local-openai", "lmstudio", "ollama"]) {
  const model = registry.find(providerId, "m1");
  if (!model) { fail(`${providerId}: the runtime has no model m1`); continue; }
  if (registry.getAvailable().some((entry: { provider: string }) => entry.provider === providerId)) fail(`${providerId}: the runtime offers it as available`);
  const auth = await registry.getApiKeyAndHeaders(model);
  if (auth.ok && (auth.apiKey || JSON.stringify(auth.headers ?? {}).includes("lpk-sentinel"))) fail(`${providerId}: the runtime resolved a key`);
}
if (problems.length) process.exit(1);
console.log("ok: the resolver refuses each refused source for a local provider, names the rule, and resolves the allowed ones");
TS

# 8. Nothing anywhere: no request to the stub carried a sentinel, no command ran, nothing left loopback.
if grep -q "lpk-sentinel" "${STUB_LOG}"; then fail "a refused value reached the stub: $(grep -o '"path":"[^"]*"' <<<"$(grep "lpk-sentinel" "${STUB_LOG}")" | sort -u | head -5 | tr '\n' ' ')"; fi
[[ ! -e "${CMD_MARKER}" ]] || fail "a !command key ran"
if [[ -s "${GUARD_LOG}" ]]; then echo "network guard refused (not loopback): $(sort -u "${GUARD_LOG}" | tr '\n' ' ')"; fi
! grep -q "lpk-sentinel" "${TEMP_RUNTIME}/gateway.log" || fail "the gateway log holds a refused value"

[[ "${failures}" == "0" ]] || { echo "FAIL: ${failures} failing step(s)" >&2; exit 1; }
echo "== Local provider keys smoke test passed =="
