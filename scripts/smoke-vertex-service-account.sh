#!/usr/bin/env bash
# Vertex service account smoke (#717): a Vertex endpoint registered through the admin API is used end to end, through
# Pi, the way the gateway writes it (models.json, auth.json and the key file), not a stand-in.
#   V1  register Vertex with a service account key: 200, the key bound to the location's own host
#   V2  a chat turn: 200; the token request is signed by that service account, and the Vertex request goes to the
#       location's host with that service account's token (on main this was refused before anything was sent: the
#       rule read models.json's marker as an express-mode key and expected Google's global host)
#   V3  the provider Test: the same
#   V4  the address the stored secret ownership rule works out at use is the one the registration bound
#   V5  register Vertex with an API key (GOOGLE_CLOUD_LOCATION is us-central1 in the gateway's environment, so only
#       the key makes the address global): bound to Google's global host, which is also where the rule looks at use;
#       a turn passes the rule and Pi sends it to the global host with the key. A keyed request can't reach the stub:
#       the gateway's outbound guard sees the stub's address, where the key isn't bound, and stops it, as it must. So
#       V5 checks the rule let the turn through, Pi asked for aiplatform.googleapis.com, and the outbound guard, not
#       the rule, stopped it, with nothing sent
#   V7  an install upgraded to 0.3.14-beta with a service account registration: its secret bound to the global host
#       by the upgrade step (`boundBy: "upgrade"`). After a restart the binding is at the location's host and a turn
#       is signed and sent as in V2 (without the move every turn would be refused)
#   V8 to V11, the move's guards, on copies of this install as the gateway wrote it (models.json, auth.json, the key
#       file, the stored secrets and their records), each copy set to 0.3.14-beta's upgrade state and changed in one
#       place, then the move run on it in process:
#   V8  unchanged: the binding moves to the location's host (the control the other three differ from)
#   V9  the binding was made by a registration, not the upgrade step: it stays
#   V12 another owner's stored secret with the same value, bound to the global host by the upgrade step: it stays
#       (the provider's own copy still moves)
#   V13 models.json gives the provider a second model at another Vertex host, so it sends to two addresses: nothing
#       moves (V12 and V13 run before V10)
#   V10 models.json holds the placeholder, not the marker, so the old order didn't give the global host: it stays
#   V11 auth.json's location is hand-edited to one that puts the address off Google, on a host that starts like a
#       Vertex one (us-central1-aiplatform.googleapis.com.evil.example): it stays
#   V6  nothing else left the box (every other address is refused by the network guard); checked last
# Google's token endpoint and Vertex are answered by a local stub through a network guard loaded into the gateway;
# every other address that isn't loopback is refused. The service accounts are throwaway: fresh RSA keys made here, a
# fake project. No live model or provider calls. SMOKE_KEEP_GOING=1 reports every failing check; the run still exits
# non-zero.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-vertex-sa-smoke.XXXXXX")"
TEMP_RUNTIME="$(cd "${TEMP_RUNTIME}" && pwd -P)"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 74))"
STUB_PORT="$((SMOKE_PORT_BASE + 75))"
cleanup() {
  # scripts/start-gateway.sh execs node, so its PID is the gateway's.
  if [[ -n "${gateway_pid:-}" ]]; then kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; fi
  if [[ -n "${stub_pid:-}" ]]; then kill "${stub_pid}" >/dev/null 2>&1 || true; wait "${stub_pid}" >/dev/null 2>&1 || true; fi
  # SMOKE_KEEP_LOGS=<folder> keeps the stub's, the guard's and the gateway's logs there.
  if [[ -n "${SMOKE_KEEP_LOGS:-}" ]]; then mkdir -p "${SMOKE_KEEP_LOGS}" && cp "${STUB_LOG}" "${GUARD_LOG}" "${TEMP_RUNTIME}/gateway.log" "${SMOKE_KEEP_LOGS}/" 2>/dev/null || true; fi
  chmod -R u+rwX "${TEMP_RUNTIME}" 2>/dev/null || true
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
unset MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES GOOGLE_APPLICATION_CREDENTIALS GOOGLE_CLOUD_PROJECT GOOGLE_CLOUD_LOCATION GOOGLE_CLOUD_API_KEY HTTPS_PROXY https_proxy HTTP_PROXY http_proxy ALL_PROXY all_proxy
# Set for the gateway and the checks: an API key, not the location, is what makes a Vertex address global (V5).
export GOOGLE_CLOUD_LOCATION="us-central1"
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_DATA_DIR="${TEMP_RUNTIME}/mindstone"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export PI_CODING_AGENT_DIR="${TEMP_RUNTIME}/pi-agent"
export STUB_LOG="${TEMP_RUNTIME}/stub.log"
export GUARD_LOG="${TEMP_RUNTIME}/guard.log"
export STUB_PORT GATEWAY_PORT PROJECT_ROOT TEMP_RUNTIME
export SMOKE_GW_TOKEN="vertex-sa-smoke-service-token-7171"
export SMOKE_ADMIN_TOKEN="vertex-sa-smoke-admin-token-7171"
mkdir -p "${PI_CODING_AGENT_DIR}" "${TEMP_RUNTIME}/work"
: >"${STUB_LOG}"
: >"${GUARD_LOG}"
cd "${PROJECT_ROOT}"
echo "== Vertex service account smoke test =="
if [[ "${SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"

python3 - <<'PY'
import json, os, pathlib
root = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"])
p = root / "mindstone" / "config.json"
c = json.loads(p.read_text())
gw = c.setdefault("gateway", {})
gw["auth"] = {"mode": "token", "tokenEnv": "SMOKE_GW_TOKEN"}
gw["admin"] = {"tokenEnv": "SMOKE_ADMIN_TOKEN"}
gw.setdefault("http", {}).setdefault("chatCompletions", {})["enabled"] = True
c["routing"] = {"mode": "pi-session", "defaultAgentId": "default", "defaultModel": "enterprise-vertex/gemini-2.5-flash", "pi": {"gatewayBuiltinTools": [], "noExtensions": True, "noSkills": True, "noContextFiles": True}}
c["workspace"] = {"root": str(root / "work")}
c.setdefault("memory", {})["autoRecall"] = False
p.write_text(json.dumps(c, indent=2) + "\n")
PY

# The network guard, loaded into the gateway: Google's token endpoint and every *aiplatform.googleapis.com host go to
# the stub, whether asked through fetch (@google/genai) or through http/https.request (google-auth-library goes
# gaxios, node-fetch, https.request), each written to GUARD_LOG as `routed <host>`; every other address that isn't
# loopback is refused and written there as `refused ...`.
cat >"${TEMP_RUNTIME}/net-guard.mjs" <<'MJS'
import fs from "node:fs";
import http from "node:http";
import https from "node:https";
import net from "node:net";
import tls from "node:tls";
import dns from "node:dns";
import { syncBuiltinESMExports } from "node:module";
const STUB_PORT = Number(process.env.STUB_PORT);
const note = (what) => { try { fs.appendFileSync(process.env.GUARD_LOG, `${what}\n`); } catch {} };
const loopback = (host) => host === "localhost" || host === "127.0.0.1" || host === "::1" || host === "[::1]";
const google = (host) => host === "oauth2.googleapis.com" || /(^|\.|-)aiplatform\.googleapis\.com$/.test(host);
const realFetch = globalThis.fetch;
globalThis.fetch = async (input, init) => {
  const url = new URL(typeof input === "string" ? input : input instanceof URL ? input.href : input.url);
  if (google(url.hostname)) {
    note(`routed ${url.hostname}`);
    const routed = `http://127.0.0.1:${STUB_PORT}/${url.hostname}${url.pathname}${url.search}`;
    return typeof input === "string" || input instanceof URL ? realFetch(routed, init) : realFetch(new Request(routed, input), init);
  }
  if (!loopback(url.hostname)) { note(`refused fetch ${url.hostname}`); throw new TypeError(`net guard: ${url.hostname} is not loopback`); }
  return realFetch(input, init);
};
const realHttpRequest = http.request;
function hostOf(args) {
  let url; let options = {};
  if (typeof args[0] === "string" || args[0] instanceof URL) { url = new URL(String(args[0])); if (typeof args[1] !== "function") options = args[1] ?? {}; }
  else options = args[0] ?? {};
  const host = String(options.hostname ?? (options.host ? String(options.host).replace(/:\d+$/, "") : undefined) ?? url?.hostname ?? "localhost").replace(/^\[|\]$/g, "");
  return { options, host, path: options.path ?? (url ? `${url.pathname}${url.search}` : "/"), cb: typeof args[args.length - 1] === "function" ? args[args.length - 1] : undefined };
}
function guarded(real) {
  return function (...args) {
    const { options, host, path, cb } = hostOf(args);
    if (google(host)) {
      note(`routed ${host}`);
      const { agent: _a, protocol: _p, host: _h, hostname: _n, port: _o, path: _q, ...rest } = options;
      const routedPath = `/${host}${path}`;
      const routed = new URL(`http://127.0.0.1:${STUB_PORT}${routedPath}`);
      return cb ? realHttpRequest(routed, { ...rest, path: routedPath }, cb) : realHttpRequest(routed, { ...rest, path: routedPath });
    }
    if (!loopback(host)) { note(`refused request ${host}`); throw new Error(`net guard: ${host} is not loopback`); }
    return real.apply(this, args);
  };
}
https.request = guarded(https.request);
https.get = function (...args) { const req = https.request(...args); req.end(); return req; };
http.request = guarded(realHttpRequest);
http.get = function (...args) { const req = http.request(...args); req.end(); return req; };
const socketHost = (args) => (typeof args[0] === "object" && args[0] !== null ? args[0].host ?? args[0].path ?? "localhost" : typeof args[1] === "string" ? args[1] : "localhost");
const realNetConnect = net.connect;
net.connect = net.createConnection = function (...args) { const host = String(socketHost(args)); if (!loopback(host) && !host.startsWith("/")) { note(`refused socket ${host}`); throw new Error(`net guard: ${host}`); } return realNetConnect.apply(this, args); };
const realTlsConnect = tls.connect;
tls.connect = function (...args) { const host = String(socketHost(args)); if (!loopback(host)) { note(`refused tls ${host}`); throw new Error(`net guard: ${host}`); } return realTlsConnect.apply(this, args); };
const realLookup = dns.lookup;
dns.lookup = function (host, ...rest) { if (!loopback(host)) { note(`refused dns ${host}`); const callback = rest[rest.length - 1]; const error = Object.assign(new Error(`net guard: ${host}`), { code: "ENOTFOUND" }); if (typeof callback === "function") { process.nextTick(callback, error); return; } throw error; } return realLookup.call(this, host, ...rest); };
const realPromiseLookup = dns.promises.lookup;
dns.promises.lookup = async function (host, ...rest) { if (!loopback(host)) { note(`refused dns ${host}`); throw Object.assign(new Error(`net guard: ${host}`), { code: "ENOTFOUND" }); } return realPromiseLookup.call(this, host, ...rest); };
syncBuiltinESMExports();
MJS

# The stub for Google: the token endpoint decodes the JWT assertion's claims (no signature check) and answers an
# access token naming the service account that signed it; Vertex records the request and answers one model reply.
node --input-type=module -e '
import fs from "node:fs";
import http from "node:http";
const log = (entry) => fs.appendFileSync(process.env.STUB_LOG, `${JSON.stringify(entry)}\n`);
const claims = (part) => JSON.parse(Buffer.from(part.replace(/-/g, "+").replace(/_/g, "/"), "base64").toString("utf8"));
http.createServer((req, res) => {
  let raw = "";
  req.on("data", (chunk) => { raw += chunk; });
  req.on("end", () => {
    const url = new URL(req.url, "http://stub");
    const host = url.pathname.split("/")[1] ?? "";
    if (url.pathname === "/oauth2.googleapis.com/token") {
      let iss;
      try { iss = claims((new URLSearchParams(raw).get("assertion") ?? "").split(".")[1]).iss; } catch {}
      log({ kind: "token", iss: iss ?? null });
      if (!iss) { res.writeHead(400, { "content-type": "application/json" }); res.end(JSON.stringify({ error: "invalid_grant" })); return; }
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ access_token: `tok-for-${iss}`, token_type: "Bearer", expires_in: 3600 }));
      return;
    }
    if (/aiplatform\.googleapis\.com$/.test(host)) {
      const path = url.pathname.slice(host.length + 1);
      log({ kind: "vertex", host, path, authorization: req.headers.authorization ?? null, apiKey: req.headers["x-goog-api-key"] ?? url.searchParams.get("key") ?? null });
      const body = { candidates: [{ content: { role: "model", parts: [{ text: "stub vertex reply" }] }, finishReason: "STOP", index: 0 }], usageMetadata: { promptTokenCount: 3, candidatesTokenCount: 3, totalTokenCount: 6 }, modelVersion: "gemini-2.5-flash" };
      if (path.includes(":streamGenerateContent")) { res.writeHead(200, { "content-type": "text/event-stream" }); res.end(`data: ${JSON.stringify(body)}\r\n\r\n`); }
      else { res.writeHead(200, { "content-type": "application/json" }); res.end(JSON.stringify(body)); }
      return;
    }
    log({ kind: "other", path: req.url });
    res.writeHead(404); res.end();
  });
}).listen(Number(process.env.STUB_PORT), "127.0.0.1");' &
stub_pid=$!

