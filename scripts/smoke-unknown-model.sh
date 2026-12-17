#!/usr/bin/env bash
# A request that names a model the gateway's model registry doesn't have is refused (#638): before, the configured
# default model answered and the reply's `model` still named the requested one. Two recording stub providers on
# loopback: beta (beta/stub-model, the configured default) and alpha (alpha/alpha-model). No live model is called.
# Each check runs on both Pi routes, `pi-session` and `pi`; a failure names its check and route:
#   U1  a chat completion naming lmstudio/m1 is refused: 404, code model_not_found, the message names the model
#   U2  a streamed chat completion naming it is refused the same way, as JSON (no stream starts)
#   U3  a Responses request naming it is refused the same way
#   U4  none of the three reached a provider, and none stored anything in the transcript
#   U5  /chat/send naming it in metadata.model is refused (404, model_not_found, the model named), no provider asked
#   U6  an App Engine run (/agents/default/runs) naming it in metadata.model is refused the same way
#   C1  a configured model the owner names (alpha/alpha-model) still answers, on that model, with its name in `model`
#   C2  the same model streamed still answers
#   C3  the same model on the Responses endpoint still answers
#   C4  /chat/send and an App Engine run naming the configured model still answer, on that model
#   C5  the agent alias mindstone/default still answers, on the configured default (beta)
#   C6  a non-owner naming lmstudio/m1 is not refused: a non-owner never chooses the model and gets the agent's
# Binds gateway port base+133; the stubs pick free ports. Synthetic keys only.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-unknown-model.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 133))"
cleanup() {
  for pid in ${gateway_pid:-} ${alpha_pid:-} ${beta_pid:-}; do kill "${pid}" >/dev/null 2>&1 || true; done
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
cd "${PROJECT_ROOT}"
echo "== Unknown model smoke test =="
[[ -n "${SMOKE_SKIP_BUILD:-}" ]] || npm run build:mindstone
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
BASE="http://127.0.0.1:${GATEWAY_PORT}"

start_stub() {
  STUB_OPENAI_SENTINEL="$2" STUB_OPENAI_RECORD_BODIES="${TEMP_RUNTIME}/$1-bodies.jsonl" \
    node "${PROJECT_ROOT}/scripts/stub-openai-server.mjs" >"${TEMP_RUNTIME}/$1.json" &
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
for (const [id, url, model] of [["alpha", process.env.ALPHA_URL!, "alpha-model"], ["beta", process.env.BETA_URL!, "stub-model"]]) {
  const result = upsertIsolatedProvider(agentDir, id, { name: id, baseUrl: url, api: "openai-completions", apiKey: `${id}-synthetic-key`, models: [{ id: model }] });
  if (!result.wrote) throw new Error(`registering ${id} failed: ${result.error ?? "unknown"}`);
}
TS

# The gateway reads config.json for every request, so the smoke switches the route between checks without a restart.
config() {
  ROUTING_MODE="$1" node -e '
const fs = require("fs"); const p = process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/mindstone/config.json";
const c = JSON.parse(fs.readFileSync(p, "utf8"));
c.gateway = { ...(c.gateway ?? {}), auth: { mode: "token", tokenEnv: "MS_SMOKE_TOKEN" }, http: { chatCompletions: { enabled: true }, responses: { enabled: true } } };
c.routing = { mode: process.env.ROUTING_MODE, defaultAgentId: "default", defaultModel: "beta/stub-model", pi: { agentDir: process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/pi-agent" } };
c.memory = { ...(c.memory ?? {}), autoRecall: false };
fs.writeFileSync(p, JSON.stringify(c, null, 2));
'
}
config pi-session

env -i HOME="${HOME}" PATH="${PATH}" MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}" MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}" MS_SMOKE_TOKEN="unknown-model-smoke-token" \
  ./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 40); do curl -sf "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
curl -sf "${BASE}/health" >/dev/null || { echo "FAIL setup: the gateway did not start" >&2; tail -20 "${TEMP_RUNTIME}/gateway.log" >&2; exit 1; }

status=0
for mode in pi-session pi; do
  config "${mode}"
  URL="${BASE}" MODE="${mode}" node --input-type=module <<'JS' || status=1
import { readFileSync, readdirSync, existsSync } from "node:fs";
import { join } from "node:path";
const MODE = process.env.MODE;
const RUNTIME = process.env.MINDSTONE_AGENT_RUNTIME_DIR;
const UNKNOWN = "lmstudio/m1";
const failures = [];
const check = (id, ok, message) => {
  if (ok) console.log(`ok ${id}[${MODE}]`);
  else { failures.push(id); console.log(`FAIL ${id}[${MODE}]: ${message}`); }
};
const headers = (role, conversation) => ({
  authorization: "Bearer unknown-model-smoke-token",
  "content-type": "application/json",
  ...(role ? { "x-mindstone-user-role": role, "x-mindstone-user-id": `smoke-${role}` } : {}),
  ...(conversation ? { "x-mindstone-conversation-id": `${MODE}-${conversation}` } : {}),
});
const post = async (path, body, role, conversation) => {
  const response = await fetch(process.env.URL + path, { method: "POST", headers: headers(role, conversation), body: JSON.stringify(body) });
  const text = await response.text();
  let json;
  try { json = JSON.parse(text); } catch { json = undefined; }
  return { status: response.status, type: response.headers.get("content-type") ?? "", text, json };
};
// What reached each stub provider: one recorded request body per line.
const calls = (stub) => {
  try { return readFileSync(join(RUNTIME, `${stub}-bodies.jsonl`), "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line)); } catch { return []; }
};
const callCount = () => calls("alpha").length + calls("beta").length;
// Every transcript line the gateway stored, in any store, as text.
const stored = () => {
  const out = [];
  const walk = (dir) => {
    if (!existsSync(dir)) return;
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      const path = join(dir, entry.name);
      if (entry.isDirectory()) walk(path);
      else if (entry.name.endsWith(".jsonl") && path.includes("transcripts")) out.push(readFileSync(path, "utf8"));
    }
  };
  walk(join(RUNTIME, "mindstone"));
  return out.join("\n");
};
const refused = (result) => result.status === 404 && result.json?.error?.code === "model_not_found"
  && typeof result.json.error.message === "string" && result.json.error.message.includes(UNKNOWN) && result.json.error.message.includes("isn't available");
const refusedPlain = (result) => result.status === 404 && result.json?.code === "model_not_found"
  && typeof result.json.error === "string" && result.json.error.includes(UNKNOWN) && result.json.error.includes("isn't available");
const shown = (result) => `${result.status} ${result.text.slice(0, 300)}`;

// U1 to U4: the issue's test, on every OpenAI-compatible surface.
const before = callCount();
const u1 = await post("/v1/chat/completions", { model: UNKNOWN, messages: [{ role: "user", content: `U1-${MODE}-MARKER which model answers?` }] }, "admin", "u1");
check("U1", refused(u1), `expected 404 model_not_found naming ${UNKNOWN}, got ${shown(u1)}`);
const u2 = await post("/v1/chat/completions", { model: UNKNOWN, stream: true, messages: [{ role: "user", content: `U2-${MODE}-MARKER which model answers?` }] }, "admin", "u2");
check("U2", refused(u2) && u2.type.includes("application/json"), `expected a 404 JSON model_not_found naming ${UNKNOWN}, got ${u2.type} ${shown(u2)}`);
const u3 = await post("/v1/responses", { model: UNKNOWN, input: `U3-${MODE}-MARKER which model answers?` }, "admin", "u3");
check("U3", refused(u3), `expected 404 model_not_found naming ${UNKNOWN}, got ${shown(u3)}`);
const transcripts = stored();
const leaked = ["U1", "U2", "U3"].filter((id) => transcripts.includes(`${id}-${MODE}-MARKER`));
check("U4", callCount() === before && leaked.length === 0, `provider requests ${callCount() - before} (expected 0); stored: ${leaked.join(", ") || "none"}`);

// U5, U6: the other surfaces that take a model the owner names.
let mark = callCount();
const u5 = await post("/chat/send", { text: `U5-${MODE}-MARKER which model answers?`, sessionKey: `agent:default:${MODE}-u5`, metadata: { model: UNKNOWN } });
check("U5", refusedPlain(u5) && callCount() === mark, `expected 404 model_not_found naming ${UNKNOWN} and no provider request, got ${shown(u5)}, provider requests ${callCount() - mark}`);
mark = callCount();
const u6 = await post("/agents/default/runs", { input: `U6-${MODE}-MARKER which model answers?`, metadata: { model: UNKNOWN } });
check("U6", refusedPlain(u6) && callCount() === mark, `expected 404 model_not_found naming ${UNKNOWN} and no provider request, got ${shown(u6)}, provider requests ${callCount() - mark}`);

// Controls: what the gateway runs on purpose still runs, on the model it should.
const lastModel = (stub) => calls(stub).at(-1)?.model;
mark = calls("alpha").length;
const c1 = await post("/v1/chat/completions", { model: "alpha/alpha-model", messages: [{ role: "user", content: "which model answers?" }] }, "admin", "c1");
check("C1", c1.status === 200 && c1.json?.model === "alpha/alpha-model" && c1.json?.choices?.[0]?.message?.content?.includes("ALPHA-ANSWERED") && calls("alpha").length === mark + 1 && lastModel("alpha") === "alpha-model",
  `expected 200 from alpha/alpha-model, got ${shown(c1)}, alpha requests ${calls("alpha").length - mark}`);
mark = calls("alpha").length;
const c2 = await post("/v1/chat/completions", { model: "alpha/alpha-model", stream: true, messages: [{ role: "user", content: "which model answers?" }] }, "admin", "c2");
check("C2", c2.status === 200 && c2.type.includes("text/event-stream") && c2.text.includes("ALPHA-ANSWERED") && c2.text.includes('"model":"alpha/alpha-model"') && calls("alpha").length === mark + 1,
  `expected a 200 stream from alpha/alpha-model, got ${c2.type} ${shown(c2)}`);
mark = calls("alpha").length;
const c3 = await post("/v1/responses", { model: "alpha/alpha-model", input: "which model answers?" }, "admin", "c3");
check("C3", c3.status === 200 && c3.json?.model === "alpha/alpha-model" && String(c3.json?.output_text).includes("ALPHA-ANSWERED") && calls("alpha").length === mark + 1,
  `expected 200 from alpha/alpha-model, got ${shown(c3)}`);
mark = calls("alpha").length;
const c4a = await post("/chat/send", { text: "which model answers?", sessionKey: `agent:default:${MODE}-c4`, metadata: { model: "alpha/alpha-model" } });
const c4b = await post("/agents/default/runs", { input: "which model answers?", metadata: { model: "alpha/alpha-model" } });
check("C4", c4a.status === 200 && c4b.status === 200 && calls("alpha").length === mark + 2 && lastModel("alpha") === "alpha-model",
  `expected 200 twice from alpha/alpha-model, got /chat/send ${shown(c4a)}; runs ${shown(c4b)}; alpha requests ${calls("alpha").length - mark}`);
mark = calls("beta").length;
const c5 = await post("/v1/chat/completions", { model: "mindstone/default", messages: [{ role: "user", content: "which model answers?" }] }, "admin", "c5");
check("C5", c5.status === 200 && c5.json?.choices?.[0]?.message?.content?.includes("BETA-ANSWERED") && calls("beta").length === mark + 1 && lastModel("beta") === "stub-model",
  `expected 200 from the default beta/stub-model, got ${shown(c5)}`);
mark = calls("beta").length;
const c6 = await post("/v1/chat/completions", { model: UNKNOWN, messages: [{ role: "user", content: "which model answers?" }] }, "user", "c6");
check("C6", c6.status === 200 && c6.json?.choices?.[0]?.message?.content?.includes("BETA-ANSWERED") && calls("beta").length === mark + 1,
  `expected a non-owner's turn to run on the agent's model (beta), got ${shown(c6)}`);

process.exit(failures.length ? 1 : 0);
JS
done

if [[ "${status}" != 0 ]]; then
  echo "Unknown model smoke test failed." >&2
  exit 1
fi
echo "Unknown model smoke test passed."
