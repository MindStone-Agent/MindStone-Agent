#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-router-mock-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE - 2))"
CHAT_SESSION_KEY="agent:default:webchat:direct:router-mock-smoke"
RPC_SESSION_KEY="agent:default:rpc:direct:router-mock-smoke"
OPENAI_SESSION_KEY="agent:default:openai:direct:router-mock-smoke"
OPENRESPONSES_SESSION_KEY="agent:default:openresponses:direct:router-mock-smoke"

cleanup() {
  if [[ -n "${gateway_pid:-}" ]]; then
    kill "${gateway_pid}" >/dev/null 2>&1 || true
  fi
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT

export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export CHAT_SESSION_KEY RPC_SESSION_KEY OPENAI_SESSION_KEY OPENRESPONSES_SESSION_KEY

cd "${PROJECT_ROOT}"

echo "== Gateway mock router smoke test =="

npm run build:mindstone
./scripts/init-runtime.sh

node <<'NODE'
const { mkdirSync, readFileSync, writeFileSync } = require("node:fs");
const runtime = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/mindstone`;
const path = `${runtime}/config.json`;
const config = JSON.parse(readFileSync(path, "utf8"));
config.routing = {
  mode: "mock",
  defaultModel: "mindstone/mock",
  mock: { responsePrefix: "router-smoke" },
};
config.gateway.http.chatCompletions.enabled = true;
config.gateway.http.responses.enabled = true;
mkdirSync(`${runtime}/agents/default`, { recursive: true });
writeFileSync(`${runtime}/agents/default/IDENTITY.md`, '# Router Mock Identity\n\nIdentity sentinel: ROUTER-MOCK-IDENTITY.');
writeFileSync(`${runtime}/agents/default/USER.md`, '# Router Mock User\n\nUser sentinel: ROUTER-MOCK-USER.');
writeFileSync(path, JSON.stringify(config, null, 2));
console.log(path);
NODE

./scripts/start-gateway.sh >/tmp/mindstone-agent-router-mock-gateway.log 2>&1 &
gateway_pid=$!
sleep 1

node <<'NODE'
const base = `http://127.0.0.1:${process.env.MINDSTONE_AGENT_GATEWAY_PORT}`;
const fs = await import("node:fs");
const nodePath = await import("node:path");
// No reply names where the identity files are on the host, whoever asks. The runtime dir is looked
// for by its last segment: the path the gateway resolves need not be spelled like the variable.
const runtimeName = nodePath.basename(process.env.MINDSTONE_AGENT_RUNTIME_DIR);
const identityFile = nodePath.join(process.env.MINDSTONE_AGENT_RUNTIME_DIR, "mindstone", "agents", "default", "IDENTITY.md");
// Controls: the identity file the replies report on is a file under the runtime dir.
if (!runtimeName.startsWith("mindstone-agent-router-mock-smoke.") || !fs.readFileSync(identityFile, "utf8").includes("ROUTER-MOCK-IDENTITY")) {
  console.error(`control: no identity file under the runtime dir ${runtimeName}`);
  process.exit(1);
}
function noHostPaths(label, reply, context) {
  // Control: the reply still reports the identity context, with its size.
  if (!context?.injected || context.name !== "Router Mock Identity" || !(context.tokenEstimate > 0)) {
    console.error(`control: ${label} should carry the identity context: ${JSON.stringify(context)}`);
    process.exit(1);
  }
  const text = JSON.stringify(reply);
  if ("identityPath" in context || "userPath" in context || text.includes(runtimeName) || text.includes("IDENTITY.md") || text.includes("USER.md")) {
    console.error(`${label} names a path on the host: ${JSON.stringify(context)}`);
    process.exit(1);
  }
}

async function post(path, body, expectedStatus = 200) {
  const response = await fetch(`${base}${path}`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(body),
  });
  const payload = await response.json();
  console.log(`${path} -> ${response.status}`);
  console.log(JSON.stringify(payload, null, 2));
  if (response.status !== expectedStatus) process.exit(1);
  return payload;
}

