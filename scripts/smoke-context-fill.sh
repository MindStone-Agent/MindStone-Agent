#!/usr/bin/env bash
# A conversation whose context fills on the pi-session route (#642). Six conversations run at once through the real
# gateway turn path (/v1/chat/completions), each on its own gateway and stub model (scripts/stub-context-fill.mjs),
# which counts tokens as a provider does (about 1.4 times characters / 4 on the turns' tool results, as measured on a
# real QA agent's session, and 1,950 tokens per screenshot) and answers a request at a full window with 1 token and
# finish "length", as the real session saw.
#   a               sliding_window (the default), a 262,144-token model, turns shaped like the real session's: long tool
#                   loops with screenshots, growing over several turns past the window's ceiling. Every turn answers;
#                   no request reaches the window; the window cuts.
#   b               sliding_window, one turn overflowing inside its newest 24 messages (the window can't cut it), twice:
#                   first with summaries working (Pi's overflow recovery summarizes), then with every summary failing.
#                   That turn and the next answer; the compaction written then keeps the previous summary unchanged plus
#                   one line naming what was left out; the gateway logs the failed summary and the fallback.
#   c-obey-40000    auto_compact, routing.pi.compaction.reserveTokens 40,000, on a 131,072-token model, with a model that
#   c-obey-16384    keeps all of the previous summary and adds to it each time; then reserve 16,384 with no floor (the
#                   settings Pi had on 0.3.1-beta). The model obeys the gateway's condense ask. Turns answer past the
#                   point where the summary outgrew its budget; every compaction is the model's; the history shrinks
#                   after each ask, and the ask is logged.
#   c-ignore-short  As c-obey-16384, but the model ignores the condense ask: the check fails the attempt (not shorter),
#                   the fallback writes the compaction, the turn answers, the log line names the check.
#   c-ignore-over   reserve 16,384, a model that also writes past its budget (as a provider that ignores max_tokens
#                   does): the check fails an over-budget summary, with no condense ask involved.
#   c-lopsided      reserve 16,384, a split turn's two summaries: a history near its budget in prose and a turn prefix
#                   in dense text. Each is measured by its own call, so the pair passes; one ratio for both would have
#                   put the history over its budget.
#   d-request       sliding_window on a 32,768-token model, summaries failing, a turn whose request alone is over the
#                   window: that turn is answered with a note naming its size and what to do, the request reaches the
#                   model whole (never cut), nothing loops, the gateway logs it, and the next turn answers its own.
#   d-request-summarized  The same with summaries working.
# Every turn must answer its own request (its own TURN marker): a fallback never leaves the turn's request out. Every
# fallback compaction is checked to leave out each tool call with all its results, in the entry and in what is kept.
# Each check prints "ok <name>" or "FAIL <name>" (scripts/smoke-context-fill-mutation.sh reads them). Binds ports
# base+170 to base+187 (a gateway and its stub per conversation). Synthetic keys and data only, no live model.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMP_RUNTIME="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-context-fill.XXXXXX")"
SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
cleanup() {
  for pidfile in "${TEMP_RUNTIME}"/*/pids; do
    [[ -f "${pidfile}" ]] || continue
    while read -r pid; do kill "${pid}" >/dev/null 2>&1 || true; done <"${pidfile}"
  done
  # CONTEXT_FILL_KEEP=<folder>: keep each conversation's stub record, replies, gateway log and Pi session there.
  if [[ -n "${CONTEXT_FILL_KEEP:-}" ]]; then
    mkdir -p "${CONTEXT_FILL_KEEP}"
    for dir in "${TEMP_RUNTIME}"/*/; do
      name="$(basename "${dir}")"; [[ "${name}" == "ws" ]] && continue
      mkdir -p "${CONTEXT_FILL_KEEP}/${name}"
      cp -R "${dir}requests.jsonl" "${dir}replies.tsv" "${dir}gateway.log" "${dir}pi-sessions" "${CONTEXT_FILL_KEEP}/${name}/" 2>/dev/null || true
      cp "${dir}"sent-*.txt "${CONTEXT_FILL_KEEP}/${name}/" 2>/dev/null || true
    done
  fi
  rm -rf "${TEMP_RUNTIME}"
}
trap cleanup EXIT
cd "${PROJECT_ROOT}"
echo "== Context fill smoke test (#642) =="
[[ "${SMOKE_SKIP_BUILD:-}" == "1" ]] || npm run build:mindstone
WS="${TEMP_RUNTIME}/ws"
node "${SCRIPT_DIR}/stub-context-fill.mjs" --fixtures "${WS}" >"${TEMP_RUNTIME}/fixtures.json"

