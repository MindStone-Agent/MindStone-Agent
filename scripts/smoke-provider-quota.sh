#!/usr/bin/env bash
set -euo pipefail

# Provider-quota smoke (#582): a provider that refuses a turn because the account behind it is out of quota is
# answered as its own thing, on every surface, and never retried.
#   - recognition: the captured Ollama Cloud bodies (weekly, session) and the OpenAI `insufficient_quota` code are
#     quota refusals; another 429, the same body on another status, and prose are not (the control)
#   - every chat entry point answers 429 with code provider_quota and the text written for the asker: chat
#     completions, Responses, RPC chat.send, REST /chat/send, REST agent runs; an Admin's text names the provider,
#     the model and the limit, a User's text names none of them and says "the Admin", and a scoped run's answer
#     carries none of them either (no providerQuota field)
#   - the Console's chat (chat completions with the user's role forwarded) shows the refusal as the assistant's
#     reply (200), streamed or not, and the turn stored an event, never a reply
#   - a streamed turn that already wrote text ends with an SSE error event carrying the same code and text
#   - Pi's retry is stopped for a refusal: one model request per refused turn, where an ordinary failed call is
#     retried (the control asks the provider more than once)
#   - a Telegram message is answered in the conversation, the owner's direct message with the Admin's line, another
#     sender's with the User's line
#   - one log line per refused turn, exactly the template, and the provider's own answer (its account, its key, its
#     URL) is in no answer, no transcript and no file the turn or the connector wrote
# MINDSTONE_SMOKE_SHOW_ONLY=1 prints what each surface answers and checks nothing.
# MINDSTONE_SMOKE_NO_BUILD=1 skips the build (the mutation harness runs a build it mutated).
# Binds the gateway on base+140, the stub provider on base+141 and the Telegram stub on base+142.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-provider-quota.XXXXXX")"
# The stubs' own files: the smoke's stub provider is written here, so nothing that holds the provider's answer as
# its own source sits where the checks look for it.
SCRATCH="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-provider-quota-stubs.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 140))"
STUB_PORT="$((SMOKE_PORT_BASE + 141))"
TELEGRAM_PORT="$((SMOKE_PORT_BASE + 142))"
SHOW_ONLY="${MINDSTONE_SMOKE_SHOW_ONLY:-0}"
STUB_PIDS=()

cleanup() {
  if [[ -n "${gateway_pid:-}" ]]; then
    kill "${gateway_pid}" >/dev/null 2>&1 || true
    wait "${gateway_pid}" >/dev/null 2>&1 || true
  fi
  local pid
  for pid in ${STUB_PIDS[@]+"${STUB_PIDS[@]}"}; do
    kill "${pid}" >/dev/null 2>&1 || true
    wait "${pid}" >/dev/null 2>&1 || true
  done
  rm -rf "${TEMP_RUNTIME}" "${SCRATCH}"
}
trap cleanup EXIT

export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
# The local stubs may stand in for the services only with these flags in the gateway's own environment.
export MINDSTONE_CONNECTOR_ALLOW_STUB=1
export STUB_TELEGRAM_PORT="${TELEGRAM_PORT}"
export TELEGRAM_SMOKE_TOKEN="stub-token"
export MINDSTONE_SMOKE_SHOW_ONLY="${SHOW_ONLY}"
URL="http://127.0.0.1:${GATEWAY_PORT}"
STUB_URL="http://127.0.0.1:${STUB_PORT}"
TELEGRAM_URL="http://127.0.0.1:${TELEGRAM_PORT}"
RUNTIME_DATA="${TEMP_RUNTIME}/mindstone"
WORK="${TEMP_RUNTIME}/work"

cd "${PROJECT_ROOT}"
echo "== Provider-quota smoke test =="
if [[ "${MINDSTONE_SMOKE_NO_BUILD:-0}" != 1 ]]; then npm run build:mindstone >/dev/null; fi
./scripts/init-runtime.sh >/dev/null
mkdir -p "${WORK}" "${TEMP_RUNTIME}/stub-pi-agent"
echo "the note says hello" >"${WORK}/note.txt"

# The stub provider. It refuses with the captured Ollama Cloud answer, or (by the marker in the user's message) with
# the OpenAI insufficient_quota body, or with a 429 of no captured shape (the control). With the TWOPHASE marker it
# answers the turn's first call and refuses the one after the tool result, so text was shown before the refusal.
cat >"${SCRATCH}/stub-provider.mjs" <<'STUB'
import { appendFileSync } from "node:fs";
import { createServer } from "node:http";

