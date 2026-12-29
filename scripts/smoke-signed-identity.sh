#!/usr/bin/env bash
# Signed forwarded identity (#394, docs/gateway/SIGNED_IDENTITY.md): a real gateway (mock routing, no model provider)
# in four modes, with Console requests signed by a key pair this run makes (scripts/lib/sign-identity.mjs).
#   Module checks: scripts/smoke-signed-identity-checks.mjs (the vectors, windows, restart rule, keys, scope table,
#   nonce set, enforcement, model rule, the User-session check, config validation, the readers).
#   Mode "no key, flag off" (enforcement off): today's behaviour. An unsigned Admin or User claim answers; a signature
#     header is ignored; /admin/status says nothing verified; the bare token still reads a User's session.
#   Mode "key, flag off" (enforcement on):
#     1. A signed User and a signed Admin chat; /v1/models answers a signed User (chat and request scope).
#     2. An unsigned claim: 401 identity_signature_required on chat, /v1/models, plan and usage.
#     3. Expired, future-skewed, the wrong key, and a tampered user id, role, conversation, model, history and parent
#        id: 401 each.
#     3b. An Admin's chat signature with metadata.agentId and metadata.sessionKey changed: the turn lands in the signed
#        agent and conversation, never the named ones.
#     3c. A signed blank role with the role header then removed: 401.
#     3d. A signed user id with a trailing no-break space or a superscript digit, and a signed conversation id with a
#        trailing no-break space: 401 (the gateway would trim or normalise them); the plain id chats.
#     4. Request scope: tampered method, path, query and one body byte: 401 each, nothing written; the control writes;
#        a signed document upload's body reaches the route.
#     4b. The same request signature twice: the second 401 identity_signature_replayed. After a restart, a signature
#        dated the second before the new process launched: 401 identity_signature_before_restart (the smoke fails if
#        the restart takes too long to tell that from an expiry).
#     4c. With the gateway process started 4 s after the launch, the first signed request after the start's wait: 200
#        (the wait counts from the gateway's first answer, which is never before its own start).
#     5. A chat signature on /admin/status: 403 identity_signature_scope.
#     6. One chat signature on three chat calls: all accepted. 6b. Dated 299 s back accepted, 301 s back refused with
#        the "send it again" text.
#     7. The bare token: the Admin agent answers.
#     8. A signed USER with the admin credential: 403 on admin routes and the price table; usage scope "own", and
#        another user's usage 403. A signed Admin: scope "all".
#     9b. A private key pasted on the host into publicKeys beside the good key, and as a sibling privateKey:
#        GET /admin/config never shows it; the doctor fails on each, naming its place.
#     9. With the advanced-settings permission on, a signed Admin's config write adding a public key, or removing the
#        keys: refused, nothing changed.
#     11. No key, signature or signed message in the gateway log or /admin/logs; refusals logged with a user-id hash,
#        the identity check's 413 for a signed body over 12 MiB included, with no body, signature or user id on its line.
#     12. Admin surfaces must not serve Users' chats: the bare token can't list, read, inject into, send to, abort or
#        continue (owner metadata.sessionKey) a User's Console session, or a case variant of its key, over HTTP, RPC
#        over HTTP, RPC over WebSocket and the REST runs route; the session's transcript is unchanged; a signed Admin's
#        write setting session.defaultSessionKey to it: 422.
#     13. With an agent named "title", a null-model signature on POST with model mindstone/title: 401; without it, the
#        title exception holds; a null-model signature on a chat POST: 401.
#     14. A request signature on POST /v1/chat/completions: 403.
#     15. An unsigned role "admin" claim: 401; the bare token's turn is the install caller's, not the claimed Admin's.
#     17. /admin/status says whether the asking request's signature verified, and with which key.
#     WS. A WebSocket upgrade with an unsigned claim: 401; with the bare token: accepted.
#     12b. A default session stored on the host before enforcement that names a User's conversation is ignored (the bare
#        token's turn uses the main session; the User's transcript is unchanged); the doctor names it and exits non-zero.
#     2 (header alone). An unsigned request with only a conversation id: 401.
#   Mode "key, flag on": Users and the Admin signed; 19. a model-rule refusal is logged; unsigned refused; the bare token answers; the doctor has no
#     identity failure. 20. Users' agents (#552), User 1 owning ua-s1a1 and User 2 owning ua-s2b1:
#     20a. User 1's signed turn reaches ua-s1a1, in its own store and session; nothing in the default store or User 2's.
#     20b. The same turn unsigned, or signed with a key the gateway doesn't hold: 401, the same bytes for a listed agent
#        and an unknown id, and nothing stored for either agent.
#     20c. User 1's valid signature naming User 2's agent: the same 404 bytes as an unknown id, on both turn routes,
#        and nothing stored for User 2's agent; the bare token naming User 1's agent (model or metadata): the same;
#        User 1's signature sent with User 2's headers: 401.
#     20d. A session key of User 2's agent: named by the bare token, 400 reserved_session_key on chat completions,
#        REST and RPC history; named in a signed User 1 turn's metadata, dropped (the turn stays in User 1's session),
#        and User 2's transcript unchanged.
#     20e. /v1/models lists a User agent to its owner only; the bare token is listed none.
#   Mode "key setting not readable as keys" (18): publicKeys as a string, a misspelled publicKey, then null: an
#     unsigned and a signed claim are refused, the bare token answers, the doctor fails and exits non-zero, the start log says no key is
#     usable; a block under a misspelled name (consoleidentity, consoleIdentiy): the doctor warns and names it.
#   Mode "no key, flag on" (16): every identity-bearing request is refused, signed or not; the bare token answers on the
#     Admin agent; the doctor fails (identity.consoleKey); the start log says so, and has the warning for Users' agents
#     with no usable Console key (absent in mode "key, flag on").
#   Mode "an empty key list, flag on" (16b): gateway.consoleIdentity is {"publicKeys": []} with Users' agents on, so
#     signed identity is enforced with nothing to verify: User 1's unsigned (forged) turn to their own User agent and
#     their unsigned /v1/models are 401 identity_signature_required, a signed turn is 401 identity_signature_invalid,
#     nothing is stored, the bare token answers on the Admin agent and the doctor fails; the start log has the warning.
# Binds gateway port base+140. SKIP_BUILD=1 skips the build; SMOKE_MODULE_ONLY=1 runs the module checks only. Every assertion prints "ok" or "FAIL"; the run goes on
# after a failure and exits 1 at the end if any failed.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-signed-identity-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 140))"
stop_gateway() {
  if [[ -n "${gateway_pid:-}" ]]; then kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; fi
  gateway_pid=""
}
# The run's status survives the cleanup, and a run that stops before its last line (an unbound variable, say, which
# bash 3.2 reports to an EXIT trap as status 0) fails: only reaching the end sets `completed`.
completed=""
cleanup() {
  local status=$?
  stop_gateway
  rm -rf "${TEMP_RUNTIME}"
  if [[ -z "${completed}" && "${status}" -eq 0 ]]; then echo "ERROR: the smoke stopped before its end" >&2; status=1; fi
  exit "${status}"
}
trap cleanup EXIT
# SMOKE_SELFTEST_UNBOUND=1 (the harness self-test): stop here on an unbound variable, which must fail the run.
if [[ "${SMOKE_SELFTEST_UNBOUND:-}" == "1" ]]; then echo "${SMOKE_SELFTEST_NOT_SET}"; fi
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export PI_CODING_AGENT_DIR="${TEMP_RUNTIME}/pi-agent"
export SIGNED_SMOKE_TOKEN="signed-identity-smoke-service-token"
export SIGNED_SMOKE_ADMIN_TOKEN="signed-identity-smoke-admin-credential"
export PROJECT_ROOT
GATEWAY_LOG="${TEMP_RUNTIME}/mindstone/gateway/gateway.log"
export GATEWAY_LOG
cd "${PROJECT_ROOT}"
echo "== Signed forwarded identity smoke test =="
if [[ "${SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
mkdir -p "$(dirname "${GATEWAY_LOG}")"

failed_blocks=0
block() { "$@" || failed_blocks=$((failed_blocks + 1)); }

echo "-- module checks"
block node scripts/smoke-signed-identity-checks.mjs
# SMOKE_MODULE_ONLY=1 (the mutation script, for a mutant the module checks cover): stop here.
if [[ "${SMOKE_MODULE_ONLY:-}" == "1" ]]; then
  if [[ "${failed_blocks}" -gt 0 ]]; then echo "Signed forwarded identity smoke test: module checks failed"; exit 1; fi
  echo "Signed forwarded identity smoke test: module checks passed (module checks only)."
  completed=1
  exit 0
fi

# Two key pairs made here: the Console's (configured) and another (never configured).
eval "$(node --input-type=module -e '
import { generateIdentityKeys } from "./scripts/lib/sign-identity.mjs";
const key = generateIdentityKeys(), other = generateIdentityKeys();
console.log(`export SMOKE_PRIVATE_KEY="${key.privateKey}" SMOKE_PUBLIC_KEY="${key.publicKey}" SMOKE_KID="${key.kid}" OTHER_PRIVATE_KEY="${other.privateKey}" OTHER_PUBLIC_KEY="${other.publicKey}"`);
')"

# The client every Node block below imports.
cat >"${TEMP_RUNTIME}/client.mjs" <<'JS'
import { readFileSync } from "node:fs";
import { SIGNATURE_HEADER, randomNonce, signIdentity, signedHeaders } from "./lib/sign-identity.mjs";
export { SIGNATURE_HEADER, randomNonce, signIdentity, signedHeaders };
export const base = `http://127.0.0.1:${process.env.MINDSTONE_AGENT_GATEWAY_PORT}`;
export const TOKEN = { authorization: `Bearer ${process.env.SIGNED_SMOKE_TOKEN}` };
export const ADMIN_CREDENTIAL = { "x-mindstone-admin-token": process.env.SIGNED_SMOKE_ADMIN_TOKEN };
export const KEY = process.env.SMOKE_PRIVATE_KEY;
export const OTHER_KEY = process.env.OTHER_PRIVATE_KEY;
export const ADMIN = { "x-mindstone-user-id": "6650f1c2a9b3e4d5f6a7b801", "x-mindstone-user-role": "ADMIN" };
export const USER1 = { "x-mindstone-user-id": "6650f1c2a9b3e4d5f6a7b802", "x-mindstone-user-role": "USER" };
export const USER2 = { "x-mindstone-user-id": "6650f1c2a9b3e4d5f6a7b803", "x-mindstone-user-role": "USER" };
export const NO_PARENT = "00000000-0000-0000-0000-000000000000";
let failures = 0;
export function check(name, condition, detail = "") {
  if (condition) console.log(`ok ${name}`);
  else {
    failures += 1;
    console.log(`FAIL ${name}: ${typeof detail === "string" ? detail : JSON.stringify(detail)}`.slice(0, 600));
  }
}
export function finish() {
  if (failures) process.exit(1);
}
export const now = () => Math.floor(Date.now() / 1000);
async function send(method, path, headers, body) {
  let response;
  try {
    response = await fetch(`${base}${path}`, { method, headers: { ...TOKEN, ...(body !== undefined ? { "content-type": "application/json" } : {}), ...headers }, body, signal: AbortSignal.timeout(10_000) });
  } catch (error) {
    return { status: 0, body: { error: `no answer: ${error.message}` } };
  }
  const text = await response.text();
  let json;
  try { json = JSON.parse(text); } catch { json = { text }; }
  return { status: response.status, body: json };
}
/** A chat turn. `identity` signed with `key` unless `signature` is given (null: no signature). */
export async function chat({ identity = {}, key = KEY, ts = now(), model = "mindstone/default", signedModel = model, text = "hello", messages, metadata, signature, path = "/v1/chat/completions", sendHeaders } = {}) {
  const sig = signature !== undefined ? signature : signIdentity({ privateKey: key, ts, scope: "chat", model: signedModel, headers: identity });
  const headers = { ...(sendHeaders ?? identity), ...(sig ? { [SIGNATURE_HEADER]: sig } : {}) };
  const body = path === "/v1/responses"
    ? { model, input: text, ...(metadata ? { metadata } : {}) }
    : { model, messages: messages ?? [{ role: "user", content: text }], ...(metadata ? { metadata } : {}) };
  return send("POST", path, headers, JSON.stringify(body));
}
/** A request-scope call. `sign` false sends the identity unsigned; `as` overrides what is sent after signing. */
export async function call(method, path, { identity = {}, key = KEY, ts = now(), body, admin = true, sign = true, nonce, as = {}, headers = {} } = {}) {
  const text = body === undefined ? undefined : typeof body === "string" ? body : JSON.stringify(body);
  const sig = sign ? signIdentity({ privateKey: key, ts, scope: "request", nonce, method, target: path, body: text ?? null, headers: identity }) : undefined;
  const sent = { ...(as.identity ?? identity), ...(sig ? { [SIGNATURE_HEADER]: as.signature ?? sig } : {}), ...(admin ? ADMIN_CREDENTIAL : {}), ...headers };
  return send(as.method ?? method, as.path ?? path, sent, as.body !== undefined ? as.body : text);
}
/** The bare service token: no identity, no signature. */
export const bare = (method, path, body) => send(method, path, {}, body === undefined ? undefined : JSON.stringify(body));
export const raw = send;
export const gatewayLog = () => { try { return readFileSync(process.env.GATEWAY_LOG, "utf8"); } catch { return ""; } };
/** A key whose stored file name differs from `key`'s only in letter case. */
export function caseVariant(key) {
  const name = Buffer.from(key, "utf8").toString("base64url");
  for (let i = 0; i < 45; i += 1) {
    const c = name[i];
    const flipped = c === c.toLowerCase() ? c.toUpperCase() : c.toLowerCase();
    if (flipped === c) continue;
    const bytes = Buffer.from(name.slice(0, i) + flipped + name.slice(i + 1), "base64url");
    const text = bytes.toString("utf8");
    if (Buffer.from(text, "utf8").equals(bytes) && text !== key) return text;
  }
  return undefined;
}
JS
mkdir -p "${TEMP_RUNTIME}/lib"
cp scripts/lib/sign-identity.mjs "${TEMP_RUNTIME}/lib/sign-identity.mjs"

# configure <key|none> <flag on|off>: token auth, the admin credential, mock routing, both OpenAI surfaces.
configure() {
  SMOKE_KEY_MODE="$1" SMOKE_FLAG="$2" python3 - <<'PY'
import json, os, pathlib
p = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]) / "mindstone" / "config.json"
c = json.loads(p.read_text())
gw = c.setdefault("gateway", {})
gw["auth"] = {"mode": "token", "tokenEnv": "SIGNED_SMOKE_TOKEN"}
gw["admin"] = {"tokenEnv": "SIGNED_SMOKE_ADMIN_TOKEN"}
gw["http"] = {"chatCompletions": {"enabled": True}, "responses": {"enabled": True}}
gw.pop("consoleIdentity", None)
if os.environ["SMOKE_KEY_MODE"] == "key":
    gw["consoleIdentity"] = {"publicKeys": [os.environ["SMOKE_PUBLIC_KEY"]]}
c.pop("multiUser", None)
if os.environ["SMOKE_FLAG"] == "on":
    c["multiUser"] = {"enabled": True}
c["routing"] = {"mode": "mock", "defaultAgentId": "default", "defaultModel": "mindstone/mock", "mock": {"responsePrefix": "signed-identity-smoke"}}
c.setdefault("agents", {})["research"] = {**c["agents"]["default"], "id": "research"}
c["agents"].pop("title", None)
c["session"] = {"mode": "single", "defaultSessionKey": "agent:default:main"}
p.write_text(json.dumps(c, indent=2) + "\n")
PY
}
# Starts the gateway and waits until it answers and the restart rule's first seconds have passed (a request signature
# dated at or before the process start plus 2 s is refused by design).
start_gateway() {
  local launched
  launched="$(date +%s)"
  echo "--- gateway start ${launched}" >>"${GATEWAY_LOG}"
  # gateway_start_delay (check 4c only): the gateway process starts that many seconds after the launch, as on a loaded
  # host. The subshell execs the launcher, which execs node, so gateway_pid is the gateway's own process.
  ( if [[ -n "${gateway_start_delay:-}" ]]; then sleep "${gateway_start_delay}"; fi; exec ./scripts/start-gateway.sh ) >>"${GATEWAY_LOG}" 2>&1 &
  gateway_pid=$!
  local up=""
  for _ in $(seq 1 60); do curl -sf "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1 && { up=1; break; }; sleep 0.25; done
  if [[ -z "${up}" ]]; then echo "FAIL the gateway did not start"; tail -n 30 "${GATEWAY_LOG}"; exit 1; fi
  # The restart rule counts from the gateway process's own start, which a loaded host can put seconds after the launch:
  # count from when it first answers, which is never before it started.
  local ready
  ready="$(date +%s)"
  if [[ "${1:-}" != "--no-wait" ]]; then while [[ "$(date +%s)" -le "$((ready + 3))" ]]; do sleep 0.25; done; fi
}
client() { (cd "${TEMP_RUNTIME}" && node --input-type=module -); }
# The doctor, once per check (#713): its output in doctor_out and its exit in doctor_exit, and each check greps the
# captured text. Never pipe the doctor into grep -q: under pipefail the pipeline's status is the doctor's, and grep -q
# stops reading at its match, so the doctor's next write fails and the CLI exits 0. A doctor that fails then passed
# only when grep won that race, and lost it under load.
run_doctor() {
  doctor_exit=0
  doctor_out="$(./scripts/mindstone doctor 2>&1)" || doctor_exit=$?
}
# On a FAIL: the doctor's exit, then the check lines matching $1 (default: identity.*), each with its indented detail
# line when it has one, colors stripped, at most 19 lines. The doctor names settings by place, never by value.
doctor_detail() {
  local clean
  clean="$(sed $'s/\x1b\\[[0-9;]*m//g' <<<"${doctor_out}")"
  echo "  the doctor exited ${doctor_exit}; its lines:"
  DETAIL_RE="] (${1:-identity\\.})" awk 'n >= 19 { exit } $0 ~ ENVIRON["DETAIL_RE"] { print "    " $0; n++; keep = 1; next } keep && /^    / { print "    " $0; n++ } { keep = 0 }' <<<"${clean}"
}
# Only a failure or a warning: the doctor also has a pass line for identity.consoleKey (#394 key provisioning).
doctor_identity() {
  run_doctor
  doctor_ident="$(grep -E "\[(fail|warn)\] identity\.consoleKey" <<<"${doctor_out}" || true)"
}
# The gateway log since its last start, and the start-log warning for Users' agents with no usable Console key.
since_start() { awk '/^--- gateway start/{buf=""} {buf=buf $0 "\n"} END{printf "%s", buf}' "${GATEWAY_LOG}"; }
NO_KEY_WARNING="[mindstone] Users' agents are on (multiUser.enabled), but no usable Console public key is set"
start_warning() { # $1 = case label, $2 = present|absent
  local start_log seen=absent
  start_log="$(since_start)"
  if grep -qF "${NO_KEY_WARNING}" <<<"${start_log}"; then seen=present; fi
  if [[ "${seen}" == "$2" ]]; then echo "ok $1 the start log's no-key warning for Users' agents: $2"; else echo "FAIL $1 the start log's no-key warning for Users' agents: $2 expected, $seen"; failed_blocks=$((failed_blocks + 1)); fi
}