# A plan line is "<calls> <file,file,...>" (a turn: that many reads of those files, cycling) or "control <word>" (the
# stub's summary mode from then on).
files_of() { local prefix="$1" from="$2" to="$3" ext="${4:-txt}" out="" i; for i in $(seq "${from}" "${to}"); do out="${out},${prefix}-${i}.${ext}"; done; printf '%s' "${out#,}"; }

# fill_conversation <name> <port offset> <mode> <window> <routing.pi.compaction as JSON> <plan file>; the stub's
# settings come from the STUB_* variables the caller sets.
fill_conversation() {
  local name="$1" offset="$2" mode="$3" window="$4" compaction="$5" plan="$6"
  local dir="${TEMP_RUNTIME}/${name}" gateway_port=$((SMOKE_PORT_BASE + offset)) stub_port=$((SMOKE_PORT_BASE + offset + 1))
  mkdir -p "${dir}"
  : >"${dir}/pids"; : >"${dir}/replies.tsv"; : >"${dir}/requests.jsonl"
  MINDSTONE_AGENT_RUNTIME_DIR="${dir}" ./scripts/init-runtime.sh >"${dir}/init.log" 2>&1
  STUB_PORT="${stub_port}" STUB_WINDOW="${window}" STUB_RECORD="${dir}/requests.jsonl" STUB_CONTROL="${dir}/control" \
    node "${SCRIPT_DIR}/stub-context-fill.mjs" >"${dir}/stub.json" 2>"${dir}/stub.err" &
  echo "$!" >>"${dir}/pids"
  local waited=0
  until [[ -s "${dir}/stub.json" ]]; do sleep 0.1; waited=$((waited + 1)); (( waited < 100 )) || { echo "${name}: the stub didn't start"; cat "${dir}/stub.err"; return 1; }; done
  MINDSTONE_AGENT_RUNTIME_DIR="${dir}" MINDSTONE_AGENT_ROOT="${PROJECT_ROOT}" FILL_URL="http://127.0.0.1:${stub_port}/v1" FILL_WINDOW="${window}" npx tsx -e '
import { upsertIsolatedProvider } from "./packages/mindstone-core/src/index.ts";
const result = upsertIsolatedProvider(`${process.env.MINDSTONE_AGENT_RUNTIME_DIR}/pi-agent`, "fill", { name: "fill", baseUrl: process.env.FILL_URL, api: "openai-completions", apiKey: "fill-synthetic-key", models: [{ id: "fill-model", contextWindow: Number(process.env.FILL_WINDOW), maxTokens: 32768, input: ["text", "image"] }] as never });
if (!result.wrote) { console.error(result.error); process.exit(1); }' >"${dir}/provider.log" 2>&1 || { echo "${name}: registering the stub failed"; cat "${dir}/provider.log"; return 1; }
  MINDSTONE_AGENT_RUNTIME_DIR="${dir}" FILL_MODE="${mode}" FILL_COMPACTION="${compaction}" FILL_WS="${WS}" node -e '
const fs = require("fs"); const p = process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/mindstone/config.json";
const c = JSON.parse(fs.readFileSync(p, "utf8"));
c.gateway = { ...(c.gateway ?? {}), auth: { mode: "token", tokenEnv: "MS_FILL_TOKEN" }, http: { chatCompletions: { enabled: true } } };
c.routing = { mode: "pi-session", defaultAgentId: "default", defaultModel: "fill/fill-model", pi: { agentDir: process.env.MINDSTONE_AGENT_RUNTIME_DIR + "/pi-agent", gatewayBuiltinTools: ["read"], compaction: JSON.parse(process.env.FILL_COMPACTION) } };
c.agents = { ...(c.agents ?? {}), default: { ...(c.agents?.default ?? { id: "default" }), defaultModel: "fill/fill-model" } };
c.workspace = { root: process.env.FILL_WS };
c.memory = { ...(c.memory ?? {}), autoRecall: false };
if (process.env.FILL_MODE === "auto_compact") c.contextManagement = { mode: "auto_compact" }; else delete c.contextManagement;
fs.writeFileSync(p, JSON.stringify(c, null, 2));'
  env -i HOME="${HOME}" PATH="${PATH}" MINDSTONE_AGENT_RUNTIME_DIR="${dir}" MINDSTONE_AGENT_GATEWAY_PORT="${gateway_port}" MS_FILL_TOKEN="context-fill-smoke-token" \
    ./scripts/start-gateway.sh >"${dir}/gateway.log" 2>&1 &
  echo "$!" >>"${dir}/pids"
  waited=0
  until curl -sf "http://127.0.0.1:${gateway_port}/health" >/dev/null 2>&1; do sleep 0.5; waited=$((waited + 1)); (( waited < 120 )) || { echo "${name}: the gateway didn't start"; tail -20 "${dir}/gateway.log"; return 1; }; done
  local n=0 calls files body
  while read -r calls files; do
    [[ -n "${calls}" ]] || continue
    if [[ "${calls}" == "control" ]]; then printf '%s\n' "${files}" >"${dir}/control"; continue; fi
    n=$((n + 1))
    # "paste <characters>": a turn whose request carries a paste that long, and reads nothing.
    body="$(SENT="${dir}/sent-${n}.txt" MARK="$(printf 'TURN-%02d' "${n}")" CALLS="${calls}" FILES="${files}" node -e '
const line = "the service restarted after the health check failed on node seven, then recovered ";
const paste = process.env.CALLS === "paste" ? " Here is the log: " + line.repeat(Math.ceil(Number(process.env.FILES) / line.length) + 1).slice(0, Number(process.env.FILES)) : "";
const calls = process.env.CALLS === "paste" ? "0" : process.env.CALLS, files = process.env.CALLS === "paste" ? "none" : process.env.FILES;
const text = `${process.env.MARK} FILL calls=${calls} files=${files} Please read these files and report.${paste}`;
require("fs").writeFileSync(process.env.SENT, text);
process.stdout.write(JSON.stringify({ model: "mindstone/default", messages: [{ role: "user", content: text }] }))')"
    echo "{\"turnStart\":${n}}" >>"${dir}/requests.jsonl"
    curl -s -m 600 -X POST -H "Authorization: Bearer context-fill-smoke-token" -H 'content-type: application/json' \
      -H "x-mindstone-user-role: admin" -H "x-mindstone-user-id: fill-owner" -H "x-mindstone-conversation-id: conv-${name}" \
      --data-binary "${body}" "http://127.0.0.1:${gateway_port}/v1/chat/completions" >"${dir}/reply.json" || true
    printf '%s\t%s\n' "${n}" "$(node -e 'const s=require("fs").readFileSync(process.argv[1],"utf8");try{const b=JSON.parse(s);process.stdout.write(String(b.choices?.[0]?.message?.content ?? JSON.stringify(b)).replace(/\s+/g," ").slice(0,300))}catch{process.stdout.write(s.replace(/\s+/g," ").slice(0,300))}' "${dir}/reply.json")" >>"${dir}/replies.tsv"
  done <"${plan}"
  cp -R "${dir}/pi-sessions" "${dir}/sessions-copy" 2>/dev/null || true
  while read -r pid; do kill "${pid}" >/dev/null 2>&1 || true; done <"${dir}/pids"
  echo "${name}: ${n} turns"
}