const PORT = Number(process.env.STUB_PORT);
const LOG = process.env.STUB_LOG;
const WORK = process.env.WORK;
// The account, its key and its URL the provider's refusal names: none of them may reach an answer or a file. The
// shape is Ollama Cloud's captured answer (2026-12-13): an OpenAI-style error with type api_error and a null code,
// the account in the message, a settings URL and a per-request ref. Markers stand in for the account and the key.
const QUOTA_BODY = JSON.stringify({
  error: { message: `you (SMOKE-ACCOUNT-MARKER) have reached your weekly usage limit, add usage credits: https://example.invalid/keys?key=SK-SMOKEKEYMARKER (ref: 00000000-0000-4000-8000-000000000000)`, type: "api_error", param: null, code: null },
});
const OPENAI_BODY = JSON.stringify({ error: { message: "You exceeded your current quota, please check your plan and billing details. SMOKE-ACCOUNT-MARKER", type: "insufficient_quota", param: null, code: "insufficient_quota" } });
const PLAIN_BODY = JSON.stringify({ error: { message: "too many requests, slow down" } });
// A rate limit that quotes the quota phrase outside its message: not a quota refusal (the phrase counts only in a
// message field), so it stays the failed call it was.
const QUOTED_BODY = JSON.stringify({ error: { message: "too many requests, slow down", type: "rate_limit", hint: "this is not the quota: you have not reached your weekly usage limit" } });
// A rate limit with a code, whose message quotes the phrase (the #609 reviewer's probe G): a coded answer is another
// provider's shape, so this too stays the failed call it was.
const CODED_BODY = JSON.stringify({ error: { message: "rate limited; your request said: reached your weekly usage limit", code: "rate_limit_exceeded" } });
const FIRST = "Let me read the note first.";

const chunk = (delta, finish) =>
  `data: ${JSON.stringify({ id: "c1", object: "chat.completion.chunk", created: 1, model: "m1", choices: [{ index: 0, delta, finish_reason: finish }] })}\n\n`;
const refuse = (res, body, headers = {}) => {
  res.writeHead(429, { "content-type": "application/json", ...headers });
  res.end(body);
};

createServer((req, res) => {
  let raw = "";
  req.on("data", (part) => {
    raw += part;
  });
  req.on("end", () => {
    let body = {};
    try {
      body = JSON.parse(raw);
    } catch {
      body = {};
    }
    const messages = Array.isArray(body.messages) ? body.messages : [];
    // The marker the client wrote in its message, wherever the shape put it (a string, or parts of text).
    const text = JSON.stringify(messages);
    const afterTool = messages.some((message) => message.role === "tool");
    // The last thing the user wrote, for a marker that must not stay in force for the turns after it.
    const lastUser = JSON.stringify([...messages].reverse().find((message) => message.role === "user")?.content ?? "");
    appendFileSync(LOG, `${JSON.stringify({ afterTool, stream: body.stream === true })}\n`);
    if (/OVERLOAD/.test(text)) {
      // The control: a 429 with Retry-After, of no captured shape. It must stay the failed call it was.
      refuse(res, PLAIN_BODY, { "retry-after": "1" });
      return;
    }
    if (/PLAINLIMIT/.test(text)) {
      // The second control: the same 429 of no captured shape, without Retry-After.
      refuse(res, PLAIN_BODY);
      return;
    }
    if (/RATECODE/.test(text)) {
      refuse(res, CODED_BODY);
      return;
    }
    if (/RATEQUOTE/.test(text)) {
      refuse(res, QUOTED_BODY);
      return;
    }
    if (/OPENAIQUOTA/.test(text)) {
      refuse(res, OPENAI_BODY);
      return;
    }
    if (/ANSWERME/.test(lastUser)) {
      // An ordinary answer, so the turn after it in the same session is not the session's first.
      res.writeHead(200, { "content-type": "text/event-stream" });
      res.write(chunk({ role: "assistant", content: "" }, null));
      res.write(chunk({ content: "Answered once." }, null));
      res.write(chunk({}, "stop"));
      res.end("data: [DONE]\n\n");
      return;
    }
    if (/TOOLFIRST/.test(text) && !afterTool) {
      // A first call that writes no text, only a tool call: the refused second call leaves a turn with no text, so it
      // is answered provider_quota, though a tool note has already started a streamed answer.
      res.writeHead(200, { "content-type": "text/event-stream" });
      res.write(chunk({ role: "assistant", content: "" }, null));
      res.write(chunk({ tool_calls: [{ index: 0, id: "call_1", type: "function", function: { name: "read", arguments: JSON.stringify({ path: `${WORK}/note.txt` }) } }] }, null));
      res.write(chunk({}, "tool_calls"));
      res.end("data: [DONE]\n\n");
      return;
    }
    if (/TWOPHASE/.test(text) && !afterTool) {
      res.writeHead(200, { "content-type": "text/event-stream" });
      res.write(chunk({ role: "assistant", content: "" }, null));
      res.write(chunk({ content: `${FIRST}\n` }, null));
      res.write(chunk({ tool_calls: [{ index: 0, id: "call_1", type: "function", function: { name: "read", arguments: JSON.stringify({ path: `${WORK}/note.txt` }) } }] }, null));
      res.write(chunk({}, "tool_calls"));
      res.end("data: [DONE]\n\n");
      return;
    }
    // The refusal: the captured Ollama Cloud body for the weekly limit.
    refuse(res, QUOTA_BODY);
  });
}).listen(PORT, "127.0.0.1");
STUB

