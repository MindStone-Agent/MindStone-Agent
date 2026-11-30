#!/usr/bin/env bash
set -euo pipefail

# Synapse connector smoke:
#   1. units: config validation (required fields, mentionsOnly default true,
#      no hardcoded server), message mapping, chain limit keys, backoff
#      schedule, token-file mode check, body splitting
#   2. end-to-end against a LOCAL stub Synapse server (same execution path as
#      live): first start doesn't replay history; a mention gets a reply in the
#      same channel (reply_to) and thread (thread_id); a non-mention and our
#      own post are ignored; the chain limit stops an agent loop until a human
#      posts; the cursor persists and a restart neither replays nor skips;
#      HTTP 500 and network errors back off exponentially and recover; a 401
#      backs off long with an error status, logs once, and recovers from a
#      rotated token file; mentionsOnly=false answers a non-mention
#   3. a token file readable by group/others is refused at startup (status +
#      doctor say so; no request reaches the server; /health stays 200)
#   4. the token string never appears in logs, status, doctor or runtime files
#   Binds gateway port base+41 + stub port base+42 — serialize per smoke protocol.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-synapse-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 41))"
STUB_PORT="$((SMOKE_PORT_BASE + 42))"
STUB_URL="http://127.0.0.1:${STUB_PORT}"
LOG_DIR="${TEMP_RUNTIME}/logs"
mkdir -p "${LOG_DIR}"
GATEWAY_LOG="${LOG_DIR}/gateway.log"

cleanup() {
  if [[ -n "${gateway_pid:-}" ]]; then
    kill "${gateway_pid}" >/dev/null 2>&1 || true
    wait "${gateway_pid}" >/dev/null 2>&1 || true
  fi
  if [[ -n "${stub_pid:-}" ]]; then
    kill "${stub_pid}" >/dev/null 2>&1 || true
    wait "${stub_pid}" >/dev/null 2>&1 || true
  fi
  if [[ "${KEEP_SMOKE_RUNTIME:-0}" != "1" ]]; then rm -rf "${TEMP_RUNTIME}"; else echo "runtime kept at ${TEMP_RUNTIME}" >&2; fi
}
trap cleanup EXIT

fail() {
  echo "FAIL: $*" >&2
  echo "--- gateway log (tail) ---" >&2
  tail -40 "${GATEWAY_LOG}" >&2 2>/dev/null || true
  exit 1
}

# A distinctive token: if any part of the pipeline leaks it, the grep finds it.
SMOKE_TOKEN="syn-smoke-7Q4xNEVERLOG91c2d8"
ROTATED_TOKEN="syn-rotated-K2m9NEVERLOG55e1"

export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export STUB_SYNAPSE_PORT="${STUB_PORT}"
export STUB_SYNAPSE_TOKEN="${SMOKE_TOKEN}"
export STUB_SYNAPSE_HANDLE="assistant"
export STUB_SYNAPSE_CHANNELS="general,ops"

cd "${PROJECT_ROOT}"

echo "== Synapse connector smoke test =="

npm run build:mindstone >/dev/null
./scripts/init-runtime.sh >"${LOG_DIR}/init.log"

RUNTIME_DATA="${TEMP_RUNTIME}/mindstone"
TOKEN_FILE="${RUNTIME_DATA}/secrets/synapse.token"
STATUS_FILE="${RUNTIME_DATA}/connectors/synapse/status.json"
CURSOR_FILE="${RUNTIME_DATA}/connectors/synapse/cursors.json"
mkdir -p "$(dirname "${TOKEN_FILE}")"
printf '%s\n' "${SMOKE_TOKEN}" >"${TOKEN_FILE}"
chmod 600 "${TOKEN_FILE}"