# a: the real session's shape (long tool loops with screenshots, climbing past the threshold over several turns).
{
  echo "27 $(files_of mix 1 9),$(files_of small 1 10),$(files_of shot 1 8 png)"
  echo "41 mix-10.txt,$(files_of small 11 44),$(files_of shot 9 14 png)"
  echo "22 mix-11.txt,$(files_of small 45 59),$(files_of shot 15 20 png)"
  echo "5 $(files_of small 60 64)"
  echo "1 mix-12.txt"
  echo "0 none"
  echo "0 none"
} >"${TEMP_RUNTIME}/plan-a.txt"
# b: two turns that each overflow inside their newest 24 messages; summaries work for the first, fail for the second.
{
  echo "2 $(files_of mix 1 2)"
  echo "16 $(files_of mix 3 18)"
  echo "control fail"
  echo "16 $(files_of mix 19 34)"
  echo "0 none"
} >"${TEMP_RUNTIME}/plan-b.txt"
# c: three reads a turn, so the threshold is crossed every turn or two.
: >"${TEMP_RUNTIME}/plan-c.txt"
for t in $(seq 1 18); do echo "3 mix-$(( (t * 3) % 40 + 1 )).txt,mix-$(( (t * 3 + 1) % 40 + 1 )).txt,mix-$(( (t * 3 + 2) % 40 + 1 )).txt" >>"${TEMP_RUNTIME}/plan-c.txt"; done

