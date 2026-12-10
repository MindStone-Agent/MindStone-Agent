#!/usr/bin/env bash
# Skipping memory in setup: the Console's "Skip memory for now" on an install
# with a chat model and no embedding endpoint.
#   - PATCH memory { skipped: true, vectorStore } needs no advanced-settings
#     permission (only a boolean is free), and the memory step counts as done:
#     onboarded, with "memory skipped: recall finds memories by their words"
#   - chats work, and a later chat recalls an earlier one by its words
#   - nothing is sent to an embedder and nothing retries: no embedding request
#     reaches the stub, the gateway log has no embedding errors, and it stays
#     quiet while idle
#   - saving an embedding provider removes the skip; an embedding provider
#     from the environment makes it stop counting
# Binds gateway port base+67 and a counting embedding stub on base+68;
# serialize per smoke protocol. Synthetic secrets only.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-memory-skip-smoke.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 67))"
STUB_PORT="$((SMOKE_PORT_BASE + 68))"
cleanup() {
  if [[ -n "${gateway_pid:-}" ]]; then kill "${gateway_pid}" >/dev/null 2>&1 || true; wait "${gateway_pid}" >/dev/null 2>&1 || true; fi
  if [[ -n "${stub_pid:-}" ]]; then kill "${stub_pid}" >/dev/null 2>&1 || true; wait "${stub_pid}" >/dev/null 2>&1 || true; fi
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
export MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}"
export PI_CODING_AGENT_DIR="${TEMP_RUNTIME}/pi-agent"
export SKIP_TOKEN="memory-skip-smoke-service-token"
export SKIP_ADMIN_TOKEN="memory-skip-smoke-admin-token"
# No embedding provider anywhere: none in the config, none in the environment.
unset MINDSTONE_EMBEDDING_PROVIDER EMBEDDING_PROVIDER EMBEDDER_MODEL || true
# Every embedder address points at the counting stub, so any request one would
# make (a default, a fallback, a retry) is counted.
export EMBEDDER_BASE_URL="http://127.0.0.1:${STUB_PORT}/v1"
export OLLAMA_EMBEDDER_BASE_URL="${EMBEDDER_BASE_URL}" OLLAMA_BASE_URL="http://127.0.0.1:${STUB_PORT}" OPENAI_BASE_URL="${EMBEDDER_BASE_URL}"
export CAPTURE="${TEMP_RUNTIME}/capture.jsonl" MINDSTONE_AGENT_MOCK_CAPTURE=1
cd "${PROJECT_ROOT}"
echo "== Memory skip smoke test =="
npm run build:mindstone
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
DATA="${TEMP_RUNTIME}/mindstone"
BASE="http://127.0.0.1:${GATEWAY_PORT}"
BODY="${TEMP_RUNTIME}/body.json"

# --- 0. Units.
# - A skip counts only while no embedding provider is configured: one from the
#   environment ends it.
# - A memory patch that leaves an embedding provider set drops `skipped`;
#   anything else is left as it is.
npx tsx -e '
import { onboardingSteps, withoutMemorySkip } from "./packages/mindstone-gateway/src/admin-api.ts";
const fail = (message) => { console.error(message); process.exit(1); };
const skipped = onboardingSteps({ memory: { skipped: true } } as never).steps.memory;
if (!skipped.done || skipped.skipped !== true || skipped.detail !== "memory skipped: recall finds memories by their words") fail("a skipped memory step should be done and say so: " + JSON.stringify(skipped));
process.env.MINDSTONE_EMBEDDING_PROVIDER = "ollama:nomic-embed-text";
const envEmbedder = onboardingSteps({ memory: { skipped: true, vectorStore: "sqlite-vec" } } as never).steps.memory;
if (envEmbedder.skipped || !/^vector store sqlite-vec, embeddings from the environment/.test(envEmbedder.detail)) fail("an embedding provider from the environment should end the skip: " + JSON.stringify(envEmbedder));
delete process.env.MINDSTONE_EMBEDDING_PROVIDER;
const cleared = withoutMemorySkip("memory", { skipped: true, embeddingProvider: "ollama:nomic-embed-text", autoRecall: true });
if (JSON.stringify(cleared) !== JSON.stringify({ embeddingProvider: "ollama:nomic-embed-text", autoRecall: true })) fail("saving an embedding provider should drop skipped: " + JSON.stringify(cleared));
const kept = withoutMemorySkip("memory", { skipped: true, vectorStore: "sqlite-vec" });
if (JSON.stringify(kept) !== JSON.stringify({ skipped: true, vectorStore: "sqlite-vec" })) fail("control: a skip without an embedding provider should be kept: " + JSON.stringify(kept));
const other = withoutMemorySkip("routing", { skipped: true, embeddingProvider: "x" });
if (JSON.stringify(other) !== JSON.stringify({ skipped: true, embeddingProvider: "x" })) fail("control: another section is left as it is");
' || exit 1