# ---------------------------------------------------------------------------------------------------------------------
echo "-- mode: no key, flag off (enforcement off)"
configure none off
start_gateway
block client <<'JS'
import { ADMIN, USER1, base, bare, call, chat, check, finish, SIGNATURE_HEADER } from "./client.mjs";
const admin = await chat({ identity: { ...ADMIN, "x-mindstone-conversation-id": "off-admin" }, signature: null });
check("off: an unsigned Admin claim answers", admin.status === 200 && admin.body.mindstone?.sessionKey === "agent:console:console:6650f1c2a9b3e4d5f6a7b801:off-admin", admin);
const user = await chat({ identity: { ...USER1, "x-mindstone-conversation-id": "off-user" }, signature: null });
check("off: an unsigned User claim answers", user.status === 200, user);
const garbage = await chat({ identity: { ...USER1, "x-mindstone-conversation-id": "off-user" }, signature: "v1;garbage" });
check("off: a signature header is ignored", garbage.status === 200, garbage);
const status = await call("GET", "/admin/status", { identity: { "x-mindstone-user-id": "console", "x-mindstone-user-role": "admin" }, sign: false });
check("off: /admin/status says nothing verified", status.status === 200 && JSON.stringify(status.body.identity) === JSON.stringify({ signed: false, verified: false, kid: null }), status.body.identity);
const key = user.body.mindstone?.sessionKey;
const history = await bare("GET", `/chat/history?sessionKey=${encodeURIComponent(key)}`);
check("off: the bare token still reads a User's session (enforcement off)", history.status === 200 && history.body.entries?.length > 0, history.status);
finish();
JS
doctor_identity
doctor_off="${doctor_ident}"
if [[ -z "${doctor_off}" ]]; then echo "ok off: the doctor has no identity failure"; else echo "FAIL off: the doctor reports ${doctor_off}"; doctor_detail; failed_blocks=$((failed_blocks + 1)); fi
stop_gateway