STUB_PORT="${STUB_PORT}" STUB_LOG="${TEMP_RUNTIME}/stub-provider.log" WORK="${WORK}" node "${SCRATCH}/stub-provider.mjs" >"${SCRATCH}/stub-provider-stderr.log" 2>&1 &
STUB_PIDS+=("$!")
node "${PROJECT_ROOT}/scripts/stub-telegram-server.mjs" >"${SCRATCH}/stub-telegram.log" 2>&1 &
telegram_pid=$!
STUB_PIDS+=("${telegram_pid}")
for pair in "${STUB_PORT}:_test/sent" "${TELEGRAM_PORT}:_test/sent"; do
  up=""
  for _ in $(seq 1 60); do
    if curl -s "http://127.0.0.1:${pair%%:*}/${pair#*:}" >/dev/null 2>&1; then up=1; break; fi
    sleep 0.25
  done
  [[ -n "${up}" ]] || { echo "SMOKE FAILED: a stub never came up on ${pair%%:*}" >&2; exit 1; }
done

WORK="${WORK}" STUB_PORT="${STUB_PORT}" TELEGRAM_PORT="${TELEGRAM_PORT}" node --input-type=module -e '
import { readFileSync, writeFileSync } from "node:fs";
import { upsertIsolatedProvider } from "./packages/mindstone-core/dist/index.js";
const runtime = process.env.MINDSTONE_AGENT_RUNTIME_DIR;
const agentDir = `${runtime}/stub-pi-agent`;
const result = upsertIsolatedProvider(agentDir, "stub", { baseUrl: `http://127.0.0.1:${process.env.STUB_PORT}/v1`, api: "openai-completions", apiKey: "stub-key", models: [{ id: "m1" }] }, { replace: true });
if (!result.wrote) { console.error(`could not register the stub provider: ${result.error}`); process.exit(1); }
// Retries on, with short delays: the control needs a second attempt inside the smoke, and a refused turn must
// make none at all.
writeFileSync(`${agentDir}/settings.json`, `${JSON.stringify({ retry: { maxRetries: 3, baseDelayMs: 50 } }, null, 2)}\n`);
const configPath = `${runtime}/mindstone/config.json`;
const config = JSON.parse(readFileSync(configPath, "utf8"));
config.gateway = { ...(config.gateway ?? {}), auth: { mode: "none" }, http: { ...(config.gateway?.http ?? {}), chatCompletions: { enabled: true }, responses: { enabled: true } } };
config.session = { mode: "per_surface" };
config.routing = {
  mode: "pi-session",
  defaultAgentId: "default",
  defaultModel: "stub/m1",
  pi: { agentDir, gatewayBuiltinTools: ["read"], noExtensions: true, noSkills: true, noContextFiles: true },
};
config.workspace = { root: process.env.WORK };
config.channels = {
  telegram: {
    enabled: true,
    tokenEnv: "TELEGRAM_SMOKE_TOKEN",
    apiBaseUrl: `http://127.0.0.1:${process.env.TELEGRAM_PORT}`,
    pollIntervalMs: 100,
    queueDrainMs: 250,
    allowedSenders: ["777", "888"],
    ownerSenders: ["777"],
    // An owner channel: a turn of the owner there is an owner turn, but not a direct message from the owner.
    ownerChannels: ["-4343"],
  },
};
writeFileSync(configPath, `${JSON.stringify(config, null, 2)}\n`);
'

./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
up=""
for _ in $(seq 1 60); do
  if curl -s "${URL}/health" >/dev/null 2>&1; then up=1; break; fi
  sleep 0.5