start_gateway() {
  NODE_OPTIONS="--import=file://${TEMP_RUNTIME}/net-guard.mjs" ./scripts/start-gateway.sh >>"${TEMP_RUNTIME}/gateway.log" 2>&1 &
  gateway_pid=$!
  local up=0
  for _ in $(seq 1 60); do curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1 && { up=1; break; }; sleep 0.5; done
  [[ "${up}" == "1" ]] || { echo "FAIL setup: the gateway did not start" >&2; tail -n 30 "${TEMP_RUNTIME}/gateway.log" >&2; exit 1; }
}
start_gateway

status=0
node --input-type=module <<'JS' || status=$?
import fs from "node:fs";
import { generateKeyPairSync } from "node:crypto";
import path from "node:path";
import { pathToFileURL } from "node:url";
const { GATEWAY_PORT, SMOKE_GW_TOKEN, SMOKE_ADMIN_TOKEN, MINDSTONE_AGENT_DATA_DIR, PI_CODING_AGENT_DIR, STUB_LOG, GUARD_LOG, PROJECT_ROOT } = process.env;
const core = await import(pathToFileURL(path.join(PROJECT_ROOT, "packages/mindstone-core/dist/index.js")).href);
const keepGoing = process.env.SMOKE_KEEP_GOING === "1";
const base = `http://127.0.0.1:${GATEWAY_PORT}`;
const service = { authorization: `Bearer ${SMOKE_GW_TOKEN}`, "content-type": "application/json" };
const admin = { ...service, "x-mindstone-admin-token": SMOKE_ADMIN_TOKEN, "x-mindstone-user-role": "admin", "x-mindstone-user-id": "smoke-admin" };
let failures = 0;
function fail(row, message) { failures += 1; console.error(`FAIL ${row}: ${message}`); if (!keepGoing) process.exit(1); }
const ok = (text) => console.log(`ok: ${text}`);
async function call(method, route, body, headers = admin) {
  const reply = await fetch(`${base}${route}`, { method, headers, ...(body === undefined ? {} : { body: JSON.stringify(body) }), signal: AbortSignal.timeout(90000) });
  const text = await reply.text();
  let json;
  try { json = JSON.parse(text); } catch { json = undefined; }
  return { status: reply.status, text, json };
}
const stubLines = () => fs.readFileSync(STUB_LOG, "utf8").split("\n").filter(Boolean).map((line) => JSON.parse(line));
const records = () => JSON.parse(fs.readFileSync(`${MINDSTONE_AGENT_DATA_DIR}/admin/secret-owners.json`, "utf8")).owners;
const turn = (conversation) => call("POST", "/v1/chat/completions", { model: "enterprise-vertex/gemini-2.5-flash", messages: [{ role: "user", content: "hello" }] }, { ...service, "x-mindstone-conversation-id": conversation });
const REGIONAL = core.normalizeSecretAddress("https://us-central1-aiplatform.googleapis.com");
const GLOBAL = core.normalizeSecretAddress("https://aiplatform.googleapis.com");