# --- 1. Units ---------------------------------------------------------------
UNIT_DIR="${TEMP_RUNTIME}/unit" MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" npx tsx <<'TS'
import assert from "node:assert/strict";
import { chmodSync, mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import {
  SynapseChainLimit,
  normalizeSynapseChannel,
  parseSynapseConfig,
  readSynapseToken,
  splitSynapseBody,
  synapseBackoffMs,
  synapseMessageToInbound,
  type SynapseMessage,
} from "./packages/mindstone-gateway/src/index.ts";

// Config: the four required fields, nothing hardcoded, mentionsOnly defaults to true.
const minimal = { baseUrl: "https://synapse.example/", tokenFile: "secrets/synapse.token", handle: "@Assistant", channels: ["#general", "ops", "general"] };
const ok = parseSynapseConfig(minimal);
assert.ok(ok.ok, JSON.stringify(ok));
if (ok.ok) {
  assert.equal(ok.config.mentionsOnly, true, "mentionsOnly defaults to true");
  assert.equal(ok.config.baseUrl, "https://synapse.example");
  assert.equal(ok.config.handle, "assistant");
  assert.deepEqual(ok.config.channels, ["general", "ops"]);
  assert.equal(ok.config.chainLimitPerThread, 1);
}
const empty = parseSynapseConfig({});
assert.equal(empty.ok, false);
if (!empty.ok) {
  for (const field of ["baseUrl", "tokenFile", "handle", "channels"]) {
    assert.ok(empty.errors.some((error) => error.startsWith(field)), `missing ${field} is reported`);
  }
}
const bad = parseSynapseConfig({ ...minimal, baseUrl: "ftp://synapse.example", tokenEnv: "X", channels: ["Not A Slug!"], mentionsOnly: "yes", pollMs: 5 });
assert.equal(bad.ok, false);
if (!bad.ok) {
  assert.ok(bad.errors.some((e) => e.includes("http")), "non-http baseUrl refused");
  assert.ok(bad.errors.some((e) => e.includes("tokenFile only")), "tokenEnv refused");
  assert.ok(bad.errors.some((e) => e.includes("not a valid channel slug")), "bad slug refused");
  assert.ok(bad.errors.some((e) => e.startsWith("mentionsOnly")), "non-boolean mentionsOnly refused");
  assert.ok(bad.errors.some((e) => e.startsWith("pollMs")), "pollMs below the floor refused");
}
const creds = parseSynapseConfig({ ...minimal, baseUrl: "https://user:pw@synapse.example" });
assert.equal(creds.ok, false, "credentials in baseUrl refused");
assert.equal(normalizeSynapseChannel("channel:#Ops"), "ops");

// Mapping: root vs thread, mention flag, mentionsOnly=false treats everything as addressed.
const msg = (over: Partial<SynapseMessage>): SynapseMessage => ({
  id: "m1", channel: "general", threadId: null, replyTo: null, senderHandle: "alice", senderKind: "human",
  body: "hi", createdAt: "2026-01-01T00:00:00Z", mentionedHandles: [], ...over,
});
const root = synapseMessageToInbound(msg({ mentionedHandles: ["assistant"] }), { handle: "assistant", mentionsOnly: true });
assert.equal(root.chatType, "channel");
assert.equal(root.chatId, "general");
assert.equal(root.threadId, undefined);
assert.equal(root.mentioned, true);
assert.equal(root.senderId, "alice");
const threaded = synapseMessageToInbound(msg({ threadId: "t1" }), { handle: "assistant", mentionsOnly: true });
assert.equal(threaded.chatType, "thread");
assert.equal(threaded.threadId, "t1");
assert.equal(threaded.mentioned, false);
assert.equal(synapseMessageToInbound(msg({}), { handle: "assistant", mentionsOnly: false }).mentioned, true);

// Chain limit: one autonomous reply per thread; another agent doesn't reset it; a human does;
// an un-threaded reply to our post joins the same key.
const chain = new SynapseChainLimit(1);
const k1 = chain.observe(msg({ id: "a1", senderHandle: "otherbot", senderKind: "agent", threadId: "t9" }));
assert.ok(chain.canReply(k1));
chain.recordReply(k1, ["p1"]);
assert.equal(chain.canReply(chain.observe(msg({ id: "a2", senderHandle: "otherbot", senderKind: "agent", threadId: "t9" }))), false);
assert.equal(chain.canReply(chain.observe(msg({ id: "h1", senderHandle: "alice", senderKind: "human", threadId: "t9" }))), true);
const r1 = chain.observe(msg({ id: "r1", senderHandle: "otherbot", senderKind: "agent" }));
chain.recordReply(r1, ["p2"]);
const r2 = chain.observe(msg({ id: "r2", senderHandle: "otherbot", senderKind: "agent", replyTo: "p2" }));
assert.equal(r2, r1, "a reply to our un-threaded post stays in the same chain key");
assert.equal(chain.canReply(r2), false);
assert.throws(() => new SynapseChainLimit(0));

// Backoff: base, doubling, capped.
assert.deepEqual([1, 2, 3, 4, 5, 6].map((n) => synapseBackoffMs(n, 200, 1600)), [200, 400, 800, 1600, 1600, 1600]);

// Token file: 600 and 400 accepted, 640/644 refused with a clear message naming the mode, never the token.
const dir = process.env.UNIT_DIR!;
mkdirSync(dir, { recursive: true });
const file = join(dir, "unit.token");
writeFileSync(file, "unit-secret-value\n");
chmodSync(file, 0o600);
const good = readSynapseToken(file, "linux");
assert.ok(good.ok && good.token === "unit-secret-value");
chmodSync(file, 0o400);
assert.ok(readSynapseToken(file, "linux").ok);
for (const mode of [0o640, 0o644, 0o604]) {
  chmodSync(file, mode);
  const refused = readSynapseToken(file, "linux");
  assert.equal(refused.ok, false, `mode ${mode.toString(8)} refused`);
  if (!refused.ok) {
    assert.ok(refused.error.includes(`mode ${mode.toString(8)}`) && refused.error.includes("600"), refused.error);
    assert.ok(!refused.error.includes("unit-secret-value"));
  }
}
assert.equal(readSynapseToken(join(dir, "missing.token"), "linux").ok, false);

// Long replies split under the server's 16 000-character limit.
const parts = splitSynapseBody("a".repeat(40_000));
assert.ok(parts.length === 3 && parts.every((part) => part.length <= 15_000));
assert.deepEqual(splitSynapseBody("short"), ["short"]);
console.log("synapse unit assertions passed");
TS

# --- 2. End-to-end against the stub -----------------------------------------
node scripts/stub-synapse-server.mjs >"${LOG_DIR}/stub.log" 2>&1 &
stub_pid=$!
for _ in $(seq 1 40); do
  curl -s "${STUB_URL}/_test/posted" >/dev/null 2>&1 && break
  sleep 0.25
done

write_config() {
  MENTIONS_ONLY="$1" node <<'NODE'
const { readFileSync, writeFileSync } = require("node:fs");
const configPath = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/config.json`;
const config = JSON.parse(readFileSync(configPath, "utf8"));
config.routing = { mode: "mock", defaultAgentId: "default", defaultModel: "mindstone/mock", mock: { responsePrefix: "Mock response" } };
config.gateway = { ...(config.gateway ?? {}), auth: { mode: "none" } };
config.session = { mode: "per_surface" };
config.channels = {
  synapse: {
    enabled: true,
    baseUrl: `http://127.0.0.1:${process.env.STUB_SYNAPSE_PORT}`,
    tokenFile: "secrets/synapse.token",
    handle: "assistant",
    channels: ["general", "ops"],
    mentionsOnly: process.env.MENTIONS_ONLY === "true",
    allowedSenders: ["*"],
    pollMs: 100,
    queueDrainMs: 250,
    httpTimeoutMs: 2000,
    backoffBaseMs: 200,
    backoffMaxMs: 1600,
    authBackoffMs: 3000,
  },
};
writeFileSync(configPath, `${JSON.stringify(config, null, 2)}\n`);
NODE
}

