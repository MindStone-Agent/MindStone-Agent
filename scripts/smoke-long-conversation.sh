#!/usr/bin/env bash
# A long conversation on the pi-session route (#178's test; #509, #502). Conversations run through the real gateway
# turn path (/v1/chat/completions) on stub models with a 128,000-token window; each turn is about 5,000 tokens. The stubs
# (scripts/stub-long-conversation.mjs) record what each request carried, answer Pi's summary requests, and refuse a
# request over the window the way a provider does: counting the messages, the tool schemas and, where a stub says so,
# the reply's reservation (max_completion_tokens). This proves the mechanics, not a summary's quality: that needs a real
# model (see the PR for #509).
#   window     Default settings, a model registered with maxTokens 4,096: over 30 turns the window leaves the oldest turns
#              out, Pi never summarizes, no request goes over the limit, every request stays between the floor and the
#              ceiling and leaves the reply its full budget, and the transcript keeps every turn.
#   oversized  A 110,000-token paste after 10 turns, every turn inside "Always keep": refused, summarized by Pi's
#              overflow recovery and retried; that turn and the next are answered, and the next is sent the summary (#517).
#   owner      A realistic owner: the Personal Assistant persona, skills in full text, Ranked Recall with an indexed
#              memory and an embedder, 2 MCP tools, onboarded identity files, a model registered without maxTokens (Pi
#              asks for a 16,384-token reply). 35 turns: no refusal, no summary, the window cuts, the reply's budget is
#              never lowered, and each cut writes one "[mindstone] [window]" gateway log line.
#   dense      A provider whose tokenizer counts 1.2 times characters / 4: the margin calibrates from its usage, no
#              refusal; after a switch to another model mid-conversation the margin goes back to the fixed 1.10.
#   sparse     A provider whose tokenizer counts 0.8 times characters / 4: calibration never lowers the count below
#              characters / 4 (the margin stays at 1.00).
#   wide       A model registered with maxTokens equal to the window: the reply's reservation is capped, so the window
#              still keeps a sensible conversation, with no refusal.
#   threshold  Sliding window with a 99% ceiling and Pi's reserve at 60,000, so Pi's threshold comes well before the
#              window's: Pi still never summarizes (#509: in sliding_window mode its threshold compaction is off), and
#              the first cut keeps the reply's full budget (the last reply's stale usage is replaced). The turn
#              before the first cut is sized from the stub's count of the request before it, so that cut always comes
#              after a request large enough for the stale usage to lower the reply's budget, whatever the size of the
#              system prompt (a fixed run of 5,000-token turns reached that case or not depending on it).
#   band       The same 99% ceiling with short turns stepping just below it: the reply keeps its full budget (Pi's
#              4,096 is counted).
#   ratio2     A provider counting 1.6 times characters / 4: the margin stops at its 1.50 bound (the direct check covers 2.0).
#   rich       A conversation with tool calls, tool results, thinking and images (the stub answers each turn with thinking
#              and a tool call first): no refusal, every turn answered, the window cuts and stays under the ceiling.
#   small      A 32,768-token model registered without maxTokens (Pi asks for 16,384), every fifth reply filling its
#              budget, "Always keep" at 6 messages: the reply's budget is the window's reservation (8,192), so a full
#              reply stops there and Pi doesn't read it as context pressure and summarize.
#   auto       auto_compact mode, with a window ceiling of 80% left in the settings (below Pi's threshold): Pi
#              summarizes where its own rule says, and the window writes nothing.
# Each check prints "FAIL <name>" when it fails (scripts/smoke-long-conversation-mutation.sh reads them). Binds gateway
# port base+132; the stubs and the embedder pick free ports. Synthetic keys only, no live model.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-long-conversation.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 132))"
cleanup() {
  for pid in ${gateway_pid:-} ${stub_pid:-} ${dense_pid:-} ${sparse_pid:-} ${wide_pid:-} ${ratio2_pid:-} ${rich_pid:-} ${small_pid:-} ${embed_pid:-}; do kill "${pid}" >/dev/null 2>&1 || true; done
  # LONG_CONVERSATION_KEEP=<folder>: keep the stubs' record, the replies, the window's log lines and the gateway log there.
  if [[ -n "${LONG_CONVERSATION_KEEP:-}" ]]; then mkdir -p "${LONG_CONVERSATION_KEEP}" && cp -R "${TEMP_RUNTIME}"/requests.jsonl "${TEMP_RUNTIME}"/replies.tsv "${TEMP_RUNTIME}"/cuts.tsv "${TEMP_RUNTIME}"/gateway.log "${TEMP_RUNTIME}"/pi-sessions "${LONG_CONVERSATION_KEEP}/" 2>/dev/null || true; fi
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
cd "${PROJECT_ROOT}"
echo "== Long conversation smoke test (#178, #509) =="
[[ "${SMOKE_SKIP_BUILD:-}" == "1" ]] || npm run build:mindstone
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
DATA="${TEMP_RUNTIME}/mindstone"
BASE="http://127.0.0.1:${GATEWAY_PORT}"
WINDOW=128000
export STUB_LONG_RECORD="${TEMP_RUNTIME}/requests.jsonl"
: >"${STUB_LONG_RECORD}"
: >"${TEMP_RUNTIME}/cuts.tsv"
port_of() { node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).port)' "$1"; }
wait_for() { for _ in $(seq 1 50); do [[ -s "$1" ]] && return 0; sleep 0.1; done; return 1; }
STUB_COUNT_COMPLETION=1 STUB_LONG_WINDOW="${WINDOW}" node "${PROJECT_ROOT}/scripts/stub-long-conversation.mjs" >"${TEMP_RUNTIME}/stub.json" &
stub_pid=$!
STUB_COUNT_COMPLETION=1 STUB_TOKEN_RATIO=1.2 STUB_LONG_WINDOW="${WINDOW}" node "${PROJECT_ROOT}/scripts/stub-long-conversation.mjs" >"${TEMP_RUNTIME}/dense.json" &
dense_pid=$!
STUB_COUNT_COMPLETION=1 STUB_TOKEN_RATIO=0.8 STUB_LONG_WINDOW="${WINDOW}" node "${PROJECT_ROOT}/scripts/stub-long-conversation.mjs" >"${TEMP_RUNTIME}/sparse.json" &
sparse_pid=$!
STUB_LONG_WINDOW="${WINDOW}" node "${PROJECT_ROOT}/scripts/stub-long-conversation.mjs" >"${TEMP_RUNTIME}/wide.json" &
wide_pid=$!
STUB_COUNT_COMPLETION=1 STUB_TOKEN_RATIO=1.6 STUB_LONG_WINDOW="${WINDOW}" node "${PROJECT_ROOT}/scripts/stub-long-conversation.mjs" >"${TEMP_RUNTIME}/ratio2.json" &
ratio2_pid=$!
STUB_COUNT_COMPLETION=1 STUB_RICH=1 STUB_LONG_WINDOW="${WINDOW}" node "${PROJECT_ROOT}/scripts/stub-long-conversation.mjs" >"${TEMP_RUNTIME}/rich.json" &
rich_pid=$!
STUB_COUNT_COMPLETION=1 STUB_LENGTH_BELOW=16384 STUB_LENGTH_EVERY=5 STUB_LONG_WINDOW=32768 node "${PROJECT_ROOT}/scripts/stub-long-conversation.mjs" >"${TEMP_RUNTIME}/small.json" &
small_pid=$!
# The embedder for Ranked Recall: shared words give similar vectors (a hashed bag of words).
node -e '
const { createServer } = require("node:http");
const embed = (text) => { const v = new Array(64).fill(0); for (const w of String(text).toLowerCase().match(/[\p{L}\p{N}]+/gu) ?? []) { let h = 0; for (const c of w) h = (h * 31 + c.charCodeAt(0)) >>> 0; v[h % 64] += 1; } const n = Math.hypot(...v) || 1; return v.map((x) => x / n); };
const server = createServer((req, res) => { let raw = ""; req.on("data", (c) => (raw += c)).on("end", () => {
  if (req.url?.startsWith("/v1/embeddings")) { const body = raw ? JSON.parse(raw) : {}; const inputs = Array.isArray(body.input) ? body.input : [body.input]; res.writeHead(200, { "content-type": "application/json" }); return res.end(JSON.stringify({ data: inputs.map((t, index) => ({ index, embedding: embed(t) })) })); }
  if (req.url?.startsWith("/api/tags") || req.url?.startsWith("/v1/models")) { res.writeHead(200, { "content-type": "application/json" }); return res.end(JSON.stringify({ models: [{ name: "stub-embed" }], data: [{ id: "stub-embed" }] })); }
  res.writeHead(404); res.end("{}"); }); });
