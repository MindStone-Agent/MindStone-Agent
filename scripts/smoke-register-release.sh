#!/usr/bin/env bash
# Register release smoke (#704): a provider registration binds its stored secrets to the address it sends them to
# before it sends anything (the stored secret ownership rule). When it ends without completing, for any reason, the
# bindings it made are released, so the Admin can use those secrets elsewhere. A binding that was there before the
# registration, or that a completed registration relies on, stays.
#
# Each row makes one way a registration ends, checks that it ended that way (the answer's status and text, so the
# release check below it is never read for a path that didn't run), then checks the secret is no longer bound to the
# registration's address:
#   E1 to E13  the enterprise route (POST /admin/providers/enterprise/enterprise-openai), every refusal after the
#              secrets are bound, a success, a failure after a completed registration, and a late failure after
#              another registration at the same address completed while it waited (the binding stays);
#   P1 to P4   the local preset route (POST /admin/providers/openai-compatible): models.json a link, a failed
#              listing, a success, and the same late failure after a registration that completed while it waited.
# E8 makes the agent folder read-only, which root can still write: it is NOT RUN as root, with that reason.
#
# A recording stub on loopback answers the model listing; synthetic values only, no live model or provider calls.
# SMOKE_KEEP_GOING=1 reports every failing check instead of stopping at the first; the run still exits non-zero.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-register-release-smoke.XXXXXX")"
TEMP_RUNTIME="$(cd "${TEMP_RUNTIME}" && pwd -P)"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 70))"
STUB_PORT="$((SMOKE_PORT_BASE + 71))"
cleanup() {
  # scripts/start-gateway.sh execs node, so its PID is the gateway's.
  if [[ -n "${gateway_pid:-}" ]]; then kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; fi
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
export HOLD_DIR="${TEMP_RUNTIME}/hold"
export STUB_PORT GATEWAY_PORT PROJECT_ROOT TEMP_RUNTIME
export SMOKE_GW_TOKEN="register-release-smoke-service-token-7041"
export SMOKE_ADMIN_TOKEN="register-release-smoke-admin-token-7041"
mkdir -p "${PI_CODING_AGENT_DIR}" "${TEMP_RUNTIME}/work" "${HOLD_DIR}"
: >"${STUB_LOG}"
cd "${PROJECT_ROOT}"
echo "== Register release smoke test =="
if [[ "${SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
# An enterprise endpoint on a private address is the host operator's call: the stub is on loopback.
printf 'export MINDSTONE_ENTERPRISE_PRIVATE_HOSTS=1\n' >"${TEMP_RUNTIME}/env.local"

python3 - <<'PY'
import json, os, pathlib
root = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"])
p = root / "mindstone" / "config.json"
c = json.loads(p.read_text())
gw = c.setdefault("gateway", {})
gw["auth"] = {"mode": "token", "tokenEnv": "SMOKE_GW_TOKEN"}
gw["admin"] = {"tokenEnv": "SMOKE_ADMIN_TOKEN"}
c["routing"] = {"mode": "pi-session", "defaultAgentId": "default", "pi": {"gatewayBuiltinTools": [], "noExtensions": True, "noSkills": True, "noContextFiles": True}}
c["workspace"] = {"root": str(root / "work")}
c.setdefault("memory", {})["autoRecall"] = False
p.write_text(json.dumps(c, indent=2) + "\n")
PY

# The stub: GET .../models answers one model. Under /fail-… it answers 500 (a listing that fails); under /hold-<x>/ it
# writes the request down and then waits until $HOLD_DIR/<x> exists, so a check can change something while the
# registration is between binding its secrets and taking the admin write lock.
node -e '
const fs = require("fs");
require("http").createServer((req, res) => {
  req.resume();
  req.on("end", () => {
    fs.appendFileSync(process.env.STUB_LOG, JSON.stringify({ method: req.method, path: req.url }) + "\n");
    if (!(req.method === "GET" && req.url.endsWith("/models"))) { res.writeHead(404); res.end(); return; }
    const answer = () => { res.writeHead(200, { "content-type": "application/json" }); res.end(JSON.stringify({ data: [{ id: "m1" }] })); };
    if (req.url.includes("/fail-")) { res.writeHead(500); res.end("listing failed"); return; }
    const hold = /\/hold-([a-z0-9]+)\//.exec(req.url);
    if (!hold) { answer(); return; }
    const started = Date.now();
    const wait = () => { if (fs.existsSync(`${process.env.HOLD_DIR}/${hold[1]}`) || Date.now() - started > 30000) answer(); else setTimeout(wait, 25); };
    wait();
  });
}).listen(Number(process.env.STUB_PORT), "127.0.0.1");' &
stub_pid=$!

NODE_OPTIONS="" ./scripts/start-gateway.sh >>"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
up=0
for _ in $(seq 1 60); do curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1 && { up=1; break; }; sleep 0.5; done
[[ "${up}" == "1" ]] || { echo "FAIL setup: the gateway did not start" >&2; tail -n 30 "${TEMP_RUNTIME}/gateway.log" >&2; exit 1; }

status=0
node --input-type=module <<'JS' || status=$?
import fs from "node:fs";
const { GATEWAY_PORT, STUB_PORT, SMOKE_GW_TOKEN, SMOKE_ADMIN_TOKEN, MINDSTONE_AGENT_DATA_DIR, PI_CODING_AGENT_DIR, STUB_LOG, HOLD_DIR, TEMP_RUNTIME } = process.env;
const keepGoing = process.env.SMOKE_KEEP_GOING === "1";
const base = `http://127.0.0.1:${GATEWAY_PORT}`;
const stub = `http://127.0.0.1:${STUB_PORT}`;
// The address the secrets are bound to (scheme, host and port), and the stub under its other name: another address.
const A = `http://127.0.0.1:${STUB_PORT}`;
const ALT = `http://localhost:${STUB_PORT}`;
const admin = { authorization: `Bearer ${SMOKE_GW_TOKEN}`, "x-mindstone-admin-token": SMOKE_ADMIN_TOKEN, "x-mindstone-user-role": "admin", "x-mindstone-user-id": "smoke-admin", "content-type": "application/json" };
const S1 = "enterprise-openai.secret";
const S2 = "enterprise-openai.header-x-extra";
const P = "local-openai.key";
const values = { [S1]: "rr-value-ent-key-7041", [S2]: "rr-value-ent-header-7042", [P]: "rr-value-local-key-7043" };
const ENT = "/admin/providers/enterprise/enterprise-openai";
const PRESET = "/admin/providers/openai-compatible";
const agentDir = PI_CODING_AGENT_DIR;
const recordsFile = `${MINDSTONE_AGENT_DATA_DIR}/admin/secret-owners.json`;
let failures = 0;
function fail(row, message) {
  failures += 1;
  console.error(`FAIL ${row}: ${message}`);
  if (!keepGoing) process.exit(1);
}
const ok = (text) => console.log(`ok: ${text}`);
async function call(method, route, body) {
  const reply = await fetch(`${base}${route}`, { method, headers: admin, ...(body === undefined ? {} : { body: JSON.stringify(body) }), signal: AbortSignal.timeout(60000) });
  const text = await reply.text();
  let json;
  try { json = JSON.parse(text); } catch { json = undefined; }
  return { status: reply.status, text, json };
}
const records = () => (fs.existsSync(recordsFile) ? JSON.parse(fs.readFileSync(recordsFile, "utf8")).owners : {});
const boundTo = (name) => records()[name]?.address;
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
async function until(what, test, ms = 20000) {
  const started = Date.now();
  while (Date.now() - started < ms) { if (test()) return true; await sleep(25); }
  throw new Error(`timed out waiting for ${what}`);
}
const stubSaw = (segment) => fs.readFileSync(STUB_LOG, "utf8").includes(`/${segment}/`);
// The agent folder as each row starts: a models.json and an auth.json Pi reads, no lock, the folder writable.
function resetAgentDir() {
  fs.chmodSync(agentDir, 0o700);
  for (const name of ["models.json", "auth.json", "models.json.lock", "models-target.json"]) {
    const path = `${agentDir}/${name}`;
    try { fs.chmodSync(path, 0o700); } catch {}
    fs.rmSync(path, { recursive: true, force: true });
  }
  fs.writeFileSync(`${agentDir}/models.json`, JSON.stringify({ providers: {} }, null, 2) + "\n", { mode: 0o600 });
  fs.writeFileSync(`${agentDir}/auth.json`, "{}\n", { mode: 0o600 });
}
// Each named secret stored again: a key entered again is unbound until its next registration binds it.
async function fresh(row, ...names) {
  resetAgentDir();
  for (const name of names) {
    const stored = await call("POST", `/admin/secrets/${name}`, { value: values[name] });
    if (stored.status !== 200) fail(row, `storing ${name} again answered ${stored.status} ${stored.text.slice(0, 200)}`);
    if (boundTo(name)) fail(row, `${name} is still bound after it was stored again: ${boundTo(name)}`);
  }
}
// The path ran: the answer is the refusal (or success) the row makes, by status and text.
function ran(row, answer, status, text) {
  if (answer.status !== status || !answer.text.includes(text)) {
    fail(`${row} ran`, `answered ${answer.status}, not ${status} with "${text}": ${answer.text.slice(0, 300)}`);
    return false;
  }
  return true;
}
// The release runs under the admin write lock, in the same hold as the refusal and before any other admin request, but
// the answer can reach this process a moment before the records file is written: allowed 2 s.
async function released(row, name) {
  const started = Date.now();
  while (boundTo(name) === A && Date.now() - started < 2000) await sleep(20);
  if (boundTo(name) === A) fail(`${row} released`, `${name} is still bound to ${A} 2 s after the registration ended without completing (record: ${JSON.stringify(records()[name])})`);
  else ok(`${row}: ${name} is not bound to the registration's address`);
}
// A binding that must stay: checked at once and again after 500 ms, so a release that lands late is seen.
async function kept(row, name, why) {
  for (const delay of [0, 500]) {
    await sleep(delay);
    if (boundTo(name) !== A) { fail(`${row} kept`, `${why}: ${name} is bound to ${boundTo(name)} (record: ${JSON.stringify(records()[name])})`); return; }
  }
  ok(why);
}

const granted = await call("POST", "/admin/permissions/advanced", { enabled: true, confirm: "enable advanced settings" });
if (granted.status !== 200) fail("setup", `granting advanced settings answered ${granted.status}`);
const isRoot = typeof process.getuid === "function" && process.getuid() === 0;

// E1: the model listing fails.
await fresh("E1", S1);
if (ran("E1", await call("POST", ENT, { secret: S1, baseUrl: `${stub}/fail-e1/v1` }), 422, "couldn't list models")) await released("E1", S1);

// E2: the advanced-settings permission is revoked while the listing runs.
await fresh("E2", S1);
{
  const pending = call("POST", ENT, { secret: S1, baseUrl: `${stub}/hold-e2/v1` });
  await until("the E2 listing", () => stubSaw("hold-e2"));
  const revoked = await call("POST", "/admin/permissions/advanced", { enabled: false });
  if (revoked.status !== 200) fail("E2", `revoking advanced settings answered ${revoked.status}`);
  fs.writeFileSync(`${HOLD_DIR}/e2`, "");
  const answer = await pending;
  await call("POST", "/admin/permissions/advanced", { enabled: true, confirm: "enable advanced settings" });
  if (ran("E2", answer, 403, "advanced-settings permission")) await released("E2", S1);
}

// E3: models.json doesn't parse.
await fresh("E3", S1);
fs.writeFileSync(`${agentDir}/models.json`, "{ not json");
if (ran("E3", await call("POST", ENT, { secret: S1, baseUrl: `${stub}/e3/v1`, models: ["m1"] }), 409, "models.json can't be read")) await released("E3", S1);

// E4: the provider has settings made on the gateway host.
await fresh("E4", S1);
fs.writeFileSync(`${agentDir}/models.json`, JSON.stringify({ providers: { "enterprise-openai": { baseUrl: `${stub}/e4/v1`, api: "openai-completions", apiKey: "configured-in-auth-json", modelOverrides: {}, models: [{ id: "m1" }] } } }));
if (ran("E4", await call("POST", ENT, { secret: S1, baseUrl: `${stub}/e4/v1`, models: ["m1"] }), 409, "settings made on the gateway host")) await released("E4", S1);

// E5: auth.json doesn't parse.
await fresh("E5", S1);
fs.writeFileSync(`${agentDir}/auth.json`, "{ not json");
if (ran("E5", await call("POST", ENT, { secret: S1, baseUrl: `${stub}/e5/v1`, models: ["m1"] }), 409, "auth.json can't be read")) await released("E5", S1);

// E6: the provider has a sign-in made on the gateway host.
await fresh("E6", S1);
fs.writeFileSync(`${agentDir}/auth.json`, JSON.stringify({ "enterprise-openai": { type: "oauth", access: "rr-access", refresh: "rr-refresh", expires: 0 } }));
if (ran("E6", await call("POST", ENT, { secret: S1, baseUrl: `${stub}/e6/v1`, models: ["m1"] }), 409, "sign-in made on the gateway host")) await released("E6", S1);

// E7: two secrets, both bound before the listing; while it runs, the second is bound to another address, so binding
// it under the lock is refused. The first, which the lock's bind stamped afresh, is released; the second stays where
// the other registration bound it.
await fresh("E7", S1, S2);
{
  const pending = call("POST", ENT, { secret: S1, baseUrl: `${stub}/hold-e7/v1`, headers: { "X-Extra": { secret: S2 } } });
  await until("the E7 listing", () => stubSaw("hold-e7"));
  if (boundTo(S1) !== A || boundTo(S2) !== A) fail("E7", `the secrets weren't both bound before the listing: ${JSON.stringify(records())}`);
  const owners = records();
  owners[S2] = { ...owners[S2], address: ALT, boundAt: "2026-12-21T00:00:00.000Z#e7other", boundBy: "registration" };
  fs.writeFileSync(recordsFile, `${JSON.stringify({ owners }, null, 2)}\n`, { mode: 0o600 });
  fs.writeFileSync(`${HOLD_DIR}/e7`, "");
  const answer = await pending;
  if (ran("E7", answer, 422, S2)) {
    await released("E7", S1);
    if (boundTo(S2) !== ALT) fail("E7 other binding", `${S2}, bound to ${ALT} by another registration, is now bound to ${boundTo(S2)}`);
  }
}

// E8: auth.json can't be written (the agent folder is read-only). Root writes it anyway, so this row needs another user.
if (isRoot) {
  console.log("NOT RUN (root can write a read-only folder, so auth.json is written): E8");
} else {
  await fresh("E8", S1);
  fs.chmodSync(agentDir, 0o500);
  const answer = await call("POST", ENT, { secret: S1, baseUrl: `${stub}/e8/v1`, models: ["m1"] });
  fs.chmodSync(agentDir, 0o700);
  if (ran("E8", answer, 409, "auth.json can't be written")) await released("E8", S1);
}

// E9: models.json is a link (refused), and auth.json is put back.
await fresh("E9", S1);
fs.writeFileSync(`${agentDir}/models-target.json`, JSON.stringify({ providers: {} }));
fs.rmSync(`${agentDir}/models.json`);
fs.symlinkSync(`${agentDir}/models-target.json`, `${agentDir}/models.json`);
if (ran("E9", await call("POST", ENT, { secret: S1, baseUrl: `${stub}/e9/v1`, models: ["m1"] }), 409, "link")) await released("E9", S1);

// E10: models.json can't be written (its lock can't be had) and auth.json can't be put back: the 500. While the
// gateway waits on the lock, auth.json, which it has just written, is replaced with a folder.
await fresh("E10", S1);
{
  fs.mkdirSync(`${agentDir}/models.json.lock`);
  const pending = call("POST", ENT, { secret: S1, baseUrl: `${stub}/e10/v1`, models: ["m1"] });
  await until("auth.json to hold the E10 key", () => { try { return fs.readFileSync(`${agentDir}/auth.json`, "utf8").includes(values[S1]); } catch { return false; } });
  fs.renameSync(`${agentDir}/auth.json`, `${agentDir}/auth.json.away`);
  fs.mkdirSync(`${agentDir}/auth.json`);
  const answer = await pending;
  if (ran("E10", answer, 500, "still holds this registration's key")) await released("E10", S1);
}

// E11: a registration that completes keeps its binding.
await fresh("E11", S1);
if (ran("E11", await call("POST", ENT, { secret: S1, baseUrl: `${stub}/e11/v1`, models: ["m1"] }), 200, '"providerId"')) await kept("E11", S1, "E11: a completed registration keeps its binding");

// E12: a later registration at the same address that fails leaves the binding the completed one relies on.
resetAgentDir();
if (ran("E12", await call("POST", ENT, { secret: S1, baseUrl: `${stub}/fail-e12/v1` }), 422, "couldn't list models")) await kept("E12", S1, "E12: a failed registration leaves the binding a completed one relies on");

// E13: two registrations at the same address. X binds the key and waits on its listing; Y, with its models given,
// relies on the same binding and completes. X then fails late (models.json is a link): the binding Y relies on stays.
await fresh("E13", S1);
{
  const x = call("POST", ENT, { secret: S1, baseUrl: `${stub}/hold-e13/v1` });
  await until("the E13 listing", () => stubSaw("hold-e13"));
  const y = await call("POST", ENT, { secret: S1, baseUrl: `${stub}/e13y/v1`, models: ["m1"] });
  if (y.status !== 200) fail("E13", `the second registration (Y) answered ${y.status}, not 200: ${y.text.slice(0, 200)}`);
  fs.writeFileSync(`${agentDir}/models-target.json`, fs.readFileSync(`${agentDir}/models.json`));
  fs.rmSync(`${agentDir}/models.json`);
  fs.symlinkSync(`${agentDir}/models-target.json`, `${agentDir}/models.json`);
  fs.writeFileSync(`${HOLD_DIR}/e13`, "");
  if (ran("E13", await x, 409, "link")) await kept("E13", S1, "E13: a late failure leaves the binding a registration that completed since relies on");
}

// P1: the preset route, models.json is a link.
await fresh("P1", P);
fs.writeFileSync(`${agentDir}/models-target.json`, JSON.stringify({ providers: {} }));
fs.rmSync(`${agentDir}/models.json`);
fs.symlinkSync(`${agentDir}/models-target.json`, `${agentDir}/models.json`);
if (ran("P1", await call("POST", PRESET, { secret: P, baseUrl: `${stub}/p1/v1`, models: ["m1"] }), 409, "link")) await released("P1", P);

// P2: the preset route, the listing fails.
await fresh("P2", P);
if (ran("P2", await call("POST", PRESET, { secret: P, baseUrl: `${stub}/fail-p2/v1` }), 422, "couldn't list models")) await released("P2", P);

// P3: the preset route, a registration that completes keeps its binding.
await fresh("P3", P);
if (ran("P3", await call("POST", PRESET, { secret: P, baseUrl: `${stub}/p3/v1`, models: ["m1"] }), 200, '"providerId"')) await kept("P3", P, "P3: a completed preset registration keeps its binding");

// P4: two registrations at the same address. X binds the key and waits on its listing; Y, with its models given,
// relies on the same binding and completes. X then fails late (models.json is a link): the binding Y relies on stays.
await fresh("P4", P);
{
  const x = call("POST", PRESET, { secret: P, baseUrl: `${stub}/hold-p4/v1` });
  await until("the P4 listing", () => stubSaw("hold-p4"));
  const y = await call("POST", PRESET, { secret: P, baseUrl: `${stub}/p4y/v1`, models: ["m1"] });
  if (y.status !== 200) fail("P4", `the second registration (Y) answered ${y.status}, not 200: ${y.text.slice(0, 200)}`);
  fs.writeFileSync(`${agentDir}/models-target.json`, fs.readFileSync(`${agentDir}/models.json`));
  fs.rmSync(`${agentDir}/models.json`);
  fs.symlinkSync(`${agentDir}/models-target.json`, `${agentDir}/models.json`);
  fs.writeFileSync(`${HOLD_DIR}/p4`, "");
  if (ran("P4", await x, 409, "link")) await kept("P4", P, "P4: a late failure leaves the binding a registration that completed since relies on");
}

resetAgentDir();
if (failures) process.exit(1);
JS
if [[ "${status}" != "0" ]]; then
  echo "--- gateway log" >&2; tail -n 30 "${TEMP_RUNTIME}/gateway.log" >&2 || true
  echo "== Register release smoke FAILED ==" >&2
  exit 1
fi
echo "== Register release smoke test passed =="
