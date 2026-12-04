#!/usr/bin/env bash
set -euo pipefail

# Proves what routing.mode "pi" actually SENDS to the provider. A stub
# OpenAI-compatible server records every request body; the assertions read those
# bodies, not MindStone's own logs. Earlier smokes stopped before the wire, so
# system messages (recall, identity, handoff) were dropped for months while the
# gateway logged them as injected.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-pi-wire-smoke.XXXXXX")"
STUB_PID=""

cleanup() {
  [[ -n "${STUB_PID}" ]] && kill "${STUB_PID}" 2>/dev/null || true
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT

export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}"
export PI_CODING_AGENT_DIR="${TEMP_RUNTIME}/pi-agent"
export STUB_OPENAI_RECORD_BODIES="${TEMP_RUNTIME}/bodies.jsonl"
mkdir -p "${PI_CODING_AGENT_DIR}"

cd "${PROJECT_ROOT}"
echo "== Pi provider wire smoke test =="

if [[ "${SKIP_BUILD:-}" != "1" ]]; then npm run build:mindstone; fi

node "${PROJECT_ROOT}/scripts/stub-openai-server.mjs" >"${TEMP_RUNTIME}/stub.json" &
STUB_PID=$!
disown
for _ in $(seq 1 50); do
  [[ -s "${TEMP_RUNTIME}/stub.json" ]] && break
  sleep 0.1
done
STUB_PORT="$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).port)' "${TEMP_RUNTIME}/stub.json")"
export STUB_URL="http://127.0.0.1:${STUB_PORT}/v1"

npx tsx <<'TS'
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { upsertIsolatedProvider } from "./packages/mindstone-core/src/index.ts";
import { PiMindStoneProvider } from "./packages/mindstone-gateway/src/pi-provider.ts";

const agentDir = process.env.PI_CODING_AGENT_DIR!;
const reg = upsertIsolatedProvider(agentDir, "local-openai", {
  name: "Local OpenAI-compatible server",
  baseUrl: process.env.STUB_URL!,
  api: "openai-completions",
  apiKey: "stub-key",
  models: [{ id: "stub-model" }],
});
assert.ok(reg.wrote, `provider registration failed: ${reg.error ?? "unknown"}`);

const provider = new PiMindStoneProvider({ agentDir, defaultProvider: "local-openai", defaultModel: "stub-model" });
const model = (await provider.listModels()).find((m) => m.id === "local-openai/stub-model");
assert.ok(model, "stub model not registered");

// The shape core/routing/run.ts builds: system messages (identity, recall,
// handoff) plus a multi-turn history including an earlier assistant reply.
const result = await provider.completeChat({
  agentId: "default",
  sessionKey: "agent:default:main",
  model,
  transcriptEntries: [],
  messages: [
    { role: "system", text: "IDENTITY-CANARY you are the test agent" },
    { role: "system", text: "RECALL-CANARY <relevant-memories>the sky is green</relevant-memories>" },
    { role: "system", text: "HANDOFF-CANARY Current MindStone handoff replay" },
    { role: "user", text: "first question" },
    { role: "assistant", text: "ASSISTANT-CANARY first answer" },
    { role: "user", text: "second question" },
  ],
});

const raw = result.raw as { stopReason?: string; errorMessage?: string };
assert.equal(result.text, "STUB-OK local route verified",
  `reply did not come back (stopReason=${raw?.stopReason}, error=${raw?.errorMessage}); an error stopReason used to surface as an empty reply`);

const bodies = readFileSync(process.env.STUB_OPENAI_RECORD_BODIES!, "utf8").trim().split("\n").map((l) => JSON.parse(l));
assert.equal(bodies.length, 1, `expected exactly one provider request, got ${bodies.length}`);
const sent = bodies[0].messages as Array<{ role: string; content: unknown }>;
const text = (m: { content: unknown }) => (typeof m.content === "string" ? m.content : JSON.stringify(m.content));
const system = sent.filter((m) => m.role === "system" || m.role === "developer").map(text).join("\n");
assert.match(system, /IDENTITY-CANARY/, "identity system message did not reach the provider");
assert.match(system, /RECALL-CANARY/, "recall system message did not reach the provider");
assert.match(system, /HANDOFF-CANARY/, "handoff system message did not reach the provider");
assert.ok(system.indexOf("IDENTITY-CANARY") < system.indexOf("RECALL-CANARY") && system.indexOf("RECALL-CANARY") < system.indexOf("HANDOFF-CANARY"), "system messages did not go out in the order given");
assert.ok(sent.some((m) => m.role === "user" && /first question/.test(text(m))), "the earlier user turn did not reach the provider");
assert.ok(sent.some((m) => m.role === "assistant" && /ASSISTANT-CANARY/.test(text(m))), "assistant history did not reach the provider");
assert.equal(text(sent[sent.length - 1]).includes("second question"), true, "latest user turn is not last");
console.log(`ok: ${sent.length} messages on the wire; system, recall, handoff, assistant history and both user turns present`);

// A provider that refuses the request: raised as an error, not returned as an empty reply, and the
// provider's own key is not in the message even when the provider quotes it back.
const { createServer } = await import("node:http");
const refusing = createServer((req, res) => {
  res.writeHead(401, { "content-type": "application/json" });
  res.end(JSON.stringify({ error: { message: `REFUSED-CANARY Incorrect API key provided: ${String(req.headers.authorization ?? "").replace(/^Bearer /, "")}` } }));
});
await new Promise<void>((resolve) => refusing.listen(0, "127.0.0.1", resolve));
const refusingPort = (refusing.address() as { port: number }).port;
const reg2 = upsertIsolatedProvider(agentDir, "refusing", { name: "Refusing server", baseUrl: `http://127.0.0.1:${refusingPort}/v1`, api: "openai-completions", apiKey: "stub-key-SECRET-0123456789", models: [{ id: "stub-model" }] });
assert.ok(reg2.wrote, `second provider registration failed: ${reg2.error ?? "unknown"}`);
const provider2 = new PiMindStoneProvider({ agentDir, defaultProvider: "refusing", defaultModel: "stub-model" });
const model2 = (await provider2.listModels()).find((m) => m.id === "refusing/stub-model");
assert.ok(model2, "refusing model not registered");
let raised: Error | undefined;
try {
  const empty = await provider2.completeChat({ agentId: "default", sessionKey: "agent:default:main", model: model2, transcriptEntries: [], messages: [{ role: "user", text: "anyone there?" }] });
  assert.fail(`a refused request came back as a reply: ${JSON.stringify(empty.text)}`);
} catch (error) {
  raised = error as Error;
} finally {
  refusing.close();
}
assert.match(raised!.message, /^Pi provider request failed: /, `not the provider failure: ${raised!.message}`);
assert.match(raised!.message, /REFUSED-CANARY/, "control: the provider's own words are not in the error");
assert.ok(!raised!.message.includes("stub-key-SECRET-0123456789"), "the provider's key is in the raised error");
assert.match(raised!.message, /\[redacted\]/, "control: the provider did not quote the key back, so the check above proves nothing");
console.log("ok: a refused request is raised as an error, without the provider's key");
TS

echo "== Pi provider wire smoke test passed =="
