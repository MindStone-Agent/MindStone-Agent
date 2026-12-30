#!/usr/bin/env bash
# The transcript's context events follow what the model was sent (#510). Long conversations run through the real
# gateway turn path (pi-session route, /v1/chat/completions) on a stub model with a 128,000-token window; each turn is
# about 5,000 tokens, and the stub (scripts/stub-long-conversation.mjs) records which turns each request carried.
#   1. Sliding window with a 60% ceiling (so the window cuts before Pi's own compaction on any branch): a
#      "Context window pruned" event is written for exactly the turns whose request left messages out, and its
#      counts are what was sent.
#   2. auto_compact: when Pi summarizes, the transcript records it, on the turn it happened, with its reason.
#   In every conversation, each pruned event is the Pi window's own (source "pi-session"), at most one per turn: the
#   gateway's window over the transcript writes none on this route.
#   3. Two conversations at once, with the same sliding window: the window's cut is told only to the turn of the
#      session it cut. "pair-a" is long enough to be cut on every turn; each of its last four turns starts while a turn
#      of the short "pair-b" is waiting for its reply (the stub holds turn replies 1.5 s, and records when each request
#      arrived, which shows the overlap). "pair-b" is never cut, so it gets no pruned event.
#   4. auto_compact with every summary request refused: the compaction leaves older messages out without a summary
#      (the gateway's fallback, #642), and its event says so (fallback: true) instead of saying Pi summarized.
# Each check prints "FAIL <name>" when it fails (scripts/smoke-context-events-mutation.sh reads them).
# Binds gateway port base+148; the stub picks a free port. Synthetic key only, no live model.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-context-events.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 148))"
cleanup() {
  for pid in ${gateway_pid:-} ${stub_pid:-}; do kill "${pid}" >/dev/null 2>&1 || true; done
  if [[ -n "${CONTEXT_EVENTS_KEEP:-}" ]]; then mkdir -p "${CONTEXT_EVENTS_KEEP}" && cp -R "${TEMP_RUNTIME}"/requests.jsonl "${TEMP_RUNTIME}"/gateway.log "${TEMP_RUNTIME}"/mindstone/transcripts "${CONTEXT_EVENTS_KEEP}/" 2>/dev/null || true; fi
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
cd "${PROJECT_ROOT}"
echo "== Context events smoke test (#510) =="
[[ "${SMOKE_SKIP_BUILD:-}" == "1" ]] || npm run build:mindstone
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
DATA="${TEMP_RUNTIME}/mindstone"
BASE="http://127.0.0.1:${GATEWAY_PORT}"
WINDOW=128000
export STUB_LONG_RECORD="${TEMP_RUNTIME}/requests.jsonl"
: >"${STUB_LONG_RECORD}"
STUB_DELAY_FILE="${TEMP_RUNTIME}/stub-delay" STUB_SUMMARY_FAIL_FILE="${TEMP_RUNTIME}/stub-summary-fail" STUB_LONG_WINDOW="${WINDOW}" node "${PROJECT_ROOT}/scripts/stub-long-conversation.mjs" >"${TEMP_RUNTIME}/stub.json" &
stub_pid=$!
for _ in $(seq 1 50); do [[ -s "${TEMP_RUNTIME}/stub.json" ]] && break; sleep 0.1; done
export STUB_URL="http://127.0.0.1:$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).port)' "${TEMP_RUNTIME}/stub.json")/v1"
export WINDOW
MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" npx tsx <<'TS'
import { upsertIsolatedProvider } from "./packages/mindstone-core/src/index.ts";
const agentDir = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/pi-agent`;
const result = upsertIsolatedProvider(agentDir, "stub", { name: "stub", baseUrl: process.env.STUB_URL!, api: "openai-completions", apiKey: "stub-synthetic-key", models: [{ id: "stub-model", contextWindow: Number(process.env.WINDOW), maxTokens: 4096 }] });
if (!result.wrote) throw new Error(`registering the stub failed: ${result.error ?? "unknown"}`);
TS

config() {
  CM="$1" node -e '
const fs = require("fs"); const p = process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/mindstone/config.json";
const c = JSON.parse(fs.readFileSync(p, "utf8"));
c.gateway = { ...(c.gateway ?? {}), auth: { mode: "token", tokenEnv: "MS_SMOKE_TOKEN" }, http: { chatCompletions: { enabled: true } } };
c.routing = { mode: "pi-session", defaultAgentId: "default", defaultModel: "stub/stub-model", pi: { agentDir: process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/pi-agent" } };
c.memory = { ...(c.memory ?? {}), autoRecall: false };
const cm = JSON.parse(process.env.CM); if (cm === null) delete c.contextManagement; else c.contextManagement = cm;
c.agents = { ...(c.agents ?? {}), default: { ...(c.agents?.default ?? { id: "default" }), defaultModel: "stub/stub-model" } };
fs.writeFileSync(p, JSON.stringify(c, null, 2));
'
}
config null
env -i HOME="${HOME}" PATH="${PATH}" MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}" MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}" MS_SMOKE_TOKEN="context-events-smoke-token" \
  ./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 60); do curl -sf "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
curl -sf "${BASE}/health" >/dev/null || { echo "the gateway didn't start:"; tail -20 "${TEMP_RUNTIME}/gateway.log"; exit 1; }

FILL="$(node -e 'const n=20000; const w="the quick brown fox jumps over the lazy dog and keeps running across the field "; let s=""; while (s.length<n) s+=w; process.stdout.write(s.slice(0,n));')"
export FILL
turn() {
  local body
  body="$(MARK="$(printf 'TURN-%02d' "$2")" node -e 'process.stdout.write(JSON.stringify({model:"mindstone/default",messages:[{role:"user",content:process.env.MARK+" "+process.env.FILL}]}))')"
  curl -s -m 120 -X POST -H "Authorization: Bearer context-events-smoke-token" -H 'content-type: application/json' \
    -H "x-mindstone-user-role: admin" -H "x-mindstone-user-id: smoke-owner" -H "x-mindstone-conversation-id: $1" \
    -d "${body}" "${BASE}/v1/chat/completions" >/dev/null
}
scenario() {
  config "$3"
  echo "{\"scenario\":\"$1\"}" >>"${STUB_LONG_RECORD}"
  for n in $(seq 1 "$2"); do turn "conv-$1" "${n}"; done
}
scenario window 20 '{"mode":"sliding_window","ceilingPercent":60,"floorPercent":40}'
scenario compact 24 '{"mode":"auto_compact"}'
# 3. Two conversations at once.
config '{"mode":"sliding_window","ceilingPercent":60,"floorPercent":40}'
echo '{"scenario":"pair"}' >>"${STUB_LONG_RECORD}"
for n in $(seq 1 16); do turn conv-pair-a "${n}"; done
echo 1500 >"${TEMP_RUNTIME}/stub-delay"
for n in 1 2 3 4; do
  turn conv-pair-b "$((100 + n))" &
  b_pid=$!
  sleep 0.3
  turn conv-pair-a "$((16 + n))"
  wait "${b_pid}"
done
rm -f "${TEMP_RUNTIME}/stub-delay"
# 4. A compaction whose summary can't be written.
: >"${TEMP_RUNTIME}/stub-summary-fail"
scenario fallback 24 '{"mode":"auto_compact"}'
rm -f "${TEMP_RUNTIME}/stub-summary-fail"

node - "${STUB_LONG_RECORD}" "${DATA}/transcripts" <<'NODE'
const fs = require("fs");
const [records, transcriptDir] = [fs.readFileSync(process.argv[2], "utf8"), process.argv[3]];
const byScenario = {};
let current = "";
for (const line of records.trim().split("\n")) {
  const record = JSON.parse(line);
  if (record.scenario) { current = record.scenario; byScenario[current] = []; continue; }
  byScenario[current].push(record);
}
// The transcript of each conversation, and its events by turn (an event belongs to the latest user turn before it).
const eventsByTurn = (scenario) => {
  const file = fs.readdirSync(transcriptDir).find((f) => f.endsWith(".jsonl") && Buffer.from(f.slice(0, -6), "base64url").toString().endsWith(`conv-${scenario}`));
  const out = {};
  if (!file) return out;
  let turn = 0;
  for (const line of fs.readFileSync(`${transcriptDir}/${file}`, "utf8").trim().split("\n")) {
    const entry = JSON.parse(line);
    if (entry.role === "user") turn += 1;
    if (entry.role === "event") (out[turn] ??= []).push(entry);
  }
  return out;
};
let failed = 0;
const check = (name, ok, detail) => {
  if (ok) console.log(`ok ${name}`);
  else { failed += 1; console.log(`FAIL ${name}: ${detail}`); }
};

// 1. The sliding window.
const winTurns = (byScenario.window ?? []).filter((r) => r.kind === "turn");
const cutTurns = winTurns.map((r, i) => (r.userMarkers.length < i + 1 ? i + 1 : 0)).filter(Boolean);
const winEvents = eventsByTurn("window");
const prunedTurns = Object.entries(winEvents).filter(([, list]) => list.some((e) => e.metadata?.event === "context_window_pruned")).map(([t]) => Number(t));
check("the window cut on this run (the test's own precondition)", cutTurns.length > 0, "no request left a turn out");
check("a pruned event is written for every turn whose request left messages out", cutTurns.every((t) => prunedTurns.includes(t)), `cut on turns ${JSON.stringify(cutTurns)}, events on ${JSON.stringify(prunedTurns)}`);
check("no pruned event on a turn whose request left nothing out", prunedTurns.every((t) => cutTurns.includes(t)), `events on turns ${JSON.stringify(prunedTurns.filter((t) => !cutTurns.includes(t)))} where the model was sent every turn`);
const countsMatch = cutTurns.every((t) => {
  const event = (winEvents[t] ?? []).find((e) => e.metadata?.event === "context_window_pruned");
  return event && event.metadata.keptMessages === winTurns[t - 1].messageCount;
});
check("the pruned event's counts are what was sent", countsMatch, JSON.stringify(cutTurns.slice(0, 3).map((t) => ({ turn: t, sent: winTurns[t - 1].messageCount, event: (winEvents[t] ?? []).find((e) => e.metadata?.event === "context_window_pruned")?.metadata ?? null }))).slice(0, 600));

// 2. Pi's compaction.
const compact = byScenario.compact ?? [];
const summaryTurns = []; let turns = 0;
for (const r of compact) { if (r.kind === "turn") turns += 1; if (r.kind === "summary") summaryTurns.push(turns); }
const compactEvents = eventsByTurn("compact");
const compactionEventTurns = Object.entries(compactEvents).filter(([, list]) => list.some((e) => e.metadata?.event === "pi_compaction")).map(([t]) => Number(t));
check("Pi summarized on this run (the test's own precondition)", summaryTurns.length > 0, "no summary request");
check("a compaction event is written on the turn Pi summarized", JSON.stringify(compactionEventTurns) === JSON.stringify(summaryTurns), `summaries after turns ${JSON.stringify(summaryTurns)}, compaction events on ${JSON.stringify(compactionEventTurns)}`);
const compactionEvent = (compactEvents[summaryTurns[0]] ?? []).find((e) => e.metadata?.event === "pi_compaction");
check("the compaction event says why", compactionEvent?.metadata?.reason === "threshold", JSON.stringify(compactionEvent?.metadata ?? null));

// 3. Two conversations at once. pair-b's turns are marked TURN-101 to TURN-104; pair-a's are TURN-01 to TURN-20.
const pair = (byScenario.pair ?? []).filter((r) => r.kind === "turn");
const newest = (r) => Number((r.userMarkers.at(-1) ?? "TURN-0").slice(5));
const pairA = pair.filter((r) => newest(r) <= 100);
const pairB = pair.filter((r) => newest(r) > 100);
const aEvents = eventsByTurn("pair-a");
const bEvents = eventsByTurn("pair-b");
// A round overlapped when pair-a's request arrived while pair-b's was still waiting for its reply (held 1.5 s).
const overlapped = [1, 2, 3, 4].filter((n) => {
  const b = pairB.find((r) => newest(r) === 100 + n);
  const a = pairA.find((r) => newest(r) === 16 + n);
  const cut = (aEvents[16 + n] ?? []).some((e) => e.metadata?.event === "context_window_pruned");
  return b && a && cut && a.at - b.at > 50 && a.at - b.at < 1500;
});
check("pair-a was cut while a pair-b turn was in flight (the test's own precondition)", overlapped.length > 0, JSON.stringify({ a: pairA.slice(-4).map((r) => ({ turn: newest(r), at: r.at })), b: pairB.map((r) => ({ turn: newest(r), at: r.at })) }));
const bPruned = Object.entries(bEvents).filter(([, list]) => list.some((e) => e.metadata?.event === "context_window_pruned")).map(([t]) => Number(t));
check("no pruned event in a conversation the window never cut, while another conversation was cut", pairB.length === 4 && bPruned.length === 0, `pair-b requests ${pairB.length}, pruned events on its turns ${JSON.stringify(bPruned)}`);
// Every conversation: a pruned event on this route is the Pi window's, never the gateway's own window over the
// transcript (it fires on turns the Pi window also cuts, so the checks above can't tell the two apart).
const strays = ["window", "compact", "pair-a", "pair-b", "fallback"].flatMap((scenario) => Object.entries(eventsByTurn(scenario)).flatMap(([t, list]) => {
  const pruned = list.filter((e) => e.metadata?.event === "context_window_pruned");
  return pruned.filter((e) => e.metadata?.source !== "pi-session").map(() => `${scenario} turn ${t}: not the Pi window's`).concat(pruned.length > 1 ? [`${scenario} turn ${t}: ${pruned.length} pruned events`] : []);
}));
check("every pruned event is the Pi window's own, at most one per turn", strays.length === 0, JSON.stringify(strays.slice(0, 6)));

// 4. A compaction whose summary was refused: its event says the messages were left out without one.
const refused = (byScenario.fallback ?? []).filter((r) => r.kind === "summary_refused");
const fallbackEvents = Object.values(eventsByTurn("fallback")).flat().filter((e) => e.metadata?.event === "pi_compaction");
check("a summary was refused on this run (the test's own precondition)", refused.length > 0, "no summary request was refused");
check("a compaction left out without a summary says so", fallbackEvents.length > 0 && fallbackEvents.every((e) => e.metadata?.fallback === true && /without a summary/.test(e.text) && !/Pi summarized/.test(e.text)), JSON.stringify(fallbackEvents.map((e) => ({ text: e.text, metadata: e.metadata }))).slice(0, 600));
if (failed > 0) { console.log(`${failed} check(s) failed`); process.exit(1); }
NODE
echo "Context events smoke test passed."