# c-lopsided: the same turns, shorter.
head -8 "${TEMP_RUNTIME}/plan-c.txt" >"${TEMP_RUNTIME}/plan-c-short.txt"
# d-request: a turn, then one whose request carries a paste of about 260,000 characters (over 60,000 tokens, on a
# 32,768-token window), then a turn.
printf '0 none\npaste 260000\n0 none\n' >"${TEMP_RUNTIME}/plan-d.txt"

STUB_SUMMARY=short fill_conversation a 170 sliding_window 262144 '{"reserveTokens":40000}' "${TEMP_RUNTIME}/plan-a.txt" >"${TEMP_RUNTIME}/a.log" 2>&1 &
STUB_SUMMARY=short fill_conversation b 172 sliding_window 262144 '{"reserveTokens":40000}' "${TEMP_RUNTIME}/plan-b.txt" >"${TEMP_RUNTIME}/b.log" 2>&1 &
STUB_SUMMARY=grow STUB_CONDENSE=obey STUB_SUMMARY_ADD=5000 fill_conversation c-obey-40000 174 auto_compact 131072 '{"reserveTokens":40000}' "${TEMP_RUNTIME}/plan-c.txt" >"${TEMP_RUNTIME}/c-obey-40000.log" 2>&1 &
STUB_SUMMARY=grow STUB_CONDENSE=obey STUB_SUMMARY_ADD=2500 fill_conversation c-obey-16384 176 auto_compact 131072 '{"reserveTokens":16384,"reserveTokensFloor":0}' "${TEMP_RUNTIME}/plan-c.txt" >"${TEMP_RUNTIME}/c-obey-16384.log" 2>&1 &
STUB_SUMMARY=grow STUB_CONDENSE=ignore STUB_SUMMARY_ADD=2500 fill_conversation c-ignore-short 178 auto_compact 131072 '{"reserveTokens":16384,"reserveTokensFloor":0}' "${TEMP_RUNTIME}/plan-c.txt" >"${TEMP_RUNTIME}/c-ignore-short.log" 2>&1 &
STUB_SUMMARY=grow STUB_CONDENSE=ignore STUB_IGNORE_MAX=1 STUB_SUMMARY_FIRST=2000 STUB_SUMMARY_ADD=12000 fill_conversation c-ignore-over 180 auto_compact 131072 '{"reserveTokens":16384,"reserveTokensFloor":0}' "${TEMP_RUNTIME}/plan-c.txt" >"${TEMP_RUNTIME}/c-ignore-over.log" 2>&1 &
STUB_SUMMARY=grow STUB_CONDENSE=obey STUB_SUMMARY_FIRST=12400 STUB_SUMMARY_ADD=500 STUB_PREFIX_CJK=3000 fill_conversation c-lopsided 182 auto_compact 131072 '{"reserveTokens":16384,"reserveTokensFloor":0}' "${TEMP_RUNTIME}/plan-c-short.txt" >"${TEMP_RUNTIME}/c-lopsided.log" 2>&1 &
STUB_SUMMARY=fail fill_conversation d-request 184 sliding_window 32768 '{"reserveTokens":20000}' "${TEMP_RUNTIME}/plan-d.txt" >"${TEMP_RUNTIME}/d-request.log" 2>&1 &
STUB_SUMMARY=short fill_conversation d-request-summarized 186 sliding_window 32768 '{"reserveTokens":20000}' "${TEMP_RUNTIME}/plan-d.txt" >"${TEMP_RUNTIME}/d-request-summarized.log" 2>&1 &
wait
for name in a b c-obey-40000 c-obey-16384 c-ignore-short c-ignore-over c-lopsided d-request d-request-summarized; do tail -1 "${TEMP_RUNTIME}/${name}.log"; done

