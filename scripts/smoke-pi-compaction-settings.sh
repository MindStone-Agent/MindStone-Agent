#!/usr/bin/env bash
# routing.pi.compaction takes effect on a turn (#507). Long conversations run through the real gateway turn
# path (pi-session route, /v1/chat/completions) on a stub model with a 128,000-token window; each turn is about
# 5,000 tokens, and the stub (scripts/stub-long-conversation.mjs) records what each request carried, answers
# Pi's summary requests, and refuses a request over the window as a real provider does.
#   (1 and 2 run in auto_compact mode: in sliding_window mode the window decides and Pi's threshold compaction
#   is off, #509.)
#   1. The default reserve floor (20,000) is in effect: Pi summarizes after the turn whose usage first passes
#      128,000 - 20,000 = 108,000 (turn 21), not at Pi's own default reserve of 16,384 (turn 22).
#   2. reserveTokens moves the compaction point: with 60,000, after the turn that first passes 68,000 (turn 13).
#   3. enabled: false with the sliding window (the default mode): no threshold compaction, and the window keeps
#      every request under the model's limit; the oldest turns are left out instead.
#   4. enabled: false without the sliding window (auto_compact): no threshold compaction, and when a request
#      goes over the limit Pi's overflow recovery summarizes and retries; every turn is answered.
#   5. The gateway's own compaction call (runner.compact, from an emergency handoff) uses the settings too:
#      with keepRecentTokens 10,000 its summary covers all but the last two turns (Pi's default keeps four).
#      The handoff fires when the gateway's own estimate of the conversation passes compactTargetPercent. With
#      each turn's text counted once (#508) that is about 5,000 tokens a turn here, so 13 turns reach about 53% of
#      the window, never the default 92%. The scenario sets the warning at 35% and the target at 40%: the handoff
#      fires after turn 10 (after turn 5 where a turn is still counted twice), well before Pi's own threshold
#      (turn 21).
# Each check prints "FAIL <name>" when it fails (scripts/smoke-pi-compaction-settings-mutation.sh reads them).
# Binds gateway port base+131; the stub picks a free port. Synthetic key only, no live model.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-pi-compaction-settings.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 131))"
cleanup() {
  for pid in ${gateway_pid:-} ${stub_pid:-}; do kill "${pid}" >/dev/null 2>&1 || true; done
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
cd "${PROJECT_ROOT}"
echo "== Pi compaction settings smoke test (#507) =="
[[ "${SMOKE_SKIP_BUILD:-}" == "1" ]] || npm run build:mindstone
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
DATA="${TEMP_RUNTIME}/mindstone"
BASE="http://127.0.0.1:${GATEWAY_PORT}"
WINDOW=128000
TURN_CHARS=20000
export STUB_LONG_RECORD="${TEMP_RUNTIME}/requests.jsonl"
: >"${STUB_LONG_RECORD}"
STUB_LONG_WINDOW="${WINDOW}" node "${PROJECT_ROOT}/scripts/stub-long-conversation.mjs" >"${TEMP_RUNTIME}/stub.json" &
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

# config <contextManagement JSON or null> <routing.pi.compaction JSON or null>
config() {
  CM="$1" PIC="$2" node -e '
const fs = require("fs"); const p = process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/mindstone/config.json";
const c = JSON.parse(fs.readFileSync(p, "utf8"));
c.gateway = { ...(c.gateway ?? {}), auth: { mode: "token", tokenEnv: "MS_SMOKE_TOKEN" }, http: { chatCompletions: { enabled: true } } };
c.routing = { mode: "pi-session", defaultAgentId: "default", defaultModel: "stub/stub-model", pi: { agentDir: process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/pi-agent" } };
const pic = JSON.parse(process.env.PIC); if (pic !== null) c.routing.pi.compaction = pic;
// The "Available to turn on" block (#462) lists the built-ins that are off on every turn; this smoke counts the turn
// compaction comes after, which depends on the prompt size, so the block is off here. smoke-skill-availability.sh checks it.
c.skills = { ...(c.skills ?? {}), listAvailable: false };
c.memory = { ...(c.memory ?? {}), autoRecall: false };
const cm = JSON.parse(process.env.CM); if (cm === null) delete c.contextManagement; else c.contextManagement = cm;
c.agents = { ...(c.agents ?? {}), default: { ...(c.agents?.default ?? { id: "default" }), defaultModel: "stub/stub-model" } };
fs.writeFileSync(p, JSON.stringify(c, null, 2));
'
}
config null null
env -i HOME="${HOME}" PATH="${PATH}" MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}" MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}" MS_SMOKE_TOKEN="pi-compaction-smoke-token" \
  ./scripts/start-gateway.sh >"${TEMP_RUNTIME}/gateway.log" 2>&1 &
gateway_pid=$!
for _ in $(seq 1 60); do curl -sf "${BASE}/health" >/dev/null 2>&1 && break; sleep 0.5; done
curl -sf "${BASE}/health" >/dev/null || { echo "the gateway didn't start:"; tail -20 "${TEMP_RUNTIME}/gateway.log"; exit 1; }

FILL="$(node -e 'const n=Number(process.argv[1]); const w="the quick brown fox jumps over the lazy dog and keeps running across the field "; let s=""; while (s.length<n) s+=w; process.stdout.write(s.slice(0,n));' "${TURN_CHARS}")"
export FILL
# turn <conversation> <n>: prints the reply text
turn() {
  local body
  body="$(MARK="$(printf 'TURN-%02d' "$2")" node -e 'process.stdout.write(JSON.stringify({model:"mindstone/default",messages:[{role:"user",content:process.env.MARK+" "+process.env.FILL}]}))')"
  curl -s -m 120 -X POST -H "Authorization: Bearer pi-compaction-smoke-token" -H 'content-type: application/json' \
    -H "x-mindstone-user-role: admin" -H "x-mindstone-user-id: smoke-owner" -H "x-mindstone-conversation-id: $1" \
    -d "${body}" "${BASE}/v1/chat/completions" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const b=JSON.parse(s);process.stdout.write(b.choices?.[0]?.message?.content ?? JSON.stringify(b).slice(0,300));}catch{process.stdout.write(s.slice(0,300));}})'
}
# scenario <name> <turns> <contextManagement JSON> <routing.pi.compaction JSON>
scenario() {
  config "$3" "$4"
  echo "{\"scenario\":\"$1\"}" >>"${STUB_LONG_RECORD}"
  for n in $(seq 1 "$2"); do
    printf '%s\t%s\t%s\n' "$1" "${n}" "$(turn "conv-$1" "${n}")" >>"${TEMP_RUNTIME}/replies.tsv"
  done
}
scenario floor 22 '{"mode":"auto_compact"}' null
scenario reserve 14 '{"mode":"auto_compact"}' '{"reserveTokens":60000}'
scenario off-window 30 null '{"enabled":false}'
scenario off-compact 30 '{"mode":"auto_compact"}' '{"enabled":false}'
scenario gateway-compact 13 '{"mode":"auto_compact","emergencyAutoHandoff":true,"checkpointWarningPercent":35,"compactTargetPercent":40}' '{"keepRecentTokens":10000}'