# The counting stub: every request is one line in its log, and it fails them
# all (an embedder would have to retry, and that would show). Appended, so
# emptying the log after the readiness probe leaves no gap in it.
STUB_PORT="${STUB_PORT}" node <<'NODE' >>"${TEMP_RUNTIME}/stub.log" 2>&1 &
const { createServer } = require("node:http");
createServer((req, res) => {
  req.resume();
  req.on("end", () => {
    console.log(`request ${req.method} ${req.url}`);
    res.writeHead(500, { "content-type": "application/json" });
    res.end(JSON.stringify({ error: { message: "the smoke's embedder stub answers nothing" } }));
  });
}).listen(Number(process.env.STUB_PORT), "127.0.0.1");
NODE
stub_pid=$!
for _ in $(seq 1 20); do curl -s -o /dev/null "http://127.0.0.1:${STUB_PORT}/ready" && break; sleep 0.25; done
: > "${TEMP_RUNTIME}/stub.log"

python3 - <<'PY'
import json, os, pathlib
p = pathlib.Path(os.environ["MINDSTONE_AGENT_RUNTIME_DIR"]) / "mindstone" / "config.json"
c = json.loads(p.read_text())
c.setdefault("gateway", {})["auth"] = {"mode": "token", "tokenEnv": "SKIP_TOKEN"}
c["gateway"]["admin"] = {"tokenEnv": "SKIP_ADMIN_TOKEN"}
c["gateway"]["http"] = {"chatCompletions": {"enabled": True}}
# Every setup step done but memory: a chat model, a persona, the identity scaffold.
c["routing"] = {"mode": "mock", "defaultAgentId": "default", "defaultModel": "mindstone/mock", "mock": {"responsePrefix": "skip", "captureFile": os.environ["CAPTURE"]}}
c.setdefault("onboarding", {})["identity"] = {"mode": "defer"}
c.pop("memory", None)
p.write_text(json.dumps(c, indent=2) + "\n")
PY

./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 30); do curl -sf "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done

