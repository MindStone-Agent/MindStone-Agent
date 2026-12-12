#!/usr/bin/env bash
set -euo pipefail

# Telegram connector MVP smoke (issue #17):
#   1. update -> inbound mapping units (chat types, topics/threads, mention
#      entity + reply-to-bot detection, media captions, bot-message skip)
#   2. end-to-end against a LOCAL stub Bot API (same execution path as live):
#      allowed DM -> mock reply via sendMessage with reply correlation;
#      non-allowlisted sender denied (no unrestricted access by default);
#      group gated on mention; delivery failure retried by the queue drain
#   3. bad token fails VISIBLY at startup while the gateway stays healthy
#   Binds gateway port base+12 + stub port base+13 — serialize per smoke protocol.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-telegram-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 12))"
STUB_PORT="$((SMOKE_PORT_BASE + 13))"
STUB_URL="http://127.0.0.1:${STUB_PORT}"

cleanup() {
  if [[ -n "${gateway_pid:-}" ]]; then
    kill "${gateway_pid}" >/dev/null 2>&1 || true
    wait "${gateway_pid}" >/dev/null 2>&1 || true
  fi
  if [[ -n "${stub_pid:-}" ]]; then
    kill "${stub_pid}" >/dev/null 2>&1 || true
    wait "${stub_pid}" >/dev/null 2>&1 || true
  fi
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT

export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
# The local stub may stand in for the service only with this flag in the gateway's own environment.
export MINDSTONE_CONNECTOR_ALLOW_STUB=1
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export STUB_TELEGRAM_PORT="${STUB_PORT}"
export TELEGRAM_SMOKE_TOKEN="stub-token"

cd "${PROJECT_ROOT}"

echo "== Telegram connector smoke test =="

npm run build:mindstone
./scripts/init-runtime.sh >/tmp/mindstone-agent-telegram-init.log

RUNTIME_DATA="${TEMP_RUNTIME}/mindstone"

# --- 1. Update -> inbound mapping units ---
MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" npx tsx <<'TS'
import assert from "node:assert/strict";
import { telegramUpdateToInbound } from "./packages/mindstone-gateway/src/index.ts";

const BOT = { id: 999001, username: "mindstone_stub_bot" };

const dm = telegramUpdateToInbound(
  { update_id: 1, message: { message_id: 10, from: { id: 777, username: "clint" }, chat: { id: 777, type: "private" }, text: "hello", date: 1751464800 } },
  BOT,
)!;
assert.equal(dm.chatType, "direct");
assert.equal(dm.senderId, "777");
assert.equal(dm.messageId, "10");
assert.ok(dm.timestamp?.startsWith("2025") || dm.timestamp?.startsWith("2026"));

const topic = telegramUpdateToInbound(
  { update_id: 2, message: { message_id: 11, from: { id: 777 }, chat: { id: -100123, type: "supergroup" }, text: "topic msg", is_topic_message: true, message_thread_id: 42 } },
  BOT,
)!;
assert.equal(topic.chatType, "thread");
assert.equal(topic.threadId, "42");

const mention = telegramUpdateToInbound(
  { update_id: 3, message: { message_id: 12, from: { id: 777 }, chat: { id: -100123, type: "supergroup" }, text: "@mindstone_stub_bot status", entities: [{ type: "mention", offset: 0, length: 19 }] } },
  BOT,
)!;
assert.equal(mention.mentioned, true);

const noMention = telegramUpdateToInbound(
  { update_id: 4, message: { message_id: 13, from: { id: 777 }, chat: { id: -100123, type: "group" }, text: "ambient chatter" } },
  BOT,
)!;
assert.equal(noMention.mentioned, false);
assert.equal(noMention.chatType, "group");

const replyToBot = telegramUpdateToInbound(
  { update_id: 5, message: { message_id: 14, from: { id: 777 }, chat: { id: -100123, type: "group" }, text: "re: that", reply_to_message: { from: { id: 999001 } } } },
  BOT,
)!;
assert.equal(replyToBot.mentioned, true, "replying to the bot counts as a mention");

const media = telegramUpdateToInbound(
  { update_id: 6, message: { message_id: 15, from: { id: 777 }, chat: { id: 777, type: "private" }, photo: [{}], caption: "look at this" } },
  BOT,
)!;
assert.equal(media.text, "look at this");
assert.equal(media.metadata?.media, "photo");
const bareMedia = telegramUpdateToInbound(
  { update_id: 7, message: { message_id: 16, from: { id: 777 }, chat: { id: 777, type: "private" }, voice: {} } },
  BOT,
)!;
assert.equal(bareMedia.text, "[voice]");

const fromBot = telegramUpdateToInbound(
  { update_id: 8, message: { message_id: 17, from: { id: 5, is_bot: true }, chat: { id: 777, type: "private" }, text: "bot echo" } },
  BOT,
);
assert.equal(fromBot, undefined, "bot-authored messages are skipped");

// Setup wizard: collects a token REF + allowlist; the raw token never enters config.
const { TELEGRAM_CONNECTOR } = await import("./packages/mindstone-gateway/src/index.ts");
const selects = ["env"];
const texts = ["MY_TG_TOKEN_ENV", "111, 222"];
const prompter = {
  note: async () => undefined,
  confirm: async () => true,
  select: async () => selects.shift(),
  text: async () => texts.shift(),
} as never;
const setupResult = await TELEGRAM_CONNECTOR.setup!.configure({ config: {}, prompter });
const section = (setupResult.config.channels as Record<string, Record<string, unknown>>).telegram;
assert.equal(section.enabled, true);
assert.equal(section.tokenEnv, "MY_TG_TOKEN_ENV");
assert.deepEqual(section.allowedSenders, ["111", "222"]);
assert.ok(!JSON.stringify(setupResult.config).includes("stub-token"), "no raw secret in config");
const disabled = TELEGRAM_CONNECTOR.setup!.disable!(setupResult.config);
assert.equal((disabled.channels as Record<string, Record<string, unknown>>).telegram.enabled, false);
console.log("telegram mapping + setup wizard unit assertions passed");
TS

# --- 2. End-to-end against the stub Bot API ---
node scripts/stub-telegram-server.mjs >/tmp/mindstone-agent-telegram-stub.log 2>&1 &
stub_pid=$!
for _ in $(seq 1 20); do
  curl -s "${STUB_URL}/_test/sent" >/dev/null 2>&1 && break
  sleep 0.25
done

node <<'NODE'
const { readFileSync, writeFileSync } = require("node:fs");
const configPath = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/config.json`;
const config = JSON.parse(readFileSync(configPath, "utf8"));
config.routing = { mode: "mock", defaultAgentId: "default", defaultModel: "mindstone/mock", mock: { responsePrefix: "Mock response" } };
config.gateway = { ...(config.gateway ?? {}), auth: { mode: "none" } };
config.session = { mode: "per_surface" };
config.channels = {
  telegram: {
    enabled: true,
    tokenEnv: "TELEGRAM_SMOKE_TOKEN",
    apiBaseUrl: `http://127.0.0.1:${process.env.STUB_TELEGRAM_PORT}`,
    pollIntervalMs: 100,
    queueDrainMs: 250,
    allowedSenders: ["777"],
  },
};
writeFileSync(configPath, `${JSON.stringify(config, null, 2)}\n`);
NODE