// A throwaway service account: a fresh RSA key, a fake project.
const { privateKey } = generateKeyPairSync("rsa", { modulusLength: 2048, privateKeyEncoding: { type: "pkcs8", format: "pem" }, publicKeyEncoding: { type: "spki", format: "pem" } });
const EMAIL = "smoke-vertex@fake-project-7171.iam.gserviceaccount.com";
const serviceAccount = JSON.stringify({ type: "service_account", project_id: "fake-project-7171", private_key_id: "fake-key-id-7171", private_key: privateKey, client_email: EMAIL, client_id: "100000000000000007171", token_uri: "https://oauth2.googleapis.com/token" });
const SA = "enterprise-vertex.serviceAccountSecret";
const KEY = "enterprise-vertex.secret";
const API_KEY = "AIzaSy-fake-vertex-express-key-7171";

const granted = await call("POST", "/admin/permissions/advanced", { enabled: true, confirm: "enable advanced settings" });
if (granted.status !== 200) fail("setup", `granting advanced settings answered ${granted.status}`);
for (const [name, value] of [[SA, serviceAccount], [KEY, API_KEY]]) {
  const stored = await call("POST", `/admin/secrets/${name}`, { value });
  if (stored.status !== 200) fail("setup", `storing ${name} answered ${stored.status} ${stored.text.slice(0, 200)}`);
}