node - "${TEMP_RUNTIME}" <<'NODE'
const fs = require("fs");
const root = process.argv[2];
let failed = 0;
const check = (name, ok, detail) => {
  if (ok) console.log(`ok ${name}`);
  else { failed += 1; console.log(`FAIL ${name}: ${detail}`); }
};
const record = (c) => c.details?.mindstone ?? {};
const read = (name) => {
  const dir = `${root}/${name}`;
  const lines = (file) => (fs.existsSync(`${dir}/${file}`) ? fs.readFileSync(`${dir}/${file}`, "utf8").split("\n").filter(Boolean) : []);
  const requests = []; let turn = 0;
  for (const line of lines("requests.jsonl")) { const r = JSON.parse(line); if (r.turnStart) { turn = r.turnStart; continue; } requests.push({ ...r, turn }); }
  const replies = lines("replies.tsv").map((line) => { const [n, ...rest] = line.split("\t"); return { n: Number(n), text: rest.join("\t") }; });
  const log = lines("gateway.log");
  const sessionDir = `${dir}/sessions-copy`;
  const sessionFiles = fs.existsSync(sessionDir) ? fs.readdirSync(sessionDir).filter((f) => f.endsWith(".jsonl")) : [];
  const entries = sessionFiles.flatMap((f) => fs.readFileSync(`${sessionDir}/${f}`, "utf8").split("\n").filter(Boolean).map((l) => JSON.parse(l)));
  const compactions = entries.filter((e) => e.type === "compaction");
  return { requests, replies, log, compactions, entries };
};
// What the model is sent right after a compaction (as Pi projects it: session-manager.ts, buildContextEntries and
// buildSessionProjection): the entries from its first kept one on, without the ones a context edit left out.
const keptAfter = (entries, compaction) => {
  const at = entries.indexOf(compaction);
  const from = entries.findIndex((e) => e.id === compaction.firstKeptEntryId);
  const range = from >= 0 && from < at ? entries.slice(from, at) : [];
  const leftOut = new Set(range.filter((e) => e.type === "context_edit" && e.replacement === null).map((e) => e.targetId));
  return range.filter((e) => e.type === "message" && e.message?.role !== "system" && !leftOut.has(e.id));
};
const callIds = (list) => new Set(list.filter((e) => e.message?.role === "assistant").flatMap((e) => (Array.isArray(e.message.content) ? e.message.content : []).filter((c) => c?.type === "toolCall").map((c) => c.id)));
const resultIds = (list) => new Set(list.filter((e) => e.message?.role === "toolResult").map((e) => e.message.toolCallId));
// Every fallback compaction: no tool call kept without its result or a result without its call, and the entries it
// left out are whole exchanges (each call with all its results).
const pairsBroken = (r) => {
  const problems = [];
  for (const c of r.compactions.filter((x) => record(x).path === "fallback")) {
    const kept = keptAfter(r.entries, c);
    const calls = callIds(kept), results = resultIds(kept);
    for (const id of results) if (!calls.has(id)) problems.push(`kept result ${id} without its call`);
    for (const id of calls) if (!results.has(id)) problems.push(`kept call ${id} without its result`);
    const omitted = new Set(record(c).omittedEntryIds ?? []);
    const out = r.entries.filter((e) => omitted.has(e.id));
    const outCalls = callIds(out), outResults = resultIds(out);
    for (const id of outResults) if (!outCalls.has(id)) problems.push(`left out result ${id} but not its call`);
    for (const id of outCalls) if (!outResults.has(id)) problems.push(`left out call ${id} but not its result`);
  }
  return problems.slice(0, 3).join("; ");
};
const fallbacks = (r) => r.compactions.filter((c) => record(c).path === "fallback").length;
const answered = (r, n) => r.replies.find((x) => x.n === n)?.text ?? "(none)";
// Answered: the reply to the turn's own request (its own marker), never an earlier turn's, an error or nothing.
const allAnswer = (r, count) => {
  const bad = [];
  for (let n = 1; n <= count; n += 1) if (answered(r, n) !== `ACK TURN-${String(n).padStart(2, "0")}`) bad.push(`${n}: ${answered(r, n).slice(0, 120)}`);
  return bad.length === 0 ? "" : bad.slice(0, 3).join("; ");
};
const note = /^\[Left out without a summary \(([^)]+)\): \d+ earlier messages \(\d+ from the user, \d+ from the assistant, \d+ tool results(, \d+ other)?\)(, \d+ of them from the turn in progress)?\.\]$/;

