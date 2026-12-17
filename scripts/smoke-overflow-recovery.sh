#!/usr/bin/env bash
# Issue #642: a turn that fills the context window must not leave a conversation answering nothing.
# Loopback OpenAI-compatible stubs (scripts/stub-overflow-recovery.mjs) on one gateway, each a 128k-context model:
#   loop     sliding window cuts the old turn inside a long tool loop, before the provider's ceiling
#   recover  a turn outgrows the window; the turn-prefix summary fails; the no-model fallback cuts without a model
#            call, answers that turn and the next one, and the gateway logs the failure
#   current  the same with no earlier turn: only the current turn's oldest tool results can go
#   chunk    the summary span is too large for one summary request; summaries in parts let recovery succeed
#   scale    a provider counting 2x characters/4: the fallback sizes its drops to the provider's count
#   pruned   the same after the window has pruned every request, so only the ratio the window paired with what it
#            sent reads the provider's count: the fallback uses it and the first retry fits
#   refused  a provider counting 2x that refuses with an error and no usage: each further fallback cuts deeper
#   capped   a provider that refuses every request: three fallbacks, each at half the share, then recovery stops
#   big      a single 600,000-character user turn: the fallback shortens it instead of sending it again
# Direct checks (scripts/check-overflow-recovery.mjs) cover the near-zero length rule and the output cap, summary
# requests sized by the provider's count and split when one still overflows, tool call arguments shortened by the
# fallback with the system prompt and tools counted, the current turn's oldest rounds left out at a reply, and the
# window's provider ratio. Two vendored Pi tests cover a model switch on Pi's side. Last, no stub or gateway process
# may be left running.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-45800}"
GATEWAY_PORT="$((SMOKE_PORT_BASE + 145))"
TEMP_RUNTIME="$(mktemp -d)"
export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
# shellcheck source=scripts/env.sh
source "${SCRIPT_DIR}/env.sh"
GW_LOG="${TEMP_RUNTIME}/gateway.log"
TOOL_DIR="${TEMP_RUNTIME}/files"
LOOP_FILES="${TOOL_DIR}/loop"
BIG_FILES="${TOOL_DIR}/big"
mkdir -p "${LOOP_FILES}" "${BIG_FILES}"

STUB_PIDS=()
stop_processes() {
  for pid in "${STUB_PIDS[@]:-}"; do
    if [[ -n "${pid}" ]]; then kill "${pid}" 2>/dev/null || true; fi
  done
  if [[ -n "${GW_PID:-}" ]]; then kill "${GW_PID}" 2>/dev/null || true; fi
  wait 2>/dev/null || true
}
# Every stub has this run's directory on its command line (see start_stub), so a stub that outlived its kill shows up
# here; the gateway is checked by its pid. Prints the pids left, if any.
leftover_processes() {
  local left=""
  if command -v pgrep >/dev/null 2>&1; then
    left="$(pgrep -f "${TEMP_RUNTIME}" || true)"
  else
    left="$(ps -eo pid=,args= | grep -F "${TEMP_RUNTIME}" | grep -v grep | awk '{print $1}' || true)"
  fi
  if [[ -n "${GW_PID:-}" ]] && kill -0 "${GW_PID}" 2>/dev/null; then left="${left} ${GW_PID}"; fi
  echo "${left}" | tr -s ' \n' ' ' | sed 's/^ *//; s/ *$//'
}
cleanup() {
  stop_processes
  local left
  left="$(leftover_processes)"
  if [[ -n "${left}" ]]; then
    # shellcheck disable=SC2086
    kill -9 ${left} 2>/dev/null || true
  fi
  if [[ -n "${OVERFLOW_RECOVERY_KEEP:-}" ]]; then
    mkdir -p "${OVERFLOW_RECOVERY_KEEP}"
    cp -R "${TEMP_RUNTIME}/." "${OVERFLOW_RECOVERY_KEEP}/" 2>/dev/null || true
  fi
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
fatal() {
  echo "FATAL: $*" >&2
  echo "--- gateway log (last 80 lines) ---" >&2
  tail -80 "${GW_LOG}" 2>/dev/null >&2 || true
  exit 1
}
FAILURES=0
check() {
  local label="$1"
  shift
  if "$@"; then echo "ok - ${label}"; else echo "FAIL ${label}"; FAILURES=$((FAILURES + 1)); fi
}

# 4 files of 20k chars (5k tokens each at chars/4) for the sliding-window tool loop, and
# 14 files of 48k chars (12k tokens each) for the recovery cases.
node -e '
const fs = require("fs");
const unit = "the quick brown fox jumps over the lazy dog 0123456789. ";
const fill = (n) => { let s = ""; while (s.length < n) s += unit; return s.slice(0, n); };
for (let i = 0; i < 4; i++) fs.writeFileSync(process.argv[1] + "/chunk-" + i + ".txt", fill(20000));
for (let i = 0; i < 14; i++) fs.writeFileSync(process.argv[2] + "/chunk-" + i + ".txt", fill(48000));
' "${LOOP_FILES}" "${BIG_FILES}"

# Starts one stub in this shell (not a $(...) subshell, which would lose its pid and leave it running) and sets
# STUB_PORT. The run's directory is passed as an argument the stub ignores, so leftover_processes can find it.
start_stub() {
  local name="$1"
  shift
  local ready="${TEMP_RUNTIME}/${name}.port"
  env STUB_RECORD="${TEMP_RUNTIME}/${name}.jsonl" STUB_WINDOW=128000 "$@" \
    node "${SCRIPT_DIR}/stub-overflow-recovery.mjs" "${TEMP_RUNTIME}/${name}" > "${ready}.out" 2> "${TEMP_RUNTIME}/${name}.stub.err" &
  STUB_PIDS+=("$!")
  STUB_PORT=""
  for _ in $(seq 1 100); do
    if [[ -s "${ready}.out" ]]; then
      STUB_PORT="$(node -e 'try{process.stdout.write(String(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8").trim()).port))}catch{}' "${ready}.out" 2>/dev/null || true)"
      [[ -n "${STUB_PORT}" ]] && break
    fi
    sleep 0.1
  done
  [[ -n "${STUB_PORT}" ]] || fatal "${name} stub did not start"
}