./scripts/start-gateway.sh >/tmp/mindstone-agent-telegram-gateway.log 2>&1 &
gateway_pid=$!
for _ in $(seq 1 20); do
  curl -s "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1 && break
  sleep 0.5
done

push_update() {
  curl -s -X POST "${STUB_URL}/_test/push" -H "Content-Type: application/json" -d "$1" >/dev/null
}

sent_count() {
  curl -s "${STUB_URL}/_test/sent" | node -e 'let d="";process.stdin.on("data",c=>d+=c).on("end",()=>console.log(JSON.parse(d).sent.length))'
}

wait_for_sent() {
  local expected="$1"
  for _ in $(seq 1 40); do
    if [[ "$(sent_count)" -ge "${expected}" ]]; then return 0; fi
    sleep 0.25
  done
  echo "stub never received ${expected} sendMessage call(s); got $(sent_count)" >&2
  curl -s "${STUB_URL}/_test/sent" >&2 || true
  return 1
}

# Runtime status is written async by the connector — POLL with a wide budget
# and print the actual state on timeout; never assert after a fixed sleep.
wait_for_status() {
  local file="$1" pattern="$2"
  for _ in $(seq 1 40); do
    grep -q "${pattern}" "${file}" 2>/dev/null && return 0
    sleep 0.25
  done
  echo "status never matched: ${pattern}" >&2
  echo "actual status: $(cat "${file}" 2>/dev/null || echo '<missing>')" >&2
  return 1
}