done
[[ -n "${up}" ]] || { echo "SMOKE FAILED: the gateway never came up on ${GATEWAY_PORT}" >&2; cat "${TEMP_RUNTIME}/gateway.log" >&2; exit 1; }
ready=""
for _ in $(seq 1 120); do
  if grep -q '"state": "running"' "${RUNTIME_DATA}/connectors/telegram/status.json" 2>/dev/null; then ready=1; break; fi
  sleep 0.25
done
[[ -n "${ready}" ]] || { echo "SMOKE FAILED: the telegram connector never reached running: $(cat "${RUNTIME_DATA}/connectors/telegram/status.json" 2>/dev/null || echo '<missing>')" >&2; exit 1; }

failed=0
# run_checks <phase>: runs the checks, echoes them, and fails on a failed check or a missing last line.
run_checks() {
  local phase="$1" out rc=0
  out="$(env PHASE="${phase}" URL="${URL}" STUB_URL="${TELEGRAM_URL}" DATA_DIR="${RUNTIME_DATA}" node scripts/smoke-provider-quota-checks.mjs 2>&1)" || rc=$?
  printf '%s\n' "${out}"
  if [[ "${SHOW_ONLY}" == 1 ]]; then return 0; fi
  if ! grep -q "^CHECKS_DONE phase=${phase} count=[0-9][0-9]*$" <<<"${out}"; then
    echo "SMOKE FAILED: the ${phase} checks did not finish" >&2
    failed=1
  elif [[ "${rc}" != 0 ]]; then
    echo "SMOKE FAILED: the ${phase} checks failed" >&2
    failed=1
  fi
}

run_checks unit
run_checks surfaces
run_checks connector

# The same connector on the approval send policy: the refusal is a draft waiting in Approvals, never a send. The
# gateway reads the send policy when the connector starts, so it is restarted on the changed config. The Telegram stub
# is restarted too: the connector keeps its update offset in memory only, so a restarted gateway would be handed every
# earlier message again by a stub that still held them.
kill "${gateway_pid}" >/dev/null 2>&1 || true
wait "${gateway_pid}" >/dev/null 2>&1 || true
kill "${telegram_pid}" >/dev/null 2>&1 || true
wait "${telegram_pid}" >/dev/null 2>&1 || true
node "${PROJECT_ROOT}/scripts/stub-telegram-server.mjs" >>"${SCRATCH}/stub-telegram.log" 2>&1 &
telegram_pid=$!
STUB_PIDS+=("${telegram_pid}")
up=""
for _ in $(seq 1 60); do
  if curl -s "${TELEGRAM_URL}/_test/sent" >/dev/null 2>&1; then up=1; break; fi
  sleep 0.25
done
[[ -n "${up}" ]] || { echo "SMOKE FAILED: the telegram stub never came back up" >&2; exit 1; }
node --input-type=module -e '
import { readFileSync, writeFileSync } from "node:fs";
const configPath = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone/config.json`;
const config = JSON.parse(readFileSync(configPath, "utf8"));
config.channels.telegram.sendPolicy = "approval_required";
writeFileSync(configPath, `${JSON.stringify(config, null, 2)}\n`);
'
rm -f "${RUNTIME_DATA}/connectors/telegram/status.json"
./scripts/start-gateway.sh >>"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
up=""
for _ in $(seq 1 60); do
  if curl -s "${URL}/health" >/dev/null 2>&1; then up=1; break; fi
  sleep 0.5
done
[[ -n "${up}" ]] || { echo "SMOKE FAILED: the gateway never came back up on ${GATEWAY_PORT}" >&2; exit 1; }
ready=""
for _ in $(seq 1 120); do
  if grep -q '"state": "running"' "${RUNTIME_DATA}/connectors/telegram/status.json" 2>/dev/null; then ready=1; break; fi
  sleep 0.25
done
[[ -n "${ready}" ]] || { echo "SMOKE FAILED: the telegram connector never reached running after the restart" >&2; exit 1; }
run_checks connector-approval

if [[ "${SHOW_ONLY}" == 1 ]]; then
  echo "Provider-quota smoke: observed only."
  exit 0
fi
if [[ "${failed}" != 0 ]]; then
  echo "PROVIDER-QUOTA SMOKE FAILED" >&2
  echo "--- gateway log tail ---" >&2
  tail -n 40 "${TEMP_RUNTIME}/gateway.log" >&2 || true
  exit 1
fi
echo "Provider-quota smoke test passed. PROVIDER_QUOTA_SMOKE_DONE"
