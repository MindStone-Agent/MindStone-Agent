#!/usr/bin/env bash
# Vertex upgrade smoke (#717): a real upgrade, not an emulated state. Old gateways, built from release trees, register
# Vertex endpoints through their admin API; this tree's gateway then starts on the same runtime dir. Opt-in: it needs
# old trees, so it isn't part of the regular smokes.
#   OLD_TREE=<a built v0.3.14-beta tree>  (required)
#   PRE_TREE=<a built v0.3.13-beta tree>  (required: an install from before the stored secret ownership rule;
#                                          SMOKE_ALLOW_NO_PRE_TREE=1 runs phases A and C only and exits 3)
# "Built" means `npm ci`, `npm run build:pi` and `npm run build:mindstone` have run in it. Each tree's build is
# checked: OLD_TREE must have the upgrade step and not the move, PRE_TREE neither.
# Phases, each on its own runtime dir:
#   A  OLD_TREE: a service account registration made on 0.3.14
#      A1 it registers and its key is bound to the location's host
#      A2 on 0.3.14 a chat turn is refused by the stored secret ownership rule and nothing reaches Vertex (#717)
#      A3 on this tree the binding is unchanged and nothing is moved
#      A4 a chat turn answers 200, signed by the service account and sent to the location's host with its token
#      A5 the provider Test passes the same way
#   B  PRE_TREE, then OLD_TREE, then this tree: a registration from before the rule, upgraded through 0.3.14
#      B1 it registers on 0.3.13
#      B2 on 0.3.14 the upgrade step has bound its key to Google's global host (boundBy "upgrade"), and a turn works
#      B3 on this tree the gateway logs the move and the binding is at the location's host
#      B4 a chat turn answers 200 as in A4
#      B5 the provider Test passes the same way
#      B6 this tree started again: nothing more is moved, and a turn still answers 200
#   D  PRE_TREE, then this tree: a registration from before the rule, upgraded straight to this version
#      D1 it registers on 0.3.13
#      D2 this tree's upgrade step binds the key to the location's host (boundBy "upgrade") and nothing is moved
#      D3 a chat turn answers 200 as in A4, and the provider Test passes
#   C  the oldest tree given, then OLD_TREE if it isn't the oldest, then this tree: an API key registration
#      C1 it registers
#      C2 after each upgrade the key stays bound to Google's global host, the rule lets a turn through and Pi asks
#         aiplatform.googleapis.com with the key; on 0.3.13, before the rule, this isn't checked. NOT a 200: the
#         stub is reached by rewriting the URL, so the gateway's outbound guard sees the stub's address, where the key
#         isn't bound, and stops the request, as it must (as in smoke:vertex-service-account V5). The guard's answer
#         at Google's real host isn't exercised here
#   G  nothing else left the box (every other address is refused by the network guard)
# Google's token endpoint and Vertex are answered by a local stub through a network guard loaded into each gateway.
# Throwaway service account (a fresh RSA key) and fake keys only; no live calls. SMOKE_KEEP_GOING=1 reports every
# failing check; the run still exits non-zero.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
: "${OLD_TREE:?set OLD_TREE to a built v0.3.14-beta tree}"
OLD_TREE="$(cd "${OLD_TREE}" && pwd)"
if [[ -n "${PRE_TREE:-}" ]]; then PRE_TREE="$(cd "${PRE_TREE}" && pwd)"
elif [[ "${SMOKE_ALLOW_NO_PRE_TREE:-}" != "1" ]]; then
  echo "ERROR: set PRE_TREE to a built v0.3.13-beta tree. Without it phases B and D (the move of 0.3.14's upgrade bindings, and a direct upgrade) don't run. SMOKE_ALLOW_NO_PRE_TREE=1 runs A and C only and exits 3." >&2
  exit 2
fi
for tree in "${PROJECT_ROOT}" "${OLD_TREE}" ${PRE_TREE:+"${PRE_TREE}"}; do
  [[ -x "${tree}/scripts/start-gateway.sh" && -f "${tree}/packages/mindstone-gateway/dist/index.js" ]] || { echo "ERROR: ${tree} isn't a built tree (no scripts/start-gateway.sh or packages/mindstone-gateway/dist/index.js)" >&2; exit 2; }
  echo "tree $(git -C "${tree}" describe --tags --always 2>/dev/null || echo "${tree}"): ${tree}"