# Allowed DM -> mock reply with chat + reply correlation.
push_update '{"message":{"message_id":100,"from":{"id":777,"username":"clint"},"chat":{"id":777,"type":"private"},"text":"hello agent"}}'
wait_for_sent 1
SENT="$(curl -s "${STUB_URL}/_test/sent")"
grep -q 'Mock response' <<<"${SENT}"
grep -q '"chat_id":777' <<<"${SENT}"
grep -q '"reply_to_message_id":100' <<<"${SENT}"

# Non-allowlisted sender -> denied, fail closed: no send, denial counted.
push_update '{"message":{"message_id":101,"from":{"id":666,"username":"mallory"},"chat":{"id":666,"type":"private"},"text":"let me in"}}'
# Group message without mention -> no reply.
push_update '{"message":{"message_id":102,"from":{"id":777},"chat":{"id":-100500,"type":"supergroup"},"text":"ambient chatter"}}'
# Group message WITH a mention -> reply.
push_update '{"message":{"message_id":103,"from":{"id":777},"chat":{"id":-100500,"type":"supergroup"},"text":"@mindstone_stub_bot report","entities":[{"type":"mention","offset":0,"length":19}]}}'
wait_for_sent 2
test "$(sent_count)" -eq 2
wait_for_status "${RUNTIME_DATA}/connectors/telegram/status.json" '"deniedCount": 1'

# Delivery failure -> retried by the periodic queue drain (queued, not lost).
curl -s -X POST "${STUB_URL}/_test/fail" -H "Content-Type: application/json" -d '{"count":1}' >/dev/null
push_update '{"message":{"message_id":104,"from":{"id":777},"chat":{"id":777,"type":"private"},"text":"retry me"}}'
wait_for_sent 3
QUEUE_FILE="${RUNTIME_DATA}/connectors/telegram/queue.json"
grep -q '"attempts": 2' "${QUEUE_FILE}"
grep -q '"status": "delivered"' "${QUEUE_FILE}"

# A delivery failure whose text quotes the request path quotes the bot token. The gateway keeps a
# send failure on the queue entry only (not in the status, not in the log), so that is what is checked (#95).
curl -s -X POST "${STUB_URL}/_test/fail" -H "Content-Type: application/json" -d '{"count":1000,"quotePath":true}' >/dev/null
push_update '{"message":{"message_id":105,"from":{"id":777},"chat":{"id":777,"type":"private"},"text":"fail and quote me"}}'
wait_for_status "${QUEUE_FILE}" '"lastError": "[^"]*delivery failure at'
grep -q 'delivery failure at /bot\*\*\*/sendMessage' "${QUEUE_FILE}" || { echo "the queue entry's error should keep its shape with the token masked: $(grep lastError "${QUEUE_FILE}")" >&2; exit 1; }
if grep -q 'stub-token' "${QUEUE_FILE}"; then echo "a send failure left the bot token in the queue: $(grep -m1 'stub-token' "${QUEUE_FILE}" | cut -c1-300)" >&2; exit 1; fi
# The retry goes out through the drain timer, a second door for the same error.
retried=0
for _ in $(seq 1 60); do
  if node -e 'const q=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));process.exit(q.entries.some(e=>e.status==="pending"&&e.attempts>=2&&/delivery failure at \/bot\*\*\*\//.test(e.lastError??""))?0:1)' "${QUEUE_FILE}"; then retried=1; break; fi
  sleep 0.25
