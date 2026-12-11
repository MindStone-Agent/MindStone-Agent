#!/usr/bin/env bash
# A long conversation on the pi-session route (#178's test; #509, #502). Conversations run through the real gateway
# turn path (/v1/chat/completions) on a stub model with a 128,000-token window; each turn is about 5,000 tokens. The
# stub (scripts/stub-long-conversation.mjs) records what each request carried, answers Pi's summary requests, and
# refuses a request over the window the way a provider does. This proves the mechanics, not a summary's quality:
# that needs a real model (see the PR for #509).
#   1. Default settings (the sliding window): over 30 turns the window leaves the oldest turns out, no request goes
#      over the window, and Pi never summarizes (#509: its threshold compaction used to come first, after turn 21).
#   2. The full conversation stays in the transcript.
#   3. An oversized turn the window can't bring under the limit (a 110,000-token paste after 10 turns, with every
#      turn inside "Always keep") is refused by the model, summarized by Pi's overflow recovery and retried: the turn
#      and the next one are answered, with no hard context error, and the next turn is still sent the summary (#517).
# Each check prints "FAIL <name>" when it fails. Binds gateway port base+132; the stub picks a free port.
# Synthetic key only, no live model.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-long-conversation.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 132))"
cleanup() {
  for pid in ${gateway_pid:-} ${stub_pid:-}; do kill "${pid}" >/dev/null 2>&1 || true; done
  # LONG_CONVERSATION_KEEP=<folder>: keep the stub's record, the replies and the gateway log there, to look into a failure.
  if [[ -n "${LONG_CONVERSATION_KEEP:-}" ]]; then mkdir -p "${LONG_CONVERSATION_KEEP}" && cp -R "${TEMP_RUNTIME}"/requests.jsonl "${TEMP_RUNTIME}"/replies.tsv "${TEMP_RUNTIME}"/gateway.log "${TEMP_RUNTIME}"/pi-sessions "${LONG_CONVERSATION_KEEP}/" 2>/dev/null || true; fi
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
STUB_COUNT_COMPLETION=1 STUB_LONG_WINDOW="${WINDOW}" node "${PROJECT_ROOT}/scripts/stub-long-conversation.mjs" >"${TEMP_RUNTIME}/stub.json" &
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

# config <contextManagement JSON or null>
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
env -i HOME="${HOME}" PATH="${PATH}" MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}" MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}" MS_SMOKE_TOKEN="long-conversation-smoke-token" \
  ./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 60); do curl -sf "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
curl -sf "${BASE}/health" >/dev/null || { echo "the gateway didn't start:"; tail -20 "${TEMP_RUNTIME}/gateway.log"; exit 1; }

fill() { node -e 'const n=Number(process.argv[1]); const w="the quick brown fox jumps over the lazy dog and keeps running across the field "; let s=""; while (s.length<n) s+=w; process.stdout.write(s.slice(0,n));' "$1"; }
FILL_TURN="$(fill 20000)"
# turn <conversation> <n> [characters]: prints the reply text
turn() {
  local fill="${FILL_TURN}"
  [[ -n "${3:-}" ]] && fill="$(fill "$3")"
  printf '%s' "${fill}" >"${TEMP_RUNTIME}/fill.txt"
  MARK="$(printf 'TURN-%02d' "$2")" node -e 'process.stdout.write(JSON.stringify({model:"mindstone/default",messages:[{role:"user",content:process.env.MARK+" "+require("fs").readFileSync(process.argv[1],"utf8")}]}))' "${TEMP_RUNTIME}/fill.txt" >"${TEMP_RUNTIME}/body.json"
  curl -s -m 180 -X POST -H "Authorization: Bearer long-conversation-smoke-token" -H 'content-type: application/json' \
    -H "x-mindstone-user-role: admin" -H "x-mindstone-user-id: smoke-owner" -H "x-mindstone-conversation-id: $1" \
    --data-binary @"${TEMP_RUNTIME}/body.json" "${BASE}/v1/chat/completions" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const b=JSON.parse(s);process.stdout.write(b.choices?.[0]?.message?.content ?? JSON.stringify(b).slice(0,300));}catch{process.stdout.write(s.slice(0,300));}})'
}
mark() { echo "{\"scenario\":\"$1\"}" >>"${STUB_LONG_RECORD}"; }
reply() { printf '%s\t%s\t%s\n' "$1" "$2" "$3" >>"${TEMP_RUNTIME}/replies.tsv"; }

mark window
for n in $(seq 1 30); do reply window "${n}" "$(turn conv-window "${n}")"; done
mark oversized
for n in $(seq 1 10); do reply oversized "${n}" "$(turn conv-oversized "${n}")"; done
reply oversized 11 "$(turn conv-oversized 11 440000)"
reply oversized 12 "$(turn conv-oversized 12)"

# The gateway transcript of the window conversation: every user turn kept.
transcript="$(ls "${DATA}"/transcripts/*.jsonl | while read -r f; do n="$(basename "${f}" .jsonl)"; d="$(node -e 'process.stdout.write(Buffer.from(process.argv[1],"base64url").toString())' "${n}")"; [[ "${d}" == *conv-window ]] && echo "${f}"; done)"

node - "${STUB_LONG_RECORD}" "${TEMP_RUNTIME}/replies.tsv" "${WINDOW}" "${transcript}" <<'NODE'
const fs = require("fs");
const [records, replies, window, transcriptPath] = [fs.readFileSync(process.argv[2], "utf8"), fs.readFileSync(process.argv[3], "utf8"), Number(process.argv[4]), process.argv[5]];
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