# ---------------------------------------------------------------------------------------------------------------------
echo "-- mode: key, flag off (enforcement on)"
configure key off
start_gateway
if grep -q "\[identity\] Console identity is enforced with 1 key(s)" "${GATEWAY_LOG}"; then echo "ok key: the start log says identity is enforced"; else echo "FAIL key: no start log line for enforcement"; failed_blocks=$((failed_blocks + 1)); fi
block client <<'JS'
import { readFileSync, readdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { ADMIN, ADMIN_CREDENTIAL, KEY, NO_PARENT, OTHER_KEY, SIGNATURE_HEADER, TOKEN, USER1, USER2, bare, base, call, caseVariant, chat, check, finish, gatewayLog, now, raw, signIdentity } from "./client.mjs";

// 1. Signed callers answer.
const userConv = { ...USER1, "x-mindstone-conversation-id": "c-user1", "x-mindstone-history": "full", "x-mindstone-parent-message-id": NO_PARENT };
const user = await chat({ identity: userConv });
check("1 a signed User chats", user.status === 200, user);
const userKey = user.body.mindstone?.sessionKey;
check("1 the User's turn is in their own non-owner session", typeof userKey === "string" && userKey.startsWith("agent:console:console:non-owner%3A6650f1c2a9b3e4d5f6a7b802:"), userKey);
const adminTurn = await chat({ identity: { ...ADMIN, "x-mindstone-conversation-id": "c-admin" } });
check("1 a signed Admin chats", adminTurn.status === 200 && adminTurn.body.mindstone?.sessionKey === "agent:console:console:6650f1c2a9b3e4d5f6a7b801:c-admin", adminTurn);
const responses = await chat({ identity: { ...USER2, "x-mindstone-conversation-id": "c-user2" }, path: "/v1/responses" });
check("1 a signed User on /v1/responses", responses.status === 200, responses);
const models = await raw("GET", "/v1/models", { ...USER1, [SIGNATURE_HEADER]: signIdentity({ privateKey: KEY, scope: "chat", model: null, headers: USER1 }) });
check("1 /v1/models answers a signed User (chat scope)", models.status === 200 && models.body.data?.some((m) => m.id === "mindstone/default"), models);
const modelsRequest = await call("GET", "/v1/models", { identity: USER1, admin: false });
check("1 /v1/models answers a signed User (request scope)", modelsRequest.status === 200, modelsRequest);

// 2. Unsigned claims.
const unsignedChat = await chat({ identity: userConv, signature: null });
check("2 unsigned claim on chat: 401", unsignedChat.status === 401 && unsignedChat.body.code === "identity_signature_required", unsignedChat);
const unsignedModels = await raw("GET", "/v1/models", USER1);
check("2 unsigned claim on /v1/models: 401", unsignedModels.status === 401 && unsignedModels.body.code === "identity_signature_required", unsignedModels);
const unsignedPlan = await call("GET", "/admin/conversations/c-user1/plan", { identity: USER1, sign: false });
check("2 unsigned claim on plan: 401", unsignedPlan.status === 401 && unsignedPlan.body.code === "identity_signature_required", unsignedPlan);
const unsignedUsage = await call("GET", "/admin/usage/summary", { identity: USER1, sign: false });
check("2 unsigned claim on usage: 401", unsignedUsage.status === 401 && unsignedUsage.body.code === "identity_signature_required", unsignedUsage);

// 3. Expired, skewed, wrong key, tampered.
const expired = await chat({ identity: userConv, ts: now() - 301 });
check("3 expired: 401", expired.status === 401 && expired.body.code === "identity_signature_expired", expired);
const future = await chat({ identity: userConv, ts: now() + 31 });
check("3 future-skewed: 401", future.status === 401 && future.body.code === "identity_signature_expired", future);
const wrongKey = await chat({ identity: userConv, key: OTHER_KEY });
check("3 wrong key: 401", wrongKey.status === 401 && wrongKey.body.code === "identity_signature_invalid", wrongKey);
const tampers = {
  userId: { "x-mindstone-user-id": "6650f1c2a9b3e4d5f6a7b803" },
  userRole: { "x-mindstone-user-role": "ADMIN" },
  conversationId: { "x-mindstone-conversation-id": "c-other" },
  history: { "x-mindstone-history": "partial" },
  parentMessageId: { "x-mindstone-parent-message-id": "9b8a7c6d-1111-4222-8333-444455556666" },
};
for (const [field, change] of Object.entries(tampers)) {
  const tampered = await chat({ identity: userConv, sendHeaders: { ...userConv, ...change } });
  check(`3 tampered ${field}: 401`, tampered.status === 401 && tampered.body.code === "identity_signature_invalid", tampered);
}
const tamperedModel = await chat({ identity: userConv, signedModel: "mindstone/default", model: "mindstone/research" });
check("3 tampered model: 401", tamperedModel.status === 401 && tamperedModel.body.code === "identity_signature_invalid", tamperedModel);
// The model changed in the header and the body together: only the signature can tell.
const signedForDefault = signIdentity({ privateKey: KEY, scope: "chat", model: "mindstone/default", headers: userConv });
const bothChanged = await chat({ identity: userConv, model: "mindstone/research", signature: signedForDefault.replace("model=mindstone%2Fdefault", "model=mindstone%2Fresearch") });
check("3 tampered model in header and body: 401", bothChanged.status === 401 && bothChanged.body.code === "identity_signature_invalid", bothChanged);
// An expired signature re-dated to now.
const stale = signIdentity({ privateKey: KEY, scope: "chat", model: "mindstone/default", headers: userConv, ts: now() - 400 });
const redated = await chat({ identity: userConv, signature: stale.replace(/;ts=[0-9]+;/, `;ts=${now()};`) });
check("3 re-dated ts: 401", redated.status === 401 && redated.body.code === "identity_signature_invalid", redated);

// 3b. Body metadata can't move a signed turn.
const moved = await chat({ identity: { ...ADMIN, "x-mindstone-conversation-id": "c-3b" }, metadata: { agentId: "research", sessionKey: "agent:research:moved-here" } });
check("3b metadata can't move an Admin's signed turn", moved.status === 200 && moved.body.mindstone?.sessionKey === "agent:console:console:6650f1c2a9b3e4d5f6a7b801:c-3b", moved.body.mindstone?.sessionKey ?? moved);
const movedAgents = (moved.body.mindstone?.entries ?? []).map((e) => e.agentId);
check("3b the signed model decides the agent", movedAgents.length > 0 && movedAgents.every((a) => a === "default"), movedAgents);
const movedHistory = await bare("GET", `/chat/history?sessionKey=${encodeURIComponent("agent:research:moved-here")}`);
check("3b nothing in the named session", movedHistory.status === 200 && (movedHistory.body.entries ?? []).length === 0, movedHistory.body.entries?.length);

// 3c. A signed blank role, the header then removed.
const blank = { "x-mindstone-user-id": "6650f1c2a9b3e4d5f6a7b804", "x-mindstone-user-role": "", "x-mindstone-conversation-id": "c-blank" };
const blankKept = await chat({ identity: blank });
check("3c control: a signed blank role chats as a User", blankKept.status === 200 && blankKept.body.mindstone?.sessionKey?.includes("non-owner"), blankKept.body.mindstone?.sessionKey ?? blankKept);
const { "x-mindstone-user-role": _dropped, ...withoutRole } = blank;
const stripped = await chat({ identity: blank, sendHeaders: withoutRole });
check("3c a signed blank role with the header removed: 401", stripped.status === 401 && stripped.body.code === "identity_signature_invalid", stripped);

// 3d. A signed value the gateway would change before acting on it never authenticates as the plain value.
const plainId = USER1["x-mindstone-user-id"];
for (const [label, variant] of [["a trailing no-break space", `${plainId}\u00a0`], ["a superscript digit NFKC folds", `${plainId.slice(0, -1)}\u00b2`]]) {
  const identity = { ...USER1, "x-mindstone-user-id": variant, "x-mindstone-conversation-id": "c-3d" };
  const turn = await chat({ identity });
  check(`3d a signed user id with ${label}: 401`, turn.status === 401 && turn.body.code === "identity_signature_invalid", turn);
}
const nbspConversation = await chat({ identity: { ...USER1, "x-mindstone-conversation-id": "c-3d\u00a0" } });
check("3d a signed conversation id with a trailing no-break space: 401", nbspConversation.status === 401 && nbspConversation.body.code === "identity_signature_invalid", nbspConversation);
const plainTurn = await chat({ identity: { ...USER1, "x-mindstone-conversation-id": "c-3d" } });
check("3d control: the plain id chats", plainTurn.status === 200, plainTurn);

// 4. Request scope binds method, path, query and body.
const patch = { default: { description: "signed write 4" } };
const descriptionNow = async () => (await call("GET", "/admin/config", { identity: ADMIN })).body.config?.agents?.default?.description;
const before = await descriptionNow();
const asPut = await call("PATCH", "/admin/config/agents", { identity: ADMIN, body: patch, as: { method: "PUT" } });
check("4 tampered method: 401", asPut.status === 401 && asPut.body.code === "identity_signature_invalid", asPut);
const asOtherPath = await call("PATCH", "/admin/config/agents", { identity: ADMIN, body: patch, as: { path: "/admin/config/channels" } });
check("4 tampered path: 401", asOtherPath.status === 401 && asOtherPath.body.code === "identity_signature_invalid", asOtherPath);
const query = await call("GET", "/admin/usage/summary?groupBy=day", { identity: USER1, as: { path: "/admin/usage/summary?groupBy=model" } });
check("4 tampered query: 401", query.status === 401 && query.body.code === "identity_signature_invalid", query);
const text = JSON.stringify(patch);
const byte = await call("PATCH", "/admin/config/agents", { identity: ADMIN, body: text, as: { body: text.replace("write 4", "write 5") } });
check("4 one body byte changed: 401", byte.status === 401 && byte.body.code === "identity_signature_invalid", byte);
check("4 nothing written by the refused writes", (await descriptionNow()) === before, await descriptionNow());
const written = await call("PATCH", "/admin/config/agents", { identity: ADMIN, body: patch });
check("4 control: the signed write is applied", written.status === 200 && (await descriptionNow()) === "signed write 4", written);

// 4. The body a route reads after the check is the one that was signed (the KB document upload's reader).
const upload = await call("POST", "/admin/knowledgebases/documents/sources", { identity: ADMIN, body: { kind: "link", url: "https://example.com" } });
check("4 a signed upload's body reaches the route", upload.status === 400 && upload.body.code === "unsupported_kind", upload);

// 4b. Single use.
const nonce = "c2luZ2xlLXVzZS1ub25jZQ";
const ts4b = now();
const firstUse = await call("GET", "/admin/status", { identity: ADMIN, nonce, ts: ts4b });
const secondUse = await call("GET", "/admin/status", { identity: ADMIN, nonce, ts: ts4b });
check("4b the first use of a request signature: 200", firstUse.status === 200, firstUse.status);
check("4b the same request signature again: 401 replayed", secondUse.status === 401 && secondUse.body.code === "identity_signature_replayed", secondUse);

// 5. Scope.
const chatOnAdmin = await raw("GET", "/admin/status", { ...ADMIN, ...ADMIN_CREDENTIAL, [SIGNATURE_HEADER]: signIdentity({ privateKey: KEY, scope: "chat", model: null, headers: ADMIN }) });
check("5 a chat signature on /admin/status: 403", chatOnAdmin.status === 403 && chatOnAdmin.body.code === "identity_signature_scope", chatOnAdmin);

// 6. One chat signature, three calls.
const conv6 = { ...USER1, "x-mindstone-conversation-id": "c-6" };
const sig6 = signIdentity({ privateKey: KEY, scope: "chat", model: "mindstone/default", headers: conv6 });
const three = [];
for (let i = 0; i < 3; i += 1) three.push((await chat({ identity: conv6, signature: sig6, text: `call ${i}` })).status);
check("6 one chat signature on three calls", three.every((s) => s === 200), three);
const old299 = await chat({ identity: conv6, ts: now() - 299 });
check("6b a chat signature 299 s old is accepted", old299.status === 200, old299);
const old301 = await chat({ identity: conv6, ts: now() - 301 });
check("6b a chat signature 301 s old is refused with 'send it again'", old301.status === 401 && old301.body.code === "identity_signature_expired" && /send it again/.test(old301.body.error), old301);

// 7. The bare token on the Admin agent.
const bareTurn = await bare("POST", "/v1/chat/completions", { model: "mindstone/default", messages: [{ role: "user", content: "bare" }] });
check("7 the bare token: the Admin agent answers", bareTurn.status === 200, bareTurn);

// 8. A signed USER with the admin credential.
const userStatus = await call("GET", "/admin/status", { identity: USER1 });
check("8 a signed USER on /admin/status: 403", userStatus.status === 403, userStatus);
const userPrices = await call("GET", "/admin/usage/prices", { identity: USER1 });
check("8 a signed USER on the price table: 403", userPrices.status === 403, userPrices);
const userUsage = await call("GET", "/admin/usage/summary", { identity: USER1 });
check("8 a signed USER's usage is their own", userUsage.status === 200 && userUsage.body.scope === "own", userUsage);
const otherUsage = await call("GET", "/admin/usage/summary?user=6650f1c2a9b3e4d5f6a7b803", { identity: USER1 });
check("8 a signed USER can't read another user's usage", otherUsage.status === 403, otherUsage);
const adminUsage = await call("GET", "/admin/usage/summary", { identity: ADMIN });
check("8 control: a signed Admin's usage is everyone's", adminUsage.status === 200 && adminUsage.body.scope === "all", adminUsage);

// With the advanced-settings permission on, so only the rules under test refuse the writes below (9, 12).
const granted = await call("POST", "/admin/permissions/advanced", { identity: ADMIN, body: { enabled: true, confirm: "enable advanced settings" } });
check("9 setup: the advanced-settings permission granted", granted.status === 200, granted);

// 9. The key setting is host-only: an Admin can't add a key (and sign as anyone) or remove it (and turn enforcement off).
const storedKeys = () => JSON.parse(readFileSync(join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, "mindstone", "config.json"), "utf8")).gateway?.consoleIdentity?.publicKeys;
const addKey = await call("PATCH", "/admin/config/gateway", { identity: ADMIN, body: { consoleIdentity: { publicKeys: [process.env.SMOKE_PUBLIC_KEY, process.env.OTHER_PUBLIC_KEY] } } });
check("9 an admin write adding a public key: 422 (set on the gateway host)", addKey.status === 422 && JSON.stringify(addKey.body.errors ?? []).includes("gateway.consoleIdentity"), addKey);
const removeKeys = await call("PATCH", "/admin/config/gateway", { identity: ADMIN, body: { consoleIdentity: null } });
check("9 an admin write removing the keys: 422 (set on the gateway host)", removeKeys.status === 422 && JSON.stringify(removeKeys.body.errors ?? []).includes("gateway.consoleIdentity"), removeKeys);
check("9 the keys are unchanged", JSON.stringify(storedKeys()) === JSON.stringify([process.env.SMOKE_PUBLIC_KEY]), storedKeys());