start_stub loop STUB_TOKEN_RATIO=2 STUB_TOOL_CALLS=4 STUB_TOOL_DIR="${LOOP_FILES}"; LOOP_STUB="${STUB_PORT}"
start_stub recover STUB_TOKEN_RATIO=1 STUB_TOOL_CALLS=14 STUB_TOOL_DIR="${BIG_FILES}" STUB_SUMMARY_FAIL=1; RECOVER_STUB="${STUB_PORT}"
start_stub chunk STUB_TOKEN_RATIO=1 STUB_TOOL_CALLS=14 STUB_TOOL_DIR="${BIG_FILES}" STUB_SUMMARY_PROMPT_MAX=73000; CHUNK_STUB="${STUB_PORT}"
start_stub scale STUB_TOKEN_RATIO=2 STUB_TOOL_CALLS=1 STUB_TOOL_DIR="${BIG_FILES}" STUB_SUMMARY_FAIL=1; SCALE_STUB="${STUB_PORT}"
start_stub pruned STUB_TOKEN_RATIO=2 STUB_TOOL_CALLS=14 STUB_TOOL_DIR="${BIG_FILES}" STUB_SUMMARY_FAIL=1; PRUNED_STUB="${STUB_PORT}"
start_stub big STUB_TOKEN_RATIO=1 STUB_TOOL_CALLS=0 STUB_SUMMARY_FAIL=1; BIG_STUB="${STUB_PORT}"
start_stub refused STUB_TOKEN_RATIO=2 STUB_TOOL_CALLS=0 STUB_SUMMARY_FAIL=1 STUB_OVERFLOW_ERROR=1; REFUSED_STUB="${STUB_PORT}"
# A window of 1 token: every turn request is refused as over the window, with no usage.
start_stub capped STUB_TOKEN_RATIO=1 STUB_TOOL_CALLS=0 STUB_SUMMARY_FAIL=1 STUB_OVERFLOW_ERROR=1 STUB_WINDOW=1; CAPPED_STUB="${STUB_PORT}"

export MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}"
cd "${PROJECT_ROOT}"
if [[ "${SMOKE_SKIP_BUILD:-0}" != "1" ]]; then
  # The gateway loads Pi's built dist, so a clean checkout needs Pi built from the source too.
  npm run build:pi >/dev/null
  npm run build:mindstone >/dev/null
fi
./scripts/init-runtime.sh >"${TEMP_RUNTIME}/init.log"
DATA="${TEMP_RUNTIME}/mindstone"

LOOP_URL="http://127.0.0.1:${LOOP_STUB}/v1" RECOVER_URL="http://127.0.0.1:${RECOVER_STUB}/v1" CHUNK_URL="http://127.0.0.1:${CHUNK_STUB}/v1" SCALE_URL="http://127.0.0.1:${SCALE_STUB}/v1" PRUNED_URL="http://127.0.0.1:${PRUNED_STUB}/v1" CAPPED_URL="http://127.0.0.1:${CAPPED_STUB}/v1" BIG_URL="http://127.0.0.1:${BIG_STUB}/v1" REFUSED_URL="http://127.0.0.1:${REFUSED_STUB}/v1" \
MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" npx tsx <<'TS'
import { upsertIsolatedProvider } from "./packages/mindstone-core/src/index.ts";
const agentDir = `${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/pi-agent`;
for (const [id, url, model] of [
  ["loop", process.env.LOOP_URL!, "loop-model"],
  ["recover", process.env.RECOVER_URL!, "recover-model"],
  ["chunk", process.env.CHUNK_URL!, "chunk-model"],
  ["scale", process.env.SCALE_URL!, "scale-model"],
  ["pruned", process.env.PRUNED_URL!, "pruned-model"],
  ["capped", process.env.CAPPED_URL!, "capped-model"],
  ["big", process.env.BIG_URL!, "big-model"],
  ["refused", process.env.REFUSED_URL!, "refused-model"],
] as const) {
  const result = upsertIsolatedProvider(agentDir, id, { name: id, baseUrl: url, api: "openai-completions", apiKey: `${id}-synthetic-key`, models: [{ id: model, contextWindow: 128000, maxTokens: 4096 }] as never });
  if (!result.wrote) throw new Error(`registering ${id} failed: ${result.error ?? "unknown"}`);
}
TS