// a
{
  const r = read("a");
  check("a: every turn answers", allAnswer(r, 7) === "", allAnswer(r, 7));
  const turns = r.requests.filter((q) => q.kind === "turn");
  const full = turns.filter((q) => q.finish === "length" || q.promptTokens >= 262144 * 0.99);
  check("a: no request reaches the window", turns.length > 0 && full.length === 0, `${full.length} of ${turns.length} requests at the window (largest ${Math.max(0, ...turns.map((q) => q.promptTokens))})`);
  check("a: the window cuts", r.log.some((l) => l.includes("[mindstone] [window]")), "no [window] line in the gateway log");
}
// b
{
  const r = read("b");
  check("b: the turn that overflows with summaries working answers", answered(r, 2) === "ACK TURN-02", answered(r, 2));
  check("b: the turn that overflows with summaries failing answers its own request", answered(r, 3) === "ACK TURN-03", answered(r, 3));
  check("b: the next turn answers", answered(r, 4) === "ACK TURN-04", answered(r, 4));
  const overflowed = r.requests.filter((q) => q.kind === "turn" && q.finish === "length" && q.completion === 1).map((q) => q.turn);
  check("b: both overflowing turns reached the window", overflowed.includes(2) && overflowed.includes(3), `length stops in turns ${JSON.stringify(overflowed)}`);
  const model = r.compactions.find((c) => record(c).path === "model");
  const fallback = r.compactions.find((c) => record(c).path === "fallback");
  check("b: the first overflow is summarized by the model", Boolean(model), `compactions: ${JSON.stringify(r.compactions.map((c) => record(c).path))}`);
  const rest = model && fallback && fallback.summary.startsWith(`${model.summary}\n\n`) ? fallback.summary.slice(model.summary.length + 2) : undefined;
  check("b: the fallback's compaction keeps the previous summary", rest !== undefined && !rest.includes("\n"), fallback ? `summary starts ${JSON.stringify(fallback.summary.slice(0, 160))}` : "no fallback compaction");
  check("b: the fallback names what was left out in counts", rest !== undefined && note.test(rest) && rest.includes("the summary could not be written") && record(fallback).cause === "summary_failed", JSON.stringify(rest ?? null));
  check("b: the gateway logs the failed summary and the fallback", r.log.some((l) => l.includes("[mindstone] [compaction] overflow: the summary failed") && l.includes("the fallback left out")), "no such gateway log line");
  const pairs = pairsBroken(r);
  check("b: the fallback leaves out each tool call with all its results, and keeps them together", Boolean(fallback) && pairs === "", pairs || "no fallback compaction");
  const request = fallback ? keptAfter(r.entries, fallback).find((e) => e.message?.role === "user") : undefined;
  check("b: the fallback keeps the turn's request whole", Boolean(request) && typeof JSON.stringify(request.message.content) === "string" && JSON.stringify(request.message.content).includes("TURN-03 FILL calls=16"), request ? JSON.stringify(request.message.content).slice(0, 120) : "no user message kept");
  const after = r.requests.filter((q) => q.kind === "turn" && q.turn === 4);
  check("b: the context after the fallback is under the window", after.length > 0 && after.every((q) => q.promptTokens < 262144 * 0.99), JSON.stringify(after.map((q) => q.promptTokens)));
}
// c-obey
for (const [name, minimum] of [["c-obey-40000", 8], ["c-obey-16384", 7]]) {
  const r = read(name);
  check(`${name}: every turn answers`, allAnswer(r, 18) === "", allAnswer(r, 18));
  check(`${name}: compactions run past where the summary outgrew its budget`, r.compactions.length >= minimum, `${r.compactions.length} compactions, at least ${minimum} wanted`);
  const notModel = r.compactions.filter((c) => record(c).path !== "model");
  check(`${name}: every compaction is the model's`, r.compactions.length > 0 && notModel.length === 0, `${notModel.length} of ${r.compactions.length} not the model's: ${JSON.stringify(notModel.map((c) => record(c).cause ?? "none").slice(0, 3))}`);
  const asked = r.compactions.filter((c) => record(c).condensed === true);
  check(`${name}: the condense ask is made`, asked.length > 0 && r.requests.some((q) => q.condenseAsked), `${asked.length} compactions asked`);
  const grew = asked.filter((c) => !(record(c).historyTokens < record(c).previousHistoryTokens));
  check(`${name}: the history shrinks after each ask`, asked.length > 0 && grew.length === 0, JSON.stringify(grew.map((c) => [record(c).previousHistoryTokens, record(c).historyTokens])));
  const over = r.compactions.filter((c) => (record(c).historyTokens ?? 0) > record(c).historyBudget);
  check(`${name}: every history is within its budget`, over.length === 0, JSON.stringify(over.map((c) => [record(c).historyTokens, record(c).historyBudget])));
  check(`${name}: the gateway logs the condense ask`, r.log.some((l) => l.includes("[mindstone] [compaction] threshold: the summary was asked to condense the earlier one")), "no such gateway log line");
}
// c-ignore-short
{
  const r = read("c-ignore-short");
  check("c-ignore-short: every turn answers", allAnswer(r, 18) === "", allAnswer(r, 18));
  const shortFails = r.compactions.filter((c) => record(c).path === "fallback" && record(c).cause === "not_shorter");
  check("c-ignore-short: the length check sends a history that isn't shorter to the fallback", shortFails.length > 0, `causes: ${JSON.stringify(r.compactions.map((c) => record(c).cause ?? record(c).path))}`);
  const index = r.compactions.findIndex((c) => record(c).cause === "not_shorter");
  const previous = index > 0 ? r.compactions[index - 1] : undefined;
  check("c-ignore-short: the fallback keeps the previous summary", Boolean(previous) && r.compactions[index].summary.startsWith(`${previous.summary}\n\n[Left out without a summary (the summary did not condense the earlier one)`), "the fallback's summary doesn't start with the previous one");
  check("c-ignore-short: the gateway log names the check", r.log.some((l) => l.includes("the summary failed the length check: not shorter after the condense ask")), "no such gateway log line");
  const pairs = pairsBroken(r);
  check("c-ignore-short: the fallbacks keep each tool call with its results", fallbacks(r) > 0 && pairs === "", pairs || "no fallback compaction");
}
// c-ignore-over
{
  const r = read("c-ignore-over");
  check("c-ignore-over: every turn answers", allAnswer(r, 18) === "", allAnswer(r, 18));
  const overFails = r.compactions.filter((c) => record(c).path === "fallback" && record(c).cause === "over_budget" && record(c).condensed === false);
  check("c-ignore-over: the length check sends an over-budget summary to the fallback", overFails.length > 0, `causes: ${JSON.stringify(r.compactions.map((c) => [record(c).cause ?? record(c).path, record(c).condensed, record(c).historyTokens]))}`);
  check("c-ignore-over: the gateway log names the check", r.log.some((l) => l.includes("the summary failed the length check: over its budget")), "no such gateway log line");
  const pairs = pairsBroken(r);
  check("c-ignore-over: the fallbacks keep each tool call with its results", fallbacks(r) > 0 && pairs === "", pairs || "no fallback compaction");
}
// c-lopsided
{
  const r = read("c-lopsided");
  check("c-lopsided: every turn answers", allAnswer(r, 8) === "", allAnswer(r, 8));
  const split = r.compactions.find((c) => typeof record(c).turnPrefixTokens === "number");
  const m = split ? record(split) : {};
  check("c-lopsided: a split summary within its budgets passes the check", Boolean(split) && m.path === "model" && m.historyTokens <= m.historyBudget && m.turnPrefixTokens <= m.turnPrefixBudget, split ? JSON.stringify({ path: m.path, cause: m.cause, history: [m.historyTokens, m.historyBudget], prefix: [m.turnPrefixTokens, m.turnPrefixBudget] }) : `no split compaction among ${r.compactions.length}`);
  // The same pair at one ratio for both parts (the summary's output over its characters / 4) puts the history over
  // its budget: the pair is lopsided, so only measuring each call on its own passes it.
  let shared = 0;
  if (split) {
    const text = split.summary.replace(/\n\n<(read-files|modified-files)>[\s\S]*$/, "");
    const marker = "\n\n---\n\n**Turn Context (split turn):**\n\n";
    const at = text.indexOf(marker);
    const history = at >= 0 ? text.slice(0, at) : text, prefix = at >= 0 ? text.slice(at + marker.length) : "";
    const ratio = Number(split.usage?.output ?? 0) / ((history.length + prefix.length) / 4);
    shared = Math.ceil((history.length / 4) * ratio);
  }
  check("c-lopsided: the pair is lopsided (one ratio for both would put the history over its budget)", Boolean(split) && shared > m.historyBudget, `history at one shared ratio: ${shared} against ${m.historyBudget}`);
}
// d-request, d-request-summarized
for (const name of ["d-request", "d-request-summarized"]) {
  const r = read(name);
  const dir = `${root}/${name}`;
  const sent = (n) => (fs.existsSync(`${dir}/sent-${n}.txt`) ? fs.readFileSync(`${dir}/sent-${n}.txt`, "utf8") : "");
  check(`${name}: the turn before answers`, answered(r, 1) === "ACK TURN-01", answered(r, 1));
  const reply = answered(r, 2);
  check(`${name}: a request over the window is answered with a note naming its size and what to do`, /^This message is too long for the model to read: with the model's instructions it is about [\d,]+ tokens, and the model can take about 32,768 tokens in all\. Split it into smaller messages, or attach it as a file\.$/.test(reply), reply);
  const turn2 = r.requests.filter((q) => q.turn === 2);
  const asked = turn2.filter((q) => q.kind === "turn");
  check(`${name}: the request reaches the model whole`, asked.length >= 2 && asked.every((q) => q.promptTokens > 60000), JSON.stringify(asked.map((q) => q.promptTokens)));
  const user = r.entries.find((e) => e.type === "message" && e.message?.role === "user" && JSON.stringify(e.message.content).includes("TURN-02"));
  const stored = user ? (Array.isArray(user.message.content) ? user.message.content.map((c) => c?.text ?? "").join("") : String(user.message.content)) : "";
  const edited = user ? r.entries.some((e) => e.type === "context_edit" && e.targetId === user.id) : true;
  check(`${name}: the session keeps the request whole`, Boolean(user) && !edited && stored === sent(2).trim() && stored.length > 260000, user ? `edited ${edited}, stored ${stored.length} characters, sent ${sent(2).length}` : "no such user message");
  const flagged = r.compactions.filter((c) => record(c).requestTooLarge);
  const summaries = turn2.filter((q) => q.kind !== "turn").length;
  check(`${name}: no compaction loop on that turn (one compaction, at most two summary calls)`, flagged.length === 1 && summaries <= 2, `${flagged.length} compactions flagged the request, ${summaries} summary calls`);
  check(`${name}: the gateway logs the request over the window`, r.log.some((l) => l.includes("the turn's request alone is about") && l.includes("over the model's window of 32768")), "no such gateway log line");
  check(`${name}: the next turn answers its own request`, answered(r, 3) === "ACK TURN-03", answered(r, 3));
}
if (failed > 0) { console.log(`${failed} check(s) failed`); process.exit(1); }
console.log("Context fill smoke test passed.");
NODE