// 9b. A private key pasted on the host beside the good public key is never shown by GET /admin/config; the good key
// still verifies (the doctor's failure is checked after this block).
{
  const stored = JSON.parse(readFileSync(join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, "mindstone", "config.json"), "utf8"));
  stored.gateway.consoleIdentity = { publicKeys: [process.env.SMOKE_PUBLIC_KEY, process.env.OTHER_PRIVATE_KEY], privateKey: process.env.OTHER_PRIVATE_KEY };
  writeFileSync(join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, "mindstone", "config.json"), JSON.stringify(stored, null, 2));
  const view = await call("GET", "/admin/config", { identity: ADMIN });
  const text = JSON.stringify(view.body);
  check("9b GET /admin/config shows no private key", view.status === 200 && !text.includes("ed25519-priv:") && !text.includes(process.env.OTHER_PRIVATE_KEY.slice(13)) && text.includes(process.env.SMOKE_PUBLIC_KEY), view.status);
  check("9b GET /admin/config lists the key ids that verify", JSON.stringify(view.body.consoleIdentity?.keyIds) === JSON.stringify([process.env.SMOKE_KID]), view.body.consoleIdentity);
}

// 12. Admin surfaces must not serve Users' chats.
const transcriptDir = join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, "mindstone", "transcripts");
const transcriptLines = () => readFileSync(join(transcriptDir, `${Buffer.from(userKey, "utf8").toString("base64url")}.jsonl`), "utf8").split("\n").filter(Boolean).length;
const linesBefore = transcriptLines();
const variant = caseVariant(userKey);
check("12 a case variant of the User's key exists for the test", typeof variant === "string" && variant !== userKey, variant);
const refused = (r) => r.status === 403 && (r.body.code === "session_not_available" || r.body.error?.code === "session_not_available");
const listed = await bare("GET", "/chat/sessions");
check("12 HTTP sessions list leaves out the User's session", listed.status === 200 && !listed.body.sessions.some((s) => s.sessionKey === userKey) && listed.body.sessions.length > 0, listed.body.sessions?.map((s) => s.sessionKey));
for (const [label, key] of [["key", userKey], ["case variant", variant]]) {
  check(`12 HTTP history (${label}): 403`, refused(await bare("GET", `/chat/history?sessionKey=${encodeURIComponent(key)}`)));
  check(`12 HTTP inject (${label}): 403`, refused(await bare("POST", "/chat/inject", { sessionKey: key, role: "assistant", text: "injected" })));
  check(`12 HTTP send (${label}): 403`, refused(await bare("POST", "/chat/send", { sessionKey: key, text: "sent" })));
  check(`12 HTTP abort (${label}): 403`, refused(await bare("POST", "/chat/abort", { sessionKey: key })));
  for (const method of ["chat.history", "chat.inject", "chat.send", "chat.abort"]) {
    const rpc = await bare("POST", "/rpc", { id: 1, method, params: { sessionKey: key, message: "rpc" } });
    check(`12 RPC over HTTP ${method} (${label}): 403`, rpc.status === 403 && rpc.body.error?.code === "session_not_available", rpc);
  }
  check(`12 REST runs route (${label}): 403`, refused(await bare("POST", "/agents/default/runs", { input: "run", sessionKey: key })));
  const continued = await bare("POST", "/v1/chat/completions", { model: "mindstone/default", messages: [{ role: "user", content: "continue" }], metadata: { sessionKey: key } });
  check(`12 owner metadata.sessionKey (${label}): 403`, refused(continued), continued);
}
const rpcList = await bare("POST", "/rpc", { id: 2, method: "chat.sessions" });
check("12 RPC over HTTP chat.sessions leaves it out", rpcList.status === 200 && !rpcList.body.result.sessions.some((s) => s.sessionKey === userKey), rpcList.status);
// RPC over WebSocket.
const ws = new WebSocket(`${base.replace("http", "ws")}/rpc`, { headers: TOKEN });
await new Promise((resolve, reject) => { ws.addEventListener("open", resolve, { once: true }); ws.addEventListener("error", () => reject(new Error("ws open failed")), { once: true }); });
const wsCall = (id, method, params) => new Promise((resolve) => {
  const onMessage = (event) => { const body = JSON.parse(String(event.data)); if (body.id !== id) return; ws.removeEventListener("message", onMessage); resolve(body); };
  ws.addEventListener("message", onMessage);
  ws.send(JSON.stringify({ id, method, params }));
});
let wsId = 10;
for (const method of ["chat.history", "chat.inject", "chat.send", "chat.abort"]) {
  const answer = await wsCall(wsId++, method, { sessionKey: userKey, message: "ws" });
  check(`12 RPC over WebSocket ${method}: refused`, answer.error?.code === "session_not_available", answer);
}
const wsList = await wsCall(wsId++, "chat.sessions", {});
check("12 RPC over WebSocket chat.sessions leaves it out", Array.isArray(wsList.result?.sessions) && !wsList.result.sessions.some((s) => s.sessionKey === userKey), wsList);
ws.close();
check("12 the User's transcript is unchanged", transcriptLines() === linesBefore, `${linesBefore} -> ${transcriptLines()}`);
const defaultWrite = await call("PATCH", "/admin/config/session", { identity: ADMIN, body: { defaultSessionKey: userKey } });
check("12 session.defaultSessionKey set to a User's conversation: 422", defaultWrite.status === 422, defaultWrite);
const ownSession = await bare("GET", `/chat/history?sessionKey=${encodeURIComponent("agent:default:main")}`);
check("12 control: the install caller's own session reads", ownSession.status === 200, ownSession);

