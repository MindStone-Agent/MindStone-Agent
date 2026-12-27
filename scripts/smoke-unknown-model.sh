#!/usr/bin/env bash
# A request that names a model the gateway's model registry doesn't have is refused (#638): before, the configured
# default model answered and the reply's `model` still named the requested one. Two recording stub providers on
# loopback: beta (beta/stub-model, the configured default) and alpha (alpha/alpha-model). No live model is called.
# Each check runs on both Pi routes, `pi-session` and `pi`; a failure names its check and route:
#   U1  an API client's chat completion (no role header) naming lmstudio/m1 is refused: 404, an OpenAI-shaped error
#       with type invalid_request_error and code model_not_found, and a message that names the model; so is
#       BETA/stub-model, the configured default's id in other letter case (the lookup is exact), with no provider request
#   U2  a streamed chat completion naming it is refused the same way, as JSON (no stream starts)
#   U3  a Responses request naming it is refused the same way, streamed or not (the endpoint doesn't stream), and
#       also with a role header: the Console's reply rule is chat completions' only
#   U4  none of those reached a provider, and none stored anything in the transcript
#   U5  /chat/send naming it in metadata.model is refused (404, model_not_found, the model named), no provider asked
#   U6  an App Engine run (/agents/default/runs) naming it in metadata.model is refused the same way
#   C1  a configured model the owner names (alpha/alpha-model) still answers, on that model, with its name in `model`
#   C2  the same model streamed still answers
#   C3  the same model on the Responses endpoint still answers
#   C4  /chat/send and an App Engine run naming the configured model still answer, on that model
#   C5  the agent alias mindstone/default still answers, on the configured default (beta)
#   C6  a non-owner naming lmstudio/m1 (outside their model list) is refused with "That agent isn't available to you."
#       (#779): 200 with the sentence as the reply, code model_not_found, no provider request
#   C7  with no routing.defaultModel, the agent alias mindstone/default still answers for an API client, a Console
#       admin and a Console user (the alias then resolves to itself, and is still not a model the owner names)
#   K1  the Console (a role header sent) naming it gets the refusal as the assistant's reply: 200, the plain message as
#       the reply's text, finish_reason stop, no provider request (a regression row: the reply's form is #638's)
#   K2  the same streamed: a 200 event stream whose text is the message, ending [DONE], no error event, no provider request
#   K3  what those two stored: nothing (#779; before, the user's message and a model_not_found event): no transcript
#       entry, and nothing in a Pi session file (on pi-session, C1's turn is found in one, so the look can find a turn)
#   K4  the Console's refused turn gives identity formation back and leaves the conversation's path alone: with setup
#       finished and the agent's IDENTITY.md gone, a refused first turn (k4a) leaves nothing under identity-formation/
#       and no new console/paths file, and the next conversation (k4b, a configured model) has one
#       identity_formation_prompted event
#   K5  the Console's backstop for a model registry that changes, or can't be read, between the entry point's lookup
#       and the route's, called directly: the message as the reply, stored as an event (not a reply), the turn counts
#       as not asked; a caller that forwards no role gets the route's answer as it is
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
# NO_DEFAULT=1 leaves routing.defaultModel out (C7); ONBOARDING=1 marks setup finished, so the owner's first Console
# conversation starts identity formation (K4). The checks below run the same writer through CONFIG_WRITER.
export CONFIG_WRITER="${TEMP_RUNTIME}/write-config.cjs"
cat >"${CONFIG_WRITER}" <<'CJS'
const fs = require("fs"); const p = process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/mindstone/config.json";
const c = JSON.parse(fs.readFileSync(p, "utf8"));
c.gateway = { ...(c.gateway ?? {}), auth: { mode: "token", tokenEnv: "MS_SMOKE_TOKEN" }, http: { chatCompletions: { enabled: true }, responses: { enabled: true } } };
c.routing = { mode: process.env.ROUTING_MODE, defaultAgentId: "default", ...(process.env.NO_DEFAULT === "1" ? {} : { defaultModel: "beta/stub-model" }), pi: { agentDir: process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/pi-agent" } };
c.memory = { ...(c.memory ?? {}), autoRecall: false };
if (process.env.ONBOARDING === "1") c.onboarding = { ...(c.onboarding ?? {}), identity: { mode: "defer" } };
else if (c.onboarding) delete c.onboarding.identity;
fs.writeFileSync(p, JSON.stringify(c, null, 2));
CJS
config() { ROUTING_MODE="$1" node "${CONFIG_WRITER}"; }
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
import { readFileSync, readdirSync, existsSync, rmSync } from "node:fs";
import { join } from "node:path";
import { execFileSync } from "node:child_process";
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
const refused = (result, model = UNKNOWN) => result.status === 404 && result.json?.error?.type === "invalid_request_error" && result.json?.error?.code === "model_not_found"
  && typeof result.json.error.message === "string" && result.json.error.message.includes(model) && result.json.error.message.includes("isn't available");
const refusedPlain = (result) => result.status === 404 && result.json?.code === "model_not_found"
  && typeof result.json.error === "string" && result.json.error.includes(UNKNOWN) && result.json.error.includes("isn't available");
// On one line, so each FAIL line holds its whole message.
const shown = (result) => `${result.status} ${result.text.replace(/\s*\n\s*/g, " ").slice(0, 300)}`;

// U1 to U4: the issue's test, on every OpenAI-compatible surface.
const before = callCount();
// An API client: the service token and no role header, so the owner, and no Console reply rule.
const u1 = await post("/v1/chat/completions", { model: UNKNOWN, messages: [{ role: "user", content: `U1-${MODE}-MARKER which model answers?` }] });
// The lookup is exact: the configured default's id in other letter case is a model the gateway doesn't have.
const CASED = "BETA/stub-model";
const u1c = await post("/v1/chat/completions", { model: CASED, messages: [{ role: "user", content: `U1C-${MODE}-MARKER which model answers?` }] });
check("U1", refused(u1) && refused(u1c, CASED) && callCount() === before,
  `expected 404 invalid_request_error model_not_found naming ${UNKNOWN}, then ${CASED}, and no provider request, got ${shown(u1)}; ${CASED}: ${shown(u1c)}; provider requests ${callCount() - before}`);
const u2 = await post("/v1/chat/completions", { model: UNKNOWN, stream: true, messages: [{ role: "user", content: `U2-${MODE}-MARKER which model answers?` }] });
check("U2", refused(u2) && u2.type.includes("application/json"), `expected a 404 JSON invalid_request_error model_not_found naming ${UNKNOWN}, got ${u2.type} ${shown(u2)}`);
const u3 = await post("/v1/responses", { model: UNKNOWN, input: `U3-${MODE}-MARKER which model answers?` });
const u3s = await post("/v1/responses", { model: UNKNOWN, stream: true, input: `U3S-${MODE}-MARKER which model answers?` });
const u3r = await post("/v1/responses", { model: UNKNOWN, input: `U3R-${MODE}-MARKER which model answers?` }, "admin", "u3r");
check("U3", refused(u3) && refused(u3s) && u3s.type.includes("application/json") && refused(u3r),
  `expected 404 invalid_request_error model_not_found naming ${UNKNOWN} three times, got plain ${shown(u3)}; streamed ${u3s.type} ${shown(u3s)}; role header ${shown(u3r)}`);
const transcripts = stored();
const leaked = ["U1", "U1C", "U2", "U3", "U3S", "U3R"].filter((id) => transcripts.includes(`${id}-${MODE}-MARKER`));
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
const c1 = await post("/v1/chat/completions", { model: "alpha/alpha-model", messages: [{ role: "user", content: `C1-${MODE}-MARKER which model answers?` }] }, "admin", "c1");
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
mark = callCount();
const c6 = await post("/v1/chat/completions", { model: UNKNOWN, messages: [{ role: "user", content: "which model answers?" }] }, "user", "c6");
check("C6", c6.status === 200 && c6.json?.choices?.[0]?.message?.content === "That agent isn't available to you." && c6.json?.mindstone?.code === "model_not_found" && callCount() === mark,
  `expected a non-owner's turn naming ${UNKNOWN} to be refused with the User's answer and no provider request, got ${shown(c6)}, provider requests ${callCount() - mark}`);

// K1 to K3: the Console's chat (it forwards the user's role) gets the refusal as the assistant's reply (#638), as the
// setup line (#561) and the quota refusal (#582) are: the Console shows any non-2xx answer as a provider failure.
const plainMessage = (text) => typeof text === "string" && text.includes(UNKNOWN) && text.includes("isn't available");
mark = callCount();
const k1 = await post("/v1/chat/completions", { model: UNKNOWN, messages: [{ role: "user", content: `K1-${MODE}-MARKER which model answers?` }] }, "admin", "k1");
check("K1", k1.status === 200 && k1.json?.object === "chat.completion" && plainMessage(k1.json?.choices?.[0]?.message?.content)
  && k1.json?.choices?.[0]?.message?.role === "assistant" && k1.json?.choices?.[0]?.finish_reason === "stop" && callCount() === mark,
  `expected 200 with the refusal naming ${UNKNOWN} as the assistant's reply and no provider request, got ${shown(k1)}, provider requests ${callCount() - mark}`);
mark = callCount();
const k2 = await post("/v1/chat/completions", { model: UNKNOWN, stream: true, messages: [{ role: "user", content: `K2-${MODE}-MARKER which model answers?` }] }, "admin", "k2");
const k2Events = k2.text.split("\n").filter((line) => line.startsWith("data: ")).map((line) => line.slice(6));
const k2Chunks = k2Events.filter((data) => data !== "[DONE]").map((data) => { try { return JSON.parse(data); } catch { return undefined; } });
const k2Text = k2Chunks.map((chunk) => chunk?.choices?.[0]?.delta?.content ?? "").join("");
check("K2", k2.status === 200 && k2.type.includes("text/event-stream") && plainMessage(k2Text) && k2Events.at(-1) === "[DONE]"
  && k2Chunks.every((chunk) => chunk && !chunk.error) && callCount() === mark,
  `expected a 200 event stream whose text is the refusal naming ${UNKNOWN}, ending [DONE], and no provider request, got ${k2.type} ${shown(k2)}, provider requests ${callCount() - mark}`);
// What the two Console turns stored: one transcript file per session.
const transcriptFiles = [];
const sessionFiles = [];
const walkAll = (dir) => {
  if (!existsSync(dir)) return;
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const path = join(dir, entry.name);
    if (entry.isDirectory()) walkAll(path);
    else if (entry.name.endsWith(".jsonl") && path.includes("transcripts")) transcriptFiles.push(path);
    // Pi's session files only: the stubs' recorded request bodies sit in the runtime too.
    else if (entry.name.endsWith(".jsonl") && path.includes("pi-sessions")) sessionFiles.push(path);
  }
};
walkAll(RUNTIME);
const sessionOf = (marker) => {
  const file = transcriptFiles.find((path) => readFileSync(path, "utf8").includes(marker));
  return file ? readFileSync(file, "utf8").trim().split("\n").map((line) => JSON.parse(line)) : [];
};
const k3Problems = [];
for (const id of ["K1", "K2"]) {
  const marker = `${id}-${MODE}-MARKER`;
  // Refused before anything is stored (#779): no transcript holds the message, and no event was written for it.
  const stored = transcriptFiles.filter((path) => readFileSync(path, "utf8").includes(marker));
  if (stored.length) k3Problems.push(`${id}: in ${stored.length} transcript file(s)`);
  const events = sessionOf(marker).filter((entry) => entry.role === "event" && entry.metadata?.event === "model_not_found");
  if (events.length) k3Problems.push(`${id}: ${events.length} model_not_found event(s) stored`);
  const inSession = sessionFiles.filter((path) => readFileSync(path, "utf8").includes(marker));
  if (inSession.length) k3Problems.push(`${id}: in ${inSession.length} Pi session file(s)`);
}
// The control: on pi-session, the turn C1 ran is in a Pi session file, so the look above can find one.
if (MODE === "pi-session" && !sessionFiles.some((path) => readFileSync(path, "utf8").includes(`C1-${MODE}-MARKER`))) k3Problems.push("control: C1's turn is in no Pi session file");
// The control for the transcript look: C1's answered turn is in a transcript file.
if (!transcriptFiles.some((path) => readFileSync(path, "utf8").includes(`C1-${MODE}-MARKER`))) k3Problems.push("control: C1's turn is in no transcript file");
check("K3", k3Problems.length === 0, k3Problems.join("; "));

// The config writer the bash config() runs, with its switches (NO_DEFAULT, ONBOARDING).
const writeConfig = (switches = {}) => execFileSync(process.execPath, [process.env.CONFIG_WRITER], { env: { ...process.env, ROUTING_MODE: MODE, ...switches } });

// C7: with no routing.defaultModel, the agent alias resolves to itself (mindstone/default), and it is still an alias,
// not a model id the owner names: an API client, a Console admin and a Console user all get the agent's answer.
writeConfig({ NO_DEFAULT: "1" });
try {
  const answered = (result) => result.status === 200 && /(ALPHA|BETA)-ANSWERED/.test(result.json?.choices?.[0]?.message?.content ?? "");
  const c7Problems = [];
  for (const [who, role] of [["an API client", undefined], ["role admin", "admin"], ["role user", "user"]]) {
    mark = callCount();
    const result = await post("/v1/chat/completions", { model: "mindstone/default", messages: [{ role: "user", content: "which model answers?" }] }, role, role ? `c7-${role}` : undefined);
    if (!answered(result) || callCount() !== mark + 1) c7Problems.push(`${who}: ${shown(result)}, provider requests ${callCount() - mark}`);
  }
  check("C7", c7Problems.length === 0, `expected 200 with the agent's answer three times, got ${c7Problems.join("; ")}`);
} finally {
  writeConfig();
}

// K4: the Console's refused turn asked no model, so it gives identity formation back and leaves the conversation's
// path alone (turnNotAsked). Setup finished and the default agent's IDENTITY.md gone: its first Console turn would start
// formation. The refused turn must leave no claim behind and write no path, and the next conversation must form.
const DATA = join(RUNTIME, "mindstone");
const FORMATION = join(DATA, "identity-formation");
const pathFiles = () => {
  const out = [];
  const walk = (dir) => {
    if (!existsSync(dir)) return;
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      const path = join(dir, entry.name);
      if (entry.isDirectory()) walk(path);
      else if (path.includes("/console/paths/")) out.push(path);
    }
  };
  walk(RUNTIME);
  return out.length;
};
// The previous route's K4 formed the agent: start again from "not formed".
rmSync(FORMATION, { recursive: true, force: true });
rmSync(join(DATA, "agents", "default", "IDENTITY.md"), { force: true });
writeConfig({ ONBOARDING: "1" });
try {
  const k4Problems = [];
  const pathsBefore = pathFiles();
  const k4a = await post("/v1/chat/completions", { model: UNKNOWN, messages: [{ role: "user", content: `K4A-${MODE}-MARKER which model answers?` }] }, "admin", "k4a");
  if (!(k4a.status === 200 && plainMessage(k4a.json?.choices?.[0]?.message?.content))) k4Problems.push(`k4a: expected 200 with the refusal, got ${shown(k4a)}`);
  const claims = existsSync(FORMATION) ? readdirSync(FORMATION) : [];
  if (claims.length) k4Problems.push(`k4a left ${claims.length} file(s) under identity-formation/: ${claims.join(", ")}`);
  if (pathFiles() !== pathsBefore) k4Problems.push(`k4a wrote ${pathFiles() - pathsBefore} conversation path file(s)`);
  const k4b = await post("/v1/chat/completions", { model: "alpha/alpha-model", messages: [{ role: "user", content: `K4B-${MODE}-MARKER which model answers?` }] }, "admin", "k4b");
  if (k4b.status !== 200) k4Problems.push(`k4b: expected 200, got ${shown(k4b)}`);
  const transcripts = [];
  const walkTranscripts = (dir) => {
    if (!existsSync(dir)) return;
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      const path = join(dir, entry.name);
      if (entry.isDirectory()) walkTranscripts(path);
      else if (entry.name.endsWith(".jsonl") && path.includes("transcripts")) transcripts.push(path);
    }
  };
  walkTranscripts(DATA);
  const k4bFile = transcripts.find((path) => readFileSync(path, "utf8").includes(`K4B-${MODE}-MARKER`));
  const k4bEntries = k4bFile ? readFileSync(k4bFile, "utf8").trim().split("\n").map((line) => JSON.parse(line)) : [];
  const formed = k4bEntries.filter((entry) => entry.metadata?.event === "identity_formation_prompted").length;
  if (formed !== 1) k4Problems.push(`k4b: ${formed} identity_formation_prompted events (expected 1)${k4bFile ? "" : ", no transcript found"}`);
  check("K4", k4Problems.length === 0, k4Problems.join("; "));
} finally {
  writeConfig();
}

