#!/usr/bin/env bash
# Stored secret ownership smoke: a stored secret is used only by what stored it. A secret's owner is the one
# recorded when it was stored, else the one its name gives (provider-<id>.key, <id>.key, enterprise-<kind>.<field>,
# mcp-<server>.token, web-search-brave, the connector token names), else none, and then nothing uses it.
#
# Every reader that sends a stored secret is checked, against a recording stub on loopback: local providers,
# Ollama Cloud and enterprise endpoints at registration, at the model listing (core's probe, in a process of its
# own), at the provider Test, in a chat turn and in the request path (Pi's resolver with the gateway's policy, in a
# process of its own); a hosted provider's key (POST /admin/auth/<id>); an MCP server (save, discover); the web
# search key (its setting). Entries written before the rule (models.json, auth.json) are reported by the doctor,
# by provider, field and secret name, and never sent; the doctor says so when it can't check. For every refused
# case the stub sees no Authorization header and no stored value. The own-secret path still sends exactly the
# value. No stored value appears in any answer, the gateway log, the audit log or the doctor's answer.
#
# A network guard refuses every address but loopback (Ollama Cloud's fixed address is answered by the stub, under
# /cloud). Synthetic values only; no live model or provider calls. SMOKE_KEEP_GOING=1 reports every failing check
# instead of stopping at the first (to show a base without the rule failing each one); the run still exits non-zero.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The processes listening on a port, through lsof or ss; on a host with neither the smoke stops here, saying so (#705).
source "${SCRIPT_DIR}/lib/port-listeners.sh"
port_listeners_require
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-secret-owner-smoke.XXXXXX")"
TEMP_RUNTIME="$(cd "${TEMP_RUNTIME}" && pwd -P)"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 64))"
STUB_PORT="$((SMOKE_PORT_BASE + 66))"
stop_gateway() {
  if [[ -n "${gateway_pid:-}" ]]; then kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; unset gateway_pid; fi
  stop_port_listeners "${GATEWAY_PORT}"
}
cleanup() {
  stop_gateway
  if [[ -n "${stub_pid:-}" ]]; then kill "${stub_pid}" >/dev/null 2>&1 || true; wait "${stub_pid}" >/dev/null 2>&1 || true; fi
  chmod -R u+rwX "${TEMP_RUNTIME}" 2>/dev/null || true
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
unset MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_DATA_DIR="${TEMP_RUNTIME}/mindstone"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export PI_CODING_AGENT_DIR="${TEMP_RUNTIME}/pi-agent"
export STUB_LOG="${TEMP_RUNTIME}/stub.log"
export GUARD_LOG="${TEMP_RUNTIME}/guard.log"
# Every answer the checks get is written here, for the last check (no stored value in any output).
export RESPONSES_LOG="${TEMP_RUNTIME}/responses.log"
export SECRETS_DIR="${TEMP_RUNTIME}/mindstone/secrets"
export STUB_PORT GATEWAY_PORT PROJECT_ROOT
# The doctor resolves the sandbox's name on every run: on loopback it is an address, so the network guard sees no lookup.
export MINDSTONE_SANDBOX_URL="http://127.0.0.1:$((SMOKE_PORT_BASE + 67))"
export LIB="file://${TEMP_RUNTIME}/lib.mjs"
export SMOKE_GW_TOKEN="secret-owner-smoke-service-token-3301"
export SMOKE_ADMIN_TOKEN="secret-owner-smoke-admin-token-3301"
mkdir -p "${PI_CODING_AGENT_DIR}" "${TEMP_RUNTIME}/work"
: >"${STUB_LOG}"
: >"${GUARD_LOG}"
: >"${RESPONSES_LOG}"
cd "${PROJECT_ROOT}"
echo "== Stored secret ownership smoke test =="
if [[ "${SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
# Enterprise endpoints and MCP servers on a private address are the host operator's call: the stub is on loopback.
printf 'export MINDSTONE_ENTERPRISE_PRIVATE_HOSTS=1\n' >"${TEMP_RUNTIME}/env.local"

failures=0
fail() {
  echo "FAIL: $*" >&2
  if [[ "${SMOKE_KEEP_GOING:-}" == "1" ]]; then failures=$((failures + 1)); return 0; fi
  echo "--- gateway log" >&2; tail -n 30 "${TEMP_RUNTIME}/gateway.log" >&2 || true; exit 1
}

cat >"${TEMP_RUNTIME}/net-guard.mjs" <<'MJS'
import { appendFileSync } from "node:fs";
import dns from "node:dns";
const loopback = (host) => host === "localhost" || host === "127.0.0.1" || host === "::1" || host === "[::1]";
const note = (what) => appendFileSync(process.env.GUARD_LOG, `${what}\n`);
const realFetch = globalThis.fetch;
globalThis.fetch = async (input, init) => {
  const url = new URL(typeof input === "string" ? input : input instanceof URL ? input.href : input.url);
  if (url.hostname === "ollama.com" && process.env.STUB_PORT) {
    const routed = `http://127.0.0.1:${process.env.STUB_PORT}/cloud${url.pathname}${url.search}`;
    return realFetch(typeof input === "string" || input instanceof URL ? routed : new Request(routed, input), init);
  }
  // The test-only hook of section 13: Pi sends a request under /rewrite-alt/ to another address than it predicted
  // (the stub under its other name), past every check but the outbound guard's.
  if (url.pathname.startsWith("/rewrite-alt/") && loopback(url.hostname) && process.env.STUB_PORT) {
    const routed = `http://localhost:${process.env.STUB_PORT}${url.pathname}${url.search}`;
    return realFetch(typeof input === "string" || input instanceof URL ? routed : new Request(routed, input), init);
  }
  // A host under sink-test.invalid goes on to Node's fetch: the outbound guard must refuse it before any lookup (a
  // lookup is written down below).
  if (url.hostname.endsWith(".sink-test.invalid")) return realFetch(input, init);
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

# The stored secrets: name -> value. Every value must reach only its owner's address.
export SECRETS_JSON='{
  "provider-openai.key": "sso-value-hosted-openai-1101",
  "mcp-docs.token": "sso-value-mcp-docs-1102",
  "web-search-brave": "sso-value-brave-1103",
  "enterprise-azure.secret": "sso-value-ent-azure-1104",
  "telegram-bot.token": "sso-value-telegram-1105",
  "foo.secret": "sso-value-no-owner-1106",
  "old.secret": "sso-value-legacy-1107",
  "rec.secret": "sso-value-recorded-mcp-1108",
  "local-openai.key": "sso-value-own-local-openai-2201",
  "own.secret": "sso-value-own-lmstudio-2202",
  "ollama.key": "sso-value-own-ollama-legacy-2203",
  "enterprise-openai.secret": "sso-value-own-ent-openai-2204",
  "enterprise-openai.header-x-extra": "sso-value-own-ent-header-2205",
  "provider-anthropic.key": "sso-value-own-anthropic-2206",
  "ollama-cloud.key": "sso-value-own-ollama-cloud-2207",
  "enterprise-bedrock.bearerTokenSecret": "sso-value-own-bedrock-2208",
  "enterprise-vertex.secret": "sso-value-own-vertex-key-2210",
  "enterprise-azure.serviceAccountSecret": "{\"type\":\"service_account\",\"project_id\":\"sso-project\",\"private_key\":\"-----BEGIN PRIVATE KEY-----\\nsso-value-sa-key-2209\\n-----END PRIVATE KEY-----\\n\",\"client_email\":\"sso@sso-project.iam.gserviceaccount.com\"}",
  "unreadable.secret": "sso-value-unreadable-3301",
  "synapse.token": "sso-value-synapse-host-4401",
  "synapse.secret": "sso-value-synapse-own-4402"
}'
# Stored through the API, with the owner given: none for foo.secret; rec.secret to MCP server docs; own.secret to lmstudio.
# old.secret and ollama.key are written straight into the folder with no record, as secrets stored before the rule.
# unreadable.secret is written only in section 7.
# synapse.token (written by the host, no record) and synapse.secret (stored with its owner) are written only in section 12.

# Helpers for every check block: the admin and service calls (each answer written to RESPONSES_LOG), the stub's
# requests by address, the stored values, and core's own texts for the expected fixes.
cat >"${TEMP_RUNTIME}/lib.mjs" <<'MJS'
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";
const { GATEWAY_PORT, SMOKE_GW_TOKEN, SMOKE_ADMIN_TOKEN, STUB_LOG, RESPONSES_LOG, PROJECT_ROOT } = process.env;
export const base = `http://127.0.0.1:${GATEWAY_PORT}`;
export const stub = `http://127.0.0.1:${process.env.STUB_PORT}`;
export const service = { authorization: `Bearer ${SMOKE_GW_TOKEN}` };
export const admin = { ...service, "x-mindstone-admin-token": SMOKE_ADMIN_TOKEN, "x-mindstone-user-role": "admin", "x-mindstone-user-id": "smoke-admin", "content-type": "application/json" };
export const secrets = JSON.parse(process.env.SECRETS_JSON);
export const core = await import(pathToFileURL(path.join(PROJECT_ROOT, "packages/mindstone-core/dist/index.js")).href);
export async function call(method, route, body, headers = admin) {
  const reply = await fetch(`${base}${route}`, { method, headers, ...(body === undefined ? {} : { body: JSON.stringify(body) }), signal: AbortSignal.timeout(90000) }).catch((error) => ({ status: 0, text: async () => String(error) }));
  const text = await reply.text();
  fs.appendFileSync(RESPONSES_LOG, `${method} ${route} ${reply.status}\n${text}\n`);
  let json;
  try { json = JSON.parse(text); } catch { json = undefined; }
  return { status: reply.status, text, json };
}
export async function turn(providerId, conversation) {
  return call("POST", "/v1/chat/completions", { model: `${providerId}/m1`, messages: [{ role: "user", content: "hello" }] }, { ...service, "content-type": "application/json", "x-mindstone-conversation-id": conversation });
}
export const stubLines = () => fs.readFileSync(STUB_LOG, "utf8").split("\n").filter(Boolean).map((text) => JSON.parse(text));
export const at = (prefix, from = 0) => stubLines().slice(from).filter((request) => request.path.startsWith(`/${prefix}/`));
export const holdsValue = (request) => Object.values(secrets).some((value) => JSON.stringify(request).includes(value));
export const unescape = (text) => text.replace(/\\"/g, '"').replace(/\\u0027/g, "'");
export const problems = [];
export function fail(message) { problems.push(message); console.error(`FAIL ${message}`); }
export function done(okText) { if (problems.length) process.exit(1); console.log(`ok: ${okText}`); }
/** The fix a refusal to this user must give: core's own text (secretOwnerFix). */
export const fixFor = (user) => (typeof core.secretOwnerFix === "function" ? core.secretOwnerFix(user) : "(a build without the stored secret ownership rule has no fix text)");
export const RULE = "the stored secret ownership rule";
MJS

# The recording stub: a model list for GET .../models, a streamed "stub reply" for chat, every request written down.
node -e '
const fs = require("fs");
require("http").createServer((req, res) => {
  let raw = "";
  req.on("data", (chunk) => { raw += chunk; });
  req.on("end", () => {
    fs.appendFileSync(process.env.STUB_LOG, JSON.stringify({ method: req.method, path: req.url, headers: req.headers, body: raw }) + "\n");
    // A provider that answers with a long error body, echoing the Authorization it got at its end.
    if (req.url.includes("/echo-") && req.url.endsWith("/chat/completions")) { res.writeHead(401, { "content-type": "text/plain" }); res.end("E".repeat(600) + "sso-echo-sentinel-600" + "F".repeat(1300) + " auth=" + (req.headers.authorization ?? "")); return; }
    if (req.method === "GET" && req.url.endsWith("/models")) { const answer = () => { res.writeHead(200, { "content-type": "application/json" }); res.end(JSON.stringify({ data: [{ id: "m1" }] })); }; if (req.url.includes("/race-")) setTimeout(answer, 500); else if (req.url.includes("/fail-")) setTimeout(() => { res.writeHead(500); res.end("listing failed"); }, 500); else answer(); return; }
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
}).on("connect", (req, socket) => {
  // A proxy tunnel asked of the stub (it is never one): written down, then closed.
  fs.appendFileSync(process.env.STUB_LOG, JSON.stringify({ method: "CONNECT", path: req.url, headers: req.headers, body: "" }) + "\n");
  socket.destroy();
}).listen(Number(process.env.STUB_PORT), "127.0.0.1");' &
stub_pid=$!

start_gateway() {
  stop_gateway
  NODE_OPTIONS="--import=${NET_GUARD}" ./scripts/start-gateway.sh >>"${TEMP_RUNTIME}/gateway.log" 2>&1 &
  gateway_pid=$!
  local up=0
  for _ in $(seq 1 60); do curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1 && { up=1; break; }; sleep 0.5; done
  [[ "${up}" == "1" ]] || { fail "the gateway did not start"; return 0; }
}

# The provider files: p-ok (a plain provider the stub answers, the default model) plus $1, {"<id>": {path, api?,
# apiKey?, headers?, auth?: {key, env?}}}; each provider at its own path on the stub.
write_providers() {
  PROVIDERS_JSON="$1" node --input-type=module <<'JS'
import fs from "node:fs";
const dir = process.env.PI_CODING_AGENT_DIR;
const stub = `http://127.0.0.1:${process.env.STUB_PORT}`;
const providers = { "p-ok": { baseUrl: `${stub}/p-ok/v1`, api: "openai-completions", apiKey: "stub-key", models: [{ id: "m1" }] } };
const auth = {};
const core = await import(`${process.env.PROJECT_ROOT}/packages/mindstone-core/dist/index.js`);
for (const [id, entry] of Object.entries(JSON.parse(process.env.PROVIDERS_JSON))) {
  providers[id] = { baseUrl: `${stub}/${entry.path}/v1`, api: entry.api ?? "openai-completions", models: [{ id: "m1" }], ...(entry.apiKey !== undefined ? { apiKey: entry.apiKey } : {}), ...(entry.headers ? { headers: entry.headers } : {}) };
  if (entry.auth) auth[id] = { type: "api_key", ...entry.auth };
  // A Vertex service account registration as the gateway writes it (#717): the provider entry and auth.json from the
  // registration parser the enterprise route uses (its name, api and "{location}" baseUrl, the placeholder key, the
  // project and location), the key file as its sanitized copy named by GOOGLE_APPLICATION_CREDENTIALS. Nothing is
  // sent to Google: the refusal comes first, and the network guard would write down any try.
  if (entry.serviceAccountFrom) {
    const registration = core.parseEnterpriseRegistration("vertex", { models: ["m1"], serviceAccountSecret: entry.serviceAccountFrom, project: "sso-project", location: "us-central1" });
    if ("error" in registration) throw new Error(`the Vertex fixture doesn't parse: ${registration.error}`);
    providers[id] = { name: registration.name, baseUrl: registration.baseUrl, api: registration.api, apiKey: entry.apiKey, models: registration.models.map((model) => ({ id: model })) };
    const file = core.vertexServiceAccountPath(dir);
    fs.writeFileSync(file, core.sanitizeServiceAccountKey(JSON.parse(process.env.SECRETS_JSON)[entry.serviceAccountFrom]), { mode: 0o600 });
    auth[id] = { type: "api_key", key: registration.key.placeholder, env: { GOOGLE_APPLICATION_CREDENTIALS: file, GOOGLE_CLOUD_PROJECT: registration.env.GOOGLE_CLOUD_PROJECT, GOOGLE_CLOUD_LOCATION: registration.env.GOOGLE_CLOUD_LOCATION } };
  }
}
fs.writeFileSync(`${dir}/models.json`, JSON.stringify({ providers }, null, 2) + "\n", { mode: 0o600 });
fs.writeFileSync(`${dir}/auth.json`, JSON.stringify(auth, null, 2) + "\n", { mode: 0o600 });
JS
}

# Connector settings (set on the gateway host, so written straight into the config): $1 is {"<id>": {settings}},
# with @STUB@ (the stub), @OTHER@ (the stub under its other name) and @WORK@ replaced.
write_connectors() {
  CONNECTORS_JSON="$1" node --input-type=module <<'JS'
import fs from "node:fs";
const file = `${process.env.MINDSTONE_AGENT_DATA_DIR}/config.json`;
const config = JSON.parse(fs.readFileSync(file, "utf8"));
const stub = `http://127.0.0.1:${process.env.STUB_PORT}`;
const other = `http://localhost:${process.env.STUB_PORT}`;
const given = JSON.parse(process.env.CONNECTORS_JSON.replaceAll("@STUB@", stub).replaceAll("@OTHER@", other).replaceAll("@WORK@", `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/work`));
const channels = { ...(config.channels ?? {}) };
for (const [id, section] of Object.entries(given)) channels[id] = { enabled: true, allowedSenders: ["*"], ...section };
config.channels = channels;
fs.writeFileSync(file, JSON.stringify(config, null, 2) + "\n");
JS
}


# 0. The rule in unit form, from the built core and gateway (scripts/smoke-stored-secret-owner-checks.mjs).
checks_out="$(node scripts/smoke-stored-secret-owner-checks.mjs 2>&1)" || true
grep -E "^FAIL\[" <<<"${checks_out}" | sed 's/^/FAIL unit: /' >&2 || true
if grep -qE "^FAIL\[" <<<"${checks_out}" || ! grep -q "^CHECKS_DONE" <<<"${checks_out}"; then fail "unit checks (see above)"; else echo "ok: unit checks ($(grep -o 'count=[0-9]*' <<<"${checks_out}"))"; fi
grep -E "^TWINS " <<<"${checks_out}" || echo "unit: no TWINS line"

# 1. Store the secrets, with the owners above. A name that gives an owner takes no other one; an owner that isn't
#    one of the four forms is refused. Two are written straight into the folder, as before the rule (no record).
write_providers '{}'
start_gateway
node --input-type=module <<'JS' || fail "storing (see above)"
import fs from "node:fs";
const { call, secrets, fail, done } = await import(process.env.LIB);
await call("POST", "/admin/permissions/advanced", { enabled: true, confirm: "enable advanced settings" });
const owners = { "rec.secret": "mcp:docs", "own.secret": "provider:lmstudio" };
const direct = new Set(["old.secret", "ollama.key", "unreadable.secret", "synapse.token", "synapse.secret"]);
for (const [name, value] of Object.entries(secrets)) {
  if (direct.has(name)) continue;
  const answer = await call("POST", `/admin/secrets/${name}`, { value, ...(owners[name] ? { owner: owners[name] } : {}) });
  if (answer.status !== 200) fail(`store ${name}: ${answer.status} ${answer.text.slice(0, 200)}`);
}
fs.mkdirSync(process.env.SECRETS_DIR, { recursive: true, mode: 0o700 });
for (const name of ["old.secret", "ollama.key"]) fs.writeFileSync(`${process.env.SECRETS_DIR}/${name}`, secrets[name], { mode: 0o600 });
// The record says who owns each one stored with an owner, and nobody for foo.secret.
const stored = await call("POST", "/admin/secrets/provider-openai.key", { value: secrets["provider-openai.key"] });
if (stored.json?.owner !== "provider:openai") fail(`store: provider-openai.key isn't recorded as provider openai's: ${stored.text.slice(0, 200)}`);
const disagree = await call("POST", "/admin/secrets/provider-openai.key", { value: secrets["provider-openai.key"], owner: "provider:local-openai" });
if (disagree.status !== 422 || !disagree.text.includes("provider openai")) fail(`store: an owner other than the one provider-openai.key's name gives was not refused with 422: ${disagree.status} ${disagree.text.slice(0, 200)}`);
const bad = await call("POST", "/admin/secrets/x.secret", { value: "sso-value-x-0000", owner: "someone" });
if (bad.status !== 422) fail(`store: an owner that isn't one of the forms was not refused with 422: ${bad.status}`);
if (fs.existsSync(`${process.env.SECRETS_DIR}/x.secret`)) fail("store: a refused owner stored the value anyway");
done("secrets stored, each with its owner; a name's owner can't be changed, a bad owner is refused");
JS

ADMIN_AUTH=(-H "Authorization: Bearer ${SMOKE_GW_TOKEN}" -H "x-mindstone-admin-token: ${SMOKE_ADMIN_TOKEN}" -H "x-mindstone-user-role: admin" -H "x-mindstone-user-id: smoke-admin" -H "content-type: application/json")
BASE="http://127.0.0.1:${GATEWAY_PORT}"

# 2. Registration naming another owner's secret, or one with no owner, is refused with the rule and the fix, before
#    anything is sent or written: local providers and Ollama Cloud (with and without models), an enterprise endpoint
#    (its key and a header), a hosted provider, an MCP server, and the web search key.
node --input-type=module <<'JS' || fail "registration (see above)"
import fs from "node:fs";
const { call, stub, at, fixFor, RULE, fail, done, stubLines, core } = await import(process.env.LIB);
const others = ["provider-openai.key", "mcp-docs.token", "web-search-brave", "enterprise-azure.secret", "telegram-bot.token", "foo.secret", "old.secret", "rec.secret"];
const modelsFile = `${process.env.PI_CODING_AGENT_DIR}/models.json`;
const authFile = `${process.env.PI_CODING_AGENT_DIR}/auth.json`;
const before = [fs.readFileSync(modelsFile, "utf8"), fs.readFileSync(authFile, "utf8")];
const presets = { "openai-compatible": "local-openai", lmstudio: "lmstudio", ollama: "ollama", "ollama-cloud": "ollama-cloud" };
let index = 0;
for (const [preset, providerId] of Object.entries(presets)) {
  for (const secret of others) {
    for (const models of [false, true]) {
      index += 1;
      const body = { secret, ...(preset === "ollama-cloud" ? {} : { baseUrl: `${stub}/reg-${index}/v1` }), ...(models ? { models: ["m1"] } : {}) };
      const answer = await call("POST", `/admin/providers/${preset}`, body);
      const label = `registration: ${providerId} with ${secret}${models ? " (models)" : ""}`;
      if (answer.status !== 422) { fail(`${label} was not refused with 422: ${answer.status} ${answer.text.slice(0, 200)}`); continue; }
      if (!answer.text.includes(RULE) || !answer.text.includes(secret) || !answer.json?.error?.includes(`Fix: ${fixFor({ kind: "provider", id: providerId })}`)) fail(`${label}: the refusal doesn't give the rule and the fix: ${answer.text.slice(0, 300)}`);
      if (at(`reg-${index}`).length) fail(`${label}: the address given was asked`);
    }
  }
}
if (stubLines().some((request) => request.path.startsWith("/cloud/"))) fail("registration: a refused ollama-cloud registration reached Ollama Cloud's address");
// An enterprise endpoint: another owner's key, or another owner's secret header.
const enterprise = [
  ["its key from provider-openai.key", { baseUrl: `${stub}/ent-reg-1/v1`, secret: "provider-openai.key", headers: { "X-Extra": { secret: "enterprise-openai.header-x-extra" } } }, "provider-openai.key"],
  ["a header from mcp-docs.token", { baseUrl: `${stub}/ent-reg-2/v1`, secret: "enterprise-openai.secret", headers: { "X-Extra": { secret: "mcp-docs.token" } } }, "mcp-docs.token"],
  ["its key from enterprise-azure.secret", { baseUrl: `${stub}/ent-reg-3/v1`, secret: "enterprise-azure.secret" }, "enterprise-azure.secret"],
];
for (const [what, body, secret] of enterprise) {
  for (const models of [false, true]) {
    const answer = await call("POST", "/admin/providers/enterprise/enterprise-openai", { ...body, ...(models ? { models: ["m1"] } : {}) });
    const label = `registration: enterprise-openai with ${what}${models ? " (models)" : ""}`;
    if (answer.status !== 422) fail(`${label} was not refused with 422: ${answer.status} ${answer.text.slice(0, 200)}`);
    else if (!answer.text.includes(RULE) || !answer.text.includes(secret) || !answer.json?.error?.includes(`Fix: ${fixFor({ kind: "provider", id: "enterprise-openai" })}`)) fail(`${label}: the refusal doesn't give the rule and the fix: ${answer.text.slice(0, 300)}`);
  }
}
for (const prefix of ["ent-reg-1", "ent-reg-2", "ent-reg-3"]) if (at(prefix).length) fail(`registration: enterprise-openai: ${prefix} was asked`);
const [modelsAfter, authAfter] = [fs.readFileSync(modelsFile, "utf8"), fs.readFileSync(authFile, "utf8")];
if (modelsAfter !== before[0] || authAfter !== before[1]) fail("registration: a refused registration changed models.json or auth.json");
// A hosted provider's key (POST /admin/auth/<id>): its own, and another's.
const hostedOther = await call("POST", "/admin/auth/anthropic", { secret: "provider-openai.key" });
if (hostedOther.status !== 422 || !hostedOther.text.includes(RULE)) fail(`hosted: anthropic with provider-openai.key was not refused with 422 and the rule: ${hostedOther.status} ${hostedOther.text.slice(0, 200)}`);
const hostedOwn = await call("POST", "/admin/auth/anthropic", { secret: "provider-anthropic.key" });
if (hostedOwn.status !== 200) fail(`hosted: anthropic with its own provider-anthropic.key was refused: ${hostedOwn.status} ${hostedOwn.text.slice(0, 200)}`);
// An MCP server: another owner's secret (a provider's, another server's) is refused at save; its own is sent at discover.
for (const [server, secret] of [["other", "provider-openai.key"], ["other", "mcp-docs.token"], ["other", "foo.secret"]]) {
  const answer = await call("POST", `/admin/mcp/servers/${server}`, { url: `${stub}/mcp-${server}/mcp`, secret });
  if (answer.status !== 422 || !answer.text.includes(RULE) || !answer.json?.error?.includes(`Fix: ${fixFor({ kind: "mcp", id: server })}`)) fail(`MCP: server ${server} with ${secret} was not refused with 422, the rule and the fix: ${answer.status} ${answer.text.slice(0, 200)}`);
}
if (at("mcp-other").length) fail("MCP: a refused server's address was asked");
const saved = await call("POST", "/admin/mcp/servers/docs", { url: `${stub}/mcp-docs/mcp`, secret: "mcp-docs.token" });
if (saved.status !== 200) fail(`MCP: server docs with its own mcp-docs.token was refused: ${saved.status} ${saved.text.slice(0, 200)}`);
// rec.secret is recorded as MCP server docs': docs may name it too.
const recorded = await call("POST", "/admin/mcp/servers/docs", { url: `${stub}/mcp-docs/mcp`, secret: "rec.secret" });
if (recorded.status !== 200) fail(`MCP: server docs with rec.secret (recorded as its own) was refused: ${recorded.status} ${recorded.text.slice(0, 200)}`);
await call("POST", "/admin/mcp/servers/docs", { url: `${stub}/mcp-docs/mcp`, secret: "mcp-docs.token" });
const from = stubLines().length;
await call("POST", "/admin/mcp/servers/docs/discover", {});
const sent = at("mcp-docs", from).map((request) => request.headers.authorization);
if (!sent.length || sent.some((value) => value !== `Bearer ${JSON.parse(process.env.SECRETS_JSON)["mcp-docs.token"]}`)) fail(`MCP: discover on server docs didn't send exactly its own token: ${sent.length} request(s)`);
// The web search key: another owner's secret is refused in its setting; its own is taken.
const webOther = await call("PATCH", "/admin/config/tools", { web: { search: { provider: "brave", tokenFile: "secrets/provider-openai.key" } } });
if (webOther.status !== 422 || !webOther.text.includes(RULE)) fail(`web search: the key set to provider-openai.key was not refused with 422 and the rule: ${webOther.status} ${webOther.text.slice(0, 200)}`);
const webOwn = await call("PATCH", "/admin/config/tools", { web: { search: { provider: "brave", tokenFile: "secrets/web-search-brave" } } });
if (webOwn.status !== 200) fail(`web search: its own web-search-brave was refused: ${webOwn.status} ${webOwn.text.slice(0, 200)}`);
// Taken off again, so the doctor's web search probe never asks Brave's address.
await call("PATCH", "/admin/config/tools", { web: { search: null } });
// A name matched exactly, case included: a mixed-case file beside an owner's name is never read under that name.
fs.writeFileSync(`${process.env.SECRETS_DIR}/MCP-Evil.token`, "sso-value-case-variant-0000", { mode: 0o600 });
const variant = await call("POST", "/admin/mcp/servers/evil", { url: `${stub}/mcp-evil/mcp`, secret: "mcp-evil.token" });
if (variant.status !== 400) fail(`case: MCP server evil with mcp-evil.token beside MCP-Evil.token was not refused with 400: ${variant.status} ${variant.text.slice(0, 200)}`);
await call("POST", "/admin/mcp/servers/evil/discover", {});
if (at("mcp-evil").length) fail("case: the server's address was asked with a mixed-case secret");
const caseDoctor = (await call("GET", "/admin/doctor")).json?.report?.checks ?? [];
if (!caseDoctor.some((check) => check.id === "secrets.caseVariant.MCP-Evil.token" && check.severity === "warn")) fail("case: the doctor doesn't name MCP-Evil.token");
fs.rmSync(`${process.env.SECRETS_DIR}/MCP-Evil.token`);
// Storing and removing decide by the exact name too. MCP-Twin.token, a mixed-case file from before the name allow-list,
// is recorded as MCP server twin-other's. Where the filesystem folds names, mcp-twin.token opens that file, so storing or
// removing mcp-twin.token is refused with 409 before anything is written, and the file, the folder and the records stay
// as they were. Where it doesn't, the two are different files. On either disk twin-other never sends the value stored as
// mcp-twin.token. FOLDING_DISK says which ran; the mutation check counts the twin mutants as not run where it is 0.
// The web search setting naming a recorded name no file has is checked on every disk.
{
  const twinPath = `${process.env.SECRETS_DIR}/MCP-Twin.token`;
  const heldValue = "sso-value-twin-held-0001";
  const newValue = "sso-value-twin-new-0002";
  fs.writeFileSync(twinPath, "sso-value-twin-placeholder-0000", { mode: 0o600 });
  const folds = fs.existsSync(`${process.env.SECRETS_DIR}/mcp-twin.token`);
  console.log(`twin: FOLDING_DISK=${folds ? 1 : 0}${folds ? "" : " (the 409 and disk-state checks need a filesystem that folds names: not run)"}`);
  const held = await call("POST", "/admin/secrets/MCP-Twin.token", { value: heldValue, owner: "mcp:twin-other" });
  if (held.status !== 200) fail(`twin: MCP-Twin.token couldn't be stored as twin-other's: ${held.status} ${held.text.slice(0, 200)}`);
  const twinServer = await call("POST", "/admin/mcp/servers/twin-other", { url: `${stub}/mcp-twin-other/mcp`, secret: "MCP-Twin.token" });
  if (twinServer.status !== 200) fail(`twin: MCP server twin-other with MCP-Twin.token was refused: ${twinServer.status} ${twinServer.text.slice(0, 200)}`);
  const auditFile = `${process.env.MINDSTONE_AGENT_DATA_DIR}/admin/audit.jsonl`;
  const lastAudit = () => JSON.parse(fs.readFileSync(auditFile, "utf8").trim().split("\n").pop() ?? "{}");
  const stored = await call("POST", "/admin/secrets/mcp-twin.token", { value: newValue });
  if (folds) {
    if (stored.status !== 409 || stored.json?.ok !== false) fail(`twin: storing mcp-twin.token was not refused with 409: ${stored.status} ${stored.text.slice(0, 200)}`);
    else if (lastAudit().reason !== "name_folded") fail(`twin: the refused store isn't audited as name_folded: ${JSON.stringify(lastAudit()).slice(0, 200)}`);
    if (fs.readFileSync(twinPath, "utf8") !== heldValue) fail("twin: MCP-Twin.token no longer holds the value stored under its own name");
    const listed = fs.readdirSync(process.env.SECRETS_DIR).filter((name) => name.toLowerCase() === "mcp-twin.token");
    if (JSON.stringify(listed) !== JSON.stringify(["MCP-Twin.token"])) fail(`twin: the secrets folder changed: ${JSON.stringify(listed)}`);
    const records = core.readSecretRecords(process.env.MINDSTONE_AGENT_DATA_DIR).records;
    if (records.has("mcp-twin.token")) fail("twin: a record was written for mcp-twin.token, a name no file is stored under");
    if (core.secretOwnerText(records.get("MCP-Twin.token")?.owner ?? { kind: "web-search" }) !== "mcp:twin-other") fail("twin: MCP-Twin.token's record no longer names MCP server twin-other");
    const removed = await call("DELETE", "/admin/secrets/mcp-twin.token");
    if (removed.status !== 409) fail(`twin: DELETE mcp-twin.token was not refused with 409: ${removed.status} ${removed.text.slice(0, 200)}`);
    if (!fs.existsSync(twinPath) || fs.readFileSync(twinPath, "utf8") !== heldValue) fail("twin: DELETE mcp-twin.token removed MCP-Twin.token's file");
  } else if (stored.status !== 200) {
    fail(`twin: on a disk that doesn't fold names, storing mcp-twin.token beside MCP-Twin.token was refused: ${stored.status} ${stored.text.slice(0, 200)}`);
  }
  const twinFrom = stubLines().length;
  await call("POST", "/admin/mcp/servers/twin-other/discover", {});
  const twinSent = at("mcp-twin-other", twinFrom);
  if (!twinSent.length) fail("twin: twin-other's address wasn't asked, so the next check couldn't fail");
  if (twinSent.some((request) => JSON.stringify(request).includes(newValue))) fail("twin: MCP server twin-other sent the value stored as mcp-twin.token");
  await call("DELETE", "/admin/mcp/servers/twin-other");
  await call("DELETE", "/admin/secrets/MCP-Twin.token");
  if (!folds) await call("DELETE", "/admin/secrets/mcp-twin.token");
  if (fs.readdirSync(process.env.SECRETS_DIR).some((name) => name.toLowerCase() === "mcp-twin.token")) fail("twin: a twin file was left behind");
  // A name that can't be confirmed, on every disk: with the secrets folder searchable but not listable (0300), storing
  // a new name and removing a held one are each refused with 409 (reason folder_unlisted), and nothing is written or
  // removed. The audit is read right after the store, before anything else is audited.
  const unlHeld = await call("POST", "/admin/secrets/unl-held.secret", { value: "sso-value-unl-held-0003" });
  if (unlHeld.status !== 200) fail(`twin: unl-held.secret couldn't be stored: ${unlHeld.status} ${unlHeld.text.slice(0, 200)}`);
  const unlNewPath = `${process.env.SECRETS_DIR}/unl-new.secret`;
  const unlHeldPath = `${process.env.SECRETS_DIR}/unl-held.secret`;
  let unlStored, unlStoredAudit, unlRemoved, unlRemovedAudit;
  fs.chmodSync(process.env.SECRETS_DIR, 0o300);
  try {
    unlStored = await call("POST", "/admin/secrets/unl-new.secret", { value: "sso-value-unl-new-0004" });
    unlStoredAudit = lastAudit();
    unlRemoved = await call("DELETE", "/admin/secrets/unl-held.secret");
    unlRemovedAudit = lastAudit();
  } finally {
    fs.chmodSync(process.env.SECRETS_DIR, 0o700);
  }
  if (unlStored.status !== 409 || unlStored.json?.ok !== false) fail(`twin: with the secrets folder unlistable, storing unl-new.secret was not refused with 409: ${unlStored.status} ${unlStored.text.slice(0, 200)}`);
  if (unlStoredAudit.reason !== "folder_unlisted" || unlStoredAudit.secret !== "unl-new.secret") fail(`twin: the refused store of unl-new.secret isn't audited as folder_unlisted: ${JSON.stringify(unlStoredAudit).slice(0, 200)}`);
  if (fs.existsSync(unlNewPath)) fail("twin: with the secrets folder unlistable, unl-new.secret was written");
  if (core.readSecretRecords(process.env.MINDSTONE_AGENT_DATA_DIR).records.has("unl-new.secret")) fail("twin: with the secrets folder unlistable, a record was written for unl-new.secret");
  if (unlRemoved.status !== 409 || unlRemovedAudit.reason !== "folder_unlisted") fail(`twin: with the secrets folder unlistable, DELETE unl-held.secret was not refused with 409 (folder_unlisted): ${unlRemoved.status} ${unlRemoved.text.slice(0, 200)}; audited ${JSON.stringify(unlRemovedAudit).slice(0, 200)}`);
  if (!fs.existsSync(unlHeldPath) || fs.readFileSync(unlHeldPath, "utf8") !== "sso-value-unl-held-0003") fail("twin: with the secrets folder unlistable, DELETE unl-held.secret removed its file");
  await call("DELETE", "/admin/secrets/unl-held.secret");
  if (fs.existsSync(unlNewPath)) fs.rmSync(unlNewPath);
  // The web search setting binds only a name a file is stored under exactly: ws-gone.secret is recorded as the web
  // search tool's, but no file has that name, so naming it binds nothing (its use is refused at the read). Every disk.
  core.recordSecretOwner(process.env.MINDSTONE_AGENT_DATA_DIR, "ws-gone.secret", { kind: "web-search" });
  const wsGone = await call("PATCH", "/admin/config/tools", { web: { search: { provider: "brave", tokenFile: "secrets/ws-gone.secret" } } });
  if (wsGone.status !== 200) fail(`twin: the web search key set to ws-gone.secret was refused: ${wsGone.status} ${wsGone.text.slice(0, 200)}`);
  if (core.readSecretRecords(process.env.MINDSTONE_AGENT_DATA_DIR).records.get("ws-gone.secret")?.address) fail("twin: the web search setting bound ws-gone.secret, which no file is stored under");
  await call("PATCH", "/admin/config/tools", { web: { search: null } });
  core.recordSecretOwner(process.env.MINDSTONE_AGENT_DATA_DIR, "ws-gone.secret", undefined);
}
// The exact-name gate on every filesystem: on a case-sensitive one a mixed-case name is another file anyway, so the
// gate shows where the name can't be checked at all. With the secrets folder searchable but not listable (0300), a
// stored secret's file can still be opened by its path, but its name can't be confirmed exactly, so it isn't read:
// refused with 400 before any owner check (which would answer 422 for this server).
fs.chmodSync(process.env.SECRETS_DIR, 0o300);
const unconfirmed = await call("POST", "/admin/mcp/servers/exactcheck", { url: `${stub}/mcp-exact/mcp`, secret: "mcp-docs.token" });
fs.chmodSync(process.env.SECRETS_DIR, 0o700);
if (unconfirmed.status !== 400 || !unconfirmed.text.includes("names are matched exactly")) fail(`exact name: with the secrets folder unlistable, mcp-docs.token was read without its name being confirmed: ${unconfirmed.status} ${unconfirmed.text.slice(0, 200)}`);
if (at("mcp-exact").length) fail("exact name: the server's address was asked with a name that couldn't be confirmed");
done(`${index} local and Ollama Cloud registrations, 6 enterprise, a hosted key, 3 MCP saves and the web search key refused by the rule; own secrets taken`);
JS

# 3. The own-secret path end to end: the listing, the Test and a chat turn each send exactly the owner's value.
#    local-openai.key (recorded by its name), own.secret (recorded with an owner), ollama.key (written before the
#    rule, owned by its name), enterprise-openai.secret and its header secret. This also shows the smoke's values
#    reach the gateway, so a "nothing was sent" check can't pass for want of a value.
node --input-type=module <<'JS' || fail "own secrets (see above)"
const { call, turn, stub, at, secrets, fail, done } = await import(process.env.LIB);
const cases = [
  ["local-openai", "/admin/providers/openai-compatible", { secret: "local-openai.key", baseUrl: `${stub}/own-lo/v1` }, "own-lo", "local-openai.key", true],
  ["lmstudio", "/admin/providers/lmstudio", { secret: "own.secret", baseUrl: `${stub}/own-lm/v1` }, "own-lm", "own.secret", true],
  ["ollama", "/admin/providers/ollama", { secret: "ollama.key", baseUrl: `${stub}/own-ol/v1`, models: ["m1"] }, "own-ol", "ollama.key", false],
  ["enterprise-openai", "/admin/providers/enterprise/enterprise-openai", { secret: "enterprise-openai.secret", baseUrl: `${stub}/own-ent/v1`, headers: { "X-Extra": { secret: "enterprise-openai.header-x-extra" } } }, "own-ent", "enterprise-openai.secret", true],
];
for (const [providerId, route, body, prefix, secret, listed] of cases) {
  const registered = await call("POST", route, body);
  if (registered.status !== 200) { fail(`own ${providerId} (${secret}): registration refused: ${registered.status} ${registered.text.slice(0, 300)}`); continue; }
  const test = await call("POST", `/admin/providers/${providerId}/test`, { model: "m1" });
  if (test.json?.ok !== true) fail(`own ${providerId} (${secret}): Test failed: ${test.text.slice(0, 300)}`);
  const answered = await turn(providerId, `secret-owner-own-${providerId}`);
  if (!answered.text.includes("stub reply")) fail(`own ${providerId} (${secret}): the chat turn was not answered: ${answered.text.slice(0, 200)}`);
  const sent = at(prefix);
  const kinds = new Set(sent.map((request) => `${request.method} ${request.path.endsWith("/models") ? "models" : "chat"}`));
  for (const kind of (listed ? ["GET models"] : []).concat(["POST chat"])) if (!kinds.has(kind)) fail(`own ${providerId}: the stub got no ${kind} request`);
  const wrong = sent.filter((request) => request.headers.authorization !== `Bearer ${secrets[secret]}`);
  if (wrong.length) fail(`own ${providerId} (${secret}): ${wrong.length} request(s) didn't carry exactly the key`);
  if (providerId === "enterprise-openai" && sent.some((request) => request.headers["x-extra"] !== secrets["enterprise-openai.header-x-extra"])) fail("own enterprise-openai: the header secret wasn't sent exactly");
}
// Memory embedding through the enterprise endpoint sends its own key too (the doctor's sample request).
await call("PATCH", "/admin/config/memory", { embeddingProvider: "enterprise-openai:emb" });
const before = at("own-ent").length;
await call("GET", "/admin/doctor");
const embeds = at("own-ent").slice(before).filter((request) => request.path.endsWith("/embeddings"));
if (!embeds.length || embeds.some((request) => request.headers.authorization !== `Bearer ${secrets["enterprise-openai.secret"]}`)) fail(`own enterprise-openai: embedding: the endpoint wasn't asked with exactly its own key (${embeds.length} request(s))`);
await call("PATCH", "/admin/config/memory", { embeddingProvider: null });
done("a secret its provider owns is sent exactly at the listing, the Test, a chat turn and memory embedding");
JS

# 4. The model listing on its own (core's probe), in a process of its own with the network guard: another owner's
#    value is never sent; the provider's own is sent exactly.
NODE_OPTIONS="--import=${NET_GUARD}" npx tsx <<'TS' || fail "probe (see above)"
const { stub, at, secrets, fail, done } = await import(process.env.LIB);
const core = await import("./packages/mindstone-core/src/provider/local-models.ts") as Record<string, unknown>;
const probe = core.probeProviderModels as (params: Record<string, unknown>) => Promise<{ ok: boolean }>;
const dataDir = process.env.MINDSTONE_AGENT_DATA_DIR!;
const others = ["provider-openai.key", "mcp-docs.token", "web-search-brave", "enterprise-azure.secret", "telegram-bot.token", "foo.secret", "old.secret", "rec.secret"];
for (const [index, name] of others.entries()) {
  await probe({ providerId: "local-openai", baseUrl: `${stub}/probe-${index}/v1`, key: { secret: secrets[name] }, dataDir, timeoutMs: 5000 });
  for (const request of at(`probe-${index}`)) {
    if (request.headers.authorization !== undefined) fail(`probe: local-openai with the value of ${name}: the listing sent Authorization`);
  }
  await probe({ providerId: "enterprise-openai", baseUrl: `${stub}/probe-ent-${index}/v1`, key: { secret: secrets["enterprise-openai.secret"] }, headers: { "X-Extra": secrets[name] }, followRedirects: false, dataDir, timeoutMs: 5000 });
  if (at(`probe-ent-${index}`).length) fail(`probe: enterprise-openai with a header holding the value of ${name}: the listing was sent`);
}
await probe({ providerId: "local-openai", baseUrl: `${stub}/probe-own/v1`, key: { secret: secrets["local-openai.key"] }, dataDir, timeoutMs: 5000 });
const own = at("probe-own").map((request) => request.headers.authorization);
if (own.length !== 1 || own[0] !== `Bearer ${secrets["local-openai.key"]}`) fail(`probe: local-openai's own value: the listing sent ${own.length} request(s) without exactly it`);
done("the listing sends a stored value only to its owner");
TS

# The checks for a phase of entries written before the rule: each listed provider is not available, its Test and
# a chat turn are refused with the rule, the secret's name and the fix, the doctor names the entry by provider,
# field and secret name, and the stub got no Authorization and no stored value at its address. $1: the phase's JSON
# (as write_providers), each entry with "secret" (the secret its value copies) and "turn" (false: no Test or turn).
check_refused_phase() {
  PHASE_JSON="$1" node --input-type=module <<'JS' || fail "a refused phase (see above)"
import fs from "node:fs";
const { call, turn, at, holdsValue, unescape, fixFor, RULE, fail, done } = await import(process.env.LIB);
const phase = JSON.parse(process.env.PHASE_JSON);
const models = (await call("GET", "/admin/models")).json ?? {};
const doctor = (await call("GET", "/admin/doctor")).json?.report?.checks ?? [];
for (const [id, entry] of Object.entries(phase)) {
  const label = `[${entry.case}] ${id}`;
  const listed = (models.providers ?? []).find((provider) => provider.id === id);
  const fix = `Fix: ${fixFor({ kind: "provider", id })}`;
  // Listed as not configured, nothing available, with the reason and the fix (a stored env value included).
  if (!listed) fail(`${label}: /admin/models doesn't list the provider`);
  else if (listed.availableModelCount !== 0 || listed.configured !== false || !String(listed.refused ?? "").includes(RULE) || !String(listed.refused).includes(fix)) fail(`${label}: sink: the provider is offered as available: ${JSON.stringify(listed)}`);
  if (entry.turn !== false) {
    const test = await call("POST", `/admin/providers/${id}/test`, { model: "m1" });
    if (test.json?.ok !== false) fail(`${label}: Test: it was not refused: ${test.text.slice(0, 300)}`);
    else if (!String(test.json.error).includes(RULE) || !String(test.json.error).includes(entry.secret) || !String(test.json.error).includes(fix)) fail(`${label}: Test: the refusal doesn't give the rule and the fix: ${String(test.json.error).slice(0, 400)}`);
    const answered = await turn(id, `secret-owner-${entry.path}`);
    const text = unescape(answered.text);
    if (text.includes("stub reply")) fail(`${label}: chat turn: it was answered`);
    if (!text.includes(RULE) || !text.includes(fix)) fail(`${label}: chat turn: the error doesn't give the rule and the fix: ...${text.replace(/\s+/g, " ").slice(-700)}`);
  }
  const line = doctor.find((check) => (check.id === `provider.secretOwner.${id}` || check.id.startsWith(`provider.secretOwner.${id} (`)) && check.severity === "fail" && check.title.includes(entry.secret));
  if (!line) fail(`${label}: doctor: no line names the entry: ${JSON.stringify(doctor.filter((check) => /secretOwner|ownership/.test(check.id)).map((check) => check.id))}`);
  else if (!line.detail.includes(fix) || !line.title.includes(entry.field)) fail(`${label}: doctor: the line doesn't give the field and the fix: ${line.title} / ${line.detail}`);
  const bad = at(entry.path).filter((request) => /\/(models|chat\/completions)$/.test(request.path) || request.headers.authorization !== undefined || holdsValue(request));
  if (bad.length) fail(`${label}: the stub got ${bad.length} request(s) at the provider's address`);
}
if (doctor.some((check) => check.id === "secrets.ownership" && check.severity === "pass")) fail("doctor: the ownership line says every secret is used by its owner");
done(`${Object.values(phase).map((entry) => entry.case).join(", ")}: refused at Test, chat turn, doctor and availability; nothing sent`);
JS
}

# 5. Entries written before the rule (models.json, auth.json), each a copy of another owner's secret or of one
#    with no owner: never sent, reported by the doctor. Not grandfathered.
export PHASE_A="$(node -e '
const s = JSON.parse(process.env.SECRETS_JSON);
process.stdout.write(JSON.stringify({
  "local-openai": { case: "models.json key copy of a hosted key", path: "a-lo", apiKey: s["provider-openai.key"], secret: "provider-openai.key", field: "API key" },
  lmstudio: { case: "header copy of an MCP token", path: "a-lm", apiKey: "lm-studio", headers: { Authorization: `Bearer ${s["mcp-docs.token"]}` }, secret: "mcp-docs.token", field: "header \"Authorization\"" },
  ollama: { case: "auth.json key copy of a secret with no owner", path: "a-ol", auth: { key: s["old.secret"] }, secret: "old.secret", field: "stored API key" },
  "enterprise-openai": { case: "enterprise header copy of another endpoint", path: "a-ent", apiKey: "configured-in-auth-json", headers: { "X-Extra": s["enterprise-azure.secret"] }, auth: { key: s["enterprise-openai.secret"] }, secret: "enterprise-azure.secret", field: "header \"X-Extra\"" },
  "enterprise-bedrock": { case: "auth.json env copy of a connector token", path: "a-bed", api: "bedrock-converse-stream", apiKey: "configured-in-auth-json", auth: { key: "<bedrock-key-placeholder-0000>", env: { AWS_BEARER_TOKEN_BEDROCK: s["telegram-bot.token"] } }, secret: "telegram-bot.token", field: "stored env \"AWS_BEARER_TOKEN_BEDROCK\"" },
  "ollama-cloud": { case: "a key copy of a recorded owner", path: "a-oc", apiKey: s["rec.secret"], secret: "rec.secret", field: "API key" },
  "enterprise-vertex": { case: "a Vertex service account key copy", path: "a-vx", apiKey: "configured-in-auth-json", serviceAccountFrom: "enterprise-azure.serviceAccountSecret", secret: "enterprise-azure.serviceAccountSecret", field: "stored service account key" },
}));')"
write_providers "${PHASE_A}"
start_gateway
check_refused_phase "${PHASE_A}"
# Memory embedding through the enterprise endpoint whose header copies another endpoint's secret: not sent, and the
# doctor's sample request says why (the same rule as a chat call).
node --input-type=module <<'JS' || fail "embedding (see above)"
const { call, at, holdsValue, RULE, fail, done } = await import(process.env.LIB);
const set = await call("PATCH", "/admin/config/memory", { embeddingProvider: "enterprise-openai:emb" });
if (set.status !== 200) fail(`embedding: setting the embedding provider failed: ${set.status} ${set.text.slice(0, 200)}`);
const doctor = (await call("GET", "/admin/doctor")).json?.report?.checks ?? [];
const sent = at("a-ent").filter((request) => request.path.endsWith("/embeddings") || request.headers.authorization !== undefined || holdsValue(request));
if (sent.length) fail(`enterprise-openai: embedding: the endpoint was asked (${sent.length} request(s))`);
const line = doctor.find((check) => check.id === "memory.embedding.live");
if (!line || !String(line.detail).includes(RULE) || !String(line.detail).includes("enterprise-azure.secret")) fail(`enterprise-openai: embedding: the doctor's sample request doesn't give the rule and the secret: ${line ? `${line.severity} ${line.detail}` : "(none)"}`);
await call("PATCH", "/admin/config/memory", { embeddingProvider: null });
done("memory embedding through an endpoint holding another owner's secret is not sent, and the doctor says why");
JS

# 6. The request path itself (Pi's resolver with the gateway's policy), in a process of its own: a literal copy of
#    another owner's secret resolves to nothing, and its refusal names the rule and the secret, never the value;
#    a provider's own literal resolves.
NODE_OPTIONS="--import=${NET_GUARD}" MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" npx tsx <<'TS' || fail "sink (see above)"
import path from "node:path";
const { secrets, fail, done, RULE } = await import(process.env.LIB);
const root = process.env.MINDSTONE_AGENT_ROOT!;
const { installProviderKeySourcePolicy } = await import("./packages/mindstone-gateway/src/provider-key-sources.ts");
await installProviderKeySourcePolicy(root);
const resolver = await import(path.join(root, "vendor/pi/packages/coding-agent/dist/core/resolve-config-value.js"));
const literal = (value: string) => value.replace(/\$/g, "$$$$");
const cases: Array<[string, string]> = [["local-openai", "provider-openai.key"], ["lmstudio", "mcp-docs.token"], ["ollama", "old.secret"], ["enterprise-openai", "enterprise-azure.secret"], ["ollama-cloud", "rec.secret"], ["local-openai", "foo.secret"], ["anthropic", "provider-openai.key"]];
for (const [providerId, name] of cases) {
  if (resolver.resolveConfigValue(literal(secrets[name]), undefined, { providerId }) !== undefined) fail(`sink: ${providerId} literal copy of ${name}: the resolver resolved it`);
  let thrown = "";
  try { resolver.resolveConfigValueOrThrow(literal(secrets[name]), `API key for provider "${providerId}"`, undefined, { providerId }); } catch (error) { thrown = (error as Error).message; }
  if (!thrown.includes(RULE) || !thrown.includes(name)) fail(`sink: ${providerId} literal copy of ${name}: the refusal doesn't give the rule and the secret: ${thrown.slice(0, 300) || "(no error)"}`);
  if (Object.values(secrets).some((value) => thrown.includes(value as string))) fail(`sink: ${providerId} ${name}: the refusal quotes a value`);
}
for (const [providerId, name] of [["local-openai", "local-openai.key"], ["lmstudio", "own.secret"], ["ollama", "ollama.key"], ["anthropic", "provider-anthropic.key"]] as const) {
  if (resolver.resolveConfigValue(literal(secrets[name]), undefined, { providerId }) !== secrets[name]) fail(`sink: ${providerId}'s own ${name} didn't resolve`);
}
const [{ ModelRuntime }, { ModelRegistry }] = await Promise.all([
  import(path.join(root, "vendor/pi/packages/coding-agent/dist/core/model-runtime.js")),
  import(path.join(root, "vendor/pi/packages/coding-agent/dist/core/model-registry.js")),
]);
const agentDir = process.env.PI_CODING_AGENT_DIR!;
const runtime = await ModelRuntime.create({ authPath: path.join(agentDir, "auth.json"), modelsPath: path.join(agentDir, "models.json"), allowModelNetwork: false });
const registry = new ModelRegistry(runtime);
for (const providerId of ["local-openai", "ollama", "ollama-cloud"]) {
  const model = registry.find(providerId, "m1");
  if (!model) { fail(`sink: ${providerId}: the runtime has no model m1`); continue; }
  const auth = await registry.getApiKeyAndHeaders(model);
  if (auth.ok && auth.apiKey) fail(`sink: ${providerId}: the runtime resolved a key`);
}
done("the resolver refuses another owner's literal, names the rule and the secret, and resolves a provider's own");
TS

# 7. Per secret: a stored secret that can't be read holds back only the settings that use it, and everything else
#    still sends. The doctor fails by name for each, never "clean".
#    7a. unreadable.secret (provider lmstudio's), unreadable from the start and never read: lmstudio is refused with
#        the secret's name and nothing reaches its address; local-openai (a Test and a chat turn) and Telegram (its
#        own token) still send.
#    7b. mcp-docs.token, read, then made unreadable: ollama's key, a copy of its value, is still recognized from the
#        value read before (in memory) and not sent; the doctor names the secret.
#    7c. The secrets folder made unlistable: the doctor names the folder; local-openai still sends; ollama's copy is
#        still not sent.
#    Then a recorded-owners file that can't be read.
node -e '
const fs = require("fs");
const s = JSON.parse(process.env.SECRETS_JSON);
fs.mkdirSync(process.env.SECRETS_DIR, { recursive: true });
fs.writeFileSync(`${process.env.SECRETS_DIR}/unreadable.secret`, s["unreadable.secret"], { mode: 0o600 });
const file = `${process.env.MINDSTONE_AGENT_DATA_DIR}/admin/secret-owners.json`;
const data = JSON.parse(fs.readFileSync(file, "utf8"));
data.owners["unreadable.secret"] = { owner: "provider:lmstudio", storedAt: new Date().toISOString() };
fs.writeFileSync(file, JSON.stringify(data, null, 2));'
chmod 000 "${SECRETS_DIR}/unreadable.secret"
write_providers "$(node -e 'const s = JSON.parse(process.env.SECRETS_JSON); process.stdout.write(JSON.stringify({ "local-openai": { path: "u-lo", apiKey: "sso-literal-unrelated-4401" }, lmstudio: { path: "u-lm", apiKey: "sso-literal-lmstudio-4402" }, ollama: { path: "u-ol", auth: { key: s["mcp-docs.token"] } } }))')"
write_connectors '{"telegram": {"tokenFile": "secrets/telegram-bot.token", "apiBaseUrl": "@STUB@/tg-u7"}}'
MINDSTONE_CONNECTOR_ALLOW_STUB=1 start_gateway
cat >"${TEMP_RUNTIME}/unreadable-lib.mjs" <<'MJS'
const { call, turn, at, secrets, unescape, holdsValue, fail } = await import(process.env.LIB);
export const waitFor = async (test, ms = 15000) => { for (let t = 0; t < ms; t += 250) { if (test()) return true; await new Promise((r) => setTimeout(r, 250)); } return false; };
export const doctorLines = async () => (await call("GET", "/admin/doctor")).json?.report?.checks ?? [];
/** The doctor's lines for what can't be read, printed for the run's record (names only; section 9 checks for values). */
export function show(label, doctor) {
  for (const line of doctor.filter((check) => /^secrets\.(unreadable|folder|ownership)/.test(check.id))) console.log(`  doctor (${label}): ${line.severity} ${line.id}: ${line.title} | ${line.detail}`);
}
/** Another provider still sends: its Test passes and its address gets exactly its key. */
export async function otherSends(label, conversation) {
  const before = at("u-lo").length;
  const test = await call("POST", "/admin/providers/local-openai/test", { model: "m1" });
  if (test.json?.ok !== true) fail(`${label}: another provider's Test failed: ${test.text.slice(0, 300)}`);
  if (conversation) {
    const answered = await turn("local-openai", conversation);
    if (!answered.text.includes("stub reply")) fail(`${label}: another provider's chat turn was not answered: ${unescape(answered.text).slice(0, 300)}`);
  }
  const sent = at("u-lo").slice(before);
  if (!sent.length || sent.some((request) => request.headers.authorization !== "Bearer sso-literal-unrelated-4401")) fail(`${label}: another provider's address didn't get exactly its key (${sent.length} request(s))`);
}
/**
 * ollama's key, a copy of mcp-docs.token's value: refused by that secret's name, and no model call, no key and no
 * stored value reaches its address (the gateway's keyless capability probe of a local Ollama at start is not a send).
 */
export async function copyRefused(label) {
  const test = await call("POST", "/admin/providers/ollama/test", { model: "m1" });
  if (test.json?.ok !== false || !String(test.json.error).includes("mcp-docs.token")) fail(`${label}: a copy of mcp-docs.token's value was not refused by that secret's name: ${test.text.slice(0, 300)}`);
  const bad = at("u-ol").filter((request) => /\/(models|chat\/completions)$/.test(request.path) || request.headers.authorization !== undefined || holdsValue(request));
  if (bad.length) fail(`${label}: ollama's address was asked (${bad.length} request(s)), with ${bad.some((request) => JSON.stringify(request).includes(secrets["mcp-docs.token"])) ? "" : "out "}mcp-docs.token's value`);
}
MJS
node --input-type=module <<'JS' || fail "unreadable (see above)"
const { call, turn, at, secrets, unescape, RULE, fail, done } = await import(process.env.LIB);
const { waitFor, doctorLines, show, otherSends, copyRefused } = await import(`${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/unreadable-lib.mjs`);
await otherSends("unreadable (a)", "secret-owner-unreadable-lo");
if (!(await waitFor(() => at("tg-u7").some((request) => request.path.includes(secrets["telegram-bot.token"]))))) fail("unreadable (a): Telegram didn't send its own token while another stored secret couldn't be read");
const lm = await call("POST", "/admin/providers/lmstudio/test", { model: "m1" });
if (lm.json?.ok !== false || !String(lm.json.error).includes("the stored secret unreadable.secret can't be read") || !String(lm.json.error).includes(RULE)) fail(`unreadable (a): Test: the provider that uses unreadable.secret was not refused with its name: ${lm.text.slice(0, 300)}`);
const lmTurn = unescape((await turn("lmstudio", "secret-owner-unreadable-lm")).text);
if (lmTurn.includes("stub reply") || !lmTurn.includes("unreadable.secret")) fail(`unreadable (a): chat turn: the provider that uses unreadable.secret wasn't refused with its name: ...${lmTurn.replace(/\s+/g, " ").slice(-400)}`);
if (at("u-lm").length) fail(`unreadable (a): the address of the provider that uses unreadable.secret was asked (${at("u-lm").length} request(s))`);
const listed = ((await call("GET", "/admin/models")).json?.providers ?? []);
const lmListed = listed.find((provider) => provider.id === "lmstudio");
const loListed = listed.find((provider) => provider.id === "local-openai");
if (!lmListed || lmListed.availableModelCount !== 0 || !String(lmListed.refused ?? "").includes("unreadable.secret")) fail(`unreadable (a): /admin/models offers the provider that uses unreadable.secret, or doesn't name it: ${JSON.stringify(lmListed)}`);
if (!loListed || loListed.refused || !(loListed.availableModelCount > 0)) fail(`unreadable (a): /admin/models doesn't offer another provider: ${JSON.stringify(loListed)}`);
if (!String(lm.json?.error).includes("provider lmstudio's stored values are held back")) fail(`unreadable (a): Test: the refusal doesn't say the owner's values are held back: ${String(lm.json?.error).slice(0, 300)}`);
// The Agents page's model list (the agents read API) takes the same listing: the held-back provider's models aren't offered.
const options = (await call("GET", "/admin/agents/options")).json ?? {};
const offered = (options.models ?? []).map((model) => model.id);
if (offered.some((id) => id.startsWith("lmstudio/")) || !offered.includes("local-openai/m1")) fail(`unreadable (a): /admin/agents/options offers the held-back provider's models, or not another's: ${JSON.stringify(offered)}`);
await copyRefused("unreadable (a)");
const doctor = await doctorLines();
show("a", doctor);
const named = doctor.find((check) => check.id === "secrets.unreadable.unreadable.secret");
if (!named || named.severity !== "fail" || !named.title.includes("provider lmstudio's settings that use it aren't used")) fail(`unreadable (d): doctor: no failing line names unreadable.secret and its owner: ${named ? `${named.severity} ${named.title}` : "(none)"}`);
const line = doctor.find((check) => check.id === "secrets.ownership");
if (!line || line.severity !== "fail" || !/couldn't be checked/.test(line.title) || !line.detail.includes("the stored secret unreadable.secret can't be read")) fail(`unreadable (d): doctor: the ownership line doesn't say what it couldn't check: ${line ? `${line.severity} ${line.title} / ${line.detail}` : "(none)"}`);
done("(a) a stored secret never read and unreadable holds back only the provider that owns it, by name; another provider and Telegram still send; the doctor names it");
JS
chmod 000 "${SECRETS_DIR}/mcp-docs.token" 2>/dev/null || fail "unreadable (b): mcp-docs.token isn't stored, so it can't be made unreadable"
node --input-type=module <<'JS' || fail "unreadable after it was read (see above)"
const { fail, done } = await import(process.env.LIB);
const { doctorLines, show, otherSends, copyRefused } = await import(`${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/unreadable-lib.mjs`);
await copyRefused("unreadable (b)");
await otherSends("unreadable (b)");
const doctor = await doctorLines();
show("b", doctor);
const named = doctor.find((check) => check.id === "secrets.unreadable.mcp-docs.token");
if (!named || named.severity !== "fail" || !named.title.includes("MCP server docs's settings that use it aren't used") || !named.detail.includes("read before stays matched")) fail(`unreadable (d): doctor: no failing line names mcp-docs.token, its owner and the value kept: ${named ? `${named.severity} ${named.title} / ${named.detail}` : "(none)"}`);
done("(b) a stored secret read, then made unreadable: a copy of its value is still recognized and not sent; another provider still sends; the doctor names it");
JS
chmod 600 "${SECRETS_DIR}/mcp-docs.token" 2>/dev/null || true
chmod 000 "${SECRETS_DIR}"
node --input-type=module <<'JS' || fail "unlistable folder (see above)"
const { fail, done } = await import(process.env.LIB);
const { doctorLines, show, otherSends, copyRefused } = await import(`${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/unreadable-lib.mjs`);
await copyRefused("unlistable (c)");
await otherSends("unlistable (c)");
const doctor = await doctorLines();
show("c", doctor);
const folder = doctor.find((check) => check.id === "secrets.folder");
if (!folder || folder.severity !== "fail" || !folder.title.includes(`${process.env.SECRETS_DIR} can't be listed`)) fail(`unlistable (d): doctor: no failing line names the folder: ${folder ? `${folder.severity} ${folder.title}` : "(none)"}`);
const line = doctor.find((check) => check.id === "secrets.ownership");
if (!line || line.severity !== "fail" || !line.detail.includes("can't be listed")) fail(`unlistable (d): doctor: the ownership line doesn't say the folder can't be listed: ${line ? `${line.severity} ${line.detail}` : "(none)"}`);
done("(c) a secrets folder that can't be listed: the values read before are still matched, another provider still sends, the doctor names the folder");
JS
chmod 700 "${SECRETS_DIR}"
chmod 600 "${SECRETS_DIR}/unreadable.secret"
rm -f "${SECRETS_DIR}/unreadable.secret"
node -e '
const fs = require("fs");
const file = `${process.env.MINDSTONE_AGENT_DATA_DIR}/admin/secret-owners.json`;
const data = JSON.parse(fs.readFileSync(file, "utf8"));
delete data.owners["unreadable.secret"];
fs.writeFileSync(file, JSON.stringify(data, null, 2));
const config = JSON.parse(fs.readFileSync(`${process.env.MINDSTONE_AGENT_DATA_DIR}/config.json`, "utf8"));
delete config.channels?.telegram;
fs.writeFileSync(`${process.env.MINDSTONE_AGENT_DATA_DIR}/config.json`, JSON.stringify(config, null, 2) + "\n");'
cp "${TEMP_RUNTIME}/mindstone/admin/secret-owners.json" "${TEMP_RUNTIME}/owners.keep" 2>/dev/null || printf '{"owners":{}}\n' >"${TEMP_RUNTIME}/owners.keep"
mkdir -p "${TEMP_RUNTIME}/mindstone/admin"
printf '{ not json' >"${TEMP_RUNTIME}/mindstone/admin/secret-owners.json"
node --input-type=module <<'JS' || fail "unreadable records (see above)"
import fs from "node:fs";
const { call, fail, done } = await import(process.env.LIB);
const recordsPath = `${process.env.MINDSTONE_AGENT_DATA_DIR}/admin/secret-owners.json`;
for (const [what, text] of [["unparseable", "{ not json"], ["a list of owners", '{"owners":[1,2,3]}'], ["an owner that doesn't parse", '{"owners":{"x.secret":{"owner":"someone"}}}']]) {
  fs.writeFileSync(recordsPath, text);
  fs.rmSync(`${recordsPath}.bak`, { force: true });
  const doctor = (await call("GET", "/admin/doctor")).json?.report?.checks ?? [];
  const line = doctor.find((check) => check.id === "secrets.ownership");
  if (!line || line.severity !== "fail" || !line.detail.includes("recorded secret owners can't be read")) fail(`unreadable records (${what}): doctor: the ownership line doesn't say the records can't be read: ${line ? `${line.severity} ${line.detail}` : "(none)"}`);
  // Nothing is stored while the records can't be read, and the file is never overwritten; a copy is kept as .bak.
  const stored = await call("POST", "/admin/secrets/later.secret", { value: "sso-value-later-0000", owner: "mcp:docs" });
  if (stored.status !== 409) fail(`unreadable records (${what}): a store was not refused with 409: ${stored.status}`);
  if (fs.readFileSync(recordsPath, "utf8") !== text) fail(`unreadable records (${what}): the records file was overwritten`);
  if (!fs.existsSync(`${recordsPath}.bak`) || fs.readFileSync(`${recordsPath}.bak`, "utf8") !== text) fail(`unreadable records (${what}): no .bak copy of the original was kept`);
  if (fs.existsSync(`${process.env.SECRETS_DIR}/later.secret`)) fail(`unreadable records (${what}): the value was stored anyway`);
}
fs.rmSync(`${recordsPath}.bak`, { force: true });
done("recorded owners that can't be read are reported as not checked, never overwritten, and block stores until fixed");
JS
cp "${TEMP_RUNTIME}/owners.keep" "${TEMP_RUNTIME}/mindstone/admin/secret-owners.json"

# 8. Entering the key again under the provider's own name: a copy of another owner's secret is used once a secret
#    the provider owns holds it, and the doctor stops naming it.
write_providers "${PHASE_A}"
start_gateway
node --input-type=module <<'JS' || fail "re-entry (see above)"
const { call, turn, at, stub, secrets, fail, done, stubLines } = await import(process.env.LIB);
const stored = await call("POST", "/admin/secrets/local-openai.key", { value: secrets["provider-openai.key"] });
if (stored.status !== 200) fail(`re-entry: storing local-openai.key: ${stored.status}`);
// A key entered again is bound afresh by its registration: register the provider again with it.
const registered = await call("POST", "/admin/providers/openai-compatible", { secret: "local-openai.key", baseUrl: `${stub}/a-lo/v1`, models: ["m1"] });
if (registered.status !== 200) fail(`re-entry: registering local-openai again: ${registered.status} ${registered.text.slice(0, 200)}`);
const from = stubLines().length;
const test = await call("POST", "/admin/providers/local-openai/test", { model: "m1" });
if (test.json?.ok !== true) fail(`re-entry: local-openai's Test failed after its own copy was stored: ${test.text.slice(0, 300)}`);
const sent = at("a-lo", from).map((request) => request.headers.authorization);
if (!sent.length || sent.some((value) => value !== `Bearer ${secrets["provider-openai.key"]}`)) fail("re-entry: local-openai didn't send exactly its key");
const doctor = (await call("GET", "/admin/doctor")).json?.report?.checks ?? [];
if (doctor.some((check) => check.id.startsWith("provider.secretOwner.local-openai"))) fail("re-entry: the doctor still names local-openai");
await call("POST", "/admin/secrets/local-openai.key", { value: secrets["local-openai.key"] });
done("a key entered again under the provider's own name is used, and the doctor is clear of it");
JS

# 10. Address binding: a stored secret is sent only to the address it was entered for (scheme, host and port; a
#     change of path is the same address). The stub answers at a second address too, localhost, so a re-pointed
#     setting can be told from its own. Each use point: registration and edit (local, enterprise, MCP, with
#     delete-and-re-add and a rename), the listing, the Test and a chat turn (and the check before each call), the
#     request path, memory embedding, an MCP server's discover and call, the web search key, the doctor; writers that
#     skip the registration check (a hand-edited models.json, MCP list or record); and the upgrade step.
export ALT="http://localhost:${STUB_PORT}"
write_providers '{}'
start_gateway
node --input-type=module <<'JS' || fail "binding: registration (see above)"
import fs from "node:fs";
const { call, stub, at, secrets, fixFor, RULE, fail, done } = await import(process.env.LIB);
const alt = process.env.ALT;
const refused = (label, answer, user, name) => {
  if (answer.status !== 422) { fail(`bind: ${label} was not refused with 422: ${answer.status} ${answer.text.slice(0, 200)}`); return; }
  if (!answer.text.includes(RULE) || !answer.json?.error?.includes(`Fix: ${fixFor(user)}`) || !answer.text.includes(name)) fail(`bind: ${label} was not refused with the rule and the fix: ${answer.text.slice(0, 300)}`);
};
// Bound first, by their registrations at the smoke's own address.
for (const [route, body] of [
  ["/admin/providers/openai-compatible", { secret: "local-openai.key", baseUrl: `${stub}/b-lo/v1`, models: ["m1"] }],
  ["/admin/providers/enterprise/enterprise-openai", { secret: "enterprise-openai.secret", baseUrl: `${stub}/b-ent/v1`, models: ["m1"] }],
  ["/admin/providers/enterprise/bedrock", { region: "us-east-1", models: ["m1"], bearerTokenSecret: "enterprise-bedrock.bearerTokenSecret" }],
  ["/admin/mcp/servers/docs", { url: `${stub}/mcp-docs/mcp`, secret: "mcp-docs.token" }],
]) {
  const answer = await call("POST", route, body);
  if (answer.status !== 200) fail(`bind: registering at its own address (${route}) failed: ${answer.status} ${answer.text.slice(0, 200)}`);
}
// A new path on the same address is the same address.
const samePath = await call("POST", "/admin/providers/openai-compatible", { secret: "local-openai.key", baseUrl: `${stub}/b-lo-2/v1`, models: ["m1"] });
if (samePath.status !== 200) fail(`bind: local-openai at a new path on the same address was refused: ${samePath.status} ${samePath.text.slice(0, 200)}`);
// Edits to another address.
refused("local-openai re-pointed to another address", await call("POST", "/admin/providers/openai-compatible", { secret: "local-openai.key", baseUrl: `${alt}/rb-lo/v1`, models: ["m1"] }), { kind: "provider", id: "local-openai" }, "local-openai.key");
refused("local-openai re-pointed to another address, listed", await call("POST", "/admin/providers/openai-compatible", { secret: "local-openai.key", baseUrl: `${alt}/rb-lo/v1` }), { kind: "provider", id: "local-openai" }, "local-openai.key");
refused("enterprise-openai re-pointed to another address", await call("POST", "/admin/providers/enterprise/enterprise-openai", { secret: "enterprise-openai.secret", baseUrl: `${alt}/rb-ent/v1` }), { kind: "provider", id: "enterprise-openai" }, "enterprise-openai.secret");
refused("MCP server docs re-pointed to another address", await call("POST", "/admin/mcp/servers/docs", { url: `${alt}/rb-mcp/mcp`, secret: "mcp-docs.token" }), { kind: "mcp", id: "docs" }, "mcp-docs.token");
// Delete and re-add under the same id.
const removedEnt = await call("DELETE", "/admin/providers/enterprise-openai");
if (removedEnt.status !== 200) fail(`bind: removing enterprise-openai failed: ${removedEnt.status}`);
refused("enterprise-openai removed and added again at another address", await call("POST", "/admin/providers/enterprise/enterprise-openai", { secret: "enterprise-openai.secret", baseUrl: `${alt}/rb-ent-2/v1`, models: ["m1"] }), { kind: "provider", id: "enterprise-openai" }, "enterprise-openai.secret");
const removedMcp = await call("DELETE", "/admin/mcp/servers/docs");
if (removedMcp.status !== 200) fail(`bind: removing MCP server docs failed: ${removedMcp.status}`);
refused("MCP server docs removed and added again at another address", await call("POST", "/admin/mcp/servers/docs", { url: `${alt}/rb-mcp-2/mcp`, secret: "mcp-docs.token" }), { kind: "mcp", id: "docs" }, "mcp-docs.token");
// A rename: another id naming the token is another owner.
const renamed = await call("POST", "/admin/mcp/servers/docs2", { url: `${stub}/mcp-docs/mcp`, secret: "mcp-docs.token" });
if (renamed.status !== 422 || !renamed.text.includes(RULE)) fail(`bind: MCP server docs2 (a rename) naming mcp-docs.token was not refused: ${renamed.status}`);
for (const prefix of ["rb-lo", "rb-ent", "rb-ent-2", "rb-mcp", "rb-mcp-2"]) if (at(prefix).length) fail(`bind: ${prefix}: the other address was asked`);
// Back at their own addresses, for the checks below.
for (const [route, body] of [
  ["/admin/providers/enterprise/enterprise-openai", { secret: "enterprise-openai.secret", baseUrl: `${stub}/b-ent/v1`, models: ["m1"] }],
  ["/admin/mcp/servers/docs", { url: `${stub}/mcp-docs/mcp`, secret: "mcp-docs.token" }],
]) {
  const answer = await call("POST", route, body);
  if (answer.status !== 200) fail(`bind: registering again at its own address (${route}) failed: ${answer.status} ${answer.text.slice(0, 200)}`);
}
// Vertex with an API key (express mode): bound to Google's global Vertex host, where Pi sends it.
const vertex = await call("POST", "/admin/providers/enterprise/vertex", { secret: "enterprise-vertex.secret", models: ["m1"] });
if (vertex.status !== 200) fail(`bind: registering Vertex with an API key failed: ${vertex.status} ${vertex.text.slice(0, 200)}`);
// Another port on the same host is another address.
refused("local-openai at another port on the same host", await call("POST", "/admin/providers/openai-compatible", { secret: "local-openai.key", baseUrl: `http://127.0.0.1:${Number(process.env.STUB_PORT) + 1}/rb-port/v1`, models: ["m1"] }), { kind: "provider", id: "local-openai" }, "local-openai.key");
// The key entered again (stored again) is bound afresh by its next registration, wherever that is; then back.
for (const [where, base] of [["another address", `${alt}/rs-lo/v1`], ["its own address", `${stub}/b-lo/v1`]]) {
  const stored = await call("POST", "/admin/secrets/local-openai.key", { value: secrets["local-openai.key"] });
  if (stored.status !== 200) fail(`bind: storing local-openai.key again failed: ${stored.status}`);
  const again = await call("POST", "/admin/providers/openai-compatible", { secret: "local-openai.key", baseUrl: base, models: ["m1"] });
  if (again.status !== 200) fail(`bind: local-openai.key stored again was not taken at ${where}: ${again.status} ${again.text.slice(0, 200)}`);
}
// Two registrations at once naming a key that isn't bound yet, each listing its models: the first is bound before
// its listing, and the second is refused before its listing sends anything.
const restored = await call("POST", "/admin/secrets/own.secret", { value: secrets["own.secret"], owner: "provider:lmstudio" });
if (restored.status !== 200) fail(`race: storing own.secret again failed: ${restored.status}`);
const [raceA, raceB] = await Promise.all([
  call("POST", "/admin/providers/lmstudio", { secret: "own.secret", baseUrl: `${stub}/race-a/v1` }),
  call("POST", "/admin/providers/lmstudio", { secret: "own.secret", baseUrl: `${alt}/race-b/v1` }),
]);
const statuses = [raceA.status, raceB.status].sort().join(",");
if (statuses !== "200,422") fail(`race: two registrations at once answered ${statuses}, not one 200 and one 422`);
const loser = raceA.status === 422 ? "race-a" : "race-b";
const sentByLoser = at(loser).filter((request) => request.headers.authorization !== undefined || JSON.stringify(request).includes(secrets["own.secret"]));
if (sentByLoser.length) fail(`race: the losing registration's address got ${sentByLoser.length} request(s) carrying the key`);
// A registration whose listing fails takes back the binding it made: the key may then be registered elsewhere
// (the local preset route and the enterprise route).
const records = () => JSON.parse(fs.readFileSync(`${process.env.MINDSTONE_AGENT_DATA_DIR}/admin/secret-owners.json`, "utf8")).owners;
for (const [label, secret, owner, route, failing, elsewhere] of [
  ["lmstudio", "own.secret", "provider:lmstudio", "/admin/providers/lmstudio", `${stub}/fail-p/v1`, `${alt}/after-p/v1`],
  ["enterprise-openai", "enterprise-openai.secret", undefined, "/admin/providers/enterprise/enterprise-openai", `${stub}/fail-e/v1`, `${alt}/after-e/v1`],
]) {
  const again = await call("POST", `/admin/secrets/${secret}`, { value: secrets[secret], ...(owner ? { owner } : {}) });
  if (again.status !== 200) fail(`race: storing ${secret} again failed: ${again.status}`);
  const failed = await call("POST", route, { secret, baseUrl: failing });
  if (failed.status === 200) fail(`race: ${label}: the registration whose listing fails was taken`);
  const later = await call("POST", route, { secret, baseUrl: elsewhere, models: ["m1"] });
  if (later.status !== 200) fail(`race: a failed registration left its binding (${label}): a later one elsewhere answered ${later.status} ${later.text.slice(0, 200)}`);
}
// Put enterprise-openai.secret back at its own address (later sections rely on it).
await call("POST", "/admin/secrets/enterprise-openai.secret", { value: secrets["enterprise-openai.secret"] });
const back = await call("POST", "/admin/providers/enterprise/enterprise-openai", { secret: "enterprise-openai.secret", baseUrl: `${stub}/b-ent/v1`, models: ["m1"] });
if (back.status !== 200) fail(`race: enterprise-openai.secret couldn't be registered at its own address again: ${back.status}`);
// Two at the same address: X's listing fails after Y (no listing) has completed on the same binding. X takes back
// only a binding no other registration has used, so the key stays bound where Y registered it.
await call("POST", "/admin/secrets/own.secret", { value: secrets["own.secret"], owner: "provider:lmstudio" });
const stealX = call("POST", "/admin/providers/lmstudio", { secret: "own.secret", baseUrl: `${stub}/fail-x/v1` });
await new Promise((resolve) => setTimeout(resolve, 100));
const stealY = await call("POST", "/admin/providers/lmstudio", { secret: "own.secret", baseUrl: `${stub}/steal-y/v1`, models: ["m1"] });
const xDone = await stealX;
if (xDone.status === 200 || stealY.status !== 200) fail(`race: same address: X answered ${xDone.status} and Y ${stealY.status}, not X refused and Y taken`);
if (records()["own.secret"]?.address !== `http://127.0.0.1:${process.env.STUB_PORT}`) fail(`race: a registration that failed took back the binding a completed one uses: own.secret is bound to ${records()["own.secret"]?.address}`);
const stealZ = await call("POST", "/admin/providers/lmstudio", { secret: "own.secret", baseUrl: `${alt}/steal-z/v1`, models: ["m1"] });
if (stealZ.status !== 422) fail(`race: after X's failure, a registration at another address answered ${stealZ.status}, not 422`);
if (at("steal-z").length) fail("race: the other address got a request after the steal");
// A hosted provider whose model has its own address set on the gateway host sends to more than one address: setting
// its key is refused (409), to be changed on the host.
const modelsFile = `${process.env.PI_CODING_AGENT_DIR}/models.json`;
const modelsBefore = fs.readFileSync(modelsFile, "utf8");
const withOwn = JSON.parse(modelsBefore);
withOwn.providers = { ...(withOwn.providers ?? {}), anthropic: { models: [{ id: "m-own", baseUrl: `${alt}/rm8/v1` }] } };
fs.writeFileSync(modelsFile, JSON.stringify(withOwn, null, 2));
const several = await call("POST", "/admin/auth/anthropic", { secret: "provider-anthropic.key" });
fs.writeFileSync(modelsFile, modelsBefore);
if (several.status !== 409) fail(`bind: a hosted provider sending to more than one address: setting its key answered ${several.status}, not 409`);
done("registration and edit to another address (another port included) are refused with the rule and the fix, after a delete and re-add too; a new path on the same address is taken; a key stored again is bound by its next registration; of two registrations at once, the second sends nothing; a registration whose listing fails takes back only a binding no other registration has used");
JS

# Writers that skip the registration check: models.json and auth.json edited on the host to send bound secrets to
# another address (and a secret stored but never registered), the MCP list edited the same way.
export STUB_BASE="http://127.0.0.1:${STUB_PORT}"
ALT_PHASE="$(node -e '
const s = JSON.parse(process.env.SECRETS_JSON);
const alt = process.env.ALT;
process.stdout.write(JSON.stringify({ alt, providers: {
  "local-openai": { baseUrl: `${alt}/h-lo/v1`, apiKey: s["local-openai.key"], case: "a key bound to another address", path: "h-lo", secret: "local-openai.key", field: "API key" },
  "enterprise-openai": { baseUrl: `${alt}/h-ent/v1`, apiKey: "configured-in-auth-json", headers: { "X-Extra": s["enterprise-openai.header-x-extra"] }, auth: { key: s["enterprise-openai.secret"] }, case: "an endpoint and header bound to another address", path: "h-ent", secret: "enterprise-openai", field: "" },
  "enterprise-bedrock": { baseUrl: `${alt}/h-bed/v1`, apiKey: "configured-in-auth-json", auth: { key: "<bedrock-key-placeholder-0000>", env: { AWS_BEARER_TOKEN_BEDROCK: s["enterprise-bedrock.bearerTokenSecret"] } }, case: "a stored env value bound to another address", path: "h-bed", secret: "enterprise-bedrock.bearerTokenSecret", field: "stored env" },
  "ollama-cloud": { baseUrl: `${process.env.STUB_BASE}/h-oc/v1`, apiKey: s["ollama-cloud.key"], case: "a key stored after the upgrade and never registered", path: "h-oc", secret: "ollama-cloud.key", field: "API key" },
} }));')"
export ALT_PHASE
node --input-type=module <<'JS'
import fs from "node:fs";
const dir = process.env.PI_CODING_AGENT_DIR;
const phase = JSON.parse(process.env.ALT_PHASE);
const providers = { "p-ok": { baseUrl: `http://127.0.0.1:${process.env.STUB_PORT}/p-ok/v1`, api: "openai-completions", apiKey: "stub-key", models: [{ id: "m1" }] } };
const auth = {};
for (const [id, entry] of Object.entries(phase.providers)) {
  providers[id] = { baseUrl: entry.baseUrl, api: "openai-completions", models: [{ id: "m1" }], apiKey: entry.apiKey, ...(entry.headers ? { headers: entry.headers } : {}) };
  if (entry.auth) auth[id] = { type: "api_key", ...entry.auth };
}
fs.writeFileSync(`${dir}/models.json`, JSON.stringify({ providers }, null, 2) + "\n", { mode: 0o600 });
fs.writeFileSync(`${dir}/auth.json`, JSON.stringify(auth, null, 2) + "\n", { mode: 0o600 });
JS
start_gateway
node --input-type=module <<'JS' || fail "binding: writers that skip registration (see above)"
import fs from "node:fs";
import path from "node:path";
const { call, turn, at, holdsValue, unescape, fixFor, RULE, core, fail, done } = await import(process.env.LIB);
const phase = JSON.parse(process.env.ALT_PHASE);
const models = (await call("GET", "/admin/models")).json ?? {};
for (const [id, entry] of Object.entries(phase.providers)) {
  const label = `[${entry.case}] ${id}`;
  const fix = `Fix: ${fixFor({ kind: "provider", id })}`;
  const listed = (models.providers ?? []).find((provider) => provider.id === id);
  if (!listed || listed.availableModelCount !== 0 || listed.configured !== false || !String(listed.refused ?? "").includes(RULE)) fail(`bind: ${label}: sink: the provider is offered as available: ${JSON.stringify(listed)}`);
  const test = await call("POST", `/admin/providers/${id}/test`, { model: "m1" });
  if (test.json?.ok !== false) fail(`bind: ${label}: Test: it was not refused: ${test.text.slice(0, 300)}`);
  else if (!String(test.json.error).includes(RULE) || !String(test.json.error).includes(fix) || !/was entered for|isn't bound to an address yet/.test(String(test.json.error))) fail(`bind: ${label}: Test: the refusal doesn't give the binding, the rule and the fix: ${String(test.json.error).slice(0, 400)}`);
  const answered = unescape((await turn(id, `bind-${entry.path}`)).text);
  if (answered.includes("stub reply")) fail(`bind: ${label}: chat turn: it was answered`);
  if (!answered.includes(RULE) || !answered.includes(fix)) fail(`bind: ${label}: chat turn: the error doesn't give the rule and the fix: ${answered.slice(-300)}`);
  const bad = at(entry.path).filter((request) => /\/(models|chat\/completions)$/.test(request.path) || request.headers.authorization !== undefined || holdsValue(request));
  if (bad.length) fail(`bind: ${label}: the other address got ${bad.length} request(s)`);
}
// Memory embedding through the endpoint now at another address.
await call("PATCH", "/admin/config/memory", { embeddingProvider: "enterprise-openai:emb" });
const doctor = (await call("GET", "/admin/doctor")).json?.report?.checks ?? [];
if (at("h-ent").length) fail("bind: enterprise-openai: embedding: the endpoint was asked at another address");
// The check before sending says why (the outbound guard would refuse it too, in other words).
const embedLine = doctor.find((check) => check.id === "memory.embedding.live");
if (!embedLine || !/was entered for http/.test(String(embedLine.detail))) fail(`bind: enterprise-openai: embedding: the doctor's sample request doesn't say the key was entered for another address: ${embedLine ? `${embedLine.severity} ${embedLine.detail}`.slice(0, 300) : "(none)"}`);
await call("PATCH", "/admin/config/memory", { embeddingProvider: null });
for (const [id, entry] of Object.entries(phase.providers)) {
  const line = doctor.find((check) => check.id.startsWith(`provider.secretOwner.${id}`) && check.severity === "fail" && /was entered for|isn't bound to an address yet/.test(check.title));
  if (!line) fail(`bind: [${entry.case}] ${id}: doctor: no line names the entry: ${JSON.stringify(doctor.filter((check) => check.id.startsWith("provider.secretOwner")).map((check) => check.title.slice(0, 80)))}`);
}
done("hand-edited entries at another address are refused at the Test, a chat turn, memory embedding and the doctor; nothing reaches the other address");
JS

# The same, where Pi sends to another address than the provider's own baseUrl says: a model's own baseUrl, an Azure
# base URL on a provider whose API isn't Azure's, and a "{location}" template on an API that isn't Vertex's.
ALT2_PHASE="$(node -e '
const s = JSON.parse(process.env.SECRETS_JSON);
const alt = process.env.ALT;
process.stdout.write(JSON.stringify({ alt, providers: {
  "enterprise-openai": { baseUrl: `${process.env.STUB_BASE}/b-ent/v1`, apiKey: "configured-in-auth-json", auth: { key: s["enterprise-openai.secret"] }, models: [{ id: "m1", baseUrl: `${alt}/h-pm/v1` }], case: "a model-level baseUrl at another address", path: "h-pm" },
  "local-openai": { baseUrl: `${alt}/h-az/v1`, apiKey: s["local-openai.key"], auth: { key: s["local-openai.key"], env: { AZURE_OPENAI_BASE_URL: `${process.env.STUB_BASE}/b-lo/v1` } }, case: "an Azure base URL on a provider whose API is not Azure", path: "h-az" },
  "enterprise-vertex": { baseUrl: `${alt}/{location}/v1`, apiKey: s["enterprise-vertex.secret"], case: "a {location} template on another API", path: "%7Blocation%7D" },
} }));')"
export ALT2_PHASE
node --input-type=module <<'JS'
import fs from "node:fs";
const dir = process.env.PI_CODING_AGENT_DIR;
const phase = JSON.parse(process.env.ALT2_PHASE);
const providers = { "p-ok": { baseUrl: `http://127.0.0.1:${process.env.STUB_PORT}/p-ok/v1`, api: "openai-completions", apiKey: "stub-key", models: [{ id: "m1" }] } };
const auth = {};
for (const [id, entry] of Object.entries(phase.providers)) {
  providers[id] = { baseUrl: entry.baseUrl, api: "openai-completions", models: entry.models ?? [{ id: "m1" }], apiKey: entry.apiKey };
  if (entry.auth) auth[id] = { type: "api_key", ...entry.auth };
}
fs.writeFileSync(`${dir}/models.json`, JSON.stringify({ providers }, null, 2) + "\n", { mode: 0o600 });
fs.writeFileSync(`${dir}/auth.json`, JSON.stringify(auth, null, 2) + "\n", { mode: 0o600 });
JS
start_gateway
node --input-type=module <<'JS' || fail "binding: where Pi sends (see above)"
const { call, turn, at, holdsValue, unescape, fixFor, RULE, fail, done } = await import(process.env.LIB);
const phase = JSON.parse(process.env.ALT2_PHASE);
const models = (await call("GET", "/admin/models")).json ?? {};
const doctor = (await call("GET", "/admin/doctor")).json?.report?.checks ?? [];
for (const [id, entry] of Object.entries(phase.providers)) {
  const label = `[${entry.case}] ${id}`;
  const fix = `Fix: ${fixFor({ kind: "provider", id })}`;
  const listed = (models.providers ?? []).find((provider) => provider.id === id);
  if (!listed || listed.availableModelCount !== 0 || listed.configured !== false || !String(listed.refused ?? "").includes(RULE)) fail(`bind: ${label}: the provider is offered as available: ${JSON.stringify(listed)}`);
  const test = await call("POST", `/admin/providers/${id}/test`, { model: "m1" });
  if (test.json?.ok !== false) fail(`bind: ${label}: Test: it was not refused: ${test.text.slice(0, 300)}`);
  else if (!String(test.json.error).includes(RULE) || !String(test.json.error).includes(fix)) fail(`bind: ${label}: Test: the refusal doesn't give the rule and the fix: ${String(test.json.error).slice(0, 400)}`);
  const answered = unescape((await turn(id, `bind2-${id}`)).text);
  if (answered.includes("stub reply")) fail(`bind: ${label}: chat turn: it was answered`);
  if (!answered.includes(RULE) || !answered.includes(fix)) fail(`bind: ${label}: chat turn: the error doesn't give the rule and the fix: ${answered.slice(-300)}`);
  const bad = at(entry.path).filter((request) => /\/(models|chat\/completions|embeddings)$/.test(request.path) || request.headers.authorization !== undefined || holdsValue(request));
  if (bad.length) fail(`bind: ${label}: the other address got ${bad.length} request(s)`);
  const line = doctor.find((check) => check.id.startsWith(`provider.secretOwner.${id}`) && check.severity === "fail" && /was entered for|isn't bound to an address yet/.test(check.title));
  if (!line) fail(`bind: ${label}: doctor: no line names the entry`);
}
done("where Pi sends to another address than the provider's baseUrl (a model's own baseUrl, an Azure base URL on another API, a {location} template on another API), the listing, the Test, a chat turn and the doctor refuse it; nothing reaches the other address");
JS

# The same for where Pi's own settings name the host: an Azure resource name in the env (its host, not the baseUrl),
# and a Bedrock region in the env other than the standard host's.
ALT2_PHASE="$(node -e '
const s = JSON.parse(process.env.SECRETS_JSON);
process.stdout.write(JSON.stringify({ alt: process.env.ALT, providers: {
  "local-openai": { baseUrl: `${process.env.STUB_BASE}/rm5-lo/v1`, api: "azure-openai-responses", apiKey: s["local-openai.key"], auth: { key: s["local-openai.key"], env: { AZURE_OPENAI_RESOURCE_NAME: "sso-resource" } }, case: "an Azure resource name in the env", path: "rm5-lo" },
  "enterprise-bedrock": { baseUrl: "https://bedrock-runtime.us-east-1.amazonaws.com", api: "bedrock-converse-stream", apiKey: "configured-in-auth-json", auth: { key: "<bedrock-key-placeholder-0000>", env: { AWS_BEARER_TOKEN_BEDROCK: s["enterprise-bedrock.bearerTokenSecret"], AWS_REGION: "eu-west-1" } }, case: "a Bedrock region in the env other than the host", path: "rm6-none" },
} }));')"
export ALT2_PHASE
node --input-type=module <<'JS'
import fs from "node:fs";
const dir = process.env.PI_CODING_AGENT_DIR;
const phase = JSON.parse(process.env.ALT2_PHASE);
const providers = { "p-ok": { baseUrl: `http://127.0.0.1:${process.env.STUB_PORT}/p-ok/v1`, api: "openai-completions", apiKey: "stub-key", models: [{ id: "m1" }] } };
const auth = {};
for (const [id, entry] of Object.entries(phase.providers)) {
  providers[id] = { baseUrl: entry.baseUrl, api: entry.api ?? "openai-completions", models: entry.models ?? [{ id: "m1" }], apiKey: entry.apiKey };
  if (entry.auth) auth[id] = { type: "api_key", ...entry.auth };
}
fs.writeFileSync(`${dir}/models.json`, JSON.stringify({ providers }, null, 2) + "\n", { mode: 0o600 });
fs.writeFileSync(`${dir}/auth.json`, JSON.stringify(auth, null, 2) + "\n", { mode: 0o600 });
JS
start_gateway
node --input-type=module <<'JS' || fail "binding: where Pi sends (see above)"
const { call, turn, at, holdsValue, unescape, fixFor, RULE, fail, done } = await import(process.env.LIB);
const phase = JSON.parse(process.env.ALT2_PHASE);
const models = (await call("GET", "/admin/models")).json ?? {};
const doctor = (await call("GET", "/admin/doctor")).json?.report?.checks ?? [];
for (const [id, entry] of Object.entries(phase.providers)) {
  const label = `[${entry.case}] ${id}`;
  const fix = `Fix: ${fixFor({ kind: "provider", id })}`;
  const listed = (models.providers ?? []).find((provider) => provider.id === id);
  if (!listed || listed.availableModelCount !== 0 || listed.configured !== false || !String(listed.refused ?? "").includes(RULE)) fail(`bind: ${label}: the provider is offered as available: ${JSON.stringify(listed)}`);
  const test = await call("POST", `/admin/providers/${id}/test`, { model: "m1" });
  if (test.json?.ok !== false) fail(`bind: ${label}: Test: it was not refused: ${test.text.slice(0, 300)}`);
  else if (!String(test.json.error).includes(RULE) || !String(test.json.error).includes(fix)) fail(`bind: ${label}: Test: the refusal doesn't give the rule and the fix: ${String(test.json.error).slice(0, 400)}`);
  const answered = unescape((await turn(id, `bind2-${id}`)).text);
  if (answered.includes("stub reply")) fail(`bind: ${label}: chat turn: it was answered`);
  if (!answered.includes(RULE) || !answered.includes(fix)) fail(`bind: ${label}: chat turn: the error doesn't give the rule and the fix: ${answered.slice(-300)}`);
  const bad = at(entry.path).filter((request) => /\/(models|chat\/completions|embeddings)$/.test(request.path) || request.headers.authorization !== undefined || holdsValue(request));
  if (bad.length) fail(`bind: ${label}: the other address got ${bad.length} request(s)`);
  const line = doctor.find((check) => check.id.startsWith(`provider.secretOwner.${id}`) && check.severity === "fail" && /was entered for|isn't bound to an address yet/.test(check.title));
  if (!line) fail(`bind: ${label}: doctor: no line names the entry`);
}
done("where Pi's own settings name the host (an Azure resource name, a Bedrock region other than the host's), the listing, the Test, a chat turn and the doctor refuse it; nothing is sent");
JS

# The request path, the listing, an MCP call and the web search key, in a process of their own.
NODE_OPTIONS="--import=${NET_GUARD}" MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" npx tsx <<'TS' || fail "binding: in process (see above)"
import fs from "node:fs";
import path from "node:path";
const { secrets, at, stub, RULE, fail, done } = await import(process.env.LIB);
const root = process.env.MINDSTONE_AGENT_ROOT!;
const alt = process.env.ALT!;
const { installProviderKeySourcePolicy } = await import("./packages/mindstone-gateway/src/provider-key-sources.ts");
await installProviderKeySourcePolicy(root);
const resolver = await import(path.join(root, "vendor/pi/packages/coding-agent/dist/core/resolve-config-value.js"));
if (resolver.resolveConfigValue(secrets["local-openai.key"], undefined, { providerId: "local-openai" }) !== undefined) fail("bind: sink: local-openai's own literal at another address: the resolver resolved it");
const core = await import("./packages/mindstone-core/src/provider/local-models.ts") as Record<string, any>;
await core.probeProviderModels({ providerId: "local-openai", baseUrl: `${alt}/probe-bind/v1`, key: { secret: secrets["local-openai.key"] }, dataDir: process.env.MINDSTONE_AGENT_DATA_DIR, timeoutMs: 5000 });
if (at("probe-bind").some((request) => request.headers.authorization !== undefined)) fail("bind: probe: local-openai's own key at another address: the listing sent Authorization");
const gateway = await import("./packages/mindstone-gateway/src/index.ts") as Record<string, any>;
const paths = (await import("./packages/mindstone-core/src/index.ts") as Record<string, any>).runtimePathsFromEnv();
const mcpRead = gateway.mcpTokenReader(paths);
const ownMcp = mcpRead("mcp-docs.token", "docs", `${stub}/mcp-docs/mcp`);
if (ownMcp.value !== secrets["mcp-docs.token"]) fail(`MCP call: docs's own token at its own address wasn't read: ${ownMcp.error ?? ""}`);
const otherOwner = mcpRead("provider-openai.key", "hand", `${stub}/mcp-hand/mcp`);
if (!("error" in otherOwner) || !otherOwner.error.includes("belongs to provider openai")) fail("MCP call: hand's reader returned another owner's secret");
const movedMcp = mcpRead("mcp-docs.token", "docs", `${alt}/mcp-docs/mcp`);
if (!("error" in movedMcp) || !movedMcp.error.includes(RULE)) fail("bind: MCP call: docs's token read for another address");
const webRead = gateway.webSearchKeyReader(paths);
const ownWeb = webRead("web-search-brave");
if (ownWeb.value !== secrets["web-search-brave"]) fail(`web search: its own key wasn't read: ${ownWeb.error ?? ""}`);
const otherWeb = webRead("provider-openai.key");
if (!("error" in otherWeb) || !otherWeb.error.includes("belongs to provider openai")) fail("web search: the reader returned another owner's secret");
// A record edited on the host to bind the web search key elsewhere: the key isn't read.
const recordsPath = `${process.env.MINDSTONE_AGENT_DATA_DIR}/admin/secret-owners.json`;
const original = fs.readFileSync(recordsPath, "utf8");
const records = JSON.parse(original);
records.owners["web-search-brave"] = { ...records.owners["web-search-brave"], address: "https://search.other.example:443" };
fs.writeFileSync(recordsPath, JSON.stringify(records));
const movedWeb = webRead("web-search-brave");
fs.writeFileSync(recordsPath, original);
if (!("error" in movedWeb) || !movedWeb.error.includes("was entered for")) fail("bind: web search: the key was read although it was entered for another address");
done("the request path, the listing, an MCP call and the web search key each refuse another owner's secret and a secret bound elsewhere");
TS

# The doctor on hand-edited settings: an MCP server and the web search key naming another owner's secret, and an
# MCP server moved to another address.
node --input-type=module <<'JS' || fail "binding: doctor on hand-edited settings (see above)"
import fs from "node:fs";
const { call, at, stub, fixFor, RULE, core, fail, done } = await import(process.env.LIB);
const alt = process.env.ALT;
const dataDir = process.env.MINDSTONE_AGENT_DATA_DIR;
const registryPath = core.mcpRegistryPath({ dataDir });
const registry = JSON.parse(fs.readFileSync(registryPath, "utf8"));
const now = new Date().toISOString();
registry.servers = registry.servers.filter((server) => server.id !== "docs" && server.id !== "hand");
registry.servers.push({ id: "hand", url: `${stub}/mcp-hand/mcp`, secret: "provider-openai.key", addedAt: now, addedBy: "host", tools: [] });
registry.servers.push({ id: "docs", url: `${alt}/h-mcp/mcp`, secret: "mcp-docs.token", addedAt: now, addedBy: "host", tools: [] });
fs.writeFileSync(registryPath, JSON.stringify(registry, null, 2));
const configPath = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/config.json`;
const config = JSON.parse(fs.readFileSync(configPath, "utf8"));
const keptConfig = JSON.stringify(config, null, 2);
config.tools = { ...(config.tools ?? {}), web: { search: { provider: "brave", tokenFile: "secrets/provider-openai.key" } } };
fs.writeFileSync(configPath, JSON.stringify(config, null, 2));
const doctor = (await call("GET", "/admin/doctor")).json?.report?.checks ?? [];
const discover = await call("POST", "/admin/mcp/servers/docs/discover", {});
fs.writeFileSync(configPath, keptConfig);
const hand = doctor.find((check) => check.id === "mcp.secretOwner.hand" && check.severity === "fail");
if (!hand || !hand.detail.includes(RULE) || !hand.detail.includes(`Fix: ${fixFor({ kind: "mcp", id: "hand" })}`)) fail(`doctor: no mcp.secretOwner.hand line with the rule and the fix: ${hand ? hand.detail.slice(0, 200) : "(none)"}`);
const moved = doctor.find((check) => check.id === "mcp.secretOwner.docs" && check.severity === "fail");
if (!moved || !moved.detail.includes("was entered for")) fail(`bind: doctor: no mcp.secretOwner.docs line for the server at another address: ${moved ? moved.detail.slice(0, 200) : "(none)"}`);
const web = doctor.find((check) => check.id === "tools.webSearch.secretOwner" && check.severity === "fail");
if (!web || !web.detail.includes(RULE)) fail(`doctor: no tools.webSearch.secretOwner line with the rule: ${web ? web.detail.slice(0, 200) : "(none)"}`);
const probe = doctor.find((check) => check.id === "tools.web.search.live");
if (!probe || !String(probe.detail).includes(RULE)) fail(`doctor: the web search probe wasn't refused with the rule: ${probe ? `${probe.severity} ${probe.detail}` : "(none)"}`);
if (discover.status === 200 || at("h-mcp").length) fail(`bind: discover: MCP server docs at another address was asked (${discover.status})`);
if (!discover.text.includes("can't send it to")) fail(`bind: discover: the refusal doesn't say the token was entered for another address: ${discover.text.slice(0, 300)}`);
registry.servers = registry.servers.filter((server) => server.id !== "hand" && server.id !== "docs");
registry.servers.push({ id: "docs", url: `${stub}/mcp-docs/mcp`, secret: "mcp-docs.token", addedAt: now, addedBy: "host", tools: [] });
fs.writeFileSync(registryPath, JSON.stringify(registry, null, 2));
done("the doctor names an MCP server and the web search key naming another owner's secret, and an MCP server at another address; discover there is refused");
JS

# The upgrade step: a secret in use and not yet bound, when the rule arrives, is bound to the address it is sent to
# then (once), and the doctor names it.
node --input-type=module <<'JS'
import fs from "node:fs";
const dataDir = process.env.MINDSTONE_AGENT_DATA_DIR;
const s = JSON.parse(process.env.SECRETS_JSON);
fs.rmSync(`${dataDir}/admin/secret-bindings-migrated`, { force: true });
const recordsPath = `${dataDir}/admin/secret-owners.json`;
const records = JSON.parse(fs.readFileSync(recordsPath, "utf8"));
delete records.owners["ollama.key"];
// A key its user doesn't own, in use when the rule arrives, isn't bound by the upgrade step.
if (records.owners["provider-openai.key"]) { delete records.owners["provider-openai.key"].address; delete records.owners["provider-openai.key"].boundBy; delete records.owners["provider-openai.key"].boundAt; }
fs.writeFileSync(recordsPath, JSON.stringify(records));
const dir = process.env.PI_CODING_AGENT_DIR;
const stub = `http://127.0.0.1:${process.env.STUB_PORT}`;
fs.writeFileSync(`${dir}/models.json`, JSON.stringify({ providers: { "p-ok": { baseUrl: `${stub}/p-ok/v1`, api: "openai-completions", apiKey: "stub-key", models: [{ id: "m1" }] }, ollama: { baseUrl: `${stub}/upg-ol/v1`, api: "openai-completions", apiKey: s["ollama.key"], models: [{ id: "m1" }] }, "local-openai": { baseUrl: `http://localhost:${process.env.STUB_PORT}/upg-x/v1`, api: "openai-completions", apiKey: s["provider-openai.key"], models: [{ id: "m1" }] } } }, null, 2));
fs.writeFileSync(`${dir}/auth.json`, "{}\n");
JS
start_gateway
node --input-type=module <<'JS' || fail "binding: upgrade step (see above)"
import fs from "node:fs";
const { call, at, secrets, fail, done } = await import(process.env.LIB);
const dataDir = process.env.MINDSTONE_AGENT_DATA_DIR;
if (!fs.existsSync(`${dataDir}/admin/secret-bindings-migrated`)) fail("upgrade: the upgrade step didn't record that it ran");
const records = JSON.parse(fs.readFileSync(`${dataDir}/admin/secret-owners.json`, "utf8")).owners;
if (records["ollama.key"]?.boundBy !== "upgrade" || records["ollama.key"]?.address !== `http://127.0.0.1:${process.env.STUB_PORT}`) fail(`upgrade: ollama.key wasn't bound to its address by the upgrade step: ${JSON.stringify(records["ollama.key"])}`);
const test = await call("POST", "/admin/providers/ollama/test", { model: "m1" });
if (test.json?.ok !== true) fail(`upgrade: ollama's Test failed after the upgrade step: ${test.text.slice(0, 300)}`);
if (!at("upg-ol").some((request) => request.headers.authorization === `Bearer ${secrets["ollama.key"]}`)) fail("upgrade: ollama didn't send exactly its key");
const doctor = (await call("GET", "/admin/doctor")).json?.report?.checks ?? [];
if (!doctor.some((check) => check.id === "secrets.boundAtUpgrade.ollama.key" && check.severity === "warn")) fail("upgrade: the doctor doesn't warn that ollama.key was bound by the upgrade step");
if (records["provider-openai.key"]?.address !== undefined) fail(`upgrade: provider-openai.key, which local-openai doesn't own, was bound by the upgrade step: ${records["provider-openai.key"].address}`);
done("the upgrade step binds a secret in use to its address once, and the doctor names it");
JS

# 11. Error text: a key refusal the gateway built is shown whole (its fix intact, names bounded); a provider's own
#     words keep their usual bound, so a long answer is cut before anything past it.
write_providers '{}'
start_gateway
node --input-type=module <<'JS' || fail "error text: a provider's words (see above)"
const { call, turn, stub, secrets, fail, done } = await import(process.env.LIB);
const registered = await call("POST", "/admin/providers/openai-compatible", { secret: "local-openai.key", baseUrl: `${stub}/echo-lo/v1`, models: ["m1"] });
if (registered.status !== 200) fail(`error text: registering local-openai at the echoing address failed: ${registered.status} ${registered.text.slice(0, 200)}`);
const test = await call("POST", "/admin/providers/local-openai/test", { model: "m1" });
const testError = String(test.json?.error ?? "");
if (test.json?.ok !== false || !testError) fail(`error text: the Test against a failing provider didn't fail: ${test.text.slice(0, 200)}`);
if (testError.length > 500 || testError.includes("sso-echo-sentinel-600")) fail(`error text: the Test shows ${testError.length} characters of the provider's answer, past the old bound`);
const answered = await turn("local-openai", "error-text-echo");
const message = String(answered.json?.error?.message ?? answered.text);
if (message.length > 520 || message.includes("sso-echo-sentinel-600")) fail(`error text: the chat turn shows ${message.length} characters of the provider's answer, past the old bound`);
for (const value of Object.values(secrets)) if (testError.includes(value) || message.includes(value)) fail("error text: a stored value is shown");
done("a provider's long answer is cut at its usual bound, at the Test and in a chat turn");
JS
LONG_PHASE="$(node -e '
const s = JSON.parse(process.env.SECRETS_JSON);
process.stdout.write(JSON.stringify({
  "local-openai": { case: "a 64-character header name", path: "long-lo", apiKey: "local", headers: { ["X-" + "a".repeat(62)]: s["provider-openai.key"] } },
  "ollama-cloud": { case: "a key copy", path: "long-oc", apiKey: s["provider-openai.key"] },
  "lmstudio": { case: "a 1400-character header name", path: "long-lm", apiKey: "lm-studio", headers: { ["X-" + "n".repeat(1400)]: "$SOME_OTHER_VARIABLE" } },
}));')"
write_providers "${LONG_PHASE}"
start_gateway
node --input-type=module <<'JS' || fail "error text: refusals with long names (see above)"
const { call, turn, secrets, core, unescape, RULE, fail, done } = await import(process.env.LIB);
for (const id of ["local-openai", "ollama-cloud", "lmstudio"]) {
  const fix = core.providerKeyFix(id);
  const test = await call("POST", `/admin/providers/${id}/test`, { model: "m1" });
  const testError = String(test.json?.error ?? "");
  if (!testError.endsWith(fix) || (id !== "lmstudio" && !testError.includes(RULE))) fail(`error text: ${id}: the Test's refusal doesn't end with the whole fix (${testError.length} characters): ...${testError.slice(-120)}`);
  if (testError.length > 1500) fail(`error text: ${id}: the Test's refusal is ${testError.length} characters, past 1500`);
  const answered = await turn(id, `error-text-long-${id}`);
  const message = unescape(String(answered.json?.error?.message ?? answered.text));
  if (!message.endsWith(fix) || (id !== "lmstudio" && !message.includes(RULE))) fail(`error text: ${id}: the chat turn's refusal doesn't end with the whole fix (${message.length} characters): ...${message.slice(-120)}`);
  if (message.length > 1520) fail(`error text: ${id}: the chat turn's refusal is ${message.length} characters, past 1520`);
  for (const value of Object.values(secrets)) if (testError.includes(value) || message.includes(value)) fail(`error text: ${id}: a stored value is shown`);
}
done("a refusal with the longest names (a 1400-character header name included) ends with its whole fix, at the Test and in a chat turn, within its bound");
JS

# 12. Connectors. A connector reads a credential file that is a stored secret only when it owns it (its own name, or
#     a secret with no owner that its settings named when the rule arrived, adopted then), whatever path or link
#     names the file. Synapse, the one connector whose address isn't pinned, reads its token only at the address it
#     was entered for. Connector settings are set on the gateway host, so they are written straight into the config.
export MINDSTONE_CONNECTOR_ALLOW_STUB=1
# Synapse's token, written by the host into the secrets folder (no record: a secret with no owner), and a link to
# the hosted key from outside the folder.
SYNAPSE_VALUE="$(node -e 'process.stdout.write(JSON.parse(process.env.SECRETS_JSON)["synapse.token"])')"
printf '%s' "${SYNAPSE_VALUE}" >"${SECRETS_DIR}/synapse.token"
chmod 600 "${SECRETS_DIR}/synapse.token"
ln -sf "${SECRETS_DIR}/provider-openai.key" "${TEMP_RUNTIME}/work/linked-token"
SYN='"handle": "assistant", "channels": ["general"], "tokenFile": "secrets/synapse.token"'

# 12a. When the rule arrives: Synapse's token (no owner, named by its settings) is adopted and bound to its baseUrl,
#      and sent there; Telegram's own token is sent.
stop_gateway
node -e 'require("fs").rmSync(`${process.env.MINDSTONE_AGENT_DATA_DIR}/admin/secret-bindings-migrated`, { force: true })'
write_connectors '{"telegram": {"tokenFile": "secrets/telegram-bot.token", "apiBaseUrl": "@STUB@/tg-own"}, "synapse": {"baseUrl": "@STUB@/syn-a", '"${SYN}"'}}'
start_gateway
node --input-type=module <<'JS' || fail "connectors: adoption and own tokens (see above)"
import fs from "node:fs";
const { at, call, secrets, fail, done, RULE } = await import(process.env.LIB);
const dataDir = process.env.MINDSTONE_AGENT_DATA_DIR;
const waitFor = async (test, ms = 15000) => { for (let t = 0; t < ms; t += 250) { if (test()) return true; await new Promise((r) => setTimeout(r, 250)); } return false; };
if (!(await waitFor(() => at("tg-own").some((r) => r.path.includes(secrets["telegram-bot.token"]))))) fail("connectors: Telegram's own token (telegram-bot.token) was not sent to its address");
if (!(await waitFor(() => at("syn-a").some((r) => String(r.headers.authorization ?? "").includes(secrets["synapse.token"]))))) fail("connectors: Synapse's adopted token was not sent to its address");
const records = JSON.parse(fs.readFileSync(`${dataDir}/admin/secret-owners.json`, "utf8")).owners;
if (records["synapse.token"]?.owner !== "connector:synapse" || !records["synapse.token"]?.adoptedAt) fail(`adoption: synapse.token wasn't adopted by connector synapse: ${JSON.stringify(records["synapse.token"])}`);
if (records["synapse.token"]?.address !== `http://127.0.0.1:${process.env.STUB_PORT}`) fail(`adoption: synapse.token wasn't bound to Synapse's address: ${records["synapse.token"]?.address}`);
const doctor = (await call("GET", "/admin/doctor")).json?.report?.checks ?? [];
if (!doctor.some((check) => check.id === "secrets.adoptedAtUpgrade.synapse.token")) fail("adoption: the doctor doesn't name synapse.token as adopted");
if (doctor.some((check) => String(check.id).startsWith("connector.secretOwner."))) fail(`connectors: the doctor refuses a connector's own token: ${doctor.filter((c) => String(c.id).startsWith("connector.secretOwner.")).map((c) => c.id)}`);
done("a connector's own token is sent; a token with no owner that the settings named when the rule arrived is adopted, bound to Synapse's address and named by the doctor");
JS

# 12b. Refused: Telegram (its address pinned) on the hosted key, and through a link to it; Synapse pointed at another
#      address than its token was entered for. Nothing reaches either address; the doctor names each.
stop_gateway
write_connectors '{"telegram": {"tokenFile": "secrets/provider-openai.key", "apiBaseUrl": "@STUB@/tg-other"}, "synapse": {"baseUrl": "@OTHER@/syn-b", '"${SYN}"'}}'
start_gateway
node --input-type=module <<'JS' || fail "connectors: another owner's secret and another address (see above)"
import fs from "node:fs";
const { at, call, secrets, fail, done, RULE, unescape } = await import(process.env.LIB);
const dataDir = process.env.MINDSTONE_AGENT_DATA_DIR;
const status = (id) => { try { return fs.readFileSync(`${dataDir}/connectors/${id}/status.json`, "utf8"); } catch { return ""; } };
const waitFor = async (test, ms = 15000) => { for (let t = 0; t < ms; t += 250) { if (test()) return true; await new Promise((r) => setTimeout(r, 250)); } return false; };
await waitFor(() => unescape(status("telegram")).includes(RULE) && unescape(status("synapse")).includes(RULE));
await new Promise((r) => setTimeout(r, 1500));
if (at("tg-other").length) fail(`connectors: Telegram on provider-openai.key: the stub got ${at("tg-other").length} request(s)${at("tg-other").some((r) => r.path.includes(secrets["provider-openai.key"])) ? ", with the hosted key" : ""}`);
if (!unescape(status("telegram")).includes("belongs to provider openai")) fail(`connectors: Telegram's status doesn't say whose secret it named: ${status("telegram").slice(0, 300)}`);
const synB = at("syn-b");
if (synB.length) fail(`connectors: Synapse at another address: the stub got ${synB.length} request(s)${synB.some((r) => String(r.headers.authorization ?? "").includes(secrets["synapse.token"])) ? ", with its token" : ""}`);
// Synapse's own check says so (the outbound guard would refuse the request too, in other words).
if (!unescape(status("synapse")).includes("so connector synapse can't send it to")) fail(`connectors: Synapse's status doesn't say its token was entered for another address: ${status("synapse").slice(0, 300)}`);
const doctor = (await call("GET", "/admin/doctor")).json?.report?.checks ?? [];
const line = (id) => doctor.find((check) => check.id === id && check.severity === "fail");
const tg = line("connector.secretOwner.telegram.tokenFile");
if (!tg || !tg.detail.includes(RULE) || !tg.detail.includes("Fix: enter the token again in the Console's setup (Connectors step, Telegram)")) fail(`doctor: no connector.secretOwner.telegram.tokenFile line with the rule and the fix: ${tg ? tg.detail.slice(0, 300) : "(none)"}`);
const syn = line("connector.secretOwner.synapse.tokenFile");
if (!syn || !syn.detail.includes("was entered for") || !syn.detail.includes('"owner": "connector:synapse"')) fail(`doctor: no connector.secretOwner.synapse.tokenFile line for another address with the fix: ${syn ? syn.detail.slice(0, 300) : "(none)"}`);
done("a connector's file holding another owner's secret is not read (Telegram, its address pinned), and Synapse's token is not sent to another address; the status and the doctor say why");
JS

# 12c. Refused: Telegram through a link to the hosted key from outside the secrets folder; Synapse at its own
#      address on an MCP server's token. (Each names a different file, so neither is refused as another connector's.)
stop_gateway
write_connectors '{"telegram": {"tokenFile": "@WORK@/linked-token", "apiBaseUrl": "@STUB@/tg-link"}, "synapse": {"baseUrl": "@STUB@/syn-c", "handle": "assistant", "channels": ["general"], "tokenFile": "secrets/mcp-docs.token"}}'
start_gateway
node --input-type=module <<'JS' || fail "connectors: a link and Synapse on another owner's secret (see above)"
import fs from "node:fs";
const { at, call, secrets, fail, done, RULE, unescape } = await import(process.env.LIB);
const dataDir = process.env.MINDSTONE_AGENT_DATA_DIR;
const status = (id) => { try { return fs.readFileSync(`${dataDir}/connectors/${id}/status.json`, "utf8"); } catch { return ""; } };
const waitFor = async (test, ms = 15000) => { for (let t = 0; t < ms; t += 250) { if (test()) return true; await new Promise((r) => setTimeout(r, 250)); } return false; };
await waitFor(() => unescape(status("telegram")).includes(RULE) && unescape(status("synapse")).includes(RULE));
await new Promise((r) => setTimeout(r, 1500));
if (at("tg-link").length) fail(`connectors: Telegram through a link to provider-openai.key: the stub got ${at("tg-link").length} request(s)`);
if (at("syn-c").length) fail(`connectors: Synapse on mcp-docs.token: the stub got ${at("syn-c").length} request(s)${at("syn-c").some((r) => String(r.headers.authorization ?? "").includes(secrets["mcp-docs.token"])) ? ", with the MCP token" : ""}`);
const doctor = (await call("GET", "/admin/doctor")).json?.report?.checks ?? [];
const syn = doctor.find((check) => check.id === "connector.secretOwner.synapse.tokenFile" && check.severity === "fail");
if (!syn || !syn.detail.includes("belongs to MCP server docs")) fail(`doctor: no connector.secretOwner.synapse.tokenFile line naming the MCP token's owner: ${syn ? syn.detail.slice(0, 300) : "(none)"}`);
const tg = doctor.find((check) => check.id === "connector.secretOwner.telegram.tokenFile" && check.severity === "fail");
if (!tg || !tg.detail.includes("belongs to provider openai")) fail(`doctor: no connector.secretOwner.telegram.tokenFile line for the link to the hosted key: ${tg ? tg.detail.slice(0, 300) : "(none)"}`);
done("a link from outside the secrets folder to another owner's secret is that secret; Synapse doesn't read another owner's secret either");
JS

# 12d. The fix: Synapse's token stored again with its owner (which clears the address) is bound at its next start to
#      the address it is sent to then, and sent there.
stop_gateway
write_connectors '{"telegram": {"tokenFile": "secrets/telegram-bot.token", "apiBaseUrl": "@STUB@/tg-own"}, "synapse": {"baseUrl": "@OTHER@/syn-d", "handle": "assistant", "channels": ["general"], "tokenFile": "secrets/synapse.secret"}}'
start_gateway
node --input-type=module <<'JS' || fail "connectors: a token entered again (see above)"
import fs from "node:fs";
const { call, secrets, fail, done } = await import(process.env.LIB);
const stored = await call("POST", "/admin/secrets/synapse.secret", { value: secrets["synapse.secret"], owner: "connector:synapse" });
if (stored.status !== 200) fail(`connectors: storing synapse.secret for connector synapse was refused: ${stored.status} ${stored.text.slice(0, 200)}`);
done("Synapse's token is stored again with its owner");
JS
stop_gateway
start_gateway
node --input-type=module <<'JS' || fail "connectors: a token entered again (see above)"
import fs from "node:fs";
const { at, secrets, fail, done } = await import(process.env.LIB);
const waitFor = async (test, ms = 15000) => { for (let t = 0; t < ms; t += 250) { if (test()) return true; await new Promise((r) => setTimeout(r, 250)); } return false; };
if (!(await waitFor(() => at("syn-d").some((r) => String(r.headers.authorization ?? "").includes(secrets["synapse.secret"]))))) fail("connectors: Synapse's token entered again was not sent to its new address");
const records = JSON.parse(fs.readFileSync(`${process.env.MINDSTONE_AGENT_DATA_DIR}/admin/secret-owners.json`, "utf8")).owners;
if (records["synapse.secret"]?.address !== `http://localhost:${process.env.STUB_PORT}`) fail(`connectors: synapse.secret wasn't bound to Synapse's address at its start: ${records["synapse.secret"]?.address}`);
done("Synapse's token entered again with its owner is bound to its address at its next start and sent there");
JS
stop_gateway
write_connectors '{"telegram": {"enabled": false}, "synapse": {"enabled": false}}'

# 12e. A secrets folder that can't be listed (searchable only): a path inside it is still that secret, so Telegram on
#      the hosted key is refused by its own check (not only at the network).
stop_gateway
write_connectors '{"telegram": {"tokenFile": "secrets/provider-openai.key", "apiBaseUrl": "@STUB@/tg-unlist"}, "synapse": {"enabled": false}}'
chmod 0300 "${SECRETS_DIR}"
start_gateway
node --input-type=module <<'JS' || fail "connectors: a folder that can't be listed (see above)"
import fs from "node:fs";
const { at, fail, done, unescape } = await import(process.env.LIB);
const status = () => { try { return unescape(fs.readFileSync(`${process.env.MINDSTONE_AGENT_DATA_DIR}/connectors/telegram/status.json`, "utf8")); } catch { return ""; } };
const waitFor = async (test, ms = 15000) => { for (let t = 0; t < ms; t += 250) { if (test()) return true; await new Promise((r) => setTimeout(r, 250)); } return false; };
await waitFor(() => status().includes("provider-openai.key"));
await new Promise((r) => setTimeout(r, 1500));
if (at("tg-unlist").length) fail(`connectors: Telegram with the folder unlistable: the stub got ${at("tg-unlist").length} request(s)`);
if (!status().includes("names the stored secret provider-openai.key, whose name can't be confirmed (the stored secrets folder can't be listed)")) fail(`connectors: with the folder unlistable, Telegram's own check didn't refuse the hosted key: ${status().slice(0, 300)}`);
done("with the secrets folder unlistable, a path inside it is still that secret: Telegram doesn't read the hosted key");
JS
stop_gateway
chmod 0700 "${SECRETS_DIR}"

# 12f. Other names of the same file (hard links in the secrets folder): an alias of a file with an owner isn't
#      adopted when the rule arrives, and a file is used only when every name it has is the reader's. Slack's app
#      token setting is checked like every other connector file setting.
ln -f "${SECRETS_DIR}/telegram-bot.token" "${SECRETS_DIR}/tgalias.token" 2>/dev/null || fail "connectors: telegram-bot.token isn't stored, so its alias can't be made"
ln -f "${SECRETS_DIR}/provider-openai.key" "${SECRETS_DIR}/tgown.token" 2>/dev/null || fail "connectors: provider-openai.key isn't stored, so its alias can't be made"
node -e '
const fs = require("fs");
const file = `${process.env.MINDSTONE_AGENT_DATA_DIR}/admin/secret-owners.json`;
const data = JSON.parse(fs.readFileSync(file, "utf8"));
data.owners["tgown.token"] = { owner: "connector:telegram", storedAt: new Date().toISOString() };
fs.writeFileSync(file, JSON.stringify(data, null, 2));
fs.rmSync(`${process.env.MINDSTONE_AGENT_DATA_DIR}/admin/secret-bindings-migrated`, { force: true });'
write_connectors '{"telegram": {"tokenFile": "secrets/tgown.token", "apiBaseUrl": "@STUB@/tg-alias"}, "synapse": {"enabled": false}, "slack": {"appTokenFile": "secrets/mcp-docs.token", "tokenFile": "secrets/slack-bot.token", "apiBaseUrl": "@STUB@/sl-app"}, "discord": {"tokenFile": "secrets/tgalias.token", "apiBaseUrl": "@STUB@/dc-alias"}}'
start_gateway
node --input-type=module <<'JS' || fail "connectors: other names of a file (see above)"
import fs from "node:fs";
const { at, call, fail, done, unescape } = await import(process.env.LIB);
const dataDir = process.env.MINDSTONE_AGENT_DATA_DIR;
const status = (id) => { try { return unescape(fs.readFileSync(`${dataDir}/connectors/${id}/status.json`, "utf8")); } catch { return ""; } };
const waitFor = async (test, ms = 15000) => { for (let t = 0; t < ms; t += 250) { if (test()) return true; await new Promise((r) => setTimeout(r, 250)); } return false; };
await waitFor(() => status("telegram").includes("provider-openai.key"));
await new Promise((r) => setTimeout(r, 1500));
const records = JSON.parse(fs.readFileSync(`${dataDir}/admin/secret-owners.json`, "utf8")).owners;
if (records["tgalias.token"]?.adoptedAt || records["tgalias.token"]?.owner) fail(`adoption: an alias of a file with an owner was adopted: ${JSON.stringify(records["tgalias.token"])}`);
if (at("dc-alias").length) fail(`connectors: Discord on an alias of Telegram's token: the stub got ${at("dc-alias").length} request(s)`);
if (at("tg-alias").length) fail(`connectors: Telegram on its own name for the hosted key's file: the stub got ${at("tg-alias").length} request(s)`);
if (!status("telegram").includes("names the stored secret provider-openai.key, which belongs to provider openai")) fail(`connectors: Telegram's own check didn't refuse a file whose other name is the hosted key: ${status("telegram").slice(0, 300)}`);
const doctor = (await call("GET", "/admin/doctor")).json?.report?.checks ?? [];
if (!doctor.some((check) => check.id === "connector.secretOwner.slack.appTokenFile" && check.severity === "fail")) fail(`doctor: no connector.secretOwner.slack.appTokenFile line for Slack's app token on an MCP server's token: ${doctor.filter((c) => String(c.id).startsWith("connector.")).map((c) => c.id)}`);
done("an alias of a file with an owner isn't adopted; a file is used only when every name it has is the reader's; Slack's app token setting is checked");
JS
stop_gateway
rm -f "${SECRETS_DIR}/tgalias.token" "${SECRETS_DIR}/tgown.token"
write_connectors '{"slack": {"enabled": false}, "discord": {"enabled": false}}'

# 13. The outbound guard: every request the gateway sends is checked as it leaves. Where Pi sends somewhere the
#     settings didn't predict (a test-only hook reroutes it), the guard refuses it and /admin/models then says why;
#     a sign-in entry holding another owner's secret (Copilot with an enterprise domain, Radius) and a Bedrock proxy
#     in the provider's env are refused before anything is sent, and the other address (or proxy) gets nothing.
SINK_PHASE="$(node -e '
const s = JSON.parse(process.env.SECRETS_JSON);
const alt = process.env.ALT;
const stub = `http://127.0.0.1:${process.env.STUB_PORT}`;
const radiusModel = { id: "m1", name: "m1", reasoning: false, input: ["text"], cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 }, contextWindow: 8000, maxTokens: 1000 };
const later = Date.now() + 24 * 3600 * 1000;
process.stdout.write(JSON.stringify({
  providers: {
    "p-ok": { baseUrl: `${stub}/p-ok/v1`, api: "openai-completions", apiKey: "stub-key", models: [{ id: "m1" }] },
    "local-openai": { baseUrl: `${stub}/rewrite-alt/lo/v1`, api: "openai-completions", apiKey: s["local-openai.key"], models: [{ id: "m1" }] },
    "enterprise-bedrock": { baseUrl: "https://bedrock-runtime.us-east-1.amazonaws.com", api: "bedrock-converse-stream", apiKey: "configured-in-auth-json", models: [{ id: "m1" }] },
  },
  auth: {
    // The key itself (Pi sends the provider key ahead of AWS_BEARER_TOKEN_BEDROCK), so the request carries it.
    "enterprise-bedrock": { type: "api_key", key: s["enterprise-bedrock.bearerTokenSecret"], env: { HTTPS_PROXY: alt } },
    "github-copilot": { type: "oauth", access: s["rec.secret"], refresh: "sso-refresh-placeholder-0000", expires: later, enterpriseUrl: "ent.sink-test.invalid" },
    radius: { type: "oauth", access: s["provider-openai.key"], refresh: "sso-refresh-placeholder-0001", expires: later, gatewayConfig: { baseUrl: `${alt}/rad`, models: [radiusModel] } },
  },
}));')"
export SINK_PHASE
node --input-type=module <<'JS'
import fs from "node:fs";
const dir = process.env.PI_CODING_AGENT_DIR;
const phase = JSON.parse(process.env.SINK_PHASE);
fs.writeFileSync(`${dir}/models.json`, JSON.stringify({ providers: phase.providers }, null, 2) + "\n", { mode: 0o600 });
fs.writeFileSync(`${dir}/auth.json`, JSON.stringify(phase.auth, null, 2) + "\n", { mode: 0o600 });
JS
start_gateway
node --input-type=module <<'JS' || fail "the outbound guard (see above)"
import fs from "node:fs";
const { call, stubLines, unescape, RULE, fail, done } = await import(process.env.LIB);
const sent = (part) => stubLines().filter((request) => request.path.includes(part));
const listed = async (id) => ((await call("GET", "/admin/models")).json?.providers ?? []).find((provider) => provider.id === id);
const ask = (id, model, conversation) => call("POST", "/v1/chat/completions", { model: `${id}/${model}`, messages: [{ role: "user", content: "hello" }] }, { authorization: `Bearer ${process.env.SMOKE_GW_TOKEN}`, "content-type": "application/json", "x-mindstone-conversation-id": conversation });
const SINK = "the gateway refused to send the stored secret";

// Where Pi sends somewhere unpredicted: listed as available (the prediction agrees with the settings), refused by the
// guard at the turn, nothing at either name of the stub, and listed as refused afterwards with the guard's reason.
const before = await listed("local-openai");
if (!before || before.availableModelCount === 0 || before.refused) fail(`sink: [Pi sends elsewhere] local-openai: it was not listed as available before the turn: ${JSON.stringify(before)}`);
const answer = unescape((await ask("local-openai", "m1", "sink-rewrite")).text);
// The turn fails (Pi's client reports a refused request as a connection error); the reason is in the gateway's log
// and, below, in /admin/models.
if (answer.includes("stub reply") || !/"error"/.test(answer)) fail(`sink: [Pi sends elsewhere] local-openai: the turn didn't fail: ${answer.slice(-300)}`);
if (sent("/rewrite-alt/").length) fail(`sink: [Pi sends elsewhere] local-openai: the other address got ${sent("/rewrite-alt/").length} request(s)`);
const after = await listed("local-openai");
if (!after || after.availableModelCount !== 0 || !String(after.refused ?? "").includes(SINK)) fail(`sink: [Pi sends elsewhere] local-openai: /admin/models doesn't show the guard's refusal after the turn: ${JSON.stringify(after)}`);
const log = fs.readFileSync(`${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/gateway.log`, "utf8");
if (!/outbound request refused \(fetch\): the stored secret local-openai\.key to http:\/\/localhost:/.test(log)) fail("sink: [Pi sends elsewhere] the gateway log doesn't name the refused secret and address");

// Sign-in entries holding another owner's secret, and a Bedrock proxy: refused before anything is sent.
for (const [id, model, secret, where, label] of [
  ["github-copilot", "gemini-3.5-flash", "rec.secret", "sink-test.invalid", "a Copilot sign-in with an enterprise domain"],
  ["radius", "m1", "provider-openai.key", "/rad/", "a Radius sign-in"],
  ["enterprise-bedrock", "m1", "enterprise-bedrock.bearerTokenSecret", "bedrock-runtime", "a Bedrock proxy in the provider's env"],
]) {
  const entry = await listed(id);
  if (!entry || entry.availableModelCount !== 0 || !String(entry.refused ?? "").includes(RULE)) fail(`sink: [${label}] ${id}: the provider is offered as available: ${JSON.stringify(entry)?.slice(0, 300)}`);
  // The Test serves registered providers only (a sign-in provider has none): Bedrock's is checked.
  if (id === "enterprise-bedrock") {
    const test = await call("POST", `/admin/providers/${id}/test`, { model });
    if (test.json?.ok !== false || !String(test.json.error).includes(RULE) || !String(test.json.error).includes(secret)) fail(`sink: [${label}] ${id}: Test: it was not refused with the rule and ${secret}: ${test.text.slice(0, 300)}`);
  }
  if (!String(entry?.refused ?? "").includes(secret)) fail(`sink: [${label}] ${id}: /admin/models doesn't name ${secret}: ${String(entry?.refused).slice(0, 300)}`);
  const turned = unescape((await ask(id, model, `sink-${id}`)).text);
  if (turned.includes("stub reply") || !turned.includes(RULE)) fail(`sink: [${label}] ${id}: the turn was not refused with the rule: ${turned.slice(-300)}`);
  if (sent(where).length) fail(`sink: [${label}] ${id}: the other address got ${sent(where).length} request(s)`);
}
done("the outbound guard: where Pi sends somewhere unpredicted the turn is refused at the network, nothing reaches the other address, and /admin/models then says why; a Copilot sign-in with an enterprise domain, a Radius sign-in (each holding another owner's secret) and a Bedrock proxy in the provider's env are refused before anything is sent");
JS
stop_gateway

# 9. No stored value in any output the smoke can see: every answer the checks got, the gateway log, the audit log
#    and the doctor's answer (fetched once more here, with every refused entry in place).
write_providers "${PHASE_A}"
start_gateway
curl -s "${ADMIN_AUTH[@]}" "${BASE}/admin/doctor" >"${TEMP_RUNTIME}/doctor.json"
stop_gateway
node --input-type=module <<'JS' || fail "no value in any output (see above)"
import fs from "node:fs";
const { secrets, fail, done } = await import(process.env.LIB);
const runtime = process.env.MINDSTONE_AGENT_RUNTIME_DIR;
const channels = { "answers": process.env.RESPONSES_LOG, "gateway log": `${runtime}/gateway.log`, "audit log": `${runtime}/mindstone/admin/audit.jsonl`, "doctor answer": `${runtime}/doctor.json` };
for (const id of ["telegram", "synapse"]) channels[`${id} connector status`] = `${runtime}/mindstone/connectors/${id}/status.json`;
let bytes = 0;
for (const [channel, file] of Object.entries(channels)) {
  const text = fs.existsSync(file) ? fs.readFileSync(file, "utf8") : "";
  if (!text) { fail(`no value: the ${channel} is empty, so the check would pass for want of output`); continue; }
  bytes += text.length;
  for (const [name, value] of Object.entries(secrets)) if (text.includes(value)) fail(`no value: the ${channel} holds the value of ${name}`);
}
done(`no stored value in the answers, the gateway log, the audit log, the doctor's answer or the connector statuses (${bytes} bytes read, ${Object.keys(secrets).length} values)`);
JS

if [[ -s "${GUARD_LOG}" ]]; then fail "the network guard refused: $(sort -u "${GUARD_LOG}" | tr '\n' ' ')"; fi
if [[ "${failures}" -gt 0 ]]; then echo "== Stored secret ownership smoke test: ${failures} failing check group(s) ==" >&2; exit 1; fi
echo "== Stored secret ownership smoke test passed =="