// 13. The model rule's exception goes by the gateway's predicates.
const configPath = join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, "mindstone", "config.json");
const config = JSON.parse(readFileSync(configPath, "utf8"));
const titleMessages = [{ role: "user", content: "name this conversation" }];
const titleControl = await chat({ identity: conv6, model: "mindstone/title", signedModel: null, messages: titleMessages });
check("13 control: a null-model signature on a title request passes the identity check", titleControl.status !== 401 && !String(titleControl.body.code ?? "").startsWith("identity_"), titleControl);
const titleChatModel = await chat({ identity: conv6, model: "mindstone/title", signedModel: "mindstone/default", messages: titleMessages });
check("13 control: a title request signed with the chat's model passes", titleChatModel.status !== 401, titleChatModel);
writeFileSync(configPath, JSON.stringify({ ...config, agents: { ...config.agents, title: { ...config.agents.default, id: "title" } } }, null, 2));
const titleAgent = await chat({ identity: conv6, model: "mindstone/title", signedModel: null, messages: titleMessages });
check("13 with an agent named title, a null-model signature on its POST: 401", titleAgent.status === 401 && titleAgent.body.code === "identity_signature_invalid", titleAgent);
writeFileSync(configPath, JSON.stringify(config, null, 2));
const nullModel = await chat({ identity: conv6, signedModel: null });
check("13 a null model on a chat POST: 401", nullModel.status === 401 && nullModel.body.code === "identity_signature_invalid", nullModel);

// 14. No request scope on the turn routes.
const requestOnChat = await call("POST", "/v1/chat/completions", { identity: USER1, admin: false, body: { model: "mindstone/default", messages: [{ role: "user", content: "x" }] } });
check("14 a request signature on POST /v1/chat/completions: 403", requestOnChat.status === 403 && requestOnChat.body.code === "identity_signature_scope", requestOnChat);

// 15. An unsigned Admin claim, and the bare token.
const claim = await chat({ identity: { "x-mindstone-user-id": "6650f1c2a9b3e4d5f6a7b801", "x-mindstone-user-role": "admin", "x-mindstone-conversation-id": "c-15" }, signature: null });
check("15 an unsigned role admin claim: 401", claim.status === 401 && claim.body.code === "identity_signature_required", claim);
check("15 the bare token's turn is the install caller's, not the claimed Admin's", bareTurn.body.mindstone?.sessionKey === "agent:default:main", bareTurn.body.mindstone?.sessionKey);

// 17. /admin/status reports this request's verification.
const verified = await call("GET", "/admin/status", { identity: ADMIN });
check("17 /admin/status: signed and verified, with the key id", verified.status === 200 && JSON.stringify(verified.body.identity) === JSON.stringify({ signed: true, verified: true, kid: process.env.SMOKE_KID }), verified.body.identity);

// WS. Upgrades are checked too.
const upgrade = (headers) => new Promise((resolve) => {
  const socket = new WebSocket(`${base.replace("http", "ws")}/rpc`, { headers: { ...TOKEN, ...headers } });
  socket.addEventListener("open", () => { socket.close(); resolve("open"); }, { once: true });
  socket.addEventListener("error", () => resolve("refused"), { once: true });
});
check("WS an upgrade with an unsigned claim is refused", (await upgrade(USER1)) === "refused");
check("WS control: the bare token upgrades", (await upgrade({})) === "open");

// 12b. A default session stored before enforcement (written on the host, so no write check saw it) that names a User's
// conversation is ignored: the bare token's turn uses the agent's main session, and the User's transcript is unchanged.
{
  const linesBeforeDefault = transcriptLines();
  writeFileSync(configPath, JSON.stringify({ ...JSON.parse(readFileSync(configPath, "utf8")), session: { mode: "single", defaultSessionKey: userKey } }, null, 2));
  const bareDefault = await bare("POST", "/v1/chat/completions", { model: "mindstone/default", messages: [{ role: "user", content: "bare turn with a stored default" }] });
  check("12b a stored default naming a User's conversation is ignored (the bare token's turn uses the main session)", bareDefault.status === 200 && bareDefault.body.mindstone?.sessionKey === "agent:default:main", bareDefault.body.mindstone?.sessionKey ?? bareDefault);
  check("12b the User's transcript is unchanged", transcriptLines() === linesBeforeDefault, `${linesBeforeDefault} -> ${transcriptLines()}`);
}