// V1
const registered = await call("POST", "/admin/providers/enterprise/vertex", { models: ["gemini-2.5-flash"], serviceAccountSecret: SA, project: "fake-project-7171", location: "us-central1" });
if (registered.status !== 200) fail("V1 registered", `registering Vertex with a service account key answered ${registered.status} ${registered.text.slice(0, 300)}`);
else if (records()[SA]?.address !== REGIONAL) fail("V1 bound", `${SA} is bound to ${records()[SA]?.address}, not ${REGIONAL}`);
else ok(`V1: Vertex with a service account key registered; ${SA} bound to ${REGIONAL}`);

// V2
{
  const from = stubLines().length;
  const answer = await turn("vertex-sa-v2");
  const seen = stubLines().slice(from);
  const tokens = seen.filter((entry) => entry.kind === "token");
  const vertex = seen.filter((entry) => entry.kind === "vertex");
  if (answer.status !== 200 || !String(answer.json?.choices?.[0]?.message?.content ?? "").includes("stub vertex reply")) fail("V2 turn", `the chat turn answered ${answer.status}, not 200 with the stub's reply: ${answer.text.slice(0, 400)}`);
  else if (!tokens.length || tokens.some((entry) => entry.iss !== EMAIL)) fail("V2 signed", `the token request(s) weren't signed by ${EMAIL}: ${JSON.stringify(tokens)}`);
  else if (!vertex.length || vertex.some((entry) => entry.host !== "us-central1-aiplatform.googleapis.com" || !entry.path.startsWith("/v1/projects/fake-project-7171/locations/us-central1/") || entry.authorization !== `Bearer tok-for-${EMAIL}`)) fail("V2 sent", `the Vertex request(s) didn't go to the location's host with that service account's token: ${JSON.stringify(vertex)}`);
  else ok(`V2: a chat turn signed as ${EMAIL} and sent to us-central1-aiplatform.googleapis.com with its token`);
}