done
# Each tree is the version it stands for: 0.3.14-beta has the stored secret rule's upgrade step and not the move;
# 0.3.13-beta has neither. This tree isn't checked, so the smoke can be run with an older or broken build as the
# newer version and show it failing.
has() { grep -q "$2" "$1/packages/mindstone-gateway/dist/index.js"; }
{ has "${OLD_TREE}" bindStoredSecretsAtUpgrade && ! has "${OLD_TREE}" rebindVertexUpgradeBindings; } || { echo "ERROR: OLD_TREE isn't a v0.3.14-beta build (it must have the upgrade step and not the move)" >&2; exit 2; }
if [[ -n "${PRE_TREE:-}" ]] && has "${PRE_TREE}" bindStoredSecretsAtUpgrade; then echo "ERROR: PRE_TREE isn't a build from before the stored secret ownership rule (v0.3.13-beta)" >&2; exit 2; fi
TEMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-vertex-upgrade.XXXXXX")"
TEMP_ROOT="$(cd "${TEMP_ROOT}" && pwd -P)"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
export GATEWAY_PORT="$((SMOKE_PORT_BASE + 76))"
export STUB_PORT="$((SMOKE_PORT_BASE + 77))"
cleanup() {
  if [[ -n "${gateway_pid:-}" ]]; then kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; fi
  if [[ -n "${stub_pid:-}" ]]; then kill "${stub_pid}" >/dev/null 2>&1 || true; wait "${stub_pid}" >/dev/null 2>&1 || true; fi
  # SMOKE_KEEP_LOGS=<folder> keeps the stub's, the guard's and each phase's gateway log there.
  if [[ -n "${SMOKE_KEEP_LOGS:-}" ]]; then mkdir -p "${SMOKE_KEEP_LOGS}" && cp "${STUB_LOG}" "${GUARD_LOG}" "${SMOKE_KEEP_LOGS}/" 2>/dev/null && for phase in a b c d; do cp "${TEMP_ROOT}/${phase}/gateway.log" "${SMOKE_KEEP_LOGS}/gateway-${phase}.log" 2>/dev/null || true; done; fi
  chmod -R u+rwX "${TEMP_ROOT}" 2>/dev/null || true
  rm -rf "${TEMP_ROOT}"
}
trap cleanup EXIT
# Nothing of a live install's environment reaches these gateways: every folder they write is under the temp dir.
unset MINDSTONE_ALLOW_PROVIDER_KEY_SOURCES GOOGLE_APPLICATION_CREDENTIALS GOOGLE_CLOUD_PROJECT GOOGLE_CLOUD_API_KEY HTTPS_PROXY https_proxy HTTP_PROXY http_proxy ALL_PROXY all_proxy \
  MINDSTONE_AGENT_CONFIG MINDSTONE_AGENT_TOKEN_DIR MINDSTONE_AGENT_VECTOR_DIR MINDSTONE_AGENT_TRANSCRIPT_DIR MINDSTONE_AGENT_MEMORY_DIR MINDSTONE_AGENT_JOURNAL_DIR \
  MINDSTONE_AGENT_LOG_PATH MINDSTONE_AGENT_MEMORY_INDEX_PATH MINDSTONE_AGENT_GATEWAY_HOST PI_CODING_AGENT_SESSION_DIR PI_PACKAGE_DIR MSA_ALLOW_HOST_PROVIDER_ENV \
  MINDSTONE_SKILL_FILES_DIR MINDSTONE_EGRESS_ALLOW_FILE
# Set for every gateway: an API key, not the location, is what makes a Vertex address global (C2).
export GOOGLE_CLOUD_LOCATION="us-central1"
export STUB_LOG="${TEMP_ROOT}/stub.log"
export GUARD_LOG="${TEMP_ROOT}/guard.log"
export TEMP_ROOT PROJECT_ROOT
export SMOKE_GW_TOKEN="vertex-upgrade-smoke-service-token-7172"
export SMOKE_ADMIN_TOKEN="vertex-upgrade-smoke-admin-token-7172"
: >"${STUB_LOG}"
: >"${GUARD_LOG}"
echo "== Vertex upgrade smoke test =="