ADMIN=(-H "Authorization: Bearer ${SKIP_TOKEN}" -H "x-mindstone-admin-token: ${SKIP_ADMIN_TOKEN}" -H 'x-mindstone-user-role: admin' -H 'x-mindstone-user-id: smoke-admin' -H 'content-type: application/json')
get() { curl -s -o "${BODY}" -w '%{http_code}' "${ADMIN[@]}" "${BASE}$1"; }
post() { curl -s -o "${BODY}" -w '%{http_code}' -X POST "${ADMIN[@]}" -d "$2" "${BASE}$1"; }
patch() { curl -s -o "${BODY}" -w '%{http_code}' -X PATCH "${ADMIN[@]}" -d "$2" "${BASE}/admin/config/$1"; }
expect() { local got="$1" want="$2" label="$3"; [[ "${got}" == "${want}" ]] || { echo "${label}: expected ${want}, got ${got}: $(cat "${BODY}")" >&2; exit 1; }; }
field() { node -e 'const b=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); let v=b; for (const k of process.argv[2].split(".")) v=v?.[k]; console.log(typeof v==="object"?JSON.stringify(v):String(v))' "${BODY}" "$1"; }
# chat <conversation> <text>: the model's prompt lands in ${TEMP_RUNTIME}/<conversation>.prompt
chat() {
  : > "${CAPTURE}"
  local payload code
  payload="$(TEXT="$2" node -e 'process.stdout.write(JSON.stringify({ model: "mindstone/default", messages: [{ role: "user", content: process.env.TEXT }] }))')"
  code="$(curl -s -o "${BODY}" -w '%{http_code}' -X POST -H "Authorization: Bearer ${SKIP_TOKEN}" -H 'content-type: application/json' \
    -H 'x-mindstone-user-role: admin' -H 'x-mindstone-user-id: smoke-admin' -H "x-mindstone-conversation-id: $1" -d "${payload}" "${BASE}/v1/chat/completions")"
  [[ "${code}" == 200 ]] || { echo "chat $1 failed (${code}): $(cat "${BODY}")" >&2; exit 1; }
  node -e 'const l=require("fs").readFileSync(process.argv[1],"utf8").trim().split("\n").filter(Boolean); process.stdout.write(JSON.parse(l.pop()).messages.map((m)=>m.text??"").join("\n"))' "${CAPTURE}" > "${TEMP_RUNTIME}/$1.prompt"
}
prompt_has() { grep -q "$2" "${TEMP_RUNTIME}/$1.prompt"; }
# Gateway log lines about embedding (requests, failures, re-embeds, refusals).
embed_log_lines() { grep -ciE 'embed|recall index update failed' "${TEMP_RUNTIME}/gateway.log" || true; }
stub_requests() { grep -c '^request ' "${TEMP_RUNTIME}/stub.log" || true; }

# --- 1. Before the skip: memory isn't set up, so setup isn't finished.
expect "$(get /admin/permissions)" 200 "permissions"
[[ "$(field permissions.advancedSettings)" == false ]] || { echo "the smoke expects no advanced-settings permission: $(cat "${BODY}")" >&2; exit 1; }
expect "$(get /admin/status)" 200 "status before the skip"
[[ "$(field steps.memory.done)" == false && "$(field onboarded)" == false ]] || { echo "without memory, setup isn't finished: $(cat "${BODY}")" >&2; exit 1; }

# --- 2. Skipping needs no permission; only a boolean is free.
expect "$(patch memory '{"skipped":"yes"}')" 403 "a skip that isn't a boolean, without the permission"
expect "$(patch memory '{"skipped":true,"vectorStore":"sqlite-vec","autoRecall":true}')" 200 "skipping memory without the permission"
expect "$(get /admin/status)" 200 "status after the skip"
[[ "$(field steps.memory.done)" == true && "$(field steps.memory.skipped)" == true ]] || { echo "a skipped memory step should be done and marked skipped: $(cat "${BODY}")" >&2; exit 1; }
[[ "$(field steps.memory.detail)" == "memory skipped: recall finds memories by their words" ]] || { echo "the memory step should say it was skipped: $(cat "${BODY}")" >&2; exit 1; }
[[ "$(field onboarded)" == true ]] || { echo "a skipped memory step should finish setup: $(cat "${BODY}")" >&2; exit 1; }