server.listen(0, "127.0.0.1", () => console.log(JSON.stringify({ port: server.address().port })));
' >"${TEMP_RUNTIME}/embed.json" &
embed_pid=$!
for f in stub dense sparse wide ratio2 rich small embed; do wait_for "${TEMP_RUNTIME}/${f}.json" || { echo "the ${f} stub didn't start"; exit 1; }; done
export STUB_URL="http://127.0.0.1:$(port_of "${TEMP_RUNTIME}/stub.json")/v1"
export DENSE_URL="http://127.0.0.1:$(port_of "${TEMP_RUNTIME}/dense.json")/v1"
export SPARSE_URL="http://127.0.0.1:$(port_of "${TEMP_RUNTIME}/sparse.json")/v1"
export RATIO2_URL="http://127.0.0.1:$(port_of "${TEMP_RUNTIME}/ratio2.json")/v1"
export RICH_URL="http://127.0.0.1:$(port_of "${TEMP_RUNTIME}/rich.json")/v1"
export SMALL_URL="http://127.0.0.1:$(port_of "${TEMP_RUNTIME}/small.json")/v1"
export WIDE_URL="http://127.0.0.1:$(port_of "${TEMP_RUNTIME}/wide.json")/v1"
export EMBEDDER_BASE_URL="http://127.0.0.1:$(port_of "${TEMP_RUNTIME}/embed.json")/v1"
export WINDOW
MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" npx tsx <<'TS'
import { upsertIsolatedProvider, pinMcpTool, writeMcpRegistry, mcpToolPreview, runtimePathsFromEnv } from "./packages/mindstone-core/src/index.ts";
const agentDir = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/pi-agent`;
const window = Number(process.env.WINDOW);
for (const [id, url, models] of [
  // stub-model: maxTokens 4,096. stub-owner: registered without maxTokens, so Pi asks for 16,384 (provider-composer.ts).
  ["stub", process.env.STUB_URL!, [{ id: "stub-model", contextWindow: window, maxTokens: 4096 }, { id: "stub-owner", contextWindow: window }]],
  ["dense", process.env.DENSE_URL!, [{ id: "dense-model", contextWindow: window, maxTokens: 4096 }]],
  ["sparse", process.env.SPARSE_URL!, [{ id: "sparse-model", contextWindow: window, maxTokens: 4096 }]],
  ["ratio2", process.env.RATIO2_URL!, [{ id: "ratio2-model", contextWindow: window, maxTokens: 4096 }]],
  ["rich", process.env.RICH_URL!, [{ id: "rich-model", contextWindow: window, maxTokens: 4096, input: ["text", "image"] }]],
  ["small", process.env.SMALL_URL!, [{ id: "small-model", contextWindow: 32768 }]],
  ["wide", process.env.WIDE_URL!, [{ id: "wide-model", contextWindow: window, maxTokens: window }]],
] as const) {
  const result = upsertIsolatedProvider(agentDir, id, { name: id, baseUrl: url, api: "openai-completions", apiKey: `${id}-synthetic-key`, models: models as never });
  if (!result.wrote) throw new Error(`registering ${id} failed: ${result.error ?? "unknown"}`);
}
// Two MCP tools, pinned as an admin allows them (the server is never called: the model only reads their schemas).
const tools = [
  { name: "search_tickets", description: "Search the support ticket system by keyword, status, assignee and date range; returns matching tickets with their title, status and last update.", inputSchema: { type: "object", properties: { query: { type: "string", description: "Words to search for" }, status: { type: "string", enum: ["open", "pending", "closed"] }, assignee: { type: "string" }, since: { type: "string", description: "ISO date" }, limit: { type: "integer", minimum: 1, maximum: 50 } }, required: ["query"] } },
  { name: "get_ticket", description: "Read one support ticket in full: its description, every comment, attachments and history.", inputSchema: { type: "object", properties: { id: { type: "string", description: "The ticket id" }, includeHistory: { type: "boolean" } }, required: ["id"] } },
];
const registry = { servers: [{ id: "tickets", url: "http://127.0.0.1:9/mcp", addedAt: new Date().toISOString(), addedBy: "smoke", tools: [] as never[] }] };
for (const tool of tools) {
  const pinned = pinMcpTool({ registry, serverId: "tickets", tool, expectedHash: mcpToolPreview(tool).schemaHash, allowedBy: "smoke", now: new Date().toISOString() });
  (registry.servers[0]!.tools as unknown[]).push(pinned);
}
writeMcpRegistry(runtimePathsFromEnv(), registry);
TS

# The owner's memory: 20 memories (synthetic), indexed with the embedder; onboarded identity files.
for i in $(seq -w 1 20); do
  cat >"${DATA}/memory/project_smoke_memory_${i}.md" <<MD
---
name: project_smoke_memory_${i}
description: Smoke memory ${i} about the quarterly planning work and its decisions.
type: project
hits: 0
prevented: 0
last_applied: null
created: 2026-06-17
half_life_days: 30
critical: false
evergreen: true
---

# Smoke memory ${i}

The quick brown fox planning note ${i}: the team decided to keep the field review weekly, to send the summary to the
owner every Friday, and to keep the running list of open questions in the shared folder. Decision ${i} stands until
the next review. The lazy dog notes record who agreed, which options were left out and why, and the follow-ups due.
MD
done
node -e '
const fs = require("fs"); const dir = process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/mindstone/agents/default";
fs.mkdirSync(dir, { recursive: true });
const para = (who) => `${who} works across planning, reviews and reporting, prefers short answers with the decision first, and keeps a running list of open questions. `;
fs.writeFileSync(dir + "/IDENTITY.md", "# Identity\n\n" + para("The agent").repeat(12));
fs.writeFileSync(dir + "/USER.md", "# User\n\n" + para("The owner").repeat(12));
'

# config <scenario>: the scenario's agent model, context policy and (for owner) the owner's features.
config() {
  SCENARIO="$1" node -e '
const fs = require("fs"); const p = process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/mindstone/config.json";
const c = JSON.parse(fs.readFileSync(p, "utf8"));
const s = process.env.SCENARIO;
const model = { ratio2: "ratio2/ratio2-model", rich: "rich/rich-model", small: "small/small-model", band: "stub/stub-model", threshold: "stub/stub-model", window: "stub/stub-model", oversized: "stub/stub-model", owner: "stub/stub-owner", dense: "dense/dense-model", sparse: "sparse/sparse-model", wide: "wide/wide-model", auto: "stub/stub-model" }[s];
c.gateway = { ...(c.gateway ?? {}), auth: { mode: "token", tokenEnv: "MS_SMOKE_TOKEN" }, http: { chatCompletions: { enabled: true } } };
c.routing = { mode: "pi-session", defaultAgentId: "default", defaultModel: model, pi: { agentDir: process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/pi-agent" } };
c.agents = { ...(c.agents ?? {}), default: { ...(c.agents?.default ?? { id: "default" }), defaultModel: model, identityPath: process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/mindstone/agents/default/IDENTITY.md", userPath: process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/mindstone/agents/default/USER.md" } };
// A window ceiling left in the settings, below the threshold of Pi: auto_compact mode must ignore it.
if (s === "auto") c.contextManagement = { mode: "auto_compact", ceilingPercent: 80, floorPercent: 60 };
else if (s === "threshold" || s === "band") c.contextManagement = { mode: "sliding_window", ceilingPercent: 99, floorPercent: 70 };
else if (s === "small") c.contextManagement = { mode: "sliding_window", minRecentMessages: 6 };
else delete c.contextManagement;
if (s === "threshold") c.routing.pi.compaction = { reserveTokens: 60000 };
if (s === "owner") {
  c.personas = { ...(c.personas ?? {}), active: "personal-assistant" };
  c.skills = { ...(c.skills ?? {}), loadOnDemand: false };
  c.memory = { ...(c.memory ?? {}), autoRecall: true, vectorStore: "sqlite-vec", embeddingProvider: "ollama:stub-embed" };
} else {
  if (c.personas) delete c.personas.active;
  if (c.skills) delete c.skills.loadOnDemand;
  c.memory = { ...(c.memory ?? {}), autoRecall: false };
}
fs.writeFileSync(p, JSON.stringify(c, null, 2));
'
}
config owner
./scripts/mindstone memory backfill --embed >"${TEMP_RUNTIME}/backfill.log" 2>&1 || { echo "the memory backfill failed:"; tail -5 "${TEMP_RUNTIME}/backfill.log"; exit 1; }
config window
env -i HOME="${HOME}" PATH="${PATH}" MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}" MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}" MS_SMOKE_TOKEN="long-conversation-smoke-token" EMBEDDER_BASE_URL="${EMBEDDER_BASE_URL}" \
  ./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 60); do curl -sf "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
curl -sf "${BASE}/health" >/dev/null || { echo "the gateway didn't start:"; tail -20 "${TEMP_RUNTIME}/gateway.log"; exit 1; }

fill() { node -e 'const n=Number(process.argv[1]); const w="the quick brown fox jumps over the lazy dog and keeps running across the field "; let s=""; while (s.length<n) s+=w; process.stdout.write(s.slice(0,n));' "$1"; }
FILL_TURN="$(fill 20000)"
# turn <scenario> <n> [characters] [model] [image]: the reply text; the window's log lines for the turn go to cuts.tsv
turn() {
  local fill="${FILL_TURN}" before
  [[ -n "${3:-}" ]] && fill="$(fill "$3")"
  printf '%s' "${fill}" >"${TEMP_RUNTIME}/fill.txt"
  MARK="$(printf 'TURN-%02d' "$2")" MODEL="${4:-mindstone/default}" IMAGE="${5:-}" node -e '
const text = process.env.MARK + " " + require("fs").readFileSync(process.argv[1], "utf8");
const png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";
const content = process.env.IMAGE ? [{ type: "text", text }, { type: "image_url", image_url: { url: `data:image/png;base64,${png}` } }] : text;
process.stdout.write(JSON.stringify({ model: process.env.MODEL, messages: [{ role: "user", content }] }));' "${TEMP_RUNTIME}/fill.txt" >"${TEMP_RUNTIME}/body.json"
  before="$(wc -l <"${TEMP_RUNTIME}/gateway.log")"
  curl -s -m 180 -X POST -H "Authorization: Bearer long-conversation-smoke-token" -H 'content-type: application/json' \
    -H "x-mindstone-user-role: admin" -H "x-mindstone-user-id: smoke-owner" -H "x-mindstone-conversation-id: conv-$1" \
    --data-binary @"${TEMP_RUNTIME}/body.json" "${BASE}/v1/chat/completions" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const b=JSON.parse(s);process.stdout.write(b.choices?.[0]?.message?.content ?? JSON.stringify(b).slice(0,300));}catch{process.stdout.write(s.slice(0,300));}})'
  tail -n +"$((before + 1))" "${TEMP_RUNTIME}/gateway.log" | grep -F "[mindstone] [window]" | sed "s/^/$1	$2	/" >>"${TEMP_RUNTIME}/cuts.tsv" || true
}
mark() { echo "{\"scenario\":\"$1\"}" >>"${STUB_LONG_RECORD}"; }
reply() { printf '%s\t%s\t%s\n' "$1" "$2" "$3" >>"${TEMP_RUNTIME}/replies.tsv"; }
run() { config "$1"; mark "$1"; for n in $(seq 1 "$2"); do reply "$1" "${n}" "$(turn "$1" "${n}")"; done; }

run window 30
config oversized; mark oversized
for n in $(seq 1 10); do reply oversized "${n}" "$(turn oversized "${n}")"; done
reply oversized 11 "$(turn oversized 11 440000)"
reply oversized 12 "$(turn oversized 12)"
run owner 35
run dense 30
# The same conversation switches model (the owner names one): the margin learned on dense-model isn't reused.
for n in 31 32 33; do reply dense "${n}" "$(turn dense "${n}" "" stub/stub-model)"; done
run sparse 25
run wide 30
# threshold: 5,000-token turns while the next one stays at or under THRESHOLD_TARGET, then one turn sized to bring
# the request to THRESHOLD_TARGET, then 5,000-token turns to 26. THRESHOLD_TARGET is 2,000 tokens under the window's
# 99% ceiling less the reply's 4,096 and Pi's 4,096, so that request isn't cut; the next one is, and the request before
# it plus one turn is over what leaves the reply its 4,096 (window - 4,096 - 4,096), so a stale usage would cut it.
THRESHOLD_TARGET="$((WINDOW * 99 / 100 - 4096 - 4096 - 2000))"
last_prompt() { node -e 'const lines = require("fs").readFileSync(process.argv[1], "utf8").trim().split("\n").map((l) => JSON.parse(l)); const i = lines.map((r) => r.scenario).lastIndexOf(process.argv[2]); const t = lines.slice(i + 1).filter((r) => r.kind === "turn").at(-1); process.stdout.write(String(t?.promptTokens ?? 0));' "${STUB_LONG_RECORD}" "$1"; }
config threshold; mark threshold
n=0
while (( n < 24 )); do
  n=$((n + 1)); reply threshold "${n}" "$(turn threshold "${n}")"
  (( $(last_prompt threshold) + 5000 > THRESHOLD_TARGET )) && break
done
n=$((n + 1)); sized=$(( (THRESHOLD_TARGET - $(last_prompt threshold)) * 4 - 40 )); (( sized < 400 )) && sized=400
reply threshold "${n}" "$(turn threshold "${n}" "${sized}")"
while (( n < 26 )); do n=$((n + 1)); reply threshold "${n}" "$(turn threshold "${n}")"; done
# band: the same 99% ceiling; 22 ordinary turns, then 18 short ones (about 1,000 tokens), so requests step through the
# last few thousand tokens below the ceiling, where only Pi's 4,096 (counted by the window) leaves the reply its room.
config band; mark band
for n in $(seq 1 22); do reply band "${n}" "$(turn band "${n}")"; done
for n in $(seq 23 40); do reply band "${n}" "$(turn band "${n}" 4000)"; done
run ratio2 25
config rich; mark rich
for n in $(seq 1 20); do
  if (( n % 3 == 0 )); then reply rich "${n}" "$(turn rich "${n}" "" "" image)"; else reply rich "${n}" "$(turn rich "${n}")"; fi
done
config small; mark small
for n in $(seq 1 30); do reply small "${n}" "$(turn small "${n}" 2000)"; done
run auto 22

# The gateway transcript of the window conversation: every user turn kept.
transcript="$(ls "${DATA}"/transcripts/*.jsonl | while read -r f; do n="$(basename "${f}" .jsonl)"; d="$(node -e 'process.stdout.write(Buffer.from(process.argv[1],"base64url").toString())' "${n}")"; if [[ "${d}" == *conv-window ]]; then echo "${f}"; fi; done)"

node - "${STUB_LONG_RECORD}" "${TEMP_RUNTIME}/replies.tsv" "${WINDOW}" "${transcript}" "${TEMP_RUNTIME}/cuts.tsv" <<'NODE'
const fs = require("fs");
const [records, replies, window, transcriptPath, cutsFile] = [fs.readFileSync(process.argv[2], "utf8"), fs.readFileSync(process.argv[3], "utf8"), Number(process.argv[4]), process.argv[5], fs.readFileSync(process.argv[6], "utf8")];
const byScenario = {};
let current = "";
for (const line of records.trim().split("\n")) {
  const record = JSON.parse(line);
  if (record.scenario) { current = record.scenario; byScenario[current] = []; continue; }
  byScenario[current].push(record);
}
const answers = {};
for (const line of replies.trim().split("\n")) {
  const [scenario, n, text] = line.split("\t");
  (answers[scenario] ??= []).push({ n: Number(n), text });
}
const cuts = {};
for (const line of cutsFile.split("\n").filter(Boolean)) {
  const [scenario, n, ...rest] = line.split("\t");
  (cuts[scenario] ??= []).push({ n: Number(n), line: rest.join("\t") });
}
let failed = 0;
const check = (name, ok, detail) => {
  if (ok) console.log(`ok ${name}`);
  else { failed += 1; console.log(`FAIL ${name}: ${detail}`); }
};
const allAnswered = (scenario, count) => {
  const list = answers[scenario] ?? [];
  const bad = list.filter((a) => a.text !== `ACK TURN-${String(a.n).padStart(2, "0")}`);
  return list.length === count && bad.length === 0 ? "" : `${list.length} of ${count} replies; first wrong: ${JSON.stringify(bad[0] ?? null)}`;
};
const summaryTurns = (scenario) => {
  const out = []; let turns = 0;
  for (const r of byScenario[scenario] ?? []) {
    if (r.kind === "turn") turns += 1;
    if (r.kind === "summary") out.push(turns);
  }
  return out;
};
// What the provider counts: messages, tool schemas and the reply's reservation (the stub counts all three).
const counted = (r) => r.promptTokens + (r.completionBudget ?? 0);
const turnsOf = (scenario) => (byScenario[scenario] ?? []).filter((r) => r.kind === "turn");
const overflows = (scenario) => (byScenario[scenario] ?? []).filter((r) => r.kind === "overflow").length;

// window
const turns = turnsOf("window");
check("the sliding window cuts first: Pi doesn't summarize in 30 turns", summaryTurns("window").length === 0, `summaries after turns ${JSON.stringify(summaryTurns("window"))}`);
check("window: every turn answered", allAnswered("window", 30) === "", allAnswered("window", 30));
check("window: no request over the model's limit (messages, tools and the reply's reservation)", overflows("window") === 0 && turns.every((r) => counted(r) <= window), `over-window requests: ${overflows("window")}; largest ${Math.max(...turns.map(counted))}`);
const fullBudget = (list, budget) => list.map((r, i) => ({ turn: i + 1, budget: r.completionBudget })).filter((r) => r.budget !== budget);
check("window: every request leaves the reply its full budget", fullBudget(turns, 4096).length === 0, `reply budget cut on ${JSON.stringify(fullBudget(turns, 4096))}`);
const firstCut = turns.findIndex((r) => !r.userMarkers.includes("TURN-01"));
check("window: the oldest turns are left out once the conversation passes the ceiling", firstCut > 0 && turns.slice(0, firstCut).every((r) => r.userMarkers.length === turns.indexOf(r) + 1), `first request without TURN-01 is turn ${firstCut + 1}`);
const last = turns.at(-1);
check("window: the newest turns are always sent", Boolean(last) && ["TURN-30", "TURN-29", "TURN-19"].every((m) => last.userMarkers.includes(m)), `turn 30 carried ${JSON.stringify(last?.userMarkers ?? null)}`);
// After a cut the window keeps its count at or under the 70% floor, so what the provider counts is at least the floor
// less Pi's 4,096 (counted by the window, not sent) and one ordinary turn (about 5,100 tokens), and at most the ceiling.
const floorBand = 0.7 * window - 4096 - 5100;
const band = (list, from) => list.slice(from).filter((r) => counted(r) > 0.92 * window || counted(r) < floorBand);
check("window: what is sent stays between the floor and the ceiling on every turn", firstCut > 0 && band(turns, firstCut).length === 0, `${band(turns, Math.max(firstCut, 0)).length} requests out of band: ${JSON.stringify(band(turns, Math.max(firstCut, 0)).slice(0, 3).map(counted))}`);
const entries = transcriptPath ? fs.readFileSync(transcriptPath, "utf8").trim().split("\n").map((line) => JSON.parse(line)) : [];
const userTurns = entries.filter((e) => e.role === "user").map((e) => String(e.text ?? "").slice(0, 7));
check("the transcript keeps every turn", userTurns.length === 30 && userTurns[0] === "TURN-01" && userTurns[29] === "TURN-30", `${userTurns.length} user entries`);

// oversized
const big = byScenario.oversized ?? [];
const firstOverflow = big.findIndex((r) => r.kind === "overflow");
check("an oversized turn is refused by the model first (the window can't cut it)", firstOverflow !== -1 && big[firstOverflow].userMarkers.at(-1) === "TURN-11", `first over-window request: ${JSON.stringify(big[firstOverflow] ?? null).slice(0, 200)}`);
check("an oversized turn recovers: Pi's overflow recovery summarizes", firstOverflow !== -1 && big[firstOverflow + 1]?.kind === "summary", `after the refusal: ${JSON.stringify(big[firstOverflow + 1] ?? null).slice(0, 200)}`);
const retry = firstOverflow === -1 ? undefined : big.slice(firstOverflow + 1).find((r) => r.kind === "turn");
const ov = answers.oversized ?? [];
// Answered by the retry itself: not an error, and not a repeat of the previous reply (the gateway returns the last
// assistant text when a turn produced none).
check("an oversized turn recovers without a hard error: it and the next turn are answered", ov.length === 12 && ov.slice(0, 10).every((a) => a.text === `ACK TURN-${String(a.n).padStart(2, "0")}`) && Boolean(retry) && ov[10]?.text === retry.reply && ov[10]?.text !== "ACK TURN-10" && ov[11]?.text === "ACK TURN-12", JSON.stringify({ replies: ov.slice(10), retry: retry?.reply }));
check("an oversized turn's retry is sent the summary", retry?.kind === "turn" && retry.summarySentinels.length > 0 && Math.ceil(retry.chars / 4) <= window, `the retry: ${JSON.stringify(retry ?? null).slice(0, 200)}`);
const after = big.filter((r) => r.kind === "turn").at(-1);
check("the turn after an oversized one is still sent the summary", Boolean(after) && after.userMarkers.at(-1) === "TURN-12" && after.summarySentinels.length > 0, `turn 12 carried ${JSON.stringify(after ?? null).slice(0, 200)}`);

// owner
const owner = turnsOf("owner");
const first = owner[0];
check("owner: the setup is a realistic owner (system prompt of 20,000+ characters, 7,000+ characters of tool schemas)", Boolean(first) && first.systemChars >= 20_000 && first.toolsChars >= 7_000, `turn 1: system ${first?.systemChars}, tools ${first?.toolsChars}`);
check("owner: no refusal in 35 turns", overflows("owner") === 0, `${overflows("owner")} refused requests`);
check("owner: Pi doesn't summarize", summaryTurns("owner").length === 0, `summaries after turns ${JSON.stringify(summaryTurns("owner"))}`);
check("owner: every turn answered", allAnswered("owner", 35) === "", allAnswered("owner", 35));
const ownerCut = owner.findIndex((r) => !r.userMarkers.includes("TURN-01"));
check("owner: the window cuts", ownerCut > 0, "no request left a turn out");
check("owner: every request leaves the reply its full budget (16,384)", fullBudget(owner, 16384).length === 0, `reply budget cut on ${JSON.stringify(fullBudget(owner, 16384))}`);
check("owner: what is sent stays between the floor and the ceiling on every turn", ownerCut > 0 && band(owner, ownerCut).length === 0, `${band(owner, Math.max(ownerCut, 0)).length} requests out of band: ${JSON.stringify(band(owner, Math.max(ownerCut, 0)).slice(0, 3).map(counted))}`);
const ownerCuts = cuts.owner ?? [];
const cutTurns = owner.map((r, i) => (r.userMarkers.length < i + 1 ? i + 1 : 0)).filter(Boolean);
// The log line's counts are what the stub was sent: the system prompt and the tool schemas, by characters / 4.
const near = (a, b, tolerance) => b > 0 && Math.abs(a - b) / b <= tolerance;
const countedRight = ownerCuts.length > 0 && ownerCuts.every((c) => {
  const m = c.line.match(/system (\d+), tools (\d+)/);
  return m && near(Number(m[1]), first.systemChars / 4, 0.1) && near(Number(m[2]), first.toolsChars / 4, 0.25);
});
check("owner: the window counts the system prompt and the tool schemas it is sent", countedRight, `stub: system ${Math.ceil((first?.systemChars ?? 0) / 4)}, tools ${Math.ceil((first?.toolsChars ?? 0) / 4)}; log ${JSON.stringify(ownerCuts[0]?.line ?? null)}`);
check("owner: each cut writes one window log line naming what it counted", cutTurns.length > 0 && cutTurns.every((t) => ownerCuts.filter((c) => c.n === t).length >= 1) && ownerCuts.every((c) => /left out \d+ of \d+ messages: estimated \d+ of 128000 \(system \d+, tools \d+, messages \d+, reply 16384; margin (calibrated|fixed) \d\.\d\d\)/.test(c.line)), `cut turns ${JSON.stringify(cutTurns)}; log lines ${JSON.stringify(ownerCuts.slice(0, 2))}`);

// dense
const dense = turnsOf("dense");
check("dense: no refusal from a provider that counts 1.2 times characters / 4", overflows("dense") === 0, `${overflows("dense")} refused requests`);
check("dense: every turn answered", (answers.dense ?? []).length === 33 && (answers.dense ?? []).every((a) => a.text === `ACK TURN-${String(a.n).padStart(2, "0")}`), JSON.stringify((answers.dense ?? []).filter((a) => !a.text.startsWith("ACK TURN-")).slice(0, 2)));
const denseCuts = (cuts.dense ?? []).filter((c) => c.n <= 30);
check("dense: the margin is calibrated from the provider's usage", denseCuts.length > 0 && denseCuts.every((c) => /margin calibrated 1\.(19|20|21)/.test(c.line)), JSON.stringify(denseCuts.slice(0, 2)));
const switched = (cuts.dense ?? []).filter((c) => c.n === 31);
check("after a model switch the margin is the fixed 1.10", switched.length > 0 && /margin fixed 1\.10/.test(switched[0].line), JSON.stringify(switched));

// sparse
const sparseCuts = cuts.sparse ?? [];
check("sparse: calibration never lowers the count below characters / 4", sparseCuts.length > 0 && sparseCuts.every((c) => /margin (calibrated 1\.00|fixed 1\.10)/.test(c.line)) && sparseCuts.some((c) => /margin calibrated 1\.00/.test(c.line)), JSON.stringify(sparseCuts.slice(0, 2)));
check("sparse: every turn answered", allAnswered("sparse", 25) === "", allAnswered("sparse", 25));

// wide
const wide = turnsOf("wide");
check("wide: a model with maxTokens equal to the window gets no refusal", overflows("wide") === 0 && (answers.wide ?? []).length === 30 && (answers.wide ?? []).every((a) => a.text === `ACK TURN-${String(a.n).padStart(2, "0")}`), `${overflows("wide")} refused`);
const wideCut = wide.findIndex((r) => !r.userMarkers.includes("TURN-01"));
const wideKept = wide.slice(Math.max(wideCut, 0)).map((r) => r.userMarkers.length);
check("wide: the window still keeps a sensible conversation (8 or more turns, reply reservation capped at a quarter)", wideCut > 0 && wideKept.every((k) => k >= 8) && (cuts.wide ?? []).every((c) => /reply 32000;/.test(c.line)), `turns kept after the cut ${JSON.stringify(wideKept.slice(0, 5))}; ${JSON.stringify((cuts.wide ?? []).slice(0, 1))}`);

// threshold
check("threshold: Pi's threshold comes before the window's and still doesn't summarize", summaryTurns("threshold").length === 0 && (cuts.threshold ?? []).length > 0, `summaries after turns ${JSON.stringify(summaryTurns("threshold"))}; window cuts ${(cuts.threshold ?? []).length}`);
check("threshold: every turn answered", allAnswered("threshold", 26) === "", allAnswered("threshold", 26));
// The first cut lands on a 5,000-token turn added to a conversation near the 99% ceiling: the last reply's usage is
// stale there, and only the window's count in its place keeps the reply's budget. The scenario has to reach that case:
// the request before the first cut, plus the turn, is over what leaves the reply its 4,096.
const thresholdTurns = turnsOf("threshold");
const thresholdFirstCut = (cuts.threshold ?? [])[0]?.n;
const beforeFirstCut = thresholdFirstCut ? thresholdTurns[thresholdFirstCut - 2] : undefined;
check("threshold: the first cut follows a request a stale usage would leave short", Boolean(beforeFirstCut) && beforeFirstCut.promptTokens + 5000 > window - 4096 - 4096, `first cut on turn ${thresholdFirstCut ?? "none"}, request before it ${beforeFirstCut?.promptTokens ?? "none"} tokens, needs over ${window - 4096 - 4096 - 5000}`);
check("threshold: every request leaves the reply its full budget", fullBudget(turnsOf("threshold"), 4096).length === 0, `reply budget cut on ${JSON.stringify(fullBudget(turnsOf("threshold"), 4096))}`);
// band: short turns just below the 99% ceiling, where only Pi's 4,096 (counted by the window) keeps the reply's room.
check("band: every request leaves the reply its full budget", fullBudget(turnsOf("band"), 4096).length === 0, `reply budget cut on ${JSON.stringify(fullBudget(turnsOf("band"), 4096))}`);
check("band: every turn answered", allAnswered("band", 40) === "", allAnswered("band", 40));

// ratio2
const ratio2Cuts = cuts.ratio2 ?? [];
check("ratio2: the margin stops at its 1.50 bound", ratio2Cuts.length > 0 && ratio2Cuts.every((c) => { const m = c.line.match(/margin (calibrated|fixed) (\d\.\d\d)/); return m && Number(m[2]) <= 1.5; }) && ratio2Cuts.some((c) => /margin calibrated 1\.50/.test(c.line)), JSON.stringify(ratio2Cuts.slice(0, 3)));

// rich
const rich = turnsOf("rich");
check("rich: the conversation carries tool calls, thinking and images", rich.some((r) => r.toolCallsSent > 0) && rich.some((r) => r.thinkingSent > 0) && rich.some((r) => r.imagesSent > 0), `tool calls ${Math.max(0, ...rich.map((r) => r.toolCallsSent))}, thinking ${Math.max(0, ...rich.map((r) => r.thinkingSent))}, images ${Math.max(0, ...rich.map((r) => r.imagesSent))}`);
check("rich: no refusal", overflows("rich") === 0, `${overflows("rich")} refused requests`);
check("rich: every turn answered", allAnswered("rich", 20) === "", allAnswered("rich", 20));
check("rich: the window cuts and every request stays under the ceiling", (cuts.rich ?? []).length > 0 && rich.every((r) => counted(r) <= 0.92 * window), `cuts ${(cuts.rich ?? []).length}; largest ${Math.max(...rich.map(counted))}`);

// small
const small = turnsOf("small");
check("small: a reply that fills its budget isn't summarized", summaryTurns("small").length === 0, `summaries after turns ${JSON.stringify(summaryTurns("small"))}`);
check("small: the reply's budget is the window's reservation (8,192)", small.length > 0 && small.every((r) => r.completionBudget === 8192), `budgets ${JSON.stringify([...new Set(small.map((r) => r.completionBudget))])}`);
// A reply that fills its budget is the ACK followed by its long text.
const smallAnswers = answers.small ?? [];
const smallAnswered = smallAnswers.length === 30 && smallAnswers.every((a) => a.text.startsWith(`ACK TURN-${String(a.n).padStart(2, "0")}`));
check("small: every turn answered, no refusal, the window cuts", smallAnswered && overflows("small") === 0 && (cuts.small ?? []).length > 0, `answered ${smallAnswered}, refused ${overflows("small")}, cuts ${(cuts.small ?? []).length}`);
check("small: some replies filled their budget (the scenario's own precondition)", small.some((r) => r.lengthStop), "no length stop");
// Before this change Pi read a full reply below maxTokens as context pressure: it dropped that reply from what the model
// is sent (and, with more to compact, summarized). The request after a full reply must carry it.
const dropped = small.map((r, i) => (r.lengthStop && small[i + 1] && small[i + 1].longRepliesSent === 0 ? i + 1 : 0)).filter(Boolean);
check("small: a reply that fills its budget stays in the conversation", small.some((r) => r.lengthStop) && dropped.length === 0, `full replies on turns ${JSON.stringify(dropped)} were gone from the next request`);

// auto
// Pi's own rule, unchanged by this PR: it summarizes after the first reply whose usage (prompt + reply) passes the
// window less the 20,000 reserve floor.
const autoTurns = turnsOf("auto");
const autoExpected = autoTurns.findIndex((r) => r.promptTokens + Math.ceil(r.reply.length / 4) > window - 20_000) + 1;
check("auto_compact: Pi summarizes where its own rule says (the window doesn't touch it)", autoExpected > 0 && JSON.stringify(summaryTurns("auto").slice(0, 1)) === JSON.stringify([autoExpected]), `first summary after turn ${summaryTurns("auto")[0] ?? "none"}, Pi's rule says ${autoExpected}`);
check("auto_compact: the window writes nothing", (cuts.auto ?? []).length === 0, JSON.stringify((cuts.auto ?? []).slice(0, 1)));
if (failed > 0) { console.log(`${failed} check(s) failed`); process.exit(1); }
NODE
echo "Long conversation smoke test passed."