const chat = await post("/chat/send", {
  sessionKey: process.env.CHAT_SESSION_KEY,
  agentId: "default",
  text: "hello chat router",
});
if (!chat.ok || !chat.entry?.text?.includes("hello chat router")) process.exit(1);
if (!chat.runId || chat.provider !== "mock") process.exit(1);
if (chat.runner?.id !== "provider-route" || chat.runner?.runId !== chat.runId) process.exit(1);
if (!chat.identityContext?.injected || chat.identityContext.name !== "Router Mock Identity") process.exit(1);
noHostPaths("POST /chat/send", chat, chat.identityContext);

const rpc = await post("/rpc", {
  id: "1",
  method: "chat.send",
  params: { sessionKey: process.env.RPC_SESSION_KEY, message: "hello rpc router" },
});
if (!rpc.ok || !rpc.result?.entry?.text?.includes("hello rpc router")) process.exit(1);
if (rpc.result.provider !== "mock") process.exit(1);
if (rpc.result.runner?.id !== "provider-route" || rpc.result.runner?.runId !== rpc.result.runId) process.exit(1);
if (!rpc.result.identityContext?.injected || rpc.result.identityContext.name !== "Router Mock Identity") process.exit(1);
noHostPaths("chat.send", rpc, rpc.result.identityContext);

const openai = await post("/v1/chat/completions", {
  model: "mindstone/mock",
  messages: [{ role: "user", content: "hello openai router" }],
  metadata: { sessionKey: process.env.OPENAI_SESSION_KEY, agentId: "default" },
});
if (openai.object !== "chat.completion") process.exit(1);
if (!openai.choices?.[0]?.message?.content?.includes("hello openai router")) process.exit(1);
if (!openai.mindstone?.identityContext?.injected || openai.mindstone.identityContext.name !== "Router Mock Identity") process.exit(1);
if (openai.mindstone.entries?.[1]?.metadata?.runner?.id !== "provider-route") process.exit(1);
noHostPaths("POST /v1/chat/completions", openai, openai.mindstone.identityContext);
// The same for a Console admin's turn (the role header says admin).
const adminTurn = await fetch(`${base}/v1/chat/completions`, {
  method: "POST",
  headers: { "content-type": "application/json", "x-mindstone-user-role": "admin", "x-mindstone-user-id": "router-mock-admin", "x-mindstone-conversation-id": "router-mock-admin-conv" },
  body: JSON.stringify({ model: "mindstone/mock", messages: [{ role: "user", content: "hello admin router" }] }),
});
const adminReply = await adminTurn.json();
if (adminTurn.status !== 200 || !adminReply.choices?.[0]?.message?.content?.includes("hello admin router")) process.exit(1);
noHostPaths("POST /v1/chat/completions as admin", adminReply, adminReply.mindstone?.identityContext);

const responses = await post("/v1/responses", {
  model: "mindstone/mock",
  input: [{ role: "user", content: [{ type: "input_text", text: "hello responses router" }] }],
  metadata: { sessionKey: process.env.OPENRESPONSES_SESSION_KEY, agentId: "default" },
});
if (responses.object !== "response" || responses.status !== "completed") process.exit(1);
if (!responses.output_text?.includes("hello responses router")) process.exit(1);
if (!responses.output?.[0]?.content?.[0]?.text?.includes("hello responses router")) process.exit(1);
if (!responses.mindstone?.identityContext?.injected || responses.mindstone.identityContext.name !== "Router Mock Identity") process.exit(1);
if (responses.mindstone.entries?.[1]?.metadata?.runner?.id !== "provider-route") process.exit(1);
noHostPaths("POST /v1/responses", responses, responses.mindstone.identityContext);
// An agent run sent without an app, tenant or user.
const run = await post("/agents/default/runs", { input: "hello run router" });
if (!run.ok || !run.entry?.text?.includes("hello run router")) process.exit(1);
noHostPaths("POST /agents/default/runs", run, run.identityContext);

const history = await fetch(`${base}/chat/history?sessionKey=${encodeURIComponent(process.env.CHAT_SESSION_KEY)}`);
const body = await history.json();
if (!body.entries.some((entry) => entry.role === "assistant" && entry.metadata?.event === "assistant_response" && entry.metadata?.runner?.id === "provider-route")) process.exit(1);
NODE

echo "Gateway mock router smoke test passed."
