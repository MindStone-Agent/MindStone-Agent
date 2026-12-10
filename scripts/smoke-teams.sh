#!/usr/bin/env bash
set -euo pipefail

# Microsoft Teams connector smoke (issue #32, design #20 stages I1 + I2). Non-live:
#   1. units: activity -> inbound mapping (personal/groupChat/channel, bot-mention
#      stripping, self/non-message skip), tenant + serviceUrl allowlist rules, Bot
#      Connector JWT verification matrix against a locally generated key, setup wizard
#   2. end-to-end against a LOCAL stub Bot Connector (scripts/stub-teams-server.mjs:
#      OpenID metadata + TEST JWKS, Entra token endpoint, serviceUrl replies; it signs
#      real RS256 JWTs and POSTs activities to the Gateway's /api/messages), with Gateway
#      token auth ON: valid activity accepted + replied; bad signature, missing token,
#      wrong audience/issuer, expired, serviceUrl-claim mismatch, alg none/HS256, unknown
#      key, wrong channel refused 401; wrong/missing/conflicting tenant and a
#      non-allowlisted serviceUrl refused 403; every refusal counted as rejectedCount;
#      disallowed sender and a sender without an object id denied (fail closed);
#      channel mention stripped + replied; un-mentioned group chat not answered;
#      a redelivered activity answered once; reply retried through the delivery queue
#   3. outbound after a restart from the on-disk conversation reference; dead-letter
#      after maxAttempts; no reference = dead-letter (no proactive sends)
#   4. bad client secret and a missing tenant id fail VISIBLY at startup, the route is
#      not served, and the Gateway stays healthy
#   5. token-leak check across config/status/queue/transcripts/cache/logs/status output
#   Binds gateway port base+73 + stub port base+74 — serialize per smoke protocol.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-teams-smoke.XXXXXX")"
LOG_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-teams-logs.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 73))"
STUB_PORT="$((SMOKE_PORT_BASE + 74))"
STUB_URL="http://127.0.0.1:${STUB_PORT}"
GATEWAY_URL="http://127.0.0.1:${GATEWAY_PORT}"

cleanup() {
  if [[ -n "${gateway_pid:-}" ]]; then
    kill "${gateway_pid}" >/dev/null 2>&1 || true
    wait "${gateway_pid}" >/dev/null 2>&1 || true
  fi
  if [[ -n "${stub_pid:-}" ]]; then
    kill "${stub_pid}" >/dev/null 2>&1 || true
    wait "${stub_pid}" >/dev/null 2>&1 || true
  fi
  rm -rf "${TEMP_RUNTIME}" "${LOG_DIR}"
}
trap cleanup EXIT

# Per-run, made-up values: nothing here is a real credential.
RAND="$(node -e 'console.log(require("node:crypto").randomBytes(12).toString("hex"))')"
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export MINDSTONE_AGENT_GATEWAY_TOKEN="teams-smoke-gateway-${RAND}"
export STUB_TEAMS_PORT="${STUB_PORT}"
# The local stub may stand in for Microsoft only with this flag in the gateway's own environment (#415 review).
export MINDSTONE_TEAMS_ALLOW_STUB=1
export TEAMS_SMOKE_APP_ID="11111111-2222-3333-4444-555555555555"
export TEAMS_SMOKE_APP_PASSWORD="teams-smoke-secret-${RAND}"
export TEAMS_SMOKE_TENANT_ID="aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
export STUB_TEAMS_APP_ID="${TEAMS_SMOKE_APP_ID}"
export STUB_TEAMS_APP_PASSWORD="${TEAMS_SMOKE_APP_PASSWORD}"
export TEAMS_STUB_URL="${STUB_URL}"
ALLOWED_AAD="0f0f0f0f-1111-2222-3333-444444444444"
OTHER_AAD="9e9e9e9e-5555-6666-7777-888888888888"
OTHER_TENANT="ffffffff-0000-0000-0000-000000000000"
BOT_ID="28:${TEAMS_SMOKE_APP_ID}"
SERVICE_URL="${STUB_URL}/teams/"

cd "${PROJECT_ROOT}"

echo "== Teams connector smoke test =="

npm run build:mindstone
./scripts/init-runtime.sh >"${LOG_DIR}/init.log"

RUNTIME_DATA="${TEMP_RUNTIME}/mindstone"
STATUS_FILE="${RUNTIME_DATA}/connectors/teams/status.json"

# --- 1. Units ---
MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" npx tsx <<'TS'
import assert from "node:assert/strict";
import { createSign, generateKeyPairSync } from "node:crypto";
import { createServer } from "node:http";
import { BotFrameworkKeys, TEAMS_CONNECTOR, isAllowedTeamsServiceUrl, teamsActivityToInbound, verifyBotFrameworkJwt } from "./packages/mindstone-gateway/src/index.ts";

const BOT = "28:bot-app";
const base = {
  type: "message",
  id: "act-1",
  serviceUrl: "https://smba.trafficmanager.net/amer/",
  channelId: "msteams",
  from: { id: "29:user", name: "Pat", aadObjectId: "aad-pat" },
  recipient: { id: BOT, name: "MindStone" },
  channelData: { tenant: { id: "tenant-1" } },
};

const dm = teamsActivityToInbound({ ...base, text: "hello", conversation: { id: "a:dm1", conversationType: "personal" } })!;
assert.equal(dm.chatType, "direct");
assert.equal(dm.senderId, "aad-pat", "sender is the AAD object id");
assert.equal(dm.chatId, "a:dm1");
assert.equal(dm.messageId, "act-1");
assert.equal(dm.mentioned, false);