// 1. The sliding window, default settings.
const win = byScenario.window ?? [];
const turns = win.filter((r) => r.kind === "turn");
check("the sliding window cuts first: Pi doesn't summarize in 30 turns", summaryTurns("window").length === 0, `summaries after turns ${JSON.stringify(summaryTurns("window"))}`);
check("window: every turn answered", allAnswered("window", 30) === "", allAnswered("window", 30));
// What the provider counts: messages, tool schemas and the reply's reservation (the stub counts all three).
const counted = (r) => r.promptTokens + (r.completionBudget ?? 0);
check("window: no request over the model's limit (messages, tools and the reply's reservation)", win.every((r) => r.kind !== "overflow") && turns.every((r) => counted(r) <= window), `over-window requests: ${win.filter((r) => r.kind === "overflow").length}; largest ${Math.max(...turns.map(counted))}`);
// Pi lowers a request's reply budget to what it thinks is left (window - its estimate - 4,096); a window that leaves
// the reply its room never sees a budget below the model's maxTokens (4,096 here).
const squeezed = turns.map((r, i) => ({ turn: i + 1, budget: r.completionBudget })).filter((r) => r.budget !== 4096);
check("window: every request leaves the reply its full budget", squeezed.length === 0, `reply budget cut on ${JSON.stringify(squeezed)}`);
const firstCut = turns.findIndex((r) => !r.userMarkers.includes("TURN-01"));
check("window: the oldest turns are left out once the conversation passes the ceiling", firstCut > 0 && turns.slice(0, firstCut).every((r) => r.userMarkers.length === turns.indexOf(r) + 1), `first request without TURN-01 is turn ${firstCut + 1}`);
const last = turns.at(-1);
check("window: the newest turns are always sent", Boolean(last) && ["TURN-30", "TURN-29", "TURN-19"].every((m) => last.userMarkers.includes(m)), `turn 30 carried ${JSON.stringify(last?.userMarkers ?? null)}`);
// Every request from the first cut on: under the 92% ceiling counting everything the provider counts, and above
// half the window (the window cuts toward its 70% floor, not further).
const afterCut = firstCut > 0 ? turns.slice(firstCut) : [];
const outOfBand = afterCut.filter((r) => counted(r) > 0.92 * window || counted(r) < 0.5 * window);
check("window: what is sent stays between the floor and the ceiling on every turn", afterCut.length > 0 && outOfBand.length === 0, `${outOfBand.length} of ${afterCut.length} requests out of band: ${JSON.stringify(outOfBand.slice(0, 3).map(counted))}`);
// 2. The full conversation stays in the transcript.
const entries = transcriptPath ? fs.readFileSync(transcriptPath, "utf8").trim().split("\n").map((line) => JSON.parse(line)) : [];
const userTurns = entries.filter((e) => e.role === "user").map((e) => String(e.text ?? "").slice(0, 7));
check("the transcript keeps every turn", userTurns.length === 30 && userTurns[0] === "TURN-01" && userTurns[29] === "TURN-30", `${userTurns.length} user entries`);
// 3. An oversized turn.
const big = byScenario.oversized ?? [];
const firstOverflow = big.findIndex((r) => r.kind === "overflow");
check("an oversized turn is refused by the model first (the window can't cut it)", firstOverflow !== -1 && big[firstOverflow].userMarkers.at(-1) === "TURN-11", `first over-window request: ${JSON.stringify(big[firstOverflow] ?? null).slice(0, 200)}`);
check("an oversized turn recovers: Pi's overflow recovery summarizes", firstOverflow !== -1 && big[firstOverflow + 1]?.kind === "summary", `after the refusal: ${JSON.stringify(big[firstOverflow + 1] ?? null).slice(0, 200)}`);
// The retry is sent the summaries (of turns 1 to 10 and of the oversized message itself: Pi cuts inside a turn
// bigger than keepRecentTokens), so the model answers from a summary of the paste, not the paste.
const retry = firstOverflow === -1 ? undefined : big.slice(firstOverflow + 1).find((r) => r.kind === "turn");
const ov = answers.oversized ?? [];
// Answered by the retry itself: not an error, and not a repeat of the previous reply (the gateway returns the last
// assistant text when a turn produced none).
check("an oversized turn recovers without a hard error: it and the next turn are answered", ov.length === 12 && ov.slice(0, 10).every((a) => a.text === `ACK TURN-${String(a.n).padStart(2, "0")}`) && Boolean(retry) && ov[10]?.text === retry.reply && ov[10]?.text !== "ACK TURN-10" && ov[11]?.text === "ACK TURN-12", JSON.stringify({ replies: ov.slice(10), retry: retry?.reply }));
check("an oversized turn's retry is sent the summary", retry?.kind === "turn" && retry.summarySentinels.length > 0 && Math.ceil(retry.chars / 4) <= window, `the retry: ${JSON.stringify(retry ?? null).slice(0, 200)}`);
// #517: the turn after it is still sent the summary (the resume cap used to drop the compaction).
const after = big.filter((r) => r.kind === "turn").at(-1);
check("the turn after an oversized one is still sent the summary", Boolean(after) && after.userMarkers.at(-1) === "TURN-12" && after.summarySentinels.length > 0, `turn 12 carried ${JSON.stringify(after ?? null).slice(0, 200)}`);
if (failed > 0) { console.log(`${failed} check(s) failed`); process.exit(1); }
NODE
echo "Long conversation smoke test passed."