node -e '
const fs = require("fs");
const p = process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/mindstone/config.json";
const c = JSON.parse(fs.readFileSync(p, "utf8"));
c.gateway = { ...(c.gateway ?? {}), auth: { mode: "token", tokenEnv: "MS_SMOKE_TOKEN" }, http: { chatCompletions: { enabled: true } } };
c.routing = {
  mode: "pi-session",
  defaultAgentId: "default",
  defaultModel: "loop/loop-model",
  pi: {
    agentDir: process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/pi-agent",
    gatewayBuiltinTools: ["read"],
  },
};
const dir = process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/mindstone/agents/default";
fs.mkdirSync(dir, { recursive: true });
fs.writeFileSync(dir + "/IDENTITY.md", "# Identity\n\nThe default agent keeps answers short.\n");
fs.writeFileSync(dir + "/USER.md", "# User\n\nThe owner asks for short answers.\n");
c.agents = { ...(c.agents ?? {}), default: { ...(c.agents?.default ?? { id: "default" }), id: "default", defaultModel: "loop/loop-model", identityPath: dir + "/IDENTITY.md", userPath: dir + "/USER.md" } };
c.contextManagement = { mode: "sliding_window", minRecentMessages: 4 };
fs.writeFileSync(p, JSON.stringify(c, null, 2));
'

env -i HOME="${HOME}" PATH="${PATH}" MINDSTONE_AGENT_RUNTIME_DIR="${TEMP_RUNTIME}" MINDSTONE_AGENT_GATEWAY_PORT="${GATEWAY_PORT}" MS_SMOKE_TOKEN="overflow-recovery-smoke-token" \
  ./scripts/start-gateway.sh > "${GW_LOG}" 2>&1 &
GW_PID=$!

BASE="http://127.0.0.1:${GATEWAY_PORT}"
ready=0
for _ in $(seq 1 150); do
  if curl -fsS -H "Authorization: Bearer overflow-recovery-smoke-token" "${BASE}/health" >/dev/null 2>&1; then
    ready=1
    break
  fi
  if ! kill -0 "${GW_PID}" 2>/dev/null; then break; fi
  sleep 0.2
done
if [[ "${ready}" != "1" ]]; then fatal "gateway did not start"; fi

turn() {
  local scenario="$1" marker="$2" model="$3" chars="$4" loop="${5:-}"
  local before
  before="$(wc -l < "${GW_LOG}")"
  MODEL="${model}" node -e '
const fs = require("fs");
const [out, marker, charsArg, loop] = process.argv.slice(1);
const n = Number(charsArg);
const unit = "overflow smoke context filler line 0123456789 abcdefghijklmnopqrstuvwxyz. ";
let fill = "";
while (fill.length < n) fill += unit;
fill = fill.slice(0, n);
fs.writeFileSync(out, JSON.stringify({ model: process.env.MODEL, messages: [{ role: "user", content: marker + (loop ? " LOOP" : "") + (fill ? " " + fill : "") }] }));
' "${TEMP_RUNTIME}/${scenario}-${marker}.body.json" "${marker}" "${chars}" "${loop}"
  local response
  response="$(curl -sS --max-time 180 -X POST "${BASE}/v1/chat/completions" \
    -H "Authorization: Bearer overflow-recovery-smoke-token" -H "content-type: application/json" \
    -H "x-mindstone-user-role: admin" -H "x-mindstone-user-id: smoke-owner" \
    -H "x-mindstone-conversation-id: conv-overflow-${scenario}" \
    --data-binary "@${TEMP_RUNTIME}/${scenario}-${marker}.body.json" 2>/dev/null || true)"
  local reply
  reply="$(node -e '
let s = "";
process.stdin.on("data", (d) => (s += d)).on("end", () => {
  try {
    const b = JSON.parse(s);
    process.stdout.write(b.choices?.[0]?.message?.content ?? JSON.stringify(b).slice(0, 400));
  } catch {
    process.stdout.write(s.slice(0, 400));
  }
});
' <<<"${response}")"
  local after
  after="$(wc -l < "${GW_LOG}")"
  if [[ "${after}" -gt "${before}" ]]; then
    sed -n "$((before + 1)),${after}p" "${GW_LOG}" >> "${TEMP_RUNTIME}/${scenario}.log"
    sed -n "$((before + 1)),${after}p" "${GW_LOG}" | grep -E "\[window\]" >> "${TEMP_RUNTIME}/${scenario}-cuts.log" || true
  fi
  printf '%s\t%s\t%s\n' "${marker}" "${model}" "${reply}" >> "${TEMP_RUNTIME}/${scenario}-replies.tsv"
}

