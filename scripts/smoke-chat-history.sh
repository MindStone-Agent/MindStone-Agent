#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-chat-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE - 6))"
SESSION_KEY="agent:default:main"

cleanup() {
  if [[ -n "${gateway_pid:-}" ]]; then
    kill "${gateway_pid}" >/dev/null 2>&1 || true
  fi
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT

export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export SESSION_KEY

cd "${PROJECT_ROOT}"

echo "== Chat history Gateway smoke test =="

npm run build:mindstone
./scripts/init-runtime.sh

./scripts/start-gateway.sh >/tmp/mindstone-agent-chat-gateway.log 2>&1 &
gateway_pid=$!
sleep 1

node <<'NODE'
const base = `http://127.0.0.1:${process.env.MINDSTONE_AGENT_GATEWAY_PORT}`;
const sessionKey = process.env.SESSION_KEY;

async function request(path, init, expectedStatus) {
  const response = await fetch(`${base}${path}`, init);
  const body = await response.json();
  console.log(`${path} -> ${response.status}`);
  console.log(JSON.stringify(body, null, 2));
  if (response.status !== expectedStatus) process.exit(1);
  return body;
}

const health = await request("/health", undefined, 200);
if (health.service !== "mindstone-agent-gateway") process.exit(1);

const status = await request("/status", undefined, 200);
if (status.service !== "mindstone-agent-gateway" || status.ok !== true) process.exit(1);

const invalidInject = await request(
  "/chat/inject",
  {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ agentId: "default", role: "invalid", text: "should not persist" }),
  },
  400,
);
if (!invalidInject.error?.includes("valid role")) process.exit(1);

await request(
  "/chat/inject",
  {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ agentId: "default", role: "user", text: "hello webchat" }),
  },
  201,
);
await request(
  "/chat/inject",
  {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ agentId: "default", role: "assistant", text: "hello human" }),
  },
  201,
);

const invalidSend = await request(
  "/chat/send",
  {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ agentId: "default", text: "   " }),
  },
  400,
);
if (!invalidSend.error?.includes("text is required")) process.exit(1);

const send = await request(
  "/chat/send",
  {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ agentId: "default", text: "please route me later" }),
  },
  501,
);
if (send.persisted !== true || !Array.isArray(send.entries) || send.entries.length !== 2) process.exit(1);

const abort = await request(
  "/chat/abort",
  {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ agentId: "default", runId: "smoke-run" }),
  },
  202,
);
if (abort.aborted !== false || !abort.entry) process.exit(1);

const sessions = await request("/chat/sessions", undefined, 200);
if (!Array.isArray(sessions.sessions) || sessions.sessions.length !== 1 || sessions.sessions[0].sessionKey !== sessionKey || sessions.sessions[0].entries !== 5) {
  process.exit(1);
}

// The session list names no path on the host, over REST or over RPC. The runtime dir is looked for
// by its last segment: the path the gateway resolves need not be spelled like the variable.
{
  const fs = await import("node:fs");
  const path = await import("node:path");
  const runtimeName = path.basename(process.env.MINDSTONE_AGENT_RUNTIME_DIR);
  const transcriptDir = path.join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, "mindstone", "transcripts");
  const files = fs.readdirSync(transcriptDir).filter((name) => name.endsWith(".jsonl"));
  // Controls: the session's transcript is a file under the runtime dir, and the check below can see that name.
  if (!runtimeName.startsWith("mindstone-agent-chat-smoke.") || files.length !== 1 || !path.join(transcriptDir, files[0]).includes(runtimeName)) {
    console.error(`control: expected one transcript under the runtime dir ${runtimeName}: ${JSON.stringify(files)}`);
    process.exit(1);
  }
  const rpcSessions = await request("/rpc", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ id: "s1", method: "chat.sessions", params: {} }) }, 200);
  for (const [label, list] of [["GET /chat/sessions", sessions.sessions], ["chat.sessions", rpcSessions.result?.sessions]]) {
    // Control: this is the list with the session in it, with its counts.
    if (!Array.isArray(list) || list.length !== 1 || list[0].sessionKey !== sessionKey || list[0].entries !== 5 || !(list[0].bytes > 0) || !list[0].updatedAt) {
      console.error(`control: ${label} should list the session with its counts: ${JSON.stringify(list)}`);
      process.exit(1);
    }
    if ("path" in list[0] || JSON.stringify(list).includes(runtimeName) || JSON.stringify(list).includes(files[0])) {
      console.error(`${label} names the transcript's path on the host: ${JSON.stringify(list)}`);
      process.exit(1);
    }
  }
}

const history = await request("/chat/history", undefined, 200);
if (history.sessionKey !== sessionKey) process.exit(1);
if (!Array.isArray(history.entries) || history.entries.length !== 5) process.exit(1);
if (history.entries[0].text !== "hello webchat") process.exit(1);
if (history.entries[0].source?.substrate !== "gateway-rest" || history.entries[0].source?.channel !== "webchat") process.exit(1);
if (history.entries[2].source?.substrate !== "gateway-rest" || history.entries[2].source?.chatType !== "internal") process.exit(1);
if (history.entries[3].metadata?.event !== "routing_not_implemented" || history.entries[3].source?.substrate !== "gateway-rest") process.exit(1);
if (history.entries[4].metadata?.event !== "abort_requested" || history.entries[4].source?.substrate !== "gateway-rest") process.exit(1);

const limitedHistory = await request("/chat/history?limit=2", undefined, 200);
if (limitedHistory.sessionKey !== sessionKey) process.exit(1);
if (!Array.isArray(limitedHistory.entries) || limitedHistory.entries.length !== 2) process.exit(1);
if (limitedHistory.entries[0].metadata?.event !== "routing_not_implemented") process.exit(1);
if (limitedHistory.entries[1].metadata?.event !== "abort_requested") process.exit(1);
NODE

echo "Chat history Gateway smoke test passed."