# The network guard (as in smoke-vertex-service-account.sh), at TEMP_RUNTIME for the copy below.
TEMP_RUNTIME="${TEMP_ROOT}"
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

# The stub for Google (as in smoke-vertex-service-account.sh).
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

# Each check is a step of one script, run with the phase's environment: `node checks.mjs <step> [args]`.
cat >"${TEMP_ROOT}/checks.mjs" <<'JS'
import fs from "node:fs";
import { generateKeyPairSync } from "node:crypto";
const [step, ...args] = process.argv.slice(2);
const { GATEWAY_PORT, SMOKE_GW_TOKEN, SMOKE_ADMIN_TOKEN, MINDSTONE_AGENT_DATA_DIR, STUB_LOG, GUARD_LOG, TEMP_ROOT, MINDSTONE_AGENT_RUNTIME_DIR, ROW } = process.env;
const base = `http://127.0.0.1:${GATEWAY_PORT}`;
const service = { authorization: `Bearer ${SMOKE_GW_TOKEN}`, "content-type": "application/json" };
const admin = { ...service, "x-mindstone-admin-token": SMOKE_ADMIN_TOKEN, "x-mindstone-user-role": "admin", "x-mindstone-user-id": "smoke-admin" };
const fail = (message) => { console.error(`FAIL ${ROW}: ${message}`); process.exit(1); };
const ok = (text) => console.log(`ok: ${ROW}: ${text}`);
async function call(method, route, body, headers = admin) {
  const reply = await fetch(`${base}${route}`, { method, headers, ...(body === undefined ? {} : { body: JSON.stringify(body) }), signal: AbortSignal.timeout(90000) });
  const text = await reply.text();
  let json;
  try { json = JSON.parse(text); } catch { json = undefined; }
  return { status: reply.status, text, json };
}
const stubLines = () => fs.readFileSync(STUB_LOG, "utf8").split("\n").filter(Boolean).map((line) => JSON.parse(line));
const records = () => JSON.parse(fs.readFileSync(`${MINDSTONE_AGENT_DATA_DIR}/admin/secret-owners.json`, "utf8")).owners;
const gatewayLog = () => fs.readFileSync(`${MINDSTONE_AGENT_RUNTIME_DIR}/gateway.log`, "utf8");
// What the gateway under test wrote: the log from where it started.
const thisGatewayLog = () => gatewayLog().slice(Number(process.env.GATEWAY_LOG_FROM ?? 0));
const turn = (conversation) => call("POST", "/v1/chat/completions", { model: "enterprise-vertex/gemini-2.5-flash", messages: [{ role: "user", content: "hello" }] }, { ...service, "x-mindstone-conversation-id": conversation });
const REGIONAL = "https://us-central1-aiplatform.googleapis.com:443";
const GLOBAL = "https://aiplatform.googleapis.com:443";
const SA = "enterprise-vertex.serviceAccountSecret";
const KEY = "enterprise-vertex.secret";
const API_KEY = "AIzaSy-fake-vertex-upgrade-key-7172";
const EMAIL = "smoke-vertex-upgrade@fake-project-7172.iam.gserviceaccount.com";
// The throwaway service account, made once for the whole run.
function serviceAccount() {
  const file = `${TEMP_ROOT}/service-account.json`;
  if (!fs.existsSync(file)) {
    const { privateKey } = generateKeyPairSync("rsa", { modulusLength: 2048, privateKeyEncoding: { type: "pkcs8", format: "pem" }, publicKeyEncoding: { type: "spki", format: "pem" } });
    fs.writeFileSync(file, JSON.stringify({ type: "service_account", project_id: "fake-project-7172", private_key_id: "fake-key-id-7172", private_key: privateKey, client_email: EMAIL, client_id: "100000000000000007172", token_uri: "https://oauth2.googleapis.com/token" }), { mode: 0o600 });
  }
  return fs.readFileSync(file, "utf8");
}
async function register(kind) {
  const granted = await call("POST", "/admin/permissions/advanced", { enabled: true, confirm: "enable advanced settings" });
  if (granted.status !== 200) fail(`granting advanced settings answered ${granted.status} ${granted.text.slice(0, 200)}`);
  const [name, value] = kind === "sa" ? [SA, serviceAccount()] : [KEY, API_KEY];
  const stored = await call("POST", `/admin/secrets/${name}`, { value });
  if (stored.status !== 200) fail(`storing ${name} answered ${stored.status} ${stored.text.slice(0, 200)}`);
  const body = kind === "sa" ? { models: ["gemini-2.5-flash"], serviceAccountSecret: SA, project: "fake-project-7172", location: "us-central1" } : { models: ["gemini-2.5-flash"], secret: KEY, project: "fake-project-7172", location: "us-central1" };
  const registered = await call("POST", "/admin/providers/enterprise/vertex", body);
  if (registered.status !== 200) fail(`registering Vertex with ${kind === "sa" ? "a service account key" : "an API key"} answered ${registered.status} ${registered.text.slice(0, 300)}`);
  return name;
}
const recordOf = (name) => { try { return records()[name]; } catch { return undefined; } };