# The gateway's fallback log line, parsed: the last one in a scenario's log, or null.
FALLBACK_LOG_JS='
const fallbackLog = (log) => {
  const lines = log.split("\n").filter((line) => /context overflow recovery failed: .*no-model fallback/.test(line));
  const line = lines.at(-1);
  if (!line) return null;
  const n = (re) => Number((line.match(re) ?? [])[1] ?? NaN);
  return { line, count: lines.length, dropped: n(/dropped (\d+) earlier messages/), currentTurn: n(/left out (\d+) messages of the current turn/), replaced: n(/replaced (\d+) tool results/), shortened: n(/shortened (\d+) messages/) };
};
'

# 1. Direct checks against the built Pi.
check "a length stop with one output token at a full window counts as overflow" node scripts/check-overflow-recovery.mjs near-zero-length
check "a length stop that used its whole output limit is not overflow" node scripts/check-overflow-recovery.mjs output-cap
check "summary requests are sized by the provider's count and leave room for the summary" node scripts/check-overflow-recovery.mjs summary-scale
check "a summary part the provider reports as overflowing is split and sent again" node scripts/check-overflow-recovery.mjs summary-split
check "the fallback shortens oversized tool call arguments to fit" node scripts/check-overflow-recovery.mjs tool-arguments
check "current-turn-cut: a turn of small tool rounds is cut at a reply, leaving out its oldest rounds with no orphaned tool result" node scripts/check-overflow-recovery.mjs current-turn-cut

# 2. Sliding window cuts inside the tool loop when the provider counts more than chars/4.
turn loop TURN-01 loop/loop-model 160000
turn loop TURN-02 loop/loop-model 0 loop
turn loop TURN-03 loop/loop-model 0
check "loop: the window cuts a growing tool loop before the provider ceiling and the next turn stays under the window" \
  node -e '