start_gateway() {
  ./scripts/start-gateway.sh >>"${GATEWAY_LOG}" 2>&1 &
  gateway_pid=$!
  for _ in $(seq 1 40); do
    curl -s "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1 && return 0
    sleep 0.25
  done
  fail "gateway did not come up"
}

stop_gateway() {
  kill "${gateway_pid}" >/dev/null 2>&1 || true
  wait "${gateway_pid}" >/dev/null 2>&1 || true
  unset gateway_pid
}

# push '<json>' -> prints the created message id
push() {
  curl -s -X POST "${STUB_URL}/_test/push" -H "Content-Type: application/json" -d "$1" | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>console.log(JSON.parse(d).id))'
}

posted_json() { curl -s "${STUB_URL}/_test/posted"; }
posted_count() { posted_json | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>console.log(JSON.parse(d).posted.length))'; }
request_count() { curl -s "${STUB_URL}/_test/requests" | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>console.log(JSON.parse(d).requests.length))'; }

wait_for_posted() {
  local expected="$1" budget="${2:-60}"
  for _ in $(seq 1 "${budget}"); do
    [[ "$(posted_count)" -ge "${expected}" ]] && return 0
    sleep 0.25
  done
  posted_json >&2; echo >&2
  fail "stub never received ${expected} post(s); got $(posted_count)"
}