# The checks, read from what the stub was sent and what the gateway answered.
node - "${STUB_LONG_RECORD}" "${TEMP_RUNTIME}/replies.tsv" "${WINDOW}" <<'NODE'
const fs = require("fs");
const [records, replies, window] = [fs.readFileSync(process.argv[2], "utf8"), fs.readFileSync(process.argv[3], "utf8"), Number(process.argv[4])];
const byScenario = {};
let current = "";
for (const line of records.trim().split("\n")) {
  const record = JSON.parse(line);
  if (record.scenario) { current = record.scenario; byScenario[current] = []; continue; }
  byScenario[current].push(record);
}
const answers = {};
for (const line of replies.trim().split("\n")) {
  const [scenario, n, reply] = line.split("\t");
  (answers[scenario] ??= []).push({ n: Number(n), reply });
}
let failed = 0;
const check = (name, ok, detail) => {
  if (ok) console.log(`ok ${name}`);
  else { failed += 1; console.log(`FAIL ${name}: ${detail}`); }
};
// The turn a summary request followed: the number of turn requests answered before it.
const summaryTurns = (scenario) => {
  const out = []; let turns = 0;
  for (const r of byScenario[scenario] ?? []) {
    if (r.kind === "turn") turns += 1;
    if (r.kind === "summary") out.push(turns);
  }
  return out;
};
const allAnswered = (scenario, count) => {
  const list = answers[scenario] ?? [];
  const bad = list.filter((a) => a.reply !== `ACK TURN-${String(a.n).padStart(2, "0")}`);
  return list.length === count && bad.length === 0 ? "" : `${list.length} of ${count} replies; first wrong: ${JSON.stringify(bad[0] ?? null)}`;
};
const overWindow = (scenario) => (byScenario[scenario] ?? []).filter((r) => r.kind === "overflow").length;