if (step === "register-sa") {
  await register("sa");
  const expect = args[0];
  if (expect === "regional" && recordOf(SA)?.address !== REGIONAL) fail(`${SA} is bound to ${recordOf(SA)?.address}, not ${REGIONAL}`);
  ok(`Vertex with a service account key registered${expect === "regional" ? `; ${SA} bound to ${REGIONAL}` : ""}`);
} else if (step === "register-key") {
  await register("key");
  ok("Vertex with an API key registered");
} else if (step === "turn-refused") {
  const from = stubLines().length;
  const answer = await turn(`upgrade-${ROW}`);
  const vertex = stubLines().slice(from).filter((entry) => entry.kind === "vertex");
  if (answer.status === 200) fail(`the turn answered 200: ${answer.text.slice(0, 300)}`);
  if (!answer.text.includes(SA) || !answer.text.includes(`isn't sent to ${GLOBAL}`)) fail(`the turn failed, but not with #717's refusal (${SA} isn't sent to ${GLOBAL}): ${answer.status} ${answer.text.slice(0, 400)}`);
  if (vertex.length) fail(`Vertex was asked: ${JSON.stringify(vertex)}`);
  ok(`a chat turn is refused by the stored secret ownership rule (${answer.status}: ${SA} isn't sent to ${GLOBAL}) and nothing reaches Vertex`);
} else if (step === "turn-ok" || step === "test-ok") {
  const from = stubLines().length;
  const answer = step === "turn-ok" ? await turn(`upgrade-${ROW}`) : await call("POST", "/admin/providers/enterprise-vertex/test", {});
  const seen = stubLines().slice(from);
  const tokens = seen.filter((entry) => entry.kind === "token");
  const vertex = seen.filter((entry) => entry.kind === "vertex");
  const passed = step === "turn-ok" ? answer.status === 200 && String(answer.json?.choices?.[0]?.message?.content ?? "").includes("stub vertex reply") : answer.json?.ok === true;
  if (!passed) fail(`the ${step === "turn-ok" ? "chat turn" : "provider Test"} didn't pass: ${answer.status} ${answer.text.slice(0, 400)}`);
  if (tokens.some((entry) => entry.iss !== EMAIL)) fail(`a token request wasn't signed by ${EMAIL}: ${JSON.stringify(tokens)}`);
  if (!vertex.length || vertex.some((entry) => entry.host !== "us-central1-aiplatform.googleapis.com" || entry.authorization !== `Bearer tok-for-${EMAIL}`)) fail(`the Vertex request(s) didn't go to the location's host with the service account's token: ${JSON.stringify(vertex)}`);
  ok(`the ${step === "turn-ok" ? "chat turn answers 200" : "provider Test passes"}, signed as ${EMAIL} at us-central1-aiplatform.googleapis.com`);
} else if (step === "record") {
  const [name, address, boundBy] = [args[0] === "sa" ? SA : KEY, args[1] === "regional" ? REGIONAL : GLOBAL, args[2]];
  const record = recordOf(name);
  if (record?.address !== address || record?.boundBy !== boundBy) fail(`${name}'s record is ${JSON.stringify(record)}, not bound to ${address} by ${boundBy}`);
  ok(`${name} is bound to ${address} (boundBy "${boundBy}")`);
} else if (step === "moved") {
  const line = thisGatewayLog().split("\n").find((entry) => entry.includes("stored secrets moved to the address their Vertex provider sends to"));
  if (args[0] === "yes") {
    if (!line || !line.includes(`${SA} ${GLOBAL} -> ${REGIONAL}`)) fail(`the gateway log doesn't name the move of ${SA} from ${GLOBAL} to ${REGIONAL}: ${line ?? "no move line"}`);
    ok(`the gateway logs the move: ${line.replace(/^.*\[mindstone\] /, "")}`);
  } else {
    if (line) fail(`the gateway moved a binding it shouldn't have: ${line}`);
    ok("nothing is moved");
  }
} else if (step === "key-turn") {
  const record = recordOf(KEY);
  if (record?.address !== GLOBAL) fail(`${KEY} is bound to ${record?.address}, not ${GLOBAL}`);
  const logFrom = gatewayLog().length;
  const guardFrom = fs.readFileSync(GUARD_LOG, "utf8").length;
  const from = stubLines().length;
  const answer = await turn(`upgrade-${ROW}`);
  await new Promise((resolve) => setTimeout(resolve, 200));
  const log = gatewayLog().slice(logFrom);
  const routed = fs.readFileSync(GUARD_LOG, "utf8").slice(guardFrom).split("\n").filter((line) => line.startsWith("routed "));
  if (answer.text.includes("isn't sent to") || /stored secret .* isn't sent/.test(log)) fail(`the stored secret ownership rule refused the API key turn: ${answer.text.slice(0, 300)}`);
  if (!routed.length || routed.some((line) => line !== "routed aiplatform.googleapis.com")) fail(`Pi didn't ask Google's global host for the keyed turn: ${JSON.stringify(routed)}`);
  if (!new RegExp(`outbound request refused \\(fetch\\): the stored secret ${KEY.replace(".", "\\.")} to http://127\\.0\\.0\\.1:${process.env.STUB_PORT}`).test(log)) fail(`the keyed request didn't go out with the key (no outbound refusal naming ${KEY}): ${log.slice(-400)}`);
  if (stubLines().slice(from).length) fail("the stub was asked with the key");
  ok(`${KEY} stays bound to ${GLOBAL} (boundBy "${record.boundBy}"); the rule lets the turn through and Pi asks aiplatform.googleapis.com with the key (stopped then by the outbound guard at the stub's address, not a 200)`);
} else if (step === "contained") {
  const refused = fs.readFileSync(GUARD_LOG, "utf8").split("\n").filter((line) => line.startsWith("refused"));
  if (refused.length) fail(`the network guard refused ${refused.length} request(s): ${refused.slice(0, 5).join("; ")}`);
  ok("nothing but loopback and the stubbed Google hosts was asked");
} else {
  fail(`no step ${step}`);
}
JS

failures=0
check() {
  local row="$1"; shift
  local rc=0
  ROW="${row}" node "${TEMP_ROOT}/checks.mjs" "$@" || rc=$?
  if [[ "${rc}" != "0" ]]; then
    failures=$((failures + 1))
    echo "--- ${row}: gateway log tail" >&2; tail -n 20 "${MINDSTONE_AGENT_RUNTIME_DIR}/gateway.log" >&2 || true
    if [[ "${SMOKE_KEEP_GOING:-}" != "1" ]]; then exit 1; fi
  fi
}

# A runtime dir for a phase, made by the first tree that runs on it, with the gateway settings the checks use.
phase() {
  export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_ROOT}/$1"
  export MINDSTONE_AGENT_DATA_DIR="${MINDSTONE_AGENT_RUNTIME_DIR}/mindstone"
  export PI_CODING_AGENT_DIR="${MINDSTONE_AGENT_RUNTIME_DIR}/pi-agent"
  export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
  mkdir -p "${PI_CODING_AGENT_DIR}" "${MINDSTONE_AGENT_RUNTIME_DIR}/work"
  ( cd "$2" && ./scripts/init-runtime.sh >"${MINDSTONE_AGENT_RUNTIME_DIR}/init.log" )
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
}