# Polls give a message several chances to (wrongly) produce a reply.
assert_posted_stays() {
  local expected="$1"
  sleep 1.5
  [[ "$(posted_count)" -eq "${expected}" ]] || { posted_json >&2; echo >&2; fail "expected ${expected} post(s), got $(posted_count)"; }
}

# last_post_field <field> -> the field of the newest post (null prints as null)
last_post_field() {
  posted_json | FIELD="$1" node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{const p=JSON.parse(d).posted;console.log(String(p[p.length-1][process.env.FIELD]))})'
}

wait_for_status() {
  local pattern="$1"
  for _ in $(seq 1 60); do
    grep -q "${pattern}" "${STATUS_FILE}" 2>/dev/null && return 0
    sleep 0.25
  done
  echo "actual status: $(cat "${STATUS_FILE}" 2>/dev/null || echo '<missing>')" >&2
  fail "status never matched: ${pattern}"
}

wait_for_log() {
  local pattern="$1"
  for _ in $(seq 1 60); do
    grep -q "${pattern}" "${GATEWAY_LOG}" 2>/dev/null && return 0
    sleep 0.25
  done
  fail "gateway log never matched: ${pattern}"
}

# Gaps (ms) between consecutive /v1 requests from index $1 on, with statuses: "gap:status ..."
request_gaps() {
  curl -s "${STUB_URL}/_test/requests" | FROM="$1" node -e '
let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{
  const r=JSON.parse(d).requests.slice(Number(process.env.FROM));
  const out=[];for(let i=1;i<r.length;i++)out.push(`${r[i].t-r[i-1].t}:${r[i-1].status}`);
  console.log(out.join(" "));
})'
}

# assert_backoff <from-index> <failing-status> <expected gaps...>: the failing
# requests are spaced at least ~0.9x the expected backoff and at most +900 ms,
# and the request after the last failure succeeds.
assert_backoff() {
  local from="$1" failing="$2"; shift 2
  curl -s "${STUB_URL}/_test/requests" | FROM="${from}" FAILING="${failing}" EXPECTED="$*" node -e '
let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{
  const r=JSON.parse(d).requests.slice(Number(process.env.FROM));
  const failing=Number(process.env.FAILING);
  const expected=process.env.EXPECTED.split(" ").map(Number);
  const first=r.findIndex(x=>x.status===failing);
  if(first<0){console.error("no failing request recorded");process.exit(1);}
  const seq=r.slice(first,first+expected.length+1);
  if(seq.length<expected.length+1){console.error("not enough requests after the outage",JSON.stringify(seq));process.exit(1);}
  for(let i=0;i<expected.length;i++){
    if(seq[i].status!==failing){console.error(`request ${i} should have failed with ${failing}: ${JSON.stringify(seq[i])}`);process.exit(1);}
    const gap=seq[i+1].t-seq[i].t;
    if(gap<expected[i]*0.9||gap>expected[i]+900){console.error(`gap ${i}: ${gap}ms, expected about ${expected[i]}ms`);process.exit(1);}
  }
  if(seq[expected.length].status!==200){console.error("the request after the outage did not succeed",JSON.stringify(seq[expected.length]));process.exit(1);}
  console.log("gaps ok: "+seq.slice(1).map((x,i)=>x.t-seq[i].t).join(","));
})' || fail "backoff schedule for ${failing} not as expected: $(request_gaps "${from}")"
}

write_config true

# History from before the first start must not be answered.
OLD_ID="$(push '{"channel":"general","sender_handle":"alice","body":"@assistant this is old history"}')"