// Any of the five headers alone makes a request identity-bearing.
const conversationAlone = await raw("POST", "/v1/chat/completions", { "x-mindstone-conversation-id": "c-alone" }, JSON.stringify({ model: "mindstone/default", messages: [{ role: "user", content: "x" }] }));
check("2 a conversation id alone, unsigned: 401", conversationAlone.status === 401 && conversationAlone.body.code === "identity_signature_required", conversationAlone);

// 11. Logs. First a signed request whose body is over the 12 MiB the identity check reads (#770): its 413 is logged
// like every other refusal, and its line carries no body, signature or claimed user id (the rows below).
const overLimitMarker = "over-limit-body-770-marker";
const overLimitBody = overLimitMarker.padEnd(12 * 1024 * 1024 + 1, " ");
const overLimitPath = "/admin/knowledgebases/documents/sources";
const overLimitSig = signIdentity({ privateKey: KEY, scope: "request", method: "POST", target: overLimitPath, body: overLimitBody, headers: ADMIN });
const overLimit = await raw("POST", overLimitPath, { ...ADMIN, [SIGNATURE_HEADER]: overLimitSig, ...ADMIN_CREDENTIAL }, overLimitBody);
const logs = await call("GET", "/admin/logs?lines=500", { identity: ADMIN });
const logText = gatewayLog() + JSON.stringify(logs.body.lines ?? []);
const seed = process.env.SMOKE_PRIVATE_KEY.slice("ed25519-priv:".length);
check("11 the gateway log records refusals", /\[identity\] refused identity_signature_required: POST \/v1\/chat\/completions kid=- user=[0-9a-f]{8}/.test(gatewayLog()), gatewayLog().split("\n").filter((l) => l.includes("[identity]")).slice(0, 5));
check("11 the gateway log records the identity check's 413", new RegExp(`\\[identity\\] refused request_too_large: POST ${overLimitPath} kid=${process.env.SMOKE_KID} user=[0-9a-f]{8}`).test(gatewayLog()), { status: overLimit.status, code: overLimit.body.code, lines: gatewayLog().split("\n").filter((l) => l.includes("[identity]")).slice(-5) });
check("11 no private key in the logs", !logText.includes(seed), "the seed appears");
check("11 no signature in the logs", !logText.includes(sig6.slice(sig6.indexOf("sig=") + 4)) && !logText.includes(overLimitSig.slice(overLimitSig.indexOf("sig=") + 4)) && !/sig=[A-Za-z0-9_-]{20}/.test(logText), "a signature appears");
check("11 no over-limit body in the logs", !logText.includes(overLimitMarker), "the body appears");
check("11 no signed message in the logs", !logText.includes("mindstone-identity-v1"), "a message appears");
check("11 no claimed user id in the refusal lines", !gatewayLog().split("\n").filter((l) => l.includes("[identity]")).some((l) => l.includes("6650f1c2a9b3e4d5f6a7b8")), "a user id appears");
finish();
JS

# 9b, continued: the doctor fails on the stored private key, naming its place.
doctor_9b="$(./scripts/mindstone doctor 2>&1 || true)"
if grep -q "fail.*identity.consoleKey.entries" <<<"${doctor_9b}" && grep -q "publicKeys\[1\]" <<<"${doctor_9b}" && ! grep -q "ed25519-priv:" <<<"${doctor_9b}"; then echo "ok 9b the doctor fails on a stored private key, by place"; else echo "FAIL 9b the doctor fails on a stored private key, by place"; failed_blocks=$((failed_blocks + 1)); fi
private_lines="$(grep -A1 "\[fail\] identity.consoleKey.private" <<<"${doctor_9b}" || true)"
if grep -q "gateway.consoleIdentity.privateKey" <<<"${private_lines}" && ! grep -qi "ed25519-priv:" <<<"${doctor_9b}"; then echo "ok 9b the doctor fails on a private key beside the keys, by place"; else echo "FAIL 9b the doctor fails on a private key beside the keys, by place"; failed_blocks=$((failed_blocks + 1)); fi

# 12b, continued: the doctor names the stored default, and exits non-zero.
run_doctor
if grep -q "fail.*session.defaultSessionKey" <<<"${doctor_out}"; then echo "ok 12b the doctor fails on the stored default"; else echo "FAIL 12b the doctor fails on the stored default"; doctor_detail "identity\.|session\.defaultSessionKey"; failed_blocks=$((failed_blocks + 1)); fi
if [[ "${doctor_exit}" != "0" ]]; then echo "ok 12b the doctor exits non-zero on the stored default"; else echo "FAIL 12b the doctor exits non-zero on the stored default"; doctor_detail "identity\.|session\.defaultSessionKey"; failed_blocks=$((failed_blocks + 1)); fi

# 4b, continued: the restart rule.
stop_gateway
launched="$(date +%s)"
export RESTART_TS="$((launched - 1))"
start_gateway --no-wait
block client <<'JS'
import { ADMIN, call, check, finish, now } from "./client.mjs";
const ts = Number(process.env.RESTART_TS);
const elapsed = now() - ts;
check("4b the restart was quick enough to tell the restart rule from an expiry", elapsed <= 29, `${elapsed} s`);
const before = await call("GET", "/admin/status", { identity: ADMIN, ts });
check("4b a request signature from before the restart: 401 identity_signature_before_restart", before.status === 401 && before.body.code === "identity_signature_before_restart", before);
let after;
for (let i = 0; i < 24; i += 1) {
  after = await call("GET", "/admin/status", { identity: ADMIN });
  if (after.status === 200) break;
  await new Promise((resolve) => setTimeout(resolve, 250));
}
check("4b control: a fresh signature after the restart is accepted", after.status === 200, after);
finish();
JS
# 4c. The start's wait counts from the gateway's first answer (#713): with the process started 4 s after the launch,
# the first signed request after the wait is accepted. Counted from the launch, it lands inside the restart rule's 2 s.
stop_gateway
gateway_start_delay=4
start_gateway
gateway_start_delay=""
block client <<'JS'
import { ADMIN, call, check, finish } from "./client.mjs";
const first = await call("GET", "/admin/status", { identity: ADMIN });
check("4c the first signed request after a delayed gateway start: 200", first.status === 200 && first.body.identity?.verified === true, first);
finish();
JS
stop_gateway

# ---------------------------------------------------------------------------------------------------------------------
echo "-- mode: key, flag on"
configure key on
# Users' agents (#552): User 1 owns ua-s1a1 and User 2 owns ua-s2b1, each with its own folder.
python3 - <<'PY'
import json, os, pathlib
d = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]) / "mindstone" / "agents"
d.mkdir(parents=True, exist_ok=True)
def rec(i, owner, name):
    return {"id": i, "ownerKey": "console:" + owner, "name": name, "description": "", "model": "mindstone/mock", "rankedRecall": True, "enabledPersonas": [], "skills": [], "sandbox": None, "createdAt": "2026-12-12T00:00:00Z", "updatedAt": "2026-12-12T00:00:00Z"}
(d / "index.json").write_text(json.dumps({"version": 2, "agents": [rec("ua-s1a1", "6650f1c2a9b3e4d5f6a7b802", "One"), rec("ua-s2b1", "6650f1c2a9b3e4d5f6a7b803", "Two")]}))
for i in ["ua-s1a1", "ua-s2b1"]:
    (d / i).mkdir(exist_ok=True)
PY
start_gateway
start_warning on absent
block client <<'JS'
import { ADMIN, USER1, USER2, bare, chat, check, finish, gatewayLog } from "./client.mjs";
for (const [name, identity] of [["the Admin", ADMIN], ["User 1", USER1], ["User 2", USER2]]) {
  const turn = await chat({ identity: { ...identity, "x-mindstone-conversation-id": `on-${name}` } });
  check(`on: ${name} signed chats`, turn.status === 200, turn);
}
const unsigned = await chat({ identity: USER1, signature: null });
check("on: an unsigned claim is refused", unsigned.status === 401 && unsigned.body.code === "identity_signature_required", unsigned);
const bareTurn = await bare("POST", "/v1/chat/completions", { model: "mindstone/default", messages: [{ role: "user", content: "bare" }] });
check("on: the bare token answers on the Admin agent", bareTurn.status === 200, bareTurn);
// 19. A model-rule refusal is logged like the check's own (the signature verified, so only the model rule refuses).
const wrongModel = await chat({ identity: { ...USER1, "x-mindstone-conversation-id": "on-19" }, signedModel: "mindstone/default", model: "mindstone/research" });
check("19 a model-rule refusal: 401", wrongModel.status === 401 && wrongModel.body.code === "identity_signature_invalid", wrongModel);
const sinceStart = gatewayLog().split("--- gateway start").pop();
check("19 a model-rule refusal is logged", new RegExp(`\\[identity\\] refused identity_signature_invalid: POST /v1/chat/completions kid=${process.env.SMOKE_KID} user=[0-9a-f]{8}`).test(sinceStart), sinceStart.split("\n").filter((l) => l.includes("[identity]")));
finish();
JS
# 20. Users' agents (#552) behind signed identity.
block client <<'JS'
import { existsSync, readdirSync, readFileSync, statSync } from "node:fs";
import { join } from "node:path";
import { OTHER_KEY, SIGNATURE_HEADER, USER1, USER2, bare, chat, check, finish, raw, signIdentity } from "./client.mjs";
const D = join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, "mindstone");
// Background work (the recall index, learning) adds and removes files while this runs: one gone meanwhile is skipped.
const walk = (dir, out = []) => { if (!existsSync(dir)) return out; for (const name of readdirSync(dir)) { const p = join(dir, name); const s = statSync(p, { throwIfNoEntry: false }); if (!s) continue; if (s.isDirectory()) walk(p, out); else out.push(p); } return out; };
const read = (f) => { try { return readFileSync(f, "utf8"); } catch { return ""; } };
const holding = (dir, needle) => walk(dir).filter((f) => read(f).includes(needle));
const sessionKeys = (agent) => walk(join(D, "agents", agent, "transcripts")).filter((f) => f.endsWith(".jsonl")).map((f) => Buffer.from(f.split("/").at(-1).replace(/\.jsonl$/, ""), "base64url").toString());
const u1 = USER1["x-mindstone-user-id"], u2 = USER2["x-mindstone-user-id"];
const one = (conv) => ({ ...USER1, "x-mindstone-conversation-id": conv });
const two = (conv) => ({ ...USER2, "x-mindstone-conversation-id": conv });