# --- 3. Chats work, and a later chat recalls an earlier one by its words.
chat conv-plant "Remember this: my boat is called KESTREL-4417."
chat conv-plant "And the marina is on the west pier."
chat conv-other "What should I cook tonight?"
chat conv-other "Something with lentils, maybe."
chat conv-ask "What is my boat called?"
prompt_has conv-ask 'KESTREL-4417' || { echo "a new chat should recall the earlier fact by its words" >&2; exit 1; }
prompt_has conv-other 'KESTREL-4417' && ! prompt_has conv-ask 'Remember this: my boat' && { echo "control: the fact should reach the new chat only through recall" >&2; exit 1; }
# Recall found it by its words: the index holds the chunk with no embedding.
DB="${DATA}/vectors/memory.sqlite" node -e '
const { DatabaseSync } = require("node:sqlite");
const db = new DatabaseSync(process.env.DB);
const rows = db.prepare("SELECT text, embedding_json FROM memory_chunks").all();
if (!rows.some((row) => row.text.includes("KESTREL-4417"))) { console.error("the chat should be in the recall index"); process.exit(1); }
if (rows.some((row) => row.embedding_json)) { console.error("a chunk was embedded with no embedding provider"); process.exit(1); }
'
DIR="${DATA}/transcripts" node -e '
const fs = require("fs"), path = require("path");
const entries = fs.readdirSync(process.env.DIR).filter((f) => f.endsWith(".jsonl"))
  .flatMap((f) => fs.readFileSync(path.join(process.env.DIR, f), "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l)))
  .filter((e) => String(e.sessionKey).endsWith(":conv-ask"));
const recall = entries.find((e) => e.metadata?.event === "memory_recall_injected");
if (!recall) { console.error("no recall event in the new chat"); process.exit(1); }
const modes = (recall.metadata?.hits ?? []).map((hit) => hit.recallMode).filter(Boolean);
if (modes.length === 0 || modes.includes("embedding")) { console.error("recall should have found the hits by their words: " + JSON.stringify(modes)); process.exit(1); }
'

# --- 4. No embedding requests, no embedding errors, no retries while idle.
for i in 1 2 3; do chat "conv-more-${i}" "Note ${i}: the boat needs new sails."; done
sleep 3
requests_after_turns="$(stub_requests)"
log_lines_after_turns="$(embed_log_lines)"
log_size_after_turns="$(wc -c < "${TEMP_RUNTIME}/gateway.log")"
echo "after 8 turns: embedding requests at the stub=${requests_after_turns}, embedding lines in the gateway log=${log_lines_after_turns}"
[[ "${requests_after_turns}" == 0 ]] || { echo "with memory skipped, ${requests_after_turns} embedding requests reached the stub: $(head -5 "${TEMP_RUNTIME}/stub.log")" >&2; exit 1; }
[[ "${log_lines_after_turns}" == 0 ]] || { echo "with memory skipped, the gateway log has embedding lines: $(grep -iE 'embed|recall index update failed' "${TEMP_RUNTIME}/gateway.log" | head -5)" >&2; exit 1; }
# Idle: nothing runs on a timer.
sleep 5
[[ "$(stub_requests)" == 0 && "$(wc -c < "${TEMP_RUNTIME}/gateway.log")" == "${log_size_after_turns}" ]] || { echo "the gateway kept working while idle with memory skipped: requests=$(stub_requests), log: $(tail -c 400 "${TEMP_RUNTIME}/gateway.log")" >&2; exit 1; }

# --- 5. Saving an embedding provider removes the skip (that needs the permission, as before).
expect "$(patch memory '{"embeddingProvider":"ollama:nomic-embed-text"}')" 403 "an embedding provider without the permission"
expect "$(post /admin/permissions/advanced '{"enabled":true,"confirm":"enable advanced settings"}')" 200 "granting advanced settings"
expect "$(patch memory '{"embeddingProvider":"ollama:nomic-embed-text"}')" 200 "saving an embedding provider"
grep -q '"memory.skipped"' "${BODY}" || { echo "the save should report the skip as changed: $(cat "${BODY}")" >&2; exit 1; }
node -e 'const c=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); if ("skipped" in (c.memory ?? {})) { console.error("the skip is still saved: " + JSON.stringify(c.memory)); process.exit(1); } if (c.memory.embeddingProvider !== "ollama:nomic-embed-text") { console.error("control: the embedding provider should be saved"); process.exit(1); }' "${DATA}/config.json"
expect "$(get /admin/status)" 200 "status after saving an embedding provider"
[[ "$(field steps.memory.skipped)" == undefined && "$(field steps.memory.done)" == true ]] || { echo "memory should be set up, not skipped: $(cat "${BODY}")" >&2; exit 1; }
grep -q 'vector store sqlite-vec, embeddings ollama:nomic-embed-text' "${BODY}" || { echo "the memory step should name the embedder: $(cat "${BODY}")" >&2; exit 1; }

echo "Memory skip smoke test passed."