start_gateway
wait_for_log "authenticated as @assistant"
wait_for_log "watching #general from its newest message"
wait_for_log "watching #ops from its newest message"
wait_for_status '"state": "running"'
assert_posted_stays 0
echo "ok: first start seeds the cursor at the newest message (no history replay)"

# Mention -> reply in the same channel, reply_to the message, no thread.
M1="$(push '{"channel":"general","sender_handle":"alice","body":"@assistant hello there"}')"
wait_for_posted 1
[[ "$(last_post_field channel)" == "general" ]] || fail "reply not in #general"
[[ "$(last_post_field reply_to)" == "${M1}" ]] || fail "reply_to is not the triggering message"
[[ "$(last_post_field thread_id)" == "null" ]] || fail "a top-level mention's reply should not invent a thread"
posted_json | grep -q "Mock response" || fail "reply text is not the routed reply"
# Snapshot the saved #general cursor here; the restart test rolls back to it
# to simulate a crash after replies were sent but before the cursor was saved.
sleep 0.5
EARLY_CURSOR="$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).channels.general.cursor)' "${CURSOR_FILE}")"
echo "ok: a mention gets a reply in the same channel (reply_to set)"

# Non-mention ignored (mentionsOnly default); our own post ignored.
push '{"channel":"general","sender_handle":"alice","body":"just chatting, nobody tagged"}' >/dev/null
push '{"channel":"general","sender_handle":"assistant","sender_kind":"agent","body":"@assistant note to self"}' >/dev/null
assert_posted_stays 1
echo "ok: a non-mention and the agent's own post get no reply"

# Thread: the reply carries the same thread_id, in the right channel.
T1="$(push '{"channel":"ops","sender_handle":"alice","body":"thread root"}')"
M2="$(push "{\"channel\":\"ops\",\"sender_handle\":\"alice\",\"body\":\"@assistant in a thread\",\"thread_id\":\"${T1}\"}")"
wait_for_posted 2
[[ "$(last_post_field channel)" == "ops" ]] || fail "thread reply not in #ops"
[[ "$(last_post_field thread_id)" == "${T1}" ]] || fail "thread reply lost its thread_id"
[[ "$(last_post_field reply_to)" == "${M2}" ]] || fail "thread reply_to is wrong"
echo "ok: a threaded mention gets a reply in the same thread"

# Chain limit: another agent in a thread gets one reply, then nothing until a human posts.
T2="$(push '{"channel":"general","sender_handle":"alice","body":"loop test root"}')"
push "{\"channel\":\"general\",\"sender_handle\":\"otherbot\",\"sender_kind\":\"agent\",\"body\":\"@assistant ping\",\"thread_id\":\"${T2}\"}" >/dev/null
wait_for_posted 3
push "{\"channel\":\"general\",\"sender_handle\":\"otherbot\",\"sender_kind\":\"agent\",\"body\":\"@assistant pong\",\"thread_id\":\"${T2}\"}" >/dev/null
assert_posted_stays 3
wait_for_log "chain limit reached in #general"
push "{\"channel\":\"general\",\"sender_handle\":\"alice\",\"body\":\"@assistant carry on\",\"thread_id\":\"${T2}\"}" >/dev/null
wait_for_posted 4
# Un-threaded agent ping-pong: a reply to our reply stays in the same budget.
R1="$(push '{"channel":"general","sender_handle":"otherbot","sender_kind":"agent","body":"@assistant top-level hello"}')"
wait_for_posted 5
OUR_REPLY="$(last_post_field id)"
push "{\"channel\":\"general\",\"sender_handle\":\"otherbot\",\"sender_kind\":\"agent\",\"body\":\"@assistant answering you\",\"reply_to\":\"${OUR_REPLY}\"}" >/dev/null
assert_posted_stays 5
echo "ok: chain limit stops agent loops (threaded and reply_to chains) and a human post restores it"