// 20a. User 1's signed turn reaches ua-s1a1, in its own store and session.
const own = await chat({ identity: one("ua-c1"), model: "mindstone/ua-s1a1", text: "UA20A-MARK hello" });
check("20a a signed User agent turn answers its owner", own.status === 200, own);
check("20a it runs in the agent's own session", sessionKeys("ua-s1a1").includes(`user:${u1}:ua-s1a1:ua-c1`), sessionKeys("ua-s1a1"));
check("20a its message is in the agent's own store only", holding(join(D, "agents", "ua-s1a1"), "UA20A-MARK").length > 0 && holding(join(D, "transcripts"), "UA20A-MARK").length === 0 && holding(join(D, "agents", "ua-s2b1"), "UA20A-MARK").length === 0, holding(D, "UA20A-MARK"));

// 20b. Unsigned or forged: 401 before any User agent is resolved (the same bytes for a listed agent and an unknown id).
for (const [label, options, code] of [["unsigned", { signature: null }, "identity_signature_required"], ["signed with a key the gateway doesn't hold", { key: OTHER_KEY }, "identity_signature_invalid"]]) {
  const listed = await chat({ identity: one("ua-c2"), model: "mindstone/ua-s1a1", text: "UA20B-MARK", ...options });
  const unknown = await chat({ identity: one("ua-c2"), model: "mindstone/ua-zzz9", text: "UA20B-MARK", ...options });
  check(`20b a User agent turn ${label}: 401 ${code}`, listed.status === 401 && listed.body.code === code, listed);
  check(`20b ${label}: the same refusal for a listed agent and an unknown id`, unknown.status === 401 && JSON.stringify(unknown.body) === JSON.stringify(listed.body), [listed.body, unknown.body]);
}
check("20b nothing stored for a refused User agent turn", holding(D, "UA20B-MARK").length === 0, holding(D, "UA20B-MARK"));

// 20c. User 1's valid signature can't reach User 2's agent: the same 404 bytes as an unknown id.
for (const path of ["/v1/chat/completions", "/v1/responses"]) {
  const other = await chat({ path, identity: one("ua-c3"), model: "mindstone/ua-s2b1", text: "UA20C-MARK" });
  const unknown = await chat({ path, identity: one("ua-c3"), model: "mindstone/ua-zzz9", text: "UA20C-MARK" });
  check(`20c ${path}: the unknown-id control is 404`, unknown.status === 404, unknown);
  check(`20c ${path}: User 1 naming User 2's agent gets the unknown-id 404`, other.status === 404 && JSON.stringify(other.body) === JSON.stringify(unknown.body), [other, unknown]);
}
check("20c nothing stored for User 2's agent", holding(D, "UA20C-MARK").length === 0 && sessionKeys("ua-s2b1").length === 0, holding(D, "UA20C-MARK"));
for (const [label, body] of [["as the model", { model: "mindstone/ua-s1a1" }], ["in metadata", { model: "mindstone/default", metadata: { agentId: "ua-s1a1" } }]]) {
  const named = await bare("POST", "/v1/chat/completions", { ...body, messages: [{ role: "user", content: "UA20C-MARK" }] });
  const unknown = await bare("POST", "/v1/chat/completions", { ...body, ...(body.metadata ? { metadata: { agentId: "ua-zzz9" } } : { model: "mindstone/ua-zzz9" }), messages: [{ role: "user", content: "UA20C-MARK" }] });
  check(`20c the bare token naming User 1's agent ${label}: the unknown-id 404`, named.status === 404 && unknown.status === 404 && JSON.stringify(named.body) === JSON.stringify(unknown.body), [named, unknown]);
}
const swapped = await chat({ identity: one("ua-c3"), sendHeaders: two("ua-c3"), model: "mindstone/ua-s2b1", text: "UA20C-MARK" });
check("20c User 1's signature sent with User 2's headers: 401", swapped.status === 401 && swapped.body.code === "identity_signature_invalid", swapped);

// 20d. A session key of User 2's agent can't be named.
const theirs = await chat({ identity: two("ua-c4"), model: "mindstone/ua-s2b1", text: "UA20D-OWNER" });
check("20d control: User 2's own turn", theirs.status === 200, theirs);
const theirKey = `user:${u2}:ua-s2b1:ua-c4`;
check("20d control: User 2's session is on disk", sessionKeys("ua-s2b1").includes(theirKey), sessionKeys("ua-s2b1"));
const before = walk(join(D, "agents", "ua-s2b1", "transcripts")).sort().map((f) => [f, read(f)]);
for (const [label, send] of [
  ["chat completions metadata", () => bare("POST", "/v1/chat/completions", { model: "mindstone/default", metadata: { sessionKey: theirKey }, messages: [{ role: "user", content: "UA20D-MARK" }] })],
  ["REST chat/history", () => bare("GET", `/chat/history?sessionKey=${encodeURIComponent(theirKey)}`)],
  ["RPC chat.history", () => bare("POST", "/rpc", { id: 1, method: "chat.history", params: { sessionKey: theirKey } })],
]) {
  const r = await send();
  check(`20d the bare token naming User 2's agent session (${label}): 400 reserved_session_key`, r.status === 400 && JSON.stringify(r.body).includes("reserved_session_key"), r);
}
const moved = await chat({ identity: one("ua-c5"), model: "mindstone/ua-s1a1", metadata: { sessionKey: theirKey }, text: "UA20D-MARK signed" });
check("20d User 1's signed turn naming it in metadata stays in User 1's own session", moved.status === 200 && sessionKeys("ua-s1a1").includes(`user:${u1}:ua-s1a1:ua-c5`), [moved.status, sessionKeys("ua-s1a1")]);
const after = walk(join(D, "agents", "ua-s2b1", "transcripts")).sort().map((f) => [f, read(f)]);
check("20d User 2's transcript unchanged", JSON.stringify(after) === JSON.stringify(before) && holding(join(D, "agents", "ua-s2b1"), "UA20D-MARK").length === 0, holding(D, "UA20D-MARK"));

// 20e. /v1/models lists a User agent to its owner only.
const listFor = async (identity) => {
  const r = await raw("GET", "/v1/models", identity ? { ...identity, [SIGNATURE_HEADER]: signIdentity({ privateKey: process.env.SMOKE_PRIVATE_KEY, scope: "chat", model: null, headers: identity }) } : {});
  return (r.body.data ?? []).map((m) => m.id).filter((id) => id.startsWith("mindstone/ua-"));
};
const l1 = await listFor(USER1), l2 = await listFor(USER2), l0 = await listFor(undefined);
check("20e /v1/models lists each User their own agent only", JSON.stringify(l1) === JSON.stringify(["mindstone/ua-s1a1"]) && JSON.stringify(l2) === JSON.stringify(["mindstone/ua-s2b1"]), [l1, l2]);
check("20e the bare token is listed no User agent", l0.length === 0, l0);
finish();
JS
doctor_identity
doctor_on="${doctor_ident}"
if [[ -z "${doctor_on}" ]]; then echo "ok on: the doctor has no identity failure"; else echo "FAIL on: the doctor reports ${doctor_on}"; doctor_detail; failed_blocks=$((failed_blocks + 1)); fi
stop_gateway

# ---------------------------------------------------------------------------------------------------------------------
echo "-- mode: a key setting that can't be read as keys (18)"
configure key off
set_identity_block() {
  SMOKE_BLOCK="$1" python3 - <<'PY'
import json, os, pathlib
p = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]) / "mindstone" / "config.json"
c = json.loads(p.read_text())
block = os.environ["SMOKE_BLOCK"]
c["gateway"].pop("consoleIdentity", None)
c["gateway"].pop("consoleidentity", None)
c["gateway"].pop("consoleIdentiy", None)
if block == "misnamed":
    c["gateway"]["consoleidentity"] = {"publicKeys": [os.environ["SMOKE_PUBLIC_KEY"]]}
elif block == "typo":
    c["gateway"]["consoleIdentiy"] = {"publicKeys": [os.environ["SMOKE_PUBLIC_KEY"]]}
else:
    c["gateway"]["consoleIdentity"] = {"string": {"publicKeys": os.environ["SMOKE_PUBLIC_KEY"]}, "misspelled": {"publicKey": [os.environ["SMOKE_PUBLIC_KEY"]]}, "null": None}[block]