# Start the gateway of tree $1 on the current phase's runtime dir (scripts/start-gateway.sh execs node, so its PID is
# the gateway's), and stop it.
start_gateway() {
  if curl -s -o /dev/null "http://127.0.0.1:${GATEWAY_PORT}/health"; then echo "FAIL setup: port ${GATEWAY_PORT} answers before $1's gateway starts" >&2; exit 1; fi
  export GATEWAY_LOG_FROM="$(wc -c 2>/dev/null <"${MINDSTONE_AGENT_RUNTIME_DIR}/gateway.log" | tr -d ' ' || echo 0)"
  ( cd "$1" && exec env NODE_OPTIONS="--import=file://${TEMP_ROOT}/net-guard.mjs" ./scripts/start-gateway.sh ) >>"${MINDSTONE_AGENT_RUNTIME_DIR}/gateway.log" 2>&1 &
  gateway_pid=$!
  local up=0
  for _ in $(seq 1 60); do curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1 && { up=1; break; }; sleep 0.5; done
  [[ "${up}" == "1" ]] || { echo "FAIL setup: the gateway of $1 did not start" >&2; tail -n 30 "${MINDSTONE_AGENT_RUNTIME_DIR}/gateway.log" >&2; exit 1; }
  kill -0 "${gateway_pid}" 2>/dev/null || { echo "FAIL setup: the gateway of $1 exited" >&2; tail -n 30 "${MINDSTONE_AGENT_RUNTIME_DIR}/gateway.log" >&2; exit 1; }
}
stop_gateway() {
  kill "${gateway_pid}" >/dev/null 2>&1 || true
  wait "${gateway_pid}" >/dev/null 2>&1 || true
  gateway_pid=""
}

