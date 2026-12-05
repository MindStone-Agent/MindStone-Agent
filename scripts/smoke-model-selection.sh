#!/usr/bin/env bash
# Which model a chat runs on (#126 J11, #118). Two stub providers, alpha
# (registered first) and beta, answer with different sentinels:
#   1. a Console chat (model "mindstone/default") uses the model chosen in
#      setup, not the first available provider;
#   2. an agent's own defaultModel beats the install's routing.defaultModel;
#   3. a non-owner can't choose the model; the owner can;
#   4. an unknown model falls back to the configured default, and says so.
# Binds gateway port base+33; stubs pick free ports. The gateway runs with a
# clean environment so no shell API key adds a provider. Synthetic keys only.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-model-selection.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 33))"
cleanup() {
  for pid in ${gateway_pid:-} ${alpha_pid:-} ${beta_pid:-}; do kill "${pid}" >/dev/null 2>&1 || true; done
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
cd "${PROJECT_ROOT}"
echo "== Model selection smoke test =="
npm run build:mindstone
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
DATA="${TEMP_RUNTIME}/mindstone"
BASE="http://127.0.0.1:${GATEWAY_PORT}"

start_stub() {
  STUB_OPENAI_SENTINEL="$2" node "${PROJECT_ROOT}/scripts/stub-openai-server.mjs" >"${TEMP_RUNTIME}/$1.json" &
  echo $!
}
alpha_pid="$(start_stub alpha ALPHA-ANSWERED)"
beta_pid="$(start_stub beta BETA-ANSWERED)"
for _ in $(seq 1 50); do [[ -s "${TEMP_RUNTIME}/alpha.json" && -s "${TEMP_RUNTIME}/beta.json" ]] && break; sleep 0.1; done
port() { node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).port)' "$1"; }
export ALPHA_URL="http://127.0.0.1:$(port "${TEMP_RUNTIME}/alpha.json")/v1" BETA_URL="http://127.0.0.1:$(port "${TEMP_RUNTIME}/beta.json")/v1"

MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" npx tsx <<'TS'
import { upsertIsolatedProvider } from "./packages/mindstone-core/src/index.ts";
const agentDir = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/pi-agent`;
for (const [id, url] of [["alpha", process.env.ALPHA_URL!], ["beta", process.env.BETA_URL!]]) {
  // alpha's model states its context window (#284 reads it back from /v1/models); beta's doesn't.
  const result = upsertIsolatedProvider(agentDir, id, { name: id, baseUrl: url, api: "openai-completions", apiKey: `${id}-synthetic-key`, models: [id === "alpha" ? { id: "stub-model", contextWindow: 64000 } : { id: "stub-model" }] });
  if (!result.wrote) throw new Error(`registering ${id} failed: ${result.error ?? "unknown"}`);
}
TS

# config <routing.defaultModel|none> [agents.default.defaultModel] [routing mode]
config() {
  DEFAULT_MODEL="$1" AGENT_MODEL="${2:-}" ROUTING_MODE="${3:-pi-session}" node -e '
const fs = require("fs"); const p = process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/mindstone/config.json";
const c = JSON.parse(fs.readFileSync(p, "utf8"));
c.gateway = { ...(c.gateway ?? {}), auth: { mode: "token", tokenEnv: "MS_SMOKE_TOKEN" }, http: { chatCompletions: { enabled: true }, responses: { enabled: true } } };
c.routing = { mode: process.env.ROUTING_MODE, defaultAgentId: "default", pi: { agentDir: process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/pi-agent" } };
if (process.env.DEFAULT_MODEL !== "none") c.routing.defaultModel = process.env.DEFAULT_MODEL;
c.memory = { ...(c.memory ?? {}), autoRecall: false };
// The last message alone is always kept, so a third turn in a window that is too small drops the first two (4b).
c.contextManagement = { mode: "sliding_window", minRecentMessages: 1 };
// Without an agent model, the agent keeps the init-runtime alias
// "mindstone/default", as on a fresh install.
c.agents = { ...(c.agents ?? {}), default: { ...(c.agents?.default ?? { id: "default" }), defaultModel: process.env.AGENT_MODEL || "mindstone/default" },
  research: { id: "research", defaultModel: "alpha/stub-model" } };
fs.writeFileSync(p, JSON.stringify(c, null, 2));
'
}
# A fresh install names the alias "mindstone/default" as the default agent's model.
grep -q '"defaultModel": "mindstone/default"' "${DATA}/config.json" || { echo "expected init-runtime to name mindstone/default as the agent model" >&2; exit 1; }
config "beta/stub-model"

env -i HOME="${HOME}" PATH="${PATH}" MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}" MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}" MS_SMOKE_TOKEN="model-selection-smoke-token" \
  ./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 40); do curl -sf "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done

# chat <role> <model> <conversation>: prints the reply text
chat() {
  local body
  body="$(curl -s -X POST -H "Authorization: Bearer model-selection-smoke-token" -H 'content-type: application/json' \
    -H "x-mindstone-user-role: $1" -H "x-mindstone-user-id: smoke-$1" -H "x-mindstone-conversation-id: $3" \
    -d "{\"model\":\"$2\",\"messages\":[{\"role\":\"user\",\"content\":\"which model answers?\"}]}" "${BASE}/v1/chat/completions")"
  node -e 'try { const b = JSON.parse(process.argv[1]); process.stdout.write(b.choices?.[0]?.message?.content ?? JSON.stringify(b)); } catch { process.stdout.write(process.argv[1]); }' "${body}"
}
expect() { [[ "$1" == *"$2"* ]] || { echo "$3: expected $2, got: ${1:0:300}" >&2; exit 1; }; }

# 1. The Console's "mindstone/default" means the model chosen in setup (beta), not the first available (alpha).
expect "$(chat admin mindstone/default c1)" BETA-ANSWERED "a Console chat should use the model chosen in setup"
# ...directly, not by way of the unknown-model fallback.
grep -q 'Pi has no model\|using the first available' "${TEMP_RUNTIME}/gateway.log" && { echo "the Console chat reached the setup model only through a fallback: $(grep 'Pi has no model\|first available' "${TEMP_RUNTIME}/gateway.log" | head -1)" >&2; exit 1; }
# 2. The agent's own default beats the install default (#118).
config "beta/stub-model" "alpha/stub-model"
expect "$(chat admin mindstone/default c2)" ALPHA-ANSWERED "the agent's own defaultModel should win over routing.defaultModel"
# 3. A non-owner can't choose the model; the owner can (#118).
expect "$(chat user beta/stub-model c3)" ALPHA-ANSWERED "a non-owner's requested model should be ignored"
expect "$(chat admin beta/stub-model c4)" BETA-ANSWERED "the owner's requested model should be used"
# 4. An unknown model falls back to the configured default, and the gateway says so.
config "beta/stub-model"
expect "$(chat admin nope/no-such-model c5)" BETA-ANSWERED "an unknown model should fall back to the configured default"
grep -q 'Pi has no model "nope/no-such-model"' "${TEMP_RUNTIME}/gateway.log" || { echo "the fallback to the default model should be logged" >&2; exit 1; }
# 4b. A non-owner can't set the prompt budget either; the owner can (#137). A window of 4 tokens, or
# ten million tokens held back, makes any turn overflow its window, which the transcript records.
pruned() { cat "${DATA}"/transcripts/*.jsonl 2>/dev/null | grep -c 'Context window pruned' || true; }
budget() {
  local code
  code="$(curl -s -o /dev/null -w '%{http_code}' -X POST -H "Authorization: Bearer model-selection-smoke-token" -H 'content-type: application/json' \
    -H "x-mindstone-user-role: $1" -H "x-mindstone-user-id: smoke-$1" -H "x-mindstone-conversation-id: $2" \
    -d "{\"model\":\"mindstone/default\",\"metadata\":$3,\"messages\":[{\"role\":\"user\",\"content\":\"which model answers, and why that one and not the other?\"}]}" "${BASE}/v1/chat/completions")"
  [[ "${code}" == 200 ]] || { echo "a budget turn ($1, $3) was answered ${code}, not 200" >&2; exit 1; }
}
# An App Engine run: scoped to a tenant it is not the owner's; unscoped it is.
run() {
  local code
  code="$(curl -s -o /dev/null -w '%{http_code}' -X POST -H "Authorization: Bearer model-selection-smoke-token" -H 'content-type: application/json' \
    -d "{$1\"input\":\"which model answers, and why that one and not the other?\",\"metadata\":$2}" "${BASE}/agents/default/runs")"
  [[ "${code}" == 200 ]] || { echo "an App Engine run ($1 $2) was answered ${code}, not 200" >&2; exit 1; }
}
for field in contextWindowTokens:4 reservedTokens:10000000; do
  for who in user admin; do for _ in 1 2; do budget "${who}" "b-${who}-${field%%:*}" "{}"; done; done
  before="$(pruned)"
  [[ "${before}" == "${base:=${before}}" ]] || { echo "an ordinary turn overflowed its window" >&2; exit 1; }
  budget user "b-user-${field%%:*}" "{\"${field%%:*}\":${field##*:}}"
  [[ "$(pruned)" == "${before}" ]] || { echo "a non-owner's ${field%%:*} was honoured: its turn overflowed the window it named" >&2; exit 1; }
  budget admin "b-admin-${field%%:*}" "{\"${field%%:*}\":${field##*:}}"
  [[ "$(pruned)" -gt "${before}" ]] || { echo "the owner's ${field%%:*} was not honoured" >&2; exit 1; }
  base="$(pruned)"
  for scope in '"tenantId":"smoke-tenant",' ''; do for _ in 1 2; do run "${scope}" "{}"; done; done
  before="$(pruned)"
  [[ "${before}" == "${base}" ]] || { echo "an ordinary App Engine run overflowed its window" >&2; exit 1; }
  run '"tenantId":"smoke-tenant",' "{\"${field%%:*}\":${field##*:}}"
  [[ "$(pruned)" == "${before}" ]] || { echo "a tenant run's ${field%%:*} was honoured" >&2; exit 1; }
  run '' "{\"${field%%:*}\":${field##*:}}"
  [[ "$(pruned)" -gt "${before}" ]] || { echo "the owner's ${field%%:*} was not honoured on an App Engine run" >&2; exit 1; }
  base="$(pruned)"
done
# 5. The CLI picks the same model as the Console for the same agent (#134 review).
cli() { env -i HOME="${HOME}" PATH="${PATH}" MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}" ./scripts/mindstone chat --once "which model answers?" "$@" 2>&1; }
config "beta/stub-model"
expect "$(cli)" BETA-ANSWERED "the CLI should use the model chosen in setup for the default agent"
expect "$(cli --agent research)" ALPHA-ANSWERED "the CLI should use the research agent's own model"
expect "$(chat admin mindstone/research c6)" ALPHA-ANSWERED "the Console should use the research agent's own model"
# 5b. Which agents a regular (non-admin) Console user may name (#137). Unset: every agent, as above for the owner. A list: those
# and "default"; any other agent is answered by "default". The owner is not limited, nor is an App Engine run.
allow() { ALLOW="$1" node -e '
const fs = require("fs"); const p = process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/mindstone/config.json";
const c = JSON.parse(fs.readFileSync(p, "utf8"));
if (process.env.ALLOW === "unset") delete c.routing.nonOwnerAgents; else c.routing.nonOwnerAgents = JSON.parse(process.env.ALLOW);
fs.writeFileSync(p, JSON.stringify(c, null, 2));
'; }
models() { curl -s -H "Authorization: Bearer model-selection-smoke-token" ${1:+-H "x-mindstone-user-role: $1"} "${BASE}/v1/models"; }
doctor() { env -i HOME="${HOME}" PATH="${PATH}" MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}" ./scripts/mindstone doctor 2>&1 || true; }
expect "$(chat user mindstone/research d1)" ALPHA-ANSWERED "with no list, a non-owner should reach the research agent"
expect "$(doctor)" "Regular users can address every agent" "the doctor should state the default"
allow '[]'
expect "$(chat user mindstone/research d2)" BETA-ANSWERED "with an empty list, a non-owner naming the research agent should get the default agent"
expect "$(chat admin mindstone/research d3)" ALPHA-ANSWERED "the owner is not limited by the list"
[[ "$(models user)" != *'"mindstone/research"'* && "$(models user)" == *'"mindstone/default"'* ]] || { echo "a non-owner's model list should hold the default agent and not the research agent: $(models user)" >&2; exit 1; }
[[ "$(models admin)" == *'"mindstone/research"'* && "$(models)" == *'"mindstone/research"'* ]] || { echo "the owner's model list should hold every agent" >&2; exit 1; }
# #284: every listed model carries a context size and zero pricing, so the Console builds its budget from
# them; an agent's size is its model's window as Pi knows it (alpha states 64,000).
models admin | node -e '
const list = JSON.parse(require("fs").readFileSync(0, "utf8")).data;
const bad = list.filter((m) => !(Number.isInteger(m.context_length) && m.context_length > 0) || m.pricing?.prompt !== "0" || m.pricing?.completion !== "0");
if (bad.length) { console.error("models without a context size or zero pricing: " + JSON.stringify(bad)); process.exit(1); }
const research = list.find((m) => m.id === "mindstone/research");
if (research?.context_length !== 64000) { console.error("mindstone/research should report its model'"'"'s window, 64000: " + JSON.stringify(research)); process.exit(1); }
' || exit 1
# Without a Pi window: the agent's own contextWindowTokens, else the gateway's default (128,000).
MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" node --input-type=module -e '
const { openAiModelsWithContext, DEFAULT_MODEL_CONTEXT_TOKENS } = await import(process.env.MINDSTONE_AGENT_ROOT + "/packages/mindstone-gateway/dist/index.js");
const config = { routing: { mode: "mock", defaultModel: "mindstone/default" }, agents: { default: { id: "default" }, small: { id: "small", defaultModel: "x/y", contextWindowTokens: 50000 } } };
const list = await openAiModelsWithContext(config, "owner", async () => new Map());
const by = Object.fromEntries(list.data.map((m) => [m.id, m.context_length]));
if (DEFAULT_MODEL_CONTEXT_TOKENS !== 128000) { console.error("the stated default should be 128000"); process.exit(1); }
if (by["mindstone/small"] !== 50000 || by["mindstone/default"] !== 128000 || by["x/y"] !== 128000) { console.error("fallbacks: " + JSON.stringify(by)); process.exit(1); }
const failing = await openAiModelsWithContext(config, "owner", async () => { throw new Error("no Pi"); });
if (failing.data.some((m) => !(m.context_length > 0))) { console.error("a failing Pi lookup must still list sizes"); process.exit(1); }
' || exit 1
# The same on the other doors: a streamed chat, the Responses API; and by role: blank or unknown is a regular user, admin in any case is the owner.
as_user() { curl -s -X POST -H "Authorization: Bearer model-selection-smoke-token" -H 'content-type: application/json' -H 'x-mindstone-user-role: user' -H 'x-mindstone-user-id: smoke-user' -H "x-mindstone-conversation-id: $1" -d "$2" "${BASE}$3"; }
expect "$(as_user d2s '{"model":"mindstone/research","stream":true,"messages":[{"role":"user","content":"which model answers?"}]}' /v1/chat/completions)" BETA-ANSWERED "a streamed non-owner chat naming the research agent should get the default agent"
expect "$(as_user d2r '{"model":"mindstone/research","input":"which model answers?"}' /v1/responses)" BETA-ANSWERED "a non-owner on the Responses API naming the research agent should get the default agent"
[[ "$(curl -s -H "Authorization: Bearer model-selection-smoke-token" -H 'x-mindstone-user-role;' "${BASE}/v1/models")" != *'"mindstone/research"'* ]] || { echo "a blank role should get the non-owner model list" >&2; exit 1; }
[[ "$(models member)" != *'"mindstone/research"'* && "$(models ADMIN)" == *'"mindstone/research"'* ]] || { echo "an unknown role is a non-owner, and admin in any case is the owner" >&2; exit 1; }
expect "$(doctor)" "Regular users can address only the agents an admin listed" "the doctor should state the limit"
allow '["research","nobody"]'
expect "$(chat user mindstone/research d4)" ALPHA-ANSWERED "a listed agent should answer a non-owner"
expect "$(chat user mindstone/default d5)" BETA-ANSWERED "the default agent is always allowed"
expect "$(doctor)" "not configured as agents: nobody" "the doctor should name a listed id that is not an agent"
allow '"research"'
expect "$(chat user mindstone/research d6)" BETA-ANSWERED "a value that is not a list limits a non-owner to the default agent"
expect "$(doctor)" "routing.nonOwnerAgents is not a list of agent ids" "the doctor should say the value is not a list"
allow '[1,"research"]'
expect "$(chat user mindstone/research d7)" BETA-ANSWERED "a list with an entry that is not a name limits a non-owner to the default agent"
expect "$(doctor)" "routing.nonOwnerAgents is not a list of agent ids" "the doctor should say a list with an entry that is not a name is not a list of ids"
allow unset
# 6. Routing mode "pi" (the Pi provider) follows the same rules.
config "beta/stub-model" "" pi
expect "$(chat admin mindstone/default c7)" BETA-ANSWERED "pi mode: a Console chat should use the model chosen in setup"
before="$(wc -l < "${TEMP_RUNTIME}/gateway.log")"
expect "$(chat admin nope/other-model c8)" BETA-ANSWERED "pi mode: an unknown model should fall back to the configured default"
tail -n +"$((before + 1))" "${TEMP_RUNTIME}/gateway.log" | grep -q 'Pi has no model "nope/other-model"' || { echo "pi mode: the fallback should be logged" >&2; exit 1; }
# 7. With no configured default, an unknown model goes to the first available one, and that is logged.
config none
before="$(wc -l < "${TEMP_RUNTIME}/gateway.log")"
expect "$(chat admin nope/third-model c9)" ALPHA-ANSWERED "with no default, the first available model answers"
tail -n +"$((before + 1))" "${TEMP_RUNTIME}/gateway.log" | grep -q 'using the first available one' || { echo "the first-available fallback should be logged" >&2; exit 1; }
echo "Model selection smoke test passed."