// K5 (#779): the Console's backstop, for a model registry that changes, or can't be read, between the entry point's
// lookup and the route's. No request here reaches it (the entry point refuses first, K3), so it is called directly with
// the route's refusal: the reply is the message, stored as an event and not a reply, the turn counts as not asked,
// and a caller that forwards no role gets the route's answer as it is.
{
  const gw = await import(`${process.cwd()}/packages/mindstone-gateway/dist/index.js`);
  const core = await import(`${process.cwd()}/packages/mindstone-core/dist/index.js`);
  const k5Paths = core.pathsForAgent("default");
  const k5Key = `agent:default:${MODE}-k5`;
  const k5Text = `The model ${UNKNOWN} isn't available: no model provider on this gateway has it. K5-${MODE}-MARKER`;
  const k5Routed = { routed: true, status: 404, body: { ok: false, error: k5Text, code: "model_not_found" } };
  const k5Turn = { sessionKey: k5Key, agentId: "default", source: { substrate: "openai", channel: "openai-chat-completions", chatType: "internal" }, model: UNKNOWN, paths: k5Paths };
  const k5Problems = [];
  const k5Api = gw.consoleUnknownModelBackstop(k5Routed, false, k5Turn);
  if (k5Api !== k5Routed) k5Problems.push(`a caller that forwards no role got ${JSON.stringify(k5Api).slice(0, 200)}`);
  if (core.readTranscriptEntries(k5Key, { paths: k5Paths }).length) k5Problems.push("a caller that forwards no role stored an entry");
  const k5 = gw.consoleUnknownModelBackstop(k5Routed, true, k5Turn);
  if (!(k5.status === 200 && k5.body?.ok === true && k5.body?.unknownModel === true && k5.body?.entry?.text === k5Text)) k5Problems.push(`the Console's reply: ${JSON.stringify(k5).slice(0, 200)}`);
  const k5Entries = core.readTranscriptEntries(k5Key, { paths: k5Paths });
  if (!(k5Entries.length === 1 && k5Entries[0].role === "event" && k5Entries[0].metadata?.event === "model_not_found" && k5Entries[0].text === k5Text)) k5Problems.push(`stored: ${JSON.stringify(k5Entries.map((entry) => [entry.role, entry.metadata?.event]))}`);
  if (gw.turnNotAsked(k5.body) !== true) k5Problems.push("the refused turn counts as asked (identity formation kept, the path moved on)");
  check("K5", k5Problems.length === 0, k5Problems.join("; "));
}

process.exit(failures.length ? 1 : 0);
JS
done

if [[ "${status}" != 0 ]]; then
  echo "Unknown model smoke test failed." >&2
  exit 1
fi
echo "Unknown model smoke test passed."