const channel = teamsActivityToInbound({
  ...base,
  text: "<at>MindStone</at> summarize the thread",
  conversation: { id: "19:chan@thread.tacv2;messageid=1", conversationType: "channel" },
  entities: [{ type: "mention", text: "<at>MindStone</at>", mentioned: { id: BOT, name: "MindStone" } }],
})!;
assert.equal(channel.chatType, "channel");
assert.equal(channel.mentioned, true);
assert.equal(channel.text, "summarize the thread", "bot mention must strip");

const other = teamsActivityToInbound({
  ...base,
  text: "<at>Sam</at> look",
  conversation: { id: "19:g@thread.v2", conversationType: "groupChat" },
  entities: [{ type: "mention", text: "<at>Sam</at>", mentioned: { id: "29:sam", name: "Sam" } }],
})!;
assert.equal(other.chatType, "group");
assert.equal(other.mentioned, false, "a mention of someone else is not a mention of the bot");
assert.equal(other.text, "<at>Sam</at> look", "only the bot's mention is stripped");

assert.equal(teamsActivityToInbound({ ...base, type: "conversationUpdate", conversation: { id: "a:dm1" } }), undefined, "non-message activities ignored");
assert.equal(teamsActivityToInbound({ ...base, from: { id: BOT }, text: "me", conversation: { id: "a:dm1" } }), undefined, "own messages ignored");
assert.equal(teamsActivityToInbound({ ...base, text: "   ", conversation: { id: "a:dm1" } }), undefined, "empty text ignored");
assert.equal(teamsActivityToInbound({ ...base, from: { id: "29:x" }, text: "hi", conversation: { id: "a:dm1", conversationType: "personal" } })!.senderId, undefined, "no object id -> no senderId (framework denies)");
assert.equal(teamsActivityToInbound({ ...base, text: "hi", conversation: { id: "a:dm1", conversationType: "weird" } })!.chatType, undefined, "unknown conversation type stays unknown");
assert.equal(teamsActivityToInbound({ ...base, from: { id: "29:u", aadObjectId: "0F0F-ABC" }, text: "hi", conversation: { id: "a:dm1" } })!.senderId, "0f0f-abc", "object ids are lower-cased");

// Config URLs that would carry the secret or the bot token: the tenant's Entra token endpoint, https elsewhere
// (a loopback stub only with the stub flag).
process.env.UNIT_TEAMS_APP_ID = "22222222-3333-4444-5555-666666666666";
process.env.UNIT_TEAMS_TENANT = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee";
const unitSection = { appIdEnv: "UNIT_TEAMS_APP_ID", tenantIdEnv: "UNIT_TEAMS_TENANT" };
const send = (extra: Record<string, unknown>) =>
  TEAMS_CONNECTOR.sendOutbound({ config: {}, channelConfig: { ...unitSection, ...extra }, credential: "unit-secret" } as never, { text: "x", chatId: "a:none" });