done
test "${retried}" = 1 || { echo "the retried send (drain timer) should store a masked error: $(grep lastError "${QUEUE_FILE}")" >&2; exit 1; }
if grep -q 'stub-token' "${QUEUE_FILE}"; then echo "a retried send left the bot token in the queue" >&2; exit 1; fi
curl -s -X POST "${STUB_URL}/_test/fail" -H "Content-Type: application/json" -d '{"count":0}' >/dev/null
wait_for_sent 4

# Transcript entries carry connector source metadata.
grep -rq 'connector:telegram' "${RUNTIME_DATA}/transcripts/"

kill "${gateway_pid}" >/dev/null 2>&1 || true
wait "${gateway_pid}" >/dev/null 2>&1 || true
unset gateway_pid

# --- 3. Bad token fails visibly at startup; gateway stays healthy ---
TELEGRAM_SMOKE_TOKEN="wrong-token" ./scripts/start-gateway.sh >/tmp/mindstone-agent-telegram-gateway2.log 2>&1 &
gateway_pid=$!
for _ in $(seq 1 20); do
  curl -s "http://127.0.0.1:${GATEWAY_PORT}/health" >/dev/null 2>&1 && break
  sleep 0.5
done
HEALTH_CODE="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${GATEWAY_PORT}/health")"
test "${HEALTH_CODE}" = "200"
wait_for_status "${RUNTIME_DATA}/connectors/telegram/status.json" '"state": "error"'
# Reason lands in the same atomic status write as the error state.
grep -q 'getMe failed' "${RUNTIME_DATA}/connectors/telegram/status.json"
kill "${gateway_pid}" >/dev/null 2>&1 || true
wait "${gateway_pid}" >/dev/null 2>&1 || true
unset gateway_pid

# Doctor + status surface the telegram connector without leaking the token.
DOCTOR_OUT="$(./scripts/mindstone doctor 2>&1 || true)"
grep -q "connectors.catalog" <<<"${DOCTOR_OUT}"
STATUS_JSON="$(TELEGRAM_SMOKE_TOKEN="stub-token" ./scripts/mindstone status --json)"
grep -q '"connectorId": "telegram"' <<<"${STATUS_JSON}"
grep -q '"present": true' <<<"${STATUS_JSON}"
if grep -q 'stub-token' <<<"${STATUS_JSON}"; then
  echo "status output must never contain the bot token" >&2
  exit 1
fi