# Cursor persists; restart neither replays old messages nor skips one sent while down.
grep -q '"general"' "${CURSOR_FILE}" || fail "cursor file has no #general entry"
grep -q '"cursor": "' "${CURSOR_FILE}" || fail "cursor file has no saved cursor"
BEFORE="$(posted_count)"
stop_gateway
# Roll #general back to an early cursor, keeping the remembered message ids:
# the messages answered since then are re-read but must not be answered again.
EARLY_CURSOR="${EARLY_CURSOR}" node -e '
const fs=require("fs");const p=process.argv[1];const c=JSON.parse(fs.readFileSync(p,"utf8"));
c.channels.general.cursor=process.env.EARLY_CURSOR;fs.writeFileSync(p,JSON.stringify(c,null,2));' "${CURSOR_FILE}"
WHILE_DOWN="$(push '{"channel":"general","sender_handle":"alice","body":"@assistant sent while you were down"}')"
start_gateway
wait_for_posted "$((BEFORE + 1))"
[[ "$(last_post_field reply_to)" == "${WHILE_DOWN}" ]] || fail "after restart the reply went to the wrong message"
assert_posted_stays "$((BEFORE + 1))"
DUPES="$(posted_json | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>{const p=JSON.parse(d).posted.map(x=>x.reply_to);console.log(p.length-new Set(p).size)})')"
[[ "${DUPES}" == "0" ]] || fail "a message was answered twice (replay)"
posted_json | grep -q "\"reply_to\":\"${OLD_ID}\"" && fail "pre-start history was answered"
echo "ok: cursor survives a restart with no replay and no skipped message (also after a rollback to an earlier cursor)"

# HTTP 500 x4 -> exponential backoff (200, 400, 800, 1600 ms), then recovery.
R0="$(request_count)"
curl -s -X POST "${STUB_URL}/_test/fail" -H "Content-Type: application/json" -d '{"status":500,"count":4}' >/dev/null
wait_for_log "reachable again after 4 failed attempt"
assert_backoff "${R0}" 500 200 400 800 1600
BEFORE="$(posted_count)"
push '{"channel":"general","sender_handle":"alice","body":"@assistant are you back?"}' >/dev/null
wait_for_posted "$((BEFORE + 1))"
grep -q '"lastError"' "${STATUS_FILE}" && fail "lastError not cleared after recovery: $(cat "${STATUS_FILE}")"
echo "ok: HTTP 500 backs off exponentially and recovers"

# Network errors x3 -> backoff (200, 400, 800 ms), then recovery.
R0="$(request_count)"
curl -s -X POST "${STUB_URL}/_test/drop" -H "Content-Type: application/json" -d '{"count":3}' >/dev/null
wait_for_log "reachable again after 3 failed attempt"
assert_backoff "${R0}" -1 200 400 800
grep -q "network error" "${GATEWAY_LOG}" || fail "network error not logged"
echo "ok: network errors back off and recover"

# 401 -> error status, long backoff (no tight loop), logged once; a rotated token file recovers it.
R0="$(request_count)"
curl -s -X POST "${STUB_URL}/_test/token" -H "Content-Type: application/json" -d "{\"token\":\"${ROTATED_TOKEN}\"}" >/dev/null
wait_for_status '"state": "error"'
grep -q "rejected the token" "${STATUS_FILE}" || fail "status does not explain the 401: $(cat "${STATUS_FILE}")"
sleep 4.5 # spans one auth retry (authBackoffMs 3000)
# Only the 401 answers count: polls already in flight before the switch got 200.
AUTH_REQUESTS="$(curl -s "${STUB_URL}/_test/requests" | FROM="${R0}" node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>console.log(JSON.parse(d).requests.slice(Number(process.env.FROM)).filter(r=>r.status===401).length))')"
[[ "${AUTH_REQUESTS}" -le 2 ]] || fail "tight loop on 401: ${AUTH_REQUESTS} rejected requests in ~4.5s ($(request_gaps "${R0}"))"
[[ "${AUTH_REQUESTS}" -ge 2 ]] || fail "no retry after the auth backoff (${AUTH_REQUESTS} rejected requests)"
[[ "$(grep -c "rejected the token" "${GATEWAY_LOG}")" -eq 1 ]] || fail "401 should be logged once, got $(grep -c "rejected the token" "${GATEWAY_LOG}")"
DOCTOR_AUTH="$(./scripts/mindstone doctor 2>&1 || true)"
grep -q "synapse (Synapse rejected the token" <<<"${DOCTOR_AUTH}" || fail "doctor does not report the Synapse auth error"
printf '%s\n' "${ROTATED_TOKEN}" >"${TOKEN_FILE}"
chmod 600 "${TOKEN_FILE}"
wait_for_log "token accepted; polling resumed"
wait_for_status '"state": "running"'
BEFORE="$(posted_count)"
push '{"channel":"general","sender_handle":"alice","body":"@assistant new token ok?"}' >/dev/null
wait_for_posted "$((BEFORE + 1))"
echo "ok: 401 gives an error status and long backoff, logs once, and recovers from a rotated token file"