const fs = require("fs");
const replies = fs.readFileSync(process.argv[1], "utf8").trim().split("\n").map((line) => line.split("\t"));
const reply = Object.fromEntries(replies.map(([marker, _model, text]) => [marker, text]));
if (!/ACK TURN-01/.test(reply["TURN-01"] ?? "")) { console.error("loop prime turn answered: " + (reply["TURN-01"] ?? "")); process.exit(1); }
if (!/ACK TURN-02/.test(reply["TURN-02"] ?? "")) { console.error("loop tool turn answered: " + (reply["TURN-02"] ?? "")); process.exit(1); }
if (!/ACK TURN-03/.test(reply["TURN-03"] ?? "")) { console.error("loop next turn answered: " + (reply["TURN-03"] ?? "")); process.exit(1); }
if (!fs.statSync(process.argv[3]).size) { console.error("loop: the window did not cut during the tool loop"); process.exit(1); }
const rows = fs.readFileSync(process.argv[2], "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line));
const overflow = rows.filter((r) => r.kind === "overflow-length");
if (overflow.length !== 0) { console.error("loop: provider returned a near-window length stop " + JSON.stringify(overflow)); process.exit(1); }
const lastTurn = rows.filter((r) => r.marker === "TURN-02").at(-1);
if (!lastTurn || lastTurn.finishReason !== "stop" || !/ACK TURN-02/.test(lastTurn.reply)) { console.error("loop: turn 2 did not answer after the cuts"); process.exit(1); }
const next = rows.filter((r) => r.marker === "TURN-03").at(-1);
if (!next || next.promptTokens >= 128000) { console.error("loop: next turn prompt was not under the window: " + JSON.stringify(next)); process.exit(1); }
' "${TEMP_RUNTIME}/loop-replies.tsv" "${TEMP_RUNTIME}/loop.jsonl" "${TEMP_RUNTIME}/loop-cuts.log"

# 3. A failed summary falls back without a model call, answers this turn and the next, and is logged.
turn recover TURN-01 recover/recover-model 200000
turn recover TURN-02 recover/recover-model 0 loop
turn recover TURN-03 recover/recover-model 0
check "recover: failed summary falls back without a model call, answers both turns under the window, and is logged by the gateway" \
  node -e "${FALLBACK_LOG_JS}"'
const fs = require("fs");
const replies = fs.readFileSync(process.argv[1], "utf8").trim().split("\n").map((line) => line.split("\t"));
const reply = Object.fromEntries(replies.map(([marker, _model, text]) => [marker, text]));
if (!/ACK TURN-01/.test(reply["TURN-01"] ?? "")) { console.error("recover prime turn answered: " + (reply["TURN-01"] ?? "")); process.exit(1); }
if (!/ACK TURN-02/.test(reply["TURN-02"] ?? "")) { console.error("recover overflow turn answered: " + (reply["TURN-02"] ?? "")); process.exit(1); }
if (!/ACK TURN-03/.test(reply["TURN-03"] ?? "")) { console.error("recover next turn answered: " + (reply["TURN-03"] ?? "")); process.exit(1); }
const log = fs.readFileSync(process.argv[3], "utf8");
const fb = fallbackLog(log);
if (!fb || !(fb.dropped + fb.replaced + fb.shortened + fb.currentTurn > 0)) {
  console.error("recover: gateway log did not report the failed recovery and what the fallback cut: " + JSON.stringify(fb));
  process.exit(1);
}
const rows = fs.readFileSync(process.argv[2], "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line));
if (!rows.some((r) => r.kind === "overflow-length" && r.marker === "TURN-02")) { console.error("recover: the stub never returned a near-window length stop"); process.exit(1); }
if (!rows.some((r) => r.summaryFailure)) { console.error("recover: no summary request failed"); process.exit(1); }
const answered = rows.filter((r) => r.marker === "TURN-02" && r.kind === "turn" && /ACK TURN-02/.test(r.reply));
if (answered.length === 0) { console.error("recover: turn 2 was not retried with a normal answer"); process.exit(1); }
const retry = answered.at(-1);
if (retry.promptTokens >= 128000) { console.error("recover: retry prompt was still over the window: " + retry.promptTokens); process.exit(1); }
const next = rows.filter((r) => r.marker === "TURN-03").at(-1);
if (!next || next.promptTokens >= 128000) { console.error("recover: next turn prompt was still over the window: " + JSON.stringify(next)); process.exit(1); }
' "${TEMP_RUNTIME}/recover-replies.tsv" "${TEMP_RUNTIME}/recover.jsonl" "${TEMP_RUNTIME}/recover.log"

# 3b. The same with no earlier turn to drop: only the current turn's oldest tool results can go.
turn current TURN-40 recover/recover-model 0 loop
turn current TURN-41 recover/recover-model 0
check "current: with no earlier turn, the fallback replaces the current turn's oldest tool results and both turns answer under the window" \
  node -e "${FALLBACK_LOG_JS}"'
const fs = require("fs");
const replies = fs.readFileSync(process.argv[1], "utf8").trim().split("\n").map((line) => line.split("\t"));
const reply = Object.fromEntries(replies.map(([marker, _model, text]) => [marker, text]));
if (!/ACK TURN-40/.test(reply["TURN-40"] ?? "")) { console.error("current overflow turn answered: " + (reply["TURN-40"] ?? "")); process.exit(1); }
if (!/ACK TURN-41/.test(reply["TURN-41"] ?? "")) { console.error("current next turn answered: " + (reply["TURN-41"] ?? "")); process.exit(1); }
const fb = fallbackLog(fs.readFileSync(process.argv[3], "utf8"));
if (!fb || fb.dropped !== 0 || !(fb.replaced > 0)) { console.error("current: expected no earlier messages dropped and tool results replaced: " + JSON.stringify(fb)); process.exit(1); }
const rows = fs.readFileSync(process.argv[2], "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line));
if (!rows.some((r) => r.kind === "overflow-length" && r.marker === "TURN-40")) { console.error("current: the stub never returned a near-window length stop"); process.exit(1); }
const answered = rows.filter((r) => r.marker === "TURN-40" && r.kind === "turn" && /ACK TURN-40/.test(r.reply));
if (answered.length === 0 || answered.at(-1).promptTokens >= 128000) { console.error("current: turn 40 was not answered under the window: " + JSON.stringify(answered.at(-1))); process.exit(1); }
const next = rows.filter((r) => r.marker === "TURN-41").at(-1);
if (!next || next.promptTokens >= 128000) { console.error("current: next turn prompt was not under the window: " + JSON.stringify(next)); process.exit(1); }
' "${TEMP_RUNTIME}/current-replies.tsv" "${TEMP_RUNTIME}/recover.jsonl" "${TEMP_RUNTIME}/current.log"

# 4. A summary span too large for one request is summarized in parts.
turn chunk TURN-01 chunk/chunk-model 360000
turn chunk TURN-02 chunk/chunk-model 0 loop
turn chunk TURN-03 chunk/chunk-model 0
check "chunk: a large summary span is sent in parts and recovery uses the summary" \
  node -e '
const fs = require("fs");
const replies = fs.readFileSync(process.argv[1], "utf8").trim().split("\n").map((line) => line.split("\t"));
const reply = Object.fromEntries(replies.map(([marker, _model, text]) => [marker, text]));
if (!/ACK TURN-01/.test(reply["TURN-01"] ?? "")) { console.error("chunk prime turn answered: " + (reply["TURN-01"] ?? "")); process.exit(1); }
if (!/ACK TURN-02/.test(reply["TURN-02"] ?? "")) { console.error("chunk overflow turn answered: " + (reply["TURN-02"] ?? "")); process.exit(1); }
if (!/ACK TURN-03/.test(reply["TURN-03"] ?? "")) { console.error("chunk next turn answered: " + (reply["TURN-03"] ?? "")); process.exit(1); }
const log = fs.readFileSync(process.argv[3], "utf8");
if (/no-model fallback/.test(log)) { console.error("chunk: recovery fell back after chunked summaries"); process.exit(1); }
const rows = fs.readFileSync(process.argv[2], "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line));
const summaries = rows.filter((r) => r.kind === "summary" || r.summaryFailure);
if (summaries.length < 2) { console.error("chunk: expected more than one summary request, got " + summaries.length); process.exit(1); }
if (summaries.some((r) => r.summaryFailure)) { console.error("chunk: a summary request failed: " + JSON.stringify(summaries.filter((r) => r.summaryFailure))); process.exit(1); }
if (summaries.some((r) => r.promptTokens > 73000)) { console.error("chunk: a summary request was over the stub limit"); process.exit(1); }
if (!rows.some((r) => r.kind === "overflow-length" && r.marker === "TURN-02")) { console.error("chunk: the stub never returned a near-window length stop"); process.exit(1); }
const answered = rows.filter((r) => r.marker === "TURN-02" && r.kind === "turn" && /ACK TURN-02/.test(r.reply));
if (answered.length === 0) { console.error("chunk: turn 2 did not answer from the summary"); process.exit(1); }
if (!answered.at(-1).summarySentinels.length) { console.error("chunk: the retry did not carry the summary"); process.exit(1); }
const next = rows.filter((r) => r.marker === "TURN-03").at(-1);
if (!next || next.promptTokens >= 128000) { console.error("chunk: next turn prompt was over the window: " + JSON.stringify(next)); process.exit(1); }
' "${TEMP_RUNTIME}/chunk-replies.tsv" "${TEMP_RUNTIME}/chunk.jsonl" "${TEMP_RUNTIME}/chunk.log"

# 5. A provider counting more than characters/4: the fallback must drop according to the provider count,
# not leave a chars/4-sized context unchanged and over the provider window.
turn scale TURN-01 scale/scale-model 100000
turn scale TURN-02 scale/scale-model 80000 loop
check "scale: a failed-summary fallback sized by the provider count drops history and answers under the window" \
  node -e "${FALLBACK_LOG_JS}"'
const fs = require("fs");
const replies = fs.readFileSync(process.argv[1], "utf8").trim().split("\n").map((line) => line.split("\t"));
const reply = Object.fromEntries(replies.map(([marker, _model, text]) => [marker, text]));
if (!/ACK TURN-01/.test(reply["TURN-01"] ?? "")) { console.error("scale prime turn answered: " + (reply["TURN-01"] ?? "")); process.exit(1); }
if (!/ACK TURN-02/.test(reply["TURN-02"] ?? "")) { console.error("scale overflow turn answered: " + (reply["TURN-02"] ?? "")); process.exit(1); }
const log = fs.readFileSync(process.argv[3], "utf8");
const fb = fallbackLog(log);
if (!fb || !(fb.dropped > 0)) {
  console.error("scale: fallback did not report dropping history: " + JSON.stringify(fb));
  process.exit(1);
}
// Sized by the provider count, one fallback is enough: the retry after it must not overflow again.
if (fb.count !== 1) { console.error("scale: expected one fallback sized by the provider count, got " + fb.count); process.exit(1); }
const rows = fs.readFileSync(process.argv[2], "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line));
const overflow = rows.filter((r) => r.kind === "overflow-length" && r.marker === "TURN-02");
if (overflow.length !== 1) { console.error("scale: expected exactly one near-window length stop, got " + overflow.length); process.exit(1); }
const failed = rows.filter((r) => r.kind === "summary" && r.summaryFailure);
if (failed.length === 0) { console.error("scale: no summary request failed"); process.exit(1); }
const turns = rows.filter((r) => r.marker === "TURN-02" && r.kind === "turn");
if (turns.length === 0 || !/ACK TURN-02/.test(turns.at(-1).reply)) { console.error("scale: overflow turn never got a normal answer"); process.exit(1); }
if (turns.at(-1).promptTokens >= 128000) { console.error("scale: replayed overflow turn was still over the window: " + JSON.stringify(turns.at(-1))); process.exit(1); }
' "${TEMP_RUNTIME}/scale-replies.tsv" "${TEMP_RUNTIME}/scale.jsonl" "${TEMP_RUNTIME}/scale.log"

# 5b. The same 2x provider after the window has pruned every request: Pi's own pairing of each reply with the stored
# conversation reads below 1 here, so the fallback must use the ratio the window paired with what it actually sent.
# Twelve turns of 40,000 characters: from the fifth on, the window cuts every request.
for n in 01 02 03 04 05 06 07 08 09 10 11 12; do turn pruned "TURN-${n}" pruned/pruned-model 40000; done
turn pruned TURN-13 pruned/pruned-model 0 loop
turn pruned TURN-14 pruned/pruned-model 0
check "pruned-scale: after the window has pruned every request, the fallback is sized by the provider's ratio for what was sent and the first retry fits" \
  node -e "${FALLBACK_LOG_JS}"'
const fs = require("fs");
const replies = fs.readFileSync(process.argv[1], "utf8").trim().split("\n").map((line) => line.split("\t"));
const reply = Object.fromEntries(replies.map(([marker, _model, text]) => [marker, text]));
for (let i = 1; i <= 14; i += 1) {
  const marker = `TURN-${String(i).padStart(2, "0")}`;
  if (!new RegExp(`ACK ${marker}`).test(reply[marker] ?? "")) { console.error(`pruned: ${marker} answered: ` + (reply[marker] ?? "")); process.exit(1); }
}
const cuts = fs.readFileSync(process.argv[4], "utf8").trim().split("\n").filter(Boolean);
if (cuts.length < 8) { console.error("pruned: the window cut only " + cuts.length + " requests, so it had not pruned the conversation"); process.exit(1); }
const fb = fallbackLog(fs.readFileSync(process.argv[3], "utf8"));
if (!fb) { console.error("pruned: no fallback was logged"); process.exit(1); }
const scale = Number((fb.line.match(/provider scale (\d+\.\d+)/) ?? [])[1] ?? NaN);
if (fb.count !== 1) { console.error("pruned: expected one fallback sized by the provider count, got " + fb.count + " (scale " + scale + ")"); process.exit(1); }
if (!(scale >= 1.8)) { console.error("pruned: the fallback used provider scale " + scale + " for a provider counting 2x"); process.exit(1); }
const rows = fs.readFileSync(process.argv[2], "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line));
if (rows.some((r) => r.kind === "overflow-length" && r.marker !== "TURN-13")) { console.error("pruned: a turn before the tool loop overflowed, so the window was not keeping it under the provider limit"); process.exit(1); }
const first = rows.findIndex((r) => r.kind === "overflow-length" && r.marker === "TURN-13");
if (first < 0) { console.error("pruned: the stub never returned a near-window length stop for the tool loop"); process.exit(1); }
const retry = rows.slice(first + 1).find((r) => r.marker === "TURN-13" && r.kind !== "summary");
if (!retry || retry.kind !== "turn" || !/ACK TURN-13/.test(retry.reply) || retry.promptTokens >= 128000) { console.error("pruned: the first retry after the fallback did not fit: " + JSON.stringify(retry && { kind: retry.kind, promptTokens: retry.promptTokens })); process.exit(1); }
const next = rows.filter((r) => r.marker === "TURN-14").at(-1);
if (!next || next.promptTokens >= 128000) { console.error("pruned: next turn prompt was not under the window: " + JSON.stringify(next)); process.exit(1); }
' "${TEMP_RUNTIME}/pruned-replies.tsv" "${TEMP_RUNTIME}/pruned.jsonl" "${TEMP_RUNTIME}/pruned.log" "${TEMP_RUNTIME}/pruned-cuts.log"

# 6. A single oversized user turn: no older turn to drop, so the fallback must shorten the message itself.
turn big TURN-70 big/big-model 600000
turn big TURN-71 big/big-model 0
check "big: a 600,000-character user turn is shortened by the fallback and both turns answer under the window" \
  node -e "${FALLBACK_LOG_JS}"'
const fs = require("fs");
const replies = fs.readFileSync(process.argv[1], "utf8").trim().split("\n").map((line) => line.split("\t"));
const reply = Object.fromEntries(replies.map(([marker, _model, text]) => [marker, text]));
if (!/ACK TURN-70/.test(reply["TURN-70"] ?? "")) { console.error("big oversized turn answered: " + (reply["TURN-70"] ?? "")); process.exit(1); }
if (!/ACK TURN-71/.test(reply["TURN-71"] ?? "")) { console.error("big next turn answered: " + (reply["TURN-71"] ?? "")); process.exit(1); }
const log = fs.readFileSync(process.argv[3], "utf8");
const fb = fallbackLog(log);
if (!fb || !(fb.shortened > 0)) {
  console.error("big: fallback did not report shortened messages: " + JSON.stringify(fb));
  process.exit(1);
}
const rows = fs.readFileSync(process.argv[2], "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line));
if (!rows.some((r) => r.kind === "overflow-length" && r.marker === "TURN-70")) { console.error("big: the stub never returned a near-window length stop"); process.exit(1); }
const turns = rows.filter((r) => r.marker === "TURN-70" && r.kind === "turn");
if (turns.length === 0 || !/ACK TURN-70/.test(turns.at(-1).reply)) { console.error("big: oversized turn never got a normal answer"); process.exit(1); }
if (turns.at(-1).promptTokens >= 128000) { console.error("big: oversized turn replayed over the window: " + JSON.stringify(turns.at(-1))); process.exit(1); }
const next = rows.filter((r) => r.marker === "TURN-71").at(-1);
if (!next || next.promptTokens >= 128000) { console.error("big: next turn prompt was over the window: " + JSON.stringify(next)); process.exit(1); }
' "${TEMP_RUNTIME}/big-replies.tsv" "${TEMP_RUNTIME}/big.jsonl" "${TEMP_RUNTIME}/big.log"

# 6b. A provider counting 2x that refuses an over-window request with an error and no usage: the first fallback,
# sized by characters/4, still overflows, so the next one must cut deeper until the turn answers.
turn refused TURN-60 refused/refused-model 400000
turn refused TURN-61 refused/refused-model 0
check "refused: an overflow refused with no usage is cut deeper on each retry until the turn answers under the window" \
  node -e "${FALLBACK_LOG_JS}"'
const fs = require("fs");
const replies = fs.readFileSync(process.argv[1], "utf8").trim().split("\n").map((line) => line.split("\t"));
const reply = Object.fromEntries(replies.map(([marker, _model, text]) => [marker, text]));
if (!/ACK TURN-60/.test(reply["TURN-60"] ?? "")) { console.error("refused oversized turn answered: " + (reply["TURN-60"] ?? "")); process.exit(1); }
if (!/ACK TURN-61/.test(reply["TURN-61"] ?? "")) { console.error("refused next turn answered: " + (reply["TURN-61"] ?? "")); process.exit(1); }
const fb = fallbackLog(fs.readFileSync(process.argv[3], "utf8"));
if (!fb || !(fb.shortened > 0)) { console.error("refused: the fallback did not report shortening the turn: " + JSON.stringify(fb)); process.exit(1); }
const rows = fs.readFileSync(process.argv[2], "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line));
if (!rows.some((r) => r.kind === "overflow-error" && r.marker === "TURN-60")) { console.error("refused: the stub never refused the oversized turn"); process.exit(1); }
const answered = rows.filter((r) => r.marker === "TURN-60" && r.kind === "turn" && /ACK TURN-60/.test(r.reply));
if (answered.length === 0 || answered.at(-1).promptTokens > 128000) { console.error("refused: turn 60 was not answered under the window"); process.exit(1); }
const next = rows.filter((r) => r.marker === "TURN-61").at(-1);
if (!next || next.promptTokens > 128000) { console.error("refused: next turn prompt was over the window: " + JSON.stringify(next)); process.exit(1); }
' "${TEMP_RUNTIME}/refused-replies.tsv" "${TEMP_RUNTIME}/refused.jsonl" "${TEMP_RUNTIME}/refused.log"

# 6c. A provider that refuses every request: recovery applies three fallbacks, each at half the share of the one before
# (0.6, 0.3, then 0.15 of the window), then stops and says recovery failed, rather than retrying for ever.
turn capped TURN-80 capped/capped-model 600000
check "capped: a provider that refuses every retry gets three fallbacks, each at half the share, then recovery stops and says so" \
  node -e '
const fs = require("fs");
const log = fs.readFileSync(process.argv[2], "utf8");
const lines = log.split("\n").filter((line) => /context overflow recovery failed: .*no-model fallback/.test(line));
const targets = lines.map((line) => Number((line.match(/for a target of (\d+)/) ?? [])[1] ?? NaN));
if (JSON.stringify(targets) !== JSON.stringify([76800, 38400, 19200])) { console.error("capped: expected three fallbacks with targets 76800, 38400 and 19200, got " + JSON.stringify(targets)); process.exit(1); }
if (!/context overflow recovery failed: Context overflow recovery failed after compacting and retrying, including 3 cuts without a model call/.test(log)) { console.error("capped: the gateway did not log that recovery stopped"); process.exit(1); }
const rows = fs.readFileSync(process.argv[1], "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line));
const refused = rows.filter((r) => r.kind === "overflow-error" && r.marker === "TURN-80").length;
if (refused !== 4) { console.error("capped: expected the turn and three retries to be refused, got " + refused + " refusals"); process.exit(1); }
' "${TEMP_RUNTIME}/capped.jsonl" "${TEMP_RUNTIME}/capped.log"

# 7. The window's count: the provider's own ratio is a floor under the margin, and is never taken from a stale reply.
check "window: the provider's own ratio is a floor under the window count, and a reply kept across a compaction and a retry does not inflate it" \
  node scripts/check-overflow-recovery.mjs window-ratio

# 7b. Pi's side of a model switch: the scale an extension reported for the old model, and the old model's replies on
# the branch, size neither a summary nor a fallback for the new one. Two vendored Pi tests (faux provider, no network)
# drive a session through the switch; both must run and pass.
model_switch_scale() {
  local log="${TEMP_RUNTIME}/model-switch-vitest.log"
  (cd vendor/pi/packages/coding-agent && NO_COLOR=1 npx vitest --run test/suite/agent-session-boundaries.test.ts -t "after a model switch by the new model's count" >"${log}" 2>&1) || { tail -30 "${log}" >&2; return 1; }
  # The summary is read with any colour codes taken out: vitest can colour it even with NO_COLOR set (FORCE_COLOR in the
  # caller's environment), and a coloured line doesn't match.
  perl -ne 's/\e\[[0-9;]*m//g; $found = 1 if /Tests +2 passed/; END { exit($found ? 0 : 1) }' "${log}" || { echo "model-switch: expected 2 vendored tests to pass" >&2; tail -10 "${log}" >&2; return 1; }
}
check "model-switch: a provider scale learned on one model sizes neither a summary nor a fallback for another" model_switch_scale

# 8. Nothing this run started is left running: every stub and the gateway are stopped.
stop_processes
no_leftovers() {
  local left
  left="$(leftover_processes)"
  if [[ -n "${left}" ]]; then echo "still running: ${left}" >&2; return 1; fi
}
check "cleanup: no stub or gateway process is left running" no_leftovers

if [[ "${FAILURES}" -ne 0 ]]; then
  echo "Overflow recovery smoke test failed (${FAILURES} check(s))." >&2
  tail -80 "${GW_LOG}" >&2 || true
  exit 1
fi
echo "Overflow recovery smoke test passed."