# --- 4. A malformed API base URL: it is refused before any request (only Telegram's own URL, or a loopback
#        stand-in with the stub flag, is accepted), and the stored error and the log never hold the token (#95).
#        The masking of a fetch error that quotes the token is checked on the queue above.
node <<'NODE'
const { readFileSync, writeFileSync } = require("node:fs");
const configPath = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/config.json`;
const config = JSON.parse(readFileSync(configPath, "utf8"));
config.channels.telegram.apiBaseUrl = "api.telegram-smoke.invalid";
writeFileSync(configPath, `${JSON.stringify(config, null, 2)}\n`);
NODE
rm -f "${RUNTIME_DATA}/connectors/telegram/status.json"
TELEGRAM_SMOKE_TOKEN="123456:SENTINEL-TG-TOKEN-95" ./scripts/start-gateway.sh >/tmp/mindstone-agent-telegram-gateway3.log 2>&1 &
gateway_pid=$!
wait_for_status "${RUNTIME_DATA}/connectors/telegram/status.json" '"state": "error"'
grep -q '"lastError"' "${RUNTIME_DATA}/connectors/telegram/status.json" || { echo "the malformed URL should leave an error" >&2; exit 1; }
if grep -q 'SENTINEL-TG-TOKEN-95' "${RUNTIME_DATA}/connectors/telegram/status.json"; then
  echo "the connector's stored error contains the bot token: $(cat "${RUNTIME_DATA}/connectors/telegram/status.json")" >&2
  exit 1
fi
grep -q 'apiBaseUrl may only be https://api.telegram.org' "${RUNTIME_DATA}/connectors/telegram/status.json" || { echo "the malformed URL should be refused by the endpoint rule: $(cat "${RUNTIME_DATA}/connectors/telegram/status.json")" >&2; exit 1; }
kill "${gateway_pid}" >/dev/null 2>&1 || true
wait "${gateway_pid}" >/dev/null 2>&1 || true
unset gateway_pid
# The start failure is logged, so "not in the log" below is about a line that exists.
grep -q 'connector telegram: start failed (not retried: config): Telegram apiBaseUrl may only be' /tmp/mindstone-agent-telegram-gateway3.log || { echo "the start failure should be logged: $(cat /tmp/mindstone-agent-telegram-gateway3.log)" >&2; exit 1; }
if grep -q 'SENTINEL-TG-TOKEN-95' /tmp/mindstone-agent-telegram-gateway3.log; then
  echo "the gateway log contains the bot token" >&2
  exit 1
fi

# --- 5. A token the URL parser rewrites (a space becomes %20): a server that quotes the path it was
#        asked for quotes the token in that form, and the token in that form may not be kept (#95).
node <<'NODE'
const { readFileSync, writeFileSync } = require("node:fs");
const configPath = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/config.json`;
const config = JSON.parse(readFileSync(configPath, "utf8"));
config.channels.telegram.apiBaseUrl = `http://127.0.0.1:${process.env.STUB_TELEGRAM_PORT}`;
writeFileSync(configPath, `${JSON.stringify(config, null, 2)}\n`);
NODE
rm -f "${RUNTIME_DATA}/connectors/telegram/status.json"
TELEGRAM_SMOKE_TOKEN="123456:SENTINEL-SPACED-95 SECOND-PART-95" ./scripts/start-gateway.sh >/tmp/mindstone-agent-telegram-gateway4.log 2>&1 &
gateway_pid=$!
wait_for_status "${RUNTIME_DATA}/connectors/telegram/status.json" '"state": "error"'
grep -q 'getMe failed: HTTP 401 — Unauthorized: /bot\*\*\*/getMe' "${RUNTIME_DATA}/connectors/telegram/status.json" || { echo "the refusal should be stored with the rewritten token masked: $(cat "${RUNTIME_DATA}/connectors/telegram/status.json")" >&2; exit 1; }
kill "${gateway_pid}" >/dev/null 2>&1 || true
wait "${gateway_pid}" >/dev/null 2>&1 || true
unset gateway_pid
grep -q 'connector telegram: start failed (not retried: http 401): .*bot\*\*\*/getMe' /tmp/mindstone-agent-telegram-gateway4.log || { echo "the refusal should be logged with the rewritten token masked" >&2; exit 1; }
for kept in "${RUNTIME_DATA}/connectors/telegram/status.json" /tmp/mindstone-agent-telegram-gateway4.log; do
  if grep -q 'SENTINEL-SPACED-95\|SECOND-PART-95' "${kept}"; then echo "a token with a space in it was kept in ${kept}: $(grep -m1 'PART-95\|SPACED-95' "${kept}" | cut -c1-300)" >&2; exit 1; fi
done

echo "Telegram connector smoke test passed."