# mentionsOnly=false -> a non-mention gets a reply.
stop_gateway
write_config false
start_gateway
wait_for_log "mentionsOnly=false"
sleep 0.5
BEFORE="$(posted_count)"
NM="$(push '{"channel":"general","sender_handle":"alice","body":"no tag here, but answer anyway"}')"
wait_for_posted "$((BEFORE + 1))"
[[ "$(last_post_field reply_to)" == "${NM}" ]] || fail "mentionsOnly=false reply went to the wrong message"
echo "ok: mentionsOnly=false answers a non-mention"
stop_gateway

# --- 3. Token file readable by group/others -> refused ------------------------
write_config true
chmod 644 "${TOKEN_FILE}"
R0="$(request_count)"
start_gateway
wait_for_status '"state": "error"'
grep -q "mode 644" "${STATUS_FILE}" && grep -q "600" "${STATUS_FILE}" || fail "status does not explain the mode refusal: $(cat "${STATUS_FILE}")"
HEALTH_CODE="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${GATEWAY_PORT}/health")"
[[ "${HEALTH_CODE}" == "200" ]] || fail "gateway unhealthy with a refused connector"
sleep 1
[[ "$(request_count)" -eq "${R0}" ]] || fail "the connector contacted the server despite a refused token file"
DOCTOR_OUT="$(./scripts/mindstone doctor 2>&1 || true)"
grep -q "synapse (token file .* has mode 644" <<<"${DOCTOR_OUT}" || { echo "${DOCTOR_OUT}" >&2; fail "doctor does not report the token file mode"; }
grep -q "connector synapse: not started: token file .* has mode 644" "${GATEWAY_LOG}" || fail "the refusal is not in the gateway log"
if grep -i "ownerSenders" <<<"${DOCTOR_OUT}" | grep -q "synapse"; then fail "doctor asks for ownerSenders on synapse, which has no DMs"; fi
STATUS_JSON="$(./scripts/mindstone status --json 2>&1)"
grep -q '"connectorId": "synapse"' <<<"${STATUS_JSON}" || fail "status --json has no synapse connector"
grep -q 'mode 644' <<<"${STATUS_JSON}" || fail "status --json does not show the mode refusal"
stop_gateway
chmod 600 "${TOKEN_FILE}"
echo "ok: a group/world-readable token file is refused; status and doctor say so"

# --- 4. The token never appears anywhere it shouldn't ------------------------
STATUS_TEXT="$(./scripts/mindstone status 2>&1 || true)"
for token in "${SMOKE_TOKEN}" "${ROTATED_TOKEN}"; do
  if grep -q "${token}" "${GATEWAY_LOG}"; then fail "token found in the gateway log"; fi
  for out in "${DOCTOR_AUTH}" "${DOCTOR_OUT}" "${STATUS_JSON}" "${STATUS_TEXT}"; do
    if grep -q "${token}" <<<"${out}"; then fail "token found in doctor/status output"; fi
  done
  # Every runtime file except the token file itself.
  if grep -rl --exclude=synapse.token "${token}" "${RUNTIME_DATA}" >/dev/null 2>&1; then
    fail "token found in runtime files: $(grep -rl --exclude=synapse.token "${token}" "${RUNTIME_DATA}")"
  fi
done
# The stub echoed the rejected token in its 401 detail; the connector must have redacted it.
grep -q "\[redacted\]" "${GATEWAY_LOG}" || fail "expected the echoed token to show up redacted in the log"
echo "ok: the token never appears in logs, status, doctor or runtime files"

echo "Synapse connector smoke test passed."