// V3
{
  const from = stubLines().length;
  const test = await call("POST", "/admin/providers/enterprise-vertex/test", {});
  const vertex = stubLines().slice(from).filter((entry) => entry.kind === "vertex");
  if (test.json?.ok !== true) fail("V3 test", `the provider Test failed: ${test.text.slice(0, 400)}`);
  else if (!vertex.length || vertex.some((entry) => entry.host !== "us-central1-aiplatform.googleapis.com" || entry.authorization !== `Bearer tok-for-${EMAIL}`)) fail("V3 sent", `the Test's Vertex request(s) didn't go to the location's host with that service account's token: ${JSON.stringify(vertex)}`);
  else ok("V3: the provider Test passes the same way");
}

// V4
{
  const atUse = core.providerSendAddresses(PI_CODING_AGENT_DIR, "enterprise-vertex");
  if (atUse.length !== 1 || atUse[0] !== records()[SA]?.address) fail("V4 agrees", `the rule works out ${JSON.stringify(atUse)} at use, but the registration bound ${records()[SA]?.address}`);
  else ok(`V4: the rule's address at use is the one the registration bound (${atUse[0]})`);
}

// V5
{
  const again = await call("POST", "/admin/providers/enterprise/vertex", { models: ["gemini-2.5-flash"], secret: KEY, project: "fake-project-7171", location: "us-central1" });
  if (again.status !== 200) fail("V5 registered", `registering Vertex with an API key answered ${again.status} ${again.text.slice(0, 300)}`);
  else if (records()[KEY]?.address !== GLOBAL) fail("V5 bound", `${KEY} is bound to ${records()[KEY]?.address}, not ${GLOBAL}`);
  else {
    const atUse = core.providerSendAddresses(PI_CODING_AGENT_DIR, "enterprise-vertex");
    const logFile = `${process.env.TEMP_RUNTIME}/gateway.log`;
    const logFrom = fs.readFileSync(logFile, "utf8").length;
    const from = stubLines().length;
    const guardFrom = fs.readFileSync(GUARD_LOG, "utf8").length;
    const answer = await turn("vertex-key-v5");
    await new Promise((resolve) => setTimeout(resolve, 200));
    const log = fs.readFileSync(logFile, "utf8").slice(logFrom);
    const seen = stubLines().slice(from);
    const routed = fs.readFileSync(GUARD_LOG, "utf8").slice(guardFrom).split("\n").filter((line) => line.startsWith("routed "));
    if (atUse.length !== 1 || atUse[0] !== GLOBAL) fail("V5 agrees", `with an API key the rule works out ${JSON.stringify(atUse)} at use, not ${GLOBAL}`);
    else if (String(answer.text).includes("isn't sent to") || /stored secret .* isn't sent/.test(log)) fail("V5 rule", `the stored secret ownership rule refused the API key turn: ${answer.text.slice(0, 300)}`);
    else if (!new RegExp(`outbound request refused \\(fetch\\): the stored secret ${KEY.replace(".", "\\.")} to http://127\\.0\\.0\\.1:${process.env.STUB_PORT}`).test(log)) fail("V5 went out", `the turn's request didn't go out with the key (no outbound refusal naming ${KEY}): ${answer.text.slice(0, 200)} / ${log.slice(-400)}`);
    else if (!routed.length || routed.some((line) => line !== "routed aiplatform.googleapis.com")) fail("V5 host", `Pi didn't ask Google's global host for the keyed turn: ${JSON.stringify(routed)}`);
    else if (seen.length) fail("V5 nothing sent", `the stub was asked: ${JSON.stringify(seen)}`);
    else ok("V5: with an API key (and a location set) the rule looks at the global host it is bound to, lets the turn through, and Pi sends to aiplatform.googleapis.com with the key (stopped only by the outbound guard at the stub's address)");
  }
}

// V7 setup: the service account registration again, then its binding as 0.3.14-beta's upgrade step left it (Google's
// global host, boundBy "upgrade"). The gateway is restarted next, by this script.
{
  const back = await call("POST", "/admin/providers/enterprise/vertex", { models: ["gemini-2.5-flash"], serviceAccountSecret: SA, project: "fake-project-7171", location: "us-central1" });
  if (back.status !== 200) fail("V7 setup", `registering Vertex with the service account key again answered ${back.status} ${back.text.slice(0, 300)}`);
  const file = `${MINDSTONE_AGENT_DATA_DIR}/admin/secret-owners.json`;
  const all = JSON.parse(fs.readFileSync(file, "utf8"));
  all.owners[SA] = { ...all.owners[SA], address: GLOBAL, boundAt: "2026-12-01T00:00:00.000Z", boundBy: "upgrade" };
  fs.writeFileSync(file, `${JSON.stringify(all, null, 2)}\n`, { mode: 0o600 });
  fs.writeFileSync(`${MINDSTONE_AGENT_DATA_DIR}/admin/secret-bindings-migrated`, "2026-12-01T00:00:00.000Z\n", { mode: 0o600 });
}
if (failures) process.exit(1);
JS
if [[ "${status}" == "0" ]]; then
  kill "${gateway_pid}" >/dev/null 2>&1 || true
  wait "${gateway_pid}" >/dev/null 2>&1 || true
  gateway_pid=""
  start_gateway
  node --input-type=module <<'JS' || status=$?
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";
const { GATEWAY_PORT, SMOKE_GW_TOKEN, MINDSTONE_AGENT_DATA_DIR, PI_CODING_AGENT_DIR, STUB_LOG, GUARD_LOG, PROJECT_ROOT, TEMP_RUNTIME } = process.env;
const core = await import(pathToFileURL(path.join(PROJECT_ROOT, "packages/mindstone-core/dist/index.js")).href);
const keepGoing = process.env.SMOKE_KEEP_GOING === "1";
let failures = 0;
function fail(row, message) { failures += 1; console.error(`FAIL ${row}: ${message}`); if (!keepGoing) process.exit(1); }
const ok = (text) => console.log(`ok: ${text}`);
const stubLines = () => fs.readFileSync(STUB_LOG, "utf8").split("\n").filter(Boolean).map((line) => JSON.parse(line));
const records = () => JSON.parse(fs.readFileSync(`${MINDSTONE_AGENT_DATA_DIR}/admin/secret-owners.json`, "utf8")).owners;
const SA = "enterprise-vertex.serviceAccountSecret";
const EMAIL = "smoke-vertex@fake-project-7171.iam.gserviceaccount.com";
const REGIONAL = core.normalizeSecretAddress("https://us-central1-aiplatform.googleapis.com");
const GLOBAL = core.normalizeSecretAddress("https://aiplatform.googleapis.com");

// V7
{
  const record = records()[SA];
  const moved = /stored secrets moved to the address their Vertex provider sends to: enterprise-vertex\.serviceAccountSecret https:\/\/aiplatform\.googleapis\.com:443 -> https:\/\/us-central1-aiplatform\.googleapis\.com:443/.test(fs.readFileSync(`${TEMP_RUNTIME}/gateway.log`, "utf8"));
  const from = stubLines().length;
  const reply = await fetch(`http://127.0.0.1:${GATEWAY_PORT}/v1/chat/completions`, { method: "POST", headers: { authorization: `Bearer ${SMOKE_GW_TOKEN}`, "content-type": "application/json", "x-mindstone-conversation-id": "vertex-sa-v7" }, body: JSON.stringify({ model: "enterprise-vertex/gemini-2.5-flash", messages: [{ role: "user", content: "hello" }] }), signal: AbortSignal.timeout(90000) });
  const text = await reply.text();
  let content = "";
  try { content = String(JSON.parse(text)?.choices?.[0]?.message?.content ?? ""); } catch {}
  const vertex = stubLines().slice(from).filter((entry) => entry.kind === "vertex");
  if (reply.status !== 200 || !content.includes("stub vertex reply")) fail("V7 turn", `after the restart the chat turn answered ${reply.status}, not 200 with the stub's reply: ${text.slice(0, 400)}`);
  else if (!vertex.length || vertex.some((entry) => entry.host !== "us-central1-aiplatform.googleapis.com" || entry.authorization !== `Bearer tok-for-${EMAIL}`)) fail("V7 sent", `the Vertex request(s) didn't go to the location's host with the service account's token: ${JSON.stringify(vertex)}`);
  else if (record?.address !== REGIONAL || record?.boundBy !== "upgrade") fail("V7 moved", `${SA}'s record is ${JSON.stringify(record)}, not bound to ${REGIONAL} by the upgrade`);
  else if (!moved) fail("V7 logged", "the gateway log doesn't name the binding it moved");
  else ok(`V7: a binding 0.3.14-beta's upgrade step left at the global host is moved to ${REGIONAL} at start, and the turn is signed and sent as in V2`);
}

// V8 to V11: a copy of the install's stored secrets, records, models.json, auth.json and key file, set to 0.3.14-beta's
// upgrade state (the binding at Google's global host, boundBy "upgrade"), changed by `change`, then the move run on it.
let copies = 0;
function moveOnCopy(change, others = []) {
  copies += 1;
  const root = path.join(TEMP_RUNTIME, `guard-copy-${copies}`);
  const dataDir = path.join(root, "data");
  const agentDir = path.join(root, "agent");
  for (const folder of ["admin", "secrets"]) fs.cpSync(path.join(MINDSTONE_AGENT_DATA_DIR, folder), path.join(dataDir, folder), { recursive: true });
  fs.cpSync(PI_CODING_AGENT_DIR, agentDir, { recursive: true });
  const recordsFile = path.join(dataDir, "admin", "secret-owners.json");
  const files = {
    records: JSON.parse(fs.readFileSync(recordsFile, "utf8")),
    models: JSON.parse(fs.readFileSync(path.join(agentDir, "models.json"), "utf8")),
    auth: JSON.parse(fs.readFileSync(path.join(agentDir, "auth.json"), "utf8")),
  };
  // The key file as auth.json names it, in this copy.
  files.auth["enterprise-vertex"].env.GOOGLE_APPLICATION_CREDENTIALS = core.vertexServiceAccountPath(agentDir);
  files.records.owners[SA] = { ...files.records.owners[SA], address: GLOBAL, boundAt: "2026-12-01T00:00:00.000Z", boundBy: "upgrade" };
  change(files);
  fs.writeFileSync(recordsFile, `${JSON.stringify(files.records, null, 2)}\n`, { mode: 0o600 });
  fs.writeFileSync(path.join(agentDir, "models.json"), `${JSON.stringify(files.models, null, 2)}\n`, { mode: 0o600 });
  fs.writeFileSync(path.join(agentDir, "auth.json"), `${JSON.stringify(files.auth, null, 2)}\n`, { mode: 0o600 });
  // Another stored secret with the service account key's value, under another name: a copy of the file.
  for (const other of others) fs.copyFileSync(path.join(dataDir, "secrets", SA), path.join(dataDir, "secrets", other));
  const moved = core.rebindVertexUpgradeBindings({ dataDir, agentDirs: [agentDir] });
  const owners = JSON.parse(fs.readFileSync(recordsFile, "utf8")).owners;
  return { moved, record: owners[SA], owners, atUse: core.providerSendAddresses(agentDir, "enterprise-vertex") };
}
const stayed = (result) => result.moved.length === 0 && result.record?.address === GLOBAL && result.record?.boundAt === "2026-12-01T00:00:00.000Z";

// V8
{
  const result = moveOnCopy(() => undefined);
  if (result.moved.length !== 1 || result.moved[0].name !== SA || result.moved[0].to !== REGIONAL || result.record?.address !== REGIONAL || result.record?.boundBy !== "upgrade") fail("V8 moves", `the control copy didn't move ${SA} to ${REGIONAL}: moved ${JSON.stringify(result.moved)}, record ${JSON.stringify(result.record)}`);
  else ok(`V8: on an unchanged copy the move takes ${SA} from the global host to ${REGIONAL}`);
}

// V9
{
  const result = moveOnCopy((files) => { files.records.owners[SA].boundBy = "registration"; });
  if (!stayed(result) || result.record?.boundBy !== "registration") fail("V9 registration", `a binding a registration made at the global host was moved: moved ${JSON.stringify(result.moved)}, record ${JSON.stringify(result.record)}`);
  else ok("V9: a binding a registration made stays where it is");
}

// V12
{
  const OTHER = "enterprise-openai.secret";
  const result = moveOnCopy((files) => { files.records.owners[OTHER] = { owner: "provider:enterprise-openai", address: GLOBAL, boundAt: "2026-12-01T00:00:00.000Z", boundBy: "upgrade" }; }, [OTHER]);
  const other = result.owners[OTHER];
  if (other?.address !== GLOBAL || other?.boundAt !== "2026-12-01T00:00:00.000Z" || result.moved.some((entry) => entry.name === OTHER)) fail("V12 other owner", `another owner's binding was moved: moved ${JSON.stringify(result.moved)}, record ${JSON.stringify(other)}`);
  else if (result.record?.address !== REGIONAL) fail("V12 setup", `the provider's own copy didn't move, so the row shows nothing: record ${JSON.stringify(result.record)}`);
  else ok(`V12: another owner's secret with the same value stays at the global host (the provider's own copy moves to ${REGIONAL})`);
}

// V13
{
  const result = moveOnCopy((files) => { files.models.providers["enterprise-vertex"].models.push({ id: "gemini-2.5-flash-eu", baseUrl: "https://europe-west4-aiplatform.googleapis.com" }); });
  if (result.atUse.length !== 2) fail("V13 setup", `the copy doesn't send to two addresses: ${JSON.stringify(result.atUse)}`);
  else if (!stayed(result)) fail("V13 two addresses", `a provider that sends to ${JSON.stringify(result.atUse)} had its binding moved: moved ${JSON.stringify(result.moved)}, record ${JSON.stringify(result.record)}`);
  else ok(`V13: a provider that sends to two addresses (${result.atUse.join(", ")}) has nothing moved`);
}

// V10
{
  const result = moveOnCopy((files) => { files.models.providers["enterprise-vertex"].apiKey = "<gcp-service-account>"; });
  if (result.atUse.length !== 1 || result.atUse[0] !== REGIONAL) fail("V10 setup", `the copy doesn't send to ${REGIONAL}: ${JSON.stringify(result.atUse)}`);
  else if (!stayed(result)) fail("V10 old order", `a binding the old order didn't put at the global host was moved: moved ${JSON.stringify(result.moved)}, record ${JSON.stringify(result.record)}`);
  else ok("V10: with the placeholder in models.json (the old order gives the location's host too) the binding stays");
}

// V11
{
  const result = moveOnCopy((files) => { files.auth["enterprise-vertex"].env.GOOGLE_CLOUD_LOCATION = "us-central1-aiplatform.googleapis.com.evil.example#"; });
  if (result.atUse.length !== 1 || /\.googleapis\.com:443$/.test(result.atUse[0])) fail("V11 setup", `the hand-edited location doesn't put the address off Google: ${JSON.stringify(result.atUse)}`);
  else if (!stayed(result)) fail("V11 host", `a binding was moved to ${JSON.stringify(result.moved.map((entry) => entry.to))}, off Google's Vertex hosts: record ${JSON.stringify(result.record)}`);
  else ok(`V11: with a hand-edited location (address ${result.atUse[0]}) the binding stays at the global host`);
}

// V6
{
  const refused = fs.readFileSync(GUARD_LOG, "utf8").split("\n").filter((line) => line.startsWith("refused"));
  if (refused.length) fail("V6 contained", `the network guard refused ${refused.length} request(s): ${refused.slice(0, 5).join("; ")}`);
  else ok("V6: nothing but loopback and the stubbed Google hosts was asked");
}
if (failures) process.exit(1);
JS
fi
if [[ "${status}" != "0" ]]; then
  echo "--- gateway log" >&2; tail -n 30 "${TEMP_RUNTIME}/gateway.log" >&2 || true
  echo "== Vertex service account smoke FAILED ==" >&2
  exit 1
fi
echo "== Vertex service account smoke test passed =="