p.write_text(json.dumps(c, indent=2) + "\n")
PY
}
set_identity_block string
start_gateway
if grep -q "\[identity\] gateway.consoleIdentity is set but holds no usable ed25519 public key" "${GATEWAY_LOG}"; then echo "ok 18 the start log says no key is usable"; else echo "FAIL 18 the start log says no key is usable"; failed_blocks=$((failed_blocks + 1)); fi
for form in string misspelled null; do
  set_identity_block "${form}"
  run_doctor
  if grep -q "\[fail\] identity.consoleKey:" <<<"${doctor_out}"; then echo "ok 18 ${form} key setting: the doctor fails"; else echo "FAIL 18 ${form} key setting: the doctor fails"; doctor_detail; failed_blocks=$((failed_blocks + 1)); fi
  if [[ "${doctor_exit}" != "0" ]]; then echo "ok 18 ${form} key setting: the doctor exits non-zero"; else echo "FAIL 18 ${form} key setting: the doctor exits non-zero"; doctor_detail; failed_blocks=$((failed_blocks + 1)); fi
  FORM="${form}" block client <<'JS'
import { ADMIN, bare, chat, check, finish } from "./client.mjs";
const form = process.env.FORM;
const unsigned = await chat({ identity: { ...ADMIN, "x-mindstone-conversation-id": "c-18" }, signature: null });
check(`18 ${form} key setting: an unsigned Admin claim 401`, unsigned.status === 401 && unsigned.body.code === "identity_signature_required", unsigned);
const signed = await chat({ identity: { ...ADMIN, "x-mindstone-conversation-id": "c-18" } });
check(`18 ${form} key setting: a signed claim 401 (no usable key)`, signed.status === 401 && signed.body.code === "identity_signature_invalid", signed);
const bareTurn = await bare("POST", "/v1/chat/completions", { model: "mindstone/default", messages: [{ role: "user", content: "bare" }] });
check(`18 ${form} key setting: the bare token answers on the Admin agent`, bareTurn.status === 200, bareTurn);
finish();
JS
done
# A block under another name isn't read: the doctor warns and names it.
set_identity_block misnamed
run_doctor
named="$(grep -A1 "\[warn\] identity.consoleKey.name" <<<"${doctor_out}" || true)"
if grep -q "gateway.consoleidentity" <<<"${named}" && [[ "${doctor_exit}" == "0" ]]; then echo "ok 18 a misnamed block: the doctor warns and names it"; else echo "FAIL 18 a misnamed block: the doctor warns and names it"; doctor_detail; failed_blocks=$((failed_blocks + 1)); fi
set_identity_block typo
run_doctor
named="$(grep -A1 "\[warn\] identity.consoleKey.name" <<<"${doctor_out}" || true)"
if grep -q "gateway.consoleIdentiy" <<<"${named}" && [[ "${doctor_exit}" == "0" ]]; then echo "ok 18 a misspelled block name (consoleIdentiy): the doctor warns and names it"; else echo "FAIL 18 a misspelled block name (consoleIdentiy): the doctor warns and names it"; doctor_detail; failed_blocks=$((failed_blocks + 1)); fi
stop_gateway

# ---------------------------------------------------------------------------------------------------------------------
echo "-- mode: no key, flag on (16)"
configure none on
start_gateway
start_warning 16 present
if grep -q "\[identity\] Users' agents are on (multiUser.enabled) but no Console public key is configured: every Console request that names a user is refused. Update the Console to a release that signs and configure its key (the stack installer does both), or turn multiUser.enabled off." "${GATEWAY_LOG}"; then echo "ok 16 the start log says every Console request naming a user is refused, and names both fixes"; else echo "FAIL 16 no start log line for the flag on with no key"; failed_blocks=$((failed_blocks + 1)); fi
block client <<'JS'
import { ADMIN, SIGNATURE_HEADER, USER1, KEY, bare, call, chat, check, finish, raw, signIdentity } from "./client.mjs";
const unsigned = await chat({ identity: { ...ADMIN, "x-mindstone-conversation-id": "lock" }, signature: null });
check("16 unsigned Admin claim: 401", unsigned.status === 401 && unsigned.body.code === "identity_signature_required", unsigned);
const signed = await chat({ identity: { ...USER1, "x-mindstone-conversation-id": "lock" } });
check("16 a signed claim (no key to verify it): 401", signed.status === 401 && signed.body.code === "identity_signature_invalid", signed);
const models = await raw("GET", "/v1/models", { ...USER1, [SIGNATURE_HEADER]: signIdentity({ privateKey: KEY, scope: "chat", model: null, headers: USER1 }) });
check("16 /v1/models with identity: 401", models.status === 401, models);
const status = await call("GET", "/admin/status", { identity: ADMIN });
check("16 /admin/status with a signed Admin: 401", status.status === 401, status);
const usage = await call("GET", "/admin/usage/summary", { identity: USER1, sign: false });
check("16 usage with an unsigned User: 401", usage.status === 401, usage);
const bareTurn = await bare("POST", "/v1/chat/completions", { model: "mindstone/default", messages: [{ role: "user", content: "bare" }] });
check("16 the bare token still answers on the Admin agent", bareTurn.status === 200, bareTurn);
finish();
JS
doctor_identity
doctor_lock="${doctor_ident}"
if grep -q "\[fail\] identity.consoleKey:" <<<"${doctor_lock}"; then echo "ok 16 the doctor fails: identity.consoleKey"; else echo "FAIL 16 the doctor doesn't fail on the flag with no key: '${doctor_lock}'"; doctor_detail; failed_blocks=$((failed_blocks + 1)); fi
stop_gateway

# ---------------------------------------------------------------------------------------------------------------------
echo "-- mode: an empty key list, flag on (16b)"
configure none on
python3 - <<'PY'
import json, os, pathlib
root = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]) / "mindstone"
p = root / "config.json"
c = json.loads(p.read_text())
c["gateway"]["consoleIdentity"] = {"publicKeys": []}
p.write_text(json.dumps(c, indent=2) + "\n")
d = root / "agents"
d.mkdir(parents=True, exist_ok=True)
rec = {"id": "ua-e1", "ownerKey": "console:6650f1c2a9b3e4d5f6a7b802", "name": "Empty", "description": "", "model": "mindstone/mock", "rankedRecall": True, "enabledPersonas": [], "skills": [], "sandbox": None, "createdAt": "2026-12-13T00:00:00Z", "updatedAt": "2026-12-13T00:00:00Z"}
(d / "index.json").write_text(json.dumps({"version": 2, "agents": [rec]}))
(d / "ua-e1").mkdir(exist_ok=True)
PY
start_gateway
start_warning 16b present
block client <<'JS'
import { existsSync, readdirSync, readFileSync, statSync } from "node:fs";
import { join } from "node:path";
import { USER1, bare, chat, check, finish, raw } from "./client.mjs";
const D = join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, "mindstone");
const walk = (dir, out = []) => { if (!existsSync(dir)) return out; for (const name of readdirSync(dir)) { const p = join(dir, name); const s = statSync(p, { throwIfNoEntry: false }); if (!s) continue; if (s.isDirectory()) walk(p, out); else out.push(p); } return out; };
const holding = (needle) => walk(D).filter((f) => { try { return readFileSync(f, "utf8").includes(needle); } catch { return false; } });
const forged = await chat({ identity: { ...USER1, "x-mindstone-conversation-id": "empty-c1" }, model: "mindstone/ua-e1", text: "EMPTY16B-MARK", signature: null });
check("16b an empty key list, flag on: an unsigned owner turn to their User agent: 401", forged.status === 401 && forged.body.code === "identity_signature_required", forged);
const signed = await chat({ identity: { ...USER1, "x-mindstone-conversation-id": "empty-c1" }, model: "mindstone/ua-e1", text: "EMPTY16B-MARK" });
check("16b an empty key list, flag on: a signed owner turn (no key to verify it): 401", signed.status === 401 && signed.body.code === "identity_signature_invalid", signed);
const models = await raw("GET", "/v1/models", USER1);
check("16b an empty key list, flag on: an unsigned /v1/models: 401, no User agent listed", models.status === 401 && models.body.code === "identity_signature_required" && !JSON.stringify(models.body).includes("ua-e1"), models);
check("16b an empty key list, flag on: nothing stored", holding("EMPTY16B-MARK").length === 0 && walk(join(D, "agents", "ua-e1")).length === 0, holding("EMPTY16B-MARK"));
const bareTurn = await bare("POST", "/v1/chat/completions", { model: "mindstone/default", messages: [{ role: "user", content: "bare" }] });
check("16b an empty key list, flag on: the bare token still answers on the Admin agent", bareTurn.status === 200, bareTurn);
finish();
JS
doctor_identity
doctor_empty="${doctor_ident}"
if grep -q "\[fail\] identity.consoleKey:" <<<"${doctor_empty}"; then echo "ok 16b the doctor fails: identity.consoleKey"; else echo "FAIL 16b the doctor doesn't fail on an empty key list with the flag on: '${doctor_empty}'"; doctor_detail; failed_blocks=$((failed_blocks + 1)); fi
stop_gateway

if [[ "${failed_blocks}" -gt 0 ]]; then
  echo "Signed forwarded identity smoke test: ${failed_blocks} block(s) failed"
  exit 1
fi
echo "Signed forwarded identity smoke test passed."
completed=1