echo "-- A: a service account registration made on 0.3.14"
phase a "${OLD_TREE}"
start_gateway "${OLD_TREE}"
check A1 register-sa regional
check A2 turn-refused
stop_gateway
start_gateway "${PROJECT_ROOT}"
check A3 moved no
check A3 record sa regional registration
check A4 turn-ok
check A5 test-ok
stop_gateway

if [[ -n "${PRE_TREE:-}" ]]; then
  echo "-- B: a service account registration from before the rule, upgraded through 0.3.14"
  phase b "${PRE_TREE}"
  start_gateway "${PRE_TREE}"
  check B1 register-sa
  stop_gateway
  start_gateway "${OLD_TREE}"
  check B2 record sa global upgrade
  check B2 turn-ok
  stop_gateway
  start_gateway "${PROJECT_ROOT}"
  check B3 moved yes
  check B3 record sa regional upgrade
  check B4 turn-ok
  check B5 test-ok
  stop_gateway
  start_gateway "${PROJECT_ROOT}"
  check B6 moved no
  check B6 record sa regional upgrade
  check B6 turn-ok
  stop_gateway

  echo "-- D: a service account registration from before the rule, upgraded straight to this version"
  phase d "${PRE_TREE}"
  start_gateway "${PRE_TREE}"
  check D1 register-sa
  stop_gateway
  start_gateway "${PROJECT_ROOT}"
  check D2 record sa regional upgrade
  check D2 moved no
  check D3 turn-ok
  check D3 test-ok
  stop_gateway
else
  echo "-- B and D: NOT RUN (no PRE_TREE)"
fi

echo "-- C: an API key registration"
oldest="${PRE_TREE:-${OLD_TREE}}"
phase c "${oldest}"
start_gateway "${oldest}"
check C1 register-key
if [[ "${oldest}" == "${OLD_TREE}" ]]; then check C2 key-turn; fi
stop_gateway
if [[ "${oldest}" != "${OLD_TREE}" ]]; then
  start_gateway "${OLD_TREE}"
  check C2 key-turn
  stop_gateway
fi
start_gateway "${PROJECT_ROOT}"
check C2 key-turn
check C2 moved no
stop_gateway

check G contained
if [[ "${failures}" != "0" ]]; then echo "== Vertex upgrade smoke FAILED: ${failures} check(s) ==" >&2; exit 1; fi
if [[ -z "${PRE_TREE:-}" ]]; then echo "== Vertex upgrade smoke: A and C passed; B and D NOT RUN (no PRE_TREE), so the move isn't checked ==" >&2; exit 3; fi
echo "== Vertex upgrade smoke test passed =="