await assert.rejects(send({ tokenUrl: "http://login.example/token" }), /tokenUrl must be the tenant's Microsoft Entra token endpoint/);
await assert.rejects(send({ tokenUrl: "https://other.example/t" }), /tokenUrl must be the tenant's Microsoft Entra token endpoint/);
// The app id is a GUID even from a ref: a file or variable can't carry anything else out as client_id.
process.env.UNIT_TEAMS_NOT_A_GUID = "some-other-value-0123456789";
await assert.rejects(send({ appIdEnv: "UNIT_TEAMS_NOT_A_GUID" }), /app id must be the app \(client\) GUID/);
// Without the stub flag, no loopback stand-in for Microsoft.
delete process.env.MINDSTONE_TEAMS_ALLOW_STUB;
await assert.rejects(send({ tokenUrl: "http://127.0.0.1:1/t" }), /tokenUrl must be the tenant's Microsoft Entra token endpoint/);
await assert.rejects(send({ openIdMetadataUrl: "http://127.0.0.1:1/meta" }), /openIdMetadataUrl may only be/);
await assert.rejects(send({ allowedServiceUrls: ["http://127.0.0.1:1/teams/"] }), /not an https URL/);
process.env.MINDSTONE_TEAMS_ALLOW_STUB = "1";
await assert.rejects(send({ openIdMetadataUrl: "http://login.example/meta" }), /openIdMetadataUrl may only be/);
await assert.rejects(send({ allowedServiceUrls: ["http://smba.example/"] }), /not an https URL/);
await assert.rejects(send({ allowedServiceUrls: [] }), /non-empty list/);
process.env.UNIT_TEAMS_DOMAIN_TENANT = "example.onmicrosoft.com";
await assert.rejects(send({ tenantIdEnv: "UNIT_TEAMS_DOMAIN_TENANT" }), /tenant id must be the directory \(tenant\) GUID/);
await assert.rejects(TEAMS_CONNECTOR.sendOutbound({ config: {}, channelConfig: { ...unitSection, tenantIdEnv: "UNSET_TEAMS_TENANT" }, credential: "s" } as never, { text: "x", chatId: "a" }), /tenant id unresolved/);

// The openIdMetadataUrl override can't switch validation off: Microsoft's host or loopback only, refused at startup.
const startWith = (extra: Record<string, unknown>) =>
  TEAMS_CONNECTOR.startInbound({ config: {}, channelConfig: { ...unitSection, ...extra }, credential: "unit-secret", registerHttpRoute: () => () => undefined } as never, async () => undefined);
await assert.rejects(startWith({ openIdMetadataUrl: "https://keys.attacker.example/.well-known/openidconfiguration" }), /openIdMetadataUrl may only be/);
await assert.rejects(startWith({ openIdMetadataUrl: "https://login.botframework.com.attacker.example/v1/.well-known/openidconfiguration" }), /openIdMetadataUrl may only be/);
await assert.rejects(startWith({ openIdMetadataUrl: "http://login.botframework.com/v1/.well-known/openidconfiguration" }), /openIdMetadataUrl may only be/);

// Two local servers: metadata on one origin, keys on another.
const testJwk = { ...generateKeyPairSync("rsa", { modulusLength: 2048 }).publicKey.export({ format: "jwk" }), kid: "k1", endorsements: ["msteams"] };
let keyFetches = 0;
const keysServer = createServer((_req, res) => {
  keyFetches += 1;
  res.writeHead(200, { "Content-Type": "application/json" });
  res.end(JSON.stringify({ keys: [testJwk] }));
});
await new Promise<void>((resolve) => keysServer.listen(0, "127.0.0.1", resolve));
const keysPort = (keysServer.address() as { port: number }).port;
let jwksUriForMetadata = "";
let metaPort = 0;
// Serves metadata at /same (jwks_uri on this origin) and /cross (jwks_uri elsewhere), and its own keys at /keys.
const metaServer = createServer((req, res) => {
  res.writeHead(200, { "Content-Type": "application/json" });
  if (req.url === "/keys") {
    keyFetches += 1;
    res.end(JSON.stringify({ keys: [testJwk] }));
    return;
  }
  res.end(JSON.stringify({ jwks_uri: req.url === "/same" ? `http://127.0.0.1:${metaPort}/keys` : jwksUriForMetadata }));
});
await new Promise<void>((resolve) => metaServer.listen(0, "127.0.0.1", resolve));
metaPort = (metaServer.address() as { port: number }).port;
// jwks_uri on another origin (other port) is refused, and no key is fetched from it.
jwksUriForMetadata = `http://127.0.0.1:${keysPort}/keys`;
await assert.rejects(new BotFrameworkKeys(`http://127.0.0.1:${metaPort}/cross`).refresh(), /jwks_uri/);
assert.equal(keyFetches, 0, "keys on another origin are never fetched");
// Same origin works; then repeated unknown kids do not refetch inside the rate-limit window.
const keySet = new BotFrameworkKeys(`http://127.0.0.1:${metaPort}/same`);
await keySet.refresh();
assert.equal(keyFetches, 1);
assert.ok(await keySet.get("k1"), "known key found");
for (let i = 0; i < 10; i += 1) assert.equal(await keySet.get(`unknown-${i}`), undefined);
assert.equal(keyFetches, 1, `unknown key ids must not refetch the keys inside the window (fetched ${keyFetches} times)`);
keysServer.close();
metaServer.close();

// serviceUrl allowlist
const allow = ["https://smba.trafficmanager.net/"];
assert.ok(isAllowedTeamsServiceUrl("https://smba.trafficmanager.net/amer/", allow));
assert.ok(!isAllowedTeamsServiceUrl("https://smba.trafficmanager.net.evil.example/amer/", allow), "host suffix trick refused");
assert.ok(!isAllowedTeamsServiceUrl("http://smba.trafficmanager.net/amer/", allow), "scheme downgrade refused");
assert.ok(!isAllowedTeamsServiceUrl("https://user:pw@smba.trafficmanager.net/amer/", allow), "credentials in URL refused");
assert.ok(!isAllowedTeamsServiceUrl("https://smba.trafficmanager.net:8443/amer/", allow), "other port refused");
assert.ok(!isAllowedTeamsServiceUrl("https://smba.trafficmanager.net/amer/?x=1", allow), "query refused");
assert.ok(!isAllowedTeamsServiceUrl("not a url", allow));
assert.ok(isAllowedTeamsServiceUrl("http://127.0.0.1:9/teams/", ["http://127.0.0.1:9/teams"]));
assert.ok(!isAllowedTeamsServiceUrl("http://127.0.0.1:9/teamsevil/", ["http://127.0.0.1:9/teams"]), "path prefix on a segment boundary only");

// JWT verification matrix
const { publicKey, privateKey } = generateKeyPairSync("rsa", { modulusLength: 2048 });
const jwk = { ...publicKey.export({ format: "jwk" }), kid: "k1", endorsements: ["msteams"] };
const unendorsed = { ...jwk, kid: "k2", endorsements: ["slack"] };
const keys: Record<string, unknown> = { k1: jwk, k2: unendorsed };
const getKey = async (kid: string) => keys[kid] as never;
const b64 = (v: unknown) => Buffer.from(JSON.stringify(v)).toString("base64url");
const now = Math.floor(Date.now() / 1000);
const SU = "https://smba.trafficmanager.net/amer/";
function sign(claims: Record<string, unknown>, header: Record<string, unknown> = {}) {
  const input = `${b64({ alg: "RS256", kid: "k1", ...header })}.${b64({ iss: "https://api.botframework.com", aud: "app-1", exp: now + 600, nbf: now - 10, serviceurl: SU, ...claims })}`;
  const s = createSign("RSA-SHA256");
  s.update(input);
  return `${input}.${s.sign(privateKey).toString("base64url")}`;
}
const opts = { appId: "app-1", channelId: "msteams", serviceUrl: SU, getKey };
assert.equal((await verifyBotFrameworkJwt(sign({}), opts)).ok, true, "valid token accepted");
assert.equal((await verifyBotFrameworkJwt(sign({ aud: ["app-1"] }), opts)).ok, true, "aud array with only our id accepted");
assert.equal((await verifyBotFrameworkJwt(sign({ serviceurl: undefined, serviceUrl: SU }), opts)).ok, true, "camel-case serviceUrl claim also read");
const refusals: Array<[string, string, string]> = [
  [sign({ aud: "other-app" }), "audience", "wrong audience"],
  [sign({ aud: ["app-1", "other-app"] }), "audience", "aud array naming another app"],
  [sign({ iss: "https://sts.windows.net/x/" }), "issuer", "wrong issuer"],
  [sign({ exp: now - 3600 }), "expired", "expired"],
  [sign({ exp: undefined }), "expiry", "no exp"],
  [sign({ nbf: now + 3600 }), "not yet valid", "nbf in the future"],
  [sign({ serviceurl: "https://evil.example/" }), "serviceUrl", "serviceurl claim mismatch"],
  [sign({ serviceUrl: "https://evil.example/" }), "serviceUrl", "both claim spellings present and disagreeing"],
  [sign({ serviceurl: undefined }), "serviceUrl", "no serviceurl claim"],
  [sign({}, { alg: "HS256" }), "RS256", "HS256"],
  [sign({}, { kid: "missing" }), "unknown", "unknown kid"],
  [sign({}, { kid: "k2" }), "endorsed", "key not endorsed for msteams"],
  [sign({}).replace(/\.[^.]+$/, ".AAAA"), "signature", "bad signature"],
  [`${b64({ alg: "none" })}.${b64({ aud: "app-1" })}.`, "malformed", "alg none, empty signature"],
  [`${b64({ alg: "none", kid: "k1" })}.${b64({ iss: "https://api.botframework.com", aud: "app-1", exp: now + 600, serviceurl: SU })}.AAAA`, "RS256", "alg none with a signature"],
  ["a.b", "malformed", "two parts"],
  ["", "missing", "empty"],
];
const unendorsedResult = await verifyBotFrameworkJwt(sign({}, { kid: "k2" }), opts);
assert.ok(!unendorsedResult.ok && unendorsedResult.status === 403, "an unendorsed key is 403, as Microsoft prescribes");
for (const [token, fragment, label] of refusals) {
  const result = await verifyBotFrameworkJwt(token, opts);
  assert.equal(result.ok, false, `${label} must be refused`);
  assert.ok(!result.ok && result.reason.includes(fragment), `${label}: reason "${!result.ok ? result.reason : ""}" should mention ${fragment}`);
}
// A tampered payload under a valid signature.
const good = sign({}).split(".");
const tampered = `${good[0]}.${b64({ iss: "https://api.botframework.com", aud: "app-1", exp: now + 600, serviceurl: SU, extra: 1 })}.${good[2]}`;
assert.equal((await verifyBotFrameworkJwt(tampered, opts)).ok, false, "tampered payload refused");

// Setup wizard: refs only.
const texts = ["MY_TEAMS_APP_ID", "MY_TEAMS_SECRET", "MY_TEAMS_TENANT", "AAD-1, aad-2"];
let noted = "";
const prompter = { note: async (m: string) => { noted = m; }, confirm: async () => true, select: async () => "env", text: async () => texts.shift() } as never;
const setup = await TEAMS_CONNECTOR.setup!.configure({ config: {}, prompter });
const section = (setup.config.channels as Record<string, Record<string, unknown>>).teams;
assert.equal(section.appIdEnv, "MY_TEAMS_APP_ID");
assert.equal(section.tokenEnv, "MY_TEAMS_SECRET");
assert.equal(section.tenantIdEnv, "MY_TEAMS_TENANT");
assert.deepEqual(section.allowedSenders, ["aad-1", "aad-2"]);
assert.ok(noted.includes("/api/messages") && noted.includes("Nothing is created in Azure"), "setup prints the checklist and creates nothing");
console.log("teams mapping + allowlist + JWT + setup unit assertions passed");
TS

# --- 2. End-to-end against the stub Bot Connector ---
node scripts/stub-teams-server.mjs >"${LOG_DIR}/stub.log" 2>&1 &
stub_pid=$!
for _ in $(seq 1 40); do
  curl -s "${STUB_URL}/_test/sent" >/dev/null 2>&1 && break
  sleep 0.25
done

write_config() {
  node - "$@" <<'NODE'
const { readFileSync, writeFileSync } = require("node:fs");
const configPath = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/config.json`;
const config = JSON.parse(readFileSync(configPath, "utf8"));
const stub = process.env.TEAMS_STUB_URL;
config.routing = { mode: "mock", defaultAgentId: "default", defaultModel: "mindstone/mock", mock: { responsePrefix: "Mock response" } };
config.gateway = { ...(config.gateway ?? {}), auth: { mode: "token", tokenEnv: "MINDSTONE_AGENT_GATEWAY_TOKEN" } };
config.session = { mode: "per_surface" };
config.channels = {
  teams: {
    enabled: true,
    appIdEnv: "TEAMS_SMOKE_APP_ID",
    tokenEnv: "TEAMS_SMOKE_APP_PASSWORD",
    tenantIdEnv: "TEAMS_SMOKE_TENANT_ID",
    tokenUrl: `${stub}/tenant/oauth2/v2.0/token`,
    openIdMetadataUrl: `${stub}/v1/.well-known/openidconfiguration`,
    allowedServiceUrls: [`${stub}/teams/`],
    allowedSenders: ["0f0f0f0f-1111-2222-3333-444444444444"],
    // The same person is the owner: their direct message is an owner turn, their channel post is not.
    ownerSenders: ["0f0f0f0f-1111-2222-3333-444444444444"],
    queueDrainMs: 250,
  },
};
writeFileSync(configPath, `${JSON.stringify(config, null, 2)}\n`);
NODE
}
write_config

start_gateway() {
  ./scripts/start-gateway.sh >"${LOG_DIR}/$1" 2>&1 &
  gateway_pid=$!
  for _ in $(seq 1 40); do
    curl -s "${GATEWAY_URL}/health" >/dev/null 2>&1 && break
    sleep 0.5
  done
}
stop_gateway() {
  kill "${gateway_pid}" >/dev/null 2>&1 || true
  wait "${gateway_pid}" >/dev/null 2>&1 || true
  unset gateway_pid
}

wait_for_status() {
  local pattern="$1"
  for _ in $(seq 1 60); do
    grep -q "${pattern}" "${STATUS_FILE}" 2>/dev/null && return 0
    sleep 0.25
  done
  echo "status never matched: ${pattern}" >&2
  echo "actual status: $(cat "${STATUS_FILE}" 2>/dev/null || echo '<missing>')" >&2
  return 1
}

start_gateway gateway.log
wait_for_status '"state": "running"'

# Route is served outside Gateway auth; the rest of the Gateway still needs the token.
test "$(curl -s -o /dev/null -w '%{http_code}' "${GATEWAY_URL}/api/messages")" = "405"
test "$(curl -s -o /dev/null -w '%{http_code}' "${GATEWAY_URL}/status")" = "401"

# activity <conversationId> <conversationType> <text> <aad> [extra json merged last]
activity() {
  node -e '
const [conv, type, text, aad, extra] = process.argv.slice(1);
const a = {
  type: "message",
  id: `act-${Math.random().toString(36).slice(2)}`,
  timestamp: new Date().toISOString(),
  serviceUrl: process.env.SERVICE_URL,
  channelId: "msteams",
  from: { id: "29:user", name: "Smoke User", ...(aad ? { aadObjectId: aad } : {}) },
  recipient: { id: process.env.BOT_ID, name: "MindStone" },
  conversation: { id: conv, conversationType: type, tenantId: process.env.TEAMS_SMOKE_TENANT_ID },
  channelData: { tenant: { id: process.env.TEAMS_SMOKE_TENANT_ID } },
  text,
};
const merge = (t, s) => { for (const [k, v] of Object.entries(s)) { if (v && typeof v === "object" && !Array.isArray(v) && t[k] && typeof t[k] === "object") merge(t[k], v); else t[k] = v; } return t; };
console.log(JSON.stringify(merge(a, extra ? JSON.parse(extra) : {})));
' "$@"
}
export SERVICE_URL BOT_ID

# send <activity json> [jwt overrides json] -> prints the HTTP status the connector answered
send() {
  local jwt="${2:-}"
  [[ -n "${jwt}" ]] || jwt='{}'
  curl -s -X POST "${STUB_URL}/_test/send" -H "Content-Type: application/json" \
    -d "{\"target\":\"${GATEWAY_URL}/api/messages\",\"activity\":$1,\"jwt\":${jwt}}" |
    node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>console.log(JSON.parse(d).status))'
}

sent_count() {
  curl -s "${STUB_URL}/_test/sent" | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>console.log(JSON.parse(d).sent.length))'
}

wait_for_sent() {
  local expected="$1"
  for _ in $(seq 1 60); do
    if [[ "$(sent_count)" -ge "${expected}" ]]; then return 0; fi
    sleep 0.25
  done
  echo "stub never received ${expected} reply activities; got $(sent_count)" >&2
  return 1
}

expect_status() {
  local expected="$1" label="$2" got
  got="$(send "$3" "${4:-}")"
  if [[ "${got}" != "${expected}" ]]; then
    echo "${label}: expected HTTP ${expected}, got ${got}" >&2
    exit 1
  fi
}

# Valid personal message from an allowed sender -> 200 + reply through the serviceUrl.
DM_CONV="a:dm-smoke-1"
DM="$(activity "${DM_CONV}" personal "hello agent" "${ALLOWED_AAD}")"
DM_ID="$(node -e 'console.log(JSON.parse(process.argv[1]).id)' "${DM}")"
expect_status 200 "valid activity" "${DM}"
wait_for_sent 1
SENT="$(curl -s "${STUB_URL}/_test/sent")"
node -e '
const s = JSON.parse(process.argv[1]).sent[0];
const fail = (m) => { console.error(m, JSON.stringify(s)); process.exit(1); };
if (s.conversationId !== process.argv[2]) fail("reply went to the wrong conversation");
if (s.body.type !== "message" || !String(s.body.text).includes("Mock response")) fail("reply is not the routed answer");
if (s.body.replyToId !== process.argv[3]) fail("reply does not reference the inbound activity");
if (s.body.from?.id !== process.argv[4]) fail("reply is not from the bot id");
' "${SENT}" "${DM_CONV}" "${DM_ID}" "${BOT_ID}"

# Redelivery of the same activity is acknowledged but not answered twice.
expect_status 200 "redelivered activity" "${DM}"

# Refusals: each is 401/403, counted, and never answered.
REJECTED=0
refuse() {
  expect_status "$@"
  REJECTED=$((REJECTED + 1))
}
GOOD="$(activity "${DM_CONV}" personal "should never be answered" "${ALLOWED_AAD}")"
refuse 401 "missing bearer token" "${GOOD}" '{"omit":true}'
refuse 401 "bad signature (key not in JWKS)" "${GOOD}" '{"rogue":true}'
refuse 401 "wrong audience" "${GOOD}" '{"aud":"99999999-0000-0000-0000-000000000000"}'
refuse 401 "wrong issuer" "${GOOD}" '{"iss":"https://login.microsoftonline.com/x/v2.0"}'
EXPIRED_JWT="$(printf '{"exp":%s}' "$(( $(date +%s) - 3600 ))")"
refuse 401 "expired token" "${GOOD}" "${EXPIRED_JWT}"
refuse 401 "serviceUrl claim mismatch" "${GOOD}" '{"serviceUrl":"http://127.0.0.1:1/elsewhere/"}'
refuse 401 "alg none" "${GOOD}" '{"none":true}'
refuse 401 "alg HS256" "${GOOD}" '{"alg":"HS256"}'
refuse 401 "unknown key id" "${GOOD}" '{"kid":"not-a-key"}'
refuse 403 "channel the key is not endorsed for" "$(activity "${DM_CONV}" personal "x" "${ALLOWED_AAD}" '{"channelId":"slack"}')"
WRONG_TENANT_EXTRA="$(printf '{"channelData":{"tenant":{"id":"%s"}},"conversation":{"tenantId":"%s"}}' "${OTHER_TENANT}" "${OTHER_TENANT}")"
CONFLICT_TENANT_EXTRA="$(printf '{"conversation":{"tenantId":"%s"}}' "${OTHER_TENANT}")"
EVIL_URL_EXTRA="$(printf '{"serviceUrl":"%s/evil/"}' "${STUB_URL}")"
refuse 403 "wrong tenant" "$(activity "${DM_CONV}" personal "x" "${ALLOWED_AAD}" "${WRONG_TENANT_EXTRA}")"
refuse 403 "conflicting tenant fields" "$(activity "${DM_CONV}" personal "x" "${ALLOWED_AAD}" "${CONFLICT_TENANT_EXTRA}")"
refuse 403 "missing tenant" "$(activity "${DM_CONV}" personal "x" "${ALLOWED_AAD}" '{"channelData":{"tenant":null},"conversation":{"tenantId":null}}')"
# A body that is not an activity is refused and counted; an oversized body is refused before it is read.
MALFORMED_STATUS="$(curl -s -o /dev/null -w '%{http_code}' -X POST "${GATEWAY_URL}/api/messages" -H "Authorization: Bearer abc.def.ghi" -H "Content-Type: application/json" -d '[1,2]')"
test "${MALFORMED_STATUS}" = "400" || { echo "malformed body: expected 400, got ${MALFORMED_STATUS}" >&2; exit 1; }
REJECTED=$((REJECTED + 1))
head -c 300000 /dev/zero | tr '\0' 'a' >"${LOG_DIR}/big.json"
BIG_STATUS="$(curl -s -o /dev/null -w '%{http_code}' -X POST "${GATEWAY_URL}/api/messages" -H "Authorization: Bearer abc.def.ghi" -H "Content-Type: application/json" --data-binary @"${LOG_DIR}/big.json")"
test "${BIG_STATUS}" = "413" || { echo "oversized body: expected 413, got ${BIG_STATUS}" >&2; exit 1; }
rm -f "${LOG_DIR}/big.json"
refuse 403 "serviceUrl not allowlisted" "$(activity "${DM_CONV}" personal "x" "${ALLOWED_AAD}" "${EVIL_URL_EXTRA}")"
# The serviceUrl refusal (the latest so far) records its reason.
wait_for_status '"lastRejectReason": "activity serviceUrl is not allowlisted"'
# Ten forged key ids in a row don't refetch the signing keys (rate limit): the count is unchanged.
stub_jwks_fetches() {
  curl -s "${STUB_URL}/_test/stats" | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>console.log(JSON.parse(d).jwksFetches))'
}
JWKS_BEFORE="$(stub_jwks_fetches)"
for i in $(seq 1 10); do refuse 401 "unknown key id ${i}" "${GOOD}" "{\"kid\":\"forged-${i}\"}"; done
JWKS_AFTER="$(stub_jwks_fetches)"
test "${JWKS_AFTER}" = "${JWKS_BEFORE}" || { echo "unknown key ids refetched the signing keys: ${JWKS_BEFORE} -> ${JWKS_AFTER} fetches" >&2; exit 1; }
wait_for_status "\"rejectedCount\": ${REJECTED},"
wait_for_status '"lastRejectReason": "token signing key unknown"'
# Refused traffic never lands in lastError, so it can't hide a real error.
if node -e 'const s = JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8")); process.exit(s.lastError && /token|tenant|serviceUrl|bearer|activity|channel/.test(s.lastError) ? 0 : 1)' "${STATUS_FILE}"; then
  echo "refusals must not overwrite lastError: $(cat "${STATUS_FILE}")" >&2
  exit 1
fi
test "$(sent_count)" -eq 1 || { echo "a refused or redelivered activity was answered: $(sent_count) replies" >&2; exit 1; }

# Disallowed sender, and a sender with no object id -> accepted at the transport, denied by the allowlist.
expect_status 200 "disallowed sender" "$(activity "a:dm-mallory" personal "let me in" "${OTHER_AAD}")"
expect_status 200 "sender without object id" "$(activity "a:dm-anon" personal "who am i" "")"
wait_for_status '"deniedCount": 2'

# Channel mention -> mention stripped, replied in the same conversation.
CHAN_CONV="19:ops@thread.tacv2;messageid=1700000000000"
MENTION_EXTRA="$(printf '{"entities":[{"type":"mention","text":"<at>MindStone</at>","mentioned":{"id":"%s","name":"MindStone"}}]}' "${BOT_ID}")"
expect_status 200 "channel mention" "$(activity "${CHAN_CONV}" channel "<at>MindStone</at> summarize the incident" "${ALLOWED_AAD}" "${MENTION_EXTRA}")"
wait_for_sent 2
curl -s "${STUB_URL}/_test/sent" | grep -q '"conversationId":"19:ops@thread.tacv2;messageid=1700000000000"'

# Group chat without a mention -> recorded, not answered (trigger gate).
expect_status 200 "un-mentioned group chat" "$(activity "19:group@thread.v2" groupChat "ambient chatter" "${ALLOWED_AAD}")"

# Reply delivery failure -> retried by the queue, delivered on attempt 2.
curl -s -X POST "${STUB_URL}/_test/fail" -H "Content-Type: application/json" -d '{"count":1}' >/dev/null
expect_status 200 "retry message" "$(activity "${DM_CONV}" personal "retry me" "${ALLOWED_AAD}")"
wait_for_sent 3
QUEUE_FILE="${RUNTIME_DATA}/connectors/teams/queue.json"
grep -q '"attempts": 2' "${QUEUE_FILE}"
test "$(grep -c '"status": "delivered"' "${QUEUE_FILE}")" -eq 3
# Nothing else was answered: not the redelivery, the denials, or the group chatter.
sleep 1
test "$(sent_count)" -eq 3

# Transcripts: connector source metadata, mention stripped, group chatter recorded.
grep -rq 'connector:teams' "${RUNTIME_DATA}/transcripts/"
grep -rq 'summarize the incident' "${RUNTIME_DATA}/transcripts/"
if grep -rq '<at>MindStone</at>' "${RUNTIME_DATA}/transcripts/"; then
  echo "bot mention markup must be stripped before the transcript" >&2
  exit 1
fi
grep -rq 'ambient chatter' "${RUNTIME_DATA}/transcripts/"
# Owner trust: ownerSenders makes the owner's DM an owner turn; the same person's channel post is not one.
RUNTIME_DATA="${RUNTIME_DATA}" node <<'NODE'
const { readdirSync, readFileSync } = require("node:fs");
const { join } = require("node:path");
const dir = join(process.env.RUNTIME_DATA, "transcripts");
const entries = readdirSync(dir).filter((n) => n.endsWith(".jsonl")).flatMap((n) =>
  readFileSync(join(dir, n), "utf8").split("\n").filter(Boolean).map((l) => JSON.parse(l)));
const user = (text) => {
  const found = entries.filter((e) => e.role === "user" && e.text === text);
  if (found.length !== 1) throw new Error(`expected one user entry "${text}", got ${found.length}`);
  return found[0];
};
if (user("hello agent").metadata.ownerTurn !== true) throw new Error("the owner's Teams DM must be an owner turn");
if (user("summarize the incident").metadata.ownerTurn !== false) throw new Error("the owner's Teams channel post must not be an owner turn");
console.log("owner turn: DM yes, channel post no");
NODE
# The conversation-reference cache is private and holds no token.
test "$(node -e 'console.log((require("node:fs").statSync(process.argv[1]).mode & 0o777).toString(8))' "${RUNTIME_DATA}/connectors/teams/conversations.json")" = "600"
grep -q "\"${DM_CONV}\"" "${RUNTIME_DATA}/connectors/teams/conversations.json"

stop_gateway
echo "e2e: valid accepted, ${REJECTED} refusals counted, 2 denials, 3 replies (1 retried)"

# --- 3. Outbound from the on-disk reference after a restart; dead-letter ---
MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" DM_CONV="${DM_CONV}" npx tsx <<'TS'
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { ConnectorDeliveryQueue } from "./packages/mindstone-core/src/index.ts";
import { TEAMS_CONNECTOR } from "./packages/mindstone-gateway/src/index.ts";

const config = JSON.parse(readFileSync(`${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/config.json`, "utf8"));
const ctx = { config, channelConfig: config.channels.teams, credential: process.env.TEAMS_SMOKE_APP_PASSWORD };
const stub = process.env.TEAMS_STUB_URL;
const sentCount = async () => (await (await fetch(`${stub}/_test/sent`)).json()).sent.length;
const deliver = (entry: { message: never }) => TEAMS_CONNECTOR.sendOutbound(ctx as never, entry.message);

const queue = new ConnectorDeliveryQueue("teams");
const before = await sentCount();
// A fresh process: no token in memory, the serviceUrl comes from conversations.json.
queue.enqueue({ text: "queued before restart", chatId: process.env.DM_CONV });
await queue.drain(deliver as never);
assert.equal(await sentCount(), before + 1, "reply delivered from the on-disk conversation reference");

await fetch(`${stub}/_test/fail`, { method: "POST", body: JSON.stringify({ count: 100 }) });
queue.enqueue({ text: "doomed", chatId: process.env.DM_CONV }, { maxAttempts: 2 });
queue.enqueue({ text: "nobody wrote first", chatId: "a:never-seen" }, { maxAttempts: 2 });
for (let round = 0; round < 3; round += 1) await queue.drain(deliver as never, { nowMs: Date.now() + (round + 1) * 10 * 60_000 });
await fetch(`${stub}/_test/fail`, { method: "POST", body: JSON.stringify({ count: 0 }) });
const dead = queue.deadLetters();
assert.equal(dead.length, 2, "both dead-letter after maxAttempts");
assert.ok(dead.some((entry) => entry.message.text === "doomed" && entry.lastError === "Teams send failed: HTTP 503"), JSON.stringify(dead.map((d) => d.lastError)));
assert.ok(dead.some((entry) => entry.message.text === "nobody wrote first" && /no conversation reference/.test(entry.lastError ?? "")), "no proactive sends");
assert.equal(queue.status().pending, 0);

// Send-time re-checks: a cached reference is checked again against the CURRENT config.
// (a) allowedServiceUrls narrowed after caching -> the reply never goes to the old serviceUrl.
const narrowed = { ...ctx, channelConfig: { ...config.channels.teams, allowedServiceUrls: ["http://127.0.0.1:1/elsewhere/"] } };
const sentBeforeRechecks = await sentCount();
const recheck = new ConnectorDeliveryQueue("teams-recheck");
recheck.enqueue({ text: "allowlist narrowed", chatId: process.env.DM_CONV }, { maxAttempts: 1 });
await recheck.drain(((entry: { message: never }) => TEAMS_CONNECTOR.sendOutbound(narrowed as never, entry.message)) as never);
// (b) tenant retargeted after caching -> the reference belongs to another tenant.
process.env.TEAMS_SMOKE_OTHER_TENANT_ID = "bbbbbbbb-0000-0000-0000-000000000000";
const retargeted = { ...ctx, channelConfig: { ...config.channels.teams, tenantIdEnv: "TEAMS_SMOKE_OTHER_TENANT_ID" } };
recheck.enqueue({ text: "tenant retargeted", chatId: process.env.DM_CONV }, { maxAttempts: 1 });
await recheck.drain(((entry: { message: never }) => TEAMS_CONNECTOR.sendOutbound(retargeted as never, entry.message)) as never);
const rechecked = recheck.deadLetters();
assert.ok(rechecked.some((e) => e.message.text === "allowlist narrowed" && /serviceUrl is not allowlisted/.test(e.lastError ?? "")), `narrowed allowlist must dead-letter: ${JSON.stringify(rechecked.map((e) => e.lastError))}`);
assert.ok(rechecked.some((e) => e.message.text === "tenant retargeted" && /another tenant/.test(e.lastError ?? "")), `retargeted tenant must dead-letter: ${JSON.stringify(rechecked.map((e) => e.lastError))}`);
assert.equal(await sentCount(), sentBeforeRechecks, "nothing was sent by the re-checked replies");
console.log("teams restart delivery + dead-letter + send-time re-check assertions passed");
TS

# --- 4. Bad client secret / missing tenant fail visibly; Gateway stays healthy ---
TEAMS_SMOKE_APP_PASSWORD="wrong-${RAND}" start_gateway gateway-badsecret.log
test "$(curl -s -o /dev/null -w '%{http_code}' "${GATEWAY_URL}/health")" = "200"
wait_for_status '"state": "error"'
grep -q 'token request failed: HTTP 401 (invalid_client)' "${STATUS_FILE}"
# Not served: the request falls through to Gateway auth instead of the connector's 405.
test "$(curl -s -o /dev/null -w '%{http_code}' "${GATEWAY_URL}/api/messages")" = "401"
stop_gateway

rm -f "${STATUS_FILE}"
TEAMS_SMOKE_TENANT_ID="" start_gateway gateway-notenant.log
test "$(curl -s -o /dev/null -w '%{http_code}' "${GATEWAY_URL}/health")" = "200"
wait_for_status '"state": "error"'
grep -q 'tenant id unresolved' "${STATUS_FILE}"
test "$(curl -s -o /dev/null -w '%{http_code}' "${GATEWAY_URL}/api/messages")" = "401"
stop_gateway

# --- 5. Token-leak check ---
STATUS_JSON="$(./scripts/mindstone status --json)"
grep -q '"connectorId": "teams"' <<<"${STATUS_JSON}"
LEAKS=0
NEEDLE_LABELS=("client secret" "wrong client secret" "issued bot token")
NEEDLES=("${TEAMS_SMOKE_APP_PASSWORD}" "wrong-${RAND}" "stub-bot-token-")
for i in 0 1 2; do
  if grep -rqF -- "${NEEDLES[$i]}" "${RUNTIME_DATA}" "${LOG_DIR}" || grep -qF -- "${NEEDLES[$i]}" <<<"${STATUS_JSON}"; then
    echo "secret material leaked: the ${NEEDLE_LABELS[$i]} was found" >&2
    LEAKS=1
  fi
done
# Message text and inbound tokens never reach the logs.
for text in "hello agent" "summarize the incident" "Bearer ey"; do
  if grep -rqF -- "${text}" "${LOG_DIR}"; then
    echo "log contains message text or a token: ${text}" >&2
    LEAKS=1
  fi
done
test "${LEAKS}" -eq 0

echo "Teams connector smoke test passed."