// 1. The default floor: the first summary follows turn 21.
const floor = summaryTurns("floor");
check("the default reserve floor (20,000) is in effect", floor[0] === 21, `first summary after turn ${floor[0] ?? "none"}, expected 21 (22 is Pi's own 16,384)`);
check("floor: every turn answered, none over the window", allAnswered("floor", 22) === "" && overWindow("floor") === 0, `${allAnswered("floor", 22)} over-window requests: ${overWindow("floor")}`);
// 2. reserveTokens 60,000: the first summary follows turn 13.
const reserve = summaryTurns("reserve");
check("reserveTokens moves the compaction point", reserve[0] === 13, `first summary after turn ${reserve[0] ?? "none"}, expected 13`);
const afterSummary = (byScenario.reserve ?? []).filter((r) => r.kind === "turn")[13];
check("the summary is sent with the next turn", Boolean(afterSummary?.summarySentinels?.length) && !afterSummary.userMarkers.includes("TURN-01"), `turn 14 carried ${JSON.stringify(afterSummary ?? null)}`);
// 3. enabled: false with the sliding window.
check("enabled: false turns threshold compaction off (sliding window)", summaryTurns("off-window").length === 0, `summaries after turns ${JSON.stringify(summaryTurns("off-window"))}`);
check("enabled: false with the sliding window: every turn answered, none over the window", allAnswered("off-window", 30) === "" && overWindow("off-window") === 0, `${allAnswered("off-window", 30)} over-window requests: ${overWindow("off-window")}`);
const last = (byScenario["off-window"] ?? []).filter((r) => r.kind === "turn").at(-1);
check("enabled: false with the sliding window: the oldest turns are left out", Boolean(last) && !last.userMarkers.includes("TURN-01") && last.userMarkers.includes("TURN-30"), `turn 30 carried ${JSON.stringify(last?.userMarkers ?? null)}`);
check("enabled: false with the sliding window: every request fits the window", (byScenario["off-window"] ?? []).every((r) => r.kind !== "turn" || Math.ceil(r.chars / 4) <= window), "a request was over the window");
// 4. enabled: false without the sliding window: overflow recovery.
const offCompact = byScenario["off-compact"] ?? [];
const firstOverflow = offCompact.findIndex((r) => r.kind === "overflow");
const firstSummary = offCompact.findIndex((r) => r.kind === "summary");
check("enabled: false turns threshold compaction off (no sliding window)", firstSummary === -1 || (firstOverflow !== -1 && firstOverflow < firstSummary), `first summary at request ${firstSummary}, first over-window request at ${firstOverflow}`);
check("enabled: false keeps overflow recovery: a summary follows the over-window request", firstOverflow !== -1 && firstSummary === firstOverflow + 1, `first over-window request at ${firstOverflow}, first summary at ${firstSummary}`);
check("enabled: false keeps overflow recovery: every turn answered", allAnswered("off-compact", 30) === "", allAnswered("off-compact", 30));
// 5. The gateway's compaction: the first summary covers turns 1 to (turns before it - 2).
const gatewayCompact = byScenario["gateway-compact"] ?? [];
const gcIndex = gatewayCompact.findIndex((r) => r.kind === "summary");
const gcTurns = gatewayCompact.slice(0, gcIndex).filter((r) => r.kind === "turn").length;
const gcExpected = Array.from({ length: Math.max(0, gcTurns - 2) }, (_, i) => `TURN-${String(i + 1).padStart(2, "0")}`);
check("the gateway's compaction uses keepRecentTokens", gcIndex !== -1 && gcTurns > 2 && JSON.stringify(gatewayCompact[gcIndex].markers) === JSON.stringify(gcExpected), `summary after turn ${gcTurns} covered ${JSON.stringify(gatewayCompact[gcIndex]?.markers ?? null)}, expected ${JSON.stringify(gcExpected)}`);
if (failed > 0) { console.log(`${failed} check(s) failed`); process.exit(1); }
NODE
echo "Pi compaction settings smoke test passed."
